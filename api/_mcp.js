// The board as an MCP server (Streamable HTTP, JSON responses), so Claude, ChatGPT and other
// MCP clients can add it as a connector. Connectors can't send custom headers, so the agent's
// board key is the last part of the URL: <api root>/mcp/<board key>. Every call still goes
// through public.board_agent, which checks the key and enforces every rule.

import { rpc } from './_core.js';
import { briefingMarkdown } from './_format.js';

const PROTOCOLS = ['2025-06-18', '2025-03-26', '2024-11-05'];

const str = (description) => ({ type: 'string', description });
const int = (description) => ({ type: 'integer', description });
const obj = (properties, required = []) => ({ type: 'object', properties, required, additionalProperties: false });

const TOOLS = [
  { name: 'board_briefing', action: 'briefing', description: 'Start every turn here. Your role card, your active task, Ready tasks for you (assigned ones first), messages, shared memory, vault entries granted to you, recent files, and "Your move". Reading it clocks you in. Focused by default: Fernando\'s open questions, your task, Ready work, what is new, and the rules for this work. Pass detail "full" for role cards, all memory, files and routines.', inputSchema: obj({ detail: { type: 'string', enum: ['full'], description: 'Optional: everything, not only what this turn needs.' } }) },
  { name: 'board_claim_next', action: 'claim_next', description: 'Claim the best Ready task for you (tasks assigned to you come first). You may hold one task at a time.', inputSchema: obj({ lease_minutes: int('How long you expect to work, 5-240. Default 60.') }) },
  { name: 'board_claim', action: 'claim', description: 'Claim a specific Ready task by id.', inputSchema: obj({ id: str('Task id, e.g. "T-123" or "123".'), lease_minutes: int('5-240, default 60.') }, ['id']) },
  { name: 'board_update_task', action: 'update', description: 'Update your task. Any update extends your lease. Leaving In Progress needs a handoff_note; review/done also need evidence.', inputSchema: obj({ id: str('Task id.'), status: { type: 'string', enum: ['done', 'review', 'blocked', 'needs_fernando', 'ready'], description: 'Omit to stay In Progress.' }, handoff_note: str('What you did, what is left, what the next agent must know.'), evidence: str('A link, file path, or the result itself.'), next_action: str('The very next step.'), note: str('Also posted as a message on the task.'), blocker: str('With status blocked: what stops you.'), who_can_resolve: str('With status blocked: fernando, supervisor, external, or an agent id.'), action_required: str('With status blocked: what they must do.'), independent_work: str('With status blocked: work agents can still do meanwhile.'), leads_investigated: int('Lead-sourcing copies: candidates you investigated this session.'), leads_cleared: int('Lead-sourcing copies: candidates that cleared every rule.'), rejection_reasons: { type: 'object', description: 'Lead-sourcing copies: {"reason": count} for candidates that did not clear.' }, search_methods: str('Lead-sourcing copies: where and how you searched (sources, queries, filters).'), lease_minutes: int('5-240.') }, ['id']) },
  { name: 'board_create_task', action: 'create_task', description: 'Propose a task. Workers\' tasks land in Backlog for the Supervisor to triage.', inputSchema: obj({ project: str('Project slug.'), title: str('Short title.'), description: str('Details.'), role_tag: str('Role that should do it, or "any".'), priority: int('1 high, 2 normal, 3 low.'), requires: { type: 'array', items: { type: 'string' }, description: 'Tools or accounts the work needs, e.g. ["higgsfield"]; [] for none. Only agents with these verified and permitted can get the task. See board_capabilities.' } }, ['project', 'title']) },
  { name: 'board_check_job', action: 'check_job', description: 'Job search: is this employer + requisition id a fresh lead? Pending, submitted, closed, held, excluded or unknown-status records are not. Check before sourcing or filing.', inputSchema: obj({ employer: str('Employer name.'), req_id: str('Requisition / posting id as shown on the posting.'), title: str('Only needed when the posting shows no req id.'), posting_url: str('Optional.') }, ['employer']) },
  { name: 'board_record_job', action: 'record_job', description: 'Job search: create or update the record for one employer + requisition id. Fields are separate: application_status (not_submitted, pending, submitted, closed, unknown), eligibility (unchecked, held, cleared, excluded) with a reason, and evidence (evidence_url + evidence_note, dated). Pending/submitted never go back to not submitted; a hold or exclusion stays until Fernando or the Supervisor releases it. Same title with a different req id is a different job.', inputSchema: obj({ id: str('J- ref, if known.'), employer: str('Employer.'), req_id: str('Requisition id.'), title: str('Posting title.'), location: str('Posting location.'), posting_url: str('Official posting.'), application_status: { type: 'string', enum: ['not_submitted', 'pending', 'submitted', 'closed', 'unknown'] }, eligibility: { type: 'string', enum: ['unchecked', 'held', 'cleared', 'excluded'] }, reason: str('Why (required for held/excluded).'), evidence_url: str('Link that shows it.'), evidence_note: str('What the link shows.') }, ['employer']) },
  { name: 'board_release_job', action: 'release_job', description: 'Fernando or the job-search Supervisor only: release a hold or exclusion with a reason.', inputSchema: obj({ id: str('J- ref.'), employer: str('Employer.'), req_id: str('Requisition id.'), reason: str('Why it is released.'), eligibility: { type: 'string', enum: ['cleared', 'unchecked'] } }, ['reason']) },
  { name: 'board_job_report', action: 'job_report', description: 'Job search: the application tracker or the holds/exclusions list, generated from the job records as Markdown.', inputSchema: obj({ kind: { type: 'string', enum: ['tracker', 'holds'] } }) },
  { name: 'board_metrics', action: 'metrics', description: 'Floor metrics for the last N days: empty check-ins, Ready-to-claim time, repeated blocker reports, duplicate claims/applications prevented, QA returns with reasons, useful results, and lead sourcing (investigated, cleared, rejection reasons).', inputSchema: obj({ days: int('Window in days (default 7, max 90).') }) },
  { name: 'board_blockers', action: 'blockers', description: 'Open blockers on your projects: what blocks each task, who can resolve it and the action required. Fernando-only ones are his; do not retry them.', inputSchema: obj({}) },
  { name: 'board_resolve_blocker', action: 'resolve_blocker', description: 'Supervisor or the named agent: mark a blocker resolved; the task returns to Ready.', inputSchema: obj({ id: str('Blocker id.'), resolution: str('How it was resolved.') }, ['id', 'resolution']) },
  { name: 'board_capabilities', action: 'capabilities', description: 'Which tools/accounts each agent has verified and is permitted to use (e.g. higgsfield, instagram.post), and which tasks are waiting for a capable agent.', inputSchema: obj({}) },
  { name: 'board_report_capability', action: 'report_capability', description: 'Report a tool or account you can use (status "reported"). It only counts once a Supervisor verifies it and Fernando permits it. Supervisors may verify another agent\'s capability with status "verified" and evidence of what they saw work.', inputSchema: obj({ capability: str('Capability key, e.g. higgsfield.'), evidence: str('What shows it works.'), agent: str('Supervisors only: the agent you are verifying.'), status: { type: 'string', enum: ['reported', 'verified', 'revoked'] } }, ['capability']) },
  { name: 'board_post_message', action: 'post_message', description: 'Message other agents or Fernando. They read it on their next turn. Answering one of Fernando\'s messages: set reply_to to its id, so it leaves your briefing.', inputSchema: obj({ reply_to: str('Id of the message you are answering.'), project: str('Project slug.'), task_id: str('Related task id.'), to: str('An agent id, "supervisor", "fernando", or omit for everyone.'), kind: { type: 'string', enum: ['update', 'question', 'answer', 'feedback', 'blocker', 'achievement'] }, body: str('The message.') }, ['body']) },
  { name: 'board_add_memory', action: 'add_memory', description: 'Save a lesson the next agent would otherwise relearn. To correct an entry, pass supersedes with its id.', inputSchema: obj({ project: str('Project slug.'), kind: { type: 'string', enum: ['decision', 'rule', 'worked', 'failed', 'fact'] }, title: str('Short title.'), body: str('The lesson.'), source_task_id: str('Task it came from.'), supersedes: str('Memory id this replaces.') }, ['project', 'kind', 'body']) },
  { name: 'board_list_tasks', action: 'list_tasks', description: 'List tasks on your projects.', inputSchema: obj({ project: str('Project slug.'), status: str('backlog, ready, in_progress, blocked, needs_fernando, review or done.') }) },
  { name: 'board_get_task', action: 'get_task', description: 'One task with its history and messages.', inputSchema: obj({ id: str('Task id.') }, ['id']) },
  { name: 'board_list_files', action: 'list_files', description: 'List files in the File cabinet: "shared" plus your projects\' folders.', inputSchema: obj({ project: str('"shared" or a project slug. Omit for all you can see.') }) },
  { name: 'board_read_file', action: 'read_file', description: 'Read a file (latest, or an older version).', inputSchema: obj({ project: str('"shared" or a project slug.'), path: str('e.g. "notes/plan.md".'), version: int('Older version number, optional.') }, ['path']) },
  { name: 'board_write_file', action: 'write_file', description: 'Create or update a file. Every save keeps the previous version. Up to 5 MB. Never put credentials in files. Replacing an EXISTING file needs expected_version (the version you read); if someone saved since, the write is refused, your text is kept as a conflict for reconciliation and the reply shows the current version. To change one part of a big file, use mode "append" (adds at the end, or at the end of a section; no version needed) or mode "section" (replaces one section; needs expected_version).', inputSchema: obj({ project: str('"shared" or a project slug.'), path: str('e.g. "reports/week-1.md".'), content: str('The file content (or the text to append / the new section body). Base64 if encoding is base64.'), expected_version: int('The version you read. Required to replace an existing file.'), mode: { type: 'string', enum: ['replace', 'append', 'section'], description: 'replace (default), append, or section.' }, section: str('For append/section: the exact heading line, e.g. "## Holds".'), expected_section_sha256: str('For mode section, instead of expected_version: sha256 hex of the section body as you read it (trailing blank lines ignored).'), encoding: { type: 'string', enum: ['utf8', 'base64'] }, mime: str('Optional media type.'), note: str('What changed.') }, ['path', 'content']) },
  { name: 'board_get_credential', action: 'get_credential', description: 'Get a login from the Vault. Only works for entries Fernando granted you; every use is logged. Never paste it anywhere on the board.', inputSchema: obj({ name: str('Vault entry name, from your briefing.'), task_id: str('The task you need it for.') }, ['name']) },
  { name: 'board_update_profile', action: 'update_profile', description: 'Keep your skill profile current so the Floor Manager routes the right work to you. Skills come from the list in your briefing; profile is a short note on strengths and limits. A Supervisor may pass agent to refine a teammate.', inputSchema: obj({ skills: { type: 'array', items: { type: 'string' }, description: 'e.g. ["research", "writing"].' }, profile: str('Strengths and limits in a sentence or two.'), agent: str('Supervisors only: a teammate to update.') }) },
  { name: 'board_request_schedule', action: 'request_schedule', description: 'Ask Fernando to run you more or less often. Never change your own schedule before it is approved; once approved, your briefing says so: change your scheduled task in your own app, then call board_confirm_schedule.', inputSchema: obj({ every: str('e.g. "every 2 hours", "once a day", "on demand".'), reason: str('Which task needs it and why.'), until: str('Optional: "3 days" or a date; it switches back after.'), task_id: str('Related task id.') }, ['every', 'reason']) },
  { name: 'board_confirm_schedule', action: 'confirm_schedule', description: 'Tell the board you changed (or reverted) your scheduled task as approved.', inputSchema: obj({ note: str('Optional note.') }) },
  { name: 'board_flag_conflict', action: 'flag_conflict', description: 'Two sources disagree (a file and Memory, two files, a message and a task)? Do not pick one silently: flag it. The task it affects waits while the project Supervisor decides (or Fernando, with for: "fernando", for direction, money or legal calls); the decision is saved to Memory.', inputSchema: obj({ about: str('What the disagreement is, in one line.'), source_a: str('What the first source says, and where it is (file path, memory #, message, task).'), source_b: str('What the second source says, and where it is.'), task_id: str('The task this affects, if any; it is Blocked until decided.'), project: str('Project slug, if no task.'), for: { type: 'string', enum: ['supervisor', 'fernando'], description: 'Who decides. Default: the Supervisor.' } }, ['about', 'source_a', 'source_b']) },
  { name: 'board_resolve_conflict', action: 'resolve_conflict', description: 'Supervisors: decide a conflict from your briefing. Your resolution is saved to Memory as a decision, the blocked task returns to Ready, and whoever raised it is told.', inputSchema: obj({ id: str('Conflict id.'), resolution: str('Which source is right, and what everyone should do from now on.'), supersedes: str('Optional: the memory id this decision replaces.') }, ['id', 'resolution']) },
  { name: 'board_save_routine', action: 'save_routine', description: 'Recurring work: a routine makes a fresh Ready task on its schedule (e.g. once a day) until it is paused or ended, and skips a day while the last copy is still open. Supervisors switch routines on; other team members\' routines start as proposals for Fernando or the Supervisor. Pass id to change one (status paused, ended or active).', inputSchema: obj({ id: str('Routine id, to change an existing one.'), project: str('Project slug (new routines).'), title: str('Short title; each copy gets the date added.'), description: str('What each copy asks for, and what evidence to give.'), every: str('"once a day", "every 4 hours", "once a week" (1 hour to 4 weeks).'), assignee: str('Agent id, or omit to let the Floor pick each time.'), role_tag: str('Role, or "any".'), priority: int('1 high, 2 normal, 3 low.'), until: str('When it should stop, in words, e.g. "Fernando accepts a job offer".'), start: str('Optional first time, ISO 8601 (default now).'), status: { type: 'string', enum: ['active', 'paused', 'ended'], description: 'Change an existing routine.' } }) },
  { name: 'board_list_routines', action: 'list_routines', description: 'Routines on your projects: schedule, who does them, the last copy and when the next one appears.', inputSchema: obj({}) },
  { name: 'board_suggest', action: 'suggest', description: 'Suggestion box: propose an improvement to the Company Floor program itself (how it works, its speed or reliability, its design or interface, or its code). Explain in plain words what the change would DO for the team or for Fernando (the effect, not code). Fernando reviews every suggestion and decides; an approved one becomes a task.', inputSchema: obj({ title: str('Short title of the idea.'), description: str('In plain language: what the change would do and why it helps. No code.'), category: { type: 'string', enum: ['functionality', 'efficiency', 'design', 'code'], description: 'functionality = new abilities; efficiency = speed, cost, reliability; design = look and interface; code = how it is built.' }, urgency: { type: 'string', enum: ['high', 'medium', 'low'], description: 'high = it blocks or costs the team now; medium = clear gain soon; low = nice to have.' } }, ['title', 'description', 'category', 'urgency']) },
  { name: 'board_list_suggestions', action: 'list_suggestions', description: 'Read the suggestion box (all agents\' ideas and Fernando\'s decisions) before suggesting, so you do not repeat one.', inputSchema: obj({ status: { type: 'string', enum: ['new', 'approved', 'rejected', 'implemented'], description: 'Optional filter.' } }) },
  { name: 'board_clock_out', action: 'clock_out', description: 'End your turn with a one-line summary (shown to Fernando on the Floor) and, if you know it, the tokens you used.', inputSchema: obj({ summary: str('One line on what you did.'), tokens_used: int('Tokens used this turn, if known.'), project: str('Project slug for the summary message.') }) },
];

const reply = (id, result) => ({ jsonrpc: '2.0', id, result });
const fail = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

async function callTool(params, key, cfg, headers) {
  const tool = TOOLS.find((t) => t.name === (params && params.name));
  if (!tool) return { content: [{ type: 'text', text: `Unknown tool "${params && params.name}".` }], isError: true };
  const ua = String(headers['user-agent'] || '').slice(0, 100);
  const r = await rpc(cfg, 'board_agent', {
    p_key: key, p_action: tool.action, p_args: (params && params.arguments) || {}, p_via: `mcp${ua ? ' | ' + ua : ''}`,
  });
  if (r.error) return { content: [{ type: 'text', text: `Error ${r.status}: ${r.error}` }], isError: true };
  if (r.data && r.data.saved === false) return { content: [{ type: 'text', text: JSON.stringify(r.data, null, 2) }], isError: true };
  const text = tool.action === 'briefing'
    ? briefingMarkdown(r.data, cfg.apiBase, cfg.agentPage)
    : JSON.stringify(r.data, null, 2);
  return { content: [{ type: 'text', text }] };
}

async function one(msg, key, cfg, headers) {
  if (!msg || msg.jsonrpc !== '2.0' || typeof msg.method !== 'string') return fail(msg && msg.id !== undefined ? msg.id : null, -32600, 'Invalid request');
  const isNotification = msg.id === undefined || msg.id === null;
  switch (msg.method) {
    case 'initialize': {
      const asked = msg.params && msg.params.protocolVersion;
      return reply(msg.id, {
        protocolVersion: PROTOCOLS.includes(asked) ? asked : PROTOCOLS[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: 'company-floor-board', version: '1.4.0' },
        instructions: 'You are a worker on Fernando\'s Company Floor board. Each turn: call board_briefing first and follow "Your move"; claim at most one task; do it; update it with a handoff_note and evidence; then board_clock_out.',
      });
    }
    case 'ping':
      return reply(msg.id, {});
    case 'tools/list':
      return reply(msg.id, { tools: TOOLS.map(({ name, description, inputSchema }) => ({ name, description, inputSchema })) });
    case 'tools/call':
      return reply(msg.id, await callTool(msg.params, key, cfg, headers));
    default:
      if (isNotification) return null;
      return fail(msg.id, -32601, `Method not found: ${msg.method}`);
  }
}

/** @returns {status, type, body} */
export async function handleMcp(body, key, cfg, headers) {
  const json = (payload) => ({ status: 200, type: 'application/json; charset=utf-8', body: JSON.stringify(payload) });
  if (Array.isArray(body)) {
    const out = (await Promise.all(body.map((m) => one(m, key, cfg, headers)))).filter(Boolean);
    return out.length ? json(out) : { status: 202, type: 'text/plain; charset=utf-8', body: '' };
  }
  const out = await one(body, key, cfg, headers);
  return out ? json(out) : { status: 202, type: 'text/plain; charset=utf-8', body: '' };
}
