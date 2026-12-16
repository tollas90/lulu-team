-- Group report speed (developer review, panel 1 finding 2).
-- 1. Each hours row keeps its paid, night and public holiday hours, worked out when the row is written,
--    so reports add up stored figures instead of working them out again for every row on every call.
--    They are worked out again when a public holiday, the rule pack or a restaurant's time zone changes.
-- 2. The labour rules and pay rates are read once per call, not once per row.
-- 3. Heavy report functions get more sort memory.
-- 4. report() can be asked for one restaurant.
-- 5. Index for a person's clock-ins by day.

alter table public.hours
  add column if not exists calc_hours   numeric(8,2),
  add column if not exists calc_night   numeric(8,2),
  add column if not exists calc_holiday numeric(8,2);

-- paid, night and public holiday hours for one stretch of work
create or replace function app.hours_figures(s timestamp, e timestamp, break_min int, no_show boolean, rid uuid,
                                             out hours numeric, out night numeric, out holiday numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare tz text; ctry text; j jsonb; worked numeric;
begin
  if coalesce(no_show, false) or s is null or e is null then
    hours := 0; night := 0; holiday := 0; return;
  end if;
  select r.timezone, r.country into tz, ctry from public.restaurants r where r.id = rid;
  j := app.rules(rid);
  worked := (app.real_minutes(s, e, coalesce(tz, 'Europe/Belgrade')) - coalesce(break_min, 0)) / 60;
  hours := round(worked, 2);
  night := round(least(worked, app.night_minutes(s, e,
             coalesce((j ->> 'night_start')::time, '22:00'), coalesce((j ->> 'night_end')::time, '06:00'))::numeric / 60.0), 2);
  holiday := round(least(worked, coalesce((
               select sum(app.real_minutes(greatest(s, ph.day::timestamp), least(e, (ph.day + 1)::timestamp), coalesce(tz, 'Europe/Belgrade'))) / 60
               from public.public_holidays ph
               where ph.country = ctry and ph.day between s::date and e::date
                 and least(e, (ph.day + 1)::timestamp) > greatest(s, ph.day::timestamp)), 0)), 2);
end $$;
revoke all on function app.hours_figures(timestamp, timestamp, int, boolean, uuid) from public, anon, authenticated;

create or replace function app.hours_calc() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  select f.hours, f.night, f.holiday into new.calc_hours, new.calc_night, new.calc_holiday
  from app.hours_figures(new.start_at, new.end_at, new.break_min, new.no_show, new.restaurant_id) f;
  return new;
end $$;

-- runs after guard_hours (triggers of the same kind run in name order)
drop trigger if exists zz_hours_calc on public.hours;
create trigger zz_hours_calc before insert or update of start_at, end_at, break_min, no_show, restaurant_id, calc_hours
  on public.hours for each row execute function app.hours_calc();

-- work the stored figures out again; touching calc_hours fires zz_hours_calc
create or replace function app.recalc_hours(rids uuid[], d_from date, d_to date) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  perform set_config('app.recalc', 'on', true);
  update public.hours h set calc_hours = null
   where (rids is null or h.restaurant_id = any (rids))
     and (d_from is null or h.work_date >= d_from) and (d_to is null or h.work_date <= d_to);
  get diagnostics n = row_count;
  perform set_config('app.recalc', 'off', true);
  return n;
end $$;
revoke all on function app.recalc_hours(uuid[], date, date) from public, anon, authenticated;

create or replace function app.recalc_on_change() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_table_name = 'public_holidays' then
    perform app.recalc_hours(array(select r.id from public.restaurants r
                                   where r.country in (coalesce(old.country, ''), coalesce(new.country, ''))),
                             least(old.day, new.day) - 1, greatest(old.day, new.day) + 1);
  elsif tg_table_name = 'restaurants' then
    perform app.recalc_hours(array[new.id], null, null);
  else
    perform app.recalc_hours(null, null, null);
  end if;
  return null;
end $$;

drop trigger if exists recalc_hours on public.public_holidays;
create trigger recalc_hours after insert or update or delete on public.public_holidays
  for each row execute function app.recalc_on_change();
drop trigger if exists recalc_hours on public.restaurants;
create trigger recalc_hours after update of timezone, country on public.restaurants
  for each row when (old.timezone is distinct from new.timezone or old.country is distinct from new.country)
  execute function app.recalc_on_change();
drop trigger if exists recalc_hours on public.group_settings;
create trigger recalc_hours after update of rule_pack on public.group_settings
  for each row when (old.rule_pack is distinct from new.rule_pack)
  execute function app.recalc_on_change();
drop trigger if exists recalc_hours on public.rule_packs;
create trigger recalc_hours after update of rules on public.rule_packs
  for each row when (old.rules -> 'night_start' is distinct from new.rules -> 'night_start'
                     or old.rules -> 'night_end' is distinct from new.rules -> 'night_end')
  execute function app.recalc_on_change();

-- fill the figures for the rows already there, without audit entries or the hours checks
alter table public.hours disable trigger audit;
alter table public.hours disable trigger guard_hours;
alter table public.hours disable trigger summary_dirty;
update public.hours h set calc_hours = null;
alter table public.hours enable trigger audit;
alter table public.hours enable trigger guard_hours;
alter table public.hours enable trigger summary_dirty;

-- same columns as before, now read from the stored figures
create or replace view public.hours_detail with (security_invoker = true) as
select h.id, h.restaurant_id, h.person_id, h.work_date,
       case when h.no_show then 0::numeric else h.calc_hours::numeric end as hours,
       case when h.no_show then 0::numeric else h.calc_night::numeric end as night_hours,
       case when h.no_show then 0::numeric else h.calc_holiday::numeric end as holiday_hours,
       h.source, h.confirmed_by, h.week_approved_by, h.no_show
from public.hours h;

create index if not exists clock_entries_person_day on public.clock_entries (person_id, work_date);

-- read the rules once per call, more sort memory
CREATE OR REPLACE FUNCTION app.guard_hours()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- the stored hour figures are being worked out again (holiday or rule change): nothing else changes
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on'
     and to_jsonb(new) - '{calc_hours,calc_night,calc_holiday}'::text[] = to_jsonb(old) - '{calc_hours,calc_night,calc_holiday}'::text[] then
    return new;
  end if;
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  if app.week_locked(new.restaurant_id, new.work_date)
     or (tg_op = 'UPDATE' and app.week_locked(old.restaurant_id, old.work_date)) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- clock times are written only by the clock itself
  if tg_op = 'UPDATE' and row(new.clock_in, new.clock_out, new.rota_start) is distinct from row(old.clock_in, old.clock_out, old.rota_start)
     and current_setting('app.clocking', true) is distinct from 'on' then
    raise exception 'Clock times cannot be changed' using errcode = '42501';
  end if;
  -- an early start is paid only when a manager ranked above the person approves it
  if new.early_ok and (tg_op = 'INSERT' or not old.early_ok) and current_setting('app.clocking', true) is distinct from 'on'
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
  end if;
  -- Your own confirmed hours changed by you (clocking out late): back to "to check", never self-confirmed.
  if tg_op = 'UPDATE' and new.person_id = app.me() and old.confirmed_by is not null
     and new.confirmed_by is not distinct from old.confirmed_by
     and row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min) then
    new.confirmed_by := null; new.confirmed_at := null;
    new.week_approved_by := null; new.week_approved_at := null;
    return new;
  end if;
  if new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null or new.confirmed_by <> old.confirmed_by
                                        or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min)) then
    if new.person_id = app.me() then
      raise exception 'Someone else must confirm your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  rl as (select app.rules(null) as j),
  -- each approved pay rate with the day it stops (the same answer as app.rate_on, worked out once)
  rp as (
    select x.person_id, x.hourly_rate, x.monthly_gross, x.effective_from as f,
           lead(x.effective_from) over (partition by x.person_id order by x.effective_from, x.set_at) as t
    from public.pay_rates x where x.status = 'approved'
  ),
  hd as (
    select hd.*, (select j from rl) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3 join public.people p3 on p3.id = h3.person_id
                           where p3.restaurant_id = any (rids) and h3.restaurant_id <> p3.restaurant_id
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.restaurant_id as home, pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) filter (where r.confirmed_by is not null) as hours,
           sum(r.night_hours) filter (where r.confirmed_by is not null) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.confirmed_by is null or r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null or r.restaurant_id <> r.home then r.hours else 0 end
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when r.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost,
           count(distinct r.person_id) filter (where r.confirmed_by is not null and r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to and r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.rate_h * r.hours) as cost
    from rated r
    where r.work_date between d_from and d_to and r.home = any (rids) and r.restaurant_id <> r.home
      and r.confirmed_by is not null and r.monthly_gross is not null and r.rate_h is not null
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select p.restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, (select j from rl)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.restaurant_id = any (rids)
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0)) * (1 + (select contrib from g) / 100), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
$function$;

CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and app.can(id, 'labour', 1)
  ),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  rl as (select app.rules(null) as j),
  -- each approved pay rate with the day it stops (the same answer as app.rate_on, worked out once)
  rp as (
    select x.person_id, x.hourly_rate, x.monthly_gross, x.effective_from as f,
           lead(x.effective_from) over (partition by x.person_id order by x.effective_from, x.set_at) as t
    from public.pay_rates x where x.status = 'approved'
  ),
  hd as (
    select hd.*, (select j from rl) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (array(select id from r)) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3 join public.people p3 on p3.id = h3.person_id
                           where p3.restaurant_id = any (array(select id from r)) and h3.restaurant_id <> p3.restaurant_id
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.department_id, p.restaurant_id as home,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           sum(x.hours) filter (where x.confirmed_by is not null) as hours,
           coalesce(sum(x.hours) filter (where x.confirmed_by is null), 0) as unconfirmed,
           coalesce(sum(
             case when x.confirmed_by is null or x.rate_h is null then 0 else
               x.rate_h * (
                   case when x.monthly_gross is null or x.restaurant_id <> x.home then x.hours else 0 end
                 + x.night_hours   * coalesce((x.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + x.holiday_hours * coalesce((x.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(x.hours, x.wtd - coalesce((x.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((x.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when x.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost
    from rated x
    where x.work_date between d_from and d_to and x.restaurant_id = any (array(select id from r))
    group by 1, 2
  ),
  credit as (
    select x.home as restaurant_id, x.department_id, -sum(x.rate_h * x.hours) as cost
    from rated x
    where x.work_date between d_from and d_to and x.home = any (array(select id from r)) and x.restaurant_id <> x.home
      and x.confirmed_by is not null and x.monthly_gross is not null and x.rate_h is not null
    group by 1, 2
  ),
  salaried as (
    select p.restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, (select j from rl)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.restaurant_id = any (array(select id from r))
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(array(select id from r), d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence union select restaurant_id, department_id from credit
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0))
                                    * (1 + (select contrib from g) / 100), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  left join credit c on c.restaurant_id = k.restaurant_id and c.department_id is not distinct from k.department_id
  order by r.name, d.section nulls last, d.sort_order nulls last, d.name;
end $function$;

CREATE OR REPLACE FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
  with req as (
    select q.restaurant_id, q.person_id, q.kind::text as kind, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick')
      and q.restaurant_id = any (rids) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
  ),
  hol as (
    select p.restaurant_id, p.id as person_id, 'holiday'::text as kind, ph.day as ref, ph.day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph
    join public.restaurants rr on rr.country = ph.country and rr.id = any (rids)
    join public.people p on p.restaurant_id = rr.id and (p.start_date is null or p.start_date <= ph.day)
                        and (p.end_date is null or p.end_date >= ph.day)
    where ph.day between d_from and d_to
      and extract(isodow from ph.day)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
      and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                        and s.kind in ('sick', 'unpaid_leave', 'maternity', 'annual_leave', 'paid_leave')
                        and ph.day between s.start_date and s.end_date)
  ),
  x as (select * from req union all select * from hol),
  -- the usual hours a day are worked out once per absence (or holiday), not once for each day of it
  refs as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country from x),
  av as (
    select refs.person_id, refs.ref, refs.country, avgd.h
    from refs
    left join lateral (
      select nullif(sum(h3.hours), 0)
             / nullif((select count(*) from generate_series(greatest(refs.ref - 91, coalesce(refs.p_start, refs.ref - 91)), refs.ref - 1, interval '1 day') g
                       where extract(isodow from g)::smallint = any (refs.wd)
                         and not exists (select 1 from public.public_holidays ph2 where ph2.country = refs.country and ph2.day = g::date)), 0) as h
      from public.hours_detail h3
      where h3.person_id = refs.person_id and h3.confirmed_by is not null and h3.work_date between refs.ref - 91 and refs.ref - 1) avgd on true
  )
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' then
                case when x.day < app.sick_chain_start(x.person_id, x.day) + 30
                     then coalesce((app.rules(x.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 else 0 end
              else 1 end
         * coalesce(avgd.h, 8) * pr.hourly_rate * app.seniority(x.p_start, x.day, app.rules(x.restaurant_id))
  from x
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is null and pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$function$;

-- report() for one restaurant when asked (the old two-argument version is replaced)
drop function if exists public.report(date, date);
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
  ),
  -- always worked out live, so a day shows the same figures in every period (the stored copy could go stale)
  cut as (select d_from as d),
  summ as (
    select ds.restaurant_id, ds.business_date as work_date, coalesce(ds.hours_worked, 0) as hours, coalesce(ds.night_hours, 0) as night_hours,
           0::numeric as unconfirmed_hours, coalesce(ds.labour_cost, 0) as cost, 0 as missing_rates
    from public.daily_summary ds
    where ds.restaurant_id in (select id from r) and ds.business_date >= d_from and ds.business_date < (select d from cut)
  ),
  missing as (
    select r.id as rid, g::date as day
    from r cross join generate_series(d_from, (select d from cut) - 1, interval '1 day') g
    where not exists (select 1 from summ s where s.restaurant_id = r.id and s.work_date = g::date)
  ),
  lab as (
    select * from app.labour(array(select id from r), (select d from cut), d_to) where (select d from cut) <= d_to
    union all
    select * from summ
    union all
    select l.* from app.labour(array(select distinct rid from missing), (select min(day) from missing), (select max(day) from missing)) l
    where exists (select 1 from missing m where m.rid = l.restaurant_id and m.day = l.work_date)
  )
  select r.id, r.name, lab.work_date, c.id is not null,
         c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 1) end,
         case when lab.hours > 0 and c.sales_ex_vat is not null then round(c.sales_ex_vat / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         coalesce(b.labour_target_pct, (select labour_target_pct from public.group_settings limit 1)),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents,
         c.net_sales,
         round(b.sales_budget / extract(day from (date_trunc('month', lab.work_date) + interval '1 month - 1 day'))::numeric, 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $function$;

revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated, service_role;
