-- Board round 43 (23 Dec). A leaver's shifts after the last day stayed on the rota and showed cover that will not come. They now go to
-- "Shift to cover" when the last day is saved, and come back if the last day is moved later or removed. Kept apart from 210 because it takes
-- shifts off the rota, like a leave does. No existing row is changed by this migration itself.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000211'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000211 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.last_day_frees_shifts() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if new.end_date is not distinct from old.end_date then return null; end if;
  if old.end_date is not null and (new.end_date is null or new.end_date > old.end_date) then
    perform app.cover_back(new.id, greatest(old.end_date + 1, t), coalesce(new.end_date, date '9999-12-31'));
  end if;
  if new.end_date is null then return null; end if;
  perform set_config('app.quiet', 'on', true);
  with gone as (
    delete from public.shifts s
     where s.person_id = new.id and s.kind = 'work' and s.work_date > new.end_date and s.work_date >= t
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id, 'left' from gone g
   where not exists (select 1 from public.open_shifts o where o.restaurant_id = g.restaurant_id and o.from_person = g.person_id
                       and o.work_date = g.work_date and o.start_at = g.start_at and o.filled_at is null);
  perform set_config('app.quiet', 'off', true);
  return null;
end $$;
revoke all on function app.last_day_frees_shifts() from public, anon, authenticated;
create or replace trigger zz_last_day_frees_shifts after update of end_date on public.people for each row execute function app.last_day_frees_shifts();

commit;
