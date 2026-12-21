-- Fresh board round 3, package R (21 Dec): owner numbers.
-- R1 (decision 5) Labour % counts only from a restaurant's first close in the app: first_closes() gives that day
--    per restaurant the caller can read (RLS on daily_closes applies). A closed-all-day day does not count as a start.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000158'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000158 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function public.first_closes()
returns table (restaurant_id uuid, first_day date)
language sql stable security invoker set search_path = public as $$
  select c.restaurant_id, min(c.business_date)
  from daily_closes c
  where not coalesce(c.closed_all_day, false)
  group by c.restaurant_id
$$;
revoke all on function public.first_closes() from public, anon;
grant execute on function public.first_closes() to authenticated;

commit;
