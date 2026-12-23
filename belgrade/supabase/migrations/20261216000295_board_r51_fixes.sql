-- Board round 51 (23 Dec). "Did not come to work": only up to today, the person hears when the record changes, one full stop in Serbian.
-- No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000295'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000295 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION app.leave_letter_sync()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare cur record; live boolean; dat jsonb; v int; cid uuid;
begin
  if new.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') then return null; end if;
  select * into cur from public.leave_letters where request_id = new.id and voided_at is null;
  live := found;
  if live and (new.status <> 'approved' or new.start_date::text <> cur.data ->> 'start'
                             or new.end_date::text <> cur.data ->> 'end') then
    update public.leave_letters set voided_at = now(),
           void_reason = case when new.status <> 'approved' then 'Leave ' || new.status else 'Dates corrected' end
     where id = cur.id;
    live := false;
  end if;
  if new.status = 'approved' and not live then
    dat := app.leave_letter_data(new.id);
    if dat is null then
      if tg_op = 'INSERT' and new.reason = 'Did not come to work' then
        perform app.notify(new.person_id, 'leave_letter', new.id::text || ':absent', 'Absence without pay recorded',
          format('Did not come to work, from %s to %s. If this is wrong, tell your manager or HR.', to_char(new.start_date, 'DD.MM.YYYY'), to_char(new.end_date, 'DD.MM.YYYY')),
          'Upisan je izostanak bez plate',
          format('Nedolazak na posao, od %s do %s Ako nije tačno, javi menadžeru ili HR-u.', to_char(new.start_date, 'DD.MM.YYYY.'), to_char(new.end_date, 'DD.MM.YYYY.')), '#/leave');
      end if;
      return null;
    end if;
    select coalesce(max(version), 0) + 1 into v from public.leave_letters where request_id = new.id;
    select coalesce(p.employer_id, r.company_id) into cid from public.people p join public.restaurants r on r.id = new.restaurant_id where p.id = new.person_id;
    insert into public.leave_letters (request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
    values (new.id, v, new.person_id, new.restaurant_id, cid,
            upper(left(new.id::text, 8)) || case when v > 1 then '/' || v else '' end,
            dat, encode(digest(dat::text, 'sha256'), 'hex'));
    -- entered already approved: no approval notice goes out, so say the decision is ready
    if tg_op = 'INSERT' then
      perform app.notify(new.person_id, 'leave_letter', new.id::text || ':letter:' || v, 'Your leave decision is ready',
        'Open it and confirm you received it.', 'Rešenje o odsustvu je spremno', 'Otvori ga i potvrdi prijem.', '#/letter?id=' || new.id);
    end if;
  end if;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if p_kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    raise exception 'Choose sickness or a kind of leave' using errcode = '22023';
  end if;
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if p_kind = 'unpaid_leave' and trim(reason_text) = 'Did not come to work' and d_to > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Record this only up to today' using errcode = '22023';
  end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  if d_from < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  -- sickness may cover a day they went home sick (that day's hours are paid as work); leave may not cover days worked
  worked := app.leave_worked_days(pid, p_kind, d_from, d_to);
  if worked is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', worked using errcode = '23514';
  end if;
  rid := app.home_on(pid, d_from);
  if rid is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  perform set_config('app.hr_late', 'on', true);
  if p_birth is not null and (p_kind <> 'maternity' or p_birth > (now() at time zone 'Europe/Belgrade')::date or p_birth < d_from - 14 or p_birth > d_from + 60) then
    raise exception 'Choose the birth date: from % to %, not in the future', to_char(d_from - 14, 'DD.MM.YYYY'),
      to_char(least(d_from + 60, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text));
  return nid;
end $function$;

CREATE OR REPLACE FUNCTION public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; home uuid; a date; b date; shorter boolean; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  -- a sickness with a doctor's note is cut short only with a real reason (e.g. the date the doctor closed it); group HR is told
  shorter := q.kind = 'sick' and coalesce(q.doctor_note, false) and (p_cancel or p_end < q.end_date or p_start > q.start_date);
  if shorter and length(trim(why)) < 10 then
    raise exception 'A sickness with a doctor''s note is shortened only with the reason, e.g. the day the doctor closed the sick note' using errcode = '23514';
  end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR corrects a maternity leave' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not p_cancel and p_end < q.end_date and p_end < app.maternity_floor(p_start, q.child_birth_date) then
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
  if q.kind in ('sick', 'maternity') or q.reason = 'Did not come to work' then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (q.person_id, 'absence_corrected', q.id::text || ':' || extract(epoch from now())::bigint,
            'An absence record changed', 'An absence record changed. Open the app.',
            'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/leave')
    on conflict do nothing;
  end if;
  if shorter then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', q.id::text || ':hr:' || extract(epoch from now())::bigint,
           'An absence record changed', 'An absence record changed. Open the app.',
           'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/person?id=' || q.person_id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
    on conflict do nothing;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $function$;

commit;
