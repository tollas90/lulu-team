-- Board round 43 (23 Dec).
-- 1 Saving a person's page was refused for everybody: the form sends "gender" (for the Serbian letters) and nobody had the right to write it.
-- 2 After the last day: no new shift, no hours by hand or from the rota (a salaried person was not paid for them, nothing warned).
-- 3 A sickness or leave that is cancelled or shortened puts back the shifts nobody covered yet, so no stale "Shift to cover" stays.
-- No existing row is changed or deleted by this migration.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000210'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000210 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

grant insert (gender), update (gender) on public.people to authenticated;

-- 2 -------------------------------------------------------------------------------------------------------------
create or replace function app.guard_after_last_day() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record;
begin
  if auth.uid() is null then return new; end if;
  if tg_table_name = 'shifts' then
    if new.kind <> 'work' then return new; end if;
  else
    -- hours of a finished clock-in are always kept; an absence is not work
    if coalesce(new.no_show, false) or current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on' then return new; end if;
    if tg_op = 'UPDATE' and not coalesce(old.no_show, false) then return new; end if;
  end if;
  select full_name, end_date into p from public.people where id = new.person_id;
  if p.end_date < new.work_date then
    raise exception 'The last day of % was %. Change the last day first', p.full_name, to_char(p.end_date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  return new;
end $$;
revoke all on function app.guard_after_last_day() from public, anon, authenticated;
create or replace trigger guard_after_last_day before insert or update of person_id, work_date, kind on public.shifts for each row execute function app.guard_after_last_day();
create or replace trigger guard_after_last_day before insert or update of no_show on public.hours for each row execute function app.guard_after_last_day();

create or replace function public.hours_from_rota(rid uuid, d date) returns integer
language plpgsql set search_path = public, pg_temp as $$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  -- only shifts that are over, and only people who did not clock that day: the clock speaks for the others
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and s.end_at <= (now() at time zone 'Europe/Belgrade')
    and not exists (select 1 from public.people p where p.id = s.person_id and p.end_date < d)
    and not exists (select 1 from public.clock_entries c where c.person_id = s.person_id and c.work_date = d)
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- 3 -------------------------------------------------------------------------------------------------------------
-- Shifts of this person that wait for cover go back to them. One that cannot go back (a rule, another leave) stays to cover.
create or replace function app.cover_back(pid uuid, d1 date, d2 date) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare o public.open_shifts; n int := 0;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and x.reason is distinct from 'no_show'
             and x.work_date between d1 and d2 order by x.start_at for update loop
    begin
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now() where id = o.id;
      n := n + 1;
    exception when others then null;  -- stays to cover
    end;
  end loop;
  perform set_config('app.quiet', 'off', true);
  return n;
end $$;
revoke all on function app.cover_back(uuid, date, date) from public, anon, authenticated;

create or replace function app.leave_gives_back() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if old.status <> 'approved' or new.kind = 'swap' or current_setting('app.leaving', true) = 'on' then return null; end if;
  if new.status <> 'approved' then perform app.cover_back(new.person_id, old.start_date, old.end_date);
  else
    if new.start_date > old.start_date then perform app.cover_back(new.person_id, old.start_date, least(old.end_date, new.start_date - 1)); end if;
    if new.end_date < old.end_date then perform app.cover_back(new.person_id, greatest(old.start_date, new.end_date + 1), old.end_date); end if;
  end if;
  return null;
end $$;
revoke all on function app.leave_gives_back() from public, anon, authenticated;
create or replace trigger leave_gives_back after update of status, start_date, end_date on public.requests for each row execute function app.leave_gives_back();

commit;
