\set QUIET on
insert into board.projects (slug, name, goal) values ('job-search','Job search','Find Fernando a job'), ('cashflow3','CashFlow3','Budgeting app with a long background story') on conflict do nothing;
insert into board.assignments (project_id, agent_id, role) select p.id, x, 'worker' from board.projects p, unnest(array['agent-a','agent-b']) x where p.slug in ('job-search','cashflow3') on conflict do nothing;
update board.agents set key_hash = board._hash('ab_agent-a_test_key_000000000000') where id = 'agent-a';
do $$
declare k text := 'ab_agent-a_test_key_000000000000'; b1 jsonb; b2 jsonb; b3 jsonb; r jsonb; q bigint; ok1 boolean; ok2 boolean; ok3 boolean; tid bigint;
begin
  perform board._add_memory('fernando','test','{"project":"job-search","kind":"rule","title":"No resubmits","body":"Never resubmit the exact same requisition number."}', true);
  perform board._add_memory('fernando','test','{"project":"cashflow3","kind":"rule","title":"CF3 ledger","body":"CashFlow3 background: ledger categories ..."}', true);
  perform board._add_memory('fernando','test','{"project":"cashflow3","kind":"decision","title":"CF3 colours","body":"Use the green theme."}', true);
  r := board._create_task('fernando','test','{"project":"job-search","title":"Apply to Acme req 4411","role_tag":"worker","status":"ready","assignee":"agent-a"}', true);
  tid := (r->>'id')::bigint;
  r := board._post_message('agent-b','test','{"project":"job-search","body":"FYI: Acme portal is slow today"}', false);
  r := board._post_message('fernando','test', jsonb_build_object('to','agent-a','kind','question','task_id',tid,'body','Did you use the new resume?'), true);
  q := (r->>'id')::bigint;

  b1 := public.board_agent(k, 'briefing', '{}', 'test');
  raise notice 'B1 order: fernando_open=% assigned_ready=% other_ready=% new_messages=% rules_scope=% rules=%',
    jsonb_array_length(b1->'fernando_open'), jsonb_array_length(b1->'assigned_ready'), jsonb_array_length(b1->'other_ready'),
    jsonb_array_length(b1->'new_messages'), b1->'rules_scope', (select jsonb_agg(e->>'title') from jsonb_array_elements(b1->'rules') e);
  raise notice 'B1 has no full manual/assignments/memory: %', not (b1 ? 'assignments' or b1 ? 'memory' or b1 ? 'recent_files');

  b2 := public.board_agent(k, 'briefing', '{}', 'test');
  ok1 := jsonb_array_length(b2->'new_messages') = 0 and jsonb_array_length(b2->'new_decisions') = 0;
  raise notice 'B2 (no change): new_messages=% new_decisions=% fernando_open still=%', jsonb_array_length(b2->'new_messages'), jsonb_array_length(b2->'new_decisions'), jsonb_array_length(b2->'fernando_open');
  raise notice 'ACCEPTANCE 1a (two briefings with no change do not repeat old messages as new): %', case when ok1 then 'PASS' else 'FAIL' end;

  r := public.board_agent(k, 'post_message', jsonb_build_object('to','fernando','kind','answer','reply_to', q, 'task_id', tid, 'body','Yes, resume v3.'), 'test');
  b3 := public.board_agent(k, 'briefing', '{}', 'test');
  ok2 := jsonb_array_length(b3->'fernando_open') = 0;
  raise notice 'ACCEPTANCE 1b (answered Fernando question disappears): % (open=%)', case when ok2 then 'PASS' else 'FAIL' end, jsonb_array_length(b3->'fernando_open');

  ok3 := b1::text like '%No resubmits%' and b1::text not like '%CashFlow3 background%' and b1::text not like '%green theme%' and b1::text not like '%long background story%';
  raise notice 'ACCEPTANCE 1c (job-search task gets job-search rules, no CashFlow3 background): %', case when ok3 then 'PASS' else 'FAIL' end;
  r := public.board_agent(k, 'briefing', '{"detail":"full"}', 'test');
  raise notice 'full detail still available: memory entries=% assignments=% mode=%', jsonb_array_length(r->'memory'), jsonb_array_length(r->'assignments'), r->>'mode';
  raise notice 'focused size % bytes vs full % bytes', length(b1::text), length(r::text);
end $$;
