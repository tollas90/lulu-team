-- v249: the findings of round 126. No new rights.

-- the notice opens the page where the swap is decided
CREATE OR REPLACE FUNCTION public.agree_swap(req uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record; who text; mate text;
begin
  update public.requests set swap_agreed_at = now()
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending' and swap_agreed_at is null
  returning * into r;
  if r is null then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
  select full_name into who from public.people where id = r.person_id;
  select full_name into mate from public.people where id = r.swap_person_id;
  -- the managers decide (decision 8); the person who asked hears that the colleague said yes
  perform app.notify(r.person_id, 'swap_agreed', r.id::text, 'Swap: colleague agreed',
    format('%s agreed to take your shift on %s. It waits for approval now.', mate, app.day_en(r.start_date)),
    'Zamena: kolega je pristao',
    format('%s je pristao/la da preuzme tvoju smenu %s. Sada čeka odobrenje.', mate, app.day_sr0(r.start_date)), '#/leave');
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'swap_approve', r.id::text, 'Swap to approve',
         format('%s gives their shift on %s to %s. Approve it to change the rota.', who, app.day_en(r.start_date), mate),
         'Zamena za odobrenje',
         format('%s daje smenu %s osobi %s. Odobri da bi se raspored promenio.', who, app.day_sr(r.start_date), mate),
         '#/tasks'
    from public.role_assignments ra
   where ra.restaurant_id = r.restaurant_id and ra.role in ('gm', 'manager') and app.role_live(ra)
     and ra.person_id not in (r.person_id, r.swap_person_id)
  on conflict do nothing;
  -- a swap inside the kitchen: its chefs decide it too
  perform app.notify(c.id, 'swap_approve', r.id::text, 'Swap to approve',
      format('%s gives their shift on %s to %s. Approve it to change the rota.', who, app.day_en(r.start_date), mate),
      'Zamena za odobrenje', format('%s daje smenu %s osobi %s. Odobri da bi se raspored promenio.', who, app.day_sr(r.start_date), mate), '#/tasks')
    from public.people c
   where c.restaurant_id = r.restaurant_id and (c.head_chef or c.sous_chef) and c.id not in (r.person_id, r.swap_person_id)
     and (c.end_date is null or c.end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and (select bool_and(d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding')) from public.people p join public.departments d on d.id = p.department_id where p.id in (r.person_id, r.swap_person_id))
     and not exists (select 1 from public.people p where p.id in (r.person_id, r.swap_person_id) and (p.head_chef or (p.sous_chef and not c.head_chef)));
end $function$;

-- the kitchen published its rota: published for every lead of the kitchen, not only for its chefs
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
                   and (w.status = 'published' or (w.kitchen_published_at is not null and (app.plans_kitchen() or app.kitchen_dep(l.dep))))) then return; end if;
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

-- the same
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
    'status', (select case when w.status = 'draft' and w.kitchen_published_at is not null and (app.plans_kitchen() or app.kitchen_dep(l.dep)) then 'published' else w.status end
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
               where h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.work_date between w0 and w0 + 6 and not app.is_group_chef()));
end $function$;

-- the same; an added shift is not called longer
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
                 and (w.status = 'published' or (w.kitchen_published_at is not null and (app.plans_kitchen() or app.kitchen_dep(l.dep)))));
  if published and p_pid = app.me() then
    raise exception 'Your own published shift is changed by a manager' using errcode = '42501';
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
        case when s.id is null then 'A shift was added to the published rota' else 'A published shift was made longer' end,
        format(case when s.id is null then '%s added a shift for %s on %s: %s–%s.' else '%s made the shift of %s on %s longer: %s–%s.' end, who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        case when s.id is null then 'Dodata je smena u objavljen raspored' else 'Objavljena smena je produžena' end,
        format(case when s.id is null then '%s je dodao/la smenu za %s, %s: %s–%s.' else '%s je produžio/la smenu za %s, %s: %s–%s.' end, who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        '#/rota?r=' || l.rid || '&w=' || (p_day - (extract(isodow from p_day)::int - 1)))
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform app.lead_tell_gm(p_day);
end $function$;

-- no rights: a refusal; the same times again: not a colleague
CREATE OR REPLACE FUNCTION app.lead_seen(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare now_is text;
begin
  if p ->> 'was' is null then return; end if;
  if (select l.dep from app.lead_dept() l) is null then raise exception 'You plan only the people of your own department' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('lead:' || (p ->> 'p_pid') || (p ->> 'p_day'), 0));
  now_is := coalesce((select string_agg(to_char(s.start_at, 'HH24:MI') || '-' || to_char(s.end_at, 'HH24:MI') || '/' || coalesce(s.break_min, 0), ',' order by s.start_at)
       from public.shifts s where s.person_id = (p ->> 'p_pid')::uuid and s.work_date = (p ->> 'p_day')::date and s.restaurant_id = (select l.rid from app.lead_dept() l)), '');
  -- already saved exactly like this: the answer to the first try was lost on the way
  if now_is = coalesce(to_char((p ->> 'p_start')::time, 'HH24:MI') || '-' || to_char((p ->> 'p_end')::time, 'HH24:MI') || '/' || greatest(coalesce((p ->> 'p_break')::int, 0), 0), '') then return; end if;
  if p ->> 'was' <> now_is then
    raise exception 'Someone else changed this shift while you had it open. Refresh the page to see it.' using errcode = '22023';
  end if;
end $function$;

-- an owner cannot remove an admin
CREATE OR REPLACE FUNCTION app.guard_people_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return old; end if;   -- set-up and clean-up scripts
  if old.is_system then
    raise exception 'This record is used by the system and cannot be deleted' using errcode = '42501';
  end if;
  if old.id = app.me() then
    raise exception 'You cannot delete your own record' using errcode = '42501';
  end if;
  if old.app_admin and not app.is_admin() then
    raise exception 'Only another admin can change this' using errcode = '42501';
  end if;
  if not app.is_owner() and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot delete someone at your level or above' using errcode = '42501';
  end if;
  if exists (select 1 from public.hours where person_id = old.id)
     or exists (select 1 from public.shifts where person_id = old.id)
     or exists (select 1 from public.pay_rates where person_id = old.id)
     or exists (select 1 from public.requests where person_id = old.id)
     or exists (select 1 from public.clock_entries where person_id = old.id)
     or exists (select 1 from public.daily_closes where closed_by = old.id or witness_id = old.id) then
    raise exception '% has worked hours, shifts, pay or requests on record. Set a last day instead of deleting', old.full_name
      using errcode = '23503';
  end if;
  return old;
end $function$;

-- a reason does not replace the papers of an under-18 or a work permit
CREATE OR REPLACE FUNCTION app.guard_shift_starter()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare why text;
begin
  if auth.uid() is null or new.kind <> 'work' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.kind = old.kind then return new; end if;
  why := app.starter_block(new.person_id);
  if why is not null then
    raise exception '%', format(case when why ~ '^(the contract|CROSO|the date of birth)' then '%s cannot be put on the rota yet: %s. HR can allow it with a reason'
        else '%s cannot be put on the rota yet: %s' end, (select full_name from public.people where id = new.person_id), why) using errcode = '23514';
  end if;
  return new;
end $function$;

-- an admin is made with a reason
CREATE OR REPLACE FUNCTION app.guard_app_admin()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is not null and new.app_admin is distinct from (case when tg_op = 'UPDATE' then old.app_admin else false end)
     and not (app.is_admin() and new.id is distinct from app.me()) then
    raise exception 'Only another admin can change this' using errcode = '42501';
  end if;
  if auth.uid() is not null and new.app_admin and not (case when tg_op = 'UPDATE' then old.app_admin else false end)
     and length(trim(coalesce(current_setting('app.admin_why', true), ''))) < 3 then
    raise exception 'Say why this person becomes an admin. Every owner and group HR is told' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' and old.app_admin and auth.uid() is not null and (new.end_date is distinct from old.end_date or new.access_ended_at is distinct from old.access_ended_at)
     and not (app.is_admin() and new.id is distinct from app.me()) then
    raise exception 'Only another admin can end the access of an admin' using errcode = '42501';
  end if;
  return new;
end $function$;

-- every owner and group HR hears when the admin level or a group level is given or taken
create or replace function app.tell_level(ref text, who uuid, en_t text, en text, sr_t text, sr text) returns void language sql security definer set search_path to 'public', 'pg_temp' as $$
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'level_changed', ref, en_t, en, sr_t, sr, '#/person?id=' || who
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text in ('owner', 'group_hr') and app.role_live(ra)
  on conflict do nothing
$$;
revoke all on function app.tell_level(text, uuid, text, text, text, text) from public, authenticated;

create or replace function app.tell_admin_change() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare who text; why text := coalesce(nullif(trim(current_setting('app.admin_why', true)), ''), '–');
begin
  if auth.uid() is null or new.app_admin is not distinct from old.app_admin then return new; end if;
  who := coalesce((select full_name from public.people where id = app.me()), 'System');
  if new.app_admin then
    perform app.tell_level(new.id || ':admin:' || extract(epoch from clock_timestamp()), new.id, 'Admin level given',
      format('%s made %s an admin. Reason: %s. An admin sees and changes everything.', who, new.full_name, why),
      'Dodeljen nivo Admin', format('%s je dodelio/la nivo Admin osobi %s. Razlog: %s. Admin vidi i menja sve.', who, new.full_name, why));
  else
    perform app.tell_level(new.id || ':admin:' || extract(epoch from clock_timestamp()), new.id, 'Admin level taken away',
      format('%s took the admin level from %s.', who, new.full_name),
      'Oduzet nivo Admin', format('%s je oduzeo/la nivo Admin osobi %s.', who, new.full_name));
  end if;
  return new;
end $$;
revoke all on function app.tell_admin_change() from public, authenticated;
create or replace trigger zz_tell_admin_change after update of app_admin on public.people for each row execute function app.tell_admin_change();

create or replace function app.tell_group_level() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare r public.role_assignments := case when tg_op = 'DELETE' then old else new end; who text; nm text; hr boolean := r.role::text = 'group_hr';
  was boolean := tg_op <> 'INSERT'; is_on boolean := tg_op <> 'DELETE';
begin
  if auth.uid() is null then return null; end if;
  if tg_op <> 'INSERT' then was := old.role = r.role and old.restaurant_id is null and (old.valid_until is null or old.valid_until >= current_date); end if;
  if tg_op <> 'DELETE' then is_on := new.restaurant_id is null and (new.valid_until is null or new.valid_until >= current_date); end if;
  if r.role::text not in ('owner', 'group_hr') or was = is_on then return null; end if;
  if is_on and (hr or coalesce(trim(current_setting('app.admin_why', true)), '') <> '') then return null; end if;   -- said by the group HR and the admin notice
  select full_name into nm from public.people where id = r.person_id;
  if nm is null then return null; end if;
  who := coalesce((select full_name from public.people where id = app.me()), 'System');
  if is_on then
    perform app.tell_level(r.id || ':' || extract(epoch from clock_timestamp()), r.person_id, 'Owner level given',
      format('%s made %s an owner of the whole group. Reason: %s.', who, nm, coalesce(nullif(trim(r.reason), ''), '–')),
      'Dodeljen nivo vlasnika', format('%s je dodelio/la nivo vlasnika cele grupe osobi %s. Razlog: %s.', who, nm, coalesce(nullif(trim(r.reason), ''), '–')));
  else
    perform app.tell_level(r.id || ':' || extract(epoch from clock_timestamp()), r.person_id, case when hr then 'Group HR taken away' else 'Owner level taken away' end,
      format(case when hr then '%s took group HR from %s.' else '%s took the owner level from %s.' end, who, nm),
      case when hr then 'Oduzet nivo HR grupe' else 'Oduzet nivo vlasnika' end,
      format(case when hr then '%s je oduzeo/la nivo HR grupe osobi %s.' else '%s je oduzeo/la nivo vlasnika osobi %s.' end, who, nm));
  end if;
  return null;
end $$;
revoke all on function app.tell_group_level() from public, authenticated;
create or replace trigger zz_tell_group_level after insert or update or delete on public.role_assignments for each row execute function app.tell_group_level();

-- the admin level, with its reason; the owner level under it is given in the same step
create or replace function public.set_admin(pid uuid, make boolean, why text default null) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not app.is_admin() or pid = app.me() then raise exception 'Only another admin can change this' using errcode = '42501'; end if;
  if make and length(trim(coalesce(why, ''))) < 3 then
    raise exception 'Say why this person becomes an admin. Every owner and group HR is told' using errcode = '23514';
  end if;
  perform set_config('app.admin_why', case when make then trim(why) else '' end, true);
  if make and not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text = 'owner' and ra.restaurant_id is null and app.role_live(ra)) then
    update public.role_assignments set valid_from = null, valid_until = null, reason = trim(why) where person_id = pid and role::text = 'owner' and restaurant_id is null;
    if not found then insert into public.role_assignments (person_id, role, restaurant_id, reason) values (pid, 'owner', null, trim(why)); end if;
  end if;
  update public.people set app_admin = make where id = pid;
  perform set_config('app.admin_why', '', true);
end $$;
revoke all on function public.set_admin(uuid, boolean, text) from public, anon;
grant execute on function public.set_admin(uuid, boolean, text) to authenticated;

-- group HR enters the new contract, so group HR hears it in time too
CREATE OR REPLACE FUNCTION app.contract_end_tell()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w record; today date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for w in select p.id, p.full_name, p.restaurant_id, p.contract_end, r.name as rn from public.people p join public.restaurants r on r.id = p.restaurant_id
            where p.contract_type <> 'indefinite' and p.end_date is null and not coalesce(p.agency, false)
              and p.contract_end between today - 7 and today - 1
              and not exists (select 1 from public.notifications x where x.kind = 'contract_ended' and x.ref = p.id::text || ':' || p.contract_end::text)
  loop
    perform app.notify(x.person_id, 'contract_ended', w.id::text || ':' || w.contract_end::text,
        'Fixed-term contract has ended', format(case when x.hr then '%s, %s: ended on %s. Extend it or set the last day.' else '%s, %s: ended on %s. Ask group HR to extend it or set the last day.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        'Ugovor na određeno je istekao', format(case when x.hr then '%s, %s: istekao %s. Produži ga ili upiši poslednji dan.' else '%s, %s: istekao %s. Zatraži od HR-a grupe da ga produži ili upiše poslednji dan.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select ra.person_id, bool_or(ra.role::text = 'group_hr') as hr from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id) or ra.role::text = 'group_hr') group by 1) x;
    n := n + 1;
  end loop;
  -- the managers know whether the person should stay: 30 days before a contract, 14 days before a probation ends
  for w in select p.id, p.full_name, p.restaurant_id, r.name as rn, e.kind, e.due, e.t_en, e.t_sr from public.people p join public.restaurants r on r.id = p.restaurant_id
             cross join lateral (values
               ('contract_ending', case when p.contract_type <> 'indefinite' then p.contract_end end, 30, 'A contract ends soon', 'Ugovor uskoro ističe'),
               ('probation_ending', p.probation_end, 14, 'Probation ends soon', 'Probni rad se uskoro završava')) e(kind, due, ahead, t_en, t_sr)
            where r.kind = 'restaurant' and p.end_date is null and not coalesce(p.agency, false) and app.person_rank(p.id) = 0 and e.due between today and today + e.ahead
              and not exists (select 1 from public.notifications x where x.kind = e.kind and x.ref = p.id::text || ':' || e.due::text)
  loop
    perform app.notify(x.person_id, w.kind, w.id::text || ':' || w.due::text,
        w.t_en, format(case when x.hr then '%s, %s: on %s. Extend it in time or set the last day.' else '%s, %s: on %s. Tell group HR in time if they stay.' end, w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        w.t_sr, format(case when x.hr then '%s, %s: %s. Produži ga na vreme ili upiši poslednji dan.' else '%s, %s: %s. Javi HR-u grupe na vreme da li ostaje.' end, w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select ra.person_id, bool_or(ra.role::text = 'group_hr') as hr from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id) or (ra.role::text = 'group_hr' and w.kind = 'contract_ending')) group by 1) x;
    n := n + 1;
  end loop;
  return n;
end $function$;

-- the closed contract columns broke the pages of v246 and older: those fetch the new app
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 247 $$;
