-- HR phase 2: checks and warnings (16 Dec decisions).
-- * An expired health certificate stays a warning, but a loud one: red on the rota for every shift, on Today,
--   and a weekly list to the owners and group HR.
-- * Work or residence permit and hygiene minimum: their own expiry dates on the starter list, warned like the health certificate.
-- * Probation: from 14 days before the end it says to decide now (notice under Art. 36).
-- * Agency or student-service staff: on the rota and clock-in, marked "agency", no contract or CROSO checks (not our employee).
-- * Privacy sheet at first sign-in, confirmed with a tap and the PIN.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000107'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000107 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1. Two more dated checks.
alter table public.person_checks drop constraint if exists person_checks_item_check;
alter table public.person_checks add constraint person_checks_item_check check (item = any (array[
  'contract_signed', 'croso_registered', 'safety_training', 'health_check', 'croso_deregistered', 'final_pay',
  'unused_leave_paid', 'equipment_returned', 'parental_consent', 'medical_fitness', 'work_permit', 'hygiene_minimum']));

-- 2. Agency or student-service staff, and when the person confirmed the privacy sheet.
alter table public.people add column if not exists agency boolean not null default false;
alter table public.people add column if not exists privacy_seen_at timestamptz;
grant insert (agency), update (agency) on table public.people to authenticated;
-- privacy_seen_at is set only by confirm_privacy(): no column grant.
-- Only HR or the GM (hr_records level 2) marks someone as agency: it switches off the contract checks.
create or replace function app.agency_guard() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if new.agency is distinct from (case when tg_op = 'UPDATE' then old.agency else false end)
     and auth.uid() is not null
     and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
    raise exception 'Only HR or the GM can mark someone as agency staff' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists agency_guard on public.people;
create trigger agency_guard before insert or update of agency on public.people for each row execute function app.agency_guard();

-- 3. Agency staff are not our employees: the contract and CROSO starter checks do not stop them working.
create or replace function app.starter_block(pid uuid) returns text
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select case
    when p.start_override is not null or p.agency or not app.law('croso') then null
    when p.start_date is null or p.start_date < (select starter_checks_from from public.group_settings limit 1) then null
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
         and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'the contract is not signed and CROSO registration is not done'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
      then 'the contract is not signed'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'CROSO registration is not done'
  end
  from public.people p where p.id = pid
$$;

-- 4. Today's people warnings.
create or replace function public.hr_alerts() returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30)),
  ck as (select c.person_id, c.item, c.expires_on from public.person_checks c
         where c.item in ('health_check', 'work_permit', 'hygiene_minimum') and c.expires_on is not null)
  select p.id, p.full_name, p.restaurant_id,
         case when x.what = 'Probation ends' and x.due - t.d <= 14 then 'Probation ends: decide now and give notice if needed'
              when x.keep and x.due < t.d then replace(x.what, 'expires', 'has expired')
              else x.what end,
         x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end, false, 30),
    ('Probation ends', p.probation_end, false, 30),
    ('Health certificate expires', case when app.law('health') then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'health_check') end, true, 30),
    ('Work permit expires', (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'work_permit'), true, 60),
    ('Hygiene minimum expires', case when app.law('health') then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'hygiene_minimum') end, true, 30),
    ('No night work or overtime until', p.no_nights_until, false, 30)
  ) x(what, due, keep, ahead)
  where x.due is not null and x.due <= t.d + x.ahead and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Cannot work yet: ' || app.starter_block(p.id), p.start_date, (p.start_date - t.d)::int
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and app.starter_block(p.id) is not null
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where app.law('health') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null
  from p cross join t
  where app.law('safety') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota and not p.agency
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'safety_training' and c.done_on is not null)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14 and not p.agency
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract over 24 months', (p.start_date + interval '24 months')::date,
         ((p.start_date + interval '24 months')::date - t.d)::int
  from p cross join t
  where app.law('fixed') and p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$$;

-- 5. The rota: an expired health certificate or hygiene minimum is red on every shift it covers; a permit that has run out too.
create or replace function app.rota_cert_warnings(rid uuid, week date) returns table(person_id uuid, full_name text, work_date date, warning text)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select sh.person_id, p.full_name, sh.work_date,
         case c.item when 'health_check' then 'Health certificate expired on '
                     when 'hygiene_minimum' then 'Hygiene minimum expired on '
                     else 'Work permit expired on ' end || to_char(c.expires_on, 'DD.MM.YYYY')
  from public.shifts sh
  join public.people p on p.id = sh.person_id
  join public.person_checks c on c.person_id = sh.person_id and c.item in ('health_check', 'hygiene_minimum', 'work_permit')
  where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date between week and week + 6
    and c.expires_on is not null and c.expires_on < sh.work_date
    and (c.item = 'work_permit' or app.law('health'))
    and app.can(rid, 'rota_edit', 1)
$$;
revoke all on function app.rota_cert_warnings(uuid, date) from public;

create or replace function public.rota_warnings(rid uuid, week date) returns table(person_id uuid, full_name text, work_date date, warning text)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select * from app.rota_warnings_base(rid, week)
  union all
  select * from app.rota_cert_warnings(rid, week)
  union all
  (with s as (
     select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until, p.week_hours,
            (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h,
            app.night_minutes(sh.start_at, sh.end_at, '22:00', '06:00') as night_m
     from public.shifts sh join public.people p on p.id = sh.person_id
     where sh.kind = 'work' and sh.work_date between week and week + 6 and app.can(rid, 'rota_edit', 1)
       and sh.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid
                              and s2.work_date between week and week + 6)
   ),
   minor as (select * from s where date_of_birth is not null and age(work_date, date_of_birth) < interval '18 years'),
   prot as (select * from s where no_nights_until is not null and work_date <= no_nights_until),
   minor_day as (select person_id, min(full_name) as full_name, work_date, sum(h) as h from minor group by person_id, work_date)
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor where night_m > 0 and app.law('u18night')
   union all
   select person_id, full_name, work_date, format('Under 18: %s h on one day; the limit is 8 h', round(h, 1)) from minor_day where h > 8 and app.law('u18day')
   union all
   select person_id, min(full_name), null::date, format('Under 18: %s h this week; the limit is 35 h', round(sum(h), 1))
     from minor where app.law('u18day') group by person_id having sum(h) > 35
   union all
   select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' from prot where night_m > 0 and app.law('protnight')
   union all
   select person_id, min(full_name), null::date, format('Protected period: %s h this week; no overtime above 40 h', round(sum(h), 1))
     from prot where app.law('protnight') group by person_id having sum(h) > 40
   union all
   select person_id, min(full_name), null::date, format('%s h this week; the contract is %s h', round(sum(h), 1), round(min(week_hours), 1))
     from s where week_hours is not null and app.law('contract') group by person_id having sum(h) > min(week_hours))
$$;

-- 6. Weekly list (Monday 08:00 Belgrade) to the owners and group HR: expired or soon-expiring certificates and permits.
create or replace function app.weekly_cert_list() returns int
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date; n_exp int; n_soon int; k int;
begin
  select count(*) filter (where c.expires_on < t), count(*) filter (where c.expires_on between t and t + 14)
    into n_exp, n_soon
    from public.person_checks c join public.people p on p.id = c.person_id
   where c.item in ('health_check', 'hygiene_minimum', 'work_permit') and c.expires_on is not null
     and (p.end_date is null or p.end_date >= t) and not p.is_system;
  if n_exp + n_soon = 0 then return 0; end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct p.id, 'cert_week', to_char(t, 'IYYY-IW'),
         'Certificates to renew',
         format('%s expired, %s expiring in the next 14 days (health, hygiene minimum, work permits).', n_exp, n_soon),
         'Uverenja za obnovu',
         format('%s isteklo, %s ističe u narednih 14 dana (sanitarni pregled, higijenski minimum, radne dozvole).', n_exp, n_soon),
         '#/hr/checks?r=all&w=30'
  from public.people p join public.role_assignments ra on ra.person_id = p.id
  where ra.role in ('owner', 'group_hr') and app.role_live(ra) and (p.end_date is null or p.end_date >= t)
    and not exists (select 1 from public.notifications n where n.person_id = p.id and n.kind = 'cert_week' and n.ref = to_char(t, 'IYYY-IW'));
  get diagnostics k = row_count;
  return k;
end $$;
revoke all on function app.weekly_cert_list() from public;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-cert-week';
  perform cron.schedule('belgrade-cert-week', '0 7 * * 1', 'select app.weekly_cert_list()');
exception when others then
  raise notice 'Weekly certificate list not scheduled here (%).', sqlerrm;
end $$;

-- 7. Privacy sheet: shown at first sign-in until the person confirms it with a tap and their PIN.
create or replace function public.confirm_privacy(pin text default null) returns timestamptz
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare pid uuid := app.me(); seen timestamptz;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select privacy_seen_at into seen from public.people where id = pid;
  if seen is not null then return seen; end if;
  if not app.check_my_pin(pin) then raise exception 'Wrong PIN.' using errcode = '28P01'; end if;
  update public.people set privacy_seen_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'PRIVACY SHEET CONFIRMED', jsonb_build_object('person_id', pid, 'wording', 1));
  return now();
end $$;
revoke all on function public.confirm_privacy(text) from public, anon;
grant execute on function public.confirm_privacy(text) to authenticated;

create or replace function public.whoami() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(),
    'privacy_seen', p.privacy_seen_at is not null,
    'agency', p.agency,
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

commit;
