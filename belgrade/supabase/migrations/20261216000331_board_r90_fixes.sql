-- Round 90. "Fill from the rota" skips a person whose two shifts overlap instead of stopping for the whole restaurant.
begin;
CREATE OR REPLACE FUNCTION public.hours_from_rota(rid uuid, d date)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  if exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d and c.closed_all_day) then
    raise exception 'This day is closed all day. Add only the people who really worked' using errcode = '23514';
  end if;
  -- only shifts that are over, and only people who did not clock that day: the clock speaks for the others
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and s.end_at <= (now() at time zone 'Europe/Belgrade')
    and not exists (select 1 from public.people p where p.id = s.person_id and p.end_date < d)
    -- someone with two shifts at the same time is left out, so the others are filled (round 90)
    and not exists (select 1 from public.shifts t where t.person_id = s.person_id and t.id <> s.id and t.kind = 'work'
                      and t.restaurant_id = s.restaurant_id and t.start_at < s.end_at and t.end_at > s.start_at)
    and not exists (select 1 from public.clock_entries c where c.person_id = s.person_id and c.work_date = d)
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $function$;
commit;
