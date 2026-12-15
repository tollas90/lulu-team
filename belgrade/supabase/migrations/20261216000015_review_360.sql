-- 360 review fixes (database). Safe to run more than once.
--  1. Access ends on a person's last day (managers who left kept full access).
--  2. People with worked hours, shifts, pay or requests cannot be deleted (it erased paid history): set a last day instead.
--  3. Value checks: no negative pay or takings, a pay rate has an amount, a last day is not before the first,
--     hours rows are on their day, at most 16 h, and one person's hours never overlap.
--  4. A salaried person is costed once, at the restaurant of their latest pay rate (a transfer counted them twice).
--  5. Staff see only their own shifts (colleagues' sick days and notes are health data).
--  6. Staff names match at sign-in with đ written as dj or d, Cyrillic, and either word order;
--     two current people at one restaurant cannot share a name (both were locked out).
--  7. Weekly rest: 36 h in a row each week (24 h + 12 h daily rest, Art. 67), and day, week and rest checks
--     count shifts in every restaurant.
--  8. Annual leave for part of a year: 1/12 of the entitlement for each month worked (Art. 72).
--  9. Wrong PINs and lock-outs are written to the audit log; a wrong name takes as long as a wrong PIN.
-- 10. Clocking out on hours a manager already confirmed sends them back for confirmation instead of failing.
-- 11. Speed: no JIT compile on report functions, an index for requests by person.

-- 1 ------------------------------------------------------------------------------------------------
create or replace function app.has_role(rid uuid, roles public.app_role[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.role = any (roles)
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
      and (ra.role = 'staff' or app.strong_session())
  )
$$;

-- 2 ------------------------------------------------------------------------------------------------
create or replace function app.guard_people_delete() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return old; end if;   -- set-up and clean-up scripts
  if old.id = app.me() then
    raise exception 'You cannot delete your own record' using errcode = '42501';
  end if;
  if not app.is_owner() and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot delete someone at your level or above' using errcode = '42501';
  end if;
  if exists (select 1 from public.hours where person_id = old.id)
     or exists (select 1 from public.shifts where person_id = old.id)
     or exists (select 1 from public.pay_rates where person_id = old.id)
     or exists (select 1 from public.requests where person_id = old.id)
     or exists (select 1 from public.clock_entries where person_id = old.id)
     or exists (select 1 from public.daily_closes where closed_by = old.id or witness_id = old.id) then
    raise exception '% has worked hours, shifts, pay or requests on record. Set a last day instead of deleting', old.full_name
      using errcode = '23503';
  end if;
  return old;
end $$;

-- 3 ------------------------------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'pay_rates_amounts_ok') then
    alter table public.pay_rates add constraint pay_rates_amounts_ok
      check ((hourly_rate is not null or monthly_gross is not null)
             and coalesce(hourly_rate, 0) >= 0 and coalesce(monthly_gross, 0) >= 0
             and effective_from >= date '2020-01-01') not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'daily_closes_amounts_ok') then
    alter table public.daily_closes add constraint daily_closes_amounts_ok
      check (net_sales >= 0 and covers >= 0 and voids >= 0 and discounts >= 0 and comps >= 0 and refunds >= 0
             and cash_expected >= 0 and cash_counted >= 0 and card_payments >= 0 and other_payments >= 0
             and coalesce(card_terminal, 0) >= 0 and coalesce(gross_sales, 0) >= 0
             and cash_tips >= 0 and card_tips >= 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'people_dates_ok') then
    alter table public.people add constraint people_dates_ok
      check (end_date is null or start_date is null or end_date >= start_date) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'hours_on_their_day') then
    alter table public.hours add constraint hours_on_their_day
      check (start_at::date between work_date - 1 and work_date + 1
             and end_at > start_at and end_at - start_at <= interval '16 hours') not valid;
  end if;
end $$;

-- Each check is validated against the rows already there when they all pass; otherwise it still guards new rows.
do $$
declare c record;
begin
  for c in select conrelid::regclass as t, conname from pg_constraint
            where conname in ('pay_rates_amounts_ok', 'daily_closes_amounts_ok', 'people_dates_ok', 'hours_on_their_day',
                              'hours_break_fits', 'shifts_break_fits') and not convalidated loop
    begin
      execute format('alter table %s validate constraint %I', c.t, c.conname);
    exception when check_violation then
      raise notice 'Constraint % kept for new rows only: older rows do not pass yet', c.conname;
    end;
  end loop;
end $$;

-- Hours: same person, overlapping times, refused (would pay twice). Plus clock-out on confirmed hours (10).
create or replace function app.guard_hours() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- Your own confirmed hours changed by you (clocking out late): back to "to check", never self-confirmed.
  if tg_op = 'UPDATE' and new.person_id = app.me() and old.confirmed_by is not null
     and new.confirmed_by is not distinct from old.confirmed_by
     and row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min) then
    new.confirmed_by := null; new.confirmed_at := null;
    new.week_approved_by := null; new.week_approved_at := null;
    return new;
  end if;
  if new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null or new.confirmed_by <> old.confirmed_by
                                        or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min)) then
    if new.person_id = app.me() then
      raise exception 'Someone else must confirm your own hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $$;

-- 4 ------------------------------------------------------------------------------------------------
create or replace function app.labour(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric,
               unconfirmed_hours numeric, cost numeric, missing_rates int)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, pr.hourly_rate, pr.monthly_gross,
           case when pr.monthly_gross is null then pr.hourly_rate
                else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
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
             case when r.confirmed_by is null or r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null then r.hours else 0 end
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when r.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost,
           count(distinct r.person_id) filter (where r.confirmed_by is not null and r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to and r.restaurant_id = any (rids)
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  -- Only people who have ever had a monthly salary; each day their latest rate anywhere decides where they cost.
  salaried as (
    select pr.restaurant_id, dd.day, sum(pr.monthly_gross * 12 / 365) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr
      on pr.monthly_gross is not null and pr.restaurant_id = any (rids)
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

-- rota plan: the same rule, a salaried person is planned at the restaurant of their latest rate
create or replace function public.rota_plan(rid uuid, week date)
returns table (day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount int,
               planned_cost numeric, planned_pct numeric, target_pct numeric)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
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
    from d join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= d.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null and pr.restaurant_id = rid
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
-- 5 ------------------------------------------------------------------------------------------------
drop policy if exists members_read on public.shifts;
create policy members_read on public.shifts for select to authenticated
  using (app.is_manager(restaurant_id)
         or (person_id = app.me() and app.is_member(restaurant_id) and exists (
               select 1 from public.rota_weeks w
               where w.restaurant_id = shifts.restaurant_id
                 and w.week_start = shifts.work_date - (extract(isodow from shifts.work_date)::int - 1)
                 and w.status <> 'draft')));

-- 6 ------------------------------------------------------------------------------------------------
-- Lower case, Serbian Cyrillic to Latin, đ/ђ = dj, no other accents, words in alphabetical order.
create or replace function app.norm_name(t text) returns text
language sql immutable set search_path = pg_catalog as $$
  select coalesce(array_to_string(array(
           select w from unnest(regexp_split_to_array(
             trim(regexp_replace(
               translate(
                 replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(lower(coalesce(t, '')),
                   'đ', 'dj'), 'Đ', 'dj'), 'ђ', 'dj'), 'Ђ', 'dj'), 'љ', 'lj'), 'Љ', 'lj'), 'њ', 'nj'), 'Њ', 'nj'), 'џ', 'dz'), 'Џ', 'dz'),
                 'абвгдежзијклмнопрстћуфхцчшАБВГДЕЖЗИЈКЛМНОПРСТЋУФХЦЧШčćšžČĆŠŽáàäâéèëêíìïîóòöôúùüûñÁÀÄÂÉÈËÊÍÌÏÎÓÒÖÔÚÙÜÛÑ',
                 'abvgdezzijklmnoprstcufhccsabvgdezzijklmnoprstcufhccsccszccszaaaaeeeeiiiioooouuuunaaaaeeeeiiiioooouuuun'),
               '[^a-z ]+', ' ', 'g')), '\s+')) w
           where w <> '' order by w), ' '), '')
$$;

-- A second current person with the same name at one restaurant is refused.
create or replace function app.guard_people_names() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.end_date is not null and new.end_date < (now() at time zone 'Europe/Belgrade')::date then return new; end if;
  if tg_op = 'UPDATE' and new.full_name is not distinct from old.full_name
     and new.restaurant_id is not distinct from old.restaurant_id and old.end_date is not distinct from new.end_date then
    return new;
  end if;
  if exists (select 1 from public.people p
              where p.restaurant_id = new.restaurant_id and p.id <> new.id
                and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                and app.norm_name(p.full_name) = app.norm_name(new.full_name)) then
    raise exception 'Someone here already has the name %. Add something to tell them apart, e.g. "% (bar)", and tell them to sign in with it',
      new.full_name, new.full_name using errcode = '23505';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_names on public.people;
create trigger guard_people_names before insert or update on public.people
  for each row execute function app.guard_people_names();

-- 9 (with 6: pin_login uses the new name rule) ------------------------------------------------------
create or replace function public.pin_login(rcode text, uname text, upin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf')); return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  -- A wrong name costs the same time as a wrong PIN, so timing does not tell who has a PIN.
  if n = 0 then perform crypt(upin, gen_salt('bf')); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf')); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    perform crypt(upin, gen_salt('bf'));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf')); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;   -- lock ran out: fresh count
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '8 hours', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $$;
revoke all on function public.pin_login(text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text) to service_role;

-- 8 ------------------------------------------------------------------------------------------------
-- Someone who starts or leaves during the year gets 1/12 of the year's days for each month worked,
-- rounded up to a whole day (Art. 72). A month counts from the start day to the day before the same date next month.
create or replace function public.leave_left(pid uuid, yr int default extract(year from (now() at time zone 'Europe/Belgrade'))::int)
returns numeric language sql stable security invoker set search_path = public, pg_temp as $$
  with p as (
    select p.*, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(p.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(
             (select count(*) from generate_series(greatest(q.start_date, make_date(yr, 1, 1)),
                                                   least(q.end_date, make_date(yr, 12, 31)), interval '1 day') d
              where extract(isodow from d) < 6
                and not exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country
                                where rr.id = p.restaurant_id and ph.day = d::date)))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'), 0)
  from p
$$;
revoke execute on function public.leave_left(uuid, int) from public, anon;
grant execute on function public.leave_left(uuid, int) to authenticated;

-- 7 ------------------------------------------------------------------------------------------------
-- Runs with the owner's rights so shifts in other restaurants count, but only for a manager of this one,
-- and it only names people rostered here.
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security definer set search_path = public, pg_temp as $$
  with r as (select app.rules(rid) as j where app.rules_on(rid) and app.is_manager(rid)),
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
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.start_at < s.start_at) as prev_end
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
    and app.real_minutes(gp.prev_end, gp.start_at) < 720
  union all
  select o.person_id, p.full_name, o.work_date,
         case when o.restaurant_id = rid then 'overlaps another shift' else 'overlaps a shift in another restaurant' end
  from ovl o join public.people p on p.id = o.person_id
  where o.work_date between week and week + 6 and o.prev_end is not null and o.start_at < o.prev_end
    and app.is_manager(rid)
  union all
  select rs.person_id, p.full_name, null::date,
         format('longest rest this week is %s h; at least 36 h in a row is needed (24 h + 12 h)', round(rs.longest::numeric, 1))
  from rest rs cross join r join public.people p on p.id = rs.person_id
  where rs.longest < 36
  union all
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  where wk.restaurant_id = rid and app.is_manager(rid)
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead (48 h only in exceptional cases)',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$$;
revoke execute on function public.rota_warnings(uuid, date) from public, anon;
grant execute on function public.rota_warnings(uuid, date) to authenticated;

-- 11 -----------------------------------------------------------------------------------------------
create index if not exists requests_person_status on public.requests (person_id, status);
alter function public.report(date, date) set jit = off;
alter function app.build_daily_summary(date) set jit = off;
