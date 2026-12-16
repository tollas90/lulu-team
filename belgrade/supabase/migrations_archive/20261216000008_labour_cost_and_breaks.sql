-- Labour cost, paid breaks and no-shows (board review, 15 Dec 2026).
--  * Breaks: the statutory break counts as working time (Zakon o radu, Art. 64). break_min now holds only
--    an extra UNPAID break agreed with the person; it is 0 unless someone enters it.
--  * Premium hours (night, public holiday, overtime) are always calculated, because they are owed by law.
--    The rules switch only turns the rota warnings on and off.
--  * Labour cost = confirmed hours x hourly rate + night, holiday and overtime premiums
--    + salaried staff (monthly gross x 12 / 365 per calendar day employed) + employer contributions.
--  * Hours rows can be marked as a no-show (counts 0 hours, keeps the reason).
-- Safe to run more than once.

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
alter table public.group_settings add column if not exists employer_contrib_pct numeric(5,2) not null default 15.15;
alter table public.group_settings add column if not exists labour_target_pct   numeric(5,2) not null default 28;
comment on column public.group_settings.employer_contrib_pct is
  'Employer social contributions on gross pay, % (2026: pension 10 + health 5.15). Confirm with the payroll provider.';

-- ---------------------------------------------------------------------------
-- Hours: no-show and note; break_min is unpaid break only
-- ---------------------------------------------------------------------------
alter table public.hours add column if not exists no_show boolean not null default false;
alter table public.hours add column if not exists note text;
alter table public.hours drop constraint if exists hours_no_show_reason;
alter table public.hours add constraint hours_no_show_reason check (not no_show or coalesce(trim(note), '') <> '');
comment on column public.hours.break_min  is 'Extra UNPAID break in minutes. The statutory break is paid working time and is not entered.';
comment on column public.shifts.break_min is 'Extra UNPAID break in minutes. The statutory break is paid working time and is not entered.';

-- Until now break_min held the statutory (paid) break. Clear it once, so no paid time is taken off.
do $$
begin
  if not exists (select 1 from pg_description where objoid = 'public.hours'::regclass and description like 'breaks reset%') then
    update public.shifts set break_min = 0 where break_min <> 0;
    update public.hours  set break_min = 0 where break_min <> 0;
    comment on table public.hours is 'breaks reset 2026-12-15: break_min is unpaid break only';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Views: premiums always split out; no-shows count zero
-- ---------------------------------------------------------------------------
create or replace view public.hours_detail with (security_invoker = true) as
select h.id, h.restaurant_id, h.person_id, h.work_date,
       case when h.no_show then 0
            else round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2) end as hours,
       case when h.no_show then 0
            else round((app.night_minutes(h.start_at, h.end_at,
                          coalesce((app.rules(h.restaurant_id) ->> 'night_start')::time, '22:00'),
                          coalesce((app.rules(h.restaurant_id) ->> 'night_end')::time, '06:00')) / 60.0)::numeric, 2) end as night_hours,
       case when not h.no_show and exists (
              select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
              where r.id = h.restaurant_id and ph.day = h.work_date)
            then round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2)
            else 0 end as holiday_hours,
       h.source, h.confirmed_by, h.week_approved_by, h.no_show
from public.hours h;

create or replace view public.hours_weekly with (security_invoker = true) as
select restaurant_id, person_id,
       work_date - (extract(isodow from work_date)::int - 1) as week_start,
       sum(hours) as hours,
       sum(night_hours) as night_hours,
       sum(holiday_hours) as holiday_hours,
       greatest(0, sum(hours) - coalesce((app.rules(restaurant_id) ->> 'week_hours')::numeric, 40)) as overtime_hours
from public.hours_detail
group by restaurant_id, person_id, work_date - (extract(isodow from work_date)::int - 1);

grant select on public.hours_detail, public.hours_weekly to authenticated;

-- ---------------------------------------------------------------------------
-- Labour per restaurant per day (pay figures: only called from report() and the nightly job)
-- ---------------------------------------------------------------------------
create or replace function app.labour(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric,
               unconfirmed_hours numeric, cost numeric, missing_rates int)
language sql stable security definer set search_path = public, pg_temp as $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  -- confirmed hours from the Monday of the first week, so overtime can be counted through the week
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.restaurant_id = any (rids)
      and hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
  ),
  rated as (
    select hd.*, pr.hourly_rate, pr.monthly_gross,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.restaurant_id, hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = hd.person_id and x.restaurant_id = hd.restaurant_id
                         and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) filter (where r.confirmed_by is not null) as hours,
           sum(r.night_hours) filter (where r.confirmed_by is not null) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.confirmed_by is null or r.monthly_gross is not null or r.hourly_rate is null then 0 else
               r.hourly_rate * (r.hours
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100)
             end), 0) as cost,
           count(distinct r.person_id) filter (where r.confirmed_by is not null and r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  -- salaried staff: monthly gross accrued per calendar day while employed
  salaried as (
    select dd.restaurant_id, dd.day, sum(pr.monthly_gross * 12 / 365) as cost
    from days dd
    join public.people p on true
    join lateral (select x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.restaurant_id = dd.restaurant_id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null
    where (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0)) * (1 + (select contrib from g) / 100), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
$$;
revoke execute on function app.labour(uuid[], date, date) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Control centre report
-- ---------------------------------------------------------------------------
drop function if exists public.report(date, date);
create function public.report(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, business_date date, closed boolean,
               net_sales numeric, covers int, avg_spend numeric, voids_comps numeric, discounts numeric,
               cash_diff numeric, diff_reason text, hours numeric, night_hours numeric,
               labour_cost numeric, labour_pct numeric, sales_per_hour numeric,
               unconfirmed_hours numeric, missing_rates int, labour_target numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, least(d_to, d_from + 400)))
  select r.id, r.name, lab.work_date, c.id is not null,
         c.net_sales, c.covers,
         case when c.covers > 0 then round(c.net_sales / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.net_sales > 0 and lab.hours > 0 then round(100 * lab.cost / c.net_sales, 1) end,
         case when lab.hours > 0 and c.net_sales is not null then round(c.net_sales / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         (select labour_target_pct from public.group_settings limit 1)
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  order by r.name, lab.work_date
$$;
revoke execute on function public.report(date, date) from public, anon;
grant execute on function public.report(date, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Nightly mother board row: same labour figures; default day is yesterday in Belgrade
-- ---------------------------------------------------------------------------
create or replace function app.build_daily_summary(d date default ((now() at time zone 'Europe/Belgrade')::date - 1)) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  insert into public.daily_summary as ds (restaurant_id, business_date, net_sales, covers, avg_spend, hours_worked,
                                          labour_cost, labour_pct, voids_comps_pct, cash_diff, open_requests,
                                          open_pay_items, closed, built_at)
  select r.id, d, c.net_sales, c.covers,
         case when c.covers > 0 then round(c.net_sales / c.covers, 2) end,
         lab.hours, lab.cost,
         case when c.net_sales > 0 and lab.hours > 0 then round(100 * lab.cost / c.net_sales, 2) end,
         case when c.net_sales > 0 then round(100 * (c.voids + c.comps) / c.net_sales, 2) end,
         c.cash_diff,
         (select count(*) from public.requests q where q.restaurant_id = r.id and q.status = 'pending'),
         (select count(*) from public.pay_changes pc where pc.restaurant_id = r.id and pc.status = 'pending'),
         c.id is not null, now()
  from public.restaurants r
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = d
  left join app.labour(array(select id from public.restaurants where active), d, d) lab on lab.restaurant_id = r.id
  where r.active
  on conflict (restaurant_id, business_date) do update set
    net_sales = excluded.net_sales, covers = excluded.covers, avg_spend = excluded.avg_spend,
    hours_worked = excluded.hours_worked, labour_cost = excluded.labour_cost, labour_pct = excluded.labour_pct,
    voids_comps_pct = excluded.voids_comps_pct, cash_diff = excluded.cash_diff,
    open_requests = excluded.open_requests, open_pay_items = excluded.open_pay_items,
    closed = excluded.closed, built_at = excluded.built_at;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function app.build_daily_summary(date) from authenticated, public;
