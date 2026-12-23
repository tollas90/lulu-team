-- Five boards, round 59: a refused task is told to who gave it; clock-out after midnight on the last day; missing hours are
-- shown before payroll; shifts that no longer fit a protection are told to the GM. No existing row is changed.
begin;
CREATE OR REPLACE FUNCTION app.stuck_tell(t tasks)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare h uuid := app.task_holder(t); up uuid;
begin
  if t.restaurant_id is null then return; end if;
  up := case when coalesce(app.task_level(h, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, app.task_today(), array[h])
             else app.task_boss(t.restaurant_id, app.task_today(), array[h]) end;
  if up is distinct from h then perform app.task_tell(up, t, 'A task is stuck', 'Zadatak je zapeo'); end if;
  -- round 59: whoever gave the task hears it too, not only the manager above
  if t.kind = 'manual' and t.created_by is distinct from h and t.created_by is distinct from up then
    perform app.task_tell(t.created_by, t, 'A task you gave is stuck', 'Zadatak koji si dao/la je zapeo');
  end if;
  if app.money_key(t.source_key) then perform app.tell_owners(t, 'A task is stuck', 'Zadatak je zapeo'); end if;
end $function$;
CREATE OR REPLACE FUNCTION public.clock_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'stale', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at <= now() - interval '16 hours' and c.in_at > now() - interval '3 days'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere, 'photo', r.clock_photo) order by r.name)
             from public.restaurants r where r.active and (app.is_member(r.id)
               -- round 59: the last shift of a contract can end after midnight: whoever is still clocked in can clock out
               or exists (select 1 from public.clock_entries c where c.person_id = app.me() and c.restaurant_id = r.id and c.out_at is null and c.in_at > now() - interval '3 days'))), '[]'::jsonb))
$function$;
create or replace function app.missing_hours(p_rids uuid[], p_people uuid[], p_from date, p_to date)
returns table (restaurant_id uuid, person_id uuid, full_name text, work_date date, start_at timestamp, end_at timestamp)
language sql stable security definer set search_path = public, pg_temp as $$
  -- planned shifts that are over, with no hours, no no-show and no absence; a split day counts each half (round 59)
  select s.restaurant_id, s.person_id, p.full_name, s.work_date, s.start_at, s.end_at
    from public.shifts s join public.people p on p.id = s.person_id
   where s.kind = 'work' and s.work_date between p_from and least(p_to, app.business_day() - 1)
     and (p_rids is null or s.restaurant_id = any (p_rids)) and (p_people is null or s.person_id = any (p_people))
     and not p.off_rota and (p.end_date is null or p.end_date >= s.work_date)
     and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = s.work_date and h.start_at < s.end_at and h.end_at > s.start_at)
     and (select count(*) from public.hours h where h.person_id = s.person_id and h.work_date = s.work_date)
         < (select count(*) from public.shifts x where x.person_id = s.person_id and x.work_date = s.work_date and x.kind = 'work')
     and not exists (select 1 from public.requests q where q.person_id = s.person_id and q.status = 'approved' and q.kind <> 'swap' and s.work_date between q.start_date and q.end_date)
$$;
revoke all on function app.missing_hours(uuid[], uuid[], date, date) from public, anon, authenticated;
create or replace function public.hours_missing(p_rids uuid[], p_from date, p_to date)
returns table (restaurant_id uuid, person_id uuid, full_name text, work_date date, start_at timestamp, end_at timestamp)
language sql stable security definer set search_path = public, pg_temp as $$
  select m.* from app.missing_hours((select coalesce(array_agg(r.id), '{}') from public.restaurants r where r.id = any (p_rids) and app.can(r.id, 'hours', 1)),
                                    null, greatest(p_from, p_to - 62), p_to) m
   where not exists (select 1 from public.rota_weeks w where w.restaurant_id = m.restaurant_id and w.status = 'locked' and m.work_date between w.week_start and w.week_start + 6)
   order by m.work_date, m.full_name, m.start_at
$$;
revoke all on function public.hours_missing(uuid[], date, date) from public, anon;
grant execute on function public.hours_missing(uuid[], date, date) to authenticated, service_role;
CREATE OR REPLACE FUNCTION app.payroll_warnings(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb; base jsonb;
begin
  j := app.rules_at(m1);
  -- the month is worked out once and used by every list below (round 43)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', x.person_id, 'full_name', x.full_name, 'hourly_rate', x.hourly_rate, 'monthly_gross', x.monthly_gross)), '[]'::jsonb) into base from app.payroll_month_live(rid, m0) x;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric));
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name), '[]'::jsonb) into ended
    from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('salaried_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.n) order by y.full_name), '[]'::jsonb) from (
      select x.person_id, x.full_name, count(distinct d.day) as n
        from (select distinct b.person_id, b.full_name from jsonb_to_recordset(base) as b(person_id uuid, full_name text, monthly_gross numeric) where b.monthly_gross is not null) x
        join lateral (select s.work_date as day from public.shifts s where s.person_id = x.person_id and s.kind = 'work' and s.work_date between m0 and m1
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
create or replace function app.shift_conflicts(pid uuid) returns table (restaurant_id uuid, work_date date)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  return query select distinct s.restaurant_id, s.work_date from public.shifts s
   where s.person_id = pid and s.kind = 'work' and s.start_at > now() at time zone 'Europe/Belgrade' and s.work_date < app.business_day() + 63
     and app.shift_legal_block(pid, s.restaurant_id, s.work_date, s.start_at, s.end_at, s.break_min, s.id) ~ '^(Under 18|Protected period|Parent of a young child|Needs a document)'
   order by 2;
end $$;
revoke all on function app.shift_conflicts(uuid) from public, anon, authenticated;
create or replace function public.rota_conflicts(pid uuid) returns table (restaurant_id uuid, work_date date)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.* from app.shift_conflicts(pid) c join public.people p on p.id = pid
   where app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner()
$$;
revoke all on function public.rota_conflicts(uuid) from public, anon;
grant execute on function public.rota_conflicts(uuid) to authenticated, service_role;
create or replace function app.protection_changed() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record;
begin
  -- round 59: shifts planned before a protection was recorded stay on the rota, so the GM is told which week to open. No reason is given.
  for x in select c.restaurant_id as rid, date_trunc('week', c.work_date)::date as wk from app.shift_conflicts(new.id) c group by 1, 2 loop
    perform app.notify(app.task_gm(x.rid, app.task_today(), array[new.id]), 'rota_conflict', new.id::text || ':' || x.wk,
      'A rota needs a change', format('A shift in the week of %s no longer fits someone''s papers. Open the rota to see which.', to_char(x.wk, 'DD.MM.YYYY')),
      'Raspored treba izmeniti', format('Smena u nedelji od %s više ne odgovara nečijim papirima. Otvori raspored da vidiš koja.', to_char(x.wk, 'DD.MM.YYYY')),
      '#/rota?r=' || x.rid || '&w=' || x.wk);
  end loop;
  return null;
end $$;
revoke all on function app.protection_changed() from public, anon, authenticated;
create trigger zz_protection_changed after update of no_nights_until, child_born, single_parent, night_consent_at, date_of_birth on public.people
  for each row when (row(old.no_nights_until, old.child_born, old.single_parent, old.night_consent_at, old.date_of_birth)
    is distinct from row(new.no_nights_until, new.child_born, new.single_parent, new.night_consent_at, new.date_of_birth))
  execute function app.protection_changed();
commit;
