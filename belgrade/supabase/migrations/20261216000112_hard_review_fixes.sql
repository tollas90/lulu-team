-- Hardest review (16 Dec), package 1: the proven security holes.
-- 1 The colleagues list could be written through (a waiter could add people to any restaurant): read only now.
-- 2 A wrong PIN inside the app was rolled back with the error, so the 5-try lock never counted:
--   the PIN-confirm functions now return false (or null) on a wrong PIN instead of raising, so the count is kept.
-- 3 Whoever sets someone's PIN could open that person's documents: after a PIN set by someone else,
--   documents and payslips stay locked until group HR unlocks them.
-- 4 One payslip of a kind per person and month (a retried upload cannot make a second one).
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000112'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000112 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1
revoke all on public.colleagues from anon, authenticated;
grant select on public.colleagues to authenticated;

-- 3
alter table public.people add column if not exists docs_locked boolean not null default false;

create or replace function app.lock_docs_on_pin_set() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if new.set_by is not null and new.set_by <> new.person_id
     and (tg_op = 'INSERT' or new.set_at is distinct from old.set_at or new.pin_hash is distinct from old.pin_hash and new.must_change) then
    update public.people set docs_locked = true, docs_ok_at = null where id = new.person_id;
  end if;
  return new;
end $$;
revoke all on function app.lock_docs_on_pin_set() from public;
drop trigger if exists lock_docs on public.staff_pins;
create trigger lock_docs after insert or update on public.staff_pins for each row execute function app.lock_docs_on_pin_set();

-- PINs someone else set and the person has not changed yet: that someone knows them.
update public.people p set docs_locked = true, docs_ok_at = null
  from public.staff_pins sp where sp.person_id = p.id and sp.must_change and sp.set_by is distinct from sp.person_id;

create or replace function app.docs_unlocked() returns boolean
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select coalesce((select p.docs_ok_at is not null and not p.docs_locked
                     and not exists (select 1 from public.staff_pins sp where sp.person_id = p.id
                                     and sp.set_by is distinct from p.id and sp.set_at > p.docs_ok_at)
                   from public.people p where p.id = app.me()), false)
$$;

create or replace function public.hr_unlock_documents(pid uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.docs_hr() then raise exception 'Only group HR unlocks documents' using errcode = '42501'; end if;
  update public.people set docs_locked = false where id = pid;
  if not found then raise exception 'This person is not on the list'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'DOCUMENTS UNLOCKED BY HR', jsonb_build_object('person_id', pid));
end $$;
revoke all on function public.hr_unlock_documents(uuid) from public, anon;
grant execute on function public.hr_unlock_documents(uuid) to authenticated;

-- 2 (and 3): wrong PIN -> false, so the failed count commits.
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
  update public.people set docs_ok_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'OWN DOCUMENTS OPENED', jsonb_build_object('person_id', pid));
  return true;
end $$;

create or replace function public.consent_payslips(pin text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me();
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.people set payslip_consent_at = coalesce(payslip_consent_at, now()) where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'PAYSLIP CONSENT', jsonb_build_object('person_id', pid, 'at', now()));
  return true;
end $$;

create or replace function public.open_payslip(doc uuid, pin text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare d public.hr_documents;
begin
  select * into d from public.hr_documents where id = doc and removed_at is null and kind = 'payslip';
  if d.id is null or d.person_id is distinct from app.me() or d.delivery <> 'app' or not app.docs_unlocked() then
    raise exception 'This payslip is not there' using errcode = '42501';
  end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.hr_documents set received_at = now() where id = doc and received_at is null;
  return true;
end $$;

create or replace function public.confirm_leave_letter(letter uuid, pin text default null) returns timestamptz
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare l record;
begin
  select * into l from public.leave_letters where id = letter for update;
  if l is null or l.person_id is distinct from app.me() then raise exception 'This letter is not yours.' using errcode = '42501'; end if;
  if l.voided_at is not null then raise exception 'This letter was replaced. Open the newest one.' using errcode = '22023'; end if;
  if l.received_at is not null then return l.received_at; end if;
  if not app.check_my_pin(pin) then return null; end if;
  update public.leave_letters set received_at = now(), received_how = 'app' where id = letter;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'leave_letters', letter::text, 'RECEIVED', jsonb_build_object('person_id', l.person_id, 'restaurant_id', l.restaurant_id, 'fingerprint', l.fingerprint));
  return now();
end $$;

create or replace function public.confirm_privacy(pin text default null) returns timestamptz
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me(); seen timestamptz;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select privacy_seen_at into seen from public.people where id = pid;
  if seen is not null then return seen; end if;
  if not app.check_my_pin(pin) then return null; end if;
  update public.people set privacy_seen_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'PRIVACY SHEET CONFIRMED', jsonb_build_object('person_id', pid, 'wording', 1));
  return now();
end $$;

create or replace function public.my_documents_state() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object(
    'count', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and (kind <> 'payslip' or delivery = 'app')),
    'payslips', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and kind = 'payslip' and delivery = 'app'),
    'unlocked', app.docs_unlocked(),
    'hr_locked', coalesce((select docs_locked from public.people where id = app.me()), false),
    'consent', (select payslip_consent_at from public.people where id = app.me()),
    'agency', coalesce((select agency from public.people where id = app.me()), false))
$$;

-- 4
create unique index if not exists hr_documents_one_payslip on public.hr_documents (person_id, pay_month, slip_kind)
  where kind = 'payslip' and removed_at is null and slip_kind in ('pay', 'advance');

create or replace function public.add_payslip(pid uuid, p_month date, p_kind text, path text, size_bytes int) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare p public.people; m0 date := date_trunc('month', p_month)::date; how text; did uuid;
begin
  if not app.docs_hr() then raise exception 'Only group HR publishes payslips' using errcode = '42501'; end if;
  select * into p from public.people where id = pid;
  if p.id is null then raise exception 'This person is not on the list'; end if;
  if p.agency then raise exception 'Agency staff are paid by their agency; no payslips here'; end if;
  if path !~ ('^' || pid || '/payslip-[0-9]+\.pdf$') then raise exception 'That file does not belong to this person'; end if;
  how := case when p.payslip_consent_at is not null and (p.end_date is null or p.end_date >= current_date) then 'app' else 'paper' end;
  begin
    insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes, uploaded_by, pay_month, slip_kind, delivery)
    values (pid, 'payslip',
            case p_kind when 'advance' then 'Advance ' when 'correction' then 'Correction ' else 'Payslip ' end || to_char(m0, 'MM/YYYY'),
            path, 'application/pdf', size_bytes, app.me(), m0, p_kind, how)
    returning id into did;
  exception when unique_violation then
    raise exception '% already has this payslip for %. Remove the old one first.', p.full_name, to_char(m0, 'MM/YYYY') using errcode = '23505';
  end;
  return jsonb_build_object('id', did, 'delivery', how);
end $$;

commit;
