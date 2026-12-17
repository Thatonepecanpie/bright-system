-- Capability-aware routing (spec item 2).
-- Three different things, kept apart:
--   skills       (agents.skills, unchanged): what an agent is generally good at, e.g. "writing".
--   capabilities (board.agent_capabilities): a tool or account an agent has been VERIFIED to reach,
--                e.g. "higgsfield" (image generation) or "instagram.post". An agent may report one;
--                it only counts once Fernando or a Supervisor verifies it.
--   permission   (same table, permitted): Fernando allows that agent to use that tool for board work.
-- A task lists what it needs in tasks.requires. Only an agent with every requirement verified AND
-- permitted can be assigned it, be routed it, or claim it. Writing skill alone never qualifies anyone
-- for image generation. When nobody qualifies, the task is flagged awaiting_capability with the missing
-- requirement spelled out, and it stays put (no ping-pong) until a capability or the task changes.

create table board.capabilities (
  key         text primary key check (key ~ '^[a-z][a-z0-9_.-]{1,40}$'),
  description text not null default ''
);
insert into board.capabilities (key, description) values
  ('higgsfield',     'Generate images or video with Higgsfield'),
  ('instagram.post', 'Publish posts to the @xglide.app Instagram account'),
  ('threads.post',   'Publish posts to the @xglide.app Threads account'),
  ('web.browse',     'Open and read live web pages'),
  ('indeed.search',  'Search jobs with the Indeed connector'),
  ('job.apply',      'Fill in and submit job applications on employer sites'),
  ('repo.write',     'Change code in the Company Floor GitHub repository');

create table board.agent_capabilities (
  agent_id     text not null references board.agents (id),
  capability   text not null references board.capabilities (key),
  status       text not null default 'reported' check (status in ('reported', 'verified', 'revoked')),
  permitted    boolean not null default false,
  evidence     text not null default '',
  verified_by  text,
  verified_at  timestamptz,
  permitted_by text,
  permitted_at timestamptz,
  updated_at   timestamptz not null default now(),
  primary key (agent_id, capability)
);
alter table board.agent_capabilities enable row level security;
alter table board.capabilities enable row level security;

alter table board.tasks add column requires text[] not null default '{}';

-- Requirements the task text makes obvious. Only used when a task is created without explicit requires.
create function board._infer_requires(p_text text) returns text[] language sql immutable set search_path = '' as $$
  select case when p_text ~* '(write|draft|review)[^.]{0,30}(prompt|caption)' then '{}'::text[] else array_remove(array[
    case when p_text ~* '(higgsfield|generate (the |an? )?(image|picture|video)s?|image generation|render (the )?images?)' then 'higgsfield' end,
    case when p_text ~* '(post|publish)[^.]{0,40}instagram' then 'instagram.post' end,
    case when p_text ~* '(post|publish)[^.]{0,40}threads' then 'threads.post' end
  ], null) end
$$;

-- Requirements of t that agent p_agent lacks (empty = qualified).
create function board._missing_caps(p_agent text, t board.tasks) returns text[] language sql stable set search_path = '' as $$
  select coalesce(array_agg(r order by r), '{}') from unnest(t.requires) r
  where not exists (select 1 from board.agent_capabilities c
                    where c.agent_id = p_agent and c.capability = r and c.status = 'verified' and c.permitted)
$$;
create function board._capable(p_agent text, t board.tasks) returns boolean language sql stable set search_path = '' as $$
  select cardinality(board._missing_caps(p_agent, t)) = 0
$$;

-- Plain words for a missing requirement: who has it unverified or unpermitted.
create function board._caps_gap(t board.tasks) returns text language sql stable set search_path = '' as $$
  select string_agg(format('%s (%s)', r, coalesce(
           (select string_agg(c.agent_id || ': ' || case when c.status <> 'verified' then 'not verified' else 'not permitted' end, ', ')
            from board.agent_capabilities c where c.capability = r and c.status <> 'revoked'
              and not (c.status = 'verified' and c.permitted)),
           'no agent has it')), '; ' order by r)
  from unnest(t.requires) r
  where not exists (select 1 from board.agent_capabilities c join board.agents a on a.id = c.agent_id
                    where c.capability = r and c.status = 'verified' and c.permitted and a.status = 'active' and a.retired_at is null)
$$;

-- Claim / briefing eligibility now includes capabilities (same as 0004 otherwise).
create or replace function board._can_work(p_agent text, t board.tasks) returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from board.projects p where p.id = t.project_id and p.status = 'active')
     and (
       t.assignee = p_agent
       or (t.assignee is null and (
         exists (select 1 from board.assignments s
                 where s.project_id = t.project_id and s.agent_id = p_agent and (s.role = t.role_tag or t.role_tag = 'any'))
         or (t.role_tag in ('supervisor', 'any') and board._is_sup(p_agent, t.project_id))))
     )
     and board._capable(p_agent, t)
$$;

-- Fill requires from the text on creation; refuse an assignment to an agent that does not qualify;
-- clear the awaiting flag when requirements change.
create function board._task_caps_guard() returns trigger language plpgsql set search_path = '' as $$
declare miss text[];
begin
  if tg_op = 'INSERT' and cardinality(new.requires) = 0 then
    if nullif(current_setting('board.task_requires', true), '') is not null then
      new.requires := array(select jsonb_array_elements_text(current_setting('board.task_requires', true)::jsonb));
    else
      new.requires := board._infer_requires(coalesce(new.title, '') || ' ' || coalesce(new.description, ''));
    end if;
  end if;
  new.requires := array(select distinct lower(trim(x)) from unnest(new.requires) x where trim(x) <> '' order by 1);
  if exists (select 1 from unnest(new.requires) x where not exists (select 1 from board.capabilities c where c.key = x)) then
    raise exception 'Unknown requirement in %. Known: %.', new.requires,
      (select string_agg(key, ', ' order by key) from board.capabilities) using errcode = 'PT400';
  end if;
  if new.assignee is not null
     and (tg_op = 'INSERT' or new.assignee is distinct from old.assignee or new.requires is distinct from old.requires) then
    miss := board._missing_caps(new.assignee, new);
    if cardinality(miss) > 0 then
      raise exception 'T-% cannot go to %: it needs % (verified and permitted); % is missing %.',
        coalesce(new.id::text, 'new'), new.assignee, array_to_string(new.requires, ', '), new.assignee, array_to_string(miss, ', ')
        using errcode = 'PT409';
    end if;
  end if;
  if tg_op = 'UPDATE' and new.requires is distinct from old.requires then
    new.flags := array_remove(new.flags, 'awaiting_capability');
  end if;
  return new;
end $$;
create trigger tasks_caps_guard before insert or update of assignee, requires on board.tasks
for each row execute function board._task_caps_guard();

-- A capability change re-opens routing for tasks that were waiting on one.
create function board._caps_changed() returns trigger language plpgsql set search_path = '' as $$
begin
  update board.tasks set flags = array_remove(flags, 'awaiting_capability'), updated_at = now()
  where 'awaiting_capability' = any (flags) and status in ('ready', 'backlog');
  -- Lost a capability: open tasks lined up for that agent go back to the Floor Manager.
  update board.tasks x set assignee = null, route_reason = 'Unassigned: the assignee no longer has a required capability.', updated_at = now()
  where x.status in ('ready', 'backlog', 'blocked') and x.assignee is not null and cardinality(x.requires) > 0
    and not board._capable(x.assignee, x);
  return null;
end $$;
create trigger agent_capabilities_changed after insert or update or delete on board.agent_capabilities
for each statement execute function board._caps_changed();

-- Routing: only qualified candidates; when there are none, say what is missing and stop (0017 + caps).
create or replace function board._route(p_task bigint, p_actor text, p_via text, p_exclude text default null)
returns jsonb language plpgsql set search_path = '' as $$
declare
  t    board.tasks;
  best jsonb;
  prev text;
  why  text;
  gap  text;
  was_waiting boolean;
begin
  select * into t from board.tasks where id = p_task for update;
  if not found then
    raise exception 'Task T-% not found.', p_task using errcode = 'PT404';
  end if;
  if t.status not in ('ready', 'backlog', 'blocked') then
    raise exception 'T-% is % and cannot be rerouted now.', t.id, t.status using errcode = 'PT409';
  end if;

  select s into best from (
    select board._route_score(a, t) s from board.agents a
    where a.status = 'active' and a.retired_at is null and a.id is distinct from p_exclude
      and not exists (select 1 from board.assignments s
                      where s.agent_id = a.id and s.project_id = t.project_id and s.role = 'observer')
      and (not exists (select 1 from board.assignments s where s.agent_id = a.id)
           or exists (select 1 from board.assignments s where s.agent_id = a.id and s.role <> 'observer'))
      and board._capable(a.id, t)) x
  order by (s ->> 'score')::numeric desc, s ->> 'agent'
  limit 1;
  if best is null and cardinality(t.requires) = 0 then
    return jsonb_build_object('routed', false, 'message', 'No active agent to route to.');
  end if;
  if best is null then
    gap := coalesce(board._caps_gap(t), 'no active agent is available');
    prev := t.assignee;
    was_waiting := 'awaiting_capability' = any (t.flags);
    -- Already waiting for the same reason: leave the task untouched (no new timestamps, events or messages).
    if was_waiting and t.assignee is null then
      return jsonb_build_object('routed', false, 'awaiting_capability', true, 'unchanged', true, 'message', t.route_reason);
    end if;
    update board.tasks set
      assignee = null,
      flags = case when was_waiting then flags else flags || 'awaiting_capability'::text end,
      route_reason = left(format('Waiting for a capable agent. Needs: %s. Missing: %s. Fernando can verify/permit a capability or change what the task requires.',
                                 coalesce(nullif(array_to_string(t.requires, ', '), ''), 'nothing special'), gap), 500),
      routed_at = now(), updated_at = now()
    where id = t.id returning * into t;
    perform board._log(p_actor, p_via, t.project_id, t.id, 'awaiting_capability',
      jsonb_build_object('requires', t.requires, 'missing', gap, 'from', prev));
    if prev is not null then
      perform board._system_msg(t.project_id, t.id, prev,
        format('Floor Manager: T-%s "%s" was taken off your list; it needs %s and you do not have it verified and permitted.', t.id, t.title, array_to_string(t.requires, ', ')));
    end if;
    return jsonb_build_object('routed', false, 'awaiting_capability', true, 'message', t.route_reason);
  end if;

  prev := t.assignee;
  why := (select string_agg(x, ', ') from jsonb_array_elements_text(best -> 'why') x);
  update board.tasks set
    assignee = best ->> 'agent',
    skills = case when cardinality(skills) = 0 then board._infer_skills(title || ' ' || description) else skills end,
    flags = array_remove(flags, 'awaiting_capability'),
    route_reason = left(format('Floor Manager picked %s: %s%s.', best ->> 'agent', why,
                               case when cardinality(t.requires) > 0 then ', has ' || array_to_string(t.requires, ', ') else '' end), 500),
    routed_at = now(), route_count = route_count + 1, updated_at = now()
  where id = t.id
  returning * into t;

  perform board._log(p_actor, p_via, t.project_id, t.id, 'routed',
    jsonb_build_object('to', t.assignee, 'from', prev, 'score', best -> 'score', 'why', best -> 'why'));
  if prev is distinct from t.assignee then
    perform board._system_msg(t.project_id, t.id, t.assignee,
      format('Floor Manager: T-%s "%s" is assigned to you (%s). Claim it on your next turn.', t.id, t.title, why));
  end if;
  return jsonb_build_object('routed', true, 'to', t.assignee, 'from', prev, 'score', best -> 'score', 'why', best -> 'why',
                            'task', board._tj(t));
end $$;

-- Someone "can do it" only if they also have the required capabilities, so manage() routes such tasks
-- instead of leaving them for a role nobody qualified holds (0004 + caps).
create or replace function board._has_worker(t board.tasks) returns boolean language sql stable set search_path = '' as $$
  select case when t.assignee is not null then
           exists (select 1 from board.agents a where a.id = t.assignee and a.status = 'active' and board._capable(a.id, t))
         else
           exists (select 1 from board.assignments s join board.agents a on a.id = s.agent_id
                   where s.project_id = t.project_id and a.status = 'active' and (s.role = t.role_tag or t.role_tag = 'any')
                     and board._capable(a.id, t))
           or (t.role_tag in ('supervisor', 'any')
               and exists (select 1 from board.projects p join board.agents a on a.id = p.supervisor
                           where p.id = t.project_id and a.status = 'active' and board._capable(a.id, t)))
         end
$$;

-- Claim: same as 0004, with a plain reason when a capability is what is missing.
create or replace function board._claim(a board.agents, p_via text, p_task bigint, p_lease int)
returns jsonb language plpgsql set search_path = '' as $$
declare t board.tasks; held bigint;
begin
  select id into held from board.tasks where owner = a.id and status = 'in_progress';
  if held is not null then
    raise exception 'You already hold T-%. Finish it, or release it (status ready), before claiming another.', held
      using errcode = 'PT409';
  end if;

  if p_task is null then
    -- Tasks assigned to this agent first, then by priority. SKIP LOCKED: racing agents get different tasks.
    select * into t from board.tasks x
    where x.status = 'ready' and board._can_work(a.id, x) and board._deps_done(x)
    order by (x.assignee = a.id) desc nulls last, x.priority, x.due_date nulls last, x.id
    limit 1 for update skip locked;
    if not found then
      return jsonb_build_object('claimed', false, 'message', 'No Ready task matches you right now. Post an update if useful, then clock out.');
    end if;
  else
    select * into t from board.tasks where id = p_task for update;
    if not found then
      raise exception 'Task T-% not found.', p_task using errcode = 'PT404';
    end if;
    if t.status <> 'ready' then
      raise exception 'T-% is not claimable: status is % (owner: %).', t.id, t.status, coalesce(t.owner, 'none')
        using errcode = 'PT409';
    end if;
    if t.assignee is not null and t.assignee <> a.id then
      raise exception 'T-% is assigned to %.', t.id, t.assignee using errcode = 'PT403';
    end if;
    if not board._capable(a.id, t) then
      raise exception 'T-% needs % (verified and permitted for you). You are missing %. Ask the Supervisor to verify it or Fernando to permit it; do not retry.',
        t.id, array_to_string(t.requires, ', '), array_to_string(board._missing_caps(a.id, t), ', ') using errcode = 'PT403';
    end if;
    if not board._can_work(a.id, t) then
      raise exception 'T-% needs role "%", which you do not hold in this project.', t.id, t.role_tag using errcode = 'PT403';
    end if;
    if not board._deps_done(t) then
      raise exception 'T-% is waiting on unfinished dependencies.', t.id using errcode = 'PT409';
    end if;
  end if;

  update board.tasks set
    status = 'in_progress', owner = a.id, claimed_at = now(), heartbeat_at = now(),
    lease_expires_at = now() + make_interval(mins => p_lease),
    status_changed_at = now(), updated_at = now(),
    flags = array_remove(flags, 'requeued_stale')
  where id = t.id
  returning * into t;

  perform board._log(a.id, p_via, t.project_id, t.id, 'claimed', jsonb_build_object('lease_minutes', p_lease));
  return jsonb_build_object('claimed', true, 'task', board._tj(t),
    'message', format('You hold T-%s until %s unless you update it. Do the work, then update it with a handoff_note and evidence.',
                      t.id, to_char(t.lease_expires_at at time zone 'utc', 'HH24:MI "UTC"')));
end $$;

-- ---------------------------------------------------------------- capability records
create function board._cap_view(c board.agent_capabilities) returns jsonb language sql stable set search_path = '' as $$
  select to_jsonb(c) || jsonb_build_object('usable', c.status = 'verified' and c.permitted,
                                           'description', (select description from board.capabilities where key = c.capability))
$$;

create function board._list_capabilities() returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'catalog', (select coalesce(jsonb_agg(jsonb_build_object('key', key, 'description', description) order by key), '[]') from board.capabilities),
    'agents',  (select coalesce(jsonb_agg(board._cap_view(c) order by c.agent_id, c.capability), '[]') from board.agent_capabilities c),
    'awaiting', (select coalesce(jsonb_agg(jsonb_build_object('ref', 'T-' || x.id, 'title', x.title, 'requires', x.requires, 'reason', x.route_reason) order by x.id), '[]')
                 from board.tasks x where 'awaiting_capability' = any (x.flags) and x.status <> 'done'))
$$;

-- Who may do what:
--   the agent itself  -> report (status reported; never usable on its own)
--   a Supervisor      -> verify or revoke with evidence (it saw the tool work); cannot grant permission
--   Fernando          -> everything, including permitted = true/false
create function board._set_capability(p_actor text, p_via text, p jsonb, p_is_owner boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  ag   text := lower(trim(coalesce(p ->> 'agent', p_actor)));
  cap  text := lower(trim(coalesce(p ->> 'capability', '')));
  st   text := lower(nullif(trim(coalesce(p ->> 'status', '')), ''));
  c    board.agent_capabilities;
  is_sup boolean := exists (select 1 from board.projects pr where pr.supervisor = p_actor and pr.status = 'active');
begin
  if not exists (select 1 from board.capabilities where key = cap) then
    raise exception 'Unknown capability "%". Known: %.', cap, (select string_agg(key, ', ' order by key) from board.capabilities) using errcode = 'PT400';
  end if;
  if not exists (select 1 from board.agents where id = ag) then
    raise exception 'Agent "%" not found.', ag using errcode = 'PT404';
  end if;
  perform board._check_secrets(coalesce(p ->> 'evidence', ''));
  if not p_is_owner then
    if p ? 'permitted' then
      raise exception 'Only Fernando grants permission to use a tool.' using errcode = 'PT403';
    end if;
    if ag <> p_actor and not is_sup then
      raise exception 'Only the agent itself, a Supervisor or Fernando can record capabilities.' using errcode = 'PT403';
    end if;
    if st in ('verified', 'revoked') and not is_sup then
      raise exception 'Report the capability; a Supervisor or Fernando verifies it.' using errcode = 'PT403';
    end if;
    if st = 'verified' and ag = p_actor then
      raise exception 'An agent cannot verify its own capability.' using errcode = 'PT403';
    end if;
    if st = 'verified' and length(trim(coalesce(p ->> 'evidence', ''))) < 10 then
      raise exception 'Say what you saw work (evidence) when verifying.' using errcode = 'PT400';
    end if;
  end if;
  st := coalesce(st, case when p_is_owner then 'verified' else 'reported' end);
  if st not in ('reported', 'verified', 'revoked') then
    raise exception 'status must be reported, verified or revoked.' using errcode = 'PT400';
  end if;

  insert into board.agent_capabilities as x (agent_id, capability, status, evidence)
  values (ag, cap, st, left(coalesce(p ->> 'evidence', ''), 1000))
  on conflict (agent_id, capability) do update set
    -- an agent re-reporting never downgrades a verified capability
    status = case when not p_is_owner and not is_sup and x.status = 'verified' then x.status else excluded.status end,
    evidence = case when excluded.evidence <> '' then excluded.evidence else x.evidence end,
    updated_at = now()
  returning * into c;

  update board.agent_capabilities set
    verified_by = case when st = 'verified' and (p_is_owner or is_sup) then p_actor else verified_by end,
    verified_at = case when st = 'verified' and (p_is_owner or is_sup) then now() else verified_at end,
    permitted = case when p_is_owner and p ? 'permitted' then (p ->> 'permitted')::boolean
                     when st = 'revoked' then false else permitted end,
    permitted_by = case when p_is_owner and p ? 'permitted' then 'fernando' else permitted_by end,
    permitted_at = case when p_is_owner and p ? 'permitted' then now() else permitted_at end
  where agent_id = ag and capability = cap returning * into c;

  perform board._log(p_actor, p_via, null, null, 'capability', jsonb_build_object(
    'agent', ag, 'capability', cap, 'status', c.status, 'permitted', c.permitted));
  return board._cap_view(c);
end $$;

-- Set or clear what a task needs. Agents may set it on tasks they can see; Fernando on any.
create function board._set_requires(p_actor text, p_via text, p jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare
  t board.tasks;
  req text[];
begin
  if jsonb_typeof(p -> 'requires') <> 'array' then
    raise exception 'requires must be a list, e.g. ["higgsfield"] ([] for none).' using errcode = 'PT400';
  end if;
  req := array(select jsonb_array_elements_text(p -> 'requires'));
  select * into t from board.tasks where id = board._task_id(p) for update;
  if not found then
    raise exception 'Task not found.' using errcode = 'PT404';
  end if;
  -- An assignee who does not qualify for the new list is unassigned (the Floor Manager re-routes it) rather than refused.
  t.requires := req;
  if t.assignee is not null and not board._capable(t.assignee, t) then
    t.assignee := null;
  end if;
  update board.tasks set requires = req, assignee = t.assignee, updated_at = now()
  where id = t.id returning * into t;
  if t.assignee is null and t.status = 'ready' then
    perform board._route(t.id, p_actor, p_via);
    select * into t from board.tasks where id = t.id;
  end if;
  perform board._log(p_actor, p_via, t.project_id, t.id, 'requires_set', jsonb_build_object('requires', t.requires));
  return board._tj(t);
end $$;

-- Known, already-working tool use, from the board's own history (the XGlide pipeline Fernando set up:
-- Claude generates the images with Higgsfield, Muse posts them). Nothing else is pre-verified.
insert into board.agent_capabilities (agent_id, capability, status, permitted, evidence, verified_by, verified_at, permitted_by, permitted_at)
select v.agent_id, v.capability, 'verified', true, v.evidence, 'fernando', now(), 'fernando', now()
from (values
  ('claude', 'higgsfield',     'Generated the approved XGlide image batches (12-01, 12-03, 12-05) with the Higgsfield connector; Fernando assigned image generation to Claude.'),
  ('muse',   'instagram.post', 'Posted the approved XGlide images (T-226, T-227); Fernando assigned posting to Muse.'),
  ('muse',   'threads.post',   'Posted the approved XGlide images (T-226, T-227); Fernando assigned posting to Muse.')
) v(agent_id, capability, evidence)
where exists (select 1 from board.agents a where a.id = v.agent_id)
on conflict do nothing;

-- ---------------------------------------------------------------- entry points (wrap the 0018 layer)
alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_cap;
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_cap;
revoke execute on function board._agent_cap(text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function board._owner_cap(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_agent(p_key text, p_action text, p_args jsonb default '{}', p_via text default 'api')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'api'), 200);
  a   board.agents;
  r   jsonb;
begin
  case act
  when 'capabilities', 'list_capabilities' then
    a := board._agent(p_key);
    return board._list_capabilities();
  when 'report_capability', 'verify_capability', 'set_capability' then
    a := board._agent(p_key);
    return board._set_capability(a.id, via, p, false);
  when 'set_requires' then
    a := board._agent(p_key);
    return board._set_requires(a.id, via, p);
  when 'create_task' then
    if jsonb_typeof(p -> 'requires') = 'array' then  -- explicit list ([] = nothing special) beats inference
      perform set_config('board.task_requires', (p -> 'requires')::text, true);
    end if;
    r := board._agent_cap(p_key, p_action, p - 'requires', via);
    perform set_config('board.task_requires', '', true);
    return r;
  else
    return board._agent_cap(p_key, p_action, p, via);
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
    r := board._owner_cap(p_token, p_action, p, via);
    return r || jsonb_build_object('capabilities', board._list_capabilities());
  when 'capabilities', 'list_capabilities' then
    perform board._owner(p_token);
    return board._list_capabilities();
  when 'set_capability', 'verify_capability' then
    perform board._owner(p_token);
    return board._set_capability('fernando', via, p, true);
  when 'set_requires' then
    perform board._owner(p_token);
    return board._set_requires('fernando', via, p);
  when 'create_task' then
    if jsonb_typeof(p -> 'requires') = 'array' then
      perform set_config('board.task_requires', (p -> 'requires')::text, true);
    end if;
    r := board._owner_cap(p_token, p_action, p - 'requires', via);
    perform set_config('board.task_requires', '', true);
    return r;
  else
    return board._owner_cap(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
