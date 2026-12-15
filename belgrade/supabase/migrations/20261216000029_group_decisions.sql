-- Owner decisions after the ecosystem review (15 Dec 2026, Zsolt: "all agreed, fix everything").
--  1. Each person has an employer (a company with PIB); restaurants belong to a company.
--  2. A cover shift is paid for by the restaurant where it is worked, at the person's own rate; payroll stays with
--     the employer and a monthly recharge list shows what one company owes another.
--  3. The GM does day-to-day HR; a pay rate set by anyone but group HR waits for group HR's approval,
--     and only group HR approves pay items and gives access levels.
--  4. Pay, rates, leave, hours and the weekly sign-off are approved only by someone ranked above the person.
--  5. Supervisor level (email plus passkey or 2-step code).
--  6. The GM (and area manager) can reopen a locked week until the payroll cut-off; after it only HR.
--  7. Hours are paid from the rota start (or a later clock-in) to the real clock-out, rounded to 15 minutes;
--     an early start is paid only when a manager approves it.
--  8. Notifications: an in-app list plus web push (SMS later).
-- 11. A head office line, separate from the restaurants.
-- 13. New starters can't be put on the rota or clock in until the contract is signed and CROSO is done (HR can override).
-- And from the review's priorities: "also works at" with dates, one salary per person, transfer between restaurants,
-- open shifts to cover after sickness or leave, month close for payroll, split shifts each with their own clock-in,
-- no "back to draft" once a week has started, and adding a restaurant without a developer.

---------------------------------------------------------------------------------------------------------------
-- Ranks: supervisor sits between team and manager.
---------------------------------------------------------------------------------------------------------------
create or replace function app.role_rank(r public.app_role) returns int
language sql immutable as $$
  select case r::text when 'staff' then 0 when 'supervisor' then 1 when 'manager' then 2 when 'gm' then 3
                      when 'area_manager' then 4 when 'group_hr' then 5 when 'ceo' then 6 when 'owner' then 7 end
$$;

---------------------------------------------------------------------------------------------------------------
-- "Also works at": access in a restaurant can have a first and a last day (cover, acting manager, area manager).
---------------------------------------------------------------------------------------------------------------
alter table public.role_assignments add column if not exists valid_from date, add column if not exists valid_until date;
alter table public.role_assignments drop constraint if exists role_assignments_dates_ok;
alter table public.role_assignments add constraint role_assignments_dates_ok
  check (valid_until is null or valid_from is null or valid_until >= valid_from);

create or replace function app.role_live(ra public.role_assignments) returns boolean
language sql stable as $$
  select (ra.valid_from is null or ra.valid_from <= (now() at time zone 'Europe/Belgrade')::date)
     and (ra.valid_until is null or ra.valid_until >= (now() at time zone 'Europe/Belgrade')::date)
$$;

create or replace function app.has_role(rid uuid, roles public.app_role[])
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra)
      and (ra.role = any (roles) or (ra.role::text = 'ceo' and 'owner'::public.app_role = any (roles)))
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
      and (ra.role = 'staff' or app.strong_session())
  )
$$;

create or replace function app.my_rank(rid uuid)
returns integer language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(max(app.role_rank(ra.role)), -1)
  from public.role_assignments ra join public.people p on p.id = ra.person_id
  where p.user_id = auth.uid() and (ra.restaurant_id is null or ra.restaurant_id = rid)
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and app.role_live(ra)
    and (ra.role = 'staff' or app.strong_session())
$$;

create or replace function app.person_rank(pid uuid)
returns integer language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(max(app.role_rank(ra.role)), 0) from public.role_assignments ra where ra.person_id = pid and app.role_live(ra)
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
    (select max(x.level)
       from public.access_extras x
       join public.people p on p.id = x.person_id
      where p.user_id = auth.uid() and x.restaurant_id = rid and x.area = p_area
        and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
        and (x.until is null or x.until >= (now() at time zone 'Europe/Belgrade')::date)
        and app.strong_session())
  ), 0)::smallint
$$;

create or replace function app.works_at(pid uuid, rid uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people where id = pid and restaurant_id = rid)
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid and app.role_live(ra))
$$;

-- Group-level HR: group HR, CEO or owner given for every restaurant.
create or replace function app.is_group_hr()
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid() and ra.restaurant_id is null and ra.role::text in ('group_hr', 'ceo', 'owner')
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra) and app.strong_session())
$$;

-- Decision 4: an approver must rank above the person (the owner can approve anyone but themself).
create or replace function app.outranks(pid uuid, rid uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select pid is distinct from app.me() and (app.is_owner() or app.my_rank(rid) > app.person_rank(pid))
$$;

create or replace function app.can_grant(pid uuid, r public.app_role, rid uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when app.is_ceo() then app.role_rank(r) <= 5
    -- decision 3: access levels are given by group HR (a GM can no longer make managers)
    when not app.is_group_hr() then false
    else app.role_rank(r) < app.my_rank(rid) and app.role_rank(r) < 5
  end
$$;

create or replace function app.check_void_approver()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare lim numeric;
begin
  if auth.uid() is null or new.void_approver_id is null then return new; end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or new.void_approver_id is distinct from old.void_approver_id
          or row(new.voids, new.comps) is distinct from row(old.voids, old.comps))
     and (new.void_approver_id = coalesce(new.closed_by, app.me()) or new.void_approver_id = app.me()
          or app.person_rank(new.void_approver_id) < 2) then
    raise exception 'The approver must be a manager, and not the person closing' using errcode = '23514';
  end if;
  return new;
end $$;

-- Decision 3: access levels are given by group HR, not by the GM.
CREATE OR REPLACE FUNCTION app.access_default(p_role text, p_area text)
 RETURNS smallint
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select ((case p_area
    --                         staff sup mgr gm area hr ceo owner
    when 'own'            then '{2,2,2,2,2,2,2,2}'
    when 'rota_view'      then '{1,1,2,2,2,1,2,2}'
    when 'rota_edit'      then '{0,1,2,2,2,0,2,2}'
    when 'hours'          then '{0,1,2,2,2,1,2,2}'
    when 'end_of_day'     then '{0,1,2,2,2,1,2,2}'
    when 'sales'          then '{0,0,1,2,2,0,2,2}'
    when 'labour'         then '{0,0,1,2,2,2,2,2}'
    when 'pay'            then '{0,0,0,2,0,2,2,2}'
    when 'hr_records'     then '{0,0,1,2,1,2,2,2}'
    when 'payroll'        then '{0,0,0,2,0,2,2,2}'
    when 'control_centre' then '{0,0,1,2,2,1,2,2}'
    when 'group'          then '{0,0,0,0,1,1,2,2}'
    when 'access'         then '{0,0,0,0,0,2,2,2}'   -- decision 3: group HR gives levels
  end)::smallint[])[array_position(array['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'], p_role)]
$function$;

-- Supervisor presets (Team basics plus their own department's rota, hours and end of day, view level).
insert into public.access_presets (role, area, level)
select 'supervisor', a, app.access_default('supervisor', a)
from unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                  'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
on conflict do nothing;

-- Decision 3: the GM no longer gives access levels (the preset goes to 0 where it was still the old default).
update public.access_presets set level = 0 where role = 'gm' and area = 'access' and level = 1;

---------------------------------------------------------------------------------------------------------------
-- Decision 1: companies and employers. Decision 11: head office.
---------------------------------------------------------------------------------------------------------------
create table if not exists public.companies (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 120),
  pib text check (pib is null or pib ~ '^[0-9]{9}$'),
  mb text check (mb is null or mb ~ '^[0-9]{8}$'),
  address text check (address is null or length(address) <= 200),
  created_at timestamptz not null default now()
);
alter table public.companies enable row level security;
grant select, insert, update, delete on public.companies to authenticated;

alter table public.restaurants add column if not exists company_id uuid references public.companies(id),
  add column if not exists kind text not null default 'restaurant';
alter table public.restaurants drop constraint if exists restaurants_kind_ok;
alter table public.restaurants add constraint restaurants_kind_ok check (kind in ('restaurant', 'head_office'));
alter table public.people add column if not exists employer_id uuid references public.companies(id);
create index if not exists people_employer_idx on public.people (employer_id);

do $$
declare r record; cid uuid;
begin
  for r in select * from public.restaurants where company_id is null and kind = 'restaurant' order by name loop
    insert into public.companies (name, pib)
    values (coalesce(nullif(trim(r.company_name), ''), r.name), r.pib) returning id into cid;
    update public.restaurants set company_id = cid where id = r.id;
  end loop;
  update public.people p set employer_id = rr.company_id from public.restaurants rr
   where rr.id = p.restaurant_id and p.employer_id is null;
end $$;

-- A restaurant opened without a company gets its own (HR fills in PIB and MB).
create or replace function app.default_company() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind = 'restaurant' and new.company_id is null then
    insert into public.companies (name, pib) values (coalesce(nullif(trim(new.company_name), ''), new.name), new.pib)
    returning id into new.company_id;
  end if;
  return new;
end $$;
drop trigger if exists default_company on public.restaurants;
create trigger default_company before insert on public.restaurants for each row execute function app.default_company();

-- Head office: its own line in reports for group people's labour; no takings, no PIN sign-in, no clock-in.
insert into public.restaurants (code, name, slug, location, kind, theme)
select 'LAF-HO', 'Lafayette head office', 'head-office', 'Belgrade', 'head_office', '{}'::jsonb
where not exists (select 1 from public.restaurants where kind = 'head_office');

create policy companies_read on public.companies for select to authenticated
  using (app.is_group_hr()
         or exists (select 1 from public.restaurants r where r.company_id = companies.id and app.can(r.id, 'hr_records', 1))
         or exists (select 1 from public.people p where p.employer_id = companies.id and p.user_id = auth.uid()));
create policy companies_write on public.companies for all to authenticated
  using (app.is_group_hr()) with check (app.is_group_hr());

create or replace function app.default_employer() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' and new.employer_id is null then
    select company_id into new.employer_id from public.restaurants where id = new.restaurant_id;
  end if;
  if tg_op = 'UPDATE' and new.employer_id is distinct from old.employer_id and auth.uid() is not null
     and not (app.is_group_hr() or app.can(old.restaurant_id, 'hr_records', 2)) then
    raise exception 'The employer is changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists default_employer on public.people;
create trigger default_employer before insert or update of employer_id on public.people
  for each row execute function app.default_employer();

-- The door and PIN sign-in list restaurants only (not the head office).
create or replace function public.login_restaurants()
returns table(code text, name text, slug text, location text, theme jsonb)
language sql stable security definer set search_path = public, pg_temp as $$
  select code, name, slug, location, theme from public.restaurants where active and kind = 'restaurant' order by name
$$;

create or replace function public.whoami()
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

-- Opening a restaurant without a developer (owner only).
create or replace function public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid;
begin
  if not app.is_owner() then raise exception 'Only the owner can open a restaurant here' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' or coalesce(trim(p_code), '') = '' then
    raise exception 'Give a name and a short code' using errcode = '23514';
  end if;
  insert into public.restaurants (name, code, slug, location, company_id, kind, theme, active)
  values (trim(p_name), upper(trim(p_code)), nullif(lower(trim(p_slug)), ''), nullif(trim(p_location), ''), p_company,
          'restaurant', '{}'::jsonb, true)
  returning id into rid;
  insert into public.departments (restaurant_id, name, section, sort_order)
  select rid, d.name, d.section, d.o from (values ('Floor', 'foh', 1), ('Bar', 'foh', 2), ('Kitchen', 'boh', 3)) d(name, section, o);
  return rid;
end $$;
revoke execute on function public.add_restaurant(text, text, text, text, uuid) from public, anon;
grant execute on function public.add_restaurant(text, text, text, text, uuid) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Decision 3 and "one salary per person": a rate belongs to the person (wherever they work) and waits for
-- group HR's approval unless group HR set it.
---------------------------------------------------------------------------------------------------------------
alter table public.pay_rates add column if not exists status text not null default 'approved',
  add column if not exists approved_by uuid references public.people(id), add column if not exists approved_at timestamptz,
  add column if not exists reason text;
alter table public.pay_rates drop constraint if exists pay_rates_status_ok;
alter table public.pay_rates add constraint pay_rates_status_ok check (status in ('pending', 'approved', 'rejected'));

-- The person's approved rate on a day (any restaurant: pay follows the contract).
create or replace function app.rate_on(pid uuid, d date)
returns table(hourly_rate numeric, monthly_gross numeric, restaurant_id uuid)
language sql stable rows 1 as $$
  select x.hourly_rate, x.monthly_gross, x.restaurant_id from public.pay_rates x
  where x.person_id = pid and x.status = 'approved' and x.effective_from <= d
  order by x.effective_from desc, x.set_at desc limit 1
$$;

create or replace function app.guard_pay_rates()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if not app.is_owner() then
    if coalesce(new.person_id, old.person_id) = app.me() then
      raise exception 'You cannot set your own pay. HR or the owner does it' using errcode = '42501';
    end if;
    if app.person_rank(coalesce(new.person_id, old.person_id)) >= app.my_rank(coalesce(new.restaurant_id, old.restaurant_id)) then
      raise exception 'You cannot set pay for someone at your level or above' using errcode = '42501';
    end if;
  end if;
  select max(w.week_start) + 6 into last_locked from public.rota_weeks w
   where w.restaurant_id = coalesce(new.restaurant_id, old.restaurant_id) and w.status = 'locked';
  if last_locked is not null and (
       (tg_op <> 'INSERT' and old.effective_from <= last_locked and old.status = 'approved')
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    if old.status = 'approved' and not app.is_group_hr() then
      raise exception 'An approved rate is removed by group HR' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.set_by := app.me();
    new.set_at := now();
    if app.is_group_hr() then
      new.status := 'approved'; new.approved_by := app.me(); new.approved_at := now();
    else
      new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    end if;
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    if not app.is_group_hr() then new.status := 'pending'; end if;
    new.set_by := app.me(); new.set_at := now();
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' or new.status not in ('approved', 'rejected') then
      raise exception 'Only a waiting rate can be approved or turned down' using errcode = '42501';
    end if;
    if not app.is_group_hr() then
      raise exception 'Group HR approves pay rates' using errcode = '42501';
    end if;
    if old.set_by = app.me() and not app.is_owner() then
      raise exception 'Someone else must approve a rate you asked for' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can approve their pay' using errcode = '42501';
    end if;
    new.approved_by := app.me(); new.approved_at := now();
  else
    new.approved_by := old.approved_by; new.approved_at := old.approved_at;
  end if;
  return new;
end $$;

-- Group HR sees and decides rates in every restaurant; others keep the restaurant rules.
drop policy if exists pay_read on public.pay_rates;
create policy pay_read on public.pay_rates for select to authenticated
  using (app.can(restaurant_id, 'pay', 1) or app.is_group_hr());
drop policy if exists pay_write on public.pay_rates;
create policy pay_write on public.pay_rates for all to authenticated
  using (app.can(restaurant_id, 'pay', 2) or app.is_group_hr())
  with check ((app.can(restaurant_id, 'pay', 2) or app.is_group_hr()) and app.works_at(person_id, restaurant_id));

-- Pay items (bonus, advance, deduction...) are decided by group HR, ranked above the person.
drop policy if exists hr_decide on public.pay_changes;
create policy hr_decide on public.pay_changes for update to authenticated
  using (app.is_group_hr() and requested_by <> app.me() and person_id <> app.me() and status = 'pending')
  with check (app.is_group_hr() and app.works_at(person_id, restaurant_id) and requested_by <> app.me()
              and person_id <> app.me() and decided_by = app.me());
drop policy if exists own_or_hr_read on public.pay_changes;
create policy own_or_hr_read on public.pay_changes for select to authenticated
  using (requested_by = app.me() or app.can(restaurant_id, 'payroll', 1) or app.is_group_hr());

create or replace function app.guard_pay_changes()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $$;

---------------------------------------------------------------------------------------------------------------
-- Decision 4: leave, requests and hours are approved by someone ranked above the person.
---------------------------------------------------------------------------------------------------------------
create or replace function app.guard_requests_decide()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
      raise exception 'The week of % is locked. HR can reopen it with a reason',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := app.me();
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $$;

-- A manager recording sickness or leave directly (already approved) must also rank above the person.
create or replace function app.guard_requests_rank()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'approved' and new.person_id <> app.me() and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can record this for them' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_requests_rank on public.requests;
create trigger guard_requests_rank before insert on public.requests for each row execute function app.guard_requests_rank();

---------------------------------------------------------------------------------------------------------------
-- Decision 7: what hours are paid from. The raw clock times are kept beside the paid times.
---------------------------------------------------------------------------------------------------------------
alter table public.hours add column if not exists clock_in timestamp, add column if not exists clock_out timestamp,
  add column if not exists rota_start timestamp, add column if not exists early_ok boolean not null default false;

-- Nearest quarter of an hour.
create or replace function app.q15(t timestamp) returns timestamp
language sql immutable as $$
  select date_trunc('hour', t) + make_interval(mins => (round(extract(minute from t)::numeric / 15) * 15)::int)
$$;

create or replace function app.guard_hours()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  if app.week_locked(new.restaurant_id, new.work_date)
     or (tg_op = 'UPDATE' and app.week_locked(old.restaurant_id, old.work_date)) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- clock times are written only by the clock itself
  if tg_op = 'UPDATE' and row(new.clock_in, new.clock_out, new.rota_start) is distinct from row(old.clock_in, old.clock_out, old.rota_start)
     and current_setting('app.clocking', true) is distinct from 'on' then
    raise exception 'Clock times cannot be changed' using errcode = '42501';
  end if;
  -- an early start is paid only when a manager ranked above the person approves it
  if new.early_ok and (tg_op = 'INSERT' or not old.early_ok) and current_setting('app.clocking', true) is distinct from 'on'
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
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
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $$;

-- Split shifts: every rota shift gets its own hours row (breakfast and dinner), not only the first of the day.
create or replace function public.hours_from_rota(rid uuid, d date)
returns integer language plpgsql set search_path = public, pg_temp as $$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

---------------------------------------------------------------------------------------------------------------
-- Decision 13: hard stops for new starters.
---------------------------------------------------------------------------------------------------------------
alter table public.group_settings add column if not exists starter_checks_from date not null default date '2026-12-01',
  add column if not exists payroll_cutoff_day int not null default 5;
alter table public.group_settings drop constraint if exists group_settings_cutoff_ok;
alter table public.group_settings add constraint group_settings_cutoff_ok check (payroll_cutoff_day between 1 and 28);
alter table public.people add column if not exists start_override text, add column if not exists start_override_by uuid references public.people(id),
  add column if not exists start_override_at timestamptz;

-- What still stops this person working (null when nothing does).
create or replace function app.starter_block(pid uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when p.start_override is not null then null
    when p.start_date is null or p.start_date < (select starter_checks_from from public.group_settings limit 1) then null
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
         and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'the contract is not signed and CROSO registration is not done'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
      then 'the contract is not signed'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'CROSO registration is not done'
  end
  from public.people p where p.id = pid
$$;

create or replace function app.guard_shift_starter() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare why text;
begin
  if auth.uid() is null or new.kind <> 'work' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.kind = old.kind then return new; end if;
  why := app.starter_block(new.person_id);
  if why is not null then
    raise exception '% cannot be put on the rota yet: %. HR can allow it with a reason',
      (select full_name from public.people where id = new.person_id), why using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_shift_starter on public.shifts;
create trigger guard_shift_starter before insert or update of person_id, kind on public.shifts
  for each row execute function app.guard_shift_starter();

create or replace function public.allow_start(pid uuid, why text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) or pid = app.me() then
    raise exception 'HR only' using errcode = '42501';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Give a reason' using errcode = '23514'; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set start_override = trim(why), start_override_by = app.me(), start_override_at = now() where id = pid;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'START ALLOWED BEFORE CHECKS', jsonb_build_object('reason', trim(why)));
end $$;
revoke execute on function public.allow_start(uuid, text) from public, anon;
grant execute on function public.allow_start(uuid, text) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Clock: blocked starters; covering staff clock in where they are rostered; paid times per decision 7.
---------------------------------------------------------------------------------------------------------------
create or replace function public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
    why := app.starter_block(pid);
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
  end if;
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
    -- the rota shift this clock-in belongs to (a split shift has two: take the nearest start)
    select s.* into sh from public.shifts s
     where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = e.work_date
       and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
     order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
    -- paid from the rota start (an early clock-in is paid only once a manager approves it), or from a later clock-in
    pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
    pay_out := app.q15(local_out);
    if pay_out <= pay_in then pay_in := least(pay_in, local_in); pay_out := greatest(pay_out, local_out); end if;
    if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
       and not exists (select 1 from public.clock_entries c where c.hours_id = hours.id)
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    brk := coalesce(case when hid is not null then (select break_min from public.hours where id = hid) end, sh.break_min, 0);
    if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
    perform set_config('app.clocking', 'on', true);
    if hid is not null then
      update public.hours set start_at = pay_in, end_at = pay_out, break_min = brk, source = 'clock',
             clock_in = local_in, clock_out = local_out, rota_start = coalesce(sh.start_at, rota_start), early_ok = false,
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
      values (rid, pid, e.work_date, pay_in, pay_out, brk, 'clock', local_in, local_out, sh.start_at)
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock',
             clock_in = excluded.clock_in, clock_out = excluded.clock_out, rota_start = excluded.rota_start
      returning id into hid;
    end if;
    perform set_config('app.clocking', 'off', true);
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $$;

-- A manager approves an early start: hours then run from the clock-in (rounded) instead of the rota start.
create or replace function public.approve_early_start(hid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare h record;
begin
  select * into h from public.hours where id = hid;
  if h is null or not app.can(h.restaurant_id, 'hours', 2) then raise exception 'Managers only' using errcode = '42501'; end if;
  if h.clock_in is null or h.rota_start is null or h.clock_in >= h.rota_start then
    raise exception 'There is no early start on these hours' using errcode = '23514';
  end if;
  update public.hours set start_at = app.q15(h.clock_in), early_ok = true where id = hid;
end $$;
revoke execute on function public.approve_early_start(uuid) from public, anon;
grant execute on function public.approve_early_start(uuid) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Decision 6 and month close: the GM (or area manager) reopens a locked week until the payroll cut-off of its
-- month; after the cut-off, or once HR has closed the month for payroll, only group HR can.
---------------------------------------------------------------------------------------------------------------
create table if not exists public.payroll_closes (
  restaurant_id uuid not null references public.restaurants(id),
  month date not null check (extract(day from month) = 1),
  closed_by uuid references public.people(id),
  closed_at timestamptz not null default now(),
  primary key (restaurant_id, month)
);
alter table public.payroll_closes enable row level security;
grant select on public.payroll_closes to authenticated;
create policy read_closes on public.payroll_closes for select to authenticated
  using (app.can(restaurant_id, 'payroll', 1) or app.can(restaurant_id, 'hours', 2) or app.is_group_hr());

-- The last day the GM can reopen a week: the cut-off day of the month after the week ends, or the payroll close.
create or replace function app.reopen_deadline(rid uuid, week date) returns date
language sql stable security definer set search_path = public, pg_temp as $$
  select least(
    (date_trunc('month', week + 6) + interval '1 month')::date + (select payroll_cutoff_day from public.group_settings limit 1) - 1,
    (select min((c.closed_at at time zone 'Europe/Belgrade')::date) - 1 from public.payroll_closes c
      where c.restaurant_id = rid and c.month in (date_trunc('month', week)::date, date_trunc('month', week + 6)::date)))
$$;

create or replace function app.guard_rota_weeks()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status = 'locked' then raise exception 'A locked week cannot be deleted' using errcode = '42501'; end if;
    if old.status = 'published' and old.week_start <= today then
      raise exception 'This week has started. Change the shifts instead' using errcode = '42501';
    end if;
    return old;
  end if;
  if old.status = 'locked' and new.status <> 'locked' then
    if not (app.is_group_hr()
            or (app.my_rank(old.restaurant_id) >= app.role_rank('gm') and today <= app.reopen_deadline(old.restaurant_id, old.week_start))) then
      raise exception 'Payroll for this week has been cut off (%). Group HR can reopen it with a reason',
        to_char(app.reopen_deadline(old.restaurant_id, old.week_start), 'DD.MM.YYYY') using errcode = '42501';
    end if;
    if coalesce(trim(new.reopen_reason), '') = '' or new.reopen_reason is not distinct from old.reopen_reason then
      raise exception 'Give a reason to reopen the week' using errcode = '23514';
    end if;
    new.reopened_by := app.me();
    new.reopened_at := now();
  elsif old.status = 'locked' and row(new.week_start, new.restaurant_id) is distinct from row(old.week_start, old.restaurant_id) then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.status = 'published' and new.status = 'draft' and old.week_start <= today then
    raise exception 'This week has started, so it stays published. Change the shifts instead' using errcode = '42501';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now(); new.published_by := app.me();
  end if;
  if new.status = 'locked' and (tg_op = 'INSERT' or old.status <> 'locked') then
    if new.week_start + 6 >= today then
      raise exception 'A week can be locked once it has ended' using errcode = '23514';
    end if;
    new.locked_by := app.me();
    new.locked_at := now();
  end if;
  return new;
end $$;

-- Locked weeks may be reopened by the GM, area manager or group HR (the trigger above checks the cut-off).
drop policy if exists manager_write on public.rota_weeks;
create policy manager_write on public.rota_weeks for all to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2) or app.is_group_hr())
  with check (app.can(restaurant_id, 'rota_edit', 2) or app.is_group_hr());

create or replace function public.close_payroll_month(rid uuid, p_month date) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; open_weeks int;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
   where not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if open_weeks > 0 then
    raise exception '% week(s) with hours in this month are not locked yet. Lock them first', open_weeks using errcode = '23514';
  end if;
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  return jsonb_build_object('restaurant_id', rid, 'month', m0);
end $$;
revoke execute on function public.close_payroll_month(uuid, date) from public, anon;
grant execute on function public.close_payroll_month(uuid, date) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Open shifts: approved sickness or leave takes the person off the rota and leaves the shift to cover.
---------------------------------------------------------------------------------------------------------------
create table if not exists public.open_shifts (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id),
  department_id uuid references public.departments(id),
  work_date date not null,
  start_at timestamp not null,
  end_at timestamp not null,
  break_min int not null default 0,
  job_title text,
  from_person uuid references public.people(id),
  reason text,
  filled_by uuid references public.people(id),
  filled_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists open_shifts_open_idx on public.open_shifts (restaurant_id, work_date) where filled_at is null;
alter table public.open_shifts enable row level security;
grant select, delete on public.open_shifts to authenticated;
create policy read_open on public.open_shifts for select to authenticated using (app.can(restaurant_id, 'rota_edit', 1));
create policy dismiss_open on public.open_shifts for delete to authenticated using (app.can(restaurant_id, 'rota_edit', 2));

create or replace function app.leave_frees_shifts() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved') then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
  return new;
end $$;
drop trigger if exists leave_frees_shifts on public.requests;
create trigger leave_frees_shifts after insert or update of status on public.requests
  for each row execute function app.leave_frees_shifts();

-- Who could cover: people of the restaurant (or with access there) who are free, same department first.
create or replace function public.cover_candidates(oid uuid)
returns table(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text)
language sql stable security definer set search_path = public, pg_temp as $$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o)
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1),
         app.starter_block(p.id)
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 5 desc, 7 nulls first, 6, 2
  limit 40
$$;
revoke execute on function public.cover_candidates(uuid) from public, anon;
grant execute on function public.cover_candidates(uuid) to authenticated;

create or replace function public.fill_open_shift(oid uuid, pid uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare o record; sid uuid;
begin
  select * into o from public.open_shifts where id = oid and filled_at is null for update;
  if o is null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not app.rota_edit_ok(o.restaurant_id, o.department_id) then raise exception 'Managers only' using errcode = '42501'; end if;
  if not app.works_at(pid, o.restaurant_id) then raise exception 'This person does not work here' using errcode = '23514'; end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = pid, filled_at = now() where id = oid;
  return sid;
end $$;
revoke execute on function public.fill_open_shift(uuid, uuid) from public, anon;
grant execute on function public.fill_open_shift(uuid, uuid) to authenticated;

---------------------------------------------------------------------------------------------------------------
-- Transfer between restaurants or companies: one record, so years of service, leave and pay items stay.
---------------------------------------------------------------------------------------------------------------
create or replace function public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare p record;
begin
  select * into p from public.people where id = pid for update;
  if p is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if pid = app.me() then raise exception 'You cannot transfer yourself' using errcode = '42501'; end if;
  if not (app.is_group_hr() or (app.can(p.restaurant_id, 'hr_records', 2) and app.can(new_rid, 'hr_records', 2))) then
    raise exception 'HR of both restaurants, or group HR, makes a transfer' using errcode = '42501';
  end if;
  if not app.outranks(pid, p.restaurant_id) then
    raise exception 'You cannot transfer someone at your level or above' using errcode = '42501';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set restaurant_id = new_rid, department_id = new_dep,
         employer_id = coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id)
   where id = pid;
  perform set_config('app.linking', 'off', true);
  -- access in the old restaurant ends the day before; team access moves with the person
  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id;
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $$;
revoke execute on function public.transfer_person(uuid, uuid, uuid, date, uuid) from public, anon;
grant execute on function public.transfer_person(uuid, uuid, uuid, date, uuid) to authenticated;
