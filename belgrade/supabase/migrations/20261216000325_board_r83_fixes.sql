-- Round 83. A no-show can be marked for a day already past: a shift that is over leaves nothing to cover,
-- and on a split day the half without hours is the one marked.
begin;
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
