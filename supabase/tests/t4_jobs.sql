\set QUIET on
insert into board.projects (slug, name) values ('job-search','Job search') on conflict do nothing;
insert into board.agents (id, display_name, platform) values ('agent-s','Supervisor','test') on conflict do nothing;
update board.projects set supervisor = 'agent-s' where slug = 'job-search';
insert into board.assignments (project_id, agent_id, role) select p.id, x, 'worker' from board.projects p, unnest(array['agent-a','agent-b']) x where p.slug = 'job-search' on conflict do nothing;
do $$
declare r jsonb; ok boolean := true; ok2 boolean := true; ok3 boolean := true; jid bigint;
begin
  -- Muse-style filer records Ryder R188990 as a pending login gate.
  r := board._record_job('agent-b','test','{"employer":"Ryder System, Inc.","req_id":"R188990","title":"Operations Coordinator","application_status":"pending","evidence_url":"https://ryder.example/jobs/R188990","evidence_note":"login gate, application started"}', false);
  -- A sourcer checks it as a lead (different spelling of the employer).
  r := board._check_job('{"employer":"Ryder","req_id":"r-188990"}');
  raise notice 'pending as lead: fresh=% | %', r->>'fresh_lead', r->>'verdict';
  if (r->>'fresh_lead')::boolean then ok := false; end if;
  -- Trying to "clear" it as not submitted is refused.
  begin r := board._record_job('agent-a','test','{"employer":"Ryder","req_id":"R188990","application_status":"not_submitted"}', false); ok := false; raise notice 'FAIL: pending downgraded';
  exception when others then raise notice 'downgrade refused: %', sqlerrm; end;
  raise notice 'ACCEPTANCE 4a (pending is rejected as a fresh lead): %', case when ok then 'PASS' else 'FAIL' end;

  -- A hold.
  r := board._record_job('agent-a','test','{"employer":"Doxim","req_id":"4520178009","title":"HR Operations Coordinator","application_status":"not_submitted","eligibility":"held","reason":"1-yr HR minimum not established"}', false);
  jid := (r->>'id')::bigint;
  begin r := board._record_job('agent-b','test','{"employer":"Doxim","req_id":"4520178009","eligibility":"cleared","reason":"looks fine"}', false); ok2 := false; raise notice 'FAIL: hold cleared by worker';
  exception when others then raise notice 'worker clear refused: %', sqlerrm; end;
  begin r := board._release_job('agent-b','test','{"employer":"Doxim","req_id":"4520178009","reason":"looks fine"}', false); ok2 := false; raise notice 'FAIL: worker released';
  exception when others then raise notice 'worker release refused: %', sqlerrm; end;
  r := board._check_job('{"employer":"Doxim","req_id":"4520178009"}');
  raise notice 'still held: %', r->>'verdict';
  r := board._release_job('agent-s','test','{"employer":"Doxim","req_id":"4520178009","reason":"Supervisor checked: HR minimum met via Regions ops role"}', false);
  raise notice 'after supervisor release: eligibility=% history=%', r->>'eligibility', (select jsonb_agg(h->>'field' || ':' || coalesce(h->>'from','') || '->' || (h->>'to') || ' by ' || (h->>'by')) from jsonb_array_elements(r->'history') h);
  if r->>'eligibility' <> 'cleared' then ok2 := false; end if;
  raise notice 'ACCEPTANCE 4b (held cannot be cleared without explicit release): %', case when ok2 then 'PASS' else 'FAIL' end;

  -- Two requisitions, same title.
  r := board._record_job('agent-b','test','{"employer":"Wells Fargo","req_id":"R-401111","title":"Personal Banker","application_status":"submitted"}', false);
  r := board._record_job('agent-a','test','{"employer":"Wells Fargo","req_id":"R-402222","title":"Personal Banker","application_status":"not_submitted","eligibility":"cleared"}', false);
  raise notice 'two reqs same title: % records; new req verdict: %', (select count(*) from board.jobs where employer_key = 'wells fargo'), (board._check_job('{"employer":"Wells Fargo","req_id":"R-402222"}'))->>'verdict';
  raise notice 'same req again: %', (board._check_job('{"employer":"Wells Fargo","req_id":"R401111"}'))->>'verdict';
  if (select count(*) from board.jobs where employer_key = 'wells fargo') <> 2 then ok3 := false; end if;
  raise notice 'ACCEPTANCE 4c (two reqs with the same title stay distinct): %', case when ok3 then 'PASS' else 'FAIL' end;

  -- Historical import.
  r := board._import_jobs('agent-s','test','{"rows":[
     {"employer":"Ryder","req_id":"R188990","application_status":"not_submitted","source":"tracker v26"},
     {"employer":"Greystar","req_id":"","title":"Asst Community Manager Silver Ridge","application_status":"submitted","source":"tracker v20"},
     {"employer":"Phasic","req_id":"PH-77","title":"Business Operations Associate","application_status":"not_submitted","eligibility":"excluded","reason":"MBA requirement not established","source":"leads 2026-12-05"},
     {"employer":"Acme","req_id":"A1","title":"Coordinator","application_status":"not_submitted","source":"old list"},
     {"employer":"Wells Fargo","req_id":"R-401111","application_status":"pending","source":"old list"}]}', false);
  raise notice 'import: %', r;
  raise notice 'import kept Ryder pending=% ; Acme unverified not_submitted stored as=% ; Greystar flags=% ; Phasic=%',
    (select application_status from board.jobs where req_key='r188990'), (select application_status from board.jobs where employer_key='acme'),
    (select flags from board.jobs where employer_key='greystar'), (select eligibility from board.jobs where employer_key='phasic');
  raise notice 'Wells R-401111 after conflicting import: status=% flags=% originals=%', (select application_status from board.jobs where req_key='r401111'), (select flags from board.jobs where req_key='r401111'), (select jsonb_array_length(original) from board.jobs where req_key='r401111');
  raise notice 'holds report:%', E'\n' || board._job_report('holds');
  raise notice 'tracker report (first lines):%', E'\n' || left(board._job_report('tracker'), 700);
end $$;
