-- Five boards, round 63: no holiday pay for casual, student and second-job contracts (from December 2026); the hours record lists days at
-- another restaurant and names another employer. No existing row is changed.
begin;
create or replace function app.holiday_paid(pid uuid, d date, ct text) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  -- Temporary and occasional work, student cooperative and a second job are not employment (Labour Law, Art. 197-202): no pay for a
  -- public holiday not worked. From December 2026; a closed month keeps the contract it was closed with. The accountant confirms.
  select d < date '2026-12-01' or coalesce((
    select j ->> 'contract_type' from public.payroll_snapshots s, jsonb_array_elements(s.rows_json) j
     where s.restaurant_id = app.home_on(pid, d) and s.month = date_trunc('month', d)::date and j ->> 'person_id' = pid::text limit 1), ct, '')
    not in ('temporary', 'student', 'supplementary')
$function$;
revoke execute on function app.holiday_paid(uuid, date, text) from public, anon;
grant execute on function app.holiday_paid(uuid, date, text) to authenticated;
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
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick') and not p.agency
      and q.start_date <= d_to and q.end_date >= d_from
      and q.person_id in (select ph.person_id from public.person_homes ph where ph.restaurant_id = any (rids)
                            and ph.valid_from <= d_to and (ph.valid_to is null or ph.valid_to >= d_from))
      and app.home_on(q.person_id, dd::date) = any (rids)
      and extract(isodow from dd)::smallint = any (coalesce(app.wd_on(p.id, dd::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
      and (q.kind = 'sick' or not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date))
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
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
CREATE OR REPLACE FUNCTION public.evidencija(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, job_title text, work_date date, code text, start_at timestamp without time zone, end_at timestamp without time zone, break_min integer, hours numeric, night_hours numeric, holiday_hours numeric, over_8 numeric, clock_in timestamp without time zone, clock_out timestamp without time zone, source text, confirmed_by text, confirmed_at timestamp with time zone, note text, day_hours numeric, week_over_40 numeric, rest_hours numeric, hand_made boolean, changed_by text, weekly_rest_short boolean, week_hours numeric, week_elsewhere numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  with ppl as (select distinct h.person_id from public.hours h where h.restaurant_id = rid and h.work_date between m0 and m1),
  -- every restaurant, from the Monday before the month to the Sunday after it: real weeks and the 7 days before each day
  allh as (
    select h.id, h.person_id, h.work_date, h.start_at, h.end_at, h.restaurant_id as rid_,
           round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs
      from public.hours h
     where h.person_id in (select ppl.person_id from ppl) and not coalesce(h.no_show, false)
       and h.work_date between m0 - 13 and m1 + 6),
  wlast as (select distinct on (a.person_id, date_trunc('week', a.work_date)) a.id from allh a
             order by a.person_id, date_trunc('week', a.work_date), a.work_date desc, a.start_at desc, a.id desc),
  hlast as (select distinct on (a.person_id, date_trunc('week', a.work_date)) a.id from allh a
             where a.rid_ = rid and app.home_on(a.person_id, a.work_date) = rid
             order by a.person_id, date_trunc('week', a.work_date), a.work_date desc, a.start_at desc, a.id desc),
  dsum as (select a.person_id, a.work_date, sum(a.hrs) s from allh a group by 1, 2),
  wsum as (select a.person_id, date_trunc('week', a.work_date)::date wk, sum(a.hrs) s, sum(a.hrs) filter (where a.rid_ <> rid) e from allh a group by 1, 2),
  gaps as (select a.person_id, a.start_at, extract(epoch from a.start_at - lag(a.end_at) over (partition by a.person_id order by a.start_at)) / 3600.0 g from allh a),
  h as (
    select h.*, p.full_name as pname, p.job_title as pjob,
           round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs
      from public.hours h join public.people p on p.id = h.person_id
     where h.restaurant_id = rid and h.work_date between m0 and m1 and not coalesce(h.no_show, false)
  ),
  hx as (
    select h.*,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at desc, h.id desc) as rn_last,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at, h.id) as rn_first,
           row_number() over (partition by h.person_id, date_trunc('week', h.work_date) order by h.work_date desc, h.start_at desc, h.id desc) as rn_wlast
      from h
  )
  select hx.person_id, hx.pname, hx.pjob, hx.work_date, 'RAD'::text, hx.start_at, hx.end_at, hx.break_min, hx.hrs,
         round(coalesce(hx.calc_night, app.night_minutes(hx.start_at, hx.end_at, '22:00', '06:00') / 60.0), 2),
         round(coalesce(hx.calc_holiday, 0), 2),
         case when hx.rn_last = 1 then greatest(round(ds.s - 8, 2), 0) else 0 end,
         hx.clock_in, hx.clock_out, hx.source, cb.full_name, hx.confirmed_at, hx.note,
         case when hx.rn_last = 1 then round(ds.s, 2) end,
         case when (hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast)) and ws.s > 40 then round(ws.s - 40, 2) end,
         case when hx.rn_first = 1 then
           (select case when x.g < 12 then round(x.g, 1) end from (
              select extract(epoch from hx.start_at - max(h2.end_at)) / 3600.0 as g
                from public.hours h2 where h2.person_id = hx.person_id and not coalesce(h2.no_show, false)
                 and h2.work_date < hx.work_date and h2.work_date >= hx.work_date - 2 and h2.end_at <= hx.start_at) x) end,
         hx.hand_made, ed.full_name,
         case when hx.rn_first = 1 then
           -- worked on 7 days in a row, or no break of 36 h in the 7 days up to this one
           (select count(distinct a.work_date) >= 7 from allh a where a.person_id = hx.person_id and a.work_date between hx.work_date - 6 and hx.work_date)
           or ((select min(a.work_date) from allh a where a.person_id = hx.person_id and a.work_date between hx.work_date - 6 and hx.work_date) = hx.work_date - 6
               and coalesce((select max(gp.g) from gaps gp where gp.person_id = hx.person_id
                              and gp.start_at::date between hx.work_date - 5 and hx.work_date), 0) < 36)
         end,
         case when hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast) then round(ws.s, 2) end,
         case when hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast) then round(ws.e, 2) end
    from hx
    left join public.people cb on cb.id = hx.confirmed_by
    left join public.people ed on ed.id = hx.edited_by
    left join dsum ds on ds.person_id = hx.person_id and ds.work_date = hx.work_date
    left join wsum ws on ws.person_id = hx.person_id and ws.wk = date_trunc('week', hx.work_date)::date
  union all
  select q.person_id, p.full_name, p.job_title, g::date,
         case when q.kind in ('annual_leave', 'paid_leave') and not coalesce(p.agency, false)
                and extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
                and exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country where rr.id = rid and ph.day = g::date)
              then 'DP'
              else case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end end,
         null, null, null, null, null, null, null, null, null, q.kind, dp.full_name, q.decided_at, case when q.kind not in ('sick', 'maternity') then nullif(trim(coalesce(q.reason, '')), '') end,
         null, null, null, null, null, null, null, null
    from public.requests q join public.people p on p.id = q.person_id
    left join public.people dp on dp.id = q.decided_by
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
   where q.restaurant_id = rid and q.status = 'approved' and q.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity')
     and q.start_date <= m1 and q.end_date >= m0
     and not (q.checked_days is not null and g::date = any (q.checked_days))
  union all
  -- round 63: days worked at another restaurant, in the record of the restaurant they belong to that day
  select z.person_id, z.full_name, z.job_title, z.work_date, 'RDR'::text, z.start_at, z.end_at, z.break_min, z.hrs, z.ngt, z.hol,
         case when z.last_ and not z.here then greatest(round(z.s - 8, 2), 0) else 0 end,
         z.clock_in, z.clock_out, z.source, z.cb, z.confirmed_at, z.rname, null, null, null, z.hand_made, z.ed, null, null, null
    from (select h.person_id, p.full_name, p.job_title, h.work_date, h.start_at, h.end_at, h.break_min,
                 round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs,
                 round(coalesce(h.calc_night, app.night_minutes(h.start_at, h.end_at, '22:00', '06:00') / 60.0), 2) as ngt, round(coalesce(h.calc_holiday, 0), 2) as hol,
                 sum(round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2)) over (partition by h.person_id, h.work_date) as s,
                 row_number() over (partition by h.person_id, h.work_date order by h.start_at desc, h.id desc) = 1 as last_,
                 exists (select 1 from public.hours o where o.person_id = h.person_id and o.work_date = h.work_date and o.restaurant_id = rid and not coalesce(o.no_show, false)) as here,
                 h.clock_in, h.clock_out, h.source, cb.full_name as cb, h.confirmed_at, rr.name as rname, h.hand_made, ed.full_name as ed
            from public.hours h join public.people p on p.id = h.person_id join public.restaurants rr on rr.id = h.restaurant_id
            left join public.people cb on cb.id = h.confirmed_by left join public.people ed on ed.id = h.edited_by
           where h.restaurant_id <> rid and h.work_date between m0 and m1 and not coalesce(h.no_show, false) and app.home_on(h.person_id, h.work_date) = rid) z
  union all
  select p.id, p.full_name, p.job_title, ph.day, 'DP'::text,
         null, null, null, null, null, null, null, null, null, 'holiday', null, null, ph.name, null, null, null, null, null, null, null, null
    from public.public_holidays ph
    join public.restaurants rr on rr.id = rid and rr.country = ph.country
    join public.people p on not coalesce(p.is_system, false) and not coalesce(p.agency, false) and not coalesce(p.off_rota, false)
                        and (p.start_date is null or p.start_date <= ph.day) and (p.end_date is null or p.end_date >= ph.day)
                        and app.home_on(p.id, ph.day) = rid
   where ph.day between m0 and m1 and app.holiday_paid(p.id, ph.day, p.contract_type)
     and extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
     and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                       and s.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and ph.day between s.start_date and s.end_date)
  order by 2, 4, 6 nulls last;
end $function$;
create or replace function public.evidencija_employers(rid uuid, month date) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date; co uuid;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select company_id into co from public.restaurants where id = rid;
  -- only the people whose employer is not the company in the heading
  return (select coalesce(jsonb_object_agg(x.id, jsonb_build_object('agency', x.agency, 'name', c.name, 'pib', c.pib)), '{}'::jsonb)
            from (select p.id, coalesce(p.agency, false) as agency,
                         coalesce(hm.employer_id, p.employer_id, hr.company_id) as emp
                    from public.people p
                    left join lateral (select ph.employer_id, ph.restaurant_id from public.person_homes ph
                                        where ph.person_id = p.id and ph.valid_from <= m1 and (ph.valid_to is null or ph.valid_to >= m0) order by ph.valid_from desc limit 1) hm on true
                    left join public.restaurants hr on hr.id = coalesce(hm.restaurant_id, p.restaurant_id)
                   where p.restaurant_id = rid or hm.restaurant_id = rid
                      or exists (select 1 from public.hours h where h.person_id = p.id and h.restaurant_id = rid and h.work_date between m0 and m1)) x
            left join public.companies c on c.id = x.emp
           where x.agency or x.emp is distinct from co);
end $function$;
revoke execute on function public.evidencija_employers(uuid, date) from public, anon;
grant execute on function public.evidencija_employers(uuid, date) to authenticated;
commit;
