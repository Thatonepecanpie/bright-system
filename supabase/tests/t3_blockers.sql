\set QUIET on
-- agent-s supervises tproj
insert into board.agents (id, display_name, platform) values ('agent-s','Supervisor','test') on conflict do nothing;
update board.projects set supervisor = 'agent-s' where slug = 'tproj';
update board.agents set key_hash = board._hash('ab_agent-a_test_key_000000000000') where id = 'agent-a';
update board.agents set key_hash = board._hash('ab_agent-s_test_key_000000000000') where id = 'agent-s';
do $$
declare r jsonb; a board.agents; tid bigint; ok boolean := true; msgs0 int; msgs1 int; br jsonb; cid bigint; st text;
begin
  r := board._create_task('fernando','test','{"project":"tproj","title":"Submit Acme application","role_tag":"worker","status":"ready","assignee":"agent-a"}', true);
  tid := (r->>'id')::bigint;
  select * into a from board.agents where id = 'agent-a';
  r := board._claim(a, 'test', tid, 60);
  -- agent-a finds a conflict only Fernando can close
  r := board._flag_conflict(a, 'test', jsonb_build_object('task_id', tid, 'for', 'fernando',
        'about', 'Was Acme req 4411 already submitted?', 'source_a', 'tracker says submitted 11/30', 'source_b', 'email says pending'));
  cid := (r->>'id')::bigint;
  select status into st from board.tasks where id = tid;
  raise notice 'after Fernando-only conflict: task status=% blocker=%', st,
    (select jsonb_build_object('who', resolver, 'action', action_required) from board.blockers where task_id = tid and status='open');
  if st <> 'needs_fernando' then ok := false; end if;

  -- Routine check-ins: sweep, manager, routines, briefings, several times.
  select count(*) into msgs0 from board.messages where to_agent is distinct from 'fernando' and task_id = tid;
  for i in 1..3 loop
    perform board.sweep('system', true); perform board.manage('manager'); perform board.run_routines();
    br := public.board_agent('ab_agent-a_test_key_000000000000', 'briefing', '{}', 'test');
    if exists (select 1 from jsonb_array_elements(br->'next_tasks') e where (e->>'id')::bigint = tid) then ok := false; raise notice 'FAIL: task offered to agent-a'; end if;
    if br->'active_task' is not null and br->'active_task' <> 'null'::jsonb then ok := false; raise notice 'FAIL: agent still holds it'; end if;
    br := public.board_agent('ab_agent-s_test_key_000000000000', 'briefing', '{}', 'test');
    if exists (select 1 from jsonb_array_elements(br->'supervisor'->'blocked') e where (e->>'id')::bigint = tid) then ok := false; raise notice 'FAIL: in supervisor blocked list'; end if;
  end loop;
  select count(*) into msgs1 from board.messages where to_agent is distinct from 'fernando' and task_id = tid;
  raise notice 'messages to agents about the blocked task during 3 rounds of check-ins: % (new messages mentioning the task: %)', msgs1 - msgs0,
    (select count(*) from board.messages where to_agent is distinct from 'fernando' and task_id = tid and id > 0 and created_at > now() - interval '1 minute' and author = 'board' and body ilike '%retry%');
  raise notice 'agent-a waiting_on_others: %', (public.board_agent('ab_agent-a_test_key_000000000000', 'briefing', '{}', 'test') -> 'waiting_on_others' -> 0 ->> 'action_required');
  if msgs1 <> msgs0 then ok := false; end if;

  -- agent-a may not resolve it, and re-reporting the same blocker sends nothing new.
  begin r := board._resolve_blocker('agent-a', 'test', jsonb_build_object('id', (select id from board.blockers where task_id = tid and status='open'), 'resolution', 'I checked again'), false);
    ok := false; raise notice 'FAIL: agent resolved Fernando blocker';
  exception when others then raise notice 'agent-a resolve refused: %', sqlerrm; end;
  select count(*) into msgs0 from board.messages;
  r := board._set_blocker('agent-a', 'test', tid, jsonb_build_object('blocker', 'Conflict #' || cid || ': Was Acme req 4411 already submitted?', 'who_can_resolve', 'fernando', 'action_required', format('Decide conflict #%s (which source is right)', cid)));
  raise notice 're-report: new=% times=% notice=% | new messages=%', r->>'new', r->>'times_reported', r->>'notice', (select count(*) from board.messages) - msgs0;
  if (r->>'new')::boolean or (select count(*) from board.messages) <> msgs0 or (select count(*) from board.blockers where task_id = tid) <> 1 then ok := false; end if;
  raise notice 'decision queue: %', (select jsonb_agg(jsonb_build_object('kind', x->>'kind', 'task', x->>'task', 'action', x->>'action_required', 'resumes', x->'resumes'->>'task')) from jsonb_array_elements(board._decision_queue()) x);

  -- Fernando decides: blocker resolved, task Ready for its assignee again.
  r := board._resolve_conflict('fernando', 'test', jsonb_build_object('id', cid, 'resolution', 'Email is right: req 4411 is pending; do not resubmit.'), true);
  select status into st from board.tasks where id = tid;
  raise notice 'after Fernando decides: task=% blocker=% queue size=%', st, (select status from board.blockers where task_id = tid), jsonb_array_length(board._decision_queue());
  if st <> 'ready' or exists (select 1 from board.blockers where task_id = tid and status = 'open') then ok := false; end if;

  -- Supervisor-resolvable blocker with independent work, via the agent API.
  r := board._claim(a, 'test', tid, 60);
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'update', jsonb_build_object('id', tid, 'handoff_note', 'need a cover letter template',
        'blocker', 'No approved cover letter template', 'who_can_resolve', 'supervisor', 'action_required', 'Approve a template', 'independent_work', 'Fill in the form fields'), 'test');
  raise notice 'supervisor blocker: status=% who=% independent=%', r->>'status', r->'blocker'->>'who_can_resolve', r->'blocker'->>'independent_work';
  r := public.board_agent('ab_agent-s_test_key_000000000000', 'resolve_blocker', jsonb_build_object('id', r->'blocker'->>'id', 'resolution', 'Template approved in files/cover.md'), 'test');
  raise notice 'supervisor resolved: task=%', r->>'task_status';
  if r->>'task_status' <> 'ready' then ok := false; end if;

  raise notice 'ACCEPTANCE 3 (after "only Fernando can close this conflict", check-ins do not tell agents to retry): %', case when ok then 'PASS' else 'FAIL' end;
end $$;
