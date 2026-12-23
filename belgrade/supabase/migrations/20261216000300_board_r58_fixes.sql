-- Five boards, round 58: leave that moves or is cancelled is told to the person; weekly rest is checked inside the week;
-- whoever is handed a repair can close it; tasks of a voided audit close; no borrowed shift on a day of leave.
begin;
CREATE OR REPLACE FUNCTION public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; home uuid; a date; b date; shorter boolean; nm text; kind_en text; kind_sr text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  -- a sickness with a doctor's note is cut short only with a real reason (e.g. the date the doctor closed it); group HR is told
  shorter := q.kind = 'sick' and coalesce(q.doctor_note, false) and (p_cancel or p_end < q.end_date or p_start > q.start_date);
  if shorter and length(trim(why)) < 10 then
    raise exception 'A sickness with a doctor''s note is shortened only with the reason, e.g. the day the doctor closed the sick note' using errcode = '23514';
  end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR corrects a maternity leave' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not p_cancel and p_end < q.end_date and p_end < app.maternity_floor(p_start, q.child_birth_date) then
    raise exception 'Maternity leave lasts at least until the child is 3 months old. Check the birth date' using errcode = '23514';
  end if;
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr())
     and exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', a)::date and date_trunc('month', b)::date) then
    if current_setting('app.taking_out', true) = 'on' then
      raise exception 'Payroll for that month is already closed. Group HR takes the worked days out' using errcode = '23514';
    end if;
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  if app.request_in_locked_week(q.restaurant_id, a, b) is not null and not app.is_group_hr() then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(q.restaurant_id, a, b), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if not p_cancel and exists (select 1 from public.requests x where x.person_id = q.person_id and x.id <> q.id
        and x.status in ('pending', 'approved') and x.kind <> 'swap'
        and not (q.kind in ('sick', 'maternity') and x.kind in ('annual_leave', 'day_off'))
        and x.start_date <= p_end and x.end_date >= p_start) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if not p_cancel and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(q.person_id, q.kind, p_start, p_end) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(q.person_id, q.kind, p_start, p_end)
      using errcode = '23514';
  end if;
  perform set_config('app.correcting', 'on', true);
  if p_cancel then
    update public.requests set status = 'cancelled', note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: ' || trim(why)), 500) where id = q.id;
  else
    update public.requests set start_date = p_start, end_date = p_end,
           note = left(concat_ws(' · ', nullif(note, ''), 'Corrected: ' || trim(why)), 500) where id = q.id;
    if q.kind = 'annual_leave' then perform app.check_annual_leave(q.id, q.person_id, p_start, p_end); end if;
  end if;
  perform set_config('app.correcting', 'off', true);
  if q.kind in ('sick', 'maternity') or q.reason = 'Did not come to work' then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (q.person_id, 'absence_corrected', q.id::text || ':' || extract(epoch from now())::bigint,
            'An absence record changed', 'An absence record changed. Open the app.',
            'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/leave')
    on conflict do nothing;
  elsif p_cancel or current_setting('app.taking_out', true) = 'on' or p_start <> q.start_date or p_end <> q.end_date then
    -- round 58: whoever has approved leave or a day off is told when it moves or is cancelled
    kind_en := case q.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave' else 'leave' end;
    kind_sr := case q.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo' else 'odsustvo' end;
    perform app.notify(q.person_id, 'leave_changed', q.id::text || ':' || extract(epoch from now())::bigint,
      case when p_cancel then 'Your leave was cancelled' else 'Your leave has changed' end,
      case when p_cancel then format('Your %s from %s to %s was cancelled. Open the app to see why.', kind_en, app.day_en(q.start_date), app.day_en(q.end_date))
           when current_setting('app.taking_out', true) = 'on' then format('Days you worked were taken out of your %s. Open the app to see the days left.', kind_en)
           else format('Your %s is now from %s to %s; before it was %s to %s. Open the app to see why.', kind_en, app.day_en(p_start), app.day_en(p_end), app.day_en(q.start_date), app.day_en(q.end_date)) end,
      case when p_cancel then 'Tvoje odsustvo je otkazano' else 'Tvoje odsustvo je promenjeno' end,
      case when p_cancel then format('Otkazano: %s, od %s do %s. Otvori aplikaciju da vidiš zašto.', kind_sr, app.day_sr0(q.start_date), app.day_sr0(q.end_date))
           when current_setting('app.taking_out', true) = 'on' then format('Dani koje si radio/la su izuzeti (%s). Otvori aplikaciju da vidiš preostale dane.', kind_sr)
           else format('Promenjeno (%s): sada od %s do %s, a bilo je od %s do %s. Otvori aplikaciju da vidiš zašto.', kind_sr, app.day_sr0(p_start), app.day_sr0(p_end), app.day_sr0(q.start_date), app.day_sr0(q.end_date)) end,
      '#/leave');
  end if;
  if shorter then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', q.id::text || ':hr:' || extract(epoch from now())::bigint,
           'An absence record changed', 'An absence record changed. Open the app.',
           'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/person?id=' || q.person_id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
    on conflict do nothing;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $function$

;
CREATE OR REPLACE FUNCTION app.rota_warnings_base(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with r as (select app.rules(rid) as j where app.rules_on(rid) and (app.can(rid, 'rota_edit', 1) or current_setting('app.lead_warn', true) = 'on')),
  here as (select distinct sh.person_id from public.shifts sh
           where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date between week and week + 6),
  s as (
    select sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at,
           (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.person_id in (select person_id from here) and sh.kind = 'work'
      and sh.work_date between week - 2 and week + 7
  ),
  wk as (select * from s where work_date between week and week + 6),
  day_tot as (select person_id, work_date, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1, 2),
  week_tot as (select person_id, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1),
  gaps as (
    select s.person_id, s.work_date, s.start_at, s.restaurant_id,
           -- daily rest is measured from the last shift of an earlier working day: the gap inside a
           -- split shift (breakfast, then dinner) is a break, not daily rest
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.work_date < s.work_date and s2.start_at < s.start_at) as prev_end
    from s
  ),
  ovl as (
    select person_id, work_date, start_at, restaurant_id,
           lag(end_at) over (partition by person_id order by start_at) as prev_end
    from s
  ),
  -- Weekly rest: a break belongs to this week when most of a day of it (20 h) falls between Monday 06:00 and the next Monday 06:00;
  -- then it counts in full. Last weekend, or next week not planned yet, no longer hides seven days in a row (round 58).
  rest as (
    select x.person_id, max(case when least(x.b, (week + 7) + time '06:00') - greatest(x.a, week + time '06:00') >= interval '20 hours' then app.real_minutes(x.a, x.b)
                                 else greatest(0, app.real_minutes(greatest(x.a, week + time '06:00'), least(x.b, (week + 7) + time '06:00'))) end) / 60.0 as longest
    from (
      select person_id, max(end_at) over (partition by person_id order by start_at, end_at
                                             rows between unbounded preceding and 1 preceding) as a, start_at as b
      from (select person_id, start_at, end_at from s
            union all select person_id, (week - 3)::timestamp, (week - 3)::timestamp from here
            union all select person_id, (week + 10)::timestamp, (week + 10)::timestamp from here) t
    ) x
    where x.a is not null and x.b > x.a and x.b > week::timestamp and x.a < (week + 7)::timestamp
    group by x.person_id
  )
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day%s; the limit is %s h', round(d.h::numeric, 1),
                case when d.elsewhere then ', counting another restaurant' else '' end, (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric and app.law('day', rid)
  union all
  select w.person_id, p.full_name, null::date,
         format('%s h this week%s: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                case when w.elsewhere then ', counting another restaurant' else '' end,
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric and app.law('week', rid)
  union all
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((app.real_minutes(gp.prev_end, gp.start_at) / 60)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date between week and week + 6 and gp.prev_end is not null and gp.start_at > gp.prev_end
    and not exists (select 1 from s s3 where s3.person_id = gp.person_id and s3.work_date = gp.work_date and s3.start_at < gp.start_at)
    and app.real_minutes(gp.prev_end, gp.start_at) < 720 and app.law('rest12', rid)
  union all
  select o.person_id, p.full_name, o.work_date,
         case when o.restaurant_id = rid then 'overlaps another shift' else 'overlaps a shift in another restaurant' end
  from ovl o join public.people p on p.id = o.person_id
  where o.work_date between week and week + 6 and o.prev_end is not null and o.start_at < o.prev_end
    and (app.can(rid, 'rota_edit', 1) or current_setting('app.lead_warn', true) = 'on')
  union all
  select rs.person_id, p.full_name, null::date,
         format('longest rest this week is %s h; at least 36 h in a row is needed (24 h + 12 h)', round(rs.longest::numeric, 1))
  from rest rs cross join r join public.people p on p.id = rs.person_id
  where rs.longest < 36 and app.law('rest36', rid)
  union all
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' when 'sick' then 'sick leave'
                                             when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                                             when 'maternity' then 'maternity leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  where wk.restaurant_id = rid and (app.can(rid, 'rota_edit', 1) or current_setting('app.lead_warn', true) = 'on')
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead (48 h only in exceptional cases)',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft') and app.law('notice', rid)
  order by 3 nulls first, 2
$function$

;
CREATE OR REPLACE FUNCTION app.holds_issue(iid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from public.tasks t join public.ops_issues i on i.id = iid where t.source_key = 'issue:' || iid and t.status <> 'done' and app.task_holder(t) = app.me()
                   and (coalesce(app.task_level(app.me(), t.restaurant_id), 0) >= 1
                        -- round 58: whoever is handed a repair can say it is done, a maintenance man too
                        or (i.kind = 'maintenance' and not i.injury and not i.ever_food and i.category is distinct from 'food_safety')))
$function$

;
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
    rid := i.r; is_open := i.status not in ('done', 'cancelled'); url := '#/audits?r=' || rid;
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
end $function$

;
CREATE OR REPLACE FUNCTION public.answer_borrow(aid uuid, yes boolean, why text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare b record; o record; p record; here text; sid uuid;
begin
  select * into b from public.borrow_asks where id = aid for update;
  if b is null or b.answer is not null then raise exception 'This ask has already been answered' using errcode = '23505'; end if;
  if app.my_rank(b.from_restaurant) < app.role_rank('gm') or b.person_id = app.me() then
    raise exception 'Only the GM of their restaurant can answer' using errcode = '42501';
  end if;
  select * into o from public.open_shifts where id = b.open_shift_id for update;
  select * into p from public.people where id = b.person_id;
  select name into here from public.restaurants where id = b.to_restaurant;
  if not yes then
    update public.borrow_asks set answer = 'no', answer_note = nullif(trim(coalesce(why, '')), ''), answered_by = app.me(), answered_at = now() where id = aid;
    perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: no',
      format('%s cannot come to %s on %s%s', p.full_name, here, app.day_en(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')),
      'Ispomoć: ne',
      format('%s ne može da dođe u %s %s%s', p.full_name, here, app.day_sr(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')), '#/');
    return 'no';
  end if;
  if o.filled_at is not null then
    update public.borrow_asks set answer = 'gone', answered_by = app.me(), answered_at = now() where id = aid;
    return 'gone';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = b.person_id and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
    raise exception '% already has a shift at that time', p.full_name using errcode = '23505';
  end if;
  -- round 58: leave or a day off approved after the ask
  if exists (select 1 from public.requests q where q.person_id = b.person_id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date) then
    raise exception '% has leave or a day off that day', p.full_name using errcode = '23505';
  end if;
  -- lent for that day only, the same way a GM lends a person on their page (app.can_lend)
  if not app.works_on(b.person_id, b.to_restaurant, o.work_date) then
    -- one loan row per person and restaurant, with the days agreed: this day is added, the days between are not
    update public.role_assignments ra
       set days = coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) + datemultirange(daterange(o.work_date, o.work_date, '[]')),
           valid_from = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_from is null then null else least(ra.valid_from, o.work_date) end,
           valid_until = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_until is null then null else greatest(ra.valid_until, o.work_date) end
     where ra.person_id = b.person_id and ra.role = 'staff' and ra.restaurant_id = b.to_restaurant and ra.edits_rota_department is null;
    if not found then
      insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
      values (b.person_id, 'staff', b.to_restaurant, o.work_date, o.work_date);
    end if;
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, b.person_id, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = b.person_id, filled_at = now() where id = o.id;
  update public.borrow_asks set answer = 'yes', answered_by = app.me(), answered_at = now() where id = aid;
  update public.borrow_asks set answer = 'gone', answered_at = now() where open_shift_id = o.id and answer is null;
  perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: yes',
    format('%s comes to %s on %s, %s-%s. The shift is on your rota.', p.full_name, here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Ispomoć: da',
    format('%s dolazi u %s %s, %s-%s. Smena je u tvom rasporedu.', p.full_name, here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/rota');
  perform app.notify(b.person_id, 'shift', 'borrow:' || aid::text, 'Extra shift at ' || here,
    format('You work at %s on %s, %s-%s.', here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Dodatna smena: ' || here,
    format('Radiš u restoranu %s %s, %s-%s.', here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/');
  return 'yes';
end $function$

;
commit;
