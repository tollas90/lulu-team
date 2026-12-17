-- Panel of 300, round 2 fixes (money, law, HR).
-- A Leave, holiday and sick pay: salaried part-timers' premiums on their own contract hours; overtime counts in the
--   12-month average; a public holiday stays with the restaurant the person belonged to on the day; sick pay is never
--   below the minimum wage (rule min_hourly_gross, when set); the 30-day sick rule follows its switch.
-- B One rated-hours engine (app.hour_rows) for labour, department labour, the company-to-company cover recharge and
--   the rota plan, so the four figures agree.
-- C Agency and employer can no longer change once a person has started (salaried staff with no hours included);
--   rehire_person() makes the new start and moves the sign-in.
-- D Group HR (or the owner) records sickness or leave late, into a locked week or a closed month, with a note.
-- E The document access log is kept when a document is deleted.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000120'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000120 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with req as (
    select app.home_on(q.person_id, dd::date) as restaurant_id, q.person_id, q.kind::text as kind, q.at_work, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick') and not p.agency
      and q.start_date <= d_to and q.end_date >= d_from
      and q.person_id in (select ph.person_id from public.person_homes ph where ph.restaurant_id = any (rids)
                            and ph.valid_from <= d_to and (ph.valid_to is null or ph.valid_to >= d_from))
      and app.home_on(q.person_id, dd::date) = any (rids)
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
  ),
  hol as (
    select rr.id as restaurant_id, p.id as person_id, 'holiday'::text as kind, false as at_work, ph.day as ref, ph.day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph
    join public.restaurants rr on rr.country = ph.country and rr.id = any (rids)
    join public.people p on app.home_on(p.id, ph.day) = rr.id and not p.agency and (p.start_date is null or p.start_date <= ph.day)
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
    select refs.person_id, refs.ref, refs.country, avgd.h, y.w12, y.p12, y.ot12
    from refs
    left join lateral (
      select nullif(sum(h3.hours), 0)
             / nullif((select count(*) from generate_series(greatest(refs.ref - 91, coalesce(refs.p_start, refs.ref - 91)), refs.ref - 1, interval '1 day') g
                       where extract(isodow from g)::smallint = any (refs.wd)
                         and not exists (select 1 from public.public_holidays ph2 where ph2.country = refs.country and ph2.day = g::date)), 0) as h
      from public.hours_detail h3
      where h3.person_id = refs.person_id and h3.confirmed_by is not null and h3.work_date between refs.ref - 91 and refs.ref - 1) avgd on true
    -- the last 12 months, per day actually worked: paid hours including night and holiday premiums (w12),
    -- and the premiums alone (p12); one pass over the hours, with the rules in force on the day of the absence
    left join lateral (
      -- per ISO week: paid hours with premiums, the premiums alone, overtime hours above the full-time week, days worked
      select sum(wk.paid) / nullif(sum(wk.days), 0) as w12, sum(wk.prem) / nullif(sum(wk.days), 0) as p12,
             sum(wk.ot) / nullif(sum(wk.days), 0) as ot12
      from (
        select sum(h4.hours + h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                            + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as paid,
               sum(h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                 + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as prem,
               greatest(0, sum(h4.hours) - coalesce((app.rules_at(refs.ref) ->> 'week_hours')::numeric, 40)) as ot,
               count(distinct h4.work_date) as days
        from public.hours_detail h4
        where h4.person_id = refs.person_id and h4.confirmed_by is not null and h4.hours > 0
          and h4.work_date between refs.ref - 365 and refs.ref - 1
        group by date_trunc('week', h4.work_date)) wk) y on true
  )
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' and x.day >= app.sick_chain_start(x.person_id, x.day) + 30 and app.law_at('sick31', x.day) then 0
              else
         greatest(
         case when x.kind = 'sick' then
                case when x.at_work then 1 else coalesce((app.rules_at(x.day) ->> 'sick_pay_pct')::numeric, 65) / 100 end
              else 1 end
         -- hourly: the higher of the usual hours at the base rate and the 12-month average with premiums and overtime;
         -- salaried: the salary already runs on these days, so only the average premiums and overtime pay are added
         * case when pr.monthly_gross is null
                then greatest(coalesce(avgd.h, 8), coalesce(avgd.w12, 0) + coalesce(avgd.ot12, 0) * coalesce((app.rules_at(x.day) ->> 'overtime_premium_pct')::numeric, 26) / 100) * pr.hourly_rate
                else (coalesce(avgd.p12, 0) + coalesce(avgd.ot12, 0) * (1 + coalesce((app.rules_at(x.day) ->> 'overtime_premium_pct')::numeric, 26) / 100))
                     * coalesce(pr.hourly_rate, pr.monthly_gross / case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40)
                                                                        then pp.week_hours * 4.333
                                                                        else coalesce((app.rules_at(x.day) ->> 'salaried_month_hours')::numeric, 173.33) end) end
         * app.seniority(x.p_start, x.day, app.rules_at(x.day)),
         -- sick pay is never below the minimum wage for the usual hours (when the rule is set; hourly staff)
         case when x.kind = 'sick' and pr.monthly_gross is null and not x.at_work
              then coalesce((app.rules_at(x.day) ->> 'min_hourly_gross')::numeric, 0) * coalesce(avgd.h, 8) else 0 end)
         end
  from x
  join public.people pp on pp.id = x.person_id
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$$;
-- B one rated-hours engine: labour, department labour, the cover recharge and the rota plan all price hours the same way
CREATE OR REPLACE FUNCTION app.hour_rows(rids uuid[], d_from date, d_to date)
    RETURNS TABLE(id uuid, restaurant_id uuid, home uuid, person_id uuid, department_id uuid, work_date date, hours numeric, night_hours numeric,
                  confirmed boolean, agency boolean, no_rate boolean, cost numeric, ag_cost numeric, credit numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with rp as (
    select x.person_id, x.hourly_rate, x.monthly_gross, x.effective_from as f,
           lead(x.effective_from) over (partition by x.person_id order by x.effective_from, x.set_at) as t
    from public.pay_rates x where x.status = 'approved'
  ),
  hd as (
    select hd.*, app.rules_at(hd.work_date) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3
                           where app.home_on(h3.person_id, h3.work_date) = any (rids) and h3.restaurant_id <> app.home_on(h3.person_id, h3.work_date)
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, app.home_on(hd.person_id, hd.work_date) as home_r, pr.hourly_rate, pr.monthly_gross, p.agency as ag, p.week_hours as cw,
           p.department_id as dep,
           app.seniority(p.start_date, hd.work_date, hd.j) as sen,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when p.week_hours > 0 and p.week_hours < coalesce((hd.j ->> 'week_hours')::numeric, 40)
                                                                         then p.week_hours * 4.333 else coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           sum(coalesce(hd.hours, 0)) over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  )
  select r.id, r.restaurant_id, r.home_r, r.person_id, r.dep, r.work_date, r.hours, r.night_hours,
         r.confirmed_by is not null, r.ag, (r.hourly_rate is null and r.monthly_gross is null),
         case when r.rate_h is null or r.ag then 0 else
           r.rate_h * (
               case when r.monthly_gross is null or r.restaurant_id <> r.home_r then r.hours else 0 end
             + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
             + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
             + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                 * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                    + case when r.monthly_gross is not null then 1 else 0 end))
           -- salaried part-timer above the contract, below full time: hourly equivalent + overtime premium, where worked
           + case when r.monthly_gross is not null and r.cw is not null and r.cw > 0 and r.cw < coalesce((r.j ->> 'week_hours')::numeric, 40) then
               (greatest(0, least(r.hours, r.wtd - r.cw)) - greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40))))
               * r.monthly_gross / (r.cw * 4.333) * r.sen * (1 + coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100)
             else 0 end
         end,
         case when r.ag and r.rate_h is not null then r.rate_h * r.hours else 0 end,
         case when r.restaurant_id <> r.home_r and r.monthly_gross is not null and r.rate_h is not null and not r.ag then r.rate_h * r.hours else 0 end
  from rated r
  where r.work_date between d_from and d_to and (r.restaurant_id = any (rids) or r.home_r = any (rids))
$$;
revoke all on function app.hour_rows(uuid[], date, date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(rids, d_from, d_to)),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) as hours, sum(r.night_hours) as night_hours,
           coalesce(sum(r.hours) filter (where not r.confirmed), 0) as unconfirmed_hours,
           sum(r.cost) as cost, sum(r.ag_cost) as ag_cost,
           count(distinct r.person_id) filter (where r.hours > 0 and r.no_rate)::int as missing
    from hr r where r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.credit) as cost
    from hr r where r.home = any (rids) and r.restaurant_id <> r.home and r.credit <> 0
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules_at(dd.day)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on app.home_on(p.id, dd.day) = any (rids) and not p.agency
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  other as (
    select o.restaurant_id, o.amount / app.month_days(o.month) as cost, o.month
    from public.other_labour_costs o where o.restaurant_id = any (rids)
      and o.month between date_trunc('month', d_from)::date and d_to
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0)) * (1 + (select contrib from g) / 100)
               + coalesce(h.ag_cost, 0) + coalesce(o.cost, 0), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
  left join other o on o.restaurant_id = dd.restaurant_id and o.month = date_trunc('month', dd.day)::date
$$;

CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
#variable_conflict use_column
declare ids uuid[];
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  ids := array(select id from public.restaurants where active and app.can(id, 'labour', 1));
  return query
  with r as (select id, name, app.can(id, 'labour', 2) as pay from public.restaurants where id = any (ids)),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(ids, d_from, d_to)),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           coalesce(sum(x.hours) filter (where x.confirmed), 0) as hours,
           coalesce(sum(x.hours) filter (where not x.confirmed), 0) as unconfirmed,
           sum(x.cost) as cost, sum(x.ag_cost) as ag_cost
    from hr x where x.restaurant_id = any (ids)
    group by 1, 2
  ),
  credit as (
    select x.home as restaurant_id, x.department_id, -sum(x.credit) as cost
    from hr x where x.home = any (ids) and x.restaurant_id <> x.home and x.credit <> 0
    group by 1, 2
  ),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules_at(dd.day)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on app.home_on(p.id, dd.day) = any (ids) and not p.agency
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(ids, d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  other as (
    select o.restaurant_id, sum(o.amount * (least(d_to, (o.month + interval '1 month - 1 day')::date) - greatest(d_from, o.month) + 1)
                                / app.month_days(o.month)) as cost
    from public.other_labour_costs o where o.restaurant_id = any (ids)
      and o.month between date_trunc('month', d_from)::date and d_to
    group by 1
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence union select restaurant_id, department_id from credit
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0))
                                    * (1 + (select contrib from g) / 100) + coalesce(h.ag_cost, 0), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  left join credit c on c.restaurant_id = k.restaurant_id and c.department_id is not distinct from k.department_id
  union all
  select r.id, r.name, null::uuid, 'Other labour costs', null::text, 0, 0::numeric, 0::numeric,
         case when r.pay then round(o.cost, 0) end
  from other o join r on r.id = o.restaurant_id where o.cost <> 0
  order by 2, 5 nulls last, 4;
end $$;

-- the month-end recharge between companies: exactly what the host restaurant's labour carries for those hours
DROP FUNCTION IF EXISTS public.cover_recharge(date);
CREATE FUNCTION public.cover_recharge(month date) RETURNS TABLE(person_id uuid, full_name text, home_restaurant text, employer text, host_restaurant text, host_company text, same_company boolean, hours numeric, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
  with m as (select date_trunc('month', month)::date as m0, (date_trunc('month', month) + interval '1 month - 1 day')::date as m1),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  x as (
    select r.*, p.full_name,
           coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = r.person_id and ph.valid_from <= r.work_date
                       and (ph.valid_to is null or ph.valid_to >= r.work_date) order by ph.valid_from desc limit 1), p.employer_id) as emp
    from m, app.hour_rows(array(select id from public.restaurants), m.m0, m.m1) r
    join public.people p on p.id = r.person_id
    where r.restaurant_id <> r.home and r.confirmed and not r.agency
      and (app.is_group_hr() or app.can(r.restaurant_id, 'payroll', 1) or app.can(r.home, 'payroll', 1))
  )
  select x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id is not distinct from hc.id,
         round(sum(x.hours), 2),
         round(sum(x.cost) * (1 + (select contrib from g) / 100), 0)
  from x
  join public.restaurants rr on rr.id = x.restaurant_id
  join public.restaurants hr on hr.id = x.home
  left join public.companies ec on ec.id = x.emp
  left join public.companies hc on hc.id = rr.company_id
  group by x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id, hc.id
  order by ec.name nulls last, rr.name, x.full_name
$$;
revoke all on function public.cover_recharge(date) from public, anon;
grant execute on function public.cover_recharge(date) to authenticated;

-- the rota plan: the same pricing as labour (part-timers, above contract, agency without contribution),
-- plus booked absence, salaried staff by where they belong on the day and the other labour costs
CREATE OR REPLACE FUNCTION public.rota_plan(rid uuid, week date) RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'pay', 2) as pay, app.rules_at(week) as j,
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
    select s.work_date as day, s.person_id, app.home_on(s.person_id, s.work_date) as home, p.agency as ag, p.week_hours as cw,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, s.work_date, ok.j) as sen,
           app.seniority(p.start_date, s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when p.week_hours > 0 and p.week_hours < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                                                                         then p.week_hours * 4.333 else coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  wt as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  pl as (
    select wt.day, sum(wt.h) as hours, count(distinct wt.person_id)::int as heads,
           sum(case when wt.ag then 0 else coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null or wt.home <> rid then wt.h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                      + case when wt.monthly_gross is not null then 1 else 0 end))
               + case when wt.monthly_gross is not null and wt.cw > 0 and wt.cw < coalesce((ok.j ->> 'week_hours')::numeric, 40) then
                   (greatest(0, least(wt.h, wt.wtd - wt.cw)) - greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))))
                   * wt.monthly_gross / (wt.cw * 4.333) * wt.sen * (1 + coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100)
                 else 0 end end) as hourly_cost,
           sum(case when wt.ag then coalesce(wt.rate_h, 0) * wt.h else 0 end) as ag_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(p.start_date, d.day, (select j from ok)) / app.month_days(d.day)
                      * app.salary_day_factor(p.id, d.day)) as cost
    from d join public.people p on app.home_on(p.id, d.day) = rid and not p.agency
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  ab as (select ac.day, sum(ac.cost) as cost from app.absence_cost(array[rid], week, week + 6) ac group by 1),
  oth as (select d.day, o.amount / app.month_days(o.month) as cost
          from d join public.other_labour_costs o on o.restaurant_id = rid and o.month = date_trunc('month', d.day)::date),
  bt as (select b.labour_target_pct from public.restaurant_budgets b
         where b.restaurant_id = rid and b.month = date_trunc('month', week)::date),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  ),
  tot as (
    select d.day, (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0) + coalesce(ab.cost, 0)) * (1 + g.contrib / 100)
                  + coalesce(pl.ag_cost, 0) + coalesce(oth.cost, 0) as cost
    from d cross join g left join pl on pl.day = d.day left join sal on sal.day = d.day
    left join ab on ab.day = d.day left join oth on oth.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round(tot.cost, 0) end,
         case when ok.pay and f.sales > 0 then round(100 * tot.cost / f.sales, 1) end,
         coalesce((select labour_target_pct from bt), g.target),
         f.set_by_hand, f.note
  from d cross join ok cross join g
  left join f on f.day = d.day left join pl on pl.day = d.day left join tot on tot.day = d.day
  where ok.m
  order by d.day
$$;

-- C agency and employer: once a person has started (start date reached, or any hours), neither changes; a change is a
--   leave and a new start, which rehire_person() does without losing the person's sign-in
create or replace function app.has_started(pid uuid) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.people p where p.id = pid
                   and (p.start_date is null or p.start_date <= (now() at time zone 'Europe/Belgrade')::date))
      or exists (select 1 from public.hours h where h.person_id = pid)
$$;
revoke all on function app.has_started(uuid) from public, anon;

create or replace function app.agency_guard() returns trigger
    language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if new.agency is distinct from (case when tg_op = 'UPDATE' then old.agency else false end) and auth.uid() is not null then
    if not (app.is_group_hr() or app.is_owner() or (tg_op = 'INSERT' and app.can(new.restaurant_id, 'hr_records', 2))) then
      raise exception 'Only group HR marks someone as agency staff' using errcode = '42501';
    end if;
    if tg_op = 'UPDATE' and app.has_started(new.id) then
      raise exception 'This person has already started. Moving between agency and employee is a leave and a new start: put a last day, then use New start' using errcode = '23514';
    end if;
  end if;
  return new;
end $$;

create or replace function app.employer_guard() returns trigger
    language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if new.employer_id is distinct from old.employer_id and auth.uid() is not null
     and coalesce(current_setting('app.linking', true), '') <> 'on' then
    if app.has_started(new.id) then
      raise exception 'This person has already started with their employer. A change of employer is a leave and a new start: put a last day, then use New start' using errcode = '23514';
    end if;
    if not (app.is_group_hr() or app.is_owner() or app.can(old.restaurant_id, 'hr_records', 2)) then
      raise exception 'Only HR changes the employer' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

-- a new start for someone who left (agency to employee, another company, a rehire): a new person row,
-- and the sign-in (e-mail and account) moves to it; the history stays with the old row
create or replace function public.rehire_person(old_id uuid, new_rid uuid, new_start date, new_employer uuid default null,
                                                new_agency boolean default false, new_dep uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare o record; nid uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR makes a new start' using errcode = '42501';
  end if;
  select * into o from public.people where id = old_id for update;
  if o is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if o.end_date is null or o.end_date >= new_start then
    raise exception 'Put their last day first. The new start must be after it' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = old_id;
  insert into public.people (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, contract_type,
                             date_of_birth, job_title, photo_path, work_days, employer_id, week_hours, agency, user_id)
  values (new_rid, new_dep, o.full_name, o.email, o.phone, o.employment_type, new_start, o.contract_type,
          o.date_of_birth, o.job_title, o.photo_path, o.work_days,
          coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), o.employer_id),
          o.week_hours, coalesce(new_agency, false), o.user_id)
  returning id into nid;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', nid::text, 'NEW START', jsonb_build_object('previous', old_id, 'start', new_start));
  return nid;
end $$;
revoke all on function public.rehire_person(uuid, uuid, date, uuid, boolean, uuid) from public, anon;
grant execute on function public.rehire_person(uuid, uuid, date, uuid, boolean, uuid) to authenticated;

-- D group HR records sickness or leave late, also into a closed month or a locked week (with a note, e.g. the
--   e-Bolovanje number); it reaches the next payroll file as a correction (up to 6 closed months back)
create or replace function app.hr_late() returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(current_setting('app.hr_late', true), '') = 'on' and (app.is_group_hr() or app.is_owner())
$$;
revoke all on function app.hr_late() from public, anon;
grant execute on function app.hr_late() to authenticated;

create or replace function public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text default null)
returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid; nid uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if p_kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    raise exception 'Choose sickness or a kind of leave' using errcode = '22023';
  end if;
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  if d_from < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  rid := app.home_on(pid, d_from);
  if rid is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  perform set_config('app.hr_late', 'on', true);
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''))
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text));
  return nid;
end $$;
revoke all on function public.hr_record_absence(uuid, text, date, date, text, text) from public, anon;
grant execute on function public.hr_record_absence(uuid, text, date, date, text, text) to authenticated;

-- HR approves a request that waited into a locked week or a closed month
create or replace function public.hr_approve_request(req uuid, note_text text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  perform set_config('app.hr_late', 'on', true);
  update public.requests set status = 'approved' where id = req and status = 'pending' and kind <> 'swap';
  if not found then raise exception 'This request is not waiting' using errcode = 'P0002'; end if;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', req::text, 'APPROVED LATE BY HR', jsonb_build_object('note', note_text));
end $$;
revoke all on function public.hr_approve_request(uuid, text) from public, anon;
grant execute on function public.hr_approve_request(uuid, text) to authenticated;

-- E the document access log outlives the document (accountability under ZZPL)
alter table public.doc_reads drop constraint if exists doc_reads_doc_id_fkey;
alter table public.doc_reads alter column doc_id drop not null;
alter table public.doc_reads add constraint doc_reads_doc_id_fkey foreign key (doc_id) references public.hr_documents(id) on delete set null;

CREATE OR REPLACE FUNCTION app.guard_requests() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
  if new.kind = 'sick' and new.person_id <> app.me() and new.start_date < today - 7
     and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2)) then
    raise exception 'A manager records sickness up to 7 days back. Older days go through HR' using errcode = '22023';
  end if;
  if new.kind <> 'swap' and exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                                     where c.restaurant_id = p.restaurant_id and c.month between date_trunc('month', new.start_date)::date
                                                                                        and date_trunc('month', new.end_date)::date)
     and new.status = 'approved' and not (app.is_group_hr() or app.hr_late()) then
    raise exception 'Payroll for that month is already closed. Group HR records it, and it goes into the next file as a correction' using errcode = '23514';
  end if;
  -- annual leave is asked for at least 15 days ahead (a manager recording it for someone may do it sooner)
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15')
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and app.law('paid5') then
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
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (app.hr_late() and coalesce(trim(new.note), '') <> '') then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;

CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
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
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late()
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null and not app.hr_late() then
      raise exception 'The week of % is locked. HR can reopen it with a reason',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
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
end $$;

commit;
