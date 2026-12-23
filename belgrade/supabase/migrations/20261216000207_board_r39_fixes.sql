-- Board round 39 (23 Dec).
-- A: "Changed after the close", the first figures and the closing time of a day are kept by the database; a direct request could wipe them.
--    Rewording a reason already saved needs an edit reason and a second manager, like a changed figure.
-- B: the unused leave of someone who left is counted on their last day, so days carried from last year are not lost when payroll is closed after 30 June.
-- C: a login reset of someone with a group-wide role needs a group owner or group HR.
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000207'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000207 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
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
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.leave_left(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with c as (select app.carry_in(pid, yr) as carry),
  early as (select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, app.carry_until(pid, yr)), yr)), 0) as used
            from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
              and q.start_date <= app.carry_until(pid, yr) and q.end_date >= make_date(yr, 1, 1))
  select app.leave_base(pid, yr)
       + (select case when least((now() at time zone 'Europe/Belgrade')::date, (select p.end_date from public.people p where p.id = pid and extract(year from p.end_date) = yr)) <= app.carry_until(pid, yr) then c.carry
                      else least(c.carry, (select used from early)) end from c)
$function$;

CREATE OR REPLACE FUNCTION public.start_login_reset(pid uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not (app.can(p.restaurant_id, 'hr_records', 2) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id))) then
    return false;
  end if;
  if exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)
              and case when ra.restaurant_id is null then not (app.is_owner() or app.is_group_hr()) else not app.can(ra.restaurant_id, 'hr_records', 2) end) then return false; end if;
  if not app.standing_manager(pid, null) then
    update public.people set docs_locked = true, docs_ok_at = null where id = pid;
    delete from app.doc_codes where person_id = pid;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', p.restaurant_id));
  return true;
end $function$;

commit;
