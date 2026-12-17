-- Panel of 300, round 10 fixes.
-- A maternity leave is ended or shortened only by group HR, and not before 3 months from its start (ZOR art. 94: the
--   mother stays off until the child is 3 months old; HR checks the birth date).
-- B "End it" takes a last day from yesterday to today (back at work now), never a future day.
-- C hours on a sick or maternity day may be corrected within what was clocked or first recorded, counting the break;
--   they never grow beyond it.
-- D requests.checked_days is written only by take_day_out_of_leave.
-- E correcting a sickness or maternity leave tells the worker.
-- F a GM is not offered "To fix" for a leave in a locked week or closed month (group HR fixes it), and is told so.
-- G hours in a locked week or a closed payroll month cannot be deleted (only reopened weeks).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000129'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000129 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A, B

CREATE OR REPLACE FUNCTION public.end_absence_early(req uuid, last_day date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.status <> 'approved' or q.kind not in ('sick', 'maternity') then
    raise exception 'Only an approved sickness or maternity leave can be ended here' using errcode = '22023';
  end if;
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR ends a maternity leave' using errcode = '42501';
  end if;
  -- for someone back at work now: earlier dates are a correction (GM or HR, with a reason)
  if last_day is null or last_day < greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1) or last_day >= q.end_date or last_day > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Choose a last day from % to %. For an earlier day, HR or the GM corrects the absence with a reason',
      to_char(greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1), 'DD.MM.YYYY'), to_char(least(q.end_date - 1, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  if q.kind = 'maternity' and last_day < (q.start_date + interval '3 months')::date then
    raise exception 'Maternity leave lasts at least until the child is 3 months old. Check the birth date' using errcode = '23514';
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
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (q.person_id, 'absence_ended', q.id::text || ':me', 'Back at work',
          format('%s recorded you back at work from %s. Tell HR if this is wrong.', coalesce(nm, 'A manager'), to_char(last_day + 1, 'DD.MM.YYYY')),
          'Povratak na posao',
          format('%s je upisao/la da si na poslu od %s. Javi HR-u ako to nije tačno.', coalesce(nm, 'Menadžer'), to_char(last_day + 1, 'DD.MM.YYYY')),
          '#/leave')
  on conflict do nothing;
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
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR corrects a maternity leave' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not p_cancel and p_end < q.end_date and p_end < (p_start + interval '3 months')::date then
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
  if q.kind in ('sick', 'maternity') then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (q.person_id, 'absence_corrected', q.id::text || ':' || extract(epoch from now())::bigint,
            case when q.kind = 'sick' then 'Your sick leave was changed' else 'Your maternity leave was changed' end,
            case when p_cancel then format('It was cancelled. Reason: %s. Tell HR if this is wrong.', trim(why))
                 else format('It now runs %s to %s. Reason: %s. Tell HR if this is wrong.', to_char(p_start, 'DD.MM.YYYY'), to_char(p_end, 'DD.MM.YYYY'), trim(why)) end,
            case when q.kind = 'sick' then 'Tvoje bolovanje je promenjeno' else 'Tvoje porodiljsko odsustvo je promenjeno' end,
            case when p_cancel then format('Otkazano je. Razlog: %s. Javi HR-u ako to nije tačno.', trim(why))
                 else format('Sada traje od %s do %s. Razlog: %s. Javi HR-u ako to nije tačno.', to_char(p_start, 'DD.MM.YYYY'), to_char(p_end, 'DD.MM.YYYY'), trim(why)) end,
            '#/leave')
    on conflict do nothing;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $$;

create or replace function app.hours_within(o public.hours, n public.hours) returns boolean
language sql immutable as $$
  -- a correction stays inside what was clocked or first recorded, and pays no more than that, break counted
  select n.start_at >= least(o.start_at, coalesce(o.clock_in, o.start_at))
     and n.end_at <= greatest(o.end_at, coalesce(o.clock_out, o.end_at))
     and (n.end_at - n.start_at) - make_interval(mins => coalesce(n.break_min, 0))
         <= greatest((o.end_at - o.start_at) - make_interval(mins => coalesce(o.break_min, 0)),
                     coalesce(o.clock_out - o.clock_in, interval '0') - make_interval(mins => coalesce(o.break_min, 0)))
$$;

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

create or replace function app.guard_hours_delete() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null then return old; end if;
  if app.week_locked(old.restaurant_id, old.work_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(old.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if exists (select 1 from public.payroll_closes c
              where c.restaurant_id in (old.restaurant_id, app.home_on(old.person_id, old.work_date))
                and c.month = date_trunc('month', old.work_date)::date) then
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  return old;
end $$;
drop trigger if exists guard_hours_delete on public.hours;
create trigger guard_hours_delete before delete on public.hours for each row execute function app.guard_hours_delete();

-- D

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
         new.note, new.created_at, new.reason, new.checked_days)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason, old.checked_days) then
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

CREATE OR REPLACE FUNCTION public.take_day_out_of_leave(req uuid, d date) returns text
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
    if w <@ q.checked_days then return 'kept'; end if;
    perform set_config('app.correcting', 'on', true);
    update public.requests set checked_days = (select array_agg(distinct x2 order by x2) from unnest(q.checked_days || w) x2) where id = q.id;
    perform set_config('app.correcting', 'off', true);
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

CREATE OR REPLACE FUNCTION app.can_fix_absence(q public.requests) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.person_id is distinct from app.me()
     and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     and app.outranks(q.person_id, q.restaurant_id)
     and (q.kind <> 'maternity' or app.is_group_hr())
     -- a locked week or a closed month: only group HR can fix it
     and (app.is_group_hr()
          or (app.request_in_locked_week(q.restaurant_id, q.start_date, q.end_date) is null
              and not exists (select 1 from public.payroll_closes c
                               where c.restaurant_id in (q.restaurant_id, app.home_on(q.person_id, q.start_date))
                                 and c.month between date_trunc('month', q.start_date)::date and date_trunc('month', q.end_date)::date)))
$$;

CREATE OR REPLACE FUNCTION public.worked_on_leave(pid uuid)
returns table (req uuid, kind text, start_date date, end_date date, restaurant_id uuid, worked date[], can_fix boolean, can_end boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id, q.kind::text, q.start_date, q.end_date, q.restaurant_id,
         coalesce((select array_agg(g::date order by g) from generate_series(q.start_date, q.end_date, interval '1 day') g
                    where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)
                      and not g::date = any(q.checked_days)), '{}'),
         app.can_fix_absence(q),
         q.kind in ('sick', 'maternity') and q.person_id is distinct from app.me() and q.end_date > q.start_date
           and (app.is_group_hr() or (q.kind = 'sick' and app.can(q.restaurant_id, 'hr_records', 2))
                or (q.kind = 'sick' and (app.can(q.restaurant_id, 'rota_edit', 2) or app.can(app.home_on(q.person_id, current_date), 'rota_edit', 2))))
           and (q.kind = 'sick' or app.is_group_hr())
  from public.requests q
  where q.person_id = pid and q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
    and q.end_date >= current_date - 92
    and (app.is_group_hr() or app.can(q.restaurant_id, 'rota_edit', 1) or app.can(q.restaurant_id, 'hr_records', 1)
         or app.can(app.home_on(pid, current_date), 'rota_edit', 1))
    and (exists (select 1 from generate_series(q.start_date, q.end_date, interval '1 day') g
                  where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)
                    and not g::date = any(q.checked_days))
         or (q.kind in ('sick', 'maternity') and q.end_date >= current_date and q.start_date <= current_date + 1))
  order by q.start_date
$$;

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

create or replace function public.app_min_version() returns int language sql immutable as $$ select 43 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
