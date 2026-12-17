\set QUIET on
-- Start clean: earlier test files may leave agent-a holding a task.
update board.tasks set status = 'ready', owner = null where owner in ('agent-a','agent-b') and status = 'in_progress';
insert into board.projects (slug, name) values ('job-search','Job search') on conflict do nothing;
insert into board.agents (id, display_name, platform) values ('agent-s','Supervisor','test') on conflict do nothing;
update board.projects set supervisor = 'agent-s' where slug = 'job-search';
insert into board.assignments (project_id, agent_id, role) select p.id, x, 'worker' from board.projects p, unnest(array['agent-a','agent-b']) x where p.slug = 'job-search' on conflict do nothing;
update board.agents set key_hash = board._hash('ab_agent-a_test_key_000000000000') where id = 'agent-a';
do $$
declare k text := 'ab_agent-a_test_key_000000000000'; r jsonb; rid bigint; tid bigint; reviews int; ok boolean := true; m jsonb;
begin
  r := board._save_routine('fernando','test','{"project":"job-search","title":"Fresh leads for Muse","every":"once a day","assignee":"agent-a","role_tag":"worker","description":"Find up to 10 verified leads."}', true);
  rid := (r->>'id')::bigint;
  raise notice 'routine kind: %', (select kind from board.routines where id = rid);
  for i in 1..4 loop
    update board.routines set next_at = now() - interval '1 minute' where id = rid;
    perform board.run_routines(rid);
    select last_task_id into tid from board.routines where id = rid;
    r := public.board_agent(k, 'claim', jsonb_build_object('id', tid), 'test');
    if i = 1 then
      r := public.board_agent(k, 'claim', jsonb_build_object('id', tid), 'test');
      raise notice 'second claim of the same task: claimed=% duplicate_prevented=% | %', r->>'claimed', r->>'duplicate_prevented', r->>'message';
    end if;
    r := public.board_agent(k, 'update', jsonb_build_object('id', tid, 'status', 'done', 'handoff_note', 'session ' || i, 'evidence', 'leads/2026-12-1' || i || '.md',
          'leads_investigated', 6, 'leads_cleared', 0, 'search_methods', 'Indeed connector: "operations coordinator" within 30 mi of 77339; Greenhouse board sweep', 'rejection_reasons', '{"1-yr minimum not met": 4, "hybrid outside 30 miles": 2}'::jsonb), 'test');
    r := board._update_task('agent-s','test', jsonb_build_object('id', tid, 'status', 'done', 'note', 'QA pass'), false);  -- Supervisor QA passes
    select count(*) into reviews from board.tasks where 'sourcing_review' = any (flags);
    raise notice 'after session %: task % status=%, sessions recorded=%, review tasks=%', i, tid, r->>'status', (select count(*) from board.sourcing_sessions), reviews;
    if i < 3 and reviews <> 0 then ok := false; end if;
    if i >= 3 and reviews <> 1 then ok := false; end if;
  end loop;
  raise notice 'review task: %', (select jsonb_build_object('title', title, 'assignee', assignee, 'role', role_tag) from board.tasks where 'sourcing_review' = any (flags));
  raise notice 'review lists search methods: %', (select description like '%Search methods used:%Indeed connector%' from board.tasks where 'sourcing_review' = any (flags));
  raise notice 'review text says do not loosen rules: %', (select description like '%Do NOT loosen any eligibility rule%' and description like '%never count or invent a lead%' from board.tasks where 'sourcing_review' = any (flags));
  raise notice 'ACCEPTANCE 8 (one Supervisor review after 3 zero-clear sessions, no duplicates, rules untouched): %', case when ok then 'PASS' else 'FAIL' end;

  r := board._record_job('agent-b','test','{"employer":"Acme","req_id":"A9","application_status":"submitted"}', false);
  r := public.board_agent(k, 'check_job', '{"employer":"Acme","req_id":"A9"}', 'test');
  m := board._metrics(7);
  raise notice 'metrics.check_ins=%', m->'check_ins';
  raise notice 'metrics.ready_to_claim=%', m->'ready_to_claim';
  raise notice 'metrics.duplicates_prevented=%', m->'duplicates_prevented';
  raise notice 'metrics.qa_returns=%', m->'qa_returns'->'count';
  raise notice 'metrics.useful_results=%', m->'useful_results';
  raise notice 'metrics.lead_sourcing=% investigated, % cleared, % zero-clear sessions, reasons %', m->'lead_sourcing'->'investigated', m->'lead_sourcing'->'cleared', m->'lead_sourcing'->'zero_clear_sessions', m->'lead_sourcing'->'rejection_reasons';
  raise notice 'metrics.repeated_blocker_reports=%', m->'repeated_blocker_reports'->'repeats';
end $$;
do $$
declare r jsonb;
begin
  update board.agents set key_hash = board._hash('ab_agent-b_test_key_000000000000') where id = 'agent-b';
  r := public.board_agent('ab_agent-b_test_key_000000000000', 'briefing', '{}', 'test');
  r := public.board_agent('ab_agent-b_test_key_000000000000', 'clock_out', '{"summary":"nothing to do"}', 'test');
  raise notice 'empty check-in counted: %', board._metrics(7)->'check_ins';
end $$;
