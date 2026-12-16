-- The open items from the bug hunt (15 Dec 2026). Safe to run more than once.
--  * Clock-change nights: hours are measured in real time (a night shift over the October change is 9 h, not 8).
--  * Rota plan: planned cost includes night, holiday and overtime premiums, like the actual cost.
--  * Night hours never exceed the paid hours.
--  * Annual leave cannot be asked for beyond the days left (pending requests count).
--  * New sign-in accounts only for people on the staff list (or the PIN accounts the sign-in function makes).
--  * New PINs have 6 digits; existing 4-digit PINs keep working until they are reset.
--  * The nightly mother-board rows are built every morning, and the last 7 days are refreshed.

-- Real minutes between two restaurant wall-clock times.
create or replace function app.real_minutes(a timestamp, b timestamp, tz text default 'Europe/Belgrade') returns numeric
language sql immutable as $$
  select (extract(epoch from ((b at time zone tz) - (a at time zone tz))) / 60)::numeric
$$;

-- ---------------------------------------------------------------------------
-- Hours in real time; night hours capped at paid hours
-- ---------------------------------------------------------------------------
create or replace view public.hours_detail with (security_invoker = true) as
select h.id, h.restaurant_id, h.person_id, h.work_date,
       case when h.no_show then 0
            else round(((app.real_minutes(h.start_at, h.end_at, r.timezone) - h.break_min) / 60)::numeric, 2) end as hours,
       case when h.no_show then 0
            else round(least((app.real_minutes(h.start_at, h.end_at, r.timezone) - h.break_min) / 60,
                   app.night_minutes(h.start_at, h.end_at,
                          coalesce((app.rules(h.restaurant_id) ->> 'night_start')::time, '22:00'),
                          coalesce((app.rules(h.restaurant_id) ->> 'night_end')::time, '06:00')) / 60.0)::numeric, 2) end as night_hours,
       case when h.no_show then 0
            else round(least(
                   ((app.real_minutes(h.start_at, h.end_at, r.timezone) - h.break_min) / 60)::numeric,
                   coalesce((select sum(app.real_minutes(greatest(h.start_at, ph.day::timestamp), least(h.end_at, (ph.day + 1)::timestamp), r.timezone)) / 60
                             from public.public_holidays ph
                             where ph.country = r.country and ph.day between h.start_at::date and h.end_at::date
                               and least(h.end_at, (ph.day + 1)::timestamp) > greatest(h.start_at, ph.day::timestamp)), 0)::numeric), 2) end as holiday_hours,
       h.source, h.confirmed_by, h.week_approved_by, h.no_show
from public.hours h join public.restaurants r on r.id = h.restaurant_id;
grant select on public.hours_detail to authenticated;

-- ---------------------------------------------------------------------------
-- Rota plan: real hours, and planned cost with premiums (night, holiday, weekly overtime)
-- ---------------------------------------------------------------------------
create or replace function public.rota_plan(rid uuid, week date)
returns table (day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount int,
               planned_cost numeric, planned_pct numeric, target_pct numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with ok as (select app.is_manager(rid) as m, app.is_hr(rid) as pay, app.rules(rid) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, round(avg(c.net_sales), 0) as sales, round(avg(c.covers), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.person_id,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, pr.monthly_gross,
           case when pr.monthly_gross is null then pr.hourly_rate
                else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = s.person_id and x.restaurant_id = rid and x.effective_from <= s.work_date
                       order by x.effective_from desc limit 1) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  wt as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  pl as (
    select wt.day, sum(wt.h) as hours, count(distinct wt.person_id)::int as heads,
           sum(coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null then wt.h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                      + case when wt.monthly_gross is not null then 1 else 0 end))) as hourly_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * 12 / 365) as cost
    from d join public.people p on p.restaurant_id = rid
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral (select x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.restaurant_id = rid and x.effective_from <= d.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null
    group by d.day
  )
  select d.day, fc.sales, fc.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round((coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100), 0) end,
         case when ok.pay and fc.sales > 0
              then round(100 * (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100) / fc.sales, 1) end,
         g.target
  from d cross join ok cross join g
  left join fc on fc.day = d.day left join pl on pl.day = d.day left join sal on sal.day = d.day
  where ok.m
  order by d.day
$$;
revoke execute on function public.rota_plan(uuid, date) from public, anon;
grant execute on function public.rota_plan(uuid, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Annual leave: working days a request takes in a year (weekdays that are not public holidays)
-- ---------------------------------------------------------------------------
create or replace function app.leave_days(pid uuid, a date, b date, yr int) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select count(*)::int
  from generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
  where extract(isodow from d) < 6
    and not exists (select 1 from public.public_holidays ph
                    join public.restaurants r on r.country = ph.country
                    join public.people p on p.restaurant_id = r.id
                    where p.id = pid and ph.day = d::date)
$$;

create or replace function app.guard_requests() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare yr int; want int; pend int; left_now numeric;
begin
  if auth.uid() is null then return new; end if;
  if new.kind in ('day_off', 'annual_leave') and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind in ('day_off', 'annual_leave')
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'You already have a request for some of these days' using errcode = '23505';
  end if;
  if new.person_id = app.me() and new.start_date < (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  -- Annual leave: not more than the days left in each year it touches (requests still waiting count too).
  if new.kind = 'annual_leave' then
    for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
      want := app.leave_days(new.person_id, new.start_date, new.end_date, yr);
      select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into pend
        from public.requests q
       where q.person_id = new.person_id and q.kind = 'annual_leave' and q.status = 'pending' and q.id <> new.id;
      left_now := public.leave_left(new.person_id, yr);
      if left_now is not null and want > left_now - pend then
        raise exception 'This is % leave days in %, but only % are left (% already waiting for approval)',
          want, yr, greatest(0, left_now - pend), pend using errcode = '22023';
      end if;
    end loop;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------------
-- Sign-in accounts: only for people on the staff list, or the PIN accounts made by the sign-in function
-- ---------------------------------------------------------------------------
create or replace function app.only_known_emails() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.email is null then
    raise exception 'A sign-in needs an email address' using errcode = '42501';
  end if;
  if lower(new.email) like 'staff-%@pin.lafayette.rs' then return new; end if;
  if exists (select 1 from public.people where email is not null and lower(trim(email)) = lower(trim(new.email))) then
    return new;
  end if;
  raise exception 'This email is not on the staff list. Ask HR to add it first' using errcode = '42501';
end $$;
drop trigger if exists only_known_emails on auth.users;
create trigger only_known_emails before insert on auth.users
  for each row execute function app.only_known_emails();

-- ---------------------------------------------------------------------------
-- PINs: new and reset PINs have 6 digits
-- ---------------------------------------------------------------------------
create or replace function public.set_pin(pid uuid, pin text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.is_manager(rid) or app.is_hr(rid)) then raise exception 'Only a manager can set a PIN'; end if;
  if exists (select 1 from public.role_assignments where person_id = pid and role <> 'staff') then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs') then
    raise exception 'This person signs in with their email, so a PIN cannot be set';
  end if;
  if pin !~ '^[0-9]{6}$' then raise exception 'A PIN is 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%'
     or pin ~ '^(\d\d)\1\1$' or pin ~ '^(\d\d\d)\1$' then
    raise exception 'That PIN is too easy to guess';
  end if;
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, 'SET PIN', jsonb_build_object('person_id', pid));
end $$;

-- ---------------------------------------------------------------------------
-- Rota warnings: hours in real time
-- ---------------------------------------------------------------------------
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security invoker set search_path = public, pg_temp as $$
  with r as (select app.rules(rid) as j where app.rules_on(rid)),
  s as (
    select sh.person_id, sh.work_date, sh.start_at, sh.end_at,
           (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.restaurant_id = rid and sh.kind = 'work'
      and sh.work_date between week - 1 and week + 6
  ),
  wk as (select * from s where work_date >= week),
  day_tot as (select person_id, work_date, sum(h) as h from wk group by 1, 2),
  week_tot as (select person_id, sum(h) as h from wk group by 1),
  gaps as (
    select s.person_id, s.work_date, s.start_at,
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.work_date < s.work_date) as prev_end
    from s
  ),
  ovl as (
    select person_id, work_date, start_at,
           lag(end_at) over (partition by person_id order by start_at) as prev_end
    from s
  )
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day; the limit is %s h', round(d.h::numeric, 1), (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric
  union all
  select w.person_id, p.full_name, null::date,
         format('%s h this week: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric
  union all
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((app.real_minutes(gp.prev_end, gp.start_at) / 60)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date >= week and gp.prev_end is not null and gp.start_at > gp.prev_end
    and app.real_minutes(gp.prev_end, gp.start_at) < 720
  union all
  select o.person_id, p.full_name, o.work_date, 'overlaps another shift'
  from ovl o join public.people p on p.id = o.person_id
  where o.work_date >= week and o.prev_end is not null and o.start_at < o.prev_end
  union all
  select w.person_id, p.full_name, null::date, 'works all 7 days; weekly rest of at least 24 h is needed'
  from (select person_id from wk group by person_id having count(distinct work_date) = 7) w
  cross join r join public.people p on p.id = w.person_id
  union all
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$$;
revoke execute on function public.rota_warnings(uuid, date) from public, anon;
grant execute on function public.rota_warnings(uuid, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Nightly mother-board rows: every morning at 06:30 Belgrade time, the last 7 days are rebuilt,
-- so hours confirmed a few days late still reach the summary.
-- ---------------------------------------------------------------------------
create or replace function app.build_recent_summaries() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0; i int;
begin
  for i in 1..7 loop
    n := n + app.build_daily_summary(((now() at time zone 'Europe/Belgrade')::date - i));
  end loop;
  return n;
end $$;
revoke execute on function app.build_recent_summaries() from public, anon, authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-daily-summary';
  -- 05:30 UTC is 06:30 in Belgrade in winter and 07:30 in summer; both are after the 06:00 day change.
  perform cron.schedule('belgrade-daily-summary', '30 5 * * *', 'select app.build_recent_summaries()');
exception when others then
  raise notice 'Nightly schedule not set here (%). On Supabase it needs the pg_cron extension.', sqlerrm;
end $$;
