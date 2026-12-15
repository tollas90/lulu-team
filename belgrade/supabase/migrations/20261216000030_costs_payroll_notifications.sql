-- Costs follow the restaurant where hours are worked, pay follows the employer (decisions 1 and 2),
-- one approved rate per person, the cover recharge list, and notifications (decision 8).

---------------------------------------------------------------------------------------------------------------
-- Labour cost: where the hours are worked, at the person's own rate. A salaried person's hours in another
-- restaurant are charged there and taken off their home restaurant (the recharge), so nobody is paid twice.
---------------------------------------------------------------------------------------------------------------
create or replace function app.labour(rids uuid[], d_from date, d_to date)
returns table(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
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
    left join lateral app.rate_on(hd.person_id, hd.work_date) pr on true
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
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(p.restaurant_id)) / app.month_days(dd.day)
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
$$;

create or replace function app.absence_cost(rids uuid[], d_from date, d_to date)
returns table(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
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
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is null and pr.hourly_rate is not null
  left join lateral (
    select nullif(sum(h3.hours), 0)
           / nullif((select count(*) from generate_series(greatest(x.ref - 91, coalesce(x.p_start, x.ref - 91)), x.ref - 1, interval '1 day') g
                     where extract(isodow from g)::smallint = any (x.wd)
                       and not exists (select 1 from public.public_holidays ph2 where ph2.country = x.country and ph2.day = g::date)), 0) as h
    from public.hours_detail h3
    where h3.person_id = x.person_id and h3.confirmed_by is not null and h3.work_date between x.ref - 91 and x.ref - 1) avgd on true
$$;

create or replace function public.labour_by_department(d_from date, d_to date)
returns table(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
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
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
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
    left join lateral app.rate_on(hd.person_id, hd.work_date) pr on true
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
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(p.restaurant_id)) / app.month_days(dd.day)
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
end $$;

-- Rota plan: planned cost uses each person's own rate; a salaried visitor's planned hours are costed here.
create or replace function public.rota_plan(rid uuid, week date)
returns table(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'pay', 2) as pay, app.rules(rid) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, round(avg(c.sales_ex_vat), 0) as sales, round(avg(c.covers), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.person_id, p.restaurant_id as home,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  wt as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  pl as (
    select wt.day, sum(wt.h) as hours, count(distinct wt.person_id)::int as heads,
           sum(coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null or wt.home <> rid then wt.h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                      + case when wt.monthly_gross is not null then 1 else 0 end))) as hourly_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(p.start_date, d.day, (select j from ok)) * 12 / 365) as cost
    from d join public.people p on p.restaurant_id = rid
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  bt as (select b.labour_target_pct from public.restaurant_budgets b
         where b.restaurant_id = rid and b.month = date_trunc('month', week)::date),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round((coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100), 0) end,
         case when ok.pay and f.sales > 0
              then round(100 * (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100) / f.sales, 1) end,
         coalesce((select labour_target_pct from bt), g.target),
         f.set_by_hand, f.note
  from d cross join ok cross join g
  left join f on f.day = d.day left join pl on pl.day = d.day left join sal on sal.day = d.day
  where ok.m
  order by d.day
$$;

-- Deduction limits read the person's approved rate.
do $$
declare src text;
begin
  select pg_get_functiondef('app.check_deduction_limits(uuid,uuid,text,numeric,numeric,date,uuid,boolean)'::regprocedure) into src;
  src := replace(src, E'select x.monthly_gross, x.hourly_rate into mg, hr from public.pay_rates x\n   where x.person_id = p_person and x.effective_from <= p_eff\n   order by x.effective_from desc limit 1;',
                      E'select x.monthly_gross, x.hourly_rate into mg, hr from app.rate_on(p_person, p_eff) x;');
  execute src;
end $$;

---------------------------------------------------------------------------------------------------------------
-- Payroll by employer: everyone whose home restaurant this is, with all their hours wherever they worked.
---------------------------------------------------------------------------------------------------------------
drop function if exists public.payroll_month(uuid, date);
create function public.payroll_month(rid uuid, month date)
returns table(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric,
              monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric,
              unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer,
              cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text,
              hours_elsewhere numeric, pending_rate boolean)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  return query
  with home as (select p.id from public.people p where p.restaurant_id = rid),
  hd as (
    select hd.*, hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between m0 - 6 and m1 and hd.person_id in (select id from home)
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
    left join lateral app.rate_on(w.person_id, w.work_date) pr on true
    where w.work_date between m0 and m1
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
    join lateral app.rate_on(pp.id, dd::date) x on x.monthly_gross is not null
    where pp.restaurant_id = rid
    group by 1
  ),
  hrs as (
    select w.person_id,
           sum(w.hours) filter (where w.confirmed_by is not null) as hours,
           sum(w.night_hours) filter (where w.confirmed_by is not null) as night,
           sum(w.holiday_hours) filter (where w.confirmed_by is not null) as hol,
           sum(greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))) filter (where w.confirmed_by is not null) as ot,
           coalesce(sum(w.hours) filter (where w.confirmed_by is null), 0) as unconf,
           coalesce(sum(w.hours) filter (where w.confirmed_by is not null and w.restaurant_id <> rid), 0) as away
    from w where w.work_date between m0 and m1
    group by w.person_id
  ),
  absd as (
    select q.person_id, q.kind, count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where p.restaurant_id = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and (q.kind <> 'sick' or dd::date < app.sick_chain_start(q.person_id, dd::date) + 30)   -- after day 30 of a sickness the health fund (RFZO) pays
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
    from public.people p
    where p.restaurant_id = rid and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
    from public.people p where p.id in (select h.person_id from hrs h)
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
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0) + coalesce(acost.c, 0), 0),
         co.name, co.pib, who.employer_id, who.contract_type, upper(left(who.id::text, 8)),
         round(coalesce(hrs.away, 0), 2),
         exists (select 1 from public.pay_rates x where x.person_id = who.id and x.status = 'pending')
  from who
  left join public.companies co on co.id = who.employer_id
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join acost on acost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral app.rate_on(who.id, m1) pr on true
  order by who.full_name;
end $$;
revoke execute on function public.payroll_month(uuid, date) from public, anon;
grant execute on function public.payroll_month(uuid, date) to authenticated;

-- Cover recharge: confirmed hours someone worked outside their home restaurant in a month, costed at their own
-- rate plus premiums and employer contributions. The host restaurant carries the cost; the employer pays the person.
create or replace function public.cover_recharge(month date)
returns table(person_id uuid, full_name text, home_restaurant text, employer text, host_restaurant text, host_company text,
              same_company boolean, hours numeric, cost numeric)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with m as (select date_trunc('month', month)::date as m0, (date_trunc('month', month) + interval '1 month - 1 day')::date as m1),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  x as (
    select hd.*, p.full_name, p.restaurant_id as home, p.employer_id, p.start_date, app.rules(hd.restaurant_id) as j
    from public.hours_detail hd cross join m
    join public.people p on p.id = hd.person_id
    where hd.work_date between m.m0 and m.m1 and hd.confirmed_by is not null and hd.restaurant_id <> p.restaurant_id
      and (app.is_group_hr() or app.can(hd.restaurant_id, 'payroll', 1) or app.can(p.restaurant_id, 'payroll', 1))
  )
  select x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id is not distinct from hc.id,
         round(sum(x.hours), 2),
         round(sum(app.seniority(x.start_date, x.work_date, x.j)
                   * case when pr.monthly_gross is null then pr.hourly_rate
                          else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((x.j ->> 'salaried_month_hours')::numeric, 173.33)) end
                   * (x.hours + x.night_hours * coalesce((x.j ->> 'night_premium_pct')::numeric, 26) / 100
                              + x.holiday_hours * coalesce((x.j ->> 'holiday_premium_pct')::numeric, 110) / 100))
               * (1 + (select contrib from g) / 100), 0)
  from x
  left join lateral app.rate_on(x.person_id, x.work_date) pr on true
  join public.restaurants rr on rr.id = x.restaurant_id
  join public.restaurants hr on hr.id = x.home
  left join public.companies ec on ec.id = x.employer_id
  left join public.companies hc on hc.id = rr.company_id
  group by x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id, hc.id
  order by ec.name nulls last, rr.name, x.full_name
$$;
revoke execute on function public.cover_recharge(date) from public, anon;
grant execute on function public.cover_recharge(date) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Decision 8: notifications. Every notice shows in the app; with a phone subscribed it is also pushed.
---------------------------------------------------------------------------------------------------------------
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null references public.people(id) on delete cascade,
  kind text not null,
  ref text not null default '',
  title_en text not null, body_en text not null, title_sr text not null, body_sr text not null,
  url text not null default '#/',
  created_at timestamptz not null default now(),
  read_at timestamptz,
  push_state text not null default 'waiting' check (push_state in ('waiting', 'sent', 'none', 'failed')),
  pushed_at timestamptz
);
create unique index if not exists notifications_open_ref on public.notifications (person_id, kind, ref) where read_at is null and push_state = 'waiting';
create index if not exists notifications_person_idx on public.notifications (person_id, created_at desc);
create index if not exists notifications_waiting_idx on public.notifications (created_at) where push_state = 'waiting';
alter table public.notifications enable row level security;
grant select on public.notifications to authenticated;
grant select, update on public.notifications to service_role;
create policy own_read on public.notifications for select to authenticated using (person_id = app.me());

create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null references public.people(id) on delete cascade,
  endpoint text not null unique check (endpoint ~ '^https://' and length(endpoint) < 1000),
  p256dh text not null check (length(p256dh) < 200),
  auth text not null check (length(auth) < 100),
  lang text not null default 'en' check (lang in ('en', 'sr')),
  created_at timestamptz not null default now(),
  last_ok_at timestamptz
);
alter table public.push_subscriptions enable row level security;
grant select on public.push_subscriptions to authenticated;
grant select, update, delete on public.push_subscriptions to service_role;
create policy own_subs on public.push_subscriptions for select to authenticated using (person_id = app.me());

create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  insert into public.push_subscriptions (person_id, endpoint, p256dh, auth, lang)
  values (app.me(), p_endpoint, p_p256dh, p_auth, case when p_lang = 'sr' then 'sr' else 'en' end)
  on conflict (endpoint) do update set person_id = excluded.person_id, p256dh = excluded.p256dh, auth = excluded.auth,
                                       lang = excluded.lang, created_at = now();
end $$;
create or replace function public.delete_push_subscription(p_endpoint text) returns void
language sql security definer set search_path = public, pg_temp as $$
  delete from public.push_subscriptions where endpoint = p_endpoint and person_id = app.me()
$$;
create or replace function public.mark_notifications_read(ids uuid[]) returns void
language sql security definer set search_path = public, pg_temp as $$
  update public.notifications set read_at = now()
   where person_id = app.me() and read_at is null and (ids is null or id = any (ids))
$$;
revoke execute on function public.save_push_subscription(text, text, text, text) from public, anon;
revoke execute on function public.delete_push_subscription(text) from public, anon;
revoke execute on function public.mark_notifications_read(uuid[]) from public, anon;
grant execute on function public.save_push_subscription(text, text, text, text) to authenticated;
grant execute on function public.delete_push_subscription(text) to authenticated;
grant execute on function public.mark_notifications_read(uuid[]) to authenticated;

create or replace function app.notify(pid uuid, p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if pid is null or pid is not distinct from app.me() then return; end if;
  if not exists (select 1 from public.people where id = pid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)) then
    return;
  end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, p_kind, coalesce(p_ref, ''), t_en, b_en, t_sr, b_sr, coalesce(p_url, '#/'))
  on conflict (person_id, kind, ref) where read_at is null and push_state = 'waiting'
  do update set title_en = excluded.title_en, body_en = excluded.body_en, title_sr = excluded.title_sr,
                body_sr = excluded.body_sr, url = excluded.url, created_at = now();
end $$;
revoke execute on function app.notify(uuid, text, text, text, text, text, text, text) from public, anon, authenticated;

create or replace function app.day_en(d date) returns text language sql immutable as $$ select to_char(d, 'Dy DD.MM.') $$;
create or replace function app.day_sr(d date) returns text language sql immutable as $$
  select (array['pon', 'uto', 'sre', 'čet', 'pet', 'sub', 'ned'])[extract(isodow from d)::int] || ' ' || to_char(d, 'DD.MM.')
$$;

-- Rota published: everyone with a shift that week.
create or replace function app.notify_rota() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid; rname text;
begin
  if auth.uid() is null or new.status <> 'published' or (tg_op = 'UPDATE' and old.status <> 'draft') then return new; end if;
  select name into rname from public.restaurants where id = new.restaurant_id;
  for pid in select distinct s.person_id from public.shifts s
              where s.restaurant_id = new.restaurant_id and s.kind = 'work' and s.work_date between new.week_start and new.week_start + 6 loop
    perform app.notify(pid, 'rota', new.restaurant_id::text || new.week_start::text,
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM.')),
      'Raspored je objavljen', format('%s: vaše smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/');
  end loop;
  return new;
end $$;
drop trigger if exists notify_rota on public.rota_weeks;
create trigger notify_rota after insert or update of status on public.rota_weeks for each row execute function app.notify_rota();

-- A shift changed after the week was published (today or later).
create or replace function app.notify_shift() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid; txt_en text; txt_sr text; d date;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not exists (select 1 from public.rota_weeks w
                    where w.restaurant_id = case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end
                      and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft') then
      continue;
    end if;
    select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI'), ', ' order by x.start_at) into txt_en
      from public.shifts x where x.person_id = pid and x.kind = 'work' and x.work_date = d;
    txt_sr := txt_en;
    perform app.notify(pid, 'shift', d::text,
      'Shift changed: ' || app.day_en(d),
      case when txt_en is null then format('You no longer have a shift on %s.', app.day_en(d))
           else format('Your shift on %s is now %s.', app.day_en(d), txt_en) end,
      'Promena smene: ' || app.day_sr(d),
      case when txt_sr is null then format('Više nemate smenu %s.', app.day_sr(d))
           else format('Vaša smena %s je sada %s.', app.day_sr(d), txt_sr) end,
      '#/');
  end loop;
  return null;
end $$;
drop trigger if exists notify_shift on public.shifts;
create trigger notify_shift after insert or update or delete on public.shifts for each row execute function app.notify_shift();

-- Swaps asked of you, and decisions on your requests.
create or replace function app.notify_request() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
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
      'Zahtev za zamenu', format('%s vas moli da preuzmete smenu %s.', who, app.day_sr(new.start_date)), '#/');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform app.notify(new.person_id, 'request', new.id::text,
      case when new.status = 'approved' then 'Request approved' else 'Request declined' end,
      format('Your %s from %s was %s%s.', k_en, app.day_en(new.start_date), new.status,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      case when new.status = 'approved' then 'Zahtev odobren' else 'Zahtev odbijen' end,
      format('Vaš zahtev (%s) od %s je %s%s.', k_sr, app.day_sr(new.start_date),
             case when new.status = 'approved' then 'odobren' else 'odbijen' end,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      '#/leave');
  end if;
  return null;
end $$;
drop trigger if exists notify_request on public.requests;
create trigger notify_request after insert or update of status on public.requests for each row execute function app.notify_request();

-- Taking shifts off the rota for approved leave is not a "shift changed" notice (the decision notice says it).
create or replace function app.leave_frees_shifts() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved') then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
  perform set_config('app.quiet', 'off', true);
  return new;
end $$;

-- Push sending: the edge function send-push is called every minute while notices wait for a subscribed phone.
-- The call carries a random token kept only in the database; the function checks it here.
create table if not exists app.push_config (id boolean primary key default true check (id), token text not null, url text not null);
insert into app.push_config (token, url)
values (encode(gen_random_bytes(24), 'hex'), 'https://ojdgaybgykunyxogmqoj.supabase.co/functions/v1/send-push')
on conflict (id) do nothing;
revoke all on app.push_config from public, anon, authenticated;

create or replace function public.push_token_ok(t text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from app.push_config where token = t)
$$;
revoke execute on function public.push_token_ok(text) from public, anon, authenticated;
grant execute on function public.push_token_ok(text) to service_role;

do $$
begin
  create extension if not exists pg_net;
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-push';
  perform cron.schedule('belgrade-push', '* * * * *', $j$
    select net.http_post(url := c.url, body := '{}'::jsonb,
                         headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-token', c.token))
    from app.push_config c
    where exists (select 1 from public.notifications n join public.push_subscriptions s on s.person_id = n.person_id
                  where n.push_state = 'waiting' and n.created_at > now() - interval '1 day')$j$);
exception when others then
  raise notice 'Push schedule not set here (%). On Supabase it needs pg_cron and pg_net.', sqlerrm;
end $$;

---------------------------------------------------------------------------------------------------------------
-- Start-override fields are set only through allow_start (HR, with a reason).
---------------------------------------------------------------------------------------------------------------
create or replace function app.guard_start_override() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if row(new.start_override, new.start_override_by, new.start_override_at)
     is distinct from row(old.start_override, old.start_override_by, old.start_override_at) then
    raise exception 'HR allows an early start with a reason' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_start_override on public.people;
create trigger guard_start_override before update on public.people for each row execute function app.guard_start_override();

-- HR alerts: starters who cannot work yet.
create or replace function public.hr_alerts()
returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
language sql stable security definer set search_path = public, pg_temp as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30))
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
  select p.id, p.full_name, p.restaurant_id, 'Cannot work yet: ' || app.starter_block(p.id), p.start_date, (p.start_date - t.d)::int
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and app.starter_block(p.id) is not null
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
$$;
