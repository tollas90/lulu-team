-- Belgrade group back office: labour rule calculations, staff actions and the nightly summary.
-- All rule numbers come from the rule pack (public.rule_packs), so they can be changed without code.
-- When the rules switch is off for a restaurant, nothing warns and no premium hours are split out.

-- Minutes of a time range that fall in the night window (default 22:00 to 06:00).
create or replace function app.night_minutes(s timestamp, e timestamp, night_start time default '22:00', night_end time default '06:00')
returns int language sql immutable as $$
  select coalesce(sum(greatest(0, extract(epoch from (least(e, w_end) - greatest(s, w_start))) / 60))::int, 0)
  from (
    select d + night_start as w_start, d + interval '1 day' + night_end as w_end
    from generate_series((s::date - 1)::timestamp, e::date::timestamp, interval '1 day') as g(d)
  ) w
$$;

-- Worked hours with the premium parts split out, per person per day.
create or replace view public.hours_detail with (security_invoker = true) as
select h.id, h.restaurant_id, h.person_id, h.work_date,
       round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2) as hours,
       case when app.rules_on(h.restaurant_id)
            then round((app.night_minutes(h.start_at, h.end_at,
                          (app.rules(h.restaurant_id) ->> 'night_start')::time,
                          (app.rules(h.restaurant_id) ->> 'night_end')::time) / 60.0)::numeric, 2)
            else 0 end as night_hours,
       case when app.rules_on(h.restaurant_id) and exists (
              select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
              where r.id = h.restaurant_id and ph.day = h.work_date)
            then round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2)
            else 0 end as holiday_hours,
       h.source, h.confirmed_by, h.week_approved_by
from public.hours h;

-- Weekly totals per person, with overtime above the rule pack's full-time week.
create or replace view public.hours_weekly with (security_invoker = true) as
select restaurant_id, person_id,
       work_date - (extract(isodow from work_date)::int - 1) as week_start,
       sum(hours) as hours,
       sum(night_hours) as night_hours,
       sum(holiday_hours) as holiday_hours,
       case when app.rules_on(restaurant_id)
            then greatest(0, sum(hours) - (app.rules(restaurant_id) ->> 'week_hours')::numeric)
            else 0 end as overtime_hours
from public.hours_detail
group by restaurant_id, person_id, work_date - (extract(isodow from work_date)::int - 1);

-- Warnings for a rota week. Empty when the rules switch is off.
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security invoker set search_path = public, pg_temp as $$
  with r as (select app.rules(rid) as j where app.rules_on(rid)),
  s as (
    select sh.person_id, sh.work_date,
           (extract(epoch from (sh.end_at - sh.start_at)) / 60 - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.restaurant_id = rid and sh.kind = 'work'
      and sh.work_date between week and week + 6
  ),
  day_tot as (select person_id, work_date, sum(h) as h from s group by 1, 2),
  week_tot as (select person_id, sum(h) as h from s group by 1)
  -- more than 12 hours in a day, overtime included
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day; the limit is %s h', round(d.h::numeric, 1), (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric
  union all
  -- more than 8 hours of overtime in the week
  select w.person_id, p.full_name, null::date,
         format('%s h this week: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric
  union all
  -- published too late: staff must get the rota at least N days ahead
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead', week - current_date,
                (r.j ->> 'rota_notice_days'))
  from r
  where week - current_date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$$;

-- Staff actions that need more than a plain table update.

-- Cancel your own request while it is still pending.
create or replace function public.cancel_request(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.requests set status = 'cancelled'
  where id = req and person_id = app.me() and status = 'pending';
  if not found then raise exception 'Only your own pending request can be cancelled'; end if;
end $$;

-- The colleague named in a swap agrees on their own page before a manager decides.
create or replace function public.agree_swap(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.requests set swap_agreed_at = now()
  where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you'; end if;
end $$;

-- Annual leave days left this year: entitlement (contract, or the rule pack minimum) minus approved leave.
create or replace function public.leave_left(pid uuid, yr int default extract(year from current_date)::int)
returns numeric language sql stable security invoker set search_path = public, pg_temp as $$
  select coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric)
       - coalesce((select sum(
             (select count(*) from generate_series(greatest(q.start_date, make_date(yr, 1, 1)),
                                                   least(q.end_date, make_date(yr, 12, 31)), interval '1 day') d
              where extract(isodow from d) < 6))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'), 0)
  from public.people p where p.id = pid
$$;

-- Nightly: one mother board row per active restaurant for the given business date.
-- Runs as the database owner from a scheduled job, never from a page.
create or replace function app.build_daily_summary(d date default current_date - 1) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  insert into public.daily_summary as ds (restaurant_id, business_date, net_sales, covers, avg_spend, hours_worked,
                                          labour_cost, labour_pct, voids_comps_pct, cash_diff, open_requests,
                                          open_pay_items, closed, built_at)
  select r.id, d, c.net_sales, c.covers,
         case when c.covers > 0 then round(c.net_sales / c.covers, 2) end,
         lab.hours, lab.cost,
         case when c.net_sales > 0 then round(100 * lab.cost / c.net_sales, 2) end,
         case when c.net_sales > 0 then round(100 * (c.voids + c.comps) / c.net_sales, 2) end,
         c.cash_diff,
         (select count(*) from public.requests q where q.restaurant_id = r.id and q.status = 'pending'),
         (select count(*) from public.pay_changes pc where pc.restaurant_id = r.id and pc.status = 'pending'),
         c.id is not null, now()
  from public.restaurants r
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = d
  left join lateral (
    select sum(hd.hours) as hours,
           sum(hd.hours * coalesce(pr.hourly_rate, 0)) as cost
    from public.hours_detail hd
    left join lateral (select hourly_rate from public.pay_rates x
                       where x.person_id = hd.person_id and x.effective_from <= d
                       order by x.effective_from desc limit 1) pr on true
    where hd.restaurant_id = r.id and hd.work_date = d
  ) lab on true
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

grant select on public.hours_detail, public.hours_weekly to authenticated;
revoke all on public.hours_detail, public.hours_weekly from anon;
grant execute on function public.rota_warnings(uuid, date), public.cancel_request(uuid),
                          public.agree_swap(uuid), public.leave_left(uuid, int) to authenticated;
revoke execute on function public.rota_warnings(uuid, date), public.cancel_request(uuid),
                           public.agree_swap(uuid), public.leave_left(uuid, int) from anon;
