-- Five boards, round 71: planned labour on a holiday counts a person once; a borrowed person has a name and phone on the day;
-- a forgotten clock-out can be told while the next shift is at the other restaurant. No existing row is changed.
begin;
-- planned labour: someone on the rota on a public holiday is paid as working, not also as at home
CREATE OR REPLACE FUNCTION public.rota_plan(rid uuid, week date)
 RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'pay', 2) as pay, app.rules_at(week) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, coalesce(round(avg(c.sales_ex_vat) filter (where not c.closed_all_day), 0), 0) as sales,
           coalesce(round(avg(c.covers) filter (where not c.closed_all_day), 0), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.restaurant_id as at_r, s.person_id, app.home_on(s.person_id, s.work_date) as home, p.agency as ag, app.wh_on(p.id, s.work_date, p.week_hours) as cw,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, case when p.end_date is null and p.contract_end < s.work_date and app.salary_ended(p.id, s.work_date) then null else pr.monthly_gross end as monthly_gross,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j) as sen,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when app.wh_on(p.id, s.work_date, p.week_hours) > 0 and app.wh_on(p.id, s.work_date, p.week_hours) < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                                                                         then app.wh_on(p.id, s.work_date, p.week_hours) * 4.333 else coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.kind = 'work' and s.work_date between week and week + 6
      and s.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid and s2.kind = 'work' and s2.work_date between week and week + 6
                          union select p2.id from public.people p2 where app.home_on(p2.id, week) = rid)
  ),
  wt0 as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  wt as (select wt0.*, greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) as ot_h,
                case when wt0.cw > 0 and wt0.cw < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                     then greatest(0, least(wt0.h, wt0.wtd - wt0.cw)) - greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) else 0 end as band_h,
                coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100 as otp
         from wt0 cross join ok),
  pl as (
    select wt.day,
           sum(wt.h) filter (where wt.at_r = rid) as hours, (count(distinct wt.person_id) filter (where wt.at_r = rid))::int as heads,
           sum(case when wt.ag or wt.at_r <> rid then 0 else coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null then wt.h when wt.home <> rid then wt.h - wt.ot_h - wt.band_h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + (wt.ot_h + wt.band_h) * (wt.otp + case when wt.monthly_gross is not null then 1 else 0 end)) end)
           -- a salaried person of this restaurant working elsewhere: their contract hours there are charged to the other restaurant
           - sum(case when not wt.ag and wt.at_r <> rid and wt.home = rid and wt.monthly_gross is not null
                      then coalesce(wt.rate_h, 0) * (wt.h - wt.ot_h - wt.band_h) else 0 end) as hourly_cost,
           sum(case when wt.ag and wt.at_r = rid then coalesce(wt.rate_h, 0) * wt.h else 0 end) as ag_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), d.day, (select j from ok)) / app.month_days(d.day)
                      * app.salary_day_factor(p.id, d.day)) as cost
    from d join public.people p on app.home_on(p.id, d.day) = rid and not p.agency
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  ab as (select ac.day, sum(ac.cost) as cost from app.absence_cost(array[rid], week, week + 6) ac
         where ac.kind <> 'holiday' or not exists (select 1 from sh where sh.person_id = ac.person_id and sh.day = ac.day) group by 1),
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
$function$;
-- people lent to a restaurant: their name and phone for whoever runs the shift, only for the days around it
create or replace function public.day_guests(rid uuid, d date) returns table(id uuid, full_name text, phone text)
 language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select p.id, p.full_name, p.phone from public.people p
   where app.can(rid, 'hours', 1) and d between app.business_day() - 1 and app.business_day() + 1
     and app.home_on(p.id, d) is distinct from rid
     and exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work')
$function$;
revoke all on function public.day_guests(uuid, date) from public, anon;
grant execute on function public.day_guests(uuid, date) to authenticated;
-- a clock-in left open: when the rota says that shift ended
CREATE OR REPLACE FUNCTION public.clock_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'open', (select jsonb_build_object('rota_end', (select max(s.end_at) at time zone r.timezone from public.shifts s
                 where s.person_id = c.person_id and s.restaurant_id = c.restaurant_id and s.work_date = c.work_date and s.kind = 'work'
                   and s.end_at at time zone r.timezone between c.in_at and now()), 'id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'stale', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at <= now() - interval '16 hours' and c.in_at > now() - interval '3 days'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'shift_at', (select s.restaurant_id from public.shifts s
             join public.rota_weeks w on w.restaurant_id = s.restaurant_id and w.week_start = date_trunc('week', s.work_date)::date and w.status <> 'draft'
             where s.person_id = app.me() and s.kind = 'work' and s.start_at is not null
               and s.work_date between (now() at time zone 'Europe/Belgrade')::date - 1 and (now() at time zone 'Europe/Belgrade')::date + 1
               and s.start_at < (now() at time zone 'Europe/Belgrade') + interval '12 hours' and s.end_at > (now() at time zone 'Europe/Belgrade')
             order by s.start_at limit 1),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere, 'photo', r.clock_photo) order by r.name)
             from public.restaurants r where r.active and (app.is_member(r.id)
               -- round 59: the last shift of a contract can end after midnight: whoever is still clocked in can clock out
               or exists (select 1 from public.clock_entries c where c.person_id = app.me() and c.restaurant_id = r.id and c.out_at is null and c.in_at > now() - interval '3 days'))), '[]'::jsonb))
$function$;
commit;
