-- Fixes from the expert board review (14 Dec 2026).
-- Closes: manager takeover of higher records, linking before the email is confirmed, roles granted
-- across restaurants or above the giver's own, pay and hours written for another restaurant's people,
-- unlocking locked weeks, approving your own pay, hours or leave, editing decided requests and pay changes,
-- rewriting who closed the day, PIN lock that never resets, and leavers keeping access.
-- Safe to run more than once.

-- ---------------------------------------------------------------------------
-- Role ranks
-- ---------------------------------------------------------------------------
create or replace function app.role_rank(r public.app_role) returns int
language sql immutable as $$
  select case r when 'staff' then 0 when 'manager' then 1 when 'gm' then 2
                when 'area_manager' then 3 when 'group_hr' then 4 when 'owner' then 5 end
$$;

-- The signed-in person's highest rank that applies to a restaurant (group-wide roles apply everywhere).
create or replace function app.my_rank(rid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(max(app.role_rank(ra.role)), -1)
  from public.role_assignments ra join public.people p on p.id = ra.person_id
  where p.user_id = auth.uid() and (ra.restaurant_id is null or ra.restaurant_id = rid)
    and (ra.role = 'staff' or app.strong_session())
$$;

-- A person's highest rank anywhere.
create or replace function app.person_rank(pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(max(app.role_rank(role)), 0) from public.role_assignments where person_id = pid
$$;

-- ---------------------------------------------------------------------------
-- People: only safe columns can be changed through the API; the sign-in link never.
-- ---------------------------------------------------------------------------
revoke insert, update on public.people from authenticated;
grant insert (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, end_date, annual_leave_days)
  on public.people to authenticated;
grant update (department_id, full_name, email, phone, employment_type, start_date, end_date, annual_leave_days)
  on public.people to authenticated;

create or replace function app.guard_people() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;            -- database owner, migrations, service jobs
  -- The sign-in link is set only by the database's own linking functions, which raise this flag.
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    new.user_id := null;
    return new;
  end if;
  -- Nobody edits the record of someone ranked at or above them, except their own record and the owner.
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.is_hr(old.restaurant_id) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me() then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $$;

drop trigger if exists guard_people on public.people;
create trigger guard_people before insert or update on public.people
  for each row execute function app.guard_people();

-- One record per email address, so a sign-in can only ever match one person.
create unique index if not exists people_email_unique on public.people (lower(trim(email))) where email is not null;

-- ---------------------------------------------------------------------------
-- Sign-in linking: only once the email address is confirmed.
-- ---------------------------------------------------------------------------
create or replace function app.link_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.email_confirmed_at is null then return new; end if;
  if exists (select 1 from public.people where user_id = new.id) then return new; end if;
  perform set_config('app.linking', 'on', true);
  update public.people
     set user_id = new.id
   where user_id is null
     and email is not null
     and lower(trim(email)) = lower(trim(new.email));
  perform set_config('app.linking', 'off', true);
  return new;
end $$;

drop trigger if exists link_person on auth.users;
create trigger link_person after insert on auth.users
  for each row execute function app.link_new_user();
drop trigger if exists link_person_confirmed on auth.users;
create trigger link_person_confirmed after update of email_confirmed_at on auth.users
  for each row when (old.email_confirmed_at is null and new.email_confirmed_at is not null)
  execute function app.link_new_user();

create or replace function public.link_me() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare em text;
begin
  select email into em from auth.users where id = auth.uid() and email_confirmed_at is not null;
  if em is null then return; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set user_id = auth.uid()
   where user_id is null and lower(trim(email)) = lower(trim(em))
     and not exists (select 1 from public.people where user_id = auth.uid());
  perform set_config('app.linking', 'off', true);
end $$;

create or replace function app.unlink_pin_account() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role <> 'staff' then
    perform set_config('app.linking', 'on', true);
    update public.people set user_id = null
     where id = new.person_id
       and user_id in (select id from auth.users where email like '%@pin.lafayette.rs');
    perform set_config('app.linking', 'off', true);
    delete from public.staff_pins where person_id = new.person_id;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------------
-- Leavers: past their last day they belong nowhere.
-- ---------------------------------------------------------------------------
create or replace function app.is_member(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people where user_id = auth.uid() and restaurant_id = rid
                   and (end_date is null or end_date >= current_date))
      or (exists (select 1 from public.people where user_id = auth.uid()
                    and (end_date is null or end_date >= current_date))
          and app.has_role(rid, enum_range(null::public.app_role)))
$$;

-- ---------------------------------------------------------------------------
-- Roles: only below your own rank, only to people of that restaurant (group roles: group HR or owner).
-- ---------------------------------------------------------------------------
create or replace function app.can_grant(pid uuid, r public.app_role, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when app.is_owner() then true
    when rid is null then app.has_role(null, array['group_hr']::public.app_role[]) and app.role_rank(r) < 4
    else app.is_hr(rid)
         and app.role_rank(r) < app.my_rank(rid)
         and (exists (select 1 from public.people where id = pid and restaurant_id = rid)
              or app.has_role(null, array['group_hr']::public.app_role[]))
  end
$$;

drop policy if exists hr_write on public.role_assignments;
create policy hr_write on public.role_assignments for all to authenticated
  using (app.can_grant(person_id, role, restaurant_id))
  with check (app.can_grant(person_id, role, restaurant_id));

-- ---------------------------------------------------------------------------
-- Pay rates and hours: only for people who work in that restaurant.
-- ---------------------------------------------------------------------------
create or replace function app.works_at(pid uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people where id = pid and restaurant_id = rid)
      or exists (select 1 from public.role_assignments where person_id = pid and restaurant_id = rid)
$$;

create or replace function app.week_locked(rid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.rota_weeks
                 where restaurant_id = rid and week_start = d - (extract(isodow from d)::int - 1) and status = 'locked')
$$;

drop policy if exists hr_all on public.pay_rates;
create policy hr_all on public.pay_rates for all to authenticated
  using (app.is_hr(restaurant_id))
  with check (app.is_hr(restaurant_id) and app.works_at(person_id, restaurant_id));

drop policy if exists manager_write on public.hours;
create policy manager_write on public.hours for all to authenticated
  using (app.is_manager(restaurant_id) and (not app.week_locked(restaurant_id, work_date) or app.is_hr(restaurant_id)))
  with check (app.is_manager(restaurant_id) and app.works_at(person_id, restaurant_id)
              and (not app.week_locked(restaurant_id, work_date) or app.is_hr(restaurant_id)));

-- Confirming hours: always recorded as the person who did it, never on your own hours.
create or replace function app.guard_hours() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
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

drop trigger if exists guard_hours on public.hours;
create trigger guard_hours before insert or update on public.hours
  for each row execute function app.guard_hours();

-- ---------------------------------------------------------------------------
-- Locked weeks stay locked, except for HR level.
-- ---------------------------------------------------------------------------
create or replace function app.guard_rota_weeks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if old.status = 'locked' and not app.is_hr(old.restaurant_id) then
    raise exception 'This week is locked. Ask the GM to unlock it' using errcode = '42501';
  end if;
  return coalesce(new, old);
end $$;

drop trigger if exists guard_rota_weeks on public.rota_weeks;
create trigger guard_rota_weeks before update or delete on public.rota_weeks
  for each row execute function app.guard_rota_weeks();

-- ---------------------------------------------------------------------------
-- Pay changes: decided once, by someone else, without changing what was asked.
-- ---------------------------------------------------------------------------
alter table public.pay_changes drop constraint if exists pay_changes_not_own;
alter table public.pay_changes add constraint pay_changes_not_own
  check (decided_by is null or decided_by <> person_id) not valid;

drop policy if exists hr_decide on public.pay_changes;
create policy hr_decide on public.pay_changes for update to authenticated
  using (app.is_hr(restaurant_id) and requested_by <> app.me() and person_id <> app.me() and status = 'pending')
  with check (app.is_hr(restaurant_id) and requested_by <> app.me() and person_id <> app.me() and decided_by = app.me());

create or replace function app.guard_pay_changes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  new.decided_at := now();
  return new;
end $$;

drop trigger if exists guard_pay_changes on public.pay_changes;
create trigger guard_pay_changes before update on public.pay_changes
  for each row execute function app.guard_pay_changes();

-- ---------------------------------------------------------------------------
-- Requests: decided once; only the decision can change; the decider is whoever decides.
-- ---------------------------------------------------------------------------
drop policy if exists manager_decide on public.requests;
create policy manager_decide on public.requests for update to authenticated
  using (app.is_manager(restaurant_id) and person_id <> app.me() and status = 'pending')
  with check (app.is_manager(restaurant_id) and person_id <> app.me() and status in ('approved', 'declined'));

create or replace function app.guard_requests() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at, new.note, new.created_at)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id, old.swap_agreed_at, old.note, old.created_at) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  new.decided_by := app.me();
  new.decided_at := now();
  return new;
end $$;

drop trigger if exists guard_requests on public.requests;
create trigger guard_requests before update on public.requests
  for each row execute function app.guard_requests();

-- ---------------------------------------------------------------------------
-- Close the day: who closed never changes; the witness works in that restaurant.
-- ---------------------------------------------------------------------------
create or replace function app.guard_closes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  if new.witness_id is not null and not app.works_at(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  return new;
end $$;

drop trigger if exists guard_closes on public.daily_closes;
create trigger guard_closes before insert or update on public.daily_closes
  for each row execute function app.guard_closes();

-- ---------------------------------------------------------------------------
-- PIN sign-in: a lock that has run out starts the count again.
-- ---------------------------------------------------------------------------
create or replace function public.pin_login(rcode text, uname text, upin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= current_date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= current_date)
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
           locked_until = case when tries + 1 >= 5 then now() + interval '15 minutes' end
     where person_id = p.id;
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  update public.staff_pins set failed = 0, locked_until = null where person_id = p.id;
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $$;
revoke all on function public.pin_login(text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Rules switch, rule packs, holidays and departments are now in the audit log too.
-- ---------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['rule_packs', 'public_holidays', 'departments', 'group_settings', 'restaurants'] loop
    if exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = t)
       and not exists (select 1 from pg_trigger where tgname = 'audit' and tgrelid = ('public.' || t)::regclass) then
      execute format('create trigger audit after insert or update or delete on public.%I for each row execute function app.audit()', t);
    end if;
  end loop;
end $$;
