-- Round 85. On a day marked "closed all day" nobody is late, missing or a no-show. Payroll still names the days, so HR can decide on pay.
begin;
CREATE OR REPLACE FUNCTION public.hours_missing(p_rids uuid[], p_from date, p_to date)
 RETURNS TABLE(restaurant_id uuid, person_id uuid, full_name text, work_date date, start_at timestamp without time zone, end_at timestamp without time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select m.* from app.missing_hours((select coalesce(array_agg(r.id), '{}') from public.restaurants r where r.id = any (p_rids) and app.can(r.id, 'hours', 1)),
                                    null, greatest(p_from, p_to - 62), p_to) m
   where not exists (select 1 from public.rota_weeks w where w.restaurant_id = m.restaurant_id and w.status = 'locked' and m.work_date between w.week_start and w.week_start + 6)
     and not exists (select 1 from public.daily_closes c where c.restaurant_id = m.restaurant_id and c.business_date = m.work_date and c.closed_all_day)
   order by m.work_date, m.full_name, m.start_at
$function$;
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
       and not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d and c.closed_all_day)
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
  if exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = day and c.closed_all_day) then
    raise exception 'The restaurant was closed all day, so nobody missed a shift' using errcode = '23514';
  end if;
  clocked := exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid);
  -- round 57: a split day has two shifts. The one they missed is the one with no clock-in on it; after a first half worked, only once it has started
  select * into sh from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = day and s.kind = 'work'
     and (not clocked or (s.start_at <= here_ and not exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid
            and (c.in_at at time zone 'Europe/Belgrade') < s.end_at and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))))
   order by (here_ between s.start_at and s.end_at) desc,
            exists (select 1 from public.hours h where h.person_id = pid and h.work_date = day and h.start_at = s.start_at), s.start_at limit 1;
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
  -- round 83: a shift that is over needs nobody to cover it
  if sh.end_at > here_ and not exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.work_date = day and o.from_person = pid
                   and o.start_at = sh.start_at and o.filled_by is null) then
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    values (rid, sh.department_id, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), sh.job_title, pid, 'no_show');
  end if;
  return hid;
end $function$;
commit;
