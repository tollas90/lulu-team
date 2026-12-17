-- HR phase 6: payslips. A payslip is an HR document of kind "payslip" (simplifier).
-- * Each person gets a payroll number: the payroll provider's own employee number (šifra), unique per employer.
-- * The provider sends one PDF per person named by that number; group HR checks a match preview, then publishes.
-- * In the app only with the person's consent (tap + PIN); leavers and anyone without consent get paper, signed for.
-- * The PIN is asked again before a payslip opens; the first opening is the "received" time.
-- * Corrections after a month is closed go into the next month's export as an adjustments block.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000111'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000111 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.people add column if not exists payroll_no text;
alter table public.people add column if not exists payslip_consent_at timestamptz;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'people_payroll_no_format') then
    alter table public.people add constraint people_payroll_no_format check (payroll_no ~ '^[A-Za-z0-9][A-Za-z0-9-]{0,19}$');
  end if;
end $$;
create unique index if not exists people_payroll_no_per_employer on public.people (employer_id, payroll_no) where payroll_no is not null;

alter table public.hr_documents drop constraint if exists hr_documents_kind_check;
alter table public.hr_documents add constraint hr_documents_kind_check
  check (kind in ('contract', 'annex', 'id_card', 'bank', 'certificate', 'health', 'permit', 'cv', 'other', 'payslip'));
alter table public.hr_documents add column if not exists pay_month date;
alter table public.hr_documents add column if not exists slip_kind text;
alter table public.hr_documents add column if not exists delivery text;
alter table public.hr_documents add column if not exists received_at timestamptz;
alter table public.hr_documents add column if not exists paper_given_at timestamptz;
alter table public.hr_documents add column if not exists paper_given_by uuid references public.people(id);
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'hr_documents_payslip_shape') then
    alter table public.hr_documents add constraint hr_documents_payslip_shape check (
      (kind <> 'payslip' and pay_month is null and slip_kind is null and delivery is null)
      or (kind = 'payslip' and extract(day from pay_month) = 1 and slip_kind in ('pay', 'advance', 'correction') and delivery in ('app', 'paper')));
  end if;
end $$;
create index if not exists hr_documents_payslips on public.hr_documents (pay_month) where kind = 'payslip' and removed_at is null;

-- The person sees their own payslips only when they are delivered in the app.
drop policy if exists hr_documents_sel on public.hr_documents;
create policy hr_documents_sel on public.hr_documents for select to authenticated
  using (removed_at is null and (app.docs_hr()
         or (person_id = app.me() and app.docs_unlocked() and (kind <> 'payslip' or delivery = 'app'))));

-- Group HR sets the payroll number (the provider's šifra).
create or replace function public.set_payroll_no(pid uuid, no text) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.docs_hr() then raise exception 'Only group HR sets payroll numbers' using errcode = '42501'; end if;
  update public.people set payroll_no = nullif(trim(no), '') where id = pid;
  if not found then raise exception 'This person is not on the list'; end if;
exception when unique_violation then
  raise exception 'Someone else at this employer already has payroll number %', trim(no) using errcode = '23505';
end $$;
revoke all on function public.set_payroll_no(uuid, text) from public, anon;
grant execute on function public.set_payroll_no(uuid, text) to authenticated;

-- The person agrees to get payslips and HR letters in the app (tap + PIN). HR can withdraw it on request.
create or replace function public.consent_payslips(pin text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me();
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if not app.check_my_pin(pin) then raise exception 'Wrong PIN.' using errcode = '28P01'; end if;
  update public.people set payslip_consent_at = coalesce(payslip_consent_at, now()) where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'PAYSLIP CONSENT', jsonb_build_object('person_id', pid, 'at', now()));
  return true;
end $$;
revoke all on function public.consent_payslips(text) from public, anon;
grant execute on function public.consent_payslips(text) to authenticated;

create or replace function public.withdraw_payslip_consent(pid uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not (app.docs_hr() or pid = app.me()) then raise exception 'Only group HR or the person can withdraw this' using errcode = '42501'; end if;
  update public.people set payslip_consent_at = null where id = pid;
end $$;
revoke all on function public.withdraw_payslip_consent(uuid) from public, anon;
grant execute on function public.withdraw_payslip_consent(uuid) to authenticated;

-- Group HR publishes one payslip after uploading the PDF to hr-docs/<person>/payslip-<n>.pdf.
-- In the app when the person consented and is still employed; otherwise on paper.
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
  insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes, uploaded_by, pay_month, slip_kind, delivery)
  values (pid, 'payslip',
          case p_kind when 'advance' then 'Advance ' when 'correction' then 'Correction ' else 'Payslip ' end || to_char(m0, 'MM/YYYY'),
          path, 'application/pdf', size_bytes, app.me(), m0, p_kind, how)
  returning id into did;
  return jsonb_build_object('id', did, 'delivery', how);
end $$;
revoke all on function public.add_payslip(uuid, date, text, text, int) from public, anon;
grant execute on function public.add_payslip(uuid, date, text, text, int) to authenticated;

-- The person opens a payslip: the PIN again every time; the first time is when it was received.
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
  if not app.check_my_pin(pin) then raise exception 'Wrong PIN.' using errcode = '28P01'; end if;
  update public.hr_documents set received_at = now() where id = doc and received_at is null;
  return true;
end $$;
revoke all on function public.open_payslip(uuid, text) from public, anon;
grant execute on function public.open_payslip(uuid, text) to authenticated;

-- Group HR notes that a paper payslip was handed over and signed for.
create or replace function public.payslip_paper_given(doc uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.docs_hr() then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  update public.hr_documents set paper_given_at = now(), paper_given_by = app.me()
   where id = doc and kind = 'payslip' and removed_at is null and paper_given_at is null;
end $$;
revoke all on function public.payslip_paper_given(uuid) from public, anon;
grant execute on function public.payslip_paper_given(uuid) to authenticated;

-- My details: documents, payslips and whether I agreed to payslips in the app.
create or replace function public.my_documents_state() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object(
    'count', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and (kind <> 'payslip' or delivery = 'app')),
    'payslips', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and kind = 'payslip' and delivery = 'app'),
    'unlocked', app.docs_unlocked(),
    'consent', (select payslip_consent_at from public.people where id = app.me()),
    'agency', coalesce((select agency from public.people where id = app.me()), false))
$$;

-- Corrections after a month was closed: what changed in last month since it was closed, per person.
create or replace function public.payroll_adjustments(rid uuid, month date)
    returns table (person_id uuid, full_name text, for_month date, hours numeric, night_hours numeric, holiday_hours numeric,
                   overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
    language plpgsql stable security definer
    set search_path to 'public', 'pg_temp'
    set jit to 'off'
    as $$
declare prev date := (date_trunc('month', payroll_adjustments.month) - interval '1 month')::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  select s.rows_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = prev;
  if snap is null then return; end if;
  return query
  with o as (select * from jsonb_populate_recordset(null::app.payroll_row, snap)),
       n as (select * from app.payroll_month_live(rid, prev))
  select coalesce(n.person_id, o.person_id), coalesce(n.full_name, o.full_name), prev,
         coalesce(n.hours, 0) - coalesce(o.hours, 0), coalesce(n.night_hours, 0) - coalesce(o.night_hours, 0),
         coalesce(n.holiday_hours, 0) - coalesce(o.holiday_hours, 0), coalesce(n.overtime_hours, 0) - coalesce(o.overtime_hours, 0),
         coalesce(n.leave_days, 0) - coalesce(o.leave_days, 0), coalesce(n.paid_leave_days, 0) - coalesce(o.paid_leave_days, 0),
         coalesce(n.sick_days, 0) - coalesce(o.sick_days, 0), coalesce(n.unpaid_days, 0) - coalesce(o.unpaid_days, 0),
         round(coalesce(n.cost, 0) - coalesce(o.cost, 0), 2)
  from n full join o on o.person_id = n.person_id
  where coalesce(n.hours, 0) <> coalesce(o.hours, 0) or coalesce(n.night_hours, 0) <> coalesce(o.night_hours, 0)
     or coalesce(n.holiday_hours, 0) <> coalesce(o.holiday_hours, 0) or coalesce(n.overtime_hours, 0) <> coalesce(o.overtime_hours, 0)
     or coalesce(n.leave_days, 0) <> coalesce(o.leave_days, 0) or coalesce(n.paid_leave_days, 0) <> coalesce(o.paid_leave_days, 0)
     or coalesce(n.sick_days, 0) <> coalesce(o.sick_days, 0) or coalesce(n.unpaid_days, 0) <> coalesce(o.unpaid_days, 0)
     or round(coalesce(n.cost, 0), 2) <> round(coalesce(o.cost, 0), 2)
  order by 2;
end $$;
revoke all on function public.payroll_adjustments(uuid, date) from public, anon;
grant execute on function public.payroll_adjustments(uuid, date) to authenticated;

-- Storage: the person reads their own payslip only when it is delivered in the app.
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists hr_docs_read on storage.objects';
    execute $p$create policy hr_docs_read on storage.objects for select to authenticated
      using (bucket_id = 'hr-docs' and (app.docs_hr()
             or (app.try_uuid((storage.foldername(name))[1]) = app.me() and app.docs_unlocked()
                 and exists (select 1 from public.hr_documents d where d.file_path = name and d.removed_at is null
                             and (d.kind <> 'payslip' or (d.delivery = 'app' and d.received_at is not null))))))$p$;
  end if;
end $$;

commit;
