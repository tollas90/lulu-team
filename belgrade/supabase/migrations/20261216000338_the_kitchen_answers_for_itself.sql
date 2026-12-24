-- 338 (the chefs' day, approved by Zsolt 24 Dec 2026): the head chef or sous chef publishes the kitchen's own rota (kitchen and
-- stewarding) and the GM is told; the GM publishes the rest of the week as before. Kitchen safety on Today; hours to confirm are
-- counted; the corporate chef gets a message for a warm fridge not solved, a missed list, a failed audit and a late fix.
-- The kitchen answers for its own lists, audits and training: fixes of a kitchen audit go to the head chef; once a corporate chef can
-- sign in, only they (with owners and Group HR) change kitchen questions, procedures, skills and paths. The GM still sees everything.
begin;
alter table public.rota_weeks add column kitchen_published_at timestamptz, add column kitchen_published_by uuid references public.people(id) on delete set null;

grant select (kitchen_published_at, kitchen_published_by) on public.rota_weeks to authenticated;

-- the mark is set by lead_publish_week only
create function app.guard_kitchen_mark() returns trigger language plpgsql set search_path to 'public', 'pg_temp' as $f$
begin
  if current_user = 'authenticated' and (new.kitchen_published_at, new.kitchen_published_by) is distinct from (case when tg_op = 'UPDATE' then old.kitchen_published_at end, case when tg_op = 'UPDATE' then old.kitchen_published_by end) then
    raise exception 'The head chef publishes the kitchen rota' using errcode = '42501';
  end if;
  return new;
end $f$;
create trigger ab_guard_kitchen_mark before insert or update of kitchen_published_at, kitchen_published_by on public.rota_weeks for each row execute function app.guard_kitchen_mark();
revoke all on function app.guard_kitchen_mark() from public, anon, authenticated;

create function app.kitchen_dep(dep uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.departments d where d.id = dep and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding')))
$f$;
-- is this shift out: the whole week is published, or the kitchen published its own part
create function app.shift_out(rid uuid, d date, dep uuid, pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d - (extract(isodow from d)::int - 1)
    and (w.status <> 'draft' or (w.kitchen_published_at is not null and app.kitchen_dep(coalesce(dep, (select p.department_id from public.people p where p.id = pid))))))
$f$;
create function app.in_kitchen() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.people p where p.id = app.me() and app.kitchen_dep(p.department_id))
$f$;
revoke all on function app.kitchen_dep(uuid), app.shift_out(uuid, date, uuid, uuid), app.in_kitchen() from public, anon;
grant execute on function app.shift_out(uuid, date, uuid, uuid), app.in_kitchen() to authenticated;

alter policy members_read on public.shifts using (restaurant_id = any ((select app.can_ids('rota_view', 2))::uuid[])
  or (person_id = app.me() and app.shift_out(restaurant_id, work_date, department_id, person_id)));
alter policy members_read on public.rota_weeks using (restaurant_id = any ((select app.can_ids('rota_view', 2))::uuid[])
  or (app.is_member(restaurant_id) and (status <> 'draft' or (kitchen_published_at is not null and app.in_kitchen()))));

CREATE OR REPLACE FUNCTION public.team_rota(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, department text, job_title text, work_date date, start_at timestamp without time zone, end_at timestamp without time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with w0 as (select week - (extract(isodow from week)::int - 1) as wk)
  select s.person_id, p.full_name, d.name, coalesce(s.job_title, p.job_title), s.work_date, s.start_at, s.end_at
  from w0, public.shifts s
  join public.people p on p.id = s.person_id
  left join public.departments d on d.id = coalesce(s.department_id, p.department_id)
  where s.restaurant_id = rid and s.kind = 'work' and s.work_date between w0.wk and w0.wk + 6
    and app.is_member(rid)
    and app.shift_out(rid, s.work_date, s.department_id, s.person_id)
    -- while only the kitchen is out, the kitchen team sees it
    and (app.week_out(rid, w0.wk) or app.in_kitchen())
  order by d.sort_order nulls last, d.name, p.full_name, s.work_date, s.start_at
$function$;
CREATE OR REPLACE FUNCTION public.clock_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'open', (select jsonb_build_object('rota_end', (select max(s.end_at) at time zone r.timezone from public.shifts s
                 where s.person_id = c.person_id and s.restaurant_id = c.restaurant_id and s.work_date = c.work_date and s.kind = 'work'
                   and s.end_at at time zone r.timezone between c.in_at and now()), 'id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'stale', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at <= now() - interval '16 hours' and c.in_at > now() - interval '3 days'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'shift_at', (select s.restaurant_id from public.shifts s
             where s.person_id = app.me() and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id) and s.kind = 'work' and s.start_at is not null
               and s.work_date between (now() at time zone 'Europe/Belgrade')::date - 1 and (now() at time zone 'Europe/Belgrade')::date + 1
               and s.start_at < (now() at time zone 'Europe/Belgrade') + interval '12 hours' and s.end_at > (now() at time zone 'Europe/Belgrade')
             order by s.start_at limit 1),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere, 'photo', r.clock_photo) order by r.name)
             from public.restaurants r where r.active and (app.is_member(r.id)
               -- round 59: the last shift of a contract can end after midnight: whoever is still clocked in can clock out
               or exists (select 1 from public.clock_entries c where c.person_id = app.me() and c.restaurant_id = r.id and c.out_at is null and c.in_at > now() - interval '3 days'))), '[]'::jsonb))
$function$;
CREATE OR REPLACE FUNCTION app.hours_clean(h hours)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select not coalesce(h.no_show, false) and h.clock_in is not null and h.clock_out is not null and h.rota_start is not null
     and h.clock_in <= h.rota_start + interval '5 minutes'
     and extract(epoch from (h.end_at - h.start_at)) / 3600 - coalesce(h.break_min, 0) / 60.0 <= 12
     and exists (select 1 from public.shifts s
                  where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date
                    and s.kind = 'work' and s.start_at = h.rota_start
                    and h.clock_out >= s.end_at - interval '10 minutes'
                    and h.clock_out <= s.end_at + interval '15 minutes'
                    and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id))
$function$;
CREATE OR REPLACE FUNCTION app.notify_shift()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pid uuid; d date;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not app.shift_out(case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end, d,
                         case when tg_op = 'DELETE' then old.department_id else new.department_id end, pid) then
      continue;
    end if;
    perform app.shift_note(pid, d);
  end loop;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION app.audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o jsonb; n jsonb; k text; j jsonb; rid text;
begin
  -- the rota is a record once the week is published; draft edits are not kept (decision 13)
  if tg_table_name = 'shifts' then
    j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
    if not app.shift_out((j ->> 'restaurant_id')::uuid, (j ->> 'work_date')::date, (j ->> 'department_id')::uuid, (j ->> 'person_id')::uuid) then
      return case when tg_op = 'DELETE' then old else new end;
    end if;
  end if;
  j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  rid := coalesce(j ->> 'id', nullif(concat_ws(':', j ->> 'person_id', j ->> 'item', j ->> 'restaurant_id', j ->> 'month', j ->> 'day'), ''), '');
  if tg_op = 'UPDATE' then
    o := to_jsonb(old); n := to_jsonb(new);
    for k in select key from jsonb_each(n) loop
      if k not in ('id', 'person_id', 'restaurant_id', 'item', 'month', 'day') and not (tg_table_name = 'shifts' and k in ('work_date', 'start_at', 'end_at')) and o -> k is not distinct from n -> k then
        o := o - k; n := n - k;
      end if;
    end loop;
    if o = n then return new; end if;
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), tg_table_name, rid, tg_op, o, n);
    return new;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), tg_table_name, rid, tg_op,
          case when tg_op = 'DELETE' then to_jsonb(old) end,
          case when tg_op = 'INSERT' then to_jsonb(new) end);
  return coalesce(new, old);
end $function$;
CREATE OR REPLACE FUNCTION app.cover_back(pid uuid, d1 date, d2 date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.open_shifts; n int := 0; told int := 0; first_at timestamp; rn text;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and x.reason is distinct from 'no_show' and app.works_on(pid, x.restaurant_id, x.work_date)
             and x.work_date between d1 and d2 and not app.week_locked(x.restaurant_id, x.work_date)
             and not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and x.work_date between q.start_date and q.end_date) order by x.start_at for update loop
    begin
      -- already on that very shift here: nothing to add. Busy with another one: it still needs cover
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.restaurant_id = o.restaurant_id and s.start_at <= o.start_at and s.end_at >= o.end_at) then
        if exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then continue; end if;
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now(), from_person = null where id = o.id;
      n := n + 1;
      if o.start_at > now() at time zone 'Europe/Belgrade' and app.shift_out(o.restaurant_id, o.work_date, o.department_id, pid) then
        told := told + 1;
        if first_at is null then first_at := o.start_at; select name into rn from public.restaurants where id = o.restaurant_id; end if;
      end if;
    exception when others then null;  -- stays to cover
    end;
  end loop;
  perform set_config('app.quiet', 'off', true);
  if told > 0 then
    perform app.notify(pid, 'shift', 'back:' || first_at::date::text, 'You are on the rota again',
      format('%s, %s, %s.', trim(trailing '.' from app.day_en(first_at::date)), to_char(first_at, 'HH24:MI'), rn) || case when told > 1 then format(' More shifts given back: %s.', told - 1) else '' end,
      'Ponovo si u rasporedu',
      format('%s, %s, %s.', trim(trailing '.' from app.day_sr0(first_at::date)), to_char(first_at, 'HH24:MI'), rn) || case when told > 1 then format(' Još vraćenih smena: %s.', told - 1) else '' end,
      '#/team?w=' || (first_at::date - (extract(isodow from first_at)::int - 1))::text || '&d=' || first_at::date::text);
  end if;
  return n;
end $function$;
CREATE OR REPLACE FUNCTION app.can_take(o open_shifts, pid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from public.people p where p.id = pid
     and o.filled_at is null and o.start_at > (now() at time zone 'Europe/Belgrade') and p.id is distinct from o.from_person
     and app.works_at(p.id, o.restaurant_id) and not p.off_rota and not p.is_system
     and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
     and coalesce(o.department_id, (select f.department_id from public.people f where f.id = o.from_person)) = p.department_id
     and app.shift_out(o.restaurant_id, o.work_date, o.department_id, coalesce(o.from_person, p.id))
     and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                       and (s.work_date = o.work_date or (s.start_at < o.end_at + interval '11 hours' and s.end_at > o.start_at - interval '11 hours')))
     and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date)
     and app.starter_block(p.id) is null
     and app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null) is null
     and app.skill_missing(o.restaurant_id, o.job_title, o.department_id, p.id) is null)
$function$;
CREATE OR REPLACE FUNCTION public.my_shift_places()
 RETURNS TABLE(id uuid, name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select r.id, r.name from public.restaurants r
   where r.id in (select s.restaurant_id from public.shifts s where s.person_id = app.me()
                     and s.work_date between (now() at time zone 'Europe/Belgrade')::date - 7 and (now() at time zone 'Europe/Belgrade')::date + 60
                     and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id))
$function$;
CREATE OR REPLACE FUNCTION public.swap_times(reqs uuid[])
 RETURNS TABLE(id uuid, times text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select r.id, string_agg(to_char(s.start_at, 'HH24:MI') || '–' || to_char(s.end_at, 'HH24:MI'), ' + ' order by s.start_at)
    from public.requests r join public.shifts s on s.person_id = r.person_id and s.restaurant_id = r.restaurant_id and s.kind = 'work' and s.work_date between r.start_date and r.end_date
   where r.id = any (reqs) and r.kind = 'swap' and r.status = 'pending' and app.me() in (r.person_id, r.swap_person_id) and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id)
   group by r.id
$function$;
CREATE OR REPLACE FUNCTION public.rota_changes(rid uuid, p_week date)
 RETURNS TABLE(at timestamp with time zone, who text, action text, person text, work_date date, was text, now_is text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w public.rota_weeks;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select * into w from public.rota_weeks x where x.restaurant_id = rid and x.week_start = p_week;
  if coalesce(w.published_at, w.kitchen_published_at) is null then return; end if;
  return query
  select a.at, coalesce(pa.full_name, 'System'), a.action,
         (select full_name from public.people where id = app.shift_field(a.row_id, a.old_row, a.new_row, 'person_id')::uuid),
         app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date,
         case when a.old_row is not null then concat_ws(' ',
            case when a.action = 'UPDATE' and a.old_row ->> 'person_id' is distinct from a.new_row ->> 'person_id'
                 then (select full_name from public.people where id = (a.old_row ->> 'person_id')::uuid) end,
            to_char(app.shift_field(a.row_id, null, a.old_row, 'start_at')::timestamp, 'HH24:MI') || '–' || to_char(app.shift_field(a.row_id, null, a.old_row, 'end_at')::timestamp, 'HH24:MI')) end,
         case when a.new_row is not null and a.action <> 'DELETE' then
            to_char(app.shift_field(a.row_id, null, a.new_row, 'start_at')::timestamp, 'HH24:MI') || '–' || to_char(app.shift_field(a.row_id, null, a.new_row, 'end_at')::timestamp, 'HH24:MI') end
    from public.audit_log a left join public.people pa on pa.id = a.actor
   where a.table_name = 'shifts' and a.at > coalesce(w.published_at, w.kitchen_published_at)
     and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
     and app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date between w.week_start and w.week_start + 6
   order by a.at;
end $function$;

CREATE OR REPLACE FUNCTION public.lead_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; w0 date := week - (extract(isodow from week)::int - 1);
begin
  select * into l from app.lead_dept();
  if l.dep is null then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  return jsonb_build_object('restaurant_id', l.rid, 'department', (select name from public.departments where id = l.dep), 'week', w0,
    'status', (select case when w.status = 'draft' and w.kitchen_published_at is not null and app.plans_kitchen() then 'published' else w.status end
                 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0),
    'kitchen_only', coalesce((select w.status = 'draft' and w.kitchen_published_at is not null from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0), false),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'dept', (select d.name from public.departments d where d.id = p.department_id), 'manager', app.person_rank(p.id) > 0) order by p.full_name), '[]'::jsonb)
                 from public.people p where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system
                  and (p.end_date is null or p.end_date >= w0)),
    'warnings', app.lead_warnings(l.rid, l.dep, w0),
    'missing', (select coalesce(jsonb_object_agg(p.id, m.miss), '{}'::jsonb) from public.people p
                  cross join lateral (select app.skill_missing(l.rid, p.job_title, p.department_id, p.id) as miss) m
                 where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system and m.miss is not null),
    'gaps', app.lead_gaps(l.rid, l.dep, w0),
    -- dates and a plain kind only: sickness and maternity show as "away"
    'away', (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'from', q.start_date, 'to', q.end_date, 'pending', q.status = 'pending',
                      'what', case when q.kind = 'day_off' then 'day off' when q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave') then 'leave' else 'away' end)
                      order by q.start_date), '[]'::jsonb)
               from public.requests q join public.people p on p.id = q.person_id
              where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and q.kind <> 'swap' and q.status in ('pending', 'approved')
                and q.start_date <= w0 + 6 and q.end_date >= w0),
    'week_hours', (select coalesce(jsonb_object_agg(y.person_id, y.h), '{}'::jsonb) from (
        select s.person_id, round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1) as h
          from public.shifts s join public.people p on p.id = s.person_id
         where p.department_id = any (app.lead_deps()) and p.restaurant_id = l.rid and s.kind = 'work' and s.work_date between w0 and w0 + 6 group by s.person_id) y),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'person_id', s.person_id, 'day', s.work_date, 'kind', s.kind,
                        'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'), 'break_min', s.break_min) order by s.start_at), '[]'::jsonb)
                 from public.shifts s join public.people p on p.id = s.person_id
                where s.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and s.work_date between w0 and w0 + 6),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person_id', h.person_id, 'name', p.full_name, 'day', h.work_date,
                       'start', to_char(h.start_at, 'HH24:MI'), 'end', to_char(h.end_at, 'HH24:MI'), 'break_min', h.break_min, 'clocked', h.clock_out is not null,
                       'late', case when h.clock_in > h.rota_start + interval '5 minutes' then app.real_minutes(h.rota_start, h.clock_in) end,
                       'early', case when h.clock_out < (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start) - interval '10 minutes'
                                    then app.real_minutes(h.clock_out, (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start)) end,
                       'confirmed', h.confirmed_by is not null,
                       'can', app.is_head_chef() and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and h.person_id <> app.me()
                              and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)) order by h.work_date, p.full_name), '[]'::jsonb)
                from public.hours h join public.people p on p.id = h.person_id
               where h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.work_date between w0 and w0 + 6));
end $function$;
CREATE OR REPLACE FUNCTION public.lead_save_shift(p_pid uuid, p_day date, p_start time without time zone DEFAULT NULL::time without time zone, p_end time without time zone DEFAULT NULL::time without time zone, p_break integer DEFAULT 0)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; p public.people; s public.shifts; s_at timestamp; e_at timestamp; published boolean; was int := 0; will int;
  who text; pname text; brk int := greatest(coalesce(p_break, 0), 0);
begin
  select * into l from app.lead_dept();
  select * into p from public.people where id = p_pid;
  if l.dep is null or p.id is null or not coalesce(p.department_id = any (app.lead_deps()), false) or p.restaurant_id <> l.rid or p.off_rota or app.person_rank(p.id) > 0 then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if p_day < (now() at time zone 'Europe/Belgrade')::date then raise exception 'Past days are not planned any more' using errcode = '23514'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'locked') then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  published := exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1)
                 and (w.status = 'published' or (w.kitchen_published_at is not null and app.plans_kitchen())));
  if published and p_pid = app.me() then
    raise exception 'Your own published shift is changed by the GM' using errcode = '42501';
  end if;
  if (select count(*) from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid) > 1 then
    raise exception 'This day has a split shift: the manager changes it' using errcode = '23514';
  end if;
  if exists (select 1 from public.clock_entries c where c.person_id = p_pid and c.work_date = p_day) then
    raise exception 'This day is already clocked in: the manager changes the shift' using errcode = '23514';
  end if;
  select * into s from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid;
  if s.id is not null and s.kind <> 'work' then raise exception 'This day is marked off or leave: the manager changes it' using errcode = '23514'; end if;
  if p_start is null or p_end is null then
    if s.id is not null then delete from public.shifts where id = s.id; end if;
    perform app.lead_tell_gm(p_day);
    return;
  end if;
  if exists (select 1 from public.requests q where q.person_id = p_pid and q.status = 'approved' and q.kind <> 'swap'
               and p_day between q.start_date and q.end_date) then
    raise exception 'They have approved leave or a day off then: ask the manager' using errcode = '23514';
  end if;
  s_at := p_day + p_start; e_at := p_day + p_end + case when p_end <= p_start then interval '1 day' else interval '0' end;
  if s.id is not null then was := app.real_minutes(s.start_at, s.end_at) - s.break_min; end if;
  will := app.real_minutes(s_at, e_at) - brk;
  begin
  if s.id is null then
    insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind, department_id)
    values (l.rid, p_pid, p_day, s_at, e_at, brk, 'work', p.department_id);
  else
    update public.shifts set start_at = s_at, end_at = e_at, break_min = brk where id = s.id;
  end if;
  exception when others then
    if sqlerrm ~* '(protected period|sick leave|pregnan|small child|maternity)' then raise exception 'Not allowed for this person: ask the manager' using errcode = '23514'; end if;
    raise;
  end;
  if published and will > was then
    insert into app.lead_stretch (person_id, restaurant_id, work_date, lead_id) values (p_pid, l.rid, p_day, app.me()) on conflict do nothing;
    update public.hours set lead_stretched = true where person_id = p_pid and restaurant_id = l.rid and work_date = p_day;
    select full_name into who from public.people where id = app.me();
    pname := p.full_name;
    perform app.notify(ra.person_id, 'lead_longer', p_pid::text || ':' || p_day || ':' || extract(epoch from now())::bigint,
        'A published shift was made longer',
        format('%s made the shift of %s on %s longer: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        'Objavljena smena je produžena',
        format('%s je produžio/la smenu za %s, %s: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        '#/rota?r=' || l.rid || '&w=' || (p_day - (extract(isodow from p_day)::int - 1)))
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform app.lead_tell_gm(p_day);
end $function$;
CREATE OR REPLACE FUNCTION public.lead_copy_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w0 date := week - (extract(isodow from week)::int - 1); s record; n int := 0; bad jsonb := '[]'::jsonb;
begin
  if not app.plans_kitchen() then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = (select l.rid from app.lead_dept() l) and w.week_start = w0 and (w.status <> 'draft' or w.kitchen_published_at is not null)) then
    raise exception 'This week is already published: change single shifts' using errcode = '23514';
  end if;
  for s in select x.person_id, p.full_name, x.work_date + 7 as day, min(x.start_at)::time as t0, min(x.end_at)::time as t1, min(x.break_min) as brk
             from public.shifts x join public.people p on p.id = x.person_id
            where x.restaurant_id = (select l.rid from app.lead_dept() l) and p.restaurant_id = x.restaurant_id and p.department_id = any (app.lead_deps()) and x.kind = 'work'
              and x.work_date between w0 - 7 and w0 - 1 and x.work_date + 7 >= app.business_day() and app.person_rank(p.id) = 0
              and not exists (select 1 from public.shifts y where y.person_id = x.person_id and y.work_date = x.work_date + 7)
              and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and x.work_date + 7 between q.start_date and q.end_date)
            group by 1, 2, 3 having count(*) = 1 order by 3, 2 loop
    begin
      perform public.lead_save_shift(s.person_id, s.day, s.t0, s.t1, s.brk);
      n := n + 1;
    exception when others then
      bad := bad || jsonb_build_object('name', s.full_name, 'day', s.day, 'why', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('copied', n, 'skipped', bad);
end $function$;
CREATE OR REPLACE FUNCTION app.lead_tell_gm(p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; w0 date := p_day - (extract(isodow from p_day)::int - 1); n int;
begin
  select * into l from app.lead_dept();
  if not exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0
                   and (w.status = 'published' or (w.kitchen_published_at is not null and app.plans_kitchen()))) then return; end if;
  n := jsonb_array_length(app.lead_warnings(l.rid, l.dep, w0));
  if jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0)) > 0 then
    perform app.notify(ra.person_id, 'lead_rota', l.rid::text || ':' || w0 || ':skills', 'A shift lacks a needed skill',
        format('%s changed the published rota of the week of %s: shifts lacking a skill: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0))),
        'U smeni fali veština', format('%s je promenio/la objavljen raspored za nedelju od %s: smene kojima fali veština: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0))),
        '#/rota?r=' || l.rid || '&w=' || w0)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  if n = 0 then return; end if;
  perform app.notify(ra.person_id, 'lead_rota', l.rid::text || ':' || w0, 'Department rota has warnings',
      format('%s changed the published rota of the week of %s: %s warnings.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), n),
      'Raspored odeljenja ima upozorenja', format('%s je promenio/la objavljen raspored za nedelju od %s: upozorenja: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), n),
      '#/rota?r=' || l.rid || '&w=' || w0)
    from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
end $function$;
-- the kitchen that already has its rota is not told again when the GM publishes the rest
CREATE OR REPLACE FUNCTION app.notify_rota()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pid uuid; rname text; was jsonb; now_ jsonb; x record; d date;
begin
  if tg_op = 'UPDATE' and old.status = 'published' and new.status = 'draft' then
    insert into app.rota_before (week_id, shifts) values (new.id, app.week_work(new.restaurant_id, new.week_start))
      on conflict (week_id) do update set shifts = excluded.shifts, kept_at = now();
    return new;
  end if;
  if auth.uid() is null or new.status <> 'published' or (tg_op = 'UPDATE' and old.status <> 'draft') then return new; end if;
  -- published again after a correction: say what changed, also to someone left with no shift
  select b.shifts into was from app.rota_before b where b.week_id = new.id;
  if was is not null then
    update app.rota_before set shifts = null where week_id = new.id;
    now_ := app.week_work(new.restaurant_id, new.week_start);
    select name into rname from public.restaurants where id = new.restaurant_id;
    for x in select split_part(z.k, '|', 1)::uuid as pid, array_agg(split_part(z.k, '|', 2)::date order by z.k) as ds,
                    bool_or(position(split_part(z.k, '|', 1) in was::text) > 0) as had
               from (select jsonb_object_keys(was || now_) as k) z
              where was ->> z.k is distinct from now_ ->> z.k and split_part(z.k, '|', 2)::date >= (now() at time zone 'Europe/Belgrade')::date
                and (new.kitchen_published_at is null or not app.kitchen_dep((select p.department_id from public.people p where p.id = split_part(z.k, '|', 1)::uuid)))
              group by split_part(z.k, '|', 1) loop
      if x.had and cardinality(x.ds) <= 3 then
        foreach d in array x.ds loop perform app.shift_note(x.pid, d); end loop;
      else
        perform app.notify(x.pid, 'rota', new.restaurant_id::text || new.week_start::text,
          case when x.had then 'Rota changed' else 'Rota published' end,
          format(case when x.had then '%s: %s of your shifts in the week of %s changed. Look again.' else '%s: your shifts for the week of %3$s are on the rota.' end, rname, cardinality(x.ds), to_char(new.week_start, 'DD.MM')),
          case when x.had then 'Raspored je promenjen' else 'Raspored je objavljen' end,
          format(case when x.had then '%s: promena u tvojim smenama za nedelju od %3$s (dana: %2$s). Pogledaj ponovo.' else '%s: tvoje smene za nedelju od %3$s su u rasporedu.' end, rname, cardinality(x.ds), to_char(new.week_start, 'DD.MM.')),
          '#/team?w=' || new.week_start::text);
      end if;
    end loop;
    return new;
  end if;
  select name into rname from public.restaurants where id = new.restaurant_id;
  for pid in select distinct s.person_id from public.shifts s join public.people p on p.id = s.person_id
              where s.restaurant_id = new.restaurant_id and s.kind = 'work' and s.work_date between new.week_start and new.week_start + 6
                and (new.kitchen_published_at is null or not app.kitchen_dep(coalesce(s.department_id, p.department_id))) loop
    perform app.notify(pid, 'rota', new.restaurant_id::text || new.week_start::text,
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/team?w=' || new.week_start::text);
  end loop;
  return new;
end $function$;

create function public.lead_publish_week(week date) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare l record; w0 date := week - (extract(isodow from week)::int - 1); rn text; who text; bad record; pid uuid; n int := 0; h numeric; warn int; ids uuid[];
begin
  if not app.plans_kitchen() then raise exception 'Only the head chef or the sous chef publishes the kitchen rota' using errcode = '42501'; end if;
  select * into l from app.lead_dept();
  if w0 + 6 < app.business_day() then raise exception 'This week is over' using errcode = '23514'; end if;
  insert into public.rota_weeks (restaurant_id, week_start) values (l.rid, w0) on conflict (restaurant_id, week_start) do nothing;
  perform 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0 and w.status = 'draft' and w.kitchen_published_at is null for update;
  if not found then raise exception 'This week is already published: change single shifts' using errcode = '23514'; end if;
  select array_agg(s.id) into ids from public.shifts s join public.people p on p.id = s.person_id
   where s.restaurant_id = l.rid and s.kind = 'work' and s.work_date between w0 and w0 + 6 and app.kitchen_dep(coalesce(s.department_id, p.department_id));
  if ids is null then raise exception 'Plan the shifts first: nobody is on the kitchen rota yet' using errcode = '23514'; end if;
  select x.*, p.full_name into bad from (
    select s.person_id, s.work_date, app.shift_legal_block(s.person_id, s.restaurant_id, s.work_date, s.start_at, s.end_at, s.break_min, s.id) as why from public.shifts s where s.id = any (ids)) x
    join public.people p on p.id = x.person_id where x.why is not null limit 1;
  if bad.person_id is not null then
    raise exception 'This week cannot be published: % on %: %. Change that shift first', bad.full_name, to_char(bad.work_date, 'DD.MM.'),
      case when bad.why ~* '(protected period|sick leave|pregnan|small child|maternity)' then 'Not allowed for this person: ask the manager' else bad.why end using errcode = '23514';
  end if;
  update public.rota_weeks set kitchen_published_at = now(), kitchen_published_by = app.me() where restaurant_id = l.rid and week_start = w0;
  select name into rn from public.restaurants where id = l.rid;
  select full_name into who from public.people where id = app.me();
  for pid in select distinct s.person_id from public.shifts s where s.id = any (ids) loop
    n := n + 1;
    perform app.notify(pid, 'rota', l.rid::text || w0::text, 'Rota published', format('%s: your shifts for the week of %s are on the rota.', rn, to_char(w0, 'DD.MM')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rn, to_char(w0, 'DD.MM.')), '#/team?w=' || w0::text);
  end loop;
  select round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60) into h from public.shifts s where s.id = any (ids);
  warn := jsonb_array_length(app.lead_warnings(l.rid, l.dep, w0));
  perform app.notify(ra.person_id, 'kitchen_rota', l.rid::text || ':' || w0, 'The kitchen rota is published',
      format('%s, week of %s, by %s: %s people, %s hours.', rn, to_char(w0, 'DD.MM.'), who, n, h) || case when warn > 0 then format(' Labour rule warnings: %s.', warn) else '' end,
      'Raspored kuhinje je objavljen',
      format('%s, nedelja od %s, %s. Ljudi: %s, sati: %s.', rn, to_char(w0, 'DD.MM.'), who, n, h) || case when warn > 0 then format(' Upozorenja o radnim pravilima: %s.', warn) else '' end,
      '#/rota?r=' || l.rid || '&w=' || w0)
    from (select distinct a.person_id from public.role_assignments a where a.restaurant_id = l.rid and a.role::text = 'gm' and app.role_live(a)) ra;
  return jsonb_build_object('people', n, 'warnings', warn);
end $f$;
revoke all on function public.lead_publish_week(date) from public, anon;
grant execute on function public.lead_publish_week(date) to authenticated;

-- kitchen safety of one restaurant now: today's two lists, and readings out of range that are still open
create function app.kitchen_safety(rid uuid) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select jsonb_build_object(
    'lists', (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'status', e.status) order by t.key desc), '[]'::jsonb)
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.business_day()::text
               where t.restaurant_id = rid and t.kind = 'checklist' and t.active and t.key like 'k%'),
    'out', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'label', o.check_item ->> 'label', 'label_sr', o.check_item ->> 'label_sr', 'title', o.title, 'title_sr', o.title_sr, 'since', o.created_at, 'fixed', o.done_by is not null) order by o.created_at), '[]'::jsonb)
              from public.ops_issues o where o.restaurant_id = rid and o.status = 'open' and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'))
$f$;
revoke all on function app.kitchen_safety(uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; deps uuid[]; d date := app.business_day(); share numeric; res jsonb;
begin
  if not app.plans_kitchen() then raise exception 'Only the head chef sees this' using errcode = '42501'; end if;
  select l.rid into rid from app.lead_dept() l;
  deps := app.lead_deps();
  perform set_config('app.chef_day', 'on', true);
  -- only days that are closed, so the cost and the sales are of the same days
  select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
    cross join lateral (select sum(x.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[rid]) x where x.department_id = any (deps)) l
   where c.restaurant_id = rid and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
  perform set_config('app.chef_day', 'off', true);
  select jsonb_build_object('restaurant_id', rid, 'day', d, 'full', app.is_head_chef(), 'safety', app.kitchen_safety(rid),
    -- the same rows the Hours part offers to confirm
    'to_confirm', (select jsonb_build_object('n', count(*), 'week', min(h.work_date - (extract(isodow from h.work_date)::int - 1)), 'since', min(h.work_date)) from public.hours h join public.people p on p.id = h.person_id
        where app.is_head_chef() and h.restaurant_id = rid and h.work_date between d - 35 and d and p.department_id = any (deps) and h.confirmed_by is null and h.clock_out is not null
          and not h.hand_made and not h.no_show and h.person_id <> app.me() and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)),
    'share', case when app.is_head_chef() then share end,
    'sales', (select coalesce(jsonb_agg(jsonb_build_object('day', c.business_date, 'sales', round(c.sales_ex_vat), 'covers', c.covers, 'closed', c.closed_all_day) order by c.business_date desc), '[]'::jsonb)
                from public.daily_closes c where c.restaurant_id = rid and c.business_date between d - 7 and d - 1 and app.is_head_chef()),
    'guests', coalesce((select o.covers from public.forecast_overrides o where o.restaurant_id = rid and o.day = d),
                (select round(avg(c.covers)) from public.daily_closes c where c.restaurant_id = rid and not c.closed_all_day and c.business_date in (d - 7, d - 14, d - 21, d - 28))),
    'team', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', s.job_title, 'phone', p.phone, 'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'),
                 'in', exists (select 1 from public.clock_entries c where c.person_id = p.id and c.restaurant_id = rid and c.work_date = d and c.out_at is null),
                 'late', s.start_at < (now() at time zone 'Europe/Belgrade') - interval '10 minutes' and s.end_at > (now() at time zone 'Europe/Belgrade')
                   and not exists (select 1 from public.clock_entries c where c.person_id = p.id and c.work_date = d and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))
                   and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = d and h.no_show)
                   and not exists (select 1 from public.daily_closes z where z.restaurant_id = rid and z.business_date = d and z.closed_all_day)) order by s.start_at, p.full_name), '[]'::jsonb)
               from public.shifts s join public.people p on p.id = s.person_id where s.restaurant_id = rid and s.work_date = d and s.kind = 'work' and s.department_id = any (deps)),
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'person_id', q.person_id, 'name', p.full_name, 'kind', q.kind, 'start_date', q.start_date, 'end_date', q.end_date, 'note', q.note,
                   'swap_person_id', q.swap_person_id, 'swap_name', sp.full_name, 'swap_agreed_at', q.swap_agreed_at, 'created_at', q.created_at,
                   'also', (select count(distinct o.person_id) from public.requests o join public.people op on op.id = o.person_id where o.restaurant_id = rid and o.id <> q.id and o.status = 'approved' and o.kind <> 'swap'
                             and op.department_id = any (deps) and o.start_date <= q.end_date and o.end_date >= q.start_date)) order by q.start_date), '[]'::jsonb)
                   from public.requests q join public.people p on p.id = q.person_id left join public.people sp on sp.id = q.swap_person_id
                  where q.restaurant_id = rid and q.status = 'pending' and q.end_date >= d and app.chef_decides(q)),
    'open', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'day', o.work_date, 'start', to_char(o.start_at, 'HH24:MI'), 'end', to_char(o.end_at, 'HH24:MI'), 'job_title', o.job_title,
                 'free', app.chef_free(o)) order by o.start_at), '[]'::jsonb)
               from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.department_id = any (deps) and o.end_at > (now() at time zone 'Europe/Belgrade') and o.work_date <= d + 7)) into res;
  return res;
end $function$;
CREATE OR REPLACE FUNCTION public.group_chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date := app.business_day(); r record; res jsonb := '[]'::jsonb; share numeric; deps uuid[];
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  for r in select x.id, x.name from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and (y.name ~* app.dept_re('kitchen') or y.name ~* app.dept_re('stewarding')));
    perform set_config('app.chef_day', 'on', true);
    select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
      cross join lateral (select sum(z.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[r.id]) z where z.department_id = any (deps)) l
     where c.restaurant_id = r.id and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
    perform set_config('app.chef_day', 'off', true);
    res := res || jsonb_build_object('id', r.id, 'name', r.name, 'share', share, 'safety', app.kitchen_safety(r.id),
      'head_chef', (select p.full_name from public.people p where p.restaurant_id = r.id and p.head_chef and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'audits', (select coalesce(jsonb_agg(jsonb_build_object('title', a.title, 'title_sr', a.title_sr, 'id', a.id, 'score', a.score, 'crit', a.crit_fail, 'low', a.low_coverage, 'at', a.filled_at) order by a.base), '[]'::jsonb)
        from (select distinct on (app.audit_base_key(t.key)) app.audit_base_key(t.key) as base, t.title, t.title_sr, e.id, e.score, e.crit_fail, e.low_coverage, e.filled_at
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.status = 'done' and e.voided_at is null
               where t.kind = 'audit' and t.active and app.chef_audit(t.key) and (t.restaurant_id is null or t.restaurant_id = r.id)
               order by app.audit_base_key(t.key), e.filled_at desc nulls last) a),
      'fixes', (select jsonb_build_object('open', count(*), 'late', count(*) filter (where f.due_at < now()), 'critical', count(*) filter (where f.severity = 'critical'))
                  from public.audit_fixes f where f.restaurant_id = r.id and f.status in ('open', 'verify') and app.chef_audit_entry(f.entry_id)),
      'checks', (select jsonb_build_object('due', count(*), 'done', count(*) filter (where e.status = 'done'))
                   from generate_series(d - 7, d - 1, interval '1 day') g
                   join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= t.since
                   left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = g::date::text
                  where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = g::date and c.closed_all_day)),
      'reading', (select jsonb_build_object('of', count(*), 'done', count(*) filter (where app.sop_state(s.id, u.person_id) = 'read'))
                    from public.sops s cross join lateral app.sop_audience(s) u where s.status = 'published' and s.dept in ('kitchen', 'stewarding') and u.restaurant_id = r.id));
  end loop;
  return jsonb_build_object('day', d, 'kitchens', res,
    'drafts', (select count(*) from public.sop_drafts x join public.sops s on s.id = x.sop_id where s.dept in ('kitchen', 'stewarding') and s.status <> 'archived'));
end $function$;

-- the corporate chef hears about serious things in any kitchen, each one once
create function app.chef_watch() returns integer language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare p record; m record; n int := 0; d date := app.business_day();
begin
  for p in select id from public.people where group_chef and not is_system and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) loop
    for m in
      select 'warm:' || o.id as ref, 'Still out of range' as te, format('%s: %s. Not solved for 2 hours.', r.name, o.title) as be,
             'I dalje van granica' as ts, format('%s: %s. Nije rešeno 2 sata.', r.name, coalesce(o.title_sr, o.title)) as bs, '#/kitchens' as url
        from public.ops_issues o join public.restaurants r on r.id = o.restaurant_id
       where o.status = 'open' and o.done_by is null and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'
         and o.created_at between now() - interval '3 days' and now() - interval '2 hours'
      union all
      select 'missed:' || r.id || ':' || (d - 1), 'Kitchen checklist not finished',
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_en(d - 1)), string_agg(case when app.check_which(t.key) = 'kitchen_opening' then 'opening list' else 'closing list' end, ', ' order by t.key desc)),
             'Lista kuhinje nije završena',
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_sr0(d - 1)), string_agg(case when app.check_which(t.key) = 'kitchen_opening' then 'lista za otvaranje' else 'lista za zatvaranje' end, ', ' order by t.key desc)),
             '#/checkhistory?r=' || r.id
        from public.restaurants r join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and d - 1 >= t.since
        left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = (d - 1)::text
       where r.active and r.kind = 'restaurant' and coalesce(r.opening_date, d) <= d - 1 and e.status is distinct from 'done'
         and (now() at time zone 'Europe/Belgrade')::time >= '09:00'
         and not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = d - 1 and c.closed_all_day)
       group by r.id, r.name
      union all
      select 'audit:' || e.id, 'Kitchen audit failed', format('%s: %s, %s%%%s.', r.name, t.title, round(e.score), case when e.crit_fail then ', critical point failed' else '' end),
             'Kontrola kuhinje nije prošla', format('%s: %s, %s%%%s.', r.name, coalesce(t.title_sr, t.title), round(e.score), case when e.crit_fail then ', pala je kritična stavka' else '' end), '#/form?id=' || e.id
        from public.form_entries e join public.form_templates t on t.id = e.template_id join public.restaurants r on r.id = e.restaurant_id
       where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and app.chef_audit(t.key) and (e.crit_fail or e.score < 80)
         and e.filled_at > now() - interval '3 days' and e.started_by is distinct from p.id
      union all
      select 'fix:' || f.id, 'A kitchen fix is late', format('%s: %s. Due %s', r.name, f.label, to_char(f.due_at at time zone 'Europe/Belgrade', 'DD.MM.')),
             'Mera u kuhinji kasni', format('%s: %s. Rok %s', r.name, coalesce(f.label_sr, f.label), to_char(f.due_at at time zone 'Europe/Belgrade', 'DD.MM.')), '#/audits?r=' || r.id
        from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id
       where f.status = 'open' and f.due_at < now() and f.due_at > now() - interval '7 days' and app.chef_audit_entry(f.entry_id)
    loop
      if exists (select 1 from public.notifications x where x.person_id = p.id and x.kind = 'chef_watch' and x.ref = m.ref) then continue; end if;
      perform app.notify(p.id, 'chef_watch', m.ref, m.te, left(m.be, 600), m.ts, left(m.bs, 600), m.url);
      n := n + 1;
    end loop;
  end loop;
  return n;
end $f$;
revoke all on function app.chef_watch() from public, anon, authenticated;
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-chef-watch', '10 * * * *', 'select app.chef_watch()');
  end if;
end $cron$;

-- The kitchen answers for its own checklists, audits and training (Zsolt, 24 Dec 2026). Once the corporate chef can sign in, they alone
-- (with owners and group HR) change the kitchen's questions, procedures, checks and skills; a GM sees everything. Until then it stays with the GM.
create function app.group_chef_id() returns uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select p.id from public.people p where p.group_chef and p.user_id is not null and not p.is_system
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date) order by p.id limit 1
$f$;
create function app.chef_dept(d text) returns boolean language sql immutable set search_path to 'public', 'pg_temp' as $f$ select coalesce(d in ('kitchen', 'stewarding'), false) $f$;
-- the head chef in their restaurant and the corporate chef everywhere look after the fixes of kitchen audits
create function app.runs_kitchen_fix(entry uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.chef_audit_entry(entry) and (app.is_group_chef() or (app.is_head_chef() and exists (select 1 from app.lead_dept() l where l.rid = runs_kitchen_fix.rid)))
$f$;
create function app.kitchen_position(pos text) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.people p where lower(btrim(p.job_title)) = lower(btrim(pos)) and app.kitchen_dep(p.department_id))
$f$;
create function app.path_may_write(rid uuid, pos text) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.path_may_edit(rid) or (app.is_group_chef() and app.kitchen_position(pos))
$f$;
revoke all on function app.group_chef_id(), app.chef_dept(text), app.runs_kitchen_fix(uuid, uuid), app.kitchen_position(text), app.path_may_write(uuid, text) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.sop_may_publish_in(d text, rids uuid[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case when app.chef_dept(d) and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef()
              else app.sop_may_publish(rids) or (app.chef_dept(d) and app.is_group_chef()) end
$function$;
CREATE OR REPLACE FUNCTION app.sop_draft_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.sops; t public.tasks; rid uuid; gm uuid; rids uuid[];
begin
  if tg_op = 'DELETE' then
    perform app.ac_close('sopdraft:' || old.sop_id, app.me());
    return null;
  end if;
  rids := app.ac_rids(new.content);
  if app.me() is null or app.sop_may_publish_in(new.content ->> 'dept', rids) then return null; end if;
  rid := rids[1];
  gm := coalesce(case when app.chef_dept(new.content ->> 'dept') then app.group_chef_id() end, app.task_gm(rid, app.task_today(), array[app.me()]));
  if gm is null then return null; end if;
  select * into s from public.sops where id = new.sop_id;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'manual', 'sopdraft:' || new.sop_id, left('Review SOP draft: ' || (new.content ->> 'title'), 160),
          left('Pregledaj nacrt SOP-a: ' || coalesce(new.content ->> 'title_sr', new.content ->> 'title'), 160),
          '#/academy/sop?id=' || new.sop_id, gm, app.me(), app.task_today() + 3)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, stuck_reason = null,
    title = excluded.title, title_sr = excluded.title_sr, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is not null then
    perform app.task_log(t.id, 'created', gm);
    perform app.task_tell(gm, t, 'A procedure draft waits for you', 'Nacrt procedure čeka tebe');
  end if;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION app.check_draft_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.tasks; rids uuid[]; gm uuid;
begin
  if new.draft is null or new.status = 'archived' then
    if old.draft is not null then perform app.ac_close('checkdraft:' || new.id, app.me()); end if;
    return null;
  end if;
  if new.draft is not distinct from old.draft and new.saved_by is not distinct from old.saved_by then return null; end if;
  rids := app.ac_rids(new.draft);
  if app.me() is null or app.sop_may_publish_in(new.draft ->> 'dept', rids) then return null; end if;
  gm := coalesce(case when app.chef_dept(new.draft ->> 'dept') then app.group_chef_id() end, app.task_gm(rids[1], app.task_today(), array[app.me()]));
  if gm is null then return null; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rids[1], 'manual', 'checkdraft:' || new.id, left('Review check draft: ' || coalesce(new.draft ->> 'title', new.title), 160),
          left('Pregledaj nacrt provere: ' || coalesce(nullif(new.draft ->> 'title_sr', ''), new.draft ->> 'title', new.title), 160),
          '#/academy/check?id=' || new.id, gm, app.me(), app.task_today() + 3)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, stuck_reason = null,
    title = excluded.title, title_sr = excluded.title_sr, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is not null then
    perform app.task_log(t.id, 'created', gm);
    perform app.task_tell(gm, t, 'A check draft waits for you', 'Nacrt provere čeka tebe');
  end if;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION public.sop_editor_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare g boolean := app.is_group_hr() or app.is_owner(); l record; gm_of uuid[]; mine uuid[]; depts text[];
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  select x.rid, x.dep into l from app.sop_depts() x join public.departments dp on dp.id = x.dep order by (dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')) desc limit 1;
  select coalesce(array_agg(r.id), '{}') into gm_of from public.restaurants r where r.active and app.is_gm(r.id);
  if not g and app.is_group_chef() then
    g := true; depts := '{kitchen,stewarding}'; mine := array(select id from public.restaurants where active);
  elsif g or cardinality(gm_of) > 0 then
    depts := case when g or app.group_chef_id() is null then '{kitchen,bar,floor,stewarding,management,all}'::text[] else '{bar,floor,management,all}'::text[] end;
    mine := case when g then array(select id from public.restaurants where active) else gm_of end;
  else
    select coalesce(array_agg(d), '{}') into depts from unnest('{kitchen,bar}'::text[]) d
      where exists (select 1 from public.departments dp where dp.id = l.dep and dp.name ~* app.dept_re(d));
    mine := array[l.rid];
  end if;
  return jsonb_build_object('group', g, 'depts', to_jsonb(depts),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb)
                      from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(n order by n), '[]'::jsonb) from (
        select distinct on (lower(n)) n from (
          select btrim(name) as n from public.positions where restaurant_id = any (mine)
          union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null
                  and (end_date is null or end_date >= app.task_today())) z
        where n <> '' order by lower(n), n) y),
    'owners', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name) order by p.full_name, p.id), '[]'::jsonb) from public.people p
                where not p.is_system and (p.end_date is null or p.end_date >= app.task_today())
                  and (p.id = app.me() or (p.restaurant_id = any (mine) and p.lead_department is not null)
                       or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)
                                   and (ra.role::text = 'group_hr' or (ra.role::text = 'gm' and ra.restaurant_id = any (mine)))))));
end $function$;
CREATE OR REPLACE FUNCTION public.save_skill(s jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); sid uuid := app.try_uuid(s ->> 'id'); x public.skills; rids uuid[]; pts jsonb := '[]'; y jsonb;
  ti text := btrim(coalesce(s ->> 'title', '')); sr text := btrim(coalesce(s ->> 'title_sr', '')); d text := s ->> 'dept'; en text; rs text;
begin
  if sid is not null then
    select * into x from public.skills where id = sid and status = 'active' for update;
    if x.id is null then raise exception 'This skill is no longer there' using errcode = '22023'; end if;
  end if;
  if jsonb_typeof(s -> 'restaurant_ids') = 'array' then
    select array_agg(distinct r.id) into rids from jsonb_array_elements_text(s -> 'restaurant_ids') v join public.restaurants r on r.id = app.try_uuid(v);
    if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
  end if;
  if me_ is null or not app.sop_may_publish_in(d, rids) or (sid is not null and not app.sop_may_publish_in(x.dept, x.restaurant_ids)) then
    raise exception 'A GM sets up skills for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if d is null or d not in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all') then raise exception 'Choose a department' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(s -> 'points') = 'array' then s -> 'points' else '[]' end) loop
    en := left(btrim(coalesce(y ->> 'en', '')), 300); rs := left(btrim(coalesce(y ->> 'sr', '')), 300);
    continue when en = '' and rs = '';
    pts := pts || jsonb_build_array(jsonb_build_object('en', en, 'sr', rs));
  end loop;
  if jsonb_array_length(pts) < 1 or jsonb_array_length(pts) > 12 then raise exception 'List 1 to 12 things to watch for' using errcode = '22023'; end if;
  if sid is null then insert into public.skills (title, dept, created_by) values (left(ti, 120), d, me_) returning id into sid; end if;
  update public.skills set title = left(case when length(ti) >= 2 then ti else sr end, 120), title_sr = nullif(left(sr, 120), ''), dept = d,
    restaurant_ids = rids, points = pts where id = sid;
  return sid;
end $function$;
CREATE OR REPLACE FUNCTION public.archive_skill(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.skills;
begin
  select * into x from public.skills where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s skills; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.skills set status = 'archived' where id = p_id;
  delete from public.skill_needs where skill_id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'skill:' || p_id || ':%' or source_key like 'watch:' || p_id || ':%'
     or source_key in (select 'skillok:' || id from public.skill_checks where skill_id = p_id union all select 'recheck:' || id from public.skill_checks where skill_id = p_id));
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION public.skill_get(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.skills; me_ uuid := app.me(); j jsonb;
begin
  if not app.skill_visible(p_id) then return null; end if;
  select * into s from public.skills where id = p_id;
  j := jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept, 'restaurant_ids', s.restaurant_ids,
    'restaurants', (select jsonb_agg(r.name order by r.name) from public.restaurants r where r.id = any (s.restaurant_ids)),
    'points', s.points, 'my', app.skill_state(p_id, me_), 'can_edit', app.sop_may_publish_in(s.dept, s.restaurant_ids),
    -- the people I may sign off, with where they stand
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'restaurant', h.name,
                  'state', app.skill_state(p_id, p.id)) order by h.name, p.full_name, p.id), '[]'::jsonb)
                 from public.people p join public.restaurants h on h.id = p.restaurant_id
                where (s.restaurant_ids is null or p.restaurant_id = any (s.restaurant_ids)) and not p.is_system
                  and (p.end_date is null or p.end_date >= app.task_today()) and app.may_sign(p.id, s.dept) is not null),
    -- "needs this skill to cover", per restaurant I set it for
    'needs', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
                  'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name,
                        'on', exists (select 1 from public.skill_needs n where n.skill_id = p_id and n.department_id = d.id)) order by d.sort_order, d.name), '[]'::jsonb)
                      from public.departments d where d.restaurant_id = r.id),
                  'positions', (select coalesce(jsonb_agg(jsonb_build_object('name', y.n,
                        'on', exists (select 1 from public.skill_needs n where n.skill_id = p_id and n.restaurant_id = r.id and lower(n.job_title) = lower(y.n))) order by y.n), '[]'::jsonb)
                      from (select distinct on (lower(z.n)) z.n from (
                              select btrim(name) as n from public.positions where restaurant_id = r.id
                              union select btrim(job_title) from public.people where restaurant_id = r.id and job_title is not null and (end_date is null or end_date >= app.task_today())
                              union select job_title from public.skill_needs where restaurant_id = r.id and job_title is not null) z
                            where z.n <> '' order by lower(z.n), z.n) y)) order by r.name), '[]'::jsonb)
                 from public.restaurants r where r.active and r.kind = 'restaurant' and (s.restaurant_ids is null or r.id = any (s.restaurant_ids))
                  and (app.ac_group() or app.is_gm(r.id) or (app.is_group_chef() and app.chef_dept(s.dept)))));
  return j;
end $function$;
CREATE OR REPLACE FUNCTION public.skill_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  return jsonb_build_object('can_create', app.ac_group() or app.is_group_chef() or exists (select 1 from public.restaurants r where app.is_gm(r.id)),
    'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept,
        'restaurant_ids', s.restaurant_ids, 'n', jsonb_array_length(s.points), 'my', app.skill_state(s.id, app.me())) order by lower(s.title), s.id), '[]'::jsonb)
      from public.skills s where app.skill_visible(s.id)));
end $function$;
CREATE OR REPLACE FUNCTION public.set_skill_needs(p_skill uuid, p_rid uuid, p_positions text[] DEFAULT '{}'::text[], p_departments uuid[] DEFAULT '{}'::uuid[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid) or (app.is_group_chef() and app.chef_dept((select k.dept from public.skills k where k.id = p_skill)))) then raise exception 'The GM or group HR sets which shifts need a skill' using errcode = '42501'; end if;
  if not exists (select 1 from public.skills where id = p_skill and status = 'active' and (restaurant_ids is null or p_rid = any (restaurant_ids))) then
    raise exception 'This skill is not for this restaurant' using errcode = '22023';
  end if;
  delete from public.skill_needs where skill_id = p_skill and restaurant_id = p_rid;
  insert into public.skill_needs (skill_id, restaurant_id, job_title)
    select distinct p_skill, p_rid, left(btrim(x), 60) from unnest(coalesce(p_positions, '{}')) x where btrim(x) <> '';
  insert into public.skill_needs (skill_id, restaurant_id, department_id)
    select p_skill, p_rid, d.id from public.departments d where d.restaurant_id = p_rid and d.id = any (coalesce(p_departments, '{}'));
end $function$;
CREATE OR REPLACE FUNCTION app.skill_visible(sid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce((select app.me() is not null and s.status = 'active' and (app.ac_group() or app.ac_member(s.restaurant_ids) or (app.is_group_chef() and app.chef_dept(s.dept)))
    from public.skills s where s.id = sid), false)
$function$;
-- sign-offs: the head chef for kitchen and stewarding, the corporate chef for every kitchen
CREATE OR REPLACE FUNCTION app.may_sign(pid uuid, d text)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select r.id from public.people p join public.restaurants r on r.active and app.works_at(p.id, r.id)
   where p.id = pid and app.me() is not null and p.id <> app.me() and not p.is_system and app.takes_part(p.id)
     and (p.end_date is null or p.end_date >= app.task_today())
     and ((app.task_level(app.me(), r.id) in (2, 3) and app.manages(r.id))
       or exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = any (app.lead_deps())
                   where l.rid = r.id and case when d in ('all', 'management') then p.department_id = dp.id else dp.name ~* app.dept_re(d) end)
       or (app.is_group_chef() and d in ('kitchen', 'stewarding', 'all') and app.kitchen_dep(p.department_id)))
   order by r.id = p.restaurant_id desc, r.name limit 1
$function$;
CREATE OR REPLACE FUNCTION app.lead_skill(d text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = any (app.lead_deps()) where d in ('all', 'management') or dp.name ~* app.dept_re(d))
$function$;
CREATE OR REPLACE FUNCTION public.passport(p_person uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare j jsonb; pid uuid := coalesce(p_person, app.me()); p public.people; mine_dept boolean;
begin
  j := app.passport_full(p_person);   -- raises for someone with no access at all
  select * into p from public.people where id = pid;
  if pid = app.me() or app.manages(p.restaurant_id) or app.ac_group() then return j; end if;
  mine_dept := app.leads_person(pid) or (app.is_group_chef() and app.kitchen_dep(p.department_id));
  j := j || jsonb_build_object('limited', true,
    'skills', (select coalesce(jsonb_agg(x - 'note'), '[]') from jsonb_array_elements(j -> 'skills') x
                where mine_dept or exists (select 1 from public.skills s where s.id = (x ->> 'id')::uuid and app.lead_skill(s.dept))));
  if mine_dept then
    return j || jsonb_build_object('checks', (select coalesce(jsonb_agg(x - 'score'), '[]') from jsonb_array_elements(j -> 'checks') x));
  end if;
  return j || jsonb_build_object('checks', '[]'::jsonb, 'sops', '[]'::jsonb, 'paths', '[]'::jsonb, 'stuck', '[]'::jsonb);
end $function$;
CREATE OR REPLACE FUNCTION public.team_training(p_rid uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); boss boolean; deps uuid[];
begin
  boss := app.ac_group() or (app.manages(p_rid) and coalesce(app.task_level(me_, p_rid), 0) in (2, 3, 5));
  if app.is_group_chef() then deps := array(select d.id from public.departments d where d.restaurant_id = p_rid and app.kitchen_dep(d.id));
  elsif exists (select 1 from app.lead_dept() l where l.rid = p_rid) then deps := app.lead_deps(); end if;
  if me_ is null or not (boss or deps is not null) then raise exception 'Managers and department leads see this' using errcode = '42501'; end if;
  return jsonb_build_object('boss', boss,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title,
          'done', x.done, 'total', x.total,
          'overdue', (select count(*) from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = p.id and k.due_on < app.task_today() and k.source_key not like 'skill:%'),
          'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'state', y.st, 'again_on', l.again_on) order by lower(s.title)), '[]'::jsonb)
                       from public.skills s left join lateral (select c.again_on from public.skill_checks c where c.skill_id = s.id and c.person_id = p.id order by c.at desc limit 1) l on true
                       cross join lateral (select app.skill_state(s.id, p.id) as st) y
                      where s.status = 'active' and (y.st in ('due', 'again', 'waiting', 'practise') or l.again_on <= app.task_today() + 30
         or (y.st = 'none' and (exists (select 1 from public.skill_needs n where n.skill_id = s.id and n.restaurant_id = p_rid and (lower(n.job_title) = lower(btrim(p.job_title)) or n.department_id = p.department_id))
              or exists (select 1 from app.path_items(p.id) i where i.t = 'skill' and i.id = s.id))))))
        order by p.full_name, p.id), '[]'::jsonb)
      from public.people p
      cross join lateral (select count(*) filter (where app.item_done(i.t, i.id, p.id)) as done, count(*) as total from app.path_items(p.id) i) x
     where p.restaurant_id = p_rid and not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= app.task_today()) and (boss or p.department_id = any (deps))),
    'overrides', case when boss then (select coalesce(jsonb_agg(jsonb_build_object('at', o.at, 'day', o.work_date, 'name', p.full_name, 'skills', o.skills, 'reason', o.reason,
          'by', (select full_name from public.people where id = o.by_id)) order by o.at desc), '[]'::jsonb)
        from public.skill_overrides o join public.people p on p.id = o.person_id where o.restaurant_id = p_rid and o.at > now() - interval '60 days') else '[]'::jsonb end);
end $function$;
CREATE OR REPLACE FUNCTION public.save_path(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); pid uuid := app.try_uuid(p ->> 'id'); x public.paths; rid uuid := app.try_uuid(p ->> 'restaurant_id');
  pos text := btrim(coalesce(p ->> 'position', '')); it jsonb := '[]'; y jsonb; r record;
begin
  if pid is not null then
    select * into x from public.paths where id = pid and status = 'active' for update;
    if x.id is null then raise exception 'This path is no longer there' using errcode = '22023'; end if;
    if not app.path_may_write(x.restaurant_id, x.position) then raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501'; end if;
  end if;
  if me_ is null or not app.path_may_write(rid, pos) then raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501'; end if;
  if length(pos) < 1 then raise exception 'Choose a position' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]' end) loop
    if not exists (select 1 from app.item_names(y ->> 't', app.try_uuid(y ->> 'id'))) then raise exception 'One of the items is no longer there' using errcode = '22023'; end if;
    continue when it @> jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
    it := it || jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
  end loop;
  if jsonb_array_length(it) < 1 or jsonb_array_length(it) > 60 then raise exception 'Add 1 to 60 items' using errcode = '22023'; end if;
  if exists (select 1 from public.paths o where o.status = 'active' and lower(btrim(o.position)) = lower(pos) and o.restaurant_id is not distinct from rid and o.id is distinct from pid) then
    raise exception 'This position already has a path: change that one' using errcode = '23505';
  end if;
  if pid is null then insert into public.paths (title, position, created_by) values (pos, left(pos, 60), me_) returning id into pid; end if;
  update public.paths set title = coalesce(nullif(left(btrim(p ->> 'title'), 120), ''), pos), title_sr = nullif(left(btrim(p ->> 'title_sr'), 120), ''),
    position = left(pos, 60), restaurant_id = rid, items = it where id = pid;
  -- people already started on their path get the change
  for r in select pp.person_id from public.person_paths pp join public.people q on q.id = pp.person_id
            where lower(btrim(q.job_title)) in (lower(pos), lower(btrim(x.position))) loop
    perform app.path_sync(r.person_id);
  end loop;
  return pid;
end $function$;
CREATE OR REPLACE FUNCTION public.archive_path(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.paths;
begin
  select * into x from public.paths where id = p_id for update;
  if x.id is null or app.me() is null or not app.path_may_write(x.restaurant_id, x.position) then
    raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501';
  end if;
  update public.paths set status = 'archived' where id = p_id;
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION public.path_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare chef boolean := app.is_group_chef() and not app.ac_group(); g boolean := app.ac_group() or app.is_group_chef(); mine uuid[];
begin
  mine := array(select r.id from public.restaurants r where r.active and r.kind = 'restaurant' and (g or app.is_gm(r.id)));
  if app.me() is null or cardinality(mine) = 0 then raise exception 'Group HR, owners and GMs look after paths' using errcode = '42501'; end if;
  return jsonb_build_object('group', g,
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb) from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(y.n order by y.n), '[]'::jsonb) from (select distinct on (lower(z.n)) z.n from (
        select btrim(name) as n from public.positions where restaurant_id = any (mine)
        union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null and (end_date is null or end_date >= app.task_today())) z
        where z.n <> '' and (not chef or app.kitchen_position(z.n)) order by lower(z.n), z.n) y),
    'paths', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'title_sr', p.title_sr, 'position', p.position, 'restaurant_id', p.restaurant_id,
          'restaurant', (select name from public.restaurants where id = p.restaurant_id), 'can_edit', app.path_may_write(p.restaurant_id, p.position),
          'people', (select count(*) from public.people q where not q.is_system and lower(btrim(q.job_title)) = lower(btrim(p.position))
                        and q.restaurant_id = any (mine) and (p.restaurant_id is null or q.restaurant_id = p.restaurant_id) and (q.end_date is null or q.end_date >= app.task_today())),
          'items', (select coalesce(jsonb_agg(jsonb_build_object('t', e.it ->> 't', 'id', e.it ->> 'id', 'title', nm.title, 'title_sr', nm.title_sr) order by e.n), '[]'::jsonb)
                      from jsonb_array_elements(p.items) with ordinality e(it, n) cross join lateral app.item_names(e.it ->> 't', app.try_uuid(e.it ->> 'id')) nm))
        order by lower(p.position), p.restaurant_id nulls first), '[]'::jsonb) from public.paths p where p.status = 'active' and (not chef or app.kitchen_position(p.position)) and (p.restaurant_id is null or p.restaurant_id = any (mine))),
    'options', (select coalesce(jsonb_agg(o order by o ->> 't', lower(o ->> 'title')), '[]'::jsonb) from (
        select jsonb_build_object('t', 'sop', 'id', id, 'title', title, 'title_sr', title_sr) o from public.sops where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'check', 'id', id, 'title', title, 'title_sr', title_sr) from public.checks where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'skill', 'id', id, 'title', title, 'title_sr', title_sr) from public.skills where status = 'active' and (restaurant_ids is null or restaurant_ids && mine)) z));
end $function$;

-- kitchen checklists: the questions
CREATE OR REPLACE FUNCTION public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text; it jsonb; mn numeric; mx numeric;
begin
  if p_rid is null or not coalesce(case when p_which like 'kitchen%' and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef() else app.can(p_rid, 'hr_records', 2) end, false) then raise exception '%', case when p_which like 'kitchen%' and app.group_chef_id() is not null then 'The corporate chef changes the kitchen checklists' else 'Only the GM or an owner changes the checklist' end using errcode = '42501'; end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    it := jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
    if x ->> 'type' = 'number' then
      mn := nullif(btrim(coalesce(x ->> 'min', '')), '')::numeric; mx := nullif(btrim(coalesce(x ->> 'max', '')), '')::numeric;
      if mn > mx then raise exception 'The lowest value is above the highest for: %', en; end if;
      it := it || jsonb_strip_nulls(jsonb_build_object('type', 'number', 'unit', left(btrim(coalesce(x ->> 'unit', '')), 10), 'min', mn, 'max', mx,
              'optional', case when (x ->> 'optional')::boolean then true end));
    end if;
    if it ->> 'type' = 'yesno' then
      -- an app that does not send the box keeps what the item had
      if x ? 'alert' then
        if coalesce((x ->> 'alert')::boolean, false) then it := it || '{"alert":true}'::jsonb; else it := it || '{"alert":false}'::jsonb; end if;
      else
        it := it || jsonb_build_object('alert', coalesce((select (o ->> 'alert')::boolean from public.form_templates t, jsonb_array_elements(t.fields) o
                  where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and o ->> 'id' = iid), app.safety_item(iid)));
      end if;
    end if;
    if p_which = 'kitchen_opening' and iid = 'k05' and it ->> 'type' = 'number' then it := it || '{"optional": true}'::jsonb; end if;
    out_ := out_ || it;
  end loop;
  if p_which = 'kitchen_opening' and not exists (select 1 from jsonb_array_elements(out_) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') then
    raise exception 'The delivery temperature line stays: the delivery log needs it. You can change its wording and limits';
  end if;
  perform app.checklist_diff(p_rid, p_which, out_);
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $function$;
CREATE OR REPLACE FUNCTION public.today_checklists()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
      'which', app.check_which(t.key),
      'fields', coalesce(e.fields, t.fields), 'items', t.fields, 'answers', coalesce(e.answers, '{}'::jsonb),
      'done', coalesce(e.status = 'done', false), 'by', p.full_name, 'at', e.filled_at,
      'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'original', case when e.corrected_at is not null then e.original_answers end,
      'can_edit', app.can(r.id, 'hr_records', 2) and (t.key not like 'k%' or app.group_chef_id() is null or app.ac_group()),
      'before_opening', coalesce(r.opening_date > app.business_day(), false))
      order by r.name, array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key))), '[]'::jsonb)
  from public.restaurants r
  join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active
  left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = app.business_day()::text
  left join public.people p on p.id = e.filled_by
  left join public.people c on c.id = e.corrected_by
  where auth.uid() is not null and app.me() is not null and r.active and not app.is_head_office(r.id) and (coalesce(r.opening_date, app.business_day()) <= app.business_day() or t.key like 'k%')
    and (app.manages(r.id) or app.on_shift(r.id))
$function$;

-- kitchen audits: the head chef gets the fixes, runs them, and does the audit; the corporate chef may also check them
CREATE OR REPLACE FUNCTION app.audit_make_actions(entry uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e public.form_entries;
begin
  select * into e from public.form_entries where id = entry;
  insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo, severity, assignee, due_at, is_repeat, created_at)
  select e.id, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', e.answers ->> (f ->> 'id'),
         e.answers ->> (f ->> 'id' || '_note'), e.answers ->> (f ->> 'id' || '_photo'), app.audit_severity(f),
         coalesce(app.try_uuid(e.answers ->> (f ->> 'id' || '_who')), case when app.chef_audit_entry(e.id) then app.dept_lead(e.restaurant_id, 'kitchen', app.task_today(), null) end,
                  app.audit_default_assignee(e.restaurant_id, e.filled_by)),
         app.audit_deadline(app.audit_severity(f), coalesce(e.filled_at, now())),
         (select count(*) filter (where l.a in ('no', 'partly')) >= 2 from (
             select x.answers ->> (f ->> 'id') as a from public.form_entries x
              where x.template_id = e.template_id and x.restaurant_id = e.restaurant_id and x.kind = 'audit' and x.status = 'done'
                and x.voided_at is null and x.filled_at <= e.filled_at and coalesce(x.independent, false) = coalesce(e.independent, false)
              order by x.filled_at desc limit 3) l),
         coalesce(e.filled_at, now())
  from jsonb_array_elements(e.fields) f
  where f ->> 'type' = 'check' and e.answers ->> (f ->> 'id') in ('partly', 'no')
  on conflict (entry_id, item_id) do nothing;
  update public.audit_fixes set first_due = due_at where entry_id = entry and first_due is null;
end $function$;
CREATE OR REPLACE FUNCTION public.set_audit_action(p_fix uuid, p_assignee uuid, p_due timestamp with time zone, p_reason text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries; moved boolean; top timestamptz;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or a.status in ('done', 'cancelled') or not coalesce(app.strong_session() and (app.audit_manages(a.restaurant_id) or e.filled_by = app.me() or app.runs_kitchen_fix(a.entry_id, a.restaurant_id)), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if p_assignee is null or not app.audit_assignable(p_assignee, a.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
  moved := date_trunc('minute', p_due) is distinct from date_trunc('minute', a.due_at);
  if p_due is null or (moved and (p_due > now() + interval '90 days' or p_due < now())) then raise exception 'Pick a deadline in the next 90 days'; end if;
  if moved then
    if coalesce(e.independent, false) and not (app.owns(a.restaurant_id) or e.filled_by = app.me()) then
      raise exception 'Only the auditor or an owner moves this deadline' using errcode = '42501';
    end if;
    if length(coalesce(trim(p_reason), '')) < 3 then raise exception 'Say why the deadline moves' using errcode = '23514'; end if;
    top := coalesce(a.first_due, a.due_at) + (app.audit_deadline(a.severity, a.created_at) - a.created_at);
    if not app.owns(a.restaurant_id) and p_due > top then
      raise exception 'Without an owner the deadline can be at latest %', to_char(top at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI') using errcode = '23514';
    end if;
  end if;
  update public.audit_fixes set assignee = p_assignee, due_at = case when moved then p_due else due_at end, first_due = coalesce(first_due, a.due_at),
         owner_told_at = case when moved then null else owner_told_at end,
         due_history = case when moved then due_history || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
                                                                             'from', a.due_at, 'to', p_due, 'reason', left(trim(p_reason), 300)) else due_history end
   where id = p_fix;
  if p_assignee is distinct from a.assignee then
    perform app.notify(p_assignee, 'audit_action', p_fix::text,
      'Corrective action for you', format('%s. Deadline %s.', a.label, to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
      'Korektivna mera za tebe', format('%s. Rok %s.', coalesce(a.label_sr, a.label), to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), app.action_url(p_assignee, a.restaurant_id));
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.fix_audit_item(fix uuid, note_text text DEFAULT NULL::text, photo_path text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries; needs_check boolean;
begin
  select * into a from public.audit_fixes where id = fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or app.me() is null or not coalesce(a.assignee = app.me() or app.audit_manages(a.restaurant_id) or app.runs_kitchen_fix(a.entry_id, a.restaurant_id)
                                                       or (e.filled_by = app.me() and e.independent), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if a.status <> 'open' then return; end if;
  if coalesce(photo_path, '') <> '' and (photo_path !~ ('^' || a.restaurant_id || '/' || a.entry_id || '/[a-z0-9_]+-[0-9]+\.jpg$')
                                         or not app.storage_has('audit-photos', photo_path)) then
    raise exception 'That photo does not belong to this audit';
  end if;
  if coalesce(e.independent, false) and coalesce(photo_path, '') = ''
     and exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'id' = a.item_id and coalesce((f ->> 'photo_required')::boolean, false)) then
    raise exception 'A photo of the fix is needed for this finding' using errcode = '23514';
  end if;
  needs_check := a.severity = 'critical' or coalesce(e.independent, false);
  update public.audit_fixes set status = case when needs_check then 'verify' else 'done' end, fixed_by = app.me(), fixed_at = now(),
         fix_note = nullif(left(note_text, 500), ''), fix_photo = nullif(photo_path, ''), verify_note = null where id = fix;
  if needs_check then
    perform app.notify(v, 'audit_verify', fix::text,
      'Check a corrective action', format('%s is marked done. Verify it.', a.label),
      'Proveri korektivnu meru', format('%s je označeno kao urađeno. Potvrdi.', coalesce(a.label_sr, a.label)), '#/audits?r=' || a.restaurant_id)
      from app.audit_verifiers(fix) v;
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.verify_audit_action(p_fix uuid, p_ok boolean, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.fixed_by = app.me() then raise exception 'Someone else verifies what you fixed' using errcode = '42501'; end if;
  if a.id is null or not coalesce(app.strong_session() and (app.owns(a.restaurant_id) or e.filled_by = app.me() or (app.is_group_chef() and app.chef_audit_entry(a.entry_id))
       or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), a.restaurant_id))), false) then
    raise exception 'Only the auditor or an owner verifies this (for a self-assessment also the GM)' using errcode = '42501';
  end if;
  if a.status <> 'verify' then raise exception 'This action is not waiting for verification'; end if;
  if not p_ok and length(coalesce(trim(p_note), '')) < 3 then raise exception 'Say what is still wrong'; end if;
  if p_ok then
    update public.audit_fixes set status = 'done', verified_by = app.me(), verified_at = now(), verify_note = nullif(left(trim(p_note), 500), '') where id = p_fix;
  else
    update public.audit_fixes set status = 'open', verify_note = left(trim(p_note), 500) where id = p_fix;
    perform app.notify(a.assignee, 'audit_action', p_fix::text,
      'Corrective action sent back', format('%s: %s', a.label, trim(p_note)),
      'Korektivna mera vraćena', format('%s: %s', coalesce(a.label_sr, a.label), trim(p_note)), '#/');
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.my_audit_actions()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'entry_id', f.entry_id, 'restaurant_id', f.restaurant_id, 'restaurant', r.name,
           'label', f.label, 'label_sr', f.label_sr, 'severity', f.severity, 'due_at', f.due_at, 'status', f.status, 'note', f.note, 'photo', f.photo,
           'fix_note', f.fix_note, 'fix_photo', f.fix_photo, 'independent', coalesce(e.independent, false),
           'photo_needed', coalesce(e.independent, false) and exists (select 1 from jsonb_array_elements(e.fields) x where x ->> 'id' = f.item_id and coalesce((x ->> 'photo_required')::boolean, false)),
           'verify_note', f.verify_note, 'mine', f.assignee = app.me(), 'overdue', f.status = 'open' and f.due_at < now()) order by f.due_at), '[]'::jsonb)
    from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id join public.form_entries e on e.id = f.entry_id
   where app.me() is not null and f.status not in ('done', 'cancelled')
     and ((f.assignee = app.me() and f.status = 'open')
          or (f.status = 'verify' and f.fixed_by is distinct from app.me() and app.strong_session()
              and (app.owns(f.restaurant_id) or e.filled_by = app.me() or (app.is_group_chef() and app.chef_audit_entry(f.entry_id)) or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), f.restaurant_id)))))
$function$;
CREATE OR REPLACE FUNCTION app.audit_verifiers(p_fix uuid)
 RETURNS SETOF uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with a as (select f.restaurant_id, f.fixed_by, e.filled_by, coalesce(e.independent, false) as ind
               from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where f.id = p_fix),
  live as (select id from public.people where end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date),
  first as (
    select a.filled_by as pid from a join live on live.id = a.filled_by
     where a.filled_by is distinct from a.fixed_by
       and (a.ind or app.has_gm_role(a.filled_by, a.restaurant_id)
            or exists (select 1 from public.role_assignments r where r.person_id = a.filled_by and r.restaurant_id = a.restaurant_id and r.role::text = 'manager' and app.role_live(r)))
    union
    select r.person_id from a join public.role_assignments r on r.restaurant_id = a.restaurant_id and r.role::text = 'gm' and app.role_live(r)
      join live on live.id = r.person_id where not a.ind and r.person_id is distinct from a.fixed_by
    union
    select app.group_chef_id() from a where app.chef_audit_entry((select f.entry_id from public.audit_fixes f where f.id = p_fix))
       and app.group_chef_id() is not null and app.group_chef_id() is distinct from a.fixed_by)
  select pid from first
  union
  select r.person_id from a join public.role_assignments r on (r.restaurant_id is null or r.restaurant_id = a.restaurant_id) and r.role::text = 'owner' and app.role_live(r)
    join live on live.id = r.person_id
   where r.person_id is distinct from a.fixed_by and not exists (select 1 from first)
$function$;
CREATE OR REPLACE FUNCTION public.audit_people(p_rid uuid)
 RETURNS TABLE(id uuid, full_name text, is_gm boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, p.full_name, app.has_gm_role(p.id, p_rid)
    from public.people p
   where app.audit_assignable(p.id, p_rid)
     and ((app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.may_audit_outside(p_rid), false)))
          or exists (select 1 from app.lead_dept() l where l.rid = p_rid and app.lead_keys() is not null and p.department_id = any (app.lead_deps())))
   order by 3 desc, 2
$function$;
CREATE OR REPLACE FUNCTION app.key_info(k text)
 RETURNS TABLE(src text, rid uuid, dept text, not_ids uuid[], who uuid, is_open boolean, title text, title_sr text, url text, staff_ok boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  a text[] := string_to_array(k, ':');
  t date := app.task_today();
  id1 uuid := app.try_uuid(a[2]);
  d date; i record; n text;
begin
  src := a[1]; not_ids := '{}'; staff_ok := false;
  if id1 is null then return; end if;
  if src in ('close', 'hours', 'slip', 'rota') then
    rid := id1; d := app.try_date(a[3]);
    if d is null then return; end if;
  end if;
  if src = 'close' then
    is_open := not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d);
    title := 'Close the day ' || to_char(d, 'DD.MM.'); title_sr := 'Zatvori dan ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d;
  elsif src = 'hours' then
    is_open := exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t);
    select coalesce(array_agg(distinct x), '{}') into not_ids from public.hours h, unnest(array[h.edited_by] || h.editors) x
      where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and x is not null;
    if is_open and not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6
        and h.work_date < t and app.person_rank(h.person_id) < app.role_rank('gm')
        and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm'))) then
      dept := 'group';
      select not_ids || coalesce(array_agg(distinct h.person_id), '{}') into not_ids from public.hours h
       where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6;
    end if;
    title := 'Confirm hours, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Potvrdi sate, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/weekhours?r=' || rid || '&w=' || d;
  elsif src = 'slip' then
    select c.slip_checked_at is null, array_remove(array[c.closed_by, c.witness_id], null) into is_open, not_ids
      from public.daily_closes c where c.restaurant_id = rid and c.business_date = d;
    is_open := coalesce(is_open, false); not_ids := coalesce(not_ids, '{}');
    title := 'Check the card slip ' || to_char(d, 'DD.MM.'); title_sr := 'Proveri slip sa terminala ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d || '&at=takings';
  elsif src = 'rota' then
    is_open := not exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d and w.status <> 'draft');
    title := 'Publish the rota, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Objavi raspored, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/rota?r=' || rid || '&w=' || d;
  elsif src = 'cover' then
    rid := id1; staff_ok := false;
    is_open := exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.work_date >= t);
    title := 'Shifts to cover'; title_sr := 'Smene koje treba pokriti'; url := '#/rota?r=' || rid || '&cover=1';
  elsif src = 'check' then
    rid := id1; d := app.try_date(a[4]); staff_ok := true;
    if a[3] not in ('opening', 'closing', 'kitchen_opening', 'kitchen_closing') or d is null then rid := null; return; end if;
    dept := case when a[3] like 'kitchen%' then 'kitchen' else 'floor' end;
    is_open := d = t and not exists (select 1 from public.form_entries e join public.form_templates f on f.id = e.template_id
      where e.restaurant_id = rid and f.kind = 'checklist' and app.check_which(f.key) = a[3] and e.stage = d::text and e.status = 'done');
    title := case a[3] when 'opening' then 'Opening checklist' when 'closing' then 'Closing checklist' when 'kitchen_opening' then 'Kitchen opening checklist' else 'Kitchen closing checklist' end;
    title_sr := case a[3] when 'opening' then 'Lista za otvaranje' when 'closing' then 'Lista za zatvaranje' when 'kitchen_opening' then 'Kuhinja: lista za otvaranje' else 'Kuhinja: lista za zatvaranje' end;
    url := '#/checklists?r=' || rid || '&k=' || a[3];
  elsif src = 'issue' then
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts, o.done_by into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    -- round 84: the lead can read and close a checklist reading only; what a person wrote is for a manager
    dept := case when i.check_item is not null and (i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true') then 'kitchen' else 'floor' end;
    -- fixed and waiting for a second check: another manager looks, not the person who did it
    if i.done_by is not null then not_ids := array[i.done_by]; dept := null; staff_ok := false; end if;
    title := case when i.kind = 'maintenance' then left('Repair: ' || i.tt, 160) else 'Incident' end;
    title_sr := case when i.kind = 'maintenance' then left('Kvar: ' || coalesce(i.ts, i.tt), 160) else 'Incident' end;
    url := '#/issues?r=' || rid;
  elsif src = 'fix' then
    select f.restaurant_id as r, f.status, f.person_id as p, f.work_date into i from public.hour_fix_requests f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; not_ids := array[i.p];
    select full_name into n from public.people where id = i.p;
    title := 'Hours to fix: ' || n; title_sr := 'Ispravka sati: ' || n; url := '#/end?r=' || rid || '&d=' || i.work_date || '&at=hours';
  elsif src = 'request' then
    select q.restaurant_id as r, q.status, q.person_id as p, q.swap_person_id as s into i from public.requests q where q.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'pending'; not_ids := array_remove(array[i.p, i.s], null);
    -- a GM's own request is for an owner, not for a manager below them (round 57)
    if app.person_rank(i.p) >= app.role_rank('gm') then dept := 'group'; end if;
    select full_name into n from public.people where id = i.p;
    title := 'Day-off or leave request: ' || n; title_sr := 'Zahtev za slobodan dan ili odsustvo: ' || n; url := '#/tasks?f=requests';
  elsif src in ('form', 'audit') then
    select e.restaurant_id as r, e.status, e.person_id as p, e.stage, e.started_by into i from public.form_entries e where e.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; url := '#/form?id=' || id1;
    if src = 'audit' then who := i.started_by; title := 'Finish the audit'; title_sr := 'Završi kontrolu';
    else
      if i.stage = 'probation' then src := 'probation'; end if;
      not_ids := array_remove(array[i.p], null);
      select full_name into n from public.people where id = i.p;
      title := 'Staff form: ' || coalesce(n, ''); title_sr := 'Formular za zaposlenog: ' || coalesce(n, '');
    end if;
  elsif src = 'auditfix' then
    select f.restaurant_id as r, f.status, f.assignee, f.fixed_by into i from public.audit_fixes f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status not in ('done', 'cancelled'); url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; dept := case when app.chef_audit(a[3]) then 'kitchen' end; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
  elsif src in ('alert', 'leavework') then
    select p.restaurant_id, p.full_name into rid, n from public.people p where p.id = id1;
    if rid is null then return; end if;
    not_ids := array[id1]; url := '#/person?id=' || id1;
    title := case when src = 'alert' then 'Papers to check: ' else 'Worked during leave: ' end || n;
    title_sr := case when src = 'alert' then 'Proveri papire: ' else 'Rad tokom odsustva: ' end || n;
  elsif src = 'late' then
    rid := id1; d := app.try_date(a[3]); staff_ok := true;
    if d is null or app.try_uuid(a[4]) is null then rid := null; return; end if;
    not_ids := array[app.try_uuid(a[4])];
    is_open := d = t and not exists (select 1 from public.clock_entries c where c.person_id = app.try_uuid(a[4]) and c.restaurant_id = rid and c.work_date = d
        and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity')))
      and not exists (select 1 from public.hours h where h.person_id = app.try_uuid(a[4]) and h.restaurant_id = rid and h.work_date = d and h.no_show
        and h.start_at >= coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity'));
    select full_name into n from public.people where id = app.try_uuid(a[4]);
    title := 'Not clocked in: ' || coalesce(n, ''); title_sr := 'Nije prijavljen dolazak: ' || coalesce(n, ''); url := '#/';
  else
    return;
  end if;
  if rid is null or not exists (select 1 from public.restaurants r where r.id = rid) then rid := null; return; end if;
  return next;
end $function$;
CREATE OR REPLACE FUNCTION app.task_owner(kind text, restaurant_id uuid, dept text, day date, not_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when kind in ('hours', 'request') and dept = 'group' then
      (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
        where (ra.restaurant_id is null or ra.restaurant_id = task_owner.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra) and not p.is_system
          and (p.end_date is null or p.end_date >= day) and not (p.id = any (coalesce(not_ids, '{}')))
        order by app.away(p.id, day), ra.role::text <> 'owner', p.id limit 1)
    when kind in ('alert', 'probation') then coalesce(app.task_hr(day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind = 'auditdue' and dept = 'kitchen' then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind in ('hours', 'slip', 'fix', 'rota', 'request', 'form', 'audit', 'auditfix', 'auditfixes', 'auditdue', 'leavework')
      then app.task_gm(restaurant_id, day, not_ids)
    when dept in ('kitchen', 'bar') then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_boss(restaurant_id, day, not_ids))
    else app.task_boss(restaurant_id, day, not_ids)
  end
$function$;
commit;
