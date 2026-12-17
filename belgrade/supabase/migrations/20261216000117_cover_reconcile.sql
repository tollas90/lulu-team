-- Panel of 300, round 1 money M1: a salaried part-timer's hours above the contract are charged where they were worked.
-- Before, cover hours at another restaurant lost the above-contract pay, and labour for both restaurants fell short of payroll.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000117'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000117 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  rl as (select app.rules(null) as j),
  -- each approved pay rate with the day it stops (the same answer as app.rate_on, worked out once)
  rp as (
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
    select hd.*, app.home_on(hd.person_id, hd.work_date) as home, pr.hourly_rate, pr.monthly_gross, p.agency, p.week_hours as cw,
           app.seniority(p.start_date, hd.work_date, hd.j) as sen,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when p.week_hours > 0 and p.week_hours < coalesce((hd.j ->> 'week_hours')::numeric, 40)
                                                                         then p.week_hours * 4.333 else coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           sum(coalesce(hd.hours, 0)) over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           -- hours still to confirm are costed too (provisional): leaving them out understated labour % every morning
           sum(r.hours) as hours,
           sum(r.night_hours) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.rate_h is null or r.agency then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null or r.restaurant_id <> r.home then r.hours else 0 end
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when r.monthly_gross is not null then 1 else 0 end))
             end), 0)
           -- salaried part-timer above the contract, below full time: hourly equivalent + overtime premium,
           -- charged where the hours were worked (cover at another restaurant included), so labour adds up to payroll
           + coalesce(sum(case when not r.agency and r.monthly_gross is not null and r.cw is not null and r.cw > 0
                                    and r.cw < coalesce((r.j ->> 'week_hours')::numeric, 40) then
               (greatest(0, least(r.hours, r.wtd - r.cw)) - greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40))))
               * r.monthly_gross / (r.cw * 4.333) * r.sen * (1 + coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100)
             else 0 end), 0) as cost,
           -- agency and student-service staff: their rate (what the agency charges), no employer contribution
           coalesce(sum(case when r.agency and r.rate_h is not null then r.rate_h * r.hours else 0 end), 0) as ag_cost,
           count(distinct r.person_id) filter (where r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to and r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.rate_h * r.hours) as cost
    from rated r
    where r.work_date between d_from and d_to and r.home = any (rids) and r.restaurant_id <> r.home
      and r.monthly_gross is not null and r.rate_h is not null and not r.agency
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

commit;
