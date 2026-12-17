-- HR phase 5: HR documents (contract, annexes, ID, bank account, certificates, CV), kept privately per person.
-- * Group HR and owners see and add everything (decision 4: Tamara has full group HR).
-- * The person sees their own, only after confirming with their PIN; a PIN reset by someone else locks them
--   again until the person confirms (decision 6). The app opens them only on a phone marked "my own".
-- * GMs and managers see no documents. A GM can print a "valid until" list (names, kind, date), never the files (decision 10).
-- * Agency staff have no HR documents (decision 8). Retention comes later; no backups yet (decisions 3, 1).
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000110'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000110 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.people add column if not exists docs_ok_at timestamptz;

create table if not exists public.hr_documents (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null references public.people(id) on delete cascade,
  kind text not null check (kind in ('contract', 'annex', 'id_card', 'bank', 'certificate', 'health', 'permit', 'cv', 'other')),
  title text not null check (length(title) between 1 and 120),
  file_path text not null unique,
  mime text not null check (mime in ('application/pdf', 'image/jpeg', 'image/png')),
  size_bytes int check (size_bytes between 1 and 10485760),
  valid_until date,
  uploaded_by uuid references public.people(id),
  uploaded_at timestamptz not null default now(),
  removed_at timestamptz,
  removed_by uuid references public.people(id)
);
create index if not exists hr_documents_person on public.hr_documents (person_id) where removed_at is null;

-- My documents are open to me once I confirmed with my PIN, and not since someone else reset my PIN.
create or replace function app.docs_unlocked() returns boolean
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select coalesce((select p.docs_ok_at is not null
                     and not exists (select 1 from public.staff_pins sp where sp.person_id = p.id
                                     and sp.set_by is distinct from p.id and sp.set_at > p.docs_ok_at)
                   from public.people p where p.id = app.me()), false)
$$;
revoke all on function app.docs_unlocked() from public;
grant execute on function app.docs_unlocked() to authenticated;

create or replace function app.docs_hr() returns boolean
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$ select (app.is_group_hr() or app.is_owner()) and app.strong_session() $$;
revoke all on function app.docs_hr() from public;
grant execute on function app.docs_hr() to authenticated;

alter table public.hr_documents enable row level security;
alter table public.hr_documents force row level security;
drop policy if exists hr_documents_sel on public.hr_documents;
create policy hr_documents_sel on public.hr_documents for select to authenticated
  using (removed_at is null and (app.docs_hr() or (person_id = app.me() and app.docs_unlocked())));
revoke all on public.hr_documents from anon, authenticated;
grant select on public.hr_documents to authenticated;   -- written only through the functions below
drop trigger if exists audit on public.hr_documents;
create trigger audit after insert or delete or update on public.hr_documents for each row execute function app.audit();

-- Group HR adds a document after uploading the file to hr-docs/<person>/.
create or replace function public.add_hr_document(pid uuid, kind text, title text, path text, mime text, size_bytes int, valid_until date default null) returns uuid
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare p public.people; did uuid;
begin
  if not app.docs_hr() then raise exception 'Only group HR adds HR documents' using errcode = '42501'; end if;
  select * into p from public.people where id = pid;
  if p.id is null then raise exception 'This person is not on the list'; end if;
  if p.agency then raise exception 'Agency staff have no HR documents here; their agency keeps them'; end if;
  if path !~ ('^' || pid || '/[a-z_]+-[0-9]+\.(pdf|jpg|png)$') then raise exception 'That file does not belong to this person'; end if;
  insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes, valid_until, uploaded_by)
  values (pid, kind, trim(title), path, mime, size_bytes, valid_until, app.me()) returning id into did;
  return did;
end $$;
revoke all on function public.add_hr_document(uuid, text, text, text, text, int, date) from public, anon;
grant execute on function public.add_hr_document(uuid, text, text, text, text, int, date) to authenticated;

-- Change the title or the valid-until date.
create or replace function public.edit_hr_document(doc uuid, title text, valid_until date) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.docs_hr() then raise exception 'Only group HR changes HR documents' using errcode = '42501'; end if;
  update public.hr_documents d set title = trim(edit_hr_document.title), valid_until = edit_hr_document.valid_until where d.id = doc and d.removed_at is null;
  if not found then raise exception 'This document is not there'; end if;
end $$;
revoke all on function public.edit_hr_document(uuid, text, date) from public, anon;
grant execute on function public.edit_hr_document(uuid, text, date) to authenticated;

-- Remove: the row stays (who removed it and when), the file is deleted.
create or replace function public.remove_hr_document(doc uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare d public.hr_documents;
begin
  if not app.docs_hr() then raise exception 'Only group HR removes HR documents' using errcode = '42501'; end if;
  update public.hr_documents set removed_at = now(), removed_by = app.me() where id = doc and removed_at is null returning * into d;
  if d.id is null then raise exception 'This document is not there'; end if;
  begin
    perform set_config('storage.allow_delete_query', 'true', true);
    delete from storage.objects where bucket_id = 'hr-docs' and name = d.file_path;
  exception when others then
    raise notice 'File kept in storage (%).', sqlerrm;
  end;
end $$;
revoke all on function public.remove_hr_document(uuid) from public, anon;
grant execute on function public.remove_hr_document(uuid) to authenticated;

-- The person opens their own documents with their PIN, once (again after someone else resets the PIN).
create or replace function public.unlock_my_documents(pin text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me();
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if app.docs_unlocked() then return true; end if;
  if not app.check_my_pin(pin) then raise exception 'Wrong PIN.' using errcode = '28P01'; end if;
  update public.people set docs_ok_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'OWN DOCUMENTS OPENED', jsonb_build_object('person_id', pid));
  return true;
end $$;
revoke all on function public.unlock_my_documents(text) from public, anon;
grant execute on function public.unlock_my_documents(text) to authenticated;

-- What the person sees on My details: how many documents, and whether they are locked.
create or replace function public.my_documents_state() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object('count', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null),
                            'unlocked', app.docs_unlocked())
$$;
revoke all on function public.my_documents_state() from public, anon;
grant execute on function public.my_documents_state() to authenticated;

-- The GM's printable "valid until" list: names, kind and dates only, never the files.
create or replace function public.doc_valid_until(rid uuid)
    returns table (person_id uuid, full_name text, kind text, title text, valid_until date)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select p.id, p.full_name, d.kind, d.title, d.valid_until
  from public.hr_documents d join public.people p on p.id = d.person_id
  where d.removed_at is null and d.valid_until is not null and p.restaurant_id = rid
    and (p.end_date is null or p.end_date >= current_date)
    and app.can(rid, 'hr_records', 2)
  order by d.valid_until, p.full_name
$$;
revoke all on function public.doc_valid_until(uuid) from public, anon;
grant execute on function public.doc_valid_until(uuid) to authenticated;

-- Files: private bucket, folder per person. Group HR adds and reads; the person reads their own once unlocked.
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('hr-docs', 'hr-docs', false, 10485760, array['application/pdf', 'image/jpeg', 'image/png'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists hr_docs_read on storage.objects';
    execute 'drop policy if exists hr_docs_add on storage.objects';
    execute $p$create policy hr_docs_read on storage.objects for select to authenticated
      using (bucket_id = 'hr-docs' and (app.docs_hr()
             or (app.try_uuid((storage.foldername(name))[1]) = app.me() and app.docs_unlocked()
                 and exists (select 1 from public.hr_documents d where d.file_path = name and d.removed_at is null))))$p$;
    execute $p$create policy hr_docs_add on storage.objects for insert to authenticated
      with check (bucket_id = 'hr-docs' and app.docs_hr() and app.try_uuid((storage.foldername(name))[1]) is not null)$p$;
  end if;
end $$;

commit;
