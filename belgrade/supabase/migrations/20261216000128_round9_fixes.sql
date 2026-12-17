-- Panel of 300, round 9 fixes.
-- A ending a sickness early is for someone back at work now: the last day is yesterday at the earliest (earlier dates go
--   through Correct, GM or HR with a reason); maternity leave is ended only by HR; the worker is told too.
-- B group HR takes worked days out of a leave in a locked week or a closed payroll month (the balance is put right; the
--   pay was already right).
-- C "Checked" on a sickness with worked days is stored (requests.checked_days) and the card no longer comes back.
-- D hours already recorded on a sick or maternity day can be shortened (a wrong clock-out); new or longer hours there
--   still come from the clock only.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000128'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000128 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.requests add column if not exists checked_days date[] not null default '{}';

-- A

CREATE OR REPLACE FUNCTION public.end_absence_early(req uuid, last_day date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.status <> 'approved' or q.kind not in ('sick', 'maternity') then
    raise exception 'Only an approved sickness or maternity leave can be ended here' using errcode = '22023';
  end if;
  -- for someone back at work now: earlier dates are a correction (GM or HR, with a reason)
  if last_day is null or last_day < greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1) or last_day >= q.end_date then
    raise exception 'Choose a last day from % to %. For an earlier day, HR or the GM corrects the absence with a reason',
      to_char(greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1), 'DD.MM.YYYY'), to_char(q.end_date - 1, 'DD.MM.YYYY') using errcode = '22023';
  end if;
  if q.kind = 'maternity' and not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)) then
    raise exception 'HR ends a maternity leave' using errcode = '42501';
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
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr())
     and exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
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
     and not (app.hr_late() and coalesce(trim(new.note), '') <> '')
     and not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr()) then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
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
    update public.requests set checked_days = (select array_agg(distinct x2 order by x2) from unnest(q.checked_days || w) x2) where id = q.id;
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

CREATE OR REPLACE FUNCTION public.worked_on_leave(pid uuid)
returns table (req uuid, kind text, start_date date, end_date date, restaurant_id uuid, worked date[], can_fix boolean, can_end boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id, q.kind::text, q.start_date, q.end_date, q.restaurant_id,
         coalesce((select array_agg(g::date order by g) from generate_series(q.start_date, q.end_date, interval '1 day') g
                    where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)
                      and not g::date = any(q.checked_days)), '{}'),
         app.can_fix_absence(q),
         q.kind in ('sick', 'maternity') and q.person_id is distinct from app.me() and q.end_date > q.start_date
           and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
                or (q.kind = 'sick' and (app.can(q.restaurant_id, 'rota_edit', 2) or app.can(app.home_on(q.person_id, current_date), 'rota_edit', 2))))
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
                        or ((tg_op = 'INSERT' or new.start_at < old.start_at or new.end_at > old.end_at or coalesce(old.no_show, false))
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

create or replace function public.app_min_version() returns int language sql immutable as $$ select 42 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
