\set QUIET on
do $$
declare r jsonb; v int; c text; ok boolean := true;
begin
  -- Build a file up to version 10.
  r := board._write_file('agent-a','test','{"project":"tproj","path":"notes/holds.md","content":"# Holds\n\n## Holds\n- H1\n\n## Notes\nx\n"}', false);
  for i in 2..10 loop
    r := board._write_file('agent-a','test', jsonb_build_object('project','tproj','path','notes/holds.md','content', '# Holds\n\n## Holds\n- H1\n\n## Notes\nrev '||i||'\n','expected_version', i-1), false);
  end loop;
  select version into v from board.files where path='notes/holds.md';
  raise notice 'setup: file is version %', v;
  -- Both agents read version 10. A saves 11.
  r := board._write_file('agent-a','test','{"project":"tproj","path":"notes/holds.md","content":"A WORK\n","expected_version":10}', false);
  raise notice 'A save: saved=% version=%', r->>'saved', r->>'version';
  -- B, still expecting 10, tries to replace.
  r := board._write_file('agent-b','test','{"project":"tproj","path":"notes/holds.md","content":"B WORK\n","expected_version":10}', false);
  select content, version into c, v from board.files where path='notes/holds.md';
  raise notice 'B save: saved=% current_version=% conflict=% | stored file v% content=%', r->>'saved', r->>'current_version', r->>'conflict_id', v, replace(c, E'\n', '');
  if (r->>'saved')::boolean or c <> E'A WORK\n' or v <> 11 then ok := false; end if;
  if not exists (select 1 from board.file_conflicts where id = (r->>'conflict_id')::bigint and proposed_content = E'B WORK\n' and proposed_by='agent-b' and base_version=10 and current_version=11) then ok := false; end if;
  raise notice 'ACCEPTANCE 5 (A v11 kept, B v10 rejected, both preserved): %', case when ok then 'PASS' else 'FAIL' end;
end $$;
-- Extra cases
do $$
declare r jsonb; c text;
begin
  r := board._write_file('agent-b','test','{"project":"tproj","path":"notes/holds.md","content":"no version"}', false);
  raise notice 'replace without expected_version: saved=% | %', r->>'saved', r->>'error';
  r := board._write_file('agent-b','test','{"project":"tproj","path":"notes/h2.md","content":"# T\n\n## Holds\n- H1\n\n## Notes\nn\n"}', false);
  r := board._write_file('agent-a','test','{"project":"tproj","path":"notes/h2.md","mode":"append","section":"## Holds","content":"- H2 (agent-a)"}', false);
  r := board._write_file('agent-b','test','{"project":"tproj","path":"notes/h2.md","mode":"append","section":"## Holds","content":"- H3 (agent-b)"}', false);
  select content into c from board.files where path='notes/h2.md';
  raise notice 'two appends to a section without versions: % | %', case when c = E'# T\n\n## Holds\n- H1\n- H2 (agent-a)\n- H3 (agent-b)\n\n## Notes\nn\n' then 'PASS' else 'FAIL' end, replace(c, E'\n', ' / ');
  r := board._write_file('agent-a','test', jsonb_build_object('project','tproj','path','notes/h2.md','mode','section','section','## Notes','content','rewritten notes','expected_section_sha256', encode(extensions.digest('n','sha256'),'hex')), false);
  select content into c from board.files where path='notes/h2.md';
  raise notice 'section replace with section hash: saved=% | %', r->>'saved', replace(c, E'\n', ' / ');
  r := board._write_file('agent-b','test', jsonb_build_object('project','tproj','path','notes/h2.md','mode','section','section','## Notes','content','stale','expected_section_sha256', encode(extensions.digest('n','sha256'),'hex')), false);
  raise notice 'stale section hash rejected: % (%)', case when (r->>'saved')::boolean then 'FAIL' else 'PASS' end, r->>'error';
end $$;
