-- Panel of 300, round 8 fixes.
-- A worked days inside an approved leave: one tap takes every worked day out (the leave is rebuilt around them), the
--   balance check no longer counts the corrected leave twice, and a sickness or maternity leave is never split (that
--   would restart the 30-day employer period); its worked days are paid as hours and the alert is cleared.
-- B back early from sickness: a manager of the restaurant ends the sickness or maternity leave (end_absence_early).
-- C the worked-on-leave alert goes to the home restaurant's GMs and group HR; the person page and Today read the
--   worked days through worked_on_leave / worked_on_leave_list (hours at every restaurant).
-- D payroll close names who is still clocked in, where and since when; group HR may clock someone out.
-- E a cover restaurant asks extra hours when the person worked there in the last 8 weeks or is lent to it that week
--   (lending is done by the home restaurant); a shift alone no longer counts.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000127'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000127 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A

CREATE OR REPLACE FUNCTION app.check_annual_leave(rid_req uuid, pid uuid, s date, e date) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare yr int; want int; want_h1 int; pend int; pend_h1 int; appr_h1 int; pend_prev int; base numeric; carry numeric; avail numeric;
begin
  if not app.law('alcap') then return; end if;
  for yr in select generate_series(extract(year from s)::int, extract(year from e)::int) loop
    want := app.annual_leave_days(pid, s, e, yr);
    want_h1 := case when s <= make_date(yr, 6, 30) then app.annual_leave_days(pid, s, least(e, make_date(yr, 6, 30)), yr) else 0 end;
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)), 0),
           coalesce(sum(case when q.start_date <= make_date(yr, 6, 30)
                             then app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr) else 0 end), 0)
      into pend, pend_h1
      from public.requests q
     where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) into appr_h1
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr - 1)), 0) into pend_prev
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr - 1, 12, 31) and q.end_date >= make_date(yr - 1, 1, 1);
    base := app.leave_base(pid, yr);
    if base is null then continue; end if;
    -- the request being checked is already counted in leave_base when it is approved (a correction): add it back
    base := base + coalesce((select app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr) from public.requests q
                              where q.id = rid_req and q.kind = 'annual_leave' and q.status = 'approved'), 0);
    carry := greatest(0, app.carry_in(pid, yr) - pend_prev);
    avail := base + least(carry, appr_h1 + pend_h1 + want_h1);
    if want + pend > avail then
      raise exception 'This is % leave days in %, but only % are left (% already waiting for approval)',
        want, yr, greatest(0, avail - pend), pend using errcode = '22023';
    end if;
  end loop;
end $$;

CREATE OR REPLACE FUNCTION public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; a date; b date;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', a)::date and date_trunc('month', b)::date) then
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
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $$;

CREATE OR REPLACE FUNCTION app.guard_requests() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  if new.kind <> 'swap' and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind <> 'swap'
          and not (new.kind in ('sick', 'maternity') and q.kind in ('annual_leave', 'day_off'))
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if new.person_id = app.me() and new.start_date < today - (case when new.kind = 'sick' then 7 else 0 end) then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  if new.kind = 'sick' and new.person_id <> app.me() and new.start_date < today - 7
     and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2)) then
    raise exception 'A manager records sickness up to 7 days back. Older days go through HR' using errcode = '22023';
  end if;
  if new.kind <> 'swap' and exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                                     where c.restaurant_id = p.restaurant_id and c.month between date_trunc('month', new.start_date)::date
                                                                                        and date_trunc('month', new.end_date)::date)
     and new.status = 'approved' and not (app.is_group_hr() or app.hr_late()) then
    raise exception 'Payroll for that month is already closed. Group HR records it, and it goes into the next file as a correction' using errcode = '23514';
  end if;
  -- annual leave is asked for at least 15 days ahead (a manager recording it for someone may do it sooner)
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15')
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and app.law('paid5') then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ~* '^\s*(death|smrt|preminu)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ~* '^\s*(blood donation|davanje krvi|dobrovoljno davanje)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje)';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
      using errcode = '23514';
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (app.hr_late() and coalesce(trim(new.note), '') <> '') then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;

drop function if exists public.take_day_out_of_leave(uuid, date);
create function public.take_day_out_of_leave(req uuid, d date) returns text
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; nid uuid; w date[]; why text; x date; seg_a date; segs daterange[] := '{}'; i int;
begin
  select * into q from public.requests where id = req;
  if q.id is null or q.status <> 'approved' or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
     or d not between q.start_date and q.end_date then
    raise exception 'That day is not in this leave' using errcode = '22023';
  end if;
  if not app.worked_on(q.person_id, d) then raise exception 'There are no worked hours on that day' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  select array_agg(g::date order by g) into w from generate_series(q.start_date, q.end_date, interval '1 day') g
   where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date);
  if q.kind in ('sick', 'maternity') then
    -- one doctor's note stays one sickness: splitting it would restart the employer's 30 days. The worked days are
    -- paid as hours; the alert is cleared and the check is logged.
    delete from public.notifications where kind = 'worked_on_leave'
       and ref in (select q.person_id || ':' || x2 from unnest(w) x2);
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), 'requests', q.id::text, 'WORKED IN SICKNESS CHECKED', null, jsonb_build_object('days', to_jsonb(w)));
    return 'kept';
  end if;
  why := 'Worked on ' || (select string_agg(to_char(x2, 'DD.MM.YYYY'), ', ') from unnest(w) x2);
  -- the leave rebuilt as the runs of days between the worked days
  seg_a := null;
  for x in select g::date from generate_series(q.start_date, q.end_date, interval '1 day') g loop
    if x = any(w) then
      if seg_a is not null then segs := segs || daterange(seg_a, x - 1, '[]'); seg_a := null; end if;
    elsif seg_a is null then seg_a := x;
    end if;
  end loop;
  if seg_a is not null then segs := segs || daterange(seg_a, q.end_date, '[]'); end if;
  perform set_config('app.taking_out', 'on', true);
  if cardinality(segs) = 0 then
    perform public.correct_request(req, null, null, true, why);
  else
    perform public.correct_request(req, lower(segs[1]), upper(segs[1]) - 1, false, why);
    for i in 2 .. cardinality(segs) loop
      perform set_config('app.correcting', 'on', true);
      insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, at_work, doctor_note, decided_by, decided_at)
      values (q.restaurant_id, q.person_id, q.kind, lower(segs[i]), upper(segs[i]) - 1, 'approved',
              left(concat_ws(' · ', nullif(q.note, ''), 'Rest after ' || why), 500), q.reason, q.at_work, q.doctor_note, app.me(), now())
      returning id into nid;
      perform set_config('app.correcting', 'off', true);
    end loop;
  end if;
  perform set_config('app.taking_out', 'off', true);
  delete from public.notifications where kind = 'worked_on_leave' and ref in (select q.person_id || ':' || x2 from unnest(w) x2);
  return 'split';
end $$;
revoke all on function public.take_day_out_of_leave(uuid, date) from public, anon;
grant execute on function public.take_day_out_of_leave(uuid, date) to authenticated;

-- B
create or replace function public.end_absence_early(req uuid, last_day date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.status <> 'approved' or q.kind not in ('sick', 'maternity') then
    raise exception 'Only an approved sickness or maternity leave can be ended here' using errcode = '22023';
  end if;
  if last_day is null or last_day < q.start_date or last_day >= q.end_date then
    raise exception 'Choose a last day from % to %', to_char(q.start_date, 'DD.MM.YYYY'), to_char(q.end_date - 1, 'DD.MM.YYYY') using errcode = '22023';
  end if;
  if q.person_id = app.me() then raise exception 'Someone else ends your own sickness' using errcode = '42501'; end if;
  home := app.home_on(q.person_id, last_day + 1);
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2) or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(home, 'rota_edit', 2))
     or not (app.is_group_hr() or app.outranks(q.person_id, q.restaurant_id) or app.outranks(q.person_id, home)) then
    raise exception 'A manager of their restaurant or HR ends a sickness' using errcode = '42501';
  end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', last_day + 1)::date and date_trunc('month', q.end_date)::date) then
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  if app.request_in_locked_week(q.restaurant_id, last_day + 1, q.end_date) is not null and not app.is_group_hr() then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(q.restaurant_id, last_day + 1, q.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  select full_name into nm from public.people where id = app.me();
  perform set_config('app.correcting', 'on', true);
  update public.requests set end_date = last_day,
         note = left(concat_ws(' · ', nullif(note, ''), format('Back at work from %s (%s)', to_char(last_day + 1, 'DD.MM.YYYY'), coalesce(nm, '?'))), 500)
   where id = q.id;
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, 'END EARLY', jsonb_build_object('end_date', q.end_date), jsonb_build_object('end_date', last_day));
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'absence_ended', q.id::text, 'Back at work early',
         format('%s ended the %s of %s on %s: back at work from %s.', coalesce(nm, 'A manager'),
                case when q.kind = 'sick' then 'sickness' else 'maternity leave' end,
                (select full_name from public.people where id = q.person_id), to_char(last_day, 'DD.MM.YYYY'), to_char(last_day + 1, 'DD.MM.YYYY')),
         'Povratak na posao ranije',
         format('%s je završio/la %s za %s na dan %s: na poslu od %s.', coalesce(nm, 'Menadžer'),
                case when q.kind = 'sick' then 'bolovanje' else 'porodiljsko odsustvo' end,
                (select full_name from public.people where id = q.person_id), to_char(last_day, 'DD.MM.YYYY'), to_char(last_day + 1, 'DD.MM.YYYY')),
         '#/person?id=' || q.person_id
    from public.role_assignments ra
   where ((ra.restaurant_id = home and ra.role = 'gm') or (ra.restaurant_id is null and ra.role::text = 'group_hr'))
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
  on conflict do nothing;
end $$;
revoke all on function public.end_absence_early(uuid, date) from public, anon;
grant execute on function public.end_absence_early(uuid, date) to authenticated;

CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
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
      raise exception 'You are on sick leave or maternity leave today. If you are back, ask a manager to end it on your page (Back at work), then clock in' using errcode = '23514';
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
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)));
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
end $$;

CREATE OR REPLACE FUNCTION app.guard_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity')
                        or (rq.kind = 'sick' and new.work_date > rq.start_date))) then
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
end $$;

create or replace function app.can_fix_absence(q public.requests) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.person_id is distinct from app.me()
     and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     and app.outranks(q.person_id, q.restaurant_id)
$$;
revoke all on function app.can_fix_absence(public.requests) from public, anon;
create or replace function public.worked_on_leave(pid uuid)
returns table (req uuid, kind text, start_date date, end_date date, restaurant_id uuid, worked date[], can_fix boolean, can_end boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id, q.kind::text, q.start_date, q.end_date, q.restaurant_id,
         coalesce((select array_agg(g::date order by g) from generate_series(q.start_date, q.end_date, interval '1 day') g
                    where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)), '{}'),
         app.can_fix_absence(q),
         q.kind in ('sick', 'maternity') and q.person_id is distinct from app.me()
           and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2) or app.can(q.restaurant_id, 'rota_edit', 2)
                or app.can(app.home_on(q.person_id, current_date), 'rota_edit', 2))
  from public.requests q
  where q.person_id = pid and q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
    and q.end_date >= current_date - 92
    and (app.is_group_hr() or app.can(q.restaurant_id, 'rota_edit', 1) or app.can(q.restaurant_id, 'hr_records', 1)
         or app.can(app.home_on(pid, current_date), 'rota_edit', 1))
    and (exists (select 1 from generate_series(q.start_date, q.end_date, interval '1 day') g
                  where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date))
         or (q.kind in ('sick', 'maternity') and q.end_date > current_date and q.start_date <= current_date + 1))
  order by q.start_date
$$;
revoke all on function public.worked_on_leave(uuid) from public, anon;
grant execute on function public.worked_on_leave(uuid) to authenticated;
-- Today: leaves with worked days in them that the caller can fix (not sickness: it stays whole)
create or replace function public.worked_on_leave_list()
returns table (person_id uuid, full_name text, restaurant_id uuid, req uuid, first_day date, days int)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.person_id, p.full_name, q.restaurant_id, q.id, min(h.work_date), count(distinct h.work_date)::int
  from public.requests q join public.people p on p.id = q.person_id
  join public.hours h on h.person_id = q.person_id and h.work_date between q.start_date and q.end_date
                     and not h.no_show and coalesce(h.calc_hours, 0) > 0
  where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave')
    and q.end_date >= current_date - 92 and app.can_fix_absence(q)
  group by q.person_id, p.full_name, q.restaurant_id, q.id
  order by min(h.work_date)
$$;
revoke all on function public.worked_on_leave_list() from public, anon;
grant execute on function public.worked_on_leave_list() to authenticated;

-- D

CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare oc record; m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if exists (select 1 from public.payroll_closes x where x.restaurant_id = rid and x.month = m0) then
    raise exception 'This month is already closed for payroll' using errcode = '23514';
  end if;
  if m1 >= (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'The month has not ended yet' using errcode = '23514';
  end if;
  -- a week that runs into next month and has not ended yet cannot lock; its days in this month must be clean instead
  select min(w::date) into not_ended from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where w::date + 6 >= (now() at time zone 'Europe/Belgrade')::date
     and not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and (exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and not coalesce(h.no_show, false)
                   and h.work_date between greatest(w::date, m0) and m1)
          or exists (select 1 from public.clock_entries c where c.restaurant_id = rid and c.out_at is null
                   and c.work_date between greatest(w::date, m0) and m1));
  select p.full_name, r.name as rname, c.work_date into oc
    from public.clock_entries c join public.people p on p.id = c.person_id join public.restaurants r on r.id = c.restaurant_id
   where c.out_at is null and c.work_date between m0 and m1 and app.home_on(c.person_id, c.work_date) = rid
   order by c.work_date limit 1;
  if oc.full_name is not null then
    raise exception '% is still clocked in at % since %. Clock them out on End of day there first', oc.full_name, oc.rname, to_char(oc.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
  if not_ended is not null then
    raise exception 'The week of % has not ended yet and has hours to confirm or someone clocked in on days in this month. Sort them on End of day first',
      to_char(not_ended, 'DD.MM.') using errcode = '23514';
  end if;
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and w::date + 6 < (now() at time zone 'Europe/Belgrade')::date
     and exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if open_weeks > 0 then
    raise exception '% week(s) with hours in this month still have hours to confirm or someone clocked in. Sort them on End of day first', open_weeks using errcode = '23514';
  end if;
  -- hours this restaurant's people worked elsewhere count too: those weeks must be locked as well
  select count(*) into open_weeks from (
    select distinct h.restaurant_id, h.work_date - (extract(isodow from h.work_date)::int - 1) as wk
    from public.hours h join public.people p on p.id = h.person_id
    where p.restaurant_id = rid and h.restaurant_id <> rid and h.work_date between m0 and (m0 + interval '1 month - 1 day')::date) x
   where not exists (select 1 from public.rota_weeks w where w.restaurant_id = x.restaurant_id and w.week_start = x.wk and w.status = 'locked');
  if open_weeks > 0 then
    raise exception '% week(s) where your people covered at another restaurant are not locked yet. Ask that restaurant to lock them first', open_weeks using errcode = '23514';
  end if;
  -- the corrections this month's file carries are frozen with it
  insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, full_name, employer_id, hours, night_hours,
         holiday_hours, overtime_hours, leave_days, paid_leave_days, sick_days, unpaid_days, cost)
  select rid, a.for_month, m0, a.person_id, a.full_name, a.employer_id, a.hours, a.night_hours, a.holiday_hours, a.overtime_hours,
         a.leave_days, a.paid_leave_days, a.sick_days, a.unpaid_days, a.cost
  from app.payroll_adj_calc(rid, m0) a
  on conflict do nothing;
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  -- the figures as they are now: what the closed month shows and exports from now on
  insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select rid, m0, coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) from app.payroll_month_live(rid, m0) x
  on conflict (restaurant_id, month) do nothing;
  return jsonb_build_object('restaurant_id', rid, 'month', m0);
end $$;

CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
  perform set_config('app.clock_close', 'on', true);
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          'Clocked out by a manager')
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  perform set_config('app.clock_close', 'off', true);
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $$;

CREATE OR REPLACE FUNCTION public.ask_extra_hours(pid uuid, week date, hrs numeric, at_rid uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text; p record;
        fw numeric := coalesce((app.rules_at(week) ->> 'week_hours')::numeric, 40); x record; agreed numeric; asker uuid;
        mon date := (now() at time zone 'Europe/Belgrade')::date - (extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 1);
begin
  -- the asking restaurant: the home restaurant, or the restaurant where the shift is
  asker := case when at_rid is not null and at_rid <> rid then at_rid else rid end;
  if not app.can(asker, 'rota_edit', 2) then
    raise exception 'Only a manager of their restaurant, or of the restaurant where the shift is, asks for this' using errcode = '42501';
  end if;
  -- a cover restaurant asks only for someone who worked there in the last 8 weeks, or whom the home restaurant lent to it
  -- for that week (a shift it adds itself does not count)
  if asker <> rid and not exists (select 1 from public.hours h where h.person_id = pid and h.restaurant_id = asker and not h.no_show
                                     and coalesce(h.calc_hours, 0) > 0 and h.work_date between wk - 56 and wk + 6)
                  and not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = asker
                                     and (ra.valid_from is null or ra.valid_from <= wk + 6) and (ra.valid_until is null or ra.valid_until >= wk)) then
    raise exception 'They have not worked at your restaurant in the last 8 weeks and are not lent to it. Ask their home restaurant to lend them to you or to ask' using errcode = '23514';
  end if;
  select * into p from public.people where id = pid;
  if p is null or p.agency or p.week_hours is null or p.week_hours <= 0 or p.week_hours >= fw then
    raise exception 'Extra hours are only for staff on a part-time contract' using errcode = '23514';
  end if;
  if p.end_date is not null and p.end_date < wk then raise exception 'This person has left' using errcode = '23514'; end if;
  if wk < mon then raise exception 'That week is over. Agree extra hours before they are worked' using errcode = '23514'; end if;
  select coalesce(sum(hours), 0) into agreed from public.extra_hours where person_id = pid and week_start = wk and agreed_at is not null;
  if hrs is null or hrs <= 0 or p.week_hours + agreed + hrs > fw then
    raise exception 'Ask for at most % extra hours: the contract plus all extra hours that week cannot go over full time',
      greatest(0, round(fw - p.week_hours - agreed, 1)) using errcode = '22023';
  end if;
  select * into x from public.extra_hours where person_id = pid and week_start = wk and declined_at is null and agreed_at is null for update;
  -- the home restaurant comes first: its ask replaces a cover restaurant's waiting ask
  if x.id is not null and x.restaurant_id is distinct from asker and asker <> rid then
    raise exception 'Another restaurant is already waiting for their answer for that week' using errcode = '23514';
  end if;
  if x.id is not null then
    update public.extra_hours set hours = hrs, asked_by = app.me(), restaurant_id = asker where id = x.id returning id into nid;
    delete from public.notifications where kind in ('extra_hours', 'extra_hours_cover') and ref = nid::text and read_at is null;
    if x.restaurant_id is distinct from asker then
      -- the cover restaurant's ask was replaced by the home restaurant's: tell whoever asked
      insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
      select x.asked_by, 'extra_hours_replaced', nid::text, 'Extra hours ask replaced',
             format('%s replaced your ask to %s for the week of %s. Their home restaurant asks for %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             'Zahtev za dodatne sate zamenjen',
             format('%s je zamenio vaš zahtev za %s za nedelju od %s. Matični restoran traži %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             '#/rota?r=' || x.restaurant_id || '&w=' || wk
       where x.asked_by is not null and x.asked_by <> app.me()
      on conflict do nothing;
      insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
      values (app.me(), 'extra_hours', nid::text, 'EXTRA HOURS REPLACED', jsonb_build_object('restaurant', x.restaurant_id, 'hours', x.hours),
              jsonb_build_object('restaurant', asker, 'hours', hrs));
    end if;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, asker, wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s (%s) asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s (%s) pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid)
  on conflict do nothing;
  -- a cover restaurant's ask is shown to the home restaurant's managers too
  if asker <> rid then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'extra_hours_cover', nid::text, 'Extra hours asked by another restaurant',
           format('%s asked %s for %s h more in the week of %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           'Dodatni sati iz drugog restorana',
           format('%s je tražio od %s %s h više u nedelji od %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           '#/rota?r=' || rid || '&w=' || wk
      from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role in ('manager', 'gm') and (ra.valid_until is null or ra.valid_until >= current_date)
       and ra.person_id <> app.me()
    on conflict do nothing;
  end if;
  return nid;
end $$;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 41 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
