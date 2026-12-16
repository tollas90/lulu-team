-- Simplify step 2 (16 Dec): fewer steps for managers, decided by the owner (simplify board decisions 1, 2, 7, 8, 9).
-- 1. Fixed access levels: the access grid and per-person extras no longer change anything. "Acting manager until a date":
--    a GM can make one of their team manager at their own restaurant for up to 3 months.
-- 2. Shift lead: a tick on a team member. With their PIN they see the day, clock people out and mark no-shows.
--    No money, no confirming hours.
-- 7. Weeks lock by themselves on the payroll cut-off day (when every hour is confirmed), and when HR closes the month.
-- 8. Clean clock-ins confirm themselves; only exceptions wait for a manager (late, left early, stayed long, no clock-in,
--    off the rota, over 12 h).
-- 9. A GM can lend their staff to another restaurant of the same employer, for dated shifts (up to 3 months).
-- Also: sickness is a notice (approved straight away), and a swap the colleague agrees to applies by itself.

---------------------------------------------------------------------------------------------------------------
-- 1. Fixed levels: extras stop counting, the grid and extras can no longer be edited from the app.
---------------------------------------------------------------------------------------------------------------
alter table public.people add column if not exists shift_lead boolean not null default false;
alter table public.people add column if not exists is_system boolean not null default false;
grant update (shift_lead) on public.people to authenticated;

create or replace function app.is_shift_lead(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people p
                  where p.user_id = auth.uid() and p.shift_lead and p.restaurant_id = rid
                    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
$$;

create or replace function app.access(rid uuid, p_area text)
returns smallint language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(greatest(
    (select max(ap.level)
       from public.role_assignments ra
       join public.people p on p.id = ra.person_id
       join public.access_presets ap on ap.role = ra.role::text and ap.area = p_area
      where p.user_id = auth.uid()
        and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
        and app.role_live(ra)
        and (ra.restaurant_id is null or ra.restaurant_id = rid)
        -- PIN sign-ins (no second step) only ever get the Team basics, whatever the Team preset says
        and ((ra.role = 'staff' and p_area in ('own', 'rota_view')) or app.strong_session())),
    -- a shift lead sees the whole day and the clock (no pay, no confirming), also with their PIN
    case when p_area in ('rota_view', 'hours') and app.is_shift_lead(rid) then 1 end
  ), 0)::smallint
$$;

do $$
begin
  revoke execute on function public.set_access_preset(text, text, int) from authenticated;
exception when others then raise notice 'set_access_preset: %', sqlerrm; end $$;
do $$
begin
  revoke execute on function public.reset_access_presets() from authenticated;
exception when others then raise notice 'reset_access_presets: %', sqlerrm; end $$;
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('grant_extra_access', 'remove_extra_access', 'set_access_preset', 'reset_access_presets') loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- Only HR or the GM of the restaurant ticks "shift lead"; "is_system" is never set from the app.
create or replace function app.guard_people_simplify()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if new.is_system is distinct from (case when tg_op = 'UPDATE' then old.is_system else false end) then
    raise exception 'This is set by the system' using errcode = '42501';
  end if;
  if new.shift_lead is distinct from (case when tg_op = 'UPDATE' then old.shift_lead else false end)
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who is a shift lead' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_simplify on public.people;
create trigger guard_people_simplify before insert or update on public.people
  for each row execute function app.guard_people_simplify();

---------------------------------------------------------------------------------------------------------------
-- 1 + 9. Acting manager (own restaurant) and lending staff (same employer), dated, by the GM.
---------------------------------------------------------------------------------------------------------------
create or replace function app.can_lend(pid uuid, r public.app_role, rid uuid, v_from date, v_until date)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select v_until is not null
     and v_until - coalesce(v_from, (now() at time zone 'Europe/Belgrade')::date) between 0 and 92
     and pid <> app.me()
     and exists (
       select 1 from public.people p
         join public.restaurants home on home.id = p.restaurant_id
         join public.restaurants there on there.id = rid
        where p.id = pid and not p.is_system
          and app.my_rank(p.restaurant_id) >= app.role_rank('gm')
          and (
            -- acting manager at their own restaurant
            (r = 'manager' and rid = p.restaurant_id)
            -- lent as team to another restaurant of the same employer
            or (r = 'staff' and rid <> p.restaurant_id and there.kind = 'restaurant'
                and coalesce(p.employer_id, home.company_id) is not distinct from there.company_id)))
$$;

drop policy if exists gm_lend on public.role_assignments;
create policy gm_lend on public.role_assignments for all to authenticated
  using (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until))
  with check (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until));

-- Group HR sees every loan and acting manager in one list.
create or replace function public.loans() returns table (
  id uuid, person_id uuid, full_name text, home text, role public.app_role, restaurant text, valid_from date, valid_until date)
language sql stable security definer set search_path = public, pg_temp as $$
  select ra.id, p.id, p.full_name, home.name, ra.role, there.name, ra.valid_from, ra.valid_until
  from public.role_assignments ra
  join public.people p on p.id = ra.person_id
  join public.restaurants home on home.id = p.restaurant_id
  join public.restaurants there on there.id = ra.restaurant_id
  where ra.valid_until is not null and ra.valid_until >= (now() at time zone 'Europe/Belgrade')::date - 31
    and (app.is_group_hr() or app.is_owner() or app.can(p.restaurant_id, 'hr_records', 2) or app.can(ra.restaurant_id, 'hr_records', 2))
  order by ra.valid_until desc, p.full_name
$$;
revoke all on function public.loans() from public, anon;
grant execute on function public.loans() to authenticated;

---------------------------------------------------------------------------------------------------------------
-- 2. Shift lead: clock someone out, mark a no-show (no pay, no confirming).
---------------------------------------------------------------------------------------------------------------
do $$
declare src text;
begin
  select pg_get_functiondef('public.close_clock_entry(uuid, timestamp)'::regprocedure) into src;
  src := replace(src, 'if not app.can(e.restaurant_id, ''hours'', 2) then',
                      'if not (app.can(e.restaurant_id, ''hours'', 2) or app.is_shift_lead(e.restaurant_id)) then');
  if position('is_shift_lead' in src) = 0 then raise exception 'patch failed: close_clock_entry'; end if;
  execute src;
end $$;

create or replace function public.mark_no_show(pid uuid, rid uuid, day date, why text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare sh record; hid uuid;
begin
  if not (app.can(rid, 'hours', 2) or app.is_shift_lead(rid)) then
    raise exception 'Only a manager or the shift lead can mark a no-show' using errcode = '42501';
  end if;
  if pid = app.me() then raise exception 'Someone else marks your own no-show' using errcode = '42501'; end if;
  if app.week_locked(rid, day) then raise exception 'The week of % is locked', to_char(day, 'DD.MM.YYYY') using errcode = '42501'; end if;
  if exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid) then
    raise exception 'This person clocked in that day' using errcode = '23514';
  end if;
  select * into sh from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = day and s.kind = 'work'
   order by s.start_at limit 1;
  if sh is null then raise exception 'This person has no shift that day' using errcode = '23514'; end if;
  select id into hid from public.hours where person_id = pid and work_date = day and start_at = sh.start_at;
  if hid is null then
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
    values (rid, pid, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), 'rota', true, nullif(trim(why), ''))
    returning id into hid;
  else
    update public.hours set no_show = true, note = coalesce(nullif(trim(why), ''), note) where id = hid;
  end if;
  return hid;
end $$;
revoke all on function public.mark_no_show(uuid, uuid, date, text) from public, anon;
grant execute on function public.mark_no_show(uuid, uuid, date, text) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- 8. Clean clock-ins confirm themselves (by the "Automatic check", a system person who never signs in).
---------------------------------------------------------------------------------------------------------------
-- Dated long ago (start and end 1 Jan 2000) so it never shows in staff lists, alerts or payroll.
insert into public.people (restaurant_id, full_name, employment_type, off_rota, is_system, start_date, end_date)
select r.id, 'Automatic check', 'employee', true, true, '2000-01-01', '2000-01-01'
from public.restaurants r
where r.kind = 'head_office' and not exists (select 1 from public.people where is_system)
order by r.name limit 1;

create or replace function app.system_person() returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select id from public.people where is_system order by created_at limit 1
$$;

-- What makes a row "clean": on the rota, clocked in and out, in at most 5 minutes late, out no more than
-- 10 minutes early or 15 minutes late, at most 12 hours.
create or replace function app.hours_clean(h public.hours) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select not coalesce(h.no_show, false) and h.clock_in is not null and h.clock_out is not null and h.rota_start is not null
     and h.clock_in <= h.rota_start + interval '5 minutes'
     and extract(epoch from (h.end_at - h.start_at)) / 3600 - coalesce(h.break_min, 0) / 60.0 <= 12
     and exists (select 1 from public.shifts s
                  where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date
                    and s.kind = 'work' and s.start_at = h.rota_start
                    and h.clock_out >= s.end_at - interval '10 minutes'
                    and h.clock_out <= s.end_at + interval '15 minutes')
$$;

create or replace function app.auto_confirm_hours()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  -- only when the clock writes the row (clocking out), never on a manager's edit
  if current_setting('app.clocking', true) is distinct from 'on' or new.confirmed_by is not null then return new; end if;
  if app.hours_clean(new) and app.system_person() is not null then
    new.confirmed_by := app.system_person();
    new.confirmed_at := now();
  end if;
  return new;
end $$;
-- runs after guard_hours (which checks a person's own confirmations), before zz_hours_calc
drop trigger if exists zy_auto_confirm on public.hours;
create trigger zy_auto_confirm before insert or update on public.hours
  for each row execute function app.auto_confirm_hours();

---------------------------------------------------------------------------------------------------------------
-- Sickness is a notice: approved as soon as it is sent. A swap the colleague agrees to applies by itself.
---------------------------------------------------------------------------------------------------------------
create or replace function app.sick_notice()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind = 'sick' and new.status = 'pending' then
    new.status := 'approved';
    new.decided_at := now();
  end if;
  return new;
end $$;
alter policy own_insert on public.requests
  with check (person_id = app.me() and app.is_member(restaurant_id) and decided_by is null and swap_agreed_at is null
              and (status = 'pending' or (kind = 'sick' and status = 'approved')));
drop trigger if exists zz_sick_notice on public.requests;
create trigger zz_sick_notice before insert on public.requests for each row execute function app.sick_notice();

create or replace function public.agree_swap(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.requests set swap_agreed_at = now()
  where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you'; end if;
  -- agreed: the shift moves straight away. If it cannot (a clash, a locked week), it waits for the manager.
  begin
    perform set_config('app.auto_decide', 'on', true);
    update public.requests set status = 'approved' where id = req;
    perform set_config('app.auto_decide', 'off', true);
  exception when others then
    perform set_config('app.auto_decide', 'off', true);
    raise notice 'Swap % waits for the manager: %', req, sqlerrm;
  end;
end $$;

do $$
declare src text;
begin
  select pg_get_functiondef('app.guard_requests_decide()'::regprocedure) into src;
  src := replace(src, 'and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception ''Only someone ranked above this person can decide their request''',
    'and not app.outranks(new.person_id, new.restaurant_id)
     and not (current_setting(''app.auto_decide'', true) = ''on'' and new.kind = ''swap'' and new.status = ''approved'') then
    raise exception ''Only someone ranked above this person can decide their request''');
  src := replace(src, '    new.decided_by := app.me();
    new.decided_at := now();
  elsif',
    '    new.decided_by := case when current_setting(''app.auto_decide'', true) = ''on'' then null else app.me() end;
    new.decided_at := now();
  elsif');
  if position('app.auto_decide'', true) = ''on'' and new.kind' in src) = 0 or position('then null else app.me()' in src) = 0 then
    raise exception 'patch failed: guard_requests_decide'; end if;
  execute src;
  select pg_get_functiondef('app.apply_swap()'::regprocedure) into src;
  src := replace(src, 'if auth.uid() is not null and new.swap_person_id = app.me() then',
                      'if auth.uid() is not null and new.swap_person_id = app.me() and current_setting(''app.auto_decide'', true) is distinct from ''on'' then');
  if position('auto_decide' in src) = 0 then raise exception 'patch failed: apply_swap'; end if;
  execute src;
end $$;

---------------------------------------------------------------------------------------------------------------
-- 7. Weeks lock by themselves.
---------------------------------------------------------------------------------------------------------------
create or replace function app.week_clean(rid uuid, wk date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and not coalesce(h.no_show, false)
                       and h.work_date between wk and wk + 6)
     and not exists (select 1 from public.clock_entries c where c.restaurant_id = rid and c.out_at is null
                       and c.work_date between wk and wk + 6)
$$;

-- Lock one ended week (adds the week row if the week never had a rota). Returns true when it is locked now.
create or replace function app.lock_week(rid uuid, wk date) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if wk + 6 >= (now() at time zone 'Europe/Belgrade')::date or not app.week_clean(rid, wk) then return false; end if;
  insert into public.rota_weeks (restaurant_id, week_start, status, locked_at)
  values (rid, wk, 'locked', now())
  on conflict (restaurant_id, week_start) do update set status = 'locked', locked_at = coalesce(public.rota_weeks.locked_at, now())
    where public.rota_weeks.status <> 'locked';
  return true;
end $$;
revoke all on function app.lock_week(uuid, date) from public, anon, authenticated;

-- Nightly: every week whose payroll cut-off day has come is locked, if all its hours are confirmed.
create or replace function app.auto_lock_weeks() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0; w record; today date := (now() at time zone 'Europe/Belgrade')::date;
        cut int := coalesce((select payroll_cutoff_day from public.group_settings limit 1), 5);
begin
  for w in
    select distinct h.restaurant_id as rid, (h.work_date - (extract(isodow from h.work_date)::int - 1))::date as wk
    from public.hours h
    where h.work_date >= today - 120 and h.work_date < today - 6
  loop
    if today >= (date_trunc('month', w.wk + 6) + interval '1 month')::date + cut - 1
       and not exists (select 1 from public.rota_weeks x where x.restaurant_id = w.rid and x.week_start = w.wk and x.status = 'locked')
       and app.lock_week(w.rid, w.wk) then
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function app.auto_lock_weeks() from public, anon, authenticated;

-- Closing the month locks its ended weeks first (they must be clean); then the old checks run.
do $$
declare src text;
begin
  select pg_get_functiondef('public.close_payroll_month(uuid, date)'::regprocedure) into src;
  src := replace(src, '  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1)',
    '  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval ''1 month - 1 day'')::date, interval ''7 days'') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1)');
  src := replace(src, '''% week(s) with hours in this month are not locked yet. Lock them first''',
                      '''% week(s) with hours in this month still have hours to confirm or someone clocked in. Sort them on End of day first''');
  if position('app.lock_week' in src) = 0 or position('Sort them on End of day' in src) = 0 then raise exception 'patch failed: close_payroll_month'; end if;
  execute src;
end $$;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-autolock';
  perform cron.schedule('belgrade-autolock', '15 4 * * *', 'select app.auto_lock_weeks()');
exception when others then
  raise notice 'Auto-lock schedule not set here (%). On Supabase it needs pg_cron.', sqlerrm;
end $$;
