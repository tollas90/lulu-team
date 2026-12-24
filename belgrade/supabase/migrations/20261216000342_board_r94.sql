-- 342 (24 Dec 2026), board round 94: labour cost by department and its parts only for who sees pay (one salary could be worked out); a
-- manager corrects another manager's sickness; a kitchen procedure draft stays with the corporate chef.
begin;
set local check_function_bodies = off;
CREATE OR REPLACE FUNCTION app.task_holder(t tasks)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when t.restaurant_id is null or t.kind = 'training' or coalesce(t.source_key, '') ~ '^(reward|career):' then t.owner_id
    when not app.away(t.owner_id, app.task_today()) then t.owner_id
    when t.source_key like 'hours:%' and t.dept = 'group'
      then coalesce(app.task_owner('hours', t.restaurant_id, 'group', app.task_today(), array[t.owner_id]), t.owner_id)
    when not t.due_now and t.due_on > app.task_today()
         and not exists (select 1 from public.people p where p.id = t.owner_id and p.end_date < app.task_today()) then t.owner_id
    when t.source_key like 'sopdraft:%' and t.owner_id = app.group_chef_id() then t.owner_id
    when t.source_key like 'sopdraft:%' then coalesce(app.task_gm(t.restaurant_id, app.task_today(), array[t.owner_id]), t.owner_id)   -- only who may publish it
    else coalesce(app.task_boss(t.restaurant_id, app.task_today(), array[t.owner_id] || app.key_not_ids(t.source_key)), t.owner_id) end
$function$;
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
     or not (app.outranks(q.person_id, q.restaurant_id) or (q.kind = 'sick' and app.peer(q.person_id, q.restaurant_id))) then
    if app.peer(q.person_id, q.restaurant_id) then raise exception 'Group HR or an owner corrects a manager''s leave' using errcode = '42501'; end if;
    raise exception 'HR or a manager corrects a recorded absence' using errcode = '42501';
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
end $function$;
CREATE OR REPLACE FUNCTION public.labour_bridge(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; res jsonb;
begin
  if not app.can(rid, 'pay', 1) then raise exception 'You cannot see pay for this restaurant' using errcode = '42501'; end if;
  select jsonb_build_object('hours_pay', round(sum(hourly)), 'salaries', round(sum(salaried)), 'leave_sick_holiday', round(sum(absence)),
                            'cover_credit', round(sum(credit)), 'bonuses', round(sum(bonus)), 'contrib_pct', max(contrib_pct),
                            'contributions', round(sum(hourly + salaried + absence + credit + bonus) * max(contrib_pct) / 100),
                            'agency', round(sum(agency)), 'other', round(sum(other)), 'unconfirmed_hours', sum(unconfirmed_hours),
                            'total', round(sum((hourly + salaried + absence + credit + bonus) * (1 + contrib_pct / 100) + agency + other)))
    into res from app.labour_parts(array[rid], m0, m1);
  return res;
end $function$;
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
  with r as (select id, name, app.can(id, 'pay', 1) or current_setting('app.chef_day', true) = 'on' as pay from public.restaurants where id = any (ids)),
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
  from other o join r on r.id = o.restaurant_id where o.cost <> 0 and r.pay
  order by 2, 5 nulls last, 4;
end $function$;
commit;
