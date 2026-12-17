-- Fresh board, package A (17 Dec): hours and cash that cannot be bent.
-- Owner decision 1: a GM confirms all hours (no automatic approval); a restaurant may ask for a photo at clock-in.
-- A1 hours: clock times only from the clock (insert too); hours changed after the week sign-off clear it and tell the GM;
--    a starter HR has not confirmed cannot clock in or get hours; a week cannot be inserted as locked; the lock names who
--    is still clocked in. close_clock_entry records who closed it and when, and names manager or shift lead.
--    forgot_clock_out: a person who forgot gives the time they left; the hours wait for the manager.
-- A2 cash: Z photo always; card tips never above card payments; a float other than usual needs a witness; the witness
--    worked that day or is a manager; a second person ticks the card slip against the typed terminal total
--    (check_close_slip), and unchecked slips show to the GM and owners (slips_to_check).
-- A3 rota: sickness and leave are recorded as absences, never as rota shifts.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000141'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000141 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A1 -----------------------------------------------------------------------------------------------------------
drop trigger if exists zy_auto_confirm on public.hours;    -- decision 1: no automatic approval

alter table public.restaurants add column if not exists clock_photo boolean not null default false;
alter table public.clock_entries add column if not exists in_photo text;
alter table public.clock_entries add column if not exists closed_by uuid references public.people(id);
alter table public.clock_entries add column if not exists closed_at timestamptz;
alter table public.clock_entries add column if not exists out_told boolean not null default false;

create or replace function public.set_clock_photo(rid uuid, on_off boolean) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.can(rid, 'payroll', 2) then raise exception 'Only the GM or HR can change this' using errcode = '42501'; end if;
  update public.restaurants set clock_photo = coalesce(on_off, false) where id = rid;
  return coalesce(on_off, false);
end $$;
revoke all on function public.set_clock_photo(uuid, boolean) from public, anon;
grant execute on function public.set_clock_photo(uuid, boolean) to authenticated;

do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('clock-photos', 'clock-photos', false, 1048576, array['image/jpeg', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists clock_photos_read on storage.objects';
    execute 'drop policy if exists clock_photos_add on storage.objects';
    execute $p$create policy clock_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'clock-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.try_uuid((storage.foldername(name))[2]) = app.me()
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'hours'::text, 2)))$p$;
    execute $p$create policy clock_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'clock-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.is_member(app.try_uuid((storage.foldername(name))[1]))
                  and app.try_uuid((storage.foldername(name))[2]) = app.me())$p$;
  end if;
end $$;

drop function if exists public.clock(uuid, text, numeric, numeric, numeric);
CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric, photo text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
    if exists (select 1 from public.people p where p.id = pid and p.hr_pending) then
      raise exception 'You cannot clock in yet: group HR has not confirmed you as a new starter. Ask your manager' using errcode = '42501';
    end if;
    why := app.starter_block(pid);
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.clock_night_block(pid, rid);
    if why is not null then
      raise exception 'You cannot clock in now: %', why using errcode = '42501';
    end if;
    if exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved'
                and (now() at time zone 'Europe/Belgrade')::date between q.start_date and q.end_date
                and (q.kind = 'maternity' or (q.kind = 'sick' and (now() at time zone 'Europe/Belgrade')::date > q.start_date))) then
      raise exception 'You are on sick leave or maternity leave today. If you are back, ask a manager (sick leave) or HR (maternity leave) to end it on your page, then clock in' using errcode = '23514';
    end if;
  end if;
  if r.latitude is null and not r.clock_anywhere then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if not r.clock_anywhere and (lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180) then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := case when r.latitude is not null and lat is not null and lng is not null
               then app.distance_m(lat, lng, r.latitude, r.longitude) else 0 end;
  if r.clock_anywhere then null;
  elsif coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  if not r.clock_anywhere and dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
    return jsonb_build_object('status', 'too_far', 'distance_m', round(dist), 'radius_m', r.clock_radius_m);
  end if;
  select * into e from public.clock_entries where person_id = pid and out_at is null order by in_at desc limit 1 for update;
  if act = 'in' then
    if e.id is not null and e.in_at > now() - interval '16 hours' then
      return jsonb_build_object('status', 'already_in', 'in_at', e.in_at);
    end if;
    local_in := now() at time zone r.timezone;
    bd := local_in::date;
    if local_in::time < '06:00' and not exists (
         select 1 from public.shifts s
          where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = local_in::date
            and s.start_at between local_in - interval '3 hours' and local_in + interval '3 hours') then
      bd := bd - 1;
    end if;
    -- fresh board A: a restaurant can ask for a photo at clock-in
    if r.clock_photo and photo is null then
      return jsonb_build_object('status', 'photo_needed');
    end if;
    if photo is not null and (photo not like rid::text || '/' || pid::text || '/%' or not app.storage_has('clock-photos', photo)) then
      raise exception 'That photo was not uploaded. Take it again' using errcode = '23514';
    end if;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m, in_photo)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)), photo);
    -- marked as a no-show but here after all: the absence goes, the clock-out writes the worked hours
    perform set_config('app.clocking', 'on', true);
    update public.hours set no_show = false, confirmed_by = null, confirmed_at = null
     where person_id = pid and restaurant_id = rid and work_date = bd and no_show;
    perform set_config('app.clocking', 'off', true);
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(coalesce(acc, 0))
     where id = e.id;
    local_in := date_trunc('minute', e.in_at at time zone r.timezone);
    local_out := date_trunc('minute', now() at time zone r.timezone);
    if local_out <= local_in then local_out := local_in + interval '1 minute'; end if;
    -- the rota shift this clock-in belongs to (a split shift has two: take the nearest start)
    select s.* into sh from public.shifts s
     where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = e.work_date
       and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
     order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
    -- paid from the rota start (an early clock-in is paid only once a manager approves it), or from a later clock-in
    pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
    pay_out := app.q15(local_out);
    if pay_out <= pay_in then pay_in := least(pay_in, local_in); pay_out := greatest(pay_out, local_out); end if;
    if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
       and not exists (select 1 from public.clock_entries c where c.hours_id = hours.id)
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    brk := coalesce(case when hid is not null then (select break_min from public.hours where id = hid) end, sh.break_min, 0);
    if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
    perform set_config('app.clocking', 'on', true);
    if hid is not null then
      update public.hours set start_at = pay_in, end_at = pay_out, break_min = brk, source = 'clock',
             clock_in = local_in, clock_out = local_out, rota_start = coalesce(sh.start_at, rota_start), early_ok = false,
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
      values (rid, pid, e.work_date, pay_in, pay_out, brk, 'clock', local_in, local_out, sh.start_at)
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock', no_show = false,
             clock_in = excluded.clock_in, clock_out = excluded.clock_out, rota_start = excluded.rota_start
      returning id into hid;
    end if;
    perform set_config('app.clocking', 'off', true);
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $function$;
revoke all on function public.clock(uuid, text, numeric, numeric, numeric, text) from public, anon;
grant execute on function public.clock(uuid, text, numeric, numeric, numeric, text) to authenticated;

-- the clock card also knows about a clock-in left open for more than 16 hours (up to 3 days back), and the photo rule
create or replace function public.clock_status() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'stale', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at <= now() - interval '16 hours' and c.in_at > now() - interval '3 days'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere, 'photo', r.clock_photo) order by r.name)
             from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
$$;

-- "I forgot to clock out": the person says when they left; the hours wait for a manager, who is told
create or replace function public.forgot_clock_out(entry uuid, out_local timestamp) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null or e.person_id is distinct from app.me() then raise exception 'This clock-in is not yours' using errcode = '42501'; end if;
  if e.out_at is not null then raise exception 'You are already clocked out' using errcode = 'P0001'; end if;
  if e.in_at <= now() - interval '3 days' then raise exception 'This clock-in is too old. Ask your manager to close it' using errcode = 'P0001'; end if;
  select * into r from public.restaurants where id = e.restaurant_id;
  local_in := date_trunc('minute', e.in_at at time zone r.timezone);
  local_out := date_trunc('minute', out_local);
  if local_out is null or local_out <= local_in then
    raise exception 'The time you left must be after your clock-in at %', to_char(local_in, 'HH24:MI') using errcode = '22023';
  end if;
  if local_out > local_in + interval '16 hours' then raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023'; end if;
  if local_out > (now() at time zone r.timezone) then raise exception 'The time cannot be in the future' using errcode = '22023'; end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone, closed_by = app.me(), closed_at = now(), out_told = true where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  perform set_config('app.clock_close', 'on', true);
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          format('Forgot to clock out: said they left at %s (told %s)', to_char(local_out, 'HH24:MI'), to_char(now() at time zone r.timezone, 'DD.MM. HH24:MI')))
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, note = excluded.note, confirmed_by = null, confirmed_at = null
  returning id into hid;
  perform set_config('app.clock_close', 'off', true);
  update public.clock_entries set hours_id = hid where id = e.id;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'forgot_out', e.id::text, 'Forgot to clock out',
         format('%s forgot to clock out on %s and says they left at %s. Check the hours.', (select full_name from public.people where id = e.person_id),
                to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI')),
         'Zaboravljena odjava',
         format('%s je zaboravio/la da se odjavi %s i kaže da je otišao/la u %s. Proveri sate.', (select full_name from public.people where id = e.person_id),
                to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI')),
         '#/endofday?d=' || e.work_date
    from public.role_assignments ra
   where ra.restaurant_id = e.restaurant_id and ra.role in ('gm', 'manager')
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> e.person_id
  on conflict do nothing;
  return jsonb_build_object('status', 'out', 'hours_id', hid);
end $$;
revoke all on function public.forgot_clock_out(uuid, timestamp) from public, anon;
grant execute on function public.forgot_clock_out(uuid, timestamp) to authenticated;

CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null then raise exception 'This clock-in is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if not (app.can(e.restaurant_id, 'hours', 2) or app.is_shift_lead(e.restaurant_id) or app.is_group_hr()) then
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
  if local_out > local_in + interval '16 hours' and app.law('max16') then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone, closed_by = app.me(), closed_at = now() where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  perform set_config('app.clock_close', 'on', true);
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          format('Clocked out afterwards by %s (%s), %s', coalesce((select full_name from public.people where id = app.me()), 'a manager'),
                 case when app.can(e.restaurant_id, 'hours', 2) or app.is_group_hr() then 'manager' else 'shift lead' end,
                 to_char(now() at time zone r.timezone, 'DD.MM. HH24:MI')))
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  perform set_config('app.clock_close', 'off', true);
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $function$;
CREATE OR REPLACE FUNCTION app.guard_hours()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- the stored hour figures are being worked out again (holiday or rule change): nothing else changes
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on'
     and to_jsonb(new) - '{calc_hours,calc_night,calc_holiday}'::text[] = to_jsonb(old) - '{calc_hours,calc_night,calc_holiday}'::text[] then
    return new;
  end if;
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  -- fresh board A: clock times come only from the clock; a person HR has not confirmed gets no hours
  if tg_op = 'INSERT' and (new.clock_in is not null or new.clock_out is not null or new.source = 'clock')
     and current_setting('app.clocking', true) is distinct from 'on' and current_setting('app.clock_close', true) is distinct from 'on' then
    raise exception 'Clock times are written only by the clock. Add the hours without clock times' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' and not coalesce(new.no_show, false)
     and exists (select 1 from public.people p where p.id = new.person_id and p.hr_pending) then
    raise exception '% is waiting for group HR to confirm them as a new starter. Hours can be added once HR confirms',
      (select full_name from public.people where id = new.person_id) using errcode = '42501';
  end if;
  if app.week_locked(new.restaurant_id, new.work_date)
     or (tg_op = 'UPDATE' and app.week_locked(old.restaurant_id, old.work_date)) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  -- no hours on a day of approved leave, nor on a sick day after the first (the day they went home sick)
  if not coalesce(new.no_show, false)
     and (current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on')
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and new.work_date between rq.start_date and rq.end_date
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity')
                        or (rq.kind = 'sick' and new.work_date > rq.start_date))) then
    -- the clock finishes a shift that was started: the hours are kept and the managers shorten the absence
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'worked_on_leave', new.person_id || ':' || new.work_date, 'Worked on a day of leave',
           format('%s worked on %s, a day of approved leave or sickness. Open their page: take the worked days out of a leave, or end a sickness if they are back.',
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Rad na dan odsustva',
           format('%s je radio/la %s, na dan odobrenog odsustva ili bolovanja. Otvorite njegovu/njenu stranu: izuzmite radne dane iz odsustva, ili završite bolovanje ako se vratio/la.',
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/person?id=' || new.person_id
      from public.role_assignments ra
     where ((ra.restaurant_id = app.home_on(new.person_id, new.work_date) and ra.role = 'gm')
            or (ra.restaurant_id is null and ra.role::text = 'group_hr'))
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> new.person_id
    on conflict do nothing;
  elsif not coalesce(new.no_show, false)
     and (tg_op = 'INSERT' or row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show))
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and new.work_date between rq.start_date and rq.end_date
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave')
                        or ((tg_op = 'INSERT' or coalesce(old.no_show, false) or not app.hours_within(old, new))
                            and (rq.kind = 'maternity' or (rq.kind = 'sick' and new.work_date > rq.start_date))))) then
    raise exception '% is on approved leave or sickness for this person. Shorten or cancel the absence first', to_char(new.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- clock times are written only by the clock itself
  if tg_op = 'UPDATE' and row(new.clock_in, new.clock_out, new.rota_start) is distinct from row(old.clock_in, old.clock_out, old.rota_start)
     and current_setting('app.clocking', true) is distinct from 'on' then
    raise exception 'Clock times cannot be changed' using errcode = '42501';
  end if;
  -- an early start is paid only when a manager ranked above the person approves it
  if new.early_ok and (tg_op = 'INSERT' or not old.early_ok) and current_setting('app.clocking', true) is distinct from 'on'
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
  end if;
  -- fresh board A: changing hours after the week was signed off clears the sign-off and tells the GM
  if tg_op = 'UPDATE' and old.week_approved_by is not null
     and row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show)
     and new.week_approved_by is not distinct from old.week_approved_by then
    new.week_approved_by := null; new.week_approved_at := null;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'hours_changed', new.id::text || ':' || extract(epoch from now())::bigint,
           'Hours changed after sign-off',
           format('%s changed the hours of %s on %s after the week was signed off. Check and sign off again.',
                  coalesce((select full_name from public.people where id = app.me()), 'Someone'),
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Sati promenjeni posle odobrenja',
           format('%s je promenio/la sate za %s, %s, posle odobrenja nedelje. Proveri i odobri ponovo.',
                  coalesce((select full_name from public.people where id = app.me()), 'Neko'),
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/endofday?d=' || new.work_date
      from public.role_assignments ra
     where ra.restaurant_id = new.restaurant_id and ra.role = 'gm'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
    on conflict do nothing;
  end if;
  -- Your own confirmed hours changed by you (clocking out late): back to "to check", never self-confirmed.
  if tg_op = 'UPDATE' and new.person_id = app.me() and old.confirmed_by is not null
     and new.confirmed_by is not distinct from old.confirmed_by
     and row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min) then
    new.confirmed_by := null; new.confirmed_at := null;
    new.week_approved_by := null; new.week_approved_at := null;
    return new;
  end if;
  if new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null or new.confirmed_by <> old.confirmed_by
                                        or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min)) then
    if new.person_id = app.me() then
      raise exception 'Someone else must confirm your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_rota_weeks()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status = 'locked' then raise exception 'A locked week cannot be deleted' using errcode = '42501'; end if;
    if old.status = 'published' and old.week_start <= today then
      raise exception 'This week has started. Change the shifts instead' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' and new.status = 'locked' then
    raise exception 'A new week starts as a draft. Lock it once all its hours are confirmed' using errcode = '23514';
  end if;
  if old.status = 'locked' and new.status <> 'locked' then
    if not (app.is_group_hr()
            or (app.my_rank(old.restaurant_id) >= app.role_rank('gm') and today <= app.reopen_deadline(old.restaurant_id, old.week_start))) then
      raise exception 'Payroll for this week has been cut off (%). Group HR can reopen it with a reason',
        to_char(app.reopen_deadline(old.restaurant_id, old.week_start), 'DD.MM.YYYY') using errcode = '42501';
    end if;
    if coalesce(trim(new.reopen_reason), '') = '' or new.reopen_reason is not distinct from old.reopen_reason then
      raise exception 'Give a reason to reopen the week' using errcode = '23514';
    end if;
    new.reopened_by := app.me();
    new.reopened_at := now();
  elsif old.status = 'locked' and row(new.week_start, new.restaurant_id) is distinct from row(old.week_start, old.restaurant_id) then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.status = 'published' and new.status = 'draft' and old.week_start <= today then
    raise exception 'This week has started, so it stays published. Change the shifts instead' using errcode = '42501';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now(); new.published_by := app.me();
  end if;
  if new.status = 'locked' and (tg_op = 'INSERT' or old.status <> 'locked') then
    if new.week_start + 6 >= today then
      raise exception 'A week can be locked once it has ended' using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.restaurant_id = new.restaurant_id and h.confirmed_by is null and not coalesce(h.no_show, false)
                 and h.work_date between new.week_start and new.week_start + 6) then
      raise exception 'Confirm all hours in this week first: % still to confirm',
        (select count(*) from public.hours h where h.restaurant_id = new.restaurant_id and h.confirmed_by is null and not coalesce(h.no_show, false)
           and h.work_date between new.week_start and new.week_start + 6) using errcode = '23514';
    end if;
    if exists (select 1 from public.clock_entries c where c.restaurant_id = new.restaurant_id and c.out_at is null
                 and c.work_date between new.week_start and new.week_start + 6) then
      raise exception '% is still clocked in since %. Clock them out on End of day of that day first',
        (select p.full_name from public.clock_entries c join public.people p on p.id = c.person_id
          where c.restaurant_id = new.restaurant_id and c.out_at is null and c.work_date between new.week_start and new.week_start + 6
          order by c.in_at limit 1),
        (select to_char(c.work_date, 'DD.MM.YYYY') from public.clock_entries c
          where c.restaurant_id = new.restaurant_id and c.out_at is null and c.work_date between new.week_start and new.week_start + 6
          order by c.in_at limit 1) using errcode = '23514';
    end if;
    new.locked_by := app.me();
    new.locked_at := now();
  end if;
  return new;
end $function$;
drop trigger if exists guard_rota_weeks on public.rota_weeks;
create trigger guard_rota_weeks before insert or delete or update on public.rota_weeks
  for each row execute function app.guard_rota_weeks();

-- A2 -----------------------------------------------------------------------------------------------------------
alter table public.daily_closes add column if not exists slip_checked_by uuid references public.people(id);
alter table public.daily_closes add column if not exists slip_checked_at timestamptz;
alter table public.daily_closes add column if not exists slip_ok boolean;
alter table public.daily_closes add column if not exists slip_note text;

CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note'];
  gap numeric;
begin
  -- an empty float means the usual float
  if new.float_amount is null then
    select r.standard_float into new.float_amount from public.restaurants r where r.id = new.restaurant_id;
  end if;
  if new.terminals is not null and jsonb_typeof(new.terminals) = 'array' and jsonb_array_length(new.terminals) > 0 then
    for t in select * from jsonb_array_elements(new.terminals) loop
      if coalesce(trim(t ->> 'name'), '') = '' or (t ->> 'amount') is null or (t ->> 'amount')::numeric < 0 then
        raise exception 'Each card terminal needs a name and an amount of 0 or more' using errcode = '23514';
      end if;
      tot := tot + (t ->> 'amount')::numeric;
    end loop;
    new.card_terminal := tot;
  elsif new.terminals is not null and jsonb_typeof(new.terminals) <> 'array' then
    raise exception 'Card terminals must be a list' using errcode = '23514';
  end if;
  -- a cash difference above the tolerance needs a reason and a witness who is not the closer
  diff := (new.cash_counted - new.float_amount) - ((new.cash_expected - new.paid_outs) - new.tips_paid_cash);
  select coalesce(cash_tolerance, 300) into tol from public.group_settings limit 1;
  if abs(coalesce(diff, 0)) > coalesce(tol, 300)
     and (coalesce(trim(new.diff_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The cash is % RSD out. Above % RSD it needs a reason and a witness who is not the closer', round(diff), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  if auth.uid() is null then return new; end if;
  -- the card slip check is written only by check_close_slip, never by the closer's own save
  if current_setting('app.slip_check', true) is distinct from 'on'
     and ((tg_op = 'INSERT' and (new.slip_checked_by is not null or new.slip_checked_at is not null or new.slip_ok is not null or new.slip_note is not null))
          or (tg_op = 'UPDATE' and row(new.slip_checked_by, new.slip_checked_at, new.slip_ok, new.slip_note)
                                   is distinct from row(old.slip_checked_by, old.slip_checked_at, old.slip_ok, old.slip_note))) then
    raise exception 'The card slip is checked by a second person with "Slip checked"' using errcode = '42501';
  end if;
  if current_setting('app.slip_check', true) = 'on' then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  if app.week_locked(new.restaurant_id, new.business_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.business_date, 'DD.MM.YYYY')
      using errcode = '42501';
  end if;
  -- the witness must work here when named; a witness who leaves later does not freeze the close
  if new.witness_id is not null and (tg_op = 'INSERT' or new.witness_id is distinct from old.witness_id)
     and not app.works_now(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  -- fresh board A: the witness was at work that day (clocked in or hours), or is a manager
  if new.witness_id is not null and (tg_op = 'INSERT' or new.witness_id is distinct from old.witness_id)
     and app.person_rank(new.witness_id) < app.role_rank('manager')
     and not exists (select 1 from public.clock_entries c where c.person_id = new.witness_id and c.restaurant_id = new.restaurant_id and c.work_date = new.business_date)
     and not exists (select 1 from public.hours h where h.person_id = new.witness_id and h.restaurant_id = new.restaurant_id and h.work_date = new.business_date and not coalesce(h.no_show, false)) then
    raise exception 'The witness must have worked that day, or be a manager' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if new.void_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Voids and comps over % RSD need a second person to approve them, not the closer', lim using errcode = '23514';
    end if;
    if not app.works_now(new.void_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
  -- photos are files this restaurant uploaded
  if new.report_file is not null and (tg_op = 'INSERT' or new.report_file is distinct from old.report_file)
     and (new.report_file not like new.restaurant_id::text || '/%'
          or not app.storage_has('z-reports', new.report_file)) then
    raise exception 'That Z report photo was not uploaded for this restaurant. Take the photo again' using errcode = '23514';
  end if;
  if new.terminal_file is not null and (tg_op = 'INSERT' or new.terminal_file is distinct from old.terminal_file)
     and (new.terminal_file not like new.restaurant_id::text || '/%'
          or not app.storage_has('z-reports', new.terminal_file)) then
    raise exception 'That card slip photo was not uploaded for this restaurant. Take the photo again' using errcode = '23514';
  end if;
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and coalesce(trim(new.float_reason), '') = ''
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount) then
    raise exception 'The float is not the usual % RSD. Give a reason', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  -- fresh board A: a float other than the usual one also needs a witness, like a cash difference
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount)
     and (new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The float is not the usual % RSD. It needs a witness who is not the closer', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if not app.works_now(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if new.report_file is null and coalesce(new.net_sales, 0) > 0
     and (tg_op = 'INSERT' or old.report_file is not null) then
    raise exception 'Add a photo of the Z report' using errcode = '23514';
  end if;
  if coalesce(new.card_tips, 0) > coalesce(new.card_payments, 0)
     and (tg_op = 'INSERT' or row(new.card_tips, new.card_payments) is distinct from row(old.card_tips, old.card_payments)) then
    raise exception 'Card tips can''t be more than the card payments' using errcode = '23514';
  end if;
  -- panel round 1: payments that do not add up to the Z sales need a reason and a witness
  gap := new.net_sales - (new.cash_expected + new.card_payments + new.other_payments);
  if abs(gap) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.net_sales, new.cash_expected, new.card_payments, new.other_payments, new.pay_gap_reason, new.witness_id)
                              is distinct from row(old.net_sales, old.cash_expected, old.card_payments, old.other_payments, old.pay_gap_reason, old.witness_id))
     and (coalesce(trim(new.pay_gap_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'Payments and sales are % RSD apart. Above % RSD it needs a reason and a witness who is not the closer', round(abs(gap)), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  -- other payments (transfer, voucher, invoice) say what they are; above the tolerance a witness confirms them
  if new.other_payments > 0
     and (tg_op = 'INSERT' or row(new.other_payments, new.other_payments_note, new.witness_id)
                              is distinct from row(old.other_payments, old.other_payments_note, old.witness_id)) then
    if coalesce(trim(new.other_payments_note), '') = '' then
      raise exception 'Say what the other payments are (transfer, voucher or invoice) and the reference' using errcode = '23514';
    end if;
    if new.other_payments > coalesce(tol, 300) and (new.witness_id is null or new.witness_id = new.closed_by) then
      raise exception 'Other payments above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
    end if;
  end if;
  -- card payments are checked against the terminal batch
  if new.card_payments > 0 and new.terminal_file is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.terminal_file) is distinct from row(old.card_payments, old.card_terminal, old.terminal_file)) then
    raise exception 'Add a photo of the card terminal''s end-of-day slip' using errcode = '23514';
  end if;
  if new.card_payments > 0 and new.card_terminal is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal) is distinct from row(old.card_payments, old.card_terminal)) then
    raise exception 'Enter the card terminal total: card payments are checked against it' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- a reason or witness, once given, cannot be taken away
    if (coalesce(trim(old.diff_reason), '') <> '' and coalesce(trim(new.diff_reason), '') = '')
       or (coalesce(trim(old.pay_gap_reason), '') <> '' and coalesce(trim(new.pay_gap_reason), '') = '')
       or (old.witness_id is not null and new.witness_id is null) then
      raise exception 'A cash reason or witness cannot be removed once saved' using errcode = '23514';
    end if;
    -- a photo added later is free; replacing one already saved counts as a change
    if old.report_file is not null then skip := array_remove(skip, 'report_file'); end if;
    if old.terminal_file is not null then skip := array_remove(skip, 'terminal_file'); end if;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_now(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
  end if;
  return new;
end $function$;

-- A second person (manager or the witness, never the closer) compares the slip photo with the typed terminal total.
create or replace function public.check_close_slip(cid uuid, ok boolean, note_text text default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record;
begin
  select * into c from public.daily_closes where id = cid for update;
  if c.id is null then raise exception 'This close is no longer there' using errcode = 'P0002'; end if;
  if c.closed_by = app.me() then raise exception 'Someone other than the closer checks the slip' using errcode = '42501'; end if;
  if not (app.can(c.restaurant_id, 'end_of_day', 2) and app.my_rank(c.restaurant_id) >= app.role_rank('manager'))
     and c.witness_id is distinct from app.me() and not app.is_owner() then
    raise exception 'A manager of this restaurant or the witness checks the slip' using errcode = '42501';
  end if;
  if not coalesce(ok, false) and coalesce(trim(note_text), '') = '' then
    raise exception 'Say what does not match' using errcode = '23514';
  end if;
  perform set_config('app.slip_check', 'on', true);
  update public.daily_closes set slip_checked_by = app.me(), slip_checked_at = now(), slip_ok = coalesce(ok, false),
         slip_note = nullif(trim(note_text), '') where id = cid;
  perform set_config('app.slip_check', 'off', true);
  if not coalesce(ok, false) then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'slip_mismatch', cid::text, 'Card slip does not match',
           format('%s, %s: the card slip does not match the typed terminal total. %s', (select name from public.restaurants where id = c.restaurant_id),
                  to_char(c.business_date, 'DD.MM.YYYY'), trim(note_text)),
           'Slip kartica se ne slaže',
           format('%s, %s: slip kartica se ne slaže sa unetim zbirom terminala. %s', (select name from public.restaurants where id = c.restaurant_id),
                  to_char(c.business_date, 'DD.MM.YYYY'), trim(note_text)),
           '#/endofday?r=' || c.restaurant_id || '&d=' || c.business_date
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text in ('owner', 'ceo')
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
    on conflict do nothing;
  end if;
  return jsonb_build_object('ok', coalesce(ok, false));
end $$;
revoke all on function public.check_close_slip(uuid, boolean, text) from public, anon;
grant execute on function public.check_close_slip(uuid, boolean, text) to authenticated;

-- Closes with card payments whose slip nobody has checked yet (from today on; older demo days are left out).
create or replace function public.slips_to_check() returns table (id uuid, restaurant_id uuid, restaurant text, business_date date,
  card_payments numeric, card_terminal numeric, terminal_file text, closed_by uuid, closer text, can_check boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.id, c.restaurant_id, r.name, c.business_date, c.card_payments, c.card_terminal, c.terminal_file, c.closed_by, p.full_name,
         c.closed_by is distinct from app.me()
         and ((app.can(c.restaurant_id, 'end_of_day', 2) and app.my_rank(c.restaurant_id) >= app.role_rank('manager'))
              or c.witness_id = app.me() or app.is_owner())
    from public.daily_closes c join public.restaurants r on r.id = c.restaurant_id
    left join public.people p on p.id = c.closed_by
   where c.card_payments > 0 and c.slip_checked_at is null and c.business_date >= date '2026-12-17'
     and c.business_date < (now() at time zone 'Europe/Belgrade')::date
     and (app.can(c.restaurant_id, 'end_of_day', 2) or app.can(c.restaurant_id, 'control_centre', 1) or app.is_owner())
   order by c.business_date, r.name
$$;
revoke all on function public.slips_to_check() from public, anon;
grant execute on function public.slips_to_check() to authenticated;

-- A3 -----------------------------------------------------------------------------------------------------------
create or replace function app.guard_shift_absence() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if new.kind in ('sick', 'annual_leave') and (tg_op = 'INSERT' or new.kind is distinct from old.kind) then
    raise exception 'Record sickness or leave as an absence (Requests), not on the rota: only then is it paid and counted' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_shift_absence on public.shifts;
create trigger guard_shift_absence before insert or update of kind on public.shifts
  for each row execute function app.guard_shift_absence();

create or replace function public.app_min_version() returns int language sql immutable as $$ select 57 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
