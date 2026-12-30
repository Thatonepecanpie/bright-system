-- Observers: an agent on a project with role 'observer' sees that project's memory and files
-- (like any team member) but the Floor Manager never routes work to it. Added for Fernando's
-- Claude chats (agent claude-chat, Dec 15), which join every project as observers so the shared
-- memory is complete for them. Same function as 0006, with the extra candidate filter.

create or replace function board._route(p_task bigint, p_actor text, p_via text, p_exclude text default null)
returns jsonb language plpgsql set search_path = '' as $$
declare
  t    board.tasks;
  best jsonb;
  prev text;
  why  text;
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
      -- Observers read a project's memory and files but are never handed work (Dec 15):
      -- skip an agent that observes this project, or whose only roles anywhere are observer.
      and not exists (select 1 from board.assignments s
                      where s.agent_id = a.id and s.project_id = t.project_id and s.role = 'observer')
      and (not exists (select 1 from board.assignments s where s.agent_id = a.id)
           or exists (select 1 from board.assignments s where s.agent_id = a.id and s.role <> 'observer'))) x
  order by (s ->> 'score')::numeric desc, s ->> 'agent'
  limit 1;
  if best is null then
    return jsonb_build_object('routed', false, 'message', 'No active agent to route to.');
  end if;

  prev := t.assignee;
  why := (select string_agg(x, ', ') from jsonb_array_elements_text(best -> 'why') x);
  update board.tasks set
    assignee = best ->> 'agent',
    skills = case when cardinality(skills) = 0 then board._infer_skills(title || ' ' || description) else skills end,
    route_reason = left(format('Floor Manager picked %s: %s.', best ->> 'agent', why), 500),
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
