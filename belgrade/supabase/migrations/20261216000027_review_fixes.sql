-- Ecosystem review fixes (15 Dec 2026):
-- 1. Last day and "no nights until" are HR-only: a manager can no longer end or restore someone's employment (and sign-in).
-- 2. Reports always work figures out live, so a day shows the same labour cost in a 1-day and a 4-month view.
-- 3. Daily rest (12 h) is measured between working days, so split shifts (breakfast + dinner) no longer warn.

CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can add an email address' using errcode = '42501';
    end if;
    new.user_id := null;
    return new;
  end if;
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if old.id = app.me() and not app.is_owner()
     and row(new.restaurant_id, new.department_id, new.full_name, new.employment_type, new.start_date, new.end_date,
             new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth, new.no_nights_until, new.job_title)
         is distinct from
         row(old.restaurant_id, old.department_id, old.full_name, old.employment_type, old.start_date, old.end_date,
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title) then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.end_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.no_nights_until, new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.end_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.no_nights_until, old.employment_type, old.work_days) then
    raise exception 'Start date, last day, leave days, contract, date of birth and working days are changed by HR' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me() then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and app.can(id, 'sales', 1)
  ),
  -- always worked out live, so a day shows the same figures in every period (the stored copy could go stale)
  cut as (select d_from as d),
  summ as (
    select ds.restaurant_id, ds.business_date as work_date, coalesce(ds.hours_worked, 0) as hours, coalesce(ds.night_hours, 0) as night_hours,
           0::numeric as unconfirmed_hours, coalesce(ds.labour_cost, 0) as cost, 0 as missing_rates
    from public.daily_summary ds
    where ds.restaurant_id in (select id from r) and ds.business_date >= d_from and ds.business_date < (select d from cut)
  ),
  missing as (
    select r.id as rid, g::date as day
    from r cross join generate_series(d_from, (select d from cut) - 1, interval '1 day') g
    where not exists (select 1 from summ s where s.restaurant_id = r.id and s.work_date = g::date)
  ),
  lab as (
    select * from app.labour(array(select id from r), (select d from cut), d_to) where (select d from cut) <= d_to
    union all
    select * from summ
    union all
    select l.* from app.labour(array(select distinct rid from missing), (select min(day) from missing), (select max(day) from missing)) l
    where exists (select 1 from missing m where m.rid = l.restaurant_id and m.day = l.work_date)
  )
  select r.id, r.name, lab.work_date, c.id is not null,
         c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 1) end,
         case when lab.hours > 0 and c.sales_ex_vat is not null then round(c.sales_ex_vat / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         coalesce(b.labour_target_pct, (select labour_target_pct from public.group_settings limit 1)),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents,
         c.net_sales,
         round(b.sales_budget / extract(day from (date_trunc('month', lab.work_date) + interval '1 month - 1 day'))::numeric, 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $function$;

CREATE OR REPLACE FUNCTION app.rota_warnings_base(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with r as (select app.rules(rid) as j where app.rules_on(rid) and app.can(rid, 'rota_edit', 1)),
  here as (select distinct sh.person_id from public.shifts sh
           where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date between week and week + 6),
  s as (
    select sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at,
           (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.person_id in (select person_id from here) and sh.kind = 'work'
      and sh.work_date between week - 2 and week + 7
  ),
  wk as (select * from s where work_date between week and week + 6),
  day_tot as (select person_id, work_date, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1, 2),
  week_tot as (select person_id, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1),
  gaps as (
    select s.person_id, s.work_date, s.start_at, s.restaurant_id,
           -- daily rest is measured from the last shift of an earlier working day: the gap inside a
           -- split shift (breakfast, then dinner) is a break, not daily rest
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.work_date < s.work_date and s2.start_at < s.start_at) as prev_end
    from s
  ),
  ovl as (
    select person_id, work_date, start_at, restaurant_id,
           lag(end_at) over (partition by person_id order by start_at) as prev_end
    from s
  ),
  -- Longest break between two shifts that touches this week (a break running into the next week counts in full;
  -- with no shift planned before or after, the break is taken as long enough).
  rest as (
    select x.person_id, max(app.real_minutes(x.a, x.b)) / 60.0 as longest
    from (
      select person_id, max(end_at) over (partition by person_id order by start_at, end_at
                                             rows between unbounded preceding and 1 preceding) as a, start_at as b
      from (select person_id, start_at, end_at from s
            union all select person_id, (week - 3)::timestamp, (week - 3)::timestamp from here
            union all select person_id, (week + 10)::timestamp, (week + 10)::timestamp from here) t
    ) x
    where x.a is not null and x.b > x.a and x.b > week::timestamp and x.a < (week + 7)::timestamp
    group by x.person_id
  )
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day%s; the limit is %s h', round(d.h::numeric, 1),
                case when d.elsewhere then ', counting another restaurant' else '' end, (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric
  union all
  select w.person_id, p.full_name, null::date,
         format('%s h this week%s: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                case when w.elsewhere then ', counting another restaurant' else '' end,
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric
  union all
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((app.real_minutes(gp.prev_end, gp.start_at) / 60)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date between week and week + 6 and gp.prev_end is not null and gp.start_at > gp.prev_end
    and not exists (select 1 from s s3 where s3.person_id = gp.person_id and s3.work_date = gp.work_date and s3.start_at < gp.start_at)
    and app.real_minutes(gp.prev_end, gp.start_at) < 720
  union all
  select o.person_id, p.full_name, o.work_date,
         case when o.restaurant_id = rid then 'overlaps another shift' else 'overlaps a shift in another restaurant' end
  from ovl o join public.people p on p.id = o.person_id
  where o.work_date between week and week + 6 and o.prev_end is not null and o.start_at < o.prev_end
    and app.can(rid, 'rota_edit', 1)
  union all
  select rs.person_id, p.full_name, null::date,
         format('longest rest this week is %s h; at least 36 h in a row is needed (24 h + 12 h)', round(rs.longest::numeric, 1))
  from rest rs cross join r join public.people p on p.id = rs.person_id
  where rs.longest < 36
  union all
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' when 'sick' then 'sick leave'
                                             when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                                             when 'maternity' then 'maternity leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  where wk.restaurant_id = rid and app.can(rid, 'rota_edit', 1)
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead (48 h only in exceptional cases)',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$function$;
