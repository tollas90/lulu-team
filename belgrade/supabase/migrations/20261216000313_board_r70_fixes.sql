-- Five boards, round 70: the clock starts on the restaurant of today's shift; an injury at work can be recorded late at 100%;
-- a second job is at most a third of full time; the first card terminal figures stay on record. No existing row is changed.
begin;
insert into public.law_switches (key) values ('second') on conflict (key) do nothing;
-- a second job is at most a third of full time (Art. 202); Group HR can switch the rule per restaurant like the others
create or replace function app.guard_part_time_hours() returns trigger language plpgsql set search_path to 'public', 'pg_temp' as $function$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.contract_type not in ('part_time', 'supplementary')
     or (tg_op = 'UPDATE' and old.contract_type is not distinct from new.contract_type and old.week_hours is not distinct from new.week_hours) then
    return new;
  end if;
  if new.contract_type = 'supplementary'
     and (coalesce(new.week_hours, 40) >= 40 or (new.week_hours > 13.5 and app.law('second', new.restaurant_id))) then
    raise exception 'A second job needs its hours a week: at most a third of full time, about 13 (Art. 202)' using errcode = '23514';
  end if;
  if new.contract_type = 'part_time' and coalesce(new.week_hours, 40) >= 40 then
    raise exception 'A part-time contract needs its hours a week, under 40' using errcode = '23514';
  end if;
  return new;
end $function$;
-- an injury at work recorded late is paid at 100%, like one recorded on Requests
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text; injury boolean := p_kind = 'work_injury';
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if injury then p_kind := 'sick'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date, at_work)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth, injury)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text, 'at_work', injury));
  return nid;
end $function$;
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text; injury boolean := p_kind = 'work_injury';
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if injury then p_kind := 'sick'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date, at_work)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth, injury)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text, 'at_work', injury));
  return nid;
end $function$;
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text; injury boolean := p_kind = 'work_injury';
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if injury then p_kind := 'sick'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date, at_work)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth, injury)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text, 'at_work', injury));
  return nid;
end $function$;
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text; injury boolean := p_kind = 'work_injury';
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if injury then p_kind := 'sick'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date, at_work)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth, injury)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text, 'at_work', injury));
  return nid;
end $function$;
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text DEFAULT NULL::text, p_birth date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; nid uuid; worked text; injury boolean := p_kind = 'work_injury';
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if injury then p_kind := 'sick'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date, at_work)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth, injury)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text, 'at_work', injury));
  return nid;
end $function$;
-- the first card terminal total and card difference stay on record when a close is corrected
alter table public.daily_closes add column if not exists original_terminal numeric(14,2), add column if not exists original_card_diff numeric(14,2);
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
  gap numeric; col text;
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
  -- round 39: when it was closed and what it said first are the app's own record, never the sender's
  if tg_op = 'UPDATE' then
    new.closed_at := old.closed_at; new.changed_after_close := old.changed_after_close; new.original_cash_diff := old.original_cash_diff;
    new.original_sales := old.original_sales; new.original_cash := old.original_cash; new.original_card := old.original_card;
    new.original_terminal := old.original_terminal; new.original_card_diff := old.original_card_diff;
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
     then
    raise exception 'The witness must have clocked in that day, or be a manager' using errcode = '23514';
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
    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then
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
    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = 'INSERT' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'A day with no sales needs a witness who is not the closer' using errcode = '23514';
  end if;
  if new.report_file is null and not new.closed_all_day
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
    -- a reason added later is free; rewording one already saved counts as a change (round 39)
    foreach col in array array['diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'pay_gap_reason', 'other_payments_note'] loop
      if coalesce(trim(to_jsonb(old) ->> col), '') <> '' then skip := array_remove(skip, col); end if;
    end loop;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or not app.may_approve_close(new.edit_approver_id, new.restaurant_id) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      -- a day corrected before these two were kept has no first card figure: it stays empty rather than showing a later one
      if not coalesce(old.changed_after_close, false) then
        new.original_terminal := old.card_terminal; new.original_card_diff := old.card_diff;
      end if;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;
    new.original_terminal := null; new.original_card_diff := null;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
  gap numeric; col text;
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
  -- round 39: when it was closed and what it said first are the app's own record, never the sender's
  if tg_op = 'UPDATE' then
    new.closed_at := old.closed_at; new.changed_after_close := old.changed_after_close; new.original_cash_diff := old.original_cash_diff;
    new.original_sales := old.original_sales; new.original_cash := old.original_cash; new.original_card := old.original_card;
    new.original_terminal := old.original_terminal; new.original_card_diff := old.original_card_diff;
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
     then
    raise exception 'The witness must have clocked in that day, or be a manager' using errcode = '23514';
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
    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then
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
    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = 'INSERT' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'A day with no sales needs a witness who is not the closer' using errcode = '23514';
  end if;
  if new.report_file is null and not new.closed_all_day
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
    -- a reason added later is free; rewording one already saved counts as a change (round 39)
    foreach col in array array['diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'pay_gap_reason', 'other_payments_note'] loop
      if coalesce(trim(to_jsonb(old) ->> col), '') <> '' then skip := array_remove(skip, col); end if;
    end loop;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or not app.may_approve_close(new.edit_approver_id, new.restaurant_id) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      -- a day corrected before these two were kept has no first card figure: it stays empty rather than showing a later one
      if not coalesce(old.changed_after_close, false) then
        new.original_terminal := old.card_terminal; new.original_card_diff := old.card_diff;
      end if;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;
    new.original_terminal := null; new.original_card_diff := null;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
  gap numeric; col text;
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
  -- round 39: when it was closed and what it said first are the app's own record, never the sender's
  if tg_op = 'UPDATE' then
    new.closed_at := old.closed_at; new.changed_after_close := old.changed_after_close; new.original_cash_diff := old.original_cash_diff;
    new.original_sales := old.original_sales; new.original_cash := old.original_cash; new.original_card := old.original_card;
    new.original_terminal := old.original_terminal; new.original_card_diff := old.original_card_diff;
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
     then
    raise exception 'The witness must have clocked in that day, or be a manager' using errcode = '23514';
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
    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then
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
    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = 'INSERT' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'A day with no sales needs a witness who is not the closer' using errcode = '23514';
  end if;
  if new.report_file is null and not new.closed_all_day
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
    -- a reason added later is free; rewording one already saved counts as a change (round 39)
    foreach col in array array['diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'pay_gap_reason', 'other_payments_note'] loop
      if coalesce(trim(to_jsonb(old) ->> col), '') <> '' then skip := array_remove(skip, col); end if;
    end loop;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or not app.may_approve_close(new.edit_approver_id, new.restaurant_id) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      -- a day corrected before these two were kept has no first card figure: it stays empty rather than showing a later one
      if not coalesce(old.changed_after_close, false) then
        new.original_terminal := old.card_terminal; new.original_card_diff := old.card_diff;
      end if;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;
    new.original_terminal := null; new.original_card_diff := null;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
  gap numeric; col text;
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
  -- round 39: when it was closed and what it said first are the app's own record, never the sender's
  if tg_op = 'UPDATE' then
    new.closed_at := old.closed_at; new.changed_after_close := old.changed_after_close; new.original_cash_diff := old.original_cash_diff;
    new.original_sales := old.original_sales; new.original_cash := old.original_cash; new.original_card := old.original_card;
    new.original_terminal := old.original_terminal; new.original_card_diff := old.original_card_diff;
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
     then
    raise exception 'The witness must have clocked in that day, or be a manager' using errcode = '23514';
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
    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then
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
    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = 'INSERT' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'A day with no sales needs a witness who is not the closer' using errcode = '23514';
  end if;
  if new.report_file is null and not new.closed_all_day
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
    -- a reason added later is free; rewording one already saved counts as a change (round 39)
    foreach col in array array['diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'pay_gap_reason', 'other_payments_note'] loop
      if coalesce(trim(to_jsonb(old) ->> col), '') <> '' then skip := array_remove(skip, col); end if;
    end loop;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or not app.may_approve_close(new.edit_approver_id, new.restaurant_id) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      -- a day corrected before these two were kept has no first card figure: it stays empty rather than showing a later one
      if not coalesce(old.changed_after_close, false) then
        new.original_terminal := old.card_terminal; new.original_card_diff := old.card_diff;
      end if;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;
    new.original_terminal := null; new.original_card_diff := null;
  end if;
  return new;
end $function$;
create or replace function app.money_text(o daily_closes, n daily_closes, lang text) returns text language sql immutable set search_path to 'public', 'pg_temp' as $function$
  select concat_ws(' · ',
    case when n.net_sales is distinct from o.net_sales then (case lang when 'sr' then 'promet ' else 'sales ' end) || to_char(round(o.net_sales), 'FM999,999,999,990') || ' → ' || to_char(round(n.net_sales), 'FM999,999,999,990') || ' RSD' end,
    case when n.cash_counted is distinct from o.cash_counted then (case lang when 'sr' then 'gotovina ' else 'cash ' end) || to_char(round(o.cash_counted), 'FM999,999,999,990') || ' → ' || to_char(round(n.cash_counted), 'FM999,999,999,990') || ' RSD' end,
    case when n.card_payments is distinct from o.card_payments then (case lang when 'sr' then 'kartice ' else 'cards ' end) || to_char(round(o.card_payments), 'FM999,999,999,990') || ' → ' || to_char(round(n.card_payments), 'FM999,999,999,990') || ' RSD' end,
    case when n.card_terminal is distinct from o.card_terminal then 'terminal ' || coalesce(to_char(round(o.card_terminal), 'FM999,999,999,990'), '–') || ' → ' || coalesce(to_char(round(n.card_terminal), 'FM999,999,999,990'), '–') || ' RSD' end)
$function$;
-- the clock starts on the restaurant where the person is on the rota now
CREATE OR REPLACE FUNCTION public.clock_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
    'shift_at', (select s.restaurant_id from public.shifts s
             join public.rota_weeks w on w.restaurant_id = s.restaurant_id and w.week_start = date_trunc('week', s.work_date)::date and w.status <> 'draft'
             where s.person_id = app.me() and s.kind = 'work' and s.start_at is not null
               and s.work_date between (now() at time zone 'Europe/Belgrade')::date - 1 and (now() at time zone 'Europe/Belgrade')::date + 1
               and s.start_at < (now() at time zone 'Europe/Belgrade') + interval '12 hours' and s.end_at > (now() at time zone 'Europe/Belgrade')
             order by s.start_at limit 1),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere, 'photo', r.clock_photo) order by r.name)
             from public.restaurants r where r.active and (app.is_member(r.id)
               -- round 59: the last shift of a contract can end after midnight: whoever is still clocked in can clock out
               or exists (select 1 from public.clock_entries c where c.person_id = app.me() and c.restaurant_id = r.id and c.out_at is null and c.in_at > now() - interval '3 days'))), '[]'::jsonb))
$function$;
commit;
