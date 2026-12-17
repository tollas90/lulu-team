-- Panel of 300, round 4 fixes.
-- A the minimum wage: setting a month carries forward only until the next month that has its own rate; HR sees the dated list.
-- B Close the day: the witness is checked only when named or changed (a witness who left later no longer freezes the close);
--   photo paths must be this restaurant's uploaded files; replacing a saved Z or slip photo after the close needs the reason
--   and a second manager like any other change.
-- C audits: a critical item marked Not applicable needs a note.
-- D extra hours: more can be agreed in a week that already has an agreement (contract + all agreed <= full time); a waiting
--   ask from one restaurant is not rewritten by another; the home restaurant's managers are told of a cover restaurant's ask;
--   the person agrees to the exact hours they were shown; the rota block names contract + agreed hours.
-- E a new start keeps the documents unlocked as they were, moves an open HR code, and carries consent and the privacy notice
--   only when the employer stays the same.
-- F leave (not sickness) cannot be approved over days already worked, so the balance and the leave letter match pay; a sick
--   note may cover a day the person went home sick; hours cannot be added on a day of approved leave, nor on a sick day other
--   than the first.
-- G labour and department labour count years of service from service_from, as payroll does.
-- H the leave average for hourly part-timers includes their regular hours above the contract (+26%).
-- I a request in a locked week points the manager to group HR's late approval; anon cannot run three internal functions.
begin;

-- run-once guard: an old migration run again would undo later fixes (inside the transaction, so nothing runs after it)
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000123'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000123 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A the minimum wage: carried forward only to later versions that had the same (inherited) rate
CREATE OR REPLACE FUNCTION public.set_min_wage(amount numeric, from_month date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare m0 date := date_trunc('month', from_month)::date; pack text := (select rule_pack from public.group_settings limit 1);
        stop_at date; today_d date := (now() at time zone 'Europe/Belgrade')::date; prev numeric;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or the owner sets this' using errcode = '42501'; end if;
  if amount is null or amount <= 0 or amount > 5000 then raise exception 'Enter the minimum gross pay for one hour, in RSD' using errcode = '22023'; end if;
  if exists (select 1 from public.payroll_closes x where x.month >= m0) then
    raise exception 'Payroll is already closed for that month. A new rate starts in a month that is still open' using errcode = '23514';
  end if;
  prev := (app.rules_at(m0) ->> 'min_hourly_gross')::numeric;
  -- the first later version that sets its own, different rate: from there on its rate stays
  select min(v.effective_from) into stop_at from public.rule_pack_versions v
   where v.code = pack and v.effective_from > m0 and (v.rules ->> 'min_hourly_gross')::numeric is distinct from prev;
  insert into public.rule_pack_versions (code, effective_from, rules)
  values (pack, m0, app.rules_at(m0) || jsonb_build_object('min_hourly_gross', amount))
  on conflict (code, effective_from) do update set rules = rule_pack_versions.rules || jsonb_build_object('min_hourly_gross', amount), set_at = now();
  update public.rule_pack_versions set rules = rules || jsonb_build_object('min_hourly_gross', amount), set_at = now()
   where code = pack and effective_from > m0 and (stop_at is null or effective_from < stop_at);
  -- the current pack follows whatever is in force today
  update public.rule_packs set rules = rules || jsonb_build_object('min_hourly_gross', (app.rules_at(today_d) ->> 'min_hourly_gross')::numeric)
   where code = pack and (app.rules_at(today_d) ->> 'min_hourly_gross') is not null;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'rule_packs', pack, 'MINIMUM WAGE SET', jsonb_build_object('amount', amount, 'from', m0, 'kept_from', stop_at));
end $$;
revoke all on function public.set_min_wage(numeric, date) from public, anon;
grant execute on function public.set_min_wage(numeric, date) to authenticated;
create or replace function public.min_wage_now() returns jsonb
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select jsonb_build_object('amount', (app.rules_at((now() at time zone 'Europe/Belgrade')::date) ->> 'min_hourly_gross')::numeric,
    'later', coalesce((select jsonb_agg(jsonb_build_object('from', v.effective_from, 'amount', (v.rules ->> 'min_hourly_gross')::numeric) order by v.effective_from)
                       from public.group_settings g join public.rule_pack_versions v on v.code = g.rule_pack
                       where v.effective_from > (now() at time zone 'Europe/Belgrade')::date and v.rules ? 'min_hourly_gross'
                         and (v.rules ->> 'min_hourly_gross')::numeric is distinct from
                             (app.rules_at(v.effective_from - 1) ->> 'min_hourly_gross')::numeric), '[]'::jsonb))
$$;
revoke all on function public.min_wage_now() from public, anon;
grant execute on function public.min_wage_now() to authenticated;

-- a file exists in storage (always true where there is no storage, e.g. a local test database)
create or replace function app.storage_has(b text, n text) returns boolean
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare r boolean;
begin
  if to_regclass('storage.objects') is null then return true; end if;
  execute 'select exists (select 1 from storage.objects where bucket_id = $1 and name = $2)' into r using b, n;
  return r;
end $f$;
revoke all on function app.storage_has(text, text) from public, anon, authenticated;

-- B Close the day: witness checked when named, photos are real files of this restaurant, replacing a photo needs a reason
CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file'];
  gap numeric;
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
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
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
    if not app.works_now(new.void_approver_id, new.restaurant_id) then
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
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if not app.works_now(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and new.report_file is null
     and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '' or old.report_file is not null) then
    raise exception 'Add a photo of the Z report' using errcode = '23514';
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
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_now(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
  end if;
  return new;
end $$;

-- C a critical item marked Not applicable needs a note
CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; missing text[] := '{}'; crit_na text[] := '{}';
        secs jsonb; sc numeric;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and e.kind = 'audit' then
    raise exception 'A finished audit cannot be changed. Start a new one' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (fld ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(fld ->> 'id', v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (fld ->> 'id' || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_note', x);
      end if;
      x := ans ->> (fld ->> 'id' || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_photo', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> (fld ->> 'id') = 'na'
         and coalesce(trim(clean ->> (fld ->> 'id' || '_note')), '') = '' then
        crit_na := crit_na || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  -- Score: per section, Yes = full points, Partly = half, No = 0, Not applicable left out; a critical No fails the whole audit (score 0).
  if exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    with items as (
      select f ->> 'section' as sec, ord, (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit, clean ->> (f ->> 'id') as a
      from jsonb_array_elements(e.fields) with ordinality t(f, ord) where f ->> 'type' = 'check'),
    s as (
      select sec, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx, bool_or(crit and a = 'no') as crit_no,
             case when bool_or(crit and a = 'no') then 0
                  else sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end) end as earned
      from items group by sec)
    select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o),
           case when bool_or(s.crit_no) then 0 else round(100 * sum(earned) / nullif(sum(mx), 0), 1) end
      into secs, sc from s;
  end if;
  update public.form_entries
     set answers = clean, sections = secs, score = sc,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a fix on Today; a corrected answer closes or reopens it.
  if finish and e.kind = 'audit' then
    delete from public.audit_fixes a where a.entry_id = entry and a.status = 'open'
      and coalesce(clean ->> a.item_id, '') not in ('partly', 'no');
    insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo)
    select entry, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', clean ->> (f ->> 'id'),
           clean ->> (f ->> 'id' || '_note'), clean ->> (f ->> 'id' || '_photo')
    from jsonb_array_elements(e.fields) f
    where f ->> 'type' = 'check' and clean ->> (f ->> 'id') in ('partly', 'no')
    on conflict (entry_id, item_id) do update set answer = excluded.answer, note = excluded.note, photo = excluded.photo
      where audit_fixes.status = 'open';
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', sc);
end $$;

-- D extra hours: one waiting ask per person and week; several agreements may add up to full time
drop index if exists public.extra_hours_one_per_week;
create unique index if not exists extra_hours_one_waiting on public.extra_hours (person_id, week_start) where declined_at is null and agreed_at is null;
drop function if exists public.ask_extra_hours(uuid, date, numeric, uuid);
CREATE OR REPLACE FUNCTION public.ask_extra_hours(pid uuid, week date, hrs numeric, at_rid uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text; p record;
        fw numeric := coalesce((app.rules_at(week) ->> 'week_hours')::numeric, 40); x record; agreed numeric; asker uuid;
        mon date := (now() at time zone 'Europe/Belgrade')::date - (extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 1);
begin
  -- the asking restaurant: the home restaurant, or the restaurant where the shift is
  asker := case when at_rid is not null and at_rid <> rid then at_rid else rid end;
  if not app.can(asker, 'rota_edit', 2) then
    raise exception 'Only a manager of their restaurant, or of the restaurant where the shift is, asks for this' using errcode = '42501';
  end if;
  select * into p from public.people where id = pid;
  if p is null or p.agency or p.week_hours is null or p.week_hours <= 0 or p.week_hours >= fw then
    raise exception 'Extra hours are only for staff on a part-time contract' using errcode = '23514';
  end if;
  if p.end_date is not null and p.end_date < wk then raise exception 'This person has left' using errcode = '23514'; end if;
  if wk < mon then raise exception 'That week is over. Agree extra hours before they are worked' using errcode = '23514'; end if;
  select coalesce(sum(hours), 0) into agreed from public.extra_hours where person_id = pid and week_start = wk and agreed_at is not null;
  if hrs is null or hrs <= 0 or p.week_hours + agreed + hrs > fw then
    raise exception 'Ask for at most % extra hours: the contract plus all extra hours that week cannot go over full time',
      greatest(0, round(fw - p.week_hours - agreed, 1)) using errcode = '22023';
  end if;
  select * into x from public.extra_hours where person_id = pid and week_start = wk and declined_at is null and agreed_at is null for update;
  if x.id is not null and x.restaurant_id is distinct from asker then
    raise exception 'Another restaurant is already waiting for their answer for that week' using errcode = '23514';
  end if;
  if x.id is not null then
    update public.extra_hours set hours = hrs, asked_by = app.me() where id = x.id returning id into nid;
    delete from public.notifications where kind = 'extra_hours' and ref = nid::text and read_at is null;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, asker, wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid)
  on conflict do nothing;
  -- a cover restaurant's ask is shown to the home restaurant's managers too
  if asker <> rid then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'extra_hours_cover', nid::text, 'Extra hours asked by another restaurant',
           format('%s asked %s for %s h more in the week of %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           'Dodatni sati iz drugog restorana',
           format('%s je tražio od %s %s h više u nedelji od %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           '#/rota?r=' || rid || '&w=' || wk
      from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role in ('manager', 'gm') and (ra.valid_until is null or ra.valid_until >= current_date)
       and ra.person_id <> app.me()
    on conflict do nothing;
  end if;
  return nid;
end $$;
revoke all on function public.ask_extra_hours(uuid, date, numeric, uuid) from public, anon;
grant execute on function public.ask_extra_hours(uuid, date, numeric, uuid) to authenticated;
drop function if exists public.answer_extra_hours(uuid, boolean, text);
CREATE OR REPLACE FUNCTION public.answer_extra_hours(xid uuid, yes boolean, pin text default null, hrs numeric default null) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare x record;
begin
  select * into x from public.extra_hours where id = xid for update;
  if x is null or x.person_id is distinct from app.me() then raise exception 'This request is not for you' using errcode = '42501'; end if;
  if x.agreed_at is not null or x.declined_at is not null then raise exception 'You already answered this' using errcode = '23514'; end if;
  if hrs is not null and hrs is distinct from x.hours then
    raise exception 'The request has changed. Look at it again' using errcode = '40001';
  end if;
  if yes and not app.check_my_pin(pin) then return false; end if;
  update public.extra_hours set agreed_at = case when yes then now() end, declined_at = case when yes then null else now() end where id = xid;
  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'extra_hours' and ref = xid::text;
  if x.asked_by is not null then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.asked_by, 'extra_hours_answer', xid::text,
            case when yes then 'Extra hours agreed' else 'Extra hours declined' end,
            format('%s, week of %s: %s h', (select full_name from public.people where id = x.person_id), to_char(x.week_start, 'DD.MM.'), x.hours),
            case when yes then 'Dodatni sati prihvaćeni' else 'Dodatni sati odbijeni' end,
            format('%s, nedelja od %s: %s h', (select full_name from public.people where id = x.person_id), to_char(x.week_start, 'DD.MM.'), x.hours),
            '#/rota?r=' || x.restaurant_id || '&w=' || x.week_start);
  end if;
  return true;
end $$;
revoke all on function public.answer_extra_hours(uuid, boolean, text, numeric) from public, anon;
grant execute on function public.answer_extra_hours(uuid, boolean, text, numeric) to authenticated;
CREATE OR REPLACE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('u18night')
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('protnight')
      then 'Protected period: no work between 22:00 and 06:00'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
         and app.law('u18day')
      then 'Under 18: no more than 8 h on one day'
    when p.week_hours is not null and p.week_hours < coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.law('contract')
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0))
           > (p.week_hours + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                         and eh.week_start = d - (extract(isodow from d)::int - 1)), 0)) * 60
      then format('Above %s''s part-time contract (%s h a week). Ask them to agree to extra hours, ask HR to change the contract, or give the shift to someone else', p.full_name,
                  round(p.week_hours + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                                  and eh.week_start = d - (extract(isodow from d)::int - 1)), 0), 1))
  end
  from public.people p where p.id = pid
$$;

-- E a new start: the PIN moves without locking the documents again; an open HR code moves; consent stays with the employer
CREATE OR REPLACE FUNCTION app.lock_docs_on_pin_set() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  -- a new start moves the PIN as it was; the documents' state moves with it (public.rehire_person)
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if new.set_by is not null and new.set_by <> new.person_id
     and (tg_op = 'INSERT' or new.set_at is distinct from old.set_at or new.pin_hash is distinct from old.pin_hash and new.must_change) then
    update public.people set docs_locked = true, docs_ok_at = null where id = new.person_id;
  end if;
  return new;
end $$;
CREATE OR REPLACE FUNCTION public.rehire_person(old_id uuid, new_rid uuid, new_start date, new_employer uuid default null,
                                                new_agency boolean default false, new_dep uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare o record; nid uuid; svc date; emp uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR makes a new start' using errcode = '42501';
  end if;
  select * into o from public.people where id = old_id for update;
  if o is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if o.end_date is null or o.end_date >= new_start then
    raise exception 'Put their last day first. The new start must be after it' using errcode = '23514';
  end if;
  if exists (select 1 from public.people where previous_id = old_id) then
    raise exception 'This record already has a new start' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  emp := coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), o.employer_id);
  -- years with the group's companies carry on (ZOR čl. 108: related employers count); agency time does not
  svc := case when o.agency or coalesce(new_agency, false) then null
              else new_start - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = old_id;
  insert into public.people (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, contract_type,
                             date_of_birth, job_title, photo_path, work_days, employer_id, week_hours, agency, user_id,
                             service_from, previous_id, privacy_seen_at, payslip_consent_at, docs_locked)
  values (new_rid, new_dep, o.full_name, o.email, o.phone, o.employment_type, new_start, o.contract_type,
          o.date_of_birth, o.job_title, o.photo_path, o.work_days, emp, o.week_hours, coalesce(new_agency, false), o.user_id,
          case when svc < new_start then svc end, old_id,
          case when emp is not distinct from o.employer_id then o.privacy_seen_at end,
          case when emp is not distinct from o.employer_id then o.payslip_consent_at end, o.docs_locked)
  returning id into nid;
  -- the home record starts on the new start, not before
  update public.person_homes set valid_from = new_start where person_id = nid and valid_from < new_start;
  -- same person, same PIN
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by, lock_count, must_change)
  select nid, sp.pin_hash, 0, null, sp.set_at, case when sp.set_by = old_id then nid else sp.set_by end, 0, sp.must_change
    from public.staff_pins sp where sp.person_id = old_id
  on conflict do nothing;
  update public.people set docs_ok_at = o.docs_ok_at where id = nid;
  update app.doc_codes set person_id = nid where person_id = old_id;
  delete from public.staff_pins where person_id = old_id;
  -- their documents and payslips stay theirs
  update public.hr_documents set person_id = nid where person_id = old_id;
  -- the old record's roles end on the last day; the new one starts as staff
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = old_id and (valid_until is null or valid_until > o.end_date);
  insert into public.role_assignments (person_id, role, restaurant_id) values (nid, 'staff', new_rid) on conflict do nothing;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', nid::text, 'NEW START', jsonb_build_object('previous', old_id, 'start', new_start, 'service_from', svc));
  return nid;
end $$;

-- F leave (not sickness) over days already worked; the same rule for HR's late records
create or replace function app.leave_worked_days(pid uuid, p_kind text, a date, b date) returns text
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when p_kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    (select string_agg(to_char(d::date, 'DD.MM.YYYY'), ', ' order by d) from generate_series(a, b, interval '1 day') d where app.worked_on(pid, d::date))
  end
$$;
revoke all on function app.leave_worked_days(uuid, text, date, date) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late()
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
      raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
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
end $$;
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text default null)
returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid; nid uuid; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if p_kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    raise exception 'Choose sickness or a kind of leave' using errcode = '22023';
  end if;
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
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
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''))
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text));
  return nid;
end $$;
CREATE OR REPLACE FUNCTION public.hr_approve_request(req uuid, note_text text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare r record; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  select * into r from public.requests where id = req and status = 'pending' and kind <> 'swap' for update;
  if r is null then raise exception 'This request is not waiting' using errcode = 'P0002'; end if;
  if r.start_date < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  worked := app.leave_worked_days(r.person_id, r.kind, r.start_date, r.end_date);
  if worked is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', worked using errcode = '23514';
  end if;
  perform set_config('app.hr_late', 'on', true);
  update public.requests set status = 'approved',
         note = case when coalesce(note, '') = '' then trim(note_text) else note || ' · HR: ' || trim(note_text) end
   where id = req;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', req::text, 'APPROVED LATE BY HR', jsonb_build_object('note', note_text));
end $$;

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
     and (tg_op = 'INSERT' or row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show))
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and new.work_date between rq.start_date and rq.end_date
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity')
                        or (rq.kind = 'sick' and new.work_date > rq.start_date))) then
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

-- G years of service from service_from, as payroll
CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(rids, d_from, d_to)),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) as hours, sum(r.night_hours) as night_hours,
           coalesce(sum(r.hours) filter (where not r.confirmed), 0) as unconfirmed_hours,
           sum(r.cost) as cost, sum(r.ag_cost) as ag_cost,
           count(distinct r.person_id) filter (where r.hours > 0 and r.no_rate)::int as missing
    from hr r where r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.credit) as cost
    from hr r where r.home = any (rids) and r.restaurant_id <> r.home and r.credit <> 0
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), dd.day, app.rules_at(dd.day)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on app.home_on(p.id, dd.day) = any (rids) and not p.agency
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  other as (
    select o.restaurant_id, o.amount / app.month_days(o.month) as cost, o.month
    from public.other_labour_costs o where o.restaurant_id = any (rids)
      and o.month between date_trunc('month', d_from)::date and d_to
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0)) * (1 + (select contrib from g) / 100)
               + coalesce(h.ag_cost, 0) + coalesce(o.cost, 0), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
  left join other o on o.restaurant_id = dd.restaurant_id and o.month = date_trunc('month', dd.day)::date
$$;

-- G years of service from service_from, as payroll
CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
#variable_conflict use_column
declare ids uuid[];
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  ids := array(select id from public.restaurants where active and app.can(id, 'labour', 1));
  return query
  with r as (select id, name, app.can(id, 'labour', 2) as pay from public.restaurants where id = any (ids)),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hr as (select * from app.hour_rows(ids, d_from, d_to)),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           coalesce(sum(x.hours) filter (where x.confirmed), 0) as hours,
           coalesce(sum(x.hours) filter (where not x.confirmed), 0) as unconfirmed,
           sum(x.cost) as cost, sum(x.ag_cost) as ag_cost
    from hr x where x.restaurant_id = any (ids)
    group by 1, 2
  ),
  credit as (
    select x.home as restaurant_id, x.department_id, -sum(x.credit) as cost
    from hr x where x.home = any (ids) and x.restaurant_id <> x.home and x.credit <> 0
    group by 1, 2
  ),
  salaried as (
    select app.home_on(p.id, dd.day) as restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), dd.day, app.rules_at(dd.day)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on app.home_on(p.id, dd.day) = any (ids) and not p.agency
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(ids, d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  other as (
    select o.restaurant_id, sum(o.amount * (least(d_to, (o.month + interval '1 month - 1 day')::date) - greatest(d_from, o.month) + 1)
                                / app.month_days(o.month)) as cost
    from public.other_labour_costs o where o.restaurant_id = any (ids)
      and o.month between date_trunc('month', d_from)::date and d_to
    group by 1
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence union select restaurant_id, department_id from credit
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0))
                                    * (1 + (select contrib from g) / 100) + coalesce(h.ag_cost, 0), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  left join credit c on c.restaurant_id = k.restaurant_id and c.department_id is not distinct from k.department_id
  union all
  select r.id, r.name, null::uuid, 'Other labour costs', null::text, 0, 0::numeric, 0::numeric,
         case when r.pay then round(o.cost, 0) end
  from other o join r on r.id = o.restaurant_id where o.cost <> 0
  order by 2, 5 nulls last, 4;
end $$;

-- H hourly part-timers' leave average includes their regular hours above the contract
CREATE OR REPLACE FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with req as (
    select app.home_on(q.person_id, dd::date) as restaurant_id, q.person_id, q.kind::text as kind, q.at_work, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick') and not p.agency
      and q.start_date <= d_to and q.end_date >= d_from
      and q.person_id in (select ph.person_id from public.person_homes ph where ph.restaurant_id = any (rids)
                            and ph.valid_from <= d_to and (ph.valid_to is null or ph.valid_to >= d_from))
      and app.home_on(q.person_id, dd::date) = any (rids)
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
      -- a day with worked hours is paid as worked, not a second time as an absence
      and (q.at_work or not app.worked_on(q.person_id, dd::date))
  ),
  hol as (
    select rr.id as restaurant_id, p.id as person_id, 'holiday'::text as kind, false as at_work, ph.day as ref, ph.day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph
    join public.restaurants rr on rr.country = ph.country and rr.id = any (rids)
    join public.people p on app.home_on(p.id, ph.day) = rr.id and not p.agency and (p.start_date is null or p.start_date <= ph.day)
                        and (p.end_date is null or p.end_date >= ph.day)
    where ph.day between d_from and d_to
      and extract(isodow from ph.day)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
      and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                        and s.kind in ('sick', 'unpaid_leave', 'maternity', 'annual_leave', 'paid_leave')
                        and ph.day between s.start_date and s.end_date)
  ),
  x as (select * from req union all select * from hol),
  -- the usual hours a day are worked out once per absence (or holiday), not once for each day of it
  refs as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country, xp.week_hours as cw from x join public.people xp on xp.id = x.person_id),
  av as (
    select refs.person_id, refs.ref, refs.country, avgd.h, y.w12, y.p12, y.ot12, y.bd12
    from refs
    left join lateral (
      select nullif(sum(h3.hours), 0)
             / nullif((select count(*) from generate_series(greatest(refs.ref - 91, coalesce(refs.p_start, refs.ref - 91)), refs.ref - 1, interval '1 day') g
                       where extract(isodow from g)::smallint = any (refs.wd)
                         and not exists (select 1 from public.public_holidays ph2 where ph2.country = refs.country and ph2.day = g::date)), 0) as h
      from public.hours_detail h3
      where h3.person_id = refs.person_id and h3.confirmed_by is not null and h3.work_date between refs.ref - 91 and refs.ref - 1) avgd on true
    -- the last 12 months, per day actually worked: paid hours including night and holiday premiums (w12),
    -- and the premiums alone (p12); one pass over the hours, with the rules in force on the day of the absence
    left join lateral (
      -- per ISO week: paid hours with premiums, the premiums alone, overtime hours above the full-time week, days worked
      select sum(wk.paid) / nullif(sum(wk.days), 0) as w12, sum(wk.prem) / nullif(sum(wk.days), 0) as p12,
             sum(wk.ot) / nullif(sum(wk.days), 0) as ot12, sum(wk.bd) / nullif(sum(wk.days), 0) as bd12
      from (
        select sum(h4.hours + h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                            + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as paid,
               sum(h4.night_hours * coalesce((app.rules_at(refs.ref) ->> 'night_premium_pct')::numeric, 26) / 100
                 + h4.holiday_hours * coalesce((app.rules_at(refs.ref) ->> 'holiday_premium_pct')::numeric, 110) / 100) as prem,
               greatest(0, sum(h4.hours) - coalesce((app.rules_at(refs.ref) ->> 'week_hours')::numeric, 40)) as ot,
               -- a part-timer's regular hours above the contract (below full time)
               case when refs.cw > 0 then greatest(0, least(sum(h4.hours), coalesce((app.rules_at(refs.ref) ->> 'week_hours')::numeric, 40)) - refs.cw) else 0 end as bd,
               count(distinct h4.work_date) as days
        from public.hours_detail h4
        where h4.person_id = refs.person_id and h4.confirmed_by is not null and h4.hours > 0
          and h4.work_date between refs.ref - 365 and refs.ref - 1
        group by date_trunc('week', h4.work_date)) wk) y on true
  )
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' and x.day >= app.sick_chain_start(x.person_id, x.day) + 30 and app.law_at('sick31', x.day) then 0
              else
         greatest(
         case when x.kind = 'sick' then
                case when x.at_work then 1 else coalesce((app.rules_at(x.day) ->> 'sick_pay_pct')::numeric, 65) / 100 end
              else 1 end
         -- hourly: the higher of the usual hours at the base rate and the 12-month average with premiums and overtime;
         -- salaried: the salary already runs on these days, so only the average premiums and overtime pay are added
         * case when pr.monthly_gross is null
                then greatest(coalesce(avgd.h, 8), coalesce(avgd.w12, 0)
                                                   + (coalesce(avgd.ot12, 0)
                                                      + case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40)
                                                             then coalesce(avgd.bd12, 0) else 0 end)
                                                     * coalesce((app.rules_at(x.day) ->> 'overtime_premium_pct')::numeric, 26) / 100) * pr.hourly_rate
                else (coalesce(avgd.p12, 0) + (coalesce(avgd.ot12, 0) + case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40) then coalesce(avgd.bd12, 0) else 0 end)
                      * (1 + coalesce((app.rules_at(x.day) ->> 'overtime_premium_pct')::numeric, 26) / 100))
                     * coalesce(pr.hourly_rate, pr.monthly_gross / case when pp.week_hours > 0 and pp.week_hours < coalesce((app.rules_at(x.day) ->> 'week_hours')::numeric, 40)
                                                                        then pp.week_hours * 4.333
                                                                        else coalesce((app.rules_at(x.day) ->> 'salaried_month_hours')::numeric, 173.33) end) end
         * app.seniority(coalesce(pp.service_from, x.p_start), x.day, app.rules_at(x.day)),
         -- sick pay is never below the minimum wage for the usual hours (when the rule is set; hourly staff;
         -- salaried staff get their floor through app.salary_day_factor)
         case when x.kind = 'sick' and pr.monthly_gross is null and not x.at_work
              then coalesce((app.rules_at(x.day) ->> 'min_hourly_gross')::numeric, 0) * coalesce(avgd.h, 8) else 0 end)
         end
  from x
  join public.people pp on pp.id = x.person_id
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is not null or pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$$;

-- I internal functions are not for anon
revoke all on function app.salary_day_factor from anon;
revoke all on function app.strong_session() from anon;
revoke all on function app.guard_people_service() from anon;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 37 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
