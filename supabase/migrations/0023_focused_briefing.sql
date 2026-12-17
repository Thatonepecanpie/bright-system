-- Focused briefing (spec item 1).
-- Default order:
--   1. Fernando's open questions / instructions to this agent (stay until answered)
--   2. Active task (lease, next action)
--   3. Ready tasks assigned to the agent
--   4. Other Ready tasks it may claim
--   5. Messages and decisions since its previous successful briefing (never repeated as new)
--   6. Rules for the projects of the work in front of it, with memory ids
--   7. A short context summary and links
-- No full project descriptions, unrelated rules or the API manual by default. {"detail":"full"} (or
-- GET /briefing?detail=full) returns everything the old briefing had, plus these sections.

alter table board.agents add column if not exists last_briefing_at timestamptz;
alter table board.messages add column if not exists reply_to bigint references board.messages (id);
create index if not exists messages_reply_to on board.messages (reply_to) where reply_to is not null;
create index if not exists messages_fernando_to on board.messages (to_agent, id) where author = 'fernando';

-- Fernando messages addressed to p_agent that still wait for it: no reply_to answer from it, and no later
-- message from it to Fernando on the same task (or at all, when Fernando's message had no task).
create function board._fernando_open(p_agent text) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'at', m.created_at, 'kind', m.kind,
           'task', case when m.task_id is not null then 'T-' || m.task_id end,
           'project', (select slug from board.projects where id = m.project_id), 'body', m.body) order by m.id), '[]')
  from board.messages m
  where m.author = 'fernando' and m.to_agent = p_agent and m.created_at > now() - interval '21 days'
    and not exists (select 1 from board.messages r where r.author = p_agent and r.id > m.id
                    and (r.reply_to = m.id
                         or (r.reply_to is null and r.to_agent = 'fernando'
                             and (m.task_id is null or r.task_id is not distinct from m.task_id))))
$$;

-- Rules and decisions in force for a set of projects (plus board-wide rules), newest first.
create function board._rules_for(p_projects bigint[]) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'project', coalesce(p.slug, 'all projects'), 'kind', m.kind,
           'title', m.title, 'body', m.body) order by (m.project_id is null), m.kind desc, m.id desc), '[]')
  from board.memory m left join board.projects p on p.id = m.project_id
  where m.superseded_by is null and m.kind in ('rule', 'decision')
    and (m.project_id = any (p_projects) or (m.project_id is null and m.kind = 'rule'))
$$;

-- A task as a short card: enough to choose and claim it; get_task gives the rest.
create function board._task_card(e jsonb, p_desc int) returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object('id', e -> 'id', 'ref', e -> 'ref', 'title', e -> 'title', 'project', e -> 'project',
    'project_id', e -> 'project_id', 'status', e -> 'status', 'priority', e -> 'priority', 'due_date', e -> 'due_date',
    'assigned_to_you', e -> 'assigned_to_you', 'assignee', e -> 'assignee', 'owner', e -> 'owner', 'role_tag', e -> 'role_tag',
    'requires', nullif(e -> 'requires', '[]'), 'flags', nullif(e -> 'flags', '[]'), 'human_gate', e -> 'human_gate',
    'lease_expires_at', e -> 'lease_expires_at', 'next_action', nullif(e ->> 'next_action', ''),
    'handoff_note', nullif(e ->> 'handoff_note', ''), 'route_reason', case when (e ->> 'assigned_to_you')::boolean then e -> 'route_reason' end,
    'depends_on_open', nullif(e -> 'depends_on_open', '[]'),
    'description', nullif(case when length(e ->> 'description') > p_desc then left(e ->> 'description', p_desc) || '…' else e ->> 'description' end, '')))
$$;

create function board._focus_briefing(a board.agents, fb jsonb, prev timestamptz, detail text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  active   jsonb := fb -> 'active_task';
  nexts    jsonb := coalesce(fb -> 'next_tasks', '[]');
  mine     jsonb;
  others   jsonb;
  fopen    jsonb := board._fernando_open(a.id);
  focus    bigint[];
  projs    bigint[];
  msgs     jsonb;
  decs     jsonb;
  move     text;
begin
  select coalesce(jsonb_agg(board._task_card(e, 600)), '[]') into mine   from jsonb_array_elements(nexts) e where (e ->> 'assigned_to_you')::boolean;
  select coalesce(jsonb_agg(board._task_card(e, 200)), '[]') into others from jsonb_array_elements(nexts) e where not coalesce((e ->> 'assigned_to_you')::boolean, false);

  -- Projects the agent is on, and the ones in focus (active task first, else its Ready tasks, else Fernando's asks).
  select coalesce(array_agg(distinct p.id), '{}') into projs from board.projects p
  where p.status = 'active' and (p.supervisor = a.id or exists (select 1 from board.assignments s where s.project_id = p.id and s.agent_id = a.id));
  if active is not null and active <> 'null'::jsonb then
    focus := array[(active ->> 'project_id')::bigint];
  else
    select coalesce(array_agg(distinct (e ->> 'project_id')::bigint), '{}') into focus
    from jsonb_array_elements(case when jsonb_array_length(mine) > 0 then mine else nexts end) e;
    if cardinality(focus) = 0 then
      select coalesce(array_agg(distinct p.id), '{}') into focus from jsonb_array_elements(fopen) f join board.projects p on p.slug = f ->> 'project';
    end if;
  end if;

  -- New messages: what the inner briefing just delivered (its cursor moved past them), minus Fernando's open
  -- asks (already at the top) so nothing appears twice.
  select coalesce(jsonb_agg(e), '[]') into msgs from jsonb_array_elements(coalesce(fb -> 'messages', '[]')) e
  where not exists (select 1 from jsonb_array_elements(fopen) f where f ->> 'id' = e ->> 'id');
  -- Decisions recorded since the previous briefing, on the agent's projects.
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'project', coalesce(p.slug, 'all projects'), 'kind', m.kind, 'title', m.title,
           'body', m.body, 'by', m.author) order by m.id), '[]') into decs
  from board.memory m left join board.projects p on p.id = m.project_id
  where m.superseded_by is null and m.created_at > coalesce(prev, now() - interval '1 day')
    and (m.project_id is null or m.project_id = any (focus));

  move := fb ->> 'your_move';
  if jsonb_array_length(fopen) > 0 then
    move := format('First answer Fernando (%s open: reply with POST /messages {"to":"fernando","reply_to":<id>,"kind":"answer","body":"..."}). Then: %s',
                   jsonb_array_length(fopen), move);
  end if;

  return jsonb_build_object(
    'mode', 'focused',
    'board_time', fb -> 'board_time',
    'you', fb -> 'you',
    'previous_briefing', prev,
    'your_move', move,
    'fernando_open', fopen,
    'active_task', active,
    'assigned_ready', mine,
    'other_ready', others,
    'new_messages', msgs,
    'more_unread_messages', coalesce(fb -> 'more_unread_messages', '0'),
    'new_decisions', decs,
    'rules', board._rules_for(focus),
    'rules_scope', (select coalesce(jsonb_agg(slug order by slug), '[]') from board.projects where id = any (focus)),
    'house_rules', fb -> 'house_rules',
    'waiting_on_others', coalesce(fb -> 'waiting_on_others', '[]'),
    'supervisor', fb -> 'supervisor',
    'context', jsonb_build_object(
      'projects', (select coalesce(jsonb_agg(jsonb_build_object('project', x ->> 'project', 'name', x ->> 'project_name', 'role', x ->> 'role',
                     'supervisor', x ->> 'supervisor', 'you_are_supervisor', x -> 'you_are_supervisor') order by x ->> 'project'), '[]')
                   from jsonb_array_elements(coalesce(fb -> 'assignments', '[]')) x),
      'credentials_granted', (select coalesce(jsonb_agg(c ->> 'name'), '[]') from jsonb_array_elements(coalesce(fb -> 'credentials_granted', '[]')) c),
      'suggestions_waiting', fb -> 'suggestions' -> 'new_count',
      'schedule', fb -> 'schedule'),
    'full_detail', 'Role cards, project scopes, all memory, files, routines and the API manual: briefing with {"detail":"full"} (GET /briefing?detail=full).');
end $$;

-- ---------------------------------------------------------------- entry points (wrap the 0022 layer)
alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_fb;
revoke execute on function board._agent_fb(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_agent(p_key text, p_action text, p_args jsonb default '{}', p_via text default 'api')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act  text := lower(coalesce(p_action, ''));
  p    jsonb := coalesce(p_args, '{}'::jsonb);
  via  text := left(coalesce(p_via, 'api'), 200);
  a    board.agents;
  r    jsonb;
  prev timestamptz;
  rid  bigint;
begin
  case act
  when 'briefing' then
    a := board._agent(p_key);
    prev := a.last_briefing_at;
    r := board._agent_fb(p_key, p_action, p - 'detail', via);
    update board.agents set last_briefing_at = now() where id = a.id;
    if lower(coalesce(p ->> 'detail', '')) = 'full' then
      return r || jsonb_build_object('mode', 'full', 'fernando_open', board._fernando_open(a.id));
    end if;
    return board._focus_briefing(a, r, prev, 'focused');
  when 'post_message', 'message' then
    r := board._agent_fb(p_key, p_action, p - 'reply_to', via);
    rid := nullif(regexp_replace(coalesce(p ->> 'reply_to', ''), '\D', '', 'g'), '')::bigint;
    if rid is not null and r ? 'id' then
      a := board._agent(p_key);
      if not exists (select 1 from board.messages where id = rid and (to_agent = a.id or to_agent is null)) then
        raise exception 'reply_to #% is not a message to you.', rid using errcode = 'PT400';
      end if;
      update board.messages set reply_to = rid where id = (r ->> 'id')::bigint and author = a.id;
      r := r || jsonb_build_object('reply_to', rid);
    end if;
    return r;
  else
    return board._agent_fb(p_key, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
