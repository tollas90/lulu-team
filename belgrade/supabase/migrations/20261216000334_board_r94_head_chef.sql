-- 334 (Zsolt, 24 Dec 2026, chef roles). A head chef opens only the kitchen: kitchen and stewarding, daily sales, the kitchen rota,
-- kitchen days off, and the clocked hours. The head chef or the GM confirms the hours; nobody their own.
begin;
alter table public.people add column head_chef boolean not null default false;
grant select (head_chef), update (head_chef) on public.people to authenticated;

-- The departments a lead looks after: their own, and for a head chef every kitchen and stewarding department of the restaurant.
create function app.lead_deps() returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(array_agg(d.id), '{}') from app.lead_dept() l join public.people me_ on me_.id = app.me()
    join public.departments d on d.restaurant_id = l.rid
     and (d.id = l.dep or (me_.head_chef and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding'))))
$f$;
create function app.is_head_chef() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = app.me() and p.head_chef)
$f$;
revoke all on function app.lead_deps(), app.is_head_chef() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; the GM ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  -- a head chef leads a kitchen; who stops leading it is no head chef any more
  if new.head_chef and not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.head_chef := false; end if;
  if auth.uid() is not null and new.head_chef and not (tg_op = 'UPDATE' and old.head_chef)
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who is head chef' using errcode = '42501';
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.dept_lead(rid uuid, dept text, d date, not_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id from public.people p join public.departments dp on dp.id = p.lead_department and dp.restaurant_id = rid
   where p.restaurant_id = rid and not (p.id = any (coalesce(not_ids, '{}'))) and not app.away(p.id, d)
     and dp.name ~* case dept when 'kitchen' then '(kitchen|kuhinj|pastry|poslastič)' when 'bar' then '(bar|šank)' else '(floor|sala|service|servis)' end
   order by p.head_chef desc, p.id limit 1
$function$;
CREATE OR REPLACE FUNCTION app.leads_person(pid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = pid and p.department_id = any (app.lead_deps()) where app.works_at(pid, l.rid))
$function$;
CREATE OR REPLACE FUNCTION app.may_task(rid uuid, to_ uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(app.task_level(to_, rid) is not null and case
    when app.task_level(app.me(), rid) in (2, 3) then app.task_level(to_, rid) <= app.task_level(app.me(), rid)
    when app.task_level(app.me(), rid) = 1 then to_ = app.me() or exists (select 1 from public.people a, public.people b
      where a.id = app.me() and b.id = to_ and b.restaurant_id = rid and b.department_id = any (app.lead_deps()) and app.task_level(to_, rid) = 0)
    else false end, false)
$function$;
CREATE OR REPLACE FUNCTION app.task_may_give(rid uuid, to_ uuid, staff_ok boolean, OUT ok boolean, OUT up boolean)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  me_ uuid := app.me(); d date := app.task_today();
  mine int := app.task_level(me_, rid); theirs int := app.task_level(to_, rid);
  me_row public.people; to_row public.people; boss uuid;
begin
  ok := false; up := false;
  if to_ is null or to_ = me_ or theirs is null or app.off_today(to_, d) then return; end if;
  if mine = 5 or app.is_group_hr() then ok := theirs = 3; return; end if;
  if mine is null or (not staff_ok and theirs not in (2, 3)) then return; end if;
  select * into me_row from public.people where id = me_;
  select * into to_row from public.people where id = to_;
  if mine >= 2 then ok := theirs <= mine; return; end if;
  boss := app.task_boss(rid, d, array[me_]);
  up := to_ = boss or theirs in (2, 3) or (to_row.lead_department is not null and to_row.lead_department = me_row.department_id);
  if mine = 1 then
    ok := up or theirs = 1 or (theirs = 0 and to_row.department_id = any (app.lead_deps()));
    up := up and theirs <> 1;
    return;
  end if;
  -- staff: only their department lead or the manager on duty
  ok := to_ = boss or (to_row.lead_department is not null and to_row.lead_department = me_row.department_id);
  up := true;
end $function$;
CREATE OR REPLACE FUNCTION app.lead_warnings(rid uuid, dep uuid, w0 date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare out_ jsonb;
begin
  perform set_config('app.lead_warn', 'on', true);
  select coalesce(jsonb_agg(to_jsonb(x) order by x.work_date nulls first, x.full_name), '[]'::jsonb) into out_ from (
    select w.person_id, w.full_name, w.work_date,
           case when w.warning ~* '(protected period|sick leave|pregnan|small child|maternity)' then 'Not allowed for this person: ask the manager' else w.warning end as warning
      from public.rota_warnings(rid, w0) w
      join public.people p on p.id = w.person_id where (p.department_id = dep or p.department_id = any (app.lead_deps()))
    union all
    select p.id, p.full_name, null::date, format('%s h this week; over 40 h', round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1))
      from public.shifts s join public.people p on p.id = s.person_id
     where (p.department_id = dep or p.department_id = any (app.lead_deps())) and s.kind = 'work' and s.work_date between w0 and w0 + 6 and app.wh_week(p.id, w0, p.week_hours) is null
     group by p.id, p.full_name having sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) > 40 * 60) x;
  perform set_config('app.lead_warn', 'off', true);
  return out_;
end $function$;
CREATE OR REPLACE FUNCTION app.lead_gaps(rid uuid, dep uuid, w0 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('person_id', g.person_id, 'name', g.name, 'day', g.work_date, 'skills', g.miss) order by g.work_date, g.name), '[]'::jsonb)
    from (select s.person_id, p.full_name as name, s.work_date,
                 app.skill_missing(rid, coalesce(s.job_title, p.job_title), coalesce(s.department_id, p.department_id), p.id) as miss
            from public.shifts s join public.people p on p.id = s.person_id
           where s.restaurant_id = rid and (p.department_id = dep or p.department_id = any (app.lead_deps())) and s.kind = 'work' and s.work_date between w0 and w0 + 6) g
   where g.miss is not null
$function$;
CREATE OR REPLACE FUNCTION public.cert_register(rid uuid)
 RETURNS TABLE(person_id uuid, full_name text, job_title text, department text, health_done date, health_until date, hygiene_done date, hygiene_until date, home_name text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not (app.can_inspect(rid) or exists (select 1 from app.lead_dept() l where l.rid = cert_register.rid)) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select p.id, p.full_name, p.job_title, dp.name,
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and app.sees_health(cert_register.rid)),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and app.sees_health(cert_register.rid)),
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum' and app.sees_health(cert_register.rid)),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum' and app.sees_health(cert_register.rid)),
         case when p.restaurant_id <> cert_register.rid then r.name end
    from public.people p left join public.departments dp on dp.id = p.department_id
    join public.restaurants r on r.id = p.restaurant_id
   where not p.off_rota and not p.is_system
     and (p.restaurant_id = cert_register.rid
          or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = cert_register.rid
                       and ra.role::text = 'staff' and app.role_live(ra))
          or exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = cert_register.rid
                       and s.kind = 'work' and s.work_date between d - 14 and d + 14))
     and (app.can_inspect(rid) or dp.name in (select x.name from public.departments x where x.restaurant_id = cert_register.rid and x.id = any (app.lead_deps())))
     and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d + 14)
   order by dp.sort_order, p.full_name;
end $function$;
CREATE OR REPLACE FUNCTION public.whoami()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'lead_department', (select d.name from public.departments d where d.id = p.lead_department and d.restaurant_id = p.restaurant_id),
    'head_chef', app.is_head_chef(),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(), 'hr_role', app.is_hr_role(),
    'privacy_seen', p.privacy_seen_at is not null and coalesce(p.privacy_wording, 1) >= app.privacy_wording_now(),
    'agency', p.agency,
    'kitchen', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and d.name ~* 'kitchen|kuhinj|pastry|poslast'),
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'law_at', coalesce((select jsonb_object_agg(y.rid, y.o) from (select o.restaurant_id as rid, jsonb_object_agg(o.key, o.is_on) as o from public.law_overrides o
       where app.is_group_hr() or app.is_member(o.restaurant_id) group by 1) y), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme,
                                          'closed', coalesce(r.closed_on < (now() at time zone 'Europe/Belgrade')::date, false)) order by r.kind desc, r.name)
      from public.restaurants r where (r.active or (r.closed_on is not null and app.is_group_hr())) and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$function$;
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
  published := exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'published');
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
CREATE OR REPLACE FUNCTION public.lead_confirm_hours(ids uuid[])
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; n int := 0;
begin
  select * into l from app.lead_dept();
  -- 24 Dec: the head chef or the GM confirms the kitchen's hours; other department leads do not (202)
  if l.dep is null or not app.is_head_chef() then raise exception 'The manager confirms the hours' using errcode = '42501'; end if;
  perform set_config('app.lead_confirm', 'on', true);
  update public.hours h set confirmed_by = app.me(), confirmed_at = now()
    from public.people p
   where p.id = h.person_id and h.id = any (ids) and h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.person_id <> app.me()
     and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and app.person_rank(h.person_id) = 0
     and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h);
  get diagnostics n = row_count;
  if n > 0 then
    perform app.notify(ra.person_id, 'lead_confirmed', app.me()::text || ':' || (now() at time zone 'Europe/Belgrade')::date, 'Kitchen hours confirmed',
        format('%s confirmed %s clocked rows.', (select full_name from public.people where id = app.me()), n),
        'Sati kuhinje potvrđeni', format('%s je potvrdio/la otkucane redove: %s.', (select full_name from public.people where id = app.me()), n), '#/weekhours?r=' || l.rid)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform set_config('app.lead_confirm', 'off', true);
  return n;
end $function$;
revoke all on function public.lead_confirm_hours(uuid[]) from public, anon;
grant execute on function public.lead_confirm_hours(uuid[]) to authenticated;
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
    'status', (select status from public.rota_weeks where restaurant_id = l.rid and week_start = w0),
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
                       'confirmed', h.confirmed_by is not null,
                       'can', app.is_head_chef() and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and h.person_id <> app.me()
                              and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)) order by h.work_date, p.full_name), '[]'::jsonb)
                from public.hours h join public.people p on p.id = h.person_id
               where h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.work_date between w0 and w0 + 6));
end $function$;
-- the decision on a kitchen day off, written by public.lead_decide only
CREATE OR REPLACE FUNCTION app.guard_requests_decide()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason, new.checked_days, new.at_work, new.child_birth_date)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason, old.checked_days, old.at_work, old.child_birth_date) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  -- a doctor's note is only ever ticked; taking it away goes through a correction by HR or the GM (round 12)
  if coalesce(old.doctor_note, false) and not coalesce(new.doctor_note, false) then
    raise exception 'A doctor''s note once recorded stays. HR or the GM corrects the sickness with a reason' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late() and current_setting('app.lead_decide', true) is distinct from 'on'
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved')
     and not coalesce(old.kind = 'swap' and old.status = 'pending' and new.status = 'declined' and old.swap_person_id = app.me(), false) then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
      raise exception 'They worked on %. Decline this request and ask for new dates that leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
        using errcode = '23514';
    end if;
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null and not app.hr_late() then
      raise exception 'The week of % is locked. Group HR approves it late, with a note (HR, Leave and absence)',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $function$;
-- the labour share of the kitchen, worked out by public.chef_day only
CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date, only_rids uuid[] DEFAULT NULL::uuid[])
 RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
#variable_conflict use_column
declare ids uuid[];
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  ids := array(select id from public.restaurants where (active or (closed_on is not null and app.is_group_hr())) and (app.can(id, 'labour', 1) or current_setting('app.chef_day', true) = 'on') and (only_rids is null or id = any (only_rids)));
  return query
  with r as (select id, name, app.can(id, 'labour', 2) or current_setting('app.chef_day', true) = 'on' as pay from public.restaurants where id = any (ids)),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(ids, d_from, d_to)),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           coalesce(sum(x.hours) filter (where x.confirmed), 0) as hours,
           coalesce(sum(x.hours) filter (where not x.confirmed), 0) as unconfirmed,
           sum(x.cost) as cost, sum(x.ag_cost) as ag_cost
    from hr x where x.restaurant_id = any (ids)
    group by 1, 2
  ),
  credit as (
    select x.home as restaurant_id, x.department_id, -sum(x.credit) as cost
    from hr x where x.home = any (ids) and x.restaurant_id <> x.home and x.credit <> 0
    group by 1, 2
  ),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), dd.day, app.rules_at(dd.day)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select app.homed_in(ids, d_from, d_to)) and app.home_on(p.id, dd.day) = any (ids) and not p.agency
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(ids, d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  other as (
    select o.restaurant_id, sum(o.amount * (least(d_to, (o.month + interval '1 month - 1 day')::date) - greatest(d_from, o.month) + 1)
                                / app.month_days(o.month)) as cost
    from public.other_labour_costs o where o.restaurant_id = any (ids)
      and o.month between date_trunc('month', d_from)::date and d_to
    group by 1
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence union select restaurant_id, department_id from credit
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0))
                                    * (1 + (select contrib from g) / 100) + coalesce(h.ag_cost, 0), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  left join credit c on c.restaurant_id = k.restaurant_id and c.department_id is not distinct from k.department_id
  union all
  select r.id, r.name, null::uuid, 'Other labour costs', null::text, 0, 0::numeric, 0::numeric,
         case when r.pay then round(o.cost, 0) end
  from other o join r on r.id = o.restaurant_id where o.cost <> 0
  order by 2, 5 nulls last, 4;
end $function$;

-- Which requests the head chef decides: days off, annual leave and swaps of the kitchen and stewarding. Paid, unpaid and sick leave stay with the managers and HR.
create function app.chef_decides(r public.requests) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.is_head_chef() and r.kind in ('day_off', 'annual_leave', 'swap') and r.person_id <> app.me() and r.swap_person_id is distinct from app.me()
     and r.restaurant_id = (select l.rid from app.lead_dept() l) and app.person_rank(r.person_id) = 0
     and exists (select 1 from public.people p where p.id = r.person_id and p.department_id = any (app.lead_deps()))
     and (r.swap_person_id is null or exists (select 1 from public.people p where p.id = r.swap_person_id and p.department_id = any (app.lead_deps())))
$f$;
revoke all on function app.chef_decides(public.requests) from public, anon, authenticated;

create function public.lead_decide(req uuid, yes boolean, why text default null) returns text language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or not coalesce(app.chef_decides(r), false) then raise exception 'The head chef decides days off, annual leave and swaps of the kitchen' using errcode = '42501'; end if;
  if r.status <> 'pending' then raise exception 'This request was already decided or cancelled. Refresh to see it.' using errcode = '23505'; end if;
  if yes and r.kind = 'swap' and r.swap_agreed_at is null then raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514'; end if;
  if yes and r.start_date < app.business_day() then raise exception 'The day has passed' using errcode = '23514'; end if;
  if not yes and length(btrim(coalesce(why, ''))) < 2 then raise exception 'Say why: the person sees it' using errcode = '23514'; end if;
  perform set_config('app.lead_decide', 'on', true);
  update public.requests set status = case when yes then 'approved' else 'declined' end, decline_reason = case when yes then null else left(btrim(why), 200) end where id = req;
  perform set_config('app.lead_decide', 'off', true);
  return case when yes then 'approved' else 'declined' end;
end $f$;

-- Free people of the kitchen for an open kitchen shift.
create function app.chef_free(o public.open_shifts) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.full_name, 'job_title', x.job_title, 'phone', x.phone, 'hours', x.hrs) order by x.same desc, x.hrs, x.full_name), '[]'::jsonb) from (
    select p.id, p.full_name, p.job_title, p.phone, p.department_id is not distinct from o.department_id as same,
           round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s where s.person_id = p.id and s.kind = 'work'
              and s.work_date between date_trunc('week', o.work_date)::date and date_trunc('week', o.work_date)::date + 6), 0)::numeric, 1) as hrs
      from public.people p
     where p.restaurant_id = o.restaurant_id and p.department_id = any (app.lead_deps()) and p.id <> app.me() and p.id is distinct from o.from_person
       and not p.off_rota and not p.is_system and app.person_rank(p.id) = 0 and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
       and not exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = o.work_date)
       and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date)
       and app.starter_block(p.id) is null and app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null) is null
       and app.skill_missing(o.restaurant_id, o.job_title, o.department_id, p.id) is null
     order by same desc, hrs, p.full_name limit 12) x
$f$;
revoke all on function app.chef_free(public.open_shifts) from public, anon, authenticated;

create function public.lead_cover(oid uuid, pid uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare o public.open_shifts;
begin
  select * into o from public.open_shifts where id = oid for update;
  if o.id is null or not app.is_head_chef() or o.restaurant_id <> (select l.rid from app.lead_dept() l) or not coalesce(o.department_id = any (app.lead_deps()), false) then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if o.filled_at is not null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not exists (select 1 from jsonb_array_elements(app.chef_free(o)) f where f ->> 'id' = pid::text) then
    raise exception 'They are not free for this shift any more. Refresh the page' using errcode = '23514';
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover');
  update public.open_shifts set filled_by = pid, filled_at = now() where id = oid;
end $f$;

-- Last week's kitchen shifts put on this week, only on days that are still empty. Each one passes the same checks as a shift typed by hand.
create function public.lead_copy_week(week date) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare w0 date := week - (extract(isodow from week)::int - 1); s record; n int := 0; bad jsonb := '[]'::jsonb;
begin
  if not app.is_head_chef() then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = (select l.rid from app.lead_dept() l) and w.week_start = w0 and w.status <> 'draft') then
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
end $f$;

-- The head chef's day: who is in, what waits, the sales of each day and the kitchen's share of them. No cash, no pay.
create function public.chef_day() returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare rid uuid; deps uuid[]; d date := app.business_day(); share numeric; res jsonb;
begin
  if not app.is_head_chef() then raise exception 'Only the head chef sees this' using errcode = '42501'; end if;
  select l.rid into rid from app.lead_dept() l;
  deps := app.lead_deps();
  perform set_config('app.chef_day', 'on', true);
  -- only days that are closed, so the cost and the sales are of the same days
  select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
    cross join lateral (select sum(x.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[rid]) x where x.department_id = any (deps)) l
   where c.restaurant_id = rid and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
  perform set_config('app.chef_day', 'off', true);
  select jsonb_build_object('restaurant_id', rid, 'day', d, 'share', share,
    'sales', (select coalesce(jsonb_agg(jsonb_build_object('day', c.business_date, 'sales', round(c.sales_ex_vat), 'covers', c.covers, 'closed', c.closed_all_day) order by c.business_date desc), '[]'::jsonb)
                from public.daily_closes c where c.restaurant_id = rid and c.business_date between d - 7 and d - 1),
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
end $f$;
revoke all on function public.lead_decide(uuid, boolean, text), public.lead_cover(uuid, uuid), public.lead_copy_week(date), public.chef_day() from public, anon;
grant execute on function public.lead_decide(uuid, boolean, text), public.lead_cover(uuid, uuid), public.lead_copy_week(date), public.chef_day() to authenticated;

-- The two test head chefs were assistant managers: from today they are head chefs. The old access is ended, not removed.
update public.role_assignments ra set valid_until = (now() at time zone 'Europe/Belgrade')::date - 1, valid_from = least(ra.valid_from, (now() at time zone 'Europe/Belgrade')::date - 1)
  from public.people p join public.departments d on d.id = p.department_id
 where p.id = ra.person_id and ra.role::text = 'manager' and ra.restaurant_id = p.restaurant_id and app.role_live(ra) and p.job_title = 'Head chef' and d.name ~* app.dept_re('kitchen');
update public.people p set lead_department = p.department_id, head_chef = true from public.departments d
 where d.id = p.department_id and p.job_title = 'Head chef' and d.name ~* app.dept_re('kitchen') and (p.end_date is null or p.end_date >= current_date);
commit;
