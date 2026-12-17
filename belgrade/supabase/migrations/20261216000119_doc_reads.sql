-- Panel of 300, round 1 security and ZZPL items.
-- 1 A document file opens only through open_document(): it logs who opened what, and gives a 2-minute read grant.
--   Staff: payslips need the PIN every time; other own documents need the PIN once per 10 minutes (decision 4).
--   Group HR and the owner (2-step session): no PIN, but every opening is logged.
-- 2 Leavers: sign-in still works for 90 days after the last day (decision 20), then the person no longer counts as staff.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000119'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000119 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.people add column if not exists docs_pin_at timestamptz;

create table if not exists public.doc_reads (
  id bigint generated always as identity primary key,
  doc_id uuid not null references public.hr_documents(id) on delete cascade,
  file_path text not null,
  person_id uuid,                      -- whose document it is
  reader_id uuid,                      -- who opened it (people.id)
  reader_uid uuid not null,            -- auth user, for the storage policy
  as_hr boolean not null default false,
  opened_at timestamptz not null default now(),
  until timestamptz not null
);
create index if not exists doc_reads_grant on public.doc_reads (reader_uid, file_path, until);
create index if not exists doc_reads_person on public.doc_reads (person_id, opened_at desc);
alter table public.doc_reads enable row level security;
alter table public.doc_reads force row level security;
revoke all on public.doc_reads from public, anon, authenticated;
grant select on public.doc_reads to authenticated;
drop policy if exists doc_reads_sel on public.doc_reads;
-- the person sees who opened their documents; group HR sees all
create policy doc_reads_sel on public.doc_reads for select to authenticated
  using (app.docs_hr() or person_id = app.me());

-- 'ok' = the file can be read for 2 minutes; 'pin' = enter the PIN; 'wrong' = wrong PIN
create or replace function public.open_document(doc uuid, pin text default null) returns text
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d public.hr_documents; me uuid := app.me(); hr boolean := app.docs_hr();
begin
  select * into d from public.hr_documents where id = doc and removed_at is null;
  if d.id is null or auth.uid() is null then raise exception 'This document is not there' using errcode = '42501'; end if;
  if not hr then
    if d.person_id is distinct from me or not app.docs_unlocked()
       or (d.kind = 'payslip' and d.delivery <> 'app') then
      raise exception 'This document is not there' using errcode = '42501';
    end if;
    if d.kind = 'payslip' or coalesce((select docs_pin_at from public.people where id = me), '-infinity') < now() - interval '10 minutes' then
      if pin is null and exists (select 1 from public.staff_pins where person_id = me) then return 'pin'; end if;
      if not app.check_my_pin(pin) then return 'wrong'; end if;
      update public.people set docs_pin_at = now() where id = me;
    end if;
    if d.kind = 'payslip' then
      update public.hr_documents set received_at = now() where id = doc and received_at is null;
    end if;
  end if;
  insert into public.doc_reads (doc_id, file_path, person_id, reader_id, reader_uid, as_hr, until)
  values (d.id, d.file_path, d.person_id, me, auth.uid(), hr and d.person_id is distinct from me, now() + interval '2 minutes');
  return 'ok';
end $$;
revoke all on function public.open_document(uuid, text) from public, anon;
grant execute on function public.open_document(uuid, text) to authenticated;

-- unlocking with the PIN also opens documents for the next 10 minutes
create or replace function public.unlock_my_documents(pin text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me();
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if app.docs_unlocked() then return true; end if;
  if (select docs_locked from public.people where id = pid) then
    raise exception 'Your documents are locked because your PIN was set by someone else. Ask HR to unlock them.' using errcode = '42501';
  end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.people set docs_ok_at = now(), docs_pin_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'OWN DOCUMENTS OPENED', jsonb_build_object('person_id', pid));
  return true;
end $$;

-- the old payslip call now also gives the read grant
create or replace function public.open_payslip(doc uuid, pin text default null) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d public.hr_documents;
begin
  select * into d from public.hr_documents where id = doc and removed_at is null and kind = 'payslip';
  if d.id is null or d.person_id is distinct from app.me() or d.delivery <> 'app' or not app.docs_unlocked() then
    raise exception 'This payslip is not there' using errcode = '42501';
  end if;
  return public.open_document(doc, coalesce(pin, '')) = 'ok';
end $$;

-- Storage: a file is read only with a live grant from open_document
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists hr_docs_read on storage.objects';
    execute $p$create policy hr_docs_read on storage.objects for select to authenticated
      using (bucket_id = 'hr-docs' and exists (select 1 from public.doc_reads r
                                                where r.reader_uid = auth.uid() and r.file_path = name and r.until > now()))$p$;
  end if;
end $$;

-- Leavers: 90 days after the last day the sign-in no longer belongs to anyone on the staff list
CREATE OR REPLACE FUNCTION app.me() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select id from public.people where user_id = auth.uid()
    and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date - 90)
$$;

commit;
