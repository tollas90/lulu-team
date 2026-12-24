-- Round 87. Annual leave of someone who works 1 to 3 days a week adds up over the year, so days taken one at a time cost
-- the same as together; a day closed all day is no gap for people on a monthly salary.
-- The day page names whoever closed, corrected or approved, also from outside the restaurant.
begin;
create or replace function app.annual_leave_days(pid uuid, a date, b date, yr integer)
 returns integer language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  lim as (select greatest(a, make_date(yr, 1, 1)) as f, least(b, make_date(yr, 12, 31)) as t),
  span as (
    select d::date as day, true as mine from lim cross join generate_series(lim.f, lim.t, interval '1 day') d
    union all
    -- round 87: for 1 to 3 working days a week the fractions add up over the year, so their other leave before these days counts too
    select d::date, false from lim cross join p join public.requests q on q.person_id = pid and q.kind = 'annual_leave' and q.status in ('pending', 'approved')
        and q.start_date < lim.f and q.end_date >= make_date(yr, 1, 1)
      cross join lateral generate_series(greatest(q.start_date, make_date(yr, 1, 1)), least(q.end_date, lim.f - 1), interval '1 day') d
     where lim.f <= lim.t and (cardinality(p.wd) <= 3 or exists (select 1 from public.contract_terms t where t.person_id = pid and cardinality(t.work_days) <= 3))
  ),
  d as (
    select s.day, s.mine, date_trunc('week', s.day)::date as wk, cardinality(coalesce(app.wd_on(pid, s.day, p.wd), p.wd)) as nwd
    from p cross join span s
    where extract(isodow from s.day)::smallint = any (coalesce(app.wd_on(pid, s.day, p.wd), p.wd))
      and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = s.day)
      and not exists (select 1 from public.requests s2 where s2.person_id = pid and s2.kind in ('sick', 'maternity') and s2.status = 'approved'
                        and s.day between s2.start_date and s2.end_date)
  )
  select (coalesce((select sum(least(5, round(n * 5.0 / greatest(1, w.nwd)))) from (select wk, count(*) as n, max(nwd) as nwd from d where mine and nwd > 3 group by wk) w), 0)
        + coalesce((select round(round(sum(5.0 / nwd), 2)) - coalesce(round(round(sum(5.0 / nwd) filter (where not mine), 2)), 0) from d where nwd between 1 and 3), 0))::int
$function$;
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
                        and not exists (select 1 from public.daily_closes c where c.restaurant_id = s.restaurant_id and c.business_date = s.work_date and c.closed_all_day)
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g
       where not exists (select 1 from public.daily_closes c where c.restaurant_id = g.restaurant_id and c.business_date = g.work_date and c.closed_all_day) group by 1, 2) y),
    'closed_gaps', app.closed_gaps((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'uncounted', app.uncounted_days((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'unrated', (select coalesce(jsonb_agg(to_jsonb(u)), '[]'::jsonb) from app.unrated(rid, m0) u),
    'unrated_closed', (select coalesce(jsonb_agg(to_jsonb(u) || jsonb_build_object('month', c.month) order by c.month), '[]'::jsonb) from public.payroll_closes c cross join lateral app.unrated(c.restaurant_id, c.month) u
                        where c.restaurant_id = rid and c.month < m0 and c.month >= (m0 - interval '6 months')::date and (u.hours > 0 or u.rate_from is not null)), 'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
CREATE OR REPLACE FUNCTION public.day_names(rid uuid, d date)
 RETURNS TABLE(id uuid, full_name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, p.full_name from public.people p
   where (app.can(rid, 'hours', 1) or app.can(rid, 'end_of_day', 1))
     and p.id in (select h.person_id from public.hours h where h.restaurant_id = rid and h.work_date = d
                  union select h.edited_by from public.hours h where h.restaurant_id = rid and h.work_date = d
                  union select s.person_id from public.shifts s where s.restaurant_id = rid and s.work_date = d
                  union select c.person_id from public.clock_entries c where c.restaurant_id = rid and c.work_date = d
                  union select c.closed_by from public.clock_entries c where c.restaurant_id = rid and c.work_date = d
                  union select unnest(array[c.closed_by, c.edited_by, c.edit_approver_id, c.paid_out_approver_id, c.void_approver_id]) from public.daily_closes c where c.restaurant_id = rid and c.business_date = d
                  union select unnest(array[g.person_id, g.named_by]) from public.close_signoffs g where g.restaurant_id = rid and g.business_date = d)
$function$;
commit;
