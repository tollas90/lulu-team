-- Panel of 300, round 3 fixes.
-- A one pricing engine, corrected: salaried extra hours at the other restaurant are charged once and not credited to home;
--   hourly part-timers get the agreed +26% above their contract (labour, payroll, rota plan).
-- B/C/E an absence on a day with worked hours is not paid twice; salaried part-timers' regular extra hours count in the
--   leave average; the sick-pay minimum-wage floor covers salaried staff; years of service carry over a new start.
-- D the rota plan prices the week's hours at every restaurant, like labour.
-- F HR unlock codes are kept out of reach and wrong codes are counted.
-- G a new start keeps years of service, PIN, documents and gives a staff role; H PIN sign-in uses the new record.
-- I a "not me" answer saves when the owner also named the person; K a critical audit No fails the audit; voiding closes fixes.
-- M an employer can be set for the first time; N close witnesses still work there and card payments need the slip photo.
-- O extra hours: one per week, up to full time, not after the week, part-timers only, asked from either restaurant.
-- P minimum wage set in the app (dated); Q old cached apps reload.
begin;

-- run-once guard: an old migration run again would undo later fixes (inside the transaction, so nothing runs after it)
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000122'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000122 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- helpers and new columns
create or replace function app.worked_on(pid uuid, d date) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.hours h where h.person_id = pid and h.work_date = d and not h.no_show and coalesce(h.calc_hours, 0) > 0)
$$;
revoke all on function app.worked_on(uuid, date) from public, anon;

-- someone who still works at the restaurant today (witnesses and approvers of a close)
create or replace function app.works_now(pid uuid, rid uuid) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select app.works_at(pid, rid)
     and exists (select 1 from public.people p where p.id = pid
                  and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
$$;
revoke all on function app.works_now(uuid, uuid) from public, anon;

-- years of service carried over a new start in the group (ZOR čl. 108), and the record it continues
alter table public.people add column if not exists service_from date;
alter table public.people add column if not exists previous_id uuid references public.people(id) on delete set null;
create index if not exists people_previous_id on public.people (previous_id) where previous_id is not null;

-- the card terminal's end-of-day slip, photographed like the Z report
alter table public.daily_closes add column if not exists terminal_file text;
create or replace function app.guard_people_service() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is not null and coalesce(current_setting('app.linking', true), '') <> 'on'
     and (tg_op = 'INSERT' and (new.service_from is not null or new.previous_id is not null)
          or tg_op = 'UPDATE' and row(new.service_from, new.previous_id) is distinct from row(old.service_from, old.previous_id))
     and not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR changes years of service' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_service on public.people;
create trigger guard_people_service before insert or update of service_from, previous_id on public.people
  for each row execute function app.guard_people_service();

-- A one rated-hours engine, corrected: a salaried person's extra hours (above the contract or overtime) worked at the
--   other restaurant are charged there once at 126% and never credited to home (the salary does not pay for them);
--   hourly part-timers get the agreed +26% on hours above their contract; years of service count from service_from.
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
revoke all on function app.hour_rows(uuid[], date, date) from public, anon, authenticated;

-- B payroll: hourly part-timers get the agreed +26% above the contract; years of service from service_from;
--   an absence on a day with worked hours is not paid a second time
CREATE OR REPLACE FUNCTION app.payroll_month_live(rid uuid, month date) RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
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
    select w.*, pr.hourly_rate as hr_d, pr.monthly_gross as mg_d, pp.week_hours as cw,
           app.seniority(coalesce(pp.service_from, pp.start_date), w.work_date, j) as sen,
           app.seniority(coalesce(pp.service_from, pp.start_date), w.work_date, j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when pp.week_hours > 0 and pp.week_hours < coalesce((j ->> 'week_hours')::numeric, 40)
                                                                         then pp.week_hours * 4.333 else coalesce((j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h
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
           coalesce(sum(greatest(0, least(w.hours, w.wtd - coalesce(pw.week_hours, coalesce((j ->> 'week_hours')::numeric, 40))))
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
           case when q.kind = 'sick' and app.law_at('sick31', dd::date) and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
                else q.kind end as kind,
           count(*) filter (where q.kind = 'sick' and q.at_work)::int as inj,
           count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where p.id in (select id from home) and app.home_on(p.id, dd::date) = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
      and (q.at_work or not app.worked_on(q.person_id, dd::date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p
    where p.id in (select id from home) and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p where p.id in (select h.person_id from hrs h) and not p.agency
    union
    -- a pay item in this month (a leaver's settlement, a late bonus) puts the person in the file even with no hours
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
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
end $$;

-- C absences: no second payment for a worked day; a salaried part-timer's regular hours above the contract count in
--   the leave average; years of service from service_from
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
  refs as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country, xp.week_hours as cw from x join public.people xp on xp.id = x.person_id),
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
        select sum(h4.hours + h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                            + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as paid,
               sum(h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                 + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as prem,
               greatest(0, sum(h4.hours) - coalesce((app.rules_at(refs.ref) ->> 'week_hours')::numeric, 40)) as ot,
               -- a part-timer's regular hours above the contract (below full time)
               case when refs.cw > 0 then greatest(0, least(sum(h4.hours), coalesce((app.rules_at(refs.ref) ->> 'week_hours')::numeric, 40)) - refs.cw) else 0 end as bd,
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
                else (coalesce(avgd.p12, 0) + (coalesce(avgd.ot12, 0) + case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40) then coalesce(avgd.bd12, 0) else 0 end)
                      * (1 + coalesce((app.rules_at(x.day) ->> 'overtime_premium_pct')::numeric, 26) / 100))
                     * coalesce(pr.hourly_rate, pr.monthly_gross / case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40)
                                                                        then pp.week_hours * 4.333
                                                                        else coalesce((app.rules_at(x.day) ->> 'salaried_month_hours')::numeric, 173.33) end) end
         * app.seniority(coalesce(pp.service_from, x.p_start), x.day, app.rules_at(x.day)),
         -- sick pay is never below the minimum wage for the usual hours (when the rule is set; hourly staff;
         -- salaried staff get their floor through app.salary_day_factor)
         case when x.kind = 'sick' and pr.monthly_gross is null and not x.at_work
              then coalesce((app.rules_at(x.day) ->> 'min_hourly_gross')::numeric, 0) * coalesce(avgd.h, 8) else 0 end)
         end
  from x
  join public.people pp on pp.id = x.person_id
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$$;

-- D rota plan: priced like labour, with the week's hours at every restaurant and the home restaurant's credit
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
    select s.work_date as day, s.restaurant_id as at_r, s.person_id, app.home_on(s.person_id, s.work_date) as home, p.agency as ag, p.week_hours as cw,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j) as sen,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when p.week_hours > 0 and p.week_hours < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                                                                         then p.week_hours * 4.333 else coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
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

-- E salaried sick days: never below the minimum wage (when set); a worked day is not cut
CREATE OR REPLACE FUNCTION app.salary_day_factor(pid uuid, d date) RETURNS numeric
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case when q.kind in ('unpaid_leave', 'maternity') then 0
                when not app.law_at('sick31', d) or d < app.sick_chain_start(pid, d) + 30 then
                  case when q.at_work then 1
                       -- never below the minimum wage for the contract hours (when the rule is set)
                       else greatest(coalesce((app.rules_at(d) ->> 'sick_pay_pct')::numeric, 65) / 100,
                                     least(1, coalesce((app.rules_at(d) ->> 'min_hourly_gross')::numeric, 0)
                                              * coalesce((select nullif(week_hours, 0) from public.people where id = pid), coalesce((app.rules_at(d) ->> 'week_hours')::numeric, 40)) * 4.333
                                              / nullif((select monthly_gross from app.rate_on(pid, d)), 0))) end
                else 0 end
    from public.requests q
    where q.person_id = pid and q.status = 'approved' and q.kind in ('sick', 'unpaid_leave', 'maternity')
      and d between q.start_date and q.end_date
      and (q.at_work or not app.worked_on(pid, d))
    order by (q.kind = 'sick') limit 1), 1)
$$;

-- F unlock codes: kept where no one can read them, and a wrong code is counted (the answer is returned, not raised)
create table if not exists app.doc_codes (
  person_id uuid primary key references public.people(id) on delete cascade,
  code_hash text not null,
  valid_until timestamptz not null,
  tries int not null default 0,
  made_by uuid,
  made_at timestamptz not null default now()
);
revoke all on app.doc_codes from public, anon, authenticated;
alter table public.people drop column if exists docs_code_hash;
alter table public.people drop column if exists docs_code_until;
alter table public.people drop column if exists docs_code_tries;

drop function if exists public.hr_unlock_documents(uuid);
CREATE OR REPLACE FUNCTION public.hr_unlock_documents(pid uuid) returns text
language plpgsql security definer set search_path to 'public', 'extensions', 'pg_temp' as $$
declare code text := lpad((floor(random() * 1000000))::int::text, 6, '0');
begin
  if not app.docs_hr() then raise exception 'Only group HR unlocks documents' using errcode = '42501'; end if;
  if not exists (select 1 from public.people where id = pid and docs_locked) then
    raise exception 'Their documents are not locked' using errcode = '23514';
  end if;
  insert into app.doc_codes (person_id, code_hash, valid_until, tries, made_by)
  values (pid, crypt(code, gen_salt('bf', 8)), now() + interval '7 days', 0, app.me())
  on conflict (person_id) do update set code_hash = excluded.code_hash, valid_until = excluded.valid_until, tries = 0,
                                        made_by = excluded.made_by, made_at = now();
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'DOCUMENTS UNLOCK CODE MADE', null);
  return code;
end $$;
revoke all on function public.hr_unlock_documents(uuid) from public, anon;
grant execute on function public.hr_unlock_documents(uuid) to authenticated;

-- answers: ok, pin (wrong PIN), code (wrong code), expired (no valid code: ask HR for a new one)
drop function if exists public.unlock_my_documents(text, text);
CREATE OR REPLACE FUNCTION public.unlock_my_documents(pin text default null, code text default null) returns text
    language plpgsql security definer
    set search_path to 'public', 'extensions', 'pg_temp'
    as $$
declare pid uuid := app.me(); p record; c record;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if app.docs_unlocked() then return 'ok'; end if;
  select * into p from public.people where id = pid for update;
  if p.docs_locked and coalesce(trim(code), '') = '' then
    raise exception 'Your documents are locked because your PIN was set by someone else. Ask HR for a code and enter it here' using errcode = '42501';
  end if;
  if not app.check_my_pin(pin) then return 'pin'; end if;
  if p.docs_locked then
    select * into c from app.doc_codes where person_id = pid for update;
    if c is null or c.valid_until < now() or c.tries >= 5 then return 'expired'; end if;
    if crypt(trim(code), c.code_hash) <> c.code_hash then
      update app.doc_codes set tries = tries + 1 where person_id = pid;
      insert into public.audit_log (actor, table_name, row_id, action, new_row)
      values (pid, 'people', pid::text, 'DOCUMENTS UNLOCK CODE WRONG', jsonb_build_object('tries', c.tries + 1));
      return case when c.tries + 1 >= 5 then 'expired' else 'code' end;
    end if;
    delete from app.doc_codes where person_id = pid;
    update public.people set docs_locked = false where id = pid;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (pid, 'people', pid::text, 'DOCUMENTS UNLOCKED WITH HR CODE', null);
  end if;
  update public.people set docs_ok_at = now(), docs_pin_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'OWN DOCUMENTS OPENED', jsonb_build_object('person_id', pid));
  return 'ok';
end $$;
revoke all on function public.unlock_my_documents(text, text) from public, anon;
grant execute on function public.unlock_my_documents(text, text) to authenticated;

-- the documents card shows for a locked person even before any document is in the app (paper payslips count)
CREATE OR REPLACE FUNCTION public.my_documents_state() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object(
    'count', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and (kind <> 'payslip' or delivery = 'app')),
    'payslips', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and kind = 'payslip' and delivery = 'app'),
    'paper', (select count(*) from public.hr_documents where person_id = app.me() and removed_at is null and kind = 'payslip' and delivery = 'paper'),
    'unlocked', app.docs_unlocked(),
    'hr_locked', coalesce((select docs_locked from public.people where id = app.me()), false),
    'code_waiting', exists (select 1 from app.doc_codes c where c.person_id = app.me() and c.valid_until > now() and c.tries < 5),
    'consent', (select payslip_consent_at from public.people where id = app.me()),
    'agency', coalesce((select agency from public.people where id = app.me()), false))
$$;

-- G a new start keeps the person: years of service, PIN, documents and a staff role at the new restaurant
CREATE OR REPLACE FUNCTION public.rehire_person(old_id uuid, new_rid uuid, new_start date, new_employer uuid default null,
                                                new_agency boolean default false, new_dep uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare o record; nid uuid; svc date; emp uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR makes a new start' using errcode = '42501';
  end if;
  select * into o from public.people where id = old_id for update;
  if o is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if o.end_date is null or o.end_date >= new_start then
    raise exception 'Put their last day first. The new start must be after it' using errcode = '23514';
  end if;
  if exists (select 1 from public.people where previous_id = old_id) then
    raise exception 'This record already has a new start' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  emp := coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), o.employer_id);
  -- years with the group's companies carry on (ZOR čl. 108: related employers count); agency time does not
  svc := case when o.agency or coalesce(new_agency, false) then null
              else new_start - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = old_id;
  insert into public.people (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, contract_type,
                             date_of_birth, job_title, photo_path, work_days, employer_id, week_hours, agency, user_id,
                             service_from, previous_id, privacy_seen_at, payslip_consent_at, docs_locked)
  values (new_rid, new_dep, o.full_name, o.email, o.phone, o.employment_type, new_start, o.contract_type,
          o.date_of_birth, o.job_title, o.photo_path, o.work_days, emp, o.week_hours, coalesce(new_agency, false), o.user_id,
          case when svc < new_start then svc end, old_id, o.privacy_seen_at, o.payslip_consent_at, o.docs_locked)
  returning id into nid;
  -- the home record starts on the new start, not before
  update public.person_homes set valid_from = new_start where person_id = nid and valid_from < new_start;
  -- same person, same PIN
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by, lock_count, must_change)
  select nid, sp.pin_hash, 0, null, sp.set_at, sp.set_by, 0, sp.must_change from public.staff_pins sp where sp.person_id = old_id
  on conflict do nothing;
  delete from public.staff_pins where person_id = old_id;
  -- their documents and payslips stay theirs
  update public.hr_documents set person_id = nid where person_id = old_id;
  -- the old record's roles end on the last day; the new one starts as staff
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = old_id and (valid_until is null or valid_until > o.end_date);
  insert into public.role_assignments (person_id, role, restaurant_id) values (nid, 'staff', new_rid) on conflict do nothing;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', nid::text, 'NEW START', jsonb_build_object('previous', old_id, 'start', new_start, 'service_from', svc));
  return nid;
end $$;

-- H PIN sign-in skips a leaver's record that has a new start (the person signs in on the new one)

CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  -- people still working first; a leaver can sign in for 90 days after the last day (own documents and payslips)
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then
    select count(*) into n from public.people
     where restaurant_id = rid and end_date >= (now() at time zone 'Europe/Belgrade')::date - 90
       and not exists (select 1 from public.people nx where nx.previous_id = people.id)
       and app.norm_name(full_name) = app.norm_name(uname);
  end if;
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date - 90)
     and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname)
   order by (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) desc, end_date desc nulls first limit 1;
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
                            'left_on', case when p.end_date < (now() at time zone 'Europe/Belgrade')::date then p.end_date end,
                            'email', (select email from auth.users where id = p.user_id));
end $_$;

-- I a "not me" answer saves even when the owner also named the person
CREATE OR REPLACE FUNCTION public.answer_close_signoff(sid uuid, yes boolean, pin text default null, note_text text default null) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare s record; rn text;
begin
  select * into s from public.close_signoffs where id = sid for update;
  if s is null or s.person_id is distinct from app.me() then
    raise exception 'This confirmation is not for you' using errcode = '42501';
  end if;
  if s.answer is not null then raise exception 'You already answered this' using errcode = '23514'; end if;
  if not yes and coalesce(trim(note_text), '') = '' then
    raise exception 'Say what is wrong' using errcode = '23514';
  end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.close_signoffs set answer = case when yes then 'yes' else 'no' end, answered_at = now(),
         note = nullif(trim(note_text), '') where id = sid;
  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'close_signoff' and ref = sid::text;
  if not yes then
    select name into rn from public.restaurants where id = s.restaurant_id;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct p.id, 'close_signoff_no', sid::text,
           'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/cc/cash?r=' || s.restaurant_id
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where ra.role = 'owner' and app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
    union
    select s.named_by, 'close_signoff_no', sid::text, 'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    where s.named_by is not null
    on conflict do nothing;
  end if;
  return true;
end $$;

-- M an employer can be set for the first time after the start (head office staff with none)
CREATE OR REPLACE FUNCTION app.employer_guard() returns trigger
    language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if new.employer_id is distinct from old.employer_id and auth.uid() is not null
     and coalesce(current_setting('app.linking', true), '') <> 'on' then
    if app.has_started(new.id) and old.employer_id is not null then
      raise exception 'This person has already started with their employer. A change of employer is a leave and a new start: put a last day, then use New start' using errcode = '23514';
    end if;
    if not (app.is_group_hr() or app.is_owner() or app.can(old.restaurant_id, 'hr_records', 2)) then
      raise exception 'Only HR changes the employer' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

-- N close: witnesses and approvers still work there (4 checks); card payments need the terminal slip photo
CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file'];
  gap numeric;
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
  -- a cash difference above the tolerance needs a reason and a witness who is not the closer
  diff := (new.cash_counted - new.float_amount) - ((new.cash_expected - new.paid_outs) - new.tips_paid_cash);
  select coalesce(cash_tolerance, 300) into tol from public.group_settings limit 1;
  if abs(coalesce(diff, 0)) > coalesce(tol, 300)
     and (coalesce(trim(new.diff_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The cash is % RSD out. Above % RSD it needs a reason and a witness who is not the closer', round(diff), round(coalesce(tol, 300))
      using errcode = '23514';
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
  if new.witness_id is not null and not app.works_now(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if new.void_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Voids and comps over % RSD need a second person to approve them, not the closer', lim using errcode = '23514';
    end if;
    if not app.works_now(new.void_approver_id, new.restaurant_id) then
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
    if not app.works_now(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and new.report_file is null
     and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '' or old.report_file is not null) then
    raise exception 'Add a photo of the Z report' using errcode = '23514';
  end if;
  -- panel round 1: payments that do not add up to the Z sales need a reason and a witness
  gap := new.net_sales - (new.cash_expected + new.card_payments + new.other_payments);
  if abs(gap) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.net_sales, new.cash_expected, new.card_payments, new.other_payments, new.pay_gap_reason, new.witness_id)
                              is distinct from row(old.net_sales, old.cash_expected, old.card_payments, old.other_payments, old.pay_gap_reason, old.witness_id))
     and (coalesce(trim(new.pay_gap_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'Payments and sales are % RSD apart. Above % RSD it needs a reason and a witness who is not the closer', round(abs(gap)), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  -- other payments (transfer, voucher, invoice) say what they are; above the tolerance a witness confirms them
  if new.other_payments > 0
     and (tg_op = 'INSERT' or row(new.other_payments, new.other_payments_note, new.witness_id)
                              is distinct from row(old.other_payments, old.other_payments_note, old.witness_id)) then
    if coalesce(trim(new.other_payments_note), '') = '' then
      raise exception 'Say what the other payments are (transfer, voucher or invoice) and the reference' using errcode = '23514';
    end if;
    if new.other_payments > coalesce(tol, 300) and (new.witness_id is null or new.witness_id = new.closed_by) then
      raise exception 'Other payments above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
    end if;
  end if;
  -- card payments are checked against the terminal batch
  if new.card_payments > 0 and new.terminal_file is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.terminal_file) is distinct from row(old.card_payments, old.card_terminal, old.terminal_file)) then
    raise exception 'Add a photo of the card terminal''s end-of-day slip' using errcode = '23514';
  end if;
  if new.card_payments > 0 and new.card_terminal is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal) is distinct from row(old.card_payments, old.card_terminal)) then
    raise exception 'Enter the card terminal total: card payments are checked against it' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- a reason or witness, once given, cannot be taken away
    if (coalesce(trim(old.diff_reason), '') <> '' and coalesce(trim(new.diff_reason), '') = '')
       or (coalesce(trim(old.pay_gap_reason), '') <> '' and coalesce(trim(new.pay_gap_reason), '') = '')
       or (old.witness_id is not null and new.witness_id is null) then
      raise exception 'A cash reason or witness cannot be removed once saved' using errcode = '23514';
    end if;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_now(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
  end if;
  return new;
end $$;

-- K audits: a critical No fails the whole audit, whatever the template's sections
CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; missing text[] := '{}';
        secs jsonb; sc numeric;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and e.kind = 'audit' then
    raise exception 'A finished audit cannot be changed. Start a new one' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (fld ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(fld ->> 'id', v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (fld ->> 'id' || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_note', x);
      end if;
      x := ans ->> (fld ->> 'id' || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_photo', x);
      end if;
    end if;
  end loop;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  -- Score: per section, Yes = full points, Partly = half, No = 0, Not applicable left out; a critical No fails the whole audit (score 0).
  if exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    with items as (
      select f ->> 'section' as sec, ord, (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit, clean ->> (f ->> 'id') as a
      from jsonb_array_elements(e.fields) with ordinality t(f, ord) where f ->> 'type' = 'check'),
    s as (
      select sec, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx, bool_or(crit and a = 'no') as crit_no,
             case when bool_or(crit and a = 'no') then 0
                  else sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end) end as earned
      from items group by sec)
    select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o),
           case when bool_or(s.crit_no) then 0 else round(100 * sum(earned) / nullif(sum(mx), 0), 1) end
      into secs, sc from s;
  end if;
  update public.form_entries
     set answers = clean, sections = secs, score = sc,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a fix on Today; a corrected answer closes or reopens it.
  if finish and e.kind = 'audit' then
    delete from public.audit_fixes a where a.entry_id = entry and a.status = 'open'
      and coalesce(clean ->> a.item_id, '') not in ('partly', 'no');
    insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo)
    select entry, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', clean ->> (f ->> 'id'),
           clean ->> (f ->> 'id' || '_note'), clean ->> (f ->> 'id' || '_photo')
    from jsonb_array_elements(e.fields) f
    where f ->> 'type' = 'check' and clean ->> (f ->> 'id') in ('partly', 'no')
    on conflict (entry_id, item_id) do update set answer = excluded.answer, note = excluded.note, photo = excluded.photo
      where audit_fixes.status = 'open';
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', sc);
end $$;

-- O extra hours: one ask per person and week, contract + extra never above full time, not after the week, only
--   part-timers still employed; the manager of the restaurant where the shift is may ask too
create unique index if not exists extra_hours_one_per_week on public.extra_hours (person_id, week_start) where declined_at is null;
drop function if exists public.ask_extra_hours(uuid, date, numeric);
CREATE OR REPLACE FUNCTION public.ask_extra_hours(pid uuid, week date, hrs numeric, at_rid uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text; p record;
        fw numeric := coalesce((app.rules_at(week) ->> 'week_hours')::numeric, 40); x record;
        mon date := (now() at time zone 'Europe/Belgrade')::date - (extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 1);
begin
  if not (app.can(rid, 'rota_edit', 2) or (at_rid is not null and app.can(at_rid, 'rota_edit', 2))) then
    raise exception 'Only a manager of their restaurant, or of the restaurant where the shift is, asks for this' using errcode = '42501';
  end if;
  select * into p from public.people where id = pid;
  if p is null or p.agency or p.week_hours is null or p.week_hours <= 0 or p.week_hours >= fw then
    raise exception 'Extra hours are only for staff on a part-time contract' using errcode = '23514';
  end if;
  if p.end_date is not null and p.end_date < wk then raise exception 'This person has left' using errcode = '23514'; end if;
  if wk < mon then raise exception 'That week is over. Agree extra hours before they are worked' using errcode = '23514'; end if;
  if hrs is null or hrs <= 0 or p.week_hours + hrs > fw then
    raise exception 'Ask for between 1 and % extra hours: the contract plus extra hours cannot go over full time', round(fw - p.week_hours, 1) using errcode = '22023';
  end if;
  select * into x from public.extra_hours where person_id = pid and week_start = wk and declined_at is null for update;
  if x.agreed_at is not null then
    raise exception 'They already agreed to % h for that week. For more, HR changes the contract', round(x.hours, 1) using errcode = '23514';
  end if;
  if x.id is not null then
    update public.extra_hours set hours = hrs, asked_by = app.me() where id = x.id returning id into nid;
    delete from public.notifications where kind = 'extra_hours' and ref = nid::text and read_at is null;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, coalesce(at_rid, rid), wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid)
  on conflict do nothing;
  return nid;
end $$;
revoke all on function public.ask_extra_hours(uuid, date, numeric, uuid) from public, anon;
grant execute on function public.ask_extra_hours(uuid, date, numeric, uuid) to authenticated;
-- both restaurants' managers see the asks
drop policy if exists extra_hours_read on public.extra_hours;
drop policy if exists extra_hours_sel on public.extra_hours;
create policy extra_hours_sel on public.extra_hours for select to authenticated
  using (person_id = app.me() or app.can(restaurant_id, 'rota_edit', 1) or app.can(restaurant_id, 'hr_records', 1)
         or app.can(app.home_on(person_id, week_start), 'rota_edit', 1) or app.can(app.home_on(person_id, week_start), 'hr_records', 1));

-- J late absences: not over worked days; HR's late approval has the same 6-month limit
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text default null)
returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid; nid uuid; worked text;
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
  select string_agg(to_char(d::date, 'DD.MM.YYYY'), ', ' order by d) into worked
    from generate_series(d_from, d_to, interval '1 day') d where app.worked_on(pid, d::date);
  if worked is not null then
    raise exception 'They have worked hours on %. Remove those hours or mark a no-show first, then record the absence', worked using errcode = '23514';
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

CREATE OR REPLACE FUNCTION public.hr_approve_request(req uuid, note_text text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare r record; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  select * into r from public.requests where id = req and status = 'pending' and kind <> 'swap' for update;
  if r is null then raise exception 'This request is not waiting' using errcode = 'P0002'; end if;
  if r.start_date < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  if r.kind in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    select string_agg(to_char(d::date, 'DD.MM.YYYY'), ', ' order by d) into worked
      from generate_series(r.start_date, r.end_date, interval '1 day') d where app.worked_on(r.person_id, d::date);
    if worked is not null then
      raise exception 'They have worked hours on %. Remove those hours or mark a no-show first, then record the absence', worked using errcode = '23514';
    end if;
  end if;
  perform set_config('app.hr_late', 'on', true);
  update public.requests set status = 'approved',
         note = case when coalesce(note, '') = '' then trim(note_text) else note || ' · HR: ' || trim(note_text) end
   where id = req;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', req::text, 'APPROVED LATE BY HR', jsonb_build_object('note', note_text));
end $$;

-- K voiding an audit: not by the person who filled it; its open fixes close with it
CREATE OR REPLACE FUNCTION public.void_audit(entry uuid, reason text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or the owner voids an audit' using errcode = '42501'; end if;
  if coalesce(trim(reason), '') = '' then raise exception 'Say why this audit is voided' using errcode = '23514'; end if;
  if exists (select 1 from public.form_entries where id = entry and filled_by = app.me()) then
    raise exception 'Someone else voids an audit you did' using errcode = '42501';
  end if;
  update public.form_entries set voided_at = now(), voided_by = app.me(), void_reason = trim(reason)
   where id = entry and kind = 'audit' and status = 'done' and voided_at is null;
  if not found then raise exception 'This audit is not finished, or already voided' using errcode = 'P0002'; end if;
  update public.audit_fixes set status = 'done', fix_note = left('Audit voided: ' || trim(reason), 500), fixed_by = app.me(), fixed_at = now()
   where entry_id = entry and status = 'open';
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'form_entries', entry::text, 'AUDIT VOIDED', jsonb_build_object('reason', reason));
end $$;

-- P minimum wage for sick pay: group HR or the owner sets it, dated, from a month not yet closed
CREATE OR REPLACE FUNCTION public.set_min_wage(amount numeric, from_month date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare m0 date := date_trunc('month', from_month)::date; pack text := (select rule_pack from public.group_settings limit 1);
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or the owner sets this' using errcode = '42501'; end if;
  if amount is null or amount <= 0 or amount > 5000 then raise exception 'Enter the minimum gross pay for one hour, in RSD' using errcode = '22023'; end if;
  if exists (select 1 from public.payroll_closes x where x.month >= m0) then
    raise exception 'Payroll is already closed for that month. A new rate starts in a month that is still open' using errcode = '23514';
  end if;
  insert into public.rule_pack_versions (code, effective_from, rules)
  values (pack, m0, app.rules_at(m0) || jsonb_build_object('min_hourly_gross', amount))
  on conflict (code, effective_from) do update set rules = rule_pack_versions.rules || jsonb_build_object('min_hourly_gross', amount), set_at = now();
  update public.rule_pack_versions set rules = rules || jsonb_build_object('min_hourly_gross', amount), set_at = now()
   where code = pack and effective_from > m0;
  if m0 <= (now() at time zone 'Europe/Belgrade')::date then
    update public.rule_packs set rules = rules || jsonb_build_object('min_hourly_gross', amount) where code = pack;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'rule_packs', pack, 'MINIMUM WAGE SET', jsonb_build_object('amount', amount, 'from', m0));
end $$;
revoke all on function public.set_min_wage(numeric, date) from public, anon;
grant execute on function public.set_min_wage(numeric, date) to authenticated;
create or replace function public.min_wage_now() returns jsonb
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select jsonb_build_object('amount', (app.rules_at((now() at time zone 'Europe/Belgrade')::date) ->> 'min_hourly_gross')::numeric)
$$;
grant execute on function public.min_wage_now() to authenticated;

-- Q the oldest app version that works with this database; an older cached app reloads itself
create or replace function public.app_min_version() returns int language sql immutable as $$ select 36 $$;
grant execute on function public.app_min_version() to anon, authenticated;


commit;
