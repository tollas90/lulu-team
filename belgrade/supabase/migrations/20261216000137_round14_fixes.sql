-- Round 14 fixes (panel of 300, 17 Dec).
-- A Last day, both ways: the rules now look at the earlier of the old and the new last day, so moving it later or
--   clearing it (which puts cut leave back) needs the same care as setting it. A change that reaches a closed payroll
--   month needs group HR and a reason (it then shows as a correction in the next file); during maternity leave group
--   HR and a reason; during a certified sickness a reason. Leave is put back only where nothing else has been booked
--   since (no day paid twice). last_day_rule(pid, d) tells the screen what a change needs.
-- B No new or changed request may run past the person's last day.
-- C set_sick_details: a sickness in a closed payroll month or a locked week is changed by group HR only, and the
--   employee is told.
-- D Head office: rows dated before a move to head office are judged by where the person worked on that day, so late
--   corrections for the restaurant months still go in; the payroll number is kept.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000137'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000137 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
-- what changing the last day from o to n needs: closed (first closed month reached), maternity, certified sickness
create or replace function app.last_day_needs(pid uuid, o date, n date)
returns table (closed date, maternity boolean, sick_note boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with d as (select least(coalesce(o, n), coalesce(n, o)) as d0)
  select (select min(c.month) from public.payroll_closes c, d
           where d.d0 is not null and c.month >= date_trunc('month', d.d0)::date
             and c.restaurant_id in (select p.restaurant_id from public.people p where p.id = pid
                                     union select r.restaurant_id from public.requests r where r.person_id = pid and r.end_date >= d.d0)),
         exists (select 1 from public.requests r, d where r.person_id = pid and r.kind = 'maternity' and d.d0 is not null
                   and ((r.status = 'approved' and r.end_date > d.d0)
                        or r.id in (select c.request_id from app.last_day_cuts c where c.person_id = pid))),
         exists (select 1 from public.requests r, d where r.person_id = pid and r.kind = 'sick' and coalesce(r.doctor_note, false) and d.d0 is not null
                   and ((r.status = 'approved' and r.end_date > d.d0)
                        or r.id in (select c.request_id from app.last_day_cuts c where c.person_id = pid)))
$$;
revoke all on function app.last_day_needs(uuid, date, date) from public, anon, authenticated;

create or replace function public.last_day_rule(pid uuid, d date) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare p public.people; x record;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select * into x from app.last_day_needs(pid, p.end_date, d);
  return jsonb_build_object('closed', to_char(x.closed, 'MM.YYYY'), 'maternity', x.maternity, 'sick_note', x.sick_note,
    'hr_only', x.closed is not null or x.maternity, 'reason', x.closed is not null or x.maternity or x.sick_note,
    'back', (select count(*) from app.last_day_cuts c where c.person_id = pid));
end $$;
revoke all on function public.last_day_rule(uuid, date) from public, anon;
grant execute on function public.last_day_rule(uuid, date) to authenticated;

create or replace function app.guard_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare x record; why text := coalesce(current_setting('app.last_day_reason', true), '');
begin
  if auth.uid() is null or new.end_date is not distinct from old.end_date then return new; end if;
  select * into x from app.last_day_needs(new.id, old.end_date, new.end_date);
  if x.closed is not null then
    if not app.is_group_hr() then
      raise exception 'Payroll for % is closed and this last day changes it. Group HR changes it, with a reason', to_char(x.closed, 'MM.YYYY') using errcode = '42501';
    end if;
    if length(why) < 10 then
      raise exception 'This last day changes the closed payroll for %. Write why (10 characters or more): it goes to the payroll provider as a correction',
        to_char(x.closed, 'MM.YYYY') using errcode = '23514';
    end if;
  end if;
  if x.maternity then
    if not app.is_group_hr() then
      raise exception 'This last day changes a maternity leave. Only group HR changes it' using errcode = '42501';
    end if;
    if length(why) < 10 then
      raise exception 'During maternity leave employment ends only if the employee resigns or agrees (ZOR art. 187). Write who asked and when (10 characters or more)'
        using errcode = '23514';
    end if;
  end if;
  if x.sick_note and length(why) < 10 then
    raise exception 'This last day changes a sickness with a doctor''s note. Write why (10 characters or more)' using errcode = '23514';
  end if;
  return new;
end $$;

create or replace function app.cut_leave_at_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare back int := 0; kept int := 0; cut int := 0; gone int := 0; sickmat int := 0; nm text; why text := nullif(current_setting('app.last_day_reason', true), '');
        txt_en text; txt_sr text;
begin
  if new.end_date is not distinct from old.end_date then return new; end if;
  perform set_config('app.correcting', 'on', true);
  perform set_config('app.leaving', 'on', true);
  -- 1 put back what an earlier last day cut, if nobody has changed it since and nothing else is booked on those days
  with r as (
    update public.requests q set end_date = c.old_end, status = c.old_status, note = c.old_note
      from app.last_day_cuts c
     where c.person_id = new.id and q.id = c.request_id and q.end_date = c.new_end and q.status = c.new_status
       and not exists (select 1 from public.requests o where o.person_id = q.person_id and o.id <> q.id and o.kind <> 'swap'
                         and o.status in ('approved', 'pending')
                         and o.id not in (select c2.request_id from app.last_day_cuts c2 where c2.person_id = new.id)
                         and o.start_date <= c.old_end
                         and o.end_date >= case when c.new_status = 'cancelled' then q.start_date else c.new_end + 1 end)
    returning q.id)
  select count(*) into back from r;
  select count(*) - back into kept from app.last_day_cuts where person_id = new.id;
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
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'people', new.id::text, 'LAST DAY', jsonb_build_object('end_date', old.end_date),
          jsonb_build_object('end_date', new.end_date, 'reason', why, 'cut', cut, 'cancelled', gone, 'put_back', back, 'not_put_back', kept));
  if cut + gone + back + kept = 0 then return new; end if;
  select full_name into nm from public.people where id = app.me();
  txt_en := case when new.end_date is null then 'Your last day was removed.' else 'Your last day is ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s leave or absence request(s) after it were shortened or cancelled.', cut + gone) else '' end
         || case when back > 0 then format(' %s earlier one(s) are back as they were.', back) else '' end
         || case when kept > 0 then format(' %s could not come back because other leave is booked on those days: ask your manager.', kept) else '' end;
  txt_sr := case when new.end_date is null then 'Vaš poslednji dan je uklonjen.' else 'Vaš poslednji dan je ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s zahtev(a) za odsustvo posle njega je skraćeno ili otkazano.', cut + gone) else '' end
         || case when back > 0 then format(' %s ranijih je vraćeno kako je bilo.', back) else '' end
         || case when kept > 0 then format(' %s nije moglo da se vrati jer je u te dane upisano drugo odsustvo: pitajte menadžera.', kept) else '' end;
  if new.id <> app.me() then
    perform app.notify(new.id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from clock_timestamp())::bigint,
      'Your last day and your leave', txt_en, 'Vaš poslednji dan i odsustva', txt_sr, '#/me');
  end if;
  if sickmat > 0 or back > 0 or kept > 0 then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from clock_timestamp())::bigint,
           'Last day changed during an absence',
           format('%s changed the last day of %s to %s. %s absence(s) cut or cancelled, %s put back, %s not put back (other leave booked).%s', coalesce(nm, 'Someone'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'none'), cut + gone, back, kept, coalesce(' Reason: ' || why, '')),
           'Poslednji dan promenjen tokom odsustva',
           format('%s je promenio/la poslednji dan za %s na %s. Skraćeno ili otkazano: %s, vraćeno: %s, nije vraćeno: %s.%s', coalesce(nm, 'Neko'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'nema'), cut + gone, back, kept, coalesce(' Razlog: ' || why, '')),
           '#/person?id=' || new.id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> new.id
    on conflict do nothing;
  end if;
  return new;
end $$;

-- B ---------------------------------------------------------------------------------------------------------
create or replace function app.guard_requests_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e date;
begin
  if new.kind = 'swap' or new.status not in ('approved', 'pending') or current_setting('app.correcting', true) = 'on' then return new; end if;
  select end_date into e from public.people where id = new.person_id;
  if e is not null and new.end_date > e then
    raise exception 'Their last day is %. Leave and absences end by then', to_char(e, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_requests_last_day on public.requests;
create trigger guard_requests_last_day before insert or update of start_date, end_date, status on public.requests
  for each row execute function app.guard_requests_last_day();

-- C ---------------------------------------------------------------------------------------------------------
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
  if not app.is_group_hr() and (
       exists (select 1 from public.payroll_closes c where c.restaurant_id = q.restaurant_id
                 and c.month >= date_trunc('month', q.start_date)::date and c.month <= q.end_date)
       or app.request_in_locked_week(q.restaurant_id, q.start_date, q.end_date) is not null) then
    raise exception 'This sickness is in a closed payroll month or a locked week. Group HR changes it' using errcode = '42501';
  end if;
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
  select distinct ra.person_id, 'absence_corrected', q.id::text || ':sick:' || extract(epoch from clock_timestamp())::bigint, 'Sickness details changed',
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
  perform app.notify(q.person_id, 'absence_corrected', q.id::text || ':sickme:' || extract(epoch from clock_timestamp())::bigint, 'Your sickness was corrected',
    format('Your sickness from %s: doctor''s note %s, injury at work %s. Reason: %s', to_char(q.start_date, 'DD.MM.YYYY'),
           case when p_note then 'yes' else 'no' end, case when p_at_work then 'yes' else 'no' end, why),
    'Vaše bolovanje je ispravljeno',
    format('Vaše bolovanje od %s: doznaka %s, povreda na radu %s. Razlog: %s', to_char(q.start_date, 'DD.MM.YYYY'),
           case when p_note then 'da' else 'ne' end, case when p_at_work then 'da' else 'ne' end, why), '#/me');
end $$;

-- D ---------------------------------------------------------------------------------------------------------
create or replace function app.guard_head_office() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare
  j jsonb := to_jsonb(new);
  o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  rid uuid := nullif(j ->> 'restaurant_id', '')::uuid;
  pid uuid := nullif(j ->> 'person_id', '')::uuid;
  d date := coalesce(nullif(j ->> 'work_date', ''), nullif(j ->> 'start_date', ''), nullif(j ->> 'effective_date', ''), nullif(j ->> 'week_start', ''))::date;
begin
  if tg_op = 'UPDATE' and (j ->> 'restaurant_id') is not distinct from (o ->> 'restaurant_id')
     and (j ->> 'person_id') is not distinct from (o ->> 'person_id') then
    return new;
  end if;
  -- a row dated before a move to head office belongs to where they worked that day (round 14: late corrections)
  if (rid is not null and app.is_head_office(rid))
     or (pid is not null and case when d is not null then app.is_head_office(app.home_on(pid, d)) else app.at_head_office(pid) end) then
    raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there' using errcode = '23514';
  end if;
  return new;
end $$;

create or replace function app.head_office_people() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.is_head_office(new.restaurant_id) then return new; end if;
  if tg_op = 'UPDATE' and new.restaurant_id is distinct from old.restaurant_id then
    if exists (select 1 from public.shifts s where s.person_id = new.id and s.work_date >= (now() at time zone 'Europe/Belgrade')::date) then
      raise exception 'This person still has shifts to come. Remove them from the rota first, then move them to head office' using errcode = '23514';
    end if;
    if exists (select 1 from public.clock_entries c where c.person_id = new.id and c.out_at is null) then
      raise exception 'This person is clocked in. Clock them out first, then move them to head office' using errcode = '23514';
    end if;
  end if;
  new.off_rota := true;
  new.week_hours := null;
  new.annual_leave_days := null;
  new.probation_end := null;
  new.contract_end := null;
  new.no_nights_until := null;
  -- the payroll number stays: corrections for their restaurant months still go out under it (round 14)
  new.hr_pending := false;
  new.agency := false;
  new.shift_lead := false;
  return new;
end $$;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 52 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
