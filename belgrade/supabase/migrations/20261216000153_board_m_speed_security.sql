-- Fresh board round 2, package M (18 Dec): speed and one security default.
-- M2 hr_alerts_top(rids, lim): HR deadlines ordered on the server (late first, then soonest, then missing papers) and
--    cut to what Today shows, with the full count. Group HR's Today no longer loses contract, probation and permit
--    dates behind the 1,000-row cap of the API.
-- M5 Functions made from now on are not callable by signed-out visitors (or anyone) unless a migration says so:
--    the PUBLIC default is removed; signed-in users keep execute on new public and app functions, anon gets none.
--    Existing functions keep the grants they have (door tiles still load).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000153'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000153 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- M2
create or replace function public.hr_alerts_top(rids uuid[] default null, lim integer default 50)
returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer, total bigint)
language sql stable security invoker set search_path = public, pg_temp as $$
  select a.person_id, a.full_name, a.restaurant_id, a.what, a.due, a.days, count(*) over ()
  from public.hr_alerts() a
  where rids is null or a.restaurant_id = any(rids)
  order by (a.due is null), a.days, a.full_name, a.what
  limit greatest(1, least(coalesce(lim, 50), 1000))
$$;
revoke all on function public.hr_alerts_top(uuid[], integer) from public, anon;
grant execute on function public.hr_alerts_top(uuid[], integer) to authenticated, service_role;

-- M5
-- (global, so it also covers schemas made later; signed-in users and the service role are granted back everywhere)
alter default privileges for role postgres revoke execute on functions from public;
alter default privileges for role postgres grant execute on functions to authenticated, service_role;
alter default privileges for role postgres in schema public revoke execute on functions from anon;

-- Proof, here and on live: a function made now is closed to anon and open to signed-in users.
do $probe$ begin
  if current_user <> 'postgres' then return; end if;
  create function public.zz_priv_probe() returns int language sql as 'select 1';
  create function app.zz_priv_probe() returns int language sql as 'select 1';
  if has_function_privilege('anon', 'public.zz_priv_probe()', 'execute') or has_function_privilege('anon', 'app.zz_priv_probe()', 'execute') then
    raise exception 'M5: anon can still call new functions';
  end if;
  if not has_function_privilege('authenticated', 'public.zz_priv_probe()', 'execute') or not has_function_privilege('authenticated', 'app.zz_priv_probe()', 'execute') then
    raise exception 'M5: signed-in users lost execute on new functions';
  end if;
  drop function public.zz_priv_probe(); drop function app.zz_priv_probe();
end $probe$;

commit;
