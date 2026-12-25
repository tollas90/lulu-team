-- Round 119: (1) sickness recorded while someone is still clocked in keeps the shift's start and break; (2) closed days with
-- nobody on the rota are named in Payroll for people paid by the hour; (3) a new starter who worked here before is recognised and connected.

create or replace function app.freed_shift(pid uuid, rid uuid, d date, local_in timestamp)
 returns table(id uuid, start_at timestamp, end_at timestamp, break_min int)
 language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  -- the shift this person had that day, taken off the rota by an absence recorded while they were at work
  select o.id, o.start_at, o.end_at, o.break_min from public.open_shifts o
   where o.from_person = pid and o.restaurant_id = rid and o.work_date = d and o.reason in ('sick', 'leave', 'day off', 'no_show')
     and o.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (o.start_at - local_in))) limit 1
$function$;
revoke all on function app.freed_shift(uuid, uuid, date, timestamp) from public, anon, authenticated;

create or replace function app.closed_norota(rid uuid, m0 date, m1 date)
 returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $function$
  -- closed all day, not on the rota, paid by the hour: nothing is paid. Only the days missing from the contract week count,
  -- so a restaurant that never opens on Mondays is not named for a person with a full week.
  with shut as (select c.business_date as day from public.daily_closes c where c.restaurant_id = rid and c.closed_all_day and c.business_date between m0 and m1),
  pd as (
    select p.id, p.full_name, s.day, date_trunc('week', s.day)::date as wk, cardinality(coalesce(app.wd_on(p.id, s.day, p.work_days), '{1,2,3,4,5}'::smallint[])) as cw
      from shut s join public.people p on p.id in (select app.homed_in(array[rid], m0, m1))
     where app.home_on(p.id, s.day) = rid and (p.start_date is null or p.start_date <= s.day) and (p.end_date is null or p.end_date >= s.day)
       and app.closed_paid(p.id, s.day)
       and not exists (select 1 from public.shifts x where x.person_id = p.id and x.work_date = s.day and x.kind = 'work')
       and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = s.day)
       and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and s.day between q.start_date and q.end_date)),
  wk as (select id, full_name, wk, max(cw) as cw, count(*)::int as shut_days, min(day) as a, max(day) as b from pd group by 1, 2, 3),
  gap as (
    select wk.*, least(wk.shut_days, wk.cw - (select count(*)::int from generate_series(wk.wk, wk.wk + 6, interval '1 day') g(d)
        where exists (select 1 from public.shifts x where x.person_id = wk.id and x.work_date = g.d::date and x.kind = 'work')
           or exists (select 1 from public.hours h where h.person_id = wk.id and h.work_date = g.d::date)
           or exists (select 1 from public.requests q where q.person_id = wk.id and q.status = 'approved' and q.kind <> 'swap' and g.d::date between q.start_date and q.end_date)
           or exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = rid and ph.day = g.d::date and extract(isodow from g.d) between 1 and 5)
           or exists (select 1 from public.people p where p.id = wk.id and (g.d::date < p.start_date or g.d::date > p.end_date)))) as n
      from wk)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.id, 'name', y.full_name, 'days', y.n, 'from', y.a, 'to', y.b) order by y.full_name), '[]'::jsonb)
    from (select id, full_name, sum(n)::int as n, min(a) as a, max(b) as b from gap where n > 0 group by 1, 2) y
$function$;
revoke all on function app.closed_norota(uuid, date, date) from public, anon, authenticated;

create or replace function public.worked_before(pids uuid[])
 returns table(person_id uuid, old_id uuid, restaurant text, start_date date, end_date date)
 language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $function$
declare hr boolean := app.is_group_hr() or app.is_owner();
begin
  -- a manager only learns that there is an old record; which one is for Group HR and the owners
  return query
  select distinct on (n.id) n.id, case when hr then o.id end, case when hr then r.name end, case when hr then coalesce(o.service_from, o.start_date) end, case when hr then o.end_date end
    from public.people n
    join public.people o on o.id <> n.id and o.end_date < n.start_date and app.norm_name(o.full_name) = app.norm_name(n.full_name) and o.date_of_birth = n.date_of_birth
    join public.restaurants r on r.id = o.restaurant_id
   where n.id = any (pids) and n.previous_id is null and not n.is_system
     and (hr or app.can(n.restaurant_id, 'hr_records', 1))
     and not exists (select 1 from public.people z where z.previous_id = o.id)
   order by n.id, o.end_date desc;
end $function$;
revoke all on function public.worked_before(uuid[]) from public, anon;
grant execute on function public.worked_before(uuid[]) to authenticated;

create or replace function public.connect_old_record(pid uuid, p_old uuid)
 returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare o public.people; n public.people; svc date;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR connects two records' using errcode = '42501'; end if;
  if pid = app.me() then raise exception 'Someone else does this for your own record' using errcode = '42501'; end if;
  perform 1 from public.people where id in (pid, p_old) order by id for update;
  select * into n from public.people where id = pid; select * into o from public.people where id = p_old;
  if not exists (select 1 from public.worked_before(array[pid]) w where w.old_id = p_old) then
    raise exception 'These two records do not belong together: the name and the date of birth must be the same, and the old one must have ended' using errcode = '23514';
  end if;
  -- the same rules as a new start (public.rehire_person)
  svc := case when o.agency or n.agency then null else n.start_date - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = p_old;
  update public.people set previous_id = p_old, service_from = case when svc < n.start_date then svc end,
         email = coalesce(n.email, o.email), user_id = coalesce(n.user_id, o.user_id), phone = coalesce(n.phone, o.phone), photo_path = coalesce(n.photo_path, o.photo_path),
         gender = coalesce(n.gender, o.gender), child_born = coalesce(n.child_born, o.child_born), single_parent = coalesce(n.single_parent, false) or coalesce(o.single_parent, false),
         no_nights_until = coalesce(n.no_nights_until, case when o.no_nights_until >= n.start_date then o.no_nights_until end),
         docs_locked = n.docs_locked or o.docs_locked
   where id = pid;
  -- the PIN they know goes with them, unless the new record has its own (an ended record cannot sign in)
  update public.staff_pins sp set person_id = pid, failed = 0, locked_until = null, lock_count = 0, set_by = case when sp.set_by = p_old then pid else sp.set_by end
   where sp.person_id = p_old and not exists (select 1 from public.staff_pins x where x.person_id = pid);
  update app.doc_codes c set person_id = pid where c.person_id = p_old and not exists (select 1 from app.doc_codes x where x.person_id = pid);
  insert into public.person_checks (person_id, item, done_on, expires_on, note, set_by)
  select pid, c.item, c.done_on, c.expires_on, c.note, c.set_by from public.person_checks c
   where c.person_id = p_old and (c.item in ('health_check', 'hygiene_minimum', 'work_permit', 'medical_fitness')
                                    or (c.item = 'safety_training' and n.employer_id is not distinct from o.employer_id))
  on conflict do nothing;
  update public.hr_documents set person_id = pid where person_id = p_old;
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = p_old and (valid_until is null or valid_until > o.end_date);
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'NEW START', jsonb_build_object('previous', p_old, 'start', n.start_date, 'service_from', svc));
end $function$;
revoke all on function public.connect_old_record(uuid, uuid) from public, anon;
grant execute on function public.connect_old_record(uuid, uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric, photo text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int; cb record;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or (not app.is_member(rid) and not (act = 'out' and exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.out_at is null))) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
    if exists (select 1 from public.people p where p.id = pid and p.hr_pending) then
      raise exception 'You cannot clock in yet: group HR has not confirmed you as a new starter. Ask your manager to get group HR or an owner to press Done for you' using errcode = '42501';
    end if;
    why := app.starter_block(pid);
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.contract_block(pid, app.business_day());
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
    if r.clock_photo and app.home_on(pid, bd) is distinct from rid
       and not exists (select 1 from public.photo_notices n where n.person_id = pid and n.restaurant_id = rid) then
      raise exception 'Read the clock-in photo notice of this restaurant first' using errcode = '23514';
    end if;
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
       and (s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours' or (s.start_at <= local_in and s.end_at > local_in
            and exists (select 1 from public.hours x where x.person_id = s.person_id and x.work_date = s.work_date and x.rota_start = s.start_at and x.clock_in is not null and not coalesce(x.no_show, false))))
     order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
    if sh.id is null then select * into sh from app.freed_shift(pid, rid, e.work_date, local_in); end if;
    -- paid from the rota start (an early clock-in is paid only once a manager approves it), or from a later clock-in
    pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
    pay_out := app.q15(local_out);
    if pay_out <= pay_in then pay_in := least(pay_in, local_in); pay_out := greatest(pay_out, local_out); end if;
    if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
    select * into cb from app.clocked_before(pid, e.work_date, local_in, pay_in);
    if cb.until >= pay_out then
      update public.clock_entries set hours_id = cb.hid where id = e.id;
      return jsonb_build_object('status', 'out', 'at', now(), 'hours', cb.paid);
    end if;
    pay_in := coalesce(cb.until, pay_in);
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
       and not exists (select 1 from public.clock_entries c where c.hours_id = hours.id)
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    brk := coalesce(case when hid is not null then (select break_min from public.hours where id = hid) end, sh.break_min, 0);
    perform set_config('app.clocking', 'on', true);
    if sh.id is not null then brk := app.break_left(pid, e.work_date, sh.start_at, brk, pay_in, hid); end if;
    if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
    if hid is not null then
      update public.hours set start_at = pay_in, end_at = pay_out, break_min = brk, source = 'clock',
             clock_in = local_in, clock_out = local_out, rota_start = coalesce(sh.start_at, rota_start), early_ok = false,
             hand_made = false, edited_by = null, editors = '{}',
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

CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int; cb record;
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
  if local_out > local_in + interval '16 hours' and app.law('max16', e.restaurant_id) then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone, closed_by = app.me(), closed_at = now() where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and (s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours' or (s.start_at <= local_in and s.end_at > local_in
            and exists (select 1 from public.hours x where x.person_id = s.person_id and x.work_date = s.work_date and x.rota_start = s.start_at and x.clock_in is not null and not coalesce(x.no_show, false))))
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  if sh.id is null then select * into sh from app.freed_shift(e.person_id, e.restaurant_id, e.work_date, local_in); end if;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  select * into cb from app.clocked_before(e.person_id, e.work_date, local_in, pay_in);
  if cb.until >= pay_out then
    update public.clock_entries set hours_id = cb.hid where id = e.id;
    return jsonb_build_object('status', 'out', 'hours_id', cb.hid, 'hours', cb.paid);
  end if;
  pay_in := coalesce(cb.until, pay_in);
  brk := coalesce(sh.break_min, 0);
  perform set_config('app.clock_close', 'on', true);
  if sh.id is not null then brk := app.break_left(e.person_id, e.work_date, sh.start_at, brk, pay_in, null); end if;
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          format('Clocked out afterwards by %s (%s), %s', coalesce((select full_name from public.people where id = app.me()), 'a manager'),
                 case when app.can(e.restaurant_id, 'hours', 2) or app.is_group_hr() then 'manager' else 'shift lead' end,
                 to_char(now() at time zone r.timezone, 'DD.MM. HH24:MI')))
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  update public.hours set hand_made = true, edited_by = app.me(),
         editors = (select array_agg(distinct x) from unnest(editors || app.me()) x) where id = hid;
  perform app.notify(e.person_id, 'hours_changed', hid::text || ':o',
    'Your clock-out was typed for you', format('%s: out at %s, typed by %s. Open My hours and ask to fix if it is wrong.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'a manager')),
    'Odjavu je neko upisao za tebe', format('%s: odjava u %s, upisao/la %s. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'menadžer')),
    '#/myhours');
  perform set_config('app.clock_close', 'off', true);
  -- a shift lead or another manager closing someone's clock-in: a manager hears about it
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'clocked_out_by', e.id::text, 'Clocked out by someone else',
         format('%s clocked %s out at %s (clocked in %s). Check the hours.', coalesce((select full_name from public.people where id = app.me()), 'Someone'),
                (select full_name from public.people where id = e.person_id), to_char(local_out, 'HH24:MI'), to_char(local_in, 'HH24:MI')),
         'Odjavio/la ga je neko drugi',
         format('%s je odjavio/la osobu %s u %s (prijava u %s). Proveri sate.', coalesce((select full_name from public.people where id = app.me()), 'Neko'),
                (select full_name from public.people where id = e.person_id), to_char(local_out, 'HH24:MI'), to_char(local_in, 'HH24:MI')),
         '#/end?r=' || e.restaurant_id || '&d=' || e.work_date || '&at=hours'
    from public.role_assignments ra
   where ra.restaurant_id = e.restaurant_id and ra.role = 'gm'
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
  on conflict do nothing;
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $function$;

CREATE OR REPLACE FUNCTION app.payroll_warnings(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb; base jsonb;
begin
  j := app.rules_at(m1);
  -- the month is worked out once and used by every list below (round 43)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', x.person_id, 'full_name', x.full_name, 'hourly_rate', x.hourly_rate, 'monthly_gross', x.monthly_gross)), '[]'::jsonb) into base from app.payroll_month_live(rid, m0) x;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric));
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name), '[]'::jsonb) into ended
    from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('salaried_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.n) order by y.full_name), '[]'::jsonb) from (
      select x.person_id, x.full_name, count(distinct d.day) as n
        from (select distinct b.person_id, b.full_name from jsonb_to_recordset(base) as b(person_id uuid, full_name text, monthly_gross numeric) where b.monthly_gross is not null) x
        join lateral (select s.work_date as day from public.shifts s where s.person_id = x.person_id and s.kind = 'work' and s.work_date between m0 and m1
                        and not exists (select 1 from public.daily_closes c where c.restaurant_id = s.restaurant_id and c.business_date = s.work_date and c.closed_all_day)
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g
       where not exists (select 1 from public.daily_closes c where c.restaurant_id = g.restaurant_id and c.business_date = g.work_date and c.closed_all_day) group by 1, 2) y),
    'closed_gaps', app.closed_gaps((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'closed_norota', app.closed_norota(rid, m0, m1),
    'uncounted', app.uncounted_days((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'unrated', (select coalesce(jsonb_agg(to_jsonb(u)), '[]'::jsonb) from app.unrated(rid, m0) u),
    'unrated_closed', (select coalesce(jsonb_agg(to_jsonb(u) || jsonb_build_object('month', c.month) order by c.month), '[]'::jsonb) from public.payroll_closes c cross join lateral app.unrated(c.restaurant_id, c.month) u
                        where c.restaurant_id = rid and c.month < m0 and c.month >= (m0 - interval '6 months')::date and (u.hours > 0 or u.rate_from is not null)), 'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;

CREATE OR REPLACE FUNCTION public.new_start(old_id uuid, new_rid uuid, new_start date, new_employer uuid, new_agency boolean, p_contract text, p_contract_end date, p_dep uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare nid uuid; was text;
begin
  -- round 60: a new start says which contract it is, and a fixed-term or seasonal one says when it ends
  if p_contract is null or p_contract not in ('indefinite', 'fixed_term', 'temporary', 'student', 'supplementary', 'part_time') then
    raise exception 'Choose the contract' using errcode = '23514';
  end if;
  if p_contract in ('fixed_term', 'temporary') and p_contract_end is null then
    raise exception 'A fixed-term or temporary contract needs the date it ends' using errcode = '23514';
  end if;
  if p_contract_end is not null and p_contract_end < new_start then
    raise exception 'The contract ends before the first day' using errcode = '23514';
  end if;
  select contract_type into was from public.people where id = old_id;
  if p_contract = 'part_time' and was is distinct from 'part_time' then
    raise exception 'Set part time on the new record, with its hours a week' using errcode = '23514';
  end if;
  -- round 119: a manager already added them as a new starter: connect that record, do not make a third one
  if exists (select 1 from public.people n join public.people o on o.id = old_id where n.id <> o.id and n.restaurant_id = new_rid and n.previous_id is null
               and (n.end_date is null or n.end_date >= new_start) and n.start_date > o.end_date and app.norm_name(n.full_name) = app.norm_name(o.full_name)
               and n.date_of_birth is not distinct from o.date_of_birth) then
    raise exception 'This person is already on the team as a new starter. Open their new page and press "Connect the old record"' using errcode = '23505';
  end if;
  -- round 106: with the department, so the rota, the lists and the messages of the team reach them from the first day
  nid := public.rehire_person(old_id, new_rid, new_start, new_employer, new_agency, p_dep);
  perform set_config('app.linking', 'on', true);
  update public.people set contract_type = p_contract, contract_end = case when p_contract = 'indefinite' then null else p_contract_end end,
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end,
         week_hours = case when was = 'part_time' and p_contract <> 'part_time' then null else week_hours end
   where id = nid;
  perform set_config('app.linking', 'off', true);
  return nid;
end $function$;
