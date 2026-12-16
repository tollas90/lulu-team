-- Rota structure: the manager rota lists people by department (in the order the restaurant sets),
-- then by group inside the department (e.g. Hot kitchen, Pastry, Breakfast team), then from the
-- highest position to the lowest (Head chef, Sous chef, Chef de partie, Commis chef ...).
-- Departments were already editable by anyone with full rota access; this adds groups and position order.

-- 1. position order -------------------------------------------------------------------------------
-- rank: 1 = highest. Unknown positions go after the known ones (75).
create or replace function app.position_rank_default(t text) returns int
language sql immutable as $$
  select case
    when t is null or trim(t) = '' then 99
    when lower(t) ~ '(general|restaurant|operations) manager|executive chef|direktor' then 10
    when lower(t) ~ '^head chef|chef de cuisine' then 12
    when lower(t) ~ 'assistant manager|deputy manager' then 20
    when lower(t) ~ 'sous chef' then 22
    when lower(t) ~ 'manager' then 25
    when lower(t) ~ 'supervisor' then 30
    when lower(t) ~ '^head ' then 40
    when lower(t) ~ 'sommelier' then 50
    when lower(t) ~ 'chef de partie' then 50
    when lower(t) ~ '(fish|grill|pastry|breakfast|sauce|cold|hot) chef' then 55
    when lower(t) ~ 'bartender|waiter|waitress' then 60
    when lower(t) ~ 'host' then 65
    when lower(t) ~ 'barista|commis' then 70
    when lower(t) ~ 'runner|bar back|prep|steward|dishwash' then 80
    when lower(t) ~ 'cleaner|porter' then 90
    else 75 end
$$;

create table if not exists public.positions (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  name          text not null check (length(trim(name)) between 1 and 60),
  rank          int not null default 75 check (rank between 1 and 999),
  unique (restaurant_id, name)
);
alter table public.positions enable row level security;
drop policy if exists members_read on public.positions;
create policy members_read on public.positions for select to authenticated using (app.can(restaurant_id, 'rota_view', 1));
drop policy if exists manager_write on public.positions;
create policy manager_write on public.positions for all to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));
grant select, insert, update, delete on public.positions to authenticated;

-- every position already in use gets a row with a sensible starting rank
insert into public.positions (restaurant_id, name, rank)
select distinct x.restaurant_id, x.t, app.position_rank_default(x.t)
from (select restaurant_id, trim(job_title) t from public.people where coalesce(trim(job_title), '') <> ''
      union select restaurant_id, trim(job_title) from public.shifts where coalesce(trim(job_title), '') <> '') x
where length(x.t) <= 60
on conflict (restaurant_id, name) do nothing;

-- a new position typed on a person gets a row too, so it sorts sensibly until a manager moves it
create or replace function app.add_position() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if coalesce(trim(new.job_title), '') <> '' and length(trim(new.job_title)) <= 60 and new.restaurant_id is not null then
    insert into public.positions (restaurant_id, name, rank)
    values (new.restaurant_id, trim(new.job_title), app.position_rank_default(new.job_title))
    on conflict (restaurant_id, name) do nothing;
  end if;
  return new;
end $$;
drop trigger if exists people_add_position on public.people;
create trigger people_add_position after insert or update of job_title on public.people
  for each row execute function app.add_position();

-- 2. groups inside a department --------------------------------------------------------------------
create table if not exists public.rota_groups (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  department_id uuid not null references public.departments(id) on delete cascade,
  name          text not null check (length(trim(name)) between 1 and 40),
  sort_order    int not null default 0,
  unique (department_id, name)
);
alter table public.rota_groups enable row level security;
drop policy if exists members_read on public.rota_groups;
create policy members_read on public.rota_groups for select to authenticated using (app.can(restaurant_id, 'rota_view', 1));
drop policy if exists manager_write on public.rota_groups;
create policy manager_write on public.rota_groups for all to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));
grant select, insert, update, delete on public.rota_groups to authenticated;

-- who is in which group (one group per person)
create table if not exists public.rota_group_members (
  person_id     uuid primary key references public.people(id) on delete cascade,
  group_id      uuid not null references public.rota_groups(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade
);
create index if not exists rota_group_members_group on public.rota_group_members (group_id);
alter table public.rota_group_members enable row level security;
drop policy if exists members_read on public.rota_group_members;
create policy members_read on public.rota_group_members for select to authenticated using (app.can(restaurant_id, 'rota_view', 1));
drop policy if exists manager_write on public.rota_group_members;
create policy manager_write on public.rota_group_members for all to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));
grant select, insert, update, delete on public.rota_group_members to authenticated;

-- the group, its department and the person must all belong to the same restaurant
create or replace function app.check_rota_group() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_table_name = 'rota_groups' then
    if not exists (select 1 from public.departments d where d.id = new.department_id and d.restaurant_id = new.restaurant_id) then
      raise exception 'That department is in another restaurant' using errcode = '22023';
    end if;
  else
    if not exists (select 1 from public.rota_groups g where g.id = new.group_id and g.restaurant_id = new.restaurant_id)
       or not exists (select 1 from public.people p where p.id = new.person_id and p.restaurant_id = new.restaurant_id) then
      raise exception 'That person or group is in another restaurant' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists rota_groups_check on public.rota_groups;
create trigger rota_groups_check before insert or update on public.rota_groups for each row execute function app.check_rota_group();
drop trigger if exists rota_group_members_check on public.rota_group_members;
create trigger rota_group_members_check before insert or update on public.rota_group_members for each row execute function app.check_rota_group();

-- a department can only be removed when nobody is in it (people keep their history)
create or replace function app.guard_department_delete() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.people where department_id = old.id)
     or exists (select 1 from public.shifts where department_id = old.id) then
    raise exception 'Move everyone out of this department first: it still has people or shifts' using errcode = '23503';
  end if;
  return old;
end $$;
drop trigger if exists departments_guard_delete on public.departments;
create trigger departments_guard_delete before delete on public.departments for each row execute function app.guard_department_delete();
