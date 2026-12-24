-- 345 (24 Dec 2026), board round 98: a leaver's loan already owed with the final month is not taken again on a later row; one approved after that close still counts.

begin;
set local check_function_bodies = off;
CREATE OR REPLACE FUNCTION app.payroll_freeze(rid uuid, m0 date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m1 date := (m0 + interval '1 month - 1 day')::date; ex jsonb; ids uuid[];
begin
  select array_agg(distinct (e ->> 'person_id')::uuid) into ids
    from public.payroll_snapshots s cross join lateral jsonb_array_elements(s.rows_json) e
   where s.restaurant_id = rid and s.month = m0;
  ids := coalesce(ids, '{}');
  -- payroll_extras before the snapshot carries extras_json: the live figures
  select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) into ex from public.payroll_extras(rid, m0) e;
  update public.payroll_snapshots s set periods_json = (select coalesce(jsonb_agg(to_jsonb(pp)), '[]'::jsonb) from app.payroll_rate_periods_live(rid, m0) pp),
    extras_json = ex,
    spells_json = (select coalesce(jsonb_agg(to_jsonb(ss)), '[]'::jsonb) from app.sick_spells_live(rid, m0) ss),
    people_json = (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'payroll_no', p.payroll_no,
                     'maternity_days', coalesce((select sum(least(q.end_date, m1) - greatest(q.start_date, m0) + 1) from public.requests q
                                                  where q.person_id = p.id and q.restaurant_id = rid and q.kind = 'maternity' and q.status = 'approved'
                                                    and q.start_date <= m1 and q.end_date >= m0), 0),
                     'child_birth_date', (select q.child_birth_date from public.requests q where q.person_id = p.id and q.restaurant_id = rid
                                            and q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
                                            and q.child_birth_date is not null order by q.start_date limit 1))), '[]'::jsonb)
                   from public.people p where p.id = any (ids)),
    items_json = (select coalesce(jsonb_agg(jsonb_build_object('person_id', c.person_id, 'restaurant_id', c.restaurant_id, 'kind', c.kind,
                     'amount', c.amount, 'allowance_type', c.allowance_type, 'monthly_installment', c.monthly_installment,
                     'pauses', case when c.monthly_installment < c.amount then app.pay_pauses(c.person_id, c.effective_date, m0) else '[]'::jsonb end, 'effective_date', c.effective_date, 'decided_at', c.decided_at) order by c.id), '[]'::jsonb)
                  from public.pay_changes c where c.status = 'approved' and c.kind <> 'rate_change' and c.person_id = any (ids) and not app.settled_at_leaving(c.person_id, rid, c.kind, c.decided_at, m0)
                    and (c.effective_date <= m1 or (c.kind in ('advance', 'loan') and exists (select 1 from public.people l where l.id = c.person_id and l.end_date <= m1))))
  where s.restaurant_id = rid and s.month = m0 and s.extras_json is null;
end $function$;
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
         and c.effective_date between m0 and m1 and app.home_on(c.person_id, c.effective_date) = rid
         and not app.settled_at_leaving(c.person_id, rid, c.kind, c.decided_at, m0))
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
CREATE OR REPLACE FUNCTION app.settled_at_leaving(pid uuid, rid uuid, k text, decided timestamp with time zone, m0 date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select k in ('advance', 'loan') and exists (select 1 from public.people p where p.id = pid and p.end_date < m0
    and not exists (select 1 from public.payroll_closes cl where cl.restaurant_id = rid and cl.month = date_trunc('month', p.end_date)::date and decided > cl.closed_at))
$function$;
revoke all on function app.settled_at_leaving(uuid, uuid, text, timestamptz, date) from public, anon, authenticated;
commit;
