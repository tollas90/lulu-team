-- UX package 1, "never stuck": a manager can close a clock entry someone forgot to close,
-- so a past day with "still clocked in" can always be finished.
-- The hours row it makes is unconfirmed: the manager confirms it in End of day as usual.

create or replace function public.close_clock_entry(entry uuid, out_local timestamp)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null then raise exception 'This clock-in is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if not app.can(e.restaurant_id, 'hours', 2) then
    raise exception 'Only a manager of this restaurant can clock someone out' using errcode = '42501';
  end if;
  if e.person_id = app.me() then
    raise exception 'Another manager closes your own clock-in' using errcode = '42501';
  end if;
  if e.out_at is not null then raise exception 'This person is already clocked out' using errcode = 'P0001'; end if;
  select * into r from public.restaurants where id = e.restaurant_id;
  local_in := date_trunc('minute', e.in_at at time zone r.timezone);
  local_out := date_trunc('minute', out_local);
  if local_out is null or local_out <= local_in then
    raise exception 'The clock-out time must be after the clock-in at %', to_char(local_in, 'HH24:MI') using errcode = '22023';
  end if;
  if local_out > local_in + interval '16 hours' then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          'Clocked out by a manager')
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $$;
revoke all on function public.close_clock_entry(uuid, timestamp) from public, anon;
grant execute on function public.close_clock_entry(uuid, timestamp) to authenticated;

-- UX package 3: a notification opens the page it is about (rota published opens that week's team rota),
-- and the Serbian wording uses "ti" (decision 7).
create or replace function app.notify_rota() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid; rname text;
begin
  if auth.uid() is null or new.status <> 'published' or (tg_op = 'UPDATE' and old.status <> 'draft') then return new; end if;
  select name into rname from public.restaurants where id = new.restaurant_id;
  for pid in select distinct s.person_id from public.shifts s
              where s.restaurant_id = new.restaurant_id and s.kind = 'work' and s.work_date between new.week_start and new.week_start + 6 loop
    perform app.notify(pid, 'rota', new.restaurant_id::text || new.week_start::text,
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM.')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/team?w=' || new.week_start::text);
  end loop;
  return new;
end $$;

create or replace function app.notify_shift() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid; txt_en text; txt_sr text; d date;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not exists (select 1 from public.rota_weeks w
                    where w.restaurant_id = case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end
                      and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft') then
      continue;
    end if;
    select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI'), ', ' order by x.start_at) into txt_en
      from public.shifts x where x.person_id = pid and x.kind = 'work' and x.work_date = d;
    txt_sr := txt_en;
    perform app.notify(pid, 'shift', d::text,
      'Shift changed: ' || app.day_en(d),
      case when txt_en is null then format('You no longer have a shift on %s.', app.day_en(d))
           else format('Your shift on %s is now %s.', app.day_en(d), txt_en) end,
      'Promena smene: ' || app.day_sr(d),
      case when txt_sr is null then format('Više nemaš smenu %s.', app.day_sr(d))
           else format('Tvoja smena %s je sada %s.', app.day_sr(d), txt_sr) end,
      '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text);
  end loop;
  return null;
end $$;

create or replace function app.notify_request() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare who text; k_en text; k_sr text;
begin
  if auth.uid() is null then return null; end if;
  k_en := case new.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'swap' then 'swap'
                        when 'sick' then 'sick leave' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                        when 'maternity' then 'maternity leave' else new.kind end;
  k_sr := case new.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'swap' then 'zamena'
                        when 'sick' then 'bolovanje' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo'
                        when 'maternity' then 'porodiljsko' else new.kind end;
  if tg_op = 'INSERT' and new.kind = 'swap' and new.status = 'pending' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap', new.id::text,
      'Swap asked', format('%s asks you to take their shift on %s.', who, app.day_en(new.start_date)),
      'Zahtev za zamenu', format('%s te moli da preuzmeš smenu %s.', who, app.day_sr(new.start_date)), '#/');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform app.notify(new.person_id, 'request', new.id::text,
      case when new.status = 'approved' then 'Request approved' else 'Request declined' end,
      format('Your %s from %s was %s%s.', k_en, app.day_en(new.start_date), new.status,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      case when new.status = 'approved' then 'Zahtev odobren' else 'Zahtev odbijen' end,
      format('Tvoj zahtev (%s) od %s je %s%s.', k_sr, app.day_sr(new.start_date),
             case when new.status = 'approved' then 'odobren' else 'odbijen' end,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      '#/leave');
  end if;
  return null;
end $$;
