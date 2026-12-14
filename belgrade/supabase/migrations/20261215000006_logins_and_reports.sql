-- Two ways in, as in LULU:
--   staff     name + PIN, through the staff-login edge function. A PIN session only ever reaches staff pages.
--   managers  email + strong password + a second step (authenticator code, or a passkey).
-- Every role above staff is enforced here, in the database: a session without the second step
-- (aal2, or a passkey sign-in) is treated as staff only, whatever roles the person holds.
-- Also: live reports for the control centre, worked out from Close the day and confirmed hours.

-- ---------------------------------------------------------------------------
-- Strong sessions
-- ---------------------------------------------------------------------------
create or replace function app.strong_session() returns boolean
language sql stable as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
      or exists (select 1 from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]'::jsonb)) m
                 where m ->> 'method' in ('passkey', 'webauthn'))
$$;

create or replace function app.has_role(rid uuid, roles public.app_role[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and ra.role = any (roles)
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
      and (ra.role = 'staff' or app.strong_session())
  )
$$;

-- whoami also says whether this session may use manager pages
create or replace function public.whoami() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'strong', app.strong_session(),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id))
      from public.role_assignments ra where ra.person_id = p.id), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code) order by r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

-- ---------------------------------------------------------------------------
-- Staff PINs
-- ---------------------------------------------------------------------------
create table if not exists public.staff_pins (
  person_id    uuid primary key references public.people(id) on delete cascade,
  pin_hash     text not null,
  failed       int not null default 0,
  locked_until timestamptz,
  set_at       timestamptz not null default now(),
  set_by       uuid references public.people(id) on delete set null
);
alter table public.staff_pins enable row level security;   -- no policies: never readable through the API
revoke all on public.staff_pins from anon, authenticated;

create or replace function app.norm_name(t text) returns text
language sql immutable as $$
  select regexp_replace(lower(translate(trim(t), 'čćđšžČĆĐŠŽ', 'ccdszccdsz')), '\s+', ' ', 'g')
$$;

-- Managers (with the second step) and HR set or reset a PIN for someone in their restaurant.
create or replace function public.set_pin(pid uuid, pin text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare rid uuid;
begin
  select restaurant_id into rid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.is_manager(rid) or app.is_hr(rid)) then raise exception 'Only a manager can set a PIN'; end if;
  if exists (select 1 from public.role_assignments where person_id = pid and role <> 'staff') then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if pin !~ '^[0-9]{4,6}$' then raise exception 'A PIN is 4 to 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%' then
    raise exception 'That PIN is too easy to guess';
  end if;
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, failed = 0, locked_until = null, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, 'SET PIN', jsonb_build_object('person_id', pid));
end $$;

-- Which people in a restaurant have a PIN, and who is locked out.
create or replace function public.pin_status(rid uuid)
returns table (person_id uuid, has_pin boolean, locked boolean, set_at timestamptz)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, sp.person_id is not null, coalesce(sp.locked_until > now(), false), sp.set_at
  from public.people p left join public.staff_pins sp on sp.person_id = p.id
  where p.restaurant_id = rid and (app.is_manager(rid) or app.is_hr(rid))
$$;

-- Called only by the staff-login edge function (service role). Checks name + PIN, counts wrong tries:
-- 5 wrong PINs lock the person out for 15 minutes.
create or replace function public.pin_login(rcode text, uname text, upin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  rid uuid; n int; p record; sp record;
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
  -- Anyone above staff signs in with email, password and the second step, never with a PIN.
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then return jsonb_build_object('status', 'locked'); end if;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = sp.failed + 1,
           locked_until = case when sp.failed + 1 >= 5 then now() + interval '15 minutes' end
     where person_id = p.id;
    return jsonb_build_object('status', case when sp.failed + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  update public.staff_pins set failed = 0, locked_until = null where person_id = p.id;
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $$;

-- When someone who signed in with a PIN is given a role above staff, their PIN sign-in is unlinked:
-- from then on they sign in with their email (the first email sign-in links them again).
create or replace function app.unlink_pin_account() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role <> 'staff' then
    update public.people set user_id = null
     where id = new.person_id
       and user_id in (select id from auth.users where email like '%@pin.lafayette.rs');
    delete from public.staff_pins where person_id = new.person_id;
  end if;
  return new;
end $$;
drop trigger if exists unlink_pin_account on public.role_assignments;
create trigger unlink_pin_account after insert or update on public.role_assignments
  for each row execute function app.unlink_pin_account();

revoke execute on function public.pin_login(text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text) to service_role;
revoke execute on function public.set_pin(uuid, text), public.pin_status(uuid) from public, anon;
grant execute on function public.set_pin(uuid, text), public.pin_status(uuid) to authenticated;

-- The sign-in page lists the restaurants (names only) before anyone is signed in.
create or replace function public.login_restaurants() returns table (code text, name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select code, name from public.restaurants where active order by name
$$;
grant execute on function public.login_restaurants() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Control centre reports, live from Close the day and confirmed hours
-- ---------------------------------------------------------------------------
-- One row per restaurant per day for every restaurant the caller manages.
-- Labour cost appears only for those who may see pay (GM, area manager, group HR, owner).
create or replace function public.report(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, business_date date, closed boolean,
               net_sales numeric, covers int, avg_spend numeric, voids_comps numeric, discounts numeric,
               cash_diff numeric, diff_reason text, hours numeric, night_hours numeric,
               labour_cost numeric, labour_pct numeric, sales_per_hour numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  d as (select g::date as day from generate_series(d_from, least(d_to, d_from + 400), interval '1 day') g),
  lab as (
    select hd.restaurant_id, hd.work_date, sum(hd.hours) as hours, sum(hd.night_hours) as night_hours,
           sum(hd.hours * coalesce(pr.hourly_rate, 0)) as cost
    from public.hours_detail hd
    left join lateral (select hourly_rate from public.pay_rates x
                       where x.person_id = hd.person_id and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
    where hd.restaurant_id in (select id from r) and hd.work_date between d_from and d_to
    group by 1, 2
  )
  select r.id, r.name, d.day, c.id is not null,
         c.net_sales, c.covers,
         case when c.covers > 0 then round(c.net_sales / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         lab.hours, lab.night_hours,
         case when r.pay then round(lab.cost, 0) end,
         case when r.pay and c.net_sales > 0 then round(100 * lab.cost / c.net_sales, 1) end,
         case when lab.hours > 0 and c.net_sales is not null then round(c.net_sales / lab.hours, 0) end
  from r cross join d
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = d.day
  left join lab on lab.restaurant_id = r.id and lab.work_date = d.day
  order by r.name, d.day
$$;
revoke execute on function public.report(date, date) from public, anon;
grant execute on function public.report(date, date) to authenticated;

-- Hours from the published rota, for a manager to check and confirm a day.
create or replace function public.hours_from_rota(rid uuid, d date) returns int
language plpgsql security invoker set search_path = public, pg_temp as $$
declare n int;
begin
  if not app.is_manager(rid) then raise exception 'Managers only'; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota'
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.hours_from_rota(uuid, date) from public, anon;
grant execute on function public.hours_from_rota(uuid, date) to authenticated;
