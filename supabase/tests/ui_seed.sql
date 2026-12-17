\set QUIET on
insert into board.owner_tokens (label, token_hash, token_hint) values ('local test', board._hash('owner_local_test_token_0000000000'), 'owner_');
update board.tasks set status = 'ready', owner = null where status = 'in_progress';
do $$
declare r jsonb; a board.agents; t1 bigint; t2 bigint;
begin
  r := board._create_task('fernando','seed','{"project":"job-search","title":"Submit Northwind Ops Coordinator (req NW-551)","role_tag":"worker","status":"ready","assignee":"agent-a"}', true); t1 := (r->>'id')::bigint;
  select * into a from board.agents where id = 'agent-a';
  perform board._claim(a, 'seed', t1, 60);
  perform board._set_blocker('agent-a','seed', t1, '{"blocker":"The posting asks for a salary expectation and no range was ever agreed","who_can_resolve":"fernando","action_required":"Give the salary range to enter on the Northwind form","independent_work":"Fill in every other field and save the draft"}');
  r := board._create_task('fernando','seed','{"project":"tproj","title":"Write the weekly floor summary","role_tag":"worker","status":"ready","assignee":"agent-b"}', true); t2 := (r->>'id')::bigint;
  select * into a from board.agents where id = 'agent-b';
  perform board._claim(a, 'seed', t2, 90);
  perform board._update_task('agent-b','seed', jsonb_build_object('id', t2, 'next_action', 'Collect metrics from the last 7 days', 'handoff_note', 'Drafted intro'), false);
end $$;
