-- Board round 52 (23 Dec). "Did not come to work" has one rule in one place: group HR or an owner records it, and never for a day that
-- has not happened yet, whichever way it is written (recorded, corrected or directly). No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000296'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000296 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.guard_did_not_come() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind <> 'unpaid_leave' or new.reason is distinct from 'Did not come to work' or new.status not in ('pending', 'approved') then return new; end if;
  if tg_op = 'INSERT' and auth.uid() is not null and not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR records this' using errcode = '42501';
  end if;
  if new.end_date > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Record this only up to today' using errcode = '22023';
  end if;
  return new;
end $$;
revoke all on function app.guard_did_not_come() from public, anon, authenticated;
create trigger guard_did_not_come before insert or update on public.requests for each row execute function app.guard_did_not_come();

commit;
