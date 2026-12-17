\set QUIET on
update board.agents set wake_trigger_id = 'trig_test_a', key_hash = board._hash('ab_agent-a_test_key_000000000000') where id = 'agent-a';
update board.agents set key_hash = board._hash('ab_agent-b_test_key_000000000000') where id = 'agent-b';
-- Start clean: agent-a holds nothing and is not mid-turn (earlier test files may have left it clocked in).
update board.tasks set status = 'ready', owner = null where owner = 'agent-a' and status = 'in_progress';
select public.board_agent('ab_agent-a_test_key_000000000000', 'clock_out', '{"summary":"test reset"}', 'test') \g /dev/null
do $$
declare r jsonb; tid bigint; ok boolean := true; n int; d jsonb; a board.agents;
begin
  raise notice 'agent-a mid-turn before test: %', board._in_turn('agent-a');
  r := board._create_task('fernando','test','{"project":"tproj","title":"Draft the weekly summary","role_tag":"worker","status":"ready","assignee":"agent-a"}', true);
  tid := (r->>'id')::bigint;
  for i in 1..5 loop
    r := board._update_task('fernando','test', jsonb_build_object('id', tid, 'priority', 1 + (i % 3), 'description', 'edit ' || i, 'status', 'ready', 'assignee', 'agent-a'), true);
  end loop;
  select count(*) into n from board.wake_requests where task_id = tid;
  raise notice 'wake requests after create + 5 updates of the same Ready task: %', n;
  if n <> 1 then ok := false; end if;
  d := board._wakes_due();
  raise notice 'due: % (%)', jsonb_array_length(d), d->0->>'text';
  r := board._wake_sent('test', jsonb_build_object('id', d->0->>'id'));
  raise notice 'first fire: %', r->>'fire';
  r := board._wake_sent('test', jsonb_build_object('id', d->0->>'id'));
  raise notice 'second fire of the same request: % ; due now: %', r->>'fire', jsonb_array_length(board._wakes_due());
  if (r->>'fire')::boolean or jsonb_array_length(board._wakes_due()) <> 0 then ok := false; end if;

  -- The woken agent claims; a second agent and a second claim by the same agent are both refused.
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'claim', jsonb_build_object('id', tid), 'test');
  raise notice 'agent-a claim: %', r->>'claimed';
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'claim', jsonb_build_object('id', tid), 'test');
  raise notice 'agent-a claims again: claimed=% (%)', r->>'claimed', r->>'message';
  r := public.board_agent('ab_agent-b_test_key_000000000000', 'claim', jsonb_build_object('id', tid), 'test');
  raise notice 'agent-b claims it: claimed=% (%)', r->>'claimed', r->>'message';
  raise notice 'owners of the task: %, request status: %', (select owner from board.tasks where id = tid), (select status from board.wake_requests where task_id = tid);
  if (select count(*) from board.tasks where id = tid and owner = 'agent-a' and status = 'in_progress') <> 1 then ok := false; end if;

  -- Another Ready task while agent-a is busy: queued, not fired (no overlapping runs).
  r := board._create_task('fernando','test','{"project":"tproj","title":"Second job","role_tag":"worker","status":"ready","assignee":"agent-a"}', true);
  raise notice 'while busy: pending=% due=%', (select count(*) from board.wake_requests where status='pending'), jsonb_array_length(board._wakes_due());
  if jsonb_array_length(board._wakes_due()) <> 0 then ok := false; end if;
  raise notice 'ACCEPTANCE 6 (repeated updates to one Ready task: one wake, no duplicate starts or concurrent claims): %', case when ok then 'PASS' else 'FAIL' end;
end $$;
