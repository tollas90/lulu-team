-- Fresh board, package C (17 Dec): privacy.
-- Owner decision 5: a full privacy notice per employer (Claude drafts, Tamara checks before go-live). The notice now names
--   the employer company; everyone confirms it again (wording 2). /privacy shows the same legal text.
-- Retention, as decided on 16 Dec (lawyer to sign): contacts, photo, sign-in and ID / bank / health / CV / certificate /
--   permit copies go 1 year after leaving; the name and the rest 10 years after leaving (payroll, payslips, contracts and
--   leave decisions are kept 10 years). Notifications 12 months, document-open log 5 years, clock-in photos 90 days.
--   The old anonymise_leavers crashed on declined or paid-leave requests and left the files behind: replaced.
-- Payslip consent can be withdrawn in the app (person or HR), and it is logged. "Download my data" covers documents,
--   letters, forms, who opened my files, notifications and the change history. CSV downloads are logged.
-- Push messages about sick leave and maternity leave say only that a request was decided.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000143'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000143 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.people add column if not exists contacts_removed_at timestamptz;
alter table public.people add column if not exists privacy_wording int not null default 1;

-- C1 leavers ----------------------------------------------------------------------------------------------------
create or replace function app.clean_leavers() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  today date := (now() at time zone 'Europe/Belgrade')::date;
  ids1 uuid[]; uids uuid[]; ids2 uuid[]; t2 text[]; n1 int := 0; n2 int := 0; nd int := 0; nn int := 0; nr int := 0; np int := 0;
begin
  -- stage 1: one year after leaving, contacts, photo, sign-in and identity / bank / health copies go
  select array_agg(p.id), array_agg(p.user_id) filter (where p.user_id is not null) into ids1, uids
    from public.people p
   where p.end_date is not null and p.end_date < today - interval '1 year' and p.contacts_removed_at is null and not coalesce(p.is_system, false)
     and not exists (select 1 from public.people n where n.previous_id = p.id);   -- rehired: the new row carries on
  if ids1 is not null then
    if to_regclass('storage.objects') is not null then
      delete from storage.objects where bucket_id = 'profile-photos' and split_part(name, '/', 1) in (select unnest(ids1)::text);
      delete from storage.objects o using public.hr_documents d
       where o.bucket_id = 'hr-docs' and o.name = d.file_path and d.person_id = any (ids1)
         and d.kind in ('id_card', 'bank', 'health', 'cv', 'certificate', 'permit');
      delete from storage.objects where bucket_id = 'clock-photos' and split_part(name, '/', 2) in (select unnest(ids1)::text);
    end if;
    delete from public.hr_documents where person_id = any (ids1) and kind in ('id_card', 'bank', 'health', 'cv', 'certificate', 'permit');
    get diagnostics nd = row_count;
    perform set_config('app.linking', 'on', true);
    update public.people set email = null, phone = null, photo_path = null, user_id = null, contacts_removed_at = now() where id = any (ids1);
    get diagnostics n1 = row_count;
    perform set_config('app.linking', 'off', true);
    delete from public.staff_pins where person_id = any (ids1);
    delete from public.push_subscriptions where person_id = any (ids1);
    delete from public.notifications where person_id = any (ids1);
    if uids is not null and to_regclass('auth.users') is not null then delete from auth.users where id = any (uids); end if;
  end if;
  -- stage 2: ten years after leaving, the name and everything that still names the person
  select array_agg(p.id) into ids2 from public.people p
   where p.end_date is not null and p.end_date < today - interval '10 years' and p.full_name not like 'Former employee %' and not coalesce(p.is_system, false)
     and not exists (select 1 from public.people n where n.previous_id = p.id);
  if ids2 is not null then
    select array_agg(x::text) into t2 from unnest(ids2) x;
    alter table public.people disable trigger guard_people_names;
    update public.people p set full_name = 'Former employee ' || left(p.id::text, 8), email = null, phone = null, date_of_birth = null,
           no_nights_until = null, user_id = null, photo_path = null, payroll_no = null, contacts_removed_at = coalesce(p.contacts_removed_at, now())
     where p.id = any (ids2);
    get diagnostics n2 = row_count;
    alter table public.people enable trigger guard_people_names;
    delete from public.person_checks where person_id = any (ids2);
    alter table public.requests disable trigger guard_requests_decide;
    -- the table rules stay true: paid leave and a declined request keep a reason, now just '-'
    update public.requests set note = null,
           reason = case when kind = 'paid_leave' then '-' else null end,
           decline_reason = case when status = 'declined' then '-' else null end,
           child_birth_date = null
     where person_id = any (ids2);
    alter table public.requests enable trigger guard_requests_decide;
    update public.leave_letters set data = jsonb_set(data, '{person}', '"-"') where person_id = any (ids2);
    delete from public.form_entries where person_id = any (ids2);
    delete from public.doc_reads where person_id = any (ids2);
    update public.payroll_snapshots s set rows_json = (
        select jsonb_agg(case when e ->> 'person_id' = any (t2) then e || jsonb_build_object('full_name', 'Former employee ' || left(e ->> 'person_id', 8)) else e end)
          from jsonb_array_elements(s.rows_json) e)
     where jsonb_typeof(s.rows_json) = 'array' and exists (select 1 from jsonb_array_elements(s.rows_json) e where e ->> 'person_id' = any (t2));
    update public.audit_log a set old_row = null, new_row = null
     where a.row_id = any (t2) or split_part(a.row_id, ':', 1) = any (t2)
        or (a.old_row ->> 'person_id') = any (t2) or (a.new_row ->> 'person_id') = any (t2);
  end if;
  -- for everyone: old notifications, old document-open logs, old clock-in photos
  delete from public.notifications where created_at < now() - interval '12 months';
  get diagnostics nn = row_count;
  delete from public.doc_reads where opened_at < now() - interval '5 years';
  get diagnostics nr = row_count;
  if to_regclass('storage.objects') is not null then
    delete from storage.objects where bucket_id = 'clock-photos' and created_at < now() - interval '90 days';
    get diagnostics np = row_count;
  end if;
  update public.clock_entries set in_photo = null where in_photo is not null and in_at < now() - interval '90 days';
  return jsonb_build_object('contacts_removed', n1, 'files_removed', nd, 'names_removed', n2, 'old_notifications', nn, 'old_reads', nr, 'old_clock_photos', np);
end $$;
revoke all on function app.clean_leavers() from public, anon, authenticated;

-- What the next clean-up will do, for owners: one line per leaver due.
create or replace function public.leavers_due() returns table (person_id uuid, full_name text, end_date date, step text, files int)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.is_owner() then raise exception 'Only an owner can see this' using errcode = '42501'; end if;
  return query
  select p.id, p.full_name, p.end_date,
         case when p.end_date < today - interval '10 years' then 'name' else 'contacts' end,
         (select count(*)::int from public.hr_documents d where d.person_id = p.id and d.kind in ('id_card', 'bank', 'health', 'cv', 'certificate', 'permit'))
    from public.people p
   where p.end_date is not null and not coalesce(p.is_system, false) and not exists (select 1 from public.people n where n.previous_id = p.id)
     and ((p.end_date < today - interval '1 year' and p.contacts_removed_at is null)
          or (p.end_date < today - interval '10 years' and p.full_name not like 'Former employee %'))
   order by p.end_date;
end $$;
revoke all on function public.leavers_due() from public, anon;
grant execute on function public.leavers_due() to authenticated;

create or replace function public.run_leaver_cleanup() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid := app.me(); res jsonb;
begin
  if not app.is_owner() then raise exception 'Only an owner can remove leavers'' data' using errcode = '42501'; end if;
  res := app.clean_leavers();
  insert into public.audit_log (actor, table_name, row_id, action, new_row) values (who, 'people', 'leavers', 'LEAVER CLEAN-UP', res);
  return res;
end $$;
revoke all on function public.run_leaver_cleanup() from public, anon;
grant execute on function public.run_leaver_cleanup() to authenticated;

-- the old entry point now runs the same clean-up (the years argument is no longer used: the schedule is fixed)
create or replace function public.anonymise_leavers(years integer default 3) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare res jsonb;
begin
  res := public.run_leaver_cleanup();
  return coalesce((res ->> 'names_removed')::int, 0) + coalesce((res ->> 'contacts_removed')::int, 0);
end $$;

do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-leaver-cleanup';
    perform cron.schedule('belgrade-leaver-cleanup', '30 3 1 * *', 'select app.clean_leavers()');
  end if;
end $$;

-- C2 privacy notice ---------------------------------------------------------------------------------------------
-- The employer company and the restaurant the notice is for; whether this restaurant takes clock-in photos.
create or replace function public.privacy_notice() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('company', case when c.id is null then null else jsonb_build_object('name', c.name, 'address', c.address, 'pib', c.pib, 'mb', c.mb) end,
                            'restaurant', r.name, 'clock_photo', coalesce(r.clock_photo, false), 'wording', coalesce(p.privacy_wording, 1),
                            'seen_at', p.privacy_seen_at)
    from public.people p left join public.restaurants r on r.id = p.restaurant_id
    left join public.companies c on c.id = coalesce(p.employer_id, r.company_id)
   where p.id = app.me()
$$;
revoke all on function public.privacy_notice() from public, anon;
grant execute on function public.privacy_notice() to authenticated;

drop function if exists public.confirm_privacy(text);
create or replace function public.confirm_privacy(pin text default null, wording int default 2) returns timestamptz
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid := app.me(); seen timestamptz; w int;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select privacy_seen_at, coalesce(privacy_wording, 1) into seen, w from public.people where id = pid;
  if seen is not null and w >= coalesce(wording, 1) then return seen; end if;
  if not app.check_my_pin(pin) then return null; end if;
  update public.people set privacy_seen_at = now(), privacy_wording = greatest(coalesce(wording, 1), w) where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'PRIVACY SHEET CONFIRMED', jsonb_build_object('person_id', pid, 'wording', coalesce(wording, 1)));
  return now();
end $$;
revoke all on function public.confirm_privacy(text, int) from public, anon;
grant execute on function public.confirm_privacy(text, int) to authenticated;

create or replace function public.whoami()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(),
    'privacy_seen', p.privacy_seen_at is not null and coalesce(p.privacy_wording, 1) >= 2,
    'agency', p.agency,
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$function$;

-- C3 payslip consent can be withdrawn, and both ways are logged ---------------------------------------------------
create or replace function public.withdraw_payslip_consent(pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not (app.docs_hr() or pid = app.me()) then raise exception 'Only group HR or the person can withdraw this' using errcode = '42501'; end if;
  update public.people set payslip_consent_at = null where id = pid and payslip_consent_at is not null;
  if found then
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (app.me(), 'people', pid::text, 'PAYSLIP CONSENT WITHDRAWN', jsonb_build_object('person_id', pid, 'by_self', pid = app.me()));
  end if;
end $$;

-- C4 download my data: everything held about me ------------------------------------------------------------------
create or replace function public.my_data_more() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'documents', (select coalesce(jsonb_agg(jsonb_build_object('kind', d.kind, 'title', d.title, 'uploaded_at', d.uploaded_at, 'valid_until', d.valid_until,
                   'pay_month', d.pay_month, 'removed_at', d.removed_at) order by d.uploaded_at), '[]') from public.hr_documents d where d.person_id = app.me()),
    'leave_decisions', (select coalesce(jsonb_agg(jsonb_build_object('number', l.number, 'issued_at', l.issued_at, 'data', l.data, 'received_at', l.received_at,
                   'received_how', l.received_how, 'replaced_at', l.voided_at) order by l.issued_at), '[]') from public.leave_letters l where l.person_id = app.me()),
    'forms', (select coalesce(jsonb_agg(jsonb_build_object('kind', f.kind, 'status', f.status, 'answers', f.answers, 'filled_at', f.filled_at, 'score', f.score) order by f.created_at), '[]')
              from public.form_entries f where f.person_id = app.me()),
    'who_opened_my_documents', (select coalesce(jsonb_agg(jsonb_build_object('opened_at', r.opened_at, 'by', coalesce(rp.full_name, 'you'), 'as_hr', r.as_hr) order by r.opened_at), '[]')
              from public.doc_reads r left join public.people rp on rp.id = r.reader_id where r.person_id = app.me()),
    'notifications', (select coalesce(jsonb_agg(jsonb_build_object('at', n.created_at, 'title', n.title_en, 'text', n.body_en, 'read_at', n.read_at) order by n.created_at), '[]')
              from public.notifications n where n.person_id = app.me()),
    'changes', (select coalesce(jsonb_agg(x order by x ->> 'at'), '[]') from (
              select jsonb_build_object('at', a.at, 'table', a.table_name, 'action', a.action, 'by', coalesce(ap.full_name, 'system')) as x
                from public.audit_log a left join public.people ap on ap.id = a.actor
               where a.row_id = app.me()::text or (a.new_row ->> 'person_id') = app.me()::text or (a.old_row ->> 'person_id') = app.me()::text
               order by a.at desc limit 1000) y))
  where app.me() is not null
$$;
revoke all on function public.my_data_more() from public, anon;
grant execute on function public.my_data_more() to authenticated;

-- Who opened my documents, for the My documents page.
create or replace function public.my_doc_reads() returns table (opened_at timestamptz, by_name text, as_hr boolean, title text)
language sql stable security definer set search_path = public, pg_temp as $$
  select r.opened_at, coalesce(rp.full_name, '-'), r.as_hr, d.title
    from public.doc_reads r left join public.people rp on rp.id = r.reader_id left join public.hr_documents d on d.id = r.doc_id
   where r.person_id = app.me() and r.reader_id is distinct from app.me()
   order by r.opened_at desc limit 200
$$;
revoke all on function public.my_doc_reads() from public, anon;
grant execute on function public.my_doc_reads() to authenticated;

-- C5 every CSV download is logged ----------------------------------------------------------------------------------
create table if not exists public.export_log (
  id bigserial primary key, at timestamptz not null default now(), person_id uuid references public.people(id),
  file text not null check (length(file) between 1 and 200), row_count int, restaurant_id uuid);
alter table public.export_log enable row level security;
drop policy if exists export_log_read on public.export_log;
create policy export_log_read on public.export_log for select to authenticated using (app.is_owner() or app.is_group_hr());
revoke all on public.export_log from anon, authenticated;
grant select on public.export_log to authenticated;

create or replace function public.log_export(file text, n int default null, rid uuid default null) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into public.export_log (person_id, file, row_count, restaurant_id) select app.me(), left(coalesce(nullif(trim(file), ''), '?'), 200), n, rid
   where auth.uid() is not null
$$;
revoke all on function public.log_export(text, int, uuid) from public, anon;
grant execute on function public.log_export(text, int, uuid) to authenticated;

-- C6 nothing about health on a lock screen ------------------------------------------------------------------------
create or replace function app.notify_request()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare who text; k_en text; k_sr text;
begin
  if auth.uid() is null then return null; end if;
  k_en := case new.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'swap' then 'swap'
                        when 'sick' then 'sick leave' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                        when 'maternity' then 'maternity leave' else new.kind end;
  k_sr := case new.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'swap' then 'zamena'
                        when 'sick' then 'bolovanje' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo'
                        when 'maternity' then 'porodiljsko' else new.kind end;
  if tg_op = 'INSERT' and new.kind = 'swap' and new.status = 'pending' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap', new.id::text,
      'Swap asked', format('%s asks you to take their shift on %s.', who, app.day_en(new.start_date)),
      'Zahtev za zamenu', format('%s te moli da preuzmeš smenu %s.', who, app.day_sr(new.start_date)), '#/');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') and new.kind in ('sick', 'maternity') then
    -- fresh board C: health details stay in the app, the push only says something was decided
    perform app.notify(new.person_id, 'request', new.id::text,
      'Request decided', 'A request of yours was decided. Open the app to see it.',
      'Zahtev rešen', 'Tvoj zahtev je rešen. Otvori aplikaciju da vidiš.', '#/leave');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform app.notify(new.person_id, 'request', new.id::text,
      case when new.status = 'approved' then 'Request approved' else 'Request declined' end,
      format('Your %s from %s was %s%s.', k_en, app.day_en(new.start_date), new.status,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      case when new.status = 'approved' then 'Zahtev odobren' else 'Zahtev odbijen' end,
      format('Tvoj zahtev (%s) od %s je %s%s.', k_sr, app.day_sr(new.start_date),
             case when new.status = 'approved' then 'odobren' else 'odbijen' end,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      '#/leave');
  end if;
  return null;
end $function$;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 57 $$;

commit;
