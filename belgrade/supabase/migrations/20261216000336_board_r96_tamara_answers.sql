-- 336 (Tamara's answers, 24 Dec 2026).
-- Leave carried over: always until 30 June, also after maternity leave. Coming back later leaves only the current year's days.
-- A day the restaurant was closed: people paid by the hour who were on the rota get 60% of their average pay (Labour Law, Art. 116),
-- never below the minimum wage, unless they worked in another restaurant that day. Its own labour rule switch; from December 2026.
begin;
insert into public.law_switches (key) values ('closed60') on conflict (key) do nothing;
create or replace function app.carry_until(pid uuid, yr integer) returns date language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select make_date(yr, 6, 30)
$f$;
CREATE OR REPLACE FUNCTION app.carry_in(pid uuid, yr integer)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o numeric; p record; c_prev numeric; base numeric; used_h1 numeric; full_days numeric;
begin
  select * into p from public.people where id = pid;
  if p is null then return 0; end if;
  if auth.uid() is not null and pid is distinct from app.me() and not (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) then
    return 0;
  end if;
  select carry_days into o from public.leave_balances where person_id = pid and year = yr;
  if found then return o; end if;
  if yr <= 2027 or coalesce(app.employed_from(pid, p.start_date) >= make_date(yr, 1, 1), false) then return 0; end if;
  if coalesce(app.employed_until(pid, null, p.contract_type) < make_date(yr, 1, 1), false) then return 0; end if;
  c_prev := app.carry_in(pid, yr - 1);
  base := app.leave_base(pid, yr - 1);
  select coalesce(sum(app.annual_leave_days(pid, q.start_date, least(q.end_date, app.carry_until(pid, yr - 1)), yr - 1)), 0) into used_h1
    from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
     and q.start_date <= app.carry_until(pid, yr - 1) and q.end_date >= make_date(yr - 1, 1, 1);
  full_days := coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20);
  -- away on maternity last year: every day not used comes over, still only until 30 June
  if exists (select 1 from public.requests q where q.person_id = pid and q.kind = 'maternity' and q.status = 'approved'
               and q.start_date <= make_date(yr - 1, 12, 31) and q.end_date >= make_date(yr - 1, 1, 1)) then
    return greatest(0, base + least(c_prev, used_h1));
  end if;
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));
end $function$;

-- Who gets the 60%: employees paid by the hour. Not on a public holiday (that day has its own pay) and not casual, student or second-job work.
create function app.closed_paid(pid uuid, d date) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select d >= date '2026-12-01' and exists (select 1 from public.people p join public.restaurants r on r.id = app.home_on(p.id, d)
    where p.id = pid and not p.agency and not p.off_rota and app.law_at('closed60', d, r.id) and app.holiday_paid(p.id, d, p.contract_type)
      and not app.salary_ended(p.id, d) and not exists (select 1 from public.public_holidays h where h.country = r.country and h.day = d)
      and exists (select 1 from app.rate_on(p.id, d) x where x.monthly_gross is null and x.hourly_rate is not null)
      -- moved to another restaurant that day: paid for the hours worked there
      and not exists (select 1 from public.shifts o where o.person_id = p.id and o.work_date = d and o.kind = 'work'
                        and not exists (select 1 from public.daily_closes oc where oc.restaurant_id = o.restaurant_id and oc.business_date = d and oc.closed_all_day)))
$f$;
revoke all on function app.closed_paid(uuid, date) from public, anon, authenticated;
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
  shut as (
    select distinct app.home_on(p.id, s.work_date) as restaurant_id, p.id as person_id, 'closed'::text as kind, false as at_work, s.work_date as ref, s.work_date as day, p.start_date as p_start,
           coalesce(app.wd_on(p.id, s.work_date, p.work_days), '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.daily_closes c join public.shifts s on s.restaurant_id = c.restaurant_id and s.work_date = c.business_date and s.kind = 'work'
    join public.people p on p.id = s.person_id join public.restaurants rr on rr.id = app.home_on(p.id, s.work_date)
    where c.closed_all_day and c.business_date between d_from and d_to and rr.id = any (rids) and (p.end_date is null or p.end_date >= s.work_date)
      and app.closed_paid(p.id, s.work_date)
      and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = s.work_date)
      and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and s.work_date between q.start_date and q.end_date)
  ),
  x as (select * from req union all select * from hol union all select * from shut),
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
              when x.kind = 'closed' then 0.6 else 1 end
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
         case when x.kind in ('sick', 'closed') and pr.monthly_gross is null and not x.at_work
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
CREATE OR REPLACE FUNCTION app.closed_gaps(pids uuid[], m0 date, m1 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('day', y.work_date, 'reason', y.closed_reason, 'people', y.people) order by y.work_date), '[]'::jsonb) from (
    select g.work_date, c.closed_reason, jsonb_agg(distinct jsonb_build_object('person_id', g.person_id, 'name', g.full_name, 'paid', app.closed_paid(g.person_id, g.work_date))) as people
      from app.missing_hours(null, pids, m0, m1) g join public.daily_closes c on c.restaurant_id = g.restaurant_id and c.business_date = g.work_date and c.closed_all_day
     group by 1, 2) y
$function$;
create function public.closed_pay_days(rid uuid, p_month date) returns table(person_id uuid, days integer) language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare m0 date := date_trunc('month', p_month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  return query select a.person_id, count(*)::int from app.absence_cost(array[rid], m0, (m0 + interval '1 month - 1 day')::date) a where a.kind = 'closed' group by 1;
end $f$;
revoke all on function public.closed_pay_days(uuid, date) from public, anon;
grant execute on function public.closed_pay_days(uuid, date) to authenticated;
CREATE OR REPLACE FUNCTION public.payroll_many(p_part text, p_month date, rids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r uuid; x jsonb; res jsonb := '{}';
begin
  if coalesce(cardinality(rids), 0) > 10 then raise exception 'At most 10 restaurants at a time' using errcode = '22023'; end if;
  foreach r in array coalesce(rids, '{}') loop
    begin
      case p_part
        when 'month' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_month(r, p_month) t;
        when 'extras' then select coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object('closed_pay_days', coalesce(c.days, 0))), '[]') into x
                               from public.payroll_extras(r, p_month) t left join public.closed_pay_days(r, p_month) c on c.person_id = t.person_id;
        when 'periods' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_rate_periods(r, p_month) t;
        when 'notes' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.sick_notes_missing(r, p_month) t;
        when 'spells' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_sick_spells(r, p_month) t;
        when 'adjustments' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_adjustments(r, p_month) t;
        when 'leavers' then select coalesce(jsonb_agg(to_jsonb(t) order by t.for_month, t.full_name), '[]') into x from public.payroll_late_leavers(r, p_month) t;
        when 'adj_spells' then select coalesce(jsonb_agg(to_jsonb(t) order by t.person_id, t.for_month, t.d_from, t.d_to, t.removed), '[]') into x from public.payroll_adj_spells(r, p_month) t;
        when 'warnings' then x := public.payroll_close_warnings(r, p_month);
        when 'bridge' then x := public.labour_bridge(r, p_month);
        when 'rewards' then x := public.reward_payroll(r, p_month);
        when 'frozen' then x := public.payroll_frozen(r, p_month);
        else raise exception 'Unknown part of the payroll';
      end case;
      res := res || jsonb_build_object(r::text, jsonb_build_object('data', x));
    exception when others then
      res := res || jsonb_build_object(r::text, jsonb_build_object('error', sqlerrm));
    end;
  end loop;
  return res;
end $function$;
commit;
