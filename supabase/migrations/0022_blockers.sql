-- Blocked tasks say who can unblock them (spec item 3).
-- Every block records: the blocker, who can resolve it, the action required, and whether independent agent work
-- remains. A blocker only Fernando can resolve takes the task out of agents' queues and into Fernando's
-- decision queue (status needs_fernando). The same blocker reported again (same task + blocker + action) does
-- not create a new record or a new message; it only counts the repeat (used by the metrics).

create table board.blockers (
  id               bigint generated always as identity primary key,
  task_id          bigint not null references board.tasks (id),
  project_id       bigint references board.projects (id),
  blocker          text not null check (length(blocker) between 3 and 1000),
  resolver         text not null,          -- 'fernando', 'supervisor', 'external', or an agent id
  action_required  text not null check (length(action_required) between 3 and 1000),
  independent_work text not null default '',  -- what agents can still do meanwhile ('' = nothing)
  conflict_id      bigint references board.conflicts (id),
  dedupe_key       text not null,
  status           text not null default 'open' check (status in ('open', 'resolved')),
  raised_by        text not null,
  raised_at        timestamptz not null default now(),
  report_count     int not null default 1,
  last_reported_at timestamptz not null default now(),
  resolved_by      text,
  resolved_at      timestamptz,
  resolution       text not null default ''
);
create unique index blockers_open_once on board.blockers (dedupe_key) where status = 'open';
create index blockers_task on board.blockers (task_id, status);
alter table board.blockers enable row level security;
revoke all on board.blockers from public, anon, authenticated;

create function board._blocker_view(b board.blockers) returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', b.id, 'task', 'T-' || b.task_id, 'task_title', (select title from board.tasks where id = b.task_id),
    'blocker', b.blocker, 'who_can_resolve', b.resolver, 'action_required', b.action_required,
    'independent_work', nullif(b.independent_work, ''), 'conflict', b.conflict_id, 'status', b.status,
    'raised_by', b.raised_by, 'raised_at', b.raised_at, 'times_reported', b.report_count,
    'resolved_by', b.resolved_by, 'resolved_at', b.resolved_at, 'resolution', nullif(b.resolution, ''))
$$;

create function board._resolver(p text, p_project bigint) returns text language plpgsql stable set search_path = '' as $$
declare r text := lower(trim(coalesce(p, '')));
begin
  r := case when r in ('', 'sup', 'supervisor') then 'supervisor'
            when r in ('fernando', 'owner', 'human') then 'fernando'
            when r in ('external', 'outside', 'third party', 'third-party', 'employer', 'vendor') then 'external'
            else r end;
  if r not in ('supervisor', 'fernando', 'external') and not exists (select 1 from board.agents where id = r) then
    raise exception 'who_can_resolve must be fernando, supervisor, external or an agent id (got "%").', p using errcode = 'PT400';
  end if;
  -- A project without a Supervisor: its calls go to Fernando.
  if r = 'supervisor' and p_project is not null and (select supervisor from board.projects where id = p_project) is null then
    r := 'fernando';
  end if;
  return r;
end $$;

-- Record (or re-report) a blocker on a task. Moves the task to blocked / needs_fernando.
create function board._set_blocker(p_actor text, p_via text, p_task bigint, p jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare
  t   board.tasks;
  b   board.blockers;
  bl  text := trim(coalesce(p ->> 'blocker', p ->> 'blocked_by', ''));
  act text := trim(coalesce(p ->> 'action_required', p ->> 'unblock_action', ''));
  ind text := trim(coalesce(p ->> 'independent_work', ''));
  res text;
  key text;
  fresh boolean := false;
begin
  select * into t from board.tasks where id = p_task for update;
  if not found then
    raise exception 'Task T-% not found.', p_task using errcode = 'PT404';
  end if;
  if length(bl) < 3 then bl := coalesce(nullif(trim(t.handoff_note), ''), nullif(trim(t.next_action), ''), 'Blocked (no reason given)'); end if;
  res := board._resolver(coalesce(p ->> 'who_can_resolve', p ->> 'resolver', p ->> 'blocked_on'), t.project_id);
  if length(act) < 3 then
    act := case res when 'fernando' then 'Fernando decides' when 'supervisor' then 'The Supervisor decides how to unblock it'
                    when 'external' then 'Wait for the outside party' else res || ' acts' end;
  end if;
  perform board._check_secrets(bl || ' ' || act || ' ' || ind);
  key := md5(t.id || '|' || board._norm(bl) || '|' || board._norm(act));

  update board.blockers set report_count = report_count + 1, last_reported_at = now(),
    independent_work = case when ind <> '' then left(ind, 1000) else independent_work end
  where dedupe_key = key and status = 'open' returning * into b;
  if not found then
    insert into board.blockers (task_id, project_id, blocker, resolver, action_required, independent_work, conflict_id, dedupe_key, raised_by)
    values (t.id, t.project_id, left(bl, 1000), res, left(act, 1000), left(ind, 1000),
            nullif(p ->> 'conflict_id', '')::bigint, key, p_actor)
    returning * into b;
    fresh := true;
    perform board._log(p_actor, p_via, t.project_id, t.id, 'blocker_set', board._blocker_view(b));
  else
    perform board._log(p_actor, p_via, t.project_id, t.id, 'blocker_repeated', jsonb_build_object('blocker', b.id, 'times', b.report_count));
  end if;

  if t.status not in ('done', 'needs_fernando') then
    update board.tasks set
      status = case when res = 'fernando' then 'needs_fernando' else 'blocked' end,
      status_changed_at = case when status in ('blocked', 'needs_fernando') then status_changed_at else now() end,
      owner = case when res = 'fernando' then null else owner end,
      lease_expires_at = null,
      next_action = left(format('Waiting on %s: %s', res, act), 500),
      updated_at = now()
    where id = t.id returning * into t;
  end if;
  if fresh and res <> 'fernando' and res not in ('supervisor', 'external') and res <> p_actor then
    perform board._system_msg(t.project_id, t.id, res, format('T-%s "%s" is blocked on you: %s. Action needed: %s.', t.id, t.title, bl, act));
  end if;
  return board._blocker_view(b) || jsonb_build_object('task_status', t.status, 'new', fresh,
    'notice', case when fresh then 'Blocker recorded.' else format('Same blocker already recorded (reported %s times). Nothing new was sent; do not retry until it is resolved.', b.report_count) end);
end $$;

-- Resolve blockers. When the last open one goes, the task is Ready again (for its assignee, or for routing).
create function board._resolve_blocker(p_actor text, p_via text, p jsonb, p_is_owner boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  b   board.blockers;
  t   board.tasks;
  bid bigint := nullif(regexp_replace(coalesce(p ->> 'id', p ->> 'blocker', ''), '\D', '', 'g'), '')::bigint;
  res text := trim(coalesce(p ->> 'resolution', ''));
begin
  select * into b from board.blockers where id = bid for update;
  if not found then
    raise exception 'Blocker #% not found.', bid using errcode = 'PT404';
  end if;
  if b.status <> 'open' then
    raise exception 'Blocker #% is already resolved.', b.id using errcode = 'PT409';
  end if;
  if not p_is_owner then
    if b.resolver = 'fernando' then
      raise exception 'Only Fernando can resolve blocker #%. It is in his decision queue; do not retry.', b.id using errcode = 'PT403';
    end if;
    if not (board._is_sup(p_actor, b.project_id) or b.resolver = p_actor) then
      raise exception 'Only the project Supervisor or % can resolve blocker #%.', b.resolver, b.id using errcode = 'PT403';
    end if;
  end if;
  if length(res) < 3 then
    raise exception 'Say how it was resolved (resolution).' using errcode = 'PT400';
  end if;
  perform board._check_secrets(res);
  update board.blockers set status = 'resolved', resolved_by = p_actor, resolved_at = now(), resolution = left(res, 2000)
  where id = b.id returning * into b;
  perform board._log(p_actor, p_via, b.project_id, b.task_id, 'blocker_resolved', board._blocker_view(b));

  select * into t from board.tasks where id = b.task_id for update;
  if t.status in ('blocked', 'needs_fernando')
     and not exists (select 1 from board.blockers where task_id = t.id and status = 'open') then
    update board.tasks set status = 'ready', owner = null, status_changed_at = now(), lease_expires_at = null,
      flags = array_remove(flags, 'long_blocked'),
      next_action = left(format('Unblocked by %s: %s', p_actor, res), 500), updated_at = now()
    where id = t.id returning * into t;
    if t.assignee is not null then
      perform board._system_msg(t.project_id, t.id, t.assignee,
        format('T-%s "%s" is unblocked (%s) and Ready for you again.', t.id, t.title, res));
    else
      perform board._route_if_open(t.id, p_actor, p_via);
    end if;
  end if;
  return board._blocker_view(b) || jsonb_build_object('task_status', t.status);
end $$;

-- A task with an open Fernando-only blocker can never sit in agents' "blocked" lists: it is Fernando's.
create function board._task_blocker_guard() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.status = 'blocked' and exists (select 1 from board.blockers where task_id = new.id and status = 'open' and resolver = 'fernando') then
    new.status := 'needs_fernando';
    new.owner := null;
  end if;
  return new;
end $$;
create trigger tasks_blocker_guard before update of status on board.tasks
for each row execute function board._task_blocker_guard();

-- Leaving the blocked states by any other route (Fernando moves it, Supervisor requeues it, done) closes its blockers.
create function board._task_blocker_close() returns trigger language plpgsql set search_path = '' as $$
begin
  if old.status in ('blocked', 'needs_fernando') and new.status not in ('blocked', 'needs_fernando') then
    update board.blockers set status = 'resolved', resolved_at = now(), resolved_by = coalesce(resolved_by, 'board'),
      resolution = format('Task moved to %s.', new.status)
    where task_id = new.id and status = 'open';
  end if;
  return null;
end $$;
create trigger tasks_blocker_close after update of status on board.tasks
for each row execute function board._task_blocker_close();

-- Conflicts are blockers too: flagging one records who decides; deciding it resolves the blocker.
create function board._conflict_blocker() returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'INSERT' and new.task_id is not null then
    perform board._set_blocker(new.raised_by, 'conflict', new.task_id, jsonb_build_object(
      'blocker', 'Conflict #' || new.id || ': ' || new.about,
      'who_can_resolve', new.decide,
      'action_required', format('Decide conflict #%s (which source is right)', new.id),
      'conflict_id', new.id));
  elsif tg_op = 'UPDATE' and new.status = 'resolved' and old.status = 'open' then
    perform board._resolve_blocker(coalesce(new.resolved_by, 'fernando'), 'conflict', jsonb_build_object(
      'id', b.id, 'resolution', format('Conflict #%s decided: %s', new.id, left(new.resolution, 300))), true)
    from board.blockers b where b.conflict_id = new.id and b.status = 'open';
  end if;
  return null;
end $$;
create trigger conflicts_blocker after insert or update of status on board.conflicts
for each row execute function board._conflict_blocker();

-- Fernando's decision queue: one card per open Fernando-only blocker, plus tasks waiting on him without one.
create function board._decision_queue() returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(x order by x ->> 'since'), '[]') from (
    select board._blocker_view(b) || jsonb_build_object('kind', case when b.conflict_id is not null then 'conflict' else 'blocker' end,
             'since', b.raised_at, 'project', (select slug from board.projects where id = b.project_id),
             'resumes', jsonb_build_object('task', 'T-' || t.id, 'title', t.title, 'assignee', t.assignee),
             'conflict_detail', (select jsonb_build_object('about', c.about, 'source_a', c.source_a, 'source_b', c.source_b)
                                 from board.conflicts c where c.id = b.conflict_id)) x
    from board.blockers b join board.tasks t on t.id = b.task_id
    where b.status = 'open' and b.resolver = 'fernando'
    union all
    select jsonb_build_object('kind', coalesce('gate:' || t.human_gate, 'needs_fernando'), 'task', 'T-' || t.id, 'task_title', t.title,
             'blocker', coalesce(nullif(t.handoff_note, ''), t.next_action), 'who_can_resolve', 'fernando',
             'action_required', coalesce(nullif(t.next_action, ''), 'Decide and move the task'), 'since', t.status_changed_at,
             'project', (select slug from board.projects where id = t.project_id),
             'resumes', jsonb_build_object('task', 'T-' || t.id, 'title', t.title, 'assignee', t.assignee))
    from board.tasks t
    where t.status = 'needs_fernando'
      and not exists (select 1 from board.blockers b where b.task_id = t.id and b.status = 'open' and b.resolver = 'fernando')) y(x)
$$;

-- Existing tasks: record what is already known, without changing any status.
insert into board.blockers (task_id, project_id, blocker, resolver, action_required, dedupe_key, raised_by, raised_at)
select t.id, t.project_id,
       left(coalesce(nullif(trim(t.next_action), ''), nullif(trim(t.handoff_note), ''), 'Blocked (no reason recorded)'), 1000),
       case when t.status = 'needs_fernando' then 'fernando' else 'supervisor' end,
       case when t.status = 'needs_fernando' then 'Fernando decides' else 'The Supervisor decides how to unblock it' end,
       md5(t.id || '|imported'), 'board', t.status_changed_at
from board.tasks t where t.status in ('blocked', 'needs_fernando')
  and length(coalesce(nullif(trim(t.next_action), ''), nullif(trim(t.handoff_note), ''), 'Blocked (no reason recorded)')) >= 3;
update board.blockers b set conflict_id = c.id, resolver = c.decide,
  action_required = format('Decide conflict #%s (which source is right)', c.id)
from board.conflicts c where c.task_id = b.task_id and c.status = 'open' and b.raised_by = 'board';

-- ---------------------------------------------------------------- entry points (wrap the 0021 layer)
alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_blk;
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_blk;
revoke execute on function board._agent_blk(text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function board._owner_blk(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_agent(p_key text, p_action text, p_args jsonb default '{}', p_via text default 'api')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'api'), 200);
  a   board.agents;
  r   jsonb;
  b   jsonb;
  tid bigint;
begin
  case act
  when 'update', 'update_task' then
    if lower(coalesce(p ->> 'status', '')) = 'blocked' or p ? 'blocker' or p ? 'who_can_resolve' then
      a := board._agent(p_key);
      tid := board._task_id(p);
      -- The same rules as any update (only the holder / Supervisor may change it), then the blocker is recorded.
      r := board._agent_blk(p_key, 'update', (p - 'blocker' - 'who_can_resolve' - 'action_required' - 'independent_work' - 'resolver')
                                              || jsonb_build_object('status', 'blocked'), via);
      b := board._set_blocker(a.id, via, tid, p);
      return board._tj((select x from board.tasks x where x.id = tid)) || jsonb_build_object('blocker', b, 'notice', b ->> 'notice');
    end if;
    return board._agent_blk(p_key, p_action, p, via);
  when 'resolve_blocker' then
    a := board._agent(p_key);
    return board._resolve_blocker(a.id, via, p, false);
  when 'blockers' then
    a := board._agent(p_key);
    return jsonb_build_object('blockers', (select coalesce(jsonb_agg(board._blocker_view(x) order by x.id), '[]')
      from board.blockers x where x.status = 'open' and board._can_access_project(a.id, x.project_id)));
  when 'briefing' then
    r := board._agent_blk(p_key, p_action, p, via);
    a := board._agent(p_key);
    -- Tasks waiting on someone else: shown once as information, never as work to retry.
    r := r || jsonb_build_object('waiting_on_others', (select coalesce(jsonb_agg(board._blocker_view(x) order by x.id), '[]')
      from board.blockers x join board.tasks t on t.id = x.task_id
      where x.status = 'open' and x.resolver <> a.id and (t.assignee = a.id or x.raised_by = a.id)));
    if r ? 'supervisor' and jsonb_typeof(r -> 'supervisor') = 'object' then
      r := jsonb_set(r, '{supervisor,blocked}', (select coalesce(jsonb_agg(e), '[]') from jsonb_array_elements(r -> 'supervisor' -> 'blocked') e
            where not exists (select 1 from board.blockers x where x.task_id = (e ->> 'id')::bigint and x.status = 'open'
                              and x.resolver in ('fernando', 'external'))));
    end if;
    return r;
  else
    return board._agent_blk(p_key, p_action, p, via);
  end case;
end $$;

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
    r := board._owner_blk(p_token, p_action, p, via);
    return r || jsonb_build_object('decisions', board._decision_queue());
  when 'decisions' then
    perform board._owner(p_token);
    return jsonb_build_object('decisions', board._decision_queue());
  when 'resolve_blocker' then
    perform board._owner(p_token);
    return board._resolve_blocker('fernando', via, p, true);
  when 'set_blocker' then
    perform board._owner(p_token);
    return board._set_blocker('fernando', via, board._task_id(p), p);
  else
    return board._owner_blk(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
