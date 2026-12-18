-- Fresh board round 2, package K (18 Dec): labour inspector and data protection. Owner decisions (18 Dec): 3 owners see
-- pay and numbers, not HR documents or health details; 4 keep data as the law says (payroll and employment records
-- for good, hours 5 years, clock photos 90 days), the lawyer confirms; 5 only owners or group HR switch clock-in
-- photos on, and staff confirm a notice once.
-- K1 work permit dates: group HR only. Under-18 papers (parent's consent, medical fitness): the GM or HR, not a manager.
-- K2 evidencija: per-day total and over 8 h per day (split shifts), over 40 h per week, rest under 12 h since the last
--    shift, a DP row for each public holiday not worked; evidencija_head gives the employer, PIB and MB for the print.
-- K3 a shift lead who is clocked in can open "Here today" (names and papers only).
-- K4 publishing a week with rota warnings keeps the list and who published; raspored() shows each week's publication
--    and later changes; the change log is kept 5 years (was 12 months for the rota and clock).
-- K5 HR documents: group HR only (owners no longer); retention matches the notice; clock photos deleted daily at 90 days.
-- K6 the sickness-correction push says nothing about health; "borrow" shows no HR reasons; clock-in photos: owners or
--    group HR switch them on and the restaurant's staff confirm the notice again. Notice wording 3: everyone confirms.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000151'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000151 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- ---------------------------------------------------------------- K1 papers that stop work
create or replace function app.guard_person_checks_papers() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record := case when tg_op = 'DELETE' then old else new end; rid uuid;
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return r; end if;
  if r.item = 'work_permit' and not app.is_group_hr() then
    raise exception 'Only group HR records work permit dates' using errcode = '42501';
  end if;
  if r.item in ('parental_consent', 'medical_fitness') then
    select p.restaurant_id into rid from public.people p where p.id = r.person_id;
    if not (app.can(rid, 'hr_records', 2) or app.is_group_hr()) then
      raise exception 'The GM or HR records the under-18 papers' using errcode = '42501';
    end if;
  end if;
  return r;
end $$;
revoke all on function app.guard_person_checks_papers() from public, anon, authenticated;
drop trigger if exists guard_person_checks_papers on public.person_checks;
create trigger guard_person_checks_papers before insert or update or delete on public.person_checks
  for each row execute function app.guard_person_checks_papers();

-- ---------------------------------------------------------------- K2 the hours record
drop function if exists public.evidencija(uuid, date);
create function public.evidencija(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, job_title text, work_date date, code text, start_at timestamp without time zone, end_at timestamp without time zone,
               break_min integer, hours numeric, night_hours numeric, holiday_hours numeric, over_8 numeric, clock_in timestamp without time zone,
               clock_out timestamp without time zone, source text, confirmed_by text, confirmed_at timestamp with time zone, note text,
               day_hours numeric, week_over_40 numeric, rest_hours numeric)
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  with h as (
    select h.*, p.full_name as pname, p.job_title as pjob,
           round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs
      from public.hours h join public.people p on p.id = h.person_id
     where h.restaurant_id = rid and h.work_date between m0 and m1 and not coalesce(h.no_show, false)
  ),
  hx as (
    select h.*,
           sum(h.hrs) over (partition by h.person_id, h.work_date) as dsum,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at desc, h.id desc) as rn_last,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at, h.id) as rn_first,
           sum(h.hrs) over (partition by h.person_id, date_trunc('week', h.work_date)) as wsum,
           row_number() over (partition by h.person_id, date_trunc('week', h.work_date) order by h.work_date desc, h.start_at desc, h.id desc) as rn_wlast
      from h
  )
  select hx.person_id, hx.pname, hx.pjob, hx.work_date, 'RAD'::text, hx.start_at, hx.end_at, hx.break_min, hx.hrs,
         round(coalesce(hx.calc_night, app.night_minutes(hx.start_at, hx.end_at, '22:00', '06:00') / 60.0), 2),
         round(coalesce(hx.calc_holiday, 0), 2),
         case when hx.rn_last = 1 then greatest(round(hx.dsum - 8, 2), 0) else 0 end,
         hx.clock_in, hx.clock_out, hx.source, cb.full_name, hx.confirmed_at, hx.note,
         case when hx.rn_last = 1 then round(hx.dsum, 2) end,
         case when hx.rn_wlast = 1 and hx.wsum > 40 then round(hx.wsum - 40, 2) end,
         -- daily rest: hours since the person's last shift anywhere ended, shown when under 12
         case when hx.rn_first = 1 then
           (select case when x.g < 12 then round(x.g, 1) end from (
              select extract(epoch from hx.start_at - max(h2.end_at)) / 3600.0 as g
                from public.hours h2 where h2.person_id = hx.person_id and not coalesce(h2.no_show, false)
                 and h2.work_date < hx.work_date and h2.work_date >= hx.work_date - 2 and h2.end_at <= hx.start_at) x) end
    from hx left join public.people cb on cb.id = hx.confirmed_by
  union all
  select q.person_id, p.full_name, p.job_title, g::date,
         case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end,
         null, null, null, null, null, null, null, null, null, q.kind, dp.full_name, q.decided_at, nullif(trim(coalesce(q.reason, '')), ''),
         null, null, null
    from public.requests q join public.people p on p.id = q.person_id
    left join public.people dp on dp.id = q.decided_by
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
   where q.restaurant_id = rid and q.status = 'approved' and q.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity')
     and q.start_date <= m1 and q.end_date >= m0
     and not (q.checked_days is not null and g::date = any (q.checked_days))
  union all
  -- public holidays on a working day, not worked and not on leave: paid holiday (DP)
  select p.id, p.full_name, p.job_title, ph.day, 'DP'::text,
         null, null, null, null, null, null, null, null, null, 'holiday', null, null, ph.name, null, null, null
    from public.public_holidays ph
    join public.restaurants rr on rr.id = rid and rr.country = ph.country
    join public.people p on not coalesce(p.is_system, false) and not coalesce(p.agency, false) and not coalesce(p.off_rota, false)
                        and (p.start_date is null or p.start_date <= ph.day) and (p.end_date is null or p.end_date >= ph.day)
                        and app.home_on(p.id, ph.day) = rid
   where ph.day between m0 and m1
     and extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
     and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                       and s.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and ph.day between s.start_date and s.end_date)
  order by 2, 4, 6 nulls last;
end $function$;
revoke all on function public.evidencija(uuid, date) from public, anon;
grant execute on function public.evidencija(uuid, date) to authenticated;

create or replace function public.evidencija_head(rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return (select jsonb_build_object('restaurant', r.name, 'company', coalesce(c.name, r.company_name), 'pib', coalesce(c.pib, r.pib), 'mb', c.mb,
                                    'address', c.address, 'signatory', c.signatory_name, 'signatory_title', c.signatory_title)
            from public.restaurants r left join public.companies c on c.id = r.company_id where r.id = rid);
end $$;
revoke all on function public.evidencija_head(uuid) from public, anon;
grant execute on function public.evidencija_head(uuid) to authenticated;

-- ---------------------------------------------------------------- K3 the shift lead on duty
create or replace function app.can_inspect_today(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.can_inspect(rid)
      or exists (select 1 from public.people p join public.clock_entries c on c.person_id = p.id
                  where p.id = app.me() and p.shift_lead and c.restaurant_id = rid and c.out_at is null and c.in_at > now() - interval '16 hours')
$$;
revoke all on function app.can_inspect_today(uuid) from public, anon;
grant execute on function app.can_inspect_today(uuid) to authenticated;
select pg_temp.patch('public.inspection_today(uuid)', 'if not app.can_inspect(rid) then', 'if not app.can_inspect_today(rid) then');

-- ---------------------------------------------------------------- K4 the rota as published
alter table public.rota_weeks add column if not exists publish_warnings jsonb;
create or replace function app.keep_publish_warnings() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.status = 'published' and old.status = 'draft' then
    begin
      select coalesce(jsonb_agg(jsonb_build_object('person', w.full_name, 'day', w.work_date, 'warning', w.warning)), '[]'::jsonb)
        into new.publish_warnings from public.rota_warnings(new.restaurant_id, new.week_start) w;
    exception when others then new.publish_warnings := null;
    end;
  end if;
  return new;
end $$;
revoke all on function app.keep_publish_warnings() from public, anon, authenticated;
drop trigger if exists zz_keep_publish_warnings on public.rota_weeks;
create trigger zz_keep_publish_warnings before update of status on public.rota_weeks
  for each row execute function app.keep_publish_warnings();

create or replace function public.raspored(rid uuid, p_month date)
returns table(week_start date, status text, published_at timestamptz, published_by text, warnings jsonb, changes_after integer, last_change timestamptz)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select w.week_start, w.status, w.published_at, pb.full_name, w.publish_warnings,
         ch.n, ch.last
    from public.rota_weeks w
    left join public.people pb on pb.id = w.published_by
    left join lateral (
      select count(*)::int as n, max(a.at) as last from public.audit_log a
       where a.table_name = 'shifts' and w.published_at is not null and a.at > w.published_at
         and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
         and coalesce(a.new_row ->> 'work_date', a.old_row ->> 'work_date')::date between w.week_start and w.week_start + 6) ch on true
   where w.restaurant_id = rid and w.week_start between m0 - 6 and m1
   order by w.week_start;
end $$;
revoke all on function public.raspored(uuid, date) from public, anon;
grant execute on function public.raspored(uuid, date) to authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-audit-trim';
    perform cron.schedule('belgrade-audit-trim', '15 3 1 * *', $j$delete from public.audit_log
      where at < now() - interval '5 years' or (at < now() - interval '12 months' and table_name = 'notifications')$j$);
  end if;
end $$;

-- ---------------------------------------------------------------- K5 HR documents and how long data is kept
-- the HR role itself (app.is_group_hr() also lets owners and the CEO in)
create or replace function app.is_hr_role() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid() and ra.restaurant_id is null and ra.role::text = 'group_hr'
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra)) and app.strong_session()
$$;
revoke all on function app.is_hr_role() from public, anon;
grant execute on function app.is_hr_role() to authenticated;
create or replace function app.docs_hr() returns boolean
language sql stable security definer set search_path = public, pg_temp
as $$ select app.is_hr_role() $$;
-- Tamara runs HR for the group: she keeps the documents as group HR (she stays an owner too)
insert into public.role_assignments (person_id, role, restaurant_id)
select p.id, 'group_hr', null from public.people p
 where p.full_name = 'Tamara Draskovic' and p.end_date is null
   and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role::text = 'group_hr' and ra.restaurant_id is null);

-- payroll lists, payslips and leave decisions are kept for good (accounting law, employment records law): the
-- ten-year step no longer blanks them
select pg_temp.patch('app.clean_leavers()',
  $a$    update public.leave_letters set data = jsonb_set(data, '{person}', '"-"') where person_id = any (ids2);
$a$, '');
select pg_temp.patch('app.clean_leavers()',
  $a$    update public.payroll_snapshots s set rows_json = (
        select jsonb_agg(case when e ->> 'person_id' = any (t2) then e || jsonb_build_object('full_name', 'Former employee ' || left(e ->> 'person_id', 8)) else e end)
          from jsonb_array_elements(s.rows_json) e)
     where jsonb_typeof(s.rows_json) = 'array' and exists (select 1 from jsonb_array_elements(s.rows_json) e where e ->> 'person_id' = any (t2));
$a$, '');
-- hours and clock-ins: 5 years
select pg_temp.patch('app.clean_leavers()',
  $a$  -- for everyone: old notifications, old document-open logs, old clock-in photos
$a$,
  $a$  -- for everyone: hours and clock-ins after 5 years
  alter table public.hours disable trigger user;
  delete from public.hours where work_date < today - interval '5 years';
  alter table public.hours enable trigger user;
  alter table public.clock_entries disable trigger user;
  delete from public.clock_entries where work_date < today - interval '5 years';
  alter table public.clock_entries enable trigger user;
  -- for everyone: old notifications, old document-open logs, old clock-in photos
$a$);

-- clock-in photos: deleted every day once 90 days old
create or replace function app.clean_clock_photos() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0;
begin
  if to_regclass('storage.objects') is not null then
    delete from storage.objects where bucket_id = 'clock-photos' and created_at < now() - interval '90 days';
    get diagnostics n = row_count;
  end if;
  update public.clock_entries set in_photo = null where in_photo is not null and in_at < now() - interval '90 days';
  return n;
end $$;
revoke all on function app.clean_clock_photos() from public, anon, authenticated;
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-clock-photos';
    perform cron.schedule('belgrade-clock-photos', '20 3 * * *', 'select app.clean_clock_photos()');
  end if;
end $$;

-- ---------------------------------------------------------------- K6 notices, borrowing, photos
select pg_temp.patch('public.set_sick_details(uuid, boolean, boolean, text)',
  $a$'Your sickness was corrected',
    format('Your sickness from %s: doctor''s note %s, injury at work %s. Reason: %s', to_char(q.start_date, 'DD.MM.YYYY'),
           case when p_note then 'yes' else 'no' end, case when p_at_work then 'yes' else 'no' end, why),
    'Tvoje bolovanje je ispravljeno',
    format('Tvoje bolovanje od %s: doznaka %s, povreda na radu %s. Razlog: %s', to_char(q.start_date, 'DD.MM.YYYY'),
           case when p_note then 'da' else 'ne' end, case when p_at_work then 'da' else 'ne' end, why), '#/me');$a$,
  $a$'Your absence was updated', 'Your absence record was updated. Open the app to see it.',
    'Tvoje odsustvo je ažurirano', 'Evidencija tvog odsustva je ažurirana. Otvori aplikaciju da je vidiš.', '#/me');$a$);

select pg_temp.patch('public.cover_elsewhere(uuid)', '         app.starter_block(p.id),',
  $a$         case when app.starter_block(p.id) is not null then 'Not available' end,$a$);

create or replace function public.set_clock_photo(rid uuid, on_off boolean) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare was boolean;
begin
  if not (app.is_owner() or app.is_group_hr()) then raise exception 'Only an owner or group HR can change this' using errcode = '42501'; end if;
  select coalesce(clock_photo, false) into was from public.restaurants where id = rid;
  update public.restaurants set clock_photo = coalesce(on_off, false) where id = rid;
  -- switched on: the restaurant's staff read the notice (which now names the photo) and confirm it again
  if coalesce(on_off, false) and not was then
    perform set_config('app.linking', 'on', true);
    update public.people p set privacy_wording = least(coalesce(p.privacy_wording, 1), 1)
     where (p.restaurant_id = rid or exists (select 1 from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid
                                              and (ph.valid_to is null or ph.valid_to >= current_date)))
       and (p.end_date is null or p.end_date >= current_date);
    perform set_config('app.linking', 'off', true);
  end if;
  return coalesce(on_off, false);
end $$;

create or replace function app.privacy_wording_now() returns integer language sql immutable as $$ select 3 $$;
grant execute on function app.privacy_wording_now() to authenticated, service_role;
select pg_temp.patch('public.whoami()', 'coalesce(p.privacy_wording, 1) >= 2', 'coalesce(p.privacy_wording, 1) >= app.privacy_wording_now()');
select pg_temp.patch('public.whoami()', $a$'is_group_hr', app.is_group_hr(),$a$, $a$'is_group_hr', app.is_group_hr(), 'hr_role', app.is_hr_role(),$a$);

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 69 $$;

commit;
