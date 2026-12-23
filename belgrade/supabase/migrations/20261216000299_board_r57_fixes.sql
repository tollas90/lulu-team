-- Board round 57 (24 Dec), five boards of ten.
-- 1 Split days: the shift lead's list and "no-show" look at the half that was missed.
-- 2 A time before 06:00 on a task is the coming night, not the morning before the shift.
-- 3 A GM's own request goes to an owner; a manager below is not asked to decide it.
-- 4 An approved pay item can be stopped by a second person, with a reason; closed months stay as sent.
-- No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000299'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000299 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare sh record; hid uuid; clocked boolean; here_ timestamp := now() at time zone 'Europe/Belgrade';
begin
  if not (app.can(rid, 'hours', 2) or app.is_shift_lead(rid)) then
    raise exception 'Only a manager or the shift lead can mark a no-show' using errcode = '42501';
  end if;
  if pid = app.me() then raise exception 'Someone else marks your own no-show' using errcode = '42501'; end if;
  if app.week_locked(rid, day) then raise exception 'The week of % is locked', to_char(day, 'DD.MM.YYYY') using errcode = '42501'; end if;
  clocked := exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid);
  -- round 57: a split day has two shifts. The one they missed is the one with no clock-in on it; after a first half worked, only once it has started
  select * into sh from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = day and s.kind = 'work'
     and (not clocked or (s.start_at <= here_ and not exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid
            and (c.in_at at time zone 'Europe/Belgrade') < s.end_at and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))))
   order by (here_ between s.start_at and s.end_at) desc,
            exists (select 1 from public.hours h where h.person_id = pid and h.work_date = day and h.start_at = s.start_at and h.no_show), s.start_at limit 1;
  if sh is null and clocked then raise exception 'This person clocked in that day' using errcode = '23514'; end if;
  if sh is null then raise exception 'This person has no shift that day' using errcode = '23514'; end if;
  select id into hid from public.hours where person_id = pid and work_date = day and start_at = sh.start_at;
  if hid is null then
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
    values (rid, pid, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), 'rota', true, nullif(trim(why), ''))
    returning id into hid;
  else
    update public.hours set no_show = true, note = coalesce(nullif(trim(why), ''), note) where id = hid;
  end if;
  if not exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.work_date = day and o.from_person = pid
                   and o.start_at = sh.start_at and o.filled_by is null) then
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    values (rid, sh.department_id, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), sh.job_title, pid, 'no_show');
  end if;
  return hid;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_no_show()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare clocked boolean;
begin
  if auth.uid() is null or not coalesce(new.no_show, false) or coalesce(old.no_show, false) then return new; end if;
  clocked := exists (select 1 from public.clock_entries c where c.person_id = new.person_id and c.work_date = new.work_date
                      -- round 57: only a clock-in on these very hours (a split day has two halves)
                      and (c.hours_id = new.id or ((c.in_at at time zone 'Europe/Belgrade') < new.end_at and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > new.start_at))));
  if clocked and not coalesce(app.owns(new.restaurant_id) or app.is_group_hr(), false) then
    raise exception 'They clocked in that day, so this is not a no-show. Ask an owner or group HR' using errcode = '42501';
  end if;
  if clocked or old.confirmed_by is not null then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'no_show', new.id::text || ':' || extract(epoch from now())::bigint,
           'Hours marked as no-show', format('%s marked a day of %s as no-show (%s).', coalesce((select full_name from public.people where id = app.me()), 'Someone'),
             (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Sati označeni kao nedolazak', format('%s je označio/la nedolazak za %s (%s).', coalesce((select full_name from public.people where id = app.me()), 'Neko'),
             (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/end?r=' || new.restaurant_id || '&d=' || new.work_date || '&at=hours'
      from public.role_assignments ra
     where ra.restaurant_id = new.restaurant_id and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id is distinct from app.me()
    on conflict do nothing;
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.lead_today(rid uuid)
 RETURNS TABLE(person_id uuid, full_name text, start_at timestamp without time zone, end_at timestamp without time zone, entry_id uuid, in_at timestamp with time zone, out_at timestamp with time zone, no_show boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date;
begin
  if not (app.is_shift_lead(rid) or app.can(rid, 'hours', 2)) then
    raise exception 'Only the shift lead or a manager sees this' using errcode = '42501';
  end if;
  select (now() at time zone r.timezone - interval '6 hours')::date into d from public.restaurants r where r.id = rid;
  return query
  with who as (
    select s.person_id from public.shifts s where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    union select c.person_id from public.clock_entries c where c.restaurant_id = rid and c.work_date = d
  )
  select w.person_id, p.full_name,
         sh.start_at, sh.end_at,
         c.id, c.in_at, c.out_at,
         coalesce((select bool_or(h.no_show) from public.hours h where h.person_id = w.person_id and h.restaurant_id = rid and h.work_date = d and (sh.start_at is null or h.start_at = sh.start_at)), false)
  from who w join public.people p on p.id = w.person_id
  -- on a split day: the shift that is on now or comes next, else the last one (round 57)
  left join lateral (select s.start_at, s.end_at from public.shifts s where s.person_id = w.person_id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
                      order by (s.end_at > now() at time zone 'Europe/Belgrade') desc, case when s.end_at > now() at time zone 'Europe/Belgrade' then s.start_at end, s.start_at desc limit 1) sh on true
  left join lateral (select c.id, c.in_at, c.out_at from public.clock_entries c
                      where c.person_id = w.person_id and c.restaurant_id = rid and c.work_date = d order by c.in_at desc limit 1) c on true
  order by 3 nulls last, 2;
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
    when kind in ('hours', 'slip', 'fix', 'rota', 'request', 'form', 'audit', 'auditfix', 'auditfixes', 'auditdue', 'leavework')
      then app.task_gm(restaurant_id, day, not_ids)
    when dept in ('kitchen', 'bar') then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_boss(restaurant_id, day, not_ids))
    else app.task_boss(restaurant_id, day, not_ids)
  end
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
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    dept := case when i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true' then 'kitchen' else 'floor' end;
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
    rid := i.r; is_open := i.status <> 'done'; url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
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

CREATE OR REPLACE FUNCTION app.task_overdue_push(p_now timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told_ timestamptz; sent int := 0;
  rem jsonb := '{}'; soon jsonb := '{}'; r record; n int; since timestamptz; due_ timestamp;
begin
  begin
  -- records fixed since: the derived row is finished
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'derived' and t.status <> 'done' and not app.task_live(t);
  exception when others then perform app.run_error('records fixed', sqlerrm);
  end;
  begin
  -- a day later closed all day: its recurring tasks fall away
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'recurring' and t.status in ('open', 'stuck')
    and exists (select 1 from public.daily_closes c where c.restaurant_id = t.restaurant_id and c.business_date = t.due_on and c.closed_all_day);
  exception when others then perform app.run_error('closed day', sqlerrm);
  end;
  begin
  -- training waits while its person is on leave or sick: 7 days again from their return
  update public.tasks t set due_on = greatest(t.due_on, app.task_today() + 7)
   where t.kind = 'training' and t.status <> 'done' and app.off_today(t.owner_id, app.task_today());
  exception when others then perform app.run_error('training wait', sqlerrm);
  end;
  begin
  -- away: note it once per task and day
  insert into public.task_events (task_id, what, to_person, note)
  select t.id, 'away_moved', app.task_holder(t), 'away' from public.tasks t
   where t.status in ('open', 'stuck') and app.task_holder(t) <> t.owner_id
     and not exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'away_moved' and e.to_person = app.task_holder(t)
                       and e.at > p_now - interval '20 hours');
  exception when others then perform app.run_error('away note', sqlerrm);
  end;
  -- today's recurring tasks: a reminder at the due time, or 2 hours before closing (the last shift's end) when they have none
  for x in select * from public.tasks t where t.kind = 'recurring' and t.status = 'open' and t.due_on + case when t.due_time < time '06:00' then 1 else 0 end = local_::date order by t.created_at loop
    begin
    due_ := case when x.due_time is not null then x.due_on + case when x.due_time < time '06:00' then 1 else 0 end + x.due_time
      else coalesce((select max(s.end_at) at time zone 'Europe/Belgrade' from public.shifts s where s.restaurant_id = x.restaurant_id and s.work_date = x.due_on and s.kind = 'work'),
                    x.due_on + time '22:00') - interval '2 hours' end;
    continue when local_ < due_;
    h := app.task_holder(x);
    continue when exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h);
    continue when not app.near_shift(h, p_now) or (extract(hour from local_) not between 8 and 21
      and not exists (select 1 from public.shifts s where s.person_id = h and s.kind = 'work' and p_now between s.start_at - interval '1 hour' and s.end_at + interval '1 hour'));
    insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
    soon := soon || jsonb_build_object(h::text, coalesce(soon -> h::text, '[]') || to_jsonb(x.id));
    sent := sent + 1;
    exception when others then perform app.run_error('reminder ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(soon) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is due', 'Zadatak treba uraditi');
    else
      perform app.notify(r.who, 'task', 'due:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are due', 'Open Tasks to see them.',
        'Zadaci za danas: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('reminder push', sqlerrm);
    end;
  end loop;
  if extract(hour from local_) not between 8 and 21 then return sent; end if;
  begin
  -- moved: one message to whoever holds them now and one to the owner (not to someone on leave or sick), once per task
  for r in
    with fresh as (select e.id, e.task_id, e.to_person, t.owner_id from public.task_events e join public.tasks t on t.id = e.task_id
                    where e.what = 'away_moved' and not e.told and t.status in ('open', 'stuck') and app.task_holder(t) = e.to_person
                      and not exists (select 1 from public.task_events o where o.task_id = e.task_id and o.what = 'away_moved' and o.to_person = e.to_person and o.told))
    select 'new' as k, to_person as who, count(distinct task_id) as n from fresh group by to_person
    union all select 'old', owner_id, count(distinct task_id) from fresh where not app.off_today(owner_id, app.task_today()) group by owner_id loop
    perform app.notify(r.who, 'task', 'moved:' || r.k || ':' || to_char(local_, 'YYYYMMDDHH24'),
      case when r.k = 'new' then 'Tasks moved to you' else 'A colleague has your tasks today' end,
      case when r.k = 'new' then r.n || ' moved to you because the owner is away. Open Tasks.' else r.n || ' of yours moved to a colleague while you are away.' end,
      case when r.k = 'new' then 'Zadaci su prešli na tebe' else 'Kolega danas ima tvoje zadatke' end,
      case when r.k = 'new' then 'Broj zadataka: ' || r.n || '. Vlasnik nije tu. Otvori Zadatke.' else 'Broj tvojih zadataka kod kolege dok nisi tu: ' || r.n || '.' end, '#/tasks');
  end loop;
  update public.task_events set told = true where what = 'away_moved' and not told;

  exception when others then perform app.run_error('moved tasks', sqlerrm);
  end;
  begin perform app.reward_move(); exception when others then perform app.run_error('reward move', sqlerrm); end;
  begin sent := sent + app.slip_chase(p_now); exception when others then perform app.run_error('slip chase', sqlerrm); end;
  for r in select w.person_id from public.training_waiting w loop
    begin perform app.training_tell(r.person_id, p_now); exception when others then perform app.run_error('training push', sqlerrm); end;
  end loop;

  for x in select * from public.tasks t where t.status in ('open', 'stuck') and coalesce(t.source_key, '') not like 'skill:%' and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + case when t.due_time < time '06:00' then 1 else 0 end + coalesce(t.due_time, time '23:59') < local_ end order by t.due_on, t.created_at loop
    begin
    h := app.task_holder(x);
    -- a task sent back starts again
    since := coalesce((select max(e.at) from public.task_events e where e.task_id = x.id and e.what = 'sent_back'), '-infinity');
    select min(e.at) into told_ from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h and e.at >= since;   -- once per holder
    if told_ is null then
      continue when not app.near_shift(h, p_now);
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
      rem := rem || jsonb_build_object(h::text, coalesce(rem -> h::text, '[]') || to_jsonb(x.id));
      sent := sent + 1;
    elsif told_ <= p_now - (case when x.due_now then interval '2 hours' else interval '20 hours' end)
          and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'escalated' and e.at >= since) then
      lv := app.task_level(h, x.restaurant_id);
      up := case when x.restaurant_id is null or lv = 5 then null
                 when lv = 3 then null
                 when lv = 2 then nullif(app.task_gm(x.restaurant_id, local_::date, array[h]), h)
                 else app.task_boss(x.restaurant_id, local_::date, array[h]) end;
      continue when up is not null and not app.near_shift(up, p_now);
      insert into public.task_events (task_id, at, what, to_person, told) values (x.id, p_now, 'escalated', up, up is null);
      -- owners hear only of money and legal matters
      if app.money_key(x.source_key) and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'owners_told') then
        perform app.tell_owners(x, 'A task is still overdue', 'Zadatak i dalje kasni');
      end if;
      sent := sent + 1;
    end if;
    exception when others then perform app.run_error('overdue ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(rem) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is overdue', 'Zadatak kasni');
    else
      perform app.notify(r.who, 'task', 'overdue:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are overdue', 'Open Tasks to see them.',
        'Zadaci kasne: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('overdue push', sqlerrm);
    end;
  end loop;
  -- every step-up is sent: one digest a lead a run, counting all of today's; a push that failed goes again
  for r in select e.to_person as who from public.task_events e join public.tasks t on t.id = e.task_id
      where e.what = 'escalated' and not e.told and t.status in ('open', 'stuck') group by e.to_person loop
    begin
    continue when not app.near_shift(r.who, p_now);
    select count(distinct e.task_id) into n from public.task_events e join public.tasks t on t.id = e.task_id
     where e.what = 'escalated' and e.to_person = r.who and t.status in ('open', 'stuck') and (not e.told or (e.at at time zone 'Europe/Belgrade')::date = local_::date);
    perform app.notify(r.who, 'task', 'esc:' || local_::date, case when n = 1 then 'A task is still overdue' else n || ' tasks in your team are overdue' end,
      'Open Tasks, Team to see them.', case when n = 1 then 'Zadatak i dalje kasni' else 'Zadaci u tvom timu kasne: ' || n end, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where what = 'escalated' and to_person = r.who and not told;
    exception when others then perform app.run_error('step-up digest', sqlerrm);
    end;
  end loop;
  -- a failed step-up push goes again: only the newest failed one for a person and day (two would break the index)
  begin
    update public.notifications o set push_state = 'waiting'
     where o.id in (select distinct on (x2.person_id, x2.kind, x2.ref) x2.id from public.notifications x2
                     where x2.kind = 'task' and x2.ref like 'esc:%' and x2.push_state = 'failed' and x2.read_at is null and x2.created_at > p_now - interval '12 hours'
                     order by x2.person_id, x2.kind, x2.ref, x2.created_at desc, x2.id desc)
       and not exists (select 1 from public.notifications w where w.person_id = o.person_id and w.kind = o.kind and w.ref = o.ref and w.id <> o.id
                         and ((w.read_at is null and w.push_state = 'waiting') or w.created_at > o.created_at));
  exception when others then perform app.run_error('push retry', sqlerrm);
  end;
  -- missed yesterday: one line to the person above whoever missed it
  for r in
    with m as (select e.id, case when coalesce(app.task_level(t.owner_id, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, local_::date, array[t.owner_id])
                                 else app.task_boss(t.restaurant_id, local_::date, array[t.owner_id]) end as boss, t.owner_id
                 from public.task_events e join public.tasks t on t.id = e.task_id where e.what = 'missed' and not e.told)
    select m.boss as who, count(*) as n, array_agg(m.id) as ids from m where m.boss is not null and m.boss <> m.owner_id group by m.boss loop
    begin
    continue when not app.near_shift(r.who, p_now);
    perform app.notify(r.who, 'task', 'missed:' || local_::date, 'Tasks were missed: ' || r.n, 'Open Tasks, Team to see them.',
      'Propušteni zadaci: ' || r.n, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where id = any (r.ids);
    exception when others then perform app.run_error('missed line', sqlerrm);
    end;
  end loop;
  begin
  update public.task_events set told = true where what = 'missed' and not told and at < p_now - interval '3 days';
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  exception when others then perform app.run_error('clean up', sqlerrm);
  end;
  return sent;
end $function$;

CREATE OR REPLACE FUNCTION public.owner_tasks()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status <> 'stuck', t.due_on, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.owns(t.restaurant_id) and t.status in ('open', 'stuck') and app.task_live(t)
     and (app.money_key(t.source_key) or t.source_key ~ '^reward:[^:]+:dispute$')
     and (t.status = 'stuck' or t.source_key like 'reward:%'
          or exists (select 1 from public.task_events e where e.task_id = t.id and e.what in ('escalated', 'owners_told'))
          or t.due_on + case when t.due_time < time '06:00' then 1 else 0 end + coalesce(t.due_time, time '23:59') < (now() at time zone 'Europe/Belgrade'))
$function$;

CREATE OR REPLACE FUNCTION app.make_recurring_tasks(force boolean DEFAULT false, d date DEFAULT NULL::date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  day date := coalesce(d, (now() at time zone 'Europe/Belgrade')::date); x public.task_templates; who uuid; chk uuid; tid uuid; made int := 0;
begin
  if not force and extract(hour from now() at time zone 'Europe/Belgrade') not between 5 and 10 then return 0; end if;
  for x in select tt.* from public.task_templates tt join public.restaurants r on r.id = tt.restaurant_id
      where tt.active and r.active and (r.closed_on is null or r.closed_on > day) and (r.opening_date is null or r.opening_date <= day)
        and not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = day and c.closed_all_day)
        and case tt.sched when 'daily' then true when 'weekly' then extract(isodow from day)::int = any (tt.weekdays)
            else extract(day from day)::int = least(tt.month_day, extract(day from (date_trunc('month', day) + interval '1 month - 1 day'))::int) end loop
    who := case when x.rule = 'person' and app.task_level(x.person_id, x.restaurant_id) is not null then x.person_id
                when x.rule = 'head_chef' then coalesce(app.dept_lead(x.restaurant_id, 'kitchen', day), app.task_boss(x.restaurant_id, day))
                when x.rule = 'bar_lead' then coalesce(app.dept_lead(x.restaurant_id, 'bar', day), app.task_boss(x.restaurant_id, day))
                else app.task_boss(x.restaurant_id, day) end;
    continue when who is null;
    -- a list due in the night belongs to the shift still working: the new one comes at 06:00 (round 57)
    continue when not force and x.due_time < time '06:00' and extract(hour from now() at time zone 'Europe/Belgrade') < 6;
    chk := case when x.check_done then case when app.task_level(x.created_by, x.restaurant_id) >= 1 then x.created_by else app.task_gm(x.restaurant_id, day) end end;
    if chk = who then chk := nullif(app.task_gm(x.restaurant_id, day, array[who]), who); end if;
    tid := null;
    insert into public.tasks (restaurant_id, kind, title, title_sr, note, dept, owner_id, created_by, due_on, due_time, check_by, needs_photo, template_id)
    values (x.restaurant_id, 'recurring', x.title, x.title_sr, x.note, x.dept, who, x.created_by, day, x.due_time, chk, x.needs_photo, x.id)
    on conflict (template_id, due_on) where template_id is not null do nothing returning id into tid;
    if tid is not null then
      perform app.task_log(tid, 'created', who); made := made + 1;
      with gone as (update public.tasks set status = 'done', done_at = now(), done_by = null
                     where template_id = x.id and due_on < day and status in ('open', 'stuck') returning id)
      insert into public.task_events (task_id, what) select id, 'missed' from gone;
    end if;
  end loop;
  return made;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_pay_changes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  -- public.stop_pay_item has checked everything itself (round 57)
  if current_setting('app.stop_item', true) = old.id::text and current_user <> 'authenticated' then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501';
  end if;
  new.moved_from := old.moved_from;
  if new.status = 'approved' and old.status <> 'approved' then
    -- approved after its month was closed: it goes into the first open month, so the sent file stays as it was
    declare first_open date := date_trunc('month', new.effective_date)::date; moved boolean := false;
    begin
      while exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                     where c.restaurant_id = p.restaurant_id and c.month = first_open) loop
        first_open := (first_open + interval '1 month')::date; moved := true;
      end loop;
      if moved then
        new.note := trim(coalesce(new.note, '') || ' (moved from ' || to_char(new.effective_date, 'MM.YYYY') || ': that payroll was already closed)');
        new.moved_from := old.effective_date;
        new.effective_date := first_open;
      end if;
    end;
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $function$;

-- Which of these waiting requests the caller may not decide (same rank or higher).
create or replace function public.requests_not_mine(ids uuid[]) returns uuid[]
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(array_agg(q.id), '{}') from public.requests q
   where q.id = any (ids) and app.me() is not null and app.manages(q.restaurant_id) and not app.outranks(q.person_id, q.restaurant_id)
$$;
revoke all on function public.requests_not_mine(uuid[]) from public, anon;
grant execute on function public.requests_not_mine(uuid[]) to authenticated, service_role;

-- Waiting requests of GMs and above, for whoever stands above them.
create or replace function public.requests_for_me() returns table (id uuid, person text)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.id, p.full_name from public.requests q join public.people p on p.id = q.person_id
   where q.status = 'pending' and q.kind <> 'swap' and app.me() is not null and app.person_rank(q.person_id) >= app.role_rank('gm')
     and (app.owns(q.restaurant_id) or app.is_group_hr()) and app.outranks(q.person_id, q.restaurant_id)
   order by q.start_date limit 100
$$;
revoke all on function public.requests_for_me() from public, anon;
grant execute on function public.requests_for_me() to authenticated, service_role;

-- An approved pay item can be stopped, by someone else than whoever asked for it. Closed months stay as they were sent.
create or replace function public.stop_pay_item(item uuid, why text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; home uuid; nm text; whose text; m date; k int := 0; paid numeric; o uuid; t date := (now() at time zone 'Europe/Belgrade')::date; msg_en text; msg_sr text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or an owner stops a pay item' using errcode = '42501'; end if;
  select * into c from public.pay_changes where id = item for update;
  if c is null then raise exception 'Pay item not found' using errcode = 'P0002'; end if;
  if c.kind = 'rate_change' or c.status <> 'approved' then raise exception 'Only an approved pay item can be stopped' using errcode = '23514'; end if;
  if c.person_id = app.me() or not app.outranks(c.person_id, c.restaurant_id) then raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501'; end if;
  if c.requested_by = app.me() then raise exception 'You asked for this item, so someone else stops it' using errcode = '42501'; end if;
  if length(trim(coalesce(why, ''))) < 3 then raise exception 'Give a reason' using errcode = '23514'; end if;
  select restaurant_id, full_name into home, whose from public.people where id = c.person_id;
  -- months already sent to payroll
  m := date_trunc('month', c.effective_date)::date;
  while exists (select 1 from public.payroll_closes x where x.restaurant_id = home and x.month = m) loop k := k + 1; m := (m + interval '1 month')::date; end loop;
  paid := least(c.amount, k * coalesce(c.monthly_installment, c.amount));
  if paid >= c.amount then raise exception 'This item is already in a closed payroll. Put the difference in as a new pay item' using errcode = '23514'; end if;
  select full_name into nm from public.people where id = app.me();
  perform set_config('app.stop_item', item::text, true);
  update public.pay_changes set status = case when paid = 0 then 'rejected' else status end, amount = case when paid = 0 then amount else paid end,
         note = trim(coalesce(note, '') || format(' (Stopped / Zaustavljeno %s, %s: %s. %s RSD)', to_char(t, 'DD.MM.YYYY'), nm, trim(why), to_char(c.amount, 'FM999999999990')))
   where id = item;
  perform set_config('app.stop_item', '', true);
  msg_en := format('%s stopped a pay item of %s: %s RSD from %s. Reason: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  msg_sr := format('%s je zaustavio/la stavku zarade za %s: %s RSD od %s. Razlog: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  for o in select x from app.owner_ids(c.restaurant_id) x where x <> c.person_id union select c.requested_by where c.requested_by <> c.person_id loop
    perform app.notify(o, 'pay_item_stopped', item::text, 'Pay item stopped', msg_en, 'Stavka zarade zaustavljena', msg_sr, '#/person?id=' || c.person_id || '&section=pay');
  end loop;
  return case when paid = 0 then 'removed' else 'ended' end;
end $$;
revoke all on function public.stop_pay_item(uuid, text) from public, anon;
grant execute on function public.stop_pay_item(uuid, text) to authenticated, service_role;

commit;
