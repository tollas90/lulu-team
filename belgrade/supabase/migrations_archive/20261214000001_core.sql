-- Belgrade group back office: core schema
-- Restaurants, people, roles, rota, hours, requests, HR pay items, Close the day,
-- the nightly mother board summary, the labour rule pack and the audit log.
--
-- Every table carries restaurant_id. Row level security decides who sees what,
-- so a mistake in a page can never show one restaurant's data to another.

create extension if not exists pgcrypto;

create schema if not exists app;          -- helpers, not exposed through the API
grant usage on schema app to authenticated;

-- ---------------------------------------------------------------------------
-- Group settings and the labour rule pack
-- ---------------------------------------------------------------------------

create table public.rule_packs (
  code   text primary key,                 -- 'RS' = Serbia
  name   text not null,
  rules  jsonb not null
);

create table public.group_settings (
  id         boolean primary key default true check (id),   -- exactly one row
  group_name text not null default 'Group',
  rules_on   boolean not null default true,                 -- master switch for labour rules
  rule_pack  text not null default 'RS' references public.rule_packs(code)
);

create table public.public_holidays (
  country text not null,
  day     date not null,
  name    text not null,
  primary key (country, day)
);

-- ---------------------------------------------------------------------------
-- Restaurants, people, roles
-- ---------------------------------------------------------------------------

create table public.restaurants (
  id             uuid primary key default gen_random_uuid(),
  code           text not null unique,                       -- short code, e.g. BOTTEGA-GAL
  name           text not null,
  country        text not null default 'RS',
  timezone       text not null default 'Europe/Belgrade',
  currency       text not null default 'RSD',
  pos_type       text,                                        -- decides which night report reader is used
  rules_override boolean,                                     -- null = follow the group switch
  active         boolean not null default true,
  created_at     timestamptz not null default now()
);

create table public.departments (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  name          text not null,
  section       text not null check (section in ('FOH', 'BOH')),
  sort_order    int not null default 0,
  unique (restaurant_id, name)
);

create table public.people (
  id                 uuid primary key default gen_random_uuid(),
  user_id            uuid unique references auth.users(id) on delete set null,  -- null until they first sign in
  restaurant_id      uuid not null references public.restaurants(id),          -- home restaurant
  department_id      uuid references public.departments(id) on delete set null,
  full_name          text not null,
  email              text,
  phone              text,
  employment_type    text not null default 'employee' check (employment_type in ('employee', 'casual')),
  start_date         date,
  end_date           date,
  annual_leave_days  numeric(5,1),                             -- contract entitlement; null = rule pack minimum
  created_at         timestamptz not null default now()
);
create index on public.people (restaurant_id);

create type public.app_role as enum ('staff', 'manager', 'gm', 'area_manager', 'group_hr', 'owner');

-- restaurant_id null = group-wide (owner, group_hr). An area manager gets one row per restaurant.
create table public.role_assignments (
  id            uuid primary key default gen_random_uuid(),
  person_id     uuid not null references public.people(id) on delete cascade,
  role          public.app_role not null,
  restaurant_id uuid references public.restaurants(id) on delete cascade,
  edits_rota_department uuid references public.departments(id) on delete cascade,  -- null = all departments
  unique nulls not distinct (person_id, role, restaurant_id, edits_rota_department)
);

-- ---------------------------------------------------------------------------
-- Access helpers (security definer so they can read the role tables under RLS)
-- ---------------------------------------------------------------------------

create or replace function app.me() returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select id from public.people where user_id = auth.uid()
$$;

create or replace function app.has_role(rid uuid, roles public.app_role[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and ra.role = any (roles)
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
  )
$$;

-- Manager level: runs a restaurant day to day. Sees no pay figures.
create or replace function app.is_manager(rid uuid) returns boolean
language sql stable as $$
  select app.has_role(rid, array['manager', 'gm', 'area_manager', 'owner']::public.app_role[])
$$;

-- HR level: sees and approves pay.
create or replace function app.is_hr(rid uuid) returns boolean
language sql stable as $$
  select app.has_role(rid, array['gm', 'group_hr', 'owner']::public.app_role[])
$$;

-- Anyone who belongs to the restaurant: works there, or holds any role for it.
create or replace function app.is_member(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people where user_id = auth.uid() and restaurant_id = rid)
      or app.has_role(rid, enum_range(null::public.app_role))
$$;

create or replace function app.is_owner() returns boolean
language sql stable as $$
  select app.has_role(null, array['owner']::public.app_role[])
$$;

create or replace function app.rules_on(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(r.rules_override, g.rules_on)
  from public.restaurants r cross join public.group_settings g
  where r.id = rid
$$;

create or replace function app.rules(rid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select rp.rules from public.group_settings g join public.rule_packs rp on rp.code = g.rule_pack
$$;

-- ---------------------------------------------------------------------------
-- Rota
-- ---------------------------------------------------------------------------

create table public.rota_weeks (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  week_start    date not null check (extract(isodow from week_start) = 1),   -- Monday
  status        text not null default 'draft' check (status in ('draft', 'published', 'locked')),
  published_at  timestamptz,
  published_by  uuid references public.people(id),
  unique (restaurant_id, week_start)
);

-- Times are local restaurant time. A shift may run past midnight (end_at on the next day).
create table public.shifts (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  person_id     uuid not null references public.people(id) on delete cascade,
  department_id uuid references public.departments(id) on delete set null,
  work_date     date not null,
  kind          text not null default 'work' check (kind in ('work', 'off', 'annual_leave', 'sick')),
  start_at      timestamp,
  end_at        timestamp,
  break_min     int not null default 0 check (break_min >= 0),
  note          text,
  check (kind <> 'work' or (start_at is not null and end_at is not null and end_at > start_at))
);
create index on public.shifts (restaurant_id, work_date);
create index on public.shifts (person_id, work_date);

-- What was actually worked, confirmed by a manager each day (LULU "worked as scheduled").
create table public.hours (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  person_id     uuid not null references public.people(id) on delete cascade,
  work_date     date not null,
  start_at      timestamp not null,
  end_at        timestamp not null check (end_at > start_at),
  break_min     int not null default 0 check (break_min >= 0),
  source        text not null default 'rota' check (source in ('rota', 'changed', 'clock')),
  confirmed_by  uuid references public.people(id),
  confirmed_at  timestamptz,
  week_approved_by uuid references public.people(id),
  week_approved_at timestamptz,
  unique (person_id, work_date, start_at)
);
create index on public.hours (restaurant_id, work_date);

-- ---------------------------------------------------------------------------
-- Requests: day off, annual leave, swap
-- ---------------------------------------------------------------------------

create table public.requests (
  id             uuid primary key default gen_random_uuid(),
  restaurant_id  uuid not null references public.restaurants(id) on delete cascade,
  person_id      uuid not null references public.people(id) on delete cascade,
  kind           text not null check (kind in ('day_off', 'annual_leave', 'swap')),
  start_date     date not null,
  end_date       date not null,
  swap_person_id uuid references public.people(id),
  swap_agreed_at timestamptz,
  note           text,
  status         text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'cancelled')),
  decided_by     uuid references public.people(id),
  decided_at     timestamptz,
  decline_reason text,
  created_at     timestamptz not null default now(),
  check (end_date >= start_date),
  check (kind <> 'swap' or swap_person_id is not null),
  check (status <> 'declined' or coalesce(trim(decline_reason), '') <> ''),   -- a decline needs a reason
  check (decided_by is null or decided_by <> person_id)                      -- nobody decides their own request
);
create index on public.requests (restaurant_id, status);

-- ---------------------------------------------------------------------------
-- HR: pay rates and pay changes (advances, loans, fines, bonuses, settlements)
-- ---------------------------------------------------------------------------

create table public.pay_rates (
  id             uuid primary key default gen_random_uuid(),
  restaurant_id  uuid not null references public.restaurants(id) on delete cascade,
  person_id      uuid not null references public.people(id) on delete cascade,
  effective_from date not null,
  hourly_rate    numeric(12,2),             -- RSD gross per hour
  monthly_gross  numeric(12,2),             -- RSD gross per month, for salaried staff
  unique (person_id, effective_from)
);

create table public.pay_changes (
  id             uuid primary key default gen_random_uuid(),
  restaurant_id  uuid not null references public.restaurants(id) on delete cascade,
  person_id      uuid not null references public.people(id) on delete cascade,
  kind           text not null check (kind in ('rate_change', 'advance', 'loan', 'fine', 'bonus', 'settlement')),
  amount         numeric(12,2) not null,
  effective_date date not null,
  note           text,
  status         text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  requested_by   uuid not null references public.people(id),
  decided_by     uuid references public.people(id),
  decided_at     timestamptz,
  created_at     timestamptz not null default now(),
  check (decided_by is null or decided_by <> requested_by)   -- two people: who asks never approves
);

-- ---------------------------------------------------------------------------
-- Close the day
-- ---------------------------------------------------------------------------

create table public.daily_closes (
  id                uuid primary key default gen_random_uuid(),
  restaurant_id     uuid not null references public.restaurants(id) on delete cascade,
  business_date     date not null,
  net_sales         numeric(14,2) not null default 0,
  covers            int not null default 0,
  voids             numeric(14,2) not null default 0,
  discounts         numeric(14,2) not null default 0,
  comps             numeric(14,2) not null default 0,
  refunds           numeric(14,2) not null default 0,
  cash_expected     numeric(14,2) not null default 0,
  cash_counted      numeric(14,2) not null default 0,
  cash_diff         numeric(14,2) generated always as (cash_counted - cash_expected) stored,
  diff_reason       text,
  witness_id        uuid references public.people(id),
  report_file       text,                         -- path in storage of the night report photo
  notes             text,
  closed_by         uuid not null references public.people(id),
  closed_at         timestamptz not null default now(),
  unique (restaurant_id, business_date),
  -- a cash difference needs a reason and a witness who is not the person closing
  check (cash_counted = cash_expected
         or (coalesce(trim(diff_reason), '') <> '' and witness_id is not null and witness_id <> closed_by))
);

-- ---------------------------------------------------------------------------
-- Mother board: one row per restaurant per day, built nightly
-- ---------------------------------------------------------------------------

create table public.daily_summary (
  restaurant_id  uuid not null references public.restaurants(id) on delete cascade,
  business_date  date not null,
  net_sales      numeric(14,2),
  covers         int,
  avg_spend      numeric(14,2),
  hours_worked   numeric(10,2),
  labour_cost    numeric(14,2),
  labour_pct     numeric(6,2),
  voids_comps_pct numeric(6,2),
  cash_diff      numeric(14,2),
  open_requests  int,
  open_pay_items int,
  closed         boolean not null default false,   -- false = Close the day missing
  built_at       timestamptz not null default now(),
  primary key (restaurant_id, business_date)
);

-- ---------------------------------------------------------------------------
-- Audit log: every change to the important tables, with who and when
-- ---------------------------------------------------------------------------

create table public.audit_log (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  actor_user uuid default auth.uid(),
  actor      uuid,
  table_name text not null,
  row_id     text,
  action     text not null,
  old_row    jsonb,
  new_row    jsonb
);

create or replace function app.audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), tg_table_name,
          coalesce((case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end) ->> 'id', ''),
          tg_op,
          case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end,
          case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

do $$
declare t text;
begin
  foreach t in array array['group_settings', 'restaurants', 'people', 'role_assignments', 'rota_weeks', 'shifts',
                           'hours', 'requests', 'pay_rates', 'pay_changes', 'daily_closes'] loop
    execute format('create trigger audit after insert or update or delete on public.%I
                    for each row execute function app.audit()', t);
  end loop;
end $$;
