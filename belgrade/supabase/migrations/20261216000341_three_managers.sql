-- 341 (24 Dec 2026): three equal managers run a restaurant, there is no GM. The role 'gm' is shown as Manager and every manager holds it;
-- 'manager' stays only for a dated acting manager. Pay rates and payroll are for Group HR and owners. Another manager confirms a manager's
-- hours and records their sickness; tasks go to the manager on shift. Board round 93: planned days of a sick person survive an absence taken
-- back and shifts taken off the rota before the sickness was recorded; a switched labour rule is named in the change log and to the owners.
begin;
set local check_function_bodies = off;
CREATE OR REPLACE FUNCTION public.answer_borrow(aid uuid, yes boolean, why text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare b record; o record; p record; here text; sid uuid;
begin
  select * into b from public.borrow_asks where id = aid for update;
  if b is null or b.answer is not null then raise exception 'This ask has already been answered' using errcode = '23505'; end if;
  if app.my_rank(b.from_restaurant) < app.role_rank('gm') or b.person_id = app.me() then
    raise exception 'Only a manager of their restaurant can answer' using errcode = '42501';
  end if;
  select * into o from public.open_shifts where id = b.open_shift_id for update;
  select * into p from public.people where id = b.person_id;
  select name into here from public.restaurants where id = b.to_restaurant;
  if not yes then
    update public.borrow_asks set answer = 'no', answer_note = nullif(trim(coalesce(why, '')), ''), answered_by = app.me(), answered_at = now() where id = aid;
    perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: no',
      format('%s cannot come to %s on %s%s', p.full_name, here, app.day_en(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')),
      'Ispomoć: ne',
      format('%s ne može da dođe u %s %s%s', p.full_name, here, app.day_sr(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')), '#/');
    return 'no';
  end if;
  if o.filled_at is not null then
    update public.borrow_asks set answer = 'gone', answered_by = app.me(), answered_at = now() where id = aid;
    return 'gone';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = b.person_id and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
    raise exception '% already has a shift at that time', p.full_name using errcode = '23505';
  end if;
  -- round 58: leave or a day off approved after the ask
  if exists (select 1 from public.requests q where q.person_id = b.person_id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date) then
    raise exception '% has leave or a day off that day', p.full_name using errcode = '23505';
  end if;
  -- lent for that day only, the same way a manager lends a person on their page (app.can_lend)
  if not app.works_on(b.person_id, b.to_restaurant, o.work_date) then
    -- one loan row per person and restaurant, with the days agreed: this day is added, the days between are not
    update public.role_assignments ra
       set days = coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) + datemultirange(daterange(o.work_date, o.work_date, '[]')),
           valid_from = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_from is null then null else least(ra.valid_from, o.work_date) end,
           valid_until = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_until is null then null else greatest(ra.valid_until, o.work_date) end
     where ra.person_id = b.person_id and ra.role = 'staff' and ra.restaurant_id = b.to_restaurant and ra.edits_rota_department is null;
    if not found then
      insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
      values (b.person_id, 'staff', b.to_restaurant, o.work_date, o.work_date);
    end if;
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, b.person_id, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = b.person_id, filled_at = now() where id = o.id;
  update public.borrow_asks set answer = 'yes', answered_by = app.me(), answered_at = now() where id = aid;
  update public.borrow_asks set answer = 'gone', answered_at = now() where open_shift_id = o.id and answer is null;
  perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: yes',
    format('%s comes to %s on %s, %s-%s. The shift is on your rota.', p.full_name, here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Ispomoć: da',
    format('%s dolazi u %s %s, %s-%s. Smena je u tvom rasporedu.', p.full_name, here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/rota');
  perform app.notify(b.person_id, 'shift', 'borrow:' || aid::text, 'Extra shift at ' || here,
    format('You work at %s on %s, %s-%s.', here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Dodatna smena: ' || here,
    format('Radiš u restoranu %s %s, %s-%s.', here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/');
  return 'yes';
end $function$;
CREATE OR REPLACE FUNCTION app.access_default(p_role text, p_area text)
 RETURNS smallint
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select ((case p_area
    --                         staff sup mgr gm area hr ceo owner
    when 'own'            then '{2,2,2,2,2,2,2,2}'
    when 'rota_view'      then '{1,1,2,2,2,1,2,2}'
    when 'rota_edit'      then '{0,1,2,2,2,0,2,2}'
    when 'hours'          then '{0,1,2,2,2,1,2,2}'
    when 'end_of_day'     then '{0,1,2,2,2,1,2,2}'
    when 'sales'          then '{0,0,1,2,2,0,2,2}'
    when 'labour'         then '{0,0,1,2,2,2,2,2}'
    when 'pay'            then '{0,0,0,0,0,2,2,2}'
    when 'hr_records'     then '{0,0,1,2,1,2,2,2}'
    when 'payroll'        then '{0,0,0,0,0,2,2,2}'
    when 'control_centre' then '{0,0,1,2,2,1,2,2}'
    when 'group'          then '{0,0,0,0,1,1,2,2}'
    when 'access'         then '{0,0,0,0,0,2,2,2}'   -- decision 3: group HR gives levels
  end)::smallint[])[array_position(array['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'], p_role)]
$function$;
CREATE OR REPLACE FUNCTION app.audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o jsonb; n jsonb; k text; j jsonb; rid text;
begin
  -- the rota is a record once the week is published; draft edits are not kept (decision 13)
  if tg_table_name = 'shifts' then
    j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
    if not app.shift_out((j ->> 'restaurant_id')::uuid, (j ->> 'work_date')::date, (j ->> 'department_id')::uuid, (j ->> 'person_id')::uuid) then
      return case when tg_op = 'DELETE' then old else new end;
    end if;
  end if;
  j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  rid := coalesce(j ->> 'id', nullif(concat_ws(':', j ->> 'person_id', j ->> 'item', case when tg_table_name in ('law_switches', 'law_overrides') then j ->> 'key' end, j ->> 'restaurant_id', j ->> 'month', j ->> 'day'), ''), '');
  if tg_op = 'UPDATE' then
    o := to_jsonb(old); n := to_jsonb(new);
    for k in select key from jsonb_each(n) loop
      if k not in ('id', 'person_id', 'restaurant_id', 'item', 'month', 'day') and not (tg_table_name in ('law_switches', 'law_overrides') and k = 'key') and not (tg_table_name = 'shifts' and k in ('work_date', 'start_at', 'end_at')) and o -> k is not distinct from n -> k then
        o := o - k; n := n - k;
      end if;
    end loop;
    if o = n then return new; end if;
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), tg_table_name, rid, tg_op, o, n);
    return new;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), tg_table_name, rid, tg_op,
          case when tg_op = 'DELETE' then to_jsonb(old) end,
          case when tg_op = 'INSERT' then to_jsonb(new) end);
  return coalesce(new, old);
end $function$;
CREATE OR REPLACE FUNCTION app.audit_default_assignee(rid uuid, fallback uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce((select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
                    where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
                      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                    order by ra.role::text <> 'gm', app.away(p.id, app.task_today()), p.full_name limit 1), fallback)
$function$;
CREATE OR REPLACE FUNCTION app.can_check_absence(q requests)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- "Checked" on a sickness changes no dates, so a locked week or closed month does not stop a manager
  select q.kind = 'sick' and q.person_id is distinct from app.me()
     and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     and app.outranks(q.person_id, q.restaurant_id)
$function$;
CREATE OR REPLACE FUNCTION app.can_grant(pid uuid, r app_role, rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when app.is_ceo() then app.role_rank(r) <= 5
    -- decision 3: access levels are given by group HR (a manager can no longer make managers)
    when not app.is_group_hr() then false
    else app.role_rank(r) < app.my_rank(rid) and app.role_rank(r) < 5
  end
$function$;
CREATE OR REPLACE FUNCTION app.guard_closed_day()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if tg_op = 'UPDATE' and old.closed_all_day and not new.closed_all_day and auth.uid() is not null then
    raise exception 'This day is marked closed all day. Undo that first, then close the day as usual' using errcode = '23514';
  end if;
  if not new.closed_all_day then return new; end if;
  if tg_op = 'UPDATE' and old.closed_all_day and row(new.closed_reason, new.net_sales, new.gross_sales, new.card_payments, new.cash_counted, new.cash_expected)
                                                is not distinct from row(old.closed_reason, old.net_sales, old.gross_sales, old.card_payments, old.cash_counted, old.cash_expected) then
    return new;
  end if;
  if tg_op = 'UPDATE' and not old.closed_all_day and (coalesce(old.net_sales, 0) <> 0 or coalesce(old.gross_sales, 0) <> 0
       or coalesce(old.card_payments, 0) <> 0 or coalesce(old.other_payments, 0) <> 0 or coalesce(old.cash_tips, 0) <> 0
       or coalesce(old.card_tips, 0) <> 0 or coalesce(old.paid_outs, 0) <> 0 or coalesce(old.cash_expected, 0) <> 0) then
    raise exception 'This day has sales or money recorded, so it cannot be marked closed all day' using errcode = '23514';
  end if;
  if coalesce(new.net_sales, 0) <> 0 or coalesce(new.gross_sales, 0) <> 0 or coalesce(new.card_payments, 0) <> 0
     or coalesce(new.other_payments, 0) <> 0 or coalesce(new.cash_tips, 0) <> 0 or coalesce(new.card_tips, 0) <> 0 or coalesce(new.paid_outs, 0) <> 0 then
    raise exception 'A day marked "closed all day" has no sales, payments, tips or paid-outs' using errcode = '23514';
  end if;
  if length(trim(coalesce(new.closed_reason, ''))) < 3 then
    raise exception 'Say why the restaurant was closed (holiday, private event, repairs)' using errcode = '23514';
  end if;
  if auth.uid() is not null and app.person_rank(app.me()) < app.role_rank('gm') and not app.owns(new.restaurant_id) and not (app.is_group_hr() and new.business_date < app.business_day() - 7) then
    raise exception 'Only a manager can mark a day as closed all day' using errcode = '42501';
  end if;
  if exists (select 1 from public.clock_entries c where c.restaurant_id = new.restaurant_id and c.work_date = new.business_date) then
    raise exception 'Someone clocked in that day, so the restaurant was not closed all day' using errcode = '23514';
  end if;
  if new.business_date > app.business_day() then
    raise exception 'A day that has not happened yet cannot be marked closed' using errcode = '23514';
  end if;
  new.float_amount := coalesce((select r.standard_float from public.restaurants r where r.id = new.restaurant_id), new.float_amount);
  new.cash_expected := 0; new.cash_counted := coalesce(new.float_amount, 0);
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'original_paid_outs', 'original_voids', 'first_figures', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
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
    new.original_paid_outs := old.original_paid_outs; new.original_voids := old.original_voids; new.first_figures := old.first_figures;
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
      raise exception 'Paid-outs over % RSD must be approved by a manager or owner for this restaurant, not the person closing',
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
        new.original_paid_outs := old.paid_outs; new.original_voids := old.voids + old.comps;
        new.first_figures := jsonb_build_object('float_amount', old.float_amount, 'cash_expected', old.cash_expected, 'tips_paid_cash', old.tips_paid_cash, 'card_tips', old.card_tips, 'other_payments', old.other_payments, 'refunds', old.refunds, 'discounts', old.discounts, 'vat_20', old.vat_20, 'vat_10', old.vat_10);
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
    new.original_paid_outs := null; new.original_voids := null; new.first_figures := null;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_hours()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  if tg_op = 'UPDATE' and coalesce(old.no_show, false) and not coalesce(new.no_show, false)
     and current_setting('app.clocking', true) is distinct from 'on' and current_setting('app.clock_close', true) is distinct from 'on'
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
                   and new.work_date between rq.start_date and rq.end_date
                   and not (rq.kind = 'sick' and new.work_date = rq.start_date and new.clock_in is not null)) then
    raise exception '% is covered by sickness or time off, so the no-show stays. Remove the sickness or time off first',
      to_char(new.work_date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  -- fresh board A: clock times come only from the clock; a person HR has not confirmed gets no hours
  if tg_op = 'INSERT' and (new.clock_in is not null or new.clock_out is not null or new.source = 'clock')
     and current_setting('app.clocking', true) is distinct from 'on' and current_setting('app.clock_close', true) is distinct from 'on' then
    raise exception 'Clock times are written only by the clock. Add the hours without clock times' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' and not coalesce(new.no_show, false)
     and exists (select 1 from public.people p where p.id = new.person_id and p.hr_pending) then
    raise exception '% is waiting for group HR to confirm them as a new starter. Hours can be added once HR confirms',
      (select full_name from public.people where id = new.person_id) using errcode = '42501';
  end if;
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
           format('%s je radio/la %s, na dan odobrenog odsustva ili bolovanja. Otvori njegovu/njenu stranu: izuzmi radne dane iz odsustva ili završi bolovanje ako se vratio/la.',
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
     and not app.over_hours(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
  end if;
  -- fresh board A: changing hours after the week was signed off clears the sign-off and tells a manager
  if tg_op = 'UPDATE' and old.week_approved_by is not null
     and row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show)
     and new.week_approved_by is not distinct from old.week_approved_by then
    new.week_approved_by := null; new.week_approved_at := null;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'hours_changed', new.id::text || ':' || extract(epoch from now())::bigint,
           'Hours changed after sign-off',
           format('%s changed the hours of %s on %s after the week was signed off. Check and sign off again.',
                  coalesce((select full_name from public.people where id = app.me()), 'Someone'),
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Sati promenjeni posle odobrenja',
           format('%s je promenio/la sate za %s, %s, posle odobrenja nedelje. Proveri i odobri ponovo.',
                  coalesce((select full_name from public.people where id = app.me()), 'Neko'),
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/end?r=' || new.restaurant_id || '&d=' || new.work_date || '&at=hours'
      from public.role_assignments ra
     where ra.restaurant_id = new.restaurant_id and ra.role = 'gm'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
    on conflict do nothing;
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
    if not app.over_hours(new.person_id, new.restaurant_id) and coalesce(current_setting('app.lead_confirm', true), '') <> 'on' then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.over_hours(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_hours_hand()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare times_changed boolean; covered boolean; who text; home uuid;
begin
  if auth.uid() is null or coalesce(new.no_show, false) then return new; end if;
  if current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on' then return new; end if;
  times_changed := tg_op = 'INSERT' or (coalesce(old.no_show, false) and not coalesce(new.no_show, false)) or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min);
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on' and not times_changed then return new; end if;
  -- I4: only on a day the person works here
  if tg_op = 'UPDATE' and coalesce(old.no_show, false) and not coalesce(new.no_show, false) then
    if exists (select 1 from public.people p where p.id = new.person_id and p.hr_pending) then
      raise exception '% is waiting for group HR to confirm them as a new starter. Hours can be added once HR confirms',
        (select full_name from public.people where id = new.person_id) using errcode = '42501';
    end if;
    if app.permit_block(new.person_id, new.work_date) is not null then
      raise exception '%: %. Group HR can allow work while the permit is renewed', (select full_name from public.people where id = new.person_id),
        app.permit_block(new.person_id, new.work_date) using errcode = '23514';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.work_date is distinct from old.work_date or (coalesce(old.no_show, false) and not coalesce(new.no_show, false))) and not app.works_on(new.person_id, new.restaurant_id, new.work_date) then
    raise exception '% does not work at this restaurant on % (a loan covers only its own day)',
      (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if times_changed then
    covered := false and tg_op = 'UPDATE' and not old.hand_made and new.clock_in is not null and new.clock_out is not null
               and new.start_at >= new.clock_in
               and new.end_at <= new.clock_out
               and old.confirmed_by is null and new.person_id is distinct from app.me() and new.break_min >= old.break_min
               and (new.start_at >= coalesce(new.rota_start, old.start_at) or new.early_ok);
    if not covered then
      new.hand_made := true;
      new.edited_by := app.me();
      new.editors := (select coalesce(array_agg(distinct e), '{}') from unnest(coalesce(case when tg_op = 'UPDATE' then old.editors end, '{}') || app.me()) e where e is not null);
      new.source := case when exists (select 1 from public.shifts s where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id
                                         and s.work_date = new.work_date and s.kind = 'work'
                                         and s.start_at = new.start_at and s.end_at = new.end_at) then 'rota' else 'changed' end;
    else
      new.source := old.source; new.hand_made := false; new.edited_by := old.edited_by; new.editors := old.editors;
    end if;
  else
    -- the client cannot relabel hours
    new.source := old.source; new.hand_made := old.hand_made; new.edited_by := old.edited_by; new.editors := old.editors;
  end if;
  -- I2: who may confirm
  if tg_op = 'UPDATE' and coalesce(old.no_show, false) and not coalesce(new.no_show, false) then
    new.confirmed_by := null; new.confirmed_at := null;
  elsif tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and not app.may_confirm_edits(new.editors, new.restaurant_id) then
    -- changing confirmed hours: they go back to "to confirm", for someone else
    new.confirmed_by := null; new.confirmed_at := null;
  elsif new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null
                                          or new.confirmed_by is distinct from old.confirmed_by)
     and not app.may_confirm_edits(new.editors, new.restaurant_id) then
    raise exception '%', case when new.edited_by = app.me()
                              then 'Someone else must confirm hours you typed or changed'
                              else 'Hours a manager typed or changed are confirmed by another manager' end
      using errcode = '42501';
  end if;
  -- I3: a change to confirmed hours is told
  if tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and new.hand_made then
    who := coalesce((select full_name from public.people where id = app.me()), 'Someone');
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'hours_changed', new.id::text || ':' || extract(epoch from now())::bigint,
           'Confirmed hours changed',
           format('%s changed the confirmed hours of %s on %s to %s–%s.', who, (select full_name from public.people where id = new.person_id),
                  to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
           'Potvrđeni sati promenjeni',
           format('%s je promenio/la potvrđene sate za %s, %s, na %s–%s.', who, (select full_name from public.people where id = new.person_id),
                  to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
           '#/end?r=' || new.restaurant_id || '&d=' || new.work_date || '&at=hours'
      from public.role_assignments ra
     where ((ra.restaurant_id = new.restaurant_id and ra.role = 'gm')
            or ((ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text = 'owner' and app.person_rank(app.me()) >= app.role_rank('gm')))
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
    on conflict do nothing;
  end if;
  if tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and new.hand_made then
    perform app.notify(new.person_id, 'hours_changed', new.id::text || ':p' || extract(epoch from now())::bigint,
      'Your confirmed hours changed', format('%s: now %s–%s. Open My hours and ask to fix if it is wrong.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
      'Tvoji potvrđeni sati su promenjeni', format('%s: sada %s–%s. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
      '#/myhours');
  end if;
  if tg_op = 'UPDATE' and old.confirmed_by is null and old.clock_in is not null and times_changed and new.hand_made then
    perform app.notify(new.person_id, 'hours_changed', new.id::text || ':c' || extract(epoch from now())::bigint,
      'Your clocked hours were changed', format('%s: now %s–%s, break %s min. Open My hours and ask to fix if it is wrong.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI'), new.break_min),
      'Tvoji otkucani sati su promenjeni', format('%s: sada %s–%s, pauza %s min. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI'), new.break_min),
      '#/myhours');
  end if;
  -- I4: the home Manager hears about hours booked at another restaurant
  if tg_op = 'INSERT' then
    home := app.home_on(new.person_id, new.work_date);
    if home is distinct from new.restaurant_id then
      insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
      select distinct ra.person_id, 'borrowed_hours', new.id::text, 'Hours at another restaurant',
             format('%s has hours at %s on %s (%s–%s).', (select full_name from public.people where id = new.person_id),
                    (select name from public.restaurants where id = new.restaurant_id), to_char(new.work_date, 'DD.MM.YYYY'),
                    to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
             'Sati u drugom restoranu',
             format('%s ima sate u restoranu %s, %s (%s–%s).', (select full_name from public.people where id = new.person_id),
                    (select name from public.restaurants where id = new.restaurant_id), to_char(new.work_date, 'DD.MM.YYYY'),
                    to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
             '#/person?id=' || new.person_id
        from public.role_assignments ra
       where ra.restaurant_id = home and ra.role = 'gm'
         and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
      on conflict do nothing;
    end if;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; a manager ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  -- a head chef leads a kitchen; who stops leading it is no head chef any more
  if new.head_chef and not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.head_chef := false; end if;
  if new.head_chef or not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.sous_chef := false; end if;
  if auth.uid() is not null and ((new.head_chef and not (tg_op = 'UPDATE' and old.head_chef)) or (new.sous_chef and not (tg_op = 'UPDATE' and old.sous_chef)))
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who is head chef or sous chef' using errcode = '42501';
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_people_simplify()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if new.is_system is distinct from (case when tg_op = 'UPDATE' then old.is_system else false end) then
    raise exception 'This is set by the system' using errcode = '42501';
  end if;
  if new.shift_lead is distinct from (case when tg_op = 'UPDATE' then old.shift_lead else false end)
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who is a shift lead' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_person_checks_papers()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record := case when tg_op = 'DELETE' then old else new end; rid uuid;
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return r; end if;
  if r.item = 'work_permit' and not app.is_group_hr() then
    raise exception 'Only group HR records work permit dates' using errcode = '42501';
  end if;
  if r.item in ('parental_consent', 'medical_fitness') then
    select p.restaurant_id into rid from public.people p where p.id = r.person_id;
    if not (app.can(rid, 'hr_records', 2) or app.is_group_hr()) then
      raise exception 'A manager or HR records the under-18 papers' using errcode = '42501';
    end if;
  end if;
  return r;
end $function$;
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
  -- a doctor's note is only ever ticked; taking it away goes through a correction by HR or a manager (round 12)
  if coalesce(old.doctor_note, false) and not coalesce(new.doctor_note, false) then
    raise exception 'A doctor''s note once recorded stays. HR or a manager corrects the sickness with a reason' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late() and current_setting('app.lead_decide', true) is distinct from 'on'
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
CREATE OR REPLACE FUNCTION app.guard_requests_rank()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'approved' and new.person_id <> app.me() and not app.outranks(new.person_id, new.restaurant_id)
     and not (new.kind = 'sick' and app.peer(new.person_id, new.restaurant_id)) then
    raise exception 'Only someone ranked above this person can record this for them' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.is_head_chef()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = (select app.me()) and p.head_chef)
$function$;
CREATE OR REPLACE FUNCTION app.key_info(k text)
 RETURNS TABLE(src text, rid uuid, dept text, not_ids uuid[], who uuid, is_open boolean, title text, title_sr text, url text, staff_ok boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  a text[] := string_to_array(k, ':');
  t date := app.task_today();
  id1 uuid := app.try_uuid(a[2]);
  d date; i record; n text;
begin
  src := a[1]; not_ids := '{}'; staff_ok := false;
  if id1 is null then return; end if;
  if src in ('close', 'hours', 'slip', 'rota') then
    rid := id1; d := app.try_date(a[3]);
    if d is null then return; end if;
  end if;
  if src = 'close' then
    is_open := not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d);
    title := 'Close the day ' || to_char(d, 'DD.MM.'); title_sr := 'Zatvori dan ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d;
  elsif src = 'hours' then
    is_open := exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t);
    select coalesce(array_agg(distinct x), '{}') into not_ids from public.hours h, unnest(array[h.edited_by] || h.editors) x
      where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and x is not null;
    if is_open and not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6
        and h.work_date < t and ((app.person_rank(h.person_id) < app.role_rank('gm') and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm')))
             or (app.person_rank(h.person_id) <= app.role_rank('gm') and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) > app.role_rank('gm'))
                 and app.peer_left(rid, h.editors || h.person_id)))) then
      dept := 'group';
      select not_ids || coalesce(array_agg(distinct h.person_id), '{}') into not_ids from public.hours h
       where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6;
    end if;
    -- only one person's hours wait: not a task for that person
    select not_ids || coalesce(case when count(distinct h.person_id) = 1 then array_agg(distinct h.person_id) end, '{}') into not_ids from public.hours h
     where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t;
    title := 'Confirm hours, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Potvrdi sate, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/weekhours?r=' || rid || '&w=' || d;
  elsif src = 'slip' then
    select c.slip_checked_at is null, array_remove(array[c.closed_by, c.witness_id], null) into is_open, not_ids
      from public.daily_closes c where c.restaurant_id = rid and c.business_date = d;
    is_open := coalesce(is_open, false); not_ids := coalesce(not_ids, '{}');
    title := 'Check the card slip ' || to_char(d, 'DD.MM.'); title_sr := 'Proveri slip sa terminala ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d || '&at=takings';
  elsif src = 'rota' then
    is_open := not exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d and w.status <> 'draft');
    title := 'Publish the rota, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Objavi raspored, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/rota?r=' || rid || '&w=' || d;
  elsif src = 'cover' then
    rid := id1; staff_ok := false;
    is_open := exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.work_date >= t);
    title := 'Shifts to cover'; title_sr := 'Smene koje treba pokriti'; url := '#/rota?r=' || rid || '&cover=1';
  elsif src = 'check' then
    rid := id1; d := app.try_date(a[4]); staff_ok := true;
    if a[3] not in ('opening', 'closing', 'kitchen_opening', 'kitchen_closing') or d is null then rid := null; return; end if;
    dept := case when a[3] like 'kitchen%' then 'kitchen' else 'floor' end;
    is_open := d = t and not exists (select 1 from public.form_entries e join public.form_templates f on f.id = e.template_id
      where e.restaurant_id = rid and f.kind = 'checklist' and app.check_which(f.key) = a[3] and e.stage = d::text and e.status = 'done');
    title := case a[3] when 'opening' then 'Opening checklist' when 'closing' then 'Closing checklist' when 'kitchen_opening' then 'Kitchen opening checklist' else 'Kitchen closing checklist' end;
    title_sr := case a[3] when 'opening' then 'Lista za otvaranje' when 'closing' then 'Lista za zatvaranje' when 'kitchen_opening' then 'Kuhinja: lista za otvaranje' else 'Kuhinja: lista za zatvaranje' end;
    url := '#/checklists?r=' || rid || '&k=' || a[3];
  elsif src = 'issue' then
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts, o.done_by into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    -- round 84: the lead can read and close a checklist reading only; what a person wrote is for a manager
    dept := case when i.check_item is not null and (i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true') then 'kitchen' else 'floor' end;
    -- fixed and waiting for a second check: another manager looks, not the person who did it
    if i.done_by is not null then not_ids := array[i.done_by]; dept := null; staff_ok := false; end if;
    title := case when i.kind = 'maintenance' then left('Repair: ' || i.tt, 160) else 'Incident' end;
    title_sr := case when i.kind = 'maintenance' then left('Kvar: ' || coalesce(i.ts, i.tt), 160) else 'Incident' end;
    url := '#/issues?r=' || rid;
  elsif src = 'fix' then
    select f.restaurant_id as r, f.status, f.person_id as p, f.work_date into i from public.hour_fix_requests f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; not_ids := array[i.p];
    select full_name into n from public.people where id = i.p;
    title := 'Hours to fix: ' || n; title_sr := 'Ispravka sati: ' || n; url := '#/end?r=' || rid || '&d=' || i.work_date || '&at=hours';
  elsif src = 'request' then
    select q.restaurant_id as r, q.status, q.person_id as p, q.swap_person_id as s into i from public.requests q where q.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'pending'; not_ids := array_remove(array[i.p, i.s], null);
    -- a manager's own request is for an owner, not for a manager below them (round 57)
    if app.person_rank(i.p) >= app.role_rank('gm') then dept := 'group'; end if;
    select full_name into n from public.people where id = i.p;
    title := 'Day-off or leave request: ' || n; title_sr := 'Zahtev za slobodan dan ili odsustvo: ' || n; url := '#/tasks?f=requests';
  elsif src in ('form', 'audit') then
    select e.restaurant_id as r, e.status, e.person_id as p, e.stage, e.started_by into i from public.form_entries e where e.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; url := '#/form?id=' || id1;
    if src = 'audit' then who := i.started_by; title := 'Finish the audit'; title_sr := 'Završi kontrolu';
    else
      if i.stage = 'probation' then src := 'probation'; end if;
      not_ids := array_remove(array[i.p], null);
      select full_name into n from public.people where id = i.p;
      title := 'Staff form: ' || coalesce(n, ''); title_sr := 'Formular za zaposlenog: ' || coalesce(n, '');
    end if;
  elsif src = 'auditfix' then
    select f.restaurant_id as r, f.status, f.assignee, f.fixed_by into i from public.audit_fixes f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status not in ('done', 'cancelled'); url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; dept := case when app.chef_audit(a[3]) then 'kitchen' end; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
  elsif src in ('alert', 'leavework') then
    select p.restaurant_id, p.full_name into rid, n from public.people p where p.id = id1;
    if rid is null then return; end if;
    not_ids := array[id1]; url := '#/person?id=' || id1;
    title := case when src = 'alert' then 'Papers to check: ' else 'Worked during leave: ' end || n;
    title_sr := case when src = 'alert' then 'Proveri papire: ' else 'Rad tokom odsustva: ' end || n;
  elsif src = 'late' then
    rid := id1; d := app.try_date(a[3]); staff_ok := true;
    if d is null or app.try_uuid(a[4]) is null then rid := null; return; end if;
    not_ids := array[app.try_uuid(a[4])];
    is_open := d = t and not exists (select 1 from public.clock_entries c where c.person_id = app.try_uuid(a[4]) and c.restaurant_id = rid and c.work_date = d
        and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity')))
      and not exists (select 1 from public.hours h where h.person_id = app.try_uuid(a[4]) and h.restaurant_id = rid and h.work_date = d and h.no_show
        and h.start_at >= coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity'));
    select full_name into n from public.people where id = app.try_uuid(a[4]);
    title := 'Not clocked in: ' || coalesce(n, ''); title_sr := 'Nije prijavljen dolazak: ' || coalesce(n, ''); url := '#/';
  else
    return;
  end if;
  if rid is null or not exists (select 1 from public.restaurants r where r.id = rid) then rid := null; return; end if;
  return next;
end $function$;
CREATE OR REPLACE FUNCTION app.law_name(k text)
 RETURNS text[]
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case k
    when 'day' then array['At most 12 hours on one day', 'Najviše 12 sati u jednom danu']
    when 'week' then array['40-hour week and at most 8 hours overtime a week', 'Nedelja od 40 sati i najviše 8 sati prekovremenog rada']
    when 'second' then array['A second job is at most a third of full time', 'Dopunski rad je najviše trećina punog radnog vremena']
    when 'contract' then array['Warn above the contracted hours (part-time)', 'Upozorenje iznad ugovorenih sati (nepuno radno vreme)']
    when 'rest12' then array['12 hours rest between two working days', '12 sati odmora između dva radna dana']
    when 'rest36' then array['Weekly rest of 24 + 12 hours in a row', 'Nedeljni odmor od 24 + 12 sati neprekidno']
    when 'notice' then array['Publish the rota 5 days ahead', 'Objavi raspored 5 dana unapred']
    when 'max16' then array['A shift can be at most 16 hours', 'Smena traje najviše 16 sati']
    when 'u18night' then array['Under 18: no work between 22:00 and 06:00', 'Mlađi od 18: bez rada od 22:00 do 06:00']
    when 'u18day' then array['Under 18: at most 8 hours a day and 35 a week', 'Mlađi od 18: najviše 8 sati dnevno i 35 nedeljno']
    when 'protnight' then array['Protected period: no night work, no overtime', 'Zaštićeni period: bez noćnog i prekovremenog rada']
    when 'croso' then array['Contract signed and CROSO registration done', 'Potpisan ugovor i prijava u CROSO']
    when 'health' then array['Health certificate for food handlers', 'Sanitarna knjižica za rad sa hranom']
    when 'safety' then array['Safety at work training', 'BZR obuka']
    when 'fixed' then array['Fixed-term contract at most 24 months', 'Ugovor na određeno najviše 24 meseca']
    when 'al20' then array['At least 20 days annual leave a year', 'Najmanje 20 dana godišnjeg odmora']
    when 'al15' then array['Ask for annual leave 15 days ahead', 'Godišnji odmor se traži 15 dana unapred']
    when 'alcap' then array['Cannot take more leave than is left', 'Ne može više odmora nego što je ostalo']
    when 'paid5' then array['Paid leave up to 5 working days a year, with a reason', 'Plaćeno odsustvo do 5 radnih dana godišnje, uz razlog']
    when 'sicknote' then array['Doctor''s note (doznaka) within 3 days', 'Doznaka u roku od 3 dana']
    when 'sick31' then array['From day 31 of sickness the fund pays (RFZO)', 'Od 31. dana bolovanja plaća RFZO']
    when 'closed60' then array['Restaurant closed for a day: 60% pay for people on the rota', 'Restoran zatvoren ceo dan: 60% zarade za ljude u rasporedu']
    when 'third' then array['Deductions at most a third of monthly pay', 'Obustave najviše trećina plate']
    when 'disc20' then array['Disciplinary deduction at most 20% for up to 3 months, with a written decision', 'Disciplinska obustava najviše 20% do 3 meseca, uz pisano rešenje']
    when 'nofines' then array['No fines, only disciplinary deductions', 'Bez kazni, samo disciplinske mere']
    when 'loanok' then array['Loans paid back from pay only with the person''s agreement', 'Pozajmica se vraća iz plate samo uz saglasnost radnika']
    when 'lock' then array['Weeks lock themselves on payroll cut-off', 'Nedelje se same zaključavaju na dan obračuna']
    when 'above' then array['Only someone ranked above confirms hours, pay and requests', 'Sate, platu i zahteve potvrđuje samo neko viši po rangu']
    when 'keep' then array['Keep leavers'' records, anonymise only after the legal period', 'Čuvaj evidenciju bivših radnika, anonimizuj tek posle zakonskog roka']
    else array[k, k] end
$function$;
CREATE OR REPLACE FUNCTION app.lead_deps()
 RETURNS uuid[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(array_agg(d.id), '{}') from app.lead_dept() l join public.people me_ on me_.id = (select app.me())
    join public.departments d on d.restaurant_id = l.rid
     and (d.id = l.dep or ((me_.head_chef or me_.sous_chef) and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding'))))
$function$;
CREATE OR REPLACE FUNCTION app.leave_frees_shifts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- an absence taken back: the days are no longer kept for it
  if tg_op = 'UPDATE' and old.status = 'approved' and new.status <> 'approved' and old.kind <> 'day_off' then
    delete from public.planned_days k where k.person_id = old.person_id and k.day between greatest(old.start_date, (now() at time zone 'Europe/Belgrade')::date) and old.end_date;
  end if;
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved'
       and new.start_date = old.start_date and new.end_date = old.end_date) then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  -- what they were planned for: sick pay counts these days, whatever happens to the shift afterwards
  if new.kind <> 'day_off' then
    insert into public.planned_days (person_id, day)
      select s.person_id, s.work_date from public.shifts s where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
      union select o.from_person, o.work_date from public.open_shifts o where o.from_person = new.person_id and o.reason in ('sick', 'leave', 'no_show') and o.work_date between new.start_date and new.end_date
    on conflict do nothing;
  end if;
  if new.kind = 'sick' then
    insert into public.planned_days (person_id, day)
      select distinct new.person_id, (a.old_row ->> 'work_date')::date from public.audit_log a
       where a.table_name = 'shifts' and a.at >= (new.start_date - 1)::timestamp at time zone 'Europe/Belgrade' and a.old_row ->> 'person_id' = new.person_id::text
         and coalesce(a.old_row ->> 'kind', 'work') = 'work'
         and (a.action = 'DELETE' or (a.action = 'UPDATE' and a.new_row ->> 'person_id' is distinct from new.person_id::text))
         and (a.old_row ->> 'work_date')::date between new.start_date and new.end_date
         and not exists (select 1 from public.requests q where q.person_id = new.person_id and q.id <> new.id and q.kind in ('day_off', 'swap') and q.status = 'approved'
                           and (a.old_row ->> 'work_date')::date between q.start_date and q.end_date)
    on conflict do nothing;
  end if;
  update public.open_shifts set reason = case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
   where from_person = new.person_id and reason = 'no_show' and filled_at is null and work_date between new.start_date and new.end_date;
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1
    and not exists (select 1 from public.open_shifts o where o.restaurant_id = g.restaurant_id and o.from_person = g.person_id
                     and o.work_date = g.work_date and o.start_at = g.start_at);
  perform set_config('app.quiet', 'off', true);
  perform app.tell_borrower(new.person_id, new.start_date, new.end_date);
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.may_confirm_edit(ed uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select ed is null or app.may_confirm_edits(array[ed])
$function$;
CREATE OR REPLACE FUNCTION app.may_confirm_edits(eds uuid[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- never what you typed yourself; a manager confirms what another manager typed, not what someone above typed
  select not (app.me() = any(coalesce(eds, '{}')))
     and (app.is_owner() or app.is_group_hr()
          or not exists (select 1 from unnest(coalesce(eds, '{}')) e where app.person_rank(e) >= app.role_rank('gm') and app.person_rank(e) > app.person_rank(app.me())))
$function$;
CREATE OR REPLACE FUNCTION app.may_write_first()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare may boolean; here boolean;
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.restaurant_id = old.restaurant_id
     and (tg_table_name <> 'shifts' or to_jsonb(new) ->> 'work_date' = to_jsonb(old) ->> 'work_date') then return new; end if;
  if tg_table_name = 'requests' then
    if new.person_id = app.me() then return new; end if;
    may := new.restaurant_id = any (app.can_ids('rota_edit', 2));
  elsif tg_table_name = 'shifts' then may := app.rota_edit_ok(new.restaurant_id, new.department_id);
  elsif tg_table_name = 'hours' then may := new.restaurant_id = any (app.can_ids('hours', 2));
  elsif tg_table_name = 'pay_rates' then may := new.restaurant_id = any (app.can_ids('pay', 2)) or app.is_group_hr();
  else may := new.restaurant_id = any (app.can_ids('hours', 2)) or new.restaurant_id = any (app.can_ids('payroll', 1));
  end if;
  if may is not true then raise exception 'new row violates row-level security policy for table "%"', tg_table_name using errcode = '42501'; end if;
  if tg_table_name = 'shifts' then
    -- on a day they work here: at home, or lent for that day
    if app.works_on(new.person_id, new.restaurant_id, new.work_date)
       or exists (select 1 from public.people p where p.id = new.person_id and p.restaurant_id = new.restaurant_id) then return new; end if;
    raise exception 'This person does not work at this restaurant on that day. A manager of their own restaurant can lend them for it.' using errcode = '42501';
  elsif tg_table_name = 'hours' then here := app.works_on(new.person_id, new.restaurant_id, new.work_date) or app.works_at(new.person_id, new.restaurant_id);
  else here := app.works_at(new.person_id, new.restaurant_id);
  end if;
  -- a pay item follows the home restaurant on its date
  if not coalesce(here, false) and tg_table_name = 'pay_changes' then
    here := app.home_on(new.person_id, new.effective_date) = new.restaurant_id;
  elsif not coalesce(here, false) and tg_table_name = 'pay_rates' then
    here := app.home_on(new.person_id, new.effective_from) = new.restaurant_id;
  end if;
  if here is not true then raise exception 'This person does not work at this restaurant.' using errcode = '42501'; end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.no_clock_when_closed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is not null and exists (select 1 from public.daily_closes c where c.restaurant_id = new.restaurant_id
       and c.business_date = new.work_date and c.closed_all_day) then
    raise exception 'The restaurant is marked closed all day. Ask a manager to undo that first' using errcode = '23514';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.over_hours(pid uuid, rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.outranks(pid, rid) or app.peer(pid, rid)
$function$;
CREATE OR REPLACE FUNCTION app.peer(pid uuid, rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(pid is distinct from app.me() and app.my_rank(rid) = app.role_rank('gm') and app.person_rank(pid) = app.role_rank('gm'), false)
$function$;
CREATE OR REPLACE FUNCTION app.peer_left(rid uuid, not_ids uuid[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id where ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra)
    and (p.end_date is null or p.end_date >= app.task_today()) and not (ra.person_id = any (array_remove(coalesce(not_ids, '{}'), null))) and not app.off_today(ra.person_id, app.task_today()))
$function$;
CREATE OR REPLACE FUNCTION app.plans_kitchen()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = (select app.me()) and (p.head_chef or p.sous_chef))
$function$;
CREATE OR REPLACE FUNCTION app.protection_changed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x record;
begin
  -- round 59: shifts planned before a protection was recorded stay on the rota, so a manager is told which week to open. No reason is given.
  for x in select c.restaurant_id as rid, date_trunc('week', c.work_date)::date as wk from app.shift_conflicts(new.id) c group by 1, 2 loop
    perform app.notify(app.task_gm(x.rid, app.task_today(), array[new.id]), 'rota_conflict', new.id::text || ':' || x.wk,
      'A rota needs a change', format('A shift in the week of %s no longer fits someone''s papers. Open the rota to see which.', to_char(x.wk, 'DD.MM.YYYY')),
      'Raspored treba izmeniti', format('Smena u nedelji od %s više ne odgovara nečijim papirima. Otvori raspored da vidiš koja.', to_char(x.wk, 'DD.MM.YYYY')),
      '#/rota?r=' || x.rid || '&w=' || x.wk);
  end loop;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when app.permit_block(pid, d) is not null then app.permit_block(pid, d)
    when app.contract_block(pid, d) is not null then app.contract_block(pid, d)
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('u18night', rid)
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('protnight', rid)
      then case when app.sees_family(pid) then 'Protected period: no work between 22:00 and 06:00' else 'Needs a document from HR before this shift' end
    when p.no_nights_until is not null and app.law('protnight', rid) and (
           (d <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)) <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then case when app.sees_family(pid) then 'Protected period: no overtime (over 8 h a day or 40 h a week)' else 'Needs a document from HR before this shift' end
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
         and app.law('u18day', rid)
      then 'Under 18: no more than 8 h on one day'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.law('u18day', rid)
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)) > 35 * 60
      then 'Under 18: no more than 35 h in a week'
    when app.night_minutes(s, e, '22:00', '06:00') > 0 and app.law('protnight', rid) and app.night_consent_missing(pid, d)
      then case when app.sees_family(pid) then 'Parent of a young child: night work (22:00 to 06:00) needs their written consent. Group HR or a manager records it on their page'
                else 'Needs a document from HR before this shift' end
    when app.law('protnight', rid) and (
           (app.night_consent_missing(pid, d)
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (app.night_consent_missing(pid, greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)))
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then case when app.sees_family(pid) then 'Parent of a young child: overtime (over 8 h a day or 40 h a week) needs their written consent. Group HR or a manager records it on their page'
                else 'Needs a document from HR before this shift' end
    when wk.h is not null and wk.h < coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.law('contract', rid)
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0))
           > (wk.h + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                         and eh.week_start = d - (extract(isodow from d)::int - 1)), 0)) * 60
      then format('Above %s''s part-time contract (%s h a week). Ask them to agree to extra hours, ask HR to change the contract, or give the shift to someone else', p.full_name,
                  round(wk.h + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                                  and eh.week_start = d - (extract(isodow from d)::int - 1)), 0), 1))
  end
  from public.people p cross join lateral (select app.wh_week(p.id, d, p.week_hours) as h) wk where p.id = pid
$function$;
CREATE OR REPLACE FUNCTION app.task_gm(rid uuid, d date, not_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(
    (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra) and not p.is_system
        and not (p.id = any (coalesce(not_ids, '{}'))) and not app.away(p.id, d)
      order by (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work') nulls last, p.id limit 1),
    app.task_boss(rid, d, not_ids))
$function$;
CREATE OR REPLACE FUNCTION app.task_holder(t tasks)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when t.restaurant_id is null or t.kind = 'training' or coalesce(t.source_key, '') ~ '^(reward|career):' then t.owner_id
    when not app.away(t.owner_id, app.task_today()) then t.owner_id
    when t.source_key like 'hours:%' and t.dept = 'group'
      then coalesce(app.task_owner('hours', t.restaurant_id, 'group', app.task_today(), array[t.owner_id]), t.owner_id)
    when not t.due_now and t.due_on > app.task_today()
         and not exists (select 1 from public.people p where p.id = t.owner_id and p.end_date < app.task_today()) then t.owner_id
    when t.source_key like 'sopdraft:%' then coalesce(app.task_gm(t.restaurant_id, app.task_today(), array[t.owner_id]), t.owner_id)   -- only who may publish it
    else coalesce(app.task_boss(t.restaurant_id, app.task_today(), array[t.owner_id] || app.key_not_ids(t.source_key)), t.owner_id) end
$function$;
CREATE OR REPLACE FUNCTION app.task_owner(kind text, restaurant_id uuid, dept text, day date, not_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when kind in ('hours', 'request') and dept = 'group' then
      (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
        where (ra.restaurant_id is null or ra.restaurant_id = task_owner.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra) and not p.is_system
          and (p.end_date is null or p.end_date >= day) and not (p.id = any (coalesce(not_ids, '{}')))
        order by app.away(p.id, day), ra.role::text <> 'owner', p.id limit 1)
    when kind in ('alert', 'probation') then coalesce(app.task_hr(day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind = 'auditdue' and dept = 'kitchen' then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind = 'hours' then coalesce(app.task_gm(restaurant_id, day, not_ids), app.task_gm(restaurant_id, day, '{}'))
    when kind in ('slip', 'fix', 'rota', 'request', 'form', 'audit', 'auditfix', 'auditfixes', 'auditdue', 'leavework')
      then app.task_gm(restaurant_id, day, not_ids)
    when dept in ('kitchen', 'bar') then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_boss(restaurant_id, day, not_ids))
    else app.task_boss(restaurant_id, day, not_ids)
  end
$function$;
CREATE OR REPLACE FUNCTION public.archive_check(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A manager removes their own restaurant''s checks; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.checks set status = 'archived', draft = null where id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'quiz:' || p_id || ':%' or source_key like 'tries:' || p_id || ':%');
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION public.archive_path(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.paths;
begin
  select * into x from public.paths where id = p_id for update;
  if x.id is null or app.me() is null or not app.path_may_write(x.restaurant_id, x.position) then
    raise exception 'Group HR or an owner writes group paths; a manager their restaurant''s extras' using errcode = '42501';
  end if;
  update public.paths set status = 'archived' where id = p_id;
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION public.archive_skill(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.skills;
begin
  select * into x from public.skills where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A manager removes their own restaurant''s skills; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.skills set status = 'archived' where id = p_id;
  delete from public.skill_needs where skill_id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'skill:' || p_id || ':%' or source_key like 'watch:' || p_id || ':%'
     or source_key in (select 'skillok:' || id from public.skill_checks where skill_id = p_id union all select 'recheck:' || id from public.skill_checks where skill_id = p_id));
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION public.archive_sop(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A manager removes their own restaurant''s procedures; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.sops set status = 'archived' where id = p_id;
  delete from public.sop_drafts where sop_id = p_id;
  perform app.sop_review_tasks();
  perform app.path_sync_all();
  delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
end $function$;
CREATE OR REPLACE FUNCTION public.cancel_challenge(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c public.challenges;
begin
  select * into c from public.challenges where id = p_id and status = 'active' for update;
  if c.id is null or app.me() is null or not app.may_challenge(c.restaurant_id) then raise exception 'Only a manager removes a challenge' using errcode = '42501'; end if;
  update public.challenges set status = 'cancelled' where id = p_id;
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
CREATE OR REPLACE FUNCTION public.closed_pay_days(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, days integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  return query select a.person_id, count(*)::int from app.absence_cost(array[rid], m0, (m0 + interval '1 month - 1 day')::date) a where a.kind = 'closed' group by 1;
end $function$;
CREATE OR REPLACE FUNCTION public.copy_restaurant_setup(p_from uuid, p_to uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int; m int;
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_to)) then raise exception 'A manager, group HR or an owner sets this up' using errcode = '42501'; end if;
  insert into public.task_templates (restaurant_id, title, title_sr, note, dept, rule, sched, weekdays, month_day, due_time, check_done, needs_photo, created_by)
  select p_to, t.title, t.title_sr, t.note, t.dept, case when t.rule = 'person' then 'mod' else t.rule end, t.sched, t.weekdays, t.month_day, t.due_time, t.check_done, t.needs_photo, app.me()
    from public.task_templates t where t.restaurant_id = p_from and t.active
     and not exists (select 1 from public.task_templates o where o.restaurant_id = p_to and o.active and lower(o.title) = lower(t.title));
  get diagnostics n = row_count;
  insert into public.skill_needs (skill_id, restaurant_id, job_title, department_id)
  select k.skill_id, p_to, k.job_title, d2.id from public.skill_needs k join public.skills s on s.id = k.skill_id and s.status = 'active' and (s.restaurant_ids is null or p_to = any (s.restaurant_ids))
    left join public.departments d on d.id = k.department_id
    left join public.departments d2 on d2.restaurant_id = p_to and lower(d2.name) = lower(d.name)
   where k.restaurant_id = p_from and (k.job_title is not null or d2.id is not null)
     and not exists (select 1 from public.skill_needs o where o.restaurant_id = p_to and o.skill_id = k.skill_id and o.job_title is not distinct from k.job_title and o.department_id is not distinct from d2.id);
  get diagnostics m = row_count;
  return n + m;
end $function$;
CREATE OR REPLACE FUNCTION public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; home uuid; a date; b date; shorter boolean; nm text; kind_en text; kind_sr text;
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
    raise exception 'HR or a manager corrects a recorded absence' using errcode = '42501';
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
  elsif p_cancel or current_setting('app.taking_out', true) = 'on' or p_start <> q.start_date or p_end <> q.end_date then
    -- round 58: whoever has approved leave or a day off is told when it moves or is cancelled
    kind_en := case q.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave' else 'leave' end;
    kind_sr := case q.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo' else 'odsustvo' end;
    perform app.notify(q.person_id, 'leave_changed', q.id::text || ':' || extract(epoch from now())::bigint,
      case when p_cancel then 'Your leave was cancelled' else 'Your leave has changed' end,
      case when p_cancel then format('Your %s from %s to %s was cancelled. Open the app to see why.', kind_en, app.day_en(q.start_date), app.day_en(q.end_date))
           when current_setting('app.taking_out', true) = 'on' then format('Days you worked were taken out of your %s. Open the app to see the days left.', kind_en)
           else format('Your %s is now from %s to %s; before it was %s to %s. Open the app to see why.', kind_en, app.day_en(p_start), app.day_en(p_end), app.day_en(q.start_date), app.day_en(q.end_date)) end,
      case when p_cancel then 'Tvoje odsustvo je otkazano' else 'Tvoje odsustvo je promenjeno' end,
      case when p_cancel then format('Otkazano: %s, od %s do %s. Otvori aplikaciju da vidiš zašto.', kind_sr, app.day_sr0(q.start_date), app.day_sr0(q.end_date))
           when current_setting('app.taking_out', true) = 'on' then format('Dani koje si radio/la su izuzeti (%s). Otvori aplikaciju da vidiš preostale dane.', kind_sr)
           else format('Promenjeno (%s): sada od %s do %s, a bilo je od %s do %s. Otvori aplikaciju da vidiš zašto.', kind_sr, app.day_sr0(p_start), app.day_sr0(p_end), app.day_sr0(q.start_date), app.day_sr0(q.end_date)) end,
      '#/leave');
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
CREATE OR REPLACE FUNCTION public.create_challenge(c jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := app.try_uuid(c ->> 'restaurant_id'); dep uuid := app.try_uuid(c ->> 'department_id'); g text := c ->> 'goal';
  item uuid := app.try_uuid(c ->> 'ref'); ti text := btrim(coalesce(c ->> 'title', '')); a date; b date; tg int; x public.challenges; s record;
begin
  if app.me() is null or rid is null or not app.may_challenge(rid) then raise exception 'Only a manager sets a challenge' using errcode = '42501'; end if;
  if length(ti) < 3 or length(ti) > 120 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if g is null or g not in ('check_all', 'sop_all', 'thanks', 'audit_clean') then raise exception 'Choose a goal' using errcode = '22023'; end if;
  if dep is not null and (g = 'audit_clean' or not exists (select 1 from public.departments where id = dep and restaurant_id = rid)) then
    raise exception 'An audit goal is for the whole restaurant' using errcode = '22023';
  end if;
  a := nullif(c ->> 'starts_on', '')::date; b := nullif(c ->> 'ends_on', '')::date;
  if a is null or b is null or a < app.task_today() or b < a or b > a + 100 then raise exception 'Choose the dates: from today, at most 100 days' using errcode = '22023'; end if;
  if g = 'check_all' and not exists (select 1 from public.checks where id = item and status = 'published' and (restaurant_ids is null or rid = any (restaurant_ids))) then
    raise exception 'Choose a check' using errcode = '22023';
  end if;
  if g = 'sop_all' and not exists (select 1 from public.sops where id = item and status = 'published' and (restaurant_ids is null or rid = any (restaurant_ids))) then
    raise exception 'Choose a procedure' using errcode = '22023';
  end if;
  if g = 'thanks' then
    tg := nullif(c ->> 'target', '')::int;
    if tg is null or tg < 3 or tg > 500 then raise exception 'How many thanks? From 3 to 500' using errcode = '22023'; end if;
  end if;
  if (select count(*) from public.challenges where restaurant_id = rid and status = 'active') >= 3 then
    raise exception 'Three challenges are running already. Let one finish first' using errcode = '22023';
  end if;
  insert into public.challenges (restaurant_id, department_id, title, goal, ref, target, starts_on, ends_on, created_by)
  values (rid, dep, ti, g, case when g in ('check_all', 'sop_all') then item end, tg, a, b, app.me()) returning * into x;
  if (select count(*) from app.challenge_team(x)) < 2 then raise exception 'A team challenge needs at least 2 people' using errcode = '22023'; end if;
  s := app.challenge_state(x);
  if g in ('check_all', 'sop_all') and s.done >= s.total then raise exception 'The team has done this already. Choose another goal' using errcode = '22023'; end if;
  return x.id;
end $function$;
CREATE OR REPLACE FUNCTION public.decide_reward(p_id uuid, p_ok boolean, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.reward_requests; w public.rewards;
begin
  select * into q from public.reward_requests where id = p_id for update;
  select * into w from public.rewards where id = q.reward_id;
  if q.id is null or app.me() is null or not app.may_decide(q.restaurant_id, w.by_group) then
    raise exception 'A manager approves; group HR for group rewards' using errcode = '42501';
  end if;
  if q.person_id = app.me() then raise exception 'You cannot decide your own reward' using errcode = '42501'; end if;
  if coalesce(p_ok, false) and not exists (select 1 from public.people x where x.id = q.person_id and app.rc_live(x)) then
    raise exception 'This person has left. The request is cancelled' using errcode = '22023';
  end if;
  if q.status <> 'requested' then raise exception 'This was decided already' using errcode = '22023'; end if;
  update public.reward_requests set status = case when p_ok then 'approved' else 'declined' end, decided_by = app.me(), decided_at = now(),
    note = nullif(left(btrim(p_note), 300), '') where id = p_id;
  if not coalesce(p_ok, false) then perform app.reward_back(q); end if;
  perform app.notify(q.person_id, 'reward', q.id::text || ':' || coalesce(p_ok, false), 'Your reward request', case when p_ok then 'Approved.' else 'Not approved. Your points are back.' end,
    'Tvoj zahtev za nagradu', case when p_ok then 'Odobren.' else 'Nije odobren. Poeni su ti vraćeni.' end, '#/rewards');
end $function$;
CREATE OR REPLACE FUNCTION public.dispute_reward(p_id uuid, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.reward_requests; who uuid; rn text;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or app.me() is null or q.person_id <> app.me() then raise exception 'Only the person who asked can say this' using errcode = '42501'; end if;
  if not app.can_dispute(q) then raise exception 'This can no longer be disputed. Talk to your manager' using errcode = '22023'; end if;
  update public.reward_requests set status = 'disputed', disputed_at = now(), dispute_count = dispute_count + 1, resolved_at = null, resolved_by = null,
    dispute_note = nullif(left(btrim(p_note), 300), '') where id = p_id returning * into q;
  select name into rn from public.restaurants where id = q.restaurant_id;
  for who in select app.dispute_to(q) union select app.owner_ids(q.restaurant_id) loop
    perform app.notify(who, 'reward', q.id::text || ':dispute' || q.dispute_count, 'A reward was not received', rn || ': open Rewards to see it.',
      'Nagrada nije stigla', rn || ': otvori Nagrade da vidiš.', '#/rewards');
  end loop;
end $function$;
CREATE OR REPLACE FUNCTION public.end_absence_early(req uuid, last_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q record; home uuid; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.status <> 'approved' or q.kind not in ('sick', 'maternity') then
    raise exception 'Only an approved sickness or maternity leave can be ended here' using errcode = '22023';
  end if;
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR ends a maternity leave' using errcode = '42501';
  end if;
  -- for someone back at work now: earlier dates are a correction (Manager or HR, with a reason)
  if last_day is null or last_day < greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1) or last_day >= q.end_date or last_day > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Choose a last day from % to %. For an earlier day, HR or a manager corrects the absence with a reason',
      to_char(greatest(q.start_date, (now() at time zone 'Europe/Belgrade')::date - 1), 'DD.MM.YYYY'), to_char(least(q.end_date - 1, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  if q.kind = 'maternity' and last_day < (q.start_date + interval '3 months')::date then
    raise exception 'Maternity leave lasts at least until the child is 3 months old. Check the birth date' using errcode = '23514';
  end if;
  if q.person_id = app.me() then raise exception 'Someone else ends your own sickness' using errcode = '42501'; end if;
  home := app.home_on(q.person_id, last_day + 1);
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2) or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(home, 'rota_edit', 2))
     or not (app.is_group_hr() or app.outranks(q.person_id, q.restaurant_id) or app.outranks(q.person_id, home) or (q.kind = 'sick' and app.peer(q.person_id, q.restaurant_id))) then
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
  select distinct ra.person_id, 'absence_ended', q.id::text, 'An absence record changed', 'An absence record changed. Open the app.',
         'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/person?id=' || q.person_id
    from public.role_assignments ra
   where ((ra.restaurant_id = home and ra.role = 'gm') or (ra.restaurant_id is null and ra.role::text = 'group_hr'))
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
  on conflict do nothing;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (q.person_id, 'absence_ended', q.id::text || ':me', 'An absence record changed', 'An absence record changed. Open the app.',
          'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/leave')
  on conflict do nothing;
end $function$;
CREATE OR REPLACE FUNCTION public.end_task_template(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  update public.task_templates set active = false where id = p_id and coalesce(app.task_level(app.me(), restaurant_id), 0) in (2, 3);
  if not found then raise exception 'Only a manager sets recurring tasks' using errcode = '42501'; end if;
end $function$;
CREATE OR REPLACE FUNCTION public.fix_delivery(p_id uuid, p_reason text, p_remove boolean DEFAULT false, p_supplier text DEFAULT NULL::text, p_time text DEFAULT NULL::text, p_temp text DEFAULT NULL::text, p_note text DEFAULT NULL::text, p_refused boolean DEFAULT false, p_kind text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d public.deliveries; n public.deliveries; c record; why text := left(btrim(coalesce(p_reason, '')), 200); old jsonb;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not app.may_fix_delivery(d) then
    raise exception 'Only who entered it (the same day) or a manager corrects a delivery' using errcode = '42501';
  end if;
  if length(why) < 2 then raise exception 'Say why' using errcode = '23514'; end if;
  old := jsonb_build_object('supplier', d.supplier, 'at_time', to_char(d.at_time, 'HH24:MI'), 'kind', d.kind, 'temp', d.temp, 'note', d.note, 'refused', d.refused);
  if coalesce(p_remove, false) then
    update public.deliveries set removed_at = now() where id = p_id returning * into n;
  else
    select * into c from app.delivery_check(d.restaurant_id, coalesce(p_kind, d.kind), p_supplier, p_time, p_temp, p_note, p_refused);
    -- nothing changed (a repeat send): nothing to keep
    if row(c.sup, c.at_t, coalesce(p_kind, d.kind), c.val, nullif(c.why, ''), coalesce(p_refused, false))
       is not distinct from row(d.supplier, d.at_time, d.kind, d.temp, d.note, d.refused) then return; end if;
    update public.deliveries set supplier = c.sup, at_time = c.at_t, kind = coalesce(p_kind, d.kind), temp = c.val, note = nullif(c.why, ''), refused = coalesce(p_refused, false),
           min_temp = (c.f ->> 'min')::numeric, max_temp = (c.f ->> 'max')::numeric
     where id = p_id returning * into n;
  end if;
  update public.deliveries set changes = changes || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
    'reason', why, 'removed', coalesce(p_remove, false), 'old', old) where id = p_id;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'deliveries', p_id::text, case when coalesce(p_remove, false) then 'REMOVE' else 'CORRECT' end, to_jsonb(d), to_jsonb(n) || jsonb_build_object('reason', why));
  -- a corrected reading that is out of range is reported like a new one
  if not coalesce(p_remove, false) then
    if c.bad and row(n.temp, n.kind) is distinct from row(d.temp, d.kind) and d.business_date = app.business_day() then
      perform app.delivery_alert(d.restaurant_id, c.tpl, c.f, c.sup, c.val, c.why, n.refused);
    end if;
  end if;
  if n.refused and not d.refused and n.removed_at is null then perform app.delivery_refused(p_id); end if;
end $function$;
CREATE OR REPLACE FUNCTION public.give_check(p_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks; r record; n int := 0;
begin
  select * into x from public.checks where id = p_id;
  if x.id is null or x.status <> 'published' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A manager publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  for r in select u.person_id from app.sop_audience(jsonb_populate_record(null::public.sops, jsonb_build_object('dept', x.dept, 'restaurant_ids', x.restaurant_ids))) u loop
    if app.check_task_for(x, r.person_id) then n := n + 1; end if;
  end loop;
  return n;
end $function$;
CREATE OR REPLACE FUNCTION public.hours_not_mine(ids uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person', p.full_name,
           'why', case when h.person_id = app.me() then 'self'
                       when not app.over_hours(h.person_id, h.restaurant_id)
                         then case when app.person_rank(h.person_id) > app.role_rank('gm') then 'rank_owner' else 'rank_gm' end
                       when app.me() = any(h.editors) then 'own' else 'gm' end)
           order by p.full_name, h.work_date), '[]'::jsonb)
    from public.hours h join public.people p on p.id = h.person_id
   where h.id = any(ids) and app.me() is not null and app.manages(h.restaurant_id)
     and (not app.over_hours(h.person_id, h.restaurant_id) or (h.confirmed_by is null and not app.may_confirm_edits(h.editors, h.restaurant_id)))
$function$;
CREATE OR REPLACE FUNCTION public.hours_waiting_me(lim integer DEFAULT 50)
 RETURNS TABLE(id uuid, restaurant_id uuid, restaurant text, person text, work_date date, start_at timestamp without time zone, end_at timestamp without time zone, hours numeric, edited_by text, total bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select h.id, h.restaurant_id, r.name, p.full_name, h.work_date, h.start_at, h.end_at,
         round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2), e.full_name, count(*) over ()
    from public.hours h
    join public.restaurants r on r.id = h.restaurant_id
    join public.people p on p.id = h.person_id
    left join public.people e on e.id = h.edited_by
   where (app.owns(h.restaurant_id) or app.is_group_hr())
     and app.can(h.restaurant_id, 'hours', 2) and app.outranks(h.person_id, h.restaurant_id)
     and h.confirmed_by is null and not h.no_show
     and ((h.hand_made and exists (select 1 from unnest(h.editors) x where app.person_rank(x) > app.role_rank('gm')))
          or (h.hand_made and exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm')) and not app.peer_left(h.restaurant_id, h.editors || h.person_id))
          or (app.person_rank(h.person_id) >= app.role_rank('gm') and h.work_date < app.task_today() and app.outranks(h.person_id, h.restaurant_id) and not app.peer_left(h.restaurant_id, h.editors || h.person_id)))
     and not (app.me() = any(h.editors))
     and not app.week_locked(h.restaurant_id, h.work_date)
   order by h.work_date, r.name, p.full_name
   limit greatest(1, least(coalesce(lim, 50), 300))
$function$;
CREATE OR REPLACE FUNCTION public.lead_confirm_hours(ids uuid[])
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; n int := 0;
begin
  select * into l from app.lead_dept();
  -- 24 Dec: the head chef or a manager confirms the kitchen's hours; other department leads do not (202)
  if l.dep is null or not app.is_head_chef() then raise exception 'The manager confirms the hours' using errcode = '42501'; end if;
  perform set_config('app.lead_confirm', 'on', true);
  update public.hours h set confirmed_by = app.me(), confirmed_at = now()
    from public.people p
   where p.id = h.person_id and h.id = any (ids) and h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.person_id <> app.me()
     and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and app.person_rank(h.person_id) = 0
     and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h);
  get diagnostics n = row_count;
  if n > 0 then
    perform app.notify(ra.person_id, 'lead_confirmed', app.me()::text || ':' || (now() at time zone 'Europe/Belgrade')::date, 'Kitchen hours confirmed',
        format('%s confirmed %s clocked rows.', (select full_name from public.people where id = app.me()), n),
        'Sati kuhinje potvrđeni', format('%s je potvrdio/la otkucane redove: %s.', (select full_name from public.people where id = app.me()), n), '#/weekhours?r=' || l.rid)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform set_config('app.lead_confirm', 'off', true);
  return n;
end $function$;
CREATE OR REPLACE FUNCTION public.lead_save_shift(p_pid uuid, p_day date, p_start time without time zone DEFAULT NULL::time without time zone, p_end time without time zone DEFAULT NULL::time without time zone, p_break integer DEFAULT 0)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; p public.people; s public.shifts; s_at timestamp; e_at timestamp; published boolean; was int := 0; will int;
  who text; pname text; brk int := greatest(coalesce(p_break, 0), 0);
begin
  select * into l from app.lead_dept();
  select * into p from public.people where id = p_pid;
  if l.dep is null or p.id is null or not coalesce(p.department_id = any (app.lead_deps()), false) or p.restaurant_id <> l.rid or p.off_rota or app.person_rank(p.id) > 0 then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if p_day < (now() at time zone 'Europe/Belgrade')::date then raise exception 'Past days are not planned any more' using errcode = '23514'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'locked') then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  published := exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1)
                 and (w.status = 'published' or (w.kitchen_published_at is not null and app.plans_kitchen())));
  if published and p_pid = app.me() then
    raise exception 'Your own published shift is changed by another manager' using errcode = '42501';
  end if;
  if (select count(*) from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid) > 1 then
    raise exception 'This day has a split shift: the manager changes it' using errcode = '23514';
  end if;
  if exists (select 1 from public.clock_entries c where c.person_id = p_pid and c.work_date = p_day) then
    raise exception 'This day is already clocked in: the manager changes the shift' using errcode = '23514';
  end if;
  select * into s from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid;
  if s.id is not null and s.kind <> 'work' then raise exception 'This day is marked off or leave: the manager changes it' using errcode = '23514'; end if;
  if p_start is null or p_end is null then
    if s.id is not null then delete from public.shifts where id = s.id; end if;
    perform app.lead_tell_gm(p_day);
    return;
  end if;
  if exists (select 1 from public.requests q where q.person_id = p_pid and q.status = 'approved' and q.kind <> 'swap'
               and p_day between q.start_date and q.end_date) then
    raise exception 'They have approved leave or a day off then: ask the manager' using errcode = '23514';
  end if;
  s_at := p_day + p_start; e_at := p_day + p_end + case when p_end <= p_start then interval '1 day' else interval '0' end;
  if s.id is not null then was := app.real_minutes(s.start_at, s.end_at) - s.break_min; end if;
  will := app.real_minutes(s_at, e_at) - brk;
  begin
  if s.id is null then
    insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind, department_id)
    values (l.rid, p_pid, p_day, s_at, e_at, brk, 'work', p.department_id);
  else
    update public.shifts set start_at = s_at, end_at = e_at, break_min = brk where id = s.id;
  end if;
  exception when others then
    if sqlerrm ~* '(protected period|sick leave|pregnan|small child|maternity)' then raise exception 'Not allowed for this person: ask the manager' using errcode = '23514'; end if;
    raise;
  end;
  if published and will > was then
    insert into app.lead_stretch (person_id, restaurant_id, work_date, lead_id) values (p_pid, l.rid, p_day, app.me()) on conflict do nothing;
    update public.hours set lead_stretched = true where person_id = p_pid and restaurant_id = l.rid and work_date = p_day;
    select full_name into who from public.people where id = app.me();
    pname := p.full_name;
    perform app.notify(ra.person_id, 'lead_longer', p_pid::text || ':' || p_day || ':' || extract(epoch from now())::bigint,
        'A published shift was made longer',
        format('%s made the shift of %s on %s longer: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        'Objavljena smena je produžena',
        format('%s je produžio/la smenu za %s, %s: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        '#/rota?r=' || l.rid || '&w=' || (p_day - (extract(isodow from p_day)::int - 1)))
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform app.lead_tell_gm(p_day);
end $function$;
CREATE OR REPLACE FUNCTION public.lend_more(p_id uuid, p_from date, p_until date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare ra public.role_assignments; t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  select * into ra from public.role_assignments where id = p_id for update;
  if ra.id is null or ra.role <> 'staff' or not (app.can_lend(ra.person_id, ra.role, ra.restaurant_id, p_from, p_until) or app.can_grant(ra.person_id, ra.role, ra.restaurant_id)) then
    raise exception 'Only a manager of their restaurant or group HR can lend them' using errcode = '42501';
  end if;
  if p_from is null or p_until is null or p_until < p_from or p_from < t then raise exception 'Pick a first and a last day from today on' using errcode = '22023'; end if;
  if ra.valid_until is null then raise exception 'They already work there without an end date' using errcode = '23514'; end if;
  if coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) @> daterange(p_from, p_until, '[]') then
    raise exception 'They already work there on these days. To make the loan shorter, remove it first, then add the new dates' using errcode = '23514';
  end if;
  update public.role_assignments x
     set days = coalesce(x.days, datemultirange(daterange(x.valid_from, x.valid_until, '[]'))) + datemultirange(daterange(p_from, p_until, '[]')),
         valid_from = case when x.valid_from is null then null else least(x.valid_from, p_from) end, valid_until = greatest(x.valid_until, p_until)
   where x.id = p_id;
end $function$;
CREATE OR REPLACE FUNCTION public.path_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare chef boolean := app.is_group_chef() and not app.ac_group(); g boolean := app.ac_group() or app.is_group_chef(); mine uuid[];
begin
  mine := array(select r.id from public.restaurants r where r.active and r.kind = 'restaurant' and (g or app.is_gm(r.id)));
  if app.me() is null or cardinality(mine) = 0 then raise exception 'Group HR, owners and managers look after paths' using errcode = '42501'; end if;
  return jsonb_build_object('group', g,
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb) from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(y.n order by y.n), '[]'::jsonb) from (select distinct on (lower(z.n)) z.n from (
        select btrim(name) as n from public.positions where restaurant_id = any (mine)
        union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null and (end_date is null or end_date >= app.task_today())) z
        where z.n <> '' and (not chef or app.kitchen_position(z.n)) order by lower(z.n), z.n) y),
    'paths', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'title_sr', p.title_sr, 'position', p.position, 'restaurant_id', p.restaurant_id,
          'restaurant', (select name from public.restaurants where id = p.restaurant_id), 'can_edit', app.path_may_write(p.restaurant_id, p.position),
          'people', (select count(*) from public.people q where not q.is_system and lower(btrim(q.job_title)) = lower(btrim(p.position))
                        and q.restaurant_id = any (mine) and (p.restaurant_id is null or q.restaurant_id = p.restaurant_id) and (q.end_date is null or q.end_date >= app.task_today())),
          'items', (select coalesce(jsonb_agg(jsonb_build_object('t', e.it ->> 't', 'id', e.it ->> 'id', 'title', nm.title, 'title_sr', nm.title_sr) order by e.n), '[]'::jsonb)
                      from jsonb_array_elements(p.items) with ordinality e(it, n) cross join lateral app.item_names(e.it ->> 't', app.try_uuid(e.it ->> 'id')) nm))
        order by lower(p.position), p.restaurant_id nulls first), '[]'::jsonb) from public.paths p where p.status = 'active' and (not chef or app.kitchen_position(p.position)) and (p.restaurant_id is null or p.restaurant_id = any (mine))),
    'options', (select coalesce(jsonb_agg(o order by o ->> 't', lower(o ->> 'title')), '[]'::jsonb) from (
        select jsonb_build_object('t', 'sop', 'id', id, 'title', title, 'title_sr', title_sr) o from public.sops where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'check', 'id', id, 'title', title, 'title_sr', title_sr) from public.checks where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'skill', 'id', id, 'title', title, 'title_sr', title_sr) from public.skills where status = 'active' and (restaurant_ids is null or restaurant_ids && mine)) z));
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_adj_spells(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, for_month date, d_from date, d_to date, code text, pct numeric, removed boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; shut boolean;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  shut := exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0);
  return query
  with s as (
    select * from app.adj_spells_calc(rid, m0) where not shut
    union all
    select x.person_id, x.for_month, y.d_from, y.d_to, y.at_work, y.fund, y.request_id, y.removed
      from public.payroll_adjustments_sent x
      cross join lateral jsonb_to_recordset(x.spells_json) y(d_from date, d_to date, at_work boolean, fund boolean, request_id uuid, removed boolean)
     where shut and x.restaurant_id = rid and x.reported_in = m0)
  select s.person_id, s.for_month, s.d_from, s.d_to,
         case when s.at_work then 'work_injury' when s.fund then 'fund'
              when t.code is null then 'illness' when app.is_hr_role() then t.code else 'restricted' end,
         case when s.fund then 0 when s.at_work then 100 else coalesce((app.rules_at(s.d_from) ->> 'sick_pay_pct')::numeric, 65) end,
         s.removed
    from s left join public.sick_types t on t.request_id = s.request_id
   order by 1, 2, 3;
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_adjustments(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, sick_fund_days integer, injury_days integer, closed boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', payroll_adjustments.month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  -- a closed month shows the corrections it was sent with, frozen
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0) then
    return query select x.person_id, x.full_name, x.employer_id, x.for_month, x.hours, x.night_hours, x.holiday_hours, x.overtime_hours,
                        x.leave_days, x.paid_leave_days, x.sick_days, x.unpaid_days, x.cost, x.sick_fund_days, x.injury_days, true
                 from public.payroll_adjustments_sent x where x.restaurant_id = rid and x.reported_in = m0 order by x.for_month, x.full_name;
    return;
  end if;
  return query select a.*, false from app.payroll_adj_calc(rid, m0) a order by a.for_month, a.full_name;
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_extras(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, holiday_off_days integer, holiday_off_hours numeric, days_worked integer, week_hours numeric, maternity_work_days integer, end_date date, unused_leave_days numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  -- a closed month: what went out with it
  select s.extras_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  if snap is not null then
    return query select x.person_id, x.holiday_off_days, x.holiday_off_hours, x.days_worked, x.week_hours, x.maternity_work_days, x.end_date, x.unused_leave_days
      from jsonb_to_recordset(snap) as x(person_id uuid, holiday_off_days integer, holiday_off_hours numeric, days_worked integer, week_hours numeric,
                                         maternity_work_days integer, end_date date, unused_leave_days numeric);
    return;
  end if;
  return query
  with ppl as (select pm.person_id from app.payroll_month_live(rid, m0) pm),
  hol as (select ac.person_id, count(*)::int as n from app.absence_cost(array[rid], m0, m1) ac where ac.kind = 'holiday' group by 1),
  wd as (select h.person_id, count(distinct h.work_date)::int as n from public.hours h
          where h.work_date between m0 and m1 and not coalesce(h.no_show, false) and h.person_id in (select ppl.person_id from ppl)
          group by 1),
  -- maternity work days: the person's working days, public holidays left out (as for unpaid days)
  mat as (select q.person_id, count(*)::int as n
            from public.requests q join public.people p on p.id = q.person_id
            join public.restaurants rr on rr.id = q.restaurant_id
            cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
           where q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
             and q.person_id in (select ppl.person_id from ppl)
             and extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
             and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = g::date)
           group by 1),
  t as (select p.id, app.wh_on(p.id, m1, p.week_hours) as wh, coalesce(app.wd_on(p.id, m1, p.work_days), '{1,2,3,4,5}'::smallint[]) as wdays,
               p.end_date from ppl join public.people p on p.id = ppl.person_id)
  select t.id, coalesce(hol.n, 0),
         round(coalesce(hol.n, 0) * coalesce(t.wh, (app.rules_at(m0) ->> 'week_hours')::numeric, 40) / greatest(cardinality(t.wdays), 1), 2),
         coalesce(wd.n, 0), t.wh, coalesce(mat.n, 0),
         case when t.end_date between m0 and m1 then t.end_date end,
         case when t.end_date between m0 and m1 then public.leave_left(t.id, extract(year from t.end_date)::int) end
  from t
  left join hol on hol.person_id = t.id left join wd on wd.person_id = t.id left join mat on mat.person_id = t.id;
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_frozen(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s record;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  select x.people_json, x.items_json into s from public.payroll_snapshots x where x.restaurant_id = rid and x.month = date_trunc('month', p_month)::date;
  if s.people_json is null then return null; end if;
  return jsonb_build_object('people', s.people_json, 'items', coalesce(s.items_json, '[]'::jsonb));
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_late_leavers(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, full_name text, employer_id uuid, for_month date, end_date date, unused_leave_days numeric, sent_before date, paid_until date, closed boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0) then
    return query select x.person_id, x.full_name, x.employer_id, x.for_month, x.end_date, x.unused_leave_days, x.sent_before, x.paid_until, true
      from public.payroll_snapshots s, jsonb_to_recordset(coalesce(s.leavers_json, '[]'::jsonb))
        as x(person_id uuid, full_name text, employer_id uuid, for_month date, end_date date, unused_leave_days numeric, sent_before date, paid_until date)
     where s.restaurant_id = rid and s.month = m0;
    return;
  end if;
  return query select l.*, false from app.late_leavers_calc(rid, m0) l;
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_month(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer, closed boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  select s.rows_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = date_trunc('month', payroll_month.month)::date;
  if snap is not null then
    return query select x.*, true from jsonb_populate_recordset(null::app.payroll_row, snap) x order by x.full_name;
  else
    return query select x.*, false from app.payroll_month_live(rid, payroll_month.month) x;
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.payroll_sick_spells(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, d_from date, d_to date, code text, pct numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only group HR can export payroll' using errcode = '42501'; end if;
  select s.spells_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  return query
  with s as (
    select * from app.sick_spells_live(rid, m0) where snap is null
    union all
    select * from jsonb_to_recordset(snap) as y(person_id uuid, request_id uuid, d_from date, d_to date, at_work boolean, fund boolean))
  select s.person_id, s.d_from, s.d_to,
         case when s.at_work then 'work_injury' when s.fund then 'fund'
              when t.code is null then 'illness' when app.is_hr_role() then t.code else 'restricted' end,
         case when s.fund then 0 when s.at_work then 100 else coalesce((app.rules_at(s.d_from) ->> 'sick_pay_pct')::numeric, 65) end
    from s left join public.sick_types t on t.request_id = s.request_id
   order by 1, 2;
end $function$;
CREATE OR REPLACE FUNCTION public.publish_check(p_id uuid, p_again boolean DEFAULT false)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks; d jsonb; again boolean; r record;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  d := x.draft;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) or (d is not null and not app.sop_may_publish_in(d ->> 'dept', app.ac_rids(d))) then
    raise exception 'A manager publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if d is null and x.version > 0 and not coalesce(p_again, false) then raise exception 'There is nothing new to publish' using errcode = '22023'; end if;
  if d is not null then perform app.check_apply(p_id, d); end if;
  again := x.version = 0 or coalesce(p_again, false);
  update public.checks set status = 'published', version = x.version + 1, required_version = case when again then x.version + 1 else required_version end,
    published_at = now(), published_by = app.me(), draft = null where id = p_id returning * into x;
  if again then delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'quiz:' || p_id || ':%'; end if;
  if x.sop_id is not null then
    for r in select distinct s.person_id from public.sop_reads s where s.sop_id = x.sop_id and app.sop_state(x.sop_id, s.person_id) = 'read' loop
      perform app.check_task_for(x, r.person_id);
    end loop;
  end if;
  perform app.path_sync_all();
  return x.version;
end $function$;
CREATE OR REPLACE FUNCTION public.publish_sop(p_id uuid, p_reread boolean DEFAULT false)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops; c jsonb; rids uuid[]; again boolean;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
  select content into c from public.sop_drafts where sop_id = p_id;
  if c is not null and jsonb_typeof(c -> 'restaurant_ids') = 'array' then rids := array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v); end if;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) or (c is not null and not app.sop_may_publish_in(c ->> 'dept', rids)) then
    raise exception 'A manager publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if c is null and x.version > 0 and not coalesce(p_reread, false) then raise exception 'There is nothing new to publish' using errcode = '22023'; end if;
  if c is not null then perform app.sop_apply(p_id, c); end if;
  select * into x from public.sops where id = p_id;
  if jsonb_array_length(x.steps) = 0 and x.pdf_path is null then raise exception 'Add at least one step or a PDF' using errcode = '22023'; end if;
  again := x.version = 0 or coalesce(p_reread, false);
  update public.sops set status = 'published', version = x.version + 1, required_version = case when again then x.version + 1 else required_version end,
    published_at = now(), published_by = app.me() where id = p_id returning * into x;
  insert into public.sop_versions (sop_id, version, content, reread, published_by)
  values (p_id, x.version, to_jsonb(x), again, app.me());
  delete from public.sop_drafts where sop_id = p_id;
  if again then
    delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
  else
    update public.tasks set title = left('Read SOP: ' || x.title, 160), title_sr = left('Pročitaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160)
     where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
  end if;
  perform app.sop_make_tasks(p_id);
  perform app.path_sync_all();
  perform app.sop_review_tasks();
  return x.version;
end $function$;
CREATE OR REPLACE FUNCTION public.requests_for_me()
 RETURNS TABLE(id uuid, person text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select q.id, p.full_name from public.requests q join public.people p on p.id = q.person_id
   where q.status = 'pending' and q.kind <> 'swap' and app.me() is not null and (app.person_rank(q.person_id) >= app.role_rank('gm')
       -- a manager's own request while the restaurant has no Manager at work: the people above a manager decide it
       or (app.person_rank(q.person_id) >= app.role_rank('manager') and not exists (select 1 from public.role_assignments g join public.people gp on gp.id = g.person_id
             where g.restaurant_id = q.restaurant_id and g.role = 'gm' and app.role_live(g) and g.person_id <> q.person_id
               and (gp.end_date is null or gp.end_date >= app.task_today()) and not app.off_today(g.person_id, app.task_today()))))
     and (app.owns(q.restaurant_id) or app.is_group_hr()) and app.outranks(q.person_id, q.restaurant_id)
   order by q.start_date limit 100
$function$;
CREATE OR REPLACE FUNCTION public.restaurant_setup(p_rid uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid)) then raise exception 'A manager, group HR or an owner sets this up' using errcode = '42501'; end if;
  return jsonb_build_object(
    -- departments no published procedure reaches
    'no_sop', (select coalesce(jsonb_agg(d.name order by d.sort_order, d.name), '[]'::jsonb) from public.departments d where d.restaurant_id = p_rid
                 and not exists (select 1 from public.sops s where s.status = 'published' and (s.restaurant_ids is null or p_rid = any (s.restaurant_ids))
                                   and (s.dept = 'all' or d.name ~* app.dept_re(s.dept)))),
    -- procedures whose department this restaurant does not have
    'missing', (select coalesce(jsonb_agg(distinct s.dept), '[]'::jsonb) from public.sops s where s.status = 'published' and s.dept in ('kitchen', 'bar', 'floor', 'stewarding')
                  and cardinality(s.positions) = 0 and (s.restaurant_ids is null or p_rid = any (s.restaurant_ids))
                  and not exists (select 1 from public.departments d where d.restaurant_id = p_rid and d.name ~* app.dept_re(s.dept))),
    'recurring', (select count(*) from public.task_templates t where t.restaurant_id = p_rid and t.active),
    'needs', (select count(*) from public.skill_needs n where n.restaurant_id = p_rid),
    'from', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'recurring', y.t, 'needs', y.n) order by y.t desc, r.name), '[]'::jsonb)
               from public.restaurants r cross join lateral (select (select count(*) from public.task_templates t where t.restaurant_id = r.id and t.active) as t,
                                                                  (select count(*) from public.skill_needs n where n.restaurant_id = r.id) as n) y
              where r.id <> p_rid and r.active and r.kind = 'restaurant' and y.t + y.n > 0 and (app.ac_group() or app.is_gm(r.id) or app.is_gm(p_rid))));
end $function$;
CREATE OR REPLACE FUNCTION public.reward_payroll(p_rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m date := date_trunc('month', p_month)::date; closed boolean;
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid)) then raise exception 'Group HR, owners and managers see the rewards register' using errcode = '42501'; end if;
  closed := exists (select 1 from public.payroll_closes c where c.restaurant_id = p_rid and c.month = m);
  return jsonb_build_object('closed', closed,
    'agency', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'person', p.full_name, 'title', q.title, 'title_sr', q.title_sr, 'amount', q.cost_rsd,
                  'given', (q.handed_at at time zone 'Europe/Belgrade')::date, 'restaurant', (select name from public.restaurants where id = p_rid)) order by p.full_name, q.handed_at), '[]'::jsonb)
                 from public.reward_requests q join public.people p on p.id = q.person_id and p.agency
                where q.restaurant_id = p_rid and q.status in ('handed', 'received') and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date = m),
    'waiting', (select count(*) from public.reward_requests q where q.restaurant_id = p_rid and q.status = 'disputed'
                  and not exists (select 1 from public.people a where a.id = q.person_id and a.agency)
                  and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date <= m),
    'lines', (select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object('restaurant', (select name from public.restaurants where id = p_rid),
                  'payroll_no', coalesce(nullif(btrim(l.payroll_no), ''), (select p.payroll_no from public.people p where p.id = l.person_id)),
                  'pib', (select c.pib from public.companies c where c.id = l.employer_id),
                  -- the PIN receipt may arrive after the close
                  'received', (select (q.confirmed_at at time zone 'Europe/Belgrade')::date from public.reward_requests q where q.id = l.request_id))
                order by l.employer, l.person, l.given), '[]'::jsonb)
              from (select s.request_id, s.kind, s.for_month, s.person_id, s.person, s.payroll_no, s.employer_id, s.employer, s.title, s.title_sr, s.amount, s.given, s.received
                      from public.reward_sent s where closed and s.restaurant_id = p_rid and s.reported_in = m
                    union all select * from app.reward_lines(p_rid, m) where not closed) l));
end $function$;
CREATE OR REPLACE FUNCTION public.reward_register(p_month date DEFAULT NULL::date, p_rid uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m date := date_trunc('month', coalesce(p_month, app.task_today()))::date;
begin
  if app.me() is null or not (app.ac_group() or (p_rid is not null and app.is_gm(p_rid))) then
    raise exception 'Group HR, owners and managers see the rewards register' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'person', p.full_name, 'payroll_no', p.payroll_no, 'employer_id', coalesce(p.employer_id, r.company_id), 'employer', (select name from public.companies c where c.id = coalesce(p.employer_id, r.company_id)), 'restaurant_id', q.restaurant_id, 'restaurant', r.name,
        'title', q.title, 'title_sr', q.title_sr, 'cost_rsd', q.cost_rsd, 'points', q.points, 'status', q.status,
        'given', (q.handed_at at time zone 'Europe/Belgrade')::date, 'received', (q.confirmed_at at time zone 'Europe/Belgrade')::date,
        'approved_by', (select full_name from public.people where id = q.decided_by), 'handed_by', (select full_name from public.people where id = q.handed_by))
      order by r.name, p.full_name, q.handed_at), '[]'::jsonb)
    from public.reward_requests q join public.people p on p.id = q.person_id join public.restaurants r on r.id = q.restaurant_id
   where q.status in ('handed', 'received', 'disputed') and (p_rid is null or q.restaurant_id = p_rid)
     and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date = m);
end $function$;
CREATE OR REPLACE FUNCTION public.rota_plan(rid uuid, week date)
 RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'labour', 2) as pay, app.rules_at(week) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, coalesce(round(avg(c.sales_ex_vat) filter (where not c.closed_all_day), 0), 0) as sales,
           coalesce(round(avg(c.covers) filter (where not c.closed_all_day), 0), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.restaurant_id as at_r, s.person_id, app.home_on(s.person_id, s.work_date) as home, p.agency as ag, app.wh_on(p.id, s.work_date, p.week_hours) as cw,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, case when p.end_date is null and p.contract_end < s.work_date and app.salary_ended(p.id, s.work_date) then null else pr.monthly_gross end as monthly_gross,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j) as sen,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when app.wh_on(p.id, s.work_date, p.week_hours) > 0 and app.wh_on(p.id, s.work_date, p.week_hours) < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                                                                         then app.wh_on(p.id, s.work_date, p.week_hours) * 4.333 else coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.kind = 'work' and s.work_date between week and week + 6
      and s.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid and s2.kind = 'work' and s2.work_date between week and week + 6
                          union select p2.id from public.people p2 where app.home_on(p2.id, week) = rid)
  ),
  wt0 as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  wt as (select wt0.*, greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) as ot_h,
                case when wt0.cw > 0 and wt0.cw < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                     then greatest(0, least(wt0.h, wt0.wtd - wt0.cw)) - greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) else 0 end as band_h,
                coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100 as otp
         from wt0 cross join ok),
  pl as (
    select wt.day,
           sum(wt.h) filter (where wt.at_r = rid) as hours, (count(distinct wt.person_id) filter (where wt.at_r = rid))::int as heads,
           sum(case when wt.ag or wt.at_r <> rid then 0 else coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null then wt.h when wt.home <> rid then wt.h - wt.ot_h - wt.band_h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + (wt.ot_h + wt.band_h) * (wt.otp + case when wt.monthly_gross is not null then 1 else 0 end)) end)
           -- a salaried person of this restaurant working elsewhere: their contract hours there are charged to the other restaurant
           - sum(case when not wt.ag and wt.at_r <> rid and wt.home = rid and wt.monthly_gross is not null
                      then coalesce(wt.rate_h, 0) * (wt.h - wt.ot_h - wt.band_h) else 0 end) as hourly_cost,
           sum(case when wt.ag and wt.at_r = rid then coalesce(wt.rate_h, 0) * wt.h else 0 end) as ag_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), d.day, (select j from ok)) / app.month_days(d.day)
                      * app.salary_day_factor(p.id, d.day)) as cost
    from d join public.people p on app.home_on(p.id, d.day) = rid and not p.agency
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  ab as (select ac.day, sum(ac.cost) as cost from app.absence_cost(array[rid], week, week + 6) ac
         where ac.kind <> 'holiday' or not exists (select 1 from sh where sh.person_id = ac.person_id and sh.day = ac.day) group by 1),
  oth as (select d.day, o.amount / app.month_days(o.month) as cost
          from d join public.other_labour_costs o on o.restaurant_id = rid and o.month = date_trunc('month', d.day)::date),
  bt as (select b.labour_target_pct from public.restaurant_budgets b
         where b.restaurant_id = rid and b.month = date_trunc('month', week)::date),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  ),
  tot as (
    select d.day, (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0) + coalesce(ab.cost, 0)) * (1 + g.contrib / 100)
                  + coalesce(pl.ag_cost, 0) + coalesce(oth.cost, 0) as cost
    from d cross join g left join pl on pl.day = d.day left join sal on sal.day = d.day
    left join ab on ab.day = d.day left join oth on oth.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round(tot.cost, 0) end,
         case when ok.pay and f.sales > 0 then round(100 * tot.cost / f.sales, 1) end,
         coalesce((select labour_target_pct from bt), g.target),
         f.set_by_hand, f.note
  from d cross join ok cross join g
  left join f on f.day = d.day left join pl on pl.day = d.day left join tot on tot.day = d.day
  where ok.m
  order by d.day
$function$;
CREATE OR REPLACE FUNCTION public.save_path(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); pid uuid := app.try_uuid(p ->> 'id'); x public.paths; rid uuid := app.try_uuid(p ->> 'restaurant_id');
  pos text := btrim(coalesce(p ->> 'position', '')); it jsonb := '[]'; y jsonb; r record;
begin
  if pid is not null then
    select * into x from public.paths where id = pid and status = 'active' for update;
    if x.id is null then raise exception 'This path is no longer there' using errcode = '22023'; end if;
    if not app.path_may_write(x.restaurant_id, x.position) then raise exception 'Group HR or an owner writes group paths; a manager their restaurant''s extras' using errcode = '42501'; end if;
  end if;
  if me_ is null or not app.path_may_write(rid, pos) then raise exception 'Group HR or an owner writes group paths; a manager their restaurant''s extras' using errcode = '42501'; end if;
  if length(pos) < 1 then raise exception 'Choose a position' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]' end) loop
    if not exists (select 1 from app.item_names(y ->> 't', app.try_uuid(y ->> 'id'))) then raise exception 'One of the items is no longer there' using errcode = '22023'; end if;
    continue when it @> jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
    it := it || jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
  end loop;
  if jsonb_array_length(it) < 1 or jsonb_array_length(it) > 60 then raise exception 'Add 1 to 60 items' using errcode = '22023'; end if;
  if exists (select 1 from public.paths o where o.status = 'active' and lower(btrim(o.position)) = lower(pos) and o.restaurant_id is not distinct from rid and o.id is distinct from pid) then
    raise exception 'This position already has a path: change that one' using errcode = '23505';
  end if;
  if pid is null then insert into public.paths (title, position, created_by) values (pos, left(pos, 60), me_) returning id into pid; end if;
  update public.paths set title = coalesce(nullif(left(btrim(p ->> 'title'), 120), ''), pos), title_sr = nullif(left(btrim(p ->> 'title_sr'), 120), ''),
    position = left(pos, 60), restaurant_id = rid, items = it where id = pid;
  -- people already started on their path get the change
  for r in select pp.person_id from public.person_paths pp join public.people q on q.id = pp.person_id
            where lower(btrim(q.job_title)) in (lower(pos), lower(btrim(x.position))) loop
    perform app.path_sync(r.person_id);
  end loop;
  return pid;
end $function$;
CREATE OR REPLACE FUNCTION public.save_skill(s jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); sid uuid := app.try_uuid(s ->> 'id'); x public.skills; rids uuid[]; pts jsonb := '[]'; y jsonb;
  ti text := btrim(coalesce(s ->> 'title', '')); sr text := btrim(coalesce(s ->> 'title_sr', '')); d text := s ->> 'dept'; en text; rs text;
begin
  if sid is not null then
    select * into x from public.skills where id = sid and status = 'active' for update;
    if x.id is null then raise exception 'This skill is no longer there' using errcode = '22023'; end if;
  end if;
  if jsonb_typeof(s -> 'restaurant_ids') = 'array' then
    select array_agg(distinct r.id) into rids from jsonb_array_elements_text(s -> 'restaurant_ids') v join public.restaurants r on r.id = app.try_uuid(v);
    if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
  end if;
  if me_ is null or not app.sop_may_publish_in(d, rids) or (sid is not null and not app.sop_may_publish_in(x.dept, x.restaurant_ids)) then
    raise exception 'A manager sets up skills for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if d is null or d not in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all') then raise exception 'Choose a department' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(s -> 'points') = 'array' then s -> 'points' else '[]' end) loop
    en := left(btrim(coalesce(y ->> 'en', '')), 300); rs := left(btrim(coalesce(y ->> 'sr', '')), 300);
    continue when en = '' and rs = '';
    pts := pts || jsonb_build_array(jsonb_build_object('en', en, 'sr', rs));
  end loop;
  if jsonb_array_length(pts) < 1 or jsonb_array_length(pts) > 12 then raise exception 'List 1 to 12 things to watch for' using errcode = '22023'; end if;
  if sid is null then insert into public.skills (title, dept, created_by) values (left(ti, 120), d, me_) returning id into sid; end if;
  update public.skills set title = left(case when length(ti) >= 2 then ti else sr end, 120), title_sr = nullif(left(sr, 120), ''), dept = d,
    restaurant_ids = rids, points = pts where id = sid;
  return sid;
end $function$;
CREATE OR REPLACE FUNCTION public.save_task_template(t jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  tid uuid := app.try_uuid(t ->> 'id'); rid uuid := app.try_uuid(t ->> 'restaurant_id'); ru text := t ->> 'rule'; sc text := t ->> 'sched';
  pid uuid := app.try_uuid(t ->> 'person_id'); days smallint[]; md int := nullif(t ->> 'month_day', '')::int; ti text := btrim(coalesce(t ->> 'title', ''));
begin
  if tid is not null then select restaurant_id into rid from public.task_templates where id = tid; end if;
  if rid is null or coalesce(app.task_level(app.me(), rid), 0) not in (2, 3) then raise exception 'Only a manager sets recurring tasks' using errcode = '42501'; end if;
  if length(ti) < 2 then raise exception 'Write what needs doing' using errcode = '22023'; end if;
  if ru is null or ru not in ('person', 'mod', 'head_chef', 'bar_lead') then raise exception 'Choose who does it' using errcode = '22023'; end if;
  if ru = 'person' and (pid is null or not app.may_task(rid, pid)) then raise exception 'You cannot give this person a task' using errcode = '42501'; end if;
  select array_agg(distinct x::smallint order by x::smallint) into days from jsonb_array_elements_text(case when jsonb_typeof(t -> 'weekdays') = 'array' then t -> 'weekdays' else '[]' end) x;
  if sc is null or sc not in ('daily', 'weekly', 'monthly') or (sc = 'weekly' and days is null) or (sc = 'monthly' and md is null) then
    raise exception 'Choose when it repeats' using errcode = '22023';
  end if;
  if tid is null then
    insert into public.task_templates (restaurant_id, title, rule, sched, created_by) values (rid, left(ti, 120), ru, sc, app.me()) returning id into tid;
  end if;
  update public.task_templates set title = left(ti, 120), title_sr = nullif(left(btrim(t ->> 'title_sr'), 120), ''), note = nullif(left(btrim(t ->> 'note'), 500), ''),
    dept = nullif(t ->> 'dept', ''), rule = ru, person_id = case when ru = 'person' then pid end, sched = sc,
    weekdays = case when sc = 'weekly' then days end, month_day = case when sc = 'monthly' then md end,
    due_time = nullif(t ->> 'due_time', '')::time, check_done = coalesce((t ->> 'check_done')::boolean, false),
    needs_photo = coalesce((t ->> 'needs_photo')::boolean, false), active = true
   where id = tid;
  return tid;
end $function$;
CREATE OR REPLACE FUNCTION public.set_auditor(p_pid uuid, p_on boolean, p_reason text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not coalesce(app.is_owner(), false) then raise exception 'Only an owner gives cross-restaurant audits' using errcode = '42501'; end if;
  if not p_on then delete from public.audit_auditors where person_id = p_pid; return; end if;
  if not app.has_gm_role(p_pid, null) then raise exception 'Cross-restaurant audits are for managers' using errcode = '23514'; end if;
  if length(coalesce(trim(p_reason), '')) < 3 then raise exception 'Give a reason' using errcode = '23514'; end if;
  insert into public.audit_auditors (person_id, reason, granted_by) values (p_pid, left(trim(p_reason), 300), app.me())
  on conflict (person_id) do update set reason = excluded.reason, granted_by = excluded.granted_by, granted_at = now();
end $function$;
CREATE OR REPLACE FUNCTION public.set_card_terminals(rid uuid, names text[])
 RETURNS text[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare clean text[];
begin
  if not (app.can(rid, 'payroll', 2) or app.is_gm(rid)) then raise exception 'Only a manager or HR can set card terminals' using errcode = '42501'; end if;
  select coalesce(array_agg(x.n order by x.o), '{}') into clean
    from (select trim(n) as n, min(o) as o from unnest(names) with ordinality u(n, o) where trim(n) <> '' group by trim(n)) x;
  if cardinality(clean) > 8 then raise exception 'Up to 8 terminals' using errcode = '22023'; end if;
  update public.restaurants set card_terminals = clean where id = rid;
  return clean;
end $function$;
CREATE OR REPLACE FUNCTION public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text; it jsonb; mn numeric; mx numeric;
begin
  if p_rid is null or not coalesce(case when p_which like 'kitchen%' and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef() else app.can(p_rid, 'hr_records', 2) end, false) then raise exception '%', case when p_which like 'kitchen%' and app.group_chef_id() is not null then 'The corporate chef changes the kitchen checklists' else 'Only a manager or an owner changes the checklist' end using errcode = '42501'; end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    it := jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
    if x ->> 'type' = 'number' then
      mn := nullif(btrim(coalesce(x ->> 'min', '')), '')::numeric; mx := nullif(btrim(coalesce(x ->> 'max', '')), '')::numeric;
      if mn > mx then raise exception 'The lowest value is above the highest for: %', en; end if;
      it := it || jsonb_strip_nulls(jsonb_build_object('type', 'number', 'unit', left(btrim(coalesce(x ->> 'unit', '')), 10), 'min', mn, 'max', mx,
              'optional', case when (x ->> 'optional')::boolean then true end));
    end if;
    if it ->> 'type' = 'yesno' then
      -- an app that does not send the box keeps what the item had
      if x ? 'alert' then
        if coalesce((x ->> 'alert')::boolean, false) then it := it || '{"alert":true}'::jsonb; else it := it || '{"alert":false}'::jsonb; end if;
      else
        it := it || jsonb_build_object('alert', coalesce((select (o ->> 'alert')::boolean from public.form_templates t, jsonb_array_elements(t.fields) o
                  where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and o ->> 'id' = iid), app.safety_item(iid)));
      end if;
    end if;
    if p_which = 'kitchen_opening' and iid = 'k05' and it ->> 'type' = 'number' then it := it || '{"optional": true}'::jsonb; end if;
    out_ := out_ || it;
  end loop;
  if p_which = 'kitchen_opening' and not exists (select 1 from jsonb_array_elements(out_) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') then
    raise exception 'The delivery temperature line stays: the delivery log needs it. You can change its wording and limits';
  end if;
  perform app.checklist_diff(p_rid, p_which, out_);
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $function$;
CREATE OR REPLACE FUNCTION public.set_law_switch(k text, v boolean, reason text DEFAULT NULL::text, p_rid uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare why_ text := nullif(btrim(left(reason, 300)), ''); was boolean; who text; rn text;
begin
  if not app.is_hr_role() then raise exception 'Only group HR switches the labour rules' using errcode = '42501'; end if;
  if not exists (select 1 from public.law_switches where key = k) or v is null then raise exception 'Unknown rule' using errcode = '22023'; end if;
  if not v and length(coalesce(why_, '')) < 3 then raise exception 'Say why this rule is switched off' using errcode = '23514'; end if;
  if p_rid is null then
    was := app.law(k);
    update public.law_switches set is_on = v, changed_by = app.me(), changed_at = now(), why = why_ where key = k and is_on is distinct from v;
  else
    select name into rn from public.restaurants where id = p_rid and kind = 'restaurant';
    if rn is null then raise exception 'Unknown restaurant' using errcode = '22023'; end if;
    was := app.law(k, p_rid);
    if v = app.law(k) then delete from public.law_overrides where restaurant_id = p_rid and key = k;
    else
      insert into public.law_overrides (restaurant_id, key, is_on, why, changed_by) values (p_rid, k, v, why_, app.me())
      on conflict (restaurant_id, key) do update set is_on = excluded.is_on, why = excluded.why, changed_by = excluded.changed_by, changed_at = now()
        where law_overrides.is_on is distinct from excluded.is_on;
    end if;
  end if;
  if was and not v then   -- the owners hear about a rule that no longer protects them
    who := coalesce((select full_name from public.people where id = app.me()), 'HR');
    perform app.notify(o, 'law_off', coalesce(p_rid::text, 'group') || ':' || k || ':' || extract(epoch from clock_timestamp())::bigint, 'A labour rule was switched off',
      format('%s. %s: %s. Reason: %s', (app.law_name(k))[1], coalesce(rn, 'All restaurants'), who, why_), 'Pravilo o radu je isključeno',
      format('%s. %s: %s. Razlog: %s', (app.law_name(k))[2], coalesce(rn, 'Svi restorani'), who, why_), '#/settings?g=law' || coalesce('&lr=' || p_rid, ''))
      from (select distinct ra.person_id as o from public.role_assignments ra where ra.role::text = 'owner' and app.role_live(ra)
              and (ra.restaurant_id is null or p_rid is null or ra.restaurant_id = p_rid)) x where o is distinct from app.me();
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.set_night_consent(pid uuid, p_child_born date, p_single boolean, p_consent date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p public.people; today_ date := (now() at time zone 'Europe/Belgrade')::date; born date;
begin
  select * into p from public.people where id = pid for update;
  if p.id is null or not (app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner()) then
    raise exception 'Only group HR or a manager records this' using errcode = '42501';
  end if;
  if pid = app.me() and not app.is_owner() then
    raise exception 'Someone else records this on your own record' using errcode = '42501';
  end if;
  if p_child_born > today_ or p_child_born < today_ - 18 * 366 then
    raise exception 'Check the child''s date of birth' using errcode = '23514';
  end if;
  if p_consent > today_ then
    raise exception 'The consent is dated the day it was signed, not later than today' using errcode = '23514';
  end if;
  born := greatest(p_child_born, (select max(q.child_birth_date) from public.requests q
                                    where q.person_id in (p.id, p.previous_id) and q.kind = 'maternity' and q.status = 'approved'));
  if p_consent is not null and born is null then
    raise exception 'Give the child''s date of birth first' using errcode = '23514';
  end if;
  if p_consent < born then
    raise exception 'A consent signed before the child was born does not count' using errcode = '23514';
  end if;
  update public.people set child_born = p_child_born, single_parent = coalesce(p_single, false), night_consent_at = p_consent where id = pid;
end $function$;
CREATE OR REPLACE FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not app.can(rid, 'hr_records', 2) then raise exception 'Only a manager or HR can set the restaurant location' using errcode = '42501'; end if;
  if coalesce(acc, 9999) > 100 then
    raise exception 'The location is too rough (about % m). Step near a window or outside the entrance and try again', round(coalesce(acc, 0))
      using errcode = 'P0001';
  end if;
  update public.restaurants set latitude = round(lat, 6), longitude = round(lng, 6),
         clock_radius_m = coalesce(radius, clock_radius_m)
   where id = rid;
end $function$;
CREATE OR REPLACE FUNCTION public.set_sick_details(req uuid, p_note boolean, p_at_work boolean, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; why text := trim(coalesce(p_reason, '')); nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null or q.kind <> 'sick' or q.status <> 'approved' then
    raise exception 'Only an approved sickness has these details' using errcode = '22023';
  end if;
  if not app.can_check_absence(q) or q.person_id = app.me() then
    raise exception 'HR or a manager corrects a sickness' using errcode = '42501';
  end if;
  if coalesce(p_note, false) = coalesce(q.doctor_note, false) and coalesce(p_at_work, false) = coalesce(q.at_work, false) then return; end if;
  if not app.is_group_hr() and (
       exists (select 1 from public.payroll_closes c where c.restaurant_id = q.restaurant_id
                 and c.month >= date_trunc('month', q.start_date)::date and c.month <= q.end_date)
       or app.request_in_locked_week(q.restaurant_id, q.start_date, q.end_date) is not null) then
    raise exception 'This sickness is in a closed payroll month or a locked week. Group HR changes it' using errcode = '42501';
  end if;
  if coalesce(p_note, false) and not coalesce(q.doctor_note, false) and not app.is_hr_role() then
    raise exception 'Group HR accepts a doctor''s note' using errcode = '42501';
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
  select distinct ra.person_id, 'absence_corrected', q.id::text || ':sick:' || extract(epoch from clock_timestamp())::bigint, 'Absence details changed',
         format('%s changed the details of an absence from %s. Open the person''s page to see them.', coalesce(nm, 'Someone'), to_char(q.start_date, 'DD.MM.YYYY')),
         'Promenjeni podaci o odsustvu',
         format('%s je promenio/la podatke o odsustvu od %s. Otvori stranu zaposlenog da ih vidiš.', coalesce(nm, 'Neko'), to_char(q.start_date, 'DD.MM.YYYY')),
         '#/person?id=' || q.person_id
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text = 'group_hr'
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
  on conflict do nothing;
  perform app.notify(q.person_id, 'absence_corrected', q.id::text || ':sickme:' || extract(epoch from clock_timestamp())::bigint, 'Your absence was updated', 'Your absence record was updated. Open the app to see it.',
    'Tvoje odsustvo je ažurirano', 'Evidencija tvog odsustva je ažurirana. Otvori aplikaciju da je vidiš.', '#/me');
end $function$;
CREATE OR REPLACE FUNCTION public.set_skill_needs(p_skill uuid, p_rid uuid, p_positions text[] DEFAULT '{}'::text[], p_departments uuid[] DEFAULT '{}'::uuid[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid) or (app.is_group_chef() and app.chef_dept((select k.dept from public.skills k where k.id = p_skill)))) then raise exception 'A manager or group HR sets which shifts need a skill' using errcode = '42501'; end if;
  if not exists (select 1 from public.skills where id = p_skill and status = 'active' and (restaurant_ids is null or p_rid = any (restaurant_ids))) then
    raise exception 'This skill is not for this restaurant' using errcode = '22023';
  end if;
  delete from public.skill_needs where skill_id = p_skill and restaurant_id = p_rid;
  insert into public.skill_needs (skill_id, restaurant_id, job_title)
    select distinct p_skill, p_rid, left(btrim(x), 60) from unnest(coalesce(p_positions, '{}')) x where btrim(x) <> '';
  insert into public.skill_needs (skill_id, restaurant_id, department_id)
    select p_skill, p_rid, d.id from public.departments d where d.restaurant_id = p_rid and d.id = any (coalesce(p_departments, '{}'));
end $function$;
CREATE OR REPLACE FUNCTION public.set_standard_float(rid uuid, amount numeric)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not (app.can(rid, 'payroll', 2) or app.is_gm(rid)) then raise exception 'Only a manager or HR can set the float' using errcode = '42501'; end if;
  if amount is not null and (amount = 'NaN'::numeric or amount < 0) then raise exception 'The float cannot be below zero' using errcode = '22023'; end if;
  update public.restaurants set standard_float = amount where id = rid;
  return amount;
end $function$;
CREATE OR REPLACE FUNCTION public.start_path(p_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.paths; r record; n int := 0;
begin
  select * into x from public.paths where id = p_id and status = 'active';
  if x.id is null or app.me() is null or not app.path_may_edit(x.restaurant_id) then
    raise exception 'Group HR or an owner writes group paths; a manager their restaurant''s extras' using errcode = '42501';
  end if;
  for r in select q.id from public.people q join public.restaurants h on h.id = q.restaurant_id and h.active
            where not q.is_system and lower(btrim(q.job_title)) = lower(btrim(x.position)) and (x.restaurant_id is null or q.restaurant_id = x.restaurant_id)
              and (q.end_date is null or q.end_date >= app.task_today()) loop
    perform app.path_begin(r.id); n := n + 1;
  end loop;
  return n;
end $function$;
CREATE OR REPLACE FUNCTION public.take_day_out_of_leave(req uuid, d date)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q public.requests; nid uuid; w date[]; why text; x date; seg_a date; segs daterange[] := '{}'; i int;
begin
  select * into q from public.requests where id = req;
  if q.id is null or q.status <> 'approved' or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
     or d not between q.start_date and q.end_date then
    raise exception 'That day is not in this leave' using errcode = '22023';
  end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (case when q.kind = 'sick' then app.can_check_absence(q) else app.can_fix_absence(q) end) then
    -- same rule as the card: maternity, a locked week or a closed month only group HR (round 11)
    if q.kind = 'maternity' then raise exception 'Group HR handles work during a maternity leave' using errcode = '42501'; end if;
    if app.is_group_hr() is not true and (app.request_in_locked_week(q.restaurant_id, q.start_date, q.end_date) is not null
        or exists (select 1 from public.payroll_closes c where c.restaurant_id in (q.restaurant_id, app.home_on(q.person_id, q.start_date))
                     and c.month between date_trunc('month', q.start_date)::date and date_trunc('month', q.end_date)::date)) then
      raise exception 'That leave is in a locked week or a closed payroll month: group HR corrects it' using errcode = '42501';
    end if;
    raise exception 'HR or a manager corrects a recorded absence' using errcode = '42501';
  end if;
  if not app.worked_on(q.person_id, d) then raise exception 'There are no worked hours on that day' using errcode = '23514'; end if;
  select array_agg(g::date order by g) into w from generate_series(q.start_date, q.end_date, interval '1 day') g
   where (q.kind not in ('sick', 'maternity') or g::date <= (now() at time zone 'Europe/Belgrade')::date or g::date = d)   -- "Checked" never marks a planned day
     and app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date);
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
      insert into public.request_faith (request_id, holiday, holiday_sr)
      select nid, f.holiday, f.holiday_sr from public.request_faith f where f.request_id = q.id;
      perform set_config('app.correcting', 'off', true);
    end loop;
  end if;
  perform set_config('app.taking_out', 'off', true);
  delete from public.notifications where kind = 'worked_on_leave' and ref in (select q.person_id || ':' || x2 from unnest(w) x2);
  return 'split';
end $function$;
CREATE OR REPLACE FUNCTION public.task_people(p_task text DEFAULT NULL::text, p_rid uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := p_rid; so boolean := true; t public.tasks; i record; d date := app.task_today(); me_ uuid := app.me(); creating boolean := p_task is null;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if not creating then
    select * into t from public.tasks x where x.id = app.try_uuid(p_task) or x.source_key = p_task;
    if t.id is not null then rid := t.restaurant_id; end if;
    if coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end) is not null then
      select * into i from app.key_info(coalesce(t.source_key, p_task));
      rid := coalesce(rid, i.rid); so := i.staff_ok;
    end if;
  end if;
  if rid is null or app.task_level(me_, rid) is null then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'photo', p.photo_path,
            'role', case app.task_level(p.id, rid) when 3 then 'Manager' when 2 then 'Acting manager' when 1 then 'Department lead' else coalesce(p.job_title, 'Staff') end,
            'on_shift', exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
            'up', case when creating then false else g.up end, 'off', app.away(p.id, d))
          order by app.task_level(p.id, rid) desc, p.full_name), '[]'::jsonb)
    from public.people p
    cross join lateral app.task_may_give(rid, p.id, coalesce(so, true)) g
    where (p.restaurant_id = rid or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = rid and app.role_live(ra)))
      and not p.is_system and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d)
      and case when creating then app.may_task(rid, p.id) else g.ok
            and not p.id = any (app.key_not_ids(coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end))) end);
end $function$;
CREATE OR REPLACE FUNCTION public.undo_closed_day(p_close uuid, why text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c public.daily_closes;
begin
  select * into c from public.daily_closes where id = p_close for update;
  if c.id is null or not c.closed_all_day then raise exception 'This day is not marked closed all day' using errcode = '22023'; end if;
  if not coalesce(app.owns(c.restaurant_id) or app.my_rank(c.restaurant_id) >= app.role_rank('gm'), false) then
    raise exception 'Only a manager or an owner can undo this' using errcode = '42501';
  end if;
  if length(btrim(coalesce(why, ''))) < 3 then raise exception 'Say why you undo it' using errcode = '23514'; end if;
  if not app.owns(c.restaurant_id) and app.business_day() > greatest(c.business_date, (c.closed_at at time zone 'Europe/Belgrade' - interval '6 hours')::date) + 1 then
    raise exception 'Too late to undo here. Ask an owner' using errcode = '23514';
  end if;
  if app.week_locked(c.restaurant_id, c.business_date) then raise exception 'That week is locked' using errcode = '23514'; end if;
  perform app.notify_closed_day(c, 'undo');
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'daily_closes', c.id::text, 'UNDO CLOSED', to_jsonb(c), jsonb_build_object('reason', btrim(why)));
  delete from public.daily_closes where id = p_close;
end $function$;
CREATE OR REPLACE FUNCTION public.verify_audit_action(p_fix uuid, p_ok boolean, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.fixed_by = app.me() then raise exception 'Someone else verifies what you fixed' using errcode = '42501'; end if;
  if a.id is null or not coalesce(app.strong_session() and (app.owns(a.restaurant_id) or e.filled_by = app.me() or (app.is_group_chef() and app.chef_audit_entry(a.entry_id))
       or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), a.restaurant_id))), false) then
    raise exception 'Only the auditor or an owner verifies this (for a self-assessment also a manager)' using errcode = '42501';
  end if;
  if a.status <> 'verify' then raise exception 'This action is not waiting for verification'; end if;
  if not p_ok and length(coalesce(trim(p_note), '')) < 3 then raise exception 'Say what is still wrong'; end if;
  if p_ok then
    update public.audit_fixes set status = 'done', verified_by = app.me(), verified_at = now(), verify_note = nullif(left(trim(p_note), 500), '') where id = p_fix;
  else
    update public.audit_fixes set status = 'open', verify_note = left(trim(p_note), 500) where id = p_fix;
    perform app.notify(a.assignee, 'audit_action', p_fix::text,
      'Corrective action sent back', format('%s: %s', a.label, trim(p_note)),
      'Korektivna mera vraćena', format('%s: %s', coalesce(a.label_sr, a.label), trim(p_note)), '#/');
  end if;
end $function$;
revoke all on function app.law_name(text), app.over_hours(uuid,uuid), app.peer(uuid,uuid), app.peer_left(uuid,uuid[]) from public, anon, authenticated;
alter policy manager_request on public.pay_changes with check (
  (restaurant_id = any ((select app.can_ids('payroll'::text, 1))::uuid[])) and (app.works_at(person_id, restaurant_id) or app.home_on(person_id, effective_date) = restaurant_id)
  and requested_by = app.me() and status = 'pending' and decided_by is null);

update public.role_assignments set role = 'gm' where role = 'manager' and valid_until is null;
commit;
