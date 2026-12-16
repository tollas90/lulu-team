-- 32 Back office staff are never on a rota (Zsolt, 15 Dec 2026).
-- Back office = anyone at the head office, or holding a group role (owner, CEO, group HR, area manager),
-- plus anyone HR marks "Back office: never on a rota" on the person page.

alter table public.people add column if not exists off_rota boolean not null default false;
grant update (off_rota) on public.people to authenticated;

create or replace function app.back_office(pid uuid, rid uuid default null) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.restaurants r
                 where r.id = coalesce(rid, (select restaurant_id from public.people where id = pid)) and r.kind = 'head_office')
      or exists (select 1 from public.role_assignments ra
                 where ra.person_id = pid and ra.role in ('owner', 'ceo', 'group_hr', 'area_manager') and app.role_live(ra))
$$;

-- People: back office is always off the rota; only HR (or the owner) changes the flag by hand.
create or replace function app.guard_off_rota() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.back_office(new.id, new.restaurant_id) then new.off_rota := true; end if;
  if tg_op = 'UPDATE' and new.off_rota is distinct from old.off_rota
     and auth.uid() is not null and current_setting('app.linking', true) is distinct from 'on'
     and not (app.is_hr(old.restaurant_id) or app.is_owner() or app.is_group_hr()) then
    raise exception 'Only HR can change who is on the rota' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists people_off_rota on public.people;
create trigger people_off_rota before insert or update of off_rota, restaurant_id on public.people
  for each row execute function app.guard_off_rota();

-- Giving someone a group role takes them off the rota.
create or replace function app.role_off_rota() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role in ('owner', 'ceo', 'group_hr', 'area_manager') then
    perform set_config('app.linking', 'on', true);
    update public.people set off_rota = true where id = new.person_id and not off_rota;
    perform set_config('app.linking', 'off', true);
  end if;
  return new;
end $$;
drop trigger if exists role_off_rota on public.role_assignments;
create trigger role_off_rota after insert or update of role on public.role_assignments
  for each row execute function app.role_off_rota();

-- Shifts: nobody can put a back office person on a work shift.
create or replace function app.guard_shift_off_rota() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind = 'work' and exists (select 1 from public.people where id = new.person_id and off_rota) then
    raise exception 'Back office staff are not on the rota' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists shifts_off_rota on public.shifts;
create trigger shifts_off_rota before insert or update of person_id, kind on public.shifts
  for each row execute function app.guard_shift_off_rota();

-- Today's back office people.
select set_config('app.linking', 'on', true);
update public.people p set off_rota = true where app.back_office(p.id) and not p.off_rota;
select set_config('app.linking', 'off', true);

-- Cover: never suggest back office people.
create or replace function public.cover_candidates(oid uuid)
returns table(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text)
language sql stable security definer set search_path = public, pg_temp as $$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o)
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1),
         app.starter_block(p.id)
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person and not p.off_rota
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 5 desc, 7 nulls first, 6, 2
  limit 40
$$;
revoke execute on function public.cover_candidates(uuid) from public, anon;
grant execute on function public.cover_candidates(uuid) to authenticated;
revoke execute on function app.back_office(uuid, uuid) from public, anon;
