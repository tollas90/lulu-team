-- Round 13 fixes (panel of 300, 17 Dec).
-- A A last day (people.end_date) is reversible and shown first: what it cut or cancelled is kept in app.last_day_cuts and
--   put back when the last day moves later or is cleared; the person, group HR and (for leave) the person is told;
--   last_day_preview(pid, d) lists what a last day would change; set_last_day(pid, d, reason) saves it with a reason.
--   A last day that would change an absence in a closed payroll month is refused. During maternity leave only group HR,
--   with a reason (the employee resigns or agrees: ZOR art. 187); during a certified sickness a reason is needed.
--   Pending requests running past the last day are cut too.
-- B set_child_birth_date refuses to lengthen maternity over other leave or worked hours (no day paid twice).
-- C transfer_person to head office: from the 1st of a month, once the month before is closed, and only with no hours,
--   absences or pay items left from that day (salary, sick pay and maternity stay in the restaurant's file).
-- D set_sick_details(req, note, at_work, reason): GM or HR corrects a doctor's note or "injury at work", with a reason.
-- E Surveys: survey_results counts who answered while open and moves closed answers first; the invitation no longer
--   promises more than the app keeps (owners and HR only see totals for 5 or more, after it closes).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000136'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000136 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
create table if not exists app.last_day_cuts (
  person_id uuid not null references public.people(id) on delete cascade,
  request_id uuid not null references public.requests(id) on delete cascade,
  old_end date not null, old_status text not null, old_note text,
  new_end date not null, new_status text not null,
  cut_at timestamptz not null default now(),
  primary key (person_id, request_id)
);
alter table app.last_day_cuts enable row level security;
revoke all on app.last_day_cuts from public, anon, authenticated;

-- what a last day d would change: absences running past it (cut) or starting after it (cancelled)
create or replace function app.last_day_hits(pid uuid, d date)
returns table (request_id uuid, restaurant_id uuid, kind text, start_date date, end_date date, status text, doctor_note boolean, action text)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select r.id, r.restaurant_id, r.kind, r.start_date, r.end_date, r.status, coalesce(r.doctor_note, false),
         case when r.start_date > d then 'cancel' else 'cut' end
    from public.requests r
   where r.person_id = pid and r.kind <> 'swap' and r.status in ('approved', 'pending') and r.end_date > d
   order by r.start_date
$$;
revoke all on function app.last_day_hits(uuid, date) from public, anon, authenticated;

create or replace function public.last_day_preview(pid uuid, d date)
returns table (kind text, start_date date, end_date date, status text, action text, needs_reason boolean, hr_only boolean)
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare p public.people;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if d is null then return; end if;
  return query select h.kind, h.start_date, h.end_date, h.status, h.action,
                      (h.status = 'approved' and (h.kind = 'maternity' or (h.kind = 'sick' and h.doctor_note))),
                      (h.status = 'approved' and h.kind = 'maternity')
                 from app.last_day_hits(pid, d) h;
end $$;
revoke all on function public.last_day_preview(uuid, date) from public, anon;
grant execute on function public.last_day_preview(uuid, date) to authenticated;

-- the form saves the last day through this (row security of people applies), so a reason can go with it
create or replace function public.set_last_day(pid uuid, d date, p_reason text) returns void
language plpgsql security invoker set search_path to 'public', 'pg_temp' as $$
declare n int;
begin
  perform set_config('app.last_day_reason', coalesce(trim(p_reason), ''), true);
  update public.people set end_date = d where id = pid;
  get diagnostics n = row_count;
  perform set_config('app.last_day_reason', '', true);
  if n = 0 then raise exception 'You cannot change this person''s last day' using errcode = '42501'; end if;
end $$;
revoke all on function public.set_last_day(uuid, date, text) from public, anon;
grant execute on function public.set_last_day(uuid, date, text) to authenticated;

create or replace function app.guard_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare h record; why text := coalesce(current_setting('app.last_day_reason', true), '');
begin
  if auth.uid() is null or new.end_date is null or new.end_date is not distinct from old.end_date then return new; end if;
  for h in select * from app.last_day_hits(new.id, new.end_date) loop
    if h.status = 'approved' and h.kind = 'maternity' then
      if not app.is_group_hr() then
        raise exception 'Maternity leave runs to %. Only group HR sets a last day during it', to_char(h.end_date, 'DD.MM.YYYY') using errcode = '42501';
      end if;
      if length(why) < 10 then
        raise exception 'During maternity leave employment ends only if the employee resigns or agrees (ZOR art. 187). Write who asked and when (10 characters or more)'
          using errcode = '23514';
      end if;
    end if;
    if h.status = 'approved' and h.kind = 'sick' and h.doctor_note and length(why) < 10 then
      raise exception 'A sickness with a doctor''s note runs to %. Write why employment ends during it (10 characters or more)',
        to_char(h.end_date, 'DD.MM.YYYY') using errcode = '23514';
    end if;
    if h.status = 'approved' and exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id
                 and c.month >= date_trunc('month', greatest(new.end_date + 1, h.start_date))::date and c.month <= h.end_date) then
      raise exception 'Payroll for % is closed and an absence runs past that day. Choose a last day in an open month, or ask group HR to correct the absence first',
        to_char(greatest(new.end_date + 1, h.start_date), 'MM.YYYY') using errcode = '23514';
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists guard_last_day on public.people;
create trigger guard_last_day before update of end_date on public.people for each row execute function app.guard_last_day();

create or replace function app.cut_leave_at_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare back int := 0; cut int := 0; gone int := 0; sickmat int := 0; nm text; why text := nullif(current_setting('app.last_day_reason', true), '');
        txt_en text; txt_sr text;
begin
  if new.end_date is not distinct from old.end_date then return new; end if;
  perform set_config('app.correcting', 'on', true);
  perform set_config('app.leaving', 'on', true);
  -- 1 put back what an earlier last day cut, if nobody has changed it since
  with r as (
    update public.requests q set end_date = c.old_end, status = c.old_status, note = c.old_note
      from app.last_day_cuts c
     where c.person_id = new.id and q.id = c.request_id and q.end_date = c.new_end and q.status = c.new_status
    returning q.id)
  select count(*) into back from r;
  delete from app.last_day_cuts where person_id = new.id;
  -- 2 cut or cancel what runs past the new last day, and remember it
  if new.end_date is not null then
    select count(*) filter (where h.status = 'approved' and h.kind in ('sick', 'maternity')),
           count(*) filter (where h.action = 'cut'), count(*) filter (where h.action = 'cancel')
      into sickmat, cut, gone from app.last_day_hits(new.id, new.end_date) h;
    insert into app.last_day_cuts (person_id, request_id, old_end, old_status, old_note, new_end, new_status)
    select new.id, r.id, r.end_date, r.status, r.note,
           case when r.start_date > new.end_date then r.end_date else new.end_date end,
           case when r.start_date > new.end_date then 'cancelled' else r.status end
      from public.requests r join app.last_day_hits(new.id, new.end_date) h on h.request_id = r.id;
    update public.requests set end_date = new.end_date,
           note = left(concat_ws(' · ', nullif(note, ''), 'Ends with the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
     where id in (select request_id from app.last_day_cuts where person_id = new.id and new_status <> 'cancelled');
    update public.requests set status = 'cancelled',
           note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: after the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
     where id in (select request_id from app.last_day_cuts where person_id = new.id and new_status = 'cancelled');
  end if;
  perform set_config('app.leaving', 'off', true);
  perform set_config('app.correcting', 'off', true);
  if cut + gone + back = 0 then return new; end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'people', new.id::text, 'LAST DAY', jsonb_build_object('end_date', old.end_date),
          jsonb_build_object('end_date', new.end_date, 'reason', why, 'cut', cut, 'cancelled', gone, 'put_back', back));
  select full_name into nm from public.people where id = app.me();
  txt_en := case when new.end_date is null then 'Your last day was removed.' else 'Your last day is ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s leave or absence request(s) after it were shortened or cancelled.', cut + gone) else '' end
         || case when back > 0 then format(' %s earlier one(s) are back as they were.', back) else '' end;
  txt_sr := case when new.end_date is null then 'Vaš poslednji dan je uklonjen.' else 'Vaš poslednji dan je ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s zahtev(a) za odsustvo posle njega je skraćeno ili otkazano.', cut + gone) else '' end
         || case when back > 0 then format(' %s ranijih je vraćeno kako je bilo.', back) else '' end;
  if new.id <> app.me() then
    perform app.notify(new.id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from now())::bigint,
      'Your last day and your leave', txt_en, 'Vaš poslednji dan i odsustva', txt_sr, '#/me');
  end if;
  if sickmat > 0 or back > 0 then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from now())::bigint,
           'Last day changed during an absence',
           format('%s changed the last day of %s to %s. %s absence(s) cut or cancelled, %s put back.%s', coalesce(nm, 'Someone'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'none'), cut + gone, back, coalesce(' Reason: ' || why, '')),
           'Poslednji dan promenjen tokom odsustva',
           format('%s je promenio/la poslednji dan za %s na %s. Skraćeno ili otkazano: %s, vraćeno: %s.%s', coalesce(nm, 'Neko'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'nema'), cut + gone, back, coalesce(' Razlog: ' || why, '')),
           '#/person?id=' || new.id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> new.id
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists zz_cut_leave_at_last_day on public.people;
create trigger zz_cut_leave_at_last_day after update of end_date on public.people for each row execute function app.cut_leave_at_last_day();

-- B ---------------------------------------------------------------------------------------------------------
create or replace function public.set_child_birth_date(req uuid, d date) returns date
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests; f date; new_end date; o record;
begin
  if not app.is_group_hr() then raise exception 'Group HR sets the birth date' using errcode = '42501'; end if;
  select * into q from public.requests where id = req for update;
  if q.id is null or q.kind <> 'maternity' or q.status <> 'approved' then
    raise exception 'Only an approved maternity leave has a birth date' using errcode = '22023';
  end if;
  if d is null or d > (now() at time zone 'Europe/Belgrade')::date or d < q.start_date - 14 or d > q.start_date + 60 then
    raise exception 'Choose the birth date: from % to %, not in the future', to_char(q.start_date - 14, 'DD.MM.YYYY'),
      to_char(least(q.start_date + 60, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  f := app.maternity_floor(q.start_date, d);
  new_end := greatest(q.end_date, f);
  -- round 13: the longer leave may not run over other leave or worked days (they would be paid twice)
  if new_end > q.end_date then
    select r.kind, r.start_date, r.end_date into o from public.requests r
     where r.person_id = q.person_id and r.id <> q.id and r.kind <> 'swap' and r.status in ('approved', 'pending')
       and r.start_date <= new_end and r.end_date > q.end_date order by r.start_date limit 1;
    if found then
      raise exception 'With this birth date maternity leave runs to %, over % from % to %. Cancel or move that first, then add the birth date',
        to_char(new_end, 'DD.MM.YYYY'), replace(o.kind, '_', ' '), to_char(o.start_date, 'DD.MM.YYYY'), to_char(o.end_date, 'DD.MM.YYYY') using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.person_id = q.person_id and h.work_date > q.end_date and h.work_date <= new_end) then
      raise exception 'With this birth date maternity leave runs to %, but they worked after %. Ask group HR to check the dates',
        to_char(new_end, 'DD.MM.YYYY'), to_char(q.end_date, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  end if;
  perform set_config('app.birth_date', 'on', true);
  perform set_config('app.correcting', 'on', true);
  update public.requests set child_birth_date = d, end_date = new_end where id = q.id;
  perform set_config('app.correcting', 'off', true);
  perform set_config('app.birth_date', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, 'BIRTH DATE', jsonb_build_object('child_birth_date', q.child_birth_date, 'end_date', q.end_date),
          jsonb_build_object('child_birth_date', d, 'end_date', new_end));
  return new_end;
end $$;

-- C ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p record;
begin
  p_from := coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date);
  select * into p from public.people where id = pid for update;
  if p is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if pid = app.me() then raise exception 'You cannot transfer yourself' using errcode = '42501'; end if;
  if not (app.is_group_hr() or (app.can(p.restaurant_id, 'hr_records', 2) and app.can(new_rid, 'hr_records', 2))) then
    raise exception 'HR of both restaurants, or group HR, makes a transfer' using errcode = '42501';
  end if;
  if not app.outranks(pid, p.restaurant_id) then
    raise exception 'You cannot transfer someone at your level or above' using errcode = '42501';
  end if;
  if coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Move people on the day itself or a day already past. Put a reminder for a later date' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (p.restaurant_id, new_rid)
               and c.month >= date_trunc('month', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date))::date) then
    raise exception 'Payroll is already closed for that month. Choose a date in a month that is still open' using errcode = '23514';
  end if;
  -- head office (round 12): same employer, and only once every payroll month with their restaurant hours is closed,
  -- because head office has no contract hours and the open month would be priced again without them
  -- head office (round 13): from the 1st of a month, once the month before is closed, and with nothing left at the
  -- restaurant from that day (hours, absences, pay items): salary, sick pay and leave of the open month stay whole
  if app.is_head_office(new_rid) then
    if extract(day from coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date)) <> 1 then
      raise exception 'Move someone to head office from the 1st of a month: their restaurant pay then ends with a whole month' using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.person_id = pid
                 and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id
                                   and c.month = date_trunc('month', h.work_date)::date)
                 and h.work_date < p_from) then
      raise exception 'They have hours in a payroll month that is not closed yet (%). Move them to head office once that month is closed',
        (select to_char(min(h.work_date), 'DD.MM.YYYY') from public.hours h where h.person_id = pid and h.work_date < p_from
          and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id and c.month = date_trunc('month', h.work_date)::date))
        using errcode = '23514';
    end if;
    if not exists (select 1 from public.payroll_closes c where c.restaurant_id = p.restaurant_id
                     and c.month = (date_trunc('month', p_from) - interval '1 month')::date) then
      raise exception 'Close the % payroll first: their restaurant pay for it must go out before they move to head office',
        to_char(p_from - 1, 'MM.YYYY') using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.person_id = pid and h.work_date >= p_from) then
      raise exception 'They have hours from %. Head office has no hours: remove them or move them later', to_char(p_from, 'DD.MM.YYYY') using errcode = '23514';
    end if;
    if exists (select 1 from public.requests r where r.person_id = pid and r.kind <> 'swap' and r.status in ('approved', 'pending') and r.end_date >= p_from) then
      raise exception 'They have leave or an absence until %. Move them to head office after it ends, so the payroll file keeps it',
        (select to_char(max(r.end_date), 'DD.MM.YYYY') from public.requests r where r.person_id = pid and r.kind <> 'swap'
           and r.status in ('approved', 'pending') and r.end_date >= p_from) using errcode = '23514';
    end if;
    if exists (select 1 from public.pay_changes c where c.person_id = pid and c.status in ('approved', 'pending') and c.effective_date >= p_from) then
      raise exception 'They have a bonus, deduction or loan from %. Settle it at the restaurant first', to_char(p_from, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  elsif (select company_id from public.restaurants where id = new_rid) is distinct from p.employer_id
     or coalesce(new_employer, p.employer_id) is distinct from p.employer_id then
    raise exception 'A move to another company is a leave and a new start: put a last day here, then add them as a new starter at the new company' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  perform set_config('app.move_date', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date)::text, true);
  update public.people set restaurant_id = new_rid, department_id = new_dep, shift_lead = false,
         employer_id = case when app.is_head_office(new_rid) then employer_id
                            else coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id) end
   where id = pid;
  perform set_config('app.linking', 'off', true);
  perform set_config('app.move_date', '', true);
  -- access in the old restaurant ends the day before; team access moves with the person
  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id;
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $$;

-- D ---------------------------------------------------------------------------------------------------------
create or replace function public.set_sick_details(req uuid, p_note boolean, p_at_work boolean, p_reason text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests; why text := trim(coalesce(p_reason, '')); nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.kind <> 'sick' or q.status <> 'approved' then
    raise exception 'Only an approved sickness has these details' using errcode = '22023';
  end if;
  if not app.can_check_absence(q) or q.person_id = app.me() then
    raise exception 'HR or the GM above this person corrects a sickness' using errcode = '42501';
  end if;
  if coalesce(p_note, false) = coalesce(q.doctor_note, false) and coalesce(p_at_work, false) = coalesce(q.at_work, false) then return; end if;
  if length(why) < 10 then raise exception 'Write why this changes (10 characters or more)' using errcode = '23514'; end if;
  perform set_config('app.correcting', 'on', true);
  update public.requests set doctor_note = coalesce(p_note, false), at_work = coalesce(p_at_work, false),
         note = left(concat_ws(' · ', nullif(note, ''), 'Changed: ' || why), 500)
   where id = q.id;
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, 'SICK DETAILS', jsonb_build_object('doctor_note', q.doctor_note, 'at_work', q.at_work),
          jsonb_build_object('doctor_note', p_note, 'at_work', p_at_work, 'reason', why));
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'absence_corrected', q.id::text || ':sick:' || extract(epoch from now())::bigint, 'Sickness details changed',
         format('%s changed a sickness from %s: doctor''s note %s, injury at work %s. Reason: %s', coalesce(nm, 'Someone'), to_char(q.start_date, 'DD.MM.YYYY'),
                case when p_note then 'yes' else 'no' end, case when p_at_work then 'yes' else 'no' end, why),
         'Promenjeni podaci o bolovanju',
         format('%s je promenio/la bolovanje od %s: doznaka %s, povreda na radu %s. Razlog: %s', coalesce(nm, 'Neko'), to_char(q.start_date, 'DD.MM.YYYY'),
                case when p_note then 'da' else 'ne' end, case when p_at_work then 'da' else 'ne' end, why),
         '#/person?id=' || q.person_id
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text = 'group_hr'
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
  on conflict do nothing;
end $$;
revoke all on function public.set_sick_details(uuid, boolean, boolean, text) from public, anon;
grant execute on function public.set_sick_details(uuid, boolean, boolean, text) to authenticated;

-- E ---------------------------------------------------------------------------------------------------------
do $m$ begin
  if to_regprocedure('app.survey_results_core(uuid)') is null then
    alter function public.survey_results(uuid) set schema app;
    alter function app.survey_results(uuid) rename to survey_results_core;
  end if;
end $m$;
revoke all on function app.survey_results_core(uuid) from public, anon, authenticated;

create or replace function public.survey_results(sid uuid) returns jsonb
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare s public.surveys; j jsonb;
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can see staff surveys' using errcode = '42501'; end if;
  select * into s from public.surveys where id = sid;
  if found and not app.survey_open(s) and exists (select 1 from app.survey_inbox where survey_id = sid) then
    perform app.survey_flush();
  end if;
  j := app.survey_results_core(sid);
  if coalesce((j ->> 'open')::boolean, false) then
    j := j || jsonb_build_object('answered', (select count(*) from public.survey_done where survey_id = sid));
  end if;
  return j;
end $$;
revoke all on function public.survey_results(uuid) from public, anon;
grant execute on function public.survey_results(uuid) to authenticated;

create or replace function public.create_survey(p_title text, rid uuid, did uuid, p_closes date) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; n int; pid uuid; d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can send a staff survey' using errcode = '42501'; end if;
  if p_title is null or length(trim(p_title)) < 3 or length(trim(p_title)) > 80 then raise exception 'Give the survey a short name (3 to 80 characters)'; end if;
  if p_closes is null or p_closes < d or p_closes > d + 60 then raise exception 'The closing date must be between today and 60 days from now'; end if;
  if rid is not null and app.is_head_office(rid) then raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there'; end if;
  if did is not null and not exists (select 1 from public.departments where id = did and restaurant_id = rid) then
    raise exception 'Pick the restaurant of that department';
  end if;
  s.restaurant_id := rid; s.department_id := did;
  select count(*) into n from app.survey_people(s);
  if n < 5 then raise exception 'Fewer than 5 people would get this survey, so the answers could not stay anonymous. Choose a bigger group'; end if;
  insert into public.surveys (title, restaurant_id, department_id, closes_on, created_by, invited)
  values (trim(p_title), rid, did, p_closes, app.me(), n) returning * into s;
  for pid in select * from app.survey_people(s) loop
    perform app.notify(pid, 'survey', s.id::text, 'A short anonymous survey', s.title || ': 5 questions, about 2 minutes. Owners and HR only ever see totals for groups of 5 or more, after it closes.',
      'Kratka anonimna anketa', s.title || ': 5 pitanja, oko 2 minuta. Vlasnici i HR vide samo zbirne rezultate za grupe od 5 ili više, posle zatvaranja.', '#/survey?id=' || s.id);
  end loop;
  return s.id;
end $$;
create or replace function public.app_min_version() returns int language sql immutable as $$ select 51 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
