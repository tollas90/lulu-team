-- Board round 35 (23 Dec): the company chosen when a restaurant is opened can be corrected by a group owner while nobody works
-- there yet and nothing is closed. Afterwards it stays: contracts, payroll and leave decisions carry the company's name.
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000204'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000204 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function public.set_restaurant_company(p_rid uuid, p_company uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.restaurants;
begin
  if not coalesce(app.strong_session() and app.is_owner(), false) then raise exception 'Only an owner changes a restaurant here' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = p_rid and kind = 'restaurant' for update;
  if r.id is null then raise exception 'This restaurant is not on the list' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.companies where id = p_company) then raise exception 'This company is not on the list' using errcode = 'P0002'; end if;
  if r.company_id is not distinct from p_company then return; end if;
  if exists (select 1 from public.people where restaurant_id = p_rid and not is_system)
     or exists (select 1 from public.hours where restaurant_id = p_rid)
     or exists (select 1 from public.daily_closes where restaurant_id = p_rid)
     or exists (select 1 from public.payroll_closes where restaurant_id = p_rid) then
    raise exception 'The company cannot change: this restaurant already has people, closes or payroll' using errcode = '23514';
  end if;
  update public.restaurants set company_id = p_company where id = p_rid;
end $$;
revoke all on function public.set_restaurant_company(uuid, uuid) from public, anon;
grant execute on function public.set_restaurant_company(uuid, uuid) to authenticated;

commit;
