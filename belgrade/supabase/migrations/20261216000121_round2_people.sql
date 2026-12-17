-- Panel of 300, round 2 fixes (people, cash, audits).
-- G Cash: voids and comps above the limit need a second person; other payments say what they are and, above the
--   tolerance, need a witness; confirmations are in Serbian and English; the report shows other payments; the budget
--   for past months no longer changes from day to day.
-- H Locked documents open with a one-time code HR hands over in person; payslips for a locked person go on paper;
--   a new payslip in the app notifies the person.
-- I Leavers sign in with their PIN for 90 days after the last day.
-- J A confirmation unanswered after 48 hours goes to the owners and the area manager.
-- K Group HR or the owner can void a finished audit with a reason; food-safety items are critical.
-- M The PIN lock-out message gives the real wait.
-- N Part-timers can agree to extra hours in a week (tap + PIN); rota messages name the person and the day.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000121'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000121 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- G cash: voids need a second person; other payments say what they are and above the tolerance need a witness
alter table public.daily_closes add column if not exists other_payments_note text;
CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note'];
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
  if new.witness_id is not null and not app.works_at(new.witness_id, new.restaurant_id) then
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
    if not app.works_at(new.void_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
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
    if not app.works_at(new.paid_out_approver_id, new.restaurant_id) then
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
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_at(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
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

CREATE OR REPLACE FUNCTION app.close_signoff_ask() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rn text; who uuid := coalesce(app.me(), new.closed_by); x record; sid uuid; lbl_en text; lbl_sr text; det_sr text;
begin
  select name into rn from public.restaurants where id = new.restaurant_id;
  for x in
    select * from (values
      ('witness', new.witness_id, case when tg_op = 'UPDATE' then old.witness_id end,
        concat_ws(' · ', case when abs(new.cash_diff) > 0 then 'cash ' || case when new.cash_diff > 0 then '+' else '' end || round(new.cash_diff)::text || ' RSD' end,
                         case when coalesce(trim(new.pay_gap_reason), '') <> '' then 'payments vs sales ' || round(new.pay_gap)::text || ' RSD' end,
                         case when new.other_payments > 0 then 'other payments ' || round(new.other_payments)::text || ' RSD' end)),
      ('void', new.void_approver_id, case when tg_op = 'UPDATE' then old.void_approver_id end, 'voids and comps ' || round(new.voids + new.comps)::text || ' RSD'),
      ('paid_out', new.paid_out_approver_id, case when tg_op = 'UPDATE' then old.paid_out_approver_id end, 'paid-outs ' || round(new.paid_outs)::text || ' RSD'),
      ('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid, new.edit_reason)
    ) v(role, pid, old_pid, detail)
  loop
    continue when x.pid is null or x.pid is not distinct from x.old_pid or x.pid = who;
    insert into public.close_signoffs (close_id, restaurant_id, business_date, role, person_id, named_by, detail)
    values (new.id, new.restaurant_id, new.business_date, x.role, x.pid, who, x.detail)
    on conflict do nothing returning id into sid;
    continue when sid is null;
    lbl_en := case x.role when 'witness' then 'witness to the cash count' when 'void' then 'approver of voids and comps'
                          when 'paid_out' then 'approver of paid-outs' else 'approver of a change to the figures' end;
    lbl_sr := case x.role when 'witness' then 'svedok brojanja kase' when 'void' then 'odobrio storna i gratis'
                          when 'paid_out' then 'odobrio isplate iz kase' else 'odobrio izmenu cifara' end;
    det_sr := replace(replace(replace(replace(replace(coalesce(x.detail, ''), 'payments vs sales', 'plaćanja prema prometu'), 'other payments', 'ostala plaćanja'),
                      'voids and comps', 'storna i gratis'), 'paid-outs', 'isplate iz kase'), 'cash ', 'kasa ');
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.pid, 'close_signoff', sid::text,
            'Confirm the close',
            format('%s, %s: %s named you as %s (%s). Confirm it was you.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'A manager'), lbl_en, coalesce(x.detail, '')),
            'Potvrdi zatvaranje dana',
            format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'Menadžer'), lbl_sr, det_sr),
            '#/signoff?id=' || sid);
    sid := null;
  end loop;
  return null;
end $$;

create or replace function app.signoff_role(r text, l text) returns text
language sql immutable as $$
  select case when l = 'sr' then case r when 'witness' then 'svedok brojanja kase' when 'void' then 'osoba koja je odobrila storna'
                                        when 'paid_out' then 'osoba koja je odobrila isplate' else 'osoba koja je odobrila izmenu' end
              else case r when 'witness' then 'witness to the cash count' when 'void' then 'approver of voids and comps'
                          when 'paid_out' then 'approver of paid-outs' else 'approver of the change' end end
$$;
CREATE OR REPLACE FUNCTION public.answer_close_signoff(sid uuid, yes boolean, pin text default null, note_text text default null) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare s record; rn text;
begin
  select * into s from public.close_signoffs where id = sid for update;
  if s is null or s.person_id is distinct from app.me() then
    raise exception 'This confirmation is not for you' using errcode = '42501';
  end if;
  if s.answer is not null then raise exception 'You already answered this' using errcode = '23514'; end if;
  if not yes and coalesce(trim(note_text), '') = '' then
    raise exception 'Say what is wrong' using errcode = '23514';
  end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.close_signoffs set answer = case when yes then 'yes' else 'no' end, answered_at = now(),
         note = nullif(trim(note_text), '') where id = sid;
  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'close_signoff' and ref = sid::text;
  if not yes then
    select name into rn from public.restaurants where id = s.restaurant_id;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct p.id, 'close_signoff_no', sid::text,
           'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/cc/cash?r=' || s.restaurant_id
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where ra.role = 'owner' and app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
    union
    select s.named_by, 'close_signoff_no', sid::text, 'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    where s.named_by is not null;
  end if;
  return true;
end $$;

-- J a confirmation still unanswered after 48 hours goes to the owners and area managers
alter table public.close_signoffs add column if not exists escalated_at timestamptz;
create or replace function app.escalate_signoffs() returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare s record; rn text;
begin
  for s in select * from public.close_signoffs where answer is null and escalated_at is null and asked_at < now() - interval '48 hours' loop
    select name into rn from public.restaurants where id = s.restaurant_id;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct p.id, 'close_signoff_late', s.id::text, 'A close is still not confirmed',
           format('%s, %s: %s has not confirmed being the %s after 2 days.', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en')),
           'Zatvaranje dana još nije potvrđeno',
           format('%s, %s: %s posle 2 dana nije potvrdio/la da je %s.', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr')),
           '#/cc/cash?r=' || s.restaurant_id
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
      and (ra.role = 'owner' or (ra.role = 'area_manager' and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id)));
    update public.close_signoffs set escalated_at = now() where id = s.id;
  end loop;
end $$;
revoke all on function app.escalate_signoffs() from public, anon, authenticated;
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-signoff-late';
  perform cron.schedule('belgrade-signoff-late', '20 * * * *', 'select app.escalate_signoffs()');
exception when others then
  raise notice 'Sign-off reminders not scheduled here (%).', sqlerrm;
end $$;


drop function if exists public.report(date, date, uuid);
CREATE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric, pay_gap numeric, pay_gap_reason text, signoffs_waiting integer, signoffs_refused integer, other_payments numeric, other_payments_note text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and kind <> 'head_office' and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to)),
  -- the monthly budget is spread by weekday, from the 12 weeks of sales before that month (1 = an average day);
  -- a weekday with no sales then counts 0, a restaurant with no history spreads evenly. Past months stay as they were.
  ms as (select distinct date_trunc('month', d)::date as month from generate_series(d_from, d_to, interval '1 day') d),
  wt0 as (
    select c.restaurant_id, ms.month, extract(isodow from c.business_date)::int as dow, avg(c.sales_ex_vat) as a
    from ms join public.daily_closes c on c.business_date >= ms.month - 84 and c.business_date < ms.month and c.sales_ex_vat > 0
    join r on r.id = c.restaurant_id
    group by c.restaurant_id, ms.month, extract(isodow from c.business_date)
  ),
  wt as (select wt0.*, wt0.a / nullif(avg(wt0.a) over (partition by wt0.restaurant_id, wt0.month), 0) as w from wt0),
  hasw as (select distinct wt0.restaurant_id, wt0.month from wt0),
  mw as (
    select r.id as restaurant_id, ms.month, sum(coalesce(wt.w, case when hw.month is null then 1 else 0 end)) as tot, hw.month is not null as has_hist
    from r cross join ms
    cross join generate_series(ms.month, (ms.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
    left join hasw hw on hw.restaurant_id = r.id and hw.month = ms.month
    left join wt on wt.restaurant_id = r.id and wt.month = ms.month and wt.dow = extract(isodow from g.d)::int
    group by r.id, ms.month, hw.month
  )
  select r.id, r.name, lab.work_date, c.id is not null,
         c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 1) end,
         case when lab.hours > 0 and c.sales_ex_vat is not null then round(c.sales_ex_vat / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         coalesce(b.labour_target_pct, (select labour_target_pct from public.group_settings limit 1)),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents,
         c.net_sales,
         round(b.sales_budget * coalesce(wd.w, case when mw.has_hist then 0 else 1 end) / nullif(mw.tot, 0), 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff,
         case when abs(c.pay_gap) > coalesce((select cash_tolerance from public.group_settings limit 1), 300) then c.pay_gap end,
         c.pay_gap_reason,
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer is null),
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer = 'no'),
         nullif(c.other_payments, 0), c.other_payments_note
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  left join wt wd on wd.restaurant_id = r.id and wd.month = date_trunc('month', lab.work_date)::date and wd.dow = extract(isodow from lab.work_date)::int
  left join mw on mw.restaurant_id = r.id and mw.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;
revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated, service_role;


-- H a locked person's documents open only with a one-time code that HR hands over in person (after checking ID),
--   entered by the person in their own session with their own PIN. Payslips for a locked person go on paper.
alter table public.people add column if not exists docs_code_hash text;
alter table public.people add column if not exists docs_code_until timestamptz;
alter table public.people add column if not exists docs_code_tries int not null default 0;

drop function if exists public.hr_unlock_documents(uuid);
create function public.hr_unlock_documents(pid uuid) returns text
language plpgsql security definer set search_path to 'public', 'extensions', 'pg_temp' as $$
declare code text := lpad((floor(random() * 1000000))::int::text, 6, '0');
begin
  if not app.docs_hr() then raise exception 'Only group HR unlocks documents' using errcode = '42501'; end if;
  if not exists (select 1 from public.people where id = pid and docs_locked) then
    raise exception 'Their documents are not locked' using errcode = '23514';
  end if;
  update public.people set docs_code_hash = crypt(code, gen_salt('bf', 8)), docs_code_until = now() + interval '7 days', docs_code_tries = 0
   where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'DOCUMENTS UNLOCK CODE MADE', null);
  return code;
end $$;
revoke all on function public.hr_unlock_documents(uuid) from public, anon;
grant execute on function public.hr_unlock_documents(uuid) to authenticated;

drop function if exists public.unlock_my_documents(text);
create function public.unlock_my_documents(pin text default null, code text default null) returns boolean
    language plpgsql security definer
    set search_path to 'public', 'extensions', 'pg_temp'
    as $$
declare pid uuid := app.me(); p record;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if app.docs_unlocked() then return true; end if;
  select * into p from public.people where id = pid for update;
  if p.docs_locked and coalesce(trim(code), '') = '' then
    raise exception 'Your documents are locked because your PIN was set by someone else. Ask HR for a code and enter it here' using errcode = '42501';
  end if;
  if not app.check_my_pin(pin) then return false; end if;
  if p.docs_locked then
    if p.docs_code_hash is null or p.docs_code_until < now() or p.docs_code_tries >= 5 then
      raise exception 'This code is no longer valid. Ask HR for a new one' using errcode = '42501';
    end if;
    if crypt(trim(code), p.docs_code_hash) <> p.docs_code_hash then
      update public.people set docs_code_tries = docs_code_tries + 1 where id = pid;
      raise exception 'That code is not right' using errcode = '42501';
    end if;
    update public.people set docs_locked = false, docs_code_hash = null, docs_code_until = null, docs_code_tries = 0 where id = pid;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (pid, 'people', pid::text, 'DOCUMENTS UNLOCKED WITH HR CODE', null);
  end if;
  update public.people set docs_ok_at = now(), docs_pin_at = now() where id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (pid, 'people', pid::text, 'OWN DOCUMENTS OPENED', jsonb_build_object('person_id', pid));
  return true;
end $$;
revoke all on function public.unlock_my_documents(text, text) from public, anon;
grant execute on function public.unlock_my_documents(text, text) to authenticated;


CREATE OR REPLACE FUNCTION public.add_payslip(pid uuid, p_month date, p_kind text, path text, size_bytes int) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare p public.people; m0 date := date_trunc('month', p_month)::date; how text; did uuid;
begin
  if not app.docs_hr() then raise exception 'Only group HR publishes payslips' using errcode = '42501'; end if;
  select * into p from public.people where id = pid;
  if p.id is null then raise exception 'This person is not on the list'; end if;
  if p.agency then raise exception 'Agency staff are paid by their agency; no payslips here'; end if;
  if path !~ ('^' || pid || '/payslip-[0-9]+\.pdf$') then raise exception 'That file does not belong to this person'; end if;
  how := case when p.payslip_consent_at is not null and not p.docs_locked and (p.end_date is null or p.end_date >= current_date) then 'app' else 'paper' end;
  begin
    insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes, uploaded_by, pay_month, slip_kind, delivery)
    values (pid, 'payslip',
            case p_kind when 'advance' then 'Advance ' when 'correction' then 'Correction ' else 'Payslip ' end || to_char(m0, 'MM/YYYY'),
            path, 'application/pdf', size_bytes, app.me(), m0, p_kind, how)
    returning id into did;
  exception when unique_violation then
    raise exception '% already has this payslip for %. Remove the old one first.', p.full_name, to_char(m0, 'MM/YYYY') using errcode = '23505';
  end;
  if how = 'app' then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (pid, 'payslip', did::text, 'New payslip', 'Your payslip for ' || to_char(m0, 'MM/YYYY') || ' is in My documents.',
            'Nov platni listić', 'Tvoj platni listić za ' || to_char(m0, 'MM/YYYY') || ' je u Mojim dokumentima.', '#/me');
  end if;
  return jsonb_build_object('id', did, 'delivery', how);
end $$;

-- I leavers sign in with their PIN for 90 days after the last day (decision 20)
CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  -- people still working first; a leaver can sign in for 90 days after the last day (own documents and payslips)
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then
    select count(*) into n from public.people
     where restaurant_id = rid and end_date >= (now() at time zone 'Europe/Belgrade')::date - 90
       and app.norm_name(full_name) = app.norm_name(uname);
  end if;
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date - 90)
     and app.norm_name(full_name) = app.norm_name(uname)
   order by (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) desc, end_date desc nulls first limit 1;
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  if sp.must_change and sp.set_at < now() - interval '7 days' then
    return jsonb_build_object('status', 'expired');          -- a PIN set by someone else works for 7 days
  end if;
  if sp.must_change then
    if new_pin is null then
      update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
      return jsonb_build_object('status', 'choose_pin');
    end if;
    if new_pin !~ '^[0-9]{6}$' or new_pin = upin or new_pin ~ '^(\d)\1+$' or '0123456789012' like '%' || new_pin || '%'
       or '9876543210987' like '%' || new_pin || '%' or new_pin ~ '^(\d\d)\1\1$' or new_pin ~ '^(\d\d\d)\1$' then
      return jsonb_build_object('status', 'bad_new_pin');
    end if;
    update public.staff_pins set pin_hash = crypt(new_pin, gen_salt('bf', 8)), must_change = false where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid, 'pin_set_by', sp.set_by, 'pin_set_at', sp.set_at));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'left_on', case when p.end_date < (now() at time zone 'Europe/Belgrade')::date then p.end_date end,
                            'email', (select email from auth.users where id = p.user_id));
end $_$;


-- M the lock-out message gives the real wait
CREATE OR REPLACE FUNCTION app.check_my_pin(upin text) returns boolean
language plpgsql security definer set search_path to 'public', 'extensions', 'pg_temp' as $$
declare sp record; tries int;
begin
  if app.me() is null then return false; end if;
  select * into sp from public.staff_pins where person_id = app.me() for update;
  if sp is null then return app.strong_session(); end if;
  if sp.locked_until > now() then
    raise exception 'Too many wrong PINs. Try again in % minutes', greatest(1, ceil(extract(epoch from sp.locked_until - now()) / 60))::int using errcode = '42501';
  end if;
  if upin is null or crypt(upin, sp.pin_hash) <> sp.pin_hash then
    tries := case when sp.locked_until is not null then 0 else sp.failed end;
    update public.staff_pins set failed = tries + 1,
           locked_until = case when tries + 1 >= 5 then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = sp.person_id;
    return false;
  end if;
  update public.staff_pins set failed = 0 where person_id = sp.person_id;
  return true;
end $$;

-- K a finished audit can be voided by group HR or the owner, with a reason; it stays on record and leaves the scores
alter table public.form_entries add column if not exists voided_at timestamptz;
alter table public.form_entries add column if not exists voided_by uuid references public.people(id);
alter table public.form_entries add column if not exists void_reason text;
create or replace function public.void_audit(entry uuid, reason text) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or the owner voids an audit' using errcode = '42501'; end if;
  if coalesce(trim(reason), '') = '' then raise exception 'Say why this audit is voided' using errcode = '23514'; end if;
  update public.form_entries set voided_at = now(), voided_by = app.me(), void_reason = trim(reason)
   where id = entry and kind = 'audit' and status = 'done' and voided_at is null;
  if not found then raise exception 'This audit is not finished, or already voided' using errcode = 'P0002'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'form_entries', entry::text, 'AUDIT VOIDED', jsonb_build_object('reason', reason));
end $$;
revoke all on function public.void_audit(uuid, text) from public, anon;
grant execute on function public.void_audit(uuid, text) to authenticated;


CREATE OR REPLACE FUNCTION public.audit_scores(d_from date, d_to date)
    returns table (restaurant_id uuid, key text, title text, audits int, avg_score numeric, last_score numeric, last_at timestamptz)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select e.restaurant_id, t.key, t.title, count(*)::int, round(avg(e.score), 1),
         (array_agg(e.score order by e.filled_at desc))[1], max(e.filled_at)
  from public.form_entries e join public.form_templates t on t.id = e.template_id
  where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
    and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
    and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1))
  group by e.restaurant_id, t.key, t.title
$$;

-- food-safety items (temperatures, use-by dates, food fit to eat, raw and cooked apart) are critical: a "No" zeroes the section.
-- Applies to audits started from now on; finished audits keep the list they were filled with.
update public.form_templates t set fields = (
  select jsonb_agg(case when f ->> 'id' in ('k39', 'k40', 'k52', 'k54', 'b14', 'b18', 'p13', 'p14', 'p26') then f || '{"critical": true}' else f end order by o)
  from jsonb_array_elements(t.fields) with ordinality x(f, o))
where t.key in ('audit_kitchen', 'audit_bar', 'audit_pastry');


-- N a part-timer may work above the contract in a week they agreed to (tap + own PIN); paid with the 26% premium
create table if not exists public.extra_hours (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null references public.people(id),
  restaurant_id uuid not null references public.restaurants(id),
  week_start date not null check (extract(isodow from week_start) = 1),
  hours numeric(4,1) not null check (hours > 0 and hours <= 20),
  asked_by uuid references public.people(id),
  asked_at timestamptz not null default now(),
  agreed_at timestamptz,
  declined_at timestamptz
);
create index if not exists extra_hours_person on public.extra_hours (person_id, week_start);
alter table public.extra_hours enable row level security;
alter table public.extra_hours force row level security;
revoke all on public.extra_hours from public, anon, authenticated;
grant select on public.extra_hours to authenticated;
drop policy if exists extra_hours_read on public.extra_hours;
create policy extra_hours_read on public.extra_hours for select to authenticated
  using (person_id = app.me() or app.can(restaurant_id, 'rota_edit', 1) or app.can(restaurant_id, 'hr_records', 1));

create or replace function public.ask_extra_hours(pid uuid, week date, hrs numeric) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text;
begin
  if not app.can(rid, 'rota_edit', 2) then raise exception 'Only a manager of their restaurant asks for this' using errcode = '42501'; end if;
  if hrs is null or hrs <= 0 or hrs > 20 then raise exception 'Ask for between 1 and 20 extra hours' using errcode = '22023'; end if;
  insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by) values (pid, rid, wk, hrs, app.me()) returning id into nid;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid);
  return nid;
end $$;
revoke all on function public.ask_extra_hours(uuid, date, numeric) from public, anon;
grant execute on function public.ask_extra_hours(uuid, date, numeric) to authenticated;

create or replace function public.answer_extra_hours(xid uuid, yes boolean, pin text default null) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare x record;
begin
  select * into x from public.extra_hours where id = xid for update;
  if x is null or x.person_id is distinct from app.me() then raise exception 'This request is not for you' using errcode = '42501'; end if;
  if x.agreed_at is not null or x.declined_at is not null then raise exception 'You already answered this' using errcode = '23514'; end if;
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
revoke all on function public.answer_extra_hours(uuid, boolean, text) from public, anon;
grant execute on function public.answer_extra_hours(uuid, boolean, text) to authenticated;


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
      then format('Above %s''s part-time contract (%s h a week). Ask them to agree to extra hours, ask HR to change the contract, or give the shift to someone else', p.full_name, round(p.week_hours, 1))
  end
  from public.people p where p.id = pid
$$;

CREATE OR REPLACE FUNCTION app.guard_publish_legal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare bad record;
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    select x.*, p.full_name into bad from (
      select sh.person_id, sh.work_date, app.shift_legal_block(sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min, sh.id) as why
      from public.shifts sh where sh.restaurant_id = new.restaurant_id and sh.kind = 'work'
        and sh.work_date between new.week_start and new.week_start + 6) x
      join public.people p on p.id = x.person_id
     where x.why is not null limit 1;
    if bad.person_id is not null then
      raise exception 'This week cannot be published: % on %: %. Change that shift first', bad.full_name, to_char(bad.work_date, 'DD.MM.'), bad.why using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
commit;
