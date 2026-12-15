-- Bug hunt 4 fixes (15 Dec 2026) and the 16 decisions as recommended.
-- Money: one salary method (monthly / days in month), leave + sick + holiday pay in one place (app.absence_cost),
-- salaried staff not costed on unpaid/maternity days, sick pay counted from the start of a continuous sickness.
-- Reports: long ranges no longer drop days or keep stale figures. Leave: Art. 70 five-day week, carry-over only
-- to 30 June and at most entitlement - 10 days, opening balances. Security: PIN resets, no self-granting.

-- New columns and tables used further down
alter table public.daily_closes add column if not exists paid_out_approver_id uuid references public.people(id);
alter table public.group_settings add column if not exists paid_out_limit numeric(14,2) not null default 5000;
create table if not exists public.leave_balances (
  person_id  uuid not null references public.people(id) on delete cascade,
  year       int  not null check (year between 2020 and 2100),
  carry_days numeric(5,1) not null check (carry_days >= 0 and carry_days <= 60),
  set_by     uuid references public.people(id),
  set_at     timestamptz not null default now(),
  primary key (person_id, year)
);
alter table public.leave_balances enable row level security;
drop policy if exists read_balances on public.leave_balances;
create policy read_balances on public.leave_balances for select to authenticated
  using (person_id = app.me() or exists (select 1 from public.people p where p.id = leave_balances.person_id
                                         and (app.is_manager(p.restaurant_id) or app.is_hr(p.restaurant_id))));
drop policy if exists hr_write_balances on public.leave_balances;
create policy hr_write_balances on public.leave_balances for all to authenticated
  using (exists (select 1 from public.people p where p.id = leave_balances.person_id and app.is_hr(p.restaurant_id)))
  with check (exists (select 1 from public.people p where p.id = leave_balances.person_id and app.is_hr(p.restaurant_id))
              and person_id <> app.me() and set_by = app.me());
grant select, insert, update, delete on public.leave_balances to authenticated;

-- Small helpers
create or replace function app.month_days(d date) returns int
language sql immutable as $fn$ select extract(day from (date_trunc('month', d) + interval '1 month - 1 day'))::int $fn$;

-- The first day of a continuous sickness (back-to-back sick notes count as one): sick pay stops after day 30 of it.
create or replace function app.sick_chain_start(pid uuid, d date) returns date
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare s date; p date; n int := 0;
begin
  select min(q.start_date) into s from public.requests q
   where q.person_id = pid and q.kind = 'sick' and q.status = 'approved' and d between q.start_date and q.end_date;
  if s is null then return d; end if;
  loop
    select min(q.start_date) into p from public.requests q
     where q.person_id = pid and q.kind = 'sick' and q.status = 'approved' and q.start_date < s and q.end_date >= s - 1;
    exit when p is null or n > 50;
    s := p; n := n + 1;
  end loop;
  return s;
end $fn$;

-- Share of a salaried person's daily pay the employer carries: 0 on unpaid or maternity leave and after day 30 of sickness,
-- the sick pay rate up to day 30, else all of it.
create or replace function app.salary_day_factor(pid uuid, d date) returns numeric
language sql stable security definer set search_path = public, pg_temp as $fn$
  select coalesce((
    select case when q.kind in ('unpaid_leave', 'maternity') then 0
                when d < app.sick_chain_start(pid, d) + 30 then coalesce((app.rules(q.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100
                else 0 end
    from public.requests q
    where q.person_id = pid and q.status = 'approved' and q.kind in ('sick', 'unpaid_leave', 'maternity')
      and d between q.start_date and q.end_date
    order by (q.kind = 'sick') limit 1), 1)
$fn$;

-- Pay for hourly staff who are not working: annual and paid leave, sick days (up to day 30 of a sickness, at the sick pay rate)
-- and public holidays on their working days (Art. 114). A day is paid at their average hours a working day over the
-- 13 weeks before (counted on their own working days, from their start), or 8 h with no history.
create or replace function app.absence_cost(rids uuid[], d_from date, d_to date)
returns table(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
language sql stable security definer set search_path = public, pg_temp set jit to 'off' as $fn$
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
  x as (select * from req union all select * from hol)
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' then
                case when x.day < app.sick_chain_start(x.person_id, x.day) + 30
                     then coalesce((app.rules(x.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 else 0 end
              else 1 end
         * coalesce(avgd.h, 8) * pr.hourly_rate * app.seniority(x.p_start, x.day, app.rules(x.restaurant_id))
  from x
  join lateral (select y.hourly_rate, y.monthly_gross from public.pay_rates y
                where y.person_id = x.person_id and y.effective_from <= x.day
                order by y.effective_from desc limit 1) pr on pr.monthly_gross is null and pr.hourly_rate is not null
  left join lateral (
    select nullif(sum(h3.hours), 0)
           / nullif((select count(*) from generate_series(greatest(x.ref - 91, coalesce(x.p_start, x.ref - 91)), x.ref - 1, interval '1 day') g
                     where extract(isodow from g)::smallint = any (x.wd)
                       and not exists (select 1 from public.public_holidays ph2 where ph2.country = x.country and ph2.day = g::date)), 0) as h
    from public.hours_detail h3
    where h3.person_id = x.person_id and h3.confirmed_by is not null and h3.work_date between x.ref - 91 and x.ref - 1) avgd on true
$fn$;
revoke all on function app.absence_cost(uuid[], date, date) from public, anon, authenticated;

-- 1 Labour cost: salaries per calendar day of the month, absence from app.absence_cost.
CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = hd.person_id and x.restaurant_id = hd.restaurant_id
                         and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) filter (where r.confirmed_by is not null) as hours,
           sum(r.night_hours) filter (where r.confirmed_by is not null) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.confirmed_by is null or r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null then r.hours else 0 end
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
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select pr.restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(pr.restaurant_id)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr
      on pr.monthly_gross is not null and pr.restaurant_id = any (rids)
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0)) * (1 + (select contrib from g) / 100), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
$fn$;

-- 2 Labour by department: same methods; at most 6 months (a year took 9.9 s at 20 restaurants).
CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and (app.is_manager(id) or app.is_hr(id))
  ),
  rids as (select array_agg(id) as a from r),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (array(select id from r)) and h2.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.department_id,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = hd.person_id and x.restaurant_id = hd.restaurant_id
                         and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
  ),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           sum(x.hours) filter (where x.confirmed_by is not null) as hours,
           coalesce(sum(x.hours) filter (where x.confirmed_by is null), 0) as unconfirmed,
           coalesce(sum(
             case when x.confirmed_by is null or x.rate_h is null then 0 else
               x.rate_h * (
                   case when x.monthly_gross is null then x.hours else 0 end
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
  salaried as (
    select pr.restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(pr.restaurant_id)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null
    where pr.restaurant_id = any (array(select id from r))
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(array(select id from r), d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0)) * (1 + (select contrib from g) / 100), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  order by r.name, d.section nulls last, d.sort_order nulls last, d.name;
end $fn$;

-- 3 Payroll: leave, sick and holiday pay included; salaries not paid on unpaid or maternity days.
CREATE OR REPLACE FUNCTION public.payroll_month(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  return query
  with hd as (
    select hd.*, hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between m0 - 6 and m1
      and hd.person_id in (select h2.person_id from public.hours h2 where h2.restaurant_id = rid and h2.work_date between m0 and m1)
  ),
  w as (
    select hd.*, sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
                   over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
  ),
  rated as (
    select w.*, pr.hourly_rate as hr_d, pr.monthly_gross as mg_d,
           app.seniority(pp.start_date, w.work_date, j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h
    from w
    join public.people pp on pp.id = w.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = w.person_id and x.restaurant_id = rid and x.effective_from <= w.work_date
                       order by x.effective_from desc limit 1) pr on true
    where w.restaurant_id = rid and w.work_date between m0 and m1
  ),
  hcost as (
    select r2.person_id, coalesce(sum(case when r2.confirmed_by is null or r2.rate_h is null then 0 else
             r2.rate_h * (
                 case when r2.mg_d is null then r2.hours else 0 end
               + r2.night_hours   * coalesce((j ->> 'night_premium_pct')::numeric, 26) / 100
               + r2.holiday_hours * coalesce((j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(r2.hours, r2.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100 + case when r2.mg_d is not null then 1 else 0 end))
           end), 0) as c
    from rated r2 group by 1
  ),
  scost as (
    select pp.id as person_id,
           sum(x.monthly_gross * app.seniority(pp.start_date, dd::date, j) * app.salary_day_factor(pp.id, dd::date)) / extract(day from m1) as c
    from public.people pp
    cross join lateral generate_series(greatest(m0, coalesce(pp.start_date, m0)), least(m1, coalesce(pp.end_date, m1)), interval '1 day') dd
    join lateral (select y.monthly_gross from public.pay_rates y
                  where y.person_id = pp.id and y.restaurant_id = rid and y.effective_from <= dd::date
                  order by y.effective_from desc limit 1) x on x.monthly_gross is not null
    where pp.restaurant_id = rid or pp.id in (select y.person_id from public.pay_rates y where y.restaurant_id = rid and y.monthly_gross is not null)
    group by 1
  ),
  hrs as (
    select w.person_id,
           sum(w.hours) filter (where w.confirmed_by is not null) as hours,
           sum(w.night_hours) filter (where w.confirmed_by is not null) as night,
           sum(w.holiday_hours) filter (where w.confirmed_by is not null) as hol,
           sum(greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))) filter (where w.confirmed_by is not null) as ot,
           coalesce(sum(w.hours) filter (where w.confirmed_by is null), 0) as unconf
    from w where w.restaurant_id = rid and w.work_date between m0 and m1
    group by w.person_id
  ),
  absd as (
    select q.person_id, q.kind, count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where q.restaurant_id = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and (q.kind <> 'sick' or dd::date < app.sick_chain_start(q.person_id, dd::date) + 30)   -- after day 30 of a sickness the health fund (RFZO) pays
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date
    from public.people p
    where p.restaurant_id = rid and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date from public.people p where p.id in (select h.person_id from hrs h)
  ),
  acost as (
    select ac.person_id, sum(ac.cost) as c from app.absence_cost(array[rid], m0, m1) ac group by 1
  )
  select who.id, who.full_name, who.employment_type, who.start_date,
         greatest(0, coalesce(extract(year from age(m1, who.start_date)), 0))::int,
         pr.hourly_rate, pr.monthly_gross,
         round(coalesce(hrs.hours, 0), 2), round(coalesce(hrs.night, 0), 2), round(coalesce(hrs.hol, 0), 2),
         round(coalesce(hrs.ot, 0), 2), round(coalesce(hrs.unconf, 0), 2),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'annual_leave'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'paid_leave'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'sick'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind in ('unpaid_leave', 'maternity')), 0),
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0) + coalesce(acost.c, 0), 0)
  from who
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join acost on acost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                     where x.person_id = who.id and x.restaurant_id = rid and x.effective_from <= m1
                     order by x.effective_from desc limit 1) pr on true
  order by who.full_name;
end $fn$;

-- 4 Report: days with no nightly summary (missed run, before the first one, changed since) are worked out live.
drop function if exists public.report(date, date);
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  cut as (select case when d_to - d_from > 62 then least(d_to + 1, greatest(d_from, (now() at time zone 'Europe/Belgrade')::date - 35))
                      else d_from end as d),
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
end $fn$;
grant execute on function public.report(date, date) to authenticated;

-- 5 Nightly summaries: rebuild 40 days (more than the 35-day cut) plus up to 90 days that a later change removed.
create or replace function app.build_recent_summaries() returns integer
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare n int := 0; i int; d date; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  for i in 1..40 loop
    n := n + app.build_daily_summary(today - i);
  end loop;
  for d in select g::date from generate_series(greatest(today - 800, coalesce((select min(work_date) from public.hours), today - 41)), today - 41, interval '1 day') g
            where exists (select 1 from public.restaurants r where r.active
                            and not exists (select 1 from public.daily_summary ds where ds.restaurant_id = r.id and ds.business_date = g::date))
            order by 1 desc limit 90 loop
    n := n + app.build_daily_summary(d);
  end loop;
  return n;
end $fn$;

-- A change to hours, approved absences or pay rates removes the summaries it affects, so reports work those days out live
-- until the next nightly rebuild.
create or replace function app.summary_dirty() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  if tg_table_name = 'hours' then
    delete from public.daily_summary
     where (restaurant_id = old.restaurant_id and business_date = old.work_date)
        or (restaurant_id = new.restaurant_id and business_date = new.work_date);
  elsif tg_table_name = 'requests' then
    if coalesce(old.status::text, '') = 'approved' or coalesce(new.status::text, '') = 'approved' then
      delete from public.daily_summary
       where (restaurant_id = old.restaurant_id and business_date between old.start_date and old.end_date)
          or (restaurant_id = new.restaurant_id and business_date between new.start_date and new.end_date);
    end if;
  elsif tg_table_name = 'pay_rates' then
    delete from public.daily_summary
     where (restaurant_id = old.restaurant_id and business_date >= old.effective_from)
        or (restaurant_id = new.restaurant_id and business_date >= new.effective_from);
  end if;
  return null;
end $fn$;
drop trigger if exists summary_dirty on public.hours;
create trigger summary_dirty after insert or update or delete on public.hours for each row execute function app.summary_dirty();
drop trigger if exists summary_dirty on public.requests;
create trigger summary_dirty after insert or update or delete on public.requests for each row execute function app.summary_dirty();
drop trigger if exists summary_dirty on public.pay_rates;
create trigger summary_dirty after insert or update or delete on public.pay_rates for each row execute function app.summary_dirty();

-- 6 Clearing old leavers' records works when they had requests with a reason or note.
CREATE OR REPLACE FUNCTION public.anonymise_leavers(years integer DEFAULT 3)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare n int; ids uuid[]; uids uuid[];
begin
  if not app.is_owner() then raise exception 'Only an owner can anonymise records' using errcode = '42501'; end if;
  if years < 1 then raise exception 'Keep at least one year' using errcode = '22023'; end if;
  select array_agg(p.id), array_agg(p.user_id) filter (where p.user_id is not null) into ids, uids
    from public.people p
   where p.end_date < (now() at time zone 'Europe/Belgrade')::date - make_interval(years => years)
     and p.full_name not like 'Former employee %';
  if ids is null then return 0; end if;
  perform set_config('app.linking', 'on', true);          -- lets guard_people clear the sign-in link
  alter table public.people disable trigger guard_people_names;
  update public.people p set full_name = 'Former employee ' || left(p.id::text, 8), email = null, phone = null,
         date_of_birth = null, no_nights_until = null, user_id = null, photo_path = null
   where p.id = any (ids);
  get diagnostics n = row_count;
  alter table public.people enable trigger guard_people_names;
  perform set_config('app.linking', 'off', true);
  delete from public.staff_pins where person_id = any (ids);
  delete from public.person_checks where person_id = any (ids);
  alter table public.requests disable trigger guard_requests_decide;
  update public.requests set reason = null, note = null, decline_reason = null where person_id = any (ids);
  alter table public.requests enable trigger guard_requests_decide;
  if to_regclass('storage.objects') is not null then
    delete from storage.objects where bucket_id = 'profile-photos' and split_part(name, '/', 1) in (select unnest(ids)::text);
  end if;
  update public.audit_log a set old_row = null, new_row = null
   where a.row_id in (select unnest(ids)::text)
      or split_part(a.row_id, ':', 1) in (select unnest(ids)::text)
      or (a.old_row ->> 'person_id') in (select unnest(ids)::text)
      or (a.new_row ->> 'person_id') in (select unnest(ids)::text);
  if uids is not null then delete from auth.users where id = any (uids); end if;
  return n;
end $fn$;

-- 7 Annual leave days (Art. 70): a week of leave counts as 5 working days whatever the person's pattern
--   (each of their working days weighs 5 / days they work a week); holidays and approved sick days don't count.
create or replace function app.annual_leave_days(pid uuid, a date, b date, yr integer) returns integer
language sql stable security definer set search_path = public, pg_temp as $fn$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  d as (
    select d::date as day, date_trunc('week', d)::date as wk
    from p cross join generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
    where extract(isodow from d)::smallint = any (p.wd)
      and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = d::date)
      and not exists (select 1 from public.requests s where s.person_id = pid and s.kind = 'sick' and s.status = 'approved'
                        and d::date between s.start_date and s.end_date)
  )
  select coalesce(sum(least(5, round(n * 5.0 / greatest(1, cardinality((select wd from p)))))), 0)::int
  from (select wk, count(*) as n from d group by wk) w
$fn$;
revoke all on function app.annual_leave_days(uuid, date, date, integer) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.leave_base(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $fn$
  with p as (
    select p.*, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(p.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.contract_type in ('temporary', 'student', 'supplementary') then 0
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(app.annual_leave_days(p.id, q.start_date, q.end_date, yr))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
             and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)), 0)
  from p
$fn$;
grant execute on function app.leave_base(uuid, integer) to authenticated;

-- Carry-over into a year: HR's opening balance when set (e.g. 2026 into 2027), else what was left of last year's own
-- days plus the carry-over used by 30 June, at most the entitlement less 10 days (Art. 73: two weeks in the year).
create or replace function app.carry_in(pid uuid, yr integer) returns numeric
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare o numeric; p record; c_prev numeric; base numeric; used_h1 numeric; full_days numeric;
begin
  select * into p from public.people where id = pid;
  if p is null then return 0; end if;
  if auth.uid() is not null and pid is distinct from app.me() and not (app.is_manager(p.restaurant_id) or app.is_hr(p.restaurant_id)) then
    return 0;
  end if;
  select carry_days into o from public.leave_balances where person_id = pid and year = yr;
  if found then return o; end if;
  if yr <= 2027 or (p.start_date is not null and p.start_date >= make_date(yr, 1, 1)) then return 0; end if;
  if p.contract_type in ('temporary', 'student', 'supplementary') then return 0; end if;
  c_prev := app.carry_in(pid, yr - 1);
  base := app.leave_base(pid, yr - 1);
  select coalesce(sum(app.annual_leave_days(pid, q.start_date, least(q.end_date, make_date(yr - 1, 6, 30)), yr - 1)), 0) into used_h1
    from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
     and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date >= make_date(yr - 1, 1, 1);
  full_days := coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20);
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));
end $fn$;
revoke all on function app.carry_in(uuid, integer) from public, anon;
grant execute on function app.carry_in(uuid, integer) to authenticated;

create or replace function public.leave_left(pid uuid, yr integer default (extract(year from (now() at time zone 'Europe/Belgrade')))::integer)
returns numeric language sql stable set search_path = public, pg_temp as $fn$
  with c as (select app.carry_in(pid, yr) as carry),
  early as (select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) as used
            from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
              and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1))
  select app.leave_base(pid, yr)
       + (select case when (now() at time zone 'Europe/Belgrade')::date <= make_date(yr, 6, 30) then c.carry
                      else least(c.carry, (select used from early)) end from c)
$fn$;
grant execute on function public.leave_left(uuid, integer) to authenticated;
grant execute on function app.annual_leave_days(uuid, date, date, integer) to authenticated;

-- Checks an annual leave request against what is left: carry-over only for days up to 30 June, pending leave of last
-- year taken off the carry-over. Used when asking and again when approving.
create or replace function app.check_annual_leave(rid_req uuid, pid uuid, s date, e date) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare yr int; want int; want_h1 int; pend int; pend_h1 int; appr_h1 int; pend_prev int; base numeric; carry numeric; avail numeric;
begin
  for yr in select generate_series(extract(year from s)::int, extract(year from e)::int) loop
    want := app.annual_leave_days(pid, s, e, yr);
    want_h1 := case when s <= make_date(yr, 6, 30) then app.annual_leave_days(pid, s, least(e, make_date(yr, 6, 30)), yr) else 0 end;
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)), 0),
           coalesce(sum(case when q.start_date <= make_date(yr, 6, 30)
                             then app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr) else 0 end), 0)
      into pend, pend_h1
      from public.requests q
     where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) into appr_h1
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr - 1)), 0) into pend_prev
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr - 1, 12, 31) and q.end_date >= make_date(yr - 1, 1, 1);
    base := app.leave_base(pid, yr);
    if base is null then continue; end if;
    carry := greatest(0, app.carry_in(pid, yr) - pend_prev);
    avail := base + least(carry, appr_h1 + pend_h1 + want_h1);
    if want + pend > avail then
      raise exception 'This is % leave days in %, but only % are left (% already waiting for approval)',
        want, yr, greatest(0, avail - pend), pend using errcode = '22023';
    end if;
  end loop;
end $fn$;
revoke all on function app.check_annual_leave(uuid, uuid, date, date) from public, anon, authenticated;

-- A request touching a week whose pay is locked can't be approved until HR reopens that week.
create or replace function app.request_in_locked_week(rid uuid, s date, e date) returns date
language sql stable security definer set search_path = public, pg_temp as $fn$
  select min(g::date) from generate_series(s, e, interval '1 day') g where app.week_locked(rid, g::date)
$fn$;
revoke all on function app.request_in_locked_week(uuid, date, date) from public, anon, authenticated;

-- Leave decision letter: working days as the balance counts them and the day the person is back.
create or replace function public.request_leave_info(req uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare q record; p record; days int := 0; n int; yr int; back date; py jsonb := '{}';
begin
  select * into q from public.requests where id = req;
  if q is null then return null; end if;
  if not (q.person_id = app.me() or app.is_manager(q.restaurant_id) or app.is_hr(q.restaurant_id)) then return null; end if;
  select * into p from public.people where id = q.person_id;
  for yr in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    n := case when q.kind = 'annual_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)
              else app.leave_days(q.person_id, q.start_date, q.end_date, yr) end;
    days := days + n;
    if n > 0 then py := py || jsonb_build_object(yr::text, n); end if;
  end loop;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object('days', days, 'per_year', py, 'back', back, 'work_days', coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]));
end $fn$;
revoke all on function public.request_leave_info(uuid) from public, anon;
grant execute on function public.request_leave_info(uuid) to authenticated;

-- 8 Requests: death and blood donation reasons in Serbian too; carry-over rules; locked weeks.
CREATE OR REPLACE FUNCTION app.guard_requests()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  if new.kind <> 'swap' and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind <> 'swap'
          and not (new.kind in ('sick', 'maternity') and q.kind in ('annual_leave', 'day_off'))
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if new.person_id = app.me() and new.start_date < today - (case when new.kind = 'sick' then 7 else 0 end) then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ~* '^\s*(death|smrt|preminu)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ~* '^\s*(blood donation|davanje krvi|dobrovoljno davanje)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje)';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $fn$;

create or replace function app.guard_requests_decide() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  if auth.uid() is null then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
      raise exception 'The week of % is locked. HR can reopen it with a reason',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := app.me();
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $fn$;

-- 9 Swaps: not onto someone who is off, and not if it breaks a labour rule for the colleague.
CREATE OR REPLACE FUNCTION app.apply_swap()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare moved int; before text[]; after_w text;
begin
  if new.kind <> 'swap' or new.status <> 'approved' or old.status = 'approved' then return new; end if;
  if new.swap_agreed_at is null then
    raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.swap_person_id = app.me() then
    raise exception 'The person who agrees to a swap cannot approve it' using errcode = '42501';
  end if;
  if not app.works_at(new.swap_person_id, new.restaurant_id) then
    raise exception 'The colleague must work in this restaurant, and cannot approve their own swap' using errcode = '23514';
  end if;
  if exists (select 1 from public.people c where c.id = new.swap_person_id and c.end_date is not null and c.end_date < new.end_date) then
    raise exception 'The colleague has left by then' using errcode = '23514';
  end if;
  if exists (select 1 from public.requests q where q.person_id = new.swap_person_id and q.status = 'approved' and q.kind <> 'swap'
               and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'The colleague is off on that day' using errcode = '23514';
  end if;
  select coalesce(array_agg(w.warning || coalesce(w.work_date::text, '')), '{}') into before
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id;
  if exists (select 1 from public.shifts s where s.person_id = new.swap_person_id and s.kind = 'work'
               and s.work_date between new.start_date and new.end_date) then
    raise exception 'The colleague already has a shift that day. Change the rota by hand' using errcode = '23505';
  end if;
  update public.shifts s set person_id = new.swap_person_id
   where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id and s.kind = 'work'
     and s.work_date between new.start_date and new.end_date;
  get diagnostics moved = row_count;
  if moved = 0 then raise exception 'There is no shift to swap on that day' using errcode = '23514'; end if;
  select w.warning into after_w
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id and not (w.warning || coalesce(w.work_date::text, '') = any (before)) limit 1;
  if after_w is not null then
    raise exception 'This swap breaks a labour rule for the colleague: %', after_w using errcode = '23514';
  end if;
  return new;
end $fn$;

-- 10 PINs: only HR resets the PIN of someone who already signs in; a reset signs them out.
CREATE OR REPLACE FUNCTION public.set_pin(pid uuid, pin text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.is_manager(rid) or app.is_hr(rid)) then raise exception 'Only a manager can set a PIN'; end if;
  if exists (select 1 from public.role_assignments where person_id = pid and role <> 'staff') then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs') then
    raise exception 'This person signs in with their email, so a PIN cannot be set';
  end if;
  if pin !~ '^[0-9]{6}$' then raise exception 'A PIN is 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%'
     or pin ~ '^(\d\d)\1\1$' or pin ~ '^(\d\d\d)\1$' then
    raise exception 'That PIN is too easy to guess';
  end if;
  if uid is not null and not app.is_hr(rid) then
    raise exception 'Only HR can reset the PIN of someone who already signs in' using errcode = '42501';
  end if;
  insert into public.staff_pins (person_id, pin_hash, must_change, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, must_change = true, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, case when uid is null then 'SET PIN' else 'RESET PIN' end,
          jsonb_build_object('person_id', pid, 'signed_in_before', uid is not null));
  -- a reset signs the person out everywhere
  if uid is not null and to_regclass('auth.sessions') is not null then
    execute 'delete from auth.sessions where user_id = $1' using uid;
  end if;
end $fn$;

CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text default null)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  if sp.must_change and sp.set_at < now() - interval '7 days' then
    return jsonb_build_object('status', 'expired');          -- a PIN set by someone else works for 7 days
  end if;
  if sp.must_change then
    if new_pin is null then
      update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
      return jsonb_build_object('status', 'choose_pin');
    end if;
    if new_pin !~ '^[0-9]{6}$' or new_pin = upin or new_pin ~ '^(\d)\1+$' or '0123456789012' like '%' || new_pin || '%'
       or '9876543210987' like '%' || new_pin || '%' or new_pin ~ '^(\d\d)\1\1$' or new_pin ~ '^(\d\d\d)\1$' then
      return jsonb_build_object('status', 'bad_new_pin');
    end if;
    update public.staff_pins set pin_hash = crypt(new_pin, gen_salt('bf', 8)), must_change = false where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid, 'pin_set_by', sp.set_by, 'pin_set_at', sp.set_at));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $fn$;
revoke all on function public.pin_login(text, text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text, text) to service_role;

-- 11 Nobody gives themselves a role (owners excepted).
create or replace function app.can_grant(pid uuid, r app_role, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $fn$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when rid is null then app.has_role(null, array['group_hr']::public.app_role[]) and app.role_rank(r) < 4
    else app.is_hr(rid)
         and app.role_rank(r) < app.my_rank(rid)
         and (exists (select 1 from public.people where id = pid and restaurant_id = rid)
              or app.has_role(null, array['group_hr']::public.app_role[]))
  end
$fn$;

-- 12 Team rota: any date is taken as its week (a Sunday date showed the next, unpublished week).
create or replace function public.team_rota(rid uuid, week date)
returns table(person_id uuid, full_name text, department text, job_title text, work_date date, start_at timestamp without time zone, end_at timestamp without time zone)
language sql stable security definer set search_path = public, pg_temp as $fn$
  with w0 as (select week - (extract(isodow from week)::int - 1) as wk)
  select s.person_id, p.full_name, d.name, coalesce(s.job_title, p.job_title), s.work_date, s.start_at, s.end_at
  from w0, public.shifts s
  join public.people p on p.id = s.person_id
  left join public.departments d on d.id = coalesce(s.department_id, p.department_id)
  where s.restaurant_id = rid and s.kind = 'work' and s.work_date between w0.wk and w0.wk + 6
    and app.is_member(rid)
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = w0.wk and w.status <> 'draft')
  order by d.sort_order nulls last, d.name, p.full_name, s.work_date, s.start_at
$fn$;

-- 13 HR alerts: for Group HR too; fixed-term contracts past 24 months (Art. 37); missing checks for under-18s (Art. 25).
create or replace function public.hr_alerts()
returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
language sql stable security definer set search_path = public, pg_temp as $fn$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.is_manager(p.restaurant_id) or app.is_hr(p.restaurant_id)) and (p.end_date is null or p.end_date >= t.d - 30))
  select p.id, p.full_name, p.restaurant_id, x.what, x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end, false),
    ('Probation ends', p.probation_end, false),
    ('Health certificate expires', (select c.expires_on from public.person_checks c where c.person_id = p.id and c.item = 'health_check'), true),
    ('No night work or overtime until', p.no_nights_until, false)
  ) x(what, due, keep)
  where x.due is not null and x.due <= t.d + 30 and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract over 24 months', (p.start_date + interval '24 months')::date,
         ((p.start_date + interval '24 months')::date - t.d)::int
  from p cross join t
  where p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$fn$;

-- 14 Clock-in: two quick taps no longer open two entries.
CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if r.latitude is null and not r.clock_anywhere then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if not r.clock_anywhere and (lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180) then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := case when r.latitude is not null and lat is not null and lng is not null
               then app.distance_m(lat, lng, r.latitude, r.longitude) else 0 end;
  if r.clock_anywhere then null;
  elsif coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  if not r.clock_anywhere and dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
    return jsonb_build_object('status', 'too_far', 'distance_m', round(dist), 'radius_m', r.clock_radius_m);
  end if;
  select * into e from public.clock_entries where person_id = pid and out_at is null order by in_at desc limit 1 for update;
  if act = 'in' then
    if e.id is not null and e.in_at > now() - interval '16 hours' then
      return jsonb_build_object('status', 'already_in', 'in_at', e.in_at);
    end if;
    local_in := now() at time zone r.timezone;
    bd := local_in::date;
    if local_in::time < '06:00' and not exists (
         select 1 from public.shifts s
          where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = local_in::date
            and s.start_at between local_in - interval '3 hours' and local_in + interval '3 hours') then
      bd := bd - 1;
    end if;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)));
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(coalesce(acc, 0))
     where id = e.id;
    local_in := date_trunc('minute', e.in_at at time zone r.timezone);
    local_out := date_trunc('minute', now() at time zone r.timezone);
    if local_out <= local_in then local_out := local_in + interval '1 minute'; end if;
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    if hid is not null and not exists (select 1 from public.clock_entries where hours_id = hid) then
      update public.hours set start_at = local_in, end_at = local_out, source = 'clock',
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
      values (rid, pid, e.work_date, local_in, local_out, 0, 'clock')
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock'
      returning id into hid;
    end if;
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round((extract(epoch from (local_out - local_in)) / 3600)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $fn$;

-- 15 Float: not 'NaN'.
create or replace function public.set_standard_float(rid uuid, amount numeric) returns numeric
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can set the float' using errcode = '42501'; end if;
  if amount is not null and (amount = 'NaN'::numeric or amount < 0) then raise exception 'The float cannot be below zero' using errcode = '22023'; end if;
  update public.restaurants set standard_float = amount where id = rid;
  return amount;
end $fn$;

-- 16 Deduction limits for hourly staff use their actual pay.
create or replace function app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric,
                                                       p_eff date, p_excl uuid, p_numbers boolean) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare pay numeric; hr numeric; mg numeric; avg3 numeric; per_month numeric; months int; worst numeric; m0 date := date_trunc('month', p_eff)::date;
begin
  if p_kind not in ('advance', 'loan', 'deduction') then return; end if;
  select x.monthly_gross, x.hourly_rate into mg, hr from public.pay_rates x
   where x.person_id = p_person and x.effective_from <= p_eff
   order by x.effective_from desc limit 1;
  -- hourly staff: their average pay of the last 3 full months (confirmed hours x rate), else a full-time month
  if mg is null and hr is not null then
    select sum(h.hours) * hr / 3 into avg3 from public.hours_detail h
     where h.person_id = p_person and h.confirmed_by is not null
       and h.work_date >= (date_trunc('month', p_eff) - interval '3 months')::date and h.work_date < date_trunc('month', p_eff)::date;
  end if;
  pay := coalesce(mg, nullif(avg3, 0), hr * coalesce((app.rules(rid) ->> 'salaried_month_hours')::numeric, 173.33));
  if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
  per_month := least(p_amount, coalesce(p_inst, p_amount));
  months := greatest(1, ceil(p_amount / per_month)::int);
  if p_kind = 'deduction' and (per_month > pay * 0.2 or months > 3) then
    if p_numbers then
      raise exception 'A disciplinary deduction is at most 20%% of base pay (% RSD a month) for up to 3 months', round(pay * 0.2) using errcode = '23514';
    end if;
    raise exception 'A disciplinary deduction is at most 20%% of base pay for up to 3 months' using errcode = '23514';
  end if;
  select max(per_month + coalesce((
           select sum(least(c.amount, coalesce(c.monthly_installment, c.amount))) from public.pay_changes c
            where c.person_id = p_person and c.id is distinct from p_excl and c.status in ('pending', 'approved')
              and c.kind in ('advance', 'loan', 'deduction', 'fine')
              and date_trunc('month', c.effective_date) <= m
              and date_trunc('month', c.effective_date) + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
    into worst
    from generate_series(m0, m0 + ((months - 1) * interval '1 month'), interval '1 month') m;
  if worst > pay / 3 then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
        round(worst), round(pay / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of pay. Spread them over more months' using errcode = '23514';
  end if;
end $fn$;

-- 17 End of day: paid-outs over the limit need a second name.
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare lim numeric; t jsonb; tot numeric := 0;
begin
  -- an empty float means the usual float
  if new.float_amount is null then
    select r.standard_float into new.float_amount from public.restaurants r where r.id = new.restaurant_id;
  end if;
  if new.terminals is not null and jsonb_typeof(new.terminals) = 'array' and jsonb_array_length(new.terminals) > 0 then
    for t in select * from jsonb_array_elements(new.terminals) loop
      if coalesce(trim(t ->> 'name'), '') = '' or (t ->> 'amount') is null or (t ->> 'amount')::numeric < 0 then
        raise exception 'Each card terminal needs a name and an amount of 0 or more' using errcode = '23514';
      end if;
      tot := tot + (t ->> 'amount')::numeric;
    end loop;
    new.card_terminal := tot;
  elsif new.terminals is not null and jsonb_typeof(new.terminals) <> 'array' then
    raise exception 'Card terminals must be a list' using errcode = '23514';
  end if;
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  if app.week_locked(new.restaurant_id, new.business_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.business_date, 'DD.MM.YYYY')
      using errcode = '42501';
  end if;
  if new.witness_id is not null and not app.works_at(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if not app.works_at(new.void_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and coalesce(trim(new.float_reason), '') = ''
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount) then
    raise exception 'The float is not the usual % RSD. Give a reason', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if not app.works_at(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '') then
    raise exception 'Enter the Z report number' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    new.edited_by := app.me();
    new.edited_at := now();
  end if;
  return new;
end $fn$;

-- 18 Card tips go through the card terminal: card difference = terminal - card payments - card tips.
do $$ begin
  if not exists (select 1 from pg_attribute a where a.attrelid = 'public.daily_closes'::regclass and a.attname = 'card_diff'
                 and pg_get_expr((select adbin from pg_attrdef d where d.adrelid = a.attrelid and d.adnum = a.attnum), a.attrelid) like '%card_tips%') then
    alter table public.daily_closes drop constraint if exists daily_closes_card_diff_reason;
    -- test data written before this rule: its terminal totals did not include the card tips
    update public.daily_closes c
       set terminals = case when c.terminals is not null and jsonb_typeof(c.terminals) = 'array' and jsonb_array_length(c.terminals) > 0
                            then jsonb_set(c.terminals, array[(jsonb_array_length(c.terminals) - 1)::text, 'amount'],
                                           to_jsonb(((c.terminals -> (jsonb_array_length(c.terminals) - 1)) ->> 'amount')::numeric + c.card_tips))
                            else c.terminals end,
           card_terminal = c.card_terminal + c.card_tips
     where c.card_terminal is not null and c.card_tips > 0;
    alter table public.daily_closes drop column card_diff;
    alter table public.daily_closes add column card_diff numeric(14,2) generated always as (card_terminal - card_payments - card_tips) stored;
  end if;
end $$;
alter table public.daily_closes drop constraint if exists daily_closes_card_diff_reason;
alter table public.daily_closes add constraint daily_closes_card_diff_reason
  check (card_terminal is null or card_terminal = card_payments + card_tips or coalesce(trim(card_diff_reason), '') <> '') not valid;
-- VAT is at most the VAT share of the sales (20/120, 10/110), so the taxable base can't be typed in by mistake.
alter table public.daily_closes drop constraint if exists daily_closes_vat_share;
alter table public.daily_closes add constraint daily_closes_vat_share
  check (vat_20 <= round(net_sales * 20 / 120, 2) + 1 and vat_10 <= round(net_sales * 10 / 110, 2) + 1) not valid;

-- Rebuild every summary with the new methods.
do $$ declare d date; begin
  for d in select generate_series(coalesce(least((select min(work_date) from public.hours), (select min(business_date) from public.daily_closes)),
                                           (now() at time zone 'Europe/Belgrade')::date - 1),
                                  (now() at time zone 'Europe/Belgrade')::date - 1, interval '1 day')::date loop
    perform app.build_daily_summary(d);
  end loop;
end $$;
