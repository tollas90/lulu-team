-- Five boards, round 73: a first pay rate may start in a closed month when the start date was corrected back (sent as a correction);
-- a corrected close names every figure that moved and owners are told when a shortage shrinks. No existing row is changed.
begin;
-- a start date corrected back into a closed month: the first rate may start there, the difference goes into the next file as a correction
create or replace function app.first_rate_back(pid uuid, d date) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select d >= (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date
     and exists (select 1 from public.people p where p.id = pid and p.start_date is not null and d >= p.start_date)
     and not exists (select 1 from public.pay_rates x where x.person_id = pid and x.status = 'approved' and x.effective_from <= d)
$function$;
CREATE OR REPLACE FUNCTION app.guard_pay_rate_closed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null or app.first_rate_back(new.person_id, new.effective_from) then return new; end if;
  if exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
              where c.restaurant_id = p.restaurant_id and c.month >= date_trunc('month', new.effective_from)::date) then
    raise exception 'Payroll is already closed for that month. A new rate starts in a month that is still open' using errcode = '23514';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_pay_rates()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op <> 'DELETE' and new.hourly_rate > 5000 and (tg_op = 'INSERT' or new.hourly_rate is distinct from old.hourly_rate) then
    raise exception 'An hourly rate over 5,000 RSD is not accepted: for a monthly salary choose a monthly amount' using errcode = '23514';
  end if;
  if not app.is_owner() then
    if coalesce(new.person_id, old.person_id) = app.me() then
      raise exception 'You cannot set your own pay. HR or the owner does it' using errcode = '42501';
    end if;
    if app.person_rank(coalesce(new.person_id, old.person_id)) >= app.my_rank(coalesce(new.restaurant_id, old.restaurant_id)) then
      raise exception 'You cannot set pay for someone at your level or above' using errcode = '42501';
    end if;
  end if;
  select max(w.week_start) + 6 into last_locked from public.rota_weeks w
   where w.restaurant_id = coalesce(new.restaurant_id, old.restaurant_id) and w.status = 'locked';
  if last_locked is not null and tg_op <> 'DELETE' and (tg_op = 'INSERT' or old.status <> 'approved')
     and not exists (select 1 from public.pay_rates x where x.person_id = new.person_id and x.status = 'approved' and x.effective_from <= new.effective_from)
     and (app.first_rate_back(new.person_id, new.effective_from) or not exists (select 1 from public.payroll_closes c where c.restaurant_id in (new.restaurant_id, app.home_on(new.person_id, new.effective_from)) and c.month >= date_trunc('month', new.effective_from)::date)) then
    last_locked := null;
  end if;
  if last_locked is not null and not (tg_op = 'UPDATE' and old.status = 'pending' and new.status in ('approved', 'rejected')
       and row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
           is not distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross)) and (
       (tg_op <> 'INSERT' and old.effective_from <= last_locked and old.status = 'approved')
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    if old.status = 'approved' and not app.is_group_hr() then
      raise exception 'An approved rate is removed by group HR' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.set_by := app.me();
    new.set_at := now();
    -- every new rate waits for a second person (group HR or owner) to approve it
    new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    if not (app.is_group_hr() or app.is_owner()) then new.import_id := null; end if;
    return new;
  end if;
  -- round 60: a rate that was turned down can be asked again for the same day, with a new figure
  if old.status = 'rejected' and new.status = 'rejected' then
    new.status := 'pending'; new.set_by := app.me(); new.set_at := now(); new.approved_by := null; new.approved_at := null; new.import_id := null;
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  new.import_id := old.import_id;
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    new.status := 'pending';
    new.set_by := app.me(); new.set_at := now();
    new.import_id := null;
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' or new.status not in ('approved', 'rejected') then
      raise exception 'Only a waiting rate can be approved or turned down' using errcode = '42501';
    end if;
    if not app.is_group_hr() then
      raise exception 'Group HR approves pay rates' using errcode = '42501';
    end if;
    if old.set_by = app.me() then
      raise exception 'Someone else must approve a rate you asked for' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can approve their pay' using errcode = '42501';
    end if;
    new.approved_by := app.me(); new.approved_at := now();
  else
    new.approved_by := old.approved_by; new.approved_at := old.approved_at;
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.payroll_warnings(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb; base jsonb;
begin
  j := app.rules_at(m1);
  -- the month is worked out once and used by every list below (round 43)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', x.person_id, 'full_name', x.full_name, 'hourly_rate', x.hourly_rate, 'monthly_gross', x.monthly_gross)), '[]'::jsonb) into base from app.payroll_month_live(rid, m0) x;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric));
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name), '[]'::jsonb) into ended
    from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('salaried_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.n) order by y.full_name), '[]'::jsonb) from (
      select x.person_id, x.full_name, count(distinct d.day) as n
        from (select distinct b.person_id, b.full_name from jsonb_to_recordset(base) as b(person_id uuid, full_name text, monthly_gross numeric) where b.monthly_gross is not null) x
        join lateral (select s.work_date as day from public.shifts s where s.person_id = x.person_id and s.kind = 'work' and s.work_date between m0 and m1
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'unrated', (select coalesce(jsonb_agg(to_jsonb(u)), '[]'::jsonb) from app.unrated(rid, m0) u),
    'unrated_closed', (select coalesce(jsonb_agg(to_jsonb(u) || jsonb_build_object('month', c.month) order by c.month), '[]'::jsonb) from public.payroll_closes c cross join lateral app.unrated(c.restaurant_id, c.month) u
                        where c.restaurant_id = rid and c.month < m0 and c.month >= (m0 - interval '6 months')::date and (u.hours > 0 or u.rate_from is not null)), 'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
-- a corrected close: all first money figures stay on record; the approver sees every figure that moved; owners are told when a difference shrinks
alter table public.daily_closes add column if not exists first_figures jsonb;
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
        new.original_paid_outs := old.paid_outs; new.original_voids := old.voids + old.comps;
        new.first_figures := jsonb_build_object('float_amount', old.float_amount, 'cash_expected', old.cash_expected, 'tips_paid_cash', old.tips_paid_cash, 'card_tips', old.card_tips, 'other_payments', old.other_payments);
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
CREATE OR REPLACE FUNCTION app.money_text(o daily_closes, n daily_closes, lang text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select string_agg(case lang when 'sr' then sr else en end || ' ' || coalesce(to_char(round(a), 'FM999,999,999,990'), '–') || ' → ' || coalesce(to_char(round(b), 'FM999,999,999,990'), '–') || ' RSD', ' · ' order by k)
  from (values (1, 'sales', 'promet', o.net_sales, n.net_sales), (2, 'cash', 'gotovina', o.cash_counted, n.cash_counted), (3, 'expected cash', 'očekivana gotovina', o.cash_expected, n.cash_expected),
    (4, 'cards', 'kartice', o.card_payments, n.card_payments), (5, 'terminal', 'terminal', o.card_terminal, n.card_terminal),
    (6, 'paid-outs', 'isplate iz kase', o.paid_outs, n.paid_outs), (7, 'voids and comps', 'storna i gratis', o.voids + o.comps, n.voids + n.comps),
    (8, 'float', 'depozit u kasi', o.float_amount, n.float_amount), (9, 'card tips', 'bakšiš na karticama', o.card_tips, n.card_tips), (10, 'card tips from the till', 'bakšiš isplaćen iz kase', o.tips_paid_cash, n.tips_paid_cash),
    (11, 'other payments', 'ostala plaćanja', o.other_payments, n.other_payments), (12, 'cash difference', 'razlika u gotovini', o.cash_diff, n.cash_diff), (13, 'card difference', 'razlika na karticama', o.card_diff, n.card_diff)) v(k, en, sr, a, b)
  where a is distinct from b
$function$;
CREATE OR REPLACE FUNCTION app.close_signoff_ask()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who uuid := coalesce(app.me(), new.closed_by); x record; sid uuid; lbl_en text; lbl_sr text; det_sr text; again boolean;
begin
  select name into rn from public.restaurants where id = new.restaurant_id;
  for x in
    select * from (values
      ('witness', new.witness_id, case when tg_op = 'UPDATE' then old.witness_id end,
        concat_ws(' · ', case when abs(new.cash_diff) > 0 then 'cash ' || case when new.cash_diff > 0 then '+' else '' end || to_char(round(new.cash_diff), 'FM999,999,999,990') || ' RSD' end,
                         case when coalesce(trim(new.pay_gap_reason), '') <> '' then 'payments vs sales ' || to_char(round(new.pay_gap), 'FM999,999,999,990') || ' RSD' end,
                         case when new.other_payments > 0 then 'other payments ' || to_char(round(new.other_payments), 'FM999,999,999,990') || ' RSD' end)),
      ('void', new.void_approver_id, case when tg_op = 'UPDATE' then old.void_approver_id end, 'voids and comps ' || to_char(round(new.voids + new.comps), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.voids + new.comps <> old.voids + old.comps then ' (before: ' || to_char(round(old.voids + old.comps), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('paid_out', new.paid_out_approver_id, case when tg_op = 'UPDATE' then old.paid_out_approver_id end, 'paid-outs ' || to_char(round(new.paid_outs), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.paid_outs <> old.paid_outs then ' (before: ' || to_char(round(old.paid_outs), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid,
        concat_ws(' · ', new.edit_reason, case when tg_op = 'UPDATE' then nullif(app.money_text(old, new, 'en'), '') end))
    ) v(role, pid, old_pid, detail)
  loop
    -- the same approver, another amount: they are asked again about the new one; a "not me" stays as it is (round 72)
    again := tg_op = 'UPDATE' and case x.role when 'paid_out' then new.paid_outs <> old.paid_outs when 'void' then new.voids + new.comps <> old.voids + old.comps else false end;
    continue when x.pid is null or (x.pid is not distinct from x.old_pid and not again) or x.pid = who;
    insert into public.close_signoffs (close_id, restaurant_id, business_date, role, person_id, named_by, detail)
    values (new.id, new.restaurant_id, new.business_date, x.role, x.pid, who, x.detail)
    on conflict (close_id, role, person_id) where role <> 'edit' do update set detail = excluded.detail, named_by = excluded.named_by, asked_at = now(),
      answer = null, answered_at = null, note = null, escalated_at = null
      where again and public.close_signoffs.answer is distinct from 'no'
    returning id into sid;
    continue when sid is null;
    update public.notifications set read_at = now() where person_id = x.pid and kind = 'close_signoff' and ref = sid::text and read_at is null;
    lbl_en := case x.role when 'witness' then 'witness to the cash count' when 'void' then 'approver of voids and comps'
                          when 'paid_out' then 'approver of paid-outs' else 'approver of a change to the figures' end;
    lbl_sr := case x.role when 'witness' then 'svedok brojanja kase' when 'void' then 'odobrio/la storna i gratis'
                          when 'paid_out' then 'odobrio/la isplate iz kase' else 'odobrio/la izmenu cifara' end;
    det_sr := replace(replace(replace(replace(replace(coalesce(x.detail, ''), 'payments vs sales', 'plaćanja prema prometu'), 'other payments', 'ostala plaćanja'),
                      'voids and comps', 'storna i gratis'), 'paid-outs', 'isplate iz kase'), 'cash ', 'kasa ');
    det_sr := replace(det_sr, '(before:', '(pre:');
    if x.role = 'edit' then det_sr := concat_ws(' · ', new.edit_reason, nullif(app.money_text(old, new, 'sr'), '')); end if;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.pid, 'close_signoff', sid::text,
            'Confirm the close',
            format('%s, %s: %s named you as %s (%s). Confirm it was you.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'A manager'), lbl_en, coalesce(x.detail, '')),
            'Potvrdi zatvaranje dana',
            format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY.'),
                   coalesce((select full_name from public.people where id = who), 'Menadžer'), lbl_sr, det_sr),
            '#/signoff?id=' || sid);
    sid := null;
  end loop;
  if tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and (new.net_sales < old.net_sales or new.cash_counted < old.cash_counted or new.paid_outs > old.paid_outs or new.voids + new.comps > old.voids + old.comps
      or greatest(abs(coalesce(old.cash_diff, 0)) - abs(coalesce(new.cash_diff, 0)), abs(coalesce(old.card_diff, 0)) - abs(coalesce(new.card_diff, 0))) > (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g)) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Figures lowered after the close' else 'Figures changed after the close' end,
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Cifre smanjene posle zatvaranja' else 'Cifre promenjene posle zatvaranja' end, format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end $function$;
commit;
