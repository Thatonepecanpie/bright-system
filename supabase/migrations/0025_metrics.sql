-- Floor metrics and the lead-sourcing review rule (spec item 8).
-- Metrics (any window, default 7 days), computed from the board's own records:
--   empty check-ins, Ready -> claim time, repeated reports of an unchanged blocker, duplicate claims and
--   applications prevented, QA returns with reasons, useful results, and lead sourcing (investigated, cleared,
--   rejection reasons).
-- Rule: after 3 consecutive lead-sourcing sessions that clear zero leads, the project Supervisor gets ONE review
-- task. It never loosens a rule or asks anyone to invent leads; it only asks for a review.

alter table board.routines add column if not exists kind text not null default 'general' check (kind in ('general', 'sourcing'));
update board.routines set kind = 'sourcing' where title ~* '(fresh|new|daily)\s+leads|lead sourcing|source leads';
-- New routines with a lead-sourcing title are sourcing routines too (Fernando can change it: set_routine_kind).
create function board._routine_kind() returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'INSERT' and new.kind = 'general' and new.title ~* '(fresh|new|daily)\s+leads|lead sourcing|source leads' then
    new.kind := 'sourcing';
  end if;
  return new;
end $$;
create trigger routines_kind before insert on board.routines for each row execute function board._routine_kind();

create table board.sourcing_sessions (
  task_id      bigint primary key references board.tasks (id),
  routine_id   bigint references board.routines (id),
  project_id   bigint references board.projects (id),
  agent        text,
  investigated int not null default 0,
  cleared      int not null default 0,
  rejections   jsonb not null default '{}',   -- {"reason": count}
  search_methods text not null default '',    -- where and how the session searched (sources, queries, filters)
  source       text not null default 'records' check (source in ('reported', 'records')),
  finished_at  timestamptz not null default now(),
  review_task  bigint references board.tasks (id)
);
alter table board.sourcing_sessions enable row level security;
revoke all on board.sourcing_sessions from public, anon, authenticated;

-- A sourcing copy reached review/done: record what it found (as reported on the update, else from job records
-- the agent wrote during the session), then apply the review rule.
create function board._sourcing_session_done(p_task bigint, p_report jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare
  t     board.tasks;
  r     board.routines;
  s     board.sourcing_sessions;
  since timestamptz;
  last3 int[];
  sup   text;
  rev   jsonb;
begin
  select * into t from board.tasks where id = p_task;
  select * into r from board.routines where id = t.routine_id;
  if r.id is null or r.kind <> 'sourcing' then return null; end if;
  since := coalesce(t.claimed_at, t.created_at);

  insert into board.sourcing_sessions as x (task_id, routine_id, project_id, agent, investigated, cleared, rejections, source, search_methods)
  select t.id, r.id, t.project_id, coalesce(t.owner, t.assignee),
    coalesce((p_report ->> 'leads_investigated')::int,
             (select count(distinct d.job_id) from board.job_decisions d where d.author = coalesce(t.owner, t.assignee) and d.at >= since)),
    coalesce((p_report ->> 'leads_cleared')::int,
             (select count(distinct d.job_id) from board.job_decisions d where d.author = coalesce(t.owner, t.assignee) and d.at >= since
                and (d.new_value = 'cleared' or d.new_value like '%/cleared'))),
    coalesce(case when jsonb_typeof(p_report -> 'rejection_reasons') = 'object' then p_report -> 'rejection_reasons' end,
             (select coalesce(jsonb_object_agg(reason, n), '{}') from (
                select coalesce(nullif(j.eligibility_reason, ''), 'no reason given') reason, count(*) n
                from board.jobs j where j.id in (select d.job_id from board.job_decisions d where d.author = coalesce(t.owner, t.assignee) and d.at >= since)
                  and j.eligibility in ('held', 'excluded') group by 1) y)),
    case when p_report ? 'leads_cleared' then 'reported' else 'records' end,
    left(coalesce(nullif(p_report ->> 'search_methods', ''), nullif(t.handoff_note, ''), 'not reported'), 2000)
  on conflict (task_id) do update set investigated = excluded.investigated, cleared = excluded.cleared, search_methods = excluded.search_methods,
    rejections = excluded.rejections, source = excluded.source, finished_at = now()
  returning * into s;

  -- The rule: three latest sessions of this routine all cleared zero, none of them already reviewed,
  -- and no review task still open for it.
  select array_agg(task_id order by finished_at desc) into last3 from (
    select task_id, finished_at from board.sourcing_sessions where routine_id = r.id order by finished_at desc limit 3) z;
  if cardinality(last3) = 3
     and (select bool_and(cleared = 0 and review_task is null) from board.sourcing_sessions where task_id = any (last3))
     and not exists (select 1 from board.tasks x where 'sourcing_review' = any (x.flags) and x.routine_id is null
                     and x.status <> 'done' and x.description like format('%%routine #%s%%', r.id)) then
    select supervisor into sup from board.projects where id = t.project_id;
    rev := board._create_task('manager', 'floor manager', jsonb_build_object(
      'project', (select slug from board.projects where id = t.project_id),
      'title', left('Review lead sourcing: 3 sessions in a row cleared no leads (' || r.title || ')', 200),
      'description', format(E'Routine #%s ("%s") finished 3 sessions in a row with zero cleared leads: %s.\n\nSearch methods used:\n%s\n\nRejection reasons across them: %s.\n\n'
        'Review where the sourcing looks and whether the search itself should change (sources, titles, lanes), and tell Fernando what you find. '
        'Do NOT loosen any eligibility rule, hold or exclusion, and never count or invent a lead that does not clear. Any rule change is Fernando''s decision.',
        r.id, r.title,
        (select string_agg(format('T-%s (%s investigated)', task_id, investigated), ', ' order by finished_at) from board.sourcing_sessions where task_id = any (last3)),
        (select string_agg(format('- T-%s: %s', task_id, search_methods), E'\n' order by finished_at) from board.sourcing_sessions where task_id = any (last3)),
        coalesce((select string_agg(format('%s: %s', k, v), '; ') from (
           select k, sum(v::int) v from board.sourcing_sessions, jsonb_each_text(rejections) e(k, v) where task_id = any (last3) group by k order by 2 desc) q), 'none recorded')),
      'role_tag', 'supervisor', 'priority', 2, 'status', 'ready', 'assignee', sup), true);
    update board.tasks set flags = flags || 'sourcing_review'::text where id = (rev ->> 'id')::bigint;
    update board.sourcing_sessions set review_task = (rev ->> 'id')::bigint where task_id = any (last3);
    perform board._log('manager', 'floor manager', t.project_id, (rev ->> 'id')::bigint, 'sourcing_review', jsonb_build_object('sessions', last3));
  end if;
  return to_jsonb(s);
end $$;

create function board._tasks_sourcing_done() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.routine_id is not null and new.status in ('review', 'done') and old.status not in ('review', 'done') then
    perform board._sourcing_session_done(new.id, coalesce(nullif(current_setting('board.sourcing_report', true), ''), '{}')::jsonb);
  end if;
  return null;
end $$;
create trigger tasks_sourcing_done after update of status on board.tasks
for each row execute function board._tasks_sourcing_done();

-- p_days back from now.
create function board._metrics(p_days int default 7) returns jsonb language sql stable set search_path = '' as $$
  with w as (select now() - make_interval(days => greatest(1, least(coalesce(p_days, 7), 90))) as since),
  ci as (
    select e.actor, e.at, lead(e.at) over (partition by e.actor order by e.at) as next_at
    from board.events e, w where e.action = 'clock_in' and e.at >= w.since),
  sessions as (
    select ci.actor, ci.at, exists (select 1 from board.events x where x.actor = ci.actor and x.at > ci.at
              and x.at < coalesce(ci.next_at, now()) and x.action not in ('clock_in', 'clock_out', 'message')) as did_work,
           exists (select 1 from board.messages m where m.author = ci.actor and m.created_at > ci.at
              and m.created_at < coalesce(ci.next_at, now()) and m.kind <> 'update') as talked
    from ci),
  claims as (
    select c.task_id, c.actor, c.at,
      c.at - (select max(x.at) from board.events x where x.task_id = c.task_id and x.at <= c.at
               and (x.action in ('task_created', 'routed') or (x.action in ('status_changed', 'requeued_stale', 'blocker_resolved', 'conflict_resolved')
                                                               and coalesce(x.detail ->> 'to', 'ready') = 'ready'))) as wait
    from board.events c, w where c.action = 'claimed' and c.at >= w.since),
  qa as (
    select e.task_id, e.actor, e.at, e.detail ->> 'to' as to_status,
      coalesce((select m.body from board.messages m where m.task_id = e.task_id and m.author = e.actor
                  and m.created_at between e.at - interval '2 minutes' and e.at + interval '2 minutes' order by m.id desc limit 1),
               (select t.next_action from board.tasks t where t.id = e.task_id)) as reason
    from board.events e, w where e.action in ('status_changed', 'override') and e.detail ->> 'from' = 'review'
      and e.detail ->> 'to' in ('ready', 'in_progress', 'blocked', 'backlog') and e.at >= w.since)
  select jsonb_build_object(
    'window_days', greatest(1, least(coalesce(p_days, 7), 90)),
    'since', (select since from w),
    'check_ins', (select coalesce(jsonb_agg(jsonb_build_object('agent', actor, 'check_ins', n, 'empty', empty,
                    'empty_share', round(empty::numeric / nullif(n, 0), 2)) order by actor), '[]')
                  from (select actor, count(*) n, count(*) filter (where not did_work and not talked) empty from sessions group by actor) s),
    'ready_to_claim', (select jsonb_build_object('claims', count(*),
                    'median_minutes', round((extract(epoch from percentile_cont(0.5) within group (order by wait)) / 60)::numeric, 1),
                    'p90_minutes', round((extract(epoch from percentile_cont(0.9) within group (order by wait)) / 60)::numeric, 1)) from claims where wait is not null),
    'repeated_blocker_reports', (select jsonb_build_object('repeats', coalesce(sum(b.report_count - 1), 0),
                    'blockers', count(*) filter (where b.report_count > 1),
                    'worst', (select jsonb_agg(jsonb_build_object('task', 'T-' || x.task_id, 'blocker', x.blocker, 'times', x.report_count, 'who_can_resolve', x.resolver))
                              from (select * from board.blockers where report_count > 1 and last_reported_at >= (select since from w) order by report_count desc limit 5) x))
                  from board.blockers b, w where b.last_reported_at >= w.since),
    'duplicates_prevented', jsonb_build_object(
                    'claims', (select count(*) from board.events e, w where e.action = 'duplicate_claim_prevented' and e.at >= w.since),
                    'applications', (select count(*) from board.events e, w where e.action = 'duplicate_application_prevented' and e.at >= w.since)),
    'qa_returns', (select jsonb_build_object('count', count(*), 'items',
                    coalesce(jsonb_agg(jsonb_build_object('task', 'T-' || task_id, 'by', actor, 'to', to_status, 'at', at, 'reason', left(reason, 300)) order by at desc), '[]')) from qa),
    'useful_results', jsonb_build_object(
                    'tasks_done', (select coalesce(jsonb_object_agg(who, n), '{}') from (
                        select coalesce(t.owner, e.detail ->> 'owner', t.assignee, e.actor) who, count(*) n
                        from board.events e join board.tasks t on t.id = e.task_id, w
                        where e.action in ('status_changed', 'override') and e.detail ->> 'to' = 'done' and e.at >= w.since group by 1) d),
                    'applications_submitted', (select count(*) from board.job_decisions d, w where d.field = 'application_status' and d.new_value = 'submitted' and d.at >= w.since)
                                              + (select count(*) from board.job_decisions d, w where d.field = 'created' and d.new_value like 'submitted/%' and d.at >= w.since),
                    'files_saved', (select count(*) from board.events e, w where e.action = 'file_saved' and e.at >= w.since)),
    'lead_sourcing', (select jsonb_build_object('sessions', count(*), 'investigated', coalesce(sum(investigated), 0), 'cleared', coalesce(sum(cleared), 0),
                    'zero_clear_sessions', count(*) filter (where cleared = 0),
                    'rejection_reasons', (select coalesce(jsonb_object_agg(k, v), '{}') from (
                        select k, sum(v::int) v from board.sourcing_sessions s2, jsonb_each_text(s2.rejections) e(k, v), w
                        where s2.finished_at >= w.since group by k order by 2 desc limit 15) q),
                    'recent', (select coalesce(jsonb_agg(jsonb_build_object('task', 'T-' || task_id, 'agent', agent, 'investigated', investigated,
                                 'cleared', cleared, 'source', source, 'at', finished_at) order by finished_at desc), '[]')
                               from (select * from board.sourcing_sessions order by finished_at desc limit 10) r))
                  from board.sourcing_sessions s, w where s.finished_at >= w.since))
$$;

-- ---------------------------------------------------------------- entry points (wrap the 0024 layer)
alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_met;
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_met;
revoke execute on function board._agent_met(text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function board._owner_met(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_agent(p_key text, p_action text, p_args jsonb default '{}', p_via text default 'api')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'api'), 200);
  a   board.agents;
  r   jsonb;
  t   board.tasks;
  tid bigint;
begin
  case act
  when 'metrics' then
    a := board._agent(p_key);
    return board._metrics(coalesce(nullif(p ->> 'days', '')::int, 7));
  when 'update', 'update_task' then
    -- Sourcing sessions may report their own counts on the finishing update.
    if p ? 'leads_cleared' or p ? 'leads_investigated' or p ? 'rejection_reasons' or p ? 'search_methods' then
      perform set_config('board.sourcing_report', jsonb_strip_nulls(jsonb_build_object('leads_investigated', p -> 'leads_investigated',
        'leads_cleared', p -> 'leads_cleared', 'rejection_reasons', p -> 'rejection_reasons', 'search_methods', p -> 'search_methods'))::text, true);
    end if;
    r := board._agent_met(p_key, p_action, p - 'leads_investigated' - 'leads_cleared' - 'rejection_reasons' - 'search_methods', via);
    perform set_config('board.sourcing_report', '', true);
    return r;
  when 'claim', 'claim_task' then
    a := board._agent(p_key);
    tid := board._task_id(p);
    select * into t from board.tasks where id = tid;
    -- Claiming something already in progress (by you or anyone) is a duplicate claim: refuse it calmly and count it.
    if found and t.status = 'in_progress' then
      perform board._log(a.id, via, t.project_id, t.id, 'duplicate_claim_prevented', jsonb_build_object('holder', t.owner));
      return jsonb_build_object('claimed', false, 'duplicate_prevented', true, 'task', board._tj(t),
        'message', case when t.owner = a.id then format('You already hold T-%s. Continue it; no second claim was made.', t.id)
                        else format('T-%s is already in progress with %s. No second claim was made; pick another task.', t.id, t.owner) end);
    end if;
    return board._agent_met(p_key, p_action, p, via);
  when 'check_job' then
    r := board._agent_met(p_key, p_action, p, via);
    if (r ->> 'on_record')::boolean and r -> 'job' ->> 'application_status' in ('pending', 'submitted') then
      a := board._agent(p_key);
      perform board._log(a.id, via, (r -> 'job' ->> 'project_id')::bigint, null, 'duplicate_application_prevented',
        jsonb_build_object('job', r -> 'job' ->> 'ref', 'status', r -> 'job' ->> 'application_status'));
    end if;
    return r;
  else
    return board._agent_met(p_key, p_action, p, via);
  end case;
end $$;

create function public.board_owner(p_token text, p_action text, p_args jsonb default '{}', p_via text default 'dashboard')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'dashboard'), 200);
begin
  case act
  when 'metrics' then
    perform board._owner(p_token);
    return board._metrics(coalesce(nullif(p ->> 'days', '')::int, 7));
  when 'set_routine_kind' then
    perform board._owner(p_token);
    update board.routines set kind = lower(p ->> 'kind'), updated_at = now()
    where id = nullif(regexp_replace(coalesce(p ->> 'id', ''), '\D', '', 'g'), '')::bigint;
    return jsonb_build_object('ok', true);
  else
    return board._owner_met(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
