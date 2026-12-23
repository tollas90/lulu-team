-- Board round 53 (23 Dec). A "Did not come to work" record is also changed or taken back only by group HR or an owner: a GM could add unpaid
-- days to it with Correct. Two things still pass for others: taking out a day that was worked after all, and cutting it at the last working day.
-- No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000297'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000297 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.guard_did_not_come() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare hr boolean := auth.uid() is null or app.is_group_hr() or app.is_owner() or current_setting('app.taking_out', true) = 'on'
                      or current_setting('app.leaving', true) = 'on';
begin
  if tg_op = 'UPDATE' and old.kind = 'unpaid_leave' and old.reason = 'Did not come to work' and old.status = 'approved'
     and row(new.start_date, new.end_date, new.status, new.reason) is distinct from row(old.start_date, old.end_date, old.status, old.reason)
     and hr is not true then
    raise exception 'Only group HR changes this' using errcode = '42501';
  end if;
  if new.kind <> 'unpaid_leave' or new.reason is distinct from 'Did not come to work' or new.status not in ('pending', 'approved') then return new; end if;
  if tg_op = 'INSERT' and hr is not true then
    raise exception 'Only group HR records this' using errcode = '42501';
  end if;
  if new.end_date > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Record this only up to today' using errcode = '22023';
  end if;
  return new;
end $$;

commit;
