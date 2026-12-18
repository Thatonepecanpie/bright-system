-- Fast file list. The dashboard snapshot took ~7 s because _list_files selected whole file rows, which
-- made Postgres load every file's full content (large PDFs, long Markdown) just to list names and sizes.
-- The web dashboard's API role stops queries at 3 s, so the GitHub Pages copy never loaded.
-- Same output as before (0004); the content column is simply never read.

create or replace function board._list_files(p_agent text, p jsonb) returns jsonb language plpgsql stable set search_path = '' as $$
declare r jsonb; only_project boolean := nullif(p ->> 'project', '') is not null; pid bigint;
begin
  if only_project then pid := board._file_project(p); end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'project', coalesce(pr.slug, 'shared'),
           'path', f.path, 'mime', f.mime, 'encoding', f.encoding, 'size_bytes', f.size_bytes, 'version', f.version,
           'note', f.note, 'created_by', f.created_by, 'updated_by', f.updated_by, 'updated_at', f.updated_at,
           'deleted_at', f.deleted_at, 'deleted_by', f.deleted_by)
         order by f.project_id nulls first, lower(f.path)), '[]') into r
  from (select x.id, x.project_id, x.path, x.mime, x.encoding, x.size_bytes, x.version, x.note, x.created_by,
               x.updated_by, x.updated_at, x.deleted_at, x.deleted_by
        from board.files x
        where x.deleted_at is null
          and (p_agent is null or board._can_access_project(p_agent, x.project_id))
          and (not only_project or coalesce(x.project_id, 0) = coalesce(pid, 0))
        order by x.project_id nulls first, lower(x.path) limit 1000) f
  left join board.projects pr on pr.id = f.project_id;
  return r;
end $$;
