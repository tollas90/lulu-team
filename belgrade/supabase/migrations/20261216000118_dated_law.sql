-- Panel of 300, round 1 database H1: a rule change or a law switch made "corrections" for months already closed.
-- Law switches now have dates like the rules (a change counts from this month), and the sick pay factor and the
-- 30-day sick rule in payroll read the rules and switches in force on the day.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000118'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000118 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create table if not exists public.law_switch_history (
  key text not null,
  is_on boolean not null,
  valid_from date not null,
  set_at timestamptz not null default now(),
  primary key (key, valid_from)
);
alter table public.law_switch_history enable row level security;
alter table public.law_switch_history force row level security;
revoke all on public.law_switch_history from public, anon, authenticated;
grant select on public.law_switch_history to authenticated;
drop policy if exists everyone_reads on public.law_switch_history;
create policy everyone_reads on public.law_switch_history for select to authenticated using (true);

insert into public.law_switch_history (key, is_on, valid_from)
select key, is_on, date '2000-01-01' from public.law_switches
on conflict do nothing;

create or replace function app.track_law_switch() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare m date := case when tg_op = 'INSERT' then date '2000-01-01'
                       else date_trunc('month', now() at time zone 'Europe/Belgrade')::date end;
begin
  if tg_op = 'UPDATE' and new.is_on is not distinct from old.is_on then return null; end if;
  insert into public.law_switch_history (key, is_on, valid_from) values (new.key, new.is_on, m)
  on conflict (key, valid_from) do update set is_on = excluded.is_on, set_at = now();
  return null;
end $$;
revoke all on function app.track_law_switch() from public;
drop trigger if exists zz_law_history on public.law_switches;
create trigger zz_law_history after insert or update on public.law_switches
  for each row execute function app.track_law_switch();

-- the switch as it was on a day (on when never set, like app.law)
create or replace function app.law_at(k text, d date) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select h.is_on from public.law_switch_history h where h.key = k and h.valid_from <= d
                   order by h.valid_from desc limit 1), app.law(k))
$$;
revoke all on function app.law_at(text, date) from public, anon;
grant execute on function app.law_at(text, date) to authenticated;

CREATE OR REPLACE FUNCTION app.salary_day_factor(pid uuid, d date) RETURNS numeric
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case when q.kind in ('unpaid_leave', 'maternity') then 0
                when not app.law_at('sick31', d) or d < app.sick_chain_start(pid, d) + 30 then case when q.at_work then 1 else coalesce((app.rules_at(d) ->> 'sick_pay_pct')::numeric, 65) / 100 end
                else 0 end
    from public.requests q
    where q.person_id = pid and q.status = 'approved' and q.kind in ('sick', 'unpaid_leave', 'maternity')
      and d between q.start_date and q.end_date
    order by (q.kind = 'sick') limit 1), 1)
$$;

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

commit;
