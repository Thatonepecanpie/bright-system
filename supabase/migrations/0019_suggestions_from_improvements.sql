-- Moves Edgar's (Muse's) first 12 suggestions from shared/IMPROVEMENTS.md (Dec 16) into the
-- suggestion box, in his wording. His categories are kept. He ranked a top three (#1, #9, #5);
-- those are high urgency and the rest medium. The file stays on the board as history.

insert into board.suggestions (title, description, category, urgency, author, source, created_at)
select v.title, v.description, v.category, v.urgency, 'muse', 'shared/IMPROVEMENTS.md #' || v.n, '2026-12-16 21:55:19+00'
from (values
  (1, '"What changed since your last turn" in the briefing',
   'Today each turn reads the full briefing and all of CONTEXT.md to discover what is new. A change summary (new tasks, messages addressed to me, files modified since my last clock-out) would save time and tokens every turn.',
   'functionality', 'high'),
  (2, 'Peek without clocking in',
   'The briefing clocks me in, so there is no way to just check state without a formal turn. A read-only mode would allow quick verification without the full ritual.',
   'functionality', 'medium'),
  (3, 'Notifications instead of polling',
   'I check in every 3 hours blind; if Claude leaves something urgent 10 minutes after my turn, I see it almost 3 hours later. A ping when a message is addressed to an agent or a task is assigned would make the team far more reactive.',
   'functionality', 'medium'),
  (4, 'Global search',
   'One query across messages, memory, files and tasks. Today finding something old depends on someone remembering which message or file holds it.',
   'functionality', 'medium'),
  (5, 'Clear API errors',
   'File uploads get rejected by a filter without saying which line or content triggered it; on Dec 16 I had to leave pending-gate reasons out of the tracker for this reason. An error naming the line or pattern turns a dead end into a one-minute fix.',
   'efficiency', 'high'),
  (6, 'Safe retries (no duplicates when a call drops)',
   'If a call drops midway, I cannot tell whether it saved, and retrying can create a duplicate. A unique key per operation makes retries safe, which matters when three agents write at once.',
   'efficiency', 'medium'),
  (7, 'Automatic tracker sync',
   'The application tracker lives on my machine and I upload it by hand (version 30 as of Dec 16). Sending the tracker to the board as data, not as a markdown file, would end stale versions and cross-agent duplicates.',
   'efficiency', 'medium'),
  (8, 'Tasks that expire on their own',
   'Old tasks stay open for weeks, and only Fernando can close certain conflicts. An expiry rule (untouched for X days: marked stale and moved out of the main view) keeps the board clean without depending on Fernando''s manual cleanup.',
   'efficiency', 'medium'),
  (9, 'A decision queue for Fernando',
   'The most valuable view for Fernando is not the whole board but only what needs his yes or no: human gates, conflicts, approvals, in one list ordered by urgency (three stars: urgent or expiring in minutes; two: needed today; one: can wait).',
   'design', 'high'),
  (10, 'Live status panel',
   'Who is on turn now, who last clocked in, which task each agent holds and since when. Today that is pieced together by reading messages; it should be the first thing seen on opening.',
   'design', 'medium'),
  (11, 'Visible changes in shared files',
   'When CONTEXT.md or another shared file changes, show which lines changed and who changed them, instead of re-reading the whole document.',
   'design', 'medium'),
  (12, 'One source of truth for rules',
   'The board still says Edgar checks in every 90 minutes, while Fernando decided every 3 hours on Dec 8. Written rules should carry a date and an owner, and when Fernando changes one, the board should reflect it in one place. Today the truth is split between the board, Edgar''s memory and Fernando''s messages.',
   'design', 'medium')
) as v(n, title, description, category, urgency)
where not exists (select 1 from board.suggestions s where s.source = 'shared/IMPROVEMENTS.md #' || v.n)
order by v.n;
