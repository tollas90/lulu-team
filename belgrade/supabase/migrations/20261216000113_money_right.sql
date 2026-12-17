-- Hardest review, package 2a: money right.
-- 1 A pay item approved after its month was closed moves to the first open month (it no longer changes a sent file).
-- 2 Agency and student-service staff are not in our payroll file; in labour they cost their rate with no employer contribution.
-- 3 Salaried part-timers are paid for hours above their contract (hourly equivalent + overtime premium); the rota blocks it.
-- 4 Leave, holiday and sick pay: the higher of the 12-month average (with night and holiday premiums) and the base.
-- 5 Deductions: a third of net pay (70% of gross as a safe stand-in), not a third of gross.
-- 6 "Other labour costs" per restaurant and month (meal, transport, regres, agency invoices), spread over the days in labour %.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000113'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000113 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION app.guard_pay_changes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    -- approved after its month was closed: it goes into the first open month, so the sent file stays as it was
    declare first_open date := date_trunc('month', new.effective_date)::date; moved boolean := false;
    begin
      while exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                     where c.restaurant_id = p.restaurant_id and c.month = first_open) loop
        first_open := (first_open + interval '1 month')::date; moved := true;
      end loop;
      if moved then
        new.note := trim(coalesce(new.note, '') || ' (moved from ' || to_char(new.effective_date, 'MM.YYYY') || ': that payroll was already closed)');
        new.effective_date := first_open;
      end if;
    end;
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $$;
CREATE OR REPLACE FUNCTION app.payroll_month_live(rid uuid, month date) RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  return query
  with home as (select p.id from public.people p where p.restaurant_id = rid and not p.agency),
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
    where w.work_date between m0 and m1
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
    where pp.restaurant_id = rid and not pp.agency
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
    where w.work_date between m0 and m1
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
    where p.restaurant_id = rid and not p.agency and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
    from public.people p
    where p.restaurant_id = rid and not p.agency and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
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

-- other labour costs: one figure per restaurant and month, spread evenly over the month's days
create table if not exists public.other_labour_costs (
  restaurant_id uuid not null references public.restaurants(id),
  month date not null check (month = date_trunc('month', month)::date),
  amount numeric(14,2) not null check (amount >= 0),
  note text check (note is null or length(note) <= 300),
  set_by uuid references public.people(id),
  set_at timestamptz not null default now(),
  primary key (restaurant_id, month)
);
alter table public.other_labour_costs enable row level security;
alter table public.other_labour_costs force row level security;
revoke all on public.other_labour_costs from anon, authenticated;
grant select on public.other_labour_costs to authenticated;
drop policy if exists other_labour_costs_sel on public.other_labour_costs;
create policy other_labour_costs_sel on public.other_labour_costs for select to authenticated
  using (app.can(restaurant_id, 'payroll', 1) or app.can(restaurant_id, 'labour', 1));
drop trigger if exists audit on public.other_labour_costs;
create trigger audit after insert or update or delete on public.other_labour_costs for each row execute function app.audit();

create or replace function public.set_other_labour_cost(rid uuid, p_month date, p_amount numeric, p_note text)
returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not app.can(rid, 'payroll', 2) and not app.is_owner() then
    raise exception 'Only HR or the owner sets other labour costs' using errcode = '42501';
  end if;
  if p_amount is null or p_amount < 0 then raise exception 'Enter an amount of 0 or more' using errcode = '22023'; end if;
  insert into public.other_labour_costs (restaurant_id, month, amount, note, set_by)
  values (rid, date_trunc('month', p_month)::date, round(p_amount, 2), nullif(trim(p_note), ''), app.me())
  on conflict (restaurant_id, month) do update set amount = excluded.amount, note = excluded.note, set_by = excluded.set_by, set_at = now();
end $$;
revoke all on function public.set_other_labour_cost(uuid, date, numeric, text) from public, anon;
grant execute on function public.set_other_labour_cost(uuid, date, numeric, text) to authenticated;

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
    select hd.*, (select j from rl) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3 join public.people p3 on p3.id = h3.person_id
                           where p3.restaurant_id = any (rids) and h3.restaurant_id <> p3.restaurant_id
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.restaurant_id as home, pr.hourly_rate, pr.monthly_gross, p.agency, p.week_hours as cw,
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
    select p.restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, (select j from rl)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.restaurant_id = any (rids) and not p.agency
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
    join public.people p on p.restaurant_id = rr.id and not p.agency and (p.start_date is null or p.start_date <= ph.day)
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
CREATE OR REPLACE FUNCTION app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare pay numeric; hr numeric; mg numeric; avg3 numeric; per_month numeric; months int; worst numeric; m0 date := date_trunc('month', p_eff)::date;
begin
  if p_kind not in ('advance', 'loan', 'deduction') then return; end if;
  select x.monthly_gross, x.hourly_rate into mg, hr from app.rate_on(p_person, p_eff) x;
  -- hourly staff: their average pay of the last 3 full months (confirmed hours x rate), else a full-time month
  if mg is null and hr is not null then
    select sum(h.hours) * hr / 3 into avg3 from public.hours_detail h
     where h.person_id = p_person and h.confirmed_by is not null
       and h.work_date >= (date_trunc('month', p_eff) - interval '3 months')::date and h.work_date < date_trunc('month', p_eff)::date;
  end if;
  pay := coalesce(mg, nullif(avg3, 0), hr * coalesce((app.rules(rid) ->> 'salaried_month_hours')::numeric, 173.33));
  if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
  per_month := least(p_amount, coalesce(p_inst, p_amount));
  months := greatest(1, ceil(p_amount / per_month)::int);
  if p_kind = 'deduction' and app.law('disc20') and (per_month > pay * 0.2 or months > 3) then
    if p_numbers then
      raise exception 'A disciplinary deduction is at most 20%% of base pay (% RSD a month) for up to 3 months', round(pay * 0.2) using errcode = '23514';
    end if;
    raise exception 'A disciplinary deduction is at most 20%% of base pay for up to 3 months' using errcode = '23514';
  end if;
  select max(per_month + coalesce((
           select sum(least(c.amount, coalesce(c.monthly_installment, c.amount))) from public.pay_changes c
            where c.person_id = p_person and c.id is distinct from p_excl and c.status in ('pending', 'approved')
              and c.kind in ('advance', 'loan', 'deduction', 'fine')
              and date_trunc('month', c.effective_date) <= m
              and date_trunc('month', c.effective_date) + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
    into worst
    from generate_series(m0, m0 + ((months - 1) * interval '1 month'), interval '1 month') m;
  -- a third of net pay; net is about 70% of gross after the employee's contributions and tax
  if worst > pay * 0.7 / 3 and app.law('third') then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of net pay, about % RSD. Spread it over more months',
        round(worst), round(pay * 0.7 / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of net pay. Spread them over more months' using errcode = '23514';
  end if;
end $$;
CREATE OR REPLACE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('u18night')
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('protnight')
      then 'Protected period: no work between 22:00 and 06:00'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
         and app.law('u18day')
      then 'Under 18: no more than 8 h on one day'
    when p.week_hours is not null and p.week_hours < coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.law('contract')
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)) > p.week_hours * 60
      then format('Above the part-time contract of %s h a week. Change the contract first, or get written agreement and pay the 26%% premium', round(p.week_hours, 1))
  end
  from public.people p where p.id = pid
$$;

commit;
