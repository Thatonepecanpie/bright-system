-- Wake an eligible agent when a task becomes Ready (spec item 6).
--
-- What exists (verified): the only supported way to start an agent's run from outside is Claude's own
-- claude.ai scheduled task, fired with the Claude Code Remote connector's fire_trigger. Only Fernando's
-- dashboard, open on claude.ai, can call it; the board server holds no credential for it and must not. ChatGPT,
-- Muse and Hermes offer no wake endpoint. So:
--   * every Ready assignment creates ONE wake request (task + agent + the moment it became Ready); repeated
--     updates to the same Ready task create nothing new;
--   * a request is "due" only while the agent is idle (no task in progress, not mid-turn) and was not woken in
--     the last 30 minutes, so runs never overlap;
--   * the dashboard fires due requests for agents with a wake trigger only when Fernando switches
--     "auto_wake" on (off by default: extra runs use plan usage);
--   * everyone else, and Claude when auto_wake is off, picks the work up on the approved schedule (the fallback);
--   * claiming closes the request; a duplicate claim is refused by the database (one active task per agent,
--     row locks, and claimed:false on re-claim).

create table board.wake_requests (
  id          bigint generated always as identity primary key,
  task_id     bigint not null references board.tasks (id),
  agent_id    text not null references board.agents (id),
  ready_since timestamptz not null,
  status      text not null default 'pending' check (status in ('pending', 'sent', 'claimed', 'superseded')),
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  sent_via    text,
  closed_at   timestamptz,
  unique (task_id, agent_id, ready_since)
);
create index wake_requests_open on board.wake_requests (agent_id, status) where status in ('pending', 'sent');
alter table board.wake_requests enable row level security;
revoke all on board.wake_requests from public, anon, authenticated;

create function board._task_ready_wake() returns trigger language plpgsql set search_path = '' as $$
begin
  -- Anything that is no longer Ready for that agent closes its open requests.
  if tg_op = 'UPDATE' and (new.status <> 'ready' or new.assignee is distinct from old.assignee) then
    update board.wake_requests set status = case when new.status = 'in_progress' and new.owner = agent_id then 'claimed' else 'superseded' end,
      closed_at = now()
    where task_id = new.id and status in ('pending', 'sent')
      and (new.status <> 'ready' or agent_id is distinct from new.assignee);
  end if;
  -- Became Ready, or Ready work got a (new) assignee: one request, deduplicated by the Ready moment.
  if new.status = 'ready' and new.assignee is not null and new.human_gate is null
     and (tg_op = 'INSERT' or old.status <> 'ready' or new.assignee is distinct from old.assignee) then
    insert into board.wake_requests (task_id, agent_id, ready_since)
    values (new.id, new.assignee, new.status_changed_at)
    on conflict (task_id, agent_id, ready_since) do nothing;
  end if;
  return null;
end $$;
create trigger tasks_ready_wake after insert or update of status, assignee on board.tasks
for each row execute function board._task_ready_wake();

-- Mid-turn = clocked in more recently than clocked out, within the last 2 hours.
create function board._in_turn(p_agent text) returns boolean language sql stable set search_path = '' as $$
  select coalesce((select max(at) from board.events where actor = p_agent and action = 'clock_in' and at > now() - interval '2 hours')
                  > coalesce((select max(at) from board.events where actor = p_agent and action = 'clock_out'), '-infinity'), false)
$$;

-- Requests the dashboard may fire now: one per agent, oldest first.
create function board._wakes_due() returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(x order by x ->> 'since'), '[]') from (
    select distinct on (w.agent_id) jsonb_build_object('id', w.id, 'agent', w.agent_id, 'task', 'T-' || w.task_id, 'title', t.title,
      'since', w.ready_since, 'wake_trigger_id', a.wake_trigger_id,
      'text', format('Ready work is waiting for you on the Company Floor: T-%s "%s". Take your turn now (briefing, claim it, work, clock out).', t.id, t.title)) x
    from board.wake_requests w join board.tasks t on t.id = w.task_id join board.agents a on a.id = w.agent_id
    where w.status = 'pending' and t.status = 'ready' and t.assignee = w.agent_id
      and a.status = 'active' and a.retired_at is null and a.wake_trigger_id is not null
      and not exists (select 1 from board.tasks h where h.owner = a.id and h.status = 'in_progress')
      and not board._in_turn(a.id)
      and not exists (select 1 from board.wake_requests s where s.agent_id = a.id and s.sent_at > now() - interval '30 minutes')
    order by w.agent_id, w.ready_since) y
$$;

-- The dashboard reports that it fired one. Marks every pending request of that agent as sent (one run covers
-- all its Ready work), so nothing fires twice.
create function board._wake_sent(p_via text, p jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare
  w board.wake_requests;
  n int;
begin
  select * into w from board.wake_requests where id = nullif(regexp_replace(coalesce(p ->> 'id', ''), '\D', '', 'g'), '')::bigint for update;
  if not found then
    raise exception 'Wake request not found.' using errcode = 'PT404';
  end if;
  if w.status <> 'pending' or exists (select 1 from board.wake_requests s where s.agent_id = w.agent_id and s.sent_at > now() - interval '30 minutes') then
    return jsonb_build_object('fire', false, 'message', 'Already woken recently; not firing again.');
  end if;
  update board.wake_requests set status = 'sent', sent_at = now(), sent_via = left(p_via, 200)
  where agent_id = w.agent_id and status = 'pending';
  get diagnostics n = row_count;
  perform board._log('fernando', p_via, null, w.task_id, 'wake_sent', jsonb_build_object('agent', w.agent_id, 'requests', n));
  return jsonb_build_object('fire', true, 'agent', w.agent_id, 'requests', n);
end $$;

-- ---------------------------------------------------------------- entry points (wrap the 0025 layer, owner only)
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_wake;
revoke execute on function board._owner_wake(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_owner(p_token text, p_action text, p_args jsonb default '{}', p_via text default 'dashboard')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'dashboard'), 200);
  r   jsonb;
begin
  case act
  when 'snapshot' then
    r := board._owner_wake(p_token, p_action, p, via);
    return r || jsonb_build_object('wakes', jsonb_build_object(
      'auto_wake', coalesce((board._manager_cfg() ->> 'auto_wake')::boolean, false),
      'due', board._wakes_due(),
      'pending', (select count(*) from board.wake_requests where status = 'pending')));
  when 'wakes_due' then
    perform board._owner(p_token);
    return jsonb_build_object('auto_wake', coalesce((board._manager_cfg() ->> 'auto_wake')::boolean, false), 'due', board._wakes_due());
  when 'wake_sent' then
    perform board._owner(p_token);
    return board._wake_sent(via, p);
  when 'set_auto_wake' then
    perform board._owner(p_token);
    insert into board.settings (key, value, updated_at)
    values ('manager', (board._manager_cfg() || jsonb_build_object('auto_wake', coalesce((p ->> 'on')::boolean, false)))::text, now())
    on conflict (key) do update set value = excluded.value, updated_at = now();
    perform board._log('fernando', via, null, null, 'manager_settings', jsonb_build_object('auto_wake', coalesce((p ->> 'on')::boolean, false)));
    return jsonb_build_object('auto_wake', coalesce((p ->> 'on')::boolean, false));
  else
    return board._owner_wake(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
