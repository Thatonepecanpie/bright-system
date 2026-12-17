-- Test fixture: two agents on one project, plus Fernando's board.
insert into board.agents (id, display_name, platform) values ('agent-a','Agent A','test'), ('agent-b','Agent B','test') on conflict do nothing;
insert into board.projects (slug, name) values ('tproj','Test project') on conflict do nothing;
insert into board.assignments (project_id, agent_id, role) select id, 'agent-a', 'worker' from board.projects where slug='tproj' on conflict do nothing;
insert into board.assignments (project_id, agent_id, role) select id, 'agent-b', 'worker' from board.projects where slug='tproj' on conflict do nothing;
