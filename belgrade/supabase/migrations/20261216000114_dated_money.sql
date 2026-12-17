-- Hardest review, package 2b: dated money.
-- 1 Pay rules have dates: a change applies from the month it is made in; earlier months keep the rules they had.
-- 2 Where a person belongs has dates: a move costs days before it to the old restaurant and employer, days after to the new.
-- 3 Corrections after a close are a ledger: every earlier closed month (6 back) is compared, each correction is reported
--   once, frozen in the file of the month that reported it, with the employer, so each company's file carries only its own.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000114'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000114 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 dated rules
create table if not exists public.rule_pack_versions (
  code text not null references public.rule_packs(code),
  effective_from date not null,
  rules jsonb not null,
  set_at timestamptz not null default now(),
  primary key (code, effective_from)
);
alter table public.rule_pack_versions enable row level security;
alter table public.rule_pack_versions force row level security;
revoke all on public.rule_pack_versions from anon, authenticated;
grant select on public.rule_pack_versions to authenticated;
drop policy if exists rule_pack_versions_sel on public.rule_pack_versions;
create policy rule_pack_versions_sel on public.rule_pack_versions for select to authenticated using (true);
insert into public.rule_pack_versions (code, effective_from, rules)
select code, date '2000-01-01', rules from public.rule_packs on conflict do nothing;

create or replace function app.rule_pack_version() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := case when tg_op = 'INSERT' then date '2000-01-01' else date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date end;
begin
  insert into public.rule_pack_versions (code, effective_from, rules) values (new.code, d, new.rules)
  on conflict (code, effective_from) do update set rules = excluded.rules, set_at = now();
  return null;
end $$;
drop trigger if exists rule_pack_version on public.rule_packs;
create trigger rule_pack_version after insert or update of rules on public.rule_packs
  for each row execute function app.rule_pack_version();

create or replace function app.rules_at(d date) returns jsonb
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select v.rules from public.group_settings g join public.rule_pack_versions v on v.code = g.rule_pack
                    where v.effective_from <= d order by v.effective_from desc limit 1), app.rules(null))
$$;

-- a rule change recalculates stored hours from this month on only; earlier months keep theirs
create or replace function app.recalc_rules_change() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  perform app.recalc_hours(null, date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date, null);
  return null;
end $$;
drop trigger if exists recalc_hours on public.rule_packs;
create trigger recalc_hours after update of rules on public.rule_packs for each row
  when (old.rules -> 'night_start' is distinct from new.rules -> 'night_start' or old.rules -> 'night_end' is distinct from new.rules -> 'night_end')
  execute function app.recalc_rules_change();

-- 2 dated homes
create table if not exists public.person_homes (
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id),
  employer_id uuid,
  valid_from date not null,
  valid_to date,
  primary key (person_id, valid_from),
  check (valid_to is null or valid_to >= valid_from)
);
create index if not exists person_homes_rid on public.person_homes (restaurant_id, valid_from);
alter table public.person_homes enable row level security;
alter table public.person_homes force row level security;
revoke all on public.person_homes from anon, authenticated;
insert into public.person_homes (person_id, restaurant_id, employer_id, valid_from)
select id, restaurant_id, employer_id, date '2000-01-01' from public.people where restaurant_id is not null
on conflict do nothing;

create or replace function app.track_home() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := coalesce(nullif(current_setting('app.move_date', true), '')::date, (now() at time zone 'Europe/Belgrade')::date);
begin
  if new.restaurant_id is null then return null; end if;
  if tg_op = 'INSERT' then
    insert into public.person_homes (person_id, restaurant_id, employer_id, valid_from)
    values (new.id, new.restaurant_id, new.employer_id, date '2000-01-01') on conflict do nothing;
    return null;
  end if;
  delete from public.person_homes where person_id = new.id and valid_from >= d;
  update public.person_homes set valid_to = d - 1 where person_id = new.id and (valid_to is null or valid_to >= d);
  insert into public.person_homes (person_id, restaurant_id, employer_id, valid_from) values (new.id, new.restaurant_id, new.employer_id, d);
  return null;
end $$;
drop trigger if exists track_home on public.people;
create trigger track_home after insert or update of restaurant_id, employer_id on public.people
  for each row when (pg_trigger_depth() < 2) execute function app.track_home();
drop trigger if exists track_home_upd on public.people;

create or replace function app.home_on(pid uuid, d date) returns uuid
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select h.restaurant_id from public.person_homes h where h.person_id = pid and h.valid_from <= d
                    and (h.valid_to is null or h.valid_to >= d) order by h.valid_from desc limit 1),
                  (select p.restaurant_id from public.people p where p.id = pid))
$$;

CREATE OR REPLACE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p record;
begin
  select * into p from public.people where id = pid for update;
  if p is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if pid = app.me() then raise exception 'You cannot transfer yourself' using errcode = '42501'; end if;
  if not (app.is_group_hr() or (app.can(p.restaurant_id, 'hr_records', 2) and app.can(new_rid, 'hr_records', 2))) then
    raise exception 'HR of both restaurants, or group HR, makes a transfer' using errcode = '42501';
  end if;
  if not app.outranks(pid, p.restaurant_id) then
    raise exception 'You cannot transfer someone at your level or above' using errcode = '42501';
  end if;
  if coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Move people on the day itself or a day already past. Put a reminder for a later date' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (p.restaurant_id, new_rid)
               and c.month >= date_trunc('month', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date))::date) then
    raise exception 'Payroll is already closed for that month. Choose a date in a month that is still open' using errcode = '23514';
  end if;
  if (select company_id from public.restaurants where id = new_rid) is distinct from p.employer_id
     or coalesce(new_employer, p.employer_id) is distinct from p.employer_id then
    raise exception 'A move to another company is a leave and a new start: put a last day here, then add them as a new starter at the new company' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  perform set_config('app.move_date', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date)::text, true);
  update public.people set restaurant_id = new_rid, department_id = new_dep, shift_lead = false,
         employer_id = coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id)
   where id = pid;
  perform set_config('app.linking', 'off', true);
  perform set_config('app.move_date', '', true);
  -- access in the old restaurant ends the day before; team access moves with the person
  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id;
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $$;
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
           app.seniority(pp.start_date, w.work_date, j) as sen,
           app.seniority(pp.start_date, w.work_date, j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h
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
                   * (coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100 + case when r2.mg_d is not null then 1 else 0 end))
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
           sum(x.monthly_gross * app.seniority(pp.start_date, dd::date, j) * app.salary_day_factor(pp.id, dd::date)) / extract(day from m1) as c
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
           case when q.kind = 'sick' and app.law('sick31') and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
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
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p
    where p.id in (select id from home) and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, coalesce((select ph.employer_id from public.person_homes ph where ph.person_id = p.id and ph.restaurant_id = rid and ph.valid_from <= m1 order by ph.valid_from desc limit 1), p.employer_id) as employer_id
    from public.people p where p.id in (select h.person_id from hrs h) and not p.agency
  ),
  acost as (
    select ac.person_id, sum(ac.cost) as c from app.absence_cost(array[rid], m0, m1) ac group by 1
  )
  select who.id, who.full_name, who.employment_type, who.start_date,
         greatest(0, coalesce(extract(year from age(m1, who.start_date)), 0))::int,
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
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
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
           -- salaried part-timer above the contract, below full time: hourly equivalent + overtime premium
           + coalesce(sum(case when not r.agency and r.monthly_gross is not null and r.cw is not null and r.cw > 0
                                    and r.cw < coalesce((r.j ->> 'week_hours')::numeric, 40) and r.restaurant_id = r.home then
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
CREATE OR REPLACE FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with req as (
    select q.restaurant_id, q.person_id, q.kind::text as kind, q.at_work, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick') and not p.agency
      and q.restaurant_id = any (rids) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
  ),
  hol as (
    select p.restaurant_id, p.id as person_id, 'holiday'::text as kind, false as at_work, ph.day as ref, ph.day, p.start_date as p_start,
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
  refs as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country from x),
  av as (
    select refs.person_id, refs.ref, refs.country, avgd.h, y.w12, y.p12
    from refs
    left join lateral (
      select nullif(sum(h3.hours), 0)
             / nullif((select count(*) from generate_series(greatest(refs.ref - 91, coalesce(refs.p_start, refs.ref - 91)), refs.ref - 1, interval '1 day') g
                       where extract(isodow from g)::smallint = any (refs.wd)
                         and not exists (select 1 from public.public_holidays ph2 where ph2.country = refs.country and ph2.day = g::date)), 0) as h
      from public.hours_detail h3
      where h3.person_id = refs.person_id and h3.confirmed_by is not null and h3.work_date between refs.ref - 91 and refs.ref - 1) avgd on true
    -- the last 12 months: paid hours a working day including night and holiday premiums (w12), and the premiums alone (p12)
    left join lateral (
      select sum(h4.hours + h4.night_hours * coalesce((app.rules(null) ->> 'night_premium_pct')::numeric, 26) / 100
                          + h4.holiday_hours * coalesce((app.rules(null) ->> 'holiday_premium_pct')::numeric, 110) / 100) / nd.n as w12,
             sum(h4.night_hours * coalesce((app.rules(null) ->> 'night_premium_pct')::numeric, 26) / 100
               + h4.holiday_hours * coalesce((app.rules(null) ->> 'holiday_premium_pct')::numeric, 110) / 100) / nd.n as p12
      from public.hours_detail h4
      cross join lateral (select nullif(count(*), 0) as n from generate_series(greatest(refs.ref - 365, coalesce(refs.p_start, refs.ref - 365)), refs.ref - 1, interval '1 day') g
                           where extract(isodow from g)::smallint = any (refs.wd)
                             and not exists (select 1 from public.public_holidays ph3 where ph3.country = refs.country and ph3.day = g::date)) nd
      where h4.person_id = refs.person_id and h4.confirmed_by is not null and h4.work_date between refs.ref - 365 and refs.ref - 1
      group by nd.n) y on true
  )
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' then
                case when x.day < app.sick_chain_start(x.person_id, x.day) + 30
                     then case when x.at_work then 1 else coalesce((app.rules(x.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 end else 0 end
              else 1 end
         -- hourly: the higher of the usual hours at the base rate and the 12-month average with premiums;
         -- salaried: the salary already runs on these days, so only the average premiums are added
         * case when pr.monthly_gross is null then greatest(coalesce(avgd.h, 8), coalesce(avgd.w12, 0)) * pr.hourly_rate
                else coalesce(avgd.p12, 0) * coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((app.rules(x.restaurant_id) ->> 'salaried_month_hours')::numeric, 173.33)) end
         * app.seniority(x.p_start, x.day, app.rules(x.restaurant_id))
  from x
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$$;

create table if not exists public.payroll_adjustments_sent (
  restaurant_id uuid not null references public.restaurants(id),
  for_month date not null,
  reported_in date not null,
  person_id uuid not null,
  full_name text,
  employer_id uuid,
  hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric,
  leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer,
  cost numeric,
  made_at timestamptz not null default now(),
  primary key (restaurant_id, for_month, reported_in, person_id)
);
alter table public.payroll_adjustments_sent enable row level security;
alter table public.payroll_adjustments_sent force row level security;
revoke all on public.payroll_adjustments_sent from anon, authenticated;

-- live corrections for an open month: each earlier closed month (6 back) live, minus its snapshot, minus what was already reported
create or replace function app.payroll_adj_calc(rid uuid, p_month date)
    returns table (person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric,
                   overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
    language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
declare m0 date := date_trunc('month', p_month)::date; c record;
begin
  for c in select s.month, s.rows_json from public.payroll_snapshots s
            where s.restaurant_id = rid and s.month < m0 and s.month >= (m0 - interval '6 months')::date order by s.month loop
    return query
    with o as (select * from jsonb_populate_recordset(null::app.payroll_row, c.rows_json)),
         n as (select * from app.payroll_month_live(rid, c.month)),
         sent as (select x.person_id, sum(x.hours) hours, sum(x.night_hours) night_hours, sum(x.holiday_hours) holiday_hours,
                         sum(x.overtime_hours) overtime_hours, sum(x.leave_days)::int leave_days, sum(x.paid_leave_days)::int paid_leave_days,
                         sum(x.sick_days)::int sick_days, sum(x.unpaid_days)::int unpaid_days, sum(x.cost) cost
                  from public.payroll_adjustments_sent x where x.restaurant_id = rid and x.for_month = c.month and x.reported_in < m0
                  group by x.person_id),
         d as (
           select coalesce(n.person_id, o.person_id) as pid, coalesce(n.full_name, o.full_name) as nm, coalesce(n.employer_id, o.employer_id) as emp,
                  coalesce(n.hours, 0) - coalesce(o.hours, 0) - coalesce(s.hours, 0) as h,
                  coalesce(n.night_hours, 0) - coalesce(o.night_hours, 0) - coalesce(s.night_hours, 0) as nh,
                  coalesce(n.holiday_hours, 0) - coalesce(o.holiday_hours, 0) - coalesce(s.holiday_hours, 0) as hh,
                  coalesce(n.overtime_hours, 0) - coalesce(o.overtime_hours, 0) - coalesce(s.overtime_hours, 0) as oh,
                  coalesce(n.leave_days, 0) - coalesce(o.leave_days, 0) - coalesce(s.leave_days, 0) as ld,
                  coalesce(n.paid_leave_days, 0) - coalesce(o.paid_leave_days, 0) - coalesce(s.paid_leave_days, 0) as pd,
                  coalesce(n.sick_days, 0) - coalesce(o.sick_days, 0) - coalesce(s.sick_days, 0) as sd,
                  coalesce(n.unpaid_days, 0) - coalesce(o.unpaid_days, 0) - coalesce(s.unpaid_days, 0) as ud,
                  round(coalesce(n.cost, 0) - coalesce(o.cost, 0) - coalesce(s.cost, 0), 2) as co
           from n full join o on o.person_id = n.person_id
           left join sent s on s.person_id = coalesce(n.person_id, o.person_id))
    select d.pid, d.nm, d.emp, c.month, d.h, d.nh, d.hh, d.oh, d.ld, d.pd, d.sd, d.ud, d.co
    from d where d.h <> 0 or d.nh <> 0 or d.hh <> 0 or d.oh <> 0 or d.ld <> 0 or d.pd <> 0 or d.sd <> 0 or d.ud <> 0 or d.co <> 0;
  end loop;
end $$;
revoke all on function app.payroll_adj_calc(uuid, date) from public, anon, authenticated;

drop function if exists public.payroll_adjustments(uuid, date);
create function public.payroll_adjustments(rid uuid, month date)
    returns table (person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric,
                   overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
    language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
declare m0 date := date_trunc('month', payroll_adjustments.month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  -- a closed month shows the corrections it was sent with, frozen
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0) then
    return query select x.person_id, x.full_name, x.employer_id, x.for_month, x.hours, x.night_hours, x.holiday_hours, x.overtime_hours,
                        x.leave_days, x.paid_leave_days, x.sick_days, x.unpaid_days, x.cost
                 from public.payroll_adjustments_sent x where x.restaurant_id = rid and x.reported_in = m0 order by x.for_month, x.full_name;
    return;
  end if;
  return query select * from app.payroll_adj_calc(rid, m0) a order by a.for_month, a.full_name;
end $$;
revoke all on function public.payroll_adjustments(uuid, date) from public, anon;
grant execute on function public.payroll_adjustments(uuid, date) to authenticated;

CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if m1 >= (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'The month has not ended yet' using errcode = '23514';
  end if;
  -- a week that runs into next month and has not ended yet cannot lock; its days in this month must be clean instead
  select min(w::date) into not_ended from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where w::date + 6 >= (now() at time zone 'Europe/Belgrade')::date
     and not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and (exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and not coalesce(h.no_show, false)
                   and h.work_date between greatest(w::date, m0) and m1)
          or exists (select 1 from public.clock_entries c where c.restaurant_id = rid and c.out_at is null
                   and c.work_date between greatest(w::date, m0) and m1));
  if not_ended is not null then
    raise exception 'The week of % has not ended yet and has hours to confirm or someone clocked in on days in this month. Sort them on End of day first',
      to_char(not_ended, 'DD.MM.') using errcode = '23514';
  end if;
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and w::date + 6 < (now() at time zone 'Europe/Belgrade')::date
     and exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if open_weeks > 0 then
    raise exception '% week(s) with hours in this month still have hours to confirm or someone clocked in. Sort them on End of day first', open_weeks using errcode = '23514';
  end if;
  -- hours this restaurant's people worked elsewhere count too: those weeks must be locked as well
  select count(*) into open_weeks from (
    select distinct h.restaurant_id, h.work_date - (extract(isodow from h.work_date)::int - 1) as wk
    from public.hours h join public.people p on p.id = h.person_id
    where p.restaurant_id = rid and h.restaurant_id <> rid and h.work_date between m0 and (m0 + interval '1 month - 1 day')::date) x
   where not exists (select 1 from public.rota_weeks w where w.restaurant_id = x.restaurant_id and w.week_start = x.wk and w.status = 'locked');
  if open_weeks > 0 then
    raise exception '% week(s) where your people covered at another restaurant are not locked yet. Ask that restaurant to lock them first', open_weeks using errcode = '23514';
  end if;
  -- the corrections this month's file carries are frozen with it
  insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, full_name, employer_id, hours, night_hours,
         holiday_hours, overtime_hours, leave_days, paid_leave_days, sick_days, unpaid_days, cost)
  select rid, a.for_month, m0, a.person_id, a.full_name, a.employer_id, a.hours, a.night_hours, a.holiday_hours, a.overtime_hours,
         a.leave_days, a.paid_leave_days, a.sick_days, a.unpaid_days, a.cost
  from app.payroll_adj_calc(rid, m0) a
  on conflict do nothing;
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  -- the figures as they are now: what the closed month shows and exports from now on
  insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select rid, m0, coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) from app.payroll_month_live(rid, m0) x
  on conflict (restaurant_id, month) do nothing;
  return jsonb_build_object('restaurant_id', rid, 'month', m0);
end $$;

commit;
