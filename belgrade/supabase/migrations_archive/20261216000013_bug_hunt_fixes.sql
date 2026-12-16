-- Fixes from the bug hunt (15 Dec 2026). Safe to run more than once.
--  Access: deleting people or departments to get round rank rules, moving confirmed hours onto yourself,
--          removing the last owner, PIN sign-in hints and lock-outs, PINs on email accounts.
--  Clock:  early-morning clock-ins filed to the day before, a forgotten clock-out blocking the next clock-in.
--  Labour: holidays split at midnight, overtime counted per person across restaurants, premiums for salaried
--          staff, labour % shown before hours are confirmed, breaks longer than the shift, holidays in leave.
--  Report: card differences, tips and incidents reach the control centre; long ranges are refused, not cut.
--  Rota:   split shifts are not a rest problem; overlapping shifts are.

-- ===========================================================================
-- ACCESS
-- ===========================================================================

-- Deleting a person: only someone ranked above them (or the owner), never yourself.
create or replace function app.guard_people_delete() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return old; end if;
  if old.id = app.me() then
    raise exception 'You cannot delete your own record' using errcode = '42501';
  end if;
  if not app.is_owner() and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot delete someone at your level or above' using errcode = '42501';
  end if;
  return old;
end $$;
drop trigger if exists guard_people_delete on public.people;
create trigger guard_people_delete before delete on public.people
  for each row execute function app.guard_people_delete();

-- Deleting a department no longer silently removes a manager's role.
do $$
declare c text;
begin
  select conname into c from pg_constraint
   where conrelid = 'public.role_assignments'::regclass and contype = 'f'
     and conkey = array[(select attnum from pg_attribute where attrelid = 'public.role_assignments'::regclass and attname = 'edits_rota_department')];
  if c is not null then execute format('alter table public.role_assignments drop constraint %I', c); end if;
  alter table public.role_assignments add constraint role_assignments_edits_rota_department_fkey
    foreign key (edits_rota_department) references public.departments(id) on delete restrict;
end $$;

-- The owner level can never disappear: not the last one, and nobody removes their own.
create or replace function app.guard_owner_role() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if old.role <> 'owner' then return coalesce(new, old); end if;
  if tg_op = 'UPDATE' and new.role = 'owner' and new.person_id = old.person_id then return new; end if;
  if not exists (select 1 from public.role_assignments where role = 'owner' and id <> old.id) then
    raise exception 'This is the last owner. Make someone else owner first' using errcode = '42501';
  end if;
  if auth.uid() is not null and old.person_id = app.me() then
    raise exception 'You cannot remove your own owner level. Another owner can' using errcode = '42501';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists guard_owner_role on public.role_assignments;
create trigger guard_owner_role before update or delete on public.role_assignments
  for each row execute function app.guard_owner_role();

-- Hours: who, where and which day are fixed once the row exists; a confirmed row cannot be moved.
create or replace function app.guard_hours() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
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

-- PINs only for people who sign in with a PIN, never on someone's email account.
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
  if pin !~ '^[0-9]{4,6}$' then raise exception 'A PIN is 4 to 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%' then
    raise exception 'That PIN is too easy to guess';
  end if;
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, 'SET PIN', jsonb_build_object('person_id', pid));
end $$;

-- PIN sign-in: every lock is twice as long as the last (15 min up to 8 hours) until a good PIN or a reset;
-- every sign-in is in the audit log. The edge function gives the same answer for every failure.
alter table public.staff_pins add column if not exists lock_count int not null default 0;

create or replace function public.pin_login(rcode text, uname text, upin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;   -- lock ran out: fresh count
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '8 hours', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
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

-- Signed-out visitors cannot call these (PUBLIC kept them callable before).
revoke execute on function public.rota_warnings(uuid, date), public.cancel_request(uuid),
                           public.agree_swap(uuid), public.leave_left(uuid, int) from public, anon;
grant execute on function public.rota_warnings(uuid, date), public.cancel_request(uuid),
                          public.agree_swap(uuid), public.leave_left(uuid, int) to authenticated;

-- Requests: no asking twice for the same days, and staff cannot ask for days already gone.
create or replace function app.guard_requests() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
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
  return new;
end $$;
drop trigger if exists guard_requests on public.requests;
create trigger guard_requests before insert on public.requests
  for each row execute function app.guard_requests();

-- ===========================================================================
-- CLOCK
-- ===========================================================================
create or replace function public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if r.latitude is null and not r.clock_anywhere then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if not r.clock_anywhere and (lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180) then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := case when r.latitude is not null and lat is not null and lng is not null
               then app.distance_m(lat, lng, r.latitude, r.longitude) else 0 end;
  if r.clock_anywhere then null;
  elsif coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  if not r.clock_anywhere and dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
    return jsonb_build_object('status', 'too_far', 'distance_m', round(dist), 'radius_m', r.clock_radius_m);
  end if;

  select * into e from public.clock_entries where person_id = pid and out_at is null order by in_at desc limit 1 for update;

  if act = 'in' then
    if e.id is not null and e.in_at > now() - interval '16 hours' then
      return jsonb_build_object('status', 'already_in', 'in_at', e.in_at);
    end if;
    -- Business day: before 06:00 a clock-in belongs to the day before (a night shift running on),
    -- unless the person has a rota shift today that starts within 3 hours (an early start).
    local_in := now() at time zone r.timezone;
    bd := local_in::date;
    if local_in::time < '06:00' and not exists (
         select 1 from public.shifts s
          where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = local_in::date
            and s.start_at between local_in - interval '3 hours' and local_in + interval '3 hours') then
      bd := bd - 1;
    end if;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)));
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(coalesce(acc, 0))
     where id = e.id;
    local_in := date_trunc('minute', e.in_at at time zone r.timezone);
    local_out := date_trunc('minute', now() at time zone r.timezone);
    if local_out <= local_in then local_out := local_in + interval '1 minute'; end if;
    -- the day's unconfirmed rota row for this same shift (starting within 4 hours) takes the clocked times
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and confirmed_by is null and not no_show
       and start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
     order by (source = 'clock'), abs(extract(epoch from (start_at - local_in))) limit 1;
    if hid is not null and not exists (select 1 from public.clock_entries where hours_id = hid) then
      update public.hours set start_at = local_in, end_at = local_out, source = 'clock' where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
      values (rid, pid, e.work_date, local_in, local_out, 0, 'clock')
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock'
      returning id into hid;
    end if;
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round((extract(epoch from (local_out - local_in)) / 3600)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $$;

-- The page and the clock agree: a clock-in older than 16 hours is a forgotten one, not an open one.
create or replace function public.clock_status() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere) order by r.name)
             from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
$$;

-- ===========================================================================
-- LABOUR
-- ===========================================================================

-- A break cannot be as long as the shift (checked on new and changed rows).
alter table public.hours  drop constraint if exists hours_break_fits;
alter table public.hours  add constraint hours_break_fits
  check (no_show or (break_min >= 0 and break_min * interval '1 minute' < end_at - start_at)) not valid;
alter table public.shifts drop constraint if exists shifts_break_fits;
alter table public.shifts add constraint shifts_break_fits
  check (kind <> 'work' or start_at is null or end_at is null or (break_min >= 0 and break_min * interval '1 minute' < end_at - start_at)) not valid;

-- Holiday hours: only the part of the shift that falls on the holiday date.
create or replace view public.hours_detail with (security_invoker = true) as
select h.id, h.restaurant_id, h.person_id, h.work_date,
       case when h.no_show then 0
            else round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2) end as hours,
       case when h.no_show then 0
            else round((app.night_minutes(h.start_at, h.end_at,
                          coalesce((app.rules(h.restaurant_id) ->> 'night_start')::time, '22:00'),
                          coalesce((app.rules(h.restaurant_id) ->> 'night_end')::time, '06:00')) / 60.0)::numeric, 2) end as night_hours,
       case when h.no_show then 0
            else round(least(
                   ((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric,
                   coalesce((select sum(extract(epoch from (least(h.end_at, (ph.day + 1)::timestamp) - greatest(h.start_at, ph.day::timestamp))) / 3600)
                             from public.public_holidays ph join public.restaurants r on r.country = ph.country
                             where r.id = h.restaurant_id and ph.day between h.start_at::date and h.end_at::date
                               and least(h.end_at, (ph.day + 1)::timestamp) > greatest(h.start_at, ph.day::timestamp)), 0)::numeric), 2) end as holiday_hours,
       h.source, h.confirmed_by, h.week_approved_by, h.no_show
from public.hours h;
grant select on public.hours_detail to authenticated;

-- Labour cost per restaurant per day.
--  * Overtime is counted per person across every restaurant they work in that week.
--  * Salaried staff get night, holiday and overtime premiums too, at their hourly equivalent
--    (hourly rate if one is set, otherwise monthly gross / salaried_month_hours, default 173.33).
--    Their base pay stays the daily accrual; overtime hours add base + premium.
create or replace function app.labour(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric,
               unconfirmed_hours numeric, cost numeric, missing_rates int)
language sql stable security definer set search_path = public, pg_temp as $$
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

-- Control centre report: now with card differences, tips and incidents; labour % as soon as there is a cost.
drop function if exists public.report(date, date);
create function public.report(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, business_date date, closed boolean,
               net_sales numeric, covers int, avg_spend numeric, voids_comps numeric, discounts numeric,
               cash_diff numeric, diff_reason text, hours numeric, night_hours numeric,
               labour_cost numeric, labour_pct numeric, sales_per_hour numeric,
               unconfirmed_hours numeric, missing_rates int, labour_target numeric,
               card_diff numeric, card_diff_reason text, tips numeric, incidents text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to))
  select r.id, r.name, lab.work_date, c.id is not null,
         c.net_sales, c.covers,
         case when c.covers > 0 then round(c.net_sales / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.net_sales > 0 and lab.cost > 0 then round(100 * lab.cost / c.net_sales, 1) end,
         case when lab.hours > 0 and c.net_sales is not null then round(c.net_sales / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         (select labour_target_pct from public.group_settings limit 1),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  order by r.name, lab.work_date;
end $$;
revoke execute on function public.report(date, date) from public, anon;
grant execute on function public.report(date, date) to authenticated;

-- Nightly row: labour % as soon as there is a cost.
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
         case when c.net_sales > 0 and lab.cost > 0 then round(100 * lab.cost / c.net_sales, 2) end,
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

-- Annual leave left: public holidays inside the leave are not leave days; the year is Belgrade's.
create or replace function public.leave_left(pid uuid, yr int default extract(year from (now() at time zone 'Europe/Belgrade'))::int)
returns numeric language sql stable security invoker set search_path = public, pg_temp as $$
  select coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric)
       - coalesce((select sum(
             (select count(*) from generate_series(greatest(q.start_date, make_date(yr, 1, 1)),
                                                   least(q.end_date, make_date(yr, 12, 31)), interval '1 day') d
              where extract(isodow from d) < 6
                and not exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country
                                where rr.id = p.restaurant_id and ph.day = d::date)))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'), 0)
  from public.people p where p.id = pid
$$;
revoke execute on function public.leave_left(uuid, int) from public, anon;
grant execute on function public.leave_left(uuid, int) to authenticated;

-- ===========================================================================
-- ROTA WARNINGS: rest is measured from the last shift of an earlier day (split shifts are allowed);
-- shifts that overlap are always flagged.
-- ===========================================================================
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security invoker set search_path = public, pg_temp as $$
  with r as (select app.rules(rid) as j where app.rules_on(rid)),
  s as (
    select sh.person_id, sh.work_date, sh.start_at, sh.end_at,
           (extract(epoch from (sh.end_at - sh.start_at)) / 60 - sh.break_min) / 60.0 as h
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
  -- less than 12 hours' rest between working days (Art. 66)
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((extract(epoch from (gp.start_at - gp.prev_end)) / 3600)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date >= week and gp.prev_end is not null and gp.start_at > gp.prev_end
    and gp.start_at - gp.prev_end < interval '12 hours'
  union all
  -- two shifts at the same time (always shown)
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
