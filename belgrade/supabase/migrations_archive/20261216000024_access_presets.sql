-- Access presets per level, plus extra access for one person at one restaurant.
-- 1. access_presets: for each level (Team ... Owner) and each area, No access (0), Limited (1) or Full (2).
--    Group-wide, changed only by an Owner. app.access_default() keeps the standard matrix for Reset.
-- 2. access_extras: one person, one restaurant, one area, on top of the preset, with an optional end date.
--    Given by HR of that restaurant (GM, Group HR), the CEO or an Owner; never to yourself, never above your own level.
-- 3. app.access(rid, area): the level the signed-in person has. my_access(rid) lets the app show the right screens.
-- Roles are compared as text, so the Supervisor preset is ready for when that level is added.
-- The standard presets copy the rules that applied before presets existed, so nobody's access changes on day one.
-- Limited (1) means: rota view = published weeks; rota = own department; hours, End of day = view; sales = report
-- totals; labour = hours (no money); pay = see rates; HR records = basic details; payroll = view; control centre =
-- restaurant report; group = summary rows; access = give levels up to your own at your restaurant.
-- Sales also covers the takings in End of day: without it (or payroll) End of day shows no money.

create table if not exists public.access_presets (
  role       text not null check (role in ('staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner')),
  area       text not null check (area in ('own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                                           'hr_records', 'payroll', 'control_centre', 'group', 'access')),
  level      smallint not null check (level between 0 and 2),
  updated_by uuid references public.people(id),
  updated_at timestamptz not null default now(),
  primary key (role, area)
);

create or replace function app.access_default(p_role text, p_area text) returns smallint
language sql immutable as $$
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
    when 'access'         then '{0,0,0,1,0,2,2,2}'
  end)::smallint[])[array_position(array['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'], p_role)]
$$;

insert into public.access_presets (role, area, level)
select r, a, app.access_default(r, a)
from unnest(array['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner']) r,
     unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                  'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
on conflict (role, area) do nothing;

alter table public.access_presets enable row level security;
drop policy if exists read_presets on public.access_presets;
create policy read_presets on public.access_presets for select to authenticated using (true);
grant select on public.access_presets to authenticated;
-- (changes are written to audit_log by set_access_preset / reset_access_presets, with the level and area named)

create table if not exists public.access_extras (
  id            uuid primary key default gen_random_uuid(),
  person_id     uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  area          text not null check (area in ('rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                                              'hr_records', 'payroll', 'control_centre', 'group')),
  level         smallint not null check (level between 1 and 2),
  until         date,
  note          text check (length(note) <= 300),
  granted_by    uuid not null references public.people(id),
  created_at    timestamptz not null default now(),
  unique (person_id, restaurant_id, area)
);
create index if not exists access_extras_person on public.access_extras (person_id);
alter table public.access_extras enable row level security;
grant select on public.access_extras to authenticated;
drop trigger if exists audit on public.access_extras;
create trigger audit after insert or update or delete on public.access_extras for each row execute function app.audit();

-- 3 ------------------------------------------------------------------------------------------------
-- The highest of: the presets of every level the person holds for this restaurant (or group-wide),
-- and any extra access for this restaurant that has not ended. Managers need a strong session, as in has_role.
create or replace function app.access(rid uuid, p_area text) returns smallint
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(greatest(
    (select max(ap.level)
       from public.role_assignments ra
       join public.people p on p.id = ra.person_id
       join public.access_presets ap on ap.role = ra.role::text and ap.area = p_area
      where p.user_id = auth.uid()
        and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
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

create or replace function app.can(rid uuid, p_area text, p_level int default 1) returns boolean
language sql stable as $$ select app.access(rid, p_area) >= p_level $$;

-- Rota Limited = own department only.
create or replace function app.rota_edit_ok(rid uuid, dep uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.can(rid, 'rota_edit', 2)
      or (app.can(rid, 'rota_edit', 1) and dep is not null
          and dep = (select department_id from public.people where id = app.me()))
$$;

create or replace function public.my_access(rid uuid) returns table (area text, level smallint)
language sql stable security definer set search_path = public, pg_temp as $$
  select a, app.access(rid, a)
  from unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                    'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
$$;
revoke all on function public.my_access(uuid) from public, anon;

-- Everything the signed-in person can reach, per restaurant (only levels above none), so the pages can show the right menus.
create or replace function public.my_access_all() returns table (restaurant_id uuid, area text, level smallint)
language sql stable security definer set search_path = public, pg_temp as $$
  select r.id, a, app.access(r.id, a)
  from public.restaurants r,
       unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                    'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
  where r.active and app.is_member(r.id) and app.access(r.id, a) > 0
$$;
revoke all on function public.my_access_all() from public, anon;
grant execute on function public.my_access_all() to authenticated;
grant execute on function public.my_access(uuid) to authenticated;

-- Owner only. 'Own shifts, hours, leave' stays Full for everyone and the Owner column stays Full,
-- so nobody can lock themselves or the Owner out.
create or replace function public.set_access_preset(p_role text, p_area text, p_level smallint) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_owner() then raise exception 'Only an Owner can change the access presets.' using errcode = '42501'; end if;
  if p_area = 'own' or p_role = 'owner' then raise exception 'This one always stays Full.' using errcode = '22023'; end if;
  if p_level is null or p_level not between 0 and 2 then raise exception 'Unknown level or area.' using errcode = '22023'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  select app.me(), 'access_presets', role || ':' || area, 'UPDATE', jsonb_build_object('level', level), jsonb_build_object('level', p_level)
  from public.access_presets where role = p_role and area = p_area and level <> p_level;
  update public.access_presets set level = p_level, updated_by = app.me(), updated_at = now()
  where role = p_role and area = p_area;
  if not found then raise exception 'Unknown level or area.' using errcode = '22023'; end if;
end $$;

create or replace function public.reset_access_presets() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_owner() then raise exception 'Only an Owner can change the access presets.' using errcode = '42501'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  select app.me(), 'access_presets', role || ':' || area, 'UPDATE', jsonb_build_object('level', level),
         jsonb_build_object('level', app.access_default(role, area), 'reset', true)
  from public.access_presets where level <> app.access_default(role, area);
  update public.access_presets set level = app.access_default(role, area), updated_by = app.me(), updated_at = now()
  where level <> app.access_default(role, area);
end $$;

create or replace function public.grant_extra_access(p_person uuid, p_rid uuid, p_area text, p_level smallint,
                                                     p_until date default null, p_note text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_id uuid;
begin
  if p_person = app.me() then raise exception 'You can''t change your own access.' using errcode = '42501'; end if;
  if not (app.can(p_rid, 'access', 1) or app.is_ceo()) then raise exception 'Only HR, the CEO or an Owner can give extra access.' using errcode = '42501'; end if;
  if p_area = 'group' and not (app.is_owner() or app.is_ceo()) then
    raise exception 'Only the CEO or an Owner can give group reporting.' using errcode = '42501'; end if;
  if p_level > app.access(p_rid, p_area) then raise exception 'You can''t give more access than you have.' using errcode = '42501'; end if;
  if p_until is not null and p_until < (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'The end date is in the past.' using errcode = '22023'; end if;
  if not exists (select 1 from public.people where id = p_person and (end_date is null or end_date >= current_date)) then
    raise exception 'This person no longer works here.' using errcode = '22023'; end if;
  if not app.works_at(p_person, p_rid) then
    raise exception 'This person does not work at this restaurant.' using errcode = '22023'; end if;
  if exists (select 1 from public.access_extras x where x.person_id = p_person and x.restaurant_id = p_rid and x.area = p_area
             and app.person_rank(x.granted_by) > app.my_rank(p_rid)) and not app.is_owner() then
    raise exception 'Someone more senior gave this access; ask them to change it.' using errcode = '42501'; end if;
  insert into public.access_extras (person_id, restaurant_id, area, level, until, note, granted_by)
  values (p_person, p_rid, p_area, p_level, p_until, nullif(trim(p_note), ''), app.me())
  on conflict (person_id, restaurant_id, area)
  do update set level = excluded.level, until = excluded.until, note = excluded.note, granted_by = excluded.granted_by, created_at = now()
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.remove_extra_access(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.access_extras;
begin
  select * into x from public.access_extras where id = p_id;
  if not found then return; end if;
  if x.person_id = app.me() then raise exception 'You can''t change your own access.' using errcode = '42501'; end if;
  if not (app.can(x.restaurant_id, 'access', 1) or app.is_ceo()) then raise exception 'Only HR, the CEO or an Owner can remove extra access.' using errcode = '42501'; end if;
  if app.person_rank(x.granted_by) > app.my_rank(x.restaurant_id) and not app.is_owner() then
    raise exception 'Someone more senior gave this access; ask them to change it.' using errcode = '42501'; end if;
  delete from public.access_extras where id = p_id;
end $$;

revoke all on function public.set_access_preset(text, text, smallint) from public, anon;
revoke all on function public.reset_access_presets() from public, anon;
revoke all on function public.grant_extra_access(uuid, uuid, text, smallint, date, text) from public, anon;
revoke all on function public.remove_extra_access(uuid) from public, anon;
grant execute on function public.set_access_preset(text, text, smallint) to authenticated;
grant execute on function public.reset_access_presets() to authenticated;
grant execute on function public.grant_extra_access(uuid, uuid, text, smallint, date, text) to authenticated;
grant execute on function public.remove_extra_access(uuid) to authenticated;

drop policy if exists read_extras on public.access_extras;
create policy read_extras on public.access_extras for select to authenticated
  using (person_id = app.me() or app.can(restaurant_id, 'access', 1) or app.is_ceo());
