-- Suggestion box (Fernando, Dec 16): any agent, now or later, can propose improvements to the
-- Company Floor itself (functionality, efficiency, design/interface, code). Each suggestion has a
-- title, a plain-language description of the effect, a category and an urgency. Only Fernando
-- decides: approved, rejected or implemented. An approved suggestion becomes an ordinary board task
-- in one step, and is marked implemented by itself when that task is done.

create table board.suggestions (
  id             bigserial primary key,
  title          text not null check (length(title) between 1 and 200),
  description    text not null default '' check (length(description) <= 4000),
  category       text not null check (category in ('functionality', 'efficiency', 'design', 'code')),
  urgency        text not null check (urgency in ('high', 'medium', 'low')),
  status         text not null default 'new' check (status in ('new', 'approved', 'rejected', 'implemented')),
  author         text not null,
  source         text not null default '',
  decision_note  text not null default '',
  decided_at     timestamptz,
  task_id        bigint references board.tasks (id),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create index suggestions_status_idx on board.suggestions (status, urgency);
alter table board.suggestions enable row level security;

-- Accepts English or Spanish words, so agents and Fernando can write either.
create function board._sug_category(p text) returns text language sql immutable set search_path = '' as $$
  select case
    when x in ('functionality', 'function', 'feature', 'funcionalidad', 'funcion', 'función') then 'functionality'
    when x in ('efficiency', 'performance', 'reliability', 'eficiencia', 'rendimiento') then 'efficiency'
    when x in ('design', 'ui', 'ux', 'interface', 'design/interface', 'diseño', 'diseno', 'interfaz', 'diseño/interfaz') then 'design'
    when x in ('code', 'codigo', 'código') then 'code'
  end from (select lower(trim(coalesce(p, ''))) x) s
$$;
create function board._sug_urgency(p text) returns text language sql immutable set search_path = '' as $$
  select case
    when x in ('high', 'urgent', 'alta', 'urgente', '3', '***') then 'high'
    when x in ('medium', 'normal', 'media', '2', '**', '') then 'medium'
    when x in ('low', 'baja', 'later', '1', '*') then 'low'
  end from (select lower(trim(coalesce(p, ''))) x) s
$$;

create function board._suggestion_view(s board.suggestions) returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', s.id, 'ref', 'S-' || s.id, 'title', s.title, 'description', s.description,
    'category', s.category, 'urgency', s.urgency, 'status', s.status,
    'author', s.author, 'author_name', coalesce((select a.display_name from board.agents a where a.id = s.author),
                                               case when s.author = 'fernando' then 'Fernando' else s.author end),
    'source', s.source, 'decision_note', s.decision_note, 'decided_at', s.decided_at,
    'created_at', s.created_at, 'task_id', s.task_id,
    'task_ref', case when s.task_id is not null then 'T-' || s.task_id end,
    'task_status', (select t.status from board.tasks t where t.id = s.task_id))
$$;

-- New first, then approved, implemented, rejected; within each, high urgency first, oldest first.
create function board._list_suggestions(p jsonb) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(board._suggestion_view(s) order by
    case s.status when 'new' then 0 when 'approved' then 1 when 'implemented' then 2 else 3 end,
    case s.urgency when 'high' then 0 when 'medium' then 1 else 2 end,
    s.created_at, s.id), '[]'::jsonb)
  from board.suggestions s
  where nullif(p ->> 'status', '') is null or s.status = p ->> 'status'
$$;

create function board._suggest(p_actor text, p_via text, p jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare
  ttl text := trim(coalesce(p ->> 'title', ''));
  dsc text := trim(coalesce(p ->> 'description', p ->> 'body', ''));
  cat text := board._sug_category(p ->> 'category');
  urg text := board._sug_urgency(p ->> 'urgency');
  s   board.suggestions;
begin
  if ttl = '' then
    raise exception 'A suggestion needs a title.' using errcode = 'PT400';
  end if;
  if dsc = '' then
    raise exception 'Describe in plain words what the change would do (the effect, not code).' using errcode = 'PT400';
  end if;
  if cat is null then
    raise exception 'category must be functionality, efficiency, design or code.' using errcode = 'PT400';
  end if;
  if urg is null then
    raise exception 'urgency must be high, medium or low.' using errcode = 'PT400';
  end if;
  perform board._check_secrets(ttl || ' ' || dsc);
  insert into board.suggestions (title, description, category, urgency, author, source)
  values (left(ttl, 200), left(dsc, 4000), cat, urg, p_actor, left(coalesce(p ->> 'source', ''), 200))
  returning * into s;
  perform board._log(p_actor, p_via, null, null, 'suggestion_added', jsonb_build_object('id', s.id, 'title', s.title));
  return board._suggestion_view(s);
end $$;

create function board._decide_suggestion(p_via text, p jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare
  sid bigint := nullif(regexp_replace(coalesce(p ->> 'id', ''), '[^0-9]', '', 'g'), '')::bigint;
  st  text := lower(trim(coalesce(p ->> 'status', '')));
  s   board.suggestions;
  word text;
begin
  st := case st when 'aprobada' then 'approved' when 'rechazada' then 'rejected' when 'implementada' then 'implemented' else st end;
  if st not in ('new', 'approved', 'rejected', 'implemented') then
    raise exception 'status must be approved, rejected, implemented or new.' using errcode = 'PT400';
  end if;
  update board.suggestions set status = st, decision_note = left(coalesce(p ->> 'note', decision_note), 1000),
    decided_at = case when st = 'new' then null else now() end, updated_at = now()
  where id = sid returning * into s;
  if not found then
    raise exception 'Suggestion S-% not found.', sid using errcode = 'PT404';
  end if;
  perform board._log('fernando', p_via, null, null, 'suggestion_decided', jsonb_build_object('id', s.id, 'status', st));
  word := case st when 'approved' then 'approved' when 'rejected' then 'declined' when 'implemented' then 'marked as implemented' else 'reopened' end;
  if s.author <> 'fernando' and exists (select 1 from board.agents a where a.id = s.author) then
    perform board._system_msg(null, null, s.author,
      format('Fernando %s your suggestion S-%s "%s".%s', word, s.id, s.title,
             case when s.decision_note <> '' then ' Note: ' || s.decision_note else '' end));
  end if;
  return board._suggestion_view(s);
end $$;

-- When a task made from a suggestion is done, the suggestion is implemented.
create function board._suggestion_task_done() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.status = 'done' and old.status is distinct from 'done' then
    update board.suggestions set status = 'implemented', decided_at = coalesce(decided_at, now()), updated_at = now()
    where task_id = new.id and status = 'approved';
  end if;
  return new;
end $$;
create trigger suggestion_task_done after update of status on board.tasks
for each row execute function board._suggestion_task_done();

-- ---------- entry points: one more thin layer over the previous ones ----------

alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_sug;
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_sug;
revoke execute on function board._agent_sug(text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function board._owner_sug(text, text, jsonb, text) from public, anon, authenticated;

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
  when 'suggest', 'add_suggestion', 'submit_suggestion' then
    a := board._agent(p_key);
    return board._suggest(a.id, via, p);
  when 'list_suggestions' then
    a := board._agent(p_key);
    return jsonb_build_object('suggestions', board._list_suggestions(p));
  when 'briefing' then
    r := board._agent_sug(p_key, p_action, p, via);
    a := board._agent(p_key);
    return r || jsonb_build_object('suggestions', jsonb_build_object(
      'new_count', (select count(*) from board.suggestions where status = 'new'),
      'yours_decided', (select coalesce(jsonb_agg(board._suggestion_view(s) order by s.decided_at desc), '[]'::jsonb)
                        from board.suggestions s
                        where s.author = a.id and s.decided_at > now() - interval '14 days')));
  else
    return board._agent_sug(p_key, p_action, p, via);
  end case;
end $$;

create function public.board_owner(p_token text, p_action text, p_args jsonb default '{}', p_via text default 'dashboard')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act  text := lower(coalesce(p_action, ''));
  p    jsonb := coalesce(p_args, '{}'::jsonb);
  via  text := left(coalesce(p_via, 'dashboard'), 200);
  r    jsonb;
  s    board.suggestions;
  sid  bigint;
  t    jsonb;
begin
  case act
  when 'snapshot' then
    r := board._owner_sug(p_token, p_action, p, via);
    return r || jsonb_build_object('suggestions', board._list_suggestions('{}'::jsonb));
  when 'list_suggestions' then
    perform board._owner(p_token);
    return jsonb_build_object('suggestions', board._list_suggestions(p));
  when 'suggest' then
    perform board._owner(p_token);
    return board._suggest('fernando', via, p);
  when 'decide_suggestion' then
    perform board._owner(p_token);
    return board._decide_suggestion(via, p);
  when 'suggestion_to_task' then
    perform board._owner(p_token);
    sid := nullif(regexp_replace(coalesce(p ->> 'id', ''), '[^0-9]', '', 'g'), '')::bigint;
    select * into s from board.suggestions where id = sid for update;
    if not found then
      raise exception 'Suggestion S-% not found.', sid using errcode = 'PT404';
    end if;
    if s.status <> 'approved' then
      raise exception 'Only approved suggestions become tasks. Approve S-% first.', s.id using errcode = 'PT409';
    end if;
    if s.task_id is not null then
      raise exception 'S-% is already task T-%.', s.id, s.task_id using errcode = 'PT409';
    end if;
    if nullif(p ->> 'project', '') is null then
      raise exception 'Pick the project the task belongs to.' using errcode = 'PT400';
    end if;
    t := board._owner_sug(p_token, 'create_task', jsonb_strip_nulls(jsonb_build_object(
      'project', p ->> 'project',
      'title', left('Suggestion S-' || s.id || ': ' || s.title, 200),
      'description', s.description || E'\n\nFrom suggestion S-' || s.id || ' by ' || s.author
                     || ' (' || s.category || ', ' || s.urgency || ' urgency), approved by Fernando.'
                     || case when s.decision_note <> '' then E'\nFernando''s note: ' || s.decision_note else '' end,
      'priority', case s.urgency when 'high' then 1 when 'medium' then 2 else 3 end,
      'role_tag', 'any',
      'assignee', nullif(p ->> 'assignee', ''))), via);
    update board.suggestions set task_id = (t ->> 'id')::bigint, updated_at = now() where id = s.id returning * into s;
    perform board._log('fernando', via, null, s.task_id, 'suggestion_to_task', jsonb_build_object('id', s.id, 'task', s.task_id));
    return jsonb_build_object('suggestion', board._suggestion_view(s), 'task', t);
  else
    return board._owner_sug(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
