-- Five boards, round 64: the contract type is dated like the hours; annual leave inside maternity leave is given back; a loan is not
-- "extended" to days it already has; whoever reads an audit also reads who did it. No existing row is changed.
begin;
-- 1. The contract type is dated like the hours and working days
alter table public.contract_terms add column if not exists contract_type text;
create or replace function app.ct_on(pid uuid, d date, cur text) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select coalesce((select t.contract_type from public.contract_terms t where t.person_id = pid and t.valid_until >= d and t.contract_type is not null order by t.valid_until limit 1), cur)
$function$;
-- the first day of employment: the start date, or the day after casual, student or second-job work became employment
create or replace function app.employed_from(pid uuid, started date) returns date language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select greatest(started, (select max(t.valid_until) + 1 from public.contract_terms t where t.person_id = pid and t.contract_type in ('temporary', 'student', 'supplementary')))
$function$;
revoke execute on function app.ct_on(uuid, date, text), app.employed_from(uuid, date) from public, anon;
grant execute on function app.ct_on(uuid, date, text), app.employed_from(uuid, date) to authenticated;
CREATE OR REPLACE FUNCTION app.track_contract_terms()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare f date := coalesce(nullif(current_setting('app.terms_from', true), '')::date, (now() at time zone 'Europe/Belgrade')::date);
        wh numeric; wd smallint[]; ct text;
begin
  if new.week_hours is not distinct from old.week_hours and new.work_days is not distinct from old.work_days
     and new.contract_type is not distinct from old.contract_type then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  -- not started before the change: nothing earlier to keep
  if old.start_date is not null and old.start_date >= f then return new; end if;
  wh := app.wh_on(old.id, f - 1, old.week_hours);
  wd := app.wd_on(old.id, f - 1, old.work_days);
  ct := app.ct_on(old.id, f - 1, old.contract_type);
  -- the new terms replace any saved history from the change on
  delete from public.contract_terms t where t.person_id = old.id and t.valid_until >= f - 1;
  insert into public.contract_terms (person_id, valid_until, week_hours, work_days, contract_type, changed_by, reason)
  values (old.id, f - 1, wh, wd, ct, app.me(), nullif(current_setting('app.terms_reason', true), ''));
  return new;
end $function$;
create or replace trigger zz_contract_terms after update of week_hours, work_days, contract_type on public.people for each row execute function app.track_contract_terms();
create or replace function public.set_contract(pid uuid, p_contract text, p_contract_end date, p_week_hours numeric, p_work_days smallint[], p_from date) returns jsonb language plpgsql set search_path to 'public', 'pg_temp' as $function$
declare rid uuid; closed date;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  if p_from > (now() at time zone 'Europe/Belgrade')::date + 366 then raise exception 'Choose a start date within a year' using errcode = '22023'; end if;
  if p_work_days is not null and cardinality(p_work_days) = 0 then raise exception 'Tick at least one working day' using errcode = '22023'; end if;
  if p_contract in ('fixed_term', 'temporary') and p_contract_end is null then raise exception 'A fixed-term or temporary contract needs the date it ends' using errcode = '23514'; end if;
  rid := coalesce(app.home_on(pid, p_from), (select p.restaurant_id from public.people p where p.id = pid));
  select max(c.month) into closed from public.payroll_closes c where c.restaurant_id = rid and c.month >= date_trunc('month', p_from)::date;
  if closed is not null then
    raise exception 'Payroll for % is already closed. The change can start from %', to_char(closed, 'MM.YYYY'),
      to_char((closed + interval '1 month')::date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  perform set_config('app.terms_from', p_from::text, true);
  update public.people set contract_type = p_contract, contract_end = p_contract_end, week_hours = p_week_hours, work_days = coalesce(p_work_days, work_days),
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end
   where id = pid;
  if not found then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  perform set_config('app.terms_from', '', true);
  return jsonb_build_object('person_id', pid, 'from', p_from);
end $function$;
revoke execute on function public.set_contract(uuid, text, date, numeric, smallint[], date) from public, anon;
grant execute on function public.set_contract(uuid, text, date, numeric, smallint[], date) to authenticated;
CREATE OR REPLACE FUNCTION app.holiday_paid(pid uuid, d date, ct text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- Temporary and occasional work, student cooperative and a second job are not employment (Labour Law, Art. 197-202): no pay for a
  -- public holiday not worked. From December 2026; a closed month keeps the contract it was closed with. The accountant confirms.
  select d < date '2026-12-01' or coalesce((
    select j ->> 'contract_type' from public.payroll_snapshots s, jsonb_array_elements(s.rows_json) j
     where s.restaurant_id = app.home_on(pid, d) and s.month = date_trunc('month', d)::date and j ->> 'person_id' = pid::text limit 1), app.ct_on(pid, d, ct), '')
    not in ('temporary', 'student', 'supplementary')
$function$;
CREATE OR REPLACE FUNCTION app.leave_base(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (
    select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(app.employed_from(p.id, p.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.contract_type in ('temporary', 'student', 'supplementary') then 0
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(app.annual_leave_days(p.id, q.start_date, q.end_date, yr))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
             and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)), 0)
  from p
$function$;
CREATE OR REPLACE FUNCTION app.leave_entitlement(pid uuid, yr integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (
    select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20) as full_days,
           greatest(coalesce(app.employed_from(p.id, p.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid)
  select case
           when p.contract_type in ('temporary', 'student', 'supplementary') then 0
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
  from p
$function$;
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
  if p.contract_type in ('temporary', 'student', 'supplementary') then return 0; end if;
  c_prev := app.carry_in(pid, yr - 1);
  base := app.leave_base(pid, yr - 1);
  select coalesce(sum(app.annual_leave_days(pid, q.start_date, least(q.end_date, app.carry_until(pid, yr - 1)), yr - 1)), 0) into used_h1
    from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
     and q.start_date <= app.carry_until(pid, yr - 1) and q.end_date >= make_date(yr - 1, 1, 1);
  full_days := coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20);
  if app.carry_until(pid, yr) = make_date(yr, 12, 31) then
    return greatest(0, base + case when exists (select 1 from public.requests q where q.person_id = pid and q.kind = 'maternity'
             and q.status = 'approved' and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date >= make_date(yr - 1, 1, 1))
           then c_prev else least(c_prev, used_h1) end);
  end if;
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));
end $function$;
-- 2. Annual leave inside maternity leave is given back, as it is for sickness
CREATE OR REPLACE FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  d as (
    select d::date as day, date_trunc('week', d)::date as wk, cardinality(coalesce(app.wd_on(pid, d::date, p.wd), p.wd)) as nwd
    from p cross join generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
    where extract(isodow from d)::smallint = any (coalesce(app.wd_on(pid, d::date, p.wd), p.wd))
      and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = d::date)
      and not exists (select 1 from public.requests s where s.person_id = pid and s.kind in ('sick', 'maternity') and s.status = 'approved'
                        and d::date between s.start_date and s.end_date)
  )
  select coalesce(sum(least(5, round(n * 5.0 / greatest(1, w.nwd)))), 0)::int
  from (select wk, count(*) as n, max(nwd) as nwd from d group by wk) w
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
           least(coalesce(q.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t,
           (select r.country from public.restaurants r where r.id = q.restaurant_id) as country,
           app.carry_until(q.id, yr) as until
      from ids join public.people q on q.id = ids.pid cross join sees
     where auth.uid() is null or q.id = sees.me or q.restaurant_id = any (sees.rids)),
  d as (
    select q.id as req, p.id as pid, g::date as day, date_trunc('week', g)::date as wk,
           coalesce((select t.work_days from public.contract_terms t where t.person_id = p.id and t.valid_until >= g::date order by t.valid_until limit 1), p.wd) as wdays
      from p join public.requests q on q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
                                   and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)
      cross join lateral generate_series(greatest(q.start_date, make_date(yr, 1, 1)), least(q.end_date, make_date(yr, 12, 31)), interval '1 day') g),
  w as (
    select d.req, d.pid, d.wk, count(*) as n, max(cardinality(d.wdays)) as nwd,
           count(*) filter (where d.day <= p.until) as n1, max(cardinality(d.wdays)) filter (where d.day <= p.until) as nwd1
      from d join p on p.id = d.pid
     where extract(isodow from d.day)::smallint = any (d.wdays)
       and not exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d.day)
       and not exists (select 1 from public.requests s where s.person_id = d.pid and s.kind in ('sick', 'maternity') and s.status = 'approved' and d.day between s.start_date and s.end_date)
     group by d.req, d.pid, d.wk),
  used as (
    select w.pid, sum(least(5, round(w.n * 5.0 / greatest(1, w.nwd)))) as all_,
           coalesce(sum(least(5, round(w.n1 * 5.0 / greatest(1, w.nwd1)))) filter (where w.n1 > 0), 0) as h1
      from w group by w.pid),
  c as (
    select p.id, coalesce(b.carry_days, case when yr <= 2027 or p.start_date >= make_date(yr, 1, 1) or p.contract_type in ('temporary', 'student', 'supplementary') then 0
                                             else app.carry_in(p.id, yr) end) as carry
      from p left join public.leave_balances b on b.person_id = p.id and b.year = yr)
  select ids.pid,
         case when p.id is null then null else
           (case when p.contract_type in ('temporary', 'student', 'supplementary') or p.t < p.f then 0
                 when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
                 else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12) end
            - coalesce(u.all_, 0))
           + case when (now() at time zone 'Europe/Belgrade')::date <= p.until then c.carry else least(c.carry, coalesce(u.h1, 0)) end
         end
    from ids left join p on p.id = ids.pid left join used u on u.pid = ids.pid left join c on c.id = ids.pid
$function$;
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
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where p.id in (select id from home) and app.home_on(p.id, dd::date) = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and (q.kind = 'maternity' or not app.salary_ended(q.person_id, dd::date))
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(app.wd_on(p.id, dd::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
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
     and not (q.kind in ('annual_leave', 'paid_leave') and exists (select 1 from public.requests s where s.person_id = q.person_id and s.status = 'approved'
                and s.kind in ('sick', 'maternity') and g::date between s.start_date and s.end_date))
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
-- the payroll page says when a contract type changed inside the month
CREATE OR REPLACE FUNCTION app.payroll_warnings(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb; base jsonb;
begin
  j := app.rules_at(m1);
  -- the month is worked out once and used by every list below (round 43)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', x.person_id, 'full_name', x.full_name, 'hourly_rate', x.hourly_rate, 'monthly_gross', x.monthly_gross)), '[]'::jsonb) into base from app.payroll_month_live(rid, m0) x;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric));
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name), '[]'::jsonb) into ended
    from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('salaried_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.n) order by y.full_name), '[]'::jsonb) from (
      select x.person_id, x.full_name, count(distinct d.day) as n
        from (select distinct b.person_id, b.full_name from jsonb_to_recordset(base) as b(person_id uuid, full_name text, monthly_gross numeric) where b.monthly_gross is not null) x
        join lateral (select s.work_date as day from public.shifts s where s.person_id = x.person_id and s.kind = 'work' and s.work_date between m0 and m1
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
-- 3. A loan is not "extended" to days it already has
CREATE OR REPLACE FUNCTION public.lend_more(p_id uuid, p_from date, p_until date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare ra public.role_assignments; t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  select * into ra from public.role_assignments where id = p_id for update;
  if ra.id is null or ra.role <> 'staff' or not (app.can_lend(ra.person_id, ra.role, ra.restaurant_id, p_from, p_until) or app.can_grant(ra.person_id, ra.role, ra.restaurant_id)) then
    raise exception 'Only the GM of their restaurant or group HR can lend them' using errcode = '42501';
  end if;
  if p_from is null or p_until is null or p_until < p_from or p_from < t then raise exception 'Pick a first and a last day from today on' using errcode = '22023'; end if;
  if ra.valid_until is null then raise exception 'They already work there without an end date' using errcode = '23514'; end if;
  if coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) @> daterange(p_from, p_until, '[]') then
    raise exception 'They already work there on these days. To make the loan shorter, remove it first, then add the new dates' using errcode = '23514';
  end if;
  update public.role_assignments x
     set days = coalesce(x.days, datemultirange(daterange(x.valid_from, x.valid_until, '[]'))) + datemultirange(daterange(p_from, p_until, '[]')),
         valid_from = case when x.valid_from is null then null else least(x.valid_from, p_from) end, valid_until = greatest(x.valid_until, p_until)
   where x.id = p_id;
end $function$;
-- 4. Whoever can read an audit also reads the names of its auditor and of who fixed and verified its actions
create or replace function app.full_names(ids uuid[]) returns table(id uuid, full_name text) language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select p.id, p.full_name from public.people p where p.id = any (ids)
$function$;
create or replace function public.audit_names(p_rid uuid) returns table(id uuid, full_name text) language sql stable set search_path to 'public', 'pg_temp' as $function$
  select n.id, n.full_name from app.full_names(array(
    select e.filled_by from public.form_entries e where e.restaurant_id = p_rid and e.kind = 'audit' and e.filled_by is not null
    union select u from public.audit_fixes f cross join lateral unnest(array[f.fixed_by, f.verified_by]) u where f.restaurant_id = p_rid and u is not null)) n
$function$;
revoke execute on function app.full_names(uuid[]), public.audit_names(uuid) from public, anon;
grant execute on function app.full_names(uuid[]), public.audit_names(uuid) to authenticated;
commit;
