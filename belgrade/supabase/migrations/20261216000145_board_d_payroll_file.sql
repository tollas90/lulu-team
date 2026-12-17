-- Fresh board, package D (17 Dec): the payroll file the provider's accountant can load without phoning HR.
-- D1 leaving payouts split: severance (otpremnina), unused leave pay, other; allowances (meal, transport, regres)
--    per person as their own pay item; all count in labour with contributions in the month they are dated.
-- D2 corrections for closed months carry the RFZO days (day 31 on) and injury days too, not only sick days and money.
-- D3 payroll_extras(rid, month): per person, public holidays on a work day not worked (paid, ZOR čl. 114), days
--    worked, contract hours a week, maternity work days (to split them from unpaid), last day and unused leave days.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000145'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000145 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- D1 ------------------------------------------------------------------------------------------------------------
alter table public.pay_changes drop constraint if exists pay_changes_kind_check;
alter table public.pay_changes add constraint pay_changes_kind_check
  check (kind in ('rate_change', 'advance', 'loan', 'fine', 'deduction', 'bonus', 'settlement', 'severance', 'unused_leave', 'allowance'));

create or replace function app.labour_parts(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, missing_rates integer,
               hourly numeric, salaried numeric, absence numeric, credit numeric, bonus numeric, contrib_pct numeric, agency numeric, other numeric)
language sql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' set work_mem to '64MB' as $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(rids, d_from, d_to)),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) as hours, sum(r.night_hours) as night_hours,
           coalesce(sum(r.hours) filter (where not r.confirmed), 0) as unconfirmed_hours,
           sum(r.cost) as cost, sum(r.ag_cost) as ag_cost,
           count(distinct r.person_id) filter (where r.hours > 0 and r.no_rate)::int as missing
    from hr r where r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.credit) as cost
    from hr r where r.home = any (rids) and r.restaurant_id <> r.home and r.credit <> 0
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  dr as materialized (select g3::date as day, app.rules_at(g3::date) as rd from generate_series(d_from, d_to, interval '1 day') g3),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), dd.day, dd.rd) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from dr dd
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
  -- bonuses and settlements: the whole amount in the month it is dated, spread over that month's days
  bonus as (
    select b.restaurant_id, date_trunc('month', b.effective_date)::date as month, sum(b.amount) / app.month_days(date_trunc('month', b.effective_date)::date) as cost
    from public.pay_changes b
    where b.restaurant_id = any (rids) and b.status = 'approved' and b.kind in ('bonus', 'settlement', 'severance', 'unused_leave', 'allowance')
      and b.effective_date between date_trunc('month', d_from)::date and (date_trunc('month', d_to) + interval '1 month - 1 day')::date
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0), coalesce(h.missing, 0),
         coalesce(h.cost, 0), coalesce(s.cost, 0), coalesce(a.cost, 0), coalesce(c.cost, 0), coalesce(bo.cost, 0),
         (select contrib from g), coalesce(h.ag_cost, 0), coalesce(o.cost, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
  left join other o on o.restaurant_id = dd.restaurant_id and o.month = date_trunc('month', dd.day)::date
  left join bonus bo on bo.restaurant_id = dd.restaurant_id and bo.month = date_trunc('month', dd.day)::date
$$;
revoke all on function app.labour_parts(uuid[], date, date) from public, anon, authenticated;

-- D2 ------------------------------------------------------------------------------------------------------------
alter table public.payroll_adjustments_sent add column if not exists sick_fund_days integer;
alter table public.payroll_adjustments_sent add column if not exists injury_days integer;

drop function if exists public.payroll_adjustments(uuid, date);
drop function if exists app.payroll_adj_calc(uuid, date);
create function app.payroll_adj_calc(rid uuid, p_month date)
    returns table (person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric,
                   overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric,
                   sick_fund_days integer, injury_days integer)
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
                         sum(x.sick_days)::int sick_days, sum(x.unpaid_days)::int unpaid_days, sum(x.cost) cost,
                         coalesce(sum(x.sick_fund_days), 0)::int sick_fund_days, coalesce(sum(x.injury_days), 0)::int injury_days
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
                  round(coalesce(n.cost, 0) - coalesce(o.cost, 0) - coalesce(s.cost, 0), 2) as co,
                  coalesce(n.sick_fund_days, 0) - coalesce(o.sick_fund_days, 0) - coalesce(s.sick_fund_days, 0) as fd,
                  coalesce(n.injury_days, 0) - coalesce(o.injury_days, 0) - coalesce(s.injury_days, 0) as idd
           from n full join o on o.person_id = n.person_id
           left join sent s on s.person_id = coalesce(n.person_id, o.person_id))
    select d.pid, d.nm, d.emp, c.month, d.h, d.nh, d.hh, d.oh, d.ld, d.pd, d.sd, d.ud, d.co, d.fd, d.idd
    from d where d.h <> 0 or d.nh <> 0 or d.hh <> 0 or d.oh <> 0 or d.ld <> 0 or d.pd <> 0 or d.sd <> 0 or d.ud <> 0 or d.co <> 0 or d.fd <> 0 or d.idd <> 0;
  end loop;
end $$;
revoke all on function app.payroll_adj_calc(uuid, date) from public, anon, authenticated;

create function public.payroll_adjustments(rid uuid, month date)
    returns table (person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric,
                   overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric,
                   sick_fund_days integer, injury_days integer, closed boolean)
    language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
declare m0 date := date_trunc('month', payroll_adjustments.month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  -- a closed month shows the corrections it was sent with, frozen
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0) then
    return query select x.person_id, x.full_name, x.employer_id, x.for_month, x.hours, x.night_hours, x.holiday_hours, x.overtime_hours,
                        x.leave_days, x.paid_leave_days, x.sick_days, x.unpaid_days, x.cost, x.sick_fund_days, x.injury_days, true
                 from public.payroll_adjustments_sent x where x.restaurant_id = rid and x.reported_in = m0 order by x.for_month, x.full_name;
    return;
  end if;
  return query select a.*, false from app.payroll_adj_calc(rid, m0) a order by a.for_month, a.full_name;
end $$;
revoke all on function public.payroll_adjustments(uuid, date) from public, anon;
grant execute on function public.payroll_adjustments(uuid, date) to authenticated;

CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare oc record; m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if exists (select 1 from public.payroll_closes x where x.restaurant_id = rid and x.month = m0) then
    raise exception 'This month is already closed for payroll' using errcode = '23514';
  end if;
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
  select p.full_name, r.name as rname, c.work_date into oc
    from public.clock_entries c join public.people p on p.id = c.person_id join public.restaurants r on r.id = c.restaurant_id
   where c.out_at is null and c.work_date between m0 and m1 and app.home_on(c.person_id, c.work_date) = rid
   order by c.work_date limit 1;
  if oc.full_name is not null then
    raise exception '% is still clocked in at % since %. Clock them out on End of day there first', oc.full_name, oc.rname, to_char(oc.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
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
         holiday_hours, overtime_hours, leave_days, paid_leave_days, sick_days, unpaid_days, cost, sick_fund_days, injury_days)
  select rid, a.for_month, m0, a.person_id, a.full_name, a.employer_id, a.hours, a.night_hours, a.holiday_hours, a.overtime_hours,
         a.leave_days, a.paid_leave_days, a.sick_days, a.unpaid_days, a.cost, a.sick_fund_days, a.injury_days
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

-- D3 ------------------------------------------------------------------------------------------------------------
create or replace function public.payroll_extras(rid uuid, p_month date)
returns table (person_id uuid, holiday_off_days integer, holiday_off_hours numeric, days_worked integer, week_hours numeric,
               maternity_work_days integer, end_date date, unused_leave_days numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  return query
  with ppl as (select pm.person_id from app.payroll_month_live(rid, m0) pm),
  hol as (select ac.person_id, count(*)::int as n from app.absence_cost(array[rid], m0, m1) ac where ac.kind = 'holiday' group by 1),
  wd as (select h.person_id, count(distinct h.work_date)::int as n from public.hours h
          where h.work_date between m0 and m1 and not coalesce(h.no_show, false) and h.person_id in (select ppl.person_id from ppl)
          group by 1),
  mat as (select q.person_id, count(*)::int as n
            from public.requests q join public.people p on p.id = q.person_id
            cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
           where q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
             and q.person_id in (select ppl.person_id from ppl)
             and extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
           group by 1)
  select p.id, coalesce(hol.n, 0),
         round(coalesce(hol.n, 0) * case when p.week_hours > 0 then p.week_hours / greatest(cardinality(coalesce(p.work_days, '{1,2,3,4,5}'::smallint[])), 1)
                                         else coalesce((app.rules_at(m0) ->> 'week_hours')::numeric, 40) / 5 end, 2),
         coalesce(wd.n, 0), p.week_hours, coalesce(mat.n, 0),
         case when p.end_date between m0 and m1 then p.end_date end,
         case when p.end_date between m0 and m1 then public.leave_left(p.id, extract(year from p.end_date)::int) end
  from ppl join public.people p on p.id = ppl.person_id
  left join hol on hol.person_id = p.id left join wd on wd.person_id = p.id left join mat on mat.person_id = p.id;
end $$;
revoke all on function public.payroll_extras(uuid, date) from public, anon;
grant execute on function public.payroll_extras(uuid, date) to authenticated;

commit;
