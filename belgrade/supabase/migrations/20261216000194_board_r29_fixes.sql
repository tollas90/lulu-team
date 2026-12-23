-- Board round 29 (v115).
-- H  Leave, holiday and sick pay: a paid day is the contracted weekly hours / contracted working days of that date (was 8 h
--    with no history, and the hours of a day actually worked otherwise: a 20 h part-timer got 40 h for a week, 12 h shifts 60 h).
--    The hourly rate stays the 12-month average with premiums and overtime. Months already closed for payroll keep the old
--    pricing (in Reports and in corrections too).
-- M  A part-time contract needs its weekly hours, under 40; payroll close names part-timers without them.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000194'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000194 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('app.guard_part_time_hours()') is not null then
    raise exception 'Migration 20261216000194 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Absence pay. Rows closed before today are marked; months closed from now on are priced the new way.
alter table public.payroll_closes add column old_absence boolean not null default true;
alter table public.payroll_closes alter column old_absence set default false;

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
    where ph.day between d_from and d_to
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
         case when x.kind = 'sick' and x.day >= app.sick_chain_start(x.person_id, x.day) + 30 and app.law_at('sick31', x.day) then 0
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

-- "Public holiday not worked, hours" in the accountant's file: the same hours the pay is worked out on
select pg_temp.patch('public.payroll_extras(uuid, date)'::regprocedure,
  $a$case when t.wh > 0 then t.wh / greatest(cardinality(t.wdays), 1)
                                         else coalesce((app.rules_at(m0) ->> 'week_hours')::numeric, 40) / 5 end$a$,
  $b$coalesce(t.wh, (app.rules_at(m0) ->> 'week_hours')::numeric, 40) / greatest(cardinality(t.wdays), 1)$b$);

-- =============================================================================================================================
-- Part time needs hours. Only a new or changed contract is checked, so other edits of an older record still save.
create function app.guard_part_time_hours() returns trigger
language plpgsql set search_path = public, pg_temp as $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.contract_type = 'part_time' and coalesce(new.week_hours, 40) >= 40 then
    if tg_op = 'INSERT' then
      raise exception 'A part-time contract needs its hours a week, under 40' using errcode = '23514';
    elsif old.contract_type is distinct from new.contract_type or old.week_hours is distinct from new.week_hours then
      raise exception 'A part-time contract needs its hours a week, under 40' using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
revoke all on function app.guard_part_time_hours() from public, anon;
create trigger guard_part_time_hours before insert or update of contract_type, week_hours on public.people
  for each row execute function app.guard_part_time_hours();

select pg_temp.patch('app.payroll_warnings(uuid, date)'::regprocedure,
  $a$return jsonb_build_object('pending', pend, 'below_min', low, 'contract_ended', ended);$a$,
  $b$return jsonb_build_object('pending', pend, 'below_min', low, 'contract_ended', ended, 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));$b$);

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 115 $$;

commit;
