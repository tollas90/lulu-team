-- Fresh board, packages E and F (17 Dec): the owners' numbers and speed at 10 restaurants.
-- E1 budget spread by weekday only once there is enough history (4 weeks, every weekday 3 times), otherwise evenly.
-- E2 approved bonuses and settlements count in labour cost (with contributions) in the month they are dated;
--    labour_bridge(rid, month) shows how payroll gets to the labour figure in Reporting.
-- F1 absence_cost reads the rules once per absence and once per day, not once per hours row (about 10x faster);
--    labour reads the rules once per day.
-- F2 hr_alerts_serious(): only what stops someone working, so owners' Today never hits the 1,000-row cap.
-- F3 confirm_hours(rows): a manager confirms a whole day's hours in one step, all or nothing.
-- F4 notifications read over 90 days ago are deleted every night; db_usage() for owners (database and file size
--    against the plan's limits, set in group_settings).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000144'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000144 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- F1 ------------------------------------------------------------------------------------------------------------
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
      -- a day with worked hours is paid as worked, not a second time as an absence
      and (q.at_work or not app.worked_on(q.person_id, dd::date))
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
  refs0 as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country, xp.week_hours as cw from x join public.people xp on xp.id = x.person_id),
  -- the rules in force on the day of the absence, read once per absence (not once per hours row: fresh board F)
  refs as materialized (select refs0.*, coalesce((rj ->> 'night_premium_pct')::numeric, 26) as np, coalesce((rj ->> 'holiday_premium_pct')::numeric, 110) as hp,
                  coalesce((rj ->> 'week_hours')::numeric, 40) as wh
           from refs0 cross join lateral (select app.rules_at(refs0.ref) as rj) rr),
  -- the rules on each absence day, once per day
  rdays as materialized (select dd.day, app.rules_at(dd.day) as rd from (select distinct x.day from x) dd),
  av as (
    select refs.person_id, refs.ref, refs.country, avgd.h, y.w12, y.p12, y.ot12, y.bd12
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
             sum(wk.ot) / nullif(sum(wk.days), 0) as ot12, sum(wk.bd) / nullif(sum(wk.days), 0) as bd12
      from (
        select sum(h4.hours + h4.night_hours * refs.np / 100
                            + h4.holiday_hours * refs.hp / 100) as paid,
               sum(h4.night_hours * refs.np / 100
                 + h4.holiday_hours * refs.hp / 100) as prem,
               greatest(0, sum(h4.hours) - refs.wh) as ot,
               -- a part-timer's regular hours above the contract (below full time)
               case when refs.cw > 0 then greatest(0, least(sum(h4.hours), refs.wh) - refs.cw) else 0 end as bd,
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
                case when x.at_work then 1 else coalesce((rq.rd ->> 'sick_pay_pct')::numeric, 65) / 100 end
              else 1 end
         -- hourly: the higher of the usual hours at the base rate and the 12-month average with premiums and overtime;
         -- salaried: the salary already runs on these days, so only the average premiums and overtime pay are added
         * case when pr.monthly_gross is null
                then greatest(coalesce(avgd.h, 8), coalesce(avgd.w12, 0)
                                                   + (coalesce(avgd.ot12, 0)
                                                      + case when pp.week_hours > 0 and pp.week_hours < coalesce((rq.rd ->> 'week_hours')::numeric, 40)
                                                             then coalesce(avgd.bd12, 0) else 0 end)
                                                     * coalesce((rq.rd ->> 'overtime_premium_pct')::numeric, 26) / 100) * pr.hourly_rate
                else (coalesce(avgd.p12, 0) + (coalesce(avgd.ot12, 0) + case when pp.week_hours > 0 and pp.week_hours < coalesce((rq.rd ->> 'week_hours')::numeric, 40) then coalesce(avgd.bd12, 0) else 0 end)
                      * (1 + coalesce((rq.rd ->> 'overtime_premium_pct')::numeric, 26) / 100))
                     * coalesce(pr.hourly_rate, pr.monthly_gross / case when pp.week_hours > 0 and pp.week_hours < coalesce((rq.rd ->> 'week_hours')::numeric, 40)
                                                                        then pp.week_hours * 4.333
                                                                        else coalesce((rq.rd ->> 'salaried_month_hours')::numeric, 173.33) end) end
         * app.seniority(coalesce(pp.service_from, x.p_start), x.day, rq.rd),
         -- sick pay is never below the minimum wage for the usual hours (when the rule is set; hourly staff;
         -- salaried staff get their floor through app.salary_day_factor)
         case when x.kind = 'sick' and pr.monthly_gross is null and not x.at_work
              then coalesce((rq.rd ->> 'min_hourly_gross')::numeric, 0) * coalesce(avgd.h, 8) else 0 end)
         end
  from x
  join public.people pp on pp.id = x.person_id
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
  join rdays rq on rq.day = x.day
$$;

-- F1: the hours engine reads the rules once per day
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
  -- the rules once per day, not once per hours row (fresh board F)
  dr as materialized (select g.day::date as day, app.rules_at(g.day::date) as j
                      from generate_series(d_from - (extract(isodow from d_from)::int - 1), d_to, interval '1 day') g(day)),
  hd as (
    select hd.*, dr.j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd join dr on dr.day = hd.work_date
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
           p.department_id as dep, coalesce((hd.j ->> 'week_hours')::numeric, 40) as fw,
           app.seniority(coalesce(p.service_from, p.start_date), hd.work_date, hd.j) as sen,
           app.seniority(coalesce(p.service_from, p.start_date), hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when p.week_hours > 0 and p.week_hours < coalesce((hd.j ->> 'week_hours')::numeric, 40)
                                                                         then p.week_hours * 4.333 else coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           sum(coalesce(hd.hours, 0)) over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  split as (
    select r.*,
           greatest(0, least(r.hours, r.wtd - r.fw)) as ot_h,
           case when r.cw > 0 and r.cw < r.fw then greatest(0, least(r.hours, r.wtd - r.cw)) - greatest(0, least(r.hours, r.wtd - r.fw)) else 0 end as band_h,
           coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100 as otp
    from rated r
  )
  select r.id, r.restaurant_id, r.home_r, r.person_id, r.dep, r.work_date, r.hours, r.night_hours,
         r.confirmed_by is not null, r.ag, (r.hourly_rate is null and r.monthly_gross is null),
         case when r.rate_h is null or r.ag then 0 else
           r.rate_h * (
               -- hourly: every hour at the rate; salaried at another restaurant: the hours within the contract (the salary pays them at home)
               case when r.monthly_gross is null then r.hours
                    when r.restaurant_id <> r.home_r then r.hours - r.ot_h - r.band_h
                    else 0 end
             + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
             + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
             -- overtime: hourly get the premium on top of the hour already counted; salaried get the hour and the premium
             + r.ot_h * (r.otp + case when r.monthly_gross is not null then 1 else 0 end)
             -- above a part-time contract: hourly get the premium on top; salaried get the hour and the premium
             + r.band_h * (r.otp + case when r.monthly_gross is not null then 1 else 0 end))
         end,
         case when r.ag and r.rate_h is not null then r.rate_h * r.hours else 0 end,
         case when r.restaurant_id <> r.home_r and r.monthly_gross is not null and r.rate_h is not null and not r.ag
              then r.rate_h * (r.hours - r.ot_h - r.band_h) else 0 end
  from split r
  where r.work_date between d_from and d_to and (r.restaurant_id = any (rids) or r.home_r = any (rids))
$$;

-- E2 + F1: labour in parts (the bridge reads the same parts), bonuses and settlements included ------------------
create or replace function app.labour_parts(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, missing_rates integer,
               hourly numeric, salaried numeric, absence numeric, credit numeric, bonus numeric, contrib_pct numeric, agency numeric, other numeric)
language sql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' set work_mem to '64MB' as $$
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
  dr as materialized (select g3::date as day, app.rules_at(g3::date) as rd from generate_series(d_from, d_to, interval '1 day') g3),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), dd.day, dd.rd) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from dr dd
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
  -- bonuses and settlements: the whole amount in the month it is dated, spread over that month's days
  bonus as (
    select b.restaurant_id, date_trunc('month', b.effective_date)::date as month, sum(b.amount) / app.month_days(date_trunc('month', b.effective_date)::date) as cost
    from public.pay_changes b
    where b.restaurant_id = any (rids) and b.status = 'approved' and b.kind in ('bonus', 'settlement')
      and b.effective_date between date_trunc('month', d_from)::date and (date_trunc('month', d_to) + interval '1 month - 1 day')::date
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0), coalesce(h.missing, 0),
         coalesce(h.cost, 0), coalesce(s.cost, 0), coalesce(a.cost, 0), coalesce(c.cost, 0), coalesce(bo.cost, 0),
         (select contrib from g), coalesce(h.ag_cost, 0), coalesce(o.cost, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
  left join other o on o.restaurant_id = dd.restaurant_id and o.month = date_trunc('month', dd.day)::date
  left join bonus bo on bo.restaurant_id = dd.restaurant_id and bo.month = date_trunc('month', dd.day)::date
$$;
revoke all on function app.labour_parts(uuid[], date, date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  select l.restaurant_id, l.work_date, l.hours, l.night_hours, l.unconfirmed_hours,
         round((l.hourly + l.salaried + l.absence + l.credit + l.bonus) * (1 + l.contrib_pct / 100) + l.agency + l.other, 2),
         l.missing_rates
  from app.labour_parts(rids, d_from, d_to) l
$$;

-- How payroll gets to the labour cost in Reporting, for one restaurant and month (owners, group HR, pay readers).
create or replace function public.labour_bridge(rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; res jsonb;
begin
  if not app.can(rid, 'labour', 2) then raise exception 'You cannot see pay for this restaurant' using errcode = '42501'; end if;
  select jsonb_build_object('hours_pay', round(sum(hourly)), 'salaries', round(sum(salaried)), 'leave_sick_holiday', round(sum(absence)),
                            'cover_credit', round(sum(credit)), 'bonuses', round(sum(bonus)), 'contrib_pct', max(contrib_pct),
                            'contributions', round(sum(hourly + salaried + absence + credit + bonus) * max(contrib_pct) / 100),
                            'agency', round(sum(agency)), 'other', round(sum(other)), 'unconfirmed_hours', sum(unconfirmed_hours),
                            'total', round(sum((hourly + salaried + absence + credit + bonus) * (1 + contrib_pct / 100) + agency + other)))
    into res from app.labour_parts(array[rid], m0, m1);
  return res;
end $$;
revoke all on function public.labour_bridge(uuid, date) from public, anon;
grant execute on function public.labour_bridge(uuid, date) to authenticated;

-- E1 ------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric, pay_gap numeric, pay_gap_reason text, signoffs_waiting integer, signoffs_refused integer, other_payments numeric, other_payments_note text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and kind <> 'head_office' and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to)),
  -- the monthly budget is spread by weekday, from the 12 weeks of sales before that month (1 = an average day);
  -- a weekday with no sales then counts 0, a restaurant with no history spreads evenly. Past months stay as they were.
  ms as (select distinct date_trunc('month', d)::date as month from generate_series(d_from, d_to, interval '1 day') d),
  wt0 as (
    select c.restaurant_id, ms.month, extract(isodow from c.business_date)::int as dow, avg(c.sales_ex_vat) as a, count(*) as n
    from ms join public.daily_closes c on c.business_date >= ms.month - 84 and c.business_date < ms.month and c.sales_ex_vat > 0
    join r on r.id = c.restaurant_id
    group by c.restaurant_id, ms.month, extract(isodow from c.business_date)
  ),
  wt as (select wt0.*, wt0.a / nullif(avg(wt0.a) over (partition by wt0.restaurant_id, wt0.month), 0) as w from wt0),
  -- weekday weights only once there is enough history: 4 weeks of closes and every trading weekday seen 3 times
  -- (fresh board E: a few closes before go-live gave whole weekdays a budget of 0). Otherwise spread evenly.
  hasw as (select wt0.restaurant_id, wt0.month from wt0 group by 1, 2 having sum(wt0.n) >= 28 and min(wt0.n) >= 3),
  mw as (
    select r.id as restaurant_id, ms.month, sum(case when hw.month is null then 1 else coalesce(wt.w, 0) end) as tot, hw.month is not null as has_hist
    from r cross join ms
    cross join generate_series(ms.month, (ms.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
    left join hasw hw on hw.restaurant_id = r.id and hw.month = ms.month
    left join wt on wt.restaurant_id = r.id and wt.month = ms.month and wt.dow = extract(isodow from g.d)::int
    group by r.id, ms.month, hw.month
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
         round(b.sales_budget * case when mw.has_hist then coalesce(wd.w, 0) else 1 end / nullif(mw.tot, 0), 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff,
         case when abs(c.pay_gap) > coalesce((select cash_tolerance from public.group_settings limit 1), 300) then c.pay_gap end,
         c.pay_gap_reason,
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer is null),
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer = 'no'),
         nullif(c.other_payments, 0), c.other_payments_note
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  left join wt wd on wd.restaurant_id = r.id and wd.month = date_trunc('month', lab.work_date)::date and wd.dow = extract(isodow from lab.work_date)::int
  left join mw on mw.restaurant_id = r.id and mw.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;
revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated, service_role;

-- F2 ------------------------------------------------------------------------------------------------------------
create or replace function public.hr_alerts_serious() returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from public.hr_alerts() a where a.what ~ '(has expired|decide now|Cannot work yet)'
$$;
revoke all on function public.hr_alerts_serious() from public, anon;
grant execute on function public.hr_alerts_serious() to authenticated;

-- F3 ------------------------------------------------------------------------------------------------------------
-- rows: [{id, start_at, end_at, break_min, source}] (times optional: a no-show row is confirmed as it is).
-- Runs as the manager (their row rules and every check on hours apply); one row refused = nothing saved.
create or replace function public.confirm_hours(rows jsonb) returns integer
language plpgsql security invoker set search_path = public, pg_temp as $$
declare r jsonb; n int := 0; who uuid := app.me(); nm text;
begin
  if who is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 300 then raise exception 'Confirm up to 300 rows at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    update public.hours h set
      start_at = coalesce((r ->> 'start_at')::timestamp, h.start_at),
      end_at = coalesce((r ->> 'end_at')::timestamp, h.end_at),
      break_min = coalesce((r ->> 'break_min')::int, h.break_min),
      source = coalesce(r ->> 'source', h.source),
      confirmed_by = who, confirmed_at = now()
    where h.id = (r ->> 'id')::uuid;
    if not found then
      select p.full_name into nm from public.hours h2 join public.people p on p.id = h2.person_id where h2.id = (r ->> 'id')::uuid;
      raise exception '% hours could not be saved: the week may be locked. Ask HR.', coalesce(nm, 'These') using errcode = '42501';
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.confirm_hours(jsonb) from public, anon;
grant execute on function public.confirm_hours(jsonb) to authenticated;

-- F4 ------------------------------------------------------------------------------------------------------------
alter table public.group_settings add column if not exists db_limit_mb integer not null default 500;
alter table public.group_settings add column if not exists files_limit_mb integer not null default 1000;

create or replace function app.trim_notifications() returns void
language sql security definer set search_path = public, pg_temp as $$
  delete from public.notifications where read_at < now() - interval '90 days';
$$;
revoke all on function app.trim_notifications() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-trim-notifications';
    perform cron.schedule('belgrade-trim-notifications', '45 3 * * *', 'select app.trim_notifications()');
  end if;
end $$;

create or replace function public.db_usage() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare files bigint := 0;
begin
  if not app.is_owner() then raise exception 'Only an owner can see this' using errcode = '42501'; end if;
  if to_regclass('storage.objects') is not null then
    execute 'select coalesce(sum((metadata ->> ''size'')::bigint), 0) from storage.objects' into files;
  end if;
  return (select jsonb_build_object('db_mb', round(pg_database_size(current_database()) / 1048576.0), 'db_limit_mb', g.db_limit_mb,
                                    'files_mb', round(files / 1048576.0), 'files_limit_mb', g.files_limit_mb)
            from public.group_settings g limit 1);
end $$;
revoke all on function public.db_usage() from public, anon;
grant execute on function public.db_usage() to authenticated;

commit;
