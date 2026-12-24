-- Five boards, round 62: a colleague can refuse a swap; a PIN person can get an email; a former manager a PIN; a stopped loan counts only months they were paid;
-- a closed day is not filled from the rota. No existing row is changed.
begin;
CREATE OR REPLACE FUNCTION app.guard_requests_decide()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason, new.checked_days, new.at_work, new.child_birth_date)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason, old.checked_days, old.at_work, old.child_birth_date) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  -- a doctor's note is only ever ticked; taking it away goes through a correction by HR or the GM (round 12)
  if coalesce(old.doctor_note, false) and not coalesce(new.doctor_note, false) then
    raise exception 'A doctor''s note once recorded stays. HR or the GM corrects the sickness with a reason' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late()
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved')
     and not coalesce(old.kind = 'swap' and old.status = 'pending' and new.status = 'declined' and old.swap_person_id = app.me(), false) then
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
end $function$;
CREATE OR REPLACE FUNCTION public.decline_swap(req uuid, why text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  update public.requests set status = 'declined', decline_reason = coalesce(nullif(trim(why), ''), 'Your colleague cannot take this shift')
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
  -- they had agreed and changed their mind: the managers have nothing to approve any more
  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'swap_approve' and ref = req::text;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can add an email address' using errcode = '42501';
    end if;
    new.user_id := null;
    return new;
  end if;
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if old.id = app.me() and not app.is_owner()
     and row(new.restaurant_id, new.department_id, new.full_name, new.employment_type, new.start_date, new.end_date,
             new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth, new.no_nights_until, new.job_title)
         is distinct from
         row(old.restaurant_id, old.department_id, old.full_name, old.employment_type, old.start_date, old.end_date,
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title)
     or (old.id = app.me() and not app.is_owner() and new.work_days is distinct from old.work_days) then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.end_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.no_nights_until, new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.end_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.no_nights_until, old.employment_type, old.work_days) then
    raise exception 'Start date, last day, leave days, contract, date of birth and working days are changed by HR' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me()
       and not exists (select 1 from auth.users u where u.id = old.user_id and u.email like 'staff-%@pin.lafayette.rs') then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION public.set_pin(pid uuid, pin text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.can(rid, 'rota_edit', 2) or app.can(rid, 'hr_records', 1)) then raise exception 'Only a manager can set a PIN'; end if;
  if exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)) then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs')
     and not exists (select 1 from public.staff_pins sp where sp.person_id = pid) then
    -- a manager who is back on the floor: HR gives a PIN, and their next sign-in is the PIN one again (round 62)
    if not app.can(rid, 'hr_records', 2) then
      raise exception 'Only HR can give a PIN to someone who was a manager' using errcode = '42501';
    end if;
    perform set_config('app.linking', 'on', true);
    update public.people set user_id = null where id = pid;
    perform set_config('app.linking', 'off', true);
  end if;
  if pin !~ '^[0-9]{6}$' then raise exception 'A PIN is 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%'
     or pin ~ '^(\d\d)\1\1$' or pin ~ '^(\d\d\d)\1$' then
    raise exception 'That PIN is too easy to guess';
  end if;
  if uid is not null and not app.can(rid, 'hr_records', 2) then
    raise exception 'Only HR can reset the PIN of someone who already signs in' using errcode = '42501';
  end if;
  insert into public.staff_pins (person_id, pin_hash, must_change, failed, locked_until, set_at, set_by, is_reset)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me(), uid is not null)
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, must_change = true, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by, is_reset = excluded.is_reset;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, case when uid is null then 'SET PIN' else 'RESET PIN' end,
          jsonb_build_object('person_id', pid, 'signed_in_before', uid is not null));
  -- a reset signs the person out everywhere
  if uid is not null and to_regclass('auth.sessions') is not null then
    execute 'delete from auth.sessions where user_id = $1' using uid;
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.stop_pay_item(item uuid, why text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c record; home uuid; nm text; whose text; m date; k int := 0; paid numeric; o uuid; t date := (now() at time zone 'Europe/Belgrade')::date; msg_en text; msg_sr text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or an owner stops a pay item' using errcode = '42501'; end if;
  select * into c from public.pay_changes where id = item for update;
  if c is null then raise exception 'Pay item not found' using errcode = 'P0002'; end if;
  if c.kind = 'rate_change' or c.status <> 'approved' then raise exception 'Only an approved pay item can be stopped' using errcode = '23514'; end if;
  if c.person_id = app.me() or not app.outranks(c.person_id, c.restaurant_id) then raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501'; end if;
  if c.requested_by = app.me() then raise exception 'You asked for this item, so someone else stops it' using errcode = '42501'; end if;
  if length(trim(coalesce(why, ''))) < 3 then raise exception 'Give a reason' using errcode = '23514'; end if;
  select restaurant_id, full_name into home, whose from public.people where id = c.person_id;
  -- months already sent to payroll
  m := date_trunc('month', c.effective_date)::date;
  while exists (select 1 from public.payroll_closes x where x.restaurant_id = home and x.month = m) loop
    -- only a month whose file had them: not the ones closed after they left or while they were away (round 62)
    if not exists (select 1 from public.payroll_snapshots s where s.restaurant_id = home and s.month = m)
       or exists (select 1 from public.payroll_snapshots s, jsonb_array_elements(s.rows_json) j where s.restaurant_id = home and s.month = m and j ->> 'person_id' = c.person_id::text) then k := k + 1; end if;
    m := (m + interval '1 month')::date;
  end loop;
  paid := least(c.amount, k * coalesce(c.monthly_installment, c.amount));
  if paid >= c.amount then raise exception 'This item is already in a closed payroll. Put the difference in as a new pay item' using errcode = '23514'; end if;
  select full_name into nm from public.people where id = app.me();
  perform set_config('app.stop_item', item::text, true);
  update public.pay_changes set status = case when paid = 0 then 'rejected' else status end, amount = case when paid = 0 then amount else paid end,
         note = trim(coalesce(note, '') || format(' (Stopped / Zaustavljeno %s, %s: %s. %s RSD)', to_char(t, 'DD.MM.YYYY'), nm, trim(why), to_char(c.amount, 'FM999999999990')))
   where id = item;
  perform set_config('app.stop_item', '', true);
  msg_en := format('%s stopped a pay item of %s: %s RSD from %s. Reason: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  msg_sr := format('%s je zaustavio/la stavku zarade za %s: %s RSD od %s. Razlog: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  for o in select x from app.owner_ids(c.restaurant_id) x where x <> c.person_id union select c.requested_by where c.requested_by <> c.person_id loop
    perform app.notify(o, 'pay_item_stopped', item::text, 'Pay item stopped', msg_en, 'Stavka zarade zaustavljena', msg_sr, '#/person?id=' || c.person_id || '&section=pay');
  end loop;
  return case when paid = 0 then 'removed' else 'ended' end;
end $function$;
CREATE OR REPLACE FUNCTION public.hours_from_rota(rid uuid, d date)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  if exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d and c.closed_all_day) then
    raise exception 'This day is closed all day. Add only the people who really worked' using errcode = '23514';
  end if;
  -- only shifts that are over, and only people who did not clock that day: the clock speaks for the others
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and s.end_at <= (now() at time zone 'Europe/Belgrade')
    and not exists (select 1 from public.people p where p.id = s.person_id and p.end_date < d)
    and not exists (select 1 from public.clock_entries c where c.person_id = s.person_id and c.work_date = d)
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $function$;
CREATE OR REPLACE FUNCTION public.set_doctor_note_file(req uuid, path text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if not coalesce(r.person_id = app.me() or app.is_hr_role(), false) then
    raise exception 'Only the person or group HR adds the doctor''s note' using errcode = '42501';
  end if;
  if path not like r.restaurant_id::text || '/' || r.person_id::text || '/%' or not app.storage_has('sick-notes', path) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  if lower(path) !~ '\.(jpg|jpeg|png|webp|pdf)$' then raise exception 'A doctor''s note is a photo or a PDF' using errcode = '22023'; end if;
  if r.doctor_note_file is distinct from path then perform app.queue_delete('sick-notes', r.doctor_note_file); end if;
  update public.requests set doctor_note_file = path, doctor_note = coalesce(app.is_hr_role() and r.person_id <> app.me(), false) where id = req;
  -- H4: a self-upload waits for group HR
  if r.person_id = app.me() then
    perform app.notify(ra.person_id, 'doctor_note', req::text || ':' || extract(epoch from now())::bigint, 'Doctor''s note to check',
      'Open Tasks to accept it or ask for a new one.', 'Proveri lekarsku doznaku', 'Otvori Zadatke: prihvati je ili zatraži novu.', '#/tasks')
      from (select distinct person_id from public.role_assignments x where x.role::text = 'group_hr' and app.role_live(x) and x.person_id <> app.me()) ra;
  end if;
end $function$;
commit;
