\set QUIET on
insert into board.agents (id, display_name, platform) values ('agent-img','Image agent','test') on conflict do nothing;
do $$
declare r jsonb; t board.tasks; a board.agents; tid bigint; ok boolean := true; n int; m int; err text;
begin
  -- Image agent has Higgsfield verified and permitted by Fernando; agent-a only reports it.
  r := board._set_capability('fernando','test','{"agent":"agent-img","capability":"higgsfield","permitted":true,"evidence":"generated a test image"}', true);
  raise notice 'agent-img higgsfield usable=%', r->>'usable';
  r := board._set_capability('agent-a','test','{"capability":"higgsfield","evidence":"I think I can"}', false);
  raise notice 'agent-a self-report: status=% usable=%', r->>'status', r->>'usable';
  begin r := board._set_capability('agent-a','test','{"capability":"higgsfield","status":"verified","evidence":"trust me, it works"}', false); raise notice 'self-verify: FAIL (allowed)'; ok := false;
  exception when others then raise notice 'self-verify refused: %', sqlerrm; end;
  begin r := board._set_capability('agent-a','test','{"capability":"higgsfield","permitted":true}', false); raise notice 'agent self-permit: FAIL (allowed)'; ok := false;
  exception when others then raise notice 'agent self-permit refused: %', sqlerrm; end;

  -- 1. Assigning a Higgsfield task to agent-a directly is refused.
  begin
    r := board._create_task('fernando','test','{"project":"tproj","title":"Generate the XGlide post images with Higgsfield","role_tag":"worker","status":"ready","assignee":"agent-a"}', true);
    raise notice 'direct assign to agent-a: FAIL (allowed)'; ok := false;
  exception when others then raise notice 'direct assign to agent-a refused: %', sqlerrm; end;

  -- 2. Without an assignee, the requirement is inferred and routing skips agent-a and agent-b.
  r := board._create_task('fernando','test','{"project":"tproj","title":"Generate the XGlide post images with Higgsfield","role_tag":"worker","status":"ready"}', true);
  tid := (r->>'id')::bigint;
  select * into t from board.tasks where id = tid;
  raise notice 'inferred requires=%  has_worker(role holders lack it)=%', t.requires, board._has_worker(t);
  r := board.manage('manager');
  select * into t from board.tasks where id = tid;
  raise notice 'after manage: assignee=% reason=%', t.assignee, t.route_reason;
  if t.assignee is distinct from 'agent-img' then ok := false; end if;
  -- agent-a cannot claim it either way.
  select * into a from board.agents where id = 'agent-a';
  begin r := board._claim(a, 'test', tid, 60); raise notice 'agent-a claim: FAIL (allowed)'; ok := false;
  exception when others then raise notice 'agent-a claim refused: %', sqlerrm; end;

  -- 3. Fernando withdraws permission: task leaves agent-img, then waits with a clear reason, without ping-pong.
  r := board._set_capability('fernando','test','{"agent":"agent-img","capability":"higgsfield","permitted":false}', true);
  select * into t from board.tasks where id = tid;
  raise notice 'after permission withdrawn: assignee=%', t.assignee;
  r := board.manage('manager');
  select count(*) into n from board.events where task_id = tid and action = 'awaiting_capability';
  select count(*) into m from board.messages where task_id = tid;
  r := board.manage('manager'); r := board.manage('manager');
  select * into t from board.tasks where id = tid;
  raise notice 'waiting: flags=% assignee=% reason=%', t.flags, t.assignee, t.route_reason;
  raise notice 'no ping-pong: awaiting events % -> %, messages % -> %, route_count=%', n,
    (select count(*) from board.events where task_id = tid and action = 'awaiting_capability'), m,
    (select count(*) from board.messages where task_id = tid), t.route_count;
  if t.assignee is not null or not ('awaiting_capability' = any (t.flags))
     or (select count(*) from board.events where task_id = tid and action = 'awaiting_capability') <> n
     or (select count(*) from board.messages where task_id = tid) <> m then ok := false; end if;

  -- 4. Permission restored: the flag clears and the next run routes it again.
  r := board._set_capability('fernando','test','{"agent":"agent-img","capability":"higgsfield","permitted":true}', true);
  r := board.manage('manager');
  select * into t from board.tasks where id = tid;
  raise notice 'after permission restored: assignee=% flags=%', t.assignee, t.flags;
  if t.assignee is distinct from 'agent-img' or 'awaiting_capability' = any (t.flags) then ok := false; end if;

  -- 5. Writing the prompts is not image generation.
  r := board._create_task('fernando','test','{"project":"tproj","title":"Write prompts for the images to generate with Higgsfield","role_tag":"worker","status":"ready"}', true);
  raise notice 'prompt-writing task requires=% (expect {})', (select requires from board.tasks where id = (r->>'id')::bigint);
  if (select cardinality(requires) from board.tasks where id = (r->>'id')::bigint) <> 0 then ok := false; end if;

  raise notice 'ACCEPTANCE 2 (Higgsfield task never goes to an agent without verified, permitted Higgsfield): %', case when ok then 'PASS' else 'FAIL' end;
end $$;
-- Entry point: explicit requires through the public agent API; unassigned claim refused too.
update board.agents set key_hash = board._hash('ab_agent-a_test_key_000000000000') where id = 'agent-a';
do $$
declare r jsonb; t board.tasks; a board.agents;
begin
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'create_task', '{"project":"tproj","title":"Make the launch visuals","role_tag":"worker","status":"ready","requires":["higgsfield"]}', 'test');
  select * into t from board.tasks where id = coalesce((r->>'id')::bigint, (r->'task'->>'id')::bigint);
  raise notice 'API create with explicit requires: requires=% assignee=%', t.requires, t.assignee;
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'create_task', '{"project":"tproj","title":"Generate images for the blog","role_tag":"worker","status":"ready","requires":[]}', 'test');
  raise notice 'API create with explicit [] overrides inference: requires=%', (select requires from board.tasks where id = coalesce((r->>'id')::bigint, (r->'task'->>'id')::bigint));
  update board.tasks set status = 'ready', assignee = null where id = t.id;
  -- an unassigned higgsfield task: agent-a still cannot claim it
  update board.agent_capabilities set permitted = false where agent_id = 'agent-img';
  select * into a from board.agents where id = 'agent-a';
  begin r := board._claim(a, 'test', t.id, 60); raise notice 'unassigned claim by agent-a: FAIL (allowed)';
  exception when others then raise notice 'unassigned claim by agent-a refused: %', sqlerrm; end;
  r := public.board_agent('ab_agent-a_test_key_000000000000', 'capabilities', '{}', 'test');
  raise notice 'capabilities.awaiting=%', r->'awaiting';
end $$;
