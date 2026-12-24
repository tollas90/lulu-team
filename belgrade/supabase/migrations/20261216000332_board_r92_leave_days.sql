-- 332 (Zsolt, 24 Dec 2026). How absence days count from 1 December 2026; earlier days keep the old count (closed months stay as paid).
-- Annual and paid leave: any day of the week can be a leave day, at most the contract's working days (5) in every 7 days.
-- A whole week costs 5, Saturday and Sunday alone cost 2. Sickness: the days that were on the rota; when none were planned, the usual working days, up to the contract's days a week.
begin;
create or replace function app.leave_slots(pid uuid, a date, b date) returns setof date
language plpgsql stable security definer set search_path = public, pg_temp as $f$
declare
  cut constant date := date '2026-12-01';
  p record; ctry text; dated boolean; wd smallint[]; d date; taken date[] := '{}';
begin
  if a is null or b is null or b < a then return; end if;
  select coalesce(x.work_days, '{1,2,3,4,5}'::smallint[]) as wd, r.country into p
    from public.people x left join public.restaurants r on r.id = x.restaurant_id where x.id = pid;
  if not found then return; end if;
  dated := exists (select 1 from public.contract_terms t where t.person_id = pid);
  -- before the change: the usual working days
  if a < cut then
    return query select g::date from generate_series(a, least(b, cut - 1), interval '1 day') g
      where extract(isodow from g)::smallint = any (coalesce(app.wd_on(pid, g::date, p.wd), '{1,2,3,4,5}'::smallint[]));
  end if;
  if b < cut then return; end if;
  -- from the change: walk the leave in order; leave approved just before it counts in the same 7 days
  for d in
    select g::date from generate_series(greatest(a, cut), b, interval '1 day') g
    union
    select g::date from public.requests q
      cross join lateral generate_series(greatest(q.start_date, cut, a - 120), least(q.end_date, a - 1), interval '1 day') g
     where q.person_id = pid and q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave')
       and q.start_date < a and q.end_date < a and q.end_date >= greatest(cut, a - 120)
    order by 1
  loop
    wd := case when dated then coalesce(app.wd_on(pid, d, p.wd), '{1,2,3,4,5}'::smallint[]) else p.wd end;
    -- a public holiday on a day they never work takes no place; on a working day it does (it is paid as a holiday)
    continue when extract(isodow from d)::smallint <> all (wd)
              and exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d);
    if (select count(*) from unnest(taken) t where t > d - 7) < cardinality(wd) then
      taken := taken || d;
      if d >= a then return next d; end if;
    end if;
  end loop;
end $f$;

create or replace function app.sick_slots(pid uuid, a date, b date) returns setof date
language sql stable security definer set search_path = public, pg_temp as $f$
  with p as (select x.id, coalesce(x.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people x where x.id = pid),
  -- the days planned for them in the weeks of this sickness, on the rota or already taken off it
  pl as materialized (
    select s.work_date as day from public.shifts s where s.person_id = pid and s.kind = 'work'
       and s.work_date between greatest(date_trunc('week', a)::date, date '2026-12-01') and date_trunc('week', b)::date + 6
    union
    select o.work_date from public.open_shifts o where o.from_person = pid and o.reason in ('sick', 'leave')
       and o.work_date between greatest(date_trunc('week', a)::date, date '2026-12-01') and date_trunc('week', b)::date + 6),
  d as (
    select g::date as day, date_trunc('week', g)::date as wk, w.wd, extract(isodow from g)::smallint = any (w.wd) as usual, exists (select 1 from pl where pl.day = g::date) as planned
      from p cross join lateral generate_series(a, b, interval '1 day') g
      cross join lateral (select coalesce(app.wd_on(p.id, g::date, p.wd), '{1,2,3,4,5}'::smallint[]) as wd) w),
  w as (
    select d.wk, bool_or(d.planned) as any_planned, max(cardinality(d.wd)) as cap,
           (select count(*) from pl where pl.day between d.wk and d.wk + 6 and pl.day not between a and b)::int as others
      from d group by d.wk),
  n as (
    -- none of these days was planned for them (no rota yet): the usual working days, up to the contract's days with the rest of that week
    select d.day, row_number() over (partition by d.wk order by d.day) as i from d join w using (wk)
     where d.day >= date '2026-12-01' and d.usual and not w.any_planned)
  select d.day from d where d.day < date '2026-12-01' and d.usual
  union all
  select d.day from d where d.day >= date '2026-12-01' and d.planned
  union all
  select n.day from n join d on d.day = n.day join w on w.wk = d.wk where n.i <= w.cap - w.others
$f$;

-- The days of a request that count, public holidays still in
create or replace function app.absence_days(q public.requests, f date, t date) returns setof date
language plpgsql stable security definer set search_path = public, pg_temp as $f$
begin
  if q.kind in ('annual_leave', 'paid_leave') then
    return query select s from app.leave_slots(q.person_id, q.start_date, least(q.end_date, t)) s where s >= f;
  elsif q.kind = 'sick' then
    return query select s from app.sick_slots(q.person_id, q.start_date, q.end_date) s where s between f and t;
  else
    return query select g::date from public.people p cross join generate_series(greatest(q.start_date, f), least(q.end_date, t), interval '1 day') g
      where p.id = q.person_id and extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]));
  end if;
end $f$;

-- How many days a request uses between two dates, as payroll counts them (public holidays left out; annual leave in fifths of a week)
create or replace function app.absence_count(q public.requests, f date, t date) returns int
language sql stable security definer set search_path = public, pg_temp as $f$
  select case when q.kind = 'annual_leave' then
      (select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, t), y)
                         - case when f > q.start_date and f > make_date(y, 1, 1) then app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, t, f - 1), y) else 0 end), 0)::int
         from generate_series(extract(year from greatest(q.start_date, f))::int, extract(year from least(q.end_date, t))::int) y)
    else (select count(*)::int from app.absence_days(q, f, t) d
           where not exists (select 1 from public.public_holidays ph join public.people p on p.id = q.person_id join public.restaurants r on r.id = p.restaurant_id
                              where ph.country = r.country and ph.day = d)) end
$f$;

revoke all on function app.leave_slots(uuid, date, date), app.sick_slots(uuid, date, date), app.absence_days(public.requests, date, date), app.absence_count(public.requests, date, date) from public, anon, authenticated;

create or replace function public.absence_counts(reqs uuid[], f date, t date) returns table (id uuid, days int)
language sql stable security definer set search_path = public, pg_temp as $f$
  select q.id, app.absence_count(q, f, t)
    from public.requests q
   where q.id = any (reqs[1:500]) and t <= f + 730 and q.start_date <= t and q.end_date >= f and q.end_date <= q.start_date + 730
     and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
     and (q.person_id = app.me() or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1))
$f$;
revoke all on function public.absence_counts(uuid[], date, date) from public, anon;
grant execute on function public.absence_counts(uuid[], date, date) to authenticated;

CREATE OR REPLACE FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  lim as (select greatest(a, make_date(yr, 1, 1)) as f, least(b, make_date(yr, 12, 31)) as t),
  span as (
    select d as day, true as mine from lim cross join app.leave_slots(pid, a, lim.t) d where d >= lim.f
    union all
    -- round 87: for 1 to 3 working days a week the fractions add up over the year, so their other leave before these days counts too
    select d, false from lim cross join p join public.requests q on q.person_id = pid and q.kind = 'annual_leave' and q.status in ('pending', 'approved')
        and q.start_date < lim.f and q.end_date >= make_date(yr, 1, 1)
      cross join lateral app.leave_slots(pid, q.start_date, least(q.end_date, lim.f - 1)) d
     where lim.f <= lim.t and d >= make_date(yr, 1, 1) and (cardinality(p.wd) <= 3 or exists (select 1 from public.contract_terms t where t.person_id = pid and cardinality(t.work_days) <= 3))
  ),
  d as (
    select s.day, s.mine, date_trunc('week', s.day)::date as wk, cardinality(coalesce(app.wd_on(pid, s.day, p.wd), p.wd)) as nwd
    from p cross join span s
    where not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = s.day)
      and not exists (select 1 from public.requests s2 where s2.person_id = pid and s2.kind in ('sick', 'maternity') and s2.status = 'approved'
                        and s.day between s2.start_date and s2.end_date)
  )
  select (coalesce((select sum(least(5, round(n * 5.0 / greatest(1, w.nwd)))) from (select wk, count(*) as n, max(nwd) as nwd from d where mine and nwd > 3 group by wk) w), 0)
        + coalesce((select round(round(sum(5.0 / nwd), 2)) - coalesce(round(round(sum(5.0 / nwd) filter (where not mine), 2)), 0) from d where nwd between 1 and 3), 0))::int
$function$;
CREATE OR REPLACE FUNCTION app.leave_days(pid uuid, a date, b date, yr integer)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select count(*)::int
  from public.people p
  cross join lateral app.leave_slots(p.id, a, least(b, make_date(yr, 12, 31))) d
  where p.id = pid
    and d >= make_date(yr, 1, 1)
    and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                    where r.id = p.restaurant_id and ph.day = d::date)
$function$;
CREATE OR REPLACE FUNCTION public.leave_left_many(pids uuid[], yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS TABLE(person_id uuid, days_left numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ids as materialized (select distinct x.pid from unnest(pids[1:500]) x(pid)),
  sees as materialized (select app.can_ids('rota_edit', 2) || app.can_ids('hr_records', 1) as rids, app.me() as me),
  p as materialized (
    select q.id, q.restaurant_id, q.contract_type::text as contract_type, app.employed_from(q.id, q.start_date) as start_date, coalesce(q.work_days, '{1,2,3,4,5}'::smallint[]) as wd,
           coalesce(q.annual_leave_days, (app.rules(q.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(app.employed_from(q.id, q.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(app.employed_until(q.id, q.end_date, q.contract_type), make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t,
           (select r.country from public.restaurants r where r.id = q.restaurant_id) as country,
           app.carry_until(q.id, yr) as until
      from ids join public.people q on q.id = ids.pid cross join sees
     where auth.uid() is null or q.id = sees.me or q.restaurant_id = any (sees.rids)),
  d as (
    select q.id as req, p.id as pid, g as day, date_trunc('week', g)::date as wk,
           coalesce((select t.work_days from public.contract_terms t where t.person_id = p.id and t.valid_until >= g order by t.valid_until limit 1), p.wd) as wdays
      from p join public.requests q on q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
                                   and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)
      cross join lateral app.leave_slots(q.person_id, q.start_date, least(q.end_date, make_date(yr, 12, 31))) g
     where g >= make_date(yr, 1, 1)),
  w as (
    select d.req, d.pid, d.wk, count(*) as n, max(cardinality(d.wdays)) as nwd,
           count(*) filter (where d.day <= p.until) as n1, max(cardinality(d.wdays)) filter (where d.day <= p.until) as nwd1
      from d join p on p.id = d.pid
     where not exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d.day)
       and not exists (select 1 from public.requests s where s.person_id = d.pid and s.kind in ('sick', 'maternity') and s.status = 'approved' and d.day between s.start_date and s.end_date)
     group by d.req, d.pid, d.wk),
  used as (
    select w.pid, sum(least(5, round(w.n * 5.0 / greatest(1, w.nwd)))) as all_,
           coalesce(sum(least(5, round(w.n1 * 5.0 / greatest(1, w.nwd1)))) filter (where w.n1 > 0), 0) as h1
      from w group by w.pid),
  c as (
    select p.id, coalesce(b.carry_days, case when yr <= 2027 or p.start_date >= make_date(yr, 1, 1) or coalesce(app.employed_until(p.id, null, p.contract_type) < make_date(yr, 1, 1), false) then 0
                                             else app.carry_in(p.id, yr) end) as carry
      from p left join public.leave_balances b on b.person_id = p.id and b.year = yr)
  select ids.pid,
         case when p.id is null then null else
           (case when p.t < p.f then 0
                 when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
                 else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12) end
            - coalesce(u.all_, 0))
           + case when (now() at time zone 'Europe/Belgrade')::date <= p.until then c.carry else least(c.carry, coalesce(u.h1, 0)) end
         end
    from ids left join p on p.id = ids.pid left join used u on u.pid = ids.pid left join c on c.id = ids.pid
$function$;
CREATE OR REPLACE FUNCTION app.payroll_month_live(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules_at((date_trunc('month', month) + interval '1 month - 1 day')::date);
begin
  return query
  with home as (select distinct ph.person_id as id from public.person_homes ph join public.people p on p.id = ph.person_id
                where ph.restaurant_id = rid and not p.agency and ph.valid_from <= m1 and (ph.valid_to is null or ph.valid_to >= m0)),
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
    select w.*, pr.hourly_rate as hr_d, case when app.salary_ended(w.person_id, w.work_date) then null else pr.monthly_gross end as mg_d, app.wh_on(pp.id, w.work_date, pp.week_hours) as cw,
           app.seniority(coalesce(pp.service_from, pp.start_date), w.work_date, j) as sen,
           app.seniority(coalesce(pp.service_from, pp.start_date), w.work_date, j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when app.wh_on(pp.id, w.work_date, pp.week_hours) > 0 and app.wh_on(pp.id, w.work_date, pp.week_hours) < coalesce((j ->> 'week_hours')::numeric, 40)
                                                                         then app.wh_on(pp.id, w.work_date, pp.week_hours) * 4.333 else coalesce((j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h
    from w
    join public.people pp on pp.id = w.person_id
    left join lateral app.rate_on(w.person_id, w.work_date) pr on true
    where w.work_date between m0 and m1 and app.home_on(w.person_id, w.work_date) = rid
  ),
  hcost as (
    select r2.person_id, coalesce(sum(case when r2.confirmed_by is null or r2.rate_h is null then 0 else
             r2.rate_h * (
                 case when r2.mg_d is null then r2.hours else 0 end
               + r2.night_hours   * coalesce((j ->> 'night_premium_pct')::numeric, 26) / 100
               + r2.holiday_hours * coalesce((j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(r2.hours, r2.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100 + case when r2.mg_d is not null then 1 else 0 end)
               -- hourly part-timer: the agreed +26% on hours above the contract (below full time)
               + case when r2.mg_d is null and r2.cw > 0 and r2.cw < coalesce((j ->> 'week_hours')::numeric, 40) then
                   (greatest(0, least(r2.hours, r2.wtd - r2.cw)) - greatest(0, least(r2.hours, r2.wtd - coalesce((j ->> 'week_hours')::numeric, 40))))
                   * coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100 else 0 end)
           end), 0)
           -- salaried part-timer: hours above the contract (below full time) at the contract's hourly equivalent + overtime premium
           + coalesce(sum(case when r2.confirmed_by is not null and r2.mg_d is not null and r2.cw is not null
                                    and r2.cw < coalesce((j ->> 'week_hours')::numeric, 40) and r2.cw > 0 then
               (greatest(0, least(r2.hours, r2.wtd - r2.cw)) - greatest(0, least(r2.hours, r2.wtd - coalesce((j ->> 'week_hours')::numeric, 40))))
               * r2.mg_d / (r2.cw * 4.333) * r2.sen * (1 + coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100)
             else 0 end), 0) as c
    from rated r2 group by 1
  ),
  scost as (
    select pp.id as person_id,
           sum(x.monthly_gross * app.seniority(coalesce(pp.service_from, pp.start_date), dd::date, j) * app.salary_day_factor(pp.id, dd::date)) / extract(day from m1) as c
    from public.people pp
    cross join lateral generate_series(greatest(m0, coalesce(pp.start_date, m0)), least(m1, coalesce(pp.end_date, m1)), interval '1 day') dd
    join lateral app.rate_on(pp.id, dd::date) x on x.monthly_gross is not null
    where pp.id in (select id from home) and app.home_on(pp.id, dd::date) = rid
    group by 1
  ),
  hrs as (
    select w.person_id,
           sum(w.hours) filter (where w.confirmed_by is not null) as hours,
           sum(w.night_hours) filter (where w.confirmed_by is not null) as night,
           sum(w.holiday_hours) filter (where w.confirmed_by is not null) as hol,
           sum(greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))) filter (where w.confirmed_by is not null) as ot,
           coalesce(sum(w.hours) filter (where w.confirmed_by is null), 0) as unconf,
           coalesce(sum(w.hours) filter (where w.confirmed_by is not null and w.restaurant_id <> rid), 0) as away,
           -- part-time: hours above the person's contract but below full time (above full time is overtime)
           coalesce(sum(greatest(0, least(w.hours, w.wtd - coalesce(app.wh_on(pw.id, w.work_date, pw.week_hours), coalesce((j ->> 'week_hours')::numeric, 40))))
                      - greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40))))
                    filter (where w.confirmed_by is not null), 0) as above
    from w join public.people pw on pw.id = w.person_id
    where w.work_date between m0 and m1 and app.home_on(w.person_id, w.work_date) = rid
    group by w.person_id
  ),
  -- legal limits: days over the daily maximum (12 h) and weeks over full time + the overtime cap (48 h)
  lim_d as (
    select hd.person_id, count(*)::int as n from (
      select hd.person_id, hd.work_date from hd where hd.confirmed_by is not null and hd.work_date between m0 and m1
      group by 1, 2 having sum(hd.hours) > coalesce((j ->> 'max_day_hours')::numeric, 12)) hd group by 1
  ),
  lim_w as (
    select x.person_id, count(*)::int as n from (
      select hd.person_id, hd.wk from hd where hd.confirmed_by is not null and hd.wk + 6 between m0 and m1
      group by 1, 2 having sum(hd.hours) > coalesce((j ->> 'week_hours')::numeric, 40) + coalesce((j ->> 'overtime_max_week_hours')::numeric, 8)) x group by 1
  ),
  absd as (
    select q.person_id,
           case when q.kind = 'sick' and app.law_at('sick31', dd::date, rid) and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
                else q.kind end as kind,
           count(*) filter (where q.kind = 'sick' and q.at_work)::int as inj,
           count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral app.absence_days(q, greatest(q.start_date, m0), least(q.end_date, m1)) dd
    where p.id in (select id from home) and app.home_on(p.id, dd::date) = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and (q.kind = 'maternity' or not app.salary_ended(q.person_id, dd::date))
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and (q.kind = 'sick' or not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date))
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and (s.kind = 'sick' or s.kind = 'maternity' and q.kind in ('annual_leave', 'paid_leave'))
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
      and (q.at_work or not app.worked_on(q.person_id, dd::date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, app.ct_on(p.id, m1, p.contract_type) as contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p
    where p.id in (select id from home) and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, app.ct_on(p.id, m1, p.contract_type), coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p where p.id in (select h.person_id from hrs h) and not p.agency
    union
    -- a pay item in this month (a leaver's settlement, a late bonus) puts the person in the file even with no hours
    select p.id, p.full_name, p.employment_type, p.start_date, app.ct_on(p.id, m1, p.contract_type), coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p where not p.agency and p.id in (
      select c.person_id from public.pay_changes c where c.status = 'approved' and c.kind <> 'rate_change'
         and c.effective_date between m0 and m1 and app.home_on(c.person_id, c.effective_date) = rid)
  ),
  acost as (
    select ac.person_id, sum(ac.cost) as c from app.absence_cost(array[rid], m0, m1) ac group by 1
  )
  select who.id, who.full_name, who.employment_type, who.start_date,
         greatest(0, coalesce(extract(year from age(m1, (select coalesce(sx.service_from, sx.start_date) from public.people sx where sx.id = who.id))), 0))::int,
         pr.hourly_rate, pr.monthly_gross,
         round(coalesce(hrs.hours, 0), 2), round(coalesce(hrs.night, 0), 2), round(coalesce(hrs.hol, 0), 2),
         round(coalesce(hrs.ot, 0), 2), round(coalesce(hrs.unconf, 0), 2),
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'annual_leave'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'paid_leave'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'sick'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind in ('unpaid_leave', 'maternity')), 0)::int,
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0) + coalesce(acost.c, 0), 0),
         co.name, co.pib, who.employer_id, who.contract_type, upper(left(who.id::text, 8)),
         round(coalesce(hrs.away, 0), 2),
         exists (select 1 from public.pay_rates x where x.person_id = who.id and x.status = 'pending'),
         -- from day 31 of a sickness the employer pays and claims it back from the health fund (RFZO)
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'sick_fund'), 0)::int,
         coalesce((select sum(inj) from absd where absd.person_id = who.id), 0)::int,
         round(coalesce(hrs.above, 0), 2),
         coalesce((select n from lim_d where lim_d.person_id = who.id), 0),
         coalesce((select n from lim_w where lim_w.person_id = who.id), 0)
  from who
  left join public.companies co on co.id = who.employer_id
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join acost on acost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral app.rate_on(who.id, m1) pr on true
  order by who.full_name;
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
    select app.home_on(q.person_id, dd::date) as restaurant_id, q.person_id, q.kind::text as kind, q.at_work, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(app.wd_on(p.id, q.start_date, p.work_days), '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral app.absence_days(q, greatest(q.start_date, d_from), least(q.end_date, d_to)) dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick') and not p.agency
      and q.start_date <= d_to and q.end_date >= d_from
      and q.person_id in (select ph.person_id from public.person_homes ph where ph.restaurant_id = any (rids)
                            and ph.valid_from <= d_to and (ph.valid_to is null or ph.valid_to >= d_from))
      and app.home_on(q.person_id, dd::date) = any (rids)
      and (q.kind = 'sick' or not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date))
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind in ('sick', 'maternity')
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
      -- a day with worked hours is paid as worked, not a second time as an absence
      and (q.at_work or not app.worked_on(q.person_id, dd::date))
  ),
  hol as (
    select rr.id as restaurant_id, p.id as person_id, 'holiday'::text as kind, false as at_work, ph.day as ref, ph.day, p.start_date as p_start,
           coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph
    join public.restaurants rr on rr.country = ph.country and rr.id = any (rids)
    join public.people p on p.id in (select app.homed_in(rids, d_from, d_to)) and app.home_on(p.id, ph.day) = rr.id and not p.agency and (p.start_date is null or p.start_date <= ph.day)
                        and (p.end_date is null or p.end_date >= ph.day)
    where ph.day between d_from and d_to and app.holiday_paid(p.id, ph.day, p.contract_type)
      and extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
      and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                        and s.kind in ('sick', 'unpaid_leave', 'maternity')
                        and ph.day between s.start_date and s.end_date)
  ),
  x as (select * from req union all select * from hol),
  -- the usual hours a day are worked out once per absence (or holiday), not once for each day of it
  refs0 as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country, app.wh_on(xp.id, x.ref, xp.week_hours) as cw from x join public.people xp on xp.id = x.person_id),
  -- the rules in force on the day of the absence, read once per absence (not once per hours row: fresh board F)
  refs as materialized (select refs0.*, coalesce((rj ->> 'night_premium_pct')::numeric, 26) as np, coalesce((rj ->> 'holiday_premium_pct')::numeric, 110) as hp,
                  coalesce((rj ->> 'week_hours')::numeric, 40) as wh
           from refs0 cross join lateral (select app.rules_at(refs0.ref) as rj) rr),
  -- the rules on each absence day, once per day
  rdays as materialized (select dd.day, app.rules_at(dd.day) as rd from (select distinct x.day from x) dd),
  av as materialized (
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
         case when x.kind = 'sick' and x.day >= app.sick_chain_start(x.person_id, x.day) + 30 and app.law_at('sick31', x.day, x.restaurant_id) then 0
              else
         greatest(
         case when x.kind = 'sick' then
                case when x.at_work then 1 else coalesce((rq.rd ->> 'sick_pay_pct')::numeric, 65) / 100 end
              else 1 end
         -- hourly: the higher of the usual hours at the base rate and the 12-month average with premiums and overtime;
         -- salaried: the salary already runs on these days, so only the average premiums and overtime pay are added
         * case when pr.monthly_gross is null
                then case when old.v then greatest(coalesce(avgd.h, 8), coalesce(avgd.w12, 0)
                                                   + (coalesce(avgd.ot12, 0)
                                                      + case when app.wh_on(pp.id, x.day, pp.week_hours) > 0 and app.wh_on(pp.id, x.day, pp.week_hours) < coalesce((rq.rd ->> 'week_hours')::numeric, 40)
                                                             then coalesce(avgd.bd12, 0) else 0 end)
                                                     * coalesce((rq.rd ->> 'overtime_premium_pct')::numeric, 26) / 100)
                     -- the contracted hours of the day, at the 12-month average pay of an hour worked (premiums and overtime in it)
                     else cd.h * coalesce((avgd.w12 + (coalesce(avgd.ot12, 0)
                                                      + case when app.wh_on(pp.id, x.day, pp.week_hours) > 0 and app.wh_on(pp.id, x.day, pp.week_hours) < coalesce((rq.rd ->> 'week_hours')::numeric, 40)
                                                             then coalesce(avgd.bd12, 0) else 0 end)
                                                     * coalesce((rq.rd ->> 'overtime_premium_pct')::numeric, 26) / 100) / nullif(avgd.w12 - avgd.p12, 0), 1)
                     end * pr.hourly_rate
                else case when old.v then 1 else coalesce(cd.h / nullif(avgd.w12 - avgd.p12, 0), 0) end
                     * (coalesce(avgd.p12, 0) + (coalesce(avgd.ot12, 0) + case when app.wh_on(pp.id, x.day, pp.week_hours) > 0 and app.wh_on(pp.id, x.day, pp.week_hours) < coalesce((rq.rd ->> 'week_hours')::numeric, 40) then coalesce(avgd.bd12, 0) else 0 end)
                      * (1 + coalesce((rq.rd ->> 'overtime_premium_pct')::numeric, 26) / 100))
                     * coalesce(pr.hourly_rate, pr.monthly_gross / case when app.wh_on(pp.id, x.day, pp.week_hours) > 0 and app.wh_on(pp.id, x.day, pp.week_hours) < coalesce((rq.rd ->> 'week_hours')::numeric, 40)
                                                                        then app.wh_on(pp.id, x.day, pp.week_hours) * 4.333
                                                                        else coalesce((rq.rd ->> 'salaried_month_hours')::numeric, 173.33) end) end
         * app.seniority(coalesce(pp.service_from, x.p_start), x.day, rq.rd),
         -- sick pay is never below the minimum wage for the usual hours (when the rule is set; hourly staff;
         -- salaried staff get their floor through app.salary_day_factor)
         case when x.kind = 'sick' and pr.monthly_gross is null and not x.at_work
              then coalesce((rq.rd ->> 'min_hourly_gross')::numeric, 0) * case when old.v then coalesce(avgd.h, 8) else cd.h end else 0 end)
         end
  from x
  join public.people pp on pp.id = x.person_id
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
  join rdays rq on rq.day = x.day
  -- a paid day away = contracted weekly hours / contracted working days, as they were on that day
  cross join lateral (select coalesce(app.wh_on(pp.id, x.day, pp.week_hours), (rq.rd ->> 'week_hours')::numeric, 40)
                             / cardinality(coalesce(app.wd_on(pp.id, x.day, pp.work_days), '{1,2,3,4,5}'::smallint[])) as h) cd
  -- months closed for payroll before this change keep the pricing they were closed with
  cross join lateral (select exists (select 1 from public.payroll_closes c where c.restaurant_id = x.restaurant_id
                                        and c.month = date_trunc('month', x.day)::date and c.old_absence) as v) old
  where not app.salary_ended(x.person_id, x.day)
$function$;
CREATE OR REPLACE FUNCTION app.uncounted_days(pids uuid[], m0 date, m1 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('person_id', z.person_id, 'name', z.full_name, 'from', z.a, 'to', z.b, 'planned', z.planned, 'days', z.days) order by z.full_name, z.a), '[]'::jsonb) from (
    select q.person_id, p.full_name, x.a, x.b,
           (select count(distinct o.work_date) from public.open_shifts o where o.from_person = q.person_id and o.reason in ('sick', 'leave') and o.work_date between x.a and x.b
               and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = p.restaurant_id and ph.day = o.work_date)) as planned,
           case when q.kind = 'sick' then app.absence_count(q, x.a, x.b)
                else (select count(*)::int from app.absence_days(q, x.a, x.b) d where not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = p.restaurant_id and ph.day = d)) end as days
      from public.requests q join public.people p on p.id = q.person_id
      cross join lateral (select greatest(q.start_date, m0) as a, least(q.end_date, m1) as b) x
     where q.person_id = any (pids) and q.status = 'approved' and q.kind in ('sick', 'annual_leave', 'paid_leave') and x.a <= x.b) z
   where z.planned > z.days
$function$;
CREATE OR REPLACE FUNCTION public.request_days(reqs uuid[])
 RETURNS TABLE(id uuid, days integer, planned integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select q.id,
         app.absence_count(q, q.start_date, q.end_date),
         (select count(distinct s.work_date)::int from public.shifts s where s.person_id = q.person_id and s.kind = 'work' and s.work_date between q.start_date and q.end_date
             and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = q.restaurant_id and ph.day = s.work_date))
    from public.requests q
   where q.id = any (reqs[1:500]) and q.end_date <= q.start_date + 730
     and (q.person_id = app.me() or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1))
$function$;
CREATE OR REPLACE FUNCTION public.request_leave_info(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; p record; days int := 0; n int; yr int; back date; py jsonb := '{}';
begin
  select * into q from public.requests where id = req;
  if q.id is null then return null; end if;
  if not (q.person_id = app.me() or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1)) then return null; end if;
  select * into p from public.people where id = q.person_id;
  for yr in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    n := case when q.kind = 'annual_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)
              else app.absence_count(q, greatest(q.start_date, make_date(yr, 1, 1)), least(q.end_date, make_date(yr, 12, 31))) end;
    days := days + n;
    if n > 0 then py := py || jsonb_build_object(yr::text, n); end if;
  end loop;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(app.wd_on(q.person_id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object('days', days, 'per_year', py, 'back', back, 'work_days', coalesce(app.wd_on(q.person_id, q.start_date, p.work_days), '{1,2,3,4,5}'::smallint[]));
end $function$;
CREATE OR REPLACE FUNCTION app.guard_requests()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  if new.end_date > new.start_date + 730 then raise exception 'These dates are too far apart' using errcode = '22023'; end if;
  -- an agency or student-service worker is not our employee: their agency gives leave, here only the rota changes
  if (new.kind in ('annual_leave', 'paid_leave', 'maternity') or (new.kind = 'unpaid_leave' and new.reason is distinct from 'Did not come to work'))
     and exists (select 1 from public.people p where p.id = new.person_id and p.agency) then
    raise exception 'The agency gives its workers their leave. Here they ask for a day off, so the rota is right' using errcode = '23514';
  end if;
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
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15', new.restaurant_id)
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and new.reason ~* '^\s*(religious holiday|verski praznik)' then
    if current_setting('app.taking_out', true) is distinct from 'on' then
      new.reason := app.guard_religious(new);
    end if;
  elsif new.kind = 'paid_leave' and new.reason ~* '^\s*(called to court|poziv suda)' then
    null;   -- a summons by a court or state body is paid (Art. 114) and not one of the 5 days
  elsif new.kind = 'paid_leave' and app.law('paid5', new.restaurant_id) then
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
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje|religious holiday|called to court|poziv suda)';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
      using errcode = '23514';
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    -- round 86: leave that uses no day would give a decision for 0 days and no pay
    if (select coalesce(sum(app.annual_leave_days(new.person_id, new.start_date, new.end_date, y)), 0) from generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) y) = 0
       and not exists (select 1 from public.requests s where s.person_id = new.person_id and s.kind in ('sick', 'maternity') and s.status = 'approved' and s.start_date <= new.end_date and s.end_date >= new.start_date) then
      raise exception 'None of these days counts as leave: they are public holidays, or the free days after a week of leave. Ask for a day off instead' using errcode = '22023';
    end if;
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (app.hr_late() and (coalesce(trim(new.note), '') <> '' or exists (select 1 from public.request_notes rn where rn.request_id = new.id)))
     and not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr()) then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $function$;
commit;
