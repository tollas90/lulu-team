-- Lafayette group front doors, restaurant designs, CEO level, Miya.
-- 1. CEO: a group level with the owner's view of every restaurant (pay included),
--    but only an Owner can make or remove Owners. ('ceo' is compared as text so this file runs in one go.)
-- 2. Each restaurant gets a web address name (slug), a location line, a design (logo, colours) and company details.
--    Only an Owner changes the design (decision 9); the doors read it before anyone signs in.
-- 3. Miya joins as the second restaurant, with the same four departments as Bottega.

alter type public.app_role add value if not exists 'ceo';

-- 1 ------------------------------------------------------------------------------------------------
create or replace function app.has_role(rid uuid, roles public.app_role[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and (ra.role = any (roles) or (ra.role::text = 'ceo' and 'owner'::public.app_role = any (roles)))
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
      and (ra.role = 'staff' or app.strong_session())
  )
$$;

-- Owner means Owner: the CEO reaches owner pages through has_role, never the owner-only powers.
create or replace function app.is_owner() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.role = 'owner' and ra.restaurant_id is null
      and app.strong_session()
  )
$$;

create or replace function app.is_ceo() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.role::text = 'ceo' and app.strong_session()
  )
$$;

create or replace function app.role_rank(r public.app_role) returns int
language sql immutable as $$
  select case r::text when 'staff' then 0 when 'manager' then 1 when 'gm' then 2
                      when 'area_manager' then 3 when 'group_hr' then 4 when 'ceo' then 5 when 'owner' then 6 end
$$;

-- The CEO can give access up to Area manager; Owners and CEOs are made by an Owner.
create or replace function app.can_grant(pid uuid, r app_role, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $fn$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when app.is_ceo() then app.role_rank(r) <= 3
    when rid is null then app.has_role(null, array['group_hr']::public.app_role[]) and app.role_rank(r) < 4
    else app.is_hr(rid)
         and app.role_rank(r) < app.my_rank(rid)
         and (exists (select 1 from public.people where id = pid and restaurant_id = rid)
              or app.has_role(null, array['group_hr']::public.app_role[]))
  end
$fn$;

-- Group levels (CEO, Owner, Group HR) hold no restaurant: a CEO row must have restaurant_id null.
alter table public.role_assignments drop constraint if exists role_assignments_ceo_group;
alter table public.role_assignments add constraint role_assignments_ceo_group
  check (role::text <> 'ceo' or restaurant_id is null) not valid;

-- 2 ------------------------------------------------------------------------------------------------
alter table public.restaurants add column if not exists slug text;
alter table public.restaurants add column if not exists location text;
alter table public.restaurants add column if not exists theme jsonb not null default '{}'::jsonb;
alter table public.restaurants add column if not exists company_name text;
alter table public.restaurants add column if not exists pib text;

create unique index if not exists restaurants_slug_key on public.restaurants (slug) where slug is not null;
alter table public.restaurants drop constraint if exists restaurants_slug_format;
alter table public.restaurants add constraint restaurants_slug_format
  check (slug is null or slug ~ '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$') not valid;
alter table public.restaurants drop constraint if exists restaurants_pib_format;
alter table public.restaurants add constraint restaurants_pib_format check (pib is null or pib ~ '^[0-9]{9}$') not valid;

-- A design is a few named values only: logo (a path on this site), header colour, header text colour,
-- accent colour, and whether the panel is light or dark. Nothing else gets in.
create or replace function app.theme_ok(t jsonb) returns boolean
language sql immutable as $$
  select jsonb_typeof(t) = 'object'
     and not exists (select 1 from jsonb_object_keys(t) k where k not in ('logo', 'header', 'text', 'accent', 'tone'))
     and coalesce(t->>'logo', '/logos/x.png') ~ '^/logos/[a-z0-9-]+\.(png|svg)$'
     and coalesce(t->>'header', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'text', '#ffffff') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'accent', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'tone', 'dark') in ('dark', 'light')
$$;
alter table public.restaurants drop constraint if exists restaurants_theme_ok;
alter table public.restaurants add constraint restaurants_theme_ok check (app.theme_ok(theme)) not valid;

update public.restaurants set
  slug = coalesce(slug, 'bottega'),
  location = coalesce(location, 'Galerija · Belgrade'),
  theme = case when theme = '{}'::jsonb then
    '{"logo":"/logos/bottega.png","header":"#0b0b0b","text":"#ffffff","accent":"#0b0b0b","tone":"dark"}'::jsonb else theme end
where code = 'BOTTEGA-GAL';

-- 3 ------------------------------------------------------------------------------------------------
insert into public.restaurants (code, name, slug, location, theme)
values ('MIYA-GAL', 'Miya, Galerija', 'miya', 'Galerija · Belgrade',
        '{"logo":"/logos/miya.png","header":"#ffffff","text":"#68789a","accent":"#68789a","tone":"light"}'::jsonb)
on conflict (code) do nothing;

insert into public.departments (restaurant_id, name, section, sort_order)
select r.id, d.name, d.section, d.sort_order
from public.restaurants r,
     (values ('Floor', 'FOH', 1), ('Bar', 'FOH', 2), ('Kitchen', 'BOH', 3), ('Stewarding', 'BOH', 4)) as d(name, section, sort_order)
where r.code = 'MIYA-GAL'
on conflict do nothing;

-- Same settings as Bottega where they exist (standard float, terminals, clock radius); location is set by its GM.
update public.restaurants m set standard_float = b.standard_float, card_terminals = b.card_terminals,
       clock_radius_m = b.clock_radius_m, clock_anywhere = b.clock_anywhere
from public.restaurants b where m.code = 'MIYA-GAL' and b.code = 'BOTTEGA-GAL' and m.standard_float is null;

-- The doors: names, address names, location and design, before anyone signs in. No figures, no people.
drop function if exists public.login_restaurants();
create function public.login_restaurants()
returns table (code text, name text, slug text, location text, theme jsonb)
language sql stable security definer set search_path = public, pg_temp as $$
  select code, name, slug, location, theme from public.restaurants where active order by name
$$;
grant execute on function public.login_restaurants() to anon, authenticated;

-- whoami also carries the design of each restaurant the person belongs to, and the group levels.
create or replace function public.whoami() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id))
      from public.role_assignments ra where ra.person_id = p.id), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug,
                                          'location', r.location, 'theme', r.theme) order by r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

-- Owner only: change a restaurant's design, location and company details in one call.
create or replace function public.set_restaurant_design(rid uuid, p_theme jsonb, p_location text,
                                                         p_company text default null, p_pib text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_owner() then
    raise exception 'Only an Owner can change a restaurant''s design' using errcode = '42501';
  end if;
  if not app.theme_ok(coalesce(p_theme, '{}'::jsonb)) then
    raise exception 'This design has a value that is not allowed' using errcode = '22023';
  end if;
  if p_pib is not null and p_pib !~ '^[0-9]{9}$' then
    raise exception 'PIB must be 9 digits' using errcode = '22023';
  end if;
  update public.restaurants set theme = p_theme, location = nullif(trim(p_location), ''),
         company_name = nullif(trim(p_company), ''), pib = nullif(trim(p_pib), '')
  where id = rid;
end $$;
revoke all on function public.set_restaurant_design(uuid, jsonb, text, text, text) from public, anon;
grant execute on function public.set_restaurant_design(uuid, jsonb, text, text, text) to authenticated;
