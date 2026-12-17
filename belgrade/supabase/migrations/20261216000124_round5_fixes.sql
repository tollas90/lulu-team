-- Panel of 300, round 5 fixes.
-- A HR's late approval works again (the note is added in a second step, as a correction).
-- B a clock-out is never refused: the clock may finish a shift on a day that became leave or sickness; new hours on such a day
--   are still refused.
-- C leave cannot land on days already worked through a manager's direct record or a correction either; the message on a
--   waiting request says to decline it and ask for new dates.
-- D extra hours: the home restaurant's ask takes over a cover restaurant's waiting ask; either restaurant can withdraw a
--   waiting ask.
-- E audits: a critical item answered Partly or Not applicable needs a real note (5 characters or more).
-- F a new start keeps the employer unless HR chooses another.
-- G a change to the rule pack carries into later dated versions (each keeps its own minimum wage).
-- H internal functions are not executable through PUBLIC.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000124'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000124 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A
CREATE OR REPLACE FUNCTION public.hr_approve_request(req uuid, note_text text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare r record; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  select * into r from public.requests where id = req and status = 'pending' and kind <> 'swap' for update;
  if r is null then raise exception 'This request is not waiting' using errcode = 'P0002'; end if;
  if r.start_date < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  worked := app.leave_worked_days(r.person_id, r.kind, r.start_date, r.end_date);
  if worked is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', worked using errcode = '23514';
  end if;
  perform set_config('app.hr_late', 'on', true);
  update public.requests set status = 'approved' where id = req;
  perform set_config('app.hr_late', 'off', true);
  -- the note is added as a correction (the decision guard allows only the decision to change)
  perform set_config('app.correcting', 'on', true);
  update public.requests set note = left(case when coalesce(note, '') = '' then trim(note_text) else note || ' · HR: ' || trim(note_text) end, 500)
   where id = req;
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', req::text, 'APPROVED LATE BY HR', jsonb_build_object('note', note_text));
end $$;

-- B the clock may always finish a started shift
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
     and (tg_op = 'INSERT' or (row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show)
                               and current_setting('app.clocking', true) is distinct from 'on'))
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

-- C leave over worked days: direct records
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
  if new.status = 'approved' and app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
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
CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late()
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
      raise exception 'They worked on %. Decline this request and ask for new dates that leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
        using errcode = '23514';
    end if;
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null and not app.hr_late() then
      raise exception 'The week of % is locked. Group HR approves it late, with a note (HR, Leave and absence)',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $$;

-- C corrections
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
  if not p_cancel and app.leave_worked_days(q.person_id, q.kind, p_start, p_end) is not null then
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

-- D extra hours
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
    delete from public.notifications where kind = 'extra_hours' and ref = nid::text and read_at is null;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, asker, wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), hrs, to_char(wk, 'DD.MM.')),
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
revoke all on function public.ask_extra_hours(uuid, date, numeric, uuid) from public, anon;
grant execute on function public.ask_extra_hours(uuid, date, numeric, uuid) to authenticated;
create or replace function public.withdraw_extra_hours(xid uuid) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare x record;
begin
  select * into x from public.extra_hours where id = xid for update;
  if x is null or x.agreed_at is not null or x.declined_at is not null then
    raise exception 'This ask is no longer waiting' using errcode = 'P0002';
  end if;
  if not (app.can(x.restaurant_id, 'rota_edit', 2) or app.can(app.home_on(x.person_id, x.week_start), 'rota_edit', 2)) then
    raise exception 'Only a manager of their restaurant, or of the restaurant that asked, withdraws this' using errcode = '42501';
  end if;
  update public.extra_hours set declined_at = now() where id = xid;
  delete from public.notifications where kind in ('extra_hours', 'extra_hours_cover') and ref = xid::text and read_at is null;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'extra_hours', xid::text, 'EXTRA HOURS WITHDRAWN', jsonb_build_object('person', x.person_id, 'week', x.week_start));
end $$;
revoke all on function public.withdraw_extra_hours(uuid) from public, anon;
grant execute on function public.withdraw_extra_hours(uuid) to authenticated;

-- E critical Partly / N/A need a real note
CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; missing text[] := '{}'; crit_na text[] := '{}';
        secs jsonb; sc numeric;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and e.kind = 'audit' then
    raise exception 'A finished audit cannot be changed. Start a new one' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (fld ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(fld ->> 'id', v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (fld ->> 'id' || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_note', x);
      end if;
      x := ans ->> (fld ->> 'id' || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_photo', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> (fld ->> 'id') in ('na', 'partly')
         and length(coalesce(trim(clean ->> (fld ->> 'id' || '_note')), '')) < 5 then
        crit_na := crit_na || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Partly or Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  -- Score: per section, Yes = full points, Partly = half, No = 0, Not applicable left out; a critical No fails the whole audit (score 0).
  if exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    with items as (
      select f ->> 'section' as sec, ord, (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit, clean ->> (f ->> 'id') as a
      from jsonb_array_elements(e.fields) with ordinality t(f, ord) where f ->> 'type' = 'check'),
    s as (
      select sec, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx, bool_or(crit and a = 'no') as crit_no,
             case when bool_or(crit and a = 'no') then 0
                  else sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end) end as earned
      from items group by sec)
    select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o),
           case when bool_or(s.crit_no) then 0 else round(100 * sum(earned) / nullif(sum(mx), 0), 1) end
      into secs, sc from s;
  end if;
  update public.form_entries
     set answers = clean, sections = secs, score = sc,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a fix on Today; a corrected answer closes or reopens it.
  if finish and e.kind = 'audit' then
    delete from public.audit_fixes a where a.entry_id = entry and a.status = 'open'
      and coalesce(clean ->> a.item_id, '') not in ('partly', 'no');
    insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo)
    select entry, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', clean ->> (f ->> 'id'),
           clean ->> (f ->> 'id' || '_note'), clean ->> (f ->> 'id' || '_photo')
    from jsonb_array_elements(e.fields) f
    where f ->> 'type' = 'check' and clean ->> (f ->> 'id') in ('partly', 'no')
    on conflict (entry_id, item_id) do update set answer = excluded.answer, note = excluded.note, photo = excluded.photo
      where audit_fixes.status = 'open';
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', sc);
end $$;

-- F the employer stays unless HR chooses another
CREATE OR REPLACE FUNCTION public.rehire_person(old_id uuid, new_rid uuid, new_start date, new_employer uuid default null,
                                                new_agency boolean default false, new_dep uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare o record; nid uuid; svc date; emp uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR makes a new start' using errcode = '42501';
  end if;
  select * into o from public.people where id = old_id for update;
  if o is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if o.end_date is null or o.end_date >= new_start then
    raise exception 'Put their last day first. The new start must be after it' using errcode = '23514';
  end if;
  if exists (select 1 from public.people where previous_id = old_id) then
    raise exception 'This record already has a new start' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  emp := coalesce(new_employer, o.employer_id, (select company_id from public.restaurants where id = new_rid));
  -- years with the group's companies carry on (ZOR čl. 108: related employers count); agency time does not
  svc := case when o.agency or coalesce(new_agency, false) then null
              else new_start - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = old_id;
  insert into public.people (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, contract_type,
                             date_of_birth, job_title, photo_path, work_days, employer_id, week_hours, agency, user_id,
                             service_from, previous_id, privacy_seen_at, payslip_consent_at, docs_locked)
  values (new_rid, new_dep, o.full_name, o.email, o.phone, o.employment_type, new_start, o.contract_type,
          o.date_of_birth, o.job_title, o.photo_path, o.work_days, emp, o.week_hours, coalesce(new_agency, false), o.user_id,
          case when svc < new_start then svc end, old_id,
          case when emp is not distinct from o.employer_id then o.privacy_seen_at end,
          case when emp is not distinct from o.employer_id then o.payslip_consent_at end, o.docs_locked)
  returning id into nid;
  -- the home record starts on the new start, not before
  update public.person_homes set valid_from = new_start where person_id = nid and valid_from < new_start;
  -- same person, same PIN
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by, lock_count, must_change)
  select nid, sp.pin_hash, 0, null, sp.set_at, case when sp.set_by = old_id then nid else sp.set_by end, 0, sp.must_change
    from public.staff_pins sp where sp.person_id = old_id
  on conflict do nothing;
  update public.people set docs_ok_at = o.docs_ok_at where id = nid;
  update app.doc_codes set person_id = nid where person_id = old_id;
  delete from public.staff_pins where person_id = old_id;
  -- their documents and payslips stay theirs
  update public.hr_documents set person_id = nid where person_id = old_id;
  -- the old record's roles end on the last day; the new one starts as staff
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = old_id and (valid_until is null or valid_until > o.end_date);
  insert into public.role_assignments (person_id, role, restaurant_id) values (nid, 'staff', new_rid) on conflict do nothing;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', nid::text, 'NEW START', jsonb_build_object('previous', old_id, 'start', new_start, 'service_from', svc));
  return nid;
end $$;

-- G
CREATE OR REPLACE FUNCTION app.rule_pack_version() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := case when tg_op = 'INSERT' then date '2000-01-01' else date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date end;
begin
  insert into public.rule_pack_versions (code, effective_from, rules) values (new.code, d, new.rules)
  on conflict (code, effective_from) do update set rules = excluded.rules, set_at = now();
  -- later dated versions take the change too, each keeping its own minimum wage
  update public.rule_pack_versions v
     set rules = new.rules - 'min_hourly_gross'
                 || case when v.rules ? 'min_hourly_gross' then jsonb_build_object('min_hourly_gross', v.rules -> 'min_hourly_gross') else '{}'::jsonb end,
         set_at = now()
   where v.code = new.code and v.effective_from > d;
  return null;
end $$;

-- H
revoke execute on function app.salary_day_factor(uuid, date) from public;
grant execute on function app.salary_day_factor(uuid, date) to authenticated, service_role;
revoke execute on function app.strong_session() from public;
grant execute on function app.strong_session() to authenticated, service_role;
revoke execute on function app.guard_people_service() from public;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 38 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
