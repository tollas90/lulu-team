-- Five boards, round 72: a correction of paid-outs or voids shows the amounts and asks the named approver again; Find cover puts
-- people the labour rules refuse last; a week copied twice adds nobody twice; one N/A in a small audit section keeps the ranking;
-- whoever is handed a repair sees its description and photo. No existing row is changed.
begin;
-- find cover: whoever the labour rules refuse for this shift is shown last, with the reason, and is not offered for a call
CREATE OR REPLACE FUNCTION public.cover_candidates(oid uuid)
 RETURNS TABLE(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text, phone text, missing jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o),
  c as (
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id as same,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1) as hrs,
         coalesce(app.starter_block(p.id), app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null)) as blk, p.phone, app.skill_missing_json(o.restaurant_id, o.job_title, o.department_id, p.id) as miss
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person and not p.off_rota
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date))
  select * from c order by c.blk is not null, c.miss is not null, c.same desc, c.hrs, c.full_name
  limit 40
$function$;
CREATE OR REPLACE FUNCTION public.cover_elsewhere(oid uuid)
 RETURNS TABLE(person_id uuid, full_name text, home_id uuid, home text, department text, job_title text, same_department boolean, blocked text, asked boolean, missing jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with o as (select os.*, (select d.name from public.departments d where d.id = os.department_id) as dname
               from public.open_shifts os
              where os.id = oid and os.filled_at is null and app.rota_edit_ok(os.restaurant_id, os.department_id))
  select p.id, p.full_name, h.id, h.name, d.name, p.job_title, d.name is not distinct from o.dname,
         case when coalesce(app.starter_block(p.id), app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null)) is not null then 'Not available' end,
         exists (select 1 from public.borrow_asks b where b.open_shift_id = o.id and b.person_id = p.id and b.answer is null),
         app.skill_missing_json(o.restaurant_id, o.job_title, o.department_id, p.id)
  from o
  join public.restaurants here on here.id = o.restaurant_id
  join public.people p on p.restaurant_id <> o.restaurant_id
  join public.restaurants h on h.id = p.restaurant_id and h.kind = 'restaurant'
  left join public.departments d on d.id = p.department_id
  where here.kind = 'restaurant' and not p.off_rota and not p.is_system and p.id is distinct from o.from_person
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not app.works_at(p.id, o.restaurant_id)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at + interval '11 hours' and s.end_at > o.start_at - interval '11 hours')
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 7 desc, 8 nulls first, 4, 2
  limit 40
$function$;
-- copying a week twice (two screens open) does not put anyone in twice
CREATE OR REPLACE FUNCTION public.copy_shifts(rows jsonb)
 RETURNS TABLE(added integer, skipped jsonb)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r jsonb; n int := 0; sk jsonb := '[]'::jsonb; nm text;
begin
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 500 then raise exception 'Copy up to 500 shifts at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    continue when exists (select 1 from public.shifts s where s.restaurant_id = (r ->> 'restaurant_id')::uuid and s.person_id = (r ->> 'person_id')::uuid and s.work_date = (r ->> 'work_date')::date
      and s.kind = coalesce(r ->> 'kind', 'work')
      and (s.start_at is null or (s.start_at < (r ->> 'end_at')::timestamp and s.end_at > (r ->> 'start_at')::timestamp)));
    begin
      insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note, job_title)
      values ((r ->> 'restaurant_id')::uuid, (r ->> 'person_id')::uuid, nullif(r ->> 'department_id', '')::uuid, (r ->> 'work_date')::date,
              coalesce(r ->> 'kind', 'work'), (r ->> 'start_at')::timestamp, (r ->> 'end_at')::timestamp,
              coalesce((r ->> 'break_min')::int, 0), r ->> 'note', r ->> 'job_title');
      n := n + 1;
    exception when others then
      select full_name into nm from public.people where id = (r ->> 'person_id')::uuid;
      sk := sk || jsonb_build_object('person_id', r ->> 'person_id', 'person', coalesce(nm, ''), 'date', r ->> 'work_date',
                                     'why', case when sqlstate = '42501' and sqlerrm like '%row-level security%' then 'You cannot plan this person here' else sqlerrm end);
    end;
  end loop;
  return query select n, sk;
end $function$;
-- one "not applicable" in a small section does not take the whole audit out of the ranking
CREATE OR REPLACE FUNCTION app.audit_result(flds jsonb, ans jsonb, OUT sections jsonb, OUT score numeric, OUT crit_fail boolean, OUT low_coverage boolean)
 RETURNS record
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with items as (
    select f ->> 'section' as sec, f ->> 'section_en' as sec_en, ord, (f ->> 'points')::numeric as pts,
           coalesce((f ->> 'critical')::boolean, false) as crit, ans ->> (f ->> 'id') as a
    from jsonb_array_elements(flds) with ordinality t(f, ord) where f ->> 'type' = 'check'),
  s as (
    select sec, max(sec_en) as sec_en, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx,
           coalesce(sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end), 0) as earned,
           coalesce(bool_or(crit and a in ('no', 'partly')), false) as crit_no,
           count(*) filter (where a = 'na') >= 2 and count(*) filter (where a = 'na') * 10 > count(*) * 3 as low
    from items group by sec)
  select jsonb_agg(jsonb_build_object('name', sec, 'name_en', sec_en, 'earned', earned, 'max', mx, 'crit', crit_no, 'low', low) order by o),
         round(100 * sum(earned) / nullif(sum(mx), 0), 1), coalesce(bool_or(crit_no), false), coalesce(bool_or(low), false)
  from s
$function$;
-- whoever is handed a repair sees what is wrong and the photo
CREATE OR REPLACE FUNCTION app.issue_json(i ops_issues, r jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
AS $function$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind,
    'title', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title else 'Incident: ' || app.cat_word(i.category, false) end,
    'title_sr', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title_sr else 'Incident: ' || app.cat_word(i.category, true) end,
    'detail', case when f.full_ or f.read_ then i.detail end,
    'can_close', f.read_ or (not i.injury and i.status = 'open' and app.holds_issue(i.id)), 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'category', i.category, 'urgent', i.urgent, 'photo', case when f.full_ then i.photo end,
    'by', case when f.full_ or i.kind <> 'incident' then (select full_name from public.people where id = i.created_by) end, 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ or f.fix_ then i.closed_note end,
    'details_due', i.details_due, 'can_details', (r ->> 'notes')::boolean,
    'needs_reading', coalesce(i.check_item ->> 'type' = 'number' and i.check_item ->> 'delivery' is null, false), 'delivery', i.check_item ->> 'delivery' is not null, 'unit', i.check_item ->> 'unit',
    'min', i.check_item -> 'min', 'max', i.check_item -> 'max', 'closed_reading', i.closed_reading,
    'done_by', (select full_name from public.people where id = i.done_by), 'done_note', case when f.full_ or f.fix_ or f.read_ then i.done_note end,
    'done_mine', i.done_by is not null and i.done_by = (r ->> 'me')::uuid,
    'can_verify', i.status = 'open' and i.done_by is not null and i.done_by <> (r ->> 'me')::uuid and ((r ->> 'manages')::boolean or (r ->> 'hr')::boolean or (r ->> 'owns')::boolean)
                  and (f.full_ or f.fix_ or i.kind <> 'incident'),
    'verified_by', (select full_name from public.people where id = i.verified_by))
  from (select case when i.kind = 'incident' then app.issue_reads(i, r)
                    else coalesce(i.created_by = (r ->> 'me')::uuid, false) or (r ->> 'manages')::boolean or (r ->> 'cc')::boolean or (r ->> 'hr')::boolean or (r ->> 'gm')::boolean
                         or (i.kind = 'maintenance' and not i.injury and i.status = 'open' and app.holds_issue(i.id)) end as full_,
               coalesce(i.ever_food, false) and not i.injury and ((r ->> 'owns')::boolean or (r ->> 'ceo')::boolean) as fix_,
               app.issue_reading(i, r) as read_ offset 0) f
$function$;
CREATE OR REPLACE FUNCTION app.may_see_file(bkt text, p text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a text[] := string_to_array(p, '/'); r uuid := app.try_uuid(a[1]); x uuid := app.try_uuid(a[2]);
begin
  if app.me() is null or r is null or x is null then return false; end if;
  if bkt = 'sick-notes' then return x = app.me() or app.is_hr_role(); end if;
  if bkt = 'issue-photos' then return x = app.me() or exists (select 1 from public.ops_issues o where o.photo = p and o.kind = 'maintenance' and not o.injury and o.status = 'open' and app.holds_issue(o.id))
      or ((app.manages(r) or app.is_group_hr())
      and (not exists (select 1 from public.ops_issues o where o.photo = p and o.kind = 'incident') or app.reads_incident(r, x))); end if;
  if bkt = 'audit-photos' then
    return app.can(r, 'rota_edit', 2) or app.can(r, 'control_centre', 1) or app.is_auditor() or app.lead_audit_entry(x)
           or exists (select 1 from public.audit_fixes f where f.entry_id = x and f.assignee = app.me());
  end if;
  return false;
end $function$;
-- a correction of paid-outs or voids: the first figures stay on record, everyone sees them, and the named approver is asked again
alter table public.daily_closes add column if not exists original_paid_outs numeric(14,2), add column if not exists original_voids numeric(14,2);
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'original_paid_outs', 'original_voids', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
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
    new.original_paid_outs := old.original_paid_outs; new.original_voids := old.original_voids;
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
    new.original_paid_outs := null; new.original_voids := null;
  end if;
  return new;
end $function$;
create or replace function app.money_text(o daily_closes, n daily_closes, lang text) returns text language sql immutable set search_path to 'public', 'pg_temp' as $function$
  select string_agg(case lang when 'sr' then sr else en end || ' ' || coalesce(to_char(round(a), 'FM999,999,999,990'), '–') || ' → ' || coalesce(to_char(round(b), 'FM999,999,999,990'), '–') || ' RSD', ' · ' order by k)
  from (values (1, 'sales', 'promet', o.net_sales, n.net_sales), (2, 'cash', 'gotovina', o.cash_counted, n.cash_counted), (3, 'expected cash', 'očekivana gotovina', o.cash_expected, n.cash_expected),
    (4, 'cards', 'kartice', o.card_payments, n.card_payments), (5, 'terminal', 'terminal', o.card_terminal, n.card_terminal),
    (6, 'paid-outs', 'isplate iz kase', o.paid_outs, n.paid_outs), (7, 'voids and comps', 'storna i gratis', o.voids + o.comps, n.voids + n.comps)) v(k, en, sr, a, b)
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
  if tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and (new.net_sales < old.net_sales or new.cash_counted < old.cash_counted or new.paid_outs > old.paid_outs or new.voids + new.comps > old.voids + old.comps) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Figures lowered after the close' else 'Figures changed after the close' end,
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Cifre smanjene posle zatvaranja' else 'Cifre promenjene posle zatvaranja' end, format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end $function$;
commit;
