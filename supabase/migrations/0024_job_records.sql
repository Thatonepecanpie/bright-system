-- Structured job records (spec item 4).
-- One record per employer + requisition/posting id. Same title with a different req id = a different record
-- (Fernando's duplicate policy, Memory #54: do not submit an exact reference number already submitted;
-- a same-title repost with a new reference can be new).
-- Separate fields: application status, eligibility, evidence (links + verification date), and a decision
-- history with author and reason. Pending is never a fresh lead. A hold or exclusion stays until Fernando or
-- the project Supervisor explicitly releases it. Imports keep the original text, flag ambiguity and
-- conflicts, and never turn "unknown" into "not submitted".

create table board.jobs (
  id                 bigint generated always as identity (start with 1000) primary key,
  project_id         bigint references board.projects (id),
  employer           text not null check (length(employer) between 2 and 200),
  employer_key       text not null,
  req_id             text,                                  -- as written on the posting; null = not known
  req_key            text not null,                         -- normalized req id, or 'noreq:<hash>' when unknown
  title              text not null default '',
  location           text not null default '',
  posting_url        text not null default '',
  application_status text not null default 'unknown'
                     check (application_status in ('not_submitted', 'pending', 'submitted', 'closed', 'unknown')),
  eligibility        text not null default 'unchecked' check (eligibility in ('unchecked', 'held', 'cleared', 'excluded')),
  eligibility_reason text not null default '',
  evidence           jsonb not null default '[]',           -- [{url, note, by, verified_at}]
  verified_at        timestamptz,
  flags              text[] not null default '{}',          -- ambiguous_identity, import_conflict, title_changed
  original           jsonb,                                 -- imported source rows, untouched
  created_by         text not null,
  created_at         timestamptz not null default now(),
  updated_by         text not null,
  updated_at         timestamptz not null default now(),
  unique (employer_key, req_key)
);
create index jobs_status on board.jobs (application_status, eligibility);
alter table board.jobs enable row level security;
revoke all on board.jobs from public, anon, authenticated;

create table board.job_decisions (
  id       bigint generated always as identity primary key,
  job_id   bigint not null references board.jobs (id),
  field    text not null,
  old_value text,
  new_value text,
  reason   text not null default '',
  author   text not null,
  via      text not null default '',
  at       timestamptz not null default now()
);
create index job_decisions_job on board.job_decisions (job_id, id);
alter table board.job_decisions enable row level security;
revoke all on board.job_decisions from public, anon, authenticated;
create trigger job_decisions_no_change before update or delete on board.job_decisions for each row execute function board._deny();

create function board._employer_key(p text) returns text language sql immutable set search_path = '' as $$
  select trim(regexp_replace(regexp_replace(lower(coalesce(p, '')), '[,.]|\m(inc|llc|ltd|corp|corporation|co|company|the)\M', ' ', 'g'), '\s+', ' ', 'g'))
$$;
create function board._req_key(p_req text, p_employer text, p_title text, p_url text) returns text language sql immutable set search_path = '' as $$
  select case when nullif(regexp_replace(lower(coalesce(p_req, '')), '[^a-z0-9]', '', 'g'), '') is not null
              then regexp_replace(lower(p_req), '[^a-z0-9]', '', 'g')
              else 'noreq:' || left(md5(board._employer_key(p_employer) || '|' || lower(coalesce(p_title, '')) || '|' || lower(coalesce(p_url, ''))), 12) end
$$;

create function board._job_view(j board.jobs) returns jsonb language sql stable set search_path = '' as $$
  select to_jsonb(j) - 'employer_key' - 'req_key' - 'original' || jsonb_build_object(
    'ref', 'J-' || j.id,
    'fresh_lead', j.application_status = 'not_submitted' and j.eligibility = 'cleared',
    'has_original', j.original is not null,
    'history', (select coalesce(jsonb_agg(jsonb_build_object('field', d.field, 'from', d.old_value, 'to', d.new_value,
                  'reason', d.reason, 'by', d.author, 'at', d.at) order by d.id), '[]')
                from board.job_decisions d where d.job_id = j.id))
$$;

-- Why a job is or is not a fresh lead, in one sentence.
create function board._job_verdict(j board.jobs) returns text language sql stable set search_path = '' as $$
  select case
    when j.id is null then 'Not on record: new requisition. Verify it on the employer''s own site, then record it.'
    when j.application_status = 'pending' then format('Not a fresh lead: J-%s is PENDING (an application was started).', j.id)
    when j.application_status = 'submitted' then format('Not a fresh lead: J-%s was already SUBMITTED. Do not submit this reference again.', j.id)
    when j.application_status = 'closed' then format('Not a fresh lead: J-%s is CLOSED.', j.id)
    when j.eligibility = 'held' then format('Not a fresh lead: J-%s is on HOLD (%s). It stays held until Fernando or the Supervisor releases it.', j.id, j.eligibility_reason)
    when j.eligibility = 'excluded' then format('Not a fresh lead: J-%s is EXCLUDED (%s).', j.id, j.eligibility_reason)
    when j.application_status = 'unknown' then format('Not a fresh lead yet: J-%s has UNKNOWN application status; confirm it with the filer before treating it as not submitted.', j.id)
    when j.eligibility = 'unchecked' then format('Not cleared yet: J-%s is not submitted but its eligibility is unchecked.', j.id)
    else format('Fresh lead: J-%s is not submitted and cleared.', j.id) end
$$;

create function board._job_find(p jsonb) returns board.jobs language plpgsql stable set search_path = '' as $$
declare j board.jobs;
begin
  if nullif(regexp_replace(coalesce(p ->> 'id', ''), '\D', '', 'g'), '') is not null then
    select * into j from board.jobs where id = regexp_replace(p ->> 'id', '\D', '', 'g')::bigint;
  else
    -- Same requisition id at the same employer. Employer names vary ("Ryder System, Inc." / "Ryder"), so a real
    -- req id matches on the employer's first word; without a req id the employer must match exactly.
    select * into j from board.jobs x
    where x.req_key = board._req_key(p ->> 'req_id', p ->> 'employer', p ->> 'title', p ->> 'posting_url')
      and (x.employer_key = board._employer_key(p ->> 'employer')
           or (x.req_key not like 'noreq:%'
               and split_part(x.employer_key, ' ', 1) = split_part(board._employer_key(p ->> 'employer'), ' ', 1)))
    order by (x.employer_key = board._employer_key(p ->> 'employer')) desc, x.id
    limit 1;
  end if;
  return j;
end $$;

create function board._job_log(p_job bigint, p_field text, p_old text, p_new text, p_reason text, p_actor text, p_via text)
returns void language sql set search_path = '' as $$
  insert into board.job_decisions (job_id, field, old_value, new_value, reason, author, via)
  values (p_job, p_field, p_old, p_new, left(coalesce(p_reason, ''), 2000), p_actor, left(coalesce(p_via, ''), 200));
$$;

-- Create or update one job. Enforces: pending/submitted never go back to not_submitted (Fernando may correct
-- with a reason); held/excluded only leave through release_job; evidence is appended, never replaced.
create function board._record_job(p_actor text, p_via text, p jsonb, p_is_owner boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  j      board.jobs;
  old    board.jobs;
  pid    bigint;
  st     text := nullif(lower(trim(coalesce(p ->> 'application_status', ''))), '');
  el     text := nullif(lower(trim(coalesce(p ->> 'eligibility', ''))), '');
  why    text := trim(coalesce(p ->> 'reason', ''));
  ev     jsonb;
  is_sup boolean;
begin
  perform board._check_secrets(concat_ws(' ', p ->> 'employer', p ->> 'title', p ->> 'reason', p ->> 'evidence_note', p ->> 'posting_url'));
  if st is not null and st not in ('not_submitted', 'pending', 'submitted', 'closed', 'unknown') then
    raise exception 'application_status must be not_submitted, pending, submitted, closed or unknown.' using errcode = 'PT400';
  end if;
  if el is not null and el not in ('unchecked', 'held', 'cleared', 'excluded') then
    raise exception 'eligibility must be unchecked, held, cleared or excluded.' using errcode = 'PT400';
  end if;
  pid := board._project_id(coalesce(nullif(p ->> 'project', ''), 'job-search'));
  if not p_is_owner and not exists (select 1 from board.assignments where project_id = pid and agent_id = p_actor and role <> 'observer')
     and not board._is_sup(p_actor, pid) then
    raise exception 'You are not on that project.' using errcode = 'PT403';
  end if;
  is_sup := p_is_owner or board._is_sup(p_actor, pid);
  ev := case when nullif(p ->> 'evidence_url', '') is not null or nullif(p ->> 'evidence_note', '') is not null then
          jsonb_build_array(jsonb_build_object('url', p ->> 'evidence_url', 'note', p ->> 'evidence_note', 'by', p_actor, 'verified_at', now()))
        else '[]'::jsonb end;

  old := board._job_find(p);
  if old.id is null then
    if trim(coalesce(p ->> 'employer', '')) = '' then
      raise exception 'employer is required (and req_id whenever the posting shows one).' using errcode = 'PT400';
    end if;
    if el in ('held', 'excluded') and why = '' then
      raise exception 'Give the reason for the %.', el using errcode = 'PT400';
    end if;
    insert into board.jobs (project_id, employer, employer_key, req_id, req_key, title, location, posting_url,
                            application_status, eligibility, eligibility_reason, evidence, verified_at, flags, created_by, updated_by)
    values (pid, trim(p ->> 'employer'), board._employer_key(p ->> 'employer'), nullif(trim(p ->> 'req_id'), ''),
            board._req_key(p ->> 'req_id', p ->> 'employer', p ->> 'title', p ->> 'posting_url'),
            left(coalesce(p ->> 'title', ''), 300), left(coalesce(p ->> 'location', ''), 200), left(coalesce(p ->> 'posting_url', ''), 1000),
            coalesce(st, 'unknown'), coalesce(el, 'unchecked'), left(why, 1000), ev,
            case when jsonb_array_length(ev) > 0 then now() end,
            case when nullif(trim(coalesce(p ->> 'req_id', '')), '') is null then array['ambiguous_identity'] else '{}' end,
            p_actor, p_actor)
    returning * into j;
    perform board._job_log(j.id, 'created', null, j.application_status || '/' || j.eligibility, why, p_actor, p_via);
    return board._job_view(j) || jsonb_build_object('created', true, 'verdict', board._job_verdict(j));
  end if;

  j := old;
  select * into j from board.jobs where id = old.id for update;
  -- Application status
  if st is not null and st <> j.application_status then
    if j.application_status in ('pending', 'submitted') and st in ('not_submitted', 'unknown') and not p_is_owner then
      raise exception 'J-% is % and cannot go back to %. Only Fernando can correct that, with a reason.', j.id, j.application_status, st using errcode = 'PT409';
    end if;
    if j.application_status = 'closed' and st <> 'submitted' and not p_is_owner then
      raise exception 'J-% is closed.', j.id using errcode = 'PT409';
    end if;
    if p_is_owner and why = '' and j.application_status in ('pending', 'submitted') then
      raise exception 'Give the reason for changing a % record.', j.application_status using errcode = 'PT400';
    end if;
    perform board._job_log(j.id, 'application_status', j.application_status, st, why, p_actor, p_via);
    j.application_status := st;
  end if;
  -- Eligibility
  if el is not null and el <> j.eligibility then
    if j.eligibility in ('held', 'excluded') then
      raise exception 'J-% is % (%). Holds and exclusions stay until Fernando or the Supervisor releases them with release_job.', j.id, j.eligibility, j.eligibility_reason
        using errcode = 'PT409';
    end if;
    if el in ('held', 'excluded') and why = '' then
      raise exception 'Give the reason for the %.', el using errcode = 'PT400';
    end if;
    perform board._job_log(j.id, 'eligibility', j.eligibility, el, why, p_actor, p_via);
    j.eligibility := el;
    j.eligibility_reason := left(why, 1000);
  end if;
  if coalesce(nullif(p ->> 'title', ''), j.title) <> j.title and j.title <> '' then
    perform board._job_log(j.id, 'title', j.title, p ->> 'title', 'Posting title changed (same requisition).', p_actor, p_via);
    j.flags := case when 'title_changed' = any (j.flags) then j.flags else j.flags || 'title_changed'::text end;
  end if;

  update board.jobs set
    application_status = j.application_status, eligibility = j.eligibility, eligibility_reason = j.eligibility_reason,
    title = coalesce(nullif(p ->> 'title', ''), title), location = coalesce(nullif(p ->> 'location', ''), location),
    posting_url = coalesce(nullif(p ->> 'posting_url', ''), posting_url),
    evidence = evidence || ev, verified_at = case when jsonb_array_length(ev) > 0 then now() else verified_at end,
    flags = j.flags, updated_by = p_actor, updated_at = now()
  where id = j.id returning * into j;
  return board._job_view(j) || jsonb_build_object('created', false, 'verdict', board._job_verdict(j));
end $$;

-- Release a hold or exclusion: Fernando or the project Supervisor, with a reason.
create function board._release_job(p_actor text, p_via text, p jsonb, p_is_owner boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  j   board.jobs := board._job_find(p);
  why text := trim(coalesce(p ->> 'reason', ''));
  to_ text := lower(coalesce(nullif(p ->> 'eligibility', ''), 'cleared'));
begin
  if j.id is null then
    raise exception 'Job not found.' using errcode = 'PT404';
  end if;
  if not (p_is_owner or board._is_sup(p_actor, j.project_id)) then
    raise exception 'Only Fernando or the project Supervisor can release a hold or exclusion.' using errcode = 'PT403';
  end if;
  if j.eligibility not in ('held', 'excluded') then
    raise exception 'J-% is % and has nothing to release.', j.id, j.eligibility using errcode = 'PT409';
  end if;
  if length(why) < 5 or to_ not in ('cleared', 'unchecked') then
    raise exception 'Say why it is released (reason) and to what: cleared or unchecked.' using errcode = 'PT400';
  end if;
  perform board._check_secrets(why);
  perform board._job_log(j.id, 'eligibility', j.eligibility, to_, 'RELEASE: ' || why, p_actor, p_via);
  update board.jobs set eligibility = to_, eligibility_reason = left('Released: ' || why, 1000), updated_by = p_actor, updated_at = now()
  where id = j.id returning * into j;
  return board._job_view(j) || jsonb_build_object('verdict', board._job_verdict(j));
end $$;

-- Is this a fresh lead? Read-only.
create function board._check_job(p jsonb) returns jsonb language plpgsql stable set search_path = '' as $$
declare
  j board.jobs := board._job_find(p);
begin
  return jsonb_build_object('fresh_lead', j.id is not null and j.application_status = 'not_submitted' and j.eligibility = 'cleared',
    'on_record', j.id is not null, 'verdict', board._job_verdict(j),
    'job', case when j.id is not null then board._job_view(j) end,
    'same_employer_other_reqs', (select coalesce(jsonb_agg(jsonb_build_object('ref', 'J-' || x.id, 'req_id', x.req_id, 'title', x.title,
        'application_status', x.application_status, 'eligibility', x.eligibility) order by x.id), '[]')
      from board.jobs x where x.employer_key = board._employer_key(p ->> 'employer') and x.id is distinct from j.id));
end $$;

-- Historical import: keeps each source row as given; never downgrades a recorded status; flags conflicts.
create function board._import_jobs(p_actor text, p_via text, p jsonb, p_is_owner boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  row  jsonb;
  j    board.jobs;
  made int := 0; merged int := 0; conflicts int := 0; ambiguous int := 0;
  st   text;
  res  jsonb;
  rank jsonb := '{"unknown":0,"not_submitted":1,"pending":2,"submitted":3,"closed":4}';
begin
  if jsonb_typeof(p -> 'rows') <> 'array' then
    raise exception 'Send rows: [{employer, req_id, title, application_status, eligibility, reason, posting_url, source}]' using errcode = 'PT400';
  end if;
  for row in select * from jsonb_array_elements(p -> 'rows') loop
    -- "not submitted" in an old list is not proof; imports record it as unknown unless the row says verified.
    st := lower(coalesce(nullif(row ->> 'application_status', ''), 'unknown'));
    if st not in ('not_submitted', 'pending', 'submitted', 'closed', 'unknown') then st := 'unknown'; end if;
    if st = 'not_submitted' and not coalesce((row ->> 'verified')::boolean, false) then st := 'unknown'; end if;
    j := board._job_find(row);
    if j.id is null then
      res := board._record_job(p_actor, p_via,
              (row - 'application_status' - 'eligibility') || jsonb_build_object('application_status', st,
                 'eligibility', coalesce(nullif(row ->> 'eligibility', ''), 'unchecked'),
                 'reason', coalesce(nullif(row ->> 'reason', ''), 'Imported from ' || coalesce(row ->> 'source', 'history'))), p_is_owner);
      select * into j from board.jobs where id = (res ->> 'id')::bigint;
      update board.jobs set original = jsonb_build_array(row) where id = j.id;
      made := made + 1;
      if 'ambiguous_identity' = any (j.flags) then ambiguous := ambiguous + 1; end if;
    else
      update board.jobs set original = coalesce(original, '[]'::jsonb) || jsonb_build_array(row) where id = j.id;
      if st <> j.application_status and st <> 'unknown' then
        if (rank ->> st)::int > (rank ->> j.application_status)::int and j.application_status in ('unknown', 'not_submitted', 'pending') then
          perform board._job_log(j.id, 'application_status', j.application_status, st, 'Import: ' || coalesce(row ->> 'source', 'history'), p_actor, p_via);
          update board.jobs set application_status = st, updated_at = now(), updated_by = p_actor where id = j.id;
        else
          update board.jobs set flags = case when 'import_conflict' = any (flags) then flags else flags || 'import_conflict'::text end where id = j.id;
          perform board._job_log(j.id, 'import_conflict', j.application_status, st, 'Import says ' || st || ' (' || coalesce(row ->> 'source', 'history') || '); record kept as ' || j.application_status || '.', p_actor, p_via);
          conflicts := conflicts + 1;
        end if;
      end if;
      if lower(coalesce(row ->> 'eligibility', '')) in ('held', 'excluded') and j.eligibility not in ('held', 'excluded') then
        perform board._job_log(j.id, 'eligibility', j.eligibility, lower(row ->> 'eligibility'), 'Import: ' || coalesce(row ->> 'reason', ''), p_actor, p_via);
        update board.jobs set eligibility = lower(row ->> 'eligibility'), eligibility_reason = left(coalesce(row ->> 'reason', 'Imported hold'), 1000) where id = j.id;
      end if;
      merged := merged + 1;
    end if;
  end loop;
  return jsonb_build_object('created', made, 'merged', merged, 'conflicts_flagged', conflicts, 'ambiguous_identity', ambiguous);
end $$;

create function board._list_jobs(p jsonb) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(board._job_view(j) - 'history' order by j.updated_at desc), '[]') from (
    select * from board.jobs j
    where (nullif(p ->> 'application_status', '') is null or j.application_status = p ->> 'application_status')
      and (nullif(p ->> 'eligibility', '') is null or j.eligibility = p ->> 'eligibility')
      and (nullif(p ->> 'employer', '') is null or j.employer_key like '%' || board._employer_key(p ->> 'employer') || '%')
      and (nullif(p ->> 'flag', '') is null or (p ->> 'flag') = any (j.flags))
    order by j.updated_at desc limit least(coalesce(nullif(p ->> 'limit', '')::int, 200), 1000)) j
$$;

-- Plain Markdown reports generated from the records: the application tracker and the holds/exclusions list.
create function board._job_report(p_kind text) returns text language sql stable set search_path = '' as $$
  select case lower(coalesce(p_kind, 'tracker'))
  when 'holds' then
    E'# Holds and exclusions\n\nGenerated ' || to_char(now() at time zone 'utc', 'YYYY-MM-DD HH24:MI') || E' UTC from the board''s job records. Each stays until Fernando or the Supervisor releases it.\n\n'
    || '| Ref | Employer | Req | Title | Eligibility | Reason | Since | By |' || E'\n|---|---|---|---|---|---|---|---|\n'
    || coalesce((select string_agg(format('| J-%s | %s | %s | %s | %s | %s | %s | %s |', j.id, j.employer, coalesce(j.req_id, '?'), j.title,
         upper(j.eligibility), replace(j.eligibility_reason, '|', '/'),
         (select to_char(max(d.at), 'YYYY-MM-DD') from board.job_decisions d where d.job_id = j.id and d.field in ('eligibility', 'created')),
         (select d.author from board.job_decisions d where d.job_id = j.id and d.field in ('eligibility', 'created') order by d.id desc limit 1)),
         E'\n' order by j.employer_key, j.req_key) from board.jobs j where j.eligibility in ('held', 'excluded')), '(none)')
  else
    E'# Application tracker\n\nGenerated ' || to_char(now() at time zone 'utc', 'YYYY-MM-DD HH24:MI') || E' UTC from the board''s job records (employer + requisition id).\n'
    || (select string_agg(format(E'\n## %s (%s)\n\n| Ref | Employer | Req | Title | Eligibility | Evidence | Verified | Flags |\n|---|---|---|---|---|---|---|---|\n%s',
           initcap(replace(s, '_', ' ')), (select count(*) from board.jobs where application_status = s),
           coalesce((select string_agg(format('| J-%s | %s | %s | %s | %s | %s | %s | %s |', j.id, j.employer, coalesce(j.req_id, '?'), j.title, j.eligibility,
                       coalesce(j.evidence -> -1 ->> 'url', j.posting_url, ''), coalesce(to_char(j.verified_at, 'YYYY-MM-DD'), ''), array_to_string(j.flags, ', ')),
                     E'\n' order by j.employer_key, j.req_key) from board.jobs j where j.application_status = s), '(none)')), '')
        from unnest(array['submitted', 'pending', 'not_submitted', 'unknown', 'closed']) s)
  end
$$;

-- ---------------------------------------------------------------- entry points (wrap the 0023 / 0022 layers)
alter function public.board_agent(text, text, jsonb, text) set schema board;
alter function board.board_agent(text, text, jsonb, text) rename to _agent_job;
alter function public.board_owner(text, text, jsonb, text) set schema board;
alter function board.board_owner(text, text, jsonb, text) rename to _owner_job;
revoke execute on function board._agent_job(text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function board._owner_job(text, text, jsonb, text) from public, anon, authenticated;

create function public.board_agent(p_key text, p_action text, p_args jsonb default '{}', p_via text default 'api')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'api'), 200);
  a   board.agents;
begin
  if act in ('check_job', 'record_job', 'release_job', 'import_jobs', 'list_jobs', 'get_job', 'job_report') then
    a := board._agent(p_key);
    if not board._can_access_project(a.id, board._project_id('job-search')) then
      raise exception 'Job records belong to the job-search project; you are not on it.' using errcode = 'PT403';
    end if;
  end if;
  case act
  when 'check_job' then return board._check_job(p);
  when 'record_job' then return board._record_job(a.id, via, p, false);
  when 'release_job' then return board._release_job(a.id, via, p, false);
  when 'import_jobs' then return board._import_jobs(a.id, via, p, false);
  when 'list_jobs' then return jsonb_build_object('jobs', board._list_jobs(p));
  when 'get_job' then return board._check_job(p);
  when 'job_report' then return jsonb_build_object('kind', coalesce(p ->> 'kind', 'tracker'), 'markdown', board._job_report(p ->> 'kind'));
  else return board._agent_job(p_key, p_action, p, via);
  end case;
end $$;

create function public.board_owner(p_token text, p_action text, p_args jsonb default '{}', p_via text default 'dashboard')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  act text := lower(coalesce(p_action, ''));
  p   jsonb := coalesce(p_args, '{}'::jsonb);
  via text := left(coalesce(p_via, 'dashboard'), 200);
begin
  if act in ('check_job', 'record_job', 'release_job', 'import_jobs', 'list_jobs', 'get_job', 'job_report') then
    perform board._owner(p_token);
  end if;
  case act
  when 'check_job', 'get_job' then return board._check_job(p);
  when 'record_job' then return board._record_job('fernando', via, p, true);
  when 'release_job' then return board._release_job('fernando', via, p, true);
  when 'import_jobs' then return board._import_jobs('fernando', via, p, true);
  when 'list_jobs' then return jsonb_build_object('jobs', board._list_jobs(p));
  when 'job_report' then return jsonb_build_object('kind', coalesce(p ->> 'kind', 'tracker'), 'markdown', board._job_report(p ->> 'kind'));
  else return board._owner_job(p_token, p_action, p, via);
  end case;
end $$;

revoke execute on function public.board_agent(text, text, jsonb, text) from public;
revoke execute on function public.board_owner(text, text, jsonb, text) from public;
grant  execute on function public.board_agent(text, text, jsonb, text) to anon, authenticated;
grant  execute on function public.board_owner(text, text, jsonb, text) to anon, authenticated;
