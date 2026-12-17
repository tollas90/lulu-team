-- Panel of 300, round 1 cash items.
-- 1 Payments that do not add up to the Z sales (beyond the cash tolerance) need a reason and a witness; stored as pay_gap.
-- 2 Card payments need the card terminal total.
-- 3 Named witnesses and approvers confirm the close themselves (own PIN or 2-step session) from a To do;
--   "Not me" warns the owners. Report shows the payments gap and waiting or refused confirmations.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000116'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000116 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.daily_closes add column if not exists pay_gap_reason text;
alter table public.daily_closes add column if not exists pay_gap numeric(14,2)
  generated always as (net_sales - (cash_expected + card_payments + other_payments)) stored;

CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason'];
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

-- ---------------------------------------------------------------- confirmations by the people named in a close
create table if not exists public.close_signoffs (
  id uuid primary key default gen_random_uuid(),
  close_id uuid not null references public.daily_closes(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id),
  business_date date not null,
  role text not null check (role in ('witness', 'void', 'paid_out', 'edit')),
  person_id uuid not null references public.people(id),
  named_by uuid references public.people(id),
  detail text,
  asked_at timestamptz not null default now(),
  answer text check (answer in ('yes', 'no')),
  answered_at timestamptz,
  note text
);
create unique index if not exists close_signoffs_once on public.close_signoffs (close_id, role, person_id) where role <> 'edit';
create index if not exists close_signoffs_person on public.close_signoffs (person_id) where answer is null;
create index if not exists close_signoffs_close on public.close_signoffs (close_id);
alter table public.close_signoffs enable row level security;
alter table public.close_signoffs force row level security;
drop policy if exists close_signoffs_read on public.close_signoffs;
create policy close_signoffs_read on public.close_signoffs for select to authenticated
  using (person_id = app.me() or app.can(restaurant_id, 'sales', 1));
revoke all on public.close_signoffs from public, anon, authenticated;
grant select on public.close_signoffs to authenticated;

create or replace function app.close_signoff_ask() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rn text; who uuid := coalesce(app.me(), new.closed_by); x record; sid uuid; lbl_en text; lbl_sr text;
begin
  select name into rn from public.restaurants where id = new.restaurant_id;
  for x in
    select * from (values
      ('witness', new.witness_id, case when tg_op = 'UPDATE' then old.witness_id end,
        concat_ws(' · ', case when abs(new.cash_diff) > 0 then 'cash ' || case when new.cash_diff > 0 then '+' else '' end || round(new.cash_diff)::text || ' RSD' end,
                         case when coalesce(trim(new.pay_gap_reason), '') <> '' then 'payments vs sales ' || round(new.pay_gap)::text || ' RSD' end)),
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
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.pid, 'close_signoff', sid::text,
            'Confirm the close',
            format('%s, %s: %s named you as %s (%s). Confirm it was you.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'A manager'), lbl_en, coalesce(x.detail, '')),
            'Potvrdi zatvaranje dana',
            format('%s, %s: %s vas je naveo/la kao: %s (%s). Potvrdite da ste to bili vi.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'Menadžer'), lbl_sr, coalesce(x.detail, '')),
            '#/signoff?id=' || sid);
    sid := null;
  end loop;
  return null;
end $$;
revoke all on function app.close_signoff_ask() from public;
drop trigger if exists zz_close_signoff on public.daily_closes;
create trigger zz_close_signoff after insert or update on public.daily_closes
  for each row execute function app.close_signoff_ask();

-- The named person answers: yes (it was me) or no (it was not). Wrong PIN returns false, so the lock-out counts.
create or replace function public.answer_close_signoff(sid uuid, yes boolean, pin text default null, note_text text default null) returns boolean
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
                  (select full_name from public.people where id = s.person_id), s.role, trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), s.role, trim(note_text)),
           '#/cc/cash?r=' || s.restaurant_id
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where ra.role = 'owner' and app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
    union
    select s.named_by, 'close_signoff_no', sid::text, 'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), s.role, trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), s.role, trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    where s.named_by is not null;
  end if;
  return true;
end $$;
revoke all on function public.answer_close_signoff(uuid, boolean, text, text) from public, anon;
grant execute on function public.answer_close_signoff(uuid, boolean, text, text) to authenticated;

-- ---------------------------------------------------------------- report: payments gap and confirmations
drop function if exists public.report(date, date, uuid);
CREATE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric, pay_gap numeric, pay_gap_reason text, signoffs_waiting integer, signoffs_refused integer)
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
  -- board 3: the monthly budget is spread by weekday, from each restaurant's last 12 weeks of sales (1 = an average day)
  wt as (
    select c.restaurant_id, extract(isodow from c.business_date)::int as dow,
           avg(c.sales_ex_vat) / nullif(avg(avg(c.sales_ex_vat)) over (partition by c.restaurant_id), 0) as w
    from public.daily_closes c join r on r.id = c.restaurant_id
    where c.business_date >= current_date - 84 and c.business_date < current_date and c.sales_ex_vat > 0
    group by c.restaurant_id, extract(isodow from c.business_date)
  ),
  mw as (
    select r.id as restaurant_id, m.month, sum(coalesce(wt.w, 1)) as tot
    from r
    cross join (select distinct date_trunc('month', d)::date as month from generate_series(d_from, d_to, interval '1 day') d) m
    cross join generate_series(m.month, (m.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
    left join wt on wt.restaurant_id = r.id and wt.dow = extract(isodow from g.d)::int
    group by r.id, m.month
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
         round(b.sales_budget * coalesce(wd.w, 1) / nullif(mw.tot, 0), 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff,
         case when abs(c.pay_gap) > coalesce((select cash_tolerance from public.group_settings limit 1), 300) then c.pay_gap end,
         c.pay_gap_reason,
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer is null),
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer = 'no')
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  left join wt wd on wd.restaurant_id = r.id and wd.dow = extract(isodow from lab.work_date)::int
  left join mw on mw.restaurant_id = r.id and mw.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;
revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated, service_role;

commit;
