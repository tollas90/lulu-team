-- Board rounds 43 and 44 (23 Dec).
-- 1 The checks on requests, shifts, hours and pay items ran before the row rights, so their messages told anyone who sent a colleague's id about
--   that person's absences, leave balance, last day, permit or base pay. Who may not write the row is now refused first, with no detail.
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

-- 1 -------------------------------------------------------------------------------------------------------------
-- Not security definer on purpose: a request sent straight from the app or a browser runs as "authenticated"; the app's own functions
-- (clock, cover, lending) check for themselves and run as the owner. The name sorts before every other check.
create or replace function app.may_write_first() returns trigger
language plpgsql set search_path = public, pg_temp as $$
declare may boolean; here boolean;
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id then return new; end if;
  if tg_table_name = 'requests' then
    if new.person_id = app.me() then return new; end if;
    may := new.restaurant_id = any (app.can_ids('rota_edit', 2));
  elsif tg_table_name = 'shifts' then may := app.rota_edit_ok(new.restaurant_id, new.department_id);
  elsif tg_table_name = 'hours' then may := new.restaurant_id = any (app.can_ids('hours', 2));
  else may := new.restaurant_id = any (app.can_ids('hours', 2)) or new.restaurant_id = any (app.can_ids('payroll', 1));
  end if;
  if may is not true then raise exception 'new row violates row-level security policy for table "%"', tg_table_name using errcode = '42501'; end if;
  here := app.works_at(new.person_id, new.restaurant_id);
  -- lent here before: may be planned again, as until now; a pay item follows the home restaurant on its date
  if not coalesce(here, false) and tg_table_name = 'shifts' then
    here := exists (select 1 from public.shifts s where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id);
  elsif not coalesce(here, false) and tg_table_name = 'pay_changes' then
    here := app.home_on(new.person_id, new.effective_date) = new.restaurant_id;
  end if;
  if here is not true then raise exception 'This person does not work at this restaurant.' using errcode = '42501'; end if;
  return new;
end $$;
revoke all on function app.may_write_first() from public, anon;
create or replace trigger aa_may_write_first before insert or update of person_id on public.requests for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id on public.shifts for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id on public.hours for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id on public.pay_changes for each row execute function app.may_write_first();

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
-- Shifts of this person that wait for cover go back to them. One that cannot go back (a rule, a locked week, another absence that day) stays to cover.
-- The closed row forgets whose it was: a later absence on the same day opens cover again (round 44).
create or replace function app.cover_back(pid uuid, d1 date, d2 date) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare o public.open_shifts; n int := 0;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and x.reason is distinct from 'no_show'
             and x.work_date between d1 and d2 and not app.week_locked(x.restaurant_id, x.work_date)
             and not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and x.work_date between q.start_date and q.end_date) order by x.start_at for update loop
    begin
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now(), from_person = null where id = o.id;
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
