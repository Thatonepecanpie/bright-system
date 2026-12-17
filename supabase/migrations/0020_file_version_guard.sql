-- Files: no more silent overwrites (spec item 5).
-- Replacing an existing file now needs expected_version (the version you read). If someone saved in
-- between, the write is refused, nothing is lost: the stored file stays as it is and your proposed
-- text is kept in board.file_conflicts for reconciliation, and the reply carries the current version.
-- Two targeted modes avoid rewriting big documents:
--   mode "append"  adds text at the end of the file, or at the end of one section (section = the exact
--                  heading line, e.g. "## Holds"). Safe without expected_version: nothing is replaced.
--   mode "section" replaces the body of one section. Needs expected_version, or expected_section_sha256
--                  (sha256 hex of that section's body as you read it, trailing blank lines ignored), so edits
--                  to other sections do not block it.
-- A refused write returns {"saved": false, ...} instead of raising, so the conflict record survives;
-- the API turns that into HTTP 409.

create table board.file_conflicts (
  id                bigint generated always as identity primary key,
  file_id           bigint not null references board.files (id),
  base_version      int,
  current_version   int not null,
  mode              text not null,
  section           text,
  proposed_content  text not null,
  encoding          text not null,
  note              text not null default '',
  proposed_by       text not null,
  proposed_at       timestamptz not null default now(),
  resolved_at       timestamptz,
  resolved_by       text,
  resolution        text
);
alter table board.file_conflicts enable row level security;

-- Locates a Markdown section: the line that equals p_heading (trimmed), through the line before the next
-- heading of the same or a higher level. Returns {start, stop} as 1-based line numbers (body = start+1..stop),
-- or null when the heading is not found.
create function board._md_section(p_lines text[], p_heading text) returns int[]
language plpgsql immutable set search_path = '' as $$
declare
  h     text := trim(coalesce(p_heading, ''));
  lvl   int := length(substring(trim(coalesce(p_heading, '')) from '^#+'));
  i     int;
  j     int;
  n     int := coalesce(array_length(p_lines, 1), 0);
begin
  if h = '' or lvl is null or lvl = 0 then
    return null;
  end if;
  for i in 1 .. n loop
    if trim(p_lines[i]) = h then
      j := i + 1;
      while j <= n and coalesce(length(substring(p_lines[j] from '^(#+)\s')), 0) not between 1 and lvl loop
        j := j + 1;
      end loop;
      return array[i, j - 1];
    end if;
  end loop;
  return null;
end $$;

-- Fingerprint of a section body as read: sha256 hex of its lines, trailing blank lines ignored.
create function board._section_sha256(p_lines text[], p_pos int[]) returns text
language sql immutable set search_path = '' as $$
  select encode(extensions.digest(rtrim(array_to_string(coalesce(p_lines[p_pos[1] + 1:p_pos[2]], '{}'::text[]), E'\n'), E'\n\r\t '), 'sha256'), 'hex')
$$;

create or replace function board._write_file(p_actor text, p_via text, p jsonb, p_is_owner boolean)
returns jsonb language plpgsql set search_path = '' as $$
declare
  pid   bigint := board._file_project(p);
  pth   text := board._clean_path(p ->> 'path');
  enc   text := lower(coalesce(nullif(p ->> 'encoding', ''), 'utf8'));
  body  text := coalesce(p ->> 'content', '');
  nt    text := left(coalesce(p ->> 'note', ''), 500);
  md    text := lower(coalesce(nullif(p ->> 'mode', ''), 'replace'));
  sect  text := nullif(trim(coalesce(p ->> 'section', '')), '');
  expv  int := nullif(regexp_replace(coalesce(p ->> 'expected_version', ''), '[^0-9]', '', 'g'), '')::int;
  expsh text := lower(nullif(trim(coalesce(p ->> 'expected_section_sha256', '')), ''));
  mt    text;
  sz    int;
  f     board.files;
  lines text[];
  pos   int[];
  cur   text;
  cid   bigint;
  why   text;
  j     int;
begin
  if pth = '' then
    raise exception 'A path is required, for example "notes/plan.md".' using errcode = 'PT400';
  end if;
  if pth !~ '^[A-Za-z0-9][A-Za-z0-9._ ()/-]{0,199}$' or pth ~ '\.\.' or pth ~ '/$' then
    raise exception 'Paths may use letters, digits, spaces, . _ - ( ) and / for folders, up to 200 characters.' using errcode = 'PT400';
  end if;
  if not p_is_owner and not board._can_access_project(p_actor, pid) then
    raise exception 'That folder belongs to a project you are not on. Use "shared" for cross-project files.' using errcode = 'PT403';
  end if;
  if enc not in ('utf8', 'base64') then
    raise exception 'encoding must be "utf8" (text) or "base64" (binary).' using errcode = 'PT400';
  end if;
  if md not in ('replace', 'append', 'section') then
    raise exception 'mode must be "replace" (default), "append" or "section".' using errcode = 'PT400';
  end if;
  if md <> 'replace' and enc <> 'utf8' then
    raise exception 'append and section updates work on text files only.' using errcode = 'PT400';
  end if;
  if md = 'section' and sect is null then
    raise exception 'mode "section" needs "section": the exact heading line, e.g. "## Holds".' using errcode = 'PT400';
  end if;
  if enc = 'utf8' then perform board._check_password_text(body); end if;
  perform board._check_password_text(nt);

  select * into f from board.files
  where coalesce(project_id, 0) = coalesce(pid, 0) and lower(path) = lower(pth) and deleted_at is null for update;

  -- Decide the new content, or refuse.
  if not found then
    if md = 'section' then
      raise exception 'File % does not exist yet; create it with mode "replace" or "append".', pth using errcode = 'PT404';
    end if;
    if expv is not null and expv <> 0 then
      why := format('%s does not exist (you expected version %s). It may have been moved to the trash.', pth, expv);
      raise exception '%', why using errcode = 'PT409';
    end if;
    cur := case when md = 'append' and sect is not null then sect || E'\n' || body else body end;
  elsif md = 'replace' then
    if expv is null then
      why := format('%s already exists (version %s). Read it first and send "expected_version": %s, or use mode "append" / "section" to change one part.',
                    f.path, f.version, f.version);
    elsif expv <> f.version then
      why := format('%s changed since you read it: you expected version %s, it is now version %s (saved by %s). Your text was kept as conflict #%%s; read the current version and merge.',
                    f.path, expv, f.version, f.updated_by);
    end if;
    cur := body;
  else
    lines := string_to_array(f.content, E'\n');
    if md = 'append' then
      if sect is null then
        cur := f.content || case when f.content = '' or right(f.content, 1) = E'\n' then '' else E'\n' end || body;
      else
        pos := board._md_section(lines, sect);
        if pos is null then
          cur := f.content || case when f.content = '' or right(f.content, 1) = E'\n' then '' else E'\n' end || E'\n' || sect || E'\n' || body;
        else
          -- insert after the last non-blank line of the section
          while pos[2] > pos[1] and trim(lines[pos[2]]) = '' loop pos[2] := pos[2] - 1; end loop;
          cur := array_to_string(lines[1:pos[2]] || string_to_array(body, E'\n') || coalesce(lines[pos[2] + 1:], '{}'::text[]), E'\n');
        end if;
      end if;
    else -- section replace
      pos := board._md_section(lines, sect);
      if pos is null then
        raise exception 'Section "%" not found in %. Use mode "append" with this section to create it.', sect, f.path using errcode = 'PT404';
      end if;
      if expv is null and expsh is null then
        why := format('Replacing section "%s" of %s needs "expected_version": %s or "expected_section_sha256" of the section as you read it.', sect, f.path, f.version);
      elsif expsh is not null
            and expsh <> board._section_sha256(lines, pos) then
        why := format('Section "%s" of %s changed since you read it (now version %s, saved by %s). Your text was kept as conflict #%%s.', sect, f.path, f.version, f.updated_by);
      elsif expsh is null and expv <> f.version then
        why := format('%s changed since you read it: you expected version %s, it is now version %s (saved by %s). Your text was kept as conflict #%%s; read the current version and merge.',
                      f.path, expv, f.version, f.updated_by);
      end if;
      -- keep the blank lines that separated the section from the next heading
      j := 0;
      while pos[2] - j > pos[1] and trim(lines[pos[2] - j]) = '' loop j := j + 1; end loop;
      cur := array_to_string(lines[1:pos[1]] || string_to_array(rtrim(body, E'\n'), E'\n')
                             || array_fill(''::text, array[j]) || coalesce(lines[pos[2] + 1:], '{}'::text[]), E'\n');
    end if;
  end if;

  -- Refused: keep the proposal, leave the file alone, tell the caller what is current.
  if why is not null then
    if position('#%s' in why) > 0 then
      insert into board.file_conflicts (file_id, base_version, current_version, mode, section, proposed_content, encoding, note, proposed_by)
      values (f.id, expv, f.version, md, sect, body, enc, nt, p_actor) returning id into cid;
      why := replace(why, '#%s', '#' || cid);
      perform board._log(p_actor, p_via, pid, null, 'file_conflict',
        jsonb_build_object('file_id', f.id, 'path', f.path, 'expected_version', expv, 'current_version', f.version, 'conflict_id', cid));
    end if;
    return jsonb_build_object('saved', false, 'error', why, 'conflict_id', cid, 'current_version', f.version,
      'current_updated_by', f.updated_by, 'current_updated_at', f.updated_at,
      'current_content', case when f.encoding = 'utf8' and f.size_bytes <= 200000 then f.content end,
      'file', board._file_meta(f));
  end if;

  sz := case when enc = 'utf8' then octet_length(cur) else (length(regexp_replace(cur, '\s', '', 'g')) * 3 / 4) end;
  if sz > 5242880 then
    raise exception 'Files are limited to 5 MB.' using errcode = 'PT400';
  end if;
  if f.id is not null then
    mt := coalesce(nullif(p ->> 'mime', ''), f.mime);
    update board.files set content = cur, encoding = enc, mime = mt, size_bytes = sz, version = version + 1,
      note = nt, updated_by = p_actor, updated_at = now()
    where id = f.id returning * into f;
  else
    mt := coalesce(nullif(p ->> 'mime', ''),
      case when pth ~* '\.md$' then 'text/markdown' when pth ~* '\.csv$' then 'text/csv' when pth ~* '\.json$' then 'application/json'
           when pth ~* '\.html?$' then 'text/html' when pth ~* '\.txt$' then 'text/plain' when pth ~* '\.pdf$' then 'application/pdf'
           when pth ~* '\.png$' then 'image/png' when pth ~* '\.jpe?g$' then 'image/jpeg'
           when enc = 'utf8' then 'text/plain' else 'application/octet-stream' end);
    insert into board.files (project_id, path, mime, encoding, content, size_bytes, note, created_by, updated_by)
    values (pid, pth, mt, enc, cur, sz, nt, p_actor, p_actor) returning * into f;
  end if;
  insert into board.file_versions (file_id, version, mime, encoding, content, size_bytes, note, written_by)
  values (f.id, f.version, f.mime, f.encoding, f.content, f.size_bytes, f.note, p_actor);

  perform board._log(p_actor, p_via, pid, null, 'file_saved',
    jsonb_build_object('file_id', f.id, 'path', f.path, 'version', f.version, 'size_bytes', f.size_bytes, 'mode', md));
  return board._file_meta(f) || jsonb_build_object('saved', true);
end $$;
