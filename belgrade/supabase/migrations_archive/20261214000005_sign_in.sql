-- Sign-in: when someone signs in for the first time with an email that a manager or HR has put on a
-- person's record, the sign-in is linked to that record. Anyone else gets an account that sees nothing.

create or replace function app.link_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.people
     set user_id = new.id
   where user_id is null
     and email is not null
     and lower(trim(email)) = lower(trim(new.email));
  return new;
end $$;

drop trigger if exists link_person on auth.users;
create trigger link_person after insert on auth.users
  for each row execute function app.link_new_user();

-- A record added after the person already signed in once is linked on their next visit.
create or replace function public.link_me() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare em text;
begin
  select email into em from auth.users where id = auth.uid();
  if em is null then return; end if;
  update public.people set user_id = auth.uid()
   where user_id is null and lower(trim(email)) = lower(trim(em))
     and not exists (select 1 from public.people where user_id = auth.uid());
end $$;

-- What the pages need to know about the signed-in person: who they are and what they may do where.
create or replace function public.whoami() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id))
      from public.role_assignments ra where ra.person_id = p.id), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code) order by r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

revoke execute on function public.link_me(), public.whoami() from anon, public;
grant execute on function public.link_me(), public.whoami() to authenticated;
