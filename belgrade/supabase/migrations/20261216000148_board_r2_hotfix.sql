-- Fresh board round 2 hotfix (17 Dec): closing the payroll month failed every time. app.lock_week inserted the week
-- as 'locked', and the package A guard (a new week starts as a draft) refuses that even when the row exists
-- (the BEFORE INSERT trigger runs before ON CONFLICT). Now: make sure the week exists as a draft, then lock it.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000148'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000148 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.lock_week(rid uuid, wk date) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if wk + 6 >= (now() at time zone 'Europe/Belgrade')::date or not app.week_clean(rid, wk) then return false; end if;
  insert into public.rota_weeks (restaurant_id, week_start, status) values (rid, wk, 'draft')
  on conflict (restaurant_id, week_start) do nothing;
  update public.rota_weeks set status = 'locked', locked_at = coalesce(locked_at, now())
   where restaurant_id = rid and week_start = wk and status <> 'locked';
  return true;
end $$;

commit;
