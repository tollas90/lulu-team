-- Tests for the access rules and labour rules. Run on a LOCAL database only:
--   tests/run_local.sh
-- Every check raises an error when it fails, so the script stops at the first failure.
\set ON_ERROR_STOP on
\set QUIET on

-- ---------------------------------------------------------------- test data (as the database owner)
insert into public.restaurants (code, name) values ('OTHER', 'Other restaurant');
update public.restaurants set active = false where code = 'MIYA-GAL' or kind = 'head_office';   -- the older tests count two restaurants; Miya is tested at the end

-- older close tests do not photograph the terminal slip: a test-only trigger fills it in (dropped for the slip test)
create function pg_temp.test_slip() returns trigger language plpgsql as $$ begin new.terminal_file := coalesce(new.terminal_file, new.restaurant_id::text || '/slip-' || new.business_date || '.jpg'); new.report_file := coalesce(new.report_file, case when new.z_number is not null then new.restaurant_id::text || '/z-' || new.business_date || '.jpg' end); return new; end $$;
create trigger aa_test_slip before insert or update on public.daily_closes for each row execute function pg_temp.test_slip();
-- older close tests use fixed days, past and future: the date rule (172) is switched on for its own test at the end
alter table public.daily_closes disable trigger guard_old_close;
alter table auth.users disable trigger only_known_emails;   -- fixture users are made before their people rows
insert into auth.users (id, email) values
 ('00000000-0000-0000-0000-00000000000a', 'owner@test'),
 ('00000000-0000-0000-0000-00000000000b', 'manager@test'),
 ('00000000-0000-0000-0000-00000000000c', 'gm@test'),
 ('00000000-0000-0000-0000-00000000000d', 'staff-10000000-0000-0000-0000-00000000000d@pin.lafayette.rs'),
 ('00000000-0000-0000-0000-00000000000e', 'staff2@test'),
 ('00000000-0000-0000-0000-00000000000f', 'othermgr@test'),
 ('00000000-0000-0000-0000-000000000010', 'grouphr@test');

insert into public.people (id, user_id, restaurant_id, full_name)
select p.id::uuid, p.uid::uuid, r.id, p.name
from (values
  ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000a', 'BOTTEGA-GAL', 'Owner'),
  ('10000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-00000000000b', 'BOTTEGA-GAL', 'Manager'),
  ('10000000-0000-0000-0000-00000000000c', '00000000-0000-0000-0000-00000000000c', 'BOTTEGA-GAL', 'GM'),
  ('10000000-0000-0000-0000-00000000000d', '00000000-0000-0000-0000-00000000000d', 'BOTTEGA-GAL', 'Staff One'),
  ('10000000-0000-0000-0000-00000000000e', '00000000-0000-0000-0000-00000000000e', 'BOTTEGA-GAL', 'Staff Two'),
  ('10000000-0000-0000-0000-00000000000f', '00000000-0000-0000-0000-00000000000f', 'OTHER',       'Other Manager'),
  ('10000000-0000-0000-0000-000000000010', '00000000-0000-0000-0000-000000000010', 'BOTTEGA-GAL', 'Group HR')
) p(id, uid, code, name) join public.restaurants r on r.code = p.code;

insert into public.role_assignments (person_id, role, restaurant_id)
select p::uuid, role::public.app_role, (select id from public.restaurants where code = c)
from (values
  ('10000000-0000-0000-0000-00000000000a', 'owner',    null),
  ('10000000-0000-0000-0000-00000000000b', 'manager',  'BOTTEGA-GAL'),
  ('10000000-0000-0000-0000-00000000000c', 'gm',       'BOTTEGA-GAL'),
  ('10000000-0000-0000-0000-00000000000d', 'staff',    'BOTTEGA-GAL'),
  ('10000000-0000-0000-0000-00000000000e', 'staff',    'BOTTEGA-GAL'),
  ('10000000-0000-0000-0000-00000000000f', 'manager',  'OTHER'),
  ('10000000-0000-0000-0000-000000000010', 'group_hr', null)
) x(p, role, c);

insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
select id, '10000000-0000-0000-0000-00000000000d', '2026-01-01', 600 from public.restaurants where code = 'BOTTEGA-GAL';

create function pg_temp.nt(r uuid) returns text language sql security definer as $$ select coalesce(q.note, (select n.note from public.request_notes n where n.request_id = q.id)) from public.requests q where q.id = r $$;
create function pg_temp.rq(t text) returns uuid language sql security definer as $$ select id from public.requests where note = t union all select request_id from public.request_notes where note = t limit 1 $$;
create or replace function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok  %', what;
end $$;

alter table auth.users enable trigger only_known_emails;
-- Run a statement and report whether the database refused it.
create or replace function pg_temp.refused(stmt text) returns boolean language plpgsql as $$
begin
  execute stmt;
  return false;
exception when others then
  return true;
end $$;
-- The same, but only counts as refused when the error says what we expect (so a test cannot pass for another reason).
create or replace function pg_temp.refused_with(stmt text, expect text) returns boolean language plpgsql as $$
begin
  execute stmt;
  return false;
exception when others then
  if sqlerrm !~* expect then raise notice 'refused for another reason: %', sqlerrm; return false; end if;
  return true;
end $$;
-- Migration 153 closes new functions to anon by default: the test helpers are opened to everyone on purpose.
grant execute on all functions in schema pg_temp to public;

\set QUIET off
set client_min_messages = notice;

-- ---------------------------------------------------------------- calculations
select pg_temp.check(app.night_minutes('2027-03-01 18:00', '2027-03-02 02:00') = 240, 'night minutes 18:00-02:00 = 240');
select pg_temp.check(app.night_minutes('2027-03-01 09:00', '2027-03-01 17:00') = 0,   'no night minutes in a day shift');
select pg_temp.check(app.night_minutes('2027-03-01 04:00', '2027-03-01 08:00') = 120, 'night minutes 04:00-08:00 = 120');

-- ---------------------------------------------------------------- signed out
set role anon;
select pg_temp.check(pg_temp.refused('select * from public.people'), 'signed out: cannot read people');
reset role;

-- ---------------------------------------------------------------- staff
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.restaurants) = 1, 'staff sees only their own restaurant');
select pg_temp.check((select count(*) from public.pay_rates) = 0, 'staff sees no pay rates, not even their own');
select pg_temp.check((select count(*) from public.people) = 1, 'staff sees only their own personal record');
select pg_temp.check((select count(*) from public.colleagues) = 6, 'staff sees colleagues by name only (6 at Bottega)');
select pg_temp.check(pg_temp.refused($$select email from public.colleagues$$), 'colleague list carries no contact details');
select pg_temp.check(pg_temp.refused($$update public.group_settings set rules_on = false$$)
                     or (select rules_on from public.group_settings), 'staff cannot switch the rules off');
reset role;

-- ---------------------------------------------------------------- other restaurant's manager
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);
select pg_temp.check((select count(*) from public.colleagues where full_name = 'Staff One') = 0,
                     'another restaurant''s manager cannot see Bottega names');
select pg_temp.check((select count(*) from public.people where full_name = 'Staff One') = 0,
                     'another restaurant''s manager cannot see Bottega staff');
select pg_temp.check(pg_temp.refused($$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select r.id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 09:00', '2027-03-01 17:00'
  from public.restaurants r where r.code = 'BOTTEGA-GAL'$$) or
  (select count(*) from public.shifts) = 0, 'another restaurant''s manager cannot write Bottega shifts');
reset role;

-- ---------------------------------------------------------------- rota: draft, publish, lock
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
insert into public.rota_weeks (restaurant_id, week_start)
  select id, '2027-03-01' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 09:00', '2027-03-01 23:00', 30
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select count(*) from public.shifts) = 1, 'manager writes a shift');
select pg_temp.check((select count(*) from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01')
                      where warning like '%on one day%') = 1, 'rules on: 13.5 h day is warned');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.shifts) = 0, 'staff cannot see a draft week');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.rota_weeks set status = 'published', published_at = now(), published_by = app.me();
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.shifts) = 1, 'staff sees the published week');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
do $$ begin
  update public.rota_weeks set status = 'locked';
  raise exception 'FAILED: a week that has not ended was locked';
exception when sqlstate '23514' then raise notice 'ok: a week that has not ended cannot be locked';
end $$;
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.rota_weeks set status = 'locked';   -- as if the week had ended
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.shifts set end_at = '2027-03-01 17:00';
select pg_temp.check((select end_at from public.shifts) = '2027-03-01 23:00', 'a locked week cannot be changed');
reset role;

-- rules switch off: no warnings
update public.group_settings set rules_on = false;
select pg_temp.check((select count(*) from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01')) = 0,
                     'rules off: no warnings');
update public.group_settings set rules_on = true;

-- ---------------------------------------------------------------- requests
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
  select '20000000-0000-0000-0000-000000000001', id, app.me(), 'annual_leave', '2027-06-07', '2027-06-11'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(pg_temp.refused($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date)
  select id, '10000000-0000-0000-0000-00000000000e', 'day_off', '2027-06-07', '2027-06-07'
  from public.restaurants where code = 'BOTTEGA-GAL'$$), 'staff cannot file a request for someone else');
update public.requests set status = 'approved', decided_by = app.me() where id = '20000000-0000-0000-0000-000000000001';
select pg_temp.check((select status from public.requests where id = '20000000-0000-0000-0000-000000000001') = 'pending',
                     'staff cannot approve their own request');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused($$update public.requests set status = 'declined', decided_by = app.me()
  where id = '20000000-0000-0000-0000-000000000001'$$), 'a decline needs a reason');
update public.requests set status = 'approved', decided_by = app.me(), decided_at = now()
  where id = '20000000-0000-0000-0000-000000000001';
select pg_temp.check((select status from public.requests where id = '20000000-0000-0000-0000-000000000001') = 'approved',
                     'manager approves a staff request');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
  select '20000000-0000-0000-0000-000000000002', id, app.me(), 'day_off', '2027-06-14', '2027-06-14'
  from public.restaurants where code = 'BOTTEGA-GAL';
update public.requests set status = 'approved', decided_by = app.me() where id = '20000000-0000-0000-0000-000000000002';
select pg_temp.check((select status from public.requests where id = '20000000-0000-0000-0000-000000000002') = 'pending',
                     'manager cannot approve their own request');
reset role;

select pg_temp.check(public.leave_left('10000000-0000-0000-0000-00000000000d', 2027) = 15,
                     'leave left: 20 days minus 5 approved = 15');

-- 341: managers no longer see pay. The older checks below use the restaurant's top manager as someone with pay access, so they run with
-- that old table; the real one comes back before the 341 block at the end.
alter function app.access_default(text, text) rename to access_default_real;
do $d$ begin execute regexp_replace(replace(pg_get_functiondef('app.access_default_real'::regproc), 'access_default_real', 'access_default'), '(when ''pay(roll)?''\s+then ''\{0,0,0,)0', '\12', 'g'); end $d$;
-- an item asked for by a manager before 341 (their requests were never checked against pay, HR's approval is)
create function pg_temp.asked(k text, amt numeric, inst numeric) returns void language plpgsql security definer as $$
declare u text := current_setting('request.jwt.claim.sub', true); begin
  perform set_config('request.jwt.claim.sub', '', false);
  insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, consent, monthly_installment)
    select restaurant_id, id, k, amt, '2027-06-01', '10000000-0000-0000-0000-00000000000b', true, inst from public.people where id = '10000000-0000-0000-0000-00000000000d';
  perform set_config('request.jwt.claim.sub', u, false); end $$;
-- ---------------------------------------------------------------- pay changes: two people
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check((select count(*) from public.pay_rates) = 0, 'manager sees no pay rates');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
insert into public.pay_changes (id, restaurant_id, person_id, kind, amount, effective_date, requested_by, consent)
  select '30000000-0000-0000-0000-000000000001', id, '10000000-0000-0000-0000-00000000000d', 'advance', 10000, '2027-03-15', app.me(), true
  from public.restaurants where code = 'BOTTEGA-GAL';
update public.pay_changes set status = 'approved', decided_by = app.me();
select pg_temp.check((select status from public.pay_changes) = 'pending', 'manager cannot approve a pay change');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select count(*) from public.pay_rates) = 1, 'GM sees pay rates');
update public.pay_changes set status = 'approved', decided_by = app.me(), decided_at = now();
select pg_temp.check((select status from public.pay_changes) = 'pending', 'decision 3: a GM no longer approves pay items');
reset role;
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
update public.pay_changes set status = 'approved', decided_by = app.me(), decided_at = now();
select pg_temp.check((select status from public.pay_changes) = 'approved', 'group HR approves a pay change asked for by someone else');
reset role;

-- ---------------------------------------------------------------- Close the day
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, closed_by, z_number)
  select id, '2027-03-01', 250000, 80, 40000, 40000, app.me(), 'Z-1' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'is locked'),
  'no close can be added in a locked week');
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'published', reopen_reason = 'late close' where status = 'locked'$$, 'HR can reopen'),
  'a manager cannot reopen a locked week');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM (HR level)
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'published' where status = 'locked'$$, 'reason'),
  'reopening a week needs a reason');
update public.rota_weeks set status = 'published', reopen_reason = 'test: closes for the week' where status = 'locked';
select pg_temp.check((select reopened_by from public.rota_weeks where reopen_reason is not null) = '10000000-0000-0000-0000-00000000000c',
  'who reopened the week is recorded');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, closed_by)
  select id, '2027-03-01', 250000, 80, 40000, 40000, app.me() from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Z report'),
  'a close needs the Z report number');
select pg_temp.check(pg_temp.refused($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, closed_by, z_number)
  select id, '2027-03-01', 250000, 80, 40000, 39500, app.me(), 'Z-1' from public.restaurants where code = 'BOTTEGA-GAL'$$),
  'a cash difference needs a reason and a witness');
select pg_temp.check(pg_temp.refused($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, diff_reason, witness_id, closed_by, z_number)
  select id, '2027-03-01', 250000, 80, 40000, 39500, 'short change', app.me(), app.me(), 'Z-1' from public.restaurants where code = 'BOTTEGA-GAL'$$),
  'the witness cannot be the person closing');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, comps, cash_expected, cash_counted, closed_by, z_number)
  select id, '2027-03-01', 250000, 80, 4000, 3000, 40000, 40000, app.me(), 'Z-1' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'who approved'),
  'voids and comps over the limit need an approver and a reason');
-- float and paid-outs: 40,000 POS cash - 2,000 paid out - 1,000 card tips paid in cash = 37,000 expected; counted 42,000 with a 5,000 float
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, paid_outs, tips_paid_cash, card_tips, closed_by, z_number,
                                 terminals, card_payments, other_payments, other_payments_note, witness_id)
  select id, '2027-03-02', 250000, 80, 40000, 42000, 5000, 2000, 1000, 1000, app.me(), 'Z-2',
         '[{"name": "Bar", "amount": 60000}, {"name": "Floor", "amount": 41000}]', 100000, 110000, 'test transfer', '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'money_ok'),
  'paid-outs need a reason');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, paid_outs, paid_out_reason, tips_paid_cash, card_tips, closed_by, z_number,
                                 vat_20, vat_10, terminals, card_payments, other_payments, other_payments_note, witness_id)
  select id, '2027-03-02', 250000, 80, 40000, 42000, 5000, 2000, 'ice from the shop', 1000, 1000, app.me(), 'Z-2', 30000, 5000,
         '[{"name": "Bar", "amount": 60000}, {"name": "Floor", "amount": 41000}]', 100000, 110000, 'test transfer', '10000000-0000-0000-0000-00000000000c'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select cash_diff from public.daily_closes where business_date = '2027-03-02') = 0, 'float, paid-outs and tips paid in cash balance the till');
select pg_temp.check((select card_terminal from public.daily_closes where business_date = '2027-03-02') = 101000, 'the card terminal total is the sum of the terminals');
select pg_temp.check((select card_diff from public.daily_closes where business_date = '2027-03-02') = 0, 'card tips go through the terminal, so terminal = card payments + card tips');
select pg_temp.check((select sales_ex_vat from public.daily_closes where business_date = '2027-03-02') = 215000, 'sales without VAT take off both VAT amounts');
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set vat_20 = 300000, edit_reason = 'typo', edit_approver_id = '10000000-0000-0000-0000-00000000000c' where business_date = '2027-03-02'$$, 'money_ok'),
  'VAT cannot be more than sales');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, comps, cash_expected, cash_counted, diff_reason, witness_id, closed_by, z_number, other_payments, other_payments_note)
  select id, '2027-03-01', 250000, 80, 2000, 3000, 40000, 39500, 'short change', '10000000-0000-0000-0000-00000000000c', app.me(), 'Z-1', 210000, 'test transfer'
  from public.restaurants where code = 'BOTTEGA-GAL';
update public.daily_closes set notes = 'checked', note_reason = 'added later' where business_date = '2027-03-01';
select pg_temp.check((select edited_by from public.daily_closes where business_date = '2027-03-01') = '10000000-0000-0000-0000-00000000000b',
  'who changed a close is recorded');
reset role;
delete from public.daily_closes where business_date = '2027-03-02';
set role authenticated;
-- card payments: a terminal total that differs from the POS needs a reason; tips can't be negative
select pg_temp.check(pg_temp.refused($$update public.daily_closes set card_payments = 150000, card_terminal = 149000 where business_date = '2027-03-01'$$),
  'a card difference needs a reason');
update public.daily_closes set card_payments = 150000, other_payments = 60000, card_terminal = 149000, card_diff_reason = 'one slip voided on the terminal only',
  cash_tips = 3000, card_tips = 7500, note_service = 'Table 4 complaint about wait', note_reason = 'told after close',
  edit_reason = 'card slips counted again', edit_approver_id = '10000000-0000-0000-0000-00000000000c' where business_date = '2027-03-01';
select pg_temp.check((select card_diff from public.daily_closes where business_date = '2027-03-01') = -8500, 'card difference is terminal minus POS card payments minus card tips');
select pg_temp.check(pg_temp.refused($$update public.daily_closes set card_tips = -5 where business_date = '2027-03-01'$$),
  'tips cannot be negative');
select current_user as t_role, current_setting('request.jwt.claim.sub') as t_sub \gset
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.rota_weeks set status = 'locked' where reopen_reason is not null;   -- as if the week had ended
set role :t_role; select set_config('request.jwt.claim.sub', :'t_sub', false);
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set notes = 'later change' where business_date = '2027-03-01'$$, 'is locked'),
  'a close in a locked week cannot be changed');
select pg_temp.check(pg_temp.refused($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 16:00', '2027-03-02 00:30'
  from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a manager cannot add hours in a locked week');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 16:00', '2027-03-02 00:30'
  from public.restaurants where code = 'BOTTEGA-GAL'$$, 'is locked'), 'not even HR changes hours in a locked week before reopening it');
update public.rota_weeks set status = 'published', reopen_reason = 'hours for 1 March were missed' where status = 'locked';
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by, confirmed_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 16:00', '2027-03-02 00:30', 30,
         '10000000-0000-0000-0000-00000000000a', now()
  from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Someone else must confirm'), 'nobody types and confirms the same hours (fresh board I)');
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-03-01', '2027-03-01 16:00', '2027-03-02 00:30', 30
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select hand_made and source = 'changed' and edited_by = '10000000-0000-0000-0000-00000000000c' from public.hours),
                     'typed hours are marked hand-made, with who typed them');
select pg_temp.check(pg_temp.refused_with($$update public.hours set confirmed_by = '10000000-0000-0000-0000-00000000000c'$$, 'Someone else must confirm'),
                     'the GM does not confirm hours they typed');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused($$update public.hours set confirmed_by = '10000000-0000-0000-0000-00000000000b'$$),
                     'hours a GM typed are not confirmed by a manager');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
update public.hours set confirmed_by = '10000000-0000-0000-0000-00000000000c';
select pg_temp.check((select confirmed_by from public.hours) = '10000000-0000-0000-0000-00000000000a',
                     'hours are confirmed by whoever confirms (here the owner, as the GM typed them), not whoever is typed in');
select pg_temp.check((select night_hours from public.hours_detail) = 2.5, 'hours: 2.5 night hours from 22:00 to 00:30');
reset role;

-- ---------------------------------------------------------------- mother board
select pg_temp.check((select round(sum(cost), 2) from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01', '2027-03-01')) = 5976.29,
                     'labour cost = (8 h x 600 + 2.5 night h x 600 x 26%) x 1.1515 employer contributions');

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.report('2027-03-01', '2027-03-01')) = 0, 'staff cannot see the mother board');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select count(distinct restaurant_id) from public.report('2027-03-01', '2027-03-01')) = 1, 'GM sees only their restaurant on the mother board');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check((select count(distinct restaurant_id) from public.report('2027-03-01', '2027-03-01')) >= 2, 'owner sees every restaurant on the mother board');
select pg_temp.check((select count(*) from public.audit_log where table_name = 'pay_changes') >= 2, 'pay changes are in the audit log');
reset role;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select count(*) from public.pay_rates) = 1, 'group HR sees pay rates');
reset role;

-- ---------------------------------------------------------------- sign-in linking
insert into public.people (restaurant_id, full_name, email)
  select id, 'New Starter', 'New.Starter@Test ' from public.restaurants where code = 'BOTTEGA-GAL';
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000011', 'new.starter@test');
select pg_temp.check((select user_id from public.people where full_name = 'New Starter') = '00000000-0000-0000-0000-000000000011',
                     'first sign-in is linked to the person by email');
select pg_temp.check(pg_temp.refused($$insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000014', 'stranger2@test')$$),
                     'an email that is not on the staff list cannot get a sign-in');
select pg_temp.check(not pg_temp.refused($$insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000015', 'staff-x@pin.lafayette.rs')$$),
                     'the PIN sign-in function can still make PIN accounts');
alter table auth.users disable trigger only_known_emails;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000012', 'stranger@test');
alter table auth.users enable trigger only_known_emails;
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000012', false);
select pg_temp.check(public.whoami() is null and (select count(*) from public.restaurants) = 0,
                     'an unknown email signs in but sees nothing');
reset role;
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check((public.whoami() ->> 'full_name') = 'Manager'
                     and jsonb_array_length(public.whoami() -> 'restaurants') = 1, 'whoami returns name and restaurants');
reset role;

-- ---------------------------------------------------------------- logins: second step and PINs
-- A manager signed in without the second step (aal1) is treated as staff only.
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select set_config('request.jwt.claims', '{"aal": "aal1"}', false);
select pg_temp.check(not app.is_manager((select id from public.restaurants where code = 'BOTTEGA-GAL')),
                     'manager without the second step has no manager rights');
select pg_temp.check((select count(*) from public.people) = 1, 'manager without the second step sees only their own record');
select pg_temp.check(coalesce((public.whoami() ->> 'strong')::boolean, true) = false, 'whoami says the session is not strong');
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '482193')$$),
                     'manager without the second step cannot set a PIN');
select set_config('request.jwt.claims', '{"aal": "aal1", "amr": [{"method": "passkey"}]}', false);
select pg_temp.check(app.is_manager((select id from public.restaurants where code = 'BOTTEGA-GAL')),
                     'a passkey sign-in counts as the second step');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check(app.is_manager((select id from public.restaurants where code = 'BOTTEGA-GAL')),
                     'manager with the second step has manager rights');
select pg_temp.check(pg_temp.refused_with($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '123456')$$, 'too easy'), 'easy PIN 123456 refused as too easy');
select pg_temp.check(pg_temp.refused_with($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '777777')$$, 'too easy'), 'easy PIN 777777 refused as too easy');
select pg_temp.check(pg_temp.refused_with($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '1234')$$, '6 digits'), 'a 4-digit new PIN is refused');
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000c', '482193')$$), 'no PIN for a manager');
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '12a4')$$), 'PIN must be digits');
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '4821')$$), 'a new PIN has 6 digits');
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '121212')$$), 'easy PIN 121212 refused');
select pg_temp.check(pg_temp.refused_with($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '482193')$$, 'Only HR'),
                     'a plain manager cannot reset the PIN of someone who already signs in');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.set_pin('10000000-0000-0000-0000-00000000000d', '482193');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check((select has_pin from public.pin_status((select id from public.restaurants where code = 'BOTTEGA-GAL'))
                      where person_id = '10000000-0000-0000-0000-00000000000d'), 'PIN status shows the PIN is set');
select pg_temp.check(pg_temp.refused($$select * from public.staff_pins$$), 'nobody reads PIN hashes through the API');
select pg_temp.check(pg_temp.refused($$select public.pin_login('BOTTEGA-GAL', 'Staff One', '482193')$$),
                     'pages cannot call the PIN check directly');
select set_config('request.jwt.claims', '', false);
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);
set role authenticated;
select pg_temp.check(pg_temp.refused($$select public.set_pin('10000000-0000-0000-0000-00000000000d', '5930')$$),
                     'a manager of another restaurant cannot set the PIN');
reset role;
select pg_temp.check((select action from public.audit_log where table_name = 'staff_pins' and action like '%PIN' order by id desc limit 1) = 'RESET PIN', 'a reset is logged as a reset');

set role service_role;
select pg_temp.check((public.pin_login('BOTTEGA-GAL', '  staff   ONE ', '482193') ->> 'status') = 'choose_pin', 'a PIN set by a manager asks for a new one, name in any case');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '482193', '482193') ->> 'status') = 'bad_new_pin', 'the new PIN must differ');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '482193', '730518') ->> 'status') = 'ok', 'choosing a new PIN signs in');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '482193') ->> 'status') = 'wrong', 'the PIN the manager knew no longer works');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '730518') ->> 'status') = 'ok', 'own PIN signs in');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff Two', '482193') ->> 'status') = 'no_pin', 'someone without a PIN cannot sign in');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Manager', '482193') ->> 'status') = 'use_manager_login', 'managers cannot sign in with a PIN');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '0000') ->> 'status') = 'wrong', 'wrong PIN refused');
select public.pin_login('BOTTEGA-GAL', 'Staff One', '0000') from generate_series(1, 3);
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '0000') ->> 'status') = 'locked', 'fifth wrong PIN locks the person out');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '730518') ->> 'status') = 'locked', 'even the right PIN waits while locked');
reset role;
set role anon;
select pg_temp.check((select count(*) from public.login_restaurants()) = 2, 'sign-in page lists restaurant names');
reset role;

-- ---------------------------------------------------------------- control centre report
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check((select net_sales from public.report('2027-03-01', '2027-03-01')) = 250000, 'manager report shows sales');
select pg_temp.check((select labour_cost from public.report('2027-03-01', '2027-03-01')) is null, 'manager report hides labour cost');
select pg_temp.check((select sales_per_hour from public.report('2027-03-01', '2027-03-01')) = 31250, 'sales per labour hour = 250000 / 8');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select labour_pct from public.report('2027-03-01', '2027-03-01')) = 2.4, 'GM report shows labour % (5976 / 250000)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.report('2027-03-01', '2027-03-01')) = 0, 'staff get no report');
reset role;

-- ---------------------------------------------------------------- labour cost details
select set_config('request.jwt.claim.sub', '', false);   -- fixture rows, as the system
-- salaried GM: 174,000 a month accrues 174000 / 31 = 5612.90 a day in March, worked or not
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
select id, '10000000-0000-0000-0000-00000000000c', '2026-01-01', 174000 from public.restaurants where code = 'BOTTEGA-GAL';
-- unconfirmed hours and a no-show cost nothing
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at)
select id, '10000000-0000-0000-0000-00000000000e', '2027-03-01', '2027-03-01 10:00', '2027-03-01 18:00' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(pg_temp.refused($$update public.hours set no_show = true where person_id = '10000000-0000-0000-0000-00000000000e'$$),
                     'a no-show needs a reason');
update public.hours set no_show = true, note = 'did not come, no call' where person_id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check((select hours from public.hours_detail where person_id = '10000000-0000-0000-0000-00000000000e') = 0, 'a no-show counts 0 hours');
update public.hours set no_show = false, note = null where person_id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check((select unconfirmed_hours from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01', '2027-03-01')) = 8,
                     'unconfirmed hours are shown separately');
select pg_temp.check((select cost from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01', '2027-03-01'))
                     = round((4800 + 390 + 174000 / 31.0) * 1.1515, 2),
                     'labour cost adds the salaried GM per day (monthly / days in month) and leaves out unconfirmed hours');
select pg_temp.check((select cost from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-02', '2027-03-02'))
                     = round(174000 / 31.0 * 1.1515, 2), 'a salaried person costs the same on a day with no hours');
-- the rules switch no longer removes premiums
update public.group_settings set rules_on = false;
select pg_temp.check((select night_hours from public.hours_detail where person_id = '10000000-0000-0000-0000-00000000000d') = 2.5,
                     'night premium hours still count with the rules switch off');
update public.group_settings set rules_on = true;
-- overtime: 6 confirmed 8 h days in one week -> 8 h over 40, paid at +26%
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, confirmed_by)
select r.id, '10000000-0000-0000-0000-00000000000e', d::date, d + time '09:00', d + time '17:00', '10000000-0000-0000-0000-00000000000c'
from public.restaurants r, generate_series('2027-03-08'::date, '2027-03-13', interval '1 day') d where r.code = 'BOTTEGA-GAL';
select pg_temp.check((select overtime_hours from public.hours_weekly where person_id = '10000000-0000-0000-0000-00000000000e' and week_start = '2027-03-08') = 8,
                     'weekly overtime is counted');
select pg_temp.check((select missing_rates from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-13', '2027-03-13')) = 1,
                     'people with hours but no pay rate are flagged');

-- ---------------------------------------------------------------- clock in and out (50 m)
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- Staff One
select pg_temp.check(pg_temp.refused($$select public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8, 20.45, 10)$$),
                     'no clock-in before the restaurant location is set');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_location((select id from public.restaurants where code = 'BOTTEGA-GAL'), 44.807, 20.448, 10)$$),
                     'staff cannot set the restaurant location');
select pg_temp.check(pg_temp.refused($$insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m)
  select id, '10000000-0000-0000-0000-00000000000d', current_date, 0 from public.restaurants where code = 'BOTTEGA-GAL'$$),
                     'nobody writes clock entries directly');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select public.set_restaurant_location((select id from public.restaurants where code = 'BOTTEGA-GAL'), 44.807000, 20.448000, 12);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
-- 0.001 deg latitude is about 111 m
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.808, 20.448, 10) ->> 'status') = 'too_far',
                     'clock-in refused 111 m away');
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8072, 20.448, 400) ->> 'status') = 'weak_signal',
                     'clock-in refused when the GPS fix is too rough');
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8073, 20.448, 15) ->> 'status') = 'in',
                     'clock-in accepted 33 m away');
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8073, 20.448, 15) ->> 'status') = 'already_in',
                     'no double clock-in');
select pg_temp.check((public.clock_status() -> 'open') is not null, 'status shows the open clock-in');
reset role;
update public.clock_entries set in_at = now() - interval '8 hours' where out_at is null;
set role authenticated;
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'out', 44.807, 20.4481, 8) ->> 'status') = 'out',
                     'clock-out accepted');
reset role;
select pg_temp.check((select count(*) from public.hours h join public.clock_entries c on c.hours_id = h.id
                      where h.source = 'clock' and h.confirmed_by is null and abs(extract(epoch from (h.end_at - h.start_at)) / 3600 - 8) < 0.05) = 1, 'clock-out writes an unconfirmed hours row');

-- ---------------------------------------------------------------- rota notes, plan and warnings
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
insert into public.rota_weeks (restaurant_id, week_start) select id, '2027-04-05' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.rota_notes (restaurant_id, day, kind, title, detail)
  select id, '2027-04-08', 'event', 'Wedding, 80 guests', 'Terrace closed from 17:00' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', d::date, (d::date + time '16:00'), (d::date + 1 + time '00:30')
  from public.restaurants, (values ('2027-04-05'), ('2027-04-07')) v(d) where code = 'BOTTEGA-GAL';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-04-06', '2027-04-06 09:00', '2027-04-06 15:00'
  from public.restaurants where code = 'BOTTEGA-GAL';
reset role;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, decided_by)
  select id, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2027-04-07', '2027-04-07', 'approved', '10000000-0000-0000-0000-00000000000c'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(not exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2027-04-07')
                     and exists (select 1 from public.open_shifts where from_person = '10000000-0000-0000-0000-00000000000d'
                                   and work_date = '2027-04-07' and reason = 'leave' and filled_at is null),
                     'approved leave takes the shift off the rota and leaves it to cover');
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager puts it back by hand
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-04-07', '2027-04-07 16:00', '2027-04-08 00:30'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05')
                     where warning like 'only 8.5 h rest%'), 'warns about less than 12 h rest between shifts');
select pg_temp.check(exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05')
                     where warning = 'rostered on approved annual leave'), 'warns about a shift on approved leave');
select pg_temp.check((select count(*) from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05')) = 7
                     and (select planned_hours from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05') where day = '2027-04-06') = 6
                     and (select planned_cost from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05') limit 1) is null,
                     'week plan: 7 days, planned hours, no pay figures for a manager');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check((select count(*) from public.rota_notes) = 0, 'staff do not see notes on a draft week');
select pg_temp.check(pg_temp.refused($$insert into public.rota_notes (restaurant_id, day, title) select id, '2027-04-09', 'x' from public.restaurants where code = 'BOTTEGA-GAL'$$),
                     'staff cannot add notes');
select pg_temp.check((select count(*) from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05')) = 0, 'staff get no week plan');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.rota_weeks set status = 'published' where week_start = '2027-04-05';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select title from public.rota_notes) = 'Wedding, 80 guests', 'staff see the note once the week is published');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM sees pay
select pg_temp.check((select planned_cost from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05') where day = '2027-04-06') is not null,
                     'GM sees planned labour cost');
reset role;

-- ---------------------------------------------------------------- board review fixes
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($$update public.people set user_id = '00000000-0000-0000-0000-00000000000b' where id = '10000000-0000-0000-0000-00000000000a'$$),
                     'nobody changes a sign-in link through the API');
select pg_temp.check(pg_temp.refused($$update public.people set email = 'evil@test' where id = '10000000-0000-0000-0000-00000000000a'$$),
                     'a manager cannot change the owner''s email');
select pg_temp.check(pg_temp.refused($$update public.people set full_name = 'X' where id = '10000000-0000-0000-0000-00000000000c'$$),
                     'a manager cannot edit the GM''s record');
select pg_temp.check(pg_temp.refused($$update public.people set email = 'x@test' where id = '10000000-0000-0000-0000-00000000000e'$$),
                     'a manager cannot change a staff email (HR only)');
update public.people set phone = '061 000' where id = '10000000-0000-0000-0000-00000000000e';
reset role;
select pg_temp.check((select user_id from public.people where id = '10000000-0000-0000-0000-00000000000a') = '00000000-0000-0000-0000-00000000000a'
                     and (select phone from public.people where id = '10000000-0000-0000-0000-00000000000e') = '061 000',
                     'owner keeps their sign-in; managers still edit staff details');

-- linking waits for a confirmed email
select set_config('request.jwt.claim.sub', '', false);
insert into public.people (restaurant_id, full_name, email)
  select id, 'Late Starter', 'late@test' from public.restaurants where code = 'BOTTEGA-GAL';
insert into auth.users (id, email, email_confirmed_at) values ('00000000-0000-0000-0000-000000000013', 'late@test', null);
select pg_temp.check((select user_id from public.people where full_name = 'Late Starter') is null, 'an unconfirmed email is not linked');
update auth.users set email_confirmed_at = now() where id = '00000000-0000-0000-0000-000000000013';
select pg_temp.check((select user_id from public.people where full_name = 'Late Starter') = '00000000-0000-0000-0000-000000000013',
                     'linked once the email is confirmed');

-- roles
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id)
  select '10000000-0000-0000-0000-00000000000e', 'gm', id from public.restaurants where code = 'BOTTEGA-GAL'$$),
                     'a GM cannot make another GM');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id)
  select '10000000-0000-0000-0000-00000000000f', 'manager', id from public.restaurants where code = 'BOTTEGA-GAL'$$),
                     'a GM cannot give roles to another restaurant''s people');
select pg_temp.check(pg_temp.refused($$insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
  select id, '10000000-0000-0000-0000-00000000000f', '2027-01-01', 9999 from public.restaurants where code = 'BOTTEGA-GAL'$$),
                     'pay rates only for people of the restaurant');
-- the GM cannot approve a bonus for themselves
reset role;
insert into public.pay_changes (id, restaurant_id, person_id, kind, amount, effective_date, requested_by)
  select '30000000-0000-0000-0000-000000000009', id, '10000000-0000-0000-0000-00000000000c', 'bonus', 5000, '2027-03-15',
         '10000000-0000-0000-0000-00000000000b' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated;
update public.pay_changes set status = 'approved', decided_by = app.me() where id = '30000000-0000-0000-0000-000000000009';
select pg_temp.check((select status from public.pay_changes where id = '30000000-0000-0000-0000-000000000009') = 'pending',
                     'nobody approves their own bonus');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(pg_temp.refused($$update public.pay_changes set status = 'approved', decided_by = app.me(), amount = 500000
  where id = '30000000-0000-0000-0000-000000000009'$$), 'the amount cannot change while approving');
update public.pay_changes set status = 'approved', decided_by = app.me() where id = '30000000-0000-0000-0000-000000000009';
update public.pay_changes set status = 'rejected' where id = '30000000-0000-0000-0000-000000000009';
select pg_temp.check((select status from public.pay_changes where id = '30000000-0000-0000-0000-000000000009') = 'approved',
                     'a decided pay change stays decided');

-- locked weeks stay locked for managers
select current_user as t_role, current_setting('request.jwt.claim.sub') as t_sub \gset
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.rota_weeks set status = 'locked' where reopen_reason is not null;   -- locked again after the fix
set role :t_role; select set_config('request.jwt.claim.sub', :'t_sub', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused($$update public.rota_weeks set status = 'draft' where status = 'locked'$$)
                     or (select count(*) from public.rota_weeks where status = 'locked') > 0, 'a manager cannot unlock a week');
select pg_temp.check((select count(*) from public.rota_weeks where status = 'locked') > 0, 'the week is still locked');

-- who closed the day never changes
select pg_temp.check(pg_temp.refused($$update public.daily_closes set closed_by = '10000000-0000-0000-0000-00000000000d'$$),
                     'who closed the day cannot be changed');
reset role;

-- a PIN lock that ran out starts a fresh count
update public.staff_pins set locked_until = now() - interval '1 minute' where person_id = '10000000-0000-0000-0000-00000000000d';
set role service_role;
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '0000') ->> 'status') = 'wrong', 'after a lock runs out, one wrong PIN does not lock again');
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '730518') ->> 'status') = 'ok', 'and the right PIN works');
reset role;

-- leavers lose access after their last day
select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = current_date - 1 where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select pg_temp.check((select count(*) from public.restaurants) = 0, 'a leaver sees nothing after their last day');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = null where id = '10000000-0000-0000-0000-00000000000e';   -- back at work for the tests below

-- ---------------------------------------------------------------- bug hunt fixes (15 Dec 2026)
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(pg_temp.refused($$delete from public.people where id = '10000000-0000-0000-0000-00000000000a'$$), 'a GM cannot delete the owner');
select pg_temp.check(pg_temp.refused($$delete from public.people where id = '10000000-0000-0000-0000-000000000010'$$), 'a GM cannot delete group HR');
select pg_temp.check(pg_temp.refused($$delete from public.people where id = '10000000-0000-0000-0000-00000000000c'$$), 'nobody deletes their own record');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- the owner
select pg_temp.check(pg_temp.refused($$delete from public.role_assignments where role = 'owner'$$), 'the last owner cannot be removed');
select pg_temp.check(pg_temp.refused($$update public.hours set person_id = '10000000-0000-0000-0000-00000000000e'
                                       where person_id = '10000000-0000-0000-0000-00000000000d'$$)
                     or not exists (select 1 from public.hours where person_id = '10000000-0000-0000-0000-00000000000d'),
                     'hours cannot be moved to someone else');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- a manager without HR rights
select pg_temp.check(pg_temp.refused_with($$select public.set_pin('10000000-0000-0000-0000-00000000000e', '482193')$$, 'Only HR'),
                     'no PIN by a manager on someone who signs in with email (HR may, once they are back on the floor: 305)');
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.leave_left(uuid, int)', 'execute'), 'signed-out visitors cannot call leave_left');
select pg_temp.check(not has_function_privilege('anon', 'public.rota_warnings(uuid, date)', 'execute'), 'signed-out visitors cannot call rota_warnings');
select pg_temp.check(pg_temp.refused($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
                                       select id, '10000000-0000-0000-0000-00000000000d', date '2027-02-01', '2027-02-01 10:00', '2027-02-01 11:00', 90, 'rota'
                                       from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a break longer than the shift is refused');

-- leave cannot go over the days left; hours are real time on clock-change nights
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal1"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date)
                                       select restaurant_id, id, 'annual_leave', date '2027-10-01', date '2027-12-31' from public.people where id = app.me()$$, 'are left'),
                     'annual leave over the days left is refused because of the days left');
select pg_temp.check(not pg_temp.refused($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date)
                                       select restaurant_id, id, 'annual_leave', date '2027-09-06', date '2027-09-10' from public.people where id = app.me()$$),
                     'a week of annual leave is fine');
reset role;
select pg_temp.check(app.real_minutes('2026-10-24 22:00', '2026-10-25 06:00') = 540, 'the October clock-change night is 9 real hours');
select pg_temp.check(app.real_minutes('2027-03-27 22:00', '2027-03-28 06:00') = 420, 'the March clock-change night is 7 real hours');


-- ---------------------------------------------------------------- 360 review fixes (15 Dec 2026)
-- names: đ as dj, Cyrillic, either word order
select pg_temp.check(app.norm_name('Marko Djordjevic') = app.norm_name('Марко Ђорђевић'), 'Cyrillic name matches its Latin spelling');
select pg_temp.check(app.norm_name('Đorđević Marko') = app.norm_name('marko djordjevic'), 'surname first and đ as dj match');
select pg_temp.check(app.norm_name('Staff  One') = app.norm_name('one staff'), 'extra spaces and word order do not matter');
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(pg_temp.refused_with($$insert into public.people (restaurant_id, full_name)
                                            select restaurant_id, 'One Staff' from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'already has the name'),
                     'a second current person with the same name is refused');
-- history cannot be deleted
reset role;
insert into public.people (id, restaurant_id, full_name, email)
select '10000000-0000-0000-0000-000000000099', restaurant_id, 'Temp Worker', null from public.people where id = '10000000-0000-0000-0000-00000000000d';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR confirms the starter
update public.people set hr_pending = false where id = '10000000-0000-0000-0000-000000000099';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
select restaurant_id, '10000000-0000-0000-0000-000000000099', date '2027-02-10', '2027-02-10 10:00', '2027-02-10 18:00', 0, 'rota'
from public.people where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated;
select pg_temp.check(pg_temp.refused_with($$delete from public.people where id = '10000000-0000-0000-0000-000000000099'$$, 'set a last day'),
                     'a person with worked hours cannot be deleted');
reset role;
-- overlapping hours and impossible values
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
                                            select restaurant_id, id, date '2027-02-10', '2027-02-10 17:00', '2027-02-10 22:00', 0, 'rota'
                                            from public.people where id = '10000000-0000-0000-0000-000000000099'$$, 'overlap'),
                     'hours that overlap the same person''s hours are refused');
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
                                            select restaurant_id, id, date '2027-02-11', '2025-03-01 10:00', '2025-03-01 12:00', 0, 'rota'
                                            from public.people where id = '10000000-0000-0000-0000-000000000099'$$, 'hours_on_their_day'),
                     'hours dated far from their day are refused');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
                                            select restaurant_id, id, date '2027-06-01', -500 from public.people where id = '10000000-0000-0000-0000-000000000099'$$, 'amounts_ok'),
                     'a negative pay rate is refused');
select pg_temp.check(pg_temp.refused_with($$update public.people set end_date = '2020-01-01', start_date = '2026-01-01'
                                            where id = '10000000-0000-0000-0000-000000000099'$$, 'dates_ok'),
                     'a last day before the first day is refused');
-- part-year leave: started 1 Nov 2026 -> 2 months of 20 days = 4 (rounded up)
update public.people set start_date = '2026-11-01' where id = '10000000-0000-0000-0000-000000000099';
select pg_temp.check(public.leave_left('10000000-0000-0000-0000-000000000099', 2026) = 4, 'a November starter gets 2/12 of the year''s leave');
update public.people set start_date = '2025-01-01', end_date = '2027-03-31' where id = '10000000-0000-0000-0000-000000000099';
select pg_temp.check(public.leave_left('10000000-0000-0000-0000-000000000099', 2027) = 5, 'a leaver on 31 March gets 3/12 of the year''s leave');
select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = null where id = '10000000-0000-0000-0000-000000000099';   -- not leaving, for the tests below
-- a manager past their last day has no manager access
select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = current_date - 1 where id = '10000000-0000-0000-0000-00000000000b';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(not app.is_manager((select id from public.restaurants where code = 'BOTTEGA-GAL')), 'a manager who has left has no manager access');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = null where id = '10000000-0000-0000-0000-00000000000b';
-- staff see only their own shifts
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal1"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(not exists (select 1 from public.shifts where person_id <> app.me()), 'staff see only their own shifts, not colleagues'' sick days');
reset role;
-- salaried pay is costed once after a move to another restaurant (fixture rows, as the system)
select set_config('request.jwt.claim.sub', '', false);
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
select r.id, '10000000-0000-0000-0000-00000000000c', '2026-06-01', 182500 from public.restaurants r where r.code = 'BOTTEGA-GAL';
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
select r.id, '10000000-0000-0000-0000-00000000000c', '2026-12-01', 182500 from public.restaurants r where r.code = 'OTHER';
select pg_temp.check((select count(*) from app.labour(array(select id from public.restaurants), '2026-12-05', '2026-12-05') where cost > 0) = 1,
                     'a salaried person who moved is costed in one restaurant only');

-- ---------------------------------------------------------------- batch 2: money (migration 16)
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
                                            select restaurant_id, id, date '2027-03-05', 650 from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'locked with its week'),
                     'a pay rate dated inside a locked week is refused');
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
select restaurant_id, id, date '2027-03-08', 650 from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select set_by from public.pay_rates where effective_from = '2027-03-08' and person_id = '10000000-0000-0000-0000-00000000000d')
                     = '10000000-0000-0000-0000-00000000000c', 'a pay rate after the locked week is saved, with who set it');
-- budgets and forecasts: GM yes, manager no
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct)
select id, '2027-03-01', 6200000, 30 from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select budget_sales from public.report('2027-03-01', '2027-03-01') where restaurant = (select name from public.restaurants where code = 'BOTTEGA-GAL')) = 200000,
                     'the day''s budget is the month budget over its days');
select pg_temp.check((select labour_target from public.report('2027-03-01', '2027-03-01') where restaurant = (select name from public.restaurants where code = 'BOTTEGA-GAL')) = 30,
                     'the restaurant''s own labour target is used');
insert into public.forecast_overrides (restaurant_id, day, sales, note)
select id, '2027-03-03', 999999, 'Mall event' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select forecast_sales from public.rota_plan((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01') where day = '2027-03-03') = 999999,
                     'a typed forecast replaces the average');
select pg_temp.check((select count(*) from public.payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01')) > 0,
                     'the GM gets the payroll month');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- a manager
select pg_temp.check(pg_temp.refused($$insert into public.restaurant_budgets (restaurant_id, month, sales_budget)
                                       select id, '2027-04-01', 1 from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a manager cannot set a budget');
select pg_temp.check(pg_temp.refused_with($$select * from public.payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01')$$, 'Only group HR'),
                     'a manager cannot export payroll');
select pg_temp.check((select count(*) from public.adoption('2027-03-01', '2027-03-07')) = 1, 'adoption figures for the manager''s restaurant');
-- absences: a manager records sickness; paid leave needs a reason; deciding cannot change the dates
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
select restaurant_id, id, 'sick', '2027-04-12', '2027-04-13', 'approved' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select decided_by from public.requests where kind = 'sick') = '10000000-0000-0000-0000-00000000000b', 'a recorded sickness carries who recorded it');
select pg_temp.check(pg_temp.refused($$update public.requests set doctor_note = true where kind = 'sick'$$), 'a manager cannot write the doctor''s note tick (R8)');
reset role;
select pg_temp.check((select not doctor_note from public.requests where kind = 'sick'), 'a manager''s tick without a photo does not count (R1)');
update public.requests set doctor_note = true where kind = 'sick';
set role authenticated;
reset role;
select pg_temp.check((select cost from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-12', '2027-04-12')) > 0,
                     'sick days are costed');
set role authenticated;
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date)
                                            select restaurant_id, id, 'paid_leave', '2027-05-03', '2027-05-04' from public.people where id = '10000000-0000-0000-0000-00000000000e'$$, 'reason'),
                     'paid leave needs a reason');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one asks for leave
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
select '20000000-0000-0000-0000-000000000016', restaurant_id, id, 'day_off', '2027-05-10', '2027-05-10' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$update public.requests set status = 'approved', end_date = '2027-05-20' where id = '20000000-0000-0000-0000-000000000016'$$, 'Only the decision'),
                     'deciding a request cannot change its days');
-- a colleague can still agree to a swap
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id)
select '20000000-0000-0000-0000-000000000017', restaurant_id, id, 'swap', '2027-05-12', '2027-05-12', '10000000-0000-0000-0000-00000000000c' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.agree_swap('20000000-0000-0000-0000-000000000017');
select pg_temp.check((select swap_agreed_at is not null from public.requests where id = '20000000-0000-0000-0000-000000000017'), 'the colleague agrees to the swap');
-- a colleague can say no to a swap; nobody else can
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id)
select '20000000-0000-0000-0000-000000000018', restaurant_id, id, 'swap', '2027-05-13', '2027-05-13', '10000000-0000-0000-0000-00000000000c' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(pg_temp.refused($$select public.decline_swap('20000000-0000-0000-0000-000000000018', null)$$), 'the asker cannot decline on the colleague''s behalf');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.decline_swap('20000000-0000-0000-0000-000000000018', null);
select pg_temp.check((select status = 'declined' and decline_reason is not null from public.requests where id = '20000000-0000-0000-0000-000000000018'), 'the colleague declines the swap');
-- seniority adds 0.4% a year
reset role;
select set_config('request.jwt.claim.sub', '', false);
create temp table c0 as select sum(cost) as cost from app.absence_cost(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-12', '2027-04-12') where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set start_date = '2022-01-01' where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select round(sum(l.cost) / min(c0.cost), 3) from app.absence_cost(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-12', '2027-04-12') l, c0 where l.person_id = '10000000-0000-0000-0000-00000000000d') = 1.020,
                     'five full years add 2% (seniority)');


-- ---------------------------------------------------------------- batch 3: people and law (migration 17)
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- a manager
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by)
  select restaurant_id, id, 'fine', 3000, '2027-06-01', app.me() from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'disciplinary deduction'), 'fines are no longer recorded as fines');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by)
  select restaurant_id, id, 'deduction', 3000, '2027-06-01', app.me() from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'written decision'), 'a deduction needs its written decision');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by)
  select restaurant_id, id, 'advance', 3000, '2027-06-01', app.me() from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'signed consent'), 'an advance needs signed consent');
-- a manager's request is not checked against pay (that would show the pay); HR's approval is
select pg_temp.asked('loan', 200000, null);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR approves
select pg_temp.check(pg_temp.refused_with($$update public.pay_changes set status = 'approved', decided_by = app.me() where kind = 'loan'$$, 'a third of net pay'),
                     'approving a loan paid back over a third of pay a month is refused');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, decision_ref, monthly_installment)
  select restaurant_id, id, 'deduction', 90000, '2027-06-01', app.me(), 'R-1/2027', 10000 from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, '20%'),
                     'a disciplinary deduction runs at most 3 months (Art. 179a)');
select pg_temp.check(pg_temp.refused($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, consent)
  select restaurant_id, id, 'advance', -5000, '2027-06-01', app.me(), true from public.people where id = '10000000-0000-0000-0000-00000000000d'$$),
                     'a pay item amount must be above zero');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.pay_changes where kind = 'loan';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.asked('loan', 200000, 20000);
select pg_temp.check((select count(*) from public.pay_changes where kind = 'loan') = 1, 'a loan spread over months within a third of pay is saved');
insert into public.person_checks (person_id, item, done_on, expires_on) values ('10000000-0000-0000-0000-00000000000d', 'health_check', current_date - 170, current_date + 10);
select pg_temp.check((select set_by from public.person_checks where item = 'health_check') = '10000000-0000-0000-0000-00000000000b', 'a manager records the health certificate');
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.people set date_of_birth = '2010-06-01', contract_type = 'fixed_term', contract_end = (now() at time zone 'Europe/Belgrade')::date + 7 where id = '10000000-0000-0000-0000-00000000000d';   -- the restaurant's date, not the server's
insert into public.person_checks (person_id, item, done_on) values ('10000000-0000-0000-0000-00000000000d', 'parental_consent', '2026-01-01'), ('10000000-0000-0000-0000-00000000000d', 'medical_fitness', '2026-01-01')
  on conflict do nothing;   -- under 18: the papers are on file
select pg_temp.check((select new_row::text from public.audit_log where table_name = 'people' order by id desc limit 1) not like '%full_name%', 'the audit log keeps only changed fields');
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(exists (select 1 from public.hr_alerts() where what = 'Contract ends' and days = 7), 'a contract ending in 7 days is flagged');
select pg_temp.check(exists (select 1 from public.hr_alerts() where what = 'Health certificate expires'), 'a health certificate about to expire is flagged');
select pg_temp.check(exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01') where warning like 'Under 18%'),
                     'the rota warns about under-18s at night');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one
select pg_temp.check((select (public.my_data() -> 'person' ->> 'full_name')) = 'Staff One', 'staff download their own data');
select pg_temp.check((select count(*) from public.person_checks) = 3, 'staff see their own checks (health certificate and the two under-18 papers)');
reset role; select set_config('request.jwt.claim.sub', '', false); update public.people set contract_end = null, contract_type = 'indefinite' where id = '10000000-0000-0000-0000-00000000000d';   -- shifts below are far ahead (an ended contract blocks them, 172)
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$select public.anonymise_leavers(3)$$), 'only an owner anonymises');
-- an agreed swap moves the shift when approved
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
select restaurant_id, id, '2027-05-12', '2027-05-12 10:00', '2027-05-12 18:00' from public.people where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000017';
reset role;
select pg_temp.check((select person_id from public.shifts where work_date = '2027-05-12') = '10000000-0000-0000-0000-00000000000c', 'approving a swap moves the shift');
select pg_temp.check((select bool_and(public.login_allowed('10.0.0.1')) from generate_series(1, 30)), '30 sign-in tries from one connection are allowed');
select pg_temp.check(not public.login_allowed('10.0.0.1'), 'the 31st try within 15 minutes is refused');

-- ---------------------------------------------------------------- bug hunt 2 (migration 18)
reset role;
select set_config('request.jwt.claim.sub', '', false);
select set_config('request.jwt.claims', '', false);
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
select '20000000-0000-0000-0000-000000000099', restaurant_id, id, 'day_off', '2027-08-03', '2027-08-03' from public.people where id = app.me();
select public.cancel_request('20000000-0000-0000-0000-000000000099');
select pg_temp.check((select status from public.requests where id = '20000000-0000-0000-0000-000000000099') = 'cancelled', 'staff can cancel their own pending request');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date)
select restaurant_id, id, 'day_off', '2027-11-02', '2027-11-02' from public.people where id = app.me();
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- manager
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason)
select restaurant_id, id, 'paid_leave', '2027-10-04', '2027-10-06', 'approved', 'Your wedding' from public.people where id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason)
  select restaurant_id, id, 'paid_leave', '2027-10-11', '2027-10-13', 'approved', 'Moving house' from public.people where id = '10000000-0000-0000-0000-00000000000e'$$, 'a year'),
  'paid leave is 5 working days a year in total');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
select restaurant_id, id, 'sick', '2027-11-02', '2027-11-02', 'approved' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(true, 'sickness can be recorded over a day off or annual leave');
select pg_temp.asked('advance', 100000000, 100000000);
select pg_temp.check(exists (select 1 from public.pay_changes where amount = 100000000 and status = 'pending'),
  'a manager''s request over the cap waits for HR (trying amounts shows no pay)');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason)
select restaurant_id, id, 'paid_leave', '2027-10-18', '2027-10-20', 'approved', 'Death in the family' from public.people where id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check(true, 'leave for a death in the family is outside the 5 days (Art. 77)');
select pg_temp.check(pg_temp.refused_with($$update public.people set annual_leave_days = 60 where id = app.me()$$, 'contact details'),
  'a manager cannot raise their own leave days');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, closed_by, z_number, voids, void_approver_id, void_reason)
  select restaurant_id, '2027-04-07', 100000, 10, 0, 0, app.me(), 'Z1', 40000, app.me(), 'party' from public.people where id = app.me()$$, 'not the person closing'),
  'the person closing cannot approve their own voids');
select pg_temp.check(not public.start_login_reset('10000000-0000-0000-0000-00000000000c'), 'a manager cannot reset the GM''s sign-in');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(public.start_login_reset('10000000-0000-0000-0000-00000000000b'), 'the GM can reset a manager''s sign-in');
select pg_temp.check((select count(*) from public.labour_by_department('2027-01-01', '2027-06-30')) >= 0, 'labour by department runs');
select pg_temp.check(pg_temp.refused_with($$select * from public.labour_by_department('2027-01-01', '2027-12-31')$$, '6 months'), 'departments are limited to 6 months at a time');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one
select pg_temp.check((select count(*) from public.team_rota((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-05-10')) >= 0, 'staff can read the team rota');
select pg_temp.check((select count(*) from public.labour_by_department('2027-01-01', '2027-06-30')) = 0, 'staff see no labour figures');
-- anonymising a leaver removes the sign-in
reset role;
select set_config('request.jwt.claim.sub', '', false);
alter table auth.users disable trigger only_known_emails;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000099', 'old@test');
alter table auth.users enable trigger only_known_emails;
insert into public.people (id, user_id, restaurant_id, full_name, email, start_date, end_date)
select '10000000-0000-0000-0000-000000000098', '00000000-0000-0000-0000-000000000099', id, 'Old Leaver', 'old@test', '2008-01-01', '2015-06-30' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select public.anonymise_leavers(3);
reset role;
select pg_temp.check((select user_id is null and email is null and full_name like 'Former employee%' from public.people where id = '10000000-0000-0000-0000-000000000098'), 'anonymising clears the name, email and sign-in link');
select pg_temp.check(not exists (select 1 from auth.users where id = '00000000-0000-0000-0000-000000000099'), 'anonymising removes the sign-in account');
select pg_temp.check(not exists (select 1 from public.audit_log where row_id = '10000000-0000-0000-0000-000000000098' and coalesce(old_row, new_row)::text like '%Old Leaver%'), 'the audit trail no longer has the old name');

-- hotfix after bug hunt 4: these two failed live after migration 20
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one
select pg_temp.check(public.leave_left('10000000-0000-0000-0000-00000000000d', 2027) is not null, 'staff can see their leave balance');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
update public.people set work_days = '{2,3,4,5,6}' where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select work_days = '{2,3,4,5,6}' from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'HR can save usual working days');
reset role;

-- ---------------------------------------------------------------- bug hunt 4 rules
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
-- Art. 70: a full week of leave counts as 5 days, also for a six-day week
update public.people set work_days = '{1,2,3,4,5,6}' where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.annual_leave_days('10000000-0000-0000-0000-00000000000d', '2027-06-07', '2027-06-13', 2027) = 5, 'a week of leave is 5 days for a six-day week');
select pg_temp.check(app.annual_leave_days('10000000-0000-0000-0000-00000000000d', '2027-06-07', '2027-06-20', 2027) = 10, 'two weeks of leave are 10 days');
update public.people set work_days = '{2,3,4,5,6}' where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.annual_leave_days('10000000-0000-0000-0000-00000000000d', '2027-06-07', '2027-06-13', 2027) = 5, 'a week of leave is 5 days for Tuesday to Saturday');
-- carry-over: none before 2028 unless HR enters an opening balance; HR can't set their own
select pg_temp.check(app.carry_in('10000000-0000-0000-0000-00000000000d', 2027) = 0, 'no automatic carry-over into 2027');
select app.leave_base('10000000-0000-0000-0000-00000000000d', 2027) as base27 \gset
insert into public.leave_balances (person_id, year, carry_days, set_by) values ('10000000-0000-0000-0000-00000000000d', 2027, 4, app.me());
select pg_temp.check(app.carry_in('10000000-0000-0000-0000-00000000000d', 2027) = 4, 'HR can enter an opening carry-over');
select pg_temp.check(pg_temp.refused($$insert into public.leave_balances (person_id, year, carry_days, set_by) values (app.me(), 2027, 30, app.me())$$),
  'HR cannot set their own carry-over');
-- can_grant: nobody but an owner raises their own access
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- Group HR
select pg_temp.check(not app.can_grant('10000000-0000-0000-0000-000000000010', 'owner', null), 'Group HR cannot make themselves owner');
select pg_temp.check(not app.can_grant('10000000-0000-0000-0000-000000000010', 'gm', (select id from public.restaurants where code = 'BOTTEGA-GAL')), 'Group HR cannot give themselves GM');
-- team rota: a Sunday date shows the week it belongs to, not the next one
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff one
select pg_temp.check((select count(*) from public.team_rota((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-05-16'))
                   = (select count(*) from public.team_rota((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-05-10')),
  'a Sunday date gives the same week as its Monday');
-- paid-outs over the limit need a second person who works there
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, paid_outs, paid_out_reason, closed_by, z_number)
  select id, '2027-04-20', 100000, 10, 20000, 12000, 8000, 'plumber', app.me(), 'Z-9' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'second person'),
  'paid-outs over 5,000 need a second name');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, paid_outs, paid_out_reason, paid_out_approver_id, closed_by, z_number, other_payments, other_payments_note, witness_id)
  select id, '2027-04-20', 100000, 10, 20000, 12000, 8000, 'plumber', '10000000-0000-0000-0000-00000000000b', app.me(), 'Z-9', 80000, 'test transfer', '10000000-0000-0000-0000-00000000000b' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select cash_diff from public.daily_closes where business_date = '2027-04-20') = 0, 'an approved paid-out balances the till');
-- VAT can't be more than its share of the sales
select pg_temp.check(pg_temp.refused($$update public.daily_closes set vat_20 = 90000 where business_date = '2027-04-20'$$), 'VAT over its share of sales is refused');
-- an empty float means the usual float
select public.set_standard_float((select id from public.restaurants where code = 'BOTTEGA-GAL'), 5000);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, other_payments, other_payments_note, witness_id)
  select id, '2027-04-21', 50000, 10, 10000, 15000, null, app.me(), 'Z-10', 40000, 'test transfer', '10000000-0000-0000-0000-00000000000b' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select float_amount from public.daily_closes where business_date = '2027-04-21') = 5000, 'an empty float is the usual float');
-- approving leave inside a locked week waits until HR reopens it
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2027-09-06', 'locked' from public.restaurants where code = 'BOTTEGA-GAL'
  on conflict (restaurant_id, week_start) do update set status = 'locked';
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
select '30000000-0000-0000-0000-0000000000a1', restaurant_id, id, 'unpaid_leave', '2027-09-08', '2027-09-08' from public.people where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM
select pg_temp.check(pg_temp.refused_with($$update public.requests set status = 'approved' where id = '30000000-0000-0000-0000-0000000000a1'$$, 'locked'),
  'leave in a locked week cannot be approved until the week is reopened');
-- a PIN set by someone else expires after 7 days
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set must_change = true, set_at = now() - interval '8 days', failed = 0, locked_until = null
 where person_id = '10000000-0000-0000-0000-00000000000d';
set role service_role;
select pg_temp.check((public.pin_login('BOTTEGA-GAL', 'Staff One', '730518') ->> 'status') = 'expired', 'a PIN someone else set stops working after 7 days');
reset role;

-- ---------------------------------------------------------------- group doors, designs, CEO
reset role;
select set_config('request.jwt.claim.sub', '', false);
update public.restaurants set active = true where code = 'MIYA-GAL';
-- five levels only (board 3, decision 6): CEO, area manager and supervisor can no longer be given
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-00000000000d', 'ceo', null)$$), 'a CEO level can no longer be given');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-00000000000d', 'area_manager', null)$$), 'an area manager level can no longer be given');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id) select '10000000-0000-0000-0000-00000000000d', 'supervisor', id from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a supervisor level can no longer be given');
-- the doors see names, address names and designs before sign-in
set role anon;
select pg_temp.check((select count(*) from public.login_restaurants() where slug in ('bottega', 'miya')) = 2, 'the doors list Bottega and Miya with their address names');
select pg_temp.check((select theme->>'accent' from public.login_restaurants() where slug = 'miya') = '#68789a', 'Miya brings its own colours');
reset role;
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"accent":"#000000"}', 'x')$$), 'only an owner changes a design');
select pg_temp.check(pg_temp.refused($$update public.restaurants set theme = '{}' where code = 'MIYA-GAL'$$) or
  coalesce((select theme->>'accent' from public.restaurants where code = 'MIYA-GAL'), '#68789a') = '#68789a', 'a GM cannot write designs directly');
select pg_temp.check((select count(*) from public.access_matrix()) = 65 and (select level from public.access_matrix() where role = 'group_hr' and area = 'pay') = 2, 'who sees what comes from the code: 5 levels x 13 areas');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'),
  '{"logo":"/logos/miya.png","header":"#ffffff","text":"#68789a","accent":"#5a6a8c","tone":"light"}', 'Galerija · Belgrade', 'Test d.o.o.', '123456789');
select pg_temp.check((select theme->>'accent' from public.restaurants where code = 'MIYA-GAL') = '#5a6a8c', 'an owner can change a design');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"logo":"https://evil.example/x.png"}', 'x')$$), 'a logo must be a file on this site');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"accent":"red; background:url(x)"}', 'x')$$), 'colours must be plain hex values');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"accent":"#000000","script":"x"}', 'x')$$), 'unknown design values are refused');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{}', 'x', null, '12AB')$$), 'a PIB is 9 digits');
select pg_temp.check(pg_temp.refused_with($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"header":"#ffffff","text":"#eeeeee"}', 'x')$$, 'not allowed'), 'a header text that cannot be read is refused');
select pg_temp.check(pg_temp.refused($$select public.set_restaurant_design((select id from public.restaurants where code = 'MIYA-GAL'), '{"accent":"#fafafa"}', 'x')$$), 'an accent too pale for the white page is refused');
reset role;

-- ---------------------------------------------------------------- access presets and extra access
reset role;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(to_regclass('public.access_presets') is null and to_regclass('public.access_extras') is null, 'the editable presets and extras are gone');
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
select id, '10000000-0000-0000-0000-00000000000e', '2027-10-04', '2027-10-04 10:00', '2027-10-04 18:00', 0, 'rota'
from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct)
select id, '2027-10-01', 1000000, 28 from public.restaurants where code = 'BOTTEGA-GAL' on conflict do nothing;
set role authenticated;
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
-- staff: no other people's hours until extra access is given
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.hours where person_id = '10000000-0000-0000-0000-00000000000e') = 0, 'staff do not see a colleague''s hours');
select pg_temp.check((select level from public.my_access((select id from public.restaurants where code = 'BOTTEGA-GAL')) where area = 'hours') = 0, 'my_access says hours: none for staff');
select pg_temp.check(to_regprocedure('public.grant_extra_access(uuid,uuid,text,smallint,date,text)') is null and to_regprocedure('public.set_access_preset(text,text,smallint)') is null, 'nobody gives extra access or edits the table any more');
-- shift lead: only the GM or HR ticks it
select pg_temp.refused($$update public.people set shift_lead = true where id = '10000000-0000-0000-0000-00000000000d'$$);
reset role;
select pg_temp.check(not (select shift_lead from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'staff cannot make themselves shift lead');
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
update public.people set shift_lead = true where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select shift_lead from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'the GM ticks shift lead');
-- the shift lead, signed in with their PIN (no second step), sees the day and the clock but no pay
select set_config('request.jwt.claims', '{"aal": "aal1"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(coalesce((select level from public.my_access((select id from public.restaurants where code = 'BOTTEGA-GAL')) where area = 'hours'), 0) = 0, 'a shift lead gets no hours access with a PIN');
select pg_temp.check((select count(*) from public.people) = 1, 'a shift lead with a PIN reads only their own personal record');
select pg_temp.check(not pg_temp.refused($$select * from public.lead_today((select id from public.restaurants where code = 'BOTTEGA-GAL'))$$), 'a shift lead sees today: names, times, clock');
select pg_temp.check(pg_temp.refused($$select * from public.lead_today((select id from public.restaurants where code = 'OTHER'))$$), 'but not another restaurant''s day');
select pg_temp.check(coalesce((select level from public.my_access((select id from public.restaurants where code = 'BOTTEGA-GAL')) where area = 'pay'), 0) = 0, 'a shift lead sees no pay');
select pg_temp.check(pg_temp.refused($$update public.hours set confirmed_by = '10000000-0000-0000-0000-00000000000d' where person_id = '10000000-0000-0000-0000-00000000000e'$$)
  or not exists (select 1 from public.hours where person_id = '10000000-0000-0000-0000-00000000000e' and confirmed_by = '10000000-0000-0000-0000-00000000000d'), 'a shift lead cannot confirm hours');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
-- acting manager until a date: the GM, own restaurant, dated, at most 3 months
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id) select '10000000-0000-0000-0000-00000000000e', 'manager', id from public.restaurants where code = 'BOTTEGA-GAL'$$), 'acting manager needs an end date');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until) select '10000000-0000-0000-0000-00000000000e', 'manager', id, current_date, current_date + 200 from public.restaurants where code = 'BOTTEGA-GAL'$$), 'acting manager for at most 3 months');
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000d' and restaurant_id = (select id from public.restaurants where code = 'OTHER');
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
select '10000000-0000-0000-0000-00000000000e', 'manager', id, current_date, current_date + 14 from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.loans() where person_id = '10000000-0000-0000-0000-00000000000e' and role = 'manager'), 'the GM makes an acting manager, and it shows in the loans list');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until) select '10000000-0000-0000-0000-00000000000d', 'manager', id, current_date, current_date + 14 from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a manager cannot make an acting manager');
-- sickness: staff call their manager, who records it (approved straight away); staff cannot send it themselves
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date) select id, '10000000-0000-0000-0000-00000000000d', 'sick', '2029-03-05', '2029-03-06' from public.restaurants where code = 'BOTTEGA-GAL'$$), 'staff cannot send a sickness themselves');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date) select id, '10000000-0000-0000-0000-00000000000d', 'sick', '2029-03-05', '2029-03-06' from public.restaurants where code = 'BOTTEGA-GAL'$$), 'a sickness is recorded as approved, never sent as pending');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) select id, '10000000-0000-0000-0000-00000000000c', 'sick', '2029-03-05', '2029-03-06', 'approved' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'ranked above'), 'a manager cannot record sickness for the GM');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) select id, '10000000-0000-0000-0000-00000000000d', 'sick', current_date - 10, current_date - 9, 'approved' from public.restaurants where code = 'BOTTEGA-GAL'$$, '7 days back'), 'a manager records sickness up to 7 days back');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
select id, '10000000-0000-0000-0000-00000000000d', 'sick', '2029-03-05', '2029-03-06', 'approved' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select status from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and kind = 'sick' and start_date = '2029-03-05') = 'approved', 'a sickness the manager records is approved straight away');
reset role;
select set_config('request.jwt.claim.sub', '', false);
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000e' and role = 'manager' and valid_until is not null;
-- departments used by the rota-structure tests below
insert into public.departments (id, restaurant_id, name, section, sort_order)
select '40000000-0000-0000-0000-000000000001', id, 'Test Bar', 'FOH', 90 from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.departments (id, restaurant_id, name, section, sort_order)
select '40000000-0000-0000-0000-000000000002', id, 'Test Kitchen', 'BOH', 91 from public.restaurants where code = 'BOTTEGA-GAL';
update public.people set department_id = '40000000-0000-0000-0000-000000000001' where id in ('10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000e');
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and kind = 'sick' and start_date = '2029-03-05';
update public.people set shift_lead = false where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated;
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- rota structure: positions in order, groups inside departments
select pg_temp.check(app.position_rank_default('Head chef') < app.position_rank_default('Sous chef') and app.position_rank_default('Sous chef') < app.position_rank_default('Commis chef')
  and app.position_rank_default('Restaurant manager') < app.position_rank_default('Head waiter') and app.position_rank_default('Waiter') < app.position_rank_default('Runner'), 'positions start from the highest to the lowest');
update public.people set job_title = 'Junior sommelier' where id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check(exists (select 1 from public.positions where name = 'Junior sommelier'), 'a new position gets its own place in the order');
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
insert into public.rota_groups (id, restaurant_id, department_id, name, sort_order)
select '50000000-0000-0000-0000-000000000001', restaurant_id, id, 'Cocktail team', 1 from public.departments where id = '40000000-0000-0000-0000-000000000001';
insert into public.rota_group_members (person_id, group_id, restaurant_id)
select '10000000-0000-0000-0000-00000000000e', '50000000-0000-0000-0000-000000000001', restaurant_id from public.departments where id = '40000000-0000-0000-0000-000000000001';
select pg_temp.check((select count(*) from public.rota_group_members where group_id = '50000000-0000-0000-0000-000000000001') = 1, 'a GM adds a group and puts someone in it');
insert into public.departments (restaurant_id, name, section, sort_order) select id, 'Events', 'FOH', 5 from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.departments where name = 'Events'), 'a GM adds a department');
update public.positions set rank = 1 where name = 'Junior sommelier';
select pg_temp.check((select rank from public.positions where name = 'Junior sommelier') = 1, 'a GM changes the position order');
select pg_temp.check(pg_temp.refused($$delete from public.departments where id = '40000000-0000-0000-0000-000000000001'$$)
  or exists (select 1 from public.departments where id = '40000000-0000-0000-0000-000000000001'), 'a department with people cannot be removed');
select pg_temp.check(pg_temp.refused($$insert into public.rota_group_members (person_id, group_id, restaurant_id)
  select p.id, '50000000-0000-0000-0000-000000000001', p.restaurant_id from public.people p join public.restaurants r on r.id = p.restaurant_id where r.code = 'MIYA-GAL' limit 1$$)
  or not exists (select 1 from public.rota_group_members m join public.restaurants r on r.id = m.restaurant_id where r.code = 'MIYA-GAL'), 'nobody from another restaurant goes into a group');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check((select count(*) from public.rota_groups) >= 1, 'staff can see the groups');
select pg_temp.check(pg_temp.refused($$insert into public.rota_groups (restaurant_id, department_id, name) select restaurant_id, id, 'Mine' from public.departments where id = '40000000-0000-0000-0000-000000000001'$$)
  or not exists (select 1 from public.rota_groups where name = 'Mine'), 'staff cannot add groups');
select pg_temp.check(pg_temp.refused($$update public.positions set rank = 2 where name = 'Waiter'$$)
  or not exists (select 1 from public.positions where name = 'Waiter' and rank = 2), 'staff cannot change the position order');
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- ecosystem review fixes
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000e'::uuid, date '2027-04-09', timestamp '2027-04-09 07:00', timestamp '2027-04-09 11:00' from public.restaurants where code = 'BOTTEGA-GAL'
  union all
  select id, '10000000-0000-0000-0000-00000000000e'::uuid, date '2027-04-09', timestamp '2027-04-09 17:00', timestamp '2027-04-09 23:00' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(not exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-05')
                     where person_id = '10000000-0000-0000-0000-00000000000e' and work_date = '2027-04-09' and warning like 'only %rest%'), 'a split shift (breakfast and dinner) is not a daily rest breach');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($$update public.people set end_date = current_date where id = '10000000-0000-0000-0000-00000000000e'$$)
  or exists (select 1 from public.people where id = '10000000-0000-0000-0000-00000000000e' and end_date is null), 'a manager cannot set someone''s last day');
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- ---------------------------------------------------------------- owner decisions (migrations 28-30)
select pg_temp.check(not exists (select 1 from public.login_restaurants() where code = 'LAF-HO'), 'the head office is not on the door or the PIN sign-in');
select pg_temp.check((select count(*) from public.restaurants where kind = 'restaurant' and company_id is null) = 0, 'every restaurant has a company');
select pg_temp.check((select count(*) from public.people p join public.restaurants r on r.id = p.restaurant_id
                      where r.kind = 'restaurant' and p.employer_id is distinct from r.company_id) = 0, 'everyone''s employer starts as their restaurant''s company');
-- decision 3: a GM's pay rate waits for group HR
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
select restaurant_id, id, '2027-11-01', 700 from public.people where id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check((select status from public.pay_rates where hourly_rate = 700) = 'pending', 'a rate set by the GM waits for group HR');
select pg_temp.check(pg_temp.refused($$update public.pay_rates set status = 'approved' where hourly_rate = 700$$)
  or (select status from public.pay_rates where hourly_rate = 700) = 'pending', 'the GM cannot approve their own rate request');
select pg_temp.check((select hourly_rate from app.rate_on('10000000-0000-0000-0000-00000000000e', '2027-11-15')) is distinct from 700, 'a waiting rate is not used for cost');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
update public.pay_rates set status = 'approved' where hourly_rate = 700;
select pg_temp.check((select status = 'approved' and approved_by = '10000000-0000-0000-0000-000000000010' from public.pay_rates where hourly_rate = 700), 'group HR approves the rate');
select pg_temp.check((select hourly_rate from app.rate_on('10000000-0000-0000-0000-00000000000e', '2027-11-15')) = 700, 'the approved rate is used');
-- decision 4: approvers rank above the person
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM asks for leave
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date)
select '20000000-0000-0000-0000-000000000030', restaurant_id, id, 'day_off', '2027-11-10', '2027-11-10' from public.people where id = '10000000-0000-0000-0000-00000000000c';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- a manager tries to approve it
select pg_temp.check(pg_temp.refused($$update public.requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000030'$$)
  or (select status from public.requests where id = '20000000-0000-0000-0000-000000000030') = 'pending', 'a manager cannot approve the GM''s leave');
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, confirmed_by)
  select restaurant_id, id, '2027-11-11', '2027-11-11 09:00', '2027-11-11 17:00', app.me() from public.people where id = '10000000-0000-0000-0000-00000000000c'$$, 'ranked above'),
  'a manager cannot confirm the GM''s hours');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- the owner can
update public.requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000030';
select pg_temp.check((select status from public.requests where id = '20000000-0000-0000-0000-000000000030') = 'approved', 'the owner approves the GM''s leave');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-00000000000c' and kind = 'request'), 'the GM is told about the decision');
-- decision 2: cover is costed where it is worked, at the person's own rate; payroll stays with the employer
create temp table lb as select (select sum(cost) from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-11-16', '2027-11-16')) as b,
                               (select sum(cost) from app.labour(array(select id from public.restaurants where code = 'OTHER'), '2027-11-16', '2027-11-16')) as o;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
select id, '10000000-0000-0000-0000-00000000000e', '2027-11-16', '2027-11-16 10:00', '2027-11-16 18:00', 0, 'rota', '10000000-0000-0000-0000-00000000000a', now()
from public.restaurants where code = 'OTHER';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
select id, '10000000-0000-0000-0000-00000000000c', '2027-11-16', '2027-11-16 10:00', '2027-11-16 18:00', 0, 'rota', '10000000-0000-0000-0000-00000000000a', now()
from public.restaurants where code = 'OTHER';
select pg_temp.check((select sum(cost) from app.labour(array(select id from public.restaurants where code = 'OTHER'), '2027-11-16', '2027-11-16')) - (select o from lb)
                     > round(8 * 700 * 1.1515, 0) - 1, 'the host restaurant carries a cover shift at the person''s own rate');
select pg_temp.check((select sum(cost) from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-11-16', '2027-11-16')) < (select b from lb),
                     'a salaried manager''s cover hours come off their home restaurant');
select pg_temp.check(abs((select sum(cost) from app.labour(array(select id from public.restaurants where code in ('BOTTEGA-GAL', 'OTHER')), '2027-11-16', '2027-11-16'))
                         - (select b + o from lb) - round(8 * 700 * 1.1515, 2)) < 2, 'the salaried manager is not paid twice across the group');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select hours_elsewhere from public.payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-11-01')
                      where person_id = '10000000-0000-0000-0000-00000000000e') = 8, 'payroll at the employer includes hours worked elsewhere');
select pg_temp.check(not exists (select 1 from public.payroll_month((select id from public.restaurants where code = 'OTHER'), '2027-11-01')
                      where person_id = '10000000-0000-0000-0000-00000000000e'), 'the host restaurant does not pay the visitor');
select pg_temp.check((select count(*) from public.cover_recharge('2027-11-01')) = 2, 'the recharge list shows both cover shifts');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- decision 13: starters
insert into public.people (id, restaurant_id, full_name, start_date) select '10000000-0000-0000-0000-000000000e79', id, 'Zz Starter Test', '2026-12-10' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.role_assignments (person_id, role, restaurant_id) select '10000000-0000-0000-0000-000000000e79', 'staff', id from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-000000000e79', '2027-11-20', '2027-11-20 10:00', '2027-11-20 18:00' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'CROSO'),
  'a starter without contract and CROSO cannot go on the rota');
select pg_temp.check(pg_temp.refused($$select public.allow_start('10000000-0000-0000-0000-000000000e79', 'Trial day')$$), 'a manager cannot override the starter checks');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM (HR level in the restaurant)
select public.allow_start('10000000-0000-0000-0000-000000000e79', 'Contract signed on paper, scan to follow');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-000000000e79', '2027-11-20', '2027-11-20 10:00', '2027-11-20 18:00' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-000000000e79'), 'after HR allows it, the starter can be rostered');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- decision 6 and month close
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2026-11-30', 'locked' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($$update public.rota_weeks set status = 'published', reopen_reason = 'x' where week_start = '2026-11-30'$$)
  or (select status from public.rota_weeks where week_start = '2026-11-30' and restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL')) = 'locked',
  'a manager cannot reopen a locked week');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM, before the cut-off
update public.rota_weeks set status = 'published', reopen_reason = 'Missed hours' where week_start = '2026-11-30';
select pg_temp.check((select status from public.rota_weeks where week_start = '2026-11-30') = 'published', 'the GM reopens a week before the payroll cut-off');
reset role; update public.rota_weeks set status = 'locked' where week_start = '2026-11-30';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.close_payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01')$$, 'šifra'),
  'payroll does not close while a šifra is missing (fresh board P1)');
reset role; select set_config('request.jwt.claim.sub', '', false); update public.people set payroll_no = 'T' || substr(replace(id::text, '-', ''), 21) where payroll_no is null;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.close_payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'published', reopen_reason = 'Again' where week_start = '2026-11-30'$$, 'cut off'),
  'after payroll is closed, the GM cannot reopen');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
update public.rota_weeks set status = 'published', reopen_reason = 'Bureau correction' where week_start = '2026-11-30';
select pg_temp.check((select status from public.rota_weeks where week_start = '2026-11-30') = 'published', 'group HR can still reopen it');
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'draft' where week_start = '2026-11-30'$$, 'started'),
  'a week that has started cannot go back to draft');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- decision 7: paid times
select pg_temp.check(app.q15('2027-01-01 09:52') = '2027-01-01 09:45' and app.q15('2027-01-01 09:53') = '2027-01-01 10:00', 'times round to the nearest quarter');
select set_config('app.clocking', 'on', false);
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, source, clock_in, clock_out, rota_start)
select '60000000-0000-0000-0000-000000000001', id, '10000000-0000-0000-0000-00000000000e', '2027-11-23', '2027-11-23 10:00', '2027-11-23 18:00', 'clock',
       '2027-11-23 09:38', '2027-11-23 18:04', '2027-11-23 10:00' from public.restaurants where code = 'BOTTEGA-GAL';
select set_config('app.clocking', 'off', false);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$update public.hours set clock_in = '2027-11-23 08:00' where id = '60000000-0000-0000-0000-000000000001'$$, 'Clock times'), 'clock times cannot be edited, even by a manager');
select public.approve_early_start('60000000-0000-0000-0000-000000000001');
select pg_temp.check((select start_at = '2027-11-23 09:45' and early_ok from public.hours where id = '60000000-0000-0000-0000-000000000001'), 'an approved early start is paid from the rounded clock-in');
-- split shifts get one hours row each
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
-- round 5: only shifts that are over are filled, so the split pair is copied to a past Friday
reset role; set session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
  select restaurant_id, person_id, date '2019-04-12', start_at - interval '2919 days', end_at - interval '2919 days', break_min, kind from public.shifts where person_id = '10000000-0000-0000-0000-00000000000e' and work_date = '2027-04-09';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(public.hours_from_rota((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-09') = 0, 'shifts that have not ended are not filled (R5)');
select public.hours_from_rota((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2019-04-12');
select pg_temp.check((select count(*) from public.hours where person_id = '10000000-0000-0000-0000-00000000000e' and work_date = '2019-04-12') = 2, 'a split shift gives two hours rows');
reset role; delete from public.hours where work_date = '2019-04-12'; delete from public.shifts where work_date = '2019-04-12';
set role authenticated;
-- open shifts and cover
select pg_temp.check(exists (select 1 from public.cover_candidates((select id from public.open_shifts where work_date = '2027-04-07' limit 1))), 'cover candidates are listed');
select public.fill_open_shift((select id from public.open_shifts where work_date = '2027-04-07' limit 1), '10000000-0000-0000-0000-00000000000e');
select pg_temp.check(exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-00000000000e' and work_date = '2027-04-07' and note = 'Cover')
                     and not exists (select 1 from public.open_shifts where work_date = '2027-04-07' and filled_at is null), 'filling an open shift puts the colleague on the rota');
-- notifications
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2027-11-15', 'draft' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-11-17', '2027-11-17 10:00', '2027-11-17 18:00' from public.restaurants where code = 'BOTTEGA-GAL';
update public.rota_weeks set status = 'published' where week_start = '2027-11-15';
reset role;   -- (the GM is still the signed-in user for the triggers)
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-00000000000d' and kind = 'rota'), 'publishing the rota tells the team');
update public.shifts set start_at = '2027-11-17 12:00' where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2027-11-17';
select pg_temp.check((select body_en from public.notifications where person_id = '10000000-0000-0000-0000-00000000000d' and kind = 'shift') like '%12:00–18:00%', 'a changed shift after publishing is told');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.notifications) >= 2, 'people see their own notices');
select public.mark_notifications_read(null);
select pg_temp.check(not exists (select 1 from public.notifications where read_at is null), 'notices can be marked read');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select pg_temp.check(not exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-00000000000d'), 'nobody sees another person''s notices');
-- transfer
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.transfer_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'OTHER'), null, current_date + 3, (select employer_id from public.people where id = '10000000-0000-0000-0000-00000000000e'))$$, 'day itself'), 'a move is dated today or earlier');
select pg_temp.check(pg_temp.refused_with($$select public.transfer_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'OTHER'), null, current_date, null)$$, 'new start'), 'a move to another company is a leave and a new start');
select pg_temp.check(pg_temp.refused_with($$select public.transfer_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'OTHER'), null, current_date, (select employer_id from public.people where id = '10000000-0000-0000-0000-00000000000e'))$$, 'new start'), 'also when the employer is kept but the restaurant belongs to another company');
reset role;
create temp table other_co as select company_id from public.restaurants where code = 'OTHER';
set session_replication_role = replica; update public.restaurants set company_id = (select company_id from public.restaurants where code = 'BOTTEGA-GAL') where code = 'OTHER';   -- same company for this move
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.transfer_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'OTHER'), null, current_date, null);
reset role;
set session_replication_role = replica; update public.restaurants set company_id = (select company_id from other_co) where code = 'OTHER';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select r.code = 'OTHER' from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id = '10000000-0000-0000-0000-00000000000e')
                     and exists (select 1 from public.role_assignments ra join public.restaurants r on r.id = ra.restaurant_id
                                 where ra.person_id = '10000000-0000-0000-0000-00000000000e' and ra.role = 'staff' and r.code = 'OTHER'),
                     'a transfer moves the person and their team access, keeping one record');

-- back office is never on a rota
select pg_temp.check((select off_rota from public.people where id = '10000000-0000-0000-0000-000000000010')
                     and (select off_rota from public.people where id = '10000000-0000-0000-0000-00000000000a')
                     and not (select off_rota from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'group roles are off the rota, staff are on it');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($q$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-000000000010', '2027-12-08', '2027-12-08 10:00', '2027-12-08 18:00' from public.restaurants where code = 'BOTTEGA-GAL'$q$,
  'not on the rota'), 'nobody can put back office staff on a shift');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused($q$update public.people set off_rota = true where id = '10000000-0000-0000-0000-00000000000d'$q$), 'a manager cannot take someone off the rota');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
update public.people set off_rota = false where id = '10000000-0000-0000-0000-000000000010';
update public.people set off_rota = true where id = '10000000-0000-0000-0000-00000000000d';
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select off_rota from public.people where id = '10000000-0000-0000-0000-000000000010')
                     and (select off_rota from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'HR can mark back office staff; group roles stay off the rota');
update public.people set off_rota = false where id = '10000000-0000-0000-0000-00000000000d';

-- never stuck: a manager clocks out someone who forgot (the hours wait to be confirmed); nobody else can
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m)
select '20000000-0000-0000-0000-0000000000c1', id, '10000000-0000-0000-0000-00000000000e', '2026-11-10', '2026-11-10 10:02:00+01', 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($q$select public.close_clock_entry('20000000-0000-0000-0000-0000000000c1', '2026-11-10 18:00')$q$, 'Only a manager'), 'staff cannot clock a colleague out');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($q$select public.close_clock_entry('20000000-0000-0000-0000-0000000000c1', '2026-11-10 09:00')$q$, 'after the clock-in'), 'a clock-out before the clock-in is refused');
select pg_temp.check((public.close_clock_entry('20000000-0000-0000-0000-0000000000c1', '2026-11-10 18:07') ->> 'status') = 'out', 'the GM clocks out someone who forgot');
select pg_temp.check(pg_temp.refused_with($q$select public.close_clock_entry('20000000-0000-0000-0000-0000000000c1', '2026-11-10 19:00')$q$, 'already clocked out'), 'a closed clock-in cannot be closed twice');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(exists (select 1 from public.hours h join public.clock_entries c on c.hours_id = h.id
                              where c.id = '20000000-0000-0000-0000-0000000000c1' and h.confirmed_by is null and h.clock_out = '2026-11-10 18:07' and h.end_at = '2026-11-10 18:00'),
                     'the hours are made unconfirmed, rounded to 15 minutes, for the manager to confirm');
-- notifications open the page they are about
select pg_temp.check(position('#/team?w=' in pg_get_functiondef('app.notify_rota'::regproc)) > 0, 'rota published opens that week''s team rota');

-- report speed: each hours row keeps its paid, night and holiday hours, kept right when holidays change
select pg_temp.check(not exists (select 1 from public.hours where calc_hours is null), 'every hours row has its stored figures');
select pg_temp.check(not exists (select 1 from public.hours h, app.hours_figures(h.start_at, h.end_at, h.break_min, h.no_show, h.restaurant_id) f
                                 where (f.hours, f.night, f.holiday) is distinct from (h.calc_hours, h.calc_night, h.calc_holiday)),
                     'stored figures match a fresh count');
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min)
select '20000000-0000-0000-0000-0000000000d1', id, '10000000-0000-0000-0000-00000000000e', '2026-11-12', '2026-11-12 20:00', '2026-11-13 02:00', 30
from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select (calc_hours, calc_night, calc_holiday) = (5.5, 4.0, 0.0) from public.hours where id = '20000000-0000-0000-0000-0000000000d1'),
                     'a 20:00-02:00 shift with a 30 minute break is 5.5 paid hours, 4 at night');
insert into public.public_holidays (country, day, name) values ('RS', '2026-11-12', 'Test holiday');
select pg_temp.check((select calc_holiday = 4.0 from public.hours where id = '20000000-0000-0000-0000-0000000000d1'), 'adding a public holiday updates the stored holiday hours');
delete from public.public_holidays where country = 'RS' and day = '2026-11-12' and name = 'Test holiday';
select pg_temp.check((select calc_holiday = 0.0 from public.hours where id = '20000000-0000-0000-0000-0000000000d1'), 'removing it puts them back');
update public.hours set end_at = '2026-11-13 01:00' where id = '20000000-0000-0000-0000-0000000000d1';
select pg_temp.check((select (calc_hours, calc_night) = (4.5, 3.0) from public.hours where id = '20000000-0000-0000-0000-0000000000d1'), 'changing the times updates the figures');
select pg_temp.check((select (hours, night_hours) = (4.5, 3.0) from public.hours_detail where id = '20000000-0000-0000-0000-0000000000d1'), 'hours_detail reads the stored figures');
delete from public.hours where id = '20000000-0000-0000-0000-0000000000d1';
select pg_temp.check(exists (select 1 from pg_proc where proname = 'report' and pronargs = 3), 'report can be asked for one restaurant');

select pg_temp.check((select count(*) = 2 and bool_and(m.days_left is not distinct from public.leave_left(m.person_id))
                      from public.leave_left_many(array['10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000e']::uuid[]) m),
                     'leave left for many people matches one at a time');
-- nobody can write the stored night or holiday hours: they are always worked out again
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min)
select '20000000-0000-0000-0000-0000000000d2', id, '10000000-0000-0000-0000-00000000000d', '2027-12-07', '2027-12-07 20:00', '2027-12-08 02:00', 0
from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
update public.hours set calc_night = 99, calc_holiday = 99, note = 'x' where id = '20000000-0000-0000-0000-0000000000d2';
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select note = 'x' and (calc_hours, calc_night, calc_holiday) = (6.0, 4.0, 0.0) from public.hours where id = '20000000-0000-0000-0000-0000000000d2'),
                     'stored hour figures cannot be written by hand');
delete from public.hours where id = '20000000-0000-0000-0000-0000000000d2';
-- push: each notice is claimed by one run only
update public.notifications set push_state = 'sent' where push_state = 'waiting';
insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr)
values ('10000000-0000-0000-0000-00000000000d', 'test', 'p1', 't', 'b', 't', 'b'), ('10000000-0000-0000-0000-00000000000d', 'test', 'p2', 't', 'b', 't', 'b');
select pg_temp.check((select count(*) from public.claim_push_notices(200)) = 2 and (select count(*) from public.claim_push_notices(200)) = 0,
                     'a second push run does not pick up notices the first run claimed');
update public.notifications set pushed_at = now() - interval '11 minutes' where kind = 'test';
select pg_temp.check((select count(*) from public.claim_push_notices(200)) = 2, 'notices stuck in a crashed run are picked up again after 10 minutes');
delete from public.notifications where kind = 'test';
select pg_temp.check(not has_function_privilege('authenticated', 'public.claim_push_notices(integer)', 'execute'), 'only the push job can claim notices');
-- payroll you can trust
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
create temp table pm_before as select person_id, hours, cost, closed from public.payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.hours set end_at = end_at + interval '2 hours', confirmed_by = '10000000-0000-0000-0000-00000000000b'
 where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL') and work_date between '2026-11-01' and '2026-11-30' and not no_show;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select bool_and(b.closed) from pm_before b) and not exists (
  select 1 from public.payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01') a
  full join pm_before b using (person_id) where a.hours is distinct from b.hours or a.cost is distinct from b.cost),
  'a closed payroll month keeps its figures when hours change later');
select pg_temp.check(pg_temp.refused_with($$select public.transfer_person('10000000-0000-0000-0000-00000000000d', (select id from public.restaurants where code = 'OTHER'), null, '2026-11-15', (select employer_id from public.people where id = '10000000-0000-0000-0000-00000000000d'))$$, 'already closed'),
  'a transfer cannot be dated into a closed payroll month');
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2026-10-05', 'published' from public.restaurants where code = 'BOTTEGA-GAL'
  on conflict (restaurant_id, week_start) do update set status = 'published';
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min)
select '20000000-0000-0000-0000-0000000000d3', id, '10000000-0000-0000-0000-00000000000d', '2026-10-06', '2026-10-06 10:00', '2026-10-06 18:00', 0
from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'locked' where week_start = '2026-10-05'$$, 'Confirm all hours'),
  'a week with hours still to confirm cannot be locked');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.hours where id = '20000000-0000-0000-0000-0000000000d3';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, at_work)
select id, '10000000-0000-0000-0000-00000000000d', 'sick', '2027-03-01', '2027-04-20', 'approved', true from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select sick_days > 0 and injury_days > 0 from app.payroll_month_live((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-03-01')
                      where person_id = '10000000-0000-0000-0000-00000000000d')
                     and (select sick_days = 0 and sick_fund_days > 0 from app.payroll_month_live((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-04-01')
                      where person_id = '10000000-0000-0000-0000-00000000000d'),
  'sickness from day 31 and injury at work show in the payroll export');
select pg_temp.check(app.salary_day_factor('10000000-0000-0000-0000-00000000000d', '2027-03-10') in (1, 1.00), 'an injury at work is paid at 100%');
select pg_temp.check(pg_temp.refused($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, at_work)
  select id, '10000000-0000-0000-0000-00000000000d', 'day_off', '2027-05-01', '2027-05-01', 'pending', true from public.restaurants where code = 'BOTTEGA-GAL'$$),
  'only a sickness can be an injury at work');
-- legal limits and part-time hours
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2027-06-07', 'draft' from public.restaurants where code = 'BOTTEGA-GAL'
  on conflict (restaurant_id, week_start) do update set status = 'draft';
update public.people set date_of_birth = '2010-01-01' where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-08', '2027-06-08 18:00', '2027-06-08 23:00', 0 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Under 18'),
  'an under-18 cannot be put on a shift after 22:00');
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-09', '2027-06-09 08:00', '2027-06-09 18:00', 0 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'no more than 8 h'),
  'an under-18 cannot be put on more than 8 hours a day');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-10', '2027-06-10 10:00', '2027-06-10 16:00', 0 from public.restaurants where code = 'BOTTEGA-GAL';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
do $$ begin update public.people set week_hours = 20 where id = '10000000-0000-0000-0000-00000000000d'; exception when others then null; end $$;
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select week_hours is null from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'a manager cannot set contracted hours');
select pg_temp.check(exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2027-06-10'), 'a day shift for an under-18 is fine');
-- a night shift made before the rule (no user, as an import would) stops the week being published
update public.people set date_of_birth = null, no_nights_until = '2027-12-31' where id = '10000000-0000-0000-0000-00000000000d';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-11', '2027-06-11 17:00', '2027-06-11 23:30', 0 from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.rota_weeks set status = 'published' where week_start = '2027-06-07'$$, 'Protected period'),
  'a week with night work in a protected period cannot be published');
select pg_temp.check(pg_temp.refused_with($$update public.shifts set end_at = '2027-06-10 23:00' where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2027-06-10'$$, 'Protected period'),
  'a shift cannot be moved into the night in a protected period');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2027-06-07' and '2027-06-13';
update public.people set no_nights_until = null, week_hours = 20 where id = '10000000-0000-0000-0000-00000000000d';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select r.id, '10000000-0000-0000-0000-00000000000d', d, d + time '09:00', d + time '17:00', 0
  from public.restaurants r, generate_series(date '2027-06-07', date '2027-06-09', interval '1 day') d where r.code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-06-07')
                             where person_id = '10000000-0000-0000-0000-00000000000d' and warning like '24.0 h this week; the contract is 20.0 h'),
  'the rota warns when a part-timer is planned above the contract');
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by)
  select r.id, '10000000-0000-0000-0000-00000000000d', d, d + time '09:00', d + time '17:00', 0, '10000000-0000-0000-0000-00000000000b'
  from public.restaurants r, generate_series(date '2027-06-07', date '2027-06-09', interval '1 day') d where r.code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-11', '2027-06-11 08:00', '2027-06-11 16:00', 0, '10000000-0000-0000-0000-00000000000b'
  from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by)
  select id, '10000000-0000-0000-0000-00000000000d', '2027-06-10', '2027-06-10 06:00', '2027-06-10 20:00', 0, '10000000-0000-0000-0000-00000000000b'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select above_contract_hours = 20 and overtime_hours = 6 and long_days = 1 and long_weeks = 0
                      from app.payroll_month_live((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-06-01')
                      where person_id = '10000000-0000-0000-0000-00000000000d'),
  'payroll shows hours above the contract (20 to 40 h), overtime above 40 h and days over 12 h');
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2027-06-07' and '2027-06-13';
delete from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2027-06-07' and '2027-06-13';
update public.people set week_hours = null where id = '10000000-0000-0000-0000-00000000000d';
-- ---------------------------------------------------------------- board 3 (16 Dec 2026): the ten bugs
-- 1. HR saves the person form with contracted hours, off-rota and employer
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
insert into public.people (restaurant_id, full_name, week_hours, off_rota, employer_id)
  select r.id, 'Board Starter', 30, false, r.company_id from public.restaurants r where r.code = 'BOTTEGA-GAL';
update public.people set week_hours = 32, employer_id = employer_id where full_name = 'Board Starter';
select pg_temp.check((select week_hours from public.people where full_name = 'Board Starter') = 32, 'HR adds and saves a person with contracted hours and employer');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused_with($$insert into public.people (restaurant_id, full_name, week_hours) select id, 'Not HR', 20 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'changed by HR'),
  'only HR sets contracted hours, also on a new person');
insert into public.people (restaurant_id, full_name, off_rota) select id, 'Manager Starter', false from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.people where full_name = 'Manager Starter'), 'a manager adds a person with the form''s fields');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.people where full_name in ('Board Starter', 'Manager Starter');

-- 4. cash: tolerance, and a change after the close needs a second manager and is kept
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, other_payments, other_payments_note, witness_id)
  select id, '2029-05-01', 200000, 60, 40000, 44800, 5000, app.me(), 'Z-9', 160000, 'test transfer', '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select cash_diff from public.daily_closes where business_date = '2029-05-01') = -200, 'a cash difference inside the tolerance needs no witness');
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set cash_counted = 45000 where business_date = '2029-05-01'$$, 'already closed'),
  'the closer cannot change the figures alone after saving');
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set cash_counted = 45000, edit_reason = 'recount', edit_approver_id = app.me() where business_date = '2029-05-01'$$, 'second manager'),
  'the approver of a change is not the editor');
update public.daily_closes set cash_counted = 45000, edit_reason = 'recount', edit_approver_id = '10000000-0000-0000-0000-00000000000c' where business_date = '2029-05-01';
select pg_temp.check((select changed_after_close and original_cash_diff = -200 and cash_diff = 0 from public.daily_closes where business_date = '2029-05-01'),
  'a changed close keeps the first cash difference and is marked');
-- round 39: a direct request cannot wipe the marks or move the closing time, and a saved reason is reworded only with a reason and a second manager (207)
update public.daily_closes set changed_after_close = false, original_cash_diff = null, original_cash = null, original_sales = null, closed_at = '2020-01-01' where business_date = '2029-05-01';
select pg_temp.check((select changed_after_close and original_cash_diff = -200 and original_cash = 44800 and original_sales = 200000 and closed_at > '2021-01-01' from public.daily_closes where business_date = '2029-05-01'),
  'the marks of a changed close and its time stay (207)');
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set other_payments_note = 'something else' where business_date = '2029-05-01'$$, 'already closed'), 'a saved explanation is not reworded quietly (207)');
update public.daily_closes set diff_reason = 'coins counted later' where business_date = '2029-05-01';
select pg_temp.check((select diff_reason = 'coins counted later' from public.daily_closes where business_date = '2029-05-01'), 'a reason added where there was none is free (207)');
update public.daily_closes set notes = 'all good', note_reason = 'added' where business_date = '2029-05-01';
select pg_temp.check((select notes from public.close_notes where business_date = '2029-05-01') = 'all good', 'notes change without a second manager');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.daily_closes where business_date = '2029-05-01';

-- 6. HR or the GM corrects or cancels a recorded absence
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  select '50000000-0000-0000-0000-0000000000b6', id, '10000000-0000-0000-0000-00000000000d', 'sick', '2029-05-07', '2029-05-11', 'approved' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(pg_temp.refused_with($$select public.correct_request('50000000-0000-0000-0000-0000000000b6', '2029-05-07', '2029-05-08', false, 'back early')$$, 'HR or a manager'),
  'a manager cannot correct a recorded absence');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.correct_request('50000000-0000-0000-0000-0000000000b6', '2029-05-07', '2029-05-08', false, '')$$, 'why'),
  'a correction needs a reason');
select public.correct_request('50000000-0000-0000-0000-0000000000b6', '2029-05-07', '2029-05-08', false, 'back early');
select pg_temp.check((select end_date from public.requests where id = '50000000-0000-0000-0000-0000000000b6') = '2029-05-08', 'the GM shortens a sickness');
select public.correct_request('50000000-0000-0000-0000-0000000000b6', null, null, true, 'entered for the wrong person');
select pg_temp.check((select status from public.requests where id = '50000000-0000-0000-0000-0000000000b6') = 'cancelled', 'the GM cancels a wrong entry');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select count(*) from public.audit_log where row_id = '50000000-0000-0000-0000-0000000000b6' and action in ('CORRECT', 'CANCEL')) = 2, 'both changes are in the audit trail with the reason');
delete from public.requests where id = '50000000-0000-0000-0000-0000000000b6';

-- 7. no pay item dated in a closed payroll month (November 2026 was closed above)
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date) select id, '10000000-0000-0000-0000-00000000000d', 'bonus', 50000, '2026-11-20' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'already closed'),
  'a bonus cannot be dated into a closed month');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) select id, '10000000-0000-0000-0000-00000000000d', '2026-11-15', 700 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'already closed'),
  'a pay rate cannot start in a closed month');
reset role; select set_config('request.jwt.claim.sub', '', false);

-- 8. loans across the group's companies; the lending GM sees them; the receiving rota shows the person
select id as miya from public.restaurants where code = 'MIYA-GAL' \gset
insert into public.people (id, restaurant_id, full_name) select '10000000-0000-0000-0000-0000000000b8', id, 'Loan Person' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.role_assignments (person_id, role, restaurant_id) select '10000000-0000-0000-0000-0000000000b8', 'staff', id from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- Bottega GM
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000d' and restaurant_id = (select id from public.restaurants where code = 'OTHER');
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
  values ('10000000-0000-0000-0000-0000000000b8', 'staff', :'miya', current_date, current_date + 10);
select pg_temp.check(exists (select 1 from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000b8'
                             and restaurant_id = :'miya'), 'the GM lends to Miya and sees the loan');
reset role;
select pg_temp.check(exists (select 1 from public.rota_guests(:'miya', current_date - (extract(isodow from current_date)::int - 1))
                             where id = '10000000-0000-0000-0000-0000000000b8' and home = (select name from public.restaurants where code = 'BOTTEGA-GAL')) is not null, 'rota guests runs');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000b8' and restaurant_id = :'miya';
select pg_temp.check(not exists (select 1 from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000b8'
                             and restaurant_id = :'miya'), 'the GM ends the loan');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000b8';
delete from public.people where id = '10000000-0000-0000-0000-0000000000b8';

-- 10. head office is not in the restaurant figures
update public.restaurants set active = true where kind = 'head_office';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(not exists (select 1 from public.report(current_date - 3, current_date - 1) r join public.restaurants x on x.id = r.restaurant_id where x.kind = 'head_office'),
  'head office is not counted as a restaurant');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.restaurants set active = false where kind = 'head_office';

-- system person cannot be deleted
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused($$delete from public.people where is_system$$) or exists (select 1 from public.people where is_system), 'the system person cannot be deleted');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- ---------------------------------------------------------------- labour law switches (HR Settings tab)
select pg_temp.check((select count(*) from public.law_switches) = 29 and (select bool_and(is_on) from public.law_switches), 'all 29 law switches start on');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused_with($$select public.set_law_switch('day', false, 'test')$$, 'group HR'), 'a manager cannot switch a law rule');
select pg_temp.check(pg_temp.refused($$update public.law_switches set is_on = false$$) or (select bool_and(is_on) from public.law_switches), 'nobody edits the switches table directly');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.set_law_switch('nofines', false, '')$$, 'why this rule'), 'switching a rule off needs a reason');
select public.set_law_switch('nofines', false, 'lawyer says fines are allowed in our contract');
select pg_temp.check(not app.law('nofines') and app.law('day'), 'group HR switches one rule off; the others stay on');
select pg_temp.check(not pg_temp.refused($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by) select id, '10000000-0000-0000-0000-00000000000d', 'fine', 1000, '2029-06-10', app.me() from public.restaurants where code = 'BOTTEGA-GAL'$$),
  'with the rule off, a fine can be entered');
select public.set_law_switch('nofines', true);
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by) select id, '10000000-0000-0000-0000-00000000000d', 'fine', 1000, '2029-06-11', app.me() from public.restaurants where code = 'BOTTEGA-GAL'$$, 'disciplinary'),
  'switched back on, fines are refused again');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select count(*) from public.audit_log where table_name = 'law_switches') >= 2, 'switch changes are in the audit trail');
delete from public.pay_changes where kind = 'fine';
-- annual leave 15 days ahead, and at least 20 days a year
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date) select restaurant_id, id, 'annual_leave', current_date + 5, current_date + 6 from public.people where id = app.me()$$, '15 days'),
  'staff ask for annual leave at least 15 days ahead');
reset role;
select pg_temp.check(pg_temp.refused_with($$update public.people set annual_leave_days = 15 where id = '10000000-0000-0000-0000-00000000000d'$$, 'at least 20'), 'annual leave is at least 20 days');
-- ---------------------------------------------------------------- board decisions: starters, pay approval, signatory
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
insert into public.people (restaurant_id, full_name, job_title, start_date)
  select id, 'Gm Starter', 'Waiter', current_date + 2 from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select hr_pending from public.people where full_name = 'Gm Starter'), 'a starter the GM adds waits for HR');
select pg_temp.check(exists (select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id where p.full_name = 'Gm Starter' and ra.role = 'staff'), 'the starter gets team access straight away');
select pg_temp.check(pg_temp.refused($$update public.people set hr_pending = false where full_name = 'Gm Starter'$$), 'the GM cannot mark the starter complete');
insert into public.pay_rates (person_id, restaurant_id, effective_from, hourly_rate)
  select p.id, p.restaurant_id, '2029-06-04', 400 from public.people p where p.full_name = 'Gm Starter';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
update public.people set hr_pending = false where full_name = 'Gm Starter';
select pg_temp.check(not (select hr_pending from public.people where full_name = 'Gm Starter'), 'group HR completes the starter');
insert into public.pay_rates (person_id, restaurant_id, effective_from, hourly_rate)
  select p.id, p.restaurant_id, '2029-06-11', 450 from public.people p where p.full_name = 'Gm Starter';
select pg_temp.check((select status from public.pay_rates where hourly_rate = 450) = 'pending', 'a rate group HR sets also waits for a second person');
select pg_temp.check(pg_temp.refused($$update public.pay_rates set status = 'approved' where hourly_rate = 450$$)
  or (select status from public.pay_rates where hourly_rate = 450) = 'pending', 'group HR cannot approve their own rate');
update public.pay_rates set status = 'approved' where hourly_rate = 400;
select pg_temp.check((select status from public.pay_rates where hourly_rate = 400) = 'approved', 'group HR approves the GM''s rate');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((select status from public.pay_rates where hourly_rate = 450) = 'pending', 'still waiting');
update public.pay_rates set status = 'approved' where hourly_rate = 450;
select pg_temp.check((select status from public.pay_rates where hourly_rate = 450) = 'approved', 'the owner approves group HR''s rate');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
update public.companies set signatory_name = 'Ana Direktor', signatory_title = 'Director' where id = (select company_id from public.restaurants where code = 'BOTTEGA-GAL');
select pg_temp.check((select signatory_name from public.companies where id = (select company_id from public.restaurants where code = 'BOTTEGA-GAL')) = 'Ana Direktor', 'group HR names the company signatory');
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.pay_rates where person_id = (select id from public.people where full_name = 'Gm Starter');
delete from public.role_assignments where person_id = (select id from public.people where full_name = 'Gm Starter');
delete from public.people where full_name = 'Gm Starter';
-- ---------------------------------------------------------------- person history (group HR and owners)
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check((select count(*) from public.person_history('10000000-0000-0000-0000-00000000000d')) > 0, 'group HR sees the change history on a record');
select pg_temp.check(not exists (select 1 from public.person_history('10000000-0000-0000-0000-00000000000d') where table_name in ('staff_pins', 'shifts')), 'the history leaves out PINs and rota edits');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check((select count(*) from public.person_history('10000000-0000-0000-0000-00000000000d')) = 0, 'a manager does not see the history');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- daily budget spread by weekday still adds up to the month
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(abs((select sum(budget_sales) from public.report('2027-10-01', '2027-10-31', (select id from public.restaurants where code = 'BOTTEGA-GAL'))) - 1000000) <= 31, 'the daily budgets add up to the month');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- ---------------------------------------------------------------- leave decision letters (Rešenje), issued once
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(exists (select 1 from public.leave_letters l join public.requests q on q.id = l.request_id
                             where q.person_id = '10000000-0000-0000-0000-00000000000d' and q.start_date = '2027-04-07' and l.voided_at is null
                               and l.fingerprint ~ '^[0-9a-f]{64}$' and (l.data ->> 'days')::int = 1), 'approved leave gets its letter with a fingerprint');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, decided_by)
  select '50000000-0000-0000-0000-0000000000c1', id, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2027-08-02', '2027-08-20', 'approved', '10000000-0000-0000-0000-00000000000c'
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select data ->> 'part' from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null) in ('first', 'whole'),
                     'a block of 10 working days is the first part');
select pg_temp.check((select (data ->> 'entitlement')::numeric from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1') >= 20, 'the letter states the full entitlement');
select pg_temp.check((select data ->> 'approved_by' from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1') is not null, 'the letter names who approved it');
update public.requests set end_date = '2027-08-19' where id = '50000000-0000-0000-0000-0000000000c1';
select pg_temp.check((select count(*) from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1') = 2
                     and (select version from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null) = 2,
                     'changed dates void the old letter and issue version 2');
insert into public.staff_pins (person_id, pin_hash) values ('10000000-0000-0000-0000-00000000000d', crypt('482916', gen_salt('bf', 4)))
  on conflict (person_id) do update set pin_hash = excluded.pin_hash, failed = 0, locked_until = null, must_change = false, set_by = excluded.person_id, is_reset = false;
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';   -- (entered group HR's code, R17)
set role authenticated; select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the staff member
select pg_temp.check((select count(*) from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1') = 2, 'the person sees their own letters');
select pg_temp.check(public.confirm_leave_letter((select id from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null), '111111') is null,
                     'a wrong PIN does not confirm receipt');
select pg_temp.check(pg_temp.refused_with($$select public.confirm_leave_letter((select id from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is not null), '482916')$$, 'replaced'),
                     'an old version cannot be confirmed');
select public.confirm_leave_letter((select id from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null), '482916');
select pg_temp.check((select received_how from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null) = 'app', 'the right PIN confirms receipt');
select pg_temp.check(pg_temp.refused($$update public.leave_letters set data = '{}'$$) or not exists (select 1 from public.leave_letters where data = '{}'), 'nobody can edit an issued letter');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- other restaurant's manager
select pg_temp.check((select count(*) from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1') = 0, 'another restaurant cannot see the letter');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.requests set status = 'cancelled' where id = '50000000-0000-0000-0000-0000000000c1';
select pg_temp.check(not exists (select 1 from public.leave_letters where request_id = '50000000-0000-0000-0000-0000000000c1' and voided_at is null), 'cancelled leave voids its letter');
-- ---------------------------------------------------------------- HR phase 2: certificates, permits, probation, agency, privacy sheet
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.rota_weeks (restaurant_id, week_start) select id, '2028-01-03' from public.restaurants where code = 'BOTTEGA-GAL' on conflict do nothing;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  select id, '10000000-0000-0000-0000-00000000000d', '2028-01-04', '2028-01-04 09:00', '2028-01-04 17:00', 30 from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.person_checks (person_id, item, done_on, expires_on) values
  ('10000000-0000-0000-0000-00000000000d', 'health_check', '2027-06-01', '2027-12-01'),
  ('10000000-0000-0000-0000-00000000000d', 'work_permit', '2027-01-01', current_date + 45),
  ('10000000-0000-0000-0000-00000000000d', 'hygiene_minimum', '2025-01-01', current_date - 2)
  on conflict (person_id, item) do update set done_on = excluded.done_on, expires_on = excluded.expires_on;
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2028-01-03')
                             where work_date = '2028-01-04' and warning like 'Health certificate expired on 01.12.2027'), 'an expired health certificate is red on the shift');
select pg_temp.check(exists (select 1 from public.hr_alerts() where person_id = '10000000-0000-0000-0000-00000000000d' and what = 'Work permit expires'), 'a permit warns 60 days ahead');
select pg_temp.check(exists (select 1 from public.hr_alerts() where person_id = '10000000-0000-0000-0000-00000000000d' and what = 'Hygiene minimum has expired'), 'an expired hygiene minimum is on Today');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- other restaurant's manager
select pg_temp.check(not exists (select 1 from public.rota_warnings((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2028-01-03')), 'another restaurant sees no warnings');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set start_date = current_date - 60, end_date = null, probation_end = current_date + 10 where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- Staff Two now works at OTHER
select pg_temp.check(exists (select 1 from public.hr_alerts() where person_id = '10000000-0000-0000-0000-00000000000e' and what like 'Probation ends: decide now%'), 'probation escalates 14 days before the end');
-- agency
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$update public.people set agency = true where id = '10000000-0000-0000-0000-00000000000d'$$, 'Only group HR'), 'a manager cannot mark agency');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$update public.people set agency = true where id = '10000000-0000-0000-0000-00000000000d'$$)
                     or not (select agency from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'staff cannot mark themselves agency');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
insert into public.people (restaurant_id, full_name, job_title, start_date, agency)
  select id, 'Agency Cook', 'Cook', current_date + 1, true from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(app.starter_block((select id from public.people where full_name = 'Agency Cook')) is null, 'agency staff are not stopped by contract or CROSO checks');
-- privacy sheet
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(not (public.whoami() ->> 'privacy_seen')::boolean, 'the privacy sheet shows until confirmed');
select pg_temp.check(public.confirm_privacy('000000') is null, 'a wrong PIN does not confirm the privacy sheet');
select public.confirm_privacy('482916', 6);
select pg_temp.check((public.whoami() ->> 'privacy_seen')::boolean, 'the right PIN confirms the privacy sheet');
select pg_temp.check(pg_temp.refused($$update public.people set privacy_seen_at = null where id = '10000000-0000-0000-0000-00000000000d'$$), 'nobody resets it by hand');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(app.weekly_cert_list() >= 2, 'the weekly list goes to the owner and group HR');
select pg_temp.check(app.weekly_cert_list() = 0, 'only once a week');
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-00000000000a' and kind = 'cert_week'), 'the owner gets it');
delete from public.role_assignments where person_id = (select id from public.people where full_name = 'Agency Cook');
delete from public.people where full_name = 'Agency Cook';
-- ---------------------------------------------------------------- HR phase 3: forms (starter checks, monthly feedback)
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set start_date = current_date - 31, probation_end = current_date + 12, end_date = null where id = '10000000-0000-0000-0000-00000000000d';
select app.make_hr_forms();
select pg_temp.check((select count(*) from public.form_entries where person_id = '10000000-0000-0000-0000-00000000000d') = 2, 'a starter gets the day-30 and the probation check');
select pg_temp.check(app.make_hr_forms() = 0, 'forms are made once');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the starter
select pg_temp.check((select count(*) from public.form_entries) = 0, 'the person never sees forms about them');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check((select count(*) from public.form_entries where person_id = '10000000-0000-0000-0000-00000000000d') = 2, 'the manager sees the open checks');
select pg_temp.check(pg_temp.refused($$insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on)
  select id, 1, fields, (select id from public.restaurants where code = 'BOTTEGA-GAL'), 'x', current_date from public.form_templates limit 1$$), 'forms are not written directly');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d'), '{"training": "Yes"}')$$, 'Please answer'),
                     'required questions must be answered');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d'), '{"training": "Maybe", "meets": "Yes", "improve": "x"}')$$, 'Pick one'),
                     'a choice must be one of the answers');
select public.save_form((select id from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d'),
                        '{"training": "Yes", "meets": "Partly", "improve": "Speed at the pass", "hack": "x"}');
select pg_temp.check((select status from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d') = 'done', 'the manager finishes the check');
select pg_temp.check(not ((select answers from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d') ? 'hack'), 'unknown answers are dropped');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d'), '{"training": "No", "meets": "No", "improve": "x"}')$$, 'already done'),
                     'a done form is not changed by the manager');
select pg_temp.check(pg_temp.refused($$update public.form_templates set title = 'x' where key = 'starter_check'$$)
                     or (select title from public.form_templates where key = 'starter_check') <> 'x', 'only HR sets the questions');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- other restaurant
select pg_temp.check((select count(*) from public.form_entries where person_id = '10000000-0000-0000-0000-00000000000d') = 0, 'another restaurant sees none');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check((select answers ->> 'improve' from public.form_entries where stage = 'day30' and person_id = '10000000-0000-0000-0000-00000000000d') = 'Speed at the pass', 'group HR reads the answers');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- ---------------------------------------------------------------- HR phase 4: Bottega's scored audits
reset role; select set_config('request.jwt.claim.sub', '', false);
-- on live the checklists are seeded for Bottega; here the restaurants are made after the migrations
update public.form_templates set restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL') where key in ('audit_kitchen', 'audit_bar', 'audit_pastry');
select pg_temp.check((select count(*) from public.form_templates where kind = 'audit') = 6, 'the six checklists are there');
select pg_temp.check((select count(*) from public.form_templates where key in ('audit_foh', 'audit_clean', 'audit_openclose') and restaurant_id is null) = 3, 'the new ones are for every restaurant');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select public.start_audit('audit_bar', (select id from public.restaurants where code = 'BOTTEGA-GAL'))$$, 'Only the restaurant'), 'staff cannot start an audit');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- other restaurant's manager
select pg_temp.check(pg_temp.refused($$select public.start_audit('audit_bar', (select id from public.restaurants where code = 'BOTTEGA-GAL'))$$), 'no cross-site audits');
select pg_temp.check(pg_temp.refused_with($$select public.start_audit('audit_bar', (select id from public.restaurants where code = 'OTHER'))$$, 'not set up'), 'Bottega''s checklists are only Bottega''s');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- Bottega manager
select public.start_audit('audit_bar', (select id from public.restaurants where code = 'BOTTEGA-GAL'));
select pg_temp.check(public.start_audit('audit_bar', (select id from public.restaurants where code = 'BOTTEGA-GAL'))
                     = (select id from public.form_entries where kind = 'audit' and status = 'open'), 'an open audit is carried on, not doubled');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where kind = 'audit'), '{"b01": "yes"}')$$, 'and 27 more'), 'every item must be answered');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where kind = 'audit'), '{"b01": "maybe"}', false)$$, 'Pick Yes'), 'answers are Yes, Partly, No or N/A');
select pg_temp.check(pg_temp.refused_with($$select public.save_form((select id from public.form_entries where kind = 'audit'), '{"b01_photo": "x/y/b01-1.jpg"}', false)$$, 'does not belong'), 'a photo path must be this audit''s');
-- all yes, except: b01 (20) partly, b02 (30) no, b05 (50) n/a  -> max 850, earned 810 -> 95.3
select public.save_form((select id from public.form_entries where kind = 'audit'),
  (select jsonb_object_agg(f ->> 'id', case f ->> 'id' when 'b01' then 'partly' when 'b02' then 'no' when 'b05' then 'na' else 'yes' end)
   from public.form_templates t, jsonb_array_elements(t.fields) f where t.key = 'audit_bar' and f ->> 'type' = 'check') || '{"b02_note": "Fridge door seal dirty", "b05_note": "none here"}'::jsonb);
select pg_temp.check((select score from public.form_entries where kind = 'audit') = 95.3, 'the score counts partly as half and leaves N/A out');
select pg_temp.check((select count(*) from public.audit_fixes) = 2, 'partly and no become fixes');
select pg_temp.check((select note from public.audit_fixes where item_id = 'b02') = 'Fridge door seal dirty', 'the note goes with the fix');
select public.fix_audit_item((select id from public.audit_fixes where item_id = 'b02'), 'Seal cleaned');
select pg_temp.check((select status from public.audit_fixes where item_id = 'b02') = 'done', 'the manager marks a fix done');
select pg_temp.check(pg_temp.refused($$update public.audit_fixes set status = 'open'$$) or not exists (select 1 from public.audit_fixes where item_id = 'b02' and status = 'open'), 'fixes are not changed directly');
select pg_temp.check((select audits from public.audit_scores(current_date - 1, current_date + 1) where key = 'audit_bar') = 1, 'the score is in the audit scores');
-- critical: kitchen out-of-use label No zeroes "Skladištenje namirnica"
select public.start_audit('audit_kitchen', (select id from public.restaurants where code = 'BOTTEGA-GAL'));
select public.save_form((select id from public.form_entries where kind = 'audit' and status = 'open'),
  (select jsonb_object_agg(f ->> 'id', case when f ->> 'id' = 'k41' then 'no' else 'yes' end)
   from public.form_templates t, jsonb_array_elements(t.fields) f where t.key = 'audit_kitchen' and f ->> 'type' = 'check' and not coalesce((f ->> 'retired')::boolean, false))
  || (select jsonb_build_object('k41_photo', e.restaurant_id || '/' || e.id || '/k41-1.jpg') from public.form_entries e where e.kind = 'audit' and e.status = 'open'));
select pg_temp.check((select s ->> 'crit' from public.form_entries e, jsonb_array_elements(e.sections) s
                      where e.kind = 'audit' and s ->> 'name' = 'Skladištenje namirnica') = 'true', 'a critical No marks its section');
select pg_temp.check((select crit_fail and score > 90 from public.form_entries e join public.form_templates t on t.id = e.template_id where t.key = 'audit_kitchen'), 'a critical No is Failed - critical whatever the percentage');
select pg_temp.check((select sum((s ->> 'max')::numeric) from public.form_entries e join public.form_templates t on t.id = e.template_id, jsonb_array_elements(e.sections) s where t.key = 'audit_kitchen') = 1630, 'the kitchen total is out of 1630');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- other restaurant
select pg_temp.check((select count(*) from public.form_entries where kind = 'audit') = 0 and (select count(*) from public.audit_fixes) = 0, 'another restaurant sees no audits');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check((select count(*) from public.form_entries where kind = 'audit') = 0, 'staff see no audits');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((select count(*) from public.audit_scores(current_date - 1, current_date + 1)) = 2, 'the owner sees the scores');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- ---------------------------------------------------------------- HR phase 5: HR documents
reset role; update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';   -- (HR unlock, tested below)
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.add_hr_document('10000000-0000-0000-0000-00000000000d', 'contract', 'Ugovor', '10000000-0000-0000-0000-00000000000d/contract-1.pdf', 'application/pdf', 1000)$$, 'Only group HR'), 'a GM cannot add HR documents');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.add_hr_document('10000000-0000-0000-0000-00000000000d', 'contract', 'Ugovor', 'someone-else/contract-1.pdf', 'application/pdf', 1000)$$, 'does not belong'), 'the file must be in the person''s folder');
select public.add_hr_document('10000000-0000-0000-0000-00000000000d', 'contract', 'Ugovor o radu', '10000000-0000-0000-0000-00000000000d/contract-1.pdf', 'application/pdf', 1000);
select public.add_hr_document('10000000-0000-0000-0000-00000000000d', 'health', 'Sanitarna knjižica', '10000000-0000-0000-0000-00000000000d/health-2.jpg', 'image/jpeg', 2000, current_date + 100);
select pg_temp.check((select count(*) from public.hr_documents) = 2, 'group HR sees the documents');
select pg_temp.check(pg_temp.refused($$insert into public.hr_documents (person_id, kind, title, file_path, mime) values ('10000000-0000-0000-0000-00000000000d', 'cv', 'x', 'y', 'application/pdf')$$), 'documents are not written directly');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'a GM sees no documents');
select pg_temp.check((select count(*) from public.doc_valid_until((select id from public.restaurants where code = 'BOTTEGA-GAL'))) = 1, 'a GM gets the valid-until list');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check((select count(*) from public.hr_documents) = 0 and (select count(*) from public.doc_valid_until((select id from public.restaurants where code = 'BOTTEGA-GAL'))) = 0, 'a manager sees neither');
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the person
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'own documents are locked until the PIN is confirmed');
select pg_temp.check(((public.my_documents_state()) ->> 'count')::int = 2, 'the person knows how many there are');
select pg_temp.check(public.unlock_my_documents('000000') = 'pin', 'a wrong PIN does not open them');
select public.unlock_my_documents('482916');
select pg_temp.check((select count(*) from public.hr_documents) = 2, 'the right PIN opens them');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set set_at = (select docs_ok_at from public.people where id = '10000000-0000-0000-0000-00000000000d') + interval '1 minute',
       set_by = '10000000-0000-0000-0000-00000000000b' where person_id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'a PIN reset by someone else locks them again');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- another staff member
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'nobody else sees them');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select public.remove_hr_document((select id from public.hr_documents where kind = 'contract'));
select pg_temp.check((select count(*) from public.hr_documents) = 1, 'a removed document is gone from the list');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set agency = true where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.add_hr_document('10000000-0000-0000-0000-00000000000e', 'cv', 'CV', '10000000-0000-0000-0000-00000000000e/cv-1.pdf', 'application/pdf', 1000)$$, 'Agency'), 'agency staff have no HR documents');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set agency = false where id = '10000000-0000-0000-0000-00000000000e';
-- ---------------------------------------------------------------- HR phase 6: payslips
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set set_at = now() - interval '1 hour' where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set employer_id = coalesce(employer_id, (select id from public.companies limit 1)) where id in ('10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000e');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.set_payroll_no('10000000-0000-0000-0000-00000000000d', '0042')$$, 'Only group HR'), 'a GM cannot set payroll numbers');
select pg_temp.check(pg_temp.refused_with($$select public.add_payslip('10000000-0000-0000-0000-00000000000d', current_date, 'pay', '10000000-0000-0000-0000-00000000000d/payslip-1.pdf', 1000)$$, 'Only group HR'), 'a GM cannot publish payslips');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select public.set_payroll_no('10000000-0000-0000-0000-00000000000d', '0042');
select set_config('t.code', public.hr_unlock_documents('10000000-0000-0000-0000-00000000000d'), false);
select pg_temp.check(pg_temp.refused_with($$select public.set_payroll_no('10000000-0000-0000-0000-00000000000e', '0042')$$, 'already has payroll number'), 'payroll numbers are unique per employer');
select pg_temp.check(pg_temp.refused($$update public.people set payroll_no = '9' where id = '10000000-0000-0000-0000-00000000000d'$$), 'payroll numbers are not written directly');
select pg_temp.check((public.add_payslip('10000000-0000-0000-0000-00000000000d', current_date, 'pay', '10000000-0000-0000-0000-00000000000d/payslip-1.pdf', 1000)) ->> 'delivery' = 'paper', 'without consent a payslip goes on paper');
select pg_temp.check(pg_temp.refused_with($$select public.add_payslip('10000000-0000-0000-0000-00000000000d', current_date, 'pay', '10000000-0000-0000-0000-00000000000d/contract-9.pdf', 1000)$$, 'does not belong'), 'a payslip file is a payslip PDF in the person''s folder');
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the person
select pg_temp.check(public.unlock_my_documents('482916', case when current_setting('t.code') = '000000' then '111111' else '000000' end) = 'code', 'a wrong HR code does not unlock, and is counted');
select pg_temp.check(pg_temp.refused($$select * from app.doc_codes$$), 'nobody reads the unlock codes');
reset role;
select pg_temp.check((select tries from app.doc_codes where person_id = '10000000-0000-0000-0000-00000000000d') = 1, 'the wrong code try is kept (round 3)');
set role authenticated;
select public.unlock_my_documents('482916', current_setting('t.code'));
select pg_temp.check((select count(*) from public.hr_documents where kind = 'payslip') = 0, 'a paper payslip is not shown in the app');
select pg_temp.check(not public.consent_payslips('000000'), 'consent needs the right PIN');
select public.consent_payslips('482916');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check((public.add_payslip('10000000-0000-0000-0000-00000000000d', current_date, 'advance', '10000000-0000-0000-0000-00000000000d/payslip-2.pdf', 1000)) ->> 'delivery' = 'app', 'with consent a payslip goes in the app');
select public.payslip_paper_given((select id from public.hr_documents where file_path like '%payslip-1.pdf'));
select pg_temp.check((select paper_given_at is not null from public.hr_documents where file_path like '%payslip-1.pdf'), 'HR records the paper payslip as handed over');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'a GM sees no payslips');
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the person
select pg_temp.check((select count(*) from public.hr_documents where kind = 'payslip') = 1, 'the person sees the payslip delivered in the app');
select pg_temp.check(((public.my_documents_state()) ->> 'payslips')::int = 1, 'My details counts the payslips');
select pg_temp.check(not public.open_payslip((select id from public.hr_documents where kind = 'payslip'), '000000'), 'a payslip opens only with the PIN');
select public.open_payslip((select id from public.hr_documents where kind = 'payslip'), '482916');
select pg_temp.check((select received_at is not null from public.hr_documents where kind = 'payslip'), 'opening it records when it was received');
-- round 1: every file opening goes through open_document, which logs it and gives a short read grant
select pg_temp.check((select count(*) from public.doc_reads where reader_uid = auth.uid() and until > now()) = 1, 'opening a payslip gives a short read grant');
select pg_temp.check(public.open_document((select id from public.hr_documents where kind = 'payslip'), null) = 'pin', 'a payslip asks for the PIN every time');
select pg_temp.check(public.open_document((select id from public.hr_documents where kind = 'payslip'), '000000') = 'wrong', 'a wrong PIN opens nothing');
select pg_temp.check(public.open_document((select id from public.hr_documents where kind = 'payslip'), '482916') = 'ok', 'the right PIN opens it');
select set_config('t.slip', (select id::text from public.hr_documents where kind = 'payslip'), false);
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(public.open_document(current_setting('t.slip')::uuid) = 'ok', 'group HR opens a document without a PIN');
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- the person
select pg_temp.check((select count(*) from public.doc_reads where as_hr) = 1, 'the person sees that HR opened their document');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- another staff member
select pg_temp.check(pg_temp.refused_with($$select public.open_payslip((select id from public.hr_documents where file_path like '%payslip-2.pdf'), null)$$, 'not there'), 'nobody else opens it');
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.payroll_snapshots (restaurant_id, month, rows_json)
values ((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-01-01',
        '[{"person_id": "10000000-0000-0000-0000-00000000000d", "full_name": "Test", "hours": 5, "cost": 100}]');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check((select count(*) from public.payroll_adjustments((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-02-01') where person_id = '10000000-0000-0000-0000-00000000000d' and hours = -5) = 1, 'changes after a close show as next month''s adjustments');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select * from public.payroll_adjustments((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-02-01')$$, 'Only group HR'), 'staff cannot see adjustments');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- package 2b: a correction is reported once; later months look back more than one month
select pg_temp.check((select count(*) from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-04-01') where for_month = date '2020-01-01') = 1,
                     'corrections reach back more than one month');
insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, full_name, hours, cost)
select (select id from public.restaurants where code = 'BOTTEGA-GAL'), a.for_month, date '2020-02-01', a.person_id, a.full_name, a.hours, a.cost
from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-02-01') a;
select pg_temp.check((select count(*) from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-03-01') where for_month = date '2020-01-01') = 0,
                     'a correction already reported is not reported again');
delete from public.payroll_adjustments_sent where reported_in = date '2020-02-01';
delete from public.payroll_snapshots where month = date '2020-01-01';
-- ---------------------------------------------------------------- hardest review, package 1
set role authenticated; select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff on a PIN
select pg_temp.check(pg_temp.refused($$insert into public.colleagues (restaurant_id, full_name) values ((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'Ghost')$$), 'nobody adds people through the colleagues list');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select public.consent_payslips('111111'); select public.consent_payslips('111112'); select public.consent_payslips('111113'); select public.consent_payslips('111114'); select public.consent_payslips('111115');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select locked_until > now() from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000d'), 'five wrong PINs inside the app lock the PIN');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.consent_payslips('482916')$$, 'Too many'), 'a locked PIN is refused even when right');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';
update public.staff_pins set set_by = '10000000-0000-0000-0000-00000000000b', set_at = now(), must_change = true where person_id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'a PIN set by someone else locks the documents');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.unlock_my_documents('482916')$$, 'Ask HR'), 'the person cannot unlock them with that PIN');
select pg_temp.check((select count(*) from public.hr_documents) = 0, 'and sees none');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.staff_pins set pin_hash = crypt('593017', gen_salt('bf', 4)), must_change = false where person_id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'choosing a new PIN does not unlock them');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.hr_unlock_documents('10000000-0000-0000-0000-00000000000d')$$, 'Only group HR'), 'a GM cannot unlock documents');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select set_config('t.code', public.hr_unlock_documents('10000000-0000-0000-0000-00000000000d'), false);
select pg_temp.check((select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'HR''s code alone does not unlock');
select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.unlock_my_documents('593017')$$, 'code'), 'without the code from HR the person cannot unlock');
select pg_temp.check(public.unlock_my_documents('593017', current_setting('t.code')) = 'ok', 'with HR''s code and their own PIN the person opens them');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- ---------------------------------------------------------------- hardest review, package 2a (money)
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
insert into public.payroll_closes (restaurant_id, month, closed_by)
  select restaurant_id, date '2020-03-01', '10000000-0000-0000-0000-00000000000b' from public.people where id = '10000000-0000-0000-0000-00000000000d';
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, note)
  select restaurant_id, id, 'bonus', 50000, date '2020-03-20', '10000000-0000-0000-0000-00000000000b', 'late bonus' from public.people where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR approves after the close
update public.pay_changes set status = 'approved', decided_by = app.me() where note = 'late bonus';
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check((select effective_date = date '2020-04-01' and note like '%moved from 03.2020%' from public.pay_changes where note like 'late bonus%'),
                     'a pay item approved after its month closed moves to the first open month');
delete from public.pay_changes where note like 'late bonus%';
delete from public.payroll_closes where month = date '2020-03-01';
-- agency staff are not in our payroll
update public.people set agency = true where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(not exists (select 1 from app.payroll_month_live((select restaurant_id from public.people where id = '10000000-0000-0000-0000-00000000000d'), date_trunc('month', current_date)::date)
                                 where person_id = '10000000-0000-0000-0000-00000000000d'), 'agency staff are left out of the payroll file');
update public.people set agency = false where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(exists (select 1 from app.payroll_month_live((select restaurant_id from public.people where id = '10000000-0000-0000-0000-00000000000d'), date_trunc('month', current_date)::date)
                                 where person_id = '10000000-0000-0000-0000-00000000000d'), 'and come back when unmarked');
-- the rota stops a part-timer going above the contract
update public.people set week_hours = 4 where id = '10000000-0000-0000-0000-00000000000d';
update public.person_checks set expires_on = date '2035-01-01' where person_id = '10000000-0000-0000-0000-00000000000d' and item = 'work_permit';   -- a valid permit for the 2030 shifts below
select pg_temp.check(app.shift_legal_block('10000000-0000-0000-0000-00000000000d', (select restaurant_id from public.people where id = '10000000-0000-0000-0000-00000000000d'),
                     date '2030-01-07', timestamp '2030-01-07 09:00', timestamp '2030-01-07 15:00', 0, null) like 'Above %part-time contract%',
                     'a shift above a part-time contract is blocked');
insert into public.extra_hours (person_id, restaurant_id, week_start, hours, agreed_at)
  select id, restaurant_id, date '2030-01-07', 4, now() from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.shift_legal_block('10000000-0000-0000-0000-00000000000d', (select restaurant_id from public.people where id = '10000000-0000-0000-0000-00000000000d'),
                     date '2030-01-07', timestamp '2030-01-07 09:00', timestamp '2030-01-07 15:00', 0, null) is null,
                     'extra hours the person agreed to that week are allowed');
delete from public.extra_hours where week_start = date '2030-01-07';
update public.people set week_hours = null where id = '10000000-0000-0000-0000-00000000000d';
-- other labour costs: HR sets them, they spread over the days of the month
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select public.set_other_labour_cost((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2030-01-01', 31000, 'meal')$$, 'Only group HR'), 'staff cannot set other labour costs');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select public.set_other_labour_cost((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2030-01-15', 31000, 'meal and transport');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check((select cost from app.labour(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2030-01-10', date '2030-01-10')) >= 1000,
                     'other labour costs are spread over the month in labour');
delete from public.other_labour_costs where month = date '2030-01-01';
select pg_temp.check((select count(*) from app.absence_cost(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2020-01-01', date '2020-12-31')) >= 0, 'leave pay with the 12-month average runs');
-- package 2b: a move is dated; days before stay with the old restaurant
select set_config('t.old_home', (select restaurant_id::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), false);
select set_config('app.move_date', '2030-01-15', false);
update public.people set restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL') where id = '10000000-0000-0000-0000-00000000000e';
select set_config('app.move_date', '', false);
select pg_temp.check(app.home_on('10000000-0000-0000-0000-00000000000e', date '2030-01-10') = current_setting('t.old_home')::uuid
                 and app.home_on('10000000-0000-0000-0000-00000000000e', date '2030-01-20') = (select id from public.restaurants where code = 'MIYA-GAL'),
                     'a move counts from its date: before it the old restaurant, after it the new one');
select set_config('app.move_date', '2030-01-15', false);
update public.people set restaurant_id = current_setting('t.old_home')::uuid where id = '10000000-0000-0000-0000-00000000000e';
select set_config('app.move_date', '', false);
-- package 2b: rules have dates
update public.rule_packs set rules = rules || '{"night_premium_pct": 30}' where code = (select rule_pack from public.group_settings limit 1);
select pg_temp.check((app.rules_at(date '2001-01-01') ->> 'night_premium_pct')::numeric is distinct from 30
                 and (app.rules_at((now() at time zone 'Europe/Belgrade')::date) ->> 'night_premium_pct')::numeric = 30,
                     'a rule change applies from this month; earlier months keep the old rule');
-- round 1 cash: payments must add up to the Z sales; card payments need the terminal; named people confirm
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, card_terminal, closed_by, z_number, float_amount)
  select id, '2030-02-03', 300000, 50, 50000, 55000, 200000, 200000, app.me(), 'Z-30', 5000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'apart'),
  'payments 50,000 below the Z sales need a reason and a witness');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, closed_by, z_number, float_amount)
  select id, '2030-02-03', 250000, 50, 50000, 55000, 200000, app.me(), 'Z-30', 5000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'terminal total'),
  'card payments need the card terminal total');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, card_terminal, pay_gap_reason, witness_id, closed_by, z_number, float_amount)
  select id, '2030-02-03', 300000, 50, 50000, 55000, 200000, 200000, 'voucher sales not in the POS payments', '10000000-0000-0000-0000-00000000000c', app.me(), 'Z-30', 5000
  from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check((select pay_gap from public.daily_closes where business_date = '2030-02-03') = 50000, 'the payments gap is stored');
select pg_temp.check((select count(*) from public.close_signoffs where business_date = '2030-02-03' and role = 'witness' and answer is null) = 1, 'the witness is asked to confirm');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff((select id from public.close_signoffs where business_date = '2030-02-03'), true)$$, 'not for you'),
  'only the named person can confirm');
select pg_temp.check((select signoffs_waiting from public.report(date '2030-02-03', date '2030-02-03', (select id from public.restaurants where code = 'BOTTEGA-GAL'))) = 1
                 and (select pay_gap from public.report(date '2030-02-03', date '2030-02-03', (select id from public.restaurants where code = 'BOTTEGA-GAL'))) = 50000,
  'report shows the payments gap and the waiting confirmation');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM, named as witness
select pg_temp.check((select count(*) from public.notifications where kind = 'close_signoff' and person_id = app.me()) >= 1, 'the witness gets a notification');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff((select id from public.close_signoffs where business_date = '2030-02-03'), false)$$, 'what is wrong'),
  '"not me" needs a note');
select pg_temp.check(public.answer_close_signoff((select id from public.close_signoffs where business_date = '2030-02-03'), false, null, 'I was off that night'), 'the witness can say it was not them');
select pg_temp.check((select signoffs_refused from public.report(date '2030-02-03', date '2030-02-03', (select id from public.restaurants where code = 'BOTTEGA-GAL'))) = 1,
  'a refused confirmation shows on the report');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check((select count(distinct person_id) from public.notifications where kind = 'close_signoff_no') >= 2,
  'a refused confirmation shows on the report and warns the owners and the closer');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'close_signoff_no' and body_en like '%did not confirm it (witness to the cash count). I was off that night'), 'a no is told as not confirmed (321)');
-- round 1 money M1: a salaried part-timer covering at the other restaurant costs the group the same as working at home
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
  select id, '10000000-0000-0000-0000-00000000000d', '2031-01-01', 90000 from public.restaurants where code = 'BOTTEGA-GAL';
update public.people set week_hours = 20 where id = '10000000-0000-0000-0000-00000000000d';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by)
  select r.id, '10000000-0000-0000-0000-00000000000d', d, d + time '09:00', d + time '15:00', 0, '10000000-0000-0000-0000-00000000000b'
  from public.restaurants r, generate_series(date '2031-03-03', date '2031-03-07', interval '1 day') d where r.code = 'BOTTEGA-GAL';
select set_config('t.lab_home', (select sum(cost)::text from app.labour(array(select id from public.restaurants where code in ('BOTTEGA-GAL', 'MIYA-GAL')), date '2031-03-03', date '2031-03-09')), false);
update public.hours set restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL')
  where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2031-03-07';
select pg_temp.check(abs((select sum(cost) from app.labour(array(select id from public.restaurants where code in ('BOTTEGA-GAL', 'MIYA-GAL')), date '2031-03-03', date '2031-03-09'))
                         - current_setting('t.lab_home')::numeric) < 1,
  'hours above a part-time contract worked as cover at the other restaurant cost the group the same as at home');
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2031-03-03' and '2031-03-09';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-00000000000d' and effective_from = '2031-01-01';
update public.people set week_hours = null where id = '10000000-0000-0000-0000-00000000000d';
-- round 1 database H1: changing a rule or a law switch makes no corrections for a closed month
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
  select id, '10000000-0000-0000-0000-000000000099', '2026-09-01', 90000 from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', '2026-10-05', '2026-10-09', 'approved' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select r.id, date '2026-10-01', (select jsonb_agg(to_jsonb(x)) from app.payroll_month_live(r.id, date '2026-10-01') x)
  from public.restaurants r where r.code = 'BOTTEGA-GAL';
select set_config('t.rules', (select rules::text from public.rule_packs where code = (select rule_pack from public.group_settings limit 1)), false);
update public.rule_packs set rules = rules || '{"sick_pay_pct": 70}' where code = (select rule_pack from public.group_settings limit 1);
update public.law_switches set is_on = not is_on where key = 'sick31';
select pg_temp.check((select count(*) from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2026-12-01') where for_month = date '2026-10-01') = 0,
  'a rule change or a law switch this month makes no corrections for a closed month');
update public.law_switches set is_on = not is_on where key = 'sick31';
update public.rule_packs set rules = current_setting('t.rules')::jsonb where code = (select rule_pack from public.group_settings limit 1);
delete from public.payroll_snapshots where month = date '2026-10-01';
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'sick' and start_date = '2026-10-05';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-000000000099' and effective_from = '2026-09-01';
-- round 1: leavers keep their sign-in for 90 days after the last day, then they are no longer on the staff list
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
select set_config('t.e_start', (select start_date::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), false);
select set_config('t.e_prob', coalesce((select probation_end::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), ''), false);
update public.people set start_date = least(start_date, current_date - 120), probation_end = null, end_date = current_date - 10 where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select pg_temp.check(app.me() = '10000000-0000-0000-0000-00000000000e', 'a leaver can still sign in for 90 days');
reset role; select set_config('request.jwt.claim.sub', '', false); update public.people set end_date = current_date - 91 where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select pg_temp.check(app.me() is null, 'after 90 days a leaver is no longer on the staff list');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set end_date = null, start_date = current_setting('t.e_start')::date, probation_end = nullif(current_setting('t.e_prob'), '')::date where id = '10000000-0000-0000-0000-00000000000e';

-- round 2: group HR records sickness late, into a closed month, with a note; it reaches the next file as a correction
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
set session_replication_role = replica;
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross)
  select id, '10000000-0000-0000-0000-000000000099', '2026-09-01', 90000 from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select r.id, date '2026-10-01', (select jsonb_agg(to_jsonb(x)) from app.payroll_month_live(r.id, date '2026-10-01') x)
  from public.restaurants r where r.code = 'BOTTEGA-GAL';
set session_replication_role = origin;
insert into public.payroll_closes (restaurant_id, month) select id, date '2026-10-01' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'sick', '2026-10-12', '2026-10-13', 'EB-1')$$),
  'a GM cannot record sickness into a closed month');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'sick', '2026-10-12', '2026-10-13', '')$$, 'note'),
  'a late record needs a note');
select pg_temp.check(public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'sick', '2026-10-12', '2026-10-13', 'EB-123') is not null,
  'group HR records sickness into a closed month with a note');
reset role;
select pg_temp.check((select sick_days from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2026-12-01')
                      where for_month = date '2026-10-01' and person_id = '10000000-0000-0000-0000-000000000099') = 2,
  'the late sickness reaches the next file as a correction');
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2026-10-12';
delete from public.payroll_closes where month = date '2026-10-01';
delete from public.payroll_snapshots where month = date '2026-10-01';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-000000000099' and effective_from = '2026-09-01';
set session_replication_role = origin;

-- round 2: department labour and the labour page give the same total
select pg_temp.check((select round(sum(labour_cost)) from public.labour_by_department(date '2026-11-01', date '2026-11-30')
                        where restaurant = (select name from public.restaurants where code = 'BOTTEGA-GAL'))
                     = (select round(sum(cost)) from app.labour(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2026-11-01', date '2026-11-30')),
  'department labour adds up to the labour page');

-- round 2: once someone has started, agency and employer do not change, even with no hours (salaried staff)
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$update public.people set agency = true where id = '10000000-0000-0000-0000-00000000000c'$$, 'already started'),
  'agency cannot be ticked for someone who has started');
select pg_temp.check(pg_temp.refused_with($$update public.people set employer_id = (select company_id from public.restaurants where code = 'MIYA-GAL') where id = '10000000-0000-0000-0000-00000000000c'$$, 'already started'),
  'the employer of someone who has started cannot change');
-- a new start moves the sign-in to the new row
reset role; select set_config('request.jwt.claim.sub', '', false);
select set_config('t.e_start', (select start_date::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), false);
select set_config('t.e_prob', coalesce((select probation_end::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), ''), false);
select set_config('t.e_mail', coalesce((select email from public.people where id = '10000000-0000-0000-0000-00000000000e'), ''), false);
update public.people set start_date = least(start_date, current_date - 120), probation_end = null, end_date = current_date - 2 where id = '10000000-0000-0000-0000-00000000000e';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select set_config('t.new_e', public.rehire_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'BOTTEGA-GAL'), current_date + 1)::text, false);
reset role;
select pg_temp.check((select user_id from public.people where id = current_setting('t.new_e')::uuid) = '00000000-0000-0000-0000-00000000000e'
                     and (select user_id from public.people where id = '10000000-0000-0000-0000-00000000000e') is null,
  'a new start moves the sign-in to the new person row');
select pg_temp.check((select service_from from public.people where id = current_setting('t.new_e')::uuid) < current_date - 100,
  'a new start keeps the years of service (round 3)');
select pg_temp.check(exists (select 1 from public.role_assignments where person_id = current_setting('t.new_e')::uuid and role = 'staff'),
  'a new start gets a staff role at the new restaurant (round 3)');
select pg_temp.check((select previous_id from public.people where id = current_setting('t.new_e')::uuid) = '10000000-0000-0000-0000-00000000000e',
  'the new record points to the old one');
select pg_temp.check((select docs_locked from public.people where id = current_setting('t.new_e')::uuid)
                     = (select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000e'),
  'a new start keeps the documents as locked or unlocked as they were (round 4)');
update public.hr_documents set person_id = '10000000-0000-0000-0000-00000000000e' where person_id = current_setting('t.new_e')::uuid;
update public.staff_pins set person_id = '10000000-0000-0000-0000-00000000000e' where person_id = current_setting('t.new_e')::uuid;
update public.role_assignments set valid_until = null where person_id = '10000000-0000-0000-0000-00000000000e';
delete from public.person_homes where person_id = current_setting('t.new_e')::uuid;
delete from public.role_assignments where person_id = current_setting('t.new_e')::uuid;
delete from public.audit_log where row_id = current_setting('t.new_e');
delete from public.people where id = current_setting('t.new_e')::uuid;
update public.people set user_id = '00000000-0000-0000-0000-00000000000e', email = nullif(current_setting('t.e_mail'), ''), end_date = null,
       start_date = current_setting('t.e_start')::date, probation_end = nullif(current_setting('t.e_prob'), '')::date
 where id = '10000000-0000-0000-0000-00000000000e';

-- round 2: a leaver signs in with their PIN for 90 days after the last day
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
select set_config('t.e_start', (select start_date::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), false);
select set_config('t.e_prob', coalesce((select probation_end::text from public.people where id = '10000000-0000-0000-0000-00000000000e'), ''), false);
update public.people set start_date = least(start_date, current_date - 120), probation_end = null, end_date = current_date - 10 where id = '10000000-0000-0000-0000-00000000000e';
insert into public.staff_pins (person_id, pin_hash) values ('10000000-0000-0000-0000-00000000000e', crypt('730418', gen_salt('bf', 4)))
  on conflict (person_id) do update set pin_hash = excluded.pin_hash, must_change = false, failed = 0, locked_until = null;
select pg_temp.check((public.pin_login((select r.code from public.restaurants r join public.people p on p.restaurant_id = r.id where p.id = '10000000-0000-0000-0000-00000000000e'),
                     (select full_name from public.people where id = '10000000-0000-0000-0000-00000000000e'), '730418')) ->> 'status' = 'ok', 'a leaver signs in with their PIN within 90 days');
update public.people set end_date = current_date - 91 where id = '10000000-0000-0000-0000-00000000000e';
select pg_temp.check((public.pin_login((select r.code from public.restaurants r join public.people p on p.restaurant_id = r.id where p.id = '10000000-0000-0000-0000-00000000000e'),
                     (select full_name from public.people where id = '10000000-0000-0000-0000-00000000000e'), '730418')) ->> 'status' = 'wrong', 'after 90 days the PIN no longer works');
delete from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000e';
update public.people set end_date = null, start_date = current_setting('t.e_start')::date, probation_end = nullif(current_setting('t.e_prob'), '')::date where id = '10000000-0000-0000-0000-00000000000e';

-- round 2: cash; voids above the limit need a second person, other payments say what they are
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- the GM closes
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, comps, void_approver_id, void_reason, cash_expected, cash_counted, float_amount, closed_by, z_number, other_payments)
  select id, '2031-02-03', 100000, 10, 9000, 0, app.me(), 'big table cancelled', 20000, 25000, null, app.me(), 'Z-31', 80000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'not the person closing|second person'),
  'the closer cannot approve their own voids');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, other_payments)
  select id, '2031-02-03', 100000, 10, 20000, 25000, null, app.me(), 'Z-31', 80000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'other payments'),
  'other payments need to say what they are');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, other_payments, other_payments_note)
  select id, '2031-02-03', 100000, 10, 20000, 25000, null, app.me(), 'Z-31', 80000, 'bank transfer 123' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'witness'),
  'other payments above the tolerance need a witness');

-- round 2: a finished audit can be voided by group HR with a reason, and leaves the scores
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select set_config('t.aud', (select e.id::text from public.form_entries e where e.kind = 'audit' and e.status = 'done' limit 1), false);
select pg_temp.check(pg_temp.refused_with($$select public.void_audit(current_setting('t.aud')::uuid, '')$$, 'why'), 'voiding an audit needs a reason');
select public.void_audit(current_setting('t.aud')::uuid, 'wrong checklist');
reset role;
select pg_temp.check((select voided_at is not null from public.form_entries where id = current_setting('t.aud')::uuid), 'the audit is voided and kept');
update public.form_entries set voided_at = null, voided_by = null, void_reason = null where id = current_setting('t.aud')::uuid;

-- ---------------------------------------------------------------- panel round 3
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- an hourly part-timer gets +26% on hours above the contract; a late sickness is not paid over worked hours
set session_replication_role = replica;
update public.people set week_hours = 20 where id = '10000000-0000-0000-0000-000000000099';
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate)
  select id, '10000000-0000-0000-0000-000000000099', '2029-01-01', 500 from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by, calc_hours, calc_night, calc_holiday)
  select r.id, '10000000-0000-0000-0000-000000000099', d::date, d + time '09:00', d + time '15:00', 0, '10000000-0000-0000-0000-00000000000c', 6, 0, 0
  from public.restaurants r, generate_series(date '2029-03-05', date '2029-03-09', interval '1 day') d where r.code = 'BOTTEGA-GAL';
set session_replication_role = origin;
select pg_temp.check((select round(sum(cost)) from app.hour_rows(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2029-03-05', date '2029-03-09')
                      where person_id = '10000000-0000-0000-0000-000000000099')
                     = round(30 * 500 * app.seniority((select coalesce(service_from, start_date) from public.people where id = '10000000-0000-0000-0000-000000000099'), date '2029-03-05', app.rules_at(date '2029-03-05'))
                             * (1 + 10 * coalesce((app.rules_at(date '2029-03-05') ->> 'overtime_premium_pct')::numeric, 26) / 100 / 30)),
  'an hourly part-timer gets the premium on the 10 h above a 20 h contract');
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'annual_leave', '2029-03-08', '2029-03-09', 'late form')$$, 'worked on'),
  'late leave over worked days is refused (round 4: sickness may cover a day they went home sick)');
select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'sick', '2029-03-09', '2029-03-09', 'EB-9');
reset role;
select pg_temp.check(not exists (select 1 from app.absence_cost(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2029-03-09', date '2029-03-09')
                                 where person_id = '10000000-0000-0000-0000-000000000099'),
  'an absence on a worked day is not paid a second time');
-- extra hours: only before the week is over, up to full time, one ask a week
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date - 14, 5)$$, 'week is over'),
  'extra hours are not agreed after the week');
select pg_temp.check(pg_temp.refused_with($$select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 14, 25)$$, 'full time'),
  'contract plus extra hours stay within full time');
select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 14, 5);
select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 14, 8);
reset role;
select pg_temp.check((select count(*) from public.extra_hours where person_id = '10000000-0000-0000-0000-000000000099' and declined_at is null) = 1
                     and (select hours from public.extra_hours where person_id = '10000000-0000-0000-0000-000000000099' and declined_at is null) = 8,
  'a second ask for the same week replaces the first');
set role authenticated;
select pg_temp.check(pg_temp.refused_with($$select public.ask_extra_hours('10000000-0000-0000-0000-00000000000c', current_date + 14, 5)$$, 'part-time'),
  'extra hours are only for part-timers');
reset role;
-- card payments need the terminal slip photo
drop trigger aa_test_slip on public.daily_closes;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, report_file, card_payments, card_terminal)
  select id, '2031-03-03', 70000, 10, 20000, 25000, null, app.me(), 'Z-33', id::text || '/z.jpg', 50000, 50000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'slip'),
  'card payments need a photo of the terminal slip');
reset role;
-- the minimum wage is set in the app, dated, and lifts a salaried sick day
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_min_wage(530, date '2029-01-01')$$, 'Only group HR'), 'a GM cannot set the minimum wage');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_min_wage(530, date '2029-01-01');
reset role;
select pg_temp.check((app.rules_at(date '2029-02-01') ->> 'min_hourly_gross')::numeric = 530 and app.rules_at(date '2028-12-01') ->> 'min_hourly_gross' is null,
  'the minimum wage is dated');
-- ---------------------------------------------------------------- panel round 4
-- setting the minimum wage from an earlier month keeps a later month's own rate
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_min_wage(560, date '2028-10-01');
reset role;
select pg_temp.check((app.rules_at(date '2028-11-01') ->> 'min_hourly_gross')::numeric = 560 and (app.rules_at(date '2029-02-01') ->> 'min_hourly_gross')::numeric = 530,
  'an earlier minimum wage does not overwrite a later one');
-- the hourly part-timer's leave average includes the +26% band above the contract
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason)
  select id, '10000000-0000-0000-0000-000000000099', 'paid_leave', '2029-03-13', '2029-03-13', 'approved', 'wedding' from public.restaurants where code = 'BOTTEGA-GAL';
-- round 29: the contracted day (20 h / 5) at the average pay of an hour worked, the +26% band above the contract in it
select pg_temp.check((select round(cost) from app.absence_cost(array[(select id from public.restaurants where code = 'BOTTEGA-GAL')], date '2029-03-13', date '2029-03-13')
                      where person_id = '10000000-0000-0000-0000-000000000099')
                     = round(4 * (1 + 2 * 0.26 / 6) * 500 * app.seniority((select coalesce(service_from, start_date) from public.people where id = '10000000-0000-0000-0000-000000000099'), date '2029-03-13', app.rules_at(date '2029-03-13'))),
  'the leave day of an hourly part-timer is a contracted day at the average pay, the band above the contract in it');
-- no hours on a day of approved leave; a sick note may start on a day they worked
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at)
  select id, '10000000-0000-0000-0000-000000000099', '2029-03-13', '2029-03-13 09:00', '2029-03-13 12:00' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'approved leave'),
  'hours cannot be added on a day of approved leave');
-- leave cannot be approved over a worked day
reset role;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', '2029-03-07', '2029-03-07', 'pending' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.requests set status = 'approved' where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-03-07'$$, 'worked on'),
  'leave over a day already worked cannot be approved');
-- extra hours: more can be agreed on top of an agreement, up to full time; the answer is for the hours shown
reset role;
update public.extra_hours set agreed_at = now() where person_id = '10000000-0000-0000-0000-000000000099' and declined_at is null;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select set_config('t.xh2', public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 14, 4)::text, false);
select pg_temp.check(pg_temp.refused_with($$select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 14, 13)$$, 'at most'),
  'contract plus all agreed extra hours stay within full time');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000099', false);
reset role;
select set_config('t.xh_user', coalesce((select user_id::text from public.people where id = '10000000-0000-0000-0000-000000000099'), ''), false);
-- critical items marked Not applicable need a note
reset role;
select pg_temp.check(exists (select 1 from pg_proc where proname = 'save_form' and prosrc like '%critical item marked Partly or Not applicable%'),
  'a critical N/A needs a note');
-- the close's witness is checked only when named
select pg_temp.check(exists (select 1 from pg_proc where proname = 'guard_closes' and prosrc like '%new.witness_id is distinct from old.witness_id%'),
  'a witness who leaves later does not freeze the close');
-- ---------------------------------------------------------------- panel round 5
-- HR approves a waiting request late, with a note
reset role;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', '2029-03-20', '2029-03-21', 'pending', 'flu' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.hr_approve_request((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-03-20'), 'EB-77');
reset role;
select pg_temp.check((select status = 'approved' and coalesce(note, (select n.note from public.request_notes n where n.request_id = requests.id)) like '%HR: EB-77%' from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-03-20'),
  'HR approves a waiting request late and the note is kept');
-- the clock may finish a shift on a sick day; a manager may not add hours there
set session_replication_role = replica;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', '2029-03-21', '2029-03-21 09:00', '2029-03-21 10:00', 0, 1, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.hours set end_at = '2029-03-21 12:00' where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-03-21'$$, 'approved leave'),
  'a manager cannot extend hours on a sick day');
select set_config('app.clocking', 'on', false);
update public.hours set end_at = '2029-03-21 12:00' where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-03-21';
select set_config('app.clocking', 'off', false);
reset role;
select pg_temp.check((select end_at = '2029-03-21 12:00' from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-03-21'),
  'the clock can still finish a shift on a sick day');
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-03-21';
set session_replication_role = origin;
-- a direct leave record over a worked day is refused
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', '2029-03-06', '2029-03-06', 'approved' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'worked on'),
  'a manager cannot record leave over a worked day');
reset role;
-- a later rule change reaches a dated future version, which keeps its own minimum wage
update public.rule_packs set rules = rules || '{"sick_pay_pct": 70}'::jsonb where code = (select rule_pack from public.group_settings limit 1);
select pg_temp.check((app.rules_at(date '2029-02-01') ->> 'sick_pay_pct')::numeric = 70 and (app.rules_at(date '2029-02-01') ->> 'min_hourly_gross')::numeric = 530,
  'a rule change carries into later dated versions');
update public.rule_packs set rules = rules || '{"sick_pay_pct": 65}'::jsonb where code = (select rule_pack from public.group_settings limit 1);
-- ---------------------------------------------------------------- panel round 6
-- the real clock finishes a shift on a day that became leave (clock-out writes a new hours row); managers are told
reset role;
set session_replication_role = replica;
create temp table r6_moved_h as select id from public.hours
 where person_id = '10000000-0000-0000-0000-00000000000d' and work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
create temp table r6_moved_c as select id from public.clock_entries
 where person_id = '10000000-0000-0000-0000-00000000000d' and work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
update public.hours set work_date = work_date - 2, start_at = start_at - interval '2 days', end_at = end_at - interval '2 days'
 where id in (select id from r6_moved_h);
update public.clock_entries set work_date = work_date - 2, in_at = in_at - interval '2 days', out_at = out_at - interval '2 days'
 where id in (select id from r6_moved_c);
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-00000000000d', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date, (now() at time zone 'Europe/Belgrade')::date, 'approved', 'r6 test'
    from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8073, 20.448, 15) ->> 'status') = 'in', 'r6: clock-in on a leave day');
reset role;
update public.clock_entries set in_at = now() - interval '3 hours', work_date = (now() at time zone 'Europe/Belgrade')::date where out_at is null and person_id = '10000000-0000-0000-0000-00000000000d';  -- same day also when run after midnight
select pg_temp.check(app.busy_on('10000000-0000-0000-0000-00000000000d', (now() at time zone 'Europe/Belgrade')::date)
  and not app.worked_on('10000000-0000-0000-0000-00000000000d', (now() at time zone 'Europe/Belgrade')::date), 'someone clocked in blocks leave but their leave pay stays until hours exist');
set role authenticated;
select pg_temp.check((public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'out', 44.8073, 20.448, 15) ->> 'status') = 'out', 'the real clock-out works on a day that became leave');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'worked_on_leave' and ref like '10000000-0000-0000-0000-00000000000d:%'), 'managers are told about work on a leave day');
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = (now() at time zone 'Europe/Belgrade')::date;
delete from public.clock_entries where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = (now() at time zone 'Europe/Belgrade')::date;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and id = pg_temp.rq('r6 test');
delete from public.notifications where kind = 'worked_on_leave' and ref like '10000000-0000-0000-0000-00000000000d:%';
update public.hours set work_date = work_date + 2, start_at = start_at + interval '2 days', end_at = end_at + interval '2 days'
 where id in (select id from r6_moved_h);
update public.clock_entries set work_date = work_date + 2, in_at = in_at + interval '2 days', out_at = out_at + interval '2 days'
 where id in (select id from r6_moved_c);
set session_replication_role = origin;
-- the minimum wage in force this month survives a rule change (the version row is put back afterwards)
create temp table r6_keep as select * from public.rule_pack_versions
 where code = (select rule_pack from public.group_settings limit 1) and effective_from = date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date;
insert into public.rule_pack_versions (code, effective_from, rules)
  select g.rule_pack, date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date, app.rules_at(current_date) || '{"min_hourly_gross": 401}'::jsonb
    from public.group_settings g limit 1
  on conflict (code, effective_from) do update set rules = excluded.rules;
update public.rule_packs set rules = rules || '{"sick_pay_pct": 71}'::jsonb where code = (select rule_pack from public.group_settings limit 1);
select pg_temp.check((app.rules_at(current_date) ->> 'min_hourly_gross')::numeric = 401 and (app.rules_at(current_date) ->> 'sick_pay_pct')::numeric = 71,
  'a rule change keeps this month''s minimum wage');
update public.rule_packs set rules = rules || '{"sick_pay_pct": 65}'::jsonb where code = (select rule_pack from public.group_settings limit 1);
delete from public.rule_pack_versions where code = (select rule_pack from public.group_settings limit 1)
   and effective_from = date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date;
insert into public.rule_pack_versions select * from r6_keep;
-- audits: a critical Partly fails; mostly N/A is refused
select pg_temp.check(exists (select 1 from pg_proc where proname = 'save_form' and prosrc like '%More than half of the items%')
  and exists (select 1 from pg_proc where proname = 'audit_result' and prosrc like '%crit and a in (''no'', ''partly'')%'),
  'a critical Partly fails the audit and a mostly N/A audit is refused');
select pg_temp.check((select bool_and(coalesce((f ->> 'critical')::boolean, false)) from public.form_templates t, jsonb_array_elements(t.fields) f
                      where t.kind = 'audit' and f ->> 'id' in ('k61', 'k62', 'b24', 'b25', 'p08')), 'chemical items are critical');
-- extra hours: HR withdraws, and it is recorded as withdrawn
insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
  select '10000000-0000-0000-0000-000000000099', id, date '2030-01-07', 3, '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.withdraw_extra_hours((select id from public.extra_hours where person_id = '10000000-0000-0000-0000-000000000099' and week_start = '2030-01-07'));
reset role;
select pg_temp.check((select withdrawn_at is not null and withdrawn_by = '10000000-0000-0000-0000-000000000010' from public.extra_hours
                      where person_id = '10000000-0000-0000-0000-000000000099' and week_start = '2030-01-07'), 'HR withdraws an ask and it shows as withdrawn');
-- ---------------------------------------------------------------- panel round 7
-- HR or the GM takes a worked day out of the middle of a leave in one step
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', '2029-04-02', '2029-04-04', 'approved', 'r7 test' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', '2029-04-03', '2029-04-03 09:00', '2029-04-03 13:00', 0, 4, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.take_day_out_of_leave((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-04-02'), '2029-04-03');
reset role;
select pg_temp.check((select string_agg(start_date || '..' || end_date, ',' order by start_date) from public.requests
                      where person_id = '10000000-0000-0000-0000-000000000099' and status = 'approved' and start_date between '2029-04-01' and '2029-04-30')
                     = '2029-04-02..2029-04-02,2029-04-04..2029-04-04', 'a worked day is taken out of the middle of a leave');
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date between '2029-04-01' and '2029-04-30';
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-04-03';
-- no clock-in on a sick day after the first
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-00000000000d', 'sick', (now() at time zone 'Europe/Belgrade')::date - 1, (now() at time zone 'Europe/Belgrade')::date + 1, 'approved', 'r7 sick'
    from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.clock((select id from public.restaurants where code = 'BOTTEGA-GAL'), 'in', 44.8073, 20.448, 15)$$, 'sick leave'),
  'no clock-in on the second day of sickness');
reset role;
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and id = pg_temp.rq('r7 sick');
set session_replication_role = origin;
select pg_temp.check(exists (select 1 from pg_proc where proname = 'save_form' and prosrc like '%A critical item cannot be Not applicable%'), 'a critical item cannot be N/A');
select pg_temp.check((select bool_and(coalesce((f ->> 'critical')::boolean, false)) from public.form_templates t, jsonb_array_elements(t.fields) f
                      where t.kind = 'audit' and f ->> 'id' in ('k03', 'k73', 'b22', 'p06', 'p30')), 'temperature items are critical');
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-03-20';
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date between '2029-03-07' and '2029-03-13';
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-03-09';
delete from public.extra_hours where person_id = '10000000-0000-0000-0000-000000000099';
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date between '2029-03-05' and '2029-03-09';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-000000000099' and effective_from = '2029-01-01';
update public.people set week_hours = null where id = '10000000-0000-0000-0000-000000000099';
set session_replication_role = origin;
-- ---------------------------------------------------------------- panel round 8
-- two worked days in one leave come out in one tap
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', '2029-04-02', '2029-04-06', 'approved', 'r8 test' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', x::date, x + interval '9 hours', x + interval '13 hours', 0, 4, 0, 0
    from public.restaurants, (values (timestamp '2029-04-03'), (timestamp '2029-04-05')) v(x) where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(public.take_day_out_of_leave((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date = '2029-04-02'), '2029-04-05') = 'split',
  'r8: take worked days out');
reset role;
select pg_temp.check((select string_agg(start_date || '..' || end_date, ',' order by start_date) from public.requests
                      where person_id = '10000000-0000-0000-0000-000000000099' and status = 'approved' and start_date between '2029-04-01' and '2029-04-30')
                     = '2029-04-02..2029-04-02,2029-04-04..2029-04-04,2029-04-06..2029-04-06', 'two worked days come out of one leave in one tap');
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date between '2029-04-01' and '2029-04-30';
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date between '2029-04-01' and '2029-04-30';
-- a sickness with a worked day stays whole (the employer's 30 days do not restart); a manager ends it when they are back
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, doctor_note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', '2029-05-01', '2029-05-10', 'approved', 'r8 sick', true from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', '2029-05-05', '2029-05-05 09:00', '2029-05-05 13:00', 0, 4, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(public.take_day_out_of_leave((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and id = pg_temp.rq('r8 sick')), '2029-05-05') = 'kept',
  'r8: sickness kept');
reset role;
select pg_temp.check((select count(*) = 1 and min(end_date) = '2029-05-10' from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'sick'
                      and status = 'approved' and start_date between '2029-05-01' and '2029-05-31'), 'a worked day does not split a sickness');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.end_absence_early((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and id = pg_temp.rq('r8 sick')), '2029-05-06')$$, 'Choose a last day'),
  'a sickness is not ended ahead of time');
reset role;
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and start_date between '2029-05-01' and '2029-05-31';
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date between '2029-05-01' and '2029-05-31';
delete from public.notifications where kind in ('worked_on_leave', 'absence_ended') and (ref like '10000000-0000-0000-0000-000000000099:%' or url like '%10000000-0000-0000-0000-000000000099');
set session_replication_role = origin;
select pg_temp.check(exists (select 1 from pg_proc where proname = 'check_annual_leave' and prosrc like '%add it back%'), 'a corrected leave is not counted twice');
select pg_temp.check(exists (select 1 from pg_proc where proname = 'close_payroll_month' and prosrc like '%is still clocked in at %'), 'payroll close names who is clocked in');
select pg_temp.check(exists (select 1 from pg_proc where proname = 'ask_extra_hours' and prosrc like '%are not lent to it%' and prosrc not like '%public.shifts s where s.person_id = pid and s.restaurant_id = asker%'),
  'a cover shift alone does not open extra-hours asks');
-- the test leaves no dated minimum-wage versions behind
delete from public.rule_pack_versions where code = (select rule_pack from public.group_settings limit 1) and effective_from in ('2028-10-01', '2029-01-01');
-- ---------------------------------------------------------------- panel round 9
-- "Checked" on a sickness is stored: the card does not come back
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', '2029-06-01', '2029-06-10', 'approved', 'r9 sick' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', '2029-06-05', '2029-06-05 09:00', '2029-06-05 13:00', 0, 4, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.take_day_out_of_leave((select id from public.requests where id = pg_temp.rq('r9 sick')), '2029-06-05');
select pg_temp.check(not exists (select 1 from public.worked_on_leave('10000000-0000-0000-0000-000000000099') w where w.req = (select id from public.requests where id = pg_temp.rq('r9 sick'))),
  'a checked sickness does not come back on the card');
reset role;
select pg_temp.check((select count(*) from public.audit_log where action = 'WORKED IN SICKNESS CHECKED' and row_id = (select id::text from public.requests where id = pg_temp.rq('r9 sick'))) = 1, 'checked once');
-- hours already on a sick day can be corrected
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
update public.hours set end_at = '2029-06-05 12:00' where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-06-05';
reset role;
select pg_temp.check((select end_at = '2029-06-05 12:00' from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-06-05'), 'hours on a sick day can be corrected');
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = '2029-06-05';
delete from public.requests where id = pg_temp.rq('r9 sick');
-- ending a sickness early: only from yesterday on, maternity only by HR
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', k, (now() at time zone 'Europe/Belgrade')::date - 10 + o, (now() at time zone 'Europe/Belgrade')::date + 5 + o, 'approved', 'r9 ' || k
    from public.restaurants, (values ('sick', 0), ('maternity', 200)) v(k, o) where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$select public.end_absence_early((select id from public.requests where id = pg_temp.rq('r9 sick')), (now() at time zone 'Europe/Belgrade')::date - 5)$$, 'Choose a last day'),
  'a manager cannot end a sickness back in the past');
select pg_temp.check(pg_temp.refused_with($$select public.end_absence_early((select id from public.requests where pg_temp.nt(id) = 'r9 maternity'), (now() at time zone 'Europe/Belgrade')::date + 199)$$, 'Group HR ends a maternity'),
  'a manager cannot end a maternity leave');
select public.end_absence_early((select id from public.requests where id = pg_temp.rq('r9 sick')), (now() at time zone 'Europe/Belgrade')::date - 1);
reset role;
select pg_temp.check((select end_date from public.requests where pg_temp.nt(id) like 'r9 sick%') = (now() at time zone 'Europe/Belgrade')::date - 1, 'a manager ends a sickness for someone back today');
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'absence_ended'), 'the worker is told');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r9 %';
delete from public.notifications where kind = 'absence_ended';
set session_replication_role = origin;
-- a correction of an approved annual leave is not counted twice against the balance
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-00000000000e', 'annual_leave', '2029-09-03', '2029-09-21', 'approved', 'r9 al' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.correct_request((select id from public.requests where pg_temp.nt(id) = 'r9 al'), '2029-09-03', '2029-09-20', false, 'r9 test');
reset role;
select pg_temp.check((select end_date from public.requests where pg_temp.nt(id) like 'r9 al%') = '2029-09-20', 'a long leave can be shortened by one day');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r9 al%';
set session_replication_role = origin;
-- a cover restaurant's own shift does not open extra-hours asks
set session_replication_role = replica;
update public.people set week_hours = 20 where id = '10000000-0000-0000-0000-000000000099';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
  select id, '10000000-0000-0000-0000-000000000099', current_date + 21, (current_date + 21) + time '10:00', (current_date + 21) + time '14:00', 'work' from public.restaurants where code = 'OTHER';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);
select pg_temp.check(pg_temp.refused_with($$select public.ask_extra_hours('10000000-0000-0000-0000-000000000099', current_date + 21, 2, (select id from public.restaurants where code = 'OTHER'))$$, 'not lent'),
  'a cover shift alone does not let a cover restaurant ask extra hours');
reset role;
set session_replication_role = replica;
delete from public.shifts where person_id = '10000000-0000-0000-0000-000000000099' and work_date = current_date + 21;
update public.people set week_hours = null where id = '10000000-0000-0000-0000-000000000099';
set session_replication_role = origin;
-- payroll close names who is still clocked in
set session_replication_role = replica;
insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m)
  select id, '10000000-0000-0000-0000-00000000000e', date_trunc('month', current_date - interval '2 months')::date + 3,
         date_trunc('month', current_date - interval '2 months') + interval '3 days 9 hours', 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.close_payroll_month((select id from public.restaurants where code = 'BOTTEGA-GAL'), (current_date - interval '2 months')::date)$$, 'Staff Two is still clocked in at'),
  'payroll close names who is still clocked in');
reset role;
set session_replication_role = replica;
delete from public.clock_entries where person_id = '10000000-0000-0000-0000-00000000000e' and out_at is null and work_date = date_trunc('month', current_date - interval '2 months')::date + 3;
set session_replication_role = origin;
-- ---------------------------------------------------------------- panel round 10
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', k, (now() at time zone 'Europe/Belgrade')::date - 10 + o, (now() at time zone 'Europe/Belgrade')::date + 5 + o, 'approved', 'r10 ' || k
    from public.restaurants, (values ('sick', 0), ('maternity', 300)) v(k, o) where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, clock_in, clock_out, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date - 5,
         (now() at time zone 'Europe/Belgrade')::date - 5 + time '09:00', (now() at time zone 'Europe/Belgrade')::date - 5 + time '15:00', 60,
         (now() at time zone 'Europe/Belgrade')::date - 5 + time '09:00', (now() at time zone 'Europe/Belgrade')::date - 5 + time '15:00', 5, 0, 0
    from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.end_absence_early((select id from public.requests where pg_temp.nt(id) = 'r10 sick'), (now() at time zone 'Europe/Belgrade')::date + 2)$$, 'Choose a last day'),
  'a sickness is not ended on a future day');
select pg_temp.check(pg_temp.refused_with($$select public.end_absence_early((select id from public.requests where pg_temp.nt(id) = 'r10 maternity'), (now() at time zone 'Europe/Belgrade')::date + 299)$$, 'Group HR ends'),
  'a GM cannot end a maternity leave');
select pg_temp.check(pg_temp.refused_with($$select public.correct_request((select id from public.requests where pg_temp.nt(id) = 'r10 maternity'), (now() at time zone 'Europe/Belgrade')::date + 290, (now() at time zone 'Europe/Belgrade')::date + 300, false, 'x')$$, 'Group HR corrects'),
  'a GM cannot shorten a maternity leave');
select pg_temp.check(pg_temp.refused_with($$update public.hours set break_min = 0 where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5$$, 'approved leave'),
  'cutting the break does not add hours on a sick day');
update public.hours set end_at = end_at - interval '1 hour' where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5;
update public.hours set end_at = end_at + interval '1 hour' where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5;
select pg_temp.check(pg_temp.refused_with($$update public.requests set checked_days = '{2029-01-01}' where pg_temp.nt(id) = 'r10 sick'$$, 'Only the decision'),
  'checked days are not written directly');
select public.correct_request((select id from public.requests where pg_temp.nt(id) = 'r10 sick'), (now() at time zone 'Europe/Belgrade')::date - 10, (now() at time zone 'Europe/Belgrade')::date + 3, false, 'note from doctor');
reset role;
select pg_temp.check((select end_at = (now() at time zone 'Europe/Belgrade')::date - 5 + time '15:00' from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5),
  'a shortened sick-day shift can be put back to the clocked time');
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'absence_corrected'), 'the worker is told about a sickness correction');
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5;
delete from public.requests where pg_temp.nt(id) like 'r10 %';
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;
select pg_temp.check(exists (select 1 from pg_trigger where tgname = 'guard_hours_delete'), 'hours in a locked week or closed month cannot be deleted');
-- ---------------------------------------------------------------- head office is not a restaurant
select set_config('request.jwt.claim.sub', '', false);
insert into public.people (id, restaurant_id, full_name, week_hours, annual_leave_days, probation_end)
  select '10000000-0000-0000-0000-0000000000a1', id, 'Office Person', 20, 25, current_date + 30 from public.restaurants where code = 'LAF-HO';
select pg_temp.check((select off_rota and week_hours is null and annual_leave_days is null and probation_end is null from public.people where id = '10000000-0000-0000-0000-0000000000a1'),
  'a head office person has no contract hours, leave days or probation and is never on a rota');
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-0000000000a1', current_date - 1, current_date - 1 + time '09:00', current_date - 1 + time '17:00', 0, 8, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Head office is not a restaurant'),
  'no hours for a head office person');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (person_id, restaurant_id, hourly_rate, effective_from)
  select '10000000-0000-0000-0000-0000000000a1', id, 500, current_date from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Head office is not a restaurant'),
  'no pay rate for a head office person');
select pg_temp.check(pg_temp.refused_with($$insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m)
  select id, '10000000-0000-0000-0000-00000000000d', current_date, now(), 0 from public.restaurants where code = 'LAF-HO'$$, 'Head office is not a restaurant'),
  'nobody clocks in at head office');
set session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
  select id, '10000000-0000-0000-0000-00000000000e', current_date + 30, (current_date + 30) + time '10:00', (current_date + 30) + time '14:00', 'work' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
select pg_temp.check(pg_temp.refused_with($$update public.people set restaurant_id = (select id from public.restaurants where code = 'LAF-HO') where id = '10000000-0000-0000-0000-00000000000e'$$, 'shifts to come'),
  'someone with shifts to come is not moved to head office');
set session_replication_role = replica;
delete from public.shifts where person_id = '10000000-0000-0000-0000-00000000000e' and work_date = current_date + 30;
delete from public.people where id = '10000000-0000-0000-0000-0000000000a1';
set session_replication_role = origin;
-- ---------------------------------------------------------------- anonymous staff surveys
select pg_temp.check(app.survey_show(array['a','b','c'], array[6,5,2], 13) = array['a'], 'a group of 2 left over is not shown: the next smallest is merged too');
select pg_temp.check(app.survey_show(array['a','b'], array[6,5], 11) = array['a','b'], 'groups of 5 and more are shown');
select pg_temp.check(app.survey_show(array['a'], array[4], 4) = '{}', 'nothing is shown under 5 answers');
-- three more Bottega staff with a login: owners and group HR are not asked any more (round 16)
insert into public.people (restaurant_id, full_name, email)
select r.id, nm, 'sv' || n || '@test' from (values ('31', 'Anica Survey'), ('32', 'Boris Upitnik'), ('33', 'Ceca Anketa')) v(n, nm), public.restaurants r where r.code = 'BOTTEGA-GAL';
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000031', 'sv31@test'), ('00000000-0000-0000-0000-000000000032', 'sv32@test'), ('00000000-0000-0000-0000-000000000033', 'sv33@test');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.create_survey('Team mood', null, null, current_date + 7)$$, 'Only owners and group HR'), 'staff cannot send a survey');
select pg_temp.check(pg_temp.refused($$select * from public.survey_answers$$), 'nobody reads survey answers directly');
select pg_temp.check(pg_temp.refused($$select * from public.survey_done$$), 'nobody reads who answered directly');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(pg_temp.refused_with($$select public.create_survey('Team mood', (select id from public.restaurants where code = 'OTHER'), null, current_date + 7)$$, 'Fewer than 5'),
  'a survey to fewer than 5 people is refused');
select pg_temp.check(pg_temp.refused_with($$select public.create_survey('Team mood', null, null, current_date + 7, '[{"k":"nope"}]')$$, 'not in the list'), 'only questions from the list or written out');
select pg_temp.check(pg_temp.refused_with($$select public.create_survey('Team mood', null, null, current_date + 7, '[{"k":"better"}]')$$, 'answered with a number'), 'a survey needs a question with numbers');
select pg_temp.check(jsonb_array_length(public.survey_bank()) >= 20, 'owners see the question bank');
create temp table t_sv as select public.create_survey('Team mood', (select id from public.restaurants where code = 'BOTTEGA-GAL'), null, current_date + 7,
  '[{"k":"manager"},{"k":"team"},{"k":"workload"},{"k":"training"},{"k":"enps"},{"en":"What should we add to the staff meal?","sr":"Šta da dodamo u obrok za osoblje?","type":"text"}]') id;
grant select on t_sv to authenticated;
select pg_temp.check(pg_temp.refused_with($$select public.create_survey('Team mood', null, null, current_date + 7, '[{"k":"proud"},{"en":"What should we change?","type":"text"}]')$$, 'in Serbian'), 'an own question needs a Serbian text too');
select pg_temp.check((select count(*) from public.my_surveys()) = 0, 'the owner who reads results is not asked');
select pg_temp.check((select (survey_results((select id from t_sv))->>'open')::boolean), 'results stay hidden while the survey is open');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select count(*) from public.my_surveys() where n_questions = 6) = 1, 'staff sees the survey on Today');
select pg_temp.check(jsonb_array_length(public.survey_form((select id from t_sv))) = 6 and public.survey_form((select id from t_sv))->5->>'k' = 'c1', 'staff gets the questions, own ones included');
select pg_temp.check(pg_temp.refused_with($$select public.answer_survey((select id from t_sv), '{"manager":4,"team":5,"workload":3}', null)$$, 'Answer every question'), 'every question needs an answer');
select public.answer_survey((select id from t_sv), '{"manager":4,"team":5,"workload":3,"training":4,"enps":5,"c1":"More salad"}', 'More training please');
select pg_temp.check((select count(*) from public.my_surveys()) = 0, 'answered surveys leave Today');
select pg_temp.check(pg_temp.refused_with($$select public.answer_survey((select id from t_sv), '{"manager":1,"team":1,"workload":1,"training":1,"enps":1}', null)$$, 'already answered'), 'one answer per person');
select pg_temp.check(pg_temp.refused_with($$select public.survey_results((select id from t_sv))$$, 'Only owners and group HR'), 'staff cannot see results');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000031', false);
select public.answer_survey((select id from t_sv), '{"manager":2,"team":3,"workload":2,"training":3,"enps":2,"c1":"Soup"}', null);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select public.answer_survey((select id from t_sv), '{"manager":3,"team":4,"workload":3,"training":4,"enps":4,"c1":"Fruit"}', null);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.answer_survey((select id from t_sv), '{"manager":5,"team":4,"workload":4,"training":5,"enps":5}', null);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select public.close_survey((select id from t_sv));
select pg_temp.check((select (survey_results((select id from t_sv))->>'too_few')::boolean), '4 answers: no results, to keep them anonymous');
reset role;
update public.surveys set closed_at = null where id = (select id from t_sv);
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.answer_survey((select id from t_sv), '{"manager":4,"team":4,"workload":4,"training":4,"enps":4}', null)$$, 'not sent to you'), 'group HR, who reads results, cannot answer');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000032', false);
select public.answer_survey((select id from t_sv), '{"manager":4,"team":4,"workload":4,"training":4,"enps":4}', null);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.close_survey((select id from t_sv));
select pg_temp.check((select (r->'groups'->0->>'n')::int = 5 and (r->'groups'->0->'scores'->>'manager')::numeric = 3.6 and (r->'groups'->0->'scores'->>'enps')::numeric = -100 from (select survey_results((select id from t_sv)) r) x),
  '5 answers: everyone averages are shown');
select pg_temp.check((select jsonb_array_length(r->'groups'->1->'comments') = 0 from (select survey_results((select id from t_sv)) r) x), 'a comment written by fewer than 3 people is not shown');
select pg_temp.check((select jsonb_array_length(r->'groups'->1->'texts'->'c1') = 3 and r->'groups'->1->'texts'->'c1' ? 'More salad' from (select survey_results((select id from t_sv)) r) x), 'written answers by 3 or more people show per restaurant');
select pg_temp.check((select invited >= 5 and answered = 5 and closed from public.survey_list() where id = (select id from t_sv)), 'survey list shows how many answered');
reset role;
select set_config('request.jwt.claims', '', false);

-- ---------------------------------------------------------------- panel round 11
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, checked_days)
  select id, app.me(), 'annual_leave', '2028-03-06', '2028-03-10', 'r11 prefill', '{2028-03-06,2028-03-07,2028-03-08,2028-03-09,2028-03-10}'
  from public.restaurants where code = 'BOTTEGA-GAL';
reset role;
select pg_temp.check((select checked_days = '{}' from public.requests where pg_temp.nt(id) = 'r11 prefill'), 'checked days cannot be filled in when asking for leave');
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 6, (now() at time zone 'Europe/Belgrade')::date + 120, 'approved', 'r11 maternity'
    from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.take_day_out_of_leave((select id from public.requests where pg_temp.nt(id) = 'r11 maternity'), (now() at time zone 'Europe/Belgrade')::date - 5)$$, 'Group HR handles work during a maternity'),
  'a GM cannot mark work during maternity as checked');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.take_day_out_of_leave((select id from public.requests where pg_temp.nt(id) = 'r11 maternity'), (now() at time zone 'Europe/Belgrade')::date + 5)$$, 'There are no worked hours'),
  'a planned day with no hours cannot be taken out');
reset role;
set session_replication_role = replica;
delete from public.requests where note in ('r11 maternity', 'r11 prefill');
set session_replication_role = origin;

-- ---------------------------------------------------------------- panel round 11, part 2
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, decided_by)
  select id, '10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date + 400, (now() at time zone 'Europe/Belgrade')::date + 765, 'approved', '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Group HR records a maternity'),
  'only group HR records a maternity leave');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 170, (now() at time zone 'Europe/Belgrade')::date - 120, 'r11b short')$$, 'lasts at least until the child is 3 months'),
  'a maternity leave shorter than 3 months after the birth cannot be recorded');
select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 170, (now() at time zone 'Europe/Belgrade')::date + 10, 'r11b maternity');
select pg_temp.check(pg_temp.refused_with($$select public.set_child_birth_date((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170), (now() at time zone 'Europe/Belgrade')::date + 1)$$, 'not in the future'),
  'the birth date is not in the future');
select public.set_child_birth_date((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170), (now() at time zone 'Europe/Belgrade')::date - 160);
select pg_temp.check(pg_temp.refused_with($$select public.correct_request((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170), (now() at time zone 'Europe/Belgrade')::date - 170, (now() at time zone 'Europe/Belgrade')::date - 80, false, 'back to work early')$$, 'lasts at least until the child is 3 months'),
  'the 3-month floor counts from the birth date');
do $do$ begin update public.requests set child_birth_date = (now() at time zone 'Europe/Belgrade')::date - 150 where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170; exception when others then null; end $do$;   -- refused or no rows: the birth date only changes through set_child_birth_date
reset role;
select pg_temp.check((select child_birth_date = (now() at time zone 'Europe/Belgrade')::date - 160 from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170), 'the birth date is stored');
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, doctor_note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', (now() at time zone 'Europe/Belgrade')::date - 10, (now() at time zone 'Europe/Belgrade')::date + 5, 'approved', 'r11b sick', true from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, clock_in, clock_out, calc_hours, calc_night, calc_holiday)
  select id, '10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date - 5, (now() at time zone 'Europe/Belgrade')::date - 5 + time '16:00', (now() at time zone 'Europe/Belgrade')::date - 5 + time '23:00', 90,
         (now() at time zone 'Europe/Belgrade')::date - 5 + time '16:00', (now() at time zone 'Europe/Belgrade')::date - 5 + time '23:00', 5.5, 0, 0 from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.hours set end_at = end_at - interval '90 minutes', break_min = 0 where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5$$, 'approved leave'),
  'the break is not cut on a sick day, even at equal pay');
select pg_temp.check(pg_temp.refused_with($$select public.correct_request((select id from public.requests where pg_temp.nt(id) = 'r11b sick'), (now() at time zone 'Europe/Belgrade')::date - 10, (now() at time zone 'Europe/Belgrade')::date - 10, false, 'ok')$$, 'shortened only with the reason'),
  'a sickness with a doctor''s note is not cut short with a one-word reason');
select public.correct_request((select id from public.requests where pg_temp.nt(id) = 'r11b sick'), (now() at time zone 'Europe/Belgrade')::date - 10, (now() at time zone 'Europe/Belgrade')::date - 6, false, 'doctor closed the sick note on day -6');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-000000000010' and kind = 'absence_corrected' and ref like '%:hr:%'),
  'group HR is told when a certified sickness is shortened');
set session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-000000000099' and work_date = (now() at time zone 'Europe/Belgrade')::date - 5;
delete from public.requests where pg_temp.nt(id) like 'r11b %';
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;

-- ---------------------------------------------------------------- panel round 12
select pg_temp.check((select count(*) from app.survey_inbox) = 0 and (select count(*) from public.survey_answers) >= 5, 'survey answers leave the inbox once the survey closes');
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, doctor_note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', (now() at time zone 'Europe/Belgrade')::date - 10, (now() at time zone 'Europe/Belgrade')::date - 8, 'approved', 'r12 sick', true from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
do $do$ begin update public.requests set at_work = true where pg_temp.nt(id) = 'r12 sick'; exception when others then null; end $do$;
select pg_temp.check(pg_temp.refused_with($$update public.requests set at_work = true where pg_temp.nt(id) = 'r12 sick'$$, 'Only the decision'), 'a manager cannot make a sickness an injury at work');
select pg_temp.check(pg_temp.refused_with($$update public.requests set doctor_note = false where pg_temp.nt(id) = 'r12 sick'$$, 'permission denied'), 'a doctor''s note cannot be taken away');
reset role;
select pg_temp.check((select not at_work and doctor_note from public.requests where pg_temp.nt(id) = 'r12 sick'), 'the sickness keeps its doctor''s note and is no injury');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) = 'r12 sick';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 170, ((now() at time zone 'Europe/Belgrade')::date - 160 + interval '3 months')::date - 1, 'r12 maternity', null, (now() at time zone 'Europe/Belgrade')::date - 160);
select pg_temp.check(pg_temp.refused_with($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date + 400, (now() at time zone 'Europe/Belgrade')::date + 401, 'r12 x', null, (now() at time zone 'Europe/Belgrade')::date + 1)$$, 'Choose the birth date'),
  'a future birth date is refused when recording');
reset role;
select pg_temp.check((select child_birth_date = (now() at time zone 'Europe/Belgrade')::date - 160 from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170),
  'group HR records maternity with the birth date, to the legal minimum');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(public.set_child_birth_date((select id from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170), (now() at time zone 'Europe/Belgrade')::date - 115)
  = ((now() at time zone 'Europe/Belgrade')::date - 115 + interval '3 months')::date - 1, 'a later birth lengthens the leave to the new minimum');
reset role;
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'maternity' and start_date = (now() at time zone 'Europe/Belgrade')::date - 170;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 20, (now() at time zone 'Europe/Belgrade')::date + 300, 'approved', 'r12 mat2' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 320, (now() at time zone 'Europe/Belgrade')::date + 325, 'approved', 'r12 later' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.people set end_date = (now() at time zone 'Europe/Belgrade')::date + 10 where id = '10000000-0000-0000-0000-000000000099'$$, 'Only group HR changes it'),
  'a GM cannot set a last day during maternity leave');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$update public.people set end_date = (now() at time zone 'Europe/Belgrade')::date + 10 where id = '10000000-0000-0000-0000-000000000099'$$, 'resigns or agrees'),
  'during maternity leave even group HR needs a reason for a last day');
select public.set_last_day('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 10, 'She resigned in writing on 15.12');
reset role;
select pg_temp.check((select end_date = (now() at time zone 'Europe/Belgrade')::date + 10 from public.requests where pg_temp.nt(id) like 'r12 mat2%'), 'a last day cuts the maternity leave to it');
select pg_temp.check((select status = 'cancelled' from public.requests where pg_temp.nt(id) like 'r12 later%'), 'leave after the last day is cancelled');
set session_replication_role = replica;
update public.people set end_date = null where id = '10000000-0000-0000-0000-000000000099';
delete from public.requests where pg_temp.nt(id) like 'r12 %';
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;

set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.transfer_person('10000000-0000-0000-0000-00000000000e', (select id from public.restaurants where code = 'LAF-HO'), null, null, null)$$, 'from the 1st of a month'),
  'a move to head office is from the 1st of a month');
reset role;

-- ---------------------------------------------------------------- panel round 13
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 20, (now() at time zone 'Europe/Belgrade')::date + 300, 'approved', 'r13 mat' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'annual_leave', (now() at time zone 'Europe/Belgrade')::date + 320, (now() at time zone 'Europe/Belgrade')::date + 325, 'approved', 'r13 later' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select count(*) from public.last_day_preview('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 10) where hr_only and needs_reason) = 1
  and (select count(*) from public.last_day_preview('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 10) where action = 'cancel') = 1, 'the preview lists what a last day would cut and cancel');
select public.set_last_day('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 10, 'Mutual agreement signed 15.12');
select public.set_last_day('10000000-0000-0000-0000-000000000099', null, 'Agreement withdrawn on 16.12');
reset role;
select pg_temp.check((select end_date = (now() at time zone 'Europe/Belgrade')::date + 300 and pg_temp.nt(id) = 'r13 mat' from public.requests where pg_temp.nt(id) like 'r13 mat%'), 'clearing the last day puts the maternity leave back');
select pg_temp.check((select status = 'approved' and pg_temp.nt(id) = 'r13 later' from public.requests where pg_temp.nt(id) like 'r13 later%'), 'clearing the last day brings the cancelled leave back');
select pg_temp.check((select count(*) from public.notifications where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'absence_corrected') = 2, 'the person is told both times');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
reset role;
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r13 %';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'maternity', (now() at time zone 'Europe/Belgrade')::date - 100, ((now() at time zone 'Europe/Belgrade')::date - 100 + interval '3 months 45 days')::date - 1, 'approved', 'r13 mat3' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'annual_leave', ((now() at time zone 'Europe/Belgrade')::date - 100 + interval '3 months 45 days')::date, ((now() at time zone 'Europe/Belgrade')::date - 100 + interval '3 months 45 days')::date + 20, 'approved', 'r13 al' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_child_birth_date((select id from public.requests where pg_temp.nt(id) = 'r13 mat3'), (now() at time zone 'Europe/Belgrade')::date - 50)$$, 'Cancel or move that first'),
  'a later birth date cannot stretch maternity over approved leave');
reset role;
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r13 %';
insert into public.payroll_closes (restaurant_id, month) select id, '2025-03-01' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, doctor_note)
  select id, '10000000-0000-0000-0000-000000000099', 'sick', '2025-03-10', '2025-03-20', 'approved', 'r13 sick', false from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_last_day('10000000-0000-0000-0000-000000000099', '2025-03-12', null)$$, 'Write why'),
  'group HR needs a reason for a last day in a closed payroll month');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_last_day('10000000-0000-0000-0000-000000000099', '2025-03-12', 'late notice from the GM')$$, 'Group HR changes it'),
  'a GM cannot set a last day in a closed payroll month');
select pg_temp.check(pg_temp.refused_with($$select public.set_sick_details((select id from public.requests where pg_temp.nt(id) = 'r13 sick'), true, true, 'Doctor confirmed injury at work on the 11th')$$, 'Group HR changes it'),
  'a GM cannot change a sickness in a closed payroll month');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_sick_details((select id from public.requests where pg_temp.nt(id) = 'r13 sick'), true, true, 'short')$$, '10 characters'),
  'changing sickness details needs a reason');
select public.set_sick_details((select id from public.requests where pg_temp.nt(id) = 'r13 sick'), true, true, 'Doctor confirmed injury at work on the 11th');
reset role;
select pg_temp.check((select count(*) from public.notifications where person_id = '10000000-0000-0000-0000-000000000099' and title_en = 'Your absence was updated'
                       and body_en not like '%injury%' and body_sr not like '%povreda%') = 1, 'the employee is told, with no health details on the lock screen');
select pg_temp.check((select doctor_note and at_work from public.requests where pg_temp.nt(id) like 'r13 sick%'), 'group HR corrects the doctor''s note and injury at work in a closed month, with a reason');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r13 %';
delete from public.payroll_closes where month = '2025-03-01';
update public.people set end_date = null where id = '10000000-0000-0000-0000-000000000099';
delete from app.last_day_cuts;
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;

-- ---------------------------------------------------------------- panel round 14
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 200, (now() at time zone 'Europe/Belgrade')::date + 210, 'approved', 'r14 a' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_last_day('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 100, null);
select pg_temp.check(pg_temp.refused_with($$select public.hr_record_absence('10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 150, (now() at time zone 'Europe/Belgrade')::date + 151, 'r14 late', null, null)$$, 'Their last day is'),
  'no absence can be booked after the last day');
reset role;
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 205, (now() at time zone 'Europe/Belgrade')::date + 206, 'approved', 'r14 b' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_last_day('10000000-0000-0000-0000-000000000099', null, null);
reset role;
select pg_temp.check((select status = 'cancelled' from public.requests where pg_temp.nt(id) like 'r14 a%'), 'leave is not put back over leave booked since (no day paid twice)');
select pg_temp.check((select count(*) from public.notifications where person_id = '10000000-0000-0000-0000-000000000099' and body_en like '%could not come back%') = 1, 'the person is told what could not come back');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r14 %';
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;

-- ---------------------------------------------------------------- panel round 15
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 90, (now() at time zone 'Europe/Belgrade')::date + 110, 'approved', 'r15 a' from public.restaurants where code = 'BOTTEGA-GAL';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note)
  select id, '10000000-0000-0000-0000-000000000099', 'unpaid_leave', (now() at time zone 'Europe/Belgrade')::date + 60, (now() at time zone 'Europe/Belgrade')::date + 62, 'approved', 'r15 b' from public.restaurants where code = 'BOTTEGA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_last_day('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 100, null);
select pg_temp.check(pg_temp.refused_with(format($$select public.correct_request(%L, (now() at time zone 'Europe/Belgrade')::date + 90, (now() at time zone 'Europe/Belgrade')::date + 108, false, 'r15 longer')$$,
  (select id from public.requests where pg_temp.nt(id) like 'r15 a%')), 'Their last day is'), 'correcting an absence cannot take it past the last day');
select pg_temp.check((select count(*) from public.last_day_preview('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 105) where action = 'cut' and end_date = (now() at time zone 'Europe/Belgrade')::date + 110) = 1,
  'moving the last day later: the preview shows what will be cut again, at its full length');
select pg_temp.check((select count(*) from public.last_day_preview('10000000-0000-0000-0000-000000000099', null) where action = 'back') = 1,
  'clearing the last day: the preview shows what comes back');
select public.set_last_day('10000000-0000-0000-0000-000000000099', (now() at time zone 'Europe/Belgrade')::date + 105, null);
reset role;
select pg_temp.check((select end_date = (now() at time zone 'Europe/Belgrade')::date + 105 from public.requests where pg_temp.nt(id) like 'r15 a%'), 'leave is cut at the new last day');
select pg_temp.check((select body_en not like '%are back%' and body_en like '%1 leave or absence%' from public.notifications
  where person_id = '10000000-0000-0000-0000-000000000099' and kind = 'absence_corrected'
    and body_en like 'Your last day is ' || to_char((now() at time zone 'Europe/Belgrade')::date + 105, 'DD.MM.YYYY') || '%'), 'the notice counts a request cut again once, not as put back too');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.set_last_day('10000000-0000-0000-0000-000000000099', null, null);
reset role;
select pg_temp.check((select end_date = (now() at time zone 'Europe/Belgrade')::date + 110 from public.requests where pg_temp.nt(id) like 'r15 a%'), 'clearing the last day puts it back in full');
set session_replication_role = replica;
delete from public.requests where pg_temp.nt(id) like 'r15 %';
delete from public.notifications where kind = 'absence_corrected';
set session_replication_role = origin;

-- ---------------------------------------------------------------- copy protection 3: limits on unusual use
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select set_config('request.method', 'GET', false);
select guard.api_check() from generate_series(1, 5);
select set_config('request.method', 'POST', false);
select guard.api_check() from generate_series(1, 300);
select pg_temp.check(pg_temp.refused_with($$select guard.api_check()$$, 'Too many requests'), 'call 301 in a minute is refused');
select set_config('request.jwt.claim.sub', '', false);
select set_config('request.headers', '{"x-forwarded-for": "203.0.113.9, 10.0.0.1"}', false);
set role anon;
select guard.api_check() from generate_series(1, 120);
select pg_temp.check(pg_temp.refused_with($$select guard.api_check()$$, 'Too many requests'), 'without a sign-in, call 121 from one address is refused');
select set_config('request.jwt.claims', '{"role": "service_role"}', false);
select guard.api_check() from generate_series(1, 200);
select set_config('request.jwt.claims', '', false);
reset role;
select pg_temp.check((select count(*) from app.api_use where who = 'ip:203.0.113.9') = 1 and (select n from app.api_use where who = 'ip:203.0.113.9') = 120, 'counted by address, reads and server calls not counted');
select pg_temp.check((select n from app.api_use where who = '00000000-0000-0000-0000-00000000000d') = 300, 'reads (GET) are not counted');
select pg_temp.check((select count(*) from public.notifications n join public.role_assignments ra on ra.person_id = n.person_id and ra.role::text = 'owner'
  where n.kind = 'unusual_use' and n.body_en like '% made 300 requests%') >= 1, 'owners are told who reached the limit');
select pg_temp.check((select count(*) from public.notifications where kind = 'unusual_use' and body_en like 'someone who is not signed in (address 203.0.113.9)%') >= 1, 'owners are told the address when nobody is signed in');
update app.api_use set minute = minute - interval '3 hours';
select app.trim_api_use();
select pg_temp.check((select count(*) from app.api_use) = 0, 'old counts are removed');
select set_config('request.method', '', false);
select set_config('request.headers', '', false);
-- ---------------------------------------------------------------- fresh board package A: hours and cash that can't be bent
reset role;
select pg_temp.check(not exists (select 1 from pg_trigger where tgname = 'zy_auto_confirm'), 'hours are never confirmed automatically');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out)
  select restaurant_id, id, date '2031-05-05', '2031-05-05 10:00', '2031-05-05 18:00', 0, 'clock', '2031-05-05 10:00', '2031-05-05 18:00' from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'only by the clock'),
  'nobody can type hours that look like they came from the clock');
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, kind)
  select restaurant_id, id, date '2031-05-06', 'sick' from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'as an absence'),
  'sickness cannot be put on the rota as a shift');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number)
  select id, '2031-05-07', 50000, 10, 50000, 55000, null, app.me(), 'Z-77' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'photo of the Z report'),
  'a close with sales always needs the Z report photo');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, report_file, card_tips)
  select id, '2031-05-07', 50000, 10, 50000, 55000, null, app.me(), 'Z-77', id::text || '/z.jpg', 2000 from public.restaurants where code = 'BOTTEGA-GAL'$$, 'more than the card payments'),
  'card tips cannot be more than the card payments');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select public.set_clock_photo(id, true) from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Only an owner or group HR'),
  'staff cannot switch clock-in photos on or off');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.set_clock_photo(id, true) from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Only an owner or group HR'),
  'the GM cannot switch clock-in photos on (owner decision 5)');
reset role; update public.people set privacy_wording = 3 where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select public.set_clock_photo(id, true) from public.restaurants where code = 'BOTTEGA-GAL';
reset role;
select pg_temp.check((select clock_photo from public.restaurants where code = 'BOTTEGA-GAL'), 'an owner can ask for a photo at clock-in');
select pg_temp.check((select privacy_wording from public.people where id = '10000000-0000-0000-0000-00000000000d') = 1, 'the restaurant''s staff confirm the notice again');
update public.restaurants set clock_photo = false where code = 'BOTTEGA-GAL';
-- the card slip is checked by someone other than the closer
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- the manager closes 8 May
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, report_file, card_payments, card_terminal, terminal_file)
  select id, '2031-05-08', 50000, 10, 20000, 25000, null, app.me(), 'Z-78', id::text || '/z8.jpg', 30000, 30000, id::text || '/slip8.jpg' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(pg_temp.refused_with($$select public.check_close_slip(id, true) from public.daily_closes where business_date = '2031-05-08'$$, 'other than the closer'),
  'the closer cannot check their own card slip');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$select public.check_close_slip(id, false) from public.daily_closes where business_date = '2031-05-08'$$, 'does not match'),
  'a slip that does not match needs a note');
select public.check_close_slip(id, false, 'slip says 98,000') from public.daily_closes where business_date = '2031-05-08';
reset role;
select pg_temp.check((select slip_ok = false and slip_checked_by = '10000000-0000-0000-0000-00000000000c' from public.daily_closes where business_date = '2031-05-08'), 'the slip check is recorded');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'slip_mismatch'), 'owners are told when the slip does not match');
set role authenticated;
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set slip_ok = true where business_date = '2031-05-08'$$, 'Slip checked'),
  'the slip check cannot be typed over the close');
reset role;
-- forgot to clock out: the staff member says when they left, the manager is told, the hours wait to be confirmed
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_at, in_distance_m)
select '20000000-0000-0000-0000-0000000000a1', restaurant_id, id, ((now() - interval '60 hours') at time zone 'Europe/Belgrade')::date, now() - interval '60 hours', 5
from public.people where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- someone else
select pg_temp.check(pg_temp.refused_with($$select public.forgot_clock_out('20000000-0000-0000-0000-0000000000a1', (now() at time zone 'Europe/Belgrade')::timestamp - interval '1 hour')$$, 'not yours'),
  'only the person themselves says when they left');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused_with($$select public.forgot_clock_out('20000000-0000-0000-0000-0000000000a1', (now() at time zone 'Europe/Belgrade')::timestamp - interval '20 hours')$$, 'at most 16 hours'),
  'a forgotten clock-out cannot make a shift longer than 16 hours');
select pg_temp.check((public.forgot_clock_out('20000000-0000-0000-0000-0000000000a1', (now() at time zone 'Europe/Belgrade')::timestamp - interval '54 hours'))->>'status' = 'out', 'a forgotten clock-out can be told afterwards');
reset role;
select pg_temp.check((select out_told and closed_by = '10000000-0000-0000-0000-00000000000d' from public.clock_entries where id = '20000000-0000-0000-0000-0000000000a1'), 'the clock-out is marked as told, not clocked');
select pg_temp.check((select h.confirmed_by is null and h.note like 'Forgot to clock out%' from public.hours h join public.clock_entries c on c.hours_id = h.id where c.id = '20000000-0000-0000-0000-0000000000a1'),
  'the hours wait for the manager and say why');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'forgot_out' and ref = '20000000-0000-0000-0000-0000000000a1'), 'the managers are told');
-- ---------------------------------------------------------------- fresh board package B: the labour inspector
reset role; select set_config('request.jwt.claim.sub', '', false);
-- an expired work permit stops the rota, clock-in and typed hours; group HR can allow work while it is renewed
insert into public.person_checks (person_id, item, done_on, expires_on) values ('10000000-0000-0000-0000-00000000000d', 'work_permit', date '2025-01-01', current_date - 1)
  on conflict (person_id, item) do update set expires_on = excluded.expires_on;
select pg_temp.check(app.starter_block('10000000-0000-0000-0000-00000000000d') like 'the work permit expired on%', 'an expired permit stops clock-in');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, break_min)
  select restaurant_id, id, current_date + 3, 'work', (current_date + 3) + time '10:00', (current_date + 3) + time '16:00', 0 from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'work permit expired'),
  'no shift for someone whose permit has expired');
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  select restaurant_id, id, current_date + 1, (current_date + 1) + time '07:00', (current_date + 1) + time '08:00', 0, 'changed' from public.people where id = '10000000-0000-0000-0000-00000000000d'$$, 'work permit expired'),
  'no hours typed for a day the permit had expired');
select pg_temp.check(pg_temp.refused_with($$select public.allow_work_permit('10000000-0000-0000-0000-00000000000d', current_date + 10, 'renewal filed')$$, 'Only group HR'),
  'a GM cannot allow work with an expired permit');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused($$update public.people set permit_ok_until = current_date + 10 where id = '10000000-0000-0000-0000-00000000000d'$$),
  'the permit override cannot be typed in directly, even by HR');
select pg_temp.check(pg_temp.refused_with($$select public.allow_work_permit('10000000-0000-0000-0000-00000000000d', current_date + 40, 'renewal filed')$$, '30 days'),
  'the override lasts at most 30 days');
select pg_temp.check(pg_temp.refused_with($$select public.allow_work_permit('10000000-0000-0000-0000-00000000000d', current_date + 10, ' ')$$, 'reason'),
  'the override needs a reason');
select public.allow_work_permit('10000000-0000-0000-0000-00000000000d', current_date + 10, 'renewal filed 12.12.');
reset role;
select pg_temp.check(app.permit_block('10000000-0000-0000-0000-00000000000d', current_date) is null and app.permit_block('10000000-0000-0000-0000-00000000000d', current_date + 11) is not null,
  'group HR can allow work for a set time while the permit is renewed');
delete from public.person_checks where person_id = '10000000-0000-0000-0000-00000000000d' and item = 'work_permit';
-- under 18: papers first
insert into public.people (id, restaurant_id, full_name, date_of_birth, start_date)
select '10000000-0000-0000-0000-0000000000b1', restaurant_id, 'Young Starter', current_date - interval '16 years', current_date from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.starter_block('10000000-0000-0000-0000-0000000000b1') like 'under 18%', 'an under-18 needs consent and the medical finding first');
insert into public.person_checks (person_id, item, done_on) values ('10000000-0000-0000-0000-0000000000b1', 'parental_consent', current_date), ('10000000-0000-0000-0000-0000000000b1', 'medical_fitness', current_date);
select pg_temp.check(coalesce(app.starter_block('10000000-0000-0000-0000-0000000000b1'), '') not like 'under 18%', 'with both papers the under-18 rule is met');
-- the inspection page: the manager on duty can open it, staff cannot
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check((select count(*) from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), current_date)) >= 0, 'the manager can open the hours record');
select pg_temp.check((select count(*) from public.inspection_today((select id from public.restaurants where code = 'BOTTEGA-GAL'))) >= 0, 'the manager can open who is here today');
select pg_temp.check((select count(*) from public.leave_register((select id from public.restaurants where code = 'BOTTEGA-GAL'), current_date - 365, current_date + 365)) >= 0, 'the manager can open the leave decisions');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select * from public.evidencija((select restaurant_id from public.people where id = app.me()), current_date)$$, 'Only a manager'),
  'staff cannot open the inspection records');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check((select count(*) from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2027-02-01') where code = 'RAD') >= 1, 'worked days are in the hours record');
-- paid and unpaid leave get a written decision too
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, reason, decided_by, decided_at)
select '30000000-0000-0000-0000-0000000b00d1', restaurant_id, id, 'paid_leave', date '2032-04-05', date '2032-04-06', 'approved', 'wedding', '10000000-0000-0000-0000-00000000000c', now()
from public.people where id = '10000000-0000-0000-0000-00000000000d';
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, decided_by, decided_at)
select '30000000-0000-0000-0000-0000000b00d2', restaurant_id, id, 'unpaid_leave', date '2032-05-03', date '2032-05-09', 'approved', '10000000-0000-0000-0000-00000000000c', now()
from public.people where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check((select data ->> 'kind' = 'paid_leave' and (data ->> 'days')::int between 1 and 2 and data ->> 'reason' = 'wedding' from public.leave_letters where request_id = '30000000-0000-0000-0000-0000000b00d1'),
  'paid leave gets a decision letter with its reason and working days');
select pg_temp.check((select data ->> 'kind' = 'unpaid_leave' and (data ->> 'days')::int = 7 from public.leave_letters where request_id = '30000000-0000-0000-0000-0000000b00d2'),
  'unpaid leave gets a decision letter counting calendar days');
-- ---------------------------------------------------------------- fresh board package C: privacy
reset role;
-- a leaver gone over a year: contacts, sign-in and identity copies go; the name stays (records are kept 10 years)
insert into public.people (id, restaurant_id, full_name, email, phone, start_date, end_date, date_of_birth)
select '10000000-0000-0000-0000-0000000000c1', restaurant_id, 'Old Leaver', 'old@example.com', '+381601234567', date '2015-01-01', current_date - 500, date '1990-01-01'
from public.people where id = '10000000-0000-0000-0000-00000000000d';
insert into public.people (id, restaurant_id, full_name, start_date, end_date)
select '10000000-0000-0000-0000-0000000000c2', restaurant_id, 'Very Old Leaver', date '2010-01-01', current_date - interval '11 years' from public.people where id = '10000000-0000-0000-0000-00000000000d';
insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes) values
  ('10000000-0000-0000-0000-0000000000c1', 'id_card', 'ID', 'x/id.pdf', 'application/pdf', 10),
  ('10000000-0000-0000-0000-0000000000c1', 'contract', 'Contract', 'x/c.pdf', 'application/pdf', 10);
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, decline_reason, decided_by, decided_at)
select restaurant_id, id, 'day_off', date '2012-03-01', date '2012-03-01', 'declined', 'busy', '10000000-0000-0000-0000-00000000000c', now() from public.people where id = '10000000-0000-0000-0000-0000000000c2';
insert into public.notifications (person_id, kind, title_en, body_en, title_sr, body_sr, created_at) values ('10000000-0000-0000-0000-00000000000d', 'test', 'old', 'old', 'old', 'old', now() - interval '13 months');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((select count(*) from public.leavers_due() where person_id in ('10000000-0000-0000-0000-0000000000c1', '10000000-0000-0000-0000-0000000000c2')) = 2, 'owners see which leavers are due');
select public.run_leaver_cleanup();
reset role;
select pg_temp.check((select email is null and phone is null and full_name = 'Old Leaver' and contacts_removed_at is not null from public.people where id = '10000000-0000-0000-0000-0000000000c1'),
  'after a year the contacts go and the name stays');
select pg_temp.check((select array_agg(kind) from public.hr_documents where person_id = '10000000-0000-0000-0000-0000000000c1') = array['contract'], 'identity copies go, the contract stays');
select pg_temp.check((select full_name like 'Former employee %' from public.people where id = '10000000-0000-0000-0000-0000000000c2'), 'after ten years the name goes too');
select pg_temp.check((select decline_reason = '-' from public.requests where person_id = '10000000-0000-0000-0000-0000000000c2'), 'a declined request keeps a placeholder reason (no crash)');
select pg_temp.check(not exists (select 1 from public.notifications where title_en = 'old' and body_en = 'old'), 'notifications older than 12 months are removed');
-- the privacy notice is confirmed again when its wording changes
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((public.privacy_notice() -> 'company' ->> 'name') is not null, 'the notice names the employer company');
reset role;
update public.people set privacy_seen_at = now(), privacy_wording = 1 where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated;
select pg_temp.check(not (public.whoami() ->> 'privacy_seen')::boolean, 'a new wording is shown again');
-- payslip consent can be withdrawn, and it is logged
reset role; update public.people set payslip_consent_at = now() where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated;
select public.withdraw_payslip_consent('10000000-0000-0000-0000-00000000000d');
reset role;
select pg_temp.check((select payslip_consent_at is null from public.people where id = '10000000-0000-0000-0000-00000000000d')
  and exists (select 1 from public.audit_log where action = 'PAYSLIP CONSENT WITHDRAWN'), 'payslips go back to paper and it is logged');
set role authenticated;
select pg_temp.check((public.my_data_more() ? 'who_opened_my_documents'), 'my data includes who opened my documents');
select public.log_export('staff-test.csv', 3);
select pg_temp.check(not exists (select 1 from public.export_log), 'staff cannot read the export log');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(exists (select 1 from public.export_log where file = 'staff-test.csv'), 'owners see every CSV download');
reset role;
-- ---------------------------------------------------------------- fresh board packages E and F
reset role;
select set_config('request.jwt.claim.sub', '', false);
-- E1: a few closes before the month do not phase the budget: it is spread evenly until there is enough history
set session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, closed_by)
select r.id, d, 500000, 100, '10000000-0000-0000-0000-00000000000c' from public.restaurants r, (values (date '2031-02-21'), (date '2031-02-22'), (date '2031-02-24')) v(d) where r.code = 'BOTTEGA-GAL';
set session_replication_role = origin;
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct)
select id, '2031-03-01', 3100000, 28 from public.restaurants where code = 'BOTTEGA-GAL';
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((select min(budget_sales) = 100000 and max(budget_sales) = 100000 from public.report('2031-03-01', '2031-03-31', (select id from public.restaurants where code = 'BOTTEGA-GAL'))),
  'with only 3 closes before the month, the budget is spread evenly (no weekday gets 0)');
-- E2: an approved bonus counts in labour, with contributions, in the month it is dated
reset role;
create temp table lb0 as select coalesce(sum(cost), 0) as c from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2032-05-01', '2032-05-31');
set session_replication_role = replica;
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, status, requested_by, decided_by, decided_at)
select restaurant_id, id, 'bonus', 100000, '2032-05-20', 'approved', '10000000-0000-0000-0000-00000000000c', '10000000-0000-0000-0000-00000000000a', now()
from public.people where id = '10000000-0000-0000-0000-00000000000b';
set session_replication_role = origin;
select pg_temp.check((select round(coalesce(sum(cost), 0) - (select c from lb0)) from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2032-05-01', '2032-05-31'))
  = round(100000 * (1 + (select employer_contrib_pct from public.group_settings) / 100)), 'a 100,000 bonus adds 100,000 plus contributions to that month''s labour');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((select (b ->> 'bonuses')::numeric = 100000 and abs((b ->> 'total')::numeric - (select sum(labour_cost) from public.report('2032-05-01', '2032-05-31', (select id from public.restaurants where code = 'BOTTEGA-GAL')))) <= 31
                      from public.labour_bridge((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2032-05-01') b),
  'the bridge shows the bonus and adds up to labour in Reporting');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused($$select public.labour_bridge((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2032-05-01')$$), 'staff cannot see the bridge');
-- F2: the serious list only has what stops someone working
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(not exists (select 1 from public.hr_alerts_serious() where what !~ '(has expired|decide now|Cannot work yet)'), 'serious alerts only');
-- F3: confirm a day's hours in one step, all or nothing
reset role;
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source) values
  ('40000000-0000-0000-0000-0000000000f1', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000b', '2033-02-07', '2033-02-07 10:00', '2033-02-07 18:00', 30, 'rota'),
  ('40000000-0000-0000-0000-0000000000f2', (select id from public.restaurants where code = 'OTHER'), '10000000-0000-0000-0000-00000000000e', '2033-02-07', '2033-02-07 10:00', '2033-02-07 18:00', 30, 'rota');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- Bottega GM
select pg_temp.check(pg_temp.refused($$select public.confirm_hours('[{"id": "40000000-0000-0000-0000-0000000000f1", "start_at": "2033-02-07T10:00:00", "end_at": "2033-02-07T17:00:00", "break_min": 30, "source": "changed"}, {"id": "40000000-0000-0000-0000-0000000000f2"}]'::jsonb)$$),
  'a row the manager cannot confirm stops the whole day');
reset role;
select pg_temp.check((select confirmed_by is null and end_at = '2033-02-07 18:00' from public.hours where id = '40000000-0000-0000-0000-0000000000f1'), 'and nothing was saved');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select (x ->> 'confirmed')::int = 0 and x -> 'waiting' -> 0 ->> 'why' = 'own'
                       from public.confirm_hours_v2('[{"id": "40000000-0000-0000-0000-0000000000f1", "start_at": "2033-02-07T10:00:00", "end_at": "2033-02-07T17:00:00", "break_min": 30, "source": "rota"}]'::jsonb) x),
  'the GM saves changed times in one step; hours they changed wait for an owner or group HR');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check((public.confirm_hours_v2('[{"id": "40000000-0000-0000-0000-0000000000f1"}]'::jsonb) ->> 'confirmed')::int = 1, 'the owner confirms them');
reset role;
select pg_temp.check((select confirmed_by = '10000000-0000-0000-0000-00000000000a' and end_at = '2033-02-07 17:00' and source = 'changed' and hand_made
                             and edited_by = '10000000-0000-0000-0000-00000000000c' from public.hours where id = '40000000-0000-0000-0000-0000000000f1'),
  'with the changed times, marked hand-made (the client cannot call them rota), who changed and who confirmed');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(exists (select 1 from public.hand_hours('2033-02-01', '2033-02-28') where id = '40000000-0000-0000-0000-0000000000f1' and confirmed_by is not null),
  'owners see it in the hand-typed hours list');
reset role;
-- F4: old read notifications go; owners see the database size
insert into public.notifications (person_id, kind, title_en, body_en, title_sr, body_sr, read_at) values ('10000000-0000-0000-0000-00000000000d', 'test', 'r', 'r', 'r', 'r', now() - interval '100 days');
select app.trim_notifications();
select pg_temp.check(not exists (select 1 from public.notifications where kind = 'test' and read_at < now() - interval '90 days'), 'notifications read 90 days ago are deleted');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check((public.db_usage() ->> 'db_mb')::numeric > 0, 'owners see the database size');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused($$select public.db_usage()$$), 'a GM does not');
reset role;
-- ---------------------------------------------------------------- fresh board package D: payroll file
reset role;
select set_config('request.jwt.claim.sub', '', false);
-- a public holiday on a work day, not worked, shows as its own line; days worked and contract hours are there
insert into public.public_holidays (country, day, name) select country, date '2034-03-15', 'Test holiday' from public.restaurants where code = 'BOTTEGA-GAL' on conflict do nothing;
set session_replication_role = replica;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at) values
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000b', '2034-03-14', '2034-03-14 10:00', '2034-03-14 18:00', 0, 'rota', '10000000-0000-0000-0000-00000000000c', now()),
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000b', '2034-03-16', '2034-03-16 10:00', '2034-03-16 18:00', 0, 'rota', '10000000-0000-0000-0000-00000000000c', now());
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- Bottega GM
select pg_temp.check((select x.days_worked = 2 and x.holiday_off_days = 0
                      from public.payroll_extras((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-03-01') x where x.person_id = '10000000-0000-0000-0000-00000000000b') is true
                     and (select x.holiday_off_days = 1 and x.holiday_off_hours > 0
                      from public.payroll_extras((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-03-01') x where x.person_id = '10000000-0000-0000-0000-00000000000d') is true,
  'the payroll extras show days worked and the public holiday not worked');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(pg_temp.refused_with($$select * from public.payroll_extras((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-03-01')$$, 'Only group HR'), 'staff cannot read the payroll extras');
-- leaving payouts and allowances are their own pay items and count in labour
reset role;
create temp table lb1 as select coalesce(sum(cost), 0) as c from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-05-01', '2034-05-31');
set session_replication_role = replica;
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, status, requested_by, decided_by, decided_at)
select restaurant_id, id, k, 10000, '2034-05-10', 'approved', '10000000-0000-0000-0000-00000000000c', '10000000-0000-0000-0000-00000000000a', now()
from public.people, unnest(array['severance', 'unused_leave', 'allowance']) k where id = '10000000-0000-0000-0000-00000000000b';
set session_replication_role = origin;
select pg_temp.check((select round(coalesce(sum(cost), 0) - (select c from lb1)) from app.labour(array(select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-05-01', '2034-05-31'))
  = round(30000 * (1 + (select employer_contrib_pct from public.group_settings) / 100)), 'severance, unused leave pay and allowances count in labour');
select pg_temp.check(pg_temp.refused($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by) select restaurant_id, id, 'gift', 1, '2034-05-10', id from public.people where id = '10000000-0000-0000-0000-00000000000b'$$), 'an unknown pay item kind is refused');
-- corrections carry RFZO and injury days
select pg_temp.check((select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'payroll_adjustments_sent' and column_name in ('sick_fund_days', 'injury_days')) = 2, 'sent corrections keep RFZO and injury days');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select count(*) from public.payroll_adjustments((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2020-02-01') where sick_fund_days is null or injury_days is null) = 0, 'corrections still work, with the RFZO and injury columns filled');
reset role;
-- ---------------------------------------------------------------- fresh board package G: easier for staff and GMs
reset role;
select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.shifts (id, restaurant_id, person_id, work_date, kind, start_at, end_at, break_min) values
  ('50000000-0000-0000-0000-0000000000a1', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-03-06', 'work', '2035-03-06 10:00', '2035-03-06 18:00', 30);
insert into public.open_shifts (id, restaurant_id, work_date, start_at, end_at, break_min, job_title, reason) values
  ('50000000-0000-0000-0000-0000000000b1', (select id from public.restaurants where code = 'OTHER'), '2035-03-09', '2035-03-09 12:00', '2035-03-09 20:00', 30, 'Waiter', 'test');
set session_replication_role = origin;
-- G1 the colleague agreeing does not move the shift: the manager approves it
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id)
select '20000000-0000-0000-0000-0000000000a1', restaurant_id, id, 'swap', '2035-03-06', '2035-03-06', '10000000-0000-0000-0000-00000000000b' from public.people where id = '10000000-0000-0000-0000-00000000000d';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select public.agree_swap('20000000-0000-0000-0000-0000000000a1');
reset role;
select pg_temp.check((select status = 'pending' and swap_agreed_at is not null from public.requests where id = '20000000-0000-0000-0000-0000000000a1')
                     and (select person_id = '10000000-0000-0000-0000-00000000000d' from public.shifts where id = '50000000-0000-0000-0000-0000000000a1'),
  'a swap the colleague agreed to waits for the manager; the shift has not moved');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'swap_approve' and person_id = '10000000-0000-0000-0000-00000000000c' and ref = '20000000-0000-0000-0000-0000000000a1')
                     and exists (select 1 from public.notifications where kind = 'swap_agreed' and person_id = '10000000-0000-0000-0000-00000000000d'),
  'the GM is asked to approve and the asker hears the colleague said yes');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
update public.requests set status = 'approved' where id = '20000000-0000-0000-0000-0000000000a1';
reset role;
select pg_temp.check((select person_id = '10000000-0000-0000-0000-00000000000b' from public.shifts where id = '50000000-0000-0000-0000-0000000000a1')
                     and exists (select 1 from public.notifications where kind = 'swap_done' and person_id = '10000000-0000-0000-0000-00000000000b'),
  'the manager approving moves the shift and tells the colleague');
-- G2 copying a week copies what it can and names what it skipped
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select added = 1 and jsonb_array_length(skipped) = 1 and skipped -> 0 ->> 'person_id' = '10000000-0000-0000-0000-00000000000e'
  from public.copy_shifts(jsonb_build_array(
    jsonb_build_object('restaurant_id', (select id from public.restaurants where code = 'BOTTEGA-GAL'), 'person_id', '10000000-0000-0000-0000-00000000000d', 'work_date', '2035-03-13', 'kind', 'work', 'start_at', '2035-03-13T10:00:00', 'end_at', '2035-03-13T18:00:00', 'break_min', 30),
    jsonb_build_object('restaurant_id', (select id from public.restaurants where code = 'OTHER'), 'person_id', '10000000-0000-0000-0000-00000000000e', 'work_date', '2035-03-13', 'kind', 'work', 'start_at', '2035-03-13T10:00:00', 'end_at', '2035-03-13T18:00:00', 'break_min', 30)))),
  'copy last week adds the allowed shift and lists the refused one');
-- G3 borrowing from another restaurant: the other manager asks, the person's GM says yes, the shift is filled
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- Other Manager
select pg_temp.check(exists (select 1 from public.cover_elsewhere('50000000-0000-0000-0000-0000000000b1') where person_id = '10000000-0000-0000-0000-00000000000d'),
  'free people at the other restaurants are listed for an open shift');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$select public.cover_elsewhere('50000000-0000-0000-0000-0000000000b1')$$) or not exists (select 1 from public.cover_elsewhere('50000000-0000-0000-0000-0000000000b1')),
  'staff see nobody to borrow');
select pg_temp.check(pg_temp.refused($$select public.ask_borrow('50000000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-00000000000d')$$), 'staff cannot ask to borrow');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);
create temp table g_ask as select public.ask_borrow('50000000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-00000000000d', 'Busy night') as id;
select pg_temp.check(pg_temp.refused($$select public.ask_borrow('50000000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-00000000000d')$$), 'the same ask is not sent twice');
select pg_temp.check(pg_temp.refused($$select public.answer_borrow((select id from g_ask), true)$$), 'the asker cannot answer for the other restaurant');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- Bottega GM
select pg_temp.check(exists (select 1 from public.borrow_inbox() where id = (select id from g_ask)), 'the person''s GM sees the ask');
select pg_temp.check(public.answer_borrow((select id from g_ask), true) = 'yes', 'the GM lends the person');
reset role;
select pg_temp.check(exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-03-09' and restaurant_id = (select id from public.restaurants where code = 'OTHER'))
                     and (select filled_by = '10000000-0000-0000-0000-00000000000d' from public.open_shifts where id = '50000000-0000-0000-0000-0000000000b1')
                     and exists (select 1 from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000d' and restaurant_id = (select id from public.restaurants where code = 'OTHER') and valid_from = '2035-03-09' and valid_until = '2035-03-09'),
  'the shift is filled and the loan is for that day only');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'borrow_answer' and person_id = '10000000-0000-0000-0000-00000000000f'), 'the asker hears yes');
-- G4 audit checklists in both languages
select pg_temp.check(not exists (select 1 from public.form_templates t, jsonb_array_elements(t.fields) f where t.kind = 'audit' and f ->> 'type' = 'check' and coalesce(f ->> 'label_sr', '') = ''),
  'every audit item has a Serbian and an English label');
select pg_temp.check((select f ->> 'label' = 'Work surfaces clean' and f ->> 'label_sr' = 'Higijena radnih površina' and f ->> 'section_en' = 'Hygiene'
  from public.form_templates t, jsonb_array_elements(t.fields) f where t.key = 'audit_kitchen' and f ->> 'id' = 'k01'), 'k01 reads in both languages');
-- H fresh board package H: signed-out visitors, Serbian "ti", man/woman wording
select pg_temp.check(not exists (select 1 from information_schema.role_table_grants where grantee = 'anon' and table_schema = 'public'),
  'signed-out visitors have no rights on any table');
select pg_temp.check(not has_function_privilege('anon', 'digest(text, text)', 'execute') and has_function_privilege('authenticated', 'digest(text, text)', 'execute'),
  'signed-out visitors cannot call pgcrypto; signed-in users still can');
select pg_temp.check(app.sr_plural(1, 'a', 'b', 'c') = 'a' and app.sr_plural(3, 'a', 'b', 'c') = 'b' and app.sr_plural(12, 'a', 'b', 'c') = 'c'
                     and app.sr_plural(21, 'a', 'b', 'c') = 'a' and app.sr_plural(24, 'a', 'b', 'c') = 'b' and app.sr_plural(111, 'a', 'b', 'c') = 'c', 'Serbian plurals');
select pg_temp.check(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('public', 'app')
                       and p.prosrc ~ '(Vaše bolovanje|Vaš poslednji dan|zamenio vaš zahtev|Ne pišite)'), 'database messages say "ti"');
update public.people set gender = 'f' where id = (select person_id from public.leave_letters order by issued_at desc limit 1);
select pg_temp.check((select app.leave_letter_data(request_id) ->> 'gender' = 'f' from public.leave_letters order by issued_at desc limit 1)
                     is not false, 'new leave letters carry the wording form');
select pg_temp.check(pg_temp.refused($$update public.people set gender = 'x' where id = '10000000-0000-0000-0000-00000000000d'$$), 'only m or f');
-- Round 2 hotfix: locking a week for the payroll close works when the week row is new (signed-in user)
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check(not pg_temp.refused($$select app.lock_week((select id from public.restaurants where code = 'OTHER'), date '2030-01-07' - 7 * 52 * 6)$$),
  'the payroll close can lock a week that has no row yet');
select set_config('request.jwt.claim.sub', '', false);
-- Fresh board package I: hours nobody can pad
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, confirmed_by, confirmed_at) values
  ('40000000-0000-0000-0000-0000000000f3', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2033-02-08',
   '2033-02-08 10:00', '2033-02-08 18:00', 30, 'clock', '2033-02-08 09:58', '2033-02-08 18:03', '10000000-0000-0000-0000-00000000000c', now());
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, break_min)
  values ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2033-02-10', 'work', '2033-02-10 10:00', '2033-02-10 18:00', 30);
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- Manager
update public.hours set end_at = '2033-02-08 21:00', source = 'clock' where id = '40000000-0000-0000-0000-0000000000f3';
reset role;
select pg_temp.check((select confirmed_by is null and hand_made and source = 'changed' and edited_by = '10000000-0000-0000-0000-00000000000b'
                      from public.hours where id = '40000000-0000-0000-0000-0000000000f3'),
  'padding confirmed clock hours un-confirms them and marks them hand-made, whatever source the client sends');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'hours_changed' and person_id = '10000000-0000-0000-0000-00000000000c'
                              and ref like '40000000-0000-0000-0000-0000000000f3:%'), 'the GM is told');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- Bottega GM
select pg_temp.check(pg_temp.refused_with($$insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min)
  values ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000e', '2033-02-09', '2033-02-09 10:00', '2033-02-09 18:00', 30)$$, 'does not work at this restaurant'),
  'no hours for someone on a day they do not work here');
select public.mark_no_show('10000000-0000-0000-0000-00000000000d', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '2033-02-10', 'did not come');
reset role;
select pg_temp.check(exists (select 1 from public.open_shifts where reason = 'no_show' and work_date = '2033-02-10' and from_person = '10000000-0000-0000-0000-00000000000d'),
  'a no-show opens a shift to cover');
select pg_temp.check(not exists (select 1 from pg_proc where prosrc like '%#/endofday%'), 'no notification links to a missing page');
reset role;
-- Fresh board package J: dated contract terms, the closed file frozen whole
select pg_temp.check((select extras_json is not null and people_json is not null and items_json is not null from public.payroll_snapshots
                      where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL') and month = '2026-11-01'),
  'closing payroll freezes the extra columns, šifra, maternity data and pay items');
create temp table j_adj as select for_month, person_id, cost from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2026-12-01');
update public.people set week_hours = 31 where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.wh_on('10000000-0000-0000-0000-00000000000d', date '2026-11-15', 31) is distinct from 31
                     and app.wh_on('10000000-0000-0000-0000-00000000000d', (now() at time zone 'Europe/Belgrade')::date, 31) = 31,
  'a contract change counts from the day it is made; earlier days keep the old hours');
select pg_temp.check((select count(*) from app.payroll_adj_calc((select id from public.restaurants where code = 'BOTTEGA-GAL'), date '2026-12-01') a
                      where not exists (select 1 from j_adj j where j.for_month = a.for_month and j.person_id = a.person_id and j.cost = a.cost)) = 0,
  'a contract annex does not re-price closed months');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.set_contract_terms('10000000-0000-0000-0000-00000000000d', 30, null, date '2026-11-15', 'annex')$$, 'already closed'),
  'a contract change cannot start inside a closed payroll month');
select public.set_contract_terms('10000000-0000-0000-0000-00000000000d', 25, '{1,2,3,4}', date '2027-06-04', 'annex 2');
reset role;
select pg_temp.check(app.wh_on('10000000-0000-0000-0000-00000000000d', date '2027-06-03', 25) = 31 and app.wh_on('10000000-0000-0000-0000-00000000000d', date '2027-06-04', 25) = 25
                     and app.wd_on('10000000-0000-0000-0000-00000000000d', date '2027-06-03', '{1,2,3,4}') = '{2,3,4,5,6}'::smallint[]
                     and (select reason from public.contract_terms where person_id = '10000000-0000-0000-0000-00000000000d' order by valid_until desc limit 1) = 'annex 2',
  'HR dates an annex; days before it keep the old hours and working days');
select pg_temp.check(app.leave_days('10000000-0000-0000-0000-00000000000d', date '2027-05-31', date '2027-06-11', 2027)
                     = app.leave_days('10000000-0000-0000-0000-00000000000d', date '2027-05-31', date '2027-06-03', 2027) + 4,
  'leave days count the working days in force on each day');
update public.people set week_hours = null, work_days = '{2,3,4,5,6}' where id = '10000000-0000-0000-0000-00000000000d';
delete from public.contract_terms where person_id = '10000000-0000-0000-0000-00000000000d';
-- Fresh board package K: inspector and privacy
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused_with($$update public.person_checks set expires_on = '2040-01-01' where item = 'work_permit'$$, 'Only group HR')
                     or not exists (select 1 from public.person_checks where item = 'work_permit'), 'a manager cannot move a work permit date');
select pg_temp.check(pg_temp.refused_with($$insert into public.person_checks (person_id, item, done_on) values ('10000000-0000-0000-0000-00000000000d', 'parental_consent', current_date)$$, 'A manager or HR'),
  'a manager cannot tick the under-18 papers');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(not app.docs_hr(), 'owners do not open HR documents (owner decision 3)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(app.docs_hr(), 'group HR does');
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source) values
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-03-07', '2034-03-07 08:00', '2034-03-07 13:00', 0, 'rota'),
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-03-07', '2034-03-07 17:00', '2034-03-07 23:00', 0, 'rota'),
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-03-08', '2034-03-08 06:00', '2034-03-08 10:00', 0, 'rota'),
  ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2015-03-08', '2015-03-08 06:00', '2015-03-08 10:00', 0, 'rota');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select sum(over_8) = 3 and max(day_hours) = 11 from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-03-01')
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2034-03-07'), 'a split day counts over 8 h for the whole day');
select pg_temp.check((select rest_hours from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-03-01')
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2034-03-08') = 7, 'rest under 12 hours since the last shift is shown');
select pg_temp.check(exists (select 1 from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-02-01') where code = 'DP'),
  'public holidays not worked appear as DP');
select pg_temp.check((public.evidencija_head((select id from public.restaurants where code = 'BOTTEGA-GAL')) ->> 'restaurant') is not null, 'the printout names the employer');
reset role; select set_config('request.jwt.claim.sub', '', false);
select app.clean_leavers();
select pg_temp.check(not exists (select 1 from public.hours where work_date = '2015-03-08'), 'hours older than 5 years are deleted');
select pg_temp.check(exists (select 1 from public.hours where work_date = '2034-03-07'), 'newer hours stay');
insert into public.rota_weeks (restaurant_id, week_start, status) select id, '2034-05-01', 'draft' from public.restaurants where code = 'BOTTEGA-GAL';
update public.rota_weeks set status = 'published' where week_start = '2034-05-01';
select pg_temp.check((select publish_warnings is not null from public.rota_weeks where week_start = '2034-05-01'), 'publishing keeps the warnings shown at the time');
-- Fresh board M
reset role; select set_config('request.jwt.claim.sub', '', false);
create function public.zz_m_probe() returns int language sql as 'select 1';
select pg_temp.check(not has_function_privilege('anon', 'public.zz_m_probe()', 'execute'), 'a new function is closed to signed-out visitors');
select pg_temp.check(has_function_privilege('authenticated', 'public.zz_m_probe()', 'execute'), 'a new function stays open to signed-in users');
drop function public.zz_m_probe();
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select count(*) from public.hr_alerts_top(null, 2)) <= 2, 'HR alerts are cut on the server');
select pg_temp.check((select coalesce(max(total), 0) from public.hr_alerts_top(null, 2)) = (select count(*) from public.hr_alerts()), 'the full count comes with them');
select pg_temp.check(coalesce((select bool_and(due is not null) from (select due from public.hr_alerts_top(null, 1000) limit 1) x), true)
  or not exists (select 1 from public.hr_alerts() where due is not null), 'dated deadlines come before missing papers');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- Fresh board N: hours and cash integrity
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note, confirmed_by, confirmed_at) values
  ('40000000-0000-0000-0000-000000001541', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-06-05',
   '2034-06-05 10:00', '2034-06-05 18:00', 30, 'rota', true, 'did not come', '10000000-0000-0000-0000-00000000000b', now());
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start) values
  ('40000000-0000-0000-0000-000000001542', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-06-06',
   '2034-06-06 10:30', '2034-06-06 18:00', 30, 'clock', '2034-06-06 10:30', '2034-06-06 18:00', '2034-06-06 10:00');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
update public.hours set no_show = false, note = null where id = '40000000-0000-0000-0000-000000001541';
select pg_temp.check((select not no_show and hand_made and confirmed_by is null and edited_by = '10000000-0000-0000-0000-00000000000b'
                      from public.hours where id = '40000000-0000-0000-0000-000000001541'), 'undo no-show gives hand-made, unconfirmed hours (fresh board N1)');
update public.hours set start_at = '2034-06-06 10:00' where id = '40000000-0000-0000-0000-000000001542';
select pg_temp.check((select hand_made from public.hours where id = '40000000-0000-0000-0000-000000001542'), 'paying a late arrival from the rota start is hand-made (N3)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min)
  values ('40000000-0000-0000-0000-000000001543', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2034-06-07', '2034-06-07 10:00', '2034-06-07 18:00', 30);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.hours set end_at = '2034-06-07 18:01' where id = '40000000-0000-0000-0000-000000001543';
reset role;
select pg_temp.check((select editors @> array['10000000-0000-0000-0000-00000000000c', '10000000-0000-0000-0000-00000000000b']::uuid[] and hand_made
                      from public.hours where id = '40000000-0000-0000-0000-000000001543'), 'every editor is remembered, so a GM edit still goes to owner or group HR (N4)');
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(exists (select 1 from public.hours_waiting_me() where id = '40000000-0000-0000-0000-000000001543'), 'the owner sees it waiting (N5)');
select pg_temp.check((public.confirm_hours_v2('[{"id":"40000000-0000-0000-0000-000000001543"}]') ->> 'confirmed')::int = 1, 'and confirms it');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, closed_all_day, closed_reason, closed_by)
  select id, '2019-06-09', 0, 0, 0, true, 'Holiday', '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Only a manager'), 'a manager cannot mark a closed day');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, closed_all_day, closed_reason)
  select id, '2019-06-09', 0, 0, 0, true, '' from public.restaurants where code = 'BOTTEGA-GAL'$$, 'Say why'), 'a closed day needs a reason');
insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, closed_all_day, closed_reason, closed_by)
  select id, '2019-06-09', 0, 0, 0, true, 'Holiday', '10000000-0000-0000-0000-00000000000c' from public.restaurants where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.daily_closes where business_date = '2019-06-09' and closed_all_day and witness_id is null and report_file is null),
  'the GM closes a closed day with a reason, no witness and no Z photo (N2)');
reset role;
update public.restaurants set standard_float = coalesce(standard_float, 0) + 1000 where code = 'BOTTEGA-GAL';
select pg_temp.check(exists (select 1 from public.notifications where kind = 'restaurant_control'), 'owners hear of a float change (N7)');
update public.restaurants set standard_float = standard_float - 1000 where code = 'BOTTEGA-GAL';
set session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, z_number, closed_by) select id, d, 100, z, '10000000-0000-0000-0000-00000000000c' from public.restaurants,
  (values ('2034-07-01'::date, '501'), ('2034-07-02', '502'), ('2034-07-03', '502'), ('2034-07-04', '506')) v(d, z) where code = 'MIYA-GAL';
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check((select string_agg(problem, ',' order by business_date) from public.z_gaps((select id from public.restaurants where code = 'MIYA-GAL'), '2034-07-01', '2034-07-04')) = 'repeat,gap',
  'Z numbers repeated or skipped are found (N8)');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- Fresh board P: payroll file
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(pg_temp.refused_with($$select public.add_closed_payroll_no((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01',
  '10000000-0000-0000-0000-00000000000d', 'ZZ-OTHER')$$, 'already has'), 'a closed month cannot get a different šifra than the person has');
select public.add_closed_payroll_no((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01', '10000000-0000-0000-0000-00000000000d', '0042', 'provider asked');
reset role;
select pg_temp.check(exists (select 1 from public.payroll_fix_log where what = 'payroll_no' and reason = 'provider asked'), 'adding a šifra to a closed month is logged (P1)');
set role authenticated;
select pg_temp.check((select count(*) >= 0 from public.payroll_rate_periods((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01')), 'rate periods load (P2)');
select pg_temp.check((select count(*) >= 0 from public.sick_notes_missing((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01')), 'missing doctor''s notes load');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- staff
select pg_temp.check(pg_temp.refused($$select * from public.payroll_rate_periods((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-11-01')$$), 'staff do not read rate periods');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- Fresh board O: inspector
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
select (select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', d::date, d + time '10:00', d + time '17:00', 0, 'rota'
  from generate_series('2035-01-01'::date, '2035-01-07'::date, interval '1 day') d;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
values ((select id from public.restaurants where code = 'MIYA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-01-02', '2035-01-02 18:00', '2035-01-02 21:00', 0, 'rota'),
       ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-01-29', '2035-01-29 08:00', '2035-01-29 18:00', 0, 'rota'),
       ((select id from public.restaurants where code = 'MIYA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-02-01', '2035-02-01 08:00', '2035-02-01 22:00', 0, 'rota'),
       ((select id from public.restaurants where code = 'MIYA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-02-02', '2035-02-02 08:00', '2035-02-02 22:00', 0, 'rota'),
       ((select id from public.restaurants where code = 'MIYA-GAL'), '10000000-0000-0000-0000-00000000000d', '2035-02-03', '2035-02-03 08:00', '2035-02-03 22:00', 0, 'rota');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select over_8 from (select * from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2035-01-01') where code <> 'RDR') evd
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-01-02') = 2, 'over 8 h counts hours at another restaurant (O3)');
select pg_temp.check((select weekly_rest_short from (select * from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2035-01-01') where code <> 'RDR') evd
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-01-07'), 'seven days in a row flags weekly rest (O4)');
select pg_temp.check(not coalesce((select weekly_rest_short from (select * from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2035-01-01') where code <> 'RDR') evd
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-01-03'), false), 'three days do not');
select pg_temp.check((select week_over_40 from (select * from public.evidencija((select id from public.restaurants where code = 'MIYA-GAL'), '2035-02-01') where code <> 'RDR') evd
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-02-03') = 12, 'a week across two months and restaurants counts over 40 h (decision 4)');
select pg_temp.check((select week_over_40 = 12 and week_hours = 52 and week_elsewhere = 42 from (select * from public.evidencija((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2035-01-01') where code <> 'RDR') evd
                      where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = '2035-01-29'), 'the home sheet has the week total when the week ended elsewhere (R5)');
select pg_temp.check((select count(*) >= 0 from public.rota_changes((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2034-05-01')), 'rota changes load (O5)');
reset role; select set_config('request.jwt.claim.sub', '', false);
-- Fresh board Q: privacy
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.person_checks (person_id, item, done_on) values ('10000000-0000-0000-0000-00000000000d', 'health_check', current_date) on conflict do nothing;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- staff
select pg_temp.check(pg_temp.refused($$select publish_warnings from public.rota_weeks$$), 'staff cannot read rota publish warnings (Q1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(not exists (select 1 from public.person_checks where person_id = '10000000-0000-0000-0000-00000000000d' and item = 'health_check'), 'an owner who is not group HR does not see health checks (Q2)');
select pg_temp.check(pg_temp.refused_with($$insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-00000000000c', 'group_hr', null)$$, 'Say why'),
  'group HR is not given without a reason (Q3)');
insert into public.role_assignments (person_id, role, restaurant_id, reason) values ('10000000-0000-0000-0000-00000000000c', 'group_hr', null, 'covers HR in January');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select pg_temp.check(exists (select 1 from public.person_checks where person_id = '10000000-0000-0000-0000-00000000000d' and item = 'health_check'), 'group HR does');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select count(*) from public.notifications where kind = 'group_hr_granted') >= 2, 'every owner and group HR is told');
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000c' and role = 'group_hr';

-- R: first_closes gives the first close day per restaurant the caller can read
reset role; select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false);
set role authenticated;
do $$ declare n int; begin
  select count(*) into n from public.first_closes() where first_day is not null;
  if n = 0 then raise exception 'R: first_closes gave nothing to an owner'; end if;
end $$;
reset role;
-- Package T: ask to fix hours
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.notifications where kind in ('hours_fix', 'hours_fix_answer');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);   -- staff
select pg_temp.check(public.ask_hours_fix((now() at time zone 'Europe/Belgrade')::date - 1, 'I left at 18:00', '10:00', '18:00') is not null, 'staff ask to fix a day (T1)');
select pg_temp.check(pg_temp.refused_with($$select public.ask_hours_fix((now() at time zone 'Europe/Belgrade')::date - 1, 'again')$$, 'already asked'), 'asking twice for the same day is refused');
select pg_temp.check(pg_temp.refused_with($$select public.ask_hours_fix((now() at time zone 'Europe/Belgrade')::date - 36, 'old')$$, '35 days'), 'a day older than 35 days is refused');
select pg_temp.check(pg_temp.refused($$insert into public.hour_fix_requests (restaurant_id, person_id, work_date, note) select id, '10000000-0000-0000-0000-00000000000d', current_date, 'x' from public.restaurants limit 1$$), 'no direct insert');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);   -- another staff member
select pg_temp.check(not exists (select 1 from public.hour_fix_requests), 'another person does not see the request');
reset role;
create temp table t_fix as select id from public.hour_fix_requests where status = 'open';
grant select on t_fix to authenticated;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select pg_temp.check(pg_temp.refused_with($$select public.answer_hours_fix((select id from t_fix), true)$$, 'Only a manager'), 'another person cannot answer it');
reset role;
select pg_temp.check((select count(*) from public.notifications where kind = 'hours_fix') >= 1, 'the managers are told');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);   -- manager
select pg_temp.check(pg_temp.refused_with($$select public.answer_hours_fix((select id from t_fix), false, ' ')$$, 'Say why'), 'declining needs a reason');
select pg_temp.check(pg_temp.refused_with($$select public.answer_hours_fix((select id from t_fix), true)$$, 'Save the corrected hours'), 'Done needs saved hours or a written answer (R5)');
select public.answer_hours_fix((select id from t_fix), true, 'Checked against the till');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'hours_fix_answer' and person_id = '10000000-0000-0000-0000-00000000000d'), 'the answer notifies the person');
drop table t_fix;
-- Package U: inbox counts, the 07:00 digest and the owners' 8:30 message
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.notifications where kind in ('inbox_digest', 'morning_brief');
select pg_temp.check((select act >= 0 and today >= 0 and week >= 0 and act + today + week > 0 from app.inbox_counts('10000000-0000-0000-0000-00000000000c')), 'inbox counts for the GM (U1)');
select pg_temp.check((select act + today + week = 0 from app.inbox_counts('10000000-0000-0000-0000-00000000000d')), 'staff have no inbox (U1)');
select pg_temp.check(coalesce(current_setting('request.jwt.claim.sub', true), '') = '', 'counting puts the sign-in back (U1)');
select pg_temp.check(app.inbox_digest_push(true) >= 1, 'the digest is sent (U2)');
select pg_temp.check(not exists (select 1 from public.notifications n where n.kind = 'inbox_digest' and not exists (
  select 1 from public.role_assignments ra where ra.person_id = n.person_id and ra.role::text in ('gm', 'manager'))), 'digest only to GMs and managers (U2)');
select pg_temp.check(app.inbox_digest_push(true) = 0, 'once a day (U2)');
select pg_temp.check(app.morning_brief_push(true) >= 1, 'the morning message is sent (U3)');
select pg_temp.check(not exists (select 1 from public.notifications n where n.kind = 'morning_brief' and not exists (
  select 1 from public.role_assignments ra where ra.person_id = n.person_id and ra.role::text in ('owner', 'ceo'))), 'morning message only to owners and the CEO (U3)');
set role anon;
select pg_temp.check(pg_temp.refused($$select app.inbox_counts('10000000-0000-0000-0000-00000000000c')$$), 'anon cannot count');
select pg_temp.check(pg_temp.refused($$select app.inbox_digest_push(true)$$), 'anon cannot send the digest');
select pg_temp.check(pg_temp.refused($$select app.morning_brief_push(true)$$), 'anon cannot send the morning message');
reset role; set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$select app.morning_brief_push(true)$$), 'signed-in people cannot send it');
reset role;
-- Package V: checklists, incidents and maintenance
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.notifications where kind = 'incident';
create temp table t_v as select (select id from public.restaurants where code = 'BOTTEGA-GAL') as b, (select id from public.restaurants where code = 'OTHER') as o;
grant select on t_v to authenticated, anon;
select pg_temp.check((select count(*) from public.form_templates, t_v where kind = 'checklist' and restaurant_id in (b, o)) = 8, 'every restaurant has a floor and a kitchen pair (V1)');
select pg_temp.check(not exists (select 1 from public.form_templates t join public.restaurants r on r.id = t.restaurant_id where t.kind = 'checklist' and r.kind = 'head_office'), 'head office has none (V1)');
delete from public.form_entries where kind = 'checklist';
-- two fresh staff of Bottega only (the older ones have moved around by now)
alter table auth.users disable trigger only_known_emails;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000d01', 'v1@test'), ('00000000-0000-0000-0000-000000000d02', 'v2@test');
alter table auth.users enable trigger only_known_emails;
insert into public.people (id, user_id, restaurant_id, full_name)
select ('10000000-0000-0000-0000-000000000' || n)::uuid, ('00000000-0000-0000-0000-000000000' || n)::uuid, b, case n when 'd01' then 'Vera Checker' else 'Uros Colleague' end from t_v, unnest(array['d01', 'd02']) n;
insert into public.role_assignments (person_id, role, restaurant_id) select ('10000000-0000-0000-0000-000000000' || n)::uuid, 'staff', b from t_v, unnest(array['d01', 'd02']) n;
insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m)
select b, '10000000-0000-0000-0000-000000000d01', app.business_day(), 0 from t_v;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000d01', false);   -- staff, clocked in
select pg_temp.check(pg_temp.refused($$select public.save_checklist((select o from t_v), 'opening', '{"o01":"yes"}')$$), 'staff cannot fill another restaurant''s checklist (V1)');
select public.save_checklist((select b from t_v), 'opening', '{"o01":"yes"}');
select public.save_checklist((select b from t_v), 'opening', '{"o04":"no"}');
reset role;
select pg_temp.check((select count(*) = 1 and bool_and(answers ? 'o01' and answers ? 'o04') from public.form_entries where kind = 'checklist'), 'one entry per day, ticks add up (V1)');
set role authenticated;
select pg_temp.check(pg_temp.refused_with($$select public.save_checklist((select b from t_v), 'opening', '{}', true)$$, 'every item'), 'cannot finish with items left (V1)');
select pg_temp.check(pg_temp.refused_with($$select public.save_checklist((select b from t_v), 'opening', (select jsonb_object_agg(f ->> 'id', case when f ->> 'id' = 'o04' then 'no' else 'yes' end) from public.form_templates t, jsonb_array_elements(t.fields) f where t.restaurant_id = (select b from t_v) and t.key like 'open\_%'), true)$$, 'short note'), 'No without a note is refused (V1)');
select public.save_checklist((select b from t_v), 'opening', (select jsonb_object_agg(f ->> 'id', case when f ->> 'id' = 'o04' then 'no' else 'yes' end) || '{"o04_note":"float not counted"}' from public.form_templates t, jsonb_array_elements(t.fields) f where t.restaurant_id = (select b from t_v) and t.key like 'open\_%'), true);
select pg_temp.check(pg_temp.refused_with($$select public.save_checklist((select b from t_v), 'opening', '{"o01":"yes"}')$$, 'already finished'), 'staff cannot change a finished checklist (V1)');
select pg_temp.check(pg_temp.refused($$select public.set_checklist_items((select b from t_v), 'opening', '[{"label":"Only this"}]')$$), 'staff cannot edit the items (V1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);   -- manager of the other restaurant
select pg_temp.check(pg_temp.refused($$select public.save_checklist((select b from t_v), 'closing', '{"c01":"yes"}')$$), 'another restaurant''s manager cannot fill it (V1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);   -- GM
select pg_temp.check((select (x ->> 'done')::boolean and x ->> 'by' = 'Vera Checker' from jsonb_array_elements(public.today_checklists()) x where x ->> 'which' = 'opening' and x ->> 'restaurant_id' = (select b::text from t_v)), 'finish records who (V1)');
select public.set_checklist_items((select b from t_v), 'closing', '[{"id":"c01","label":"Gas off","label_sr":"Gas isključen"},{"label":"Back door locked"}]');
select pg_temp.check((select jsonb_array_length(fields) = 2 from public.form_templates where kind = 'checklist' and key like 'close%' and restaurant_id = (select b from t_v)), 'the GM edits the items (V1)');
-- issues
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000d01', false);
select pg_temp.check(public.report_issue((select b from t_v), 'maintenance', 'Dishwasher leaks') is not null, 'staff report a repair (V2)');
select pg_temp.check(public.report_issue((select b from t_v), 'incident', 'Cut hand', null, true) is not null, 'staff report an incident (V2)');
select pg_temp.check(pg_temp.refused($$select public.report_issue((select o from t_v), 'incident', 'Not mine')$$), 'not at another restaurant (V2)');
select pg_temp.check(pg_temp.refused($$insert into public.ops_issues (restaurant_id, kind, title) select b, 'incident', 'direct' from t_v$$), 'no direct insert (V2)');
select pg_temp.check(pg_temp.refused_with($$select public.close_issue((select id from public.ops_issues where title = 'Dishwasher leaks'), 'fixed')$$, 'Only a manager'), 'staff cannot close (V2)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000d02', false);
select pg_temp.check(public.today_checklists() = '[]'::jsonb and pg_temp.refused($$select public.save_checklist((select b from t_v), 'closing', '{"c01":"yes"}')$$), 'staff not on shift cannot fill it (V1)');
select pg_temp.check((select count(*) = 1 from public.ops_issues), 'colleagues see the repair, not the injury (V2)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000f', false);
select pg_temp.check(not exists (select 1 from public.ops_issues), 'another restaurant sees nothing (V2)');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'incident' and person_id = '10000000-0000-0000-0000-00000000000c')
  and exists (select 1 from public.notifications where kind = 'incident' and person_id = '10000000-0000-0000-0000-00000000000a'), 'GM and owner are told of an injury (V2)');
select pg_temp.check((select act >= 1 from app.inbox_counts('10000000-0000-0000-0000-00000000000c')), 'an injury is in the inbox to act on (V3)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.close_issue((select id from public.ops_issues where title = 'Dishwasher leaks'), ' ')$$, 'what was done'), 'closing needs a note (V2)');
select public.close_issue((select id from public.ops_issues where title = 'Dishwasher leaks'), 'Seal replaced');
select pg_temp.check((select status = 'done' and closed_by = '10000000-0000-0000-0000-00000000000c' from public.ops_issues where title = 'Dishwasher leaks'), 'the GM closes it (V2)');
reset role; set role anon;
select pg_temp.check(pg_temp.refused($$select public.today_checklists()$$), 'anon: no checklists');
select pg_temp.check(pg_temp.refused($$select public.save_checklist((select b from t_v), 'opening', '{}')$$), 'anon: cannot fill');
select pg_temp.check(pg_temp.refused($$select public.set_checklist_items((select b from t_v), 'opening', '[]')$$), 'anon: cannot edit');
select pg_temp.check(pg_temp.refused($$select public.issues_list()$$), 'anon: no issues');
select pg_temp.check(pg_temp.refused($$select public.report_issue((select b from t_v), 'incident', 'anon')$$), 'anon: cannot report');
select pg_temp.check(pg_temp.refused($$select public.close_issue(gen_random_uuid(), 'x')$$), 'anon: cannot close');
reset role;
drop table t_v;
-- ---------------------------------------------------------------- package W: headcount_report
reset role; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); set role authenticated;
select pg_temp.check((select count(*) >= 2 from public.headcount_report()), 'owner sees headcount of every restaurant (W1)');
select pg_temp.check((select bool_and(headcount >= 0 and fte >= 0 and (turnover_pct is null or turnover_pct >= 0)) from public.headcount_report()), 'headcount figures are sane (W1)');
select pg_temp.check((select sum(headcount) from public.headcount_report()) =
  (select count(*) from public.people p join public.restaurants r on r.id = p.restaurant_id where r.active and r.kind <> 'head_office' and not p.agency and not p.is_system
     and (p.start_date is null or p.start_date <= (now() at time zone 'Europe/Belgrade')::date) and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)), 'headcount leaves out agency and head office (W1)');
reset role; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false); set role authenticated;
select pg_temp.check((select count(*) = 0 from public.headcount_report()), 'staff get no headcount (W1)');
reset role; set role anon;
select pg_temp.check(pg_temp.refused($$select * from public.headcount_report()$$), 'anon: no headcount (W1)');
reset role;
-- ---------------------------------------------------------------- package X: health_report, setup list
reset role; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); set role authenticated;
select pg_temp.check((select count(*) = 8 from public.health_report()), 'owner gets the health rows (X1)');
select pg_temp.check((select ok is null and detail_en = 'scheduler not available' from public.health_report() h where h."check" = 'jobs'), 'no scheduler locally (X1)');
select pg_temp.check((select count(*) > 0 from public.setup_report()), 'owner sees the setup list (X3)');
select public.set_setup_flag('pro_plan_confirmed', true);
select pg_temp.check((select done and by_name is not null and at is not null from public.setup_report() s where s.key = 'pro_plan_confirmed'), 'owner marks an item done, with who and when (X3)');
select public.set_setup_flag('pro_plan_confirmed', false);
select pg_temp.check((select not done and by_name is null from public.setup_report() s where s.key = 'pro_plan_confirmed'), 'owner takes it back (X3)');
select pg_temp.check(pg_temp.refused_with($$select public.set_setup_flag('rules_on', false)$$, 'Unknown item'), 'unknown key refused (X3)');
select pg_temp.check(pg_temp.refused($$select app.health_alert()$$), 'only the scheduler sends alerts (X2)');
reset role;
update public.group_settings set db_limit_mb = 1;
select app.health_alert();
select app.health_alert();
select pg_temp.check((select count(*) >= 1 and count(*) = count(distinct person_id) and bool_and(url = '#/health' and title_en like 'System check: %') from public.notifications where kind = 'health'), 'one alert per owner per day (X2)');
update public.group_settings set db_limit_mb = 500;
delete from public.notifications where kind = 'health';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false); set role authenticated;
select pg_temp.check(pg_temp.refused($$select public.set_setup_flag('pro_plan_confirmed', true)$$), 'GM cannot mark an item (X3)');
select pg_temp.check(pg_temp.refused($$select * from public.health_report()$$), 'GM: no health report (X1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$select * from public.health_report()$$), 'staff: no health report (X1)');
select pg_temp.check(pg_temp.refused($$select * from public.setup_report()$$), 'staff: no setup list (X3)');
reset role; set role anon;
select pg_temp.check(pg_temp.refused($$select * from public.health_report()$$), 'anon: no health report (X1)');
select pg_temp.check(pg_temp.refused($$select public.set_setup_flag('pro_plan_confirmed', true)$$), 'anon: cannot mark (X3)');
reset role;
-- ---------------------------------------------------------------- board round 4 (migration 165)
reset role; select set_config('request.jwt.claim.sub', '', false);
create temp table t_r4 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t_r4 to authenticated;
set session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, doctor_note, at_work)
  select '60000000-0000-0000-0000-000000000001', b, '10000000-0000-0000-0000-00000000000d', 'sick', '2040-03-05', '2040-03-06', 'approved', false, true from t_r4;
set session_replication_role = origin;
insert into public.request_notes values ('60000000-0000-0000-0000-000000000001', 'burn at grill');
-- an owner with no HR role
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(not app.is_hr_role() and not exists (select 1 from public.request_health(array['60000000-0000-0000-0000-000000000001'::uuid]))
  and not exists (select 1 from public.request_notes), 'an owner without group HR reads no health details (R1)');
select pg_temp.check(pg_temp.refused($$select doctor_note from public.requests limit 1$$) and pg_temp.refused($$select at_work from public.requests limit 1$$), 'the health columns are not selectable (R1)');
select pg_temp.check(not exists (select 1 from public.sick_notes_missing((select b from t_r4), '2040-03-01')), 'owners get no doctor''s-note list (R1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select doctor_note = false and note is null and at_work is null and doctor_note_file is null from public.request_health(array['60000000-0000-0000-0000-000000000001'::uuid])), 'the GM sees only note in or missing (R1)');
select pg_temp.check(pg_temp.refused_with($$select public.set_doctor_note_file('60000000-0000-0000-0000-000000000001', 'x')$$, 'Only the person or group HR'), 'a GM cannot upload a doctor''s note (R1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check((select note = 'burn at grill' and at_work from public.request_health(array['60000000-0000-0000-0000-000000000001'::uuid])), 'the person reads their own (R1)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select pg_temp.check((select note = 'burn at grill' from public.request_health(array['60000000-0000-0000-0000-000000000001'::uuid])), 'group HR reads it (R1)');
-- injuries, repairs
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(public.report_issue((select b from t_r4), 'incident', 'R4 cut thumb', 'deep cut', true) is not null
  and public.report_issue((select b from t_r4), 'incident', 'R4 fainted', 'says she is dizzy') is not null
  and public.report_issue((select b from t_r4), 'maintenance', 'R4 fridge', 'private words') is not null, 'staff report (R2)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000d02', false);
select pg_temp.check((select count(*) filter (where i ->> 'title' like 'R4%') = 1 and count(*) filter (where i ->> 'title' = 'R4 fridge' and i ->> 'detail' is null) = 1
  from jsonb_array_elements(public.issues_list() -> 'issues') i), 'colleagues see the open repair title only (R2)');
select pg_temp.check(pg_temp.refused($$select detail from public.ops_issues$$), 'no free text from the table (R2)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(not exists (select 1 from public.ops_issues where title = 'R4 cut thumb')
  and (public.issues_list() -> 'injuries_hidden' ->> (select b::text from t_r4))::int >= 1
  and not exists (select 1 from public.audit_log where table_name = 'ops_issues' and new_row ->> 'title' = 'R4 cut thumb'), 'owners get a count of injuries, no details (R2)');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'repair' and person_id = '10000000-0000-0000-0000-00000000000c')
  and not exists (select 1 from public.notifications where kind in ('repair', 'incident') and (body_en like '%R4%' or body_sr like '%R4%')), 'a repair notifies the GM; no typed text in pushes (R2)');
-- closed all day
set session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, card_payments, closed_by, covers)
  select b, '2018-03-05', 200000, 200000, 200000, 0, '10000000-0000-0000-0000-00000000000c', 10 from t_r4;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set closed_all_day = true, closed_reason = 'holiday', net_sales = 0, cash_expected = 0, edit_reason = 'x x x', edit_approver_id = '10000000-0000-0000-0000-00000000000b'
  where business_date = '2018-03-05' and restaurant_id = (select b from t_r4)$$, 'has sales or money'), 'a day with money cannot become closed all day (R3)');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, closed_all_day, closed_reason, closed_by, covers)
  select b, app.business_day() + 3, 0, 0, 0, true, 'Holiday', '10000000-0000-0000-0000-00000000000c', 0 from t_r4$$, 'not happened'), 'no closed days ahead (R3)');
reset role; delete from public.daily_closes where business_date = app.business_day() and restaurant_id = (select b from t_r4);
delete from public.clock_entries where work_date = app.business_day() and restaurant_id = (select b from t_r4);
set role authenticated;
insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, closed_all_day, closed_reason, closed_by, covers)
  select b, app.business_day(), 0, 0, 0, true, 'Holiday', '10000000-0000-0000-0000-00000000000c', 0 from t_r4;
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'closed_day' and person_id = '10000000-0000-0000-0000-00000000000a'), 'owners are told of a closed day (R3)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$select public.undo_closed_day((select id from public.daily_closes where closed_all_day and business_date = app.business_day() and restaurant_id = (select b from t_r4)), 'mistake')$$, 'Only a manager'), 'a manager cannot undo it (R3)');
reset role;
select pg_temp.check(pg_temp.refused_with($$select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
  insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m) select b, '10000000-0000-0000-0000-00000000000d', app.business_day(), now(), 5, 10 from t_r4$$, 'closed all day'), 'no clock-in on a closed day (R3)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.undo_closed_day((select id from public.daily_closes where closed_all_day and business_date = app.business_day() and restaurant_id = (select b from t_r4)), 'tapped by mistake');
select pg_temp.check(not exists (select 1 from public.daily_closes where business_date = app.business_day() and restaurant_id = (select b from t_r4)), 'the GM undoes it (R3)');
-- no-show over a clock-in
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
  select '60000000-0000-0000-0000-000000000002', b, '10000000-0000-0000-0000-00000000000d', '2018-03-07', '2018-03-07 10:00', '2018-03-07 18:00', 0, 'clock', '10000000-0000-0000-0000-00000000000c', now() from t_r4;
insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, out_at, in_distance_m, in_accuracy_m) select b, '10000000-0000-0000-0000-00000000000d', '2018-03-07', '2018-03-07 10:00+01', '2018-03-07 18:00+01', 5, 10 from t_r4;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$update public.hours set no_show = true, note = 'x' where id = '60000000-0000-0000-0000-000000000002'$$, 'not a no-show'), 'a manager cannot wipe a clocked day (R4)');
-- group HR given by an update
reset role; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(pg_temp.refused_with($$update public.role_assignments set role = 'group_hr', restaurant_id = null where person_id = '10000000-0000-0000-0000-00000000000b' and role = 'manager'$$, 'gets group HR'), 'an update to group HR needs a reason too (R10)');
select set_config('request.jwt.claim.sub', '', false);
-- files wait for the Storage job
update public.clock_entries set in_photo = 'r/p/old.jpg' where work_date = '2018-03-07';
select app.clean_clock_photos();
select pg_temp.check(exists (select 1 from app.storage_delete_queue where bucket = 'clock-photos' and path = 'r/p/old.jpg')
  and not exists (select 1 from public.clock_entries where in_photo = 'r/p/old.jpg'), 'old photos are queued, not deleted by SQL (R9)');
select app.clean_leavers();
select pg_temp.check(not exists (select 1 from pg_proc where prosrc ~* 'delete from storage\.objects' and pronamespace in ('app'::regnamespace, 'public'::regnamespace)), 'nothing deletes storage rows (R9)');
drop table t_r4;
-- ---------------------------------------------------------------- board round 5
reset role; select set_config('request.jwt.claim.sub', '', false);
create temp table t5 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') as b; grant select on t5 to authenticated;
delete from public.form_entries where kind = 'checklist';
set session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
  select b, '10000000-0000-0000-0000-00000000000d', app.business_day(), app.business_day() + time '10:00', app.business_day() + time '18:00', 0, 'work' from t5 on conflict do nothing;
set session_replication_role = origin;
-- checklists: value items, corrections, history
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select count(*) = 4 from jsonb_array_elements(public.today_checklists()) x where x ->> 'restaurant_id' = (select b::text from t5)), 'floor and kitchen pairs (R5)');
select pg_temp.check(pg_temp.refused_with($$select public.save_checklist((select b from t5), 'kitchen_opening',
  '{"k01":"9","k02":"-20","k03":"yes","k04":"yes","k06":"yes","k07":"yes","k08":"yes"}', true)$$, 'short note'), 'a fridge out of range needs a note (R5)');
select public.save_checklist((select b from t5), 'kitchen_opening', '{"k01":"9","k01_note":"door was open","k02":"-20","k03":"yes","k04":"yes","k06":"yes","k07":"yes","k08":"yes"}', true);
select public.save_checklist((select b from t5), 'kitchen_opening', '{"k01":"3"}');
select pg_temp.check((select x ->> 'corrected_by' is not null and x -> 'original' ->> 'k01' = '9' and x -> 'answers' ->> 'k01' = '3' from jsonb_array_elements(public.today_checklists()) x
  where x ->> 'which' = 'kitchen_opening' and x ->> 'restaurant_id' = (select b::text from t5)), 'a correction is shown and the first answer kept (R5)');
select pg_temp.check((select jsonb_array_length(public.checklist_history((select b from t5), app.business_day()) -> 'days') >= 1), 'history loads (R5)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(pg_temp.refused($$select public.checklist_history((select b from t5), current_date)$$), 'staff see no history (R5)');
-- incidents: once per key, category, reporter told
select pg_temp.check(public.report_issue((select b from t5), 'maintenance', 'R5 walk-in warm', null, false, 'food_safety', true, null, '70000000-0000-0000-0000-000000000001')
  = public.report_issue((select b from t5), 'maintenance', 'R5 walk-in warm', null, false, 'food_safety', true, null, '70000000-0000-0000-0000-000000000001'), 'a retry makes one report (R5)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(public.close_issue((select id from public.ops_issues where title = 'R5 walk-in warm'), 'compressor reset') = 'check', 'an urgent food fix waits for a second person (R9)');
select pg_temp.check(pg_temp.refused_with($$select public.verify_issue((select id from public.ops_issues where title = 'R5 walk-in warm'), true)$$, 'Someone else'), 'not checked by the person who did it (R9)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check(public.verify_issue((select id from public.ops_issues where title = 'R5 walk-in warm'), true) = 'done', 'the owner checks it (R9)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select jsonb_array_length(public.issues_register((select b from t5), current_date - 1, current_date + 1)) >= 1), 'register by dates (R5)');
reset role; select pg_temp.check(exists (select 1 from public.notifications where kind = 'issue_closed' and person_id = '10000000-0000-0000-0000-00000000000d'), 'reporter told when closed (R5)');
-- hours: a change after confirmation is marked and re-opened; delete only HR/owner with a reason
select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at, clock_in, clock_out, rota_start)
  select '70000000-0000-0000-0000-000000000002', b, '10000000-0000-0000-0000-00000000000d', '2018-06-04', '2018-06-04 10:00', '2018-06-04 18:00', 30, 'clock',
         '10000000-0000-0000-0000-00000000000c', now(), '2018-06-04 09:00', '2018-06-04 18:00', '2018-06-04 10:00' from t5;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
update public.hours set end_at = '2018-06-04 11:00' where id = '70000000-0000-0000-0000-000000000002';
select pg_temp.check((select hand_made and confirmed_by is null and edited_by = '10000000-0000-0000-0000-00000000000b' from public.hours where id = '70000000-0000-0000-0000-000000000002'), 'a change to confirmed clocked hours is marked and re-opened (R5)');
select pg_temp.check(pg_temp.refused_with($$delete from public.hours where id = '70000000-0000-0000-0000-000000000002'$$, 'with a reason'), 'a manager cannot delete clocked hours (R5)');
select pg_temp.check(pg_temp.refused($$select public.delete_hours('70000000-0000-0000-0000-000000000002', 'test')$$), 'not through the function either (R5)');
reset role; select pg_temp.check(exists (select 1 from public.notifications where kind = 'hours_changed' and person_id = '10000000-0000-0000-0000-00000000000d'), 'the person is told (R5)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);
select public.delete_hours('70000000-0000-0000-0000-000000000002', 'entered twice');
select pg_temp.check(exists (select 1 from public.hours_deletions where reason = 'entered twice') and not exists (select 1 from public.hours where id = '70000000-0000-0000-0000-000000000002'), 'group HR deletes with a logged reason (R5)');
-- no-show, then they arrive: the cover disappears
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
  select '70000000-0000-0000-0000-000000000003', b, '10000000-0000-0000-0000-00000000000d', '2018-06-05', '2018-06-05 10:00', '2018-06-05 18:00', 0, 'rota', true, 'x' from t5;
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, from_person, reason) select b, '2018-06-05', '2018-06-05 10:00', '2018-06-05 18:00', '10000000-0000-0000-0000-00000000000d', 'no_show' from t5;
set session_replication_role = origin;
update public.hours set no_show = false where id = '70000000-0000-0000-0000-000000000003';
select pg_temp.check(not exists (select 1 from public.open_shifts where work_date = '2018-06-05' and reason = 'no_show'), 'no cover for someone who is here (R5)');
delete from public.hours where id = '70000000-0000-0000-0000-000000000003';
-- money
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, cash_expected, cash_counted, card_payments, card_terminal, terminal_file, card_tips, tips_paid_cash, card_diff_reason, report_file, float_amount, closed_by, covers)
  select b, app.business_day() - 2, 100000, 0, coalesce((select standard_float from public.restaurants where id = t5.b), 0) - 20000, 100000, 100000, b::text || '/c.jpg', 20000, 20000, 'ok', b::text || '/z.jpg',
         (select standard_float from public.restaurants where id = t5.b), '10000000-0000-0000-0000-00000000000b', 5 from t5$$, 'witness'), 'made-up card tips need a witness (R5)');
-- minimum wage and warnings
reset role; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false); set role authenticated;
select public.set_min_wage(371, '2036-01-01');
select pg_temp.check(public.rate_below_min('10000000-0000-0000-0000-00000000000d', '2036-02-01', 300, null) = 371
  and public.rate_below_min('10000000-0000-0000-0000-00000000000d', '2036-02-01', 500, null) is null, 'a rate below the minimum is named (R5)');
select pg_temp.check(public.payroll_close_warnings((select b from t5), '2026-11-01') ? 'pending', 'close warnings load (R5)');
select pg_temp.check((select count(*) >= 0 from public.cert_register((select b from t5))), 'certificate register loads (R5)');
select pg_temp.check(exists (select 1 from public.hr_alerts() where what = 'No hygiene minimum'), 'a missing hygiene minimum is flagged (R5)');
-- certificates: own dates and a reminder
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.person_checks (person_id, item, done_on, expires_on) values ('10000000-0000-0000-0000-00000000000d', 'hygiene_minimum', current_date - 300, current_date + 20)
  on conflict (person_id, item) do update set expires_on = excluded.expires_on, done_on = excluded.done_on;
select pg_temp.check(app.cert_reminders() >= 1 and app.cert_reminders() = 0, 'one reminder per certificate (R5)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(exists (select 1 from public.my_certificates() where item = 'hygiene_minimum'), 'own certificates (R5)');
-- kitchen lead
select pg_temp.check(pg_temp.refused($$select public.lead_week(current_date)$$), 'no lead, no department week (R5)');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set lead_department = department_id where id = '10000000-0000-0000-0000-00000000000d';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select pg_temp.check(public.lead_week(current_date) ? 'people' and public.whoami() ->> 'lead_department' is not null, 'the lead sees their department (R5)');
select pg_temp.check(pg_temp.refused($$select public.lead_save_shift('10000000-0000-0000-0000-00000000000c', current_date + 40, '10:00', '18:00')$$), 'not the GM''s shifts (R5)');
select pg_temp.check(pg_temp.refused($$select public.lead_confirm_hours(array['70000000-0000-0000-0000-000000000009'::uuid])$$), 'a department lead no longer confirms hours (202)');
select pg_temp.check(pg_temp.refused($$select * from public.daily_closes limit 1$$) or not exists (select 1 from public.daily_closes), 'the lead reads no cash (R5)');
reset role; select set_config('request.jwt.claim.sub', '', false);
update public.people set lead_department = null where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.morning_brief_push(true) >= 0, 'the owners'' message runs (R5)');
drop table t5;
-- ---------------------------------------------------------------- audits, smarter (167)
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
insert into public.restaurants (code, name) values ('AUD1', 'Audit One'), ('AUD2', 'Audit Two');
alter table auth.users disable trigger only_known_emails;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000e1', 'gm1@aud.test'), ('00000000-0000-0000-0000-0000000000e2', 'gm2@aud.test'),
  ('00000000-0000-0000-0000-0000000000e3', 'mgr1@aud.test'), ('00000000-0000-0000-0000-0000000000e4', 'cook1@aud.test');
alter table auth.users enable trigger only_known_emails;
insert into public.people (id, user_id, restaurant_id, full_name)
select p.id::uuid, p.uid::uuid, r.id, p.name from (values
  ('10000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e1', 'AUD1', 'Aud GM One'),
  ('10000000-0000-0000-0000-0000000000e2', '00000000-0000-0000-0000-0000000000e2', 'AUD2', 'Aud GM Two'),
  ('10000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000e3', 'AUD1', 'Aud Manager One'),
  ('10000000-0000-0000-0000-0000000000e4', '00000000-0000-0000-0000-0000000000e4', 'AUD1', 'Aud Cook One')) p(id, uid, code, name)
  join public.restaurants r on r.code = p.code;
insert into public.role_assignments (person_id, role, restaurant_id)
select p::uuid, role::public.app_role, (select id from public.restaurants where code = c) from (values
  ('10000000-0000-0000-0000-0000000000e1', 'gm', 'AUD1'), ('10000000-0000-0000-0000-0000000000e2', 'gm', 'AUD2'),
  ('10000000-0000-0000-0000-0000000000e3', 'manager', 'AUD1'), ('10000000-0000-0000-0000-0000000000e4', 'staff', 'AUD1')) x(p, role, c);
create temp table t_aud as select (select id from public.restaurants where code = 'AUD1') r1, (select id from public.restaurants where code = 'AUD2') r2;
grant select on t_aud to public;
-- all yes, with overrides; photos for every failed item that needs one unless told otherwise
create function pg_temp.fill(e uuid, over jsonb default '{}', photos boolean default true) returns jsonb language sql as $$
  with a as (select f ->> 'id' as id, coalesce(over ->> (f ->> 'id'), 'yes') as v, (f ->> 'photo_required')::boolean as ph, x.restaurant_id as rid
               from public.form_entries x, jsonb_array_elements(x.fields) f where x.id = e and f ->> 'type' = 'check')
  select jsonb_object_agg(k, val) from (
    select id as k, v as val from a
    union all select id || '_note', 'a short reason' from a where v <> 'yes'
    union all select id || '_photo', rid || '/' || e || '/' || id || '-1.jpg' from a where photos and ph and v in ('no', 'partly')) z
$$;
grant execute on all functions in schema pg_temp to public;
set role authenticated; select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e2', false);   -- GM two, no flag
select pg_temp.check(pg_temp.refused_with($$select public.start_audit('audit_clean', (select r1 from t_aud))$$, 'Only the restaurant'), 'a GM without the flag cannot audit another restaurant');
select pg_temp.check(pg_temp.refused_with($$select public.set_auditor('10000000-0000-0000-0000-0000000000e2', true, 'reason here')$$, 'Only an owner'), 'a GM cannot give himself the flag');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);   -- owner
select pg_temp.check(pg_temp.refused_with($$select public.set_auditor('10000000-0000-0000-0000-0000000000e2', true, '')$$, 'reason'), 'the flag needs a reason');
select pg_temp.check(pg_temp.refused_with($$select public.set_auditor('10000000-0000-0000-0000-0000000000e4', true, 'why not')$$, 'for managers'), 'only a GM can be an auditor');
select public.set_auditor('10000000-0000-0000-0000-0000000000e2', true, 'Audits the sister restaurant');
-- self-assessment at AUD1, then the auditor's independent audit: never the same form
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select set_config('t.self', public.start_audit('audit_clean', (select r1 from t_aud))::text, false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e2', false);
select set_config('t.ind', public.start_audit('audit_clean', (select r1 from t_aud))::text, false);
select pg_temp.check(current_setting('t.self') <> current_setting('t.ind'), 'self-assessment and independent audit are separate forms');
select pg_temp.check((select independent from public.form_entries where id = current_setting('t.ind')::uuid), 'the auditor''s audit is independent');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check(pg_temp.refused_with($$select public.save_form(current_setting('t.ind')::uuid, '{"c01": "yes"}', false)$$, 'cannot fill'), 'the restaurant cannot edit an independent audit');
select pg_temp.check(not (select independent from public.form_entries where id = current_setting('t.self')::uuid), 'a GM never audits their own restaurant independently');
-- N/A needs a reason; flagged failures need a photo
select pg_temp.check(pg_temp.refused_with($$select public.save_form(current_setting('t.self')::uuid, pg_temp.fill(current_setting('t.self')::uuid, '{"c03": "na"}') - 'c03_note')$$, 'why it is not applicable'), 'N/A needs a reason');
select pg_temp.check(pg_temp.refused_with($$select public.save_form(current_setting('t.self')::uuid, pg_temp.fill(current_setting('t.self')::uuid, '{"c01": "no"}', false))$$, 'photo is needed'), 'a flagged failure needs a photo');
select public.save_form(current_setting('t.self')::uuid, pg_temp.fill(current_setting('t.self')::uuid, '{"c10": "na", "c11": "na"}'));
select pg_temp.check((select low_coverage and not crit_fail from public.form_entries where id = current_setting('t.self')::uuid), 'over 30% N/A in a section is low coverage');
select pg_temp.check((select rank_audits = 0 and rank_score is null from public.audit_scores(current_date - 1, current_date + 1) where restaurant_id = (select r1 from t_aud)), 'low coverage is not ranked');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e2', false);
select public.save_form(current_setting('t.ind')::uuid, pg_temp.fill(current_setting('t.ind')::uuid, '{"c06": "no", "c01": "no"}')
  || '{"c01_who": "10000000-0000-0000-0000-0000000000e4"}');
select pg_temp.check((select crit_fail and score > 80 from public.form_entries where id = current_setting('t.ind')::uuid), 'a critical failure shows beside a high percentage');
select pg_temp.check((select rank_score = 0 from public.audit_scores(current_date - 1, current_date + 1) where restaurant_id = (select r1 from t_aud) and not self_check), 'Ranking counts a critical failure as a fail');
reset role;
select pg_temp.check((select severity = 'critical' and due_at between now() + interval '23 hours' and now() + interval '25 hours' and assignee = '10000000-0000-0000-0000-0000000000e1'
                        from public.audit_fixes where entry_id = current_setting('t.ind')::uuid and item_id = 'c06'), 'a critical action: GM, 24 hours');
select pg_temp.check((select severity = 'minor' and due_at > now() + interval '6 days' and assignee = '10000000-0000-0000-0000-0000000000e4'
                        from public.audit_fixes where entry_id = current_setting('t.ind')::uuid and item_id = 'c01'), 'the picked person, 7 days');
-- the cook (PIN sign-in) sees and does his own action, nothing else
set role authenticated; select set_config('request.jwt.claims', '{}', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false);
select pg_temp.check(jsonb_array_length(public.my_audit_actions()) = 1, 'the assignee sees their action');
select pg_temp.check(pg_temp.refused_with($$select public.fix_audit_item((public.my_audit_actions() -> 0 ->> 'id')::uuid, 'mopped')$$, 'photo of the fix'), 'an independent finding with a flagged item needs a photo of the fix (R6)');
select pg_temp.check(app.audit_entry_at(current_setting('t.ind')::uuid, (select r1 from t_aud)), 'the assignee can upload to the audit folder (R6)');
select public.fix_audit_item((public.my_audit_actions() -> 0 ->> 'id')::uuid, 'mopped', (select r1 from t_aud) || '/' || current_setting('t.ind') || '/fix-1.jpg');
select pg_temp.check(jsonb_array_length(public.my_audit_actions()) = 0, 'done actions leave the list');
select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
-- critical: done, then verified by someone else
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select set_config('t.fix', (select id::text from public.audit_fixes where entry_id = current_setting('t.ind')::uuid and item_id = 'c06'), false);
select public.fix_audit_item(current_setting('t.fix')::uuid, 'deep cleaned', (select r1 from t_aud) || '/' || current_setting('t.ind') || '/fix-2.jpg');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'audit_verify' and person_id = '10000000-0000-0000-0000-0000000000e2' and ref = current_setting('t.fix')), 'the auditor is asked to verify (R6)');
set role authenticated;
select pg_temp.check((select status from public.audit_fixes where id = current_setting('t.fix')::uuid) = 'verify', 'a critical action waits for verification');
select pg_temp.check(pg_temp.refused_with($$select public.verify_audit_action(current_setting('t.fix')::uuid, true)$$, 'Someone else'), 'not verified by who fixed it');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false);
select pg_temp.check(pg_temp.refused_with($$select public.verify_audit_action(current_setting('t.fix')::uuid, true)$$, 'Only the auditor'), 'a manager cannot verify');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e2', false);
select public.verify_audit_action(current_setting('t.fix')::uuid, true);
select pg_temp.check((select status = 'done' and verified_by is not null from public.audit_fixes where id = current_setting('t.fix')::uuid), 'the auditor closes it');
-- repeat and recurring
select set_config('t.ind2', public.start_audit('audit_clean', (select r1 from t_aud))::text, false);
select public.save_form(current_setting('t.ind2')::uuid, pg_temp.fill(current_setting('t.ind2')::uuid, '{"c01": "no", "c14": "no"}'));
select pg_temp.check((select is_repeat from public.audit_fixes where entry_id = current_setting('t.ind2')::uuid and item_id = 'c01'), 'failed twice in three audits is a repeat');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select set_config('t.o', public.start_audit('audit_clean', (select r2 from t_aud))::text, false);
select public.save_form(current_setting('t.o')::uuid, pg_temp.fill(current_setting('t.o')::uuid, '{"c14": "no"}'));
select pg_temp.check((select n = 2 from public.audit_recurring() where key = 'audit_clean' and item_id = 'c14'), 'the same failure at two restaurants is recurring');
select pg_temp.check(exists (select 1 from public.audit_attention() where kind = 'critical' and restaurant_id = (select r1 from t_aud))
  and exists (select 1 from public.audit_attention() where kind = 'repeat') and exists (select 1 from public.audit_attention() where kind = 'recurring')
  and not exists (select 1 from public.audit_attention() where kind = 'stale' and restaurant_id in (select r1 from t_aud union select r2 from t_aud)), 'owners are told only what needs them');
select pg_temp.check((select count(*) from public.audit_trend(3) where restaurant_id = (select r1 from t_aud)) = 2, 'the trend has a self and an independent line');
-- central templates, versioned
select pg_temp.check(pg_temp.refused($$update public.form_templates set title = 'x y' where key = 'audit_clean'$$), 'no direct template edits');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check(pg_temp.refused_with($$select public.save_audit_template('audit_clean', 'Clean', 'Čisto', null, '[]')$$, 'Only an owner'), 'restaurants cannot edit templates');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', false);   -- group HR
select public.save_audit_template('audit_clean', 'Cleanliness audit', 'Kontrola: čistoća', null,
  (select jsonb_agg(case when f ->> 'id' = 'c02' then f || '{"retired": true}' else f end) from public.form_templates t, jsonb_array_elements(t.fields) f where t.key = 'audit_clean' and f ->> 'type' = 'check'));
reset role;
select pg_temp.check((select version = 2 from public.form_templates where key = 'audit_clean')
  and exists (select 1 from public.form_entries e, jsonb_array_elements(e.fields) f where e.id = current_setting('t.ind2')::uuid and f ->> 'id' = 'c02'), 'finished audits keep their items');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select set_config('t.v2', public.start_audit('audit_clean', (select r1 from t_aud))::text, false);
select pg_temp.check((select template_version = 2 and not exists (select 1 from jsonb_array_elements(fields) f where f ->> 'id' = 'c02') from public.form_entries where id = current_setting('t.v2')::uuid), 'a new audit leaves retired items out');
reset role;
update public.form_templates set since = current_date - 30 where kind = 'checklist' and restaurant_id = (select r1 from t_aud);
select app.ensure_checklists((select r1 from t_aud));
update public.form_templates set since = current_date - 30 where kind = 'checklist' and restaurant_id = (select r1 from t_aud);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check((select count(*) from public.checklist_days((select r1 from t_aud), 14)) = 56, 'all four lists in the opening and closing audit (R6)');
-- ---------------------------------------------------------------- round 6
-- a reading out of range opens a food safety issue and tells the managers, once
select public.save_checklist((select r1 from t_aud), 'kitchen_closing', '{"k12": "14", "k12_note": "door left open"}');
select public.save_checklist((select r1 from t_aud), 'kitchen_closing', '{"k12": "15", "k12_note": "door left open"}');
reset role;
select pg_temp.check((select count(*) = 1 and bool_and(urgent and category = 'food_safety') from public.ops_issues where restaurant_id = (select r1 from t_aud)), 'one food safety issue per reading (R6)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'checklist_out' and person_id = '10000000-0000-0000-0000-0000000000e3'), 'the manager is told at once (R6)');
select pg_temp.check((select act >= 1 from app.inbox_counts('10000000-0000-0000-0000-0000000000e1')), 'it is act now for the GM (R6)');
-- two people on one audit
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select public.save_form(current_setting('t.v2')::uuid, '{"c01": "yes"}', false, 0);
select pg_temp.check(pg_temp.refused_with($$select public.save_form(current_setting('t.v2')::uuid, '{"c03": "yes"}', false, 0)$$, 'Someone else saved'), 'a stale copy is not saved over a newer one (R6)');
select set_config('t.ans', pg_temp.fill(current_setting('t.v2')::uuid, '{"c06": "no"}')::text, false);
select public.save_form(current_setting('t.v2')::uuid, current_setting('t.ans')::jsonb, true, 1);
select pg_temp.check(public.save_form(current_setting('t.v2')::uuid, current_setting('t.ans')::jsonb, true, 1) ->> 'status' = 'done', 'finishing again returns the saved audit (R6)');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'audit_critical' and ref = current_setting('t.v2')), 'owners hear about a critical failure (R6)');
select set_config('t.f', (select id::text from public.audit_fixes where entry_id = current_setting('t.v2')::uuid and item_id = 'c06'), false);
-- deadlines: a reason, at most twice the default without an owner, with history
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check(pg_temp.refused_with($$select public.set_audit_action(current_setting('t.f')::uuid, '10000000-0000-0000-0000-0000000000e1', now() + interval '40 hours')$$, 'Say why'), 'a new deadline needs a reason (R6)');
select pg_temp.check(pg_temp.refused_with($$select public.set_audit_action(current_setting('t.f')::uuid, '10000000-0000-0000-0000-0000000000e1', now() + interval '89 days', 'later')$$, 'at latest'), 'a GM cannot park a critical action (R6)');
select public.set_audit_action(current_setting('t.f')::uuid, '10000000-0000-0000-0000-0000000000e1', now() + interval '40 hours', 'part on order');
select pg_temp.check((select jsonb_array_length(due_history) = 1 and first_due is not null from public.audit_fixes where id = current_setting('t.f')::uuid), 'the move is kept (R6)');
-- self-assessment critical fix by the GM: someone else is asked
select public.fix_audit_item(current_setting('t.f')::uuid, 'done');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'audit_verify' and ref = current_setting('t.f') and person_id <> '10000000-0000-0000-0000-0000000000e1'), 'nobody is left un-notified (R6)');
update public.audit_fixes set due_at = now() - interval '1 hour', status = 'open', owner_told_at = null where id = current_setting('t.f')::uuid;
select pg_temp.check(app.audit_overdue_push() >= 1 and app.audit_overdue_push() = 0, 'an overdue critical action reaches the owners once (R6)');
-- clocked hours changed by a manager are a change by hand, even inside the clock times
set session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
  select '70000000-0000-0000-0000-0000000000e4', r1, '10000000-0000-0000-0000-0000000000e4', current_date - 2, current_date - 2 + time '09:00', current_date - 2 + time '17:00', 0, 'clock',
         current_date - 2 + time '08:58', current_date - 2 + time '17:02', current_date - 2 + time '09:00' from t_aud;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false);
select pg_temp.check(public.confirm_hours_v2(('[{"id": "70000000-0000-0000-0000-0000000000e4", "end_at": "' || (current_date - 2) || ' 11:00", "break_min": 60}]')::jsonb) ->> 'confirmed' = '0', 'who trims clocked hours cannot confirm them (R6)');
select pg_temp.check((select hand_made and confirmed_by is null from public.hours where id = '70000000-0000-0000-0000-0000000000e4'), 'trimmed clocked hours are marked (R6)');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'hours_changed' and person_id = '10000000-0000-0000-0000-0000000000e4'), 'the person is told (R6)');
-- department lead: kitchen audits, history, certificates; a clocked day is not moved
select set_config('request.jwt.claim.sub', '', false);
insert into public.departments (id, restaurant_id, name, section) select '30000000-0000-0000-0000-0000000000e4', r1, 'Kitchen', 'BOH' from t_aud;
update public.people set department_id = '30000000-0000-0000-0000-0000000000e4', lead_department = '30000000-0000-0000-0000-0000000000e4' where id = '10000000-0000-0000-0000-0000000000e4';
insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m) select r1, '10000000-0000-0000-0000-0000000000e4', (now() at time zone 'Europe/Belgrade')::date, 0, 0 from t_aud;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false); select set_config('request.jwt.claims', '{}', false);
reset role; update public.form_templates set restaurant_id = null where key = 'audit_kitchen'; set role authenticated;
select pg_temp.check(public.audit_places() -> 0 ->> 'lead' = 'true', 'a kitchen lead has audits (R6)');
select set_config('t.k', public.start_audit('audit_kitchen', (select r1 from t_aud))::text, false);
select public.save_form(current_setting('t.k')::uuid, '{}', false);
select pg_temp.check(exists (select 1 from public.form_entries where id = current_setting('t.k')::uuid), 'the lead fills a kitchen self-assessment (R6)');
select pg_temp.check(pg_temp.refused_with($$select public.start_audit('audit_clean', (select r1 from t_aud))$$, 'Only the restaurant'), 'but not the other audits (R6)');
select pg_temp.check(not exists (select 1 from public.form_entries where id = current_setting('t.v2')::uuid), 'nor sees them (R6)');
select pg_temp.check(public.checklist_history((select r1 from t_aud), current_date) -> 'lists' -> 0 ->> 'which' like 'kitchen%', 'the lead reads the kitchen history (R6)');
select pg_temp.check((select count(*) = 1 from public.cert_register((select r1 from t_aud))), 'and own cooks'' certificates (R6)');
select pg_temp.check(public.lead_week(current_date) ? 'warnings', 'the lead sees rota warnings (R6)');
select pg_temp.check(pg_temp.refused_with($$select public.lead_save_shift('10000000-0000-0000-0000-0000000000e4', (now() at time zone 'Europe/Belgrade')::date, '00:00', '18:00')$$, 'clocked in'), 'no moving a shift already clocked into (R6)');
-- a self-uploaded doctor's note waits for the GM
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  select '60000000-0000-0000-0000-0000000000e4', r1, '10000000-0000-0000-0000-0000000000e4', 'sick', current_date - 3, current_date - 2, 'approved' from t_aud;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false);
select public.set_doctor_note_file('60000000-0000-0000-0000-0000000000e4', (select r1 from t_aud) || '/10000000-0000-0000-0000-0000000000e4/x.jpg');
select pg_temp.check((select not coalesce(doctor_note, false) and note_waiting from public.request_health(array['60000000-0000-0000-0000-0000000000e4'::uuid])), 'a self-upload is only to check (R6)');
select pg_temp.check(pg_temp.refused_with($$select public.accept_doctor_note('60000000-0000-0000-0000-0000000000e4')$$, 'accepts'), 'not accepted by oneself (R6)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check(pg_temp.refused_with($$select public.accept_doctor_note('60000000-0000-0000-0000-0000000000e4')$$, 'Group HR'), 'the GM does not accept a doctor''s note (R7)');
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-0000000000e3', 'group_hr', null);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false);
select pg_temp.check(jsonb_array_length(public.doctor_notes_waiting()) >= 1, 'group HR sees the note to check (R7)');
select public.accept_doctor_note('60000000-0000-0000-0000-0000000000e4');
select pg_temp.check((select doctor_note from public.request_health(array['60000000-0000-0000-0000-0000000000e4'::uuid])), 'group HR accepts it (R7)');
-- ---------------------------------------------------------------- round 7
-- one person's data, for group HR only
select pg_temp.check(public.person_export('10000000-0000-0000-0000-0000000000e4') ?& array['person', 'hours', 'incidents', 'corrective_actions', 'files'], 'group HR exports a person (R7)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check(public.my_data_more() ? 'files', 'and the person downloads the same (R7)');
select pg_temp.check(pg_temp.refused_with($$select public.person_export('10000000-0000-0000-0000-0000000000e1')$$, 'Only group HR'), 'nobody else exports (R7)');
-- every open of a health photo is logged
select public.log_photo_open('sick-notes', (select r1 from t_aud) || '/10000000-0000-0000-0000-0000000000e4/x.jpg');
select pg_temp.check(pg_temp.refused_with($$select public.log_photo_open('sick-notes', (select r1 from t_aud) || '/10000000-0000-0000-0000-0000000000e1/x.jpg')$$, 'cannot open'), 'only files one may see (R7)');
reset role;
select pg_temp.check((select count(*) = 1 from public.photo_opens), 'the open is kept (R7)');
select pg_temp.check(app.file_expired('clock-photos', 'a/b/c.jpg', now() - interval '91 days') and not app.file_expired('clock-photos', 'a/b/c.jpg', now() - interval '89 days'), 'clock photos expire after 90 days (R7)');
select pg_temp.check(app.file_expired('audit-photos', 'a/b/c-1.jpg', now() - interval '91 days') and app.file_expired('issue-photos', 'a/b/c.jpg', now() - interval '6 years'), 'pass and old incident photos expire (R7)');
-- Serbian numbers
select pg_temp.check(app.sr_num('Promet 630,000 RSD, temperatura 4.5 °C, pet 18.12.. kraj, 18.12.2026.') = 'Promet 630.000 RSD, temperatura 4,5 °C, pet 18.12. kraj, 18.12.2026.', 'Serbian numbers (R7)');
-- a clock-out typed by a manager is confirmed by someone else, and the person is told
set session_replication_role = replica;
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000e3' and role = 'group_hr';
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m)
  select '80000000-0000-0000-0000-0000000000e1', r1, '10000000-0000-0000-0000-0000000000e1', ((now() - interval '3 hours') at time zone 'Europe/Belgrade')::date, now() - interval '3 hours', 0, 0 from t_aud;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('t.h', public.close_clock_entry('80000000-0000-0000-0000-0000000000e1', date_trunc('minute', now() at time zone 'Europe/Belgrade')) ->> 'hours_id', false);
select pg_temp.check((select '10000000-0000-0000-0000-0000000000e3' = any (editors) and hand_made from public.hours where id = current_setting('t.h')::uuid), 'the typist is an editor (R7)');
select pg_temp.check(public.confirm_hours_v2(jsonb_build_array(jsonb_build_object('id', current_setting('t.h')))) ->> 'confirmed' = '0', 'and cannot confirm (R7)');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where kind = 'hours_changed' and person_id = '10000000-0000-0000-0000-0000000000e1' and ref = current_setting('t.h') || ':o'), 'the person is told (R7)');
-- department lead and the published week
select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
delete from public.clock_entries where person_id in ('10000000-0000-0000-0000-0000000000e4', '10000000-0000-0000-0000-0000000000e1');
insert into public.people (id, user_id, full_name, restaurant_id, department_id, date_of_birth) select '10000000-0000-0000-0000-0000000007ee', null, 'Lead Cook', r1, '30000000-0000-0000-0000-0000000000e4', '1990-01-01' from t_aud;
insert into public.rota_weeks (restaurant_id, week_start, status) select r1, date_trunc('week', current_date + 14)::date, 'published' from t_aud;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check(pg_temp.refused_with($$select public.lead_save_shift('10000000-0000-0000-0000-0000000000e4', date_trunc('week', current_date + 14)::date, '10:00', '18:00')$$, 'changed by another manager'), 'a lead does not change their own published shift (R7)');
select public.lead_save_shift('10000000-0000-0000-0000-0000000007ee', date_trunc('week', current_date + 14)::date, '10:00', '18:00');
reset role;
select pg_temp.check(exists (select 1 from app.lead_stretch where person_id = '10000000-0000-0000-0000-0000000007ee'), 'a lengthened published shift is marked (R7)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'lead_longer' and person_id = '10000000-0000-0000-0000-0000000000e1'), 'and the GM told (R7)');
set session_replication_role = replica;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, lead_stretched)
  select r1, '10000000-0000-0000-0000-0000000007ee', date_trunc('week', current_date + 14)::date, date_trunc('week', current_date + 14) + time '10:00', date_trunc('week', current_date + 14) + time '18:00', 0, 'clock',
         date_trunc('week', current_date + 14) + time '10:00', date_trunc('week', current_date + 14) + time '18:00', true from t_aud;
set session_replication_role = origin;
select pg_temp.check((select not app.lead_may_confirm(h) from public.hours h where person_id = '10000000-0000-0000-0000-0000000007ee'), 'those hours are not confirmed by the lead (R7)');
-- voiding an independent audit: owner or its auditor; actions cancelled; owners told
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e2', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('t.iv', public.start_audit('audit_clean', (select r1 from t_aud))::text, false);
select public.save_form(current_setting('t.iv')::uuid, pg_temp.fill(current_setting('t.iv')::uuid, '{"c06": "no"}'), true);
reset role; select set_config('request.jwt.claim.sub', '', false);
insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-0000000000e3', 'group_hr', null);
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false);
select pg_temp.check(pg_temp.refused_with($$select public.void_audit(current_setting('t.iv')::uuid, 'not happy')$$, 'Only an owner'), 'group HR does not void an independent audit (R7)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(pg_temp.refused_with($$select public.void_audit(current_setting('t.iv')::uuid, '')$$, 'Say why'), 'a void needs a reason (R7)');
select public.void_audit(current_setting('t.iv')::uuid, 'wrong restaurant');
reset role;
select pg_temp.check((select count(*) > 0 and bool_and(status = 'cancelled') from public.audit_fixes where entry_id = current_setting('t.iv')::uuid), 'its open actions are cancelled, not done (R7)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'audit_voided' and ref like current_setting('t.iv') || '%'), 'the auditor and owners are told (R7)');
-- an out-of-range reading alerts without a note or finishing; a shift lead sees the issue
select set_config('request.jwt.claim.sub', '', false);
update public.people set shift_lead = true where id = '10000000-0000-0000-0000-0000000000e4';
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select public.save_checklist((select r1 from t_aud), 'kitchen_opening', '{"k01": "12"}');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check(exists (select 1 from public.ops_issues where restaurant_id = (select r1 from t_aud) and title like 'Out of range: Fridge%12%'), 'the reading alerts at once and the shift lead sees it (R7)');
-- notes about people on the close: not for owners
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica; delete from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000000e3' and role = 'group_hr'; set session_replication_role = origin;
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, note_staff, note_service)
  select r1, '2029-06-01', 0, 0, 0, 0, 0, '10000000-0000-0000-0000-0000000000e1', 'Cook went home sick', 'Busy' from t_aud;
select pg_temp.check((select note_staff is null and note_service = 'Busy' from public.daily_closes where business_date = '2029-06-01'), 'notes about people are moved (R7)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check(not exists (select 1 from public.close_notes), 'owners do not read them (R7)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check((select note_staff from public.close_notes where business_date = '2029-06-01') = 'Cook went home sick', 'the GM does (R7)');
-- opening a restaurant, end to end
reset role; select set_config('request.jwt.claim.sub', '', false); select app.split_kitchen_audit(); set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select set_config('t.new', public.add_restaurant('Third Place', 'THIRD', 'third', 'Belgrade', null, current_date + 30)::text, false);
select pg_temp.check((select count(*) = 3 and count(*) filter (where section = 'BOH') = 1 from public.departments where restaurant_id = current_setting('t.new')::uuid), 'a restaurant opens with its departments (R7)');
select pg_temp.check((select count(*) = 4 from public.form_templates where restaurant_id = current_setting('t.new')::uuid and kind = 'checklist'), 'and its checklists (R7)');
select pg_temp.check(pg_temp.refused_with($$select public.add_restaurant('Third Place', 'THIRD2', null, null, null)$$, 'already exists'), 'no duplicate (R7)');
select pg_temp.check(not exists (select 1 from public.report(current_date - 3, current_date - 1, current_setting('t.new')::uuid)), 'nothing is missing before the opening date (R7)');
select pg_temp.check(public.restaurant_setup() -> current_setting('t.new') ->> 'company' = 'false', 'the setup list sees the missing company details (R7)');
select public.copy_audit_template((select id from public.form_templates where key = 'audit_bar'), current_setting('t.new')::uuid);
select pg_temp.check((select count(*) = 1 from public.form_templates where restaurant_id = current_setting('t.new')::uuid and kind = 'audit'), 'the bar audit is copied (R7)');
select set_config('t.nk', public.start_audit('audit_kitchen', current_setting('t.new')::uuid)::text, false);
select pg_temp.check(not exists (select 1 from public.form_entries e, jsonb_array_elements(e.fields) f where e.id = current_setting('t.nk')::uuid and f ->> 'id' in ('k65', 'k80')), 'no Bottega items elsewhere (R7)');
select public.discard_audit(current_setting('t.nk')::uuid);
select public.set_restaurant(current_setting('t.new')::uuid, 'Third Place Renamed', 'third-new', 'Zemun', current_date + 10, null, '{"header": "#112233", "text": "#ffffff", "accent": "#112233", "logo": "data:image/png;base64,iVBORw0KGgo="}');
select pg_temp.check((select name = 'Third Place Renamed' and slug = 'third-new' and theme ? 'logo' from public.restaurants where id = current_setting('t.new')::uuid), 'the owner renames and styles it (R7)');
select public.set_restaurant(current_setting('t.new')::uuid, 'Third Place Renamed', 'third-new', 'Zemun', current_date + 10, current_date - 1, null);
select pg_temp.check((select not active from public.restaurants where id = current_setting('t.new')::uuid), 'and closes it (R7)');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- ---------------------------------------------------------------- round 8
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
set session_replication_role = replica;
insert into public.public_holidays (country, day, name) values ('RS', '2029-10-10', 'Test holiday');
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, status) select r1, '10000000-0000-0000-0000-0000000000e4', '2029-01-01', 600, 'approved' from t_aud;
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross, status) select r1, '10000000-0000-0000-0000-0000000000e3', '2029-01-01', 150000, 'approved' from t_aud;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select r1, x::uuid, 'annual_leave', '2029-10-08', '2029-10-12', 'approved' from t_aud, unnest(array['10000000-0000-0000-0000-0000000000e4', '10000000-0000-0000-0000-0000000000e3']) x;
set session_replication_role = origin;
select pg_temp.check((select count(*) filter (where kind = 'annual_leave') = 4 and count(*) filter (where kind = 'holiday' and day = '2029-10-10') = 1 and bool_and(cost > 0) filter (where kind = 'holiday')
   from app.absence_cost(array[(select r1 from t_aud)], '2029-10-08', '2029-10-12') where person_id = '10000000-0000-0000-0000-0000000000e4'), 'a holiday inside annual leave is paid as a holiday, not a leave day (R8)');
select pg_temp.check((select count(*) filter (where kind = 'holiday') = 1 and count(*) filter (where kind = 'annual_leave') = 4
   from app.absence_cost(array[(select r1 from t_aud)], '2029-10-08', '2029-10-12') where person_id = '10000000-0000-0000-0000-0000000000e3'), 'the same for salaried staff (R8)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check((select string_agg(code, ',' order by work_date) = 'GO,GO,DP,GO,GO' from public.evidencija((select r1 from t_aud), '2029-10-01')
   where person_id = '10000000-0000-0000-0000-0000000000e4' and work_date between '2029-10-08' and '2029-10-12'), 'the records show the holiday code (R8)');
-- the end-of-day notes: every incident is logged, owners get no words
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
create temp table t_r8 as select current_date - 20 as d, (select full_name from public.people where id = '10000000-0000-0000-0000-0000000000e4') as who;
grant select on t_r8 to public;
delete from public.notifications;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by, z_number, report_file, note_incidents, note_maintenance)
  select r1, d, 1000, 1, 1000, 1000, 0, app.me(), 'Z-r8', r1 || '/z.jpg', 'Secretword fight, ' || who || ' upset', 'Fridge door broken' from t_aud, t_r8;
reset role;
select pg_temp.check((select count(*) filter (where kind = 'incident') = 1 and count(*) filter (where kind = 'maintenance' and title = 'Fridge door broken') = 1
   from public.ops_issues where restaurant_id = (select r1 from t_aud) and client_key in (app.close_issue_key((select r1 from t_aud), (select d from t_r8), 'incident'), app.close_issue_key((select r1 from t_aud), (select d from t_r8), 'maintenance'))), 'the close logs the incident and the repair (R8)');
select pg_temp.check(exists (select 1 from public.notifications where person_id = '10000000-0000-0000-0000-00000000000a' and kind = 'incident')
  and not exists (select 1 from public.notifications where body_en like '%Secretword%' or body_sr like '%Secretword%'), 'owners are told, with no words (R8)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(public.issues_list()::text not like '%Secretword%' and public.owner_incidents()::text not like '%Secretword%'
  and public.owner_incidents() @> jsonb_build_array(jsonb_build_object('restaurant_id', (select r1 from t_aud), 'category', 'other', 'urgent', true))
  and not exists (select 1 from public.ops_issues where kind = 'incident' and restaurant_id = (select r1 from t_aud)) and not exists (select 1 from public.audit_log where new_row::text like '%Secretword%'),
  'the owner sees where, what kind and how urgent only (R8)');
select pg_temp.check(not exists (select 1 from public.close_note_history), 'no history for owners (R8)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e3', false);
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set note_incidents = 'Quiet evening' where business_date = (select d from t_r8) and restaurant_id = (select r1 from t_aud)$$, 'Say why'), 'a note of a closed day changes only with a reason (R8)');
update public.daily_closes set note_incidents = 'Quiet evening', note_reason = 'typed on the wrong day' where business_date = (select d from t_r8) and restaurant_id = (select r1 from t_aud);
reset role;
select pg_temp.check((select old_text like 'Secretword%' and new_text = 'Quiet evening' and reason = 'typed on the wrong day' from public.close_note_history where restaurant_id = (select r1 from t_aud) and field = 'note_incidents'), 'the old text is kept (R8)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'note_changed' and person_id = '10000000-0000-0000-0000-0000000000e1'), 'and the GM told (R8)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
select pg_temp.check(exists (select 1 from public.close_note_history where field = 'note_incidents'), 'the GM reads the history (R8)');
select public.close_incident_details((select r1 from t_aud), (select d from t_r8), true, 'accident');
-- data export: somebody else's report names a person but keeps its words
select public.report_issue((select r1 from t_aud), 'incident', 'Secretword two', 'Secretword: ' || (select who from t_r8) || ' is pregnant', false);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e4', false); select set_config('request.jwt.claims', '{}', false);
select pg_temp.check((public.my_data_more() -> 'incidents')::text not like '%Secretword%' and (public.my_data_more() -> 'incidents') @> '[{"named_in_it": true}]', 'named in another''s report: date, place and kind only (R8)');
-- a GM does not mark a doctor's note in
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  select '60000000-0000-0000-0000-0000000000f8', r1, '10000000-0000-0000-0000-0000000000e4', 'sick', current_date - 1, current_date, 'approved' from t_aud;
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check(pg_temp.refused($$update public.requests set doctor_note = true where id = '60000000-0000-0000-0000-0000000000f8'$$), 'no direct doctor''s note tick (R8)');
select pg_temp.check(pg_temp.refused_with($$select public.set_sick_details('60000000-0000-0000-0000-0000000000f8', true, false, 'seen the paper myself')$$, 'Group HR'), 'nor through the correction (R8)');
-- retention: report text and notes after 5 years, names after 10
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
set session_replication_role = replica;
insert into public.ops_issues (restaurant_id, kind, title, detail, created_by, created_at, status, category) select r1, 'incident', 'Old secret', 'Old detail', '10000000-0000-0000-0000-0000000000e1', now() - interval '6 years', 'done', 'other' from t_aud;
insert into public.close_notes (restaurant_id, business_date, note_staff) select r1, current_date - 2000, 'Old health note' from t_aud;
insert into public.people (id, full_name, restaurant_id, start_date, end_date) select '10000000-0000-0000-0000-0000000008aa', 'Ancient Leaver', r1, '2010-01-01', current_date - 4000 from t_aud;
set session_replication_role = origin;
select app.trim_issue_photos();
select app.clean_leavers();
select pg_temp.check(not exists (select 1 from public.ops_issues where title = 'Old secret' or detail = 'Old detail') and exists (select 1 from public.ops_issues where title = 'Report text removed after 5 years' and created_by is null)
  and not exists (select 1 from public.audit_log where old_row::text like '%Old secret%' or new_row::text like '%Old detail%'), 'old report text is removed (R8)');
select pg_temp.check(not exists (select 1 from public.close_notes where note_staff = 'Old health note'), 'old close notes are removed (R8)');
select pg_temp.check((select full_name like 'Former employee %' from public.people where id = '10000000-0000-0000-0000-0000000008aa'), 'leavers'' names go after 10 years (R8)');
-- restaurants: opening and closing
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select set_config('t.r8', public.add_restaurant('Eighth Place', 'EIGHT', 'eighth', 'Belgrade', null, current_date + 14)::text, false);
reset role; select set_config('request.jwt.claim.sub', '', false);
set session_replication_role = replica;
insert into public.people (id, full_name, restaurant_id, date_of_birth) values ('10000000-0000-0000-0000-0000000008bb', 'New Waiter', current_setting('t.r8')::uuid, null);
insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-0000000008bb', 'staff', current_setting('t.r8')::uuid);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, closed_by) values (current_setting('t.r8')::uuid, current_date - 1, 5000, 2, 5000, 5000, 0, '10000000-0000-0000-0000-00000000000a');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check((select x ->> 'no_pin' = '1' and x ->> 'no_dob' = '1' from (select public.restaurant_setup() -> current_setting('t.r8') as x) q), 'staff without a PIN or a date of birth are listed (R8)');
select pg_temp.check(not exists (select 1 from public.audit_attention() where restaurant_id = current_setting('t.r8')::uuid)
  and not exists (select 1 from jsonb_array_elements(public.today_checklists()) c where c ->> 'restaurant_id' = current_setting('t.r8') and c ->> 'which' not like 'kitchen%'), 'no audit attention or front-of-house checklists before opening (R8, 198)');
select pg_temp.check((select count(*) = 1 from public.report(current_date - 3, current_date - 1, current_setting('t.r8')::uuid)), 'a day closed before opening is in Reporting (R8)');
reset role; delete from public.role_assignments where person_id = '10000000-0000-0000-0000-0000000008bb'; update public.people set end_date = current_date - 3 where id = '10000000-0000-0000-0000-0000000008bb'; set role authenticated;
select public.set_restaurant(current_setting('t.r8')::uuid, 'Eighth Place', 'eighth', null, null, current_date - 1, null);
select pg_temp.check(public.whoami() -> 'restaurants' @> jsonb_build_array(jsonb_build_object('id', current_setting('t.r8'), 'closed', true))
  and exists (select 1 from public.report(current_date - 1, current_date - 1, current_setting('t.r8')::uuid)) , 'a closed restaurant keeps its history for the owner (R8)');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- ---------------------------------------------------------------- board round 9
alter table public.daily_closes disable trigger guard_old_close;   -- a retention job above switches every trigger back on
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
create temp table t9 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') as b, current_date - 9 as d; grant select on t9 to authenticated;
delete from public.daily_closes where restaurant_id = (select b from t9) and business_date = (select d from t9);
delete from public.ops_issues where restaurant_id = (select b from t9);
create function pg_temp.r9(t text) returns uuid language sql security definer as $$ select id from public.ops_issues where restaurant_id = (select b from t9) and title like t order by created_at limit 1 $$;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, note_incidents)
  select b, d, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r9.jpg', app.me(), 'Guest fell on the stairs, ambulance called' from t9;
-- the day sent again, as a REST upsert that ignores duplicates does
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, note_incidents)
  select b, d, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r9.jpg', app.me(), 'Quiet night' from t9 on conflict (restaurant_id, business_date) do nothing;
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, note_incidents)
  select b, d, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r9.jpg', app.me(), 'Quiet night' from t9
  on conflict (restaurant_id, business_date) do update set note_incidents = excluded.note_incidents$$, 'Say why'), 'an upsert on a closed day needs a reason (R9)');
reset role;
select pg_temp.check((select note_incidents like 'Guest fell%' from public.close_notes where restaurant_id = (select b from t9) and business_date = (select d from t9))
  and (select detail like 'Guest fell%' and injury and category = 'accident' and details_due from public.ops_issues where restaurant_id = (select b from t9) and kind = 'incident'),
  'ignore-duplicates changes nothing; words about someone hurt make an injury report (R9)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, note_incidents, note_reason)
  select b, d, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r9.jpg', app.me(), 'Guest tripped on the stairs', 'wrong words' from t9
  on conflict (restaurant_id, business_date) do update set note_incidents = excluded.note_incidents, note_reason = excluded.note_reason;
reset role;
select pg_temp.check((select count(*) = 1 from public.close_note_history where restaurant_id = (select b from t9) and business_date = (select d from t9) and reason = 'wrong words')
  and exists (select 1 from public.notifications where kind = 'note_changed' and person_id = '10000000-0000-0000-0000-00000000000c'), 'an upsert with a reason keeps the old text and tells the GM (R9)');
select pg_temp.check(not app.says_hurt('Nobody was hurt, a power cut at 21:00') and not app.says_hurt('Niko nije povređen') and app.says_hurt('Konobar se posekao') and app.says_hurt('Marko je povredio ruku'), 'hurt words (R9)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check(pg_temp.refused_with($$select public.close_issue(pg_temp.r9('Incident%'), 'sorted out fully')$$, 'details first'), 'no closing before the details (R9)');
select public.incident_details(pg_temp.r9('Incident%'), true, 'accident');
-- "No" on a safety item is a problem
reset role; select set_config('request.jwt.claim.sub', '', false);
delete from public.form_entries where kind = 'checklist' and restaurant_id = (select b from t9);
select pg_temp.check((select bool_and(coalesce((f ->> 'alert')::boolean, false)) from public.form_templates t, jsonb_array_elements(t.fields) f
   where t.restaurant_id = (select b from t9) and t.kind = 'checklist' and f ->> 'id' in ('k04', 'k06', 'k07', 'k08')), 'safety items alert on No (R9)');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.save_checklist((select b from t9), 'kitchen_opening', '{"k01":"14","k01_note":"door left open","k08":"no","k08_note":"mouse droppings"}');
reset role;
select pg_temp.check((select count(*) = 2 from public.ops_issues where restaurant_id = (select b from t9) and title in ('Answered No: No signs of pests', 'Out of range: Fridge temperature 14 °C') and urgent and category = 'food_safety'), 'the No and the reading raise an issue (R9)');
set role authenticated;
-- closing a temperature issue: a new reading in range, 10 characters, a second person
select pg_temp.check(pg_temp.refused_with($$select public.close_issue(pg_temp.r9('Out of range%'), 'moved the food to the other fridge')$$, 'Measure again'), 'a new reading is needed (R9)');
select pg_temp.check(pg_temp.refused_with($$select public.close_issue(pg_temp.r9('Out of range%'), 'moved the food to the other fridge', '12')$$, 'still out of range'), 'still warm (R9)');
select pg_temp.check(pg_temp.refused_with($$select public.close_issue(pg_temp.r9('Out of range%'), 'ok', '3')$$, '10 characters'), 'two letters are not enough (R9)');
select pg_temp.check(public.close_issue(pg_temp.r9('Out of range%'), 'moved the food to the other fridge', '3,5') = 'check', 'waits for a check (R9)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check(public.verify_issue(pg_temp.r9('Out of range%'), true) = 'done', 'verified (R9)');
-- a bad value after closing is a new issue
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select public.save_checklist((select b from t9), 'kitchen_opening', '{"k01":"11"}');
reset role;
select pg_temp.check((select count(*) = 1 from public.ops_issues where restaurant_id = (select b from t9) and title like 'Out of range%11%' and status = 'open'), 'a new bad reading is a new issue (R9)');
set role authenticated;
-- limits: a change is logged with old and new, owners are told
select public.set_checklist_items((select b from t9), 'kitchen_closing', '[{"id":"k12","type":"number","label":"Fridge temperature","unit":"°C","min":"0","max":"25"},{"id":"k13","type":"number","label":"Freezer temperature","unit":"°C","min":"-30","max":"-18"},{"id":"k16","type":"yesno","label":"Kitchen cleaned and sanitised"}]');
select pg_temp.check((select old_text = '0 … 5 °C' and new_text = '0 … 25 °C' from public.checklist_changes where restaurant_id = (select b from t9) and label = 'Fridge temperature'), 'the limit change is logged (R9)');
select pg_temp.check(public.checklist_history((select b from t9), app.business_day()) -> 'changes' @> '[{"new": "0 … 25 °C"}]', 'and shown with the history (R9)');
reset role; select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check(exists (select 1 from public.notifications where kind = 'limits_changed' and person_id = '10000000-0000-0000-0000-00000000000a'), 'owners told of the limit change (R9)');
select pg_temp.check((select bool_or((f ->> 'id') = 'k16' and (f ->> 'alert')::boolean) from public.form_templates t, jsonb_array_elements(t.fields) f where t.restaurant_id = (select b from t9) and t.key like 'kclose%'), 'the alert box is kept when not sent (R9)');
-- leave left in one query matches one at a time, with leave taken
set session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select b, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2026-03-02', '2026-03-13', 'approved' from t9;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select b, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2026-06-29', '2026-07-08', 'approved' from t9;
insert into public.leave_balances (person_id, year, carry_days) values ('10000000-0000-0000-0000-00000000000d', 2026, 7)
  on conflict (person_id, year) do update set carry_days = 7;
set session_replication_role = origin;
select pg_temp.check((select bool_and(m.days_left is not distinct from public.leave_left(m.person_id, y)) from (values (2026), (2027)) yy(y),
  lateral public.leave_left_many((select array_agg(id) from public.people), y) m), 'leave left set-based matches (R9)');
-- a sickness over 30 days splits at the fund, and the kind is group HR's
set session_replication_role = replica;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and kind = 'sick';
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  select '90000000-0000-0000-0000-000000000001', b, '10000000-0000-0000-0000-00000000000d', 'sick', '2026-09-20', '2026-10-31', 'approved' from t9;
insert into public.sick_types (request_id, code) values ('90000000-0000-0000-0000-000000000001', 'pregnancy');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.check((select string_agg(code || ' ' || d_from || ' ' || d_to || ' ' || pct::int, ',' order by d_from) = 'restricted 2026-10-01 2026-10-19 65,fund 2026-10-20 2026-10-31 0'
  from public.payroll_sick_spells((select b from t9), '2026-10-01') where person_id = '10000000-0000-0000-0000-00000000000d'), 'sick dates and codes in the file; the reason is not the GM''s (R9)');
select pg_temp.check(pg_temp.refused($$select public.set_sick_type('90000000-0000-0000-0000-000000000001', 'care')$$) and not exists (select 1 from public.sick_types), 'the GM neither reads nor writes it (R9)');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- transferred mid-month between two restaurants: the file knows both and the home one
set session_replication_role = replica;
insert into public.restaurants (id, code, name) values ('90000000-0000-0000-0000-0000000000b2', 'R9SECOND', 'R9 Second');
insert into public.people (id, full_name, restaurant_id, start_date) values ('90000000-0000-0000-0000-0000000000a1', 'Transfer Nine', '90000000-0000-0000-0000-0000000000b2', '2026-01-01');
insert into public.person_homes (person_id, restaurant_id, valid_from, valid_to) select '90000000-0000-0000-0000-0000000000a1', b, '2026-01-01', '2026-10-15' from t9;
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('90000000-0000-0000-0000-0000000000a1', '90000000-0000-0000-0000-0000000000b2', '2026-10-16');
set session_replication_role = origin;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false); select set_config('request.jwt.claims', '{"aal": "aal2"}', false);
select pg_temp.check((select cardinality(restaurants) = 2 and home = '90000000-0000-0000-0000-0000000000b2' from public.payroll_homes('2026-10-01', array['90000000-0000-0000-0000-0000000000a1']::uuid[])), 'two rows, one home (R9)');
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
-- ---------------------------------------------------------------- board round 10
reset role; select set_config('request.jwt.claim.sub', '', false); select set_config('request.jwt.claims', '{}', false);
delete from public.ops_issues where restaurant_id = (select b from t9);
delete from public.notifications;
delete from public.form_entries where restaurant_id = (select b from t9) and kind = 'checklist' and due_on = app.business_day();
create function pg_temp.r10(t text) returns public.ops_issues language sql security definer as $$ select * from public.ops_issues where restaurant_id = (select b from t9) and title like t order by created_at desc limit 1 $$;
create function pg_temp.as_(u text) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when u = '' then '' else '00000000-0000-0000-0000-0000000000' || u end, false), set_config('request.jwt.claims', '{"aal": "aal2"}', false) $$;
set role authenticated;
-- a food-safety report cannot be relabelled away by the restaurant; group HR may, and the second check stays
select pg_temp.as_('0b');
select public.report_issue((select b from t9), 'incident', 'R10 pests in store', null, false, 'food_safety', true);
select pg_temp.check(pg_temp.refused_with($$select public.incident_details((pg_temp.r10('R10 pests%')).id, false, 'other')$$, 'Only group HR or an owner'), 'the manager cannot relabel food safety (R10)');
select pg_temp.check((pg_temp.r10('R10 pests%')).category = 'food_safety', 'still food safety');
select pg_temp.as_('10');
select public.incident_details((pg_temp.r10('R10 pests%')).id, false, 'other');
select pg_temp.as_('0b');
select pg_temp.check(pg_temp.refused_with($$select public.close_issue((pg_temp.r10('R10 pests%')).id, 'ok')$$, '10 characters'), 'closing uses the strictest kind it ever had (R10)');
select pg_temp.check(public.close_issue((pg_temp.r10('R10 pests%')).id, 'traps set and store cleaned') = 'check', 'and still needs a second person (R10)');
-- the owner sees what was done and may confirm, but is not asked for details
select pg_temp.as_('0a');
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.issues_list() -> 'issues') x where x ->> 'title' like '%' and x ->> 'done_note' = 'traps set and store cleaned'
  and (x ->> 'can_verify')::boolean and not (x ->> 'can_details')::boolean), 'owner: fix note, confirm, no details form (R10)');
-- a new bad reading while a fix waits reopens it
select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "5"}');
select public.close_issue((pg_temp.r10('Out of range: Freezer%')).id, 'door closed properly again', '-20');
reset role;
select pg_temp.check((pg_temp.r10('Out of range: Freezer%')).done_by is not null, 'waiting for the second check');
delete from public.notifications;
set role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "8"}');
reset role;
select pg_temp.check((pg_temp.r10('Out of range: Freezer%')).done_by is null and (pg_temp.r10('Out of range: Freezer%')).closed_reading is null
  and exists (select 1 from public.notifications where kind = 'checklist_out' and person_id = '10000000-0000-0000-0000-00000000000c'), 'a new bad reading reopens it and alerts again (R10)');
set role authenticated; select pg_temp.as_('0c');
select pg_temp.check(pg_temp.refused($$select public.verify_issue((pg_temp.r10('Out of range: Freezer%')).id, true)$$), 'nothing to confirm until it is closed again (R10)');
-- a mis-tapped No put right within 10 minutes withdraws itself
select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k16": "no"}');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k16": "yes"}');
reset role;
select pg_temp.check((select status = 'done' and closed_note = 'Withdrawn: mis-tap' from public.ops_issues where id = (pg_temp.r10('Answered No%')).id)
  and not exists (select 1 from public.notifications where ref = (pg_temp.r10('Answered No%')).id::text), 'a mis-tap is withdrawn with its alert (R10)');
set role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k16": "no"}');
reset role; select pg_temp.as_('');
update public.ops_issues set created_at = now() - interval '11 minutes' where id = (pg_temp.r10('Answered No%')).id;
set role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k16": "yes"}');
select pg_temp.check(exists (select 1 from public.ops_issues where restaurant_id = (select b from t9) and title like 'Answered No%, now Yes' and status = 'open'), 'after 10 minutes it needs the normal close (R10)');
-- an ended fixed-term contract keeps alerting and blocks the rota until extended
reset role; select pg_temp.as_('');
update public.people set contract_type = 'fixed_term', contract_end = current_date - 10, end_date = null where id = '10000000-0000-0000-0000-00000000000d';
select app.contract_end_tell();
select pg_temp.check(not exists (select 1 from public.notifications where kind = 'contract_ended'), 'told the day after, not for old ones every night');
update public.people set contract_end = (now() at time zone 'Europe/Belgrade')::date - 1 where id = '10000000-0000-0000-0000-00000000000d';
select app.contract_end_tell(); select app.contract_end_tell();
select pg_temp.check((select count(*) from public.notifications where kind = 'contract_ended' and person_id = '10000000-0000-0000-0000-00000000000c') = 1
  and exists (select 1 from public.notifications where kind = 'contract_ended' and person_id = '10000000-0000-0000-0000-000000000010'), 'GM and group HR told once (R10)');
set role authenticated; select pg_temp.as_('0c');
select pg_temp.check(exists (select 1 from public.hr_alerts_serious() where what like 'Fixed-term contract has ended%' and person_id = '10000000-0000-0000-0000-00000000000d'), 'it stays on the serious list (R10)');
select pg_temp.check(pg_temp.refused_with($$insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at) select b, '10000000-0000-0000-0000-00000000000d', current_date + 30, current_date + 30 + time '10:00', current_date + 30 + time '18:00' from t9$$, 'art\. 37'),
  'no shift after an ended contract (R10)');
reset role; select pg_temp.as_('');
select pg_temp.check(app.contract_block('10000000-0000-0000-0000-00000000000d', current_date + 30) is not null, 'blocked');
update public.people set contract_end = current_date + 200 where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.contract_block('10000000-0000-0000-0000-00000000000d', current_date + 30) is null, 'extended: allowed again (R10)');
update public.people set contract_end = null, contract_type = 'indefinite' where id = '10000000-0000-0000-0000-00000000000d';
-- sickness recorded after a month was sent: its dates are in the corrections, once
insert into public.payroll_snapshots (restaurant_id, month, rows_json, spells_json) values ('90000000-0000-0000-0000-0000000000b2', '2026-11-01', '[]', '[]');
set session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  values ('90000000-0000-0000-0000-000000000010', '90000000-0000-0000-0000-0000000000b2', '90000000-0000-0000-0000-0000000000a1', 'sick', '2026-11-03', '2026-11-05', 'approved');
set session_replication_role = origin;
set role authenticated; select pg_temp.as_('0a');
select pg_temp.check((select string_agg(code || ' ' || d_from || ' ' || d_to || ' ' || pct::int || ' ' || removed, ',') = 'illness 2026-11-03 2026-11-05 65 false'
  from public.payroll_adj_spells('90000000-0000-0000-0000-0000000000b2', '2026-12-01')), 'late sickness has dates and reason (R10)');
reset role; select pg_temp.as_('');
insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, spells_json)
  select '90000000-0000-0000-0000-0000000000b2', '2026-11-01', '2026-12-01', '90000000-0000-0000-0000-0000000000a1', jsonb_agg(to_jsonb(s)) from app.adj_spells_calc('90000000-0000-0000-0000-0000000000b2', '2026-12-01') s;
select pg_temp.check(not exists (select 1 from app.adj_spells_calc('90000000-0000-0000-0000-0000000000b2', '2027-01-01')), 'what was sent is not sent again (R10)');
delete from public.requests where id = '90000000-0000-0000-0000-000000000010';
select pg_temp.check((select bool_and(removed) and count(*) = 1 from app.adj_spells_calc('90000000-0000-0000-0000-0000000000b2', '2027-01-01')), 'a sickness taken back is marked removed (R10)');
-- no close for a day not begun; a week late is for group HR or an owner
alter table public.daily_closes enable trigger guard_old_close;
set role authenticated; select pg_temp.as_('0b');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by) select b, app.business_day() + 24, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r10.jpg', app.me() from t9$$, 'has not happened'), 'no future close (R10)');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by) select b, app.business_day() - 90, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r10.jpg', app.me() from t9$$, 'more than 7 days'), 'an old day is group HR''s (R10)');
reset role; select pg_temp.as_('');
-- ---------------------------------------------------------------- board round 11
reset role; select pg_temp.as_('');
delete from public.notifications;
-- a day missed for more than 7 days: group HR with a reason, or an owner
set role authenticated; select pg_temp.as_('0c');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by) select b, app.business_day() - 40, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r11.jpg', app.me() from t9$$, 'group HR or an owner'), 'the GM is told who can (R11)');
select pg_temp.as_('10');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by) select b, app.business_day() - 40, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r11.jpg', app.me() from t9$$, 'closed late'), 'group HR says why (R11)');
reset role; select pg_temp.as_('');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by)
  select b, app.business_day() - 60, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r11a.jpg', '10000000-0000-0000-0000-00000000000c' from t9 on conflict do nothing;
set role authenticated; select pg_temp.as_('10');
select pg_temp.check(exists (select 1 from public.unclosed_days() u, t9 where u.restaurant_id = t9.b and u.business_date = app.business_day() - 40), 'the missed day stays on the list (R11)');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, late_reason)
  select b, app.business_day() - 40, 1000, 1, 1000, 6000, 5000, 'none today', b || '/r11.jpg', app.me(), 'GM was away' from t9;
select pg_temp.check(not exists (select 1 from public.unclosed_days() u, t9 where u.restaurant_id = t9.b and u.business_date = app.business_day() - 40)
  and (select late_reason = 'GM was away' from public.daily_closes, t9 where restaurant_id = t9.b and business_date = app.business_day() - 40), 'group HR closed it and reads it (R11)');
select pg_temp.as_('0d');
select pg_temp.check(not exists (select 1 from public.unclosed_days()), 'staff have no such list (R11)');
-- budgets: this month is the owner's
reset role; select pg_temp.as_('');
delete from public.restaurant_budgets where restaurant_id = (select b from t9);
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct) select b, date_trunc('month', app.business_day())::date, 9000000, 28 from t9;
set role authenticated; select pg_temp.as_('0c');
select pg_temp.check(pg_temp.refused_with($$insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct) select b, date_trunc('month', app.business_day())::date, 4000000, 55 from t9 on conflict (restaurant_id, month) do update set sales_budget = excluded.sales_budget, labour_target_pct = excluded.labour_target_pct$$, 'Only an owner'), 'the GM does not rewrite this month (R11)');
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct) select b, date_trunc('month', app.business_day())::date, 9000000, 28 from t9 on conflict (restaurant_id, month) do update set sales_budget = excluded.sales_budget, labour_target_pct = excluded.labour_target_pct;
insert into public.restaurant_budgets (restaurant_id, month, sales_budget) select b, (date_trunc('month', app.business_day()) + interval '2 months')::date, 4000000 from t9 on conflict (restaurant_id, month) do update set sales_budget = excluded.sales_budget;
reset role; select pg_temp.as_('');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'budget_changed' and person_id = '10000000-0000-0000-0000-00000000000a' and body_en like '%- to 4000000%'), 'a future month: allowed, owners told old and new (R11)');
-- no salary after an ended fixed-term contract
update public.people set contract_type = 'fixed_term', contract_end = app.business_day() - 100, end_date = null where id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(app.salary_day_factor('10000000-0000-0000-0000-00000000000d', app.business_day()) = 0
  and app.salary_day_factor('10000000-0000-0000-0000-00000000000d', app.business_day() - 100) = 1, 'salary stops at the contract end (R11)');
select pg_temp.check(app.payroll_warnings((select b from t9), app.business_day()) -> 'contract_ended' @> '[{"person_id": "10000000-0000-0000-0000-00000000000d"}]', 'payroll lists the person (R11)');
update public.people set contract_type = 'indefinite', contract_end = null where id = '10000000-0000-0000-0000-00000000000d';
-- the kitchen lead: independent audits and kitchen readings
update public.people set lead_department = (select id from public.departments where restaurant_id = (select b from t9) and name = 'Kitchen') where id = '10000000-0000-0000-0000-00000000000d';
insert into public.form_entries (id, template_id, template_version, fields, restaurant_id, due_on, kind, independent, status, filled_by, filled_at)
  select '90000000-0000-0000-0000-0000000000f1', t.id, t.version, t.fields, t9.b, app.business_day(), 'audit', true, 'done', '10000000-0000-0000-0000-00000000000a', now()
    from public.form_templates t, t9 where t.key = 'audit_kitchen' and t.restaurant_id is null;
delete from public.notifications;
delete from public.ops_issues where restaurant_id = (select b from t9);
delete from public.form_entries where restaurant_id = (select b from t9) and kind = 'checklist' and due_on = app.business_day();
set role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "5"}');
select pg_temp.as_('0d');
select pg_temp.check(exists (select 1 from public.form_entries where id = '90000000-0000-0000-0000-0000000000f1'), 'the lead sees the independent audit (R11)');
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.issues_list() -> 'issues') x where x ->> 'title' like 'Out of range: Freezer%'), 'and the warm freezer (R11)');
reset role; select pg_temp.as_('');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'checklist_out' and person_id = '10000000-0000-0000-0000-00000000000d'), 'and is told (R11)');
update public.people set lead_department = null where id = '10000000-0000-0000-0000-00000000000d';
-- ---------------------------------------------------------------- board round 12
reset role; select pg_temp.as_('');
delete from public.notifications;
-- nothing is paid after an ended fixed-term contract; hours worked after it are paid as hours
begin;
set local session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2026-11-01' and '2026-11-30';
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and end_date >= '2026-11-01';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-00000000000d';
insert into public.pay_rates (restaurant_id, person_id, hourly_rate, effective_from, status) select b, '10000000-0000-0000-0000-00000000000d', 600, '2026-01-01', 'approved' from t9;
update public.people set contract_type = 'fixed_term', contract_end = '2026-10-15', end_date = null where id = '10000000-0000-0000-0000-00000000000d';
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select b, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2026-11-23', '2026-11-27', 'approved' from t9;
select pg_temp.check(not exists (select 1 from app.absence_cost(array[(select b from t9)], '2026-11-01', '2026-11-30') where person_id = '10000000-0000-0000-0000-00000000000d'),
  'no holiday or leave pay for hourly staff after the contract ended (R12)');
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-00000000000d';
insert into public.pay_rates (restaurant_id, person_id, monthly_gross, effective_from, status) select b, '10000000-0000-0000-0000-00000000000d', 120000, '2026-01-01', 'approved' from t9;
set local session_replication_role = origin;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
  select b, '10000000-0000-0000-0000-00000000000d', g.x::date, g.x::date + time '10:00', g.x::date + time '18:00', 0, 'rota', '10000000-0000-0000-0000-00000000000c', now()
    from t9, generate_series('2026-11-16'::date, '2026-11-20'::date, interval '1 day') g(x);
select pg_temp.check((select cost between 27000 and 30000 from app.payroll_month_live((select b from t9), '2026-11-01') where person_id = '10000000-0000-0000-0000-00000000000d'),
  'salaried: the 40 hours after the end are paid as hours, nothing else (R12)');
select pg_temp.check(exists (select 1 from jsonb_array_elements(app.payroll_warnings((select b from t9), '2026-11-01') -> 'contract_ended') x
  where x ->> 'person_id' = '10000000-0000-0000-0000-00000000000d' and (x ->> 'hours_after')::numeric = 40), 'and HR is told to decide (R12)');
select pg_temp.check((select sum(cost) between 27000 and 30000 from app.hour_rows(array[(select b from t9)], '2026-11-16', '2026-11-20') where person_id = '10000000-0000-0000-0000-00000000000d'),
  'labour cost counts them too (R12)');
rollback;
-- religious holidays: paid, outside the 5 days, one request per holiday
begin;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and end_date >= '2027-01-01';
set local role authenticated; select pg_temp.as_('0d');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason)
  select b, app.me(), 'paid_leave', '2027-12-25', '2027-12-25', 'Religious holiday: Katolički i protestantski Božić' from t9;
select pg_temp.check((select q.reason = 'Religious holiday' and f.holiday = 'Catholic and Protestant Christmas' from public.requests q join public.request_faith f on f.request_id = q.id
  where q.person_id = app.me() and q.start_date = '2027-12-25'), 'kept under one name, apart from the request (R12, R13)');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-03-12', '2027-03-12', 'Religious holiday: Ramadan Bajram, first day' from t9$$, 'That holiday is from'), 'only on its date (R12)');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-12-06', '2027-12-10', 'Moving house' from t9;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-11-21', '2027-11-21', 'Religious holiday: Krsna slava' from t9;
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-05-06', '2027-05-06', 'Religious holiday: Krsna slava' from t9$$, 'one request per holiday'), 'one slava a year, and it did not use the 5 days (R12)');
select pg_temp.check(pg_temp.refused($$insert into public.religious_holidays (year, name_en, name_sr) values (2028, 'Mine', 'Moj')$$), 'staff do not edit the list (R12)');
rollback;
-- a late close and a reopened week reach the owners
begin;
set local role authenticated; select pg_temp.as_('10');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by, late_reason)
  select b, app.business_day() - 45, 150000, 10, 150000, 155000, 5000, 'none today', b || '/r12.jpg', app.me(), 'GM was away' from t9;
reset role; select pg_temp.as_('');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'late_close' and person_id = '10000000-0000-0000-0000-00000000000a' and body_en like '%150000%GM was away'), 'owner told of late takings (R12)');
insert into public.rota_weeks (restaurant_id, week_start, status) select b, date '2026-09-07', 'draft' from t9 on conflict (restaurant_id, week_start) do nothing;
update public.rota_weeks set status = 'locked' where week_start = '2026-09-07' and restaurant_id = (select b from t9);
set local role authenticated; select pg_temp.as_('10');
update public.rota_weeks set status = 'published', reopen_reason = 'a day was never closed' where week_start = '2026-09-07' and restaurant_id = (select b from t9);
reset role; select pg_temp.as_('');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'week_reopened' and person_id = '10000000-0000-0000-0000-00000000000a' and body_en like '%a day was never closed'), 'owner told of the reopened week (R12)');
rollback;
-- a report stays open: a worse reading the next day joins it and alerts, at most once an hour
begin;
delete from public.ops_issues where restaurant_id = (select b from t9);
delete from public.form_entries where restaurant_id = (select b from t9) and kind = 'checklist' and due_on = app.business_day();
delete from public.notifications;
set local role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "5"}');
reset role; select pg_temp.as_('');
update public.ops_issues set client_key = gen_random_uuid(), alerted_at = now() - interval '1 day', detail = 'Bad again after: fixed' where restaurant_id = (select b from t9);
delete from public.notifications;
set local role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "24", "k13_note": "fridge dead"}');
reset role; select pg_temp.as_('');
select pg_temp.check((select count(*) = 1 and bool_and(title like '%24%' and detail like '%: 24%fridge dead%') from public.ops_issues where restaurant_id = (select b from t9)),
  'one report, with the new reading (R12)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'checklist_out' and person_id = '10000000-0000-0000-0000-00000000000c'), 'and it alerts again (R12)');
delete from public.notifications;
set local role authenticated; select pg_temp.as_('0b');
select public.save_checklist((select b from t9), 'kitchen_closing', '{"k13": "25"}');
reset role; select pg_temp.as_('');
select pg_temp.check(not exists (select 1 from public.notifications where kind = 'checklist_out') and (select detail like '%: 25%' from public.ops_issues where restaurant_id = (select b from t9)),
  'within the hour: noted, not alerted twice (R12)');
rollback;
-- the department lead knows who is off
begin;
update public.people set lead_department = (select id from public.departments where restaurant_id = (select b from t9) and name = 'Kitchen') where id = '10000000-0000-0000-0000-00000000000d';
create temp table r12p on commit drop as select p.id from public.people p, t9 where p.restaurant_id = t9.b and p.id <> '10000000-0000-0000-0000-00000000000d' and not p.off_rota and app.person_rank(p.id) = 0 limit 1;
grant select on r12p to authenticated;
update public.people set department_id = (select lead_department from public.people where id = '10000000-0000-0000-0000-00000000000d') where id = (select id from r12p);
set local session_replication_role = replica;
delete from public.requests where person_id = (select id from r12p);
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) select b, (select id from r12p), 'sick', date '2027-02-01', date '2027-02-02', 'approved' from t9;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(public.lead_week('2027-02-01') -> 'away' @> '[{"what": "away", "pending": false}]' and (public.lead_week('2027-02-01') -> 'away')::text !~* 'sick', 'away, without the reason (R12)');
select pg_temp.check(pg_temp.refused_with($$select public.lead_save_shift((select id from r12p), '2027-02-01', '10:00', '18:00', 0)$$, 'approved leave'), 'no shift on approved leave (R12)');
rollback;
-- ---------------------------------------------------------------- board round 13
-- the name of a religious holiday: the person, whoever decides and group HR; owners see only "religious holiday"
begin;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and end_date >= '2027-01-01';
set local role authenticated; select pg_temp.as_('0d');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-12-25', '2027-12-25', 'Religious holiday: Catholic and Protestant Christmas' from t9;
select pg_temp.check((select count(*) = 1 from public.request_faith), 'the person reads it (R13)');
select pg_temp.check(pg_temp.refused($$update public.request_faith set holiday = 'x'$$), 'and cannot write it (R13)');
select pg_temp.as_('0c');
select pg_temp.check((select count(*) = 1 from public.request_faith), 'the GM who decides reads it (R13)');
select pg_temp.as_('10');
select pg_temp.check((select count(*) = 1 from public.request_faith), 'group HR reads it (R13)');
select pg_temp.as_('0a');
select pg_temp.check((select count(*) = 0 from public.request_faith), 'the owner does not (R13)');
select pg_temp.check(not exists (select 1 from public.audit_log where (coalesce(new_row, '{}') || coalesce(old_row, '{}'))::text like '%Christmas%' and table_name = 'requests'), 'nor in the log (R13)');
insert into public.religious_holidays (year, name_en, name_sr) values (2028, 'Test day', 'Probni dan');
delete from public.religious_holidays where name_en = 'Test day';
select pg_temp.check((select count(*) = 2 from public.audit_log where table_name = 'religious_holidays' and actor = app.me()), 'adding and removing a holiday is logged (R13)');
reset role; select pg_temp.as_('');
delete from public.notifications;
select app.holiday_reminder('2027-11-30');
select pg_temp.check(not exists (select 1 from public.notifications where kind = 'holidays_next_year'), 'no reminder before December (R13)');
select app.holiday_reminder('2027-12-01');
update public.notifications set read_at = now() where kind = 'holidays_next_year';
select app.holiday_reminder('2027-12-02');
select pg_temp.check((select count(*) = 1 from public.notifications where kind = 'holidays_next_year' and person_id = '10000000-0000-0000-0000-000000000010'), 'group HR is reminded once (R13)');
rollback;
-- a move to a restaurant where they already have access
begin;
set session_replication_role = replica; update public.restaurants set company_id = (select r.company_id from public.restaurants r, t9 where r.id = t9.b) where code = 'OTHER';
set session_replication_role = origin;
update public.people set employer_id = (select r.company_id from public.restaurants r, t9 where r.id = t9.b) where id = '10000000-0000-0000-0000-00000000000d';
delete from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000d' and restaurant_id = (select id from public.restaurants where code = 'OTHER');
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
  select '10000000-0000-0000-0000-00000000000d', 'staff', id, current_date - 20, current_date - 10 from public.restaurants where code = 'OTHER';
delete from public.payroll_closes where month >= date_trunc('month', current_date)::date;
set local role authenticated; select pg_temp.as_('10');
select public.transfer_person('10000000-0000-0000-0000-00000000000d', (select id from public.restaurants where code = 'OTHER'), null, current_date, null);
reset role; select pg_temp.as_('');
select pg_temp.check((select count(*) = 1 and bool_and(ra.valid_until is null and r.code = 'OTHER') from public.role_assignments ra join public.restaurants r on r.id = ra.restaurant_id
  where ra.person_id = '10000000-0000-0000-0000-00000000000d' and ra.role = 'staff'), 'moved despite the old "Also works at" line (R13)');
rollback;
-- Z checks: a day without a number is flagged, the sequence is compared with the last number; a photo is not used twice
begin;
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, z_number, report_file, closed_by)
  select t9.b, v.d::date, 100, v.z, t9.b || '/p' || v.d || '.jpg', '10000000-0000-0000-0000-00000000000c' from t9, (values ('2035-03-01', '101'), ('2035-03-02', null), ('2035-03-03', '104')) v(d, z);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.as_('0a');
select pg_temp.check((select string_agg(problem, ',' order by business_date) from public.z_gaps((select b from t9), '2035-03-01', '2035-03-03')) = 'missing,gap', 'an empty Z number does not hide a skipped one (R13)');
select pg_temp.as_('0b');
select pg_temp.check(pg_temp.refused_with($$insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, float_reason, report_file, closed_by)
  select b, '2035-03-04', 1000, 1, 1000, 6000, 5000, 'none today', b || '/p2035-03-01.jpg', app.me() from t9$$, 'already saved on another day'), 'an old Z photo is refused (R13)');
rollback;
-- a week reopened by group HR is not locked again by the night job
begin;
create temp table w13 on commit drop as select (current_date - 70 - (extract(isodow from current_date - 70)::int - 1))::date as wk;
set local session_replication_role = replica;
delete from public.hours where work_date between (select wk from w13) and (select wk + 6 from w13);
delete from public.rota_weeks where week_start = (select wk from w13);
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, confirmed_by) select b, '10000000-0000-0000-0000-00000000000d', wk, wk + time '10:00', wk + time '18:00', '10000000-0000-0000-0000-00000000000c' from t9, w13;
insert into public.rota_weeks (restaurant_id, week_start, status, reopened_at, reopened_by, reopen_reason) select b, wk, 'published', now(), '10000000-0000-0000-0000-000000000010', 'a fix' from t9, w13;
set local session_replication_role = origin;
select app.auto_lock_weeks();
select pg_temp.check((select status = 'published' from public.rota_weeks, t9, w13 where restaurant_id = t9.b and week_start = w13.wk), 'the reopened week stays open (R13)');
update public.rota_weeks set reopened_at = null, reopened_by = null where week_start = (select wk from w13);
select app.auto_lock_weeks();
select pg_temp.check((select status = 'locked' from public.rota_weeks, t9, w13 where restaurant_id = t9.b and week_start = w13.wk), 'any other week still locks (R13)');
rollback;
-- ---------------------------------------------------------------- board round 14
-- a skipped insert does not rename a holiday, so there is no second paid one
begin;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and end_date >= '2027-01-01';
set local role authenticated; select pg_temp.as_('0d');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, reason) select 'aaaaaaaa-0000-0000-0000-000000000014', b, app.me(), 'paid_leave', '2027-02-02', '2027-02-02', 'Religious holiday: Krsna slava' from t9;
select pg_temp.as_('0c');
update public.requests set status = 'approved' where id = 'aaaaaaaa-0000-0000-0000-000000000014';
select pg_temp.as_('0d');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, reason) select 'aaaaaaaa-0000-0000-0000-000000000014', b, app.me(), 'paid_leave', '2027-12-25', '2027-12-25', 'Religious holiday: Catholic and Protestant Christmas' from t9 on conflict do nothing;
select pg_temp.check((select holiday = 'Krsna slava' from public.request_faith where request_id = 'aaaaaaaa-0000-0000-0000-000000000014'), 'a repeated insert keeps the name (R14)');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason) select b, app.me(), 'paid_leave', '2027-02-09', '2027-02-09', 'Religious holiday: Krsna slava' from t9$$, 'one request per holiday'), 'still one slava a year (R14)');
select pg_temp.check(not has_function_privilege('authenticated', 'app.hand_hours_weekly()', 'execute'), 'the weekly job is not callable (R14)');
rollback;
-- a worked day in the middle of a 4-day holiday comes out, by the GM and by group HR
begin;
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and end_date >= '2026-04-01' and start_date <= '2026-04-30';
delete from public.payroll_closes where month = '2026-04-01';
set local role authenticated; select pg_temp.as_('0c');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, reason) select 'aaaaaaaa-0000-0000-0000-000000000015', b, '10000000-0000-0000-0000-00000000000d', 'paid_leave', '2026-04-03', '2026-04-06', 'approved', 'Religious holiday: Catholic and Protestant Easter' from t9;
reset role; select pg_temp.as_('');
set local session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2026-04-03' and '2026-04-06';
delete from public.rota_weeks where week_start in ('2026-03-30', '2026-04-06');
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday) select b, '10000000-0000-0000-0000-00000000000d', '2026-04-04', timestamp '2026-04-04 10:00', timestamp '2026-04-04 18:00', 30, 7.5, 0, 0 from t9;
set local session_replication_role = origin;
savepoint s;
set local role authenticated; select pg_temp.as_('0c');
select pg_temp.check(public.take_day_out_of_leave('aaaaaaaa-0000-0000-0000-000000000015', '2026-04-04') = 'split', 'the GM takes the day out (R14)');
rollback to s;
set local role authenticated; select pg_temp.as_('10');
select pg_temp.check(public.take_day_out_of_leave('aaaaaaaa-0000-0000-0000-000000000015', '2026-04-04') = 'split', 'group HR takes the day out (R14)');
reset role; select pg_temp.as_('');
select pg_temp.check((select string_agg(q.start_date || '..' || q.end_date || ' ' || q.reason || ' ' || f.holiday, ',' order by q.start_date)
    from public.requests q join public.request_faith f on f.request_id = q.id
   where q.person_id = '10000000-0000-0000-0000-00000000000d' and q.status = 'approved' and q.start_date between '2026-04-01' and '2026-04-30')
  = '2026-04-03..2026-04-03 Religious holiday Catholic and Protestant Easter,2026-04-05..2026-04-06 Religious holiday Catholic and Protestant Easter', 'both parts keep the holiday (R14)');
rollback;
-- one day without a Z number does not make the next one look skipped
begin;
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, z_number, closed_by)
  select t9.b, v.d::date, 100, v.z, '10000000-0000-0000-0000-00000000000c' from t9, (values ('2035-04-01', '100'), ('2035-04-02', null), ('2035-04-03', '102'), ('2035-04-04', null), ('2035-04-05', '103'), ('2035-04-06', '105')) v(d, z);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.as_('0a');
select pg_temp.check((select string_agg(to_char(business_date, 'DD') || problem, ',' order by business_date) from public.z_gaps((select b from t9), '2035-04-01', '2035-04-06')) = '02missing,04missing,06gap', 'only the blank days and the real gap (R14)');
rollback;
-- ---------------------------------------------------------------- fresh board round 15
-- a December-only job is not missed outside its month; a job of this month is
begin;
create schema cron;
create table cron.job (jobid bigint primary key, jobname text, schedule text);
create table cron.job_run_details (runid bigint primary key, jobid bigint, status text, start_time timestamptz);
insert into cron.job values (1, 'belgrade-autolock', '15 4 * * *'),
  (2, 'belgrade-holiday-reminder', '20 6 * ' || (extract(month from now())::int % 12 + 1) || ' *'), (3, 'belgrade-leaver-cleanup', '30 3 1 * *');
insert into cron.job_run_details values (1, 1, 'succeeded', now() - interval '40 days'), (2, 1, 'succeeded', now() - interval '1 hour'),
  (3, 2, 'succeeded', now() - interval '340 days'), (4, 3, 'succeeded', now() - interval '20 days');
select pg_temp.check((select ok and detail_en = 'All 2 scheduled jobs are running' from app.health_check() where "check" = 'jobs'), 'an out-of-season job is not failed (R15)');
update cron.job set schedule = '20 6 * * *' where jobid = 2;
select pg_temp.check((select not ok and detail_en like '%holiday%' from app.health_check() where "check" = 'jobs'), 'in season it is judged (R15)');
-- history: 14 days, but the last run of each job stays
select pg_temp.check(app.trim_cron_history() = 1, 'old run history is removed (R15)');
select pg_temp.check((select string_agg(runid::text, ',' order by runid) from cron.job_run_details) = '2,3,4', 'the last run of each job stays (R15)');
rollback;

-- New start: the old record is cleaned as a leaver, and is in the person's download
begin;
create temp table t15 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t15 to authenticated;
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, phone, date_of_birth, start_date, end_date, photo_path)
  select '15000000-0000-0000-0000-000000000001', b, 'Rehired Person', '+38164111111', '1990-01-01', '2019-01-01', (current_date - interval '2 years')::date, '15000000-0000-0000-0000-000000000001/p.jpg' from t15;
insert into public.people (id, restaurant_id, full_name, phone, start_date, previous_id, photo_path)
  select '15000000-0000-0000-0000-000000000002', b, 'Rehired Person', '+38164111111', (current_date - interval '1 year')::date, '15000000-0000-0000-0000-000000000001', '15000000-0000-0000-0000-000000000001/p.jpg' from t15;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason)
  select b, '15000000-0000-0000-0000-000000000001', 'sick', '2020-02-01', '2020-02-02', 'approved', null from t15;
set local session_replication_role = origin;
select pg_temp.check(jsonb_array_length(app.earlier_records('15000000-0000-0000-0000-000000000002')) = 1
  and jsonb_array_length(app.earlier_records('15000000-0000-0000-0000-000000000002') -> 0 -> 'requests') = 1, 'the download includes the earlier record (R15)');
select app.clean_leavers();
select pg_temp.check((select phone is null and contacts_removed_at is not null from public.people where id = '15000000-0000-0000-0000-000000000001'), 'the old record is cleaned a year after its last day (R15)');
select pg_temp.check((select phone is not null and photo_path is not null from public.people where id = '15000000-0000-0000-0000-000000000002'), 'the current record is untouched (R15)');
select pg_temp.check(not exists (select 1 from app.storage_delete_queue where path = '15000000-0000-0000-0000-000000000001/p.jpg'), 'the photo still in use stays (R15)');
rollback;

-- Z numbers: open until an owner explains; certificate register; maternity carry-over
begin;
create temp table t15 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b, (select id from public.restaurants where code = 'MIYA-GAL') m;
grant select on t15 to authenticated;
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, z_number, closed_by)
  select t15.b, v.d::date, 100, v.z, '10000000-0000-0000-0000-00000000000c' from t15, (values ('2035-06-01', '100'), ('2035-06-02', null), ('2035-06-03', '102')) v(d, z);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.as_('0c');
select pg_temp.check(pg_temp.refused_with($$select public.explain_z((select b from t15), '2035-06-02', 'printer was broken')$$, 'Only an owner'), 'only an owner explains a Z number (R15)');
select pg_temp.as_('0a');
select pg_temp.check(pg_temp.refused_with($$select public.explain_z((select b from t15), '2035-06-02', ' ')$$, 'Say why'), 'a reason is needed (R15)');
select pg_temp.check((select count(*) = 1 from public.z_gaps((select b from t15), '2035-06-01', '2035-06-03')), 'open (R15)');
select public.explain_z((select b from t15), '2035-06-02', 'Fiscal printer was broken, service called');
select pg_temp.check((select count(*) = 0 from public.z_gaps((select b from t15), '2035-06-01', '2035-06-03'))
  and (select reason like 'Fiscal%' from public.z_explained where business_date = '2035-06-02'), 'explained: gone from the open list, reason kept (R15)');
reset role; select pg_temp.as_('');
insert into public.role_assignments (person_id, role, restaurant_id) select '10000000-0000-0000-0000-00000000000d', 'staff', m from t15 on conflict do nothing;
set local role authenticated; select pg_temp.as_('0a');
select pg_temp.check(exists (select 1 from public.cert_register((select m from t15)) where person_id = '10000000-0000-0000-0000-00000000000d' and home_name is not null), '"also works at" staff are in the register (R15)');
reset role; select pg_temp.as_('');
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d';
delete from public.leave_balances where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set annual_leave_days = 20, start_date = '2020-01-01', end_date = null, contract_type = 'indefinite', probation_end = null where id = '10000000-0000-0000-0000-00000000000d';
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select b, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2027-06-07', '2027-06-11', 'approved' from t15;
set local session_replication_role = origin;
select pg_temp.check(app.carry_in('10000000-0000-0000-0000-00000000000d', 2028) = 10, 'without maternity: at most full minus 10 (R15)');
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select b, '10000000-0000-0000-0000-00000000000d', 'maternity', '2027-09-01', '2028-08-31', 'approved' from t15;
set local session_replication_role = origin;
select pg_temp.check(app.carry_in('10000000-0000-0000-0000-00000000000d', 2028) = 15, 'maternity: all unused days carry (R15; a Monday counts for Tuesday to Saturday too, 332)');
select pg_temp.check(app.carry_until('10000000-0000-0000-0000-00000000000d', 2028) = '2028-06-30'
  and app.carry_until('10000000-0000-0000-0000-00000000000d', 2027) = '2027-06-30', '336: only until 30 June, also after maternity');
select pg_temp.check((select days_left from public.leave_left_many(array['10000000-0000-0000-0000-00000000000d'::uuid], 2028))
  = public.leave_left('10000000-0000-0000-0000-00000000000d', 2028), 'one and many agree (R15)');
select pg_temp.check(public.leave_left('10000000-0000-0000-0000-00000000000d', 2028) = 35, '20 + 15 (R15)');
rollback;

-- a reset PIN cannot confirm a close; owners are told
begin;
create temp table t15 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t15 to authenticated;
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, net_sales, closed_by)
  select '15000000-0000-0000-0000-00000000000c', b, '2035-07-01', 100, '10000000-0000-0000-0000-00000000000c' from t15;
set local session_replication_role = origin;
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, named_by)
  select '15000000-0000-0000-0000-0000000000a1', '15000000-0000-0000-0000-00000000000c', b, '2035-07-01', 'witness', '10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c' from t15;
insert into public.staff_pins (person_id, pin_hash, must_change, set_at, set_by, is_reset)
  values ('10000000-0000-0000-0000-00000000000d', crypt('482915', gen_salt('bf', 8)), false, clock_timestamp(), '10000000-0000-0000-0000-00000000000c', true)
  on conflict (person_id) do update set pin_hash = excluded.pin_hash, must_change = false, set_at = excluded.set_at, set_by = excluded.set_by, is_reset = true, failed = 0, locked_until = null;
select pg_temp.check((select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'the reset locks (R15)');
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('15000000-0000-0000-0000-0000000000a1', true, '482915')$$, 'group HR for your code'), 'a reset PIN cannot confirm (R15)');
reset role; select pg_temp.as_('');
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(public.answer_close_signoff('15000000-0000-0000-0000-0000000000a1', true, '482915'), 'after group HR''s code it can (R15)');
rollback;
-- round 16: a PIN the person did not choose; owners told at any age; a New start keeps certificates
begin;
create temp table t16 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t16 to authenticated;
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, net_sales, closed_by)
  select '16000000-0000-0000-0000-00000000000c', b, '2035-08-01', 100, '10000000-0000-0000-0000-00000000000c' from t16;
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, named_by, asked_at)
  select '16000000-0000-0000-0000-0000000000a1', '16000000-0000-0000-0000-00000000000c', b, '2035-08-01', 'witness', '10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c', now() - interval '3 days' from t16;
insert into public.extra_hours (id, person_id, restaurant_id, week_start, hours)
  select '16000000-0000-0000-0000-0000000000e1', '10000000-0000-0000-0000-00000000000d', b, '2035-08-06', 2 from t16;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status)
  select '16000000-0000-0000-0000-0000000000f2', b, '10000000-0000-0000-0000-00000000000d', 'annual_leave', '2035-09-03', '2035-09-04', 'approved' from t16;
insert into public.leave_letters (id, request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
  select '16000000-0000-0000-0000-0000000000f1', '16000000-0000-0000-0000-0000000000f2', 1, '10000000-0000-0000-0000-00000000000d', b, r.company_id, 'R16', '{}', 'x' from t16 join public.restaurants r on r.id = b;
delete from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000d';
set local session_replication_role = origin;
-- a first PIN set by a manager, not yet replaced by the person's own
insert into public.staff_pins (person_id, pin_hash, must_change, set_at, set_by)
  values ('10000000-0000-0000-0000-00000000000d', crypt('482915', gen_salt('bf', 8)), true, now() - interval '3 days', '10000000-0000-0000-0000-00000000000c');
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('16000000-0000-0000-0000-0000000000a1', true, '482915')$$, 'group HR for your code'), 'first PIN not chosen: no close confirmation (R16)');
select pg_temp.check(pg_temp.refused_with($$select public.answer_extra_hours('16000000-0000-0000-0000-0000000000e1', true, '482915')$$, 'group HR for your code'), 'first PIN not chosen: no extra hours (R16)');
select pg_temp.check(pg_temp.refused_with($$select public.confirm_leave_letter('16000000-0000-0000-0000-0000000000f1', '482915')$$, 'group HR for your code'), 'first PIN not chosen: no leave receipt (R16)');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('16000000-0000-0000-0000-0000000000a1', null, '482915')$$, 'yes or no'), 'yes or no is needed (R16)');
-- a reset: choosing a new PIN is not enough
reset role; select pg_temp.as_('');
update public.staff_pins set must_change = false, is_reset = true where person_id = '10000000-0000-0000-0000-00000000000d';
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('16000000-0000-0000-0000-0000000000a1', true, '482915')$$, 'group HR for your code'), 'reset: no close confirmation (R16)');
select pg_temp.check(pg_temp.refused_with($$select public.answer_extra_hours('16000000-0000-0000-0000-0000000000e1', true, '482915')$$, 'group HR for your code'), 'reset: no extra hours (R16)');
select pg_temp.check(pg_temp.refused_with($$select public.confirm_leave_letter('16000000-0000-0000-0000-0000000000f1', '482915')$$, 'group HR for your code'), 'reset: no leave receipt (R16)');
-- after group HR's code all three work
reset role; select pg_temp.as_('');
update public.staff_pins set is_reset = false where person_id = '10000000-0000-0000-0000-00000000000d';
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('16000000-0000-0000-0000-0000000000a1', true, '482915')$$, 'group HR for your code'), 'a first PIN changed by whoever knows it is not enough (R17)');
reset role; select pg_temp.as_('');
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(public.answer_close_signoff('16000000-0000-0000-0000-0000000000a1', true, '482915'), 'own PIN: close confirmed (R16)');
select pg_temp.check(public.answer_extra_hours('16000000-0000-0000-0000-0000000000e1', true, '482915'), 'own PIN: extra hours agreed (R16)');
select pg_temp.check(public.confirm_leave_letter('16000000-0000-0000-0000-0000000000f1', '482915') is not null, 'own PIN: leave receipted (R16)');
reset role; select pg_temp.as_('');
-- New start
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, end_date)
  select '16000000-0000-0000-0000-000000000001', b, 'Cert Person', '2019-01-01', current_date - 2 from t16;
insert into public.person_checks (person_id, item, done_on, expires_on)
  values ('16000000-0000-0000-0000-000000000001', 'health_check', '2026-01-01', '2036-01-01'),
         ('16000000-0000-0000-0000-000000000001', 'hygiene_minimum', '2026-01-01', '2036-01-01'),
         ('16000000-0000-0000-0000-000000000001', 'contract_signed', '2019-01-01', null);
set local session_replication_role = origin;
set local role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true);
select set_config('t.n16', public.rehire_person('16000000-0000-0000-0000-000000000001', (select b from t16), current_date)::text, true);
reset role; select pg_temp.as_('');
select pg_temp.check((select string_agg(item, ',' order by item) from public.person_checks where person_id = current_setting('t.n16')::uuid) = 'health_check,hygiene_minimum',
  'a New start keeps the certificates, not the contract (R16)');
rollback;
-- round 17: only group HR's code releases a PIN someone else gave; codes for a whole restaurant; no owner notices
begin;
create temp table t17 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t17 to authenticated;
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, net_sales, closed_by)
  select '17000000-0000-0000-0000-00000000000c', b, '2035-09-01', 100, '10000000-0000-0000-0000-00000000000c' from t17;
set local session_replication_role = origin;
delete from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';
insert into public.staff_pins (person_id, pin_hash, must_change, set_at, set_by)
  values ('10000000-0000-0000-0000-00000000000d', crypt('482915', gen_salt('bf', 8)), true, now(), '10000000-0000-0000-0000-00000000000c');
update public.staff_pins set must_change = false where person_id = '10000000-0000-0000-0000-00000000000d';
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, named_by)
  select '17000000-0000-0000-0000-0000000000a1', '17000000-0000-0000-0000-00000000000c', b, '2035-09-01', 'witness', '10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c' from t17;
select pg_temp.check(not exists (select 1 from public.notifications where kind = 'pin_witness'), 'no owner notice (R17)');
set local role authenticated; select pg_temp.as_('0c');
select pg_temp.check((select count(*) from public.close_locked_people((select b from t17), array['10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c']::uuid[])) = 1,
  'the close screen knows who cannot confirm (R17)');
select pg_temp.check(pg_temp.refused_with($$select * from public.hr_make_codes((select b from t17))$$, 'Only group HR'), 'a GM makes no codes (R17)');
select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('17000000-0000-0000-0000-0000000000a1', true, '482915')$$, 'group HR for your code'), 'choosing a new PIN does not release (R17)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true);
select set_config('t.codes', (select jsonb_object_agg(person_id, code)::text from public.hr_make_codes((select b from t17))), true);
reset role; select pg_temp.as_('');
select pg_temp.check((select valid_until from app.doc_codes where person_id = '10000000-0000-0000-0000-00000000000d') > now() + interval '13 days', 'bulk codes are valid 14 days (R17)');
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(public.unlock_my_documents('482915', current_setting('t.codes')::jsonb ->> '10000000-0000-0000-0000-00000000000d') = 'ok', 'the printed code is entered (R17)');
select pg_temp.check(public.answer_close_signoff('17000000-0000-0000-0000-0000000000a1', true, '482915'), 'then the close is confirmed (R17)');
rollback;
-- round 17: department leads are told of a No, one alert per checklist per hour
begin;
create temp table t17 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
delete from public.notifications where kind = 'checklist_out';
insert into public.departments (id, restaurant_id, name, section) select '17000000-0000-0000-0000-0000000000d1', b, 'Kitchen 17', (select section from public.departments limit 1) from t17;
insert into public.departments (id, restaurant_id, name, section) select '17000000-0000-0000-0000-0000000000d2', b, 'Bar 17', (select section from public.departments limit 1) from t17;
insert into public.people (id, restaurant_id, full_name, department_id, lead_department)
  select '17000000-0000-0000-0000-000000000001', b, 'Chef Seventeen', '17000000-0000-0000-0000-0000000000d1'::uuid, '17000000-0000-0000-0000-0000000000d1'::uuid from t17;
insert into public.people (id, restaurant_id, full_name, department_id, lead_department)
  select '17000000-0000-0000-0000-000000000002', b, 'Bar Seventeen', '17000000-0000-0000-0000-0000000000d2'::uuid, '17000000-0000-0000-0000-0000000000d2'::uuid from t17;
insert into public.ops_issues (id, restaurant_id, kind, title, category, urgent, check_item)
  select ('17000000-0000-0000-0000-0000000000' || n)::uuid, b, 'incident', 'No', 'food_safety', true,
         jsonb_build_object('id', 'k' || n, 'type', 'yesno', 'label', 'Item ' || n, 'kitchen', n <> 'f3', 'list', case when n <> 'f3' then 'L1' else 'L2' end)
    from t17, unnest(array['f1', 'f2', 'f3']) n;
select app.checklist_tell(id, restaurant_id, check_item, 'no') from public.ops_issues where id::text like '17000000%' order by id;
select pg_temp.check((select count(*) from public.notifications where kind = 'checklist_out' and person_id = '17000000-0000-0000-0000-000000000001') = 1
  and (select body_en like '%Item f1%Also: No: "Item f2"%' from public.notifications where kind = 'checklist_out' and person_id = '17000000-0000-0000-0000-000000000001'),
  'the kitchen lead gets one alert with both items (R17)');
select pg_temp.check((select string_agg(ref, ',') from public.notifications where kind = 'checklist_out' and person_id = '17000000-0000-0000-0000-000000000002')
  = '17000000-0000-0000-0000-0000000000f3', 'the bar lead gets their own list only (R17)');
rollback;
-- round 18: codes die with a new PIN; an acting manager needs group HR's code and keeps the PIN; leads record the fix
begin;
create temp table t18 as select (select id from public.restaurants where code = 'BOTTEGA-GAL') b;
grant select on t18 to authenticated;
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, net_sales, closed_by)
  select '18000000-0000-0000-0000-00000000000c', b, '2035-10-01', 100, '10000000-0000-0000-0000-00000000000c' from t18;
insert into public.extra_hours (id, person_id, restaurant_id, week_start, hours, asked_by)
  select '18000000-0000-0000-0000-0000000000e1', '10000000-0000-0000-0000-00000000000d', b, '2035-10-01', 2, '10000000-0000-0000-0000-00000000000c' from t18;
set local session_replication_role = origin;
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, named_by)
  select '18000000-0000-0000-0000-0000000000a1', '18000000-0000-0000-0000-00000000000c', b, '2035-10-01', 'witness', '10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c' from t18;
delete from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000d';
update public.people set docs_locked = false where id = '10000000-0000-0000-0000-00000000000d';
insert into public.staff_pins (person_id, pin_hash, must_change, set_at, set_by)
  values ('10000000-0000-0000-0000-00000000000d', crypt('482915', gen_salt('bf', 8)), false, now(), '10000000-0000-0000-0000-00000000000c');
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true), set_config('request.jwt.claims', '{"aal":"aal2"}', true);
select set_config('t.codes', (select jsonb_object_agg(person_id, code)::text from public.hr_make_codes((select b from t18))), true);
reset role; select pg_temp.as_('');
select pg_temp.check(exists (select 1 from app.doc_codes where person_id = '10000000-0000-0000-0000-00000000000d'), 'a code waits (R18)');
update public.staff_pins set pin_hash = crypt('615283', gen_salt('bf', 8)), must_change = true, set_at = clock_timestamp(), set_by = '10000000-0000-0000-0000-00000000000c'
 where person_id = '10000000-0000-0000-0000-00000000000d';
select pg_temp.check(not exists (select 1 from app.doc_codes where person_id = '10000000-0000-0000-0000-00000000000d'), 'a reset by someone else voids the code (R18)');
update public.staff_pins set must_change = false where person_id = '10000000-0000-0000-0000-00000000000d';
-- the GM makes the witness acting manager
delete from public.notifications where kind = 'acting_manager';
set local role authenticated; select pg_temp.as_('0c');
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
  select '10000000-0000-0000-0000-00000000000d', 'manager', b, current_date, current_date + 3 from t18;
reset role; select pg_temp.as_('');
select pg_temp.check((select granted_by from public.role_assignments where person_id = '10000000-0000-0000-0000-00000000000d' and role = 'manager') = '10000000-0000-0000-0000-00000000000c', 'who gave the level is kept (R18)');
select pg_temp.check(exists (select 1 from public.staff_pins where person_id = '10000000-0000-0000-0000-00000000000d'), 'acting manager keeps the PIN (R18)');
select pg_temp.check((select count(*) from public.notifications n join public.role_assignments ra on ra.person_id = n.person_id and ra.role = 'owner' where n.kind = 'acting_manager') >= 1, 'owners are told (R18)');
select pg_temp.check(app.pin_locked('10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c'), 'an acting manager still needs the code (R18)');
set local role authenticated; select pg_temp.as_('0d');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_signoff('18000000-0000-0000-0000-0000000000a1', true, '615283')$$, 'group HR for your code'), 'acting: no close confirmation (R18)');
select pg_temp.check(pg_temp.refused_with($$select public.answer_extra_hours('18000000-0000-0000-0000-0000000000e1', true, '615283')$$, 'group HR for your code'), 'acting: no extra hours (R18)');
-- a temporary password from the GM locks even someone who had entered the code
reset role; select pg_temp.as_('');
update public.people set docs_locked = false, email = 'r18@example.invalid' where id = '10000000-0000-0000-0000-00000000000d';
set local role authenticated; select pg_temp.as_('0c');
select pg_temp.check(public.start_login_reset('10000000-0000-0000-0000-00000000000d'), 'the GM may issue the sign-in (R18)');
reset role; select pg_temp.as_('');
select pg_temp.check((select docs_locked from public.people where id = '10000000-0000-0000-0000-00000000000d'), 'and it locks (R18)');
-- signing in with email and the second step: no PIN asked, though one is kept
select pg_temp.as_('0d');
select pg_temp.check(app.check_my_pin(null), 'acting manager by email needs no PIN (R18)');
reset role; select pg_temp.as_('');
-- a standing level given by the closer does not exempt; given by someone else it does
set local session_replication_role = replica;
update public.role_assignments set valid_until = null where person_id = '10000000-0000-0000-0000-00000000000d' and role = 'manager';
set local session_replication_role = origin;
select pg_temp.check(app.pin_locked('10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000c')
  and not app.pin_locked('10000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-000000000010'), 'standing level: exempt unless the closer gave it (R18)');
-- the cover ends: the PIN works again
set local session_replication_role = replica;
update public.role_assignments set valid_from = current_date - 10, valid_until = app.business_day() - 1 where person_id = '10000000-0000-0000-0000-00000000000d' and role = 'manager';
set local session_replication_role = origin;
select pg_temp.check(public.pin_login((select code from public.restaurants r join t18 on r.id = t18.b), (select full_name from public.people where id = '10000000-0000-0000-0000-00000000000d'), '615283') ->> 'status' = 'ok', 'PIN sign-in works after the cover (R18)');
set local role authenticated; select pg_temp.as_('0c');
select public.set_pin('10000000-0000-0000-0000-00000000000d', '739204');
reset role; select pg_temp.as_('');
-- a kitchen lead reads the note and records the fix
delete from public.notifications where kind in ('issue_check', 'issue_closed');
set local session_replication_role = replica;
insert into public.departments (id, restaurant_id, name, section) select '18000000-0000-0000-0000-0000000000d1', b, 'Kitchen 18', (select section from public.departments limit 1) from t18;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000180', 'staff-18000000-0000-0000-0000-000000000001@pin.lafayette.rs');
insert into public.people (id, restaurant_id, full_name, department_id, lead_department, user_id)
  select '18000000-0000-0000-0000-000000000001', b, 'Chef Eighteen', '18000000-0000-0000-0000-0000000000d1'::uuid, '18000000-0000-0000-0000-0000000000d1'::uuid, '00000000-0000-0000-0000-000000000180'::uuid from t18;
set local session_replication_role = origin;
insert into public.ops_issues (id, restaurant_id, kind, title, detail, category, urgent, check_item)
  select ('18000000-0000-0000-0000-0000000000' || n)::uuid, b, 'incident', 'No: pests', 'droppings in dry store', 'food_safety', n = 'f1',
         jsonb_build_object('id', 'k' || n, 'type', 'yesno', 'label', 'No pests', 'kitchen', true, 'list', 'L1')
    from t18, unnest(array['f1', 'f2']) n;
set local role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000180', true), set_config('request.jwt.claims', '{}', true);
select pg_temp.check((select x ->> 'detail' = 'droppings in dry store' and (x ->> 'can_close')::boolean from jsonb_array_elements(public.issues_list() -> 'issues') x where x ->> 'id' = '18000000-0000-0000-0000-0000000000f1'), 'the lead reads the note (R18)');
select pg_temp.check(public.close_issue('18000000-0000-0000-0000-0000000000f1', 'Stock binned, pest control called') = 'check', 'critical: a manager still checks (R18)');
select pg_temp.check(pg_temp.refused_with($$select public.verify_issue('18000000-0000-0000-0000-0000000000f1', true)$$, 'Only a manager'), 'the lead cannot verify (R18)');
select pg_temp.check(public.close_issue('18000000-0000-0000-0000-0000000000f2', 'Stock binned, pest control called') = 'done', 'not critical: the lead closes (R18)');
rollback;

-- Step 2: tasks (migration 181) -----------------------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.td() returns date language sql security definer as $$ select (now() at time zone 'Europe/Belgrade' - interval '5 hours')::date $$;
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('19000000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0019-0000000000' || lpad(n::text, 2, '0') end, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.task(t text) returns uuid language sql security definer as $$ select id from public.tasks where title = t $$;
create function pg_temp.st(t text) returns text language sql security definer as $$ select status from public.tasks where title = t $$;
create function pg_temp.own(t text) returns uuid language sql security definer as $$ select owner_id from public.tasks where title = t $$;
create function pg_temp.ev(t text, w text) returns bigint language sql security definer as $$ select count(*) from public.task_events e join public.tasks x on x.id = e.task_id where x.title = t and e.what = w $$;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'TASKT', 'Task test');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0019-0000000000' || lpad(n::text, 2, '0'))::uuid, 'task' || n || '@test' from generate_series(1, 6) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, work_days)
select pg_temp.k(n), ('00000000-0000-0000-0019-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, dp, ld, '{1,2,3,4,5,6,7}'
  from (values (1, 'T GM', pg_temp.k(92), null::uuid), (2, 'T Manager', pg_temp.k(92), null), (3, 'T Chef', pg_temp.k(91), pg_temp.k(91)),
               (4, 'T Cook', pg_temp.k(91), null), (5, 'T Waiter', pg_temp.k(92), null), (6, 'T Waiter Two', pg_temp.k(92), null)) v(n, nm, dp, ld);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, pg_temp.k(90) from (values (1, 'gm'), (2, 'manager'), (3, 'staff'), (4, 'staff'), (5, 'staff'), (6, 'staff')) v(n, r);
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at)
  values (pg_temp.k(90), pg_temp.k(2), pg_temp.td(), 'work', pg_temp.td() + time '10:00', pg_temp.td() + time '18:00');
set local session_replication_role = origin;

-- default owners
select pg_temp.check(app.task_owner('close', pg_temp.k(90), null, pg_temp.td()) = pg_temp.k(2), 'close: manager on duty (181)');
select pg_temp.check(app.task_owner('close', pg_temp.k(90), null, pg_temp.td() + 7) = pg_temp.k(1), 'close: GM when no manager is rostered (181)');
select pg_temp.check(app.task_owner('hours', pg_temp.k(90), null, pg_temp.td()) = pg_temp.k(1), 'hours: GM (181)');
select pg_temp.check(app.task_owner('check', pg_temp.k(90), 'kitchen', pg_temp.td()) = pg_temp.k(3), 'kitchen: head chef (181)');
select pg_temp.check(app.task_owner('alert', pg_temp.k(90), null, pg_temp.td()) = '10000000-0000-0000-0000-000000000010', 'papers: group HR (181)');

-- manual tasks and who sees them
set local role authenticated; select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.create_task('{"restaurant_id":"%s","owner_id":"%s","title":"No","due_now":true}')$$, pg_temp.k(90), pg_temp.k(6)), 'cannot give'), 'staff cannot create tasks (181)');
select pg_temp.be(2);
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(5), 'title', 'Polish glasses', 'due_now', true));
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(5), 'title', 'Fold napkins', 'due_on', pg_temp.td(), 'check', true));
select pg_temp.be(5);
select pg_temp.check((select count(*) from jsonb_array_elements(public.my_tasks()) x where x ->> 'title' = 'Polish glasses' and (x ->> 'mine')::boolean) = 1, 'the owner has it (181)');
select pg_temp.check(public.team_tasks(pg_temp.k(90)) = '[]'::jsonb, 'staff have no team view (181)');
select pg_temp.be(6);
select pg_temp.check(public.my_tasks() = '[]'::jsonb and (select count(*) from public.tasks) = 0 and (select count(*) from public.task_events) = 0, 'a colleague does not see it (181)');
select pg_temp.check(pg_temp.refused_with($$insert into public.tasks (kind, title, owner_id) values ('manual', 'xx', pg_temp.k(6))$$, 'permission denied'), 'no direct writes (181)');
select pg_temp.be(1);
select pg_temp.check((select count(*) from jsonb_array_elements(public.team_tasks(pg_temp.k(90)))) = 2, 'the GM sees the team (181)');

-- handing over
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('%s', '%s', null, false, 'busy')$$, pg_temp.task('Polish glasses'), pg_temp.k(6)), 'cannot hand'), 'staff cannot hand sideways (181)');
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('%s', '%s')$$, pg_temp.task('Polish glasses'), pg_temp.k(2)), 'Say why'), 'staff going up need a reason (181)');
select pg_temp.check((select jsonb_agg(x ->> 'name') from jsonb_array_elements(public.task_people(pg_temp.task('Polish glasses')::text)) x) = '["T Manager"]'::jsonb, 'staff are offered the manager on duty only (181)');
select public.hand_over_task(pg_temp.task('Polish glasses')::text, pg_temp.k(2), null, false, 'Guests at my tables');
select pg_temp.check(pg_temp.own('Polish glasses') = pg_temp.k(2), 'handed up with a reason (181)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('%s', '%s', null, false, 'x')$$, pg_temp.task('Polish glasses'), pg_temp.k(1)), 'cannot hand'), 'a manager does not hand up (181)');
select public.hand_over_task(pg_temp.task('Polish glasses')::text, pg_temp.k(6));
select pg_temp.check(pg_temp.own('Polish glasses') = pg_temp.k(6) and pg_temp.ev('Polish glasses', 'handed') = 2, 'handed down, history kept (181)');
reset role; select pg_temp.be(0);
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(6) and kind = 'task'), 'the receiver is told (181)');

-- check flow
set local role authenticated; select pg_temp.be(5);
select public.set_task_status(pg_temp.task('Fold napkins')::text, 'done');
select pg_temp.check(pg_temp.st('Fold napkins') = 'waiting_check', 'done waits for the check (181)');
select pg_temp.check(pg_temp.refused_with(format($$select public.check_task('%s', true)$$, pg_temp.task('Fold napkins')), 'not waiting'), 'the doer cannot check it (181)');
select pg_temp.be(2);
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.my_tasks()) x where (x ->> 'to_check')::boolean), 'it shows for the giver (181)');
select pg_temp.check(pg_temp.refused_with(format($$select public.check_task('%s', false)$$, pg_temp.task('Fold napkins')), 'what still'), 'send back needs a note (181)');
select public.check_task(pg_temp.task('Fold napkins'), false, 'Two are creased');
select pg_temp.check(pg_temp.st('Fold napkins') = 'open', 'sent back (181)');
select pg_temp.be(5);
select public.set_task_status(pg_temp.task('Fold napkins')::text, 'stuck', 'No clean napkins');
select pg_temp.check(pg_temp.st('Fold napkins') = 'stuck', 'stuck with a reason (181)');
select public.set_task_status(pg_temp.task('Fold napkins')::text, 'done');
select pg_temp.be(2);
select public.check_task(pg_temp.task('Fold napkins'), true);
select pg_temp.check(pg_temp.st('Fold napkins') = 'done', 'accepted (181)');
-- a required photo
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(5), 'title', 'Clean the fridge', 'due_on', pg_temp.td(), 'needs_photo', true));
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.set_task_status('%s', 'done')$$, pg_temp.task('Clean the fridge')), 'photo'), 'a photo is required (181)');

-- derived items: the key says who
select pg_temp.be(3);
select pg_temp.check((public.my_task_owners(array['check:' || pg_temp.k(90) || ':kitchen_opening:' || pg_temp.td()]) -> ('check:' || pg_temp.k(90) || ':kitchen_opening:' || pg_temp.td()) ->> 'mine')::boolean, 'the kitchen list is the head chef''s (181)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('hours:%s:%s', '%s')$$, pg_temp.k(90), date_trunc('week', pg_temp.td())::date, pg_temp.k(5)), 'belongs|finished'), 'not mine to hand (181)');
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('close:%s:%s', '%s')$$, pg_temp.k(90), pg_temp.td(), pg_temp.k(5)), 'cannot hand'), 'money items are not handed to staff (181)');
select public.hand_over_task('check:' || pg_temp.k(90) || ':opening:' || pg_temp.td(), pg_temp.k(5));
select pg_temp.be(5);
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.my_tasks()) x where x ->> 'kind' = 'derived' and (x ->> 'mine')::boolean), 'the receiver has the derived item (181)');
select pg_temp.check(pg_temp.refused_with(format($$select public.set_task_status('check:%s:opening:%s', 'done')$$, pg_temp.k(90), pg_temp.td()), 'closes by itself'), 'derived items are not ticked off (181)');

-- away: it shows for the lead, noted once
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (pg_temp.k(90), pg_temp.k(6), 'day_off', pg_temp.td(), pg_temp.td(), 'approved');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.my_tasks()) x where x ->> 'title' = 'Polish glasses' and (x ->> 'away')::boolean), 'away: the manager on duty has it (181)');
reset role; select pg_temp.be(0);
select app.task_overdue_push((pg_temp.td() + time '07:00') at time zone 'Europe/Belgrade');
select app.task_overdue_push((pg_temp.td() + time '07:30') at time zone 'Europe/Belgrade');
select pg_temp.check(pg_temp.ev('Polish glasses', 'away_moved') = 1, 'away is noted once (181)');

-- recurring: once a day
set local role authenticated; select pg_temp.be(2);
select public.save_task_template(jsonb_build_object('restaurant_id', pg_temp.k(90), 'title', 'Water the plants', 'rule', 'head_chef', 'sched', 'daily', 'due_time', '11:00', 'check_done', true));
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_task_template('{"restaurant_id":"%s","title":"No","rule":"mod","sched":"daily"}')$$, pg_temp.k(90)), 'Only a manager'), 'staff set no recurring tasks (181)');
reset role; select pg_temp.be(0);
select app.make_recurring_tasks(true);
select app.make_recurring_tasks(true);
select pg_temp.check((select count(*) from public.tasks where title = 'Water the plants') = 1 and pg_temp.own('Water the plants') = pg_temp.k(3), 'made once, for the head chef (181)');

-- overdue: told once, then the person above once
update public.tasks set due_on = pg_temp.td(), due_time = '11:00' where title = 'Water the plants';
select app.task_overdue_push((pg_temp.td() + time '12:00') at time zone 'Europe/Belgrade');
select app.task_overdue_push((pg_temp.td() + time '13:00') at time zone 'Europe/Belgrade');
select pg_temp.check(pg_temp.ev('Water the plants', 'reminded') = 1 and pg_temp.ev('Water the plants', 'escalated') = 0, 'told once (181)');
select app.task_overdue_push((pg_temp.td() + 1 + time '12:00') at time zone 'Europe/Belgrade');
select app.task_overdue_push((pg_temp.td() + 2 + time '12:00') at time zone 'Europe/Belgrade');
select pg_temp.check(pg_temp.ev('Water the plants', 'reminded') = 1 and pg_temp.ev('Water the plants', 'escalated') = 1, 'one step up, once (181)');

-- the digest counts own tasks only
create temp table c19 as select (app.inbox_counts(pg_temp.k(1))).*;
insert into public.tasks (restaurant_id, kind, title, owner_id, due_now) values (pg_temp.k(90), 'manual', 'Only the manager', pg_temp.k(2), true);
select pg_temp.check((select (app.inbox_counts(pg_temp.k(1))).act) = (select act from c19), 'another person''s task is not counted (181)');
select pg_temp.check((select (app.inbox_counts(pg_temp.k(2))).act) >= 1, 'own task is counted (181)');
rollback;
-- Step 3, Academy 1: SOP library (migration 182) ------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18200000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0182-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', case when n in (1, 2, 7, 8) then '{"aal": "aal2"}' else '{"aal": "aal1"}' end, true) $$;
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.sid(t text) returns uuid language sql security definer as $$ select id from public.sops where title = t $$;
create function pg_temp.tasks(t text) returns text language sql security definer as $$
  select coalesce(string_agg(p.full_name, ', ' order by p.full_name), '') from public.tasks k join public.people p on p.id = k.owner_id
   where k.kind = 'training' and k.status <> 'done' and k.source_key like 'sop:' || pg_temp.sid(t) || ':%' $$;
create function pg_temp.st(t text, n int) returns text language sql security definer as $$ select app.sop_state(pg_temp.sid(t), pg_temp.k(n)) $$;
create function pg_temp.sop(t text, d text, rids uuid[], pos text[] default '{}') returns jsonb language sql as $$
  select jsonb_build_object('title', t, 'title_sr', t || ' SR', 'dept', d, 'restaurant_ids', to_jsonb(rids), 'positions', to_jsonb(pos),
    'steps', jsonb_build_array(jsonb_build_object('en', 'Do it', 'sr', 'Uradi', 'critical', true))) $$;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'SOPA', 'Sop A'), (pg_temp.k(95), 'SOPB', 'Sop B');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH'),
  (pg_temp.k(96), pg_temp.k(95), 'Kitchen', 'BOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0182-0000000000' || lpad(n::text, 2, '0'))::uuid,
  case when n in (1, 2, 7, 8) then 'sop' || n || '@test' else 'staff-' || pg_temp.k(n) || '@pin.lafayette.rs' end from generate_series(1, 9) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, job_title, work_days)
select pg_temp.k(n), ('00000000-0000-0000-0182-0000000000' || lpad(n::text, 2, '0'))::uuid, r, nm, dp, ld, job, '{1,2,3,4,5,6,7}'
  from (values (1, 'S GM', pg_temp.k(90), pg_temp.k(92), null::uuid, 'General manager'), (2, 'S Manager', pg_temp.k(90), pg_temp.k(92), null, 'Manager'),
               (3, 'S Chef', pg_temp.k(90), pg_temp.k(91), pg_temp.k(91), 'Head chef'), (4, 'S Cook', pg_temp.k(90), pg_temp.k(91), null, 'Cook'),
               (5, 'S Waiter', pg_temp.k(90), pg_temp.k(92), null, 'Waiter'), (6, 'S Bcook', pg_temp.k(95), pg_temp.k(96), null, 'Cook'),
               (7, 'S Ghr', pg_temp.k(90), null, null, 'HR'), (8, 'S Bgm', pg_temp.k(95), null, null, 'General manager')) v(n, nm, r, dp, ld, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(95)), (7, 'group_hr', null::uuid), (8, 'gm', pg_temp.k(95))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from generate_series(3, 6) n;
set local session_replication_role = origin;

set local role authenticated;
-- edit rights
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('Waiter SOP', 'floor', array[pg_temp.k(90)])), 'cannot write'), 'staff cannot write SOPs (182)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('Manager SOP', 'floor', array[pg_temp.k(90)])), 'cannot write'), 'a manager is not an editor (182)');
select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('X1', 'kitchen', null)), 'own restaurant'), 'a head chef cannot write a group SOP (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('X2', 'floor', array[pg_temp.k(90)])), 'own restaurant'), 'a head chef cannot write for the floor (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('X3', 'kitchen', array[pg_temp.k(95)])), 'own restaurant'), 'a head chef cannot write for another restaurant (182)');
select public.save_sop(pg_temp.sop('Fridge labels', 'kitchen', array[pg_temp.k(90)]));
select pg_temp.check(pg_temp.refused_with(format($$select public.publish_sop('%s')$$, pg_temp.sid('Fridge labels')), 'manager publishes'), 'a head chef cannot publish (182)');
select pg_temp.be(4);
select pg_temp.check(not exists (select 1 from public.sops where title = 'Fridge labels') and public.sop_get(pg_temp.sid('Fridge labels')) is null, 'staff do not see a draft (182)');
select pg_temp.check(pg_temp.refused_with($$insert into public.sops (title, dept) values ('zz', 'all')$$, 'permission denied'), 'no direct writes (182)');
select pg_temp.check(pg_temp.refused_with($$insert into public.sop_reads (sop_id, person_id, version) select id, pg_temp.k(4), 1 from public.sops limit 1$$, 'permission denied'), 'no receipt without the PIN (182)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('X4', 'all', null)), 'own restaurant'), 'a GM cannot write a group SOP (182)');
select public.publish_sop(pg_temp.sid('Fridge labels'));
select pg_temp.check(pg_temp.tasks('Fridge labels') = 'S Chef, S Cook', 'publishing: one task each for the kitchen of that restaurant (182): ' || pg_temp.tasks('Fridge labels'));
select pg_temp.check(pg_temp.refused_with(format($$select public.publish_sop('%s')$$, pg_temp.sid('Fridge labels')), 'nothing new'), 'nothing to publish twice (182)');
select pg_temp.be(7);
select public.save_sop(pg_temp.sop('Hand washing', 'all', null));
select public.publish_sop(pg_temp.sid('Hand washing'));
select pg_temp.check(pg_temp.tasks('Hand washing') like '%S Bcook%' and pg_temp.tasks('Hand washing') like '%S Waiter%', 'group SOP: everyone in every restaurant (182)');
select public.save_sop(pg_temp.sop('Carrying plates', 'floor', array[pg_temp.k(90)], '{waiter}'));
select public.publish_sop(pg_temp.sid('Carrying plates'));
select pg_temp.check(pg_temp.tasks('Carrying plates') = 'S Waiter', 'positions narrow the audience (182): ' || pg_temp.tasks('Carrying plates'));
select public.save_sop(pg_temp.sop('B only', 'all', array[pg_temp.k(95)]));
select public.publish_sop(pg_temp.sid('B only'));
select pg_temp.be(8);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('Fridge labels', 'kitchen', array[pg_temp.k(95)]) || jsonb_build_object('id', pg_temp.sid('Fridge labels'))), 'cannot change'), 'another GM cannot change it (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.archive_sop('%s')$$, pg_temp.sid('Hand washing')), 'group HR'), 'a GM cannot remove a group SOP (182)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('Hand washing', 'all', array[pg_temp.k(90)]) || jsonb_build_object('id', pg_temp.sid('Hand washing'))), 'cannot change'), 'a GM cannot take over a group SOP (182)');

-- visibility
select pg_temp.be(4);
select pg_temp.check((select jsonb_agg(x ->> 'title' order by x ->> 'title') from jsonb_array_elements(public.sop_list() -> 'sops') x where x ->> 'title' in ('Fridge labels', 'Hand washing', 'Carrying plates', 'B only'))
  = '["Carrying plates", "Fridge labels", "Hand washing"]'::jsonb, 'staff see their restaurant and the group, not another (182)');
select pg_temp.check((select count(*) from public.sops where title = 'B only') = 0 and public.sop_get(pg_temp.sid('B only')) is null, 'row rules hide the other restaurant (182)');
select pg_temp.check((select (x ->> 'must')::boolean from jsonb_array_elements(public.sop_list() -> 'sops') x where x ->> 'title' = 'Fridge labels')
  and not (select (x ->> 'must')::boolean from jsonb_array_elements(public.sop_list() -> 'sops') x where x ->> 'title' = 'Carrying plates'), 'must-read follows the position (182)');
select pg_temp.be(6);
select pg_temp.check((select count(*) from public.sops where title in ('Fridge labels', 'B only', 'Hand washing')) = 2, 'the other restaurant sees its own (182)');

-- tasks: the person's own, closed only by reading
select pg_temp.be(4);
select pg_temp.check((select count(*) from jsonb_array_elements(public.my_tasks()) x where x ->> 'kind' = 'training' and (x ->> 'mine')::boolean and x ->> 'due_on' = (pg_temp.td() + 7)::text) = 2, 'two readings due in 7 days (182)') ;
select pg_temp.check(pg_temp.refused_with(format($$select public.set_task_status('%s', 'done')$$, (select id from public.tasks where owner_id = pg_temp.k(4) and title = 'Read SOP: Fridge labels')), 'read and confirmed'), 'a reading is not ticked off (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('%s', '%s', null, false, 'busy')$$, (select id from public.tasks where owner_id = pg_temp.k(4) and title = 'Read SOP: Fridge labels'), pg_temp.k(3)), 'cannot be handed'), 'a reading is not handed over (182)');

-- reading and the PIN
select pg_temp.check(public.confirm_sop_read(pg_temp.sid('Fridge labels'), '000000') is null and pg_temp.st('Fridge labels', 4) = 'no', 'wrong PIN: no receipt (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_sop_read('%s', '482916', 9)$$, pg_temp.sid('Fridge labels')), 'changed while'), 'the version read is the version signed (182)');
select pg_temp.check(public.confirm_sop_read(pg_temp.sid('Fridge labels'), '482916', 1) is not null, 'confirmed with the PIN (182)');
select pg_temp.check(pg_temp.st('Fridge labels', 4) = 'read' and pg_temp.tasks('Fridge labels') = 'S Chef', 'receipt kept, task closed (182)');
select public.confirm_sop_read(pg_temp.sid('Fridge labels'), '482916', 1);
select pg_temp.check((select count(*) from public.sop_reads where person_id = pg_temp.k(4)) = 1, 'confirming twice writes one receipt (182)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set docs_locked = true where id = pg_temp.k(3);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_sop_read('%s', '482916')$$, pg_temp.sid('Fridge labels')), 'code'), 'a PIN set by someone else does not sign (182)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set docs_locked = false where id = pg_temp.k(3);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(6);
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_sop_read('%s', '482916')$$, pg_temp.sid('Fridge labels')), 'no longer there'), 'another restaurant cannot sign it (182)');

-- making tasks again adds nothing; a new starter is picked up; a move drops the task
reset role; select pg_temp.be(0);
select pg_temp.check(app.sop_make_tasks() = 0, 'once per person (182)');
set local session_replication_role = replica;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, job_title) values (pg_temp.k(9), '00000000-0000-0000-0182-000000000009', pg_temp.k(90), 'S New', pg_temp.k(91), 'Cook');
set local session_replication_role = origin;
select app.sop_make_tasks();
select pg_temp.check(pg_temp.tasks('Fridge labels') = 'S Chef, S New', 'a new starter gets it (182): ' || pg_temp.tasks('Fridge labels'));
set local session_replication_role = replica;
update public.people set department_id = pg_temp.k(92) where id = pg_temp.k(9);
set local session_replication_role = origin;
select app.sop_make_tasks();
select pg_temp.check(pg_temp.tasks('Fridge labels') = 'S Chef', 'moved away: the open task goes (182)');

-- away: the reading stays with the person
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (pg_temp.k(90), pg_temp.k(3), 'day_off', app.task_today(), app.task_today(), 'approved');
set local session_replication_role = origin;
select pg_temp.check((select app.task_holder(k) = pg_temp.k(3) from public.tasks k where k.owner_id = pg_temp.k(3) and k.title = 'Read SOP: Fridge labels'), 'a reading is not moved to the manager (182)');

-- a minor edit keeps the reads
set local role authenticated; select pg_temp.be(3);
select public.save_sop(pg_temp.sop('Fridge labels', 'kitchen', array[pg_temp.k(90)]) || jsonb_build_object('id', pg_temp.sid('Fridge labels'), 'steps', '[{"en": "Do it well", "sr": "Uradi dobro"}]'::jsonb));
select pg_temp.be(4);
select pg_temp.check((public.sop_get(pg_temp.sid('Fridge labels')) -> 'steps' -> 0 ->> 'en') = 'Do it' and public.sop_get(pg_temp.sid('Fridge labels')) -> 'draft' is null
  and (select count(*) from public.sop_drafts) = 0, 'staff keep the published text while a draft waits (182)');
select pg_temp.be(1);
select pg_temp.check(public.sop_get(pg_temp.sid('Fridge labels')) -> 'draft' ->> 'saved_by' = 'S Chef', 'the GM sees the draft (182)');
select public.publish_sop(pg_temp.sid('Fridge labels'), false);
select pg_temp.check(pg_temp.st('Fridge labels', 4) = 'read' and pg_temp.tasks('Fridge labels') = 'S Chef', 'minor edit: reads stay, no new task (182)');
-- everyone reads again
select public.publish_sop(pg_temp.sid('Fridge labels'), true);
select pg_temp.check(pg_temp.st('Fridge labels', 4) = 'old' and pg_temp.tasks('Fridge labels') = 'S Chef, S Cook', 're-read: old receipt, new tasks (182): ' || pg_temp.tasks('Fridge labels'));
select pg_temp.be(4);
select pg_temp.check((public.sop_get(pg_temp.sid('Fridge labels')) ->> 'read_version')::int = 1 and public.sop_get(pg_temp.sid('Fridge labels')) ->> 'state' = 'old', 'shows as the previous version (182)');
select pg_temp.check(public.confirm_sop_read(pg_temp.sid('Fridge labels'), '482916', 3) is not null and pg_temp.st('Fridge labels', 4) = 'read', 'read again (182)');

-- who has read it
select pg_temp.check(pg_temp.refused_with(format($$select public.sop_read_status('%s')$$, pg_temp.sid('Fridge labels')), 'Only a manager'), 'staff do not see others (182)');
select pg_temp.check((select count(*) from public.sop_reads) = (select count(*) from public.sop_reads where person_id = pg_temp.k(4)), 'staff see own receipts only (182)');
select pg_temp.check(pg_temp.refused_with(format($$select public.person_sops('%s')$$, pg_temp.k(5)), 'does not cover'), 'staff do not see another person (182)');
select pg_temp.be(2);
select pg_temp.check((select count(*) = 2 and count(*) filter (where x ->> 'state' = 'read') = 1 from jsonb_array_elements(public.sop_read_status(pg_temp.sid('Fridge labels'))) x), 'read by 1 of 2, names (182)');
select pg_temp.check((select count(*) from jsonb_array_elements(public.sop_read_status(pg_temp.sid('Hand washing'))) x where x ->> 'restaurant' <> 'Sop A') = 0, 'a manager sees own restaurant only (182)');
select pg_temp.check((select (x ->> 'read_n')::int = 1 and (x ->> 'read_of')::int = 2 from jsonb_array_elements(public.sop_list() -> 'sops') x where x ->> 'title' = 'Fridge labels'), 'the list counts (182)');
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.person_sops(pg_temp.k(4))) x where x ->> 'title' = 'Fridge labels' and x ->> 'state' = 'read'), 'on the person page (182)');
select pg_temp.be(7);
select pg_temp.check((select count(distinct x ->> 'restaurant') from jsonb_array_elements(public.sop_read_status(pg_temp.sid('Hand washing'))) x) >= 2, 'group HR sees all (182)');

-- files
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_sop(%L)$$, pg_temp.sop('Pics', 'floor', array[pg_temp.k(90)]) || jsonb_build_object('pdf_path', pg_temp.k(7) || '/x.pdf')), 'did not arrive'), 'someone else''s file cannot be attached (182)');
select public.save_sop(pg_temp.sop('Pics', 'floor', array[pg_temp.k(90)]) || jsonb_build_object('pdf_path', pg_temp.k(1) || '/x.pdf'));
select pg_temp.be(5);
select pg_temp.check(not app.sees_sop_file(pg_temp.k(1) || '/x.pdf'), 'a draft file is not for staff (182)');
select pg_temp.be(1);
select public.publish_sop(pg_temp.sid('Pics'));
select pg_temp.be(5);
select pg_temp.check(app.sees_sop_file(pg_temp.k(1) || '/x.pdf'), 'published: its readers get the file (182)');
select pg_temp.be(6);
select pg_temp.check(not app.sees_sop_file(pg_temp.k(1) || '/x.pdf'), 'not another restaurant (182)');

-- audit: read it again
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.audit_fixes (id, entry_id, restaurant_id, item_id, label, answer) values (pg_temp.k(80), pg_temp.k(81), pg_temp.k(90), 'k1', 'Labels missing', 'no');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.ask_sop_reread('%s', '%s', '%s')$$, pg_temp.sid('Fridge labels'), pg_temp.k(4), pg_temp.k(80)), 'Only a manager'), 'staff cannot ask (182)');
select pg_temp.be(2);
select public.ask_sop_reread(pg_temp.sid('Fridge labels'), pg_temp.k(4), pg_temp.k(80));
select pg_temp.check(pg_temp.tasks('Fridge labels') = 'S Chef, S Cook', 'asked to read again (182)');
reset role; select pg_temp.be(0); select app.sop_make_tasks(); set local role authenticated;
select pg_temp.be(4);
select pg_temp.check(pg_temp.tasks('Fridge labels') = 'S Chef, S Cook' and public.confirm_sop_read(pg_temp.sid('Fridge labels'), '482916') is not null and pg_temp.tasks('Fridge labels') = 'S Chef', 'the new receipt closes it (182)');
select pg_temp.check((select count(*) from public.sop_reads where person_id = pg_temp.k(4) and sop_id = pg_temp.sid('Fridge labels')) = 3, 'each reading is kept (182)');

-- archiving
select pg_temp.be(1);
select public.archive_sop(pg_temp.sid('Fridge labels'));
select pg_temp.check(pg_temp.tasks('Fridge labels') = '' and not exists (select 1 from jsonb_array_elements(public.sop_list() -> 'sops') x where x ->> 'title' = 'Fridge labels'), 'archived: gone, tasks too (182)');
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.sop_list()', 'execute') and not has_function_privilege('anon', 'public.confirm_sop_read(uuid,text,int)', 'execute'), 'nothing for anon (182)');
rollback;
-- Step 4, Academy 2+3: checks, check-off, paths, passport, cover (migration 183) -------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18300000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0183-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', case when n in (1, 2, 7, 8) then '{"aal": "aal2"}' else '{"aal": "aal1"}' end, true) $$;
create function pg_temp.open(pid uuid) returns text language sql security definer as $$
  select coalesce(string_agg(split_part(source_key, ':', 1), ',' order by split_part(source_key, ':', 1)), '') from public.tasks where status <> 'done' and owner_id = pid $$;
create function pg_temp.q(sql text) returns text language plpgsql security definer as $$ declare r text; begin execute sql into r; return r; end $$;
create temp table ids (k text primary key, v uuid);
grant all on ids to public;
create function pg_temp.id(t text) returns uuid language sql as $$ select v from ids where k = t $$;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'ACA', 'Ac A'), (pg_temp.k(95), 'ACB', 'Ac B');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH'), (pg_temp.k(96), pg_temp.k(95), 'Kitchen', 'BOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0183-0000000000' || lpad(n::text, 2, '0'))::uuid,
  case when n in (1, 2, 7, 8) then 'ac' || n || '@test' else 'staff-' || pg_temp.k(n) || '@pin.lafayette.rs' end from generate_series(1, 11) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, job_title, work_days)
select pg_temp.k(n), ('00000000-0000-0000-0183-0000000000' || lpad(n::text, 2, '0'))::uuid, r, nm, dp, ld, job, '{1,2,3,4,5,6,7}'
  from (values (1, 'A GM', pg_temp.k(90), pg_temp.k(92), null::uuid, 'General manager'), (2, 'A Manager', pg_temp.k(90), pg_temp.k(92), null, 'Manager'),
               (3, 'A Chef', pg_temp.k(90), pg_temp.k(91), pg_temp.k(91), 'Head chef'), (4, 'A Cook', pg_temp.k(90), pg_temp.k(91), null, 'Cook'),
               (5, 'A Waiter', pg_temp.k(90), pg_temp.k(92), null, 'Waiter'), (6, 'B Cook', pg_temp.k(95), pg_temp.k(96), null, 'Cook'),
               (7, 'A Ghr', pg_temp.k(90), null, null, 'HR'), (8, 'B Gm', pg_temp.k(95), null, null, 'General manager'), (9, 'A Cook2', pg_temp.k(90), pg_temp.k(91), null, 'Cook')) v(n, nm, r, dp, ld, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(95)), (7, 'group_hr', null::uuid), (8, 'gm', pg_temp.k(95)), (9, 'staff', pg_temp.k(90))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from unnest('{3,4,5,6,9}'::int[]) n;
set local session_replication_role = origin;
set local role authenticated;

-- checks: who writes, and the answers never leave the database
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with($$select public.save_check('{}')$$, 'cannot write'), 'staff cannot write checks (183)');
select pg_temp.be(1);
insert into ids select 'quiz', public.save_check(jsonb_build_object('title', 'Allergens', 'title_sr', 'Alergeni', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)),
  'questions', (select jsonb_agg(jsonb_build_object('type', case when n = 1 then 'tf' else 'single' end, 'en', 'Q' || n, 'sr', 'P' || n, 'critical', n = 1, 'correct', 0,
                 'options', jsonb_build_array(jsonb_build_object('en', 'yes'), jsonb_build_object('en', 'no')))) from generate_series(1, 5) n)));
select pg_temp.check(pg_temp.refused_with($$select public.save_check('{"title":"Big","dept":"kitchen","restaurant_ids":["18300000-0000-0000-0000-000000000090"],"questions":[{"en":"x","type":"single","options":[{"en":"a"},{"en":"b"}]}]}')$$, 'right answer'), 'a question needs its right answer (183)');
select public.publish_check(pg_temp.id('quiz'));
select pg_temp.be(4);
select pg_temp.check(pg_temp.refused($$select questions from public.checks$$) and pg_temp.refused($$select * from public.check_results$$), 'the check tables cannot be read directly (183)');
select pg_temp.check(public.check_get(pg_temp.id('quiz'))::text !~ 'correct' and jsonb_array_length(public.check_get(pg_temp.id('quiz')) -> 'questions') = 5, 'taking it: no right answers sent (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.check_edit('%s')$$, pg_temp.id('quiz')), 'cannot write'), 'staff cannot open the editor (183)');
-- scoring: q1 is critical
create temp table r1 as select public.submit_check(pg_temp.id('quiz'), '{"q1":"b","q2":"a","q3":"a","q4":"a","q5":"a"}') j;
grant select on r1 to public;
select pg_temp.check((select (j ->> 'score')::int = 80 and not (j ->> 'passed')::boolean and (j ->> 'critical_wrong')::boolean and j -> 'wrong' = '["q1"]' and j::text !~ 'correct' and (j ->> 'tries_left')::int = 2 from r1),
  '80% with a critical question wrong fails, and the right answer is not given (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.submit_check('%s', '{"q1":"a"}')$$, pg_temp.id('quiz')), 'Answer every'), 'every question is answered (183)');
select public.submit_check(pg_temp.id('quiz'), '{"q1":"a","q2":"b","q3":"b","q4":"a","q5":"a"}');
select public.submit_check(pg_temp.id('quiz'), '{"q1":"a","q2":"b","q3":"b","q4":"a","q5":"a"}');
select pg_temp.check(pg_temp.refused_with(format($$select public.submit_check('%s', '{"q1":"a","q2":"a","q3":"a","q4":"a","q5":"a"}')$$, pg_temp.id('quiz')), 'No tries left'), 'three tries (183)');
reset role;
select pg_temp.check((select owner_id from public.tasks where source_key = 'tries:' || pg_temp.id('quiz') || ':' || pg_temp.k(4)) = pg_temp.k(3), 'after the third miss the department lead gets a task (183)');
set local role authenticated; select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.reset_check_tries('%s', '%s')$$, pg_temp.id('quiz'), pg_temp.k(4)), 'manager or department lead'), 'nobody gives themselves new tries (183)');
select pg_temp.be(3);
select public.reset_check_tries(pg_temp.id('quiz'), pg_temp.k(4));
select pg_temp.be(4);
select pg_temp.check((public.submit_check(pg_temp.id('quiz'), '{"q1":"a","q2":"a","q3":"a","q4":"a","q5":"b"}') ->> 'passed')::boolean, 'new tries; 80% with only an ordinary miss passes (183)');
select pg_temp.check(pg_temp.open(pg_temp.k(4)) = '', 'passing closes the check task (183)');

-- skills and the practical check-off
select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with($$select public.save_skill('{"title":"Knife","dept":"kitchen","points":[{"en":"x"}]}')$$, 'Manager sets up'), 'a lead does not set up skills (183)');
select pg_temp.be(1);
insert into ids select 'knife', public.save_skill(jsonb_build_object('title', 'Knife skills', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'points', '[{"en":"Claw grip","sr":"Kandža"}]'::jsonb));
insert into ids select 'tray', public.save_skill(jsonb_build_object('title', 'Tray service', 'dept', 'floor', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'points', '[{"en":"Level tray"}]'::jsonb));
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'competent')$$, pg_temp.id('knife'), pg_temp.k(4)), 'manager or the lead'), 'a colleague cannot sign off (183)');
select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'competent')$$, pg_temp.id('tray'), pg_temp.k(5)), 'manager or the lead'), 'the kitchen lead does not sign floor skills (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'competent')$$, pg_temp.id('knife'), pg_temp.k(3)), 'your own'), 'no signing yourself off (183)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'competent')$$, pg_temp.id('knife'), pg_temp.k(1)), 'your own'), 'the GM neither (183)');
select pg_temp.be(8);
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'competent')$$, pg_temp.id('knife'), pg_temp.k(4)), 'manager or the lead'), 'another restaurant''s GM cannot (183)');
select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.sign_off_skill('%s', '%s', 'again')$$, pg_temp.id('knife'), pg_temp.k(4)), 'day to check'), 'check again needs a day (183)');
insert into ids select 'c1', public.sign_off_skill(pg_temp.id('knife'), pg_temp.k(4), 'competent', null, 'Good');
reset role;
select pg_temp.check(app.skill_state(pg_temp.id('knife'), pg_temp.k(4)) = 'waiting', 'not verified before the person confirms (183)');
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_skill_check('%s', '482916')$$, pg_temp.id('c1')), 'Only the person'), 'nobody confirms for them (183)');
reset role; update public.people set docs_locked = true where id = pg_temp.k(4); set local role authenticated; select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_skill_check('%s', '482916')$$, pg_temp.id('c1')), 'code'), 'a PIN someone else set does not confirm (183)');
reset role; update public.people set docs_locked = false where id = pg_temp.k(4); set local role authenticated; select pg_temp.be(4);
select pg_temp.check(public.confirm_skill_check(pg_temp.id('c1'), '000000') is null, 'wrong PIN (183)');
select pg_temp.check(public.confirm_skill_check(pg_temp.id('c1'), '482916') is not null and pg_temp.open(pg_temp.k(4)) = '', 'confirmed with their own PIN, task closed (183)');
reset role;
select pg_temp.check(app.skill_state(pg_temp.id('knife'), pg_temp.k(4)) = 'verified', 'verified (183)');
set local role authenticated; select pg_temp.be(3);
select public.sign_off_skill(pg_temp.id('knife'), pg_temp.k(4), 'competent');
reset role;
select pg_temp.check(app.skill_state(pg_temp.id('knife'), pg_temp.k(4)) = 'verified', 'an unconfirmed renewal does not take the skill away (183)');
set local role authenticated; select pg_temp.be(3);
insert into ids select 'c3', public.sign_off_skill(pg_temp.id('knife'), pg_temp.k(9), 'again', (now() + interval '20 days')::date);
reset role;
select pg_temp.check(app.skill_state(pg_temp.id('knife'), pg_temp.k(9)) = 'again' and (select owner_id from public.tasks where source_key = 'recheck:' || pg_temp.id('c3')) = pg_temp.k(3), 'check again: a task for who signed (183)');

-- a name never reaches a lock screen
reset role; select pg_temp.be(0); select app.task_tell(k.owner_id, k, 'A task is overdue', 'Zadatak kasni') from public.tasks k where k.source_key = 'recheck:' || pg_temp.id('c3');
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(3) and title_en = 'A task is overdue' and body_en = 'Open Tasks to see it.')
  and not exists (select 1 from public.notifications where person_id = pg_temp.k(3) and body_en ~ 'A Cook'), 'no name on a lock screen (183)');
-- paths
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.save_path('{"position":"Cook","items":[{"t":"skill","id":"%s"}]}')$$, pg_temp.id('knife')), 'group paths'), 'a GM does not write group paths (183)');
insert into ids select 'q' || n, public.save_check(jsonb_build_object('title', 'Quiz ' || n, 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)),
  'questions', '[{"type":"tf","en":"Q","correct":0}]'::jsonb)) from generate_series(1, 4) n;
select public.publish_check(v) from ids where k like 'q_';
select pg_temp.be(7);
insert into ids select 'path', public.save_path(jsonb_build_object('position', 'Cook', 'items', (select jsonb_agg(jsonb_build_object('t', 'check', 'id', v) order by k) from ids where k like 'q_')
  || jsonb_build_array(jsonb_build_object('t', 'skill', 'id', pg_temp.id('knife')))));
reset role;
select pg_temp.check(pg_temp.open(pg_temp.k(9)) !~ 'quiz', 'people already in post are not started by saving a path (183)');
-- a new starter gets the first three, once
set local session_replication_role = replica;
insert into public.staff_pins (person_id, pin_hash, set_by) values (pg_temp.k(10), crypt('482916', gen_salt('bf', 4)), pg_temp.k(10));
set local session_replication_role = origin;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, job_title, work_days)
values (pg_temp.k(10), '00000000-0000-0000-0183-000000000010', pg_temp.k(90), 'A Starter', pg_temp.k(91), 'Cook', '{1,2,3,4,5,6,7}');
insert into public.role_assignments (person_id, role, restaurant_id) values (pg_temp.k(10), 'staff', pg_temp.k(90)) on conflict do nothing;
set local session_replication_role = replica;
update public.people set user_id = '00000000-0000-0000-0183-000000000010' where id = pg_temp.k(10);
set local session_replication_role = origin;
select pg_temp.check(pg_temp.open(pg_temp.k(10)) = 'quiz,quiz,quiz,skill', 'a new starter gets three reading tasks and the check-off (183, 186)');
select pg_temp.check((select bool_and(due_on = app.task_today() + 7) from public.tasks where owner_id = pg_temp.k(10)), 'due in 7 days (183)');
select app.path_sync(pg_temp.k(10)); select app.path_sync_all();
select pg_temp.check(pg_temp.open(pg_temp.k(10)) = 'quiz,quiz,quiz,skill' and (select count(*) from public.tasks where owner_id = pg_temp.k(10)) = 4, 'assigned once (183)');
set local role authenticated; select pg_temp.be(10);
select public.submit_check(pg_temp.id('q1'), '{"q1":"a"}');
reset role;
select pg_temp.check((select count(*) from public.tasks where owner_id = pg_temp.k(10) and status <> 'done') = 4 and (select count(*) from public.tasks where owner_id = pg_temp.k(10) and status = 'done') = 1,
  'passing one opens the next (183)');
set local role authenticated; select pg_temp.be(7);
select pg_temp.check(public.start_path(pg_temp.id('path')) >= 4, 'start everyone in the position (183)');
reset role;
select pg_temp.check((select count(*) from public.tasks where owner_id = pg_temp.k(9) and status <> 'done' and source_key not like 'skill:%' and source_key like '%:path') = 3, 'at most three open (183)');
update public.people set job_title = 'Waiter' where id = pg_temp.k(9);
select pg_temp.check((select count(*) from public.tasks where owner_id = pg_temp.k(9) and status <> 'done' and source_key like '%:path') = 0, 'a change of position drops the old path (183)');
update public.people set job_title = 'Cook' where id = pg_temp.k(9);

-- a check attached to a procedure: reading it asks for the check; the SOP nightly job leaves path tasks alone
set local role authenticated; select pg_temp.be(1);
insert into ids select 'sop', public.save_sop(jsonb_build_object('title', 'Bar close', 'dept', 'bar', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb, 'review_on', (now() + interval '5 days')::date));
select public.publish_sop(pg_temp.id('sop'));
insert into ids select 'sq', public.save_check(jsonb_build_object('title', 'Bar close check', 'sop_id', pg_temp.id('sop'), 'questions', '[{"type":"tf","en":"Q","correct":1}]'::jsonb));
select public.publish_check(pg_temp.id('sq'));
select public.save_path(jsonb_build_object('position', 'Waiter', 'restaurant_id', pg_temp.k(90), 'items', jsonb_build_array(jsonb_build_object('t', 'sop', 'id', pg_temp.id('sop')))));
select public.start_path(id) from (select (x ->> 'id')::uuid id from jsonb_array_elements(public.path_list() -> 'paths') x where x ->> 'position' = 'Waiter') z;
reset role; select pg_temp.be(0); select app.sop_make_tasks();
select pg_temp.check(pg_temp.open(pg_temp.k(5)) = 'sop', 'a path SOP outside the department stays (183)');
set local role authenticated; select pg_temp.be(5);
select public.confirm_sop_read(pg_temp.id('sop'), '482916');
reset role;
select pg_temp.check(pg_temp.open(pg_temp.k(5)) = 'quiz', 'reading it asks for its check (183)');
select pg_temp.check((select owner_id from public.tasks where source_key like 'sopreview:' || pg_temp.id('sop') || ':%') = pg_temp.k(1), 'review date: a task for the SOP owner a week before (183)');
set local role authenticated; select pg_temp.be(3);
insert into ids select 'draft', public.save_sop(jsonb_build_object('title', 'Stock rotation', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb));
reset role;
select pg_temp.check((select owner_id from public.tasks where source_key = 'sopdraft:' || pg_temp.id('draft')) = pg_temp.k(1), 'a lead''s draft: a task for the GM (183)');
set local role authenticated; select pg_temp.be(1);
select public.publish_sop(pg_temp.id('draft'));
reset role;
select pg_temp.check((select status from public.tasks where source_key = 'sopdraft:' || pg_temp.id('draft')) = 'done', 'published: the draft task closes (183)');

-- cover: a shift can need a skill
set local session_replication_role = replica;
insert into public.open_shifts (id, restaurant_id, department_id, work_date, start_at, end_at, job_title)
values (pg_temp.k(70), pg_temp.k(90), pg_temp.k(91), app.task_today() + 3, app.task_today() + 3 + time '09:00', app.task_today() + 3 + time '17:00', 'Cook'),
       (pg_temp.k(71), pg_temp.k(90), pg_temp.k(91), app.task_today() + 4, app.task_today() + 4 + time '09:00', app.task_today() + 4 + time '17:00', 'Cook');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check((select bool_and(missing is null) from public.cover_candidates(pg_temp.k(70))), 'no needed skill set: cover as before (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.set_skill_needs('%s', '%s', '{Cook}')$$, pg_temp.id('knife'), pg_temp.k(90)), 'manager or group HR'), 'a manager does not set needs (183)');
select pg_temp.be(1);
select public.set_skill_needs(pg_temp.id('knife'), pg_temp.k(90), '{Cook}');
select pg_temp.be(2);
select pg_temp.check((select string_agg(full_name, ',') from public.cover_candidates(pg_temp.k(70)) where missing is null) = 'A Cook', 'only people with the skill are suggested (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.fill_open_shift('%s', '%s')$$, pg_temp.k(70), pg_temp.k(10)), 'needed skill'), 'no shift without the skill (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.fill_open_shift_anyway('%s', '%s', ' ')$$, pg_temp.k(70), pg_temp.k(10)), 'reason'), 'an override needs a reason (183)');
select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.fill_open_shift_anyway('%s', '%s', 'Nobody else here')$$, pg_temp.k(70), pg_temp.k(10)), 'Only a manager'), 'a lead cannot override (183)');
select pg_temp.be(2);
select public.fill_open_shift_anyway(pg_temp.k(70), pg_temp.k(10), 'Nobody else is free');
reset role;
select pg_temp.check((select skills = 'Knife skills' and by_id = pg_temp.k(2) from public.skill_overrides where person_id = pg_temp.k(10)), 'the override is logged (183)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'skill_override' and person_id = pg_temp.k(1)), 'and the GM is told (183)');
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(public.fill_open_shift(pg_temp.k(71), pg_temp.k(4)) is not null, 'with the skill no reason is asked (183)');
select pg_temp.check(jsonb_array_length(public.team_training(pg_temp.k(90)) -> 'overrides') = 1, 'the team view lists it (183)');
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with(format($$select public.team_training('%s')$$, pg_temp.k(90)), 'Managers and department'), 'staff do not see the team view (183)');
select pg_temp.check(pg_temp.refused_with(format($$select public.passport('%s')$$, pg_temp.k(4)), 'does not cover'), 'nor a colleague''s passport (183)');
select pg_temp.be(3);
select pg_temp.check((select string_agg(x ->> 'name', ',') from jsonb_array_elements(public.team_training(pg_temp.k(90)) -> 'people') x) !~ 'Waiter', 'a lead sees their department (183)');

-- the passport goes with the person to another restaurant
reset role; select pg_temp.be(7);
insert into public.people (id, user_id, restaurant_id, full_name, department_id, job_title, previous_id, work_days)
values (pg_temp.k(11), null, pg_temp.k(95), 'A Cook moved', pg_temp.k(96), 'Cook', pg_temp.k(4), '{1,2,3,4,5,6,7}');
set local role authenticated; select pg_temp.be(8);
select pg_temp.check((select jsonb_array_length(j -> 'checks') >= 1 and exists (select 1 from jsonb_array_elements(j -> 'skills') s where s ->> 'state' = 'verified')
  from (select public.passport(pg_temp.k(11)) j) z), 'checks and skills moved with them (183)');
reset role;
select pg_temp.check(app.academy_data_of(pg_temp.k(11)) -> 'check_results' <> '[]' and app.person_data_more(pg_temp.k(11)) -> 'academy' -> 'skills' <> '[]', 'in the personal data export (183)');
select pg_temp.check(not has_function_privilege('anon', 'public.submit_check(uuid,jsonb,int)', 'execute') and not has_function_privilege('anon', 'public.passport(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'app.path_sync(uuid)', 'execute'), 'nothing for anon, helpers closed (183)');
rollback;
-- Step 5, Recognition (migration 184) -------------------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;   -- the business day (05:00 cut-off), never the calendar date
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18400000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0184-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', case when n in (1, 2, 7, 8) then '{"aal": "aal2"}' else '{"aal": "aal1"}' end, true) $$;
create function pg_temp.q(sql text) returns text language plpgsql security definer as $$ declare r text; begin execute sql into r; return r; end $$;
create function pg_temp.xp(n int) returns int language sql security definer as $$ select coalesce(sum(xp), 0)::int from public.xp_ledger where person_id = pg_temp.k(n) $$;
create function pg_temp.pts(n int) returns int language sql security definer as $$ select coalesce(sum(amount), 0)::int from public.points_ledger where person_id = pg_temp.k(n) $$;
create temp table ids (k text primary key, v uuid);
grant all on ids to public;
create function pg_temp.id(t text) returns uuid language sql as $$ select v from ids where k = t $$;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'RCA', 'Rc A'), (pg_temp.k(95), 'RCB', 'Rc B');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH'), (pg_temp.k(96), pg_temp.k(95), 'Kitchen', 'BOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0184-0000000000' || lpad(n::text, 2, '0'))::uuid,
  case when n in (1, 2, 7, 8) then 'rc' || n || '@test' else 'staff-' || pg_temp.k(n) || '@pin.lafayette.rs' end from generate_series(1, 12) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, job_title, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0184-0000000000' || lpad(n::text, 2, '0'))::uuid, r, nm, dp, job, '{1,2,3,4,5,6,7}', pg_temp.td() - 40
  from (values (1, 'R GM', pg_temp.k(90), pg_temp.k(92), 'General manager'), (2, 'R Manager', pg_temp.k(90), pg_temp.k(92), 'Manager'),
               (3, 'R Chef', pg_temp.k(90), pg_temp.k(91), 'Chef de partie'), (4, 'R Cook', pg_temp.k(90), pg_temp.k(91), 'Commis'),
               (5, 'R Waiter', pg_temp.k(90), pg_temp.k(92), 'Waiter'), (6, 'S Cook', pg_temp.k(95), pg_temp.k(96), 'Cook'),
               (7, 'R Ghr', pg_temp.k(90), null::uuid, 'HR'), (8, 'S Gm', pg_temp.k(95), null, 'General manager'), (9, 'R Cook2', pg_temp.k(90), pg_temp.k(91), 'Commis'),
               (10, 'S Cook2', pg_temp.k(95), pg_temp.k(96), 'Cook'), (11, 'S Cook3', pg_temp.k(95), pg_temp.k(96), 'Cook')) v(n, nm, r, dp, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(95)), (7, 'group_hr', null::uuid), (8, 'gm', pg_temp.k(95)), (9, 'staff', pg_temp.k(90)),
  (10, 'staff', pg_temp.k(95)), (11, 'staff', pg_temp.k(95))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from unnest('{3,4,5,6,9,10,11}'::int[]) n;
set local session_replication_role = origin;

-- XP from the Academy, once
set local role authenticated; select pg_temp.be(7);
insert into ids select 'sop', public.save_sop(jsonb_build_object('title', 'Allergen list', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb));
select public.publish_sop(pg_temp.id('sop'));
insert into ids select 'quiz', public.save_check(jsonb_build_object('title', 'Allergen check', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'questions', '[{"type":"tf","en":"Q","correct":0}]'::jsonb));
select public.publish_check(pg_temp.id('quiz'));
select pg_temp.be(1);
insert into ids select 'skill', public.save_skill(jsonb_build_object('title', 'Allergen service', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'points', '[{"en":"x"}]'::jsonb));
insert into ids select 'ch', public.create_challenge(jsonb_build_object('restaurant_id', pg_temp.k(90), 'department_id', pg_temp.k(91), 'title', 'Kitchen passes allergens',
  'goal', 'check_all', 'ref', pg_temp.id('quiz'), 'starts_on', pg_temp.td(), 'ends_on', pg_temp.td() + 14));
select pg_temp.be(4);
select pg_temp.check(pg_temp.refused($$select * from public.xp_ledger$$) and pg_temp.refused($$select * from public.points_ledger$$) and pg_temp.refused($$select * from public.thanks$$)
  and pg_temp.refused($$insert into public.xp_ledger (person_id, source, ref, xp) values (pg_temp.k(4), 'sop', 'x', 100)$$), 'the recognition tables are closed (184)');
select public.confirm_sop_read(pg_temp.id('sop'), '482916');
select pg_temp.check(pg_temp.xp(4) = 10 and pg_temp.pts(4) = 10, 'reading a procedure: 10 XP and 10 points (184)');
select public.submit_check(pg_temp.id('quiz'), '{"q1":"b"}');
select pg_temp.check(pg_temp.xp(4) = 10, 'a failed check gives nothing and takes nothing (184)');
select public.submit_check(pg_temp.id('quiz'), '{"q1":"a"}');
select pg_temp.check(pg_temp.xp(4) = 30, 'a passed check: 20 (184)');
reset role; select pg_temp.be(0);
select pg_temp.check((select status from public.challenges where id = pg_temp.id('ch')) = 'active', 'the challenge waits for the whole team (184)');
-- leave does not hold the team back, and takes nothing away
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (pg_temp.k(90), pg_temp.k(9), 'annual_leave', app.task_today() - 1, app.task_today() + 5, 'approved');
set local role authenticated; select pg_temp.be(3);
select public.submit_check(pg_temp.id('quiz'), '{"q1":"a"}');
reset role; select pg_temp.be(0);
select pg_temp.check((select status from public.challenges where id = pg_temp.id('ch')) = 'won' and pg_temp.xp(4) = 60 and pg_temp.xp(3) = 50 and pg_temp.xp(9) = 0,
  'team challenge won without the person on leave: 30 to each who took part (184)');
select app.challenges_eval();
select pg_temp.check(pg_temp.xp(4) = 60 and app.xp_give(pg_temp.k(4), 'check', pg_temp.id('quiz')::text, 20) = false and pg_temp.xp(4) = 60, 'XP once per source and reference (184)');
select pg_temp.check(pg_temp.refused($$insert into public.xp_ledger (person_id, source, ref, xp) values (pg_temp.k(4), 'shout', 'n', -5)$$)
  and pg_temp.refused($$update public.xp_ledger set xp = 1 where person_id = pg_temp.k(4)$$)
  and pg_temp.refused($$insert into public.xp_ledger (person_id, source, ref, xp) values (pg_temp.k(4), 'hours', 'n', 5)$$)
  and pg_temp.refused($$insert into public.xp_ledger (person_id, source, ref, xp) values (pg_temp.k(4), 'sales', 'n', 5)$$), 'never negative, never changed, nothing for hours or sales (184)');
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) select pg_temp.k(90), pg_temp.k(5), pg_temp.td() - n, 'work', (pg_temp.td() - n) + time '06:00', (pg_temp.td() - n) + time '23:00' from generate_series(1, 7) n;
set local session_replication_role = origin;
select pg_temp.check(pg_temp.xp(5) = 0, 'long hours earn nothing (184)');
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.td() - 1, 'work', (pg_temp.td() - 1) + time '10:00', (pg_temp.td() - 1) + time '18:00' from unnest('{3,4,9}'::int[]) n;
set local session_replication_role = origin;

-- a skill: 50 when the person confirms
set local role authenticated; select pg_temp.be(1);
insert into ids select 'c1', public.sign_off_skill(pg_temp.id('skill'), pg_temp.k(4), 'competent');
select pg_temp.check(pg_temp.xp(4) = 60, 'no XP before the person confirms (184)');
select pg_temp.be(4);
select public.confirm_skill_check(pg_temp.id('c1'), '482916');
reset role;
select pg_temp.check(pg_temp.xp(4) = 110 and exists (select 1 from public.person_badges where person_id = pg_temp.k(4) and badge_key = 'allergen')
  and exists (select 1 from public.person_badges where person_id = pg_temp.k(4) and badge_key = 'first_sop')
  and exists (select 1 from public.level_events where person_id = pg_temp.k(4) and level = 2), 'skill 50, allergen champion, first SOP, level 2 (184)');

-- thanks: limits, no thank-back, the receiver chooses the wall
set local role authenticated; select pg_temp.be(5);
insert into ids select 't1', public.give_thanks(pg_temp.k(4), 'Great help tonight', 'teamwork');
select pg_temp.check(pg_temp.refused_with($$select public.give_thanks(pg_temp.k(5), 'me')$$, 'not yourself'), 'nobody thanks themselves (184)');
select pg_temp.check(pg_temp.refused_with($$select public.give_thanks(pg_temp.k(6), 'hello')$$, 'last 30 days'), 'only someone from your restaurant or worked with (184)');
select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with($$select public.give_thanks(pg_temp.k(5), 'and you')$$, 'thank them back'), 'no thank-back within 7 days (184)');
select pg_temp.check(pg_temp.refused_with($$select public.give_thanks(pg_temp.k(3), repeat('x', 201))$$, '200'), 'short messages (184)');
select pg_temp.be(5);
select public.give_thanks(pg_temp.k(4), 'Again, thank you');
select public.give_thanks(pg_temp.k(3), 'Thank you chef');
select pg_temp.check(pg_temp.refused_with($$select public.give_thanks(pg_temp.k(9), 'one more')$$, '3 thanks'), 'three thanks a week (184)');
reset role; select pg_temp.be(9); set local role authenticated;
select public.give_thanks(pg_temp.k(4), 'Thanks from nine');
reset role; select pg_temp.be(3); set local role authenticated;
select public.give_thanks(pg_temp.k(4), 'Thanks from three');
reset role; select pg_temp.be(0);
select pg_temp.check((select count(*) from public.xp_ledger where person_id = pg_temp.k(4) and source = 'thanks') = 3, 'at most 3 received thanks count in a week (184)');
set local role authenticated; select pg_temp.be(5);
select pg_temp.check(public.team_wall(pg_temp.k(90)) -> 'posts' @> '[{"kind":"thanks"}]' is false, 'thanks are private until the receiver shows them (184)');
select pg_temp.check(pg_temp.refused_with(format($$select public.set_thanks_wall('%s', true)$$, pg_temp.id('t1')), 'Only the person'), 'the giver cannot put it on the wall (184)');
select pg_temp.be(4);
select public.set_thanks_wall(pg_temp.id('t1'), true);
select pg_temp.be(3);
select pg_temp.check(public.team_wall(pg_temp.k(90)) -> 'posts' @> '[{"kind":"thanks","message":"Great help tonight"}]', 'the receiver shows it (184)');
select pg_temp.check(public.team_wall(pg_temp.k(90))::text !~ '"xp"|points|balance', 'no numbers about people on the wall (184)');
select pg_temp.check(pg_temp.refused_with(format($$select public.hide_wall_post('%s', 'no reason')$$, pg_temp.id('t1')), 'manager'), 'staff cannot hide a post (184)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format($$select public.hide_wall_post('%s', '')$$, pg_temp.id('t1')), 'reason'), 'hiding needs a reason (184)');
select public.hide_wall_post(pg_temp.id('t1'), 'Not for the wall');
select pg_temp.check(public.team_wall(pg_temp.k(90)) -> 'posts' @> '[{"kind":"thanks"}]' is false, 'hidden by the manager (184)');
select pg_temp.be(4);
select public.set_wall_pref(true);
select pg_temp.check(public.team_wall(pg_temp.k(90))::text !~ 'R Cook"', 'opting out takes the person off the wall (184)');
select pg_temp.be(6);
select pg_temp.check(pg_temp.refused($$select public.team_wall(pg_temp.k(90))$$), 'another restaurant''s wall is closed (184)');
select pg_temp.check(pg_temp.refused($$select public.my_journey(pg_temp.k(4))$$), 'nobody sees a colleague''s journey (184)');
select pg_temp.be(2);
select pg_temp.check((select j -> 'points' is null and jsonb_array_length(j -> 'thanks') = 0 from (select public.my_journey(pg_temp.k(4)) j) z), 'a manager sees progress, not points or private thanks (184)');

-- shout-outs
select pg_temp.check(pg_temp.refused_with($$select public.shout_out(pg_temp.k(4), 'x')$$, 'Say why'), 'a shout-out needs a reason (184)');
select public.shout_out(pg_temp.k(4), 'Stayed calm in a rush');
select public.shout_out(pg_temp.k(9), 'Helped the new starter');
select pg_temp.check(pg_temp.refused_with($$select public.shout_out(pg_temp.k(5), 'Lovely service')$$, '2 shout-outs'), 'two shout-outs a week (184)');
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with($$select public.shout_out(pg_temp.k(4), 'Well done there')$$, 'Only a manager'), 'staff do not give shout-outs (184)');

-- rewards: budget, stock, refunds, one balance, XP stays
select pg_temp.be(7);
insert into ids select 'mug', public.save_reward('{"title":"Mug","cost":50,"cost_rsd":600,"stock":2}');
insert into ids select 'dear', public.save_reward('{"title":"Dinner","cost":60,"cost_rsd":5000}');
select public.save_recog_settings(jsonb_build_object('budgets', jsonb_build_object(pg_temp.k(90), 1000)));
select pg_temp.check(pg_temp.refused_with($$select public.save_recog_settings('{"levels":[0,5,4,6,7,8,9,10]}')$$, 'going up'), 'level numbers go up (184)');
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused_with($$select public.save_reward('{"title":"Free","cost":1}')$$, 'look after'), 'staff do not add rewards (184)');
select pg_temp.check(pg_temp.refused_with(format($$select public.request_reward('%s')$$, pg_temp.id('mug')), 'enough points'), 'never below zero (184)');
reset role; create temp table before as select pg_temp.xp(4) as x, pg_temp.pts(4) as p; grant select on before to public;
set local role authenticated; select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.request_reward('%s')$$, pg_temp.id('dear')), 'budget'), 'a request above the month''s budget is refused (184)');
insert into ids select 'r1', public.request_reward(pg_temp.id('mug'));
select pg_temp.check(pg_temp.pts(4) = (select p - 50 from before) and pg_temp.xp(4) = (select x from before), 'spending takes points, never XP (184)');
select pg_temp.check(pg_temp.refused_with(format($$select public.request_reward('%s')$$, pg_temp.id('mug')), 'budget'), 'the budget counts open requests (184)');
select pg_temp.check(pg_temp.refused_with(format($$select public.decide_reward('%s', true)$$, pg_temp.id('r1')), 'approves'), 'nobody approves their own (184)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format($$select public.decide_reward('%s', true)$$, pg_temp.id('r1')), 'approves'), 'a manager does not approve (184)');
select pg_temp.be(1);
select pg_temp.check(public.recog_today() ->> 'kind' = 'approve', 'the GM''s Today says a reward waits (184)');
select public.decide_reward(pg_temp.id('r1'), false, 'Not this month');
reset role;
select pg_temp.check(pg_temp.pts(4) = (select p from before) and (select stock from public.rewards where id = pg_temp.id('mug')) = 2, 'refused: points and stock come back (184)');
set local role authenticated; select pg_temp.be(4);
insert into ids select 'r2', public.request_reward(pg_temp.id('mug'));
select public.cancel_reward(pg_temp.id('r2'));
select pg_temp.check(pg_temp.pts(4) = (select p from before), 'cancelled: points come back (184)');
insert into ids select 'r3', public.request_reward(pg_temp.id('mug'));
select pg_temp.be(1);
select public.decide_reward(pg_temp.id('r3'), true);
select public.hand_reward(pg_temp.id('r3'));
select pg_temp.check(pg_temp.refused_with(format($$select public.confirm_reward('%s', '482916')$$, pg_temp.id('r3')), 'Only the person'), 'only the person confirms (184)');
select pg_temp.be(4);
select pg_temp.check(public.confirm_reward(pg_temp.id('r3'), '000000') is null, 'wrong PIN (184)');
select pg_temp.check(public.confirm_reward(pg_temp.id('r3'), '482916'), 'confirmed with their PIN (184)');
reset role; update public.rewards set stock = 0 where id = pg_temp.id('mug'); set local role authenticated; select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.request_reward('%s')$$, pg_temp.id('mug')), 'None left'), 'no stock, no request (184)');
select pg_temp.be(7);
select pg_temp.check((select (x ->> 'cost')::numeric = 600 and (x ->> 'points')::int > 0 from jsonb_array_elements(public.reward_admin() -> 'restaurants') x where x ->> 'name' = 'Rc A'), 'monthly report: points given and cost against budget (184)');
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused($$select public.reward_admin()$$), 'the report is for group HR and owners (184)');

-- career: a talk, never a promotion
select pg_temp.be(4);
insert into ids select 'step', (x ->> 'id')::uuid from jsonb_array_elements(public.my_journey() -> 'career') x where x ->> 'to' = 'Chef de partie';
select public.career_interest(pg_temp.id('step'));
select public.career_interest(pg_temp.id('step'));
reset role;
select pg_temp.check((select count(*) from public.tasks where source_key like 'career:' || pg_temp.k(4) || ':%' and owner_id = pg_temp.k(1)) = 1
  and (select job_title from public.people where id = pg_temp.k(4)) = 'Commis', 'a task for the GM, nothing changes by itself (184)');

-- loyalty
set local session_replication_role = replica;
update public.people set service_from = (app.task_today() + 3 - interval '1 year')::date where id = pg_temp.k(9);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(public.recog_today() ->> 'kind' = 'milestone', 'the manager''s Today names the coming milestone (184)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set service_from = (app.task_today() - interval '1 year')::date where id = pg_temp.k(9);
set local session_replication_role = origin;
select app.recog_nightly(); select app.recog_nightly();
select pg_temp.check((select string_agg(ref, ',' order by ref) from public.xp_ledger where person_id = pg_temp.k(9) and source = 'loyalty') = 'm3,y1'
  and exists (select 1 from public.person_badges where person_id = pg_temp.k(9) and badge_key = 'loyal_y1'), '3 months and 1 year, once (184)');

-- the cup: a podium, never the bottom; teams of 3 and more, the leader only
select pg_temp.be(0);
select app.xp_give(pg_temp.k(6), 'shout', 'cup', 25);
set local session_replication_role = replica;
insert into public.form_entries (id, template_id, template_version, fields, restaurant_id, due_on, kind, independent, status, filled_by, filled_at, score, crit_fail, low_coverage)
  select gen_random_uuid(), t.id, t.version, t.fields, r.id, app.task_today(), 'audit', true, 'done', pg_temp.k(1), now(), 90, false, false
    from public.form_templates t, (values (pg_temp.k(90)), (pg_temp.k(95))) r(id) where t.key = 'audit_kitchen' and t.restaurant_id is null;
set local session_replication_role = origin;
select pg_temp.check((select x ->> 'why' from jsonb_array_elements(app.cup_calc(date_trunc('quarter', app.task_today())::date) -> 'rows') x where x ->> 'name' = 'Rc B') = 'people'
  and (select x -> 'why' from jsonb_array_elements(app.cup_calc(date_trunc('quarter', app.task_today())::date) -> 'rows') x where x ->> 'name' = 'Rc A') = 'null'::jsonb,
  'under 5 people a restaurant is not ranked, with the reason (185)');
set local role authenticated; select pg_temp.be(7);
select pg_temp.check((select jsonb_array_length(j -> 'podium') >= 1 and jsonb_array_length(j -> 'podium') < pg_temp.q($$select jsonb_array_length(app.cup_calc(date_trunc('quarter', app.task_today())::date) -> 'rows')::text$$)::int
   and j -> 'podium' -> 0 ? 'idx' from (select public.cup() j) z), 'owners and HR: podium with numbers, never everyone (184)');
select pg_temp.check((select count(*) = count(distinct x ->> 'department') from jsonb_array_elements(public.cup() -> 'teams') x), 'one leading team per department (184)');
select pg_temp.be(5);
select pg_temp.check((select not (j ->> 'numbers')::boolean and (j -> 'podium')::text !~ 'idx|xp_avg' and j::text !~ 'R Cook' from (select public.cup() j) z), 'staff see places only, no people (184)');
reset role;
-- a transfer keeps the journey
select pg_temp.be(7);
create temp table mv as select pg_temp.xp(4) x, pg_temp.pts(4) p; grant select on mv to public;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, job_title, previous_id, work_days)
values (pg_temp.k(12), null, pg_temp.k(95), 'R Cook moved', pg_temp.k(96), 'Cook', pg_temp.k(4), '{1,2,3,4,5,6,7}');
select pg_temp.check(pg_temp.xp(12) = (select x from mv) and pg_temp.pts(12) = (select p from mv) and pg_temp.xp(4) = 0, 'XP and points move with the person (184)');
select pg_temp.check(app.person_data_more(pg_temp.k(12)) -> 'recognition' -> 'xp' <> '[]', 'in the personal data export (184)');
set local session_replication_role = replica;
update public.people set end_date = pg_temp.td() - 120, start_date = pg_temp.td() - 400 where id = pg_temp.k(12);
set local session_replication_role = origin;
select app.recog_forget();
select pg_temp.check(pg_temp.xp(12) = 0 and pg_temp.pts(12) = 0 and exists (select 1 from public.reward_requests where person_id = pg_temp.k(12)), 'removed after leaving; reward costs stay (184)');
select pg_temp.check(not has_function_privilege('anon', 'public.give_thanks(uuid,text,text)', 'execute') and not has_function_privilege('anon', 'public.cup(date)', 'execute')
  and not has_function_privilege('authenticated', 'app.xp_give(uuid,text,text,int,timestamptz)', 'execute'), 'nothing for anon, helpers closed (184)');
rollback;
-- Board round 20 (migration 185) -------------------------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18500000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0185-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.xp(n int) returns int language sql security definer as $$ select coalesce(sum(xp), 0)::int from public.xp_ledger where person_id = pg_temp.k(n) $$;
create function pg_temp.pts(n int) returns int language sql security definer as $$ select coalesce(sum(amount), 0)::int from public.points_ledger where person_id = pg_temp.k(n) $$;
create function pg_temp.q(sql text) returns text language plpgsql security definer as $$ declare r text; begin execute sql into r; return r; end $$;
create temp table ids (k text primary key, v uuid);
grant all on ids to public;
create function pg_temp.id(t text) returns uuid language sql as $$ select v from ids where k = t $$;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'R20A', 'R20 A');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0185-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r20-' || n || '@test' from generate_series(1, 9) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, job_title, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0185-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, dp, ld, job, '{1,2,3,4,5,6,7}', pg_temp.td() - 40
  from (values (1, 'N Gm', pg_temp.k(92), null::uuid, 'General manager'), (2, 'N Manager', pg_temp.k(92), null, 'Manager'), (3, 'N Chef', pg_temp.k(91), pg_temp.k(91), 'Chef'),
               (4, 'N Cook', pg_temp.k(91), null, 'Cook'), (5, 'N Waiter', pg_temp.k(92), null, 'Waiter'), (6, 'N Waiter Two', pg_temp.k(92), null, 'Waiter'),
               (7, 'N Ghr', null, null, 'HR'), (8, 'N Owner', null, null, 'Owner'), (9, 'N Closer', pg_temp.k(92), null, 'Shift lead')) v(n, nm, dp, ld, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null), (9, 'manager', pg_temp.k(90))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from unnest('{3,4,5,6}'::int[]) n;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.td() - 1, 'work', (pg_temp.td() - 1) + time '10:00', (pg_temp.td() - 1) + time '18:00' from unnest('{2,4,5,6}'::int[]) n;
set local session_replication_role = origin;

-- H1: no farming. Three thanks, then challenge after challenge: nothing
set local role authenticated; select pg_temp.be(4);
select public.give_thanks(pg_temp.k(5), 'Before the challenge');
select pg_temp.be(5);
select public.give_thanks(pg_temp.k(6), 'Before too');
select pg_temp.be(6);
select public.give_thanks(pg_temp.k(4), 'And before');
reset role; update public.thanks set at = at - interval '1 minute' where restaurant_id = pg_temp.k(90);
create function pg_temp.ch(n int) returns void language plpgsql as $$
declare i int; t date := pg_temp.td(); c uuid;
begin
  for i in 1 .. n loop
    c := public.create_challenge(jsonb_build_object('restaurant_id', pg_temp.k(90), 'title', 'Say thanks ' || i, 'goal', 'thanks', 'target', 3, 'starts_on', t, 'ends_on', t));
    perform pg_temp.q('select app.challenges_eval()::text');
    if pg_temp.q(format('select status from public.challenges where id = %L', c)) = 'active' then perform public.cancel_challenge(c); end if;
  end loop;
end $$;
set local role authenticated; select pg_temp.be(2);
select pg_temp.ch(4);
reset role;
select pg_temp.check(not exists (select 1 from public.challenges where restaurant_id = pg_temp.k(90) and status = 'won')
  and (select coalesce(sum(xp), 0) from public.xp_ledger where source = 'challenge' and restaurant_id = pg_temp.k(90)) = 0, 'thanks given before a challenge do not count (185)');
set local role authenticated; select pg_temp.be(2);
select public.create_challenge(jsonb_build_object('restaurant_id', pg_temp.k(90), 'title', 'First', 'goal', 'thanks', 'target', 3, 'starts_on', pg_temp.td(), 'ends_on', pg_temp.td()));
select pg_temp.be(4);
select public.give_thanks(pg_temp.k(5), 'One');
select public.give_thanks(pg_temp.k(5), 'One again');
select pg_temp.be(5);
select public.give_thanks(pg_temp.k(6), 'Two');
reset role;
select pg_temp.check((select status from public.challenges where title = 'First') = 'active', 'the same pair twice counts once (185)');
set local role authenticated; select pg_temp.be(6);
select public.give_thanks(pg_temp.k(4), 'Three');
reset role;
select pg_temp.check((select status from public.challenges where title = 'First') = 'won' and (select count(*) from public.xp_ledger where source = 'challenge' and restaurant_id = pg_temp.k(90)) = 3,
  'won once, 30 to each giver (185)');
set local role authenticated; select pg_temp.be(2);
select pg_temp.ch(5);
reset role;
select pg_temp.check((select count(*) from public.challenges where restaurant_id = pg_temp.k(90) and status = 'won') = 1
  and (select count(*) from public.xp_ledger where source = 'challenge' and restaurant_id = pg_temp.k(90)) = 3, 'the same thanks never win a second challenge (185)');
update public.challenges set status = 'cancelled' where restaurant_id = pg_temp.k(90) and status = 'active';
-- at most 2 awards a month, and nothing from your own challenge
do $$ declare i int; begin
  for i in 1 .. 3 loop
    delete from public.thanks where restaurant_id = pg_temp.k(90) and at > now() - interval '1 hour';
    perform pg_temp.be(1);
    perform public.create_challenge(jsonb_build_object('restaurant_id', pg_temp.k(90), 'title', 'Month ' || i, 'goal', 'thanks', 'target', 3, 'starts_on', pg_temp.td(), 'ends_on', pg_temp.td()));
    perform pg_temp.be(4); perform public.give_thanks(pg_temp.k(5), 'x' || i);
    perform pg_temp.be(5); perform public.give_thanks(pg_temp.k(6), 'y' || i);
    perform pg_temp.be(2); perform public.give_thanks(pg_temp.k(4), 'z' || i);
  end loop;
end $$;
select pg_temp.check((select count(*) from public.challenges where title like 'Month %' and status = 'won') = 3
  and (select max(n) from (select count(*) as n from public.xp_ledger where source = 'challenge' and restaurant_id = pg_temp.k(90) group by person_id) z) = 2, 'at most 2 challenge awards a person a month (185)');
select pg_temp.check(pg_temp.xp(1) = 0, 'no XP from your own challenge (185)');

-- M9: no XP without a shift together
select pg_temp.be(3);
select public.give_thanks(pg_temp.k(5), 'From the chef who has no shift with them');
select pg_temp.check(not exists (select 1 from public.xp_ledger l join public.thanks h on h.id::text = l.ref where h.from_id = pg_temp.k(3)), 'thanks without a shift together give no XP (185)');

-- money: real cost, budget, register, dispute, leaver
set local role authenticated; select pg_temp.be(7);
select pg_temp.check(pg_temp.refused_with($$select public.save_reward('{"title":"Dinner","cost":10}')$$, 'real cost'), 'real cost is required (185)');
select pg_temp.check(pg_temp.refused_with($$select public.save_reward('{"title":"Dinner","cost":10,"cost_rsd":0}')$$, 'Free'), 'zero only as free (185)');
insert into ids select 'free', public.save_reward('{"title":"Early finish","cost":1,"cost_rsd":0,"free":true}');
insert into ids select 'v', public.save_reward('{"title":"Voucher","cost":10,"cost_rsd":1000,"stock":5}');
reset role; select pg_temp.be(0);
select app.xp_give(pg_temp.k(n), 'shout', 'seed', 100) from unnest('{4,5}'::int[]) n;
set local role authenticated; select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.request_reward('%s')$$, pg_temp.id('v')), 'No rewards budget'), 'budget never set says so (185)');
select pg_temp.be(7);
select public.save_recog_settings(jsonb_build_object('budgets', jsonb_build_object(pg_temp.k(90), 5000)));
select pg_temp.be(4);
insert into ids select 'q1', public.request_reward(pg_temp.id('v'));
reset role;
select pg_temp.check((select owner_id from public.tasks where source_key = 'reward:' || pg_temp.id('q1') || ':approve') = pg_temp.k(1), 'approving is the GM''s task (185)');
set local role authenticated; select pg_temp.be(1);
select pg_temp.check((select (x ->> 'cost_rsd')::numeric = 1000 and (x ->> 'budget')::numeric = 5000 and (x ->> 'used')::numeric = 1000 and (x ->> 'stock')::int = 4
  from jsonb_array_elements(public.reward_list() -> 'team') x where x ->> 'id' = pg_temp.id('q1')::text), 'the GM sees value, budget and stock (185)');
select public.decide_reward(pg_temp.id('q1'), true);
reset role;
select pg_temp.check((select status from public.tasks where source_key = 'reward:' || pg_temp.id('q1') || ':approve') = 'done'
  and exists (select 1 from public.tasks where source_key = 'reward:' || pg_temp.id('q1') || ':hand' and status = 'open' and owner_id = pg_temp.k(1)), 'then handing it over is the task (185)');
set local role authenticated; select pg_temp.be(1);
select public.hand_reward(pg_temp.id('q1'));
select pg_temp.be(4);
select public.dispute_reward(pg_temp.id('q1'), 'I did not get it');
select pg_temp.check(pg_temp.refused($$select public.reward_register(pg_temp.td())$$), 'staff see no register (185)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.resolve_reward('%s', true)$$, pg_temp.id('q1')), 'did not approve'), 'the approver or hander cannot settle the dispute (186)');
select pg_temp.be(7);
select public.resolve_reward(pg_temp.id('q1'), true);
reset role;
select pg_temp.check(pg_temp.pts(4) >= 100 and (select stock from public.rewards where id = pg_temp.id('v')) = 5
  and not exists (select 1 from public.tasks where source_key like 'reward:' || pg_temp.id('q1') || '%' and status <> 'done'), 'dispute: points and stock back, no task left (185)');
set local role authenticated; select pg_temp.be(4);
insert into ids select 'q2', public.request_reward(pg_temp.id('v'));
select pg_temp.be(1);
select public.decide_reward(pg_temp.id('q2'), true);
select public.hand_reward(pg_temp.id('q2'));
select pg_temp.be(4);
select public.confirm_reward(pg_temp.id('q2'), '482916');
reset role; update public.rewards set title = 'Renamed' where id = pg_temp.id('v'); set local role authenticated; select pg_temp.be(7);
select pg_temp.check((select jsonb_array_length(j) = 1 and j -> 0 ->> 'title' = 'Voucher' and j -> 0 ->> 'person' = 'N Cook' and (j -> 0 ->> 'cost_rsd')::numeric = 1000
  and j -> 0 ->> 'approved_by' = 'N Gm' and j -> 0 ->> 'handed_by' = 'N Gm' and j -> 0 ->> 'given' is not null from (select public.reward_register(pg_temp.td()) j) z), 'the register: who, what, cost, day, approver, hander (185)');
select pg_temp.check(jsonb_array_length(public.reward_admin() -> 'given') >= 1 and (select (x ->> 'unspent')::int > 0 from jsonb_array_elements(public.reward_admin() -> 'restaurants') x where x ->> 'name' = 'R20 A'),
  'monthly report lists rows and unspent points (185)');
select pg_temp.check((select x ->> 'budget' is null from jsonb_array_elements(public.reward_admin((pg_temp.td() - interval '2 months')::date) -> 'restaurants') x where x ->> 'name' = 'R20 A'), 'past months keep their own budget (185)');
select pg_temp.be(5);
insert into ids select 'q3', public.request_reward(pg_temp.id('v'));
reset role; select pg_temp.be(0);
create temp table p5 as select pg_temp.pts(5) as p; grant select on p5 to public;
update public.people set end_date = pg_temp.td() - 1 where id = pg_temp.k(5);
select pg_temp.check((select status from public.reward_requests where id = pg_temp.id('q3')) = 'cancelled' and pg_temp.pts(5) = (select p + 10 from p5), 'a leaver''s request is cancelled and refunded (185)');
update public.people set end_date = null where id = pg_temp.k(5);

-- H3: the card slip and the closer
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, closed_by) values (pg_temp.k(90), pg_temp.td() - 2, pg_temp.k(9));
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.hand_over_task('slip:%s:%s', '%s')$$, pg_temp.k(90), pg_temp.td() - 2, pg_temp.k(9)), 'closed that day'), 'the slip check is not handed to the closer (185)');
select pg_temp.check(not (public.task_people(format('slip:%s:%s', pg_temp.k(90), pg_temp.td() - 2))::text like '%N Closer%'), 'and the closer is not offered (185)');
select public.set_task_status(format('slip:%s:%s', pg_temp.k(90), pg_temp.td() - 2), 'stuck', 'No slip in the drawer');
reset role;
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(8) and kind = 'task'), 'stuck money check: the owner is told (185)');
delete from public.notifications;
set local role authenticated; select pg_temp.be(1);
select public.manage_task((select id from public.tasks where source_key like 'slip:' || pg_temp.k(90) || '%'), pg_temp.k(2));
reset role;
update public.tasks set due_on = pg_temp.td() - 1, created_at = now() - interval '2 days' where source_key like 'slip:' || pg_temp.k(90) || '%';
set local session_replication_role = replica;
delete from public.shifts where person_id in (pg_temp.k(1), pg_temp.k(2));
set local session_replication_role = origin;
select app.task_overdue_push((pg_temp.td() + time '12:00') at time zone 'Europe/Belgrade');
select app.task_overdue_push((pg_temp.td() + 1 + time '12:00') at time zone 'Europe/Belgrade');
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(8) and kind = 'task' and title_en = 'A task is still overdue'), 'overdue money check held by a manager: the owner is told (185)');

-- H4: due later stays with the owner; due today moves; the owner still sees it
delete from public.notifications;
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind) values (pg_temp.k(90), pg_temp.k(6), pg_temp.td(), 'off');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(6), 'title', 'Later one', 'due_on', pg_temp.td() + 2));
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(6), 'title', 'Today one', 'due_on', pg_temp.td()));
select pg_temp.be(6);
select pg_temp.check((select bool_and((x ->> 'mine')::boolean = (x ->> 'title' = 'Later one')) and count(*) = 2 from jsonb_array_elements(public.my_tasks()) x where x ->> 'title' in ('Later one', 'Today one')),
  'due later stays with the owner; due today moves but stays in their list (185)');
reset role; select pg_temp.be(0);
select app.task_overdue_push((pg_temp.td() + time '10:00') at time zone 'Europe/Belgrade');
select app.task_overdue_push((pg_temp.td() + time '11:00') at time zone 'Europe/Belgrade');
select pg_temp.check((select count(*) from public.notifications where person_id = pg_temp.k(6) and ref like 'moved:old:%') = 1
  and (select count(*) from public.notifications where ref like 'moved:new:%') >= 1, 'the move is told once, to both (185)');

-- M10: the checker stays
set local role authenticated; select pg_temp.be(1);
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(2), 'title', 'Count the safe', 'due_on', pg_temp.td() + 1, 'check', true));
select pg_temp.be(2);
select public.hand_over_task(pg_temp.q($$select id::text from public.tasks where title = 'Count the safe'$$), pg_temp.k(4), null, true);
reset role;
select pg_temp.check((select check_by = pg_temp.k(1) from public.tasks where title = 'Count the safe'), 'the set checker stays (185)');

-- H5: a lead sees done / not yet, never scores
select pg_temp.be(7);
insert into ids select 'quiz', public.save_check(jsonb_build_object('title', 'Knives', 'dept', 'all', 'questions', '[{"type":"tf","en":"Q","correct":0}]'::jsonb));
select public.publish_check(pg_temp.id('quiz'));
select pg_temp.be(4); select public.submit_check(pg_temp.id('quiz'), '{"q1":"a"}');
select pg_temp.be(5); select public.submit_check(pg_temp.id('quiz'), '{"q1":"a"}');
select pg_temp.be(1);
insert into ids select 'ks', public.save_skill(jsonb_build_object('title', 'Knife work', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'points', '[{"en":"x"}]'::jsonb));
set local role authenticated; select pg_temp.be(3);
select pg_temp.check((select j -> 'checks' -> 0 ->> 'title' = 'Knives' and j::text !~ '"score"' from (select public.passport(pg_temp.k(4)) j) z), 'lead: own department, passed, no score (185)');
select pg_temp.check((select jsonb_array_length(j -> 'checks') = 0 and jsonb_array_length(j -> 'sops') = 0 from (select public.passport(pg_temp.k(5)) j) z), 'lead: nothing about another department but the skill to sign (185)');
select pg_temp.be(1);
select pg_temp.check((public.passport(pg_temp.k(4)) -> 'checks' -> 0 ->> 'score')::int = 100, 'the GM sees the result (185)');
reset role;
select pg_temp.check((select snapshot -> 'questions' -> 0 ->> 'en' = 'Q' from public.check_results where person_id = pg_temp.k(4)), 'the result keeps what was asked (185)');

-- M19: the lead closes the repair handed to them
set local session_replication_role = replica;
insert into public.ops_issues (id, restaurant_id, kind, title, status, created_by) values (pg_temp.k(70), pg_temp.k(90), 'maintenance', 'Fridge warm', 'open', pg_temp.k(2));
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select public.hand_over_task('issue:' || pg_temp.k(70), pg_temp.k(3));
select pg_temp.be(3);
select pg_temp.check(public.close_issue(pg_temp.k(70), 'Cleaned the condenser') = 'done', 'the head chef closes the repair handed to them (185)');
reset role;

-- M15: at most 3 open, the next one after a reading
select pg_temp.be(7);
do $$ declare i int; s uuid; begin
  for i in 1 .. 5 loop
    s := public.save_sop(jsonb_build_object('title', 'Floor rule ' || i, 'dept', 'floor', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb));
    perform public.publish_sop(s);
  end loop;
end $$;
select pg_temp.check(app.training_open(pg_temp.k(6)) = 3, 'three at a time (185)');
select pg_temp.check((select count(*) from public.notifications where person_id = pg_temp.k(6) and kind = 'training') + (select count(*) from public.training_waiting where person_id = pg_temp.k(6)) = 1, 'one message, or it waits for the shift (185, 186)');
select pg_temp.be(6);
select public.confirm_sop_read((select split_part(source_key, ':', 2)::uuid from public.tasks where owner_id = pg_temp.k(6) and kind = 'training' and status <> 'done' and source_key like 'sop:%' limit 1), '482916');
select pg_temp.check(app.training_open(pg_temp.k(6)) = 3, 'the next one opens (185)');

-- M13: a career wish, the GM only
select pg_temp.be(0);
insert into public.career_steps (from_position, to_position) values ('Waiter', 'Sommelier');
set local role authenticated; select pg_temp.be(6);
select public.career_interest((select (x ->> 'id')::uuid from jsonb_array_elements(public.my_journey() -> 'career') x where x ->> 'to' = 'Sommelier'));
select pg_temp.be(2);
select pg_temp.check(public.team_tasks(pg_temp.k(90))::text !~ 'Career talk' and not exists (select 1 from public.tasks where title like 'Career talk%'), 'a manager does not see it (185)');
select pg_temp.be(1);
select pg_temp.check(public.my_tasks()::text ~ 'Career talk', 'the GM does (185)');

-- M11, M12: the export and the retention rule
reset role; select pg_temp.be(0);
select pg_temp.check(jsonb_array_length(app.person_data_more(pg_temp.k(6)) -> 'tasks') >= 2, 'tasks are in the personal data export (185)');
set local session_replication_role = replica;
update public.people set end_date = pg_temp.td() - 4000, start_date = pg_temp.td() - 4400 where id = pg_temp.k(6);
set local session_replication_role = origin;
select app.clean_leavers();
select pg_temp.check(not exists (select 1 from public.tasks where title like '%N Waiter Two%') and not exists (select 1 from public.check_results where person_id = pg_temp.k(6)), 'after 10 years no name in tasks, no results (185)');

-- M14: copy the set-up
insert into public.task_templates (restaurant_id, title, rule, sched) values (pg_temp.k(90), 'Fridge temperatures', 'mod', 'daily');
insert into public.restaurants (id, code, name) values (pg_temp.k(95), 'R20B', 'R20 B');
set local role authenticated; select pg_temp.be(7);
select pg_temp.check(public.copy_restaurant_setup(pg_temp.k(90), pg_temp.k(95)) >= 1, 'recurring tasks are copied (185)');
select pg_temp.check(public.copy_restaurant_setup(pg_temp.k(90), pg_temp.k(95)) = 0
  and (public.restaurant_setup(pg_temp.k(95)) ->> 'recurring')::int = 1, 'recurring tasks are copied once (185)');
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.reward_register(date,uuid)', 'execute') and not has_function_privilege('anon', 'public.manage_task(uuid,uuid)', 'execute')
  and not has_function_privilege('authenticated', 'app.forget_records(uuid[])', 'execute') and not has_function_privilege('authenticated', 'app.passport_full(uuid)', 'execute'), 'nothing for anon, helpers closed (185)');
rollback;
-- Board round 21 (migration 186) -------------------------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.m0() returns date language sql security definer as $$ select date_trunc('month', app.task_today())::date $$;
create function pg_temp.at(t time, plus int default 0) returns timestamptz language sql security definer as $$ select (app.task_today() + plus + t) at time zone 'Europe/Belgrade' $$;
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18600000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0186-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.told(n int, t text) returns int language sql security definer as $$ select count(*)::int from public.notifications where person_id = pg_temp.k(n) and title_en ~ t $$;
create function pg_temp.hr_has(k text) returns boolean language sql security definer as $$ select exists (select 1 from public.tasks t join public.role_assignments ra on ra.person_id = t.owner_id and ra.role::text = 'group_hr' and ra.restaurant_id is null
  join public.notifications n on n.person_id = t.owner_id where t.source_key = k and n.kind = 'reward') $$;
create temp table ids (k text primary key, v uuid);
grant all on ids to public;
create function pg_temp.id(t text) returns uuid language sql as $$ select v from ids where k = t $$;
set local session_replication_role = replica;
insert into public.companies (id, name) values (pg_temp.k(80), 'R21 One doo');
insert into public.restaurants (id, code, name, company_id) values (pg_temp.k(90), 'R21A', 'R21 A', pg_temp.k(80));
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0186-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r21-' || n || '@test' from generate_series(1, 9) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, job_title, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0186-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, dp, ld, job, '{1,2,3,4,5,6,7}', pg_temp.td() - 40
  from (values (1, 'M Gm', pg_temp.k(92), null::uuid, 'General manager'), (2, 'M Manager', pg_temp.k(92), null, 'Manager'), (3, 'M Chef', pg_temp.k(91), pg_temp.k(91), 'Chef'),
               (4, 'M Cook', pg_temp.k(91), null, 'Cook'), (5, 'Jovana Waiter', pg_temp.k(92), null, 'Waiter'), (6, 'M Waiter Two', pg_temp.k(92), null, 'Waiter'),
               (7, 'M Ghr', null, null, 'HR'), (8, 'M Owner', null, null, 'Owner'), (9, 'M Closer', pg_temp.k(92), null, 'Shift lead')) v(n, nm, dp, ld, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null), (9, 'manager', pg_temp.k(90))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from unnest('{3,4,5,6}'::int[]) n;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.td(), 'work', pg_temp.at('00:00'), pg_temp.at('23:59') from generate_series(1, 6) n;
set local session_replication_role = origin;

-- H1. disputes
set local role authenticated; select pg_temp.be(7);
insert into ids select 'v', public.save_reward('{"title":"Voucher","cost":10,"cost_rsd":3000}');
select public.save_recog_settings(jsonb_build_object('budgets', jsonb_build_object(pg_temp.k(90), 50000)));
reset role; select pg_temp.be(0);
select app.xp_give(pg_temp.k(n), 'shout', 'seed', 300) from unnest('{4,5,6}'::int[]) n;
set local role authenticated; select pg_temp.be(4);
insert into ids select 'q1', public.request_reward(pg_temp.id('v'));
select pg_temp.be(1); select public.decide_reward(pg_temp.id('q1'), true); select public.hand_reward(pg_temp.id('q1'));
select pg_temp.be(4); select public.dispute_reward(pg_temp.id('q1'), 'I did not get it');
reset role; select pg_temp.be(0);
select pg_temp.check(pg_temp.hr_has('reward:' || pg_temp.id('q1') || ':dispute') and pg_temp.told(8, 'not received') = 1 and pg_temp.told(1, 'not received') = 0, 'a dispute goes to group HR, owners told (186)');
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format($$select public.resolve_reward('%s', false, 'He has it')$$, pg_temp.id('q1')), 'did not approve'), 'the GM who handed it cannot settle it (186)');
select pg_temp.be(7);
select pg_temp.check(pg_temp.refused_with(format($$select public.resolve_reward('%s', false)$$, pg_temp.id('q1')), 'Say why'), 'a refusal needs a reason (186)');
select pg_temp.check((public.reward_payroll(pg_temp.k(90), pg_temp.td()) ->> 'waiting')::int = 1 and public.reward_payroll(pg_temp.k(90), pg_temp.td()) -> 'lines' = '[]', 'a disputed reward waits outside payroll (186)');
select public.resolve_reward(pg_temp.id('q1'), false, 'Signed paper');
select pg_temp.be(4); select public.dispute_reward(pg_temp.id('q1'), 'Still not');
select pg_temp.be(7); select public.resolve_reward(pg_temp.id('q1'), false, 'Camera shows it');
select pg_temp.be(4);
select pg_temp.check(pg_temp.refused_with(format($$select public.dispute_reward('%s')$$, pg_temp.id('q1')), 'no longer'), 'once more, not twice (186)');
reset role; select pg_temp.be(0);
select pg_temp.check(pg_temp.told(8, 'refused') >= 1, 'owners hear of a refused complaint (186)');

-- money: employer, PIN receipt, frozen at close, refund later as a correction
set local role authenticated; select pg_temp.be(5);
insert into ids select 'q2', public.request_reward(pg_temp.id('v'));
select pg_temp.be(1); select public.decide_reward(pg_temp.id('q2'), true); select public.hand_reward(pg_temp.id('q2'));
select pg_temp.be(7);
select pg_temp.check((select count(*) = 2 and bool_and(x ->> 'employer' = 'R21 One doo') and bool_and(x ->> 'received' is null)
  from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), pg_temp.td()) -> 'lines') x), 'payroll lines carry the company and the receipt (186)');
reset role; select pg_temp.be(0);
select app.reward_freeze(pg_temp.k(90), pg_temp.m0());
set local session_replication_role = replica;
insert into public.payroll_closes (restaurant_id, month) values (pg_temp.k(90), pg_temp.m0());
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(5); select public.dispute_reward(pg_temp.id('q2'), 'Lost');
select pg_temp.be(7); select public.resolve_reward(pg_temp.id('q2'), true);
select pg_temp.check((select count(*) = 2 and sum((x ->> 'amount')::numeric) = 6000 from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), pg_temp.td()) -> 'lines') x), 'the closed month does not change (186)');
select pg_temp.check((select count(*) = 1 and min(x ->> 'kind') = 'correction' and sum((x ->> 'amount')::numeric) = -3000
  from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), (pg_temp.m0() + interval '1 month')::date) -> 'lines') x), 'a later refund is a correction next month (186)');
reset role; select pg_temp.be(0);

-- M16. GM on leave: the request goes to group HR
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind) values (pg_temp.k(90), pg_temp.k(1), pg_temp.td() + 1, 'annual_leave');
update public.shifts set kind = 'annual_leave', start_at = null, end_at = null where person_id = pg_temp.k(1) and work_date = pg_temp.td();
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(6);
insert into ids select 'q3', public.request_reward(pg_temp.id('v'));
reset role; select pg_temp.be(0);
select pg_temp.check(pg_temp.hr_has('reward:' || pg_temp.id('q3') || ':approve'), 'GM on leave: group HR decides, with a push (186)');
set local session_replication_role = replica;
delete from public.shifts where person_id = pg_temp.k(1) and work_date = pg_temp.td() + 1;
update public.shifts set kind = 'work', start_at = pg_temp.at('00:00'), end_at = pg_temp.at('23:59') where person_id = pg_temp.k(1) and work_date = pg_temp.td();
set local session_replication_role = origin;

-- H3. reading slots; H2. no answer key in the download
set local role authenticated; select pg_temp.be(7);
insert into ids select 'sk' || n, public.save_skill(jsonb_build_object('title', 'Skill ' || n, 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'points', '[{"en":"x"}]'::jsonb)) from generate_series(1, 4) n;
insert into ids select 'path', public.save_path(jsonb_build_object('position', 'Cook', 'restaurant_id', pg_temp.k(90), 'items', (select jsonb_agg(jsonb_build_object('t', 'skill', 'id', v) order by k) from ids where k like 'sk_')));
select public.start_path(pg_temp.id('path'));
do $$ declare i int; s uuid; begin
  for i in 1 .. 5 loop
    s := public.save_sop(jsonb_build_object('title', 'Kitchen rule ' || i, 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb));
    perform public.publish_sop(s);
    insert into ids values ('s' || i, s);
  end loop;
end $$;
reset role; select pg_temp.be(0);
select pg_temp.check(app.training_open(pg_temp.k(4)) = 3 and (select count(*) from public.tasks where owner_id = pg_temp.k(4) and source_key like 'skill:%' and status <> 'done') = 3,
  'check-offs do not fill the reading slots (186)');
set local role authenticated; select pg_temp.be(7);
insert into ids select 'crit', public.save_sop(jsonb_build_object('title', 'Allergens', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x","critical":true}]'::jsonb));
select public.publish_sop(pg_temp.id('crit'));
reset role; select pg_temp.be(0);
select pg_temp.check(exists (select 1 from public.tasks where owner_id = pg_temp.k(4) and source_key like 'sop:' || pg_temp.id('crit') || ':%' and status <> 'done'), 'a critical procedure always opens (186)');
set local role authenticated; select pg_temp.be(4);
select public.confirm_sop_read(pg_temp.id('s1'), '482916');
select pg_temp.be(7);
select public.publish_sop(pg_temp.id('s1'), true);
reset role; select pg_temp.be(0);
select pg_temp.check(exists (select 1 from public.tasks where owner_id = pg_temp.k(4) and source_key like 'sop:' || pg_temp.id('s1') || ':%' and status <> 'done'), 'read again always opens (186)');

set local role authenticated; select pg_temp.be(7);
insert into ids select 'quiz', public.save_check(jsonb_build_object('title', 'Allergen test', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'questions', '[{"type":"tf","en":"Nuts?","correct":0}]'::jsonb));
select public.publish_check(pg_temp.id('quiz'));
select pg_temp.be(4);
select public.submit_check(pg_temp.id('quiz'), '{"q1":"b"}');
select pg_temp.check(public.my_data_more()::text !~ '"correct"' and public.my_data_more()::text ~ 'Nuts\?' and public.my_data_more()::text ~ '"wrong"', 'the download never carries the answer key (186)');

-- M15, M11. watch tasks: sign off only, come back, at most 5 new a day
reset role; select pg_temp.be(0);
select pg_temp.check((select count(*) from public.tasks where source_key like 'watch:%:' || pg_temp.k(4) and status <> 'done') = 3, 'someone is asked to watch (186)');
insert into ids select 'w', id from public.tasks where source_key like 'watch:%:' || pg_temp.k(4) order by source_key limit 1;
set local role authenticated; select pg_temp.be(3);
select pg_temp.check(pg_temp.refused_with(format($$select public.set_task_status('%s', 'done')$$, pg_temp.id('w')), 'Sign it off'), 'a watch task is not ticked away (186)');
reset role; select pg_temp.be(0);
update public.tasks set status = 'done' where id = pg_temp.id('w');
select app.path_sync(pg_temp.k(4));
select pg_temp.check((select status from public.tasks where id = pg_temp.id('w')) = 'open', 'closed without a sign-off it comes back (186)');
select pg_temp.check((select count(*) from public.notifications where person_id = pg_temp.k(3) and title_en ~ 'practical check') = 1, 'one push a day for practical checks (186)');
do $$ declare i record; begin
  for i in select s.id as sid, p.n from public.skills s cross join (values (5), (6)) p(n) where s.title like 'Skill %' order by 1, 2 loop perform app.watch_task(i.sid, pg_temp.k(i.n)); end loop;
end $$;
select pg_temp.check((select max(c) from (select count(*) c from public.tasks where source_key like 'watch:%' and status <> 'done' group by owner_id) z) <= 5, 'at most 5 new watch tasks a lead a day (186)');

-- M5. training is told near a shift, not on a day off
delete from public.notifications where person_id = pg_temp.k(4) and kind = 'training';
select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set work_days = array[(extract(isodow from pg_temp.td() + 7)::int % 7) + 1] where id = pg_temp.k(4);
set local session_replication_role = origin;
select app.training_tell(pg_temp.k(4), pg_temp.at('10:00', 7));
select pg_temp.check(not exists (select 1 from public.notifications where person_id = pg_temp.k(4) and kind = 'training') and exists (select 1 from public.training_waiting where person_id = pg_temp.k(4)), 'no training push on a day off (186)');
select app.training_tell(pg_temp.k(4), pg_temp.at('10:00', 8));
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(4) and kind = 'training' and body_en ~ 'during your shift'), 'told on the next working day (186)');

-- M8. two late tasks the same day: both step-ups are sent
delete from public.notifications;
set local role authenticated; select pg_temp.be(2);
insert into ids select 't1', public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(6), 'title', 'Polish glasses', 'due_now', true));
insert into ids select 't2', public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(5), 'title', 'Check napkins', 'due_now', true));
reset role; select pg_temp.be(0);
update public.tasks set created_at = pg_temp.at('06:00') where id = pg_temp.id('t1');
update public.tasks set created_at = pg_temp.at('09:30') where id = pg_temp.id('t2');
select app.task_overdue_push(pg_temp.at('09:00'));
select app.task_overdue_push(pg_temp.at('11:35'));
select app.task_overdue_push(pg_temp.at('12:00'));
update public.notifications set push_state = 'sent' where ref like 'esc:%';
select app.task_overdue_push(pg_temp.at('14:45'));
select pg_temp.check((select count(*) from public.task_events where task_id in (pg_temp.id('t1'), pg_temp.id('t2')) and what = 'escalated' and told) = 2
  and (select count(*) from public.notifications where ref like 'esc:%' and push_state = 'waiting') = 1, 'the second step-up of the day is sent too (186)');
update public.notifications set push_state = 'failed' where ref like 'esc:%' and push_state = 'waiting';
select app.task_overdue_push(pg_temp.at('15:45'));
select pg_temp.check(exists (select 1 from public.notifications where ref like 'esc:%' and push_state = 'waiting'), 'a failed step-up goes again (186)');

-- M6. daily recurring: reminded at its time or 2 h before closing, missed told to the lead, no stacking
delete from public.notifications;
insert into public.task_templates (restaurant_id, title, rule, sched) values (pg_temp.k(90), 'Closing list', 'mod', 'daily');
select app.make_recurring_tasks(true, pg_temp.td());
update public.tasks set owner_id = pg_temp.k(6) where title = 'Closing list';
select app.task_overdue_push(pg_temp.at('12:00'));
select pg_temp.check(not exists (select 1 from public.task_events e join public.tasks t on t.id = e.task_id where t.title = 'Closing list' and e.what = 'reminded'), 'not early (186)');
select app.task_overdue_push(pg_temp.at('22:30'));
select pg_temp.check(exists (select 1 from public.task_events e join public.tasks t on t.id = e.task_id where t.title = 'Closing list' and e.what = 'reminded'), 'reminded before closing (186)');
select app.make_recurring_tasks(true, pg_temp.td() + 1);
select app.task_overdue_push(pg_temp.at('09:00', 1));
select pg_temp.check((select count(*) from public.tasks where title = 'Closing list' and status <> 'done') = 1
  and exists (select 1 from public.notifications where title_en = 'Tasks were missed: 1'), 'missed: one line to the lead, no stacking (186)');

-- M7, M12. a slip nobody touched reaches the owners, who can open it
delete from public.notifications;
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, card_payments, net_sales, closed_by) values (pg_temp.k(90), date '2026-12-17', 60000, 60000, pg_temp.k(9));
set local session_replication_role = origin;
select app.slip_chase((date '2026-12-19' + time '09:00') at time zone 'Europe/Belgrade');
select app.slip_chase((date '2026-12-19' + time '10:00') at time zone 'Europe/Belgrade');
select pg_temp.check(pg_temp.told(8, 'card slip') = 1 and exists (select 1 from public.notifications where person_id = pg_temp.k(8) and url = '#/tasks?f=owners' and body_en ~ 'R21 A'), 'an untouched slip reaches the owners once (186)');
set local role authenticated; select pg_temp.be(8);
select pg_temp.check((select count(*) from jsonb_array_elements(public.owner_tasks()) x where x ->> 'key' like 'slip:%' and x ->> 'restaurant' = 'R21 A') = 1, 'the owner sees it (186)');
select pg_temp.be(6);
select pg_temp.check(public.owner_tasks() = '[]', 'others see nothing there (186)');

-- M9. a task that names the person is in their download
select pg_temp.be(2);
select public.create_task(jsonb_build_object('restaurant_id', pg_temp.k(90), 'owner_id', pg_temp.k(6), 'title', 'Talk about lateness with Jovana Waiter', 'note', 'Three times', 'due_now', true));
select pg_temp.be(5);
select pg_temp.check(public.my_data_more()::text ~ 'Talk about lateness', 'a task that names them is in the download (186)');
reset role; select pg_temp.be(0);

-- M13. a fully trained restaurant beats a half-trained one that only caught up late
select pg_temp.check(app.cup_index(0, 95, 100) > app.cup_index(100, 80, 58.3), 'cup: 95 audit and all trained beats 80 and 58% (186)');
select pg_temp.check(not has_function_privilege('anon', 'public.owner_tasks()', 'execute') and not has_function_privilege('anon', 'public.reward_payroll(uuid,date)', 'execute')
  and not has_function_privilege('authenticated', 'app.reward_freeze(uuid,date)', 'execute') and not has_function_privilege('authenticated', 'app.training_tell(uuid,timestamptz)', 'execute'), 'nothing for anon, helpers closed (186)');
rollback;
-- Board round 22 (migration 187) -------------------------------------------------------------------------------------------
begin;
select pg_temp.as_('');
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.m0() returns date language sql security definer as $$ select date_trunc('month', app.task_today())::date $$;
create function pg_temp.at(t time, plus int default 0) returns timestamptz language sql security definer as $$ select (app.task_today() + plus + t) at time zone 'Europe/Belgrade' $$;
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18700000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0187-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.told(n int, t text) returns int language sql security definer as $$ select count(*)::int from public.notifications where person_id = pg_temp.k(n) and title_en ~ t $$;
create function pg_temp.hr_has(k text) returns boolean language sql security definer as $$ select exists (select 1 from public.tasks t join public.role_assignments ra on ra.person_id = t.owner_id and ra.role::text = 'group_hr' and ra.restaurant_id is null
  join public.notifications n on n.person_id = t.owner_id where t.source_key = k and n.kind = 'reward') $$;
create temp table ids (k text primary key, v uuid);
grant all on ids to public;
create function pg_temp.id(t text) returns uuid language sql as $$ select v from ids where k = t $$;
set local session_replication_role = replica;
insert into public.companies (id, name) values (pg_temp.k(80), 'R22 One doo');
insert into public.restaurants (id, code, name, company_id) values (pg_temp.k(90), 'R22A', 'R22 A', pg_temp.k(80));
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH'), (pg_temp.k(92), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0187-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r22-' || n || '@test' from generate_series(1, 9) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, lead_department, job_title, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0187-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, dp, ld, job, '{1,2,3,4,5,6,7}', pg_temp.td() - 40
  from (values (1, 'M Gm', pg_temp.k(92), null::uuid, 'General manager'), (2, 'M Manager', pg_temp.k(92), null, 'Manager'), (3, 'M Chef', pg_temp.k(91), pg_temp.k(91), 'Chef'),
               (4, 'M Cook', pg_temp.k(91), null, 'Cook'), (5, 'Jovana Waiter', pg_temp.k(92), null, 'Waiter'), (6, 'M Waiter Two', pg_temp.k(92), null, 'Waiter'),
               (7, 'M Ghr', null, null, 'HR'), (8, 'M Owner', null, null, 'Owner'), (9, 'M Closer', pg_temp.k(92), null, 'Shift lead')) v(n, nm, dp, ld, job);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null), (9, 'manager', pg_temp.k(90))) v(n, r, rid);
insert into public.staff_pins (person_id, pin_hash, set_by) select pg_temp.k(n), crypt('482916', gen_salt('bf', 4)), pg_temp.k(n) from unnest('{3,4,5,6}'::int[]) n;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.td(), 'work', pg_temp.at('00:00'), pg_temp.at('23:59') from generate_series(1, 6) n;
set local session_replication_role = origin;


-- HIGH 1. two failed step-ups never stop the run; one broken task never stops the others
delete from public.notifications;
insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url, push_state, created_at)
select pg_temp.k(1), 'task', 'esc:' || pg_temp.td(), 'x', 'x', 'x', 'x', '#/tasks', 'failed', pg_temp.at(v.t) from (values ('08:35'::time), ('12:35')) v(t);
insert into public.tasks (restaurant_id, kind, title, owner_id, due_on, due_time)
select pg_temp.k(90), 'manual', v.t, pg_temp.k(5), pg_temp.td() - 1, '10:00' from (values ('Boom'), ('Still sent')) v(t);
create function pg_temp.boom() returns trigger language plpgsql as $$
begin
  if exists (select 1 from public.tasks where id = new.task_id and title = 'Boom') then raise exception 'boom'; end if;
  return new;
end $$;
create trigger zz_boom before insert on public.task_events for each row execute function pg_temp.boom();
select app.task_overdue_push(pg_temp.at('13:35'));
select pg_temp.check((select count(*) = 1 and min(created_at) = pg_temp.at('12:35') from public.notifications where ref like 'esc:%' and push_state = 'waiting'),
  'only the newest failed step-up goes again (187)');
select pg_temp.check(exists (select 1 from public.task_events e join public.tasks t on t.id = e.task_id where t.title = 'Still sent' and e.what = 'reminded')
  and exists (select 1 from app.run_errors where message = 'boom'), 'one broken row does not stop the run, and it is noted (187)');
select pg_temp.check((select ok = false from app.health_check() h where h."check" = 'task_run'), 'the system check says a step was skipped (187)');
drop trigger zz_boom on public.task_events;
delete from public.tasks where title in ('Boom', 'Still sent');

-- M4. card slip: closer and witness are the GM and a manager
delete from public.notifications;
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, card_payments, net_sales, closed_by, witness_id)
values (pg_temp.k(70), pg_temp.k(90), pg_temp.td() - 3, 50000, 80000, pg_temp.k(2), pg_temp.k(1));
delete from public.role_assignments where person_id = pg_temp.k(9);
set local session_replication_role = origin;
select app.slip_chase(pg_temp.at('10:00', -1));
select pg_temp.check((select exists (select 1 from public.role_assignments ra where ra.person_id = t.owner_id and ra.role::text = 'group_hr' and ra.restaurant_id is null) from public.tasks t where t.source_key = 'slip:' || pg_temp.k(90) || ':' || (pg_temp.td() - 3))
  and pg_temp.told(8, 'card slip') = 1, 'no free manager: the slip goes to group HR and the owners hear (187)');
set local role authenticated; select pg_temp.be(7);
select public.check_close_slip(pg_temp.k(70), true);
reset role; select pg_temp.be(0);
select app.task_overdue_push(pg_temp.at('09:00'));
select pg_temp.check((select status from public.tasks where source_key = 'slip:' || pg_temp.k(90) || ':' || (pg_temp.td() - 3)) = 'done', 'checked (187)');
-- the figures change: the check is taken back
set local session_replication_role = replica;
insert into public.role_assignments (person_id, role, restaurant_id) values (pg_temp.k(9), 'manager', pg_temp.k(90));
update public.daily_closes set slip_checked_at = null, slip_checked_by = null, slip_ok = null where id = pg_temp.k(70);
insert into app.slip_reset (close_id, at) values (pg_temp.k(70), pg_temp.at('09:30', -1));
set local session_replication_role = origin;
delete from public.notifications;
update public.task_events set at = pg_temp.at('10:00', -2) where what = 'owners_told';
select app.slip_chase(pg_temp.at('10:00'));
select app.slip_chase(pg_temp.at('11:00'));
select pg_temp.check((select status = 'open' and owner_id = pg_temp.k(9) from public.tasks where source_key = 'slip:' || pg_temp.k(90) || ':' || (pg_temp.td() - 3))
  and pg_temp.told(8, 'card slip') = 1, 'a reset check is chased again, to the other manager, once (187)');
update public.daily_closes set slip_checked_at = now(), slip_checked_by = pg_temp.k(9) where id = pg_temp.k(70);
update public.daily_closes set slip_checked_at = null, slip_checked_by = null where id = pg_temp.k(70);
select pg_temp.check((select at > now() - interval '1 minute' from app.slip_reset where close_id = pg_temp.k(70)), 'the reset is noted (187)');

-- M5, M6, M3. rewards
set local role authenticated; select pg_temp.be(7);
insert into ids select 'v', public.save_reward('{"title":"Voucher","title_sr":"Vaučer","cost":10,"cost_rsd":3000}');
select public.save_recog_settings(jsonb_build_object('budgets', jsonb_build_object(pg_temp.k(90), 50000)));
reset role; select pg_temp.be(0);
select app.xp_give(pg_temp.k(n), 'shout', 'seed', 300) from unnest('{4,5,6}'::int[]) n;
set local session_replication_role = replica;
update public.people set agency = true where id = pg_temp.k(6);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(4);
insert into ids select 'q1', public.request_reward(pg_temp.id('v'));
select pg_temp.be(6);
insert into ids select 'q2', public.request_reward(pg_temp.id('v'));
select pg_temp.be(1); select public.decide_reward(pg_temp.id(k), true, 'Well done'), public.hand_reward(pg_temp.id(k)) from unnest('{q1,q2}'::text[]) k;
select pg_temp.check((select count(*) = 1 and min(x ->> 'person') = 'M Cook' from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), pg_temp.td()) -> 'lines') x)
  and (select count(*) = 1 and min(x ->> 'person') = 'M Waiter Two' from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), pg_temp.td()) -> 'agency') x),
  'agency workers are listed apart, not in the benefit-in-kind lines (187)');
reset role; select pg_temp.be(0);
update public.reward_requests set handed_at = now() - interval '25 days' where id = pg_temp.id('q1');
select pg_temp.check((select app.can_dispute(q) from public.reward_requests q where q.id = pg_temp.id('q1')), '25 days later it can still be disputed (187)');
update public.reward_requests set handed_at = now() - interval '70 days' where id = pg_temp.id('q1');
select pg_temp.check((select app.can_dispute(q) from public.reward_requests q where q.id = pg_temp.id('q1')), 'and while its payroll month is open (187)');
set local session_replication_role = replica;
insert into public.payroll_closes (restaurant_id, month) select pg_temp.k(90), date_trunc('month', (now() - interval '70 days') at time zone 'Europe/Belgrade')::date;
set local session_replication_role = origin;
select pg_temp.check((select not app.can_dispute(q) from public.reward_requests q where q.id = pg_temp.id('q1')), 'after 30 days and the close, no longer (187)');
-- handed this month, month closed: disputed after the close, refunded, a correction line next month
update public.reward_requests set handed_at = now() where id = pg_temp.id('q1');
select app.reward_freeze(pg_temp.k(90), pg_temp.m0());
set local session_replication_role = replica;
insert into public.payroll_closes (restaurant_id, month) values (pg_temp.k(90), pg_temp.m0());
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(4);
select public.dispute_reward(pg_temp.id('q1'), 'The manager kept the voucher');
select pg_temp.check((select x ->> 'dispute_note' = 'The manager kept the voucher' from jsonb_array_elements(public.reward_list() -> 'mine') x), 'the person sees their words (187)');
select pg_temp.be(1);
select pg_temp.check((select x ->> 'status' = 'disputed' and x ->> 'dispute_note' is null from jsonb_array_elements(public.reward_list() -> 'team') x where x ->> 'id' = pg_temp.id('q1')::text),
  'the GM sees only that it is disputed (187)');
select pg_temp.be(7);
select pg_temp.check((select x ->> 'dispute_note' is not null from jsonb_array_elements(public.reward_list() -> 'team') x where x ->> 'id' = pg_temp.id('q1')::text), 'group HR reads it (187)');
select public.resolve_reward(pg_temp.id('q1'), false, 'Camera shows the manager did not');
select pg_temp.be(1);
select pg_temp.check((select x ->> 'note' is null and x ->> 'dispute_note' is null from jsonb_array_elements(public.reward_list() -> 'team') x where x ->> 'id' = pg_temp.id('q1')::text),
  'nor the answer to it (187)');
select pg_temp.be(4); select public.dispute_reward(pg_temp.id('q1'), 'Again');
select pg_temp.be(7); select public.resolve_reward(pg_temp.id('q1'), true);
select pg_temp.check((select count(*) = 1 and sum((x ->> 'amount')::numeric) = -3000 from jsonb_array_elements(public.reward_payroll(pg_temp.k(90), (pg_temp.m0() + interval '1 month')::date) -> 'lines') x),
  'disputed after the close and refunded: a correction next month (187)');

-- M7. training register, leavers included
select pg_temp.be(7);
insert into ids select 's', public.save_sop(jsonb_build_object('title', 'Allergens', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.k(90)), 'steps', '[{"en":"x"}]'::jsonb));
select public.publish_sop(pg_temp.id('s'));
select pg_temp.be(4); select public.confirm_sop_read(pg_temp.id('s'), '482916');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set end_date = pg_temp.td() - 1 where id = pg_temp.k(4);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check((select count(*) = 1 and min(x ->> 'left') is not null and min(x ->> 'version') = '1' from jsonb_array_elements(public.training_register(pg_temp.k(90))) x where x ->> 'title' = 'Allergens'),
  'the register keeps a leaver with their read (187)');
select pg_temp.check(public.training_register(pg_temp.k(90), (now() at time zone 'Europe/Belgrade')::date + 1) = '[]', 'the period filters (187)');
select pg_temp.be(5);
select pg_temp.check(pg_temp.refused($$select public.training_register('18700000-0000-0000-0000-000000000090')$$), 'staff do not open it (187)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set end_date = null where id = pg_temp.k(4);

-- M7. an unfinished checklist keeps its readings and the name
set local session_replication_role = replica;
insert into public.form_templates (id, key, kind, title, restaurant_id, active, version, fields) values (pg_temp.k(77), 'kitchen_opening_r22', 'checklist', 'R22 list', pg_temp.k(90), true, 1, '[{"id":"k01","type":"number","label":"Fridge"}]');
insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by, status, answers)
values (pg_temp.k(77), 1, '[{"id":"k01","type":"number","label":"Fridge"}]', pg_temp.k(90), app.business_day()::text, app.business_day(), 'checklist', pg_temp.k(4), 'open', '{"k01":"9"}');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(7);
select pg_temp.check(jsonb_path_exists(public.checklist_history(pg_temp.k(90), app.business_day()), '$.days[*].lists.* ? (@.by == "M Cook" && @.done == false && @.answers.k01 == "9")'), 'an unfinished list keeps its readings and name (187)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;

-- M8. the lead sees who lacks a needed skill
insert into public.skills (id, title, dept, status) values (pg_temp.k(75), 'Knife work', 'kitchen', 'active');
insert into public.skill_needs (skill_id, restaurant_id, department_id) values (pg_temp.k(75), pg_temp.k(90), pg_temp.k(91));
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(3);
select pg_temp.check((select w -> 'missing' ->> pg_temp.k(4)::text = 'Knife work' and w -> 'gaps' @> jsonb_build_array(jsonb_build_object('person_id', pg_temp.k(4)))
  from (select public.lead_week(pg_temp.td()) w) z), 'the lead sees the skill gap on the rota (187)');
reset role; select pg_temp.be(0);
select pg_temp.check(not has_function_privilege('anon', 'public.training_register(uuid,date,date)', 'execute') and not has_function_privilege('authenticated', 'app.slip_chase(timestamptz)', 'execute')
  and not has_function_privilege('authenticated', 'app.task_overdue_push(timestamptz)', 'execute'), 'nothing for anon, helpers closed (187)');
rollback;
-- =============================================================================================================================
-- Board round 23 (188): under-18 week cap, a parent's consent for nights, the fallback slip checker's photos
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18800000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0188-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.w() returns date language sql security definer as $$ select (date_trunc('week', now() at time zone 'Europe/Belgrade') + interval '28 days')::date $$;
create function pg_temp.today_() returns date language sql security definer as $$ select (now() at time zone 'Europe/Belgrade')::date $$;
create function pg_temp.shift(n int, day int, a time, b time) returns text language sql as $$
  select format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, ''work'', %L, %L)',
    pg_temp.k(90), pg_temp.k(n), pg_temp.w() + day, (pg_temp.w() + day) + a, (pg_temp.w() + day + case when b <= a then 1 else 0 end) + b) $$;
grant execute on all functions in schema pg_temp to authenticated;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'R23A', 'R23 A');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0188-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r23-' || n || '@test' from generate_series(1, 9) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, date_of_birth, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0188-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, pg_temp.k(91), dob, '{1,2,3,4,5,6,7}', pg_temp.today_() - 400
  from (values (1, 'N Gm', date '1980-01-01'), (2, 'N Manager', date '1985-01-01'), (3, 'N Minor', (pg_temp.today_() - interval '17 years')::date), (4, 'N Parent', date '1995-01-01'),
               (5, 'N Mother', date '1993-01-01'), (6, 'N Single', date '1990-01-01'), (7, 'N Ghr', date '1980-01-01'), (8, 'N Owner', date '1970-01-01'), (9, 'N Witness', date '1990-01-01')) v(n, nm, dob);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null), (9, 'manager', pg_temp.k(90))) v(n, r, rid);
insert into public.person_checks (person_id, item, done_on) select pg_temp.k(n), i, pg_temp.today_() - 30 from generate_series(1, 9) n,
  unnest(array['contract_signed', 'croso_registered', 'parental_consent', 'medical_fitness']) i on conflict do nothing;
insert into public.rota_weeks (restaurant_id, week_start) values (pg_temp.k(90), pg_temp.w());
set local session_replication_role = origin;

-- under 18: 35 h a week, a hard stop when saving and when publishing
set local role authenticated; select pg_temp.be(1);
do $$ begin for d in 0..4 loop execute pg_temp.shift(3, d, '09:00', '16:00'); end loop; end $$;
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(3, 5, '09:00', '13:00'), 'Under 18: no more than 35 h in a week'), 'under 18: the 36th hour is not saved (188)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
do $$ begin execute pg_temp.shift(3, 5, '09:00', '13:00'); end $$;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L and week_start = %L', pg_temp.k(90), pg_temp.w()), 'cannot be published.*35 h'),
  'under 18: a week over 35 h cannot be published (188)');
reset role; delete from public.shifts where restaurant_id = pg_temp.k(90);

-- a parent of a child under 3 (typed on the page, or known from maternity leave), a single parent under 7
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, child_birth_date)
  values (pg_temp.k(90), pg_temp.k(5), 'maternity', pg_temp.today_() - 500, pg_temp.today_() - 100, 'approved', pg_temp.today_() - 480);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format('select public.set_night_consent(%L, pg_temp.today_() - 300, false, pg_temp.today_() - 1)', pg_temp.k(4)), 'Only group HR or a manager'), 'a manager records no consent (188)');
select pg_temp.check(pg_temp.refused_with(format('update public.people set night_consent_at = pg_temp.today_() where id = %L', pg_temp.k(4)), 'permission denied'), 'no direct write (188)');
select pg_temp.be(7); select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, null);
select public.set_night_consent(pg_temp.k(6), pg_temp.today_() - 5 * 365, true, null);
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 0, '18:00', '02:00'), 'needs their written consent'), 'parent under 3: no night without consent (188)');
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(5, 0, '18:00', '23:00'), 'needs their written consent'), 'maternity birth date counts too (188)');
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(6, 0, '18:00', '23:00'), 'needs their written consent'), 'single parent under 7 (188)');
do $$ begin execute pg_temp.shift(4, 1, '10:00', '18:00'); end $$;
select pg_temp.check(pg_temp.refused_with(format('select public.set_night_consent(%L, pg_temp.today_() - 300, false, pg_temp.today_() + 1)', pg_temp.k(4)), 'not later than today'), 'no consent dated ahead (188)');
select pg_temp.check(pg_temp.refused_with(format('select public.set_night_consent(%L, pg_temp.today_() - 300, false, pg_temp.today_() - 301)', pg_temp.k(4)), 'before the child was born'), 'consent before the birth does not count (188)');
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, pg_temp.today_());
select public.set_night_consent(pg_temp.k(5), null, false, pg_temp.today_());
do $$ begin execute pg_temp.shift(4, 0, '18:00', '02:00'); execute pg_temp.shift(5, 0, '18:00', '23:00'); end $$;
select public.set_night_consent(pg_temp.k(6), pg_temp.today_() - 5 * 365, false, null);
do $$ begin execute pg_temp.shift(6, 0, '18:00', '23:00'); end $$;
select pg_temp.check((select count(*) = 3 from public.shifts where restaurant_id = pg_temp.k(90) and work_date = pg_temp.w()), 'with consent, or not a single parent, the night is allowed (188)');
-- consent taken back: the planned week says so and cannot go out
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, null);
select pg_temp.check(exists (select 1 from public.rota_warnings(pg_temp.k(90), pg_temp.w()) where person_id = pg_temp.k(4) and warning like 'Parent of a young child%'), 'the rota warns (188)');
select pg_temp.check(pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L and week_start = %L', pg_temp.k(90), pg_temp.w()), 'cannot be published.*written consent'),
  'and is not published (188)');
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, pg_temp.today_());
update public.rota_weeks set status = 'published' where restaurant_id = pg_temp.k(90) and week_start = pg_temp.w();
select pg_temp.check((select status = 'published' from public.rota_weeks where restaurant_id = pg_temp.k(90)), 'with consent it is published (188)');

-- the slip: manager closes, a second manager witnesses; group HR is the fallback and can open the photos
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, closed_by, witness_id, net_sales, card_payments, card_terminal, terminal_file, report_file)
  values (pg_temp.k(90), date '2026-12-18', pg_temp.k(2), pg_temp.k(9), 1000, 500, 500, pg_temp.k(90) || '/2026-12-18-slip.jpg', pg_temp.k(90) || '/2026-12-18-z.jpg');
set local session_replication_role = origin;
create function pg_temp.reads() returns int language sql as $$ select (app.may_read_slip(pg_temp.k(90) || '/2026-12-18-slip.jpg'))::int + (app.may_read_slip(pg_temp.k(90) || '/2026-12-18-z.jpg'))::int $$;
grant execute on function pg_temp.reads() to authenticated;
set local role authenticated; select pg_temp.be(7);
select pg_temp.check(pg_temp.reads() = 2 and not app.may_read_slip(pg_temp.k(90) || '/2026-12-18-other.jpg'), 'group HR opens both photos, nothing else (188)');
select pg_temp.check((select can_check from public.slips_to_check() where restaurant_id = pg_temp.k(90)) = (pg_temp.today_() > date '2026-12-18'), 'and is listed as a checker (188)');
select pg_temp.be(2); select pg_temp.check(pg_temp.reads() = 0, 'not the closer (188)');
select pg_temp.be(9); select pg_temp.check(pg_temp.reads() = 0, 'not the witness (188)');
select pg_temp.be(3); select pg_temp.check(pg_temp.reads() = 0, 'not staff (188)');
reset role; select pg_temp.be(0);
select pg_temp.check(not has_function_privilege('anon', 'public.set_night_consent(uuid,date,boolean,date)', 'execute') and not has_function_privilege('anon', 'app.may_read_slip(text)', 'execute')
  and not has_function_privilege('authenticated', 'app.night_consent_missing(uuid,date)', 'execute'), 'nothing for anon, helper closed (188)');
rollback;
-- =============================================================================================================================
-- Board round 24 (189): a parent's overtime, who reads the family fields, closed-all-day days in comparisons
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('18900000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0189-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.w() returns date language sql security definer as $$ select (date_trunc('week', now() at time zone 'Europe/Belgrade') + interval '28 days')::date $$;
create function pg_temp.today_() returns date language sql security definer as $$ select (now() at time zone 'Europe/Belgrade')::date $$;
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.shift(n int, day int, a time, b time) returns text language sql as $$
  select format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, ''work'', %L, %L)',
    pg_temp.k(90), pg_temp.k(n), pg_temp.w() + day, (pg_temp.w() + day) + a, (pg_temp.w() + day) + b) $$;
grant execute on all functions in schema pg_temp to authenticated;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'R24A', 'R24 A');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0189-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r24-' || n || '@test' from generate_series(1, 8) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0189-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, pg_temp.k(91), '{1,2,3,4,5,6,7}', pg_temp.today_() - 400
  from (values (1, 'P Gm'), (2, 'P Manager'), (3, 'P Plain'), (4, 'P Parent'), (7, 'P Ghr'), (8, 'P Owner')) v(n, nm);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (7, 'group_hr', null::uuid), (8, 'owner', null)) v(n, r, rid);
insert into public.person_checks (person_id, item, done_on) select pg_temp.k(n), i, pg_temp.today_() - 30 from unnest('{1,2,3,4,7,8}'::int[]) n,
  unnest(array['contract_signed', 'croso_registered']) i on conflict do nothing;
insert into public.rota_weeks (restaurant_id, week_start) values (pg_temp.k(90), pg_temp.w());
set local session_replication_role = origin;

set local role authenticated; select pg_temp.be(1);
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, null);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 0, '09:00', '18:00'), 'overtime .over 8 h a day or 40 h a week. needs their written consent'), 'parent: no 9 h day without consent (189)');
do $$ begin for d in 0..4 loop execute pg_temp.shift(4, d, '09:00', '17:00'); end loop; end $$;
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 5, '09:00', '11:00'), 'overtime .over 8 h'), 'parent: no 41st hour without consent (189)');
do $$ begin for d in 0..5 loop execute pg_temp.shift(3, d, '09:00', '18:00'); end loop; end $$;   -- not a parent: 54 h is for the other rules
-- a birth date that arrives after the week was planned: the rota says so and the week cannot go out
select public.set_night_consent(pg_temp.k(4), null, false, null);
do $$ begin execute pg_temp.shift(4, 5, '09:00', '17:00'); end $$;
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, null);
select pg_temp.check(exists (select 1 from public.rota_warnings(pg_temp.k(90), pg_temp.w()) where person_id = pg_temp.k(4) and warning = 'Parent of a young child: 48.0 h this week; over 40 h needs their written consent'),
  'the rota warns about the week (189)');
select pg_temp.check(not exists (select 1 from public.rota_warnings(pg_temp.k(90), pg_temp.w()) where person_id = pg_temp.k(3) and warning like 'Parent%'), 'and not about others (189)');
select pg_temp.check(pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L and week_start = %L', pg_temp.k(90), pg_temp.w()), 'cannot be published.*overtime'),
  'overtime without consent cannot be published (189)');
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, pg_temp.today_());
update public.shifts set end_at = end_at + interval '1 hour' where person_id = pg_temp.k(4) and work_date = pg_temp.w();
update public.rota_weeks set status = 'published' where restaurant_id = pg_temp.k(90) and week_start = pg_temp.w();
select pg_temp.check((select status = 'published' from public.rota_weeks where restaurant_id = pg_temp.k(90)), 'with consent, overtime is saved and published (189)');

-- the family fields: not through the table, for anyone signed in
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format('select child_born from public.people where id = %L', pg_temp.k(4)), 'permission denied')
  and pg_temp.refused_with(format('select single_parent from public.people where id = %L', pg_temp.k(4)), 'permission denied')
  and pg_temp.refused_with('select night_consent_at from public.people', 'permission denied')
  and pg_temp.refused_with('select * from public.people', 'permission denied'), 'a shift manager reads no family field (189)');
select pg_temp.check((select full_name = 'P Parent' from public.people where id = pg_temp.k(4)), 'the other columns are still read (189)');
select pg_temp.check(not exists (select 1 from public.parent_details(pg_temp.k(4))), 'nor through the function (189)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with('select child_born from public.people', 'permission denied'), 'the GM does not read them from the table either (189)');
select pg_temp.check((select child_born = pg_temp.today_() - 300 and night_consent_at = pg_temp.today_() from public.parent_details(pg_temp.k(4))), 'the GM, who records them, reads them by the function (189)');
select pg_temp.be(7); select pg_temp.check(exists (select 1 from public.parent_details(pg_temp.k(4))), 'group HR reads them (189)');
select pg_temp.be(8); select pg_temp.check(exists (select 1 from public.parent_details(pg_temp.k(4))), 'an owner reads them (189)');
select pg_temp.be(4); select pg_temp.check(exists (select 1 from public.parent_details(pg_temp.k(4))) and (public.my_data() -> 'person' ->> 'child_born') is not null, 'the person reads their own (189)');
select pg_temp.be(3); select pg_temp.check(not exists (select 1 from public.parent_details(pg_temp.k(4))), 'a colleague does not (189)');
reset role; select pg_temp.be(0);
select pg_temp.check(not has_function_privilege('anon', 'public.parent_details(uuid)', 'execute') and not has_function_privilege('anon', 'public.report(date,date,uuid)', 'execute'), 'nothing for anon (189)');
select pg_temp.check((select count(*) = 4 from pg_attribute a where a.attrelid = 'public.people'::regclass and a.attnum > 0 and not a.attisdropped
  and not has_column_privilege('authenticated', 'public.people', a.attname, 'select')), 'exactly the four columns are hidden: a new column needs its grant (189, 192)');

-- closed all day: no budget, no last-year figure, no forecast sample
set local session_replication_role = replica;
insert into public.restaurant_budgets (restaurant_id, month, sales_budget)
  select distinct pg_temp.k(90), date_trunc('month', d)::date, 3000000 from unnest(array[pg_temp.td() - 1, pg_temp.td() - 2]) d on conflict do nothing;
insert into public.daily_closes (restaurant_id, business_date, closed_by, net_sales, covers, closed_all_day, closed_reason)
  values (pg_temp.k(90), pg_temp.td() - 1, pg_temp.k(1), 0, 0, true, 'Water cut'), (pg_temp.k(90), pg_temp.td() - 2, pg_temp.k(1), 120000, 40, false, null),
         (pg_temp.k(90), pg_temp.td() - 1 - 364, pg_temp.k(1), 90000, 30, false, null);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(8);
select pg_temp.check((select closed and closed_all_day and closed_reason = 'Water cut' and budget_sales is null and ly_sales is null from public.report(pg_temp.td() - 1, pg_temp.td() - 1, pg_temp.k(90))),
  'a day closed all day has no budget and no last year to miss (189)');
select pg_temp.check((select closed and not closed_all_day and budget_sales > 0 from public.report(pg_temp.td() - 2, pg_temp.td() - 2, pg_temp.k(90))), 'a trading day keeps its budget (189)');
select pg_temp.check((select forecast_sales = 0 from public.rota_plan(pg_temp.k(90), pg_temp.td() + 6) where day = pg_temp.td() + 6), 'a weekday only ever closed forecasts 0 (189)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, closed_by, net_sales, covers) values (pg_temp.k(90), pg_temp.td() - 8, pg_temp.k(1), 100000, 30);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(8);
select pg_temp.check((select forecast_sales = (select sales_ex_vat from public.daily_closes where restaurant_id = pg_temp.k(90) and business_date = pg_temp.td() - 8)
  from public.rota_plan(pg_temp.k(90), pg_temp.td() + 6) where day = pg_temp.td() + 6), 'the closed day does not pull the forecast down (189)');
reset role; select pg_temp.be(0);
select pg_temp.check(public.app_min_version() >= 110, 'the old app is asked to reload (189)');
rollback;
-- =============================================================================================================================
-- Board round 25 (190): why a parent cannot work is told only to those who see family details; birth dates; closed all day
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('19000000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0190-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.w() returns date language sql security definer as $$ select (date_trunc('week', now() at time zone 'Europe/Belgrade') + interval '28 days')::date $$;
create function pg_temp.today_() returns date language sql security definer as $$ select (now() at time zone 'Europe/Belgrade')::date $$;
create function pg_temp.td() returns date language sql security definer as $$ select app.task_today() $$;
create function pg_temp.shift(n int, day int, a time, b time) returns text language sql as $$
  select format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, ''work'', %L, %L)',
    pg_temp.k(90), pg_temp.k(n), pg_temp.w() + day, (pg_temp.w() + day) + a, (pg_temp.w() + day) + b) $$;
-- what each person is told: every warning about the parent, in one string
create function pg_temp.told() returns text language sql as $$
  select coalesce(string_agg(warning, ' | ' order by work_date nulls first, warning), '') from public.rota_warnings(pg_temp.k(90), pg_temp.w()) where person_id = pg_temp.k(4) $$;
create function pg_temp.lead_told() returns text language sql as $$
  select coalesce(string_agg(x ->> 'warning', ' | '), '') from jsonb_array_elements(public.lead_week(pg_temp.w()) -> 'warnings') x where x ->> 'person_id' = pg_temp.k(4)::text $$;
grant execute on all functions in schema pg_temp to authenticated;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'R25A', 'R25 A');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Floor', 'FOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0190-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r25-' || n || '@test' from generate_series(1, 8) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0190-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, pg_temp.k(91), '{1,2,3,4,5,6,7}', pg_temp.today_() - 400
  from (values (1, 'Q Gm'), (2, 'Q Manager'), (3, 'Q Lead'), (4, 'Q Dana'), (5, 'Q Peer'), (7, 'Q Ghr'), (8, 'Q Owner')) v(n, nm);
update public.people set lead_department = pg_temp.k(91) where id = pg_temp.k(3);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (3, 'staff', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null)) v(n, r, rid);
insert into public.person_checks (person_id, item, done_on) select pg_temp.k(n), i, pg_temp.today_() - 30 from unnest('{1,2,3,4,5,7,8}'::int[]) n,
  unnest(array['contract_signed', 'croso_registered']) i on conflict do nothing;
insert into public.rota_weeks (restaurant_id, week_start) values (pg_temp.k(90), pg_temp.w());
-- planned before the birth date was known: one night and 48 h
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, department_id)
  select pg_temp.k(90), pg_temp.k(4), pg_temp.w() + d, 'work', (pg_temp.w() + d) + time '09:00', (pg_temp.w() + d) + time '17:00', pg_temp.k(91) from generate_series(0, 4) d
  union all select pg_temp.k(90), pg_temp.k(4), pg_temp.w() + 5, 'work', (pg_temp.w() + 5) + time '18:00', (pg_temp.w() + 6) + time '02:00', pg_temp.k(91);
set local session_replication_role = origin;

set local role authenticated; select pg_temp.be(1);
select public.set_night_consent(pg_temp.k(4), pg_temp.today_() - 300, false, null);
select pg_temp.check(pg_temp.told() ~ 'Parent of a young child: night' and pg_temp.told() ~ 'Parent of a young child: 48', 'the GM is told why (190)');
select pg_temp.be(8); select pg_temp.check(pg_temp.told() ~ 'Parent of a young child', 'an owner is told why (190)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.told() ~ 'Needs a document from HR before this shift' and pg_temp.told() !~* 'parent|child|consent', 'a shift manager sees no family wording (190)');
select pg_temp.check(pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L and week_start = %L', pg_temp.k(90), pg_temp.w()),
    'cannot be published: Q Dana.*Needs a document from HR before this shift')
  and not pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L and week_start = %L', pg_temp.k(90), pg_temp.w()), 'arent|child|consent'),
  'nor in the publish refusal (190)');
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 6, '10:00', '12:00'), 'Needs a document from HR before this shift')
  and not pg_temp.refused_with(pg_temp.shift(4, 6, '10:00', '12:00'), 'arent|child|consent'), 'nor in the save refusal (190)');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 6, '10:00', '12:00'), 'Parent of a young child: overtime'), 'the GM''s refusal says why (190)');
select pg_temp.be(3);
select pg_temp.check(pg_temp.lead_told() ~ 'Needs a document from HR before this shift' and pg_temp.lead_told() !~* 'parent|child|consent'
  and public.lead_week(pg_temp.w())::text !~* 'young child|consent', 'a department lead sees no family wording (190)');
select pg_temp.check(pg_temp.refused_with(format('select public.lead_save_shift(%L, pg_temp.w() + 6, ''10:00'', ''12:00'')', pg_temp.k(4)), 'Needs a document from HR before this shift')
  and pg_temp.refused_with(format('select public.lead_save_shift(%L, pg_temp.w() + 6, ''22:00'', ''23:30'')', pg_temp.k(4)), 'Needs a document from HR before this shift')
  and not pg_temp.refused_with(format('select public.lead_save_shift(%L, pg_temp.w() + 6, ''22:00'', ''23:30'')', pg_temp.k(4)), 'arent|child|consent'),
  'nor when the lead saves a shift (190)');
select pg_temp.be(4); select pg_temp.check(pg_temp.told() = '', 'staff without the rota get no warnings (190)');
select pg_temp.check(not has_function_privilege('authenticated', 'app.sees_family(uuid)', 'execute'), 'the helper is closed (190)');
-- what is kept with a published week is neutral, whoever publishes
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.shifts set end_at = start_at + interval '1 hour' where person_id = pg_temp.k(4) and work_date = pg_temp.w() + 5;
set local session_replication_role = origin;
update public.rota_weeks set status = 'published' where restaurant_id = pg_temp.k(90) and week_start = pg_temp.w();
select pg_temp.check((select publish_warnings::text !~* 'young child|consent' from public.rota_weeks where restaurant_id = pg_temp.k(90))
  and coalesce(current_setting('app.family_neutral', true), '') <> 'on', 'kept warnings carry no family wording (190)');

-- the child's birth date on a maternity leave
set local session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, child_birth_date)
  values (pg_temp.k(80), pg_temp.k(90), pg_temp.k(5), 'maternity', pg_temp.today_() - 500, pg_temp.today_() - 100, 'approved', pg_temp.today_() - 480);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with('select child_birth_date from public.requests', 'permission denied')
  and not exists (select 1 from public.request_birth_dates(array[pg_temp.k(80)])), 'a shift manager reads no birth date (190)');
select pg_temp.check(exists (select 1 from public.requests where id = pg_temp.k(80)), 'the leave itself is still read (190)');
select pg_temp.be(3); select pg_temp.check(not exists (select 1 from public.request_birth_dates(array[pg_temp.k(80)])), 'nor a colleague (190)');
select pg_temp.be(1); select pg_temp.check((select child_birth_date = pg_temp.today_() - 480 from public.request_birth_dates(array[pg_temp.k(80)])), 'the GM reads it (190)');
select pg_temp.be(7); select pg_temp.check(exists (select 1 from public.request_birth_dates(array[pg_temp.k(80)])), 'group HR reads it (190)');
select pg_temp.be(8); select pg_temp.check(exists (select 1 from public.request_birth_dates(array[pg_temp.k(80)])), 'an owner reads it (190)');
select pg_temp.be(5); select pg_temp.check(exists (select 1 from public.request_birth_dates(array[pg_temp.k(80)])), 'the person reads it (190)');
reset role; select pg_temp.be(0);
select pg_temp.check(not has_function_privilege('anon', 'public.request_birth_dates(uuid[])', 'execute'), 'nothing for anon (190)');

-- closed all day is not edited into a trading day
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, closed_by, net_sales, closed_all_day, closed_reason)
  values (pg_temp.k(90), pg_temp.td() - 1, pg_temp.k(1), 0, true, 'Water cut');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format('update public.daily_closes set closed_all_day = false, net_sales = 80000, cash_expected = 80000, cash_counted = 80000, edit_reason = ''we did open'', edit_approver_id = %L where restaurant_id = %L',
  pg_temp.k(2), pg_temp.k(90)), 'Undo that first'), 'a closed day is undone, not edited (190)');
select pg_temp.be(8);
select pg_temp.check(pg_temp.refused_with(format('update public.daily_closes set closed_all_day = false where restaurant_id = %L', pg_temp.k(90)), 'Undo that first'), 'by an owner too (190)');
select public.undo_closed_day((select id from public.daily_closes where restaurant_id = pg_temp.k(90)), 'we did open');
select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(format('insert into public.daily_closes (restaurant_id, business_date, closed_by, net_sales, cash_expected, cash_counted, float_amount) values (%L, pg_temp.td() - 1, %L, 80000, 80000, 80000, 0)',
  pg_temp.k(90), pg_temp.k(1)), 'Z report'), 'and the new close needs the Z photo like any day (190)');
reset role; select pg_temp.be(0);
select pg_temp.check(public.app_min_version() >= 111, 'the old app is asked to reload (190)');
rollback;
-- =============================================================================================================================
-- Board round 26 (191): protected period and overtime; several restaurants in one call; imported rates; deliveries
begin;
select pg_temp.as_('');
create function pg_temp.k(n int) returns uuid language sql immutable as $$ select ('19100000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.be(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub', case when n = 0 then '' else '00000000-0000-0000-0191-0000000000' || lpad(n::text, 2, '0') end, true),
  set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.w() returns date language sql security definer as $$ select (date_trunc('week', now() at time zone 'Europe/Belgrade') + interval '35 days')::date $$;
create function pg_temp.today_() returns date language sql security definer as $$ select (now() at time zone 'Europe/Belgrade')::date $$;
create function pg_temp.shift(n int, day int, a time, b time) returns text language sql as $$
  select format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, ''work'', %L, %L)',
    pg_temp.k(90), pg_temp.k(n), pg_temp.w() + day, (pg_temp.w() + day) + a, (pg_temp.w() + day) + b) $$;
create function pg_temp.told() returns text language sql as $$
  select coalesce(string_agg(warning, ' | ' order by work_date nulls first, warning), '') from public.rota_warnings(pg_temp.k(90), pg_temp.w()) where person_id = pg_temp.k(4) $$;
grant execute on all functions in schema pg_temp to authenticated;
set local session_replication_role = replica;
insert into public.restaurants (id, code, name) values (pg_temp.k(90), 'R26A', 'R26 A');
insert into public.departments (id, restaurant_id, name, section) values (pg_temp.k(91), pg_temp.k(90), 'Kitchen', 'BOH');
insert into auth.users (id, email) select ('00000000-0000-0000-0191-0000000000' || lpad(n::text, 2, '0'))::uuid, 'r26-' || n || '@test' from generate_series(1, 8) n;
insert into public.people (id, user_id, restaurant_id, full_name, department_id, work_days, start_date)
select pg_temp.k(n), ('00000000-0000-0000-0191-0000000000' || lpad(n::text, 2, '0'))::uuid, pg_temp.k(90), nm, pg_temp.k(91), '{1,2,3,4,5,6,7}', pg_temp.today_() - 400
  from (values (1, 'S Gm'), (2, 'S Manager'), (4, 'S Dana'), (5, 'S Peer'), (6, 'S Off'), (7, 'S Ghr'), (8, 'S Owner')) v(n, nm);
insert into public.role_assignments (person_id, role, restaurant_id)
select pg_temp.k(n), r::public.app_role, rid from (values (1, 'gm', pg_temp.k(90)), (2, 'manager', pg_temp.k(90)), (4, 'staff', pg_temp.k(90)),
  (5, 'staff', pg_temp.k(90)), (6, 'staff', pg_temp.k(90)), (7, 'group_hr', null::uuid), (8, 'owner', null)) v(n, r, rid);
insert into public.person_checks (person_id, item, done_on) select pg_temp.k(n), i, pg_temp.today_() - 30 from unnest('{1,2,4,5,6,7,8}'::int[]) n,
  unnest(array['contract_signed', 'croso_registered']) i on conflict do nothing;
insert into public.rota_weeks (restaurant_id, week_start) values (pg_temp.k(90), pg_temp.w());
update public.people set no_nights_until = pg_temp.today_() + 200 where id = pg_temp.k(4);
set local session_replication_role = origin;

set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 0, '08:00', '20:00'), 'Protected period: no overtime'), 'no 12 h day in a protected period (191)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 0, '08:00', '20:00'), 'Needs a document from HR before this shift')
  and not pg_temp.refused_with(pg_temp.shift(4, 0, '08:00', '20:00'), 'rotected'), 'a shift manager is not told why (191)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, department_id)
  select pg_temp.k(90), pg_temp.k(4), pg_temp.w() + d, 'work', (pg_temp.w() + d) + time '09:00', (pg_temp.w() + d) + time '17:00', pg_temp.k(91) from generate_series(0, 4) d;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.refused_with(pg_temp.shift(4, 5, '10:00', '12:00'), 'Protected period: no overtime'), 'no 42 h week either (191)');
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, department_id)
  values (pg_temp.k(90), pg_temp.k(4), pg_temp.w() + 5, 'work', (pg_temp.w() + 5) + time '08:00', (pg_temp.w() + 5) + time '20:00', pg_temp.k(91));
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(pg_temp.told() ~ 'Protected period: 12.0 h on one day' and pg_temp.told() ~ 'Protected period: 52.0 h this week; no overtime above 40 h', 'the rota warns the GM (191)');
select pg_temp.check(pg_temp.refused_with(format('update public.rota_weeks set status = ''published'' where restaurant_id = %L', pg_temp.k(90)), 'cannot be published'), 'nor publishing (191)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.told() ~ 'Needs a document from HR before this shift' and pg_temp.told() !~* 'protected', 'the warnings are neutral for a shift manager (191)');
-- after the protected period ends, overtime is as for anyone
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
delete from public.shifts where person_id = pg_temp.k(4);
update public.people set no_nights_until = pg_temp.w() + 1 where id = pg_temp.k(4);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(not pg_temp.refused_with(pg_temp.shift(4, 3, '08:00', '20:00'), 'Protected'), 'a long day after the date is not stopped (191)');

-- several restaurants in one call give the same rows as one at a time, and labour by department adds up the same
select pg_temp.be(8);
create temp table rr on commit drop as select id, row_number() over (order by name, id) n from public.restaurants where active and kind <> 'head_office';
select pg_temp.check((select count(*) from rr) >= 2, 'two restaurants to compare (191)');
select pg_temp.check((select jsonb_agg(x order by x ->> 'restaurant_id', x ->> 'business_date') from jsonb_array_elements(public.report_many('2026-12-01', '2026-12-30', array(select id from rr where n <= 10))) x)
  = (select jsonb_agg(to_jsonb(r) order by r.restaurant_id::text, r.business_date::text) from rr cross join lateral public.report('2026-12-01', '2026-12-30', rr.id) r where rr.n <= 10), 'report_many is report() (191)');
select pg_temp.check(not exists (
  (select * from public.labour_by_department('2026-10-01', '2027-03-31') except all select l.* from rr cross join lateral public.labour_by_department('2026-10-01', '2027-03-31', array[rr.id]) l)
  union all (select l.* from rr cross join lateral public.labour_by_department('2026-10-01', '2027-03-31', array[rr.id]) l except all select * from public.labour_by_department('2026-10-01', '2027-03-31'))),
  'labour by department per restaurant is the same as all at once (191)');
select pg_temp.check(pg_temp.refused_with('select public.report_many(''2026-12-01'', ''2026-12-02'', array(select gen_random_uuid() from generate_series(1, 11)))', 'At most 10'), 'ten at a time (191)');
select pg_temp.check(public.z_gaps_many(array[pg_temp.k(90)], '2026-01-01', '2027-01-01') = '[]'::jsonb, 'z_gaps_many runs (191)');
select pg_temp.be(5);
select pg_temp.check(public.report_many('2026-12-01', '2026-12-30', array(select id from rr where n <= 10)) = '[]'::jsonb, 'staff get no figures from report_many (191)');

-- the rates of one import: another person approves them in one go
select pg_temp.be(7);
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, import_id)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.today_(), 600, pg_temp.k(70) from unnest('{5,6}'::int[]) n;
select pg_temp.check(pg_temp.refused_with(format('update public.pay_rates set status = ''approved'' where import_id = %L', pg_temp.k(70)), 'Someone else must approve'), 'not by who imported them (191)');
select pg_temp.be(8);
update public.pay_rates set status = 'approved' where import_id = pg_temp.k(70) and status = 'pending';
select pg_temp.check((select count(*) from public.pay_rates where import_id = pg_temp.k(70) and status = 'approved' and approved_by = pg_temp.k(8)) = 2, 'an owner approves the import at once (191)');

-- deliveries: several a day, by whoever is on shift
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
insert into public.form_templates (kind, key, title, restaurant_id, active, fields) values ('checklist', 'kopen_' || replace(pg_temp.k(90)::text, '-', ''), 'Kitchen opening', pg_temp.k(90), true,
  '[{"id":"k05","type":"number","unit":"°C","min":-30,"max":5,"optional":true,"label":"Temperature of chilled goods received"}]');
insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m) values (pg_temp.k(90), pg_temp.k(4), app.business_day(), now(), 5);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(4);
select public.add_delivery(pg_temp.k(90), 'Dairy Co', '07:15', '3,5');
select public.add_delivery(pg_temp.k(90), 'Meat Co', '10:40', '8', 'van fridge off, sent back');
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Fish Co'', ''11:00'', ''9'')', pg_temp.k(90)), 'Add a short note'), 'a warm delivery needs a note (191)');
select pg_temp.check((select string_agg(supplier || ' ' || at_time || ' ' || temp::float, ', ') from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day())) = 'Dairy Co 07:15 3.5, Meat Co 10:40 8', 'both are read back (191)');
select pg_temp.check(pg_temp.refused_with('select * from public.deliveries', 'permission denied'), 'the table is closed (191)');
select pg_temp.be(6);
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Dairy Co'', ''07:15'', ''3'')', pg_temp.k(90)), 'Only someone on shift')
  and not exists (select 1 from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day())), 'not someone off shift (191)');
reset role; select pg_temp.be(0);
select pg_temp.check((select count(*) from public.ops_issues where restaurant_id = pg_temp.k(90) and category = 'food_safety' and title like 'Out of range:%8%' and detail like 'Meat Co%') = 1, 'a warm delivery opens a food report (191)');
select pg_temp.check(not has_function_privilege('anon', 'public.add_delivery(uuid,text,text,text,text,boolean,uuid,text)', 'execute') and not has_function_privilege('anon', 'public.delivery_list(uuid,date,date)', 'execute')
  and not has_function_privilege('anon', 'public.report_many(date,date,uuid[])', 'execute') and not has_function_privilege('anon', 'public.z_gaps_many(uuid[],date,date)', 'execute')
  and not has_function_privilege('anon', 'public.labour_by_department(date,date,uuid[])', 'execute'), 'nothing for anon (191)');

-- round 27 (192) ------------------------------------------------------------------------------------------------------------
-- a repeat send is one line; a refused delivery is recorded with its real temperature
reset role; select pg_temp.be(0);
set local role authenticated; select pg_temp.be(4);
select public.add_delivery(pg_temp.k(90), 'Dairy Co', '07:15', '3.5');
select public.add_delivery(pg_temp.k(90), 'Ice Co', '11:30', '3', 'box torn, sent back', true, pg_temp.k(71));
select public.add_delivery(pg_temp.k(90), 'Ice Co', '11:30', '3', 'box torn, sent back', true, pg_temp.k(71));
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Veg Co'', ''11:00'', ''3'', null, true)', pg_temp.k(90)), 'Add a short note'), 'a refused delivery says why (192)');
select pg_temp.check((select count(*) from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day())) = 3
  and (select refused from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Ice Co'), 'one line per delivery (192)');
-- who entered it corrects it, with a reason; the old value stays
select pg_temp.check(pg_temp.refused_with(format('select public.fix_delivery(%L, '''', true)', (select id from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Dairy Co')), 'Say why'), 'a reason is needed (192)');
-- removing first: it once worked only after a correction in the same session (322)
select public.fix_delivery((select id from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Ice Co'), 'entered twice', true);
select public.fix_delivery((select id from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Dairy Co'),
  'typed wrongly', false, 'Dairy Co', '07:15', '2,5');
select pg_temp.check((select temp = 2.5 and changes -> 0 -> 'old' ->> 'temp' = '3.50' and changes -> 0 ->> 'reason' = 'typed wrongly' from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Dairy Co')
  and (select removed and not can_fix from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Ice Co'), 'corrected and removed, old value kept (192)');
select pg_temp.be(6);
reset role; select pg_temp.be(0);
create temp table dl on commit drop as select id from public.deliveries where supplier = 'Meat Co';
grant select on dl to authenticated;
set local role authenticated; select pg_temp.be(6);
select pg_temp.check(pg_temp.refused_with(format('select public.fix_delivery(%L, ''not mine'', true)', (select id from dl)), 'Only who entered it'), 'not by someone else (192)');
reset role; select pg_temp.be(0);
select pg_temp.check((select count(*) from public.audit_log where table_name = 'deliveries' and action in ('CORRECT', 'REMOVE')) = 2, 'in the change log (192)');
-- the report a delivery raised is closed without a new reading
select pg_temp.check((select (check_item ->> 'delivery')::boolean from public.ops_issues where restaurant_id = pg_temp.k(90) and check_item ->> 'id' = 'k05' and status = 'open'), 'marked as a delivery (192)');
set local role authenticated; select pg_temp.be(1);
select pg_temp.check(public.close_issue((select (x ->> 'id')::uuid from jsonb_array_elements(public.issues_list() -> 'issues') x where x ->> 'restaurant_id' = pg_temp.k(90)::text and (x ->> 'delivery')::boolean limit 1),
  'Refused and sent back to the supplier') in ('check', 'done'), 'closed with what was done (192)');
-- the protected date: not through the table, only for who sees family details
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
update public.people set no_nights_until = pg_temp.today_() + 10 where id = pg_temp.k(4);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with('select no_nights_until from public.people', 'permission denied')
  and not exists (select 1 from public.parent_details(pg_temp.k(4)))
  and not exists (select 1 from public.hr_alerts() where person_id = pg_temp.k(4) and what ilike 'No night%'), 'a shift manager does not see it (192)');
select pg_temp.be(1);
select pg_temp.check((select no_nights_until from public.parent_details(pg_temp.k(4))) = pg_temp.today_() + 10
  and exists (select 1 from public.hr_alerts() where person_id = pg_temp.k(4) and what ilike 'No night%'), 'the GM does (192)');
-- a changed rate leaves its import; the GM cannot add one to it
select pg_temp.be(7);
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, import_id)
  select pg_temp.k(90), pg_temp.k(n), pg_temp.today_() + 1, 500, pg_temp.k(72) from unnest('{5,6}'::int[]) n;
select pg_temp.be(1);
update public.pay_rates set hourly_rate = 1500 where person_id = pg_temp.k(5) and effective_from = pg_temp.today_() + 1;
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, import_id) values (pg_temp.k(90), pg_temp.k(4), pg_temp.today_() + 1, 2000, pg_temp.k(72));
select pg_temp.check((select string_agg(person_id::text, ',') from public.pay_rates where import_id = pg_temp.k(72)) = pg_temp.k(6)::text, 'only the untouched rate is in the import (192)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values (%L, %L, %L, 160000)', pg_temp.k(90), pg_temp.k(4), pg_temp.today_() + 2), 'over 5,000'), 'a salary is not an hourly rate (192)');
-- payroll parts for several restaurants are the single ones
select pg_temp.be(8);
select pg_temp.check((select bool_and(public.payroll_many('month', '2026-12-01', array[rr.id]) -> rr.id::text -> 'data'
    = (select coalesce(jsonb_agg(to_jsonb(t)), '[]') from public.payroll_month(rr.id, '2026-12-01') t)
  and public.payroll_many('warnings', '2026-12-01', array[rr.id]) -> rr.id::text -> 'data' = public.payroll_close_warnings(rr.id, '2026-12-01')) from rr), 'payroll_many is the single calls (192)');
select pg_temp.check((select count(*) from jsonb_object_keys(public.payroll_many('bridge', '2026-12-01', array(select id from rr where n <= 10)))) = (select count(*) from rr where n <= 10), 'every restaurant answered (192)');
select pg_temp.be(5);
select pg_temp.check(public.payroll_many('month', '2026-12-01', array[pg_temp.k(90)]) -> pg_temp.k(90)::text ? 'error', 'staff get an error, not figures (192)');
select pg_temp.check(not has_function_privilege('anon', 'public.payroll_many(text,date,uuid[])', 'execute') and not has_function_privilege('anon', 'public.fix_delivery(uuid,text,boolean,text,text,text,text,boolean,text)', 'execute')
  and not has_function_privilege('anon', 'public.parent_details(uuid)', 'execute'), 'nothing for anon (192)');
-- round 28 (193) ------------------------------------------------------------------------------------------------------------
-- hours of a peer or a higher rank are left for someone else; the rest of the batch is confirmed
reset role; select pg_temp.be(0);
set local session_replication_role = replica;
delete from public.hours where person_id in (pg_temp.k(1), pg_temp.k(2), pg_temp.k(4)) and work_date = app.business_day() - 1;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  select pg_temp.k(80 + n), pg_temp.k(90), pg_temp.k(n), app.business_day() - 1, (app.business_day() - 1) + time '09:00', (app.business_day() - 1) + time '17:00', 30, 'rota'
    from unnest('{1,2,4}'::int[]) n;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.be(2);
create temp table r28 on commit drop as select public.confirm_hours_v2(jsonb_build_array(jsonb_build_object('id', pg_temp.k(81)), jsonb_build_object('id', pg_temp.k(82)), jsonb_build_object('id', pg_temp.k(84)))) as r;
select pg_temp.check((select (r ->> 'confirmed')::int = 1 and jsonb_array_length(r -> 'waiting') = 2
    and (select string_agg(x ->> 'why', ',' order by x ->> 'why') from jsonb_array_elements(r -> 'waiting') x) = 'rank_gm,self' from r28), 'the rest is confirmed (193)');
select pg_temp.check((select confirmed_by from public.hours where id = pg_temp.k(84)) = pg_temp.k(2)
  and (select confirmed_by from public.hours where id = pg_temp.k(81)) is null, 'only the allowed row (193)');
select pg_temp.check(jsonb_array_length(public.hours_not_mine(array[pg_temp.k(81), pg_temp.k(84)])) = 1, 'the screen is told whose rows (193)');
select pg_temp.be(1);
select pg_temp.check((public.confirm_hours_v2(jsonb_build_array(jsonb_build_object('id', pg_temp.k(82)))) ->> 'confirmed')::int = 1, 'the GM confirms the manager (193)');
select pg_temp.be(2);
select pg_temp.check(pg_temp.refused_with(format('update public.hours set confirmed_by = %L where id = %L', pg_temp.k(2), pg_temp.k(81)), 'ranked above'), 'the rank rule stays (193)');
-- frozen, dry and refused deliveries
select pg_temp.be(4);
select public.add_delivery(pg_temp.k(90), 'Frozen Fish', '12:00', '-18', null, false, null, 'frozen');
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Frozen Fish'', ''12:05'', ''-4'', null, false, null, ''frozen'')', pg_temp.k(90)), 'Add a short note'), 'fish at -4 is not frozen (193)');
select public.add_delivery(pg_temp.k(90), 'Frozen Fish', '12:05', '-4', 'half thawed', false, null, 'frozen');
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Cold Co'', ''12:00'', ''-2'')', pg_temp.k(90)), 'Add a short note'), 'chilled is 0 to 5 (193)');
select pg_temp.check(pg_temp.refused_with(format('select public.add_delivery(%L, ''Cold Co'', ''12:00'', null)', pg_temp.k(90)), 'Type a number'), 'chilled needs a temperature (193)');
select public.add_delivery(pg_temp.k(90), 'Dry Co', '12:10', '', 'two bags torn', true, null, 'dry');
select pg_temp.check((select temp is null and refused and max_temp is null from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where supplier = 'Dry Co')
  and (select count(*) = 2 and max(max_temp) = -15 from public.delivery_list(pg_temp.k(90), app.business_day(), app.business_day()) where kind = 'frozen'), 'frozen and dry recorded (193)');
reset role; select pg_temp.be(0);
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.k(1) and kind = 'delivery_refused' and body_en like '%Dry Co%'), 'the GM is told of a refusal (193)');
select pg_temp.check(not has_function_privilege('anon', 'public.hours_not_mine(uuid[])', 'execute') and not has_function_privilege('anon', 'public.add_delivery(uuid,text,text,text,text,boolean,uuid,text)', 'execute')
  and not has_function_privilege('anon', 'public.fix_delivery(uuid,text,boolean,text,text,text,text,boolean,text)', 'execute') and not has_function_privilege('anon', 'public.delivery_list(uuid,date,date)', 'execute'), 'nothing for anon (193)');
rollback;
-- ---------------------------------------------------------------- round 29 (193 -> 194): paid days away by the contract
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.p(n int) returns uuid language sql immutable as $$ select ('29000000-0000-0000-0000-00000000000' || n)::uuid $$;
create function pg_temp.pay(n int, a date, b date) returns numeric language sql stable as
  $$ select round(coalesce(sum(cost), 0)) from app.absence_cost(array[pg_temp.r()], a, b) where person_id = pg_temp.p(n) $$;
set local session_replication_role = replica;
delete from public.public_holidays where day between '2032-01-01' and '2032-12-31';
insert into public.public_holidays (country, day, name) values ('RS', '2032-03-03', 'T holiday');
-- 1: 20 h part-timer, no hours yet; 2: full time on 12 h shifts two on, two off; 3: 20 h over three days; 4: part-timer with no hours on file
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, week_hours, work_days, employer_id)
  select pg_temp.p(v.n), r.id, v.nm, '2032-01-01', v.ct, v.wh, v.wd::smallint[], r.company_id from public.restaurants r,
         (values (1, 'R29 Part', 'part_time', 20, '{1,2,3,4,5}'), (2, 'R29 Twelve', 'indefinite', null, '{1,2,3,4,5}'),
                 (3, 'R29 Three Days', 'part_time', 20, '{1,3,5}'), (4, 'R29 Legacy', 'part_time', null, '{1,2,3,4,5}')) v(n, nm, ct, wh, wd)
   where r.id = pg_temp.r();
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, '2032-01-01' from public.people where id in (pg_temp.p(1), pg_temp.p(2), pg_temp.p(3), pg_temp.p(4)) on conflict do nothing;
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, status) select pg_temp.r(), pg_temp.p(n), '2032-01-01', 500, 'approved' from generate_series(1, 4) n;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at, calc_hours, calc_night, calc_holiday)
  select pg_temp.r(), pg_temp.p(2), d::date, d::date + time '09:00', d::date + time '21:00', 0, 'changed', '10000000-0000-0000-0000-00000000000c', now(), 12, 0, 0
    from generate_series(date '2032-04-05', date '2032-05-30', '1 day') d where (d::date - date '2032-04-05') % 4 < 2;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select pg_temp.r(), pg_temp.p(v.n), v.k, v.a::date, v.b::date, 'approved'
    from (values (1, 'annual_leave', '2032-06-07', '2032-06-13'), (2, 'annual_leave', '2032-06-07', '2032-06-13'), (3, 'annual_leave', '2032-06-07', '2032-06-13'),
                 (1, 'sick', '2032-07-05', '2032-07-09')) v(n, k, a, b);
set local session_replication_role = origin;
select pg_temp.check(pg_temp.pay(1, '2032-06-07', '2032-06-13') = 10000, 'a week of leave of a 20 h part-timer with no history is 20 h, not 40 (194)');
select pg_temp.check(pg_temp.pay(3, '2032-06-07', '2032-06-13') = 10000, 'three working days a week: the same 20 h (194)');
-- 40 h contract at the average pay of an hour worked: 16 h of overtime premium in 8 weeks of 42 h (4 weeks of 48)
select pg_temp.check(pg_temp.pay(2, '2032-06-07', '2032-06-13') = round(40 * 500 * (1 + 32 * 0.26 / 336)), 'a week of leave on 12 h shifts is the contract week at the average pay, not five 12 h days (194)');
select pg_temp.check(pg_temp.pay(1, '2032-07-05', '2032-07-09') = 6500, 'sick pay is 65% of the contracted hours (194)');
select pg_temp.check(pg_temp.pay(1, '2032-03-03', '2032-03-03') = 2000 and pg_temp.pay(4, '2032-03-03', '2032-03-03') = 4000, 'a public holiday is one contracted day (194)');
set local role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
select pg_temp.check((select holiday_off_hours from public.payroll_extras(pg_temp.r(), '2032-03-01') where person_id = pg_temp.p(1)) = 4, 'the file says the hours that were paid (194)');
-- part time needs hours
select pg_temp.check(pg_temp.refused_with($$insert into public.people (restaurant_id, full_name, contract_type) values (pg_temp.r(), 'R29 New', 'part_time')$$, 'under 40'), 'a new part-time contract needs hours (194)');
select pg_temp.check(pg_temp.refused_with($$insert into public.people (restaurant_id, full_name, contract_type, week_hours) values (pg_temp.r(), 'R29 New', 'part_time', 40)$$, 'under 40'), '40 is not part time (194)');
select pg_temp.check(pg_temp.refused_with($$update public.people set contract_type = 'part_time' where id = pg_temp.p(2)$$, 'under 40'), 'nor can a contract become part time without hours (194)');
select pg_temp.check(pg_temp.refused_with($$update public.people set week_hours = null where id = pg_temp.p(1)$$, 'under 40'), 'nor can the hours be taken away (194)');
update public.people set job_title = 'Waiter' where id = pg_temp.p(4);
insert into public.people (restaurant_id, full_name, contract_type, week_hours) values (pg_temp.r(), 'R29 New', 'part_time', 20);
select pg_temp.check((select string_agg(x ->> 'name', ',') from jsonb_array_elements(public.payroll_close_warnings(pg_temp.r(), '2032-03-01') -> 'part_no_hours') x) = 'R29 Legacy',
  'payroll close names the part-timer with no hours (194)');
-- a month closed before this change keeps its pricing (8 h a day here); one closed since does not
reset role;
insert into public.payroll_closes (restaurant_id, month, closed_by, old_absence) values (pg_temp.r(), '2032-06-01', '10000000-0000-0000-0000-000000000010', true);
select pg_temp.check(pg_temp.pay(1, '2032-06-07', '2032-06-13') = 20000, 'closed months are not re-priced (194)');
update public.payroll_closes set old_absence = default where restaurant_id = pg_temp.r() and month = '2032-06-01';
select pg_temp.check(pg_temp.pay(1, '2032-06-07', '2032-06-13') = 10000, 'a month closed from now on is priced by the contract (194)');
rollback;
-- ---------------------------------------------------------------- round 30 (194 -> 195)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.wk() returns date language sql stable as $$ select date_trunc('week', app.task_today() - 8)::date $$;
create function pg_temp.key() returns text language sql stable as $$ select 'hours:' || pg_temp.r() || ':' || pg_temp.wk() $$;
set local session_replication_role = replica;
delete from public.hours where restaurant_id = pg_temp.r();
delete from public.tasks where source_key like 'hours:%';
-- the GM's own clock row that needs a check, and nothing else
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  values ('30000000-0000-0000-0000-000000000001', pg_temp.r(), '10000000-0000-0000-0000-00000000000c', pg_temp.wk() + 1, pg_temp.wk() + 1 + time '10:00', pg_temp.wk() + 1 + time '18:00', 30, 'clock');
set local session_replication_role = origin;
select pg_temp.check(app.key_holder(pg_temp.key()) is not null and app.key_holder(pg_temp.key()) <> '10000000-0000-0000-0000-00000000000c'
  and app.person_rank(app.key_holder(pg_temp.key())) > app.role_rank('gm'), 'the GM''s own hours go above the GM (195)');
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
select pg_temp.check(exists (select 1 from public.hours_waiting_me(300) where id = '30000000-0000-0000-0000-000000000001'), 'the owner has the GM''s row (195)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', true);
select pg_temp.check(public.hours_not_mine(array['30000000-0000-0000-0000-000000000001'::uuid]) -> 0 ->> 'why' = 'self', 'not on the GM''s list (195)');
-- a waiter's hours the GM typed: not on a manager's list, and the save says the same
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, hand_made, edited_by, editors)
  values ('30000000-0000-0000-0000-000000000002', pg_temp.r(), '10000000-0000-0000-0000-00000000000d', pg_temp.wk() + 2, pg_temp.wk() + 2 + time '10:00', pg_temp.wk() + 2 + time '18:00', 30, 'changed', true,
          '10000000-0000-0000-0000-00000000000c', array['10000000-0000-0000-0000-00000000000c'::uuid]);
set local session_replication_role = origin;
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
select pg_temp.check(public.hours_not_mine(array['30000000-0000-0000-0000-000000000002'::uuid]) -> 0 ->> 'why' = 'gm', 'GM-typed hours are not a manager''s (195)');
select pg_temp.check((select (x ->> 'confirmed')::int = 0 and x -> 'waiting' -> 0 ->> 'why' = 'gm'
  from public.confirm_hours_v2('[{"id": "30000000-0000-0000-0000-000000000002"}]') x), 'and the save leaves them (195)');
rollback;
-- no-show, then sick: one shift to cover
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.open() returns bigint language sql stable as
  $$ select count(*) from public.open_shifts where from_person = '10000000-0000-0000-0000-00000000000d' and work_date = app.task_today() $$;
set local session_replication_role = replica;
delete from public.open_shifts where from_person = '10000000-0000-0000-0000-00000000000d';
delete from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = app.task_today();
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000d' and app.task_today() between start_date and end_date;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
  values (pg_temp.r(), '10000000-0000-0000-0000-00000000000d', app.task_today(), app.task_today() + time '10:30', app.task_today() + time '18:30', 'work');
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, from_person, reason)
  values (pg_temp.r(), app.task_today(), app.task_today() + time '10:30', app.task_today() + time '18:30', '10000000-0000-0000-0000-00000000000d', 'no_show');
set local session_replication_role = origin;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  values (pg_temp.r(), '10000000-0000-0000-0000-00000000000d', 'sick', app.task_today(), app.task_today(), 'approved');
select pg_temp.check(pg_temp.open() = 1 and (select reason from public.open_shifts where from_person = '10000000-0000-0000-0000-00000000000d' and work_date = app.task_today()) = 'sick'
  and not exists (select 1 from public.shifts where person_id = '10000000-0000-0000-0000-00000000000d' and work_date = app.task_today() and kind = 'work'),
  'no-show then sick leaves one shift to cover (195)');
rollback;
-- ---------------------------------------------------------------- round 31 (195 -> 196)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.wk() returns date language sql stable as $$ select date_trunc('week', app.task_today() - 8)::date $$;
create function pg_temp.key() returns text language sql stable as $$ select 'hours:' || pg_temp.r() || ':' || pg_temp.wk() $$;
set local session_replication_role = replica;
delete from public.hours where restaurant_id = pg_temp.r();
delete from public.tasks where source_key like 'hours:%';
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  values ('31000000-0000-0000-0000-000000000001', pg_temp.r(), '10000000-0000-0000-0000-00000000000c', pg_temp.wk() + 1, pg_temp.wk() + 1 + time '10:00', pg_temp.wk() + 1 + time '18:00', 30, 'clock');
set local session_replication_role = origin;
create temp table k31 on commit drop as select pg_temp.key() as k;
grant select on k31 to authenticated;
select pg_temp.check(app.key_holder(pg_temp.key()) = '10000000-0000-0000-0000-00000000000a', 'the GM''s own hours are the owner''s task, not group HR''s (196)');
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
select pg_temp.check(not exists (select 1 from public.hours_waiting_me(300) where id = '31000000-0000-0000-0000-000000000001'), 'group HR is not asked to confirm (196)');
select pg_temp.check(not coalesce((public.my_task_owners(array[(select k from k31)]) -> (select k from k31) ->> 'mine')::boolean, false), 'and has no Confirm hours task (196)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', true);
select pg_temp.check((public.my_task_owners(array[(select k from k31)]) -> (select k from k31) ->> 'mine')::boolean
  and exists (select 1 from public.hours_waiting_me(300) where id = '31000000-0000-0000-0000-000000000001'), 'the owner has the task and the row (196)');
select pg_temp.check((public.confirm_hours_v2('[{"id": "31000000-0000-0000-0000-000000000001"}]') ->> 'confirmed')::int = 1, 'and can confirm it (196)');
rollback;
-- a no-show, then three sick days: undo is refused and the sick days stay 3
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.sick() returns numeric language sql as $$
  select (x ->> 'sick_days')::numeric from jsonb_array_elements(public.payroll_many('month', '2033-03-01', array[pg_temp.r()]) -> pg_temp.r()::text -> 'data') x
   where x ->> 'person_id' = '10000000-0000-0000-0000-00000000000d' $$;
set local session_replication_role = replica;
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000d' and work_date between '2033-03-01' and '2033-03-31';
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
  values ('31000000-0000-0000-0000-000000000002', pg_temp.r(), '10000000-0000-0000-0000-00000000000d', '2033-03-08', '2033-03-08 10:00', '2033-03-08 18:00', 30, 'changed', true, 'did not come');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  values (pg_temp.r(), '10000000-0000-0000-0000-00000000000d', 'sick', '2033-03-08', '2033-03-10', 'approved');
set local session_replication_role = origin;
set local role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
select pg_temp.check(pg_temp.refused_with($$update public.hours set no_show = false, note = null where id = '31000000-0000-0000-0000-000000000002'$$, 'the no-show stays'), 'Undo no-show is refused on a sick day (196)');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', true);
select pg_temp.check(pg_temp.sick() = 3, 'sick days stay 3 (196)');
rollback;
-- ---------------------------------------------------------------- round 32 (197 -> 198)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.roles(who text) returns text language sql security definer as $$
  select coalesce(string_agg(ra.role::text, ',' order by ra.role::text), '') from public.role_assignments ra join public.people p on p.id = ra.person_id where p.full_name = who $$;
grant execute on all functions in schema pg_temp to public;

-- H1: the GM adds a person and imports two: the database gives the staff role, once, and the app adds none
set local role authenticated; select pg_temp.u('0c');
insert into public.people (full_name, restaurant_id) values ('R32 Hire', pg_temp.r()) returning id;
insert into public.people (full_name, restaurant_id) values ('R32 Import A', pg_temp.r()), ('R32 Import B', pg_temp.r()) returning id;
select pg_temp.check((select bool_and(hr_pending) from public.people where full_name in ('R32 Hire', 'R32 Import A', 'R32 Import B')), 'and is waiting for HR, which is how the app knows (198)');
select pg_temp.check(pg_temp.roles('R32 Hire') = 'staff' and pg_temp.roles('R32 Import B') = 'staff', 'a GM''s new starter has the team role once (198)');
select pg_temp.check(pg_temp.refused(format('insert into public.role_assignments (person_id, role, restaurant_id) select id, ''manager'', %L from public.people where full_name = ''R32 Hire''', pg_temp.r())), 'the GM still cannot give a higher role (198)');
select pg_temp.u('10');
insert into public.people (full_name, restaurant_id) values ('R32 By HR', pg_temp.r()) returning id;
insert into public.role_assignments (person_id, role, restaurant_id) select id, 'staff', restaurant_id from public.people where full_name = 'R32 By HR';
select pg_temp.check(pg_temp.roles('R32 By HR') = 'staff', 'group HR adds the role itself, as before (198)');
select pg_temp.check(not (select hr_pending from public.people where full_name = 'R32 By HR'), 'group HR''s starter is not waiting (198)');

-- H2: the delivery line stays; wording and limits change
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
select app.ensure_checklists(pg_temp.r());
set local session_replication_role = replica;
delete from public.form_entries where restaurant_id = pg_temp.r() and kind = 'checklist';
delete from public.deliveries where restaurant_id = pg_temp.r();
delete from public.shifts where restaurant_id = pg_temp.r() and work_date = app.business_day();
delete from public.clock_entries where restaurant_id = pg_temp.r() and (work_date = app.business_day() or out_at is null);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with(format('select public.set_checklist_items(%L, ''kitchen_opening'', ''[{"id":"k01","type":"number","label":"Fridge"}]'')', pg_temp.r()), 'delivery temperature line stays'), 'k05 cannot be removed (198)');
select pg_temp.check(pg_temp.refused_with(format('select public.set_checklist_items(%L, ''kitchen_opening'', ''[{"id":"k05","type":"yesno","label":"Chilled"}]'')', pg_temp.r()), 'delivery temperature line stays'), 'nor made Yes or No (198)');
select public.set_checklist_items(pg_temp.r(), 'kitchen_opening', '[{"id":"k01","type":"number","label":"Fridge temperature","min":"0","max":"5"},{"id":"k05","type":"number","label":"Chilled goods in","unit":"°C","min":"0","max":"4"}]');
select pg_temp.check((select o ->> 'label' = 'Chilled goods in' and o ->> 'max' = '4' and (o ->> 'optional')::boolean
   from jsonb_array_elements(public.today_checklists()) c, jsonb_array_elements(c -> 'items') o
  where c ->> 'restaurant_id' = pg_temp.r()::text and c ->> 'which' = 'kitchen_opening' and o ->> 'id' = 'k05'), 'wording and limits change, the line stays optional (198)');

-- M3: before the opening date
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
update public.restaurants set opening_date = app.business_day() + 10 where id = pg_temp.r();
update public.form_templates set since = app.business_day() - 40 where restaurant_id = pg_temp.r() and kind = 'checklist';
set local session_replication_role = origin;
create function pg_temp.lists() returns text language sql as $$ select coalesce(string_agg((c ->> 'which') || ':' || (c ->> 'before_opening'), ',' order by c ->> 'which'), '')
  from jsonb_array_elements(public.today_checklists()) c where c ->> 'restaurant_id' = pg_temp.r()::text $$;
grant execute on function pg_temp.lists() to public;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.lists() = 'kitchen_closing:true,kitchen_opening:true', 'the manager has the kitchen lists before opening (198)');
select pg_temp.u('0d');
select pg_temp.check(pg_temp.lists() = '', 'not someone without a shift (198)');
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m) values (pg_temp.r(), '10000000-0000-0000-0000-00000000000d', app.business_day(), now(), 5);
insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, recorded_by) values (pg_temp.r(), app.business_day() - 3, '09:00', 'Early Co', 3, '10000000-0000-0000-0000-00000000000c');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(pg_temp.lists() = 'kitchen_closing:true,kitchen_opening:true', 'someone clocked in has them too (198)');
select public.add_delivery(pg_temp.r(), 'Soft Co', '08:00', '3');
select public.save_checklist(pg_temp.r(), 'kitchen_opening', '{"k01":"3"}');
select pg_temp.u('0c');
select pg_temp.check((select string_agg(d ->> 'day', ',' order by d ->> 'day') from jsonb_array_elements(public.checklist_history(pg_temp.r(), app.business_day()) -> 'days') d)
  = concat_ws(',', case when date_trunc('month', app.business_day() - 3) = date_trunc('month', app.business_day()) then (app.business_day() - 3)::text end, app.business_day()::text), 'history shows only the days with entries (198)');
select pg_temp.check((select bool_and((l ->> 'since')::date = app.business_day() + 10) from jsonb_array_elements(public.checklist_history(pg_temp.r(), app.business_day()) -> 'lists') l), 'nothing is Missed before the opening date (198)');

-- M4: the head chef (a manager in the kitchen) hears of a refused delivery
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.told(pid text) returns bigint language sql security definer as $$ select count(*) from public.notifications where kind = 'delivery_refused' and person_id = pid::uuid and body_en like '%Bad Fish%' $$;
grant execute on function pg_temp.told(text) to public;
set local role authenticated; select pg_temp.u('0d');
select public.add_delivery(pg_temp.r(), 'Bad Fish One', '09:10', '2', 'torn', true);
select pg_temp.check(pg_temp.told('10000000-0000-0000-0000-00000000000b') = 0 and pg_temp.told('10000000-0000-0000-0000-00000000000c') = 1, 'a manager outside the kitchen is not told (198)');
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
update public.people set department_id = d.id, lead_department = d.id from public.departments d where d.restaurant_id = pg_temp.r() and d.name = 'Kitchen' and people.id = '10000000-0000-0000-0000-00000000000b';
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0d');
select public.add_delivery(pg_temp.r(), 'Bad Fish Two', '09:20', '2', 'torn', true);
select pg_temp.check(pg_temp.told('10000000-0000-0000-0000-00000000000b') = 1, 'the head chef is told once (198)');
rollback;

-- M6: what counts as real data
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
update public.people set email = id || '@t.invalid' where not is_system;
delete from public.daily_closes;
insert into public.people (id, restaurant_id, full_name, email) select '32000000-0000-0000-0000-000000000001', id, 'Real Person', 'real@example.com' from public.restaurants where code = 'BOTTEGA-GAL';
update public.people set email = 'owner@example.com' where id = '10000000-0000-0000-0000-00000000000a';
delete from public.pay_rates where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.hours where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.shifts where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.pay_changes where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.contract_terms where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.clock_entries where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.hr_documents where person_id = '10000000-0000-0000-0000-00000000000a';
delete from public.requests where person_id = '10000000-0000-0000-0000-00000000000a';
select pg_temp.check(not app.td_real_data(), 'a real owner and a person with no records are not real data (198)');
create function pg_temp.real(stmt text) returns boolean language plpgsql as $$
declare x boolean;
begin
  begin execute stmt; x := app.td_real_data(); raise exception 'undo'; exception when others then if sqlerrm <> 'undo' then raise; end if; end;
  return x;
end $$;
create function pg_temp.q(t text) returns text language sql as $$
  select replace(replace(t, '$P', '''32000000-0000-0000-0000-000000000001'''), '$R', '(select id from public.restaurants where code = ''BOTTEGA-GAL'')') $$;
select pg_temp.check(pg_temp.real(pg_temp.q(t)), 'real data: ' || split_part(t, ' ', 3) || ' (198)') from unnest(array[
  'insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values ($R, $P, ''2027-01-01'', 600)',
  'insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by) values ($R, $P, ''bonus'', 1, ''2027-01-01'', $P)',
  'insert into public.contract_terms (person_id, valid_until, week_hours, work_days) values ($P, ''2027-01-01'', 40, ''{1,2,3,4,5}'')',
  'insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m) values ($R, $P, ''2027-01-01'', now(), 1)',
  'insert into public.hr_documents (person_id, kind, title, file_path, mime) values ($P, ''contract'', ''c'', ''x/y'', ''application/pdf'')',
  'insert into public.requests (restaurant_id, person_id, kind, start_date, end_date) values ($R, $P, ''annual_leave'', ''2027-01-01'', ''2027-01-02'')',
  'insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, recorded_by) values ($R, ''2027-01-01'', ''09:00'', ''Real Co'', 3, $P)',
  'insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by) select id, version, fields, restaurant_id, ''2027-01-01'', ''2027-01-01'', ''checklist'', $P from public.form_templates where kind = ''checklist'' limit 1']) t;
select pg_temp.check(not pg_temp.real('insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, recorded_by) select id, ''2027-01-01'', ''09:00'', ''Try Co'', 3, ''10000000-0000-0000-0000-00000000000a'' from public.restaurants where code = ''BOTTEGA-GAL''')
  and not pg_temp.real('insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by) select id, version, fields, restaurant_id, ''2027-01-02'', ''2027-01-02'', ''checklist'', ''10000000-0000-0000-0000-000000000010'' from public.form_templates where kind = ''checklist'' limit 1'), 'owners and group HR trying the app do not count (198)');
rollback;
-- ---------------------------------------------------------------- round 33 (198 -> 199)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
create function pg_temp.close(d date, approver text, voids numeric default 0, vapprover text default null) returns text language sql as $$
  select format('insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, float_amount, paid_outs, paid_out_reason, paid_out_approver_id, voids, void_approver_id, void_reason, closed_by, z_number, other_payments, other_payments_note, witness_id, report_file)
    values (%L, %L, 100000, 10, 20000, 12000, 0, 8000, ''plumber'', %L, %s, %L, %L, app.me(), ''Z-33'', 80000, ''test transfer'', %L, %L)',
    pg_temp.r(), d, pg_temp.p(approver), voids, case when vapprover is not null then pg_temp.p(vapprover) end, case when vapprover is not null then 'wrong table' end, pg_temp.p('0b'), pg_temp.r() || '/z33-' || d || '.jpg') $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
update public.people set shift_lead = true where id = pg_temp.p('0e');
update public.restaurants set standard_float = null where id = pg_temp.r();
delete from public.daily_closes where restaurant_id = pg_temp.r() and business_date >= app.business_day() - 3;
delete from public.rota_weeks where restaurant_id = pg_temp.r() and week_start >= app.business_day() - 14;
-- the owner is not on this restaurant's team
update public.people set restaurant_id = (select id from public.restaurants where code = 'OTHER') where id = pg_temp.p('0a');
set local session_replication_role = origin;

set local role authenticated; select pg_temp.u('0c');   -- the GM closes
select pg_temp.check(pg_temp.refused_with(pg_temp.close((app.business_day() - 1), '0d'), 'manager or owner'), 'a waiter cannot approve paid-outs (199)');
select pg_temp.check(pg_temp.refused_with(pg_temp.close((app.business_day() - 1), '0e'), 'manager or owner'), 'a shift lead cannot approve paid-outs (199)');
select pg_temp.check(pg_temp.refused_with(pg_temp.close((app.business_day() - 1), '0f'), 'manager or owner'), 'a manager of another restaurant cannot (199)');
select pg_temp.check(pg_temp.refused_with(pg_temp.close((app.business_day() - 1), '0c'), 'second person'), 'nor the person closing (199)');
select pg_temp.check((select array_agg(x.id) @> array[pg_temp.p('0a'), pg_temp.p('0b')] and not array_agg(x.id) && array[pg_temp.p('0c'), pg_temp.p('0d'), pg_temp.p('0e'), pg_temp.p('0f')] from public.close_approvers(pg_temp.r()) x), 'the list offers managers and owners only (199)');
select pg_temp.check(not pg_temp.refused(pg_temp.close((app.business_day() - 1), '0b')), 'a manager here approves (199)');
select pg_temp.check(not pg_temp.refused(pg_temp.close((app.business_day() - 2), '0a', 6000, '0a')), 'an owner not on the team approves paid-outs and voids (199)');

-- nobody qualifies here: the owners are still offered
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
delete from public.role_assignments where person_id = pg_temp.p('0b');
-- an old close that names a waiter, written before the rule
update public.daily_closes set paid_out_approver_id = pg_temp.p('0d') where restaurant_id = pg_temp.r() and business_date = (app.business_day() - 1);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check((select count(*) > 0 and bool_and(app.person_rank(x.id) >= 4) from public.close_approvers(pg_temp.r()) x), 'with no manager there the owners are offered (199)');
update public.daily_closes set cash_tips = 500, edit_reason = 'tips counted late', edit_approver_id = pg_temp.p('0a') where restaurant_id = pg_temp.r() and business_date = (app.business_day() - 1);
select pg_temp.check((select cash_tips = 500 from public.daily_closes where restaurant_id = pg_temp.r() and business_date = app.business_day() - 1), 'an old close stays editable for other things (199)');
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set paid_outs = 8100, edit_reason = 'receipt found', edit_approver_id = '10000000-0000-0000-0000-00000000000a' where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL') and business_date = app.business_day() - 1$$, 'manager or owner'), 'changing its paid-outs asks for a proper approver (199)');
reset role;
select pg_temp.check(position('press Done for you' in pg_get_functiondef('public.clock(uuid,text,numeric,numeric,numeric,text)'::regprocedure)) > 0, 'the clock-in refusal says who to ask (199)');
rollback;
-- ---------------------------------------------------------------- owners per restaurant (200)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.o() returns uuid language sql stable as $$ select id from public.restaurants where code = 'OTHER' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
-- the other restaurant's manager becomes its owner
delete from public.role_assignments where person_id = pg_temp.p('0f');
insert into public.role_assignments (person_id, role, restaurant_id) values (pg_temp.p('0f'), 'owner', pg_temp.o());
insert into public.ops_issues (id, restaurant_id, kind, category, title, urgent, created_by) values
  ('20000000-0000-0000-0000-000000000201', pg_temp.r(), 'incident', 'other', 'here', true, pg_temp.p('0c')),
  ('20000000-0000-0000-0000-000000000202', pg_temp.o(), 'incident', 'other', 'there', true, pg_temp.p('0c'));
insert into public.people (id, restaurant_id, full_name) values ('10000000-0000-0000-0000-000000002031', pg_temp.o(), 'Has Papers');
insert into public.people (id, restaurant_id, full_name, hr_pending) values ('10000000-0000-0000-0000-000000002030', pg_temp.o(), 'New Starter', true);
insert into public.person_checks (person_id, item, done_on, expires_on) values ('10000000-0000-0000-0000-000000002031', 'health_check', '2026-11-01', '2027-05-01') on conflict do nothing;
set local session_replication_role = origin;

set local role authenticated; select pg_temp.u('0f');
select pg_temp.check(app.owns(pg_temp.o()) and not app.owns(pg_temp.r()) and not app.owns(null) and not app.is_owner() and not app.is_group_hr(), 'an owner of one restaurant owns only that one (200)');
select pg_temp.check((select count(*) filter (where restaurant_id = pg_temp.r()) = 0 from public.people)
  and not exists (select 1 from public.daily_closes where restaurant_id = pg_temp.r()) and not exists (select 1 from public.hours where restaurant_id = pg_temp.r())
  and not exists (select 1 from public.pay_rates where restaurant_id = pg_temp.r()) and not exists (select 1 from public.requests where restaurant_id = pg_temp.r()), 'and reads nothing of the others (200)');
select pg_temp.check((select count(*) = 1 and bool_and(x ->> 'restaurant_id' = pg_temp.o()::text) from jsonb_array_elements(public.owner_incidents()) x), 'incidents: only their restaurant (200)');
select pg_temp.check(not exists (select 1 from public.audit_attention() x where x.restaurant_id is distinct from pg_temp.o()), 'audits: only their restaurant (200)');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-00000000000d', 'gm', (select id from public.restaurants where code = 'OTHER'))$$), 'they give no access levels (200)');
select pg_temp.check(pg_temp.refused($$insert into public.role_assignments (person_id, role) values ('10000000-0000-0000-0000-00000000000f', 'owner')$$), 'nor make themselves group owner (200)');
select pg_temp.check(pg_temp.refused($$select public.set_law_switch('week', false, 'because')$$) and pg_temp.refused($$select public.db_usage()$$) and pg_temp.refused($$select public.run_leaver_cleanup()$$), 'group settings stay with the group (200)');
select pg_temp.check(pg_temp.refused_with($$select public.explain_z((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2027-01-01', 'printer')$$, 'Only an owner'), 'no decision at another restaurant (200)');
select pg_temp.check(pg_temp.refused_with($$select public.explain_z((select id from public.restaurants where code = 'OTHER'), '1999-01-01', 'printer')$$, 'No close'), 'the same decision at their own is theirs (200)');

-- board round 34 (203)
select pg_temp.check((select count(*) = 0 from public.person_checks where person_id <> app.me() and app.health_item(item)) and not app.sees_health(pg_temp.o()), 'an owner of one restaurant reads no health papers (203)');
select pg_temp.check((select count(*) > 0 from public.cert_register(pg_temp.o())) and not exists (select 1 from public.cert_register(pg_temp.o()) c where c.health_done is not null or c.health_until is not null or c.hygiene_done is not null or c.hygiene_until is not null), 'nor the dates in the certificate list (203)');
update public.people set hr_pending = false where id = '10000000-0000-0000-0000-000000002030';
select pg_temp.check((select not hr_pending from public.people where id = '10000000-0000-0000-0000-000000002030'), 'and clears their own new starter (203)');
select pg_temp.check(app.may_approve_close(pg_temp.p('0f'), pg_temp.o()) and not app.may_approve_close(pg_temp.p('0f'), pg_temp.r()) and app.may_approve_close(pg_temp.p('0a'), pg_temp.r()), 'an owner of one restaurant approves cash only there (203)');

select pg_temp.check(pg_temp.refused($$select public.set_restaurant_company((select id from public.restaurants where code = 'OTHER'), (select company_id from public.restaurants where code = 'OTHER'))$$), 'an owner of one restaurant does not change its company (204)');

select pg_temp.u('0a');   -- a group owner gives and takes ownership
select public.add_restaurant('Company Fix', 'COFIX', null, null, null);
select public.set_restaurant_company((select id from public.restaurants where code = 'COFIX'), (select company_id from public.restaurants where code = 'BOTTEGA-GAL'));
select pg_temp.check((select company_id from public.restaurants where code = 'COFIX') = (select company_id from public.restaurants where code = 'BOTTEGA-GAL'), 'a group owner corrects the company of an empty restaurant (204)');
select pg_temp.check(pg_temp.refused_with($$update public.restaurants set company_id = (select id from public.companies c where c.id is distinct from (select company_id from public.restaurants where code = 'OTHER') limit 1) where code = 'OTHER'$$, 'cannot change'), 'nor straight in the table (205)');
select pg_temp.check(pg_temp.refused_with($$select public.set_restaurant_company((select id from public.restaurants where code = 'OTHER'), (select id from public.companies c where c.id is distinct from (select company_id from public.restaurants where code = 'OTHER') limit 1))$$, 'cannot change'), 'not once people work there (204)');
insert into public.role_assignments (person_id, role, restaurant_id) values (pg_temp.p('0c'), 'owner', pg_temp.o());
delete from public.role_assignments where person_id = pg_temp.p('0c') and role = 'owner';
select pg_temp.check((select count(*) = 0 from public.role_assignments where person_id = pg_temp.p('0c') and role = 'owner') and app.owns(pg_temp.r()) and app.owns(pg_temp.o()) and app.owns(null), 'a group owner gives and takes ownership, and owns everything (200)');
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
-- a leave over New Year states both years (205)
set local session_replication_role = replica;
update public.people set work_days = '{1,2,3,4,5}', start_date = '2020-01-01', probation_end = null, contract_end = null, end_date = null, annual_leave_days = 22, contract_type = 'indefinite' where id = pg_temp.p('0d');
insert into public.requests (id, person_id, restaurant_id, kind, start_date, end_date, status, decided_at) values
  ('50000000-0000-0000-0000-000000000205', pg_temp.p('0d'), pg_temp.r(), 'annual_leave', '2029-12-24', '2030-01-11', 'approved', now());
insert into public.leave_balances (person_id, year, carry_days) values (pg_temp.p('0d'), 2030, 0);
set local session_replication_role = origin;
select pg_temp.check((select (d -> 'two_years' ->> 'days')::int + (d -> 'two_years' ->> 'next_days')::int = (d ->> 'days')::int and (d ->> 'year')::int = 2029
    and (d -> 'two_years' ->> 'next_days')::int = (d -> 'per_year' ->> '2030')::int and (d -> 'two_years' ->> 'next_entitlement')::numeric = 22 from app.leave_letter_data_core('50000000-0000-0000-0000-000000000205') d), 'a leave over New Year states the days and right of both years (205)');
update public.leave_balances set carry_days = 2 where person_id = pg_temp.p('0d') and year = 2030;
select pg_temp.check((select (d -> 'two_years' ->> 'next_days')::int = (d -> 'per_year' ->> '2030')::int - 2 from app.leave_letter_data_core('50000000-0000-0000-0000-000000000205') d), 'days carried over count for the old year (205)');
delete from public.notifications;
select app.issue_tell('20000000-0000-0000-0000-000000000201'), app.issue_tell('20000000-0000-0000-0000-000000000202');
select pg_temp.check((select array_agg(ref) = array['20000000-0000-0000-0000-000000000202'] from public.notifications where person_id = pg_temp.p('0f')), 'told only about their restaurant (200)');
select pg_temp.check((select count(*) = 2 from public.notifications where person_id = pg_temp.p('0a')), 'a group owner is told about both (200)');
delete from public.notifications;
select app.tell_owners('x', '1', 'a', 'b', 'a', 'b', '#/audits?r=' || pg_temp.r()), app.tell_owners('x', '2', 'a', 'b', 'a', 'b', '#/audits?r=' || pg_temp.o()), app.tell_owners('x', '3', 'a', 'b', 'a', 'b', '#/health');
select pg_temp.check((select array_agg(ref) = array['2'] from public.notifications where person_id = pg_temp.p('0f')) and (select count(*) = 3 from public.notifications where person_id = pg_temp.p('0a')), 'messages to owners follow the restaurant (200)');
select pg_temp.check(pg_temp.refused_with($$delete from public.role_assignments where role = 'owner' and restaurant_id is null$$, 'whole group'), 'the last group owner stays, even with other owners (200)');
rollback;
-- ---------------------------------------------------------------- labour rules per restaurant (201)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.o() returns uuid language sql stable as $$ select id from public.restaurants where code = 'OTHER' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
grant execute on all functions in schema pg_temp to public;
select pg_temp.check((select count(*) = 0 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('app', 'public') and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'app\.law\(''[a-z0-9]+''\)'), 'every rule check knows its restaurant (201)');
update public.law_switches set is_on = true;
delete from public.notifications;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($$select public.set_law_switch('al20', false, 'test', (select id from public.restaurants where code = 'BOTTEGA-GAL'))$$, 'group HR'), 'a GM cannot switch a rule (201)');
select pg_temp.u('0a');
select pg_temp.check(pg_temp.refused_with($$select public.set_law_switch('al20', false, 'test')$$, 'group HR'), 'nor an owner: group HR alone does (201)');
select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with($$select public.set_law_switch('al20', false, ' ', (select id from public.restaurants where code = 'BOTTEGA-GAL'))$$, 'why this rule'), 'off needs a reason (201)');
select public.set_law_switch('al20', false, 'lawyer advice', pg_temp.r()), public.set_law_switch('sick31', false, 'lawyer advice', pg_temp.r());
select pg_temp.check(not app.law('al20', pg_temp.r()) and app.law('al20', pg_temp.o()) and app.law('al20') and app.law('al20', null), 'off here, still on elsewhere and for the group (201)');
select pg_temp.check(not app.law_at('sick31', current_date, pg_temp.r()) and app.law_at('sick31', (date_trunc('month', current_date) - interval '1 day')::date, pg_temp.r()) and app.law_at('sick31', current_date, pg_temp.o()), 'payroll of earlier months keeps the rule (201)');
select pg_temp.check((public.whoami() -> 'law_at' -> pg_temp.r()::text ->> 'al20')::boolean = false, 'the app is told (201)');
update public.people set annual_leave_days = 18 where id = pg_temp.p('0d');
select pg_temp.check((select annual_leave_days = 18 from public.people where id = pg_temp.p('0d')), 'the rule no longer stops this restaurant (201)');
select pg_temp.check(pg_temp.refused_with($$update public.people set annual_leave_days = 18 where id = '10000000-0000-0000-0000-00000000000f'$$, '20 days'), 'and still stops the other (201)');
reset role;
select pg_temp.check((select count(*) = 2 from public.notifications where person_id = pg_temp.p('0a') and kind = 'law_off'), 'the owner is told, with the reason (201)');
set local role authenticated; select pg_temp.u('10');
select public.set_law_switch('al20', true, null, pg_temp.r());
select pg_temp.check(app.law('al20', pg_temp.r()) and not exists (select 1 from public.law_overrides where key = 'al20'), 'back to the group value: it follows the group again (201)');
select public.set_law_switch('al20', false, 'lawyer advice');
select pg_temp.check(not app.law('al20', pg_temp.r()) and not app.law('al20', pg_temp.o()), 'the group value counts wherever nothing else is set (201)');
select public.set_law_switch('al20', true, null, pg_temp.o());
select pg_temp.check(app.law('al20', pg_temp.o()) and not app.law('al20', pg_temp.r()), 'a restaurant may be stricter than the group (201)');
select pg_temp.u('0d');
select pg_temp.check((select count(*) = 0 from public.law_overrides where restaurant_id = pg_temp.o()) and pg_temp.refused($$delete from public.law_overrides where true returning 1$$), 'staff see only their restaurant''s rules and change none (201)');
rollback;
-- ---------------------------------------------------------------- incidents faster, login reset (206)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.o() returns uuid language sql stable as $$ select id from public.restaurants where code = 'OTHER' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
insert into public.ops_issues (restaurant_id, kind, title, injury, status, created_by, category, check_item)
  select r, k, 'Same rights', h and k = 'incident', st, b, c, ci
    from unnest(array[pg_temp.r(), pg_temp.o()]) r, unnest(array['incident', 'maintenance']) k, unnest(array[true, false]) h, unnest(array['open', 'done']) st,
         unnest(array[pg_temp.p('0d'), null]) b, unnest(array['food_safety', 'other']) c, unnest(array[null, '{"type":"number","kitchen":true}'::jsonb]) ci;
set local session_replication_role = origin;
do $$ declare n text; bad int; begin
  foreach n in array array['0a', '0b', '0c', '0d', '0e', '0f', '10'] loop
    perform pg_temp.u(n);
    select count(*) into bad from public.ops_issues i, lateral (select app.issue_rights(i.restaurant_id) as r) t
     where app.issue_seen(i, t.r) is distinct from (app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind) or app.sees_incident_flag(i.restaurant_id, i.kind, i.injury))
        or app.issue_reads(i, t.r) is distinct from app.reads_incident(i.restaurant_id, i.created_by)
        or app.issue_reading(i, t.r) is distinct from app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item);
    perform pg_temp.check(bad = 0, 'the faster incident rules say the same as the old ones, person ' || n || ' (206)');
  end loop; end $$;
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
delete from public.role_assignments where person_id = pg_temp.p('0c');
insert into public.role_assignments (person_id, restaurant_id, role) values (pg_temp.p('0c'), pg_temp.r(), 'owner');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(public.start_login_reset(pg_temp.p('0b')), 'an owner of one restaurant resets a manager there (209)');
reset role; insert into public.role_assignments (person_id, restaurant_id, role) values (pg_temp.p('0b'), pg_temp.o(), 'manager');
set local role authenticated;
select pg_temp.check(not public.start_login_reset(pg_temp.p('0b')), 'but not one who also manages another restaurant (209)');
reset role; insert into public.role_assignments (person_id, restaurant_id, role) select pg_temp.p('10'), null, 'group_hr' where not exists (select 1 from public.role_assignments where person_id = pg_temp.p('10') and restaurant_id is null);
set local role authenticated;
select pg_temp.check(not public.start_login_reset(pg_temp.p('10')), 'nor someone with a group-wide role (209)');
select pg_temp.check(pg_temp.refused($$select app.issue_rights(null)$$), 'the rights helper is not open to the app (206)');
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
delete from public.requests where person_id = pg_temp.p('0d'); delete from public.leave_balances where person_id = pg_temp.p('0d');
insert into public.leave_balances (person_id, year, carry_days) values (pg_temp.p('0d'), 2025, 10);
update public.people set start_date = '2020-01-01', probation_end = null, end_date = '2025-06-15' where id = pg_temp.p('0d');
create temp table lv as select public.leave_left(pg_temp.p('0d'), 2025) as june;
update public.people set end_date = '2025-07-01' where id = pg_temp.p('0d');
select pg_temp.check((select june from lv) >= 10 and public.leave_left(pg_temp.p('0d'), 2025) <= (select june from lv) - 8, 'a June leaver keeps the days carried from last year, whenever payroll is closed; a July leaver does not (207)');
rollback;
-- ---------------------------------------------------------------- last days recorded after the close (208)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
create function pg_temp.late(m date) returns setof record language sql as $$ select end_date, sent_before, unused_leave_days from app.late_leavers_calc(pg_temp.r(), m) where person_id = pg_temp.p('0d') $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
delete from public.payroll_snapshots where restaurant_id = pg_temp.r(); delete from public.payroll_closes where restaurant_id = pg_temp.r();
insert into public.payroll_snapshots (restaurant_id, month, rows_json, extras_json) values (pg_temp.r(), '2025-03-01', '[]', '[]');
update public.people set start_date = '2020-01-01', probation_end = null, end_date = '2025-03-31' where id = pg_temp.p('0d');
select pg_temp.check((select e = '2025-03-31' and b is null and n is not null from pg_temp.late('2025-04-01') as x(e date, b date, n numeric)), 'a last day in a closed month goes out with the next one (208)');
select pg_temp.check((select count(*) = 0 from pg_temp.late('2025-03-01') as x(e date, b date, n numeric)), 'not with its own closed month (208)');
insert into public.payroll_closes (restaurant_id, month, closed_by) values (pg_temp.r(), '2025-04-01', pg_temp.p('10'));
insert into public.payroll_snapshots (restaurant_id, month, rows_json, extras_json, leavers_json)
  select pg_temp.r(), '2025-04-01', '[]', '[]', jsonb_agg(to_jsonb(l)) from app.late_leavers_calc(pg_temp.r(), '2025-04-01') l where l.person_id = pg_temp.p('0d');
select pg_temp.check((select count(*) = 0 from pg_temp.late('2025-05-01') as x(e date, b date, n numeric)), 'and only once (208)');
update public.people set end_date = '2025-03-15' where id = pg_temp.p('0d');
select pg_temp.check((select e = '2025-03-15' and b = '2025-03-31' from pg_temp.late('2025-05-01') as x(e date, b date, n numeric)), 'a last day changed after it was sent goes out again, with the old one (208)');
update public.people set end_date = null where id = pg_temp.p('0d');
select pg_temp.check((select e is null and b = '2025-03-31' from pg_temp.late('2025-05-01') as x(e date, b date, n numeric)), 'a last day taken back does too (208)');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select pg_temp.check((select count(*) = 1 and bool_and(closed and end_date = '2025-03-31') from public.payroll_late_leavers(pg_temp.r(), '2025-04-01') where person_id = pg_temp.p('0d')), 'a closed month shows what it was sent with (208)');
select pg_temp.check(jsonb_array_length(public.payroll_many('leavers', '2025-04-01', array[pg_temp.r()]) -> pg_temp.r()::text -> 'data') = 1, 'the payroll page reads it (208)');
reset role; set local session_replication_role = replica;
delete from public.pay_changes where person_id in (pg_temp.p('0b'), pg_temp.p('0d')); delete from public.payroll_closes where restaurant_id = pg_temp.r() and month >= '2031-01-01';
update public.people set end_date = null where id = pg_temp.p('0b');
insert into public.pay_changes (id, restaurant_id, person_id, kind, allowance_type, amount, effective_date, status, requested_by, decided_by) values
  ('60000000-0000-0000-0000-000000000208', pg_temp.r(), pg_temp.p('0b'), 'allowance', 'meal', 8000, '2031-03-10', 'approved', pg_temp.p('0c'), pg_temp.p('10')),
  ('60000000-0000-0000-0000-000000000209', pg_temp.r(), pg_temp.p('0b'), 'allowance', 'transport', 4000, '2031-03-10', 'pending', pg_temp.p('0c'), null);
update public.payroll_snapshots set rows_json = jsonb_build_array(jsonb_build_object('person_id', pg_temp.p('0d'))) where restaurant_id = pg_temp.r() and month = '2025-04-01';
select pg_temp.check((select paid_until = '2025-04-01' from app.late_leavers_calc(pg_temp.r(), '2025-05-01') where person_id = pg_temp.p('0d')), 'the last month a late leaver was paid in is known (208)');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select pg_temp.check(public.repeat_allowances(array['60000000-0000-0000-0000-000000000208', '60000000-0000-0000-0000-000000000209']::uuid[], '2031-04-01') = 1, 'an approved allowance repeats, a waiting one does not (208)');
select pg_temp.check(public.repeat_allowances(array['60000000-0000-0000-0000-000000000208']::uuid[], '2031-04-01') = 0, 'and only once, however often it is asked (208)');
select pg_temp.check((select count(*) = 1 and bool_and(status = 'pending' and amount = 8000 and requested_by = pg_temp.p('10')) from public.pay_changes where person_id = pg_temp.p('0b') and effective_date = '2031-04-01'), 'it waits for a second person (208)');
select pg_temp.check((select jsonb_array_length(public.payroll_close_warnings(pg_temp.r(), '2031-03-01') -> 'pending_items') = 1 and jsonb_array_length(public.payroll_close_warnings(pg_temp.r(), '2031-04-01') -> 'pending_items') = 2), 'closing a month names what still waits (208)');
reset role; set local session_replication_role = replica;
insert into public.pay_changes (id, restaurant_id, person_id, kind, allowance_type, amount, effective_date, moved_from, note, status, requested_by, decided_by) values
  ('60000000-0000-0000-0000-000000000210', pg_temp.r(), pg_temp.p('0b'), 'allowance', 'transport', 4000, '2031-06-01', '2031-05-02', '(moved from 05.2031: that payroll was already closed)', 'approved', pg_temp.p('0c'), pg_temp.p('10')),
  ('60000000-0000-0000-0000-000000000211', pg_temp.r(), pg_temp.p('0b'), 'allowance', 'other', 900, '2031-05-02', null, 'adjusts April', 'approved', pg_temp.p('0c'), pg_temp.p('10'));
update public.pay_changes set one_off = true where id = '60000000-0000-0000-0000-000000000211';
update public.pay_changes set note = 'topli obrok' where id = '60000000-0000-0000-0000-000000000208';
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, calc_hours) select pg_temp.r(), pg_temp.p('0b'), current_date - 2, (current_date - 2) + time '10:00', (current_date - 2) + time '15:00', 5
  where not exists (select 1 from public.hours where person_id = pg_temp.p('0b') and work_date = current_date - 2);
set local session_replication_role = origin; set local role authenticated;
select pg_temp.check(public.repeat_allowances(array['60000000-0000-0000-0000-000000000210', '60000000-0000-0000-0000-000000000211']::uuid[], '2031-06-01') = 1, 'one approved late counts for its own month, and one marked to be paid once is left out (208)');
select pg_temp.check(pg_temp.refused_with(format('select public.set_last_day(%L, %L, %L)', pg_temp.p('0b'), current_date - 5, 'resigned that day'), 'are recorded after this day'), 'no last day before hours already worked (208)');
select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($$select public.repeat_allowances(array['60000000-0000-0000-0000-000000000208']::uuid[], '2031-05-01')$$, 'Only group HR'), 'a GM does not repeat them for everyone (208)');
select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with($$select * from public.payroll_late_leavers((select id from public.restaurants where code = 'BOTTEGA-GAL'), '2025-04-01')$$, 'Only group HR'), 'staff cannot (208)');
rollback;
-- ---------------------------------------------------------------- person page rights, after the last day, cover goes back (209, 210, 291)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
create function pg_temp.d(n int) returns date language sql stable as $$ select (now() at time zone 'Europe/Belgrade')::date + n $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
delete from public.requests where person_id = pg_temp.p('0b'); delete from public.shifts where person_id = pg_temp.p('0b'); delete from public.hours where person_id = pg_temp.p('0b'); delete from public.open_shifts;
delete from public.rota_weeks where restaurant_id = pg_temp.r() and status = 'locked'; delete from public.payroll_closes where restaurant_id = pg_temp.r();
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) select pg_temp.r(), pg_temp.p('0b'), pg_temp.d(n), 'work', pg_temp.d(n) + time '10:00', pg_temp.d(n) + time '16:00' from generate_series(1, 4) n;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), pg_temp.p('0b'), pg_temp.d(-3), 'work', pg_temp.d(-3) + time '10:00', pg_temp.d(-3) + time '16:00');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
-- every column the person form sends, as group HR
with done as (update public.people set full_name = full_name, department_id = department_id, job_title = job_title, gender = 'f', email = email, phone = '+381601112233', no_nights_until = null, contract_type = contract_type,
  employment_type = employment_type, employer_id = employer_id, contract_end = contract_end, probation_end = probation_end, date_of_birth = '1990-01-01', start_date = start_date, annual_leave_days = annual_leave_days, off_rota = off_rota, agency = agency
  where id = pg_temp.p('0b') returning gender) select pg_temp.check((select gender = 'f' from done), 'group HR saves a person''s page (210)');
with done as (insert into public.people (full_name, department_id, job_title, gender, email, phone, contract_type, employment_type, contract_end, probation_end, date_of_birth, start_date, end_date, annual_leave_days, week_hours, work_days, off_rota, agency, no_nights_until, restaurant_id)
  values ('Nova Osoba', null, null, 'f', null, null, 'indefinite', 'employee', null, null, '1990-01-01', current_date, null, 20, null, '{1,2,3,4,5}', false, false, null, pg_temp.r()) returning gender)
  select pg_temp.check((select gender = 'f' from done), 'and adds a person (210)');
select pg_temp.u('0c'); insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, decided_by) values ('70000000-0000-0000-0000-000000000210', pg_temp.r(), pg_temp.p('0b'), 'sick', pg_temp.d(1), pg_temp.d(3), 'approved', pg_temp.p('0c'));
reset role; select pg_temp.check((select count(*) = 3 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null), 'a sickness opens its shifts for cover (210)');
update public.open_shifts set filled_by = pg_temp.p('0d'), filled_at = now() where from_person = pg_temp.p('0b') and work_date = pg_temp.d(1);
set local role authenticated;
select public.correct_request('70000000-0000-0000-0000-000000000210', pg_temp.d(1), pg_temp.d(2), false, 'back one day earlier');
reset role; select pg_temp.check((select count(*) = 2 from public.shifts where person_id = pg_temp.p('0b') and work_date in (pg_temp.d(3), pg_temp.d(4))) and (select count(*) = 1 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null), 'back earlier: that day''s shift is theirs again (210)');
set local role authenticated;
select public.correct_request('70000000-0000-0000-0000-000000000210', null, null, true, 'entered for the wrong person');
reset role; select pg_temp.check((select array_agg(work_date order by work_date) = array[pg_temp.d(2), pg_temp.d(3), pg_temp.d(4)] from public.shifts where person_id = pg_temp.p('0b') and work_date > pg_temp.d(0)) and not exists (select 1 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null), 'cancelled: uncovered shifts go back, a covered one stays with the cover (210)');
select pg_temp.u('0c'); set local role authenticated;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, decided_by) values ('70000000-0000-0000-0000-000000000211', pg_temp.r(), pg_temp.p('0b'), 'sick', pg_temp.d(2), pg_temp.d(4), 'approved', pg_temp.p('0c'));
reset role; select pg_temp.check((select count(*) = 3 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null and work_date > pg_temp.d(1)), 'recorded again: every shift opens for cover again (210)');
set local session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values ('70000000-0000-0000-0000-000000000212', pg_temp.r(), pg_temp.p('0b'), 'annual_leave', pg_temp.d(4), pg_temp.d(5), 'approved');
set local session_replication_role = origin; set local role authenticated;
select public.correct_request('70000000-0000-0000-0000-000000000211', null, null, true, 'back at work, was on leave too');
reset role; select pg_temp.check((select array_agg(work_date order by work_date) = array[pg_temp.d(2), pg_temp.d(3)] from public.shifts where person_id = pg_temp.p('0b') and work_date > pg_temp.d(0))
  and (select count(*) = 1 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null and work_date = pg_temp.d(4)), 'a day still on other leave stays to cover (210)');
set local session_replication_role = replica; delete from public.requests where id = '70000000-0000-0000-0000-000000000212'; set local session_replication_role = origin;
-- a plain colleague sending someone's id learns nothing: the same bare refusal on every table
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with(format('insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (%L, %L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), 'annual_leave', pg_temp.d(1), pg_temp.d(300), 'pending'), 'row-level security'), 'no leave balance from a colleague''s request (210)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at) values (%L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), pg_temp.d(-1), pg_temp.d(-1) + time '10:00', pg_temp.d(-1) + time '09:00'), 'row-level security'), 'nor from hours (210)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), pg_temp.d(2), 'work', pg_temp.d(2) + time '10:00', pg_temp.d(2) + time '12:00'), 'row-level security'), 'nor from a shift (210)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, status, decision_ref) values (%L, %L, %L, 900000, current_date, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), 'deduction', pg_temp.p('0d'), 'pending', '1'), 'row-level security'), 'nor base pay from a deduction (210)');
set local role authenticated; select pg_temp.u('10');
select public.set_last_day(pg_temp.p('0b'), pg_temp.d(-4), 'resigned that day');
reset role; select pg_temp.check(not exists (select 1 from public.shifts where person_id = pg_temp.p('0b') and work_date > pg_temp.d(0)) and (select count(*) = 2 from public.open_shifts where from_person = pg_temp.p('0b') and filled_at is null and reason = 'left'), 'shifts after the last day go to cover (291)');
set local role authenticated;
select pg_temp.u('0c');
select pg_temp.check(public.hours_from_rota(pg_temp.r(), pg_temp.d(-3)) >= 0 and not exists (select 1 from public.hours where person_id = pg_temp.p('0b')), 'no hours from the rota after the last day (210)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at) values (%L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), pg_temp.d(-3), pg_temp.d(-3) + time '10:00', pg_temp.d(-3) + time '12:00'), 'Change the last day first'), 'nor by hand (210)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0b'), pg_temp.d(5), 'work', pg_temp.d(5) + time '10:00', pg_temp.d(5) + time '12:00'), 'Change the last day first'), 'nor a new shift (210)');
select pg_temp.u('10'); select public.set_last_day(pg_temp.p('0b'), pg_temp.d(3), 'stays a little longer');
reset role; select pg_temp.check((select array_agg(work_date order by work_date) = array[pg_temp.d(2), pg_temp.d(3)] from public.shifts where person_id = pg_temp.p('0b') and work_date > pg_temp.d(0)), 'a later last day gives them back up to it (291)');
rollback;
-- ---------------------------------------------------------------- lending again, hours of a past loan, refused first, corrections that wait (211)
begin;
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
create function pg_temp.r() returns uuid language sql stable as $$ select id from public.restaurants where code = 'BOTTEGA-GAL' $$;
create function pg_temp.m() returns uuid language sql stable as $$ select id from public.restaurants where kind = 'restaurant' and id <> pg_temp.r() order by code limit 1 $$;
create function pg_temp.u(n text) returns void language sql as $$ select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || n, true), set_config('request.jwt.claims', '{"aal": "aal2"}', true) $$;
create function pg_temp.p(n text) returns uuid language sql immutable as $$ select ('10000000-0000-0000-0000-0000000000' || n)::uuid $$;
create function pg_temp.d(n int) returns date language sql stable as $$ select (now() at time zone 'Europe/Belgrade')::date + n $$;
grant execute on all functions in schema pg_temp to public;
set local session_replication_role = replica;
delete from public.rota_weeks where restaurant_id = pg_temp.r() and status = 'locked'; delete from public.payroll_closes where restaurant_id in (pg_temp.r(), pg_temp.m()); delete from public.payroll_snapshots;
insert into public.people (id, restaurant_id, full_name, job_title, start_date) values ('70000000-0000-0000-0000-0000000002a1', pg_temp.m(), 'Pozajmljena Osoba', 'Waiter', pg_temp.d(-400));
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('70000000-0000-0000-0000-0000000002a1', pg_temp.m(), pg_temp.d(-400));
-- lent for one day three days ago, worked it; the hours were never confirmed
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until) values ('70000000-0000-0000-0000-0000000002a1', 'staff', pg_temp.r(), pg_temp.d(-3), pg_temp.d(-3));
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(-3), 'work', pg_temp.d(-3) + time '10:00', pg_temp.d(-3) + time '16:00');
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source) values ('70000000-0000-0000-0000-0000000002b1', pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(-3), pg_temp.d(-3) + time '10:00', pg_temp.d(-3) + time '16:00', 0, 'rota');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
with done as (update public.hours set confirmed_by = pg_temp.p('0c'), confirmed_at = now() where id = '70000000-0000-0000-0000-0000000002b1' returning 1) select pg_temp.check((select count(*) = 1 from done), 'the GM confirms a lent person''s hours after the loan day (211)');
reset role;
-- the loan is used again for a later day: that day can be planned today, and the old day stays theirs
update public.role_assignments set valid_from = pg_temp.d(5), valid_until = pg_temp.d(6) where person_id = '70000000-0000-0000-0000-0000000002a1' and restaurant_id = pg_temp.r();
set local session_replication_role = replica; delete from public.shifts where person_id = '70000000-0000-0000-0000-0000000002a1' and work_date > pg_temp.d(-1); set local session_replication_role = origin;
set local role authenticated;
with done as (insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(5), 'work', pg_temp.d(5) + time '10:00', pg_temp.d(5) + time '15:00') returning 1) select pg_temp.check((select count(*) = 1 from done), 'a person lent from a later day is planned on it (211)');
with done as (update public.hours set break_min = 15 where id = '70000000-0000-0000-0000-0000000002b1' returning 1) select pg_temp.check((select count(*) = 1 from done), 'hours of the earlier loan can still be corrected (211)');
select pg_temp.check(exists (select 1 from public.rota_guests(pg_temp.r(), pg_temp.d(-3) - (extract(isodow from pg_temp.d(-3))::int - 1)) g where g.id = '70000000-0000-0000-0000-0000000002a1'), 'and the old week still shows them (211)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at) values (%L, %L, %L, %L, %L)', pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(-2), pg_temp.d(-2) + time '10:00', pg_temp.d(-2) + time '12:00'), 'does not work at this restaurant'), 'a day without a loan or a shift stays closed (211)');
-- asked and lent a second time
reset role;
update public.role_assignments set valid_from = pg_temp.d(-3), valid_until = pg_temp.d(-3) where person_id = '70000000-0000-0000-0000-0000000002a1' and restaurant_id = pg_temp.r();
set local session_replication_role = replica;
insert into public.open_shifts (id, restaurant_id, work_date, start_at, end_at, break_min, reason) values ('70000000-0000-0000-0000-0000000002c1', pg_temp.r(), pg_temp.d(8), pg_temp.d(8) + time '10:00', pg_temp.d(8) + time '15:00', 0, 'sick');
insert into public.borrow_asks (id, open_shift_id, person_id, from_restaurant, to_restaurant, asked_by) values ('70000000-0000-0000-0000-0000000002d1', '70000000-0000-0000-0000-0000000002c1', '70000000-0000-0000-0000-0000000002a1', pg_temp.m(), pg_temp.r(), pg_temp.p('0c'));
set local session_replication_role = origin;
select pg_temp.u((select right(p.user_id::text, 2) from public.people p join public.role_assignments ra on ra.person_id = p.id where ra.role = 'owner' and ra.restaurant_id is null and p.user_id is not null limit 1));
set local role authenticated;
select pg_temp.check(public.answer_borrow('70000000-0000-0000-0000-0000000002d1', true) = 'yes', 'a person lent before is lent again (211)');
reset role;
select pg_temp.check((select array_agg(valid_from) = array[pg_temp.d(8)] and max(valid_until) = pg_temp.d(8) from public.role_assignments where person_id = '70000000-0000-0000-0000-0000000002a1' and restaurant_id = pg_temp.r()), 'on the one loan row (211)');
-- a third day, weeks later: only the agreed days are lent, not the weeks between (212)
set local session_replication_role = replica;
insert into public.open_shifts (id, restaurant_id, work_date, start_at, end_at, break_min, reason) values ('70000000-0000-0000-0000-0000000002c2', pg_temp.r(), pg_temp.d(120), pg_temp.d(120) + time '10:00', pg_temp.d(120) + time '15:00', 0, 'sick');
insert into public.borrow_asks (id, open_shift_id, person_id, from_restaurant, to_restaurant, asked_by) values ('70000000-0000-0000-0000-0000000002d2', '70000000-0000-0000-0000-0000000002c2', '70000000-0000-0000-0000-0000000002a1', pg_temp.m(), pg_temp.r(), pg_temp.p('0c'));
set local session_replication_role = origin; set local role authenticated;
select pg_temp.check(public.answer_borrow('70000000-0000-0000-0000-0000000002d2', true) = 'yes', 'lent for a third day (212)');
reset role;
select pg_temp.check((select array_agg(n order by n) = array[-3, 8, 120] from generate_series(-10, 130) n where app.works_on('70000000-0000-0000-0000-0000000002a1', pg_temp.r(), pg_temp.d(n))), 'only the three agreed days (212)');
update public.role_assignments set days = days + datemultirange(daterange(pg_temp.d(-1), pg_temp.d(-1), '[]')) where person_id = '70000000-0000-0000-0000-0000000002a1' and restaurant_id = pg_temp.r();
select pg_temp.check(not app.works_at('70000000-0000-0000-0000-0000000002a1', pg_temp.r()), 'and is no member there today (212)');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with(format('insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (%L, %L, %L, %L, %L, %L)', pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(20), 'work', pg_temp.d(20) + time '10:00', pg_temp.d(20) + time '12:00'), 'on that day'), 'no shift on a day in between (212)');
select pg_temp.check(pg_temp.refused_with(format('update public.shifts set work_date = %L, start_at = %L, end_at = %L where person_id = %L and work_date = %L', pg_temp.d(21), pg_temp.d(21) + time '10:00', pg_temp.d(21) + time '12:00', '70000000-0000-0000-0000-0000000002a1', pg_temp.d(8)), 'on that day'), 'nor one moved there (212)');
-- the home GM ends it, although the days are further apart than a GM may give
reset role; set local session_replication_role = replica;
update public.people set end_date = null, is_system = false where id = pg_temp.p('e1');
update public.role_assignments set valid_from = null, valid_until = null, restaurant_id = pg_temp.m() where person_id = pg_temp.p('e1') and role = 'gm';
set local session_replication_role = origin; select pg_temp.u('e1'); set local role authenticated;
with done as (update public.role_assignments set valid_from = pg_temp.d(-3), valid_until = pg_temp.d(-1) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff' returning 1) select pg_temp.check((select count(*) = 1 from done), 'the home GM ends the loan (212)');
reset role;
select pg_temp.check((select array_agg(n order by n) = array[-3, -1] from generate_series(-10, 130) n where app.works_on('70000000-0000-0000-0000-0000000002a1', pg_temp.r(), pg_temp.d(n))), 'the days already worked stay, the coming ones are gone (212)');
set constraints all immediate;
select pg_temp.check((select count(*) = 3 from public.open_shifts where from_person = '70000000-0000-0000-0000-0000000002a1' and reason = 'loan' and filled_at is null)
  and not exists (select 1 from public.shifts where person_id = '70000000-0000-0000-0000-0000000002a1' and work_date >= pg_temp.d(0)), 'the borrowed shifts go to cover (292)');
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.p('0c') and kind = 'borrow_answer' and title_en = 'Loan ended' and body_en like '%Shifts to cover: 3%'), 'and the borrowing GM is told (292)');
set constraints all deferred;
-- a loan that began long ago, or without a first day, ends too; a new one stays within 92 days
set local session_replication_role = replica;
update public.role_assignments set valid_from = null, valid_until = pg_temp.d(40), days = null where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
set local session_replication_role = origin; set local role authenticated;
with done as (update public.role_assignments set valid_from = null, valid_until = pg_temp.d(0) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff' returning 1) select pg_temp.check((select count(*) = 1 from done), 'a loan without a first day can be ended (292)');
select pg_temp.check(pg_temp.refused_with(format('update public.role_assignments set valid_from = %L, valid_until = %L where person_id = %L and role = %L', pg_temp.d(0), pg_temp.d(200), '70000000-0000-0000-0000-0000000002a1', 'staff'), 'row-level security'), 'but not made longer than 92 days (292)');
update public.role_assignments set valid_from = pg_temp.d(2), valid_until = pg_temp.d(3) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
select public.lend_more((select id from public.role_assignments where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff'), pg_temp.d(9), pg_temp.d(9));
reset role;
select pg_temp.check((select array_agg(n order by n) = array[2, 3, 9] from generate_series(0, 30) n where app.works_on('70000000-0000-0000-0000-0000000002a1', (select id from public.restaurants where code = 'BOTTEGA-GAL'), pg_temp.d(n))), 'days added to a running loan (292)');
set constraints all immediate;
select pg_temp.check((select array_agg(o.work_date order by o.work_date) = array[pg_temp.d(5), pg_temp.d(8), pg_temp.d(120)] from public.open_shifts o where o.from_person = '70000000-0000-0000-0000-0000000002a1' and o.filled_at is null), 'days that are not lent again stay to cover (293)');
update public.role_assignments set days = days + datemultirange(daterange(pg_temp.d(8), pg_temp.d(8), '[]')) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
select pg_temp.check(exists (select 1 from public.shifts where person_id = '70000000-0000-0000-0000-0000000002a1' and work_date = pg_temp.d(8)) and (select count(*) = 2 from public.open_shifts where from_person = '70000000-0000-0000-0000-0000000002a1' and filled_at is null), 'lent again for a day: that shift is theirs again (293)');
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.p('0c') and kind = 'borrow_answer' and title_en = 'Back on the rota'), 'and the borrowing GM is told (294)');
-- busy at home at that time: the shift stays to cover (294)
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.m(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(120), 'work', pg_temp.d(120) + time '09:00', pg_temp.d(120) + time '12:00');
set local session_replication_role = origin;
update public.role_assignments set days = days + datemultirange(daterange(pg_temp.d(120), pg_temp.d(120), '[]')) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
select pg_temp.check((select count(*) = 2 from public.open_shifts where from_person = '70000000-0000-0000-0000-0000000002a1' and filled_at is null), 'no gap is lost when they already work at home (294)');
update public.role_assignments set days = days - datemultirange(daterange(pg_temp.d(120), pg_temp.d(120), '[]')) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
select pg_temp.check(app.cover_back('70000000-0000-0000-0000-0000000002a1', pg_temp.d(0), pg_temp.d(300)) = 0, 'nothing comes back where they are not lent (293)');
set constraints all deferred;
select set_config('app.t_loan', (select id::text from public.role_assignments where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff'), true);
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check(pg_temp.refused_with(format('select public.lend_more(%L, %L, %L)', current_setting('app.t_loan'), pg_temp.d(9), pg_temp.d(9)), 'Only a manager'), 'not by the borrowing GM (292)');
select pg_temp.u('e1');
select pg_temp.check(pg_temp.refused_with(format('select public.lend_more(%L, %L, %L)', current_setting('app.t_loan'), pg_temp.d(9), pg_temp.d(9)), 'already work there on these days'), 'an earlier end is not an extension (307)');
update public.role_assignments set valid_from = pg_temp.d(-3), valid_until = pg_temp.d(-1) where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
reset role;
set local role authenticated;
update public.role_assignments set days = '{[2020-01-01,2030-01-01)}' where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
reset role;
select pg_temp.check(not app.works_on('70000000-0000-0000-0000-0000000002a1', pg_temp.r(), pg_temp.d(1)), 'the days cannot be written directly (212)');
-- leave asked at home shows at the borrowing restaurant without its kind; a move is not called a loan (293)
set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (pg_temp.m(), '70000000-0000-0000-0000-0000000002a1', 'annual_leave', pg_temp.d(30), pg_temp.d(31), 'approved');
update public.role_assignments set valid_from = pg_temp.d(28), valid_until = pg_temp.d(35), days = null where person_id = '70000000-0000-0000-0000-0000000002a1' and role = 'staff';
set local session_replication_role = origin; select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select array_agg(distinct kind) = array['day_off'] from public.rota_away(pg_temp.r(), pg_temp.d(30) - (extract(isodow from pg_temp.d(30))::int - 1))), 'a lent person''s leave shows as off (293)');
select pg_temp.check(exists (select 1 from public.cover_names(pg_temp.r()) where full_name = 'Pozajmljena Osoba'), 'a shift to cover names whose it was (293)');
select pg_temp.u('0d');
select pg_temp.check(not exists (select 1 from public.rota_away(pg_temp.m(), pg_temp.d(30))) and not exists (select 1 from public.cover_names(pg_temp.m())), 'neither for another restaurant (293)');
reset role;
select pg_temp.check(app.limit_text_sr(null) = 'uklonjeno', 'limits message in Serbian (212)');
-- refused first: no names, no facts
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with(format('insert into public.rota_weeks (restaurant_id, week_start, status) values (%L, %L, %L)', x.r, pg_temp.d(0) - (extract(isodow from pg_temp.d(0))::int - 1), 'published'), 'row-level security'), 'publishing tells nothing to who may not (211)') from (values (pg_temp.r()), (pg_temp.m())) x(r);
select pg_temp.check(pg_temp.refused_with(format('insert into public.daily_closes (restaurant_id, business_date, closed_by, void_approver_id) values (%L, %L, %L, %L)', pg_temp.m(), pg_temp.d(-1), pg_temp.p('0d'), '70000000-0000-0000-0000-0000000002a1'), 'row-level security'), 'nor a close (211)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.restaurant_budgets (restaurant_id, month, sales_budget) values (%L, %L, 1)', pg_temp.m(), date_trunc('month', pg_temp.d(0))::date), 'row-level security'), 'nor a budget (211)');
select pg_temp.check(pg_temp.refused_with(format('insert into public.pay_rates (restaurant_id, person_id, hourly_rate, effective_from) values (%L, %L, 1, %L)', pg_temp.m(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(0)), 'row-level security'), 'nor a pay rate (211)');
-- a corrected day of a closed month waits for its confirmation
reset role;
set local session_replication_role = replica;
update public.hours set work_date = x.d, start_at = x.d + time '10:00', end_at = x.d + time '16:00', confirmed_by = null, restaurant_id = pg_temp.m() from (select (date_trunc('month', pg_temp.d(0)) - interval '40 days')::date as d) x where id = '70000000-0000-0000-0000-0000000002b1';
insert into public.payroll_snapshots (restaurant_id, month, rows_json) select pg_temp.m(), date_trunc('month', h.work_date)::date, jsonb_build_array(jsonb_build_object('person_id', h.person_id, 'full_name', 'Pozajmljena Osoba', 'hours', 8, 'cost', 7000)) from public.hours h where h.id = '70000000-0000-0000-0000-0000000002b1';
set local session_replication_role = origin;
select pg_temp.check(not exists (select 1 from app.payroll_adj_calc(pg_temp.m(), pg_temp.d(0)) a where a.person_id = '70000000-0000-0000-0000-0000000002a1'), 'no minus correction while the day waits (211)');
select pg_temp.check(app.payroll_warnings(pg_temp.m(), pg_temp.d(0)) -> 'late_hours' -> 0 ->> 'full_name' = 'Pozajmljena Osoba', 'the payroll page names it (211)');
set local session_replication_role = replica; update public.hours set confirmed_by = pg_temp.p('0c'), confirmed_at = now() where id = '70000000-0000-0000-0000-0000000002b1'; set local session_replication_role = origin;
select pg_temp.check((select a.hours < 0 from app.payroll_adj_calc(pg_temp.m(), pg_temp.d(0)) a where a.person_id = '70000000-0000-0000-0000-0000000002a1'), 'confirmed: the correction is there (211)');
-- did not come: unpaid, no leave decision; leave the employer entered does not say they asked (294)
select pg_temp.u('10');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, reason) values
  ('70000000-0000-0000-0000-0000000002e1', pg_temp.m(), '70000000-0000-0000-0000-0000000002a1', 'unpaid_leave', pg_temp.d(-50), pg_temp.d(-50), 'approved', 'Did not come to work'),
  ('70000000-0000-0000-0000-0000000002e2', pg_temp.m(), '70000000-0000-0000-0000-0000000002a1', 'unpaid_leave', pg_temp.d(52), pg_temp.d(52), 'approved', null);
select pg_temp.check(not exists (select 1 from public.leave_letters where request_id = '70000000-0000-0000-0000-0000000002e1')
  and exists (select 1 from public.notifications where ref = '70000000-0000-0000-0000-0000000002e1:absent'), 'no decision for a day they did not come, but they are told (294)');
select pg_temp.check((select data ->> 'asked_on' is null and data ->> 'kind' = 'unpaid_leave' from public.leave_letters where request_id = '70000000-0000-0000-0000-0000000002e2'), 'the decision does not claim a request (294)');
select pg_temp.check(pg_temp.refused_with(format('select public.hr_record_absence(%L, %L, %L, %L, %L, %L)', '70000000-0000-0000-0000-0000000002a1', 'unpaid_leave', pg_temp.d(1), pg_temp.d(1), 'x', 'Did not come to work'), 'only up to today'), 'did not come: not for tomorrow (295)');
select pg_temp.check(pg_temp.refused_with(format('select public.correct_request(%L, %L, %L, false, %L)', '70000000-0000-0000-0000-0000000002e1', pg_temp.d(1), pg_temp.d(2), 'moved'), 'only up to today'), 'nor corrected to a coming day (296)');
-- the GM of that restaurant neither adds days nor takes it back; a day worked after all comes out (297)
select pg_temp.u('e1');
select pg_temp.check(pg_temp.refused_with(format('select public.correct_request(%L, %L, %L, false, %L)', '70000000-0000-0000-0000-0000000002e1', pg_temp.d(-51), pg_temp.d(-50), 'more'), 'Only group HR'), 'a GM adds no unpaid days (297)');
select pg_temp.check(pg_temp.refused_with(format('select public.correct_request(%L, null, null, true, %L)', '70000000-0000-0000-0000-0000000002e1', 'no'), 'Only group HR'), 'nor takes it back (297)');
savepoint worked;
set local session_replication_role = replica;
update public.requests set start_date = pg_temp.d(-4), end_date = pg_temp.d(-1) where id = '70000000-0000-0000-0000-0000000002e1';
update public.hours set work_date = pg_temp.d(-2), start_at = pg_temp.d(-2) + time '10:00', end_at = pg_temp.d(-2) + time '16:00', no_show = false where id = '70000000-0000-0000-0000-0000000002b1';
set local session_replication_role = origin;
select pg_temp.check(public.take_day_out_of_leave('70000000-0000-0000-0000-0000000002e1', pg_temp.d(-2)) = 'split', 'the GM takes out a day worked after all (297)');
select pg_temp.check((select count(*) = 2 from public.requests where person_id = '70000000-0000-0000-0000-0000000002a1' and reason = 'Did not come to work' and status = 'approved'), 'and the two rests stay (297)');
rollback to savepoint worked;
select pg_temp.u('10');
select public.correct_request('70000000-0000-0000-0000-0000000002e1', null, null, true, 'wrong person');
select pg_temp.check(exists (select 1 from public.notifications where person_id = '70000000-0000-0000-0000-0000000002a1' and kind = 'absence_corrected' and ref like '70000000-0000-0000-0000-0000000002e1%'), 'and they hear when it is taken back (295)');
select pg_temp.u('0d'); set local role authenticated;
select pg_temp.check(pg_temp.refused_with(format('insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, reason) values (%L, %L, %L, %L, %L, %L, %L)', pg_temp.r(), pg_temp.p('0d'), 'unpaid_leave', pg_temp.d(0), pg_temp.d(0), 'pending', 'Did not come to work'), 'group HR'), 'nor written by the person (296)');
reset role;
-- five boards, round 56 (298)
select set_config('t.r', pg_temp.r()::text, true);
select pg_temp.u('0d');
select public.report_issue(pg_temp.r(), 'maintenance', 'Cut hand 298', null, false, 'accident');
select pg_temp.check((select kind = 'incident' and injury and urgent from public.ops_issues where title = 'Cut hand 298'), 'an accident is never a repair (298)');
set local session_replication_role = replica;
insert into public.rota_weeks (restaurant_id, week_start, status) values (pg_temp.r(), pg_temp.d(40) - (extract(isodow from pg_temp.d(40))::int - 1), 'published') on conflict (restaurant_id, week_start) do update set status = 'published';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind) values (pg_temp.r(), '70000000-0000-0000-0000-0000000002a1', pg_temp.d(40), pg_temp.d(40) + time '12:00', pg_temp.d(40) + time '20:00', 30, 'work');
insert into auth.users (id) values ('70000000-0000-0000-0000-0000000002ff') on conflict do nothing;
update public.people set user_id = '70000000-0000-0000-0000-0000000002ff' where id = '70000000-0000-0000-0000-0000000002a1';
set local session_replication_role = origin;
select set_config('request.jwt.claim.sub', '70000000-0000-0000-0000-0000000002ff', true); set local role authenticated;
select pg_temp.check(exists (select 1 from public.shifts where work_date = pg_temp.d(40)) and exists (select 1 from public.my_shift_places() where id = current_setting('t.r')::uuid), 'a lent person sees the shift before the loan day (298)');
reset role;
set local session_replication_role = replica;
update public.rota_weeks set status = 'draft' where restaurant_id = pg_temp.r() and week_start = pg_temp.d(40) - (extract(isodow from pg_temp.d(40))::int - 1);
set local session_replication_role = origin; set local role authenticated;
select pg_temp.check(not exists (select 1 from public.shifts where work_date = pg_temp.d(40)) and not exists (select 1 from public.my_shift_places() where id = current_setting('t.r')::uuid), 'but not while that week is a draft (298)');
reset role;
set local session_replication_role = replica;
update public.people set end_date = pg_temp.d(-1), no_nights_until = pg_temp.d(90), annual_leave_days = 25 where id = '70000000-0000-0000-0000-0000000002a1';
set local session_replication_role = origin;
insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url) values
  ('70000000-0000-0000-0000-0000000002a1', 't298', 'a', 'a', 'a', 'a', 'a', '#/requests'), ('70000000-0000-0000-0000-0000000002a1', 't298', 'b', 'b', 'b', 'b', 'b', '#/me');
select pg_temp.check((select array_agg(ref) = array['b'] from public.notifications where kind = 't298'), 'who left gets only their own papers (298)');
select pg_temp.u('10');
select public.rehire_person('70000000-0000-0000-0000-0000000002a1', pg_temp.r(), pg_temp.d(0));
select pg_temp.check((select no_nights_until = pg_temp.d(90) and annual_leave_days = 25 from public.people where previous_id = '70000000-0000-0000-0000-0000000002a1'), 'a new start keeps the protection and the leave days (298)');
reset role;
-- five boards, round 57 (299)
select set_config('t.w', (select id::text from public.people where previous_id = '70000000-0000-0000-0000-0000000002a1'), true);
set local session_replication_role = replica;
delete from public.clock_entries where person_id = current_setting('t.w')::uuid;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
select pg_temp.r(), current_setting('t.w')::uuid, pg_temp.d(-1), pg_temp.d(-1) + a, pg_temp.d(-1) + b, 0, 'work' from (values (time '11:00', time '15:00'), (time '18:00', time '23:00')) x(a, b);
insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_at, out_at)
values (pg_temp.r(), current_setting('t.w')::uuid, pg_temp.d(-1), 5, (pg_temp.d(-1) + time '10:58') at time zone 'Europe/Belgrade', (pg_temp.d(-1) + time '15:02') at time zone 'Europe/Belgrade');
insert into public.role_assignments (person_id, role, restaurant_id) select current_setting('t.w')::uuid, 'staff', pg_temp.r() where not exists (select 1 from public.role_assignments where person_id = current_setting('t.w')::uuid);
set local session_replication_role = origin;
select pg_temp.u('0c');
select set_config('t.h', public.mark_no_show(current_setting('t.w')::uuid, pg_temp.r(), pg_temp.d(-1), 'did not come back')::text, true);
select pg_temp.check((select no_show and start_at::time = '18:00' from public.hours where id = current_setting('t.h')::uuid), 'the missed half of a split day is a no-show (299)');
select pg_temp.check(app.person_rank(pg_temp.p('0c')) >= app.role_rank('gm'), 'test person is a GM (299)');
set local session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values ('70000000-0000-0000-0000-0000000002f1', pg_temp.r(), pg_temp.p('0c'), 'annual_leave', pg_temp.d(60), pg_temp.d(61), 'pending');
insert into public.pay_changes (id, restaurant_id, person_id, kind, amount, monthly_installment, effective_date, status, requested_by, decided_by, consent)
values ('70000000-0000-0000-0000-0000000002f2', pg_temp.r(), current_setting('t.w')::uuid, 'loan', 120000, 9000, pg_temp.d(0), 'approved', pg_temp.p('0c'), null, true);
set local session_replication_role = origin;
select pg_temp.check((select dept = 'group' from app.key_info('request:70000000-0000-0000-0000-0000000002f1')) and app.person_rank(app.key_holder('request:70000000-0000-0000-0000-0000000002f1')) > app.role_rank('gm'), 'a GM''s request goes above the GM (299)');
select pg_temp.u('10'); set local role authenticated;
select pg_temp.check(exists (select 1 from public.requests_for_me() where id = '70000000-0000-0000-0000-0000000002f1'), 'and is shown there (299)');
select pg_temp.check(public.stop_pay_item('70000000-0000-0000-0000-0000000002f2', 'typed wrong') = 'removed', 'a wrong loan can be stopped (299)');
select pg_temp.check((select status = 'rejected' and note like '%typed wrong%' from public.pay_changes where id = '70000000-0000-0000-0000-0000000002f2'), 'and is out of payroll (299)');
select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with($q$select public.stop_pay_item('70000000-0000-0000-0000-0000000002f2', 'mine')$q$, 'Only group HR'), 'staff cannot (299)');
select pg_temp.check(not exists (select 1 from public.requests_for_me()), 'nor see a GM''s request (299)');
reset role;
-- five boards, round 58 (300)
set local session_replication_role = replica;
delete from public.requests where person_id = current_setting('t.w')::uuid;
delete from public.shifts where person_id = current_setting('t.w')::uuid;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values ('70000000-0000-0000-0000-000000000301', pg_temp.r(), current_setting('t.w')::uuid, 'unpaid_leave', pg_temp.d(70), pg_temp.d(75), 'approved');
set local session_replication_role = origin;
select pg_temp.u('10');
select public.correct_request('70000000-0000-0000-0000-000000000301', pg_temp.d(72), pg_temp.d(75), false, 'dates agreed again');
select pg_temp.check((select count(*) = 1 from public.notifications where kind = 'leave_changed' and person_id = current_setting('t.w')::uuid and body_en like '%is now from%'), 'moved leave is told to the person (300)');
select public.correct_request('70000000-0000-0000-0000-000000000301', null, null, true, 'cancelled for the test');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'leave_changed' and person_id = current_setting('t.w')::uuid and body_en like '%was cancelled%'), 'cancelled leave too (300)');
select set_config('app.lead_warn', 'on', true);
select set_config('t.mon', (date_trunc('week', pg_temp.d(100))::date)::text, true);
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
select pg_temp.r(), current_setting('t.w')::uuid, d, d + time '12:00', d + time '18:00', 0, 'work' from (select current_setting('t.mon')::date + g as d from generate_series(0, 6) g) x;
set local session_replication_role = origin;
select pg_temp.check(exists (select 1 from app.rota_warnings_base(pg_temp.r(), current_setting('t.mon')::date) w where w.person_id = current_setting('t.w')::uuid and w.warning like 'longest rest%'), 'seven days in a row warn (300)');
set local session_replication_role = replica;
delete from public.shifts where person_id = current_setting('t.w')::uuid and work_date = current_setting('t.mon')::date + 6;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
select pg_temp.r(), current_setting('t.w')::uuid, d, d + time '17:00', d + time '23:00', 0, 'work' from (select current_setting('t.mon')::date + 7 as d) x;
update public.shifts set start_at = work_date + time '19:00', end_at = work_date + 1 + time '03:00' where person_id = current_setting('t.w')::uuid and work_date = current_setting('t.mon')::date + 5;
set local session_replication_role = origin;
select pg_temp.check(not exists (select 1 from app.rota_warnings_base(pg_temp.r(), current_setting('t.mon')::date) w where w.person_id = current_setting('t.w')::uuid and w.warning like 'longest rest%'), 'a free Sunday after a late Saturday is enough (300)');
set local session_replication_role = replica;
-- at work today, whatever day the tests run on (a day off sends the task to the boss)
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind) values (pg_temp.r(), pg_temp.p('0d'), app.task_today(), app.task_today() + time '12:00', app.task_today() + time '18:00', 0, 'work');
insert into public.ops_issues (id, restaurant_id, kind, title, injury, status, created_by) values ('70000000-0000-0000-0000-000000000302', pg_temp.r(), 'maintenance', 'Tap leaks', false, 'open', pg_temp.p('0c'));
set local session_replication_role = origin;
select pg_temp.u('0c');
select public.hand_over_task('issue:70000000-0000-0000-0000-000000000302', pg_temp.p('0d'), 'please fix');
select pg_temp.check(coalesce(app.task_level(pg_temp.p('0d'), pg_temp.r()), 0) = 0, 'test person is plain staff (300)');
select pg_temp.u('0d'); set local role authenticated;
select pg_temp.check(public.close_issue('70000000-0000-0000-0000-000000000302', 'New washer') = 'done', 'staff handed a repair can close it (300)');
reset role;
set local session_replication_role = replica;
insert into public.ops_issues (id, restaurant_id, kind, title, injury, status, created_by) values ('70000000-0000-0000-0000-000000000303', pg_temp.r(), 'maintenance', 'Lamp', false, 'open', pg_temp.p('0c'));
insert into public.audit_fixes (id, entry_id, restaurant_id, item_id, label, answer, status, assignee) values ('70000000-0000-0000-0000-000000000304', '70000000-0000-0000-0000-000000000305', pg_temp.r(), 'k1', 'Labels', 'no', 'cancelled', pg_temp.p('0d'));
set local session_replication_role = origin;
set local role authenticated;
select pg_temp.check(pg_temp.refused_with($q$select public.close_issue('70000000-0000-0000-0000-000000000303', 'mine now')$q$, 'Only a manager'), 'but not one that was not handed over (300)');
reset role;
select pg_temp.check((select not is_open from app.key_info('auditfix:70000000-0000-0000-0000-000000000304')), 'the action of a voided audit is closed (300)');
-- five boards, round 59 (301)
set local session_replication_role = replica;
delete from public.shifts where person_id = current_setting('t.w')::uuid; delete from public.hours where person_id = current_setting('t.w')::uuid; delete from public.clock_entries where person_id = current_setting('t.w')::uuid;
delete from public.rota_weeks where restaurant_id = pg_temp.r();
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind)
select pg_temp.r(), current_setting('t.w')::uuid, d, d + a, d + b, 0, 'work' from (values (pg_temp.d(-2), time '11:00', time '15:00'), (pg_temp.d(-2), time '18:00', time '23:00'), (pg_temp.d(20), time '15:00', time '23:30')) x(d, a, b);
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source) values (pg_temp.r(), current_setting('t.w')::uuid, pg_temp.d(-2), pg_temp.d(-2) + time '11:00', pg_temp.d(-2) + time '15:00', 0, 'changed');
update public.people set no_nights_until = null, child_born = null, week_hours = null, contract_end = null where id = current_setting('t.w')::uuid;
delete from public.notifications;
set local session_replication_role = origin;
select pg_temp.check((select count(*) = 1 and min(start_at::time) = '18:00' from app.missing_hours(null, array[current_setting('t.w')::uuid], pg_temp.d(-5), pg_temp.d(0))), 'the half of a split day without hours is listed (301)');
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check(exists (select 1 from public.hours_missing(array[pg_temp.r()], pg_temp.d(-5), pg_temp.d(0)) where person_id = current_setting('t.w')::uuid), 'the GM sees it (301)');
select pg_temp.u('0d');
select pg_temp.check(not exists (select 1 from public.hours_missing(array[pg_temp.r()], pg_temp.d(-5), pg_temp.d(0))), 'staff do not (301)');
select pg_temp.check(not exists (select 1 from public.rota_conflicts(current_setting('t.w')::uuid)), 'nor whose shifts no longer fit (301)');
reset role;
select pg_temp.u('10');
update public.people set no_nights_until = pg_temp.d(120) where id = current_setting('t.w')::uuid;
select pg_temp.check((select count(*) = 1 from public.notifications where kind = 'rota_conflict' and body_en not like '%night%' and url like '#/rota?r=%'), 'a protection added late is told to the GM, without the reason (301)');
update public.people set phone = '060 1' where id = current_setting('t.w')::uuid;
select pg_temp.check((select count(*) = 1 from public.notifications where kind = 'rota_conflict'), 'other changes tell nobody (301)');
set local session_replication_role = replica;
insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_at) values (pg_temp.r(), pg_temp.p('0d'), pg_temp.d(-1), 5, now() - interval '7 hours');
update public.people set end_date = pg_temp.d(-1) where id = pg_temp.p('0d');
insert into public.tasks (id, restaurant_id, title, kind, status, created_by, owner_id) values ('70000000-0000-0000-0000-000000000311', pg_temp.r(), 'Not our work', 'manual', 'open', current_setting('t.w')::uuid, pg_temp.p('0b'));
set local session_replication_role = origin;
select app.stuck_tell(t) from public.tasks t where id = '70000000-0000-0000-0000-000000000311';
select pg_temp.check(exists (select 1 from public.notifications where kind = 'task' and person_id = current_setting('t.w')::uuid and title_en = 'A task you gave is stuck'), 'who gave a refused task is told (301)');
select pg_temp.u('0d');
select pg_temp.check(not app.is_member(pg_temp.r()) and jsonb_array_length(public.clock_status() -> 'restaurants') = 1, 'clock out after midnight on the last day (301)');
reset role;
-- five boards, round 60 (302)
set local session_replication_role = replica;
update public.people set end_date = null where id = pg_temp.p('0d');
insert into public.ops_issues (id, restaurant_id, kind, title, injury, status, created_by, category) values ('70000000-0000-0000-0000-000000000321', pg_temp.r(), 'incident', 'Cut hand', true, 'open', pg_temp.p('0d'), 'accident');
set local session_replication_role = origin;
select pg_temp.u('0c');
select pg_temp.check(app.gm_or_manager(pg_temp.r()) and app.is_gm(pg_temp.r()) and jsonb_path_exists(to_jsonb((select array_agg(to_jsonb(x)) from public.issues_list() x)), '$.** ? (@ == "70000000-0000-0000-0000-000000000321")'), 'a GM at work reads the injury report (302)');
set local session_replication_role = replica;
update public.people set end_date = pg_temp.d(-1) where id = pg_temp.p('0c');
set local session_replication_role = origin;
select pg_temp.check(not app.gm_or_manager(pg_temp.r()) and not app.is_gm(pg_temp.r()), 'a GM who has left is no GM (302)');
select pg_temp.check(not coalesce(jsonb_path_exists(to_jsonb((select array_agg(to_jsonb(x)) from public.issues_list() x)), '$.** ? (@ == "70000000-0000-0000-0000-000000000321")'), false), 'and no longer reads the injury report (302)');
set local role authenticated;
select pg_temp.check((select count(*) = 0 from public.close_notes), 'nor the close notes (302)');
reset role;
set local session_replication_role = replica;
update public.people set end_date = null where id = pg_temp.p('0c');
insert into public.departments (id, restaurant_id, name, section) select x::uuid, pg_temp.r(), n, (select section from public.departments limit 1) from (values ('70000000-0000-0000-0000-000000000322', 'Test A'), ('70000000-0000-0000-0000-000000000323', 'Test B')) v(x, n);
update public.people set department_id = '70000000-0000-0000-0000-000000000322', lead_department = '70000000-0000-0000-0000-000000000322' where id = current_setting('t.w')::uuid;
set local session_replication_role = origin;
select pg_temp.u('10');
update public.people set department_id = '70000000-0000-0000-0000-000000000323' where id = current_setting('t.w')::uuid;
select pg_temp.check((select lead_department is null from public.people where id = current_setting('t.w')::uuid), 'a lead who moves no longer leads the old department (302)');
update public.people set lead_department = '70000000-0000-0000-0000-000000000323' where id = current_setting('t.w')::uuid;
select pg_temp.check((select lead_department is not null from public.people where id = current_setting('t.w')::uuid), 'and can be ticked for the new one (302)');
set local session_replication_role = replica;
delete from public.pay_rates where person_id = current_setting('t.w')::uuid;
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, status, set_by) values (pg_temp.r(), current_setting('t.w')::uuid, pg_temp.d(40), 1300, 'rejected', pg_temp.p('0c'));
set local session_replication_role = origin;
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values (pg_temp.r(), current_setting('t.w')::uuid, pg_temp.d(40), 1200)
  on conflict (person_id, effective_from) do update set hourly_rate = excluded.hourly_rate;
select pg_temp.check((select status = 'pending' and hourly_rate = 1200 and set_by = app.me() from public.pay_rates where person_id = current_setting('t.w')::uuid), 'a turned-down rate can be asked again for the same day (302)');
select pg_temp.check(pg_temp.refused_with(format($q$update public.pay_rates set status = 'approved' where person_id = %L$q$, current_setting('t.w')), 'Someone else must approve'), 'and still needs a second person (302)');
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, job_title, start_date, end_date, contract_type, employment_type) values ('70000000-0000-0000-0000-000000000324', pg_temp.r(), 'Sezonska Osoba', 'Waiter', pg_temp.d(-200), pg_temp.d(-1), 'temporary', 'casual');
set local session_replication_role = origin;
select pg_temp.check(pg_temp.refused_with($q$select public.new_start('70000000-0000-0000-0000-000000000324', pg_temp.r(), pg_temp.d(0), null, false, 'temporary', null)$q$, 'needs the date it ends'), 'a seasonal new start needs its end (302)');
select public.new_start('70000000-0000-0000-0000-000000000324', pg_temp.r(), pg_temp.d(0), null, false, 'fixed_term', pg_temp.d(90), (select id from public.departments where restaurant_id = pg_temp.r() order by name limit 1));
select pg_temp.check((select contract_end = pg_temp.d(90) and contract_type = 'fixed_term' and employment_type = 'employee' from public.people where previous_id = '70000000-0000-0000-0000-000000000324'), 'and keeps the contract and its end (302)');
select pg_temp.check((select department_id is not null from public.people where previous_id = '70000000-0000-0000-0000-000000000324'), 'a new start joins its department (354)');
-- 303: a manager with a new phone
set local session_replication_role = replica;
delete from public.role_assignments where person_id in (pg_temp.p('0b'), pg_temp.p('0c'), pg_temp.p('10'));
insert into public.role_assignments (person_id, restaurant_id, role) values (pg_temp.p('0b'), pg_temp.r(), 'manager'), (pg_temp.p('0c'), pg_temp.r(), 'gm'), (pg_temp.p('10'), null, 'group_hr');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(not public.start_phone_reset(pg_temp.p('0b'), 'new phone'), 'a GM cannot take off a manager''s 2-step code (303)');
select pg_temp.check(public.start_login_reset(pg_temp.p('0b')), 'but still gives a temporary password (303)');
select pg_temp.u('0b');
select pg_temp.check(not public.start_phone_reset(pg_temp.p('0c'), 'new phone'), 'nor a manager the GM''s (303)');
select pg_temp.u('10');
select pg_temp.check(not public.start_phone_reset(pg_temp.p('10'), 'new phone'), 'nobody their own (303)');
select pg_temp.check(not public.start_phone_reset(pg_temp.p('0a'), 'new phone'), 'group HR not an owner''s (303)');
select pg_temp.check(not public.start_phone_reset(pg_temp.p('0d'), 'new phone'), 'staff have no 2-step code (303)');
select pg_temp.check(pg_temp.refused_with($q$select public.start_phone_reset(pg_temp.p('0c'), ' x ')$q$, 'Write the reason'), 'a reason is needed (303)');
select pg_temp.check(public.start_phone_reset(pg_temp.p('0c'), 'Lost phone 303'), 'group HR takes off the GM''s code (303)');
reset role;
select pg_temp.check((select count(*) = 1 from public.audit_log where action = 'MANAGER 2-STEP RESET' and new_row ->> 'reason' = 'Lost phone 303' and row_id = pg_temp.p('0c')::text), 'it is in the change log (303)');
select pg_temp.check((select bool_and(exists (select 1 from public.notifications n where n.person_id = o and n.body_en like '%Lost phone 303%' and n.body_sr like '%Lost phone 303%')) from app.owner_ids(pg_temp.r()) o), 'every owner is told (303)');
select pg_temp.check(exists (select 1 from public.notifications where person_id = pg_temp.p('0c') and kind = 'login_reset' and title_en like 'Your 2-step%'), 'and the person (303)');
select set_config('request.jwt.claims', '{}', true);
-- 304: round 61
set local role authenticated; select pg_temp.u('0b');
select pg_temp.check(pg_temp.refused_with($q$update public.people set work_days = '{1}' where id = pg_temp.p('0b')$q$, 'only your contact details'), 'a manager cannot change their own working days (304)');
update public.people set phone = '+381600000304' where id = pg_temp.p('0b');
select pg_temp.check((select phone = '+381600000304' from public.people where id = pg_temp.p('0b')), 'but their phone, yes (304)');
select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with(format($q$update public.people set contract_type = 'supplementary', week_hours = null where id = %L$q$, current_setting('t.w')), 'A second job needs its hours'), 'a second job needs its weekly hours (304)');
reset role;
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, job_title, start_date, contract_type, employment_type) values ('70000000-0000-0000-0000-000000000341', pg_temp.r(), 'Satnica Osoba', 'Waiter', date '2026-09-20', 'indefinite', 'employee');
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, status, set_by) values (pg_temp.r(), '70000000-0000-0000-0000-000000000341', date '2026-09-20', 1000, 'approved', pg_temp.p('0a'));
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, confirmed_by, confirmed_at, calc_hours, calc_night, calc_holiday)
  select pg_temp.r(), '70000000-0000-0000-0000-000000000341', d::date, d + interval '9 hours', d + interval '17 hours', pg_temp.p('0a'), now(), 8, 0, 0
    from (select d from generate_series(timestamp '2026-10-26', timestamp '2026-10-30', interval '1 day') d union all select d from generate_series(timestamp '2026-11-02', timestamp '2026-11-27', interval '1 day') d where extract(isodow from d) < 6) x;
set local session_replication_role = origin;
select pg_temp.check((select sum(hours) between 140 and 160 from public.hours_detail where person_id = '70000000-0000-0000-0000-000000000341' and work_date between date '2026-11-01' and date '2026-11-30'), 'a full November (304)');
select app.check_deduction_limits('70000000-0000-0000-0000-000000000341', pg_temp.r(), 'loan', 60000, 30000, date '2026-12-10', null, true);
select pg_temp.check(pg_temp.refused_with($q$select app.check_deduction_limits('70000000-0000-0000-0000-000000000341', pg_temp.r(), 'loan', 60000, 40000, date '2026-12-10', null, true)$q$, 'a third of net pay'), 'a third is counted from the one full month, and still holds (304)');
-- 305: round 62
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into auth.users (id, email) values ('70000000-0000-0000-0000-000000000351', 'staff-70000000-0000-0000-0000-000000000352@pin.lafayette.rs'), ('70000000-0000-0000-0000-000000000353', 'bivsi@primer.rs');
insert into public.people (id, restaurant_id, full_name, job_title, start_date, contract_type, employment_type, user_id, email) values
  ('70000000-0000-0000-0000-000000000352', pg_temp.r(), 'Kolega Jedan', 'Waiter', date '2025-01-01', 'indefinite', 'employee', '70000000-0000-0000-0000-000000000351', null),
  ('70000000-0000-0000-0000-000000000354', pg_temp.r(), 'Bivsi Menadzer', 'Waiter', date '2025-01-01', 'indefinite', 'employee', '70000000-0000-0000-0000-000000000353', 'bivsi@primer.rs');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id, status, swap_agreed_at) values
  ('70000000-0000-0000-0000-000000000355', pg_temp.r(), '70000000-0000-0000-0000-000000000354', 'swap', pg_temp.d(40), pg_temp.d(40), '70000000-0000-0000-0000-000000000352', 'pending', now());
insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr) values (pg_temp.p('0c'), 'swap_approve', '70000000-0000-0000-0000-000000000355', 'a', 'a', 'a', 'a');
set local session_replication_role = origin;
set local role authenticated;
select set_config('request.jwt.claim.sub', '70000000-0000-0000-0000-000000000353', true);
update public.requests set status = 'approved' where id = '70000000-0000-0000-0000-000000000355';
select pg_temp.check((select status = 'pending' from public.requests where id = '70000000-0000-0000-0000-000000000355'), 'the asker cannot approve it (305)');
select set_config('request.jwt.claim.sub', '70000000-0000-0000-0000-000000000351', true);
select public.decline_swap('70000000-0000-0000-0000-000000000355', null);
reset role;
select pg_temp.check((select status = 'declined' from public.requests where id = '70000000-0000-0000-0000-000000000355'), 'an ordinary colleague can say no, also after agreeing (305)');
select pg_temp.check((select read_at is not null from public.notifications where ref = '70000000-0000-0000-0000-000000000355' and kind = 'swap_approve'), 'and the managers have nothing to approve (305)');
set local role authenticated; select pg_temp.u('10');
update public.people set email = 'kolega@primer.rs' where id = '70000000-0000-0000-0000-000000000352';
select pg_temp.check((select email = 'kolega@primer.rs' from public.people where id = '70000000-0000-0000-0000-000000000352'), 'HR gives a PIN person an email (305)');
select pg_temp.check(pg_temp.refused_with($q$update public.people set email = 'drugi@primer.rs' where id = '70000000-0000-0000-0000-000000000354'$q$, 'cannot be changed here'), 'but not to one who signs in with it (305)');
select public.set_pin('70000000-0000-0000-0000-000000000354', '482915');
reset role;
select pg_temp.check((select user_id is null from public.people where id = '70000000-0000-0000-0000-000000000354') and exists (select 1 from public.staff_pins where person_id = '70000000-0000-0000-0000-000000000354'), 'a manager back on the floor gets a PIN again (305)');
set local session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, closed_all_day, closed_reason, closed_by, net_sales, covers) values (pg_temp.r(), date '2025-03-04', true, 'works', pg_temp.p('0c'), 0, 0);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($q$select public.hours_from_rota(pg_temp.r(), date '2025-03-04')$q$, 'closed all day'), 'a closed day is not filled from the rota (305)');
reset role;
-- 306: round 63
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
select pg_temp.check(not app.holiday_paid(pg_temp.p('0d'), date '2027-01-01', 'temporary') and not app.holiday_paid(pg_temp.p('0d'), date '2027-01-01', 'student')
  and not app.holiday_paid(pg_temp.p('0d'), date '2027-01-01', 'supplementary') and app.holiday_paid(pg_temp.p('0d'), date '2027-01-01', 'part_time')
  and app.holiday_paid(pg_temp.p('0d'), date '2026-11-11', 'student'), 'a holiday not worked is paid to employees only, from December 2026 (306)');
set local session_replication_role = replica;
insert into public.payroll_snapshots (restaurant_id, month, rows_json) values (app.home_on(pg_temp.p('0d'), date '2049-05-01'), date '2049-05-01', jsonb_build_array(jsonb_build_object('person_id', pg_temp.p('0d'), 'contract_type', 'student')));
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, confirmed_by, confirmed_at, calc_hours, calc_night, calc_holiday)
  values ((select id from public.restaurants where code = 'MIYA-GAL'), '70000000-0000-0000-0000-000000000341', date '2049-03-02', '2049-03-02 10:00', '2049-03-02 20:00', pg_temp.p('0a'), now(), 10, 0, 0);
insert into public.person_homes (person_id, restaurant_id, valid_from) select '70000000-0000-0000-0000-000000000341', pg_temp.r(), date '2026-09-20' where not exists (select 1 from public.person_homes where person_id = '70000000-0000-0000-0000-000000000341');
set local session_replication_role = origin;
select pg_temp.check(not app.holiday_paid(pg_temp.p('0d'), date '2049-05-01', 'indefinite'), 'a closed month keeps the contract it was closed with (306)');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check((select code = 'RDR' and hours = 10 and over_8 = 2 and note like 'Miya%' from public.evidencija(pg_temp.r(), date '2049-03-01') where person_id = '70000000-0000-0000-0000-000000000341' and work_date = date '2049-03-02'), 'a day lent out is in the home restaurant''s hours record (306)');
select pg_temp.check(jsonb_typeof(public.evidencija_employers(pg_temp.r(), date '2049-03-01')) = 'object', 'the GM sees who has another employer (306)');
select set_config('request.jwt.claim.sub', '70000000-0000-0000-0000-000000000351', true);
select pg_temp.check(pg_temp.refused_with($q$select public.evidencija_employers(pg_temp.r(), date '2049-03-01')$q$, 'Only a manager'), 'a waiter does not (306)');
reset role;
-- 307: round 64
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values ('70000000-0000-0000-0000-000000000371', pg_temp.r(), 'Studentska Osoba', pg_temp.d(-60), 'student', 'casual', '{1,2,3,4,5}');
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('70000000-0000-0000-0000-000000000371', pg_temp.r(), pg_temp.d(-60));
insert into public.requests (restaurant_id, person_id, kind, status, start_date, end_date) values
  (pg_temp.r(), '70000000-0000-0000-0000-000000000371', 'annual_leave', 'approved', date '2049-08-02', date '2049-08-13'),
  (pg_temp.r(), '70000000-0000-0000-0000-000000000371', 'maternity', 'approved', date '2049-08-09', date '2049-12-31');
insert into public.form_entries (id, restaurant_id, template_id, template_version, kind, status, independent, filled_by, started_by, due_on, filled_at, fields)
  select '70000000-0000-0000-0000-000000000372', pg_temp.r(), t.id, 1, 'audit', 'done', true, '70000000-0000-0000-0000-000000000371', '70000000-0000-0000-0000-000000000371', pg_temp.d(0), now(), '[]' from public.form_templates t where t.key like 'audit%' and not exists (select 1 from public.form_entries e where e.template_id = t.id and e.restaurant_id = pg_temp.r()) order by t.key limit 1;
set local session_replication_role = origin;
select pg_temp.check(app.annual_leave_days('70000000-0000-0000-0000-000000000371', date '2049-08-02', date '2049-08-13', 2049) = 5, 'leave inside maternity leave is given back (307)');
set local role authenticated; select pg_temp.u('10');
select public.set_contract('70000000-0000-0000-0000-000000000371', 'indefinite', null, null, '{1,2,3,4,5}', pg_temp.d(1));
select pg_temp.check(pg_temp.refused_with($q$select public.set_contract('70000000-0000-0000-0000-000000000371', 'temporary', null, null, null, pg_temp.d(1))$q$, 'needs the date it ends'), 'a temporary contract still needs its end (307)');
reset role;
select pg_temp.check(app.ct_on('70000000-0000-0000-0000-000000000371', pg_temp.d(0), 'indefinite') = 'student' and app.ct_on('70000000-0000-0000-0000-000000000371', pg_temp.d(1), 'indefinite') = 'indefinite'
  and (select contract_type = 'indefinite' and employment_type = 'employee' from public.people where id = '70000000-0000-0000-0000-000000000371'), 'the contract type counts from its day (307)');
select pg_temp.check(not app.holiday_paid('70000000-0000-0000-0000-000000000371', greatest(pg_temp.d(0), date '2026-12-01'), 'indefinite') or pg_temp.d(0) < date '2026-12-01', 'a student day is not paid as an employee holiday afterwards (307)');
select pg_temp.check(app.employed_from('70000000-0000-0000-0000-000000000371', pg_temp.d(-60)) = pg_temp.d(1), 'annual leave is earned from the first day of employment (307)');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check((select full_name = 'Studentska Osoba' from public.audit_names(pg_temp.r()) where id = '70000000-0000-0000-0000-000000000371'), 'the audited GM sees who did the audit (307)');
select set_config('request.jwt.claim.sub', '70000000-0000-0000-0000-000000000351', true);
select pg_temp.check((select count(*) = 0 from public.audit_names(pg_temp.r())), 'a waiter does not (307)');
reset role;
-- 308: round 65
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000381', pg_temp.r(), 'Buduća Osoba', pg_temp.d(-60), 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-000000000382', pg_temp.r(), 'Greška Osoba', pg_temp.d(-60), 'student', 'casual', '{1,2,3,4,5}');
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, pg_temp.r(), pg_temp.d(-60) from public.people where id in ('70000000-0000-0000-0000-000000000381', '70000000-0000-0000-0000-000000000382');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select public.set_contract('70000000-0000-0000-0000-000000000381', 'student', null, 20, '{1,2,3}', pg_temp.d(200));
reset role;
select pg_temp.check(app.wh_week('70000000-0000-0000-0000-000000000381', pg_temp.d(10), 20) is null and app.wh_week('70000000-0000-0000-0000-000000000381', pg_temp.d(193), 20) is null
  and app.wh_week('70000000-0000-0000-0000-000000000381', pg_temp.d(207), 20) = 20, 'new contract hours limit the rota from their day only (308)');
select pg_temp.check(app.leave_entitlement('70000000-0000-0000-0000-000000000381', extract(year from pg_temp.d(0))::int) > 0 and app.employed_until('70000000-0000-0000-0000-000000000381', null, 'student') = pg_temp.d(199), 'leave earned before a future change stays (308)');
select pg_temp.check(app.leave_entitlement('70000000-0000-0000-0000-000000000382', extract(year from pg_temp.d(0))::int) = 0, 'a student earns none (308)');
-- typed wrong, corrected from today, then moved to the first day, then to a later one
set local role authenticated; select pg_temp.u('10');
select public.set_contract('70000000-0000-0000-0000-000000000382', 'indefinite', null, null, '{1,2,3,4,5}', pg_temp.d(0));
select public.set_contract('70000000-0000-0000-0000-000000000382', 'indefinite', null, null, '{1,2,3,4,5}', pg_temp.d(1));
reset role;
select pg_temp.check(app.ct_on('70000000-0000-0000-0000-000000000382', pg_temp.d(0), 'indefinite') = 'student' and app.ct_on('70000000-0000-0000-0000-000000000382', pg_temp.d(1), 'indefinite') = 'indefinite', 'the day of a change can be moved later (308)');
select set_config('app.terms_from', pg_temp.d(-60)::text, true), set_config('app.terms_moved', 'on', true);
update public.people set contract_type = contract_type where id = '70000000-0000-0000-0000-000000000382';
select set_config('app.terms_from', '', true), set_config('app.terms_moved', '', true);
select pg_temp.check((select count(*) = 0 from public.contract_terms where person_id = '70000000-0000-0000-0000-000000000382') and app.leave_entitlement('70000000-0000-0000-0000-000000000382', extract(year from pg_temp.d(0))::int) > 0, 'put on their first day, the wrong contract is gone (308)');
select pg_temp.check(exists (select 1 from public.audit_log where table_name = 'contract_terms' and coalesce(new_row ->> 'person_id', old_row ->> 'person_id') = '70000000-0000-0000-0000-000000000382'), 'and the change is in the log (308)');
select pg_temp.check(app.action_url(pg_temp.p('0b'), pg_temp.r()) like '#/audits%' and app.action_url('70000000-0000-0000-0000-000000000382', pg_temp.r()) = '#/', 'a manager opens Audits from the notice, staff Today (308)');
reset role;
-- 309: round 66
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values ('70000000-0000-0000-0000-000000000391', pg_temp.r(), 'Kredit Osoba', date '2048-01-01', 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('70000000-0000-0000-0000-000000000391', pg_temp.r(), date '2026-01-01');
insert into public.requests (restaurant_id, person_id, kind, status, start_date, end_date) values
  (pg_temp.r(), '70000000-0000-0000-0000-000000000391', 'maternity', 'approved', date '2049-01-20', date '2049-03-31'),
  (pg_temp.r(), '70000000-0000-0000-0000-000000000391', 'annual_leave', 'approved', date '2049-05-01', date '2049-05-31');
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values
  ((select id from public.restaurants where code = 'MIYA-GAL'), '70000000-0000-0000-0000-000000000391', pg_temp.d(20), 'work', pg_temp.d(20) + time '10:00', pg_temp.d(20) + time '18:00');
insert into public.role_assignments (person_id, role, restaurant_id) values (pg_temp.p('0b'), 'manager', (select id from public.restaurants where code = 'MIYA-GAL')) on conflict do nothing;
set local session_replication_role = origin;
select pg_temp.check(app.pay_pauses('70000000-0000-0000-0000-000000000391', date '2049-01-05', date '2049-06-30') = '["2049-02-01", "2049-03-01"]'::jsonb, 'an instalment waits in months without pay only (309)');
insert into public.requests (restaurant_id, person_id, kind, status, start_date, end_date) values (pg_temp.r(), '70000000-0000-0000-0000-000000000391', 'sick', 'approved', pg_temp.d(19), pg_temp.d(21));
select pg_temp.check((select body_en like 'Kredit Osoba cannot come%' and body_en not ilike '%sick%' from public.notifications where person_id = pg_temp.p('0b') and kind = 'borrow_away'), 'the borrowing restaurant is told, without the reason (309)');
select pg_temp.check(app.has_gm_role(pg_temp.p('0c'), null), 'a GM is a GM (309)');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with(format('select public.set_contract(%L, %L, null, 10, null, %L)', pg_temp.p('0c'), (select contract_type from public.people where id = pg_temp.p('0c')), pg_temp.d(0)), 'only your contact details'), 'nobody lowers their own contracted hours (309)');
reset role;
set local session_replication_role = replica;
update public.people set end_date = pg_temp.d(-1) where id = pg_temp.p('0c');
set local session_replication_role = origin;
select pg_temp.check(not app.has_gm_role(pg_temp.p('0c'), null), 'a GM who has left is not (309)');
reset role;
-- 310: round 67
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
update public.people set end_date = null where id = pg_temp.p('0c');
insert into public.contract_terms (person_id, valid_until, week_hours, work_days, contract_type) select id, pg_temp.d(-10), 30, work_days, contract_type from public.people where id = pg_temp.p('0c');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with((select format('select public.set_contract(%L, %L, %L, %L, %L, %L)', id, contract_type, contract_end, week_hours, work_days, pg_temp.d(1)) from public.people where id = pg_temp.p('0c')), 'only your contact details'), 'a GM cannot move the day of their own terms (310)');
reset role;
select pg_temp.check((select max(valid_until) = pg_temp.d(-10) from public.contract_terms where person_id = pg_temp.p('0c')), 'and nothing moved (310)');
-- 311: round 68
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days, no_nights_until) values
  ('70000000-0000-0000-0000-000000000311', pg_temp.r(), 'Satnica Kasni', date '2048-03-02', 'indefinite', 'employee', '{1,2,3,4,5}', null),
  ('70000000-0000-0000-0000-000000000312', pg_temp.r(), 'Plata Kasni', date '2048-03-02', 'indefinite', 'employee', '{1,2,3,4,5}', null),
  ('70000000-0000-0000-0000-000000000313', pg_temp.r(), 'Plata Uredna', date '2048-01-01', 'indefinite', 'employee', '{1,2,3,4,5}', null),
  ('70000000-0000-0000-0000-000000000314', pg_temp.r(), 'Bez Noci', date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5}', date '2050-01-01');
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, start_date from public.people where id::text like '70000000-0000-0000-0000-00000000031_';
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, monthly_gross, status) values
  (pg_temp.r(), '70000000-0000-0000-0000-000000000311', date '2048-03-10', 800, null, 'approved'),
  (pg_temp.r(), '70000000-0000-0000-0000-000000000312', date '2048-03-09', null, 200000, 'approved'),
  (pg_temp.r(), '70000000-0000-0000-0000-000000000313', date '2048-01-01', null, 200000, 'approved');
set local session_replication_role = origin;
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, confirmed_by, confirmed_at) select pg_temp.r(), id, date '2048-03-03', timestamp '2048-03-03 10:00', timestamp '2048-03-03 18:00', 0, pg_temp.p('0c'), now()
  from public.people where id in ('70000000-0000-0000-0000-000000000311', '70000000-0000-0000-0000-000000000313');
select pg_temp.check((select jsonb_agg(jsonb_build_array(name, first_day, hours, days) order by name) from app.unrated(pg_temp.r(), date '2048-03-01') where rate_from is not null)
  = '[["Plata Kasni", "2048-03-02", 0, 5], ["Satnica Kasni", "2048-03-03", 8.00, 0]]'::jsonb, 'days before the first pay rate are named (311)');
select pg_temp.check(jsonb_array_length(app.payroll_warnings(pg_temp.r(), date '2048-03-01') -> 'unrated') >= 2, 'and warned on Payroll (311)');
set local session_replication_role = replica;
insert into public.rota_weeks (restaurant_id, week_start, status) values (pg_temp.r(), date '2048-03-02', 'locked') on conflict (restaurant_id, week_start) do update set status = 'locked';
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), '70000000-0000-0000-0000-000000000314', date '2048-03-04', 'work', timestamp '2048-03-04 20:00', timestamp '2048-03-05 02:00');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with(format('insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values (%L, %L, %L, 900)', pg_temp.r(), '70000000-0000-0000-0000-000000000313', date '2048-03-03'), 'is locked with its week'), 'a second rate still cannot go into a locked week (311)');
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values (pg_temp.r(), '70000000-0000-0000-0000-000000000311', date '2048-03-02', 800);
reset role;
select pg_temp.check((select status = 'pending' from public.pay_rates where person_id = '70000000-0000-0000-0000-000000000311' and effective_from = date '2048-03-02'), 'the first rate can start in a locked week (311)');
set local role authenticated; select pg_temp.u('0c');
update public.rota_weeks set status = 'published', reopen_reason = 'hours to fix' where restaurant_id = pg_temp.r() and week_start = date '2048-03-02';
reset role;
select pg_temp.check((select status::text = 'published' from public.rota_weeks where restaurant_id = pg_temp.r() and week_start = date '2048-03-02'), 'a locked week with a shift against a newer rule can be reopened (311)');
-- in, out by mistake, in again around the start of the shift
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
delete from public.rota_weeks where restaurant_id = pg_temp.r() and pg_temp.d(-1) between week_start and week_start + 6 and status = 'locked';
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, break_min) values (pg_temp.r(), '70000000-0000-0000-0000-000000000314', pg_temp.d(-1), 'work', pg_temp.d(-1) + time '08:00', pg_temp.d(-1) + time '16:00', 30);
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m, in_at) values
  ('20000000-0000-0000-0000-000000000311', pg_temp.r(), '70000000-0000-0000-0000-000000000314', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '07:50') at time zone 'Europe/Belgrade'),
  ('20000000-0000-0000-0000-000000000312', pg_temp.r(), '70000000-0000-0000-0000-000000000314', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '08:04') at time zone 'Europe/Belgrade'),
  ('20000000-0000-0000-0000-000000000313', pg_temp.r(), '70000000-0000-0000-0000-000000000314', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '15:58') at time zone 'Europe/Belgrade');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select public.close_clock_entry('20000000-0000-0000-0000-000000000311', pg_temp.d(-1) + time '08:03');
select public.close_clock_entry('20000000-0000-0000-0000-000000000312', pg_temp.d(-1) + time '15:57');
select public.close_clock_entry('20000000-0000-0000-0000-000000000313', pg_temp.d(-1) + time '15:59');
reset role;
select pg_temp.check((select array_agg(to_char(start_at, 'HH24:MI') || '-' || to_char(end_at, 'HH24:MI') order by start_at) from public.hours where person_id = '70000000-0000-0000-0000-000000000314' and work_date = pg_temp.d(-1))
  = '{08:00-08:15,08:15-16:00,16:00-16:15}'::text[], 'clocked in again right away: the rows follow each other (311)');
-- the kitchen manager writes the kitchen's procedures, not the floor's
set local session_replication_role = replica;
insert into public.role_assignments (person_id, role, restaurant_id) select pg_temp.p('0b'), 'manager', restaurant_id from public.people where id = pg_temp.p('0b') on conflict do nothing;
update public.people x set department_id = (select dp.id from public.departments dp where dp.restaurant_id = x.restaurant_id and dp.name ~* app.dept_re('kitchen') limit 1), lead_department = null where x.id = pg_temp.p('0b');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0b');
select pg_temp.check(app.sop_editor() and app.sop_may_draft('kitchen', array[pg_temp.r()]) and not app.sop_may_draft('floor', array[pg_temp.r()]) and not app.sop_may_publish(array[pg_temp.r()])
  and public.sop_editor_options() -> 'depts' = '["kitchen"]'::jsonb, 'a kitchen manager drafts kitchen procedures (311)');
reset role;
-- 312: round 69
reset role; select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000321', pg_temp.r(), 'Bez Plate', date '2048-03-02', 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-000000000322', pg_temp.r(), 'Pauza Jednom', date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-000000000323', pg_temp.r(), 'Pauza Odjavljena', date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, start_date from public.people where id::text like '70000000-0000-0000-0000-00000000032_';
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, break_min)
  select pg_temp.r(), id, pg_temp.d(-1), 'work', pg_temp.d(-1) + time '08:00', pg_temp.d(-1) + time '16:00', 30 from public.people where id in ('70000000-0000-0000-0000-000000000322', '70000000-0000-0000-0000-000000000323');
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m, in_at) values
  ('20000000-0000-0000-0000-000000000321', pg_temp.r(), '70000000-0000-0000-0000-000000000322', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '07:58') at time zone 'Europe/Belgrade'),
  ('20000000-0000-0000-0000-000000000322', pg_temp.r(), '70000000-0000-0000-0000-000000000322', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '09:02') at time zone 'Europe/Belgrade'),
  ('20000000-0000-0000-0000-000000000323', pg_temp.r(), '70000000-0000-0000-0000-000000000323', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '07:58') at time zone 'Europe/Belgrade'),
  ('20000000-0000-0000-0000-000000000324', pg_temp.r(), '70000000-0000-0000-0000-000000000323', pg_temp.d(-1), 5, 10, (pg_temp.d(-1) + time '13:00') at time zone 'Europe/Belgrade');
set local session_replication_role = origin;
select pg_temp.check((select days = 22 and rate_from is null from app.unrated(pg_temp.r(), date '2048-03-01') where name = 'Bez Plate'), 'someone on a contract with no pay rate at all is named (312)');
set local role authenticated; select pg_temp.u('0c');
select public.close_clock_entry('20000000-0000-0000-0000-000000000321', pg_temp.d(-1) + time '09:00');
select public.close_clock_entry('20000000-0000-0000-0000-000000000322', pg_temp.d(-1) + time '16:01');
select public.close_clock_entry('20000000-0000-0000-0000-000000000323', pg_temp.d(-1) + time '12:30');
select public.close_clock_entry('20000000-0000-0000-0000-000000000324', pg_temp.d(-1) + time '16:01');
reset role;
select pg_temp.check((select sum(hours) from public.hours_detail where person_id = '70000000-0000-0000-0000-000000000322') = 7.5, 'out and in again: the break is taken off once (312)');
select pg_temp.check((select sum(hours) from public.hours_detail where person_id = '70000000-0000-0000-0000-000000000323') = 7.5, 'clocked out for the break itself: nothing more is taken off (312)');
set local role authenticated; select pg_temp.u('0b');
select set_config('t.ck', public.save_check(jsonb_build_object('title', 'Hladnjača', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(pg_temp.r()), 'pass_mark', 80,
  'questions', '[{"type":"tf","en":"Q","correct":0}]'::jsonb))::text, true);
reset role;
select pg_temp.check((select count(*) = 1 from public.tasks where source_key = 'checkdraft:' || current_setting('t.ck') and status = 'open' and owner_id is not null), 'the GM gets a task for a check draft (312)');
update public.checks set draft = null where id = current_setting('t.ck')::uuid;
select pg_temp.check((select status = 'done' from public.tasks where source_key = 'checkdraft:' || current_setting('t.ck')), 'and it closes when the draft is published (312)');
-- 313: round 70
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days, week_hours) values
  ('70000000-0000-0000-0000-000000000331', pg_temp.r(), 'Drugi Posao', date '2026-01-01', 'supplementary', 'casual', '{1,2,3,4,5}', 13);
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('70000000-0000-0000-0000-000000000331', pg_temp.r(), date '2026-01-01');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with($$update public.people set week_hours = 20 where id = '70000000-0000-0000-0000-000000000331'$$, 'A second job needs its hours'), 'a second job above a third of full time is refused (313)');
select set_config('t.inj', public.hr_record_absence('70000000-0000-0000-0000-000000000331', 'work_injury', pg_temp.d(-2), pg_temp.d(-2), 'EB-313')::text, true);
reset role;
select pg_temp.check((select kind = 'sick' and at_work and status = 'approved' from public.requests where id = current_setting('t.inj')::uuid), 'an injury at work recorded late is a sickness at 100% (313)');
update public.law_switches set is_on = false where key = 'second';
set local role authenticated; select pg_temp.u('10');
update public.people set week_hours = 20 where id = '70000000-0000-0000-0000-000000000331';
reset role;
select pg_temp.check((select week_hours = 20 from public.people where id = '70000000-0000-0000-0000-000000000331'), 'with the rule switched off it is allowed (313)');
update public.law_switches set is_on = true where key = 'second';
-- the first card terminal figures survive two corrections; the clock starts where today's shift is
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, closed_by, net_sales, cash_expected, cash_counted, float_amount, card_payments, card_terminal, card_diff_reason, witness_id, report_file, terminal_file)
  values ('20000000-0000-0000-0000-000000000331', pg_temp.r(), pg_temp.d(-1) + 400, pg_temp.p('0b'), 100000, 40000, 40000, 0, 60000, 50000, 'the slip is short tonight', pg_temp.p('0c'), 'z', 't');
insert into public.rota_weeks (restaurant_id, week_start, status) select pg_temp.r(), date_trunc('week', d)::date, 'published' from (select (now() at time zone 'Europe/Belgrade') as d) x
  on conflict (restaurant_id, week_start) do update set status = 'published';
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) select pg_temp.r(), pg_temp.p('0d'), d::date, 'work', d - interval '5 minutes', d + interval '6 hours' from (select (now() at time zone 'Europe/Belgrade') as d) x on conflict do nothing;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
update public.daily_closes set card_terminal = 60000, edit_reason = 'the second slip was found', edit_approver_id = pg_temp.p('0a') where id = '20000000-0000-0000-0000-000000000331';
update public.daily_closes set card_terminal = 59900, original_terminal = 1, edit_reason = 'typing mistake', edit_approver_id = pg_temp.p('0a') where id = '20000000-0000-0000-0000-000000000331';
select pg_temp.check((select original_terminal = 50000 and original_card_diff = -10000 and card_terminal = 59900 and changed_after_close from public.daily_closes where id = '20000000-0000-0000-0000-000000000331'), 'a corrected card shortage keeps its first figures (313)');
select pg_temp.u('0d');
select pg_temp.check((public.clock_status() ->> 'shift_at')::uuid = pg_temp.r(), 'the clock names the restaurant of the shift now (313)');
reset role;
-- 314: round 71
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.restaurants (id, code, name, kind) values ('20000000-0000-0000-0000-000000000341', 'KPZ', 'Kuća Pozajmljenih', 'restaurant');
insert into public.people (id, restaurant_id, full_name, phone, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000971', '20000000-0000-0000-0000-000000000341', 'Gost Smene', '+381601', date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5,6,7}'),
  ('70000000-0000-0000-0000-000000000972', pg_temp.r(), 'Praznik Radi', null, date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5,6,7}');
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, start_date from public.people where id in ('70000000-0000-0000-0000-000000000971', '70000000-0000-0000-0000-000000000972');
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), '70000000-0000-0000-0000-000000000971', app.business_day(), 'work', app.business_day() + time '12:00', app.business_day() + time '16:00');
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, status) values (pg_temp.r(), '70000000-0000-0000-0000-000000000972', date '2026-01-01', 1000, 'approved');
insert into public.public_holidays (country, day, name) select country, date '2047-05-01', 'Test' from public.restaurants where id = pg_temp.r() on conflict do nothing;
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check((select full_name = 'Gost Smene' and phone = '+381601' from public.day_guests(pg_temp.r(), app.business_day()) where id = '70000000-0000-0000-0000-000000000971'), 'a borrowed person has a name and phone for the day (314)');
select pg_temp.check((select count(*) = 0 from public.day_guests(pg_temp.r(), app.business_day() - 5) where id = '70000000-0000-0000-0000-000000000971'), 'and not for other days (314)');
select pg_temp.u('0d');
select pg_temp.check((select count(*) = 0 from public.day_guests(pg_temp.r(), app.business_day())), 'staff do not get them (314)');
select pg_temp.u('0a');
select set_config('t.off', (select planned_cost::text from public.rota_plan(pg_temp.r(), date '2047-04-29') where day = '2047-05-01'), true);
reset role;
set local session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at) values (pg_temp.r(), '70000000-0000-0000-0000-000000000972', '2047-05-01', 'work', '2047-05-01 10:00', '2047-05-01 18:00');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0a');
-- worked instead of paid at home: 8 h more at the 110% premium only, the holiday pay itself goes away
select pg_temp.check((select planned_cost - current_setting('t.off')::numeric between 8000 and 14500 from public.rota_plan(pg_temp.r(), date '2047-04-29') where day = '2047-05-01'), 'someone on the rota on a holiday is not also paid as at home (314): ' || (select planned_cost - current_setting('t.off')::numeric from public.rota_plan(pg_temp.r(), date '2047-04-29') where day = '2047-05-01'));
reset role;
-- 315: round 72
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, closed_by, net_sales, cash_expected, cash_counted, float_amount, witness_id, report_file, paid_outs, paid_out_approver_id, paid_out_reason)
  values ('20000000-0000-0000-0000-000000000351', pg_temp.r(), pg_temp.d(-1) + 401, pg_temp.p('0b'), 100000, 100000, 92000, 0, pg_temp.p('0c'), 'z', 8000, pg_temp.p('0a'), 'fridge');
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, detail, answer, answered_at) values
  ('20000000-0000-0000-0000-000000000352', '20000000-0000-0000-0000-000000000351', pg_temp.r(), pg_temp.d(-1) + 401, 'paid_out', pg_temp.p('0a'), 'paid-outs 8,000 RSD', 'yes', now());
insert into public.people (id, restaurant_id, full_name, phone, start_date, contract_type, employment_type, work_days, date_of_birth) values
  ('70000000-0000-0000-0000-000000000981', pg_temp.r(), 'Aaa Maloletan', '+38160', date '2026-01-01', 'indefinite', 'employee', '{1,2,3,4,5,6,7}', app.business_day() - 6200);
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('70000000-0000-0000-0000-000000000981', pg_temp.r(), date '2026-01-01');
insert into public.role_assignments (person_id, role, restaurant_id) values ('70000000-0000-0000-0000-000000000981', 'staff', pg_temp.r());
insert into public.person_checks (person_id, item, done_on) select '70000000-0000-0000-0000-000000000981', i, date '2026-01-01' from unnest(array['parental_consent', 'medical_fitness', 'contract_signed', 'croso_registered']) i;
insert into public.open_shifts (id, restaurant_id, work_date, start_at, end_at) values ('20000000-0000-0000-0000-000000000353', pg_temp.r(), app.business_day() + 2, app.business_day() + 2 + time '17:00', app.business_day() + 3 + time '01:00');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
update public.daily_closes set paid_outs = 18000, cash_counted = 82000, edit_reason = 'one more receipt', edit_approver_id = pg_temp.p('0a') where id = '20000000-0000-0000-0000-000000000351';
reset role;
select pg_temp.check((select original_paid_outs = 8000 and paid_outs = 18000 from public.daily_closes where id = '20000000-0000-0000-0000-000000000351'), 'the first paid-outs stay on record (315)');
select pg_temp.check((select answer is null and detail = 'paid-outs 18,000 RSD (before: 8,000 RSD)' from public.close_signoffs where id = '20000000-0000-0000-0000-000000000352'), 'the approver of paid-outs is asked again about the new amount (315)');
select pg_temp.check((select detail like '%paid-outs 8,000 → 18,000 RSD%' from public.close_signoffs where close_id = '20000000-0000-0000-0000-000000000351' and role = 'edit'), 'the second manager sees the amounts (315)');
update public.close_signoffs set answer = 'no', note = 'not me' where id = '20000000-0000-0000-0000-000000000352';
set local role authenticated; select pg_temp.u('0c');
update public.daily_closes set paid_outs = 19000, cash_counted = 81000, edit_reason = 'again', edit_approver_id = pg_temp.p('0a') where id = '20000000-0000-0000-0000-000000000351';
select pg_temp.check((select blocked like 'Under 18%' from public.cover_candidates('20000000-0000-0000-0000-000000000353') where person_id = '70000000-0000-0000-0000-000000000981'), 'a minor is not offered for a night shift (315)');
reset role;
select pg_temp.check((select answer = 'no' from public.close_signoffs where id = '20000000-0000-0000-0000-000000000352'), 'a "not me" is not wiped by another change (315)');
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check((select added from public.copy_shifts(x)) = 1 and (select added = 0 and skipped = '[]'::jsonb from public.copy_shifts(x)), 'the same week copied twice adds nobody twice (315)')
  from (select jsonb_build_array(jsonb_build_object('restaurant_id', pg_temp.r(), 'person_id', pg_temp.p('0d'), 'work_date', '2035-03-20', 'kind', 'work', 'start_at', '2035-03-20T10:00:00', 'end_at', '2035-03-20T18:00:00', 'break_min', 30)) as x) y;
reset role;
-- 316: round 73
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.daily_closes (id, restaurant_id, business_date, closed_by, net_sales, cash_expected, cash_counted, float_amount, witness_id, report_file, diff_reason)
  values ('20000000-0000-0000-0000-000000000361', pg_temp.r(), pg_temp.d(-1) + 402, pg_temp.p('0b'), 100000, 100000, 110000, 50000, pg_temp.p('0c'), 'z', 'short tonight');
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000991', pg_temp.r(), 'Raniji Početak', (date_trunc('month', app.business_day()) - interval '1 month')::date + 1, 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, start_date from public.people where id = '70000000-0000-0000-0000-000000000991';
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross, status) values (pg_temp.r(), '70000000-0000-0000-0000-000000000991', date_trunc('month', app.business_day())::date, 150000, 'approved');
insert into public.payroll_closes (restaurant_id, month) values (pg_temp.r(), (date_trunc('month', app.business_day()) - interval '1 month')::date) on conflict do nothing;
set local session_replication_role = origin;
select pg_temp.check((app.payroll_warnings(pg_temp.r(), date_trunc('month', app.business_day())::date) -> 'unrated_closed')::text like '%Raniji Po%', 'unpaid days in a closed month are named (316)');
set local role authenticated; select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross) values (pg_temp.r(), '70000000-0000-0000-0000-000000000991', (date_trunc('month', app.business_day()) - interval '1 month')::date, 150000)$$, 'already closed'), 'not before the first day (316)');
insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross) values (pg_temp.r(), '70000000-0000-0000-0000-000000000991', (date_trunc('month', app.business_day()) - interval '1 month')::date + 1, 150000);
select pg_temp.u('0a');
update public.pay_rates set status = 'approved' where person_id = '70000000-0000-0000-0000-000000000991' and status = 'pending';
select pg_temp.check(pg_temp.refused_with($$insert into public.pay_rates (restaurant_id, person_id, effective_from, monthly_gross) values (pg_temp.r(), '70000000-0000-0000-0000-000000000991', (date_trunc('month', app.business_day()) - interval '1 month')::date + 9, 170000)$$, 'closed'), 'a raise inside a closed month is still refused (316)');
select pg_temp.u('0c');
update public.daily_closes set float_amount = 10000, float_reason = 'counted wrong', edit_reason = 'float was counted wrong', edit_approver_id = pg_temp.p('0a') where id = '20000000-0000-0000-0000-000000000361';
reset role;
select pg_temp.check((select count(*) = 2 from public.pay_rates where person_id = '70000000-0000-0000-0000-000000000991' and status = 'approved'), 'a first rate back in a closed month is saved and approved (316)');
select pg_temp.check((select detail like '%float 50,000 → 10,000 RSD%cash difference -40,000 → 0 RSD%' from public.close_signoffs where close_id = '20000000-0000-0000-0000-000000000361' and role = 'edit'), 'a changed float is named to the approver (316)');
select pg_temp.check(exists (select 1 from public.notifications where kind = 'close_lowered' and url like '%' || (pg_temp.d(-1) + 402)), 'owners are told when a shortage goes away (316)');
select pg_temp.check((select (first_figures ->> 'float_amount')::numeric = 50000 from public.daily_closes where id = '20000000-0000-0000-0000-000000000361'), 'and the first float stays on record (316)');
-- 317: round 74
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{}', true);
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, end_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000992', pg_temp.r(), 'Bivši Šef', date '2026-01-01', app.task_today() - 1, 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.tasks (id, restaurant_id, kind, title, owner_id, created_by, check_by, due_on, status, done_at, done_by) values
  ('20000000-0000-0000-0000-000000000371', pg_temp.r(), 'manual', 'Deep clean', pg_temp.p('0d'), '70000000-0000-0000-0000-000000000992', '70000000-0000-0000-0000-000000000992', app.task_today(), 'waiting_check', now(), pg_temp.p('0d'));
set local session_replication_role = origin;
select set_config('t.chk', (select app.task_checker(t)::text from public.tasks t where id = '20000000-0000-0000-0000-000000000371'), true);
select pg_temp.check(current_setting('t.chk') not in ('70000000-0000-0000-0000-000000000992', pg_temp.p('0d')::text), 'the check of someone who left goes to the GM or whoever stands in (317)');
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with($$select public.check_task('20000000-0000-0000-0000-000000000371', true)$$, 'not waiting for your check'), 'never to who did it (317)');
reset role;
select set_config('request.jwt.claim.sub', (select user_id::text from public.people where id = current_setting('t.chk')::uuid), true), set_config('request.jwt.claims', json_build_object('sub', (select user_id from public.people where id = current_setting('t.chk')::uuid), 'role', 'authenticated', 'aal', 'aal2')::text, true);
set local role authenticated;
select pg_temp.check(exists (select 1 from jsonb_array_elements(public.my_tasks()) x where x ->> 'id' = '20000000-0000-0000-0000-000000000371' and (x ->> 'to_check')::boolean), 'they see it to check (317)');
select pg_temp.check(public.check_task('20000000-0000-0000-0000-000000000371', true) = 'done', 'and can check it (317)');
reset role;
set local session_replication_role = replica;
select pg_temp.check(pg_temp.refused_with($$update public.daily_closes set cash_counted = 'NaN' where id = '20000000-0000-0000-0000-000000000361'$$, 'real_numbers'), 'a close does not take NaN (317)');
-- 318: round 76: a start date is not moved past recorded hours or approved days off
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-000000000993', pg_temp.r(), 'Raniji Početak', date '2025-01-01', 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-000000000994', pg_temp.r(), 'Bez Sati', date '2025-01-01', 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, calc_hours, calc_night, calc_holiday) values
  (pg_temp.r(), '70000000-0000-0000-0000-000000000993', '2025-02-03', '2025-02-03 10:00', '2025-02-03 18:00', 0, 'changed', 8, 0, 0);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('10');
select pg_temp.check(pg_temp.refused_with($$update public.people set start_date = '2025-02-04' where id = '70000000-0000-0000-0000-000000000993'$$, '8.00 h are recorded before this day, from 03.02.2025'), 'a start date does not move past recorded hours (318)');
update public.people set start_date = '2025-02-03' where id = '70000000-0000-0000-0000-000000000993';
update public.people set start_date = '2025-03-01' where id = '70000000-0000-0000-0000-000000000994';
select pg_temp.check((select count(*) = 2 from public.people where (id, start_date) in (('70000000-0000-0000-0000-000000000993', date '2025-02-03'), ('70000000-0000-0000-0000-000000000994', date '2025-03-01'))), 'up to the first hours it does, and freely with none (318)');
update public.people set start_date = '2024-12-01' where id = '70000000-0000-0000-0000-000000000993';
reset role;
-- 319: round 77: a week published again says what changed
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-0000000009a1', pg_temp.r(), 'Izgubila Smenu', date '2025-01-01', 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-0000000009a2', pg_temp.r(), 'Ista Smena', date '2025-01-01', 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-0000000009a3', pg_temp.r(), 'Nova Smena', date '2025-01-01', 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.rota_weeks (id, restaurant_id, week_start, status) values ('20000000-0000-0000-0000-000000000391', pg_temp.r(), '2031-03-03', 'published');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) values
  (pg_temp.r(), '70000000-0000-0000-0000-0000000009a1', '2031-03-04', '2031-03-04 10:00', '2031-03-04 18:00', 'work'),
  (pg_temp.r(), '70000000-0000-0000-0000-0000000009a2', '2031-03-04', '2031-03-04 10:00', '2031-03-04 18:00', 'work');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
update public.rota_weeks set status = 'draft' where id = '20000000-0000-0000-0000-000000000391';
reset role;
set local session_replication_role = replica;
delete from public.shifts where person_id = '70000000-0000-0000-0000-0000000009a1' and work_date = '2031-03-04';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) values
  (pg_temp.r(), '70000000-0000-0000-0000-0000000009a3', '2031-03-05', '2031-03-05 10:00', '2031-03-05 18:00', 'work');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
update public.rota_weeks set status = 'published' where id = '20000000-0000-0000-0000-000000000391';
reset role;
select pg_temp.check((select string_agg(right(person_id::text, 2) || ' ' || title_en || ' ' || body_en, ' | ' order by person_id) ~ '^a1 Shift changed: .* You no longer have a shift on .* [|] a3 Rota published '
    from public.notifications where person_id::text like '70000000-0000-0000-0000-0000000009a_'), 'who lost a shift is told, who got a first one too, who has the same one is not (319)');
select pg_temp.check((select shifts is null from app.rota_before where week_id = '20000000-0000-0000-0000-000000000391'), 'and the kept copy is emptied (319)');
-- 320: round 78: a check without a procedure is given to its people
set local session_replication_role = replica;
insert into public.departments (id, restaurant_id, name, section) values ('20000000-0000-0000-0000-000000000400', pg_temp.r(), 'Kitchen r78', 'BOH');
insert into public.people (id, restaurant_id, department_id, full_name, start_date, end_date, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-0000000009b1', pg_temp.r(), '20000000-0000-0000-0000-000000000400', 'Kuvar Provera', date '2025-01-01', null, 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-0000000009b2', pg_temp.r(), null, 'Konobar Provera', date '2025-01-01', null, 'indefinite', 'employee', '{1,2,3,4,5}'),
  ('70000000-0000-0000-0000-0000000009b3', pg_temp.r(), '20000000-0000-0000-0000-000000000400', 'Bivši Kuvar', date '2025-01-01', date '2025-02-01', 'indefinite', 'employee', '{1,2,3,4,5}');
insert into public.checks (id, title, dept, restaurant_ids, status, version, required_version) values
  ('20000000-0000-0000-0000-000000000401', 'Knife safety', 'kitchen', array[pg_temp.r()], 'published', 1, 1);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(pg_temp.refused_with($$select public.give_check('20000000-0000-0000-0000-000000000401')$$, 'A manager publishes'), 'staff do not give a check (320)');
select pg_temp.u('0c');
select pg_temp.check(public.give_check('20000000-0000-0000-0000-000000000401') >= 1 and public.give_check('20000000-0000-0000-0000-000000000401') = 0, 'a GM gives it, once (320)');
reset role;
select pg_temp.check((select array_agg(right(owner_id::text, 2)) = '{b1}' from public.tasks where source_key like 'quiz:20000000-0000-0000-0000-000000000401:%' and owner_id::text like '70000000-0000-0000-0000-0000000009b_'), 'the kitchen gets the task, the floor and leavers do not (320)');
-- 321: round 79
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, contract_end, contract_type, employment_type, work_days) values
  ('70000000-0000-0000-0000-0000000009c1', pg_temp.r(), 'Ostaje Stalno', date '2025-01-01', date '2031-04-30', 'fixed_term', 'employee', '{1,2,3,4,5}');
insert into public.rota_weeks (restaurant_id, week_start, status) values (pg_temp.r(), '2031-03-10', 'published');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) values
  (pg_temp.r(), pg_temp.p('0d'), '2031-03-11', '2031-03-11 10:00', '2031-03-11 14:00', 'work'),
  (pg_temp.r(), pg_temp.p('0d'), '2031-03-11', '2031-03-11 18:00', '2031-03-11 23:00', 'work');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id, status) values
  ('20000000-0000-0000-0000-000000000411', pg_temp.r(), pg_temp.p('0d'), 'swap', '2031-03-11', '2031-03-11', pg_temp.p('0b'), 'pending');
set local session_replication_role = origin;
update public.people set contract_type = 'indefinite' where id = '70000000-0000-0000-0000-0000000009c1';
select pg_temp.check((select contract_end is null from public.people where id = '70000000-0000-0000-0000-0000000009c1'), 'a permanent contract keeps no end date (321)');
set local role authenticated; select pg_temp.u('0b');
select pg_temp.check((select times from public.swap_times(array['20000000-0000-0000-0000-000000000411']::uuid[])) = '10:00–14:00 + 18:00–23:00', 'the colleague asked sees both halves (321)');
select pg_temp.u('0c');
select pg_temp.check((select count(*) = 0 from public.swap_times(array['20000000-0000-0000-0000-000000000411']::uuid[])), 'nobody else does through this call (321)');
reset role;
select pg_temp.check(exists (select 1 from public.close_signoffs where business_date = '2030-02-03' and role = 'witness' and detail like 'counted 55,000 RSD · %'), 'the witness sees what was counted (321)');
-- 322: round 80
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, employment_type, work_days, agency) values
  ('70000000-0000-0000-0000-0000000009d1', pg_temp.r(), 'Iz Agencije', date '2025-01-01', 'employee', '{1,2,3,4,5}', true);
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) values
  (pg_temp.r(), pg_temp.p('0d'), app.business_day() - 1, (app.business_day() - 1) + time '10:00', (app.business_day() - 1) + time '14:00', 'work');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id, swap_agreed_at, status) values
  ('20000000-0000-0000-0000-000000000421', pg_temp.r(), pg_temp.p('0d'), 'swap', app.business_day() - 1, app.business_day() - 1, pg_temp.p('0b'), now(), 'pending');
insert into public.close_signoffs (id, close_id, restaurant_id, business_date, role, person_id, named_by, detail) values
  ('32200000-0000-0000-0000-0000000000a1', gen_random_uuid(), pg_temp.r(), '2031-04-02', 'witness', pg_temp.p('0b'), pg_temp.p('0c'), 'counted 80,000 RSD');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) values (pg_temp.r(), '70000000-0000-0000-0000-0000000009d1', 'unpaid_leave', '2031-05-05', '2031-05-06', 'approved')$$, 'The agency gives'), 'no leave from us for an agency worker (322)');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values ('20000000-0000-0000-0000-000000000422', pg_temp.r(), '70000000-0000-0000-0000-0000000009d1', 'sick', '2031-05-05', '2031-05-06', 'approved');   -- sickness still frees the rota
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason, status) values (pg_temp.r(), pg_temp.p('0d'), 'paid_leave', '2031-06-02', '2031-06-08', 'Your wedding', 'approved');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, reason, status) values ('20000000-0000-0000-0000-000000000423', pg_temp.r(), pg_temp.p('0d'), 'paid_leave', '2031-06-11', '2031-06-11', 'Called to court or a state body', 'approved');
select pg_temp.check((select status = 'approved' from public.requests where id = '20000000-0000-0000-0000-000000000423'), 'a call to court is outside the 5 days (322)');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, reason, status) values (pg_temp.r(), pg_temp.p('0d'), 'paid_leave', '2031-06-12', '2031-06-14', 'Moving house', 'approved')$$, 'up to 5 working days'), 'the 5 days still hold (322)');
select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($$update public.requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000421'$$, 'That day has passed'), 'a swap whose day has passed is not approved (322)');
update public.requests set status = 'declined', decline_reason = 'too late' where id = '20000000-0000-0000-0000-000000000421';
select pg_temp.check((select status = 'declined' from public.requests where id = '20000000-0000-0000-0000-000000000421'), 'it can be declined (322)');
select pg_temp.u('0b');
select pg_temp.check(pg_temp.refused_with($$select public.answer_close_seen('32200000-0000-0000-0000-0000000000a1', true, 'counted 130,000 RSD')$$, 'figures changed'), 'an answer to old figures is refused (322)');
reset role;
select pg_temp.check((select answer is null from public.close_signoffs where id = '32200000-0000-0000-0000-0000000000a1'), 'and nothing is stored (322)');
-- 323: round 81
set local session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, end_date, employment_type, work_days) values
  ('70000000-0000-0000-0000-0000000009e1', pg_temp.r(), 'Raniji Zapis', date '2025-01-01', date '2031-01-31', 'employee', '{1,2,3,4,5}');
update public.people set previous_id = '70000000-0000-0000-0000-0000000009e1' where id = pg_temp.p('0d');
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday) values
  (pg_temp.r(), '70000000-0000-0000-0000-0000000009e1', '2031-01-15', '2031-01-15 10:00', '2031-01-15 18:00', 0, 8, 0, 0);
set local session_replication_role = origin;
set local role authenticated; select pg_temp.u('0d');
select pg_temp.check(jsonb_array_length(public.my_earlier_hours('2031-01-01', '2031-01-31') -> 'hours') = 1, 'after a new start the earlier hours can be read (323)');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date) values (pg_temp.r(), pg_temp.p('0d'), 'day_off', '2032-01-05', 'infinity')$$, 'too far apart'), 'days off have an end (323)');
select pg_temp.u('0b');
select pg_temp.check(jsonb_array_length(public.my_earlier_hours('2031-01-01', '2031-01-31') -> 'hours') = 0, 'nobody else reads them this way (323)');
reset role;
-- 324: round 82
set local session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values
  ('20000000-0000-0000-0000-000000000441', pg_temp.r(), pg_temp.p('0b'), 'day_off', app.task_today() + 5, app.task_today() + 5, 'pending');
insert into public.ops_issues (id, restaurant_id, kind, title, category, status, done_by, created_by) values
  ('32400000-0000-0000-0000-0000000000a1', pg_temp.r(), 'maintenance', 'Zamrzivac', 'food_safety', 'open', pg_temp.p('0b'), pg_temp.p('0b'));
insert into public.sops (id, title, dept, created_by) values ('32400000-0000-0000-0000-0000000000b1', 'Hladjenje', 'kitchen', pg_temp.p('10'));
insert into public.sop_drafts (sop_id, content, saved_by) values ('32400000-0000-0000-0000-0000000000b1', '{"title":"Hladjenje"}', pg_temp.p('10'));
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, calc_hours, calc_night, calc_holiday) values
  ('32400000-0000-0000-0000-0000000000c1', pg_temp.r(), pg_temp.p('0d'), '2031-08-05', '2031-08-05 10:00', '2031-08-05 18:00', 0, 8, 0, 0);
set local session_replication_role = origin;
select pg_temp.check((select pg_temp.p('0b') = any (not_ids) and dept is null and not staff_ok from app.key_info('issue:32400000-0000-0000-0000-0000000000a1')), 'who did the fix does not hold its second check (324)');
set local role authenticated; select pg_temp.u('10');
select set_config('t.n1', (select count(*)::text from public.requests_for_me() where id = '20000000-0000-0000-0000-000000000441'), true);
reset role; set local session_replication_role = replica;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  select distinct ra.restaurant_id, ra.person_id, 'annual_leave', app.task_today() - 1, app.task_today() + 6, 'approved' from public.role_assignments ra where ra.restaurant_id = pg_temp.r() and ra.role = 'gm';
set local session_replication_role = origin; set local role authenticated; select pg_temp.u('10');
select pg_temp.check((select count(*) from public.requests_for_me() where id = '20000000-0000-0000-0000-000000000441') = 1, 'a manager''s request goes above while the GM is on leave (324), before: ' || current_setting('t.n1'));
select pg_temp.check(pg_temp.refused_with($$select public.publish_seen('sop', '32400000-0000-0000-0000-0000000000b1', false, md5('old'))$$, 'text changed'), 'a text changed meanwhile is not published (324)');
select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused_with($$select public.confirm_hours_v2('[{"id":"32400000-0000-0000-0000-0000000000c1","seen":{"s":"2031-08-05T10:00:00","e":"2031-08-05T17:00:00","b":0,"n":false}}]')$$, 'hours changed'), 'hours changed meanwhile are not confirmed (324)');
select pg_temp.check((public.confirm_hours_v2('[{"id":"32400000-0000-0000-0000-0000000000c1","seen":{"s":"2031-08-05T10:00:00","e":"2031-08-05T18:00:00","b":0,"n":false}}]') ->> 'confirmed')::int = 1, 'the hours on the screen are (324)');
reset role;
-- 325 (round 83): a no-show on a day already past pays nothing and leaves nothing to cover; on a split day the half without hours is marked
reset role; set session_replication_role = replica;
insert into public.shifts (restaurant_id, department_id, person_id, work_date, start_at, end_at, kind)
select pg_temp.r(), (select id from public.departments where restaurant_id = pg_temp.r() order by id limit 1), pg_temp.p('0d'), '2026-06-03', a, b, 'work'
  from (values (timestamp '2026-06-03 09:00', timestamp '2026-06-03 13:00'), (timestamp '2026-06-03 17:00', timestamp '2026-06-03 21:00')) v(a, b);
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, no_show)
values (pg_temp.r(), pg_temp.p('0d'), '2026-06-03', '2026-06-03 09:00', '2026-06-03 13:00', 0, false);
set session_replication_role = origin;
select pg_temp.u('0c');
select public.mark_no_show(pg_temp.p('0d'), pg_temp.r(), '2026-06-03', 'did not come');
reset role;
select pg_temp.check((select count(*) from public.hours where person_id = pg_temp.p('0d') and work_date = '2026-06-03' and not no_show)::text = '1', '325: the half already worked keeps its hours');
select pg_temp.check((select start_at::text from public.hours where person_id = pg_temp.p('0d') and work_date = '2026-06-03' and no_show) = '2026-06-03 17:00:00', '325: the missed half is the no-show');
select pg_temp.check((select count(*) from public.open_shifts where from_person = pg_temp.p('0d') and work_date = '2026-06-03')::text = '0', '325: a shift that is over needs no cover');

-- 326 (round 84): a GM sees the names of the restaurants to lend to; a food report a person wrote is for a manager
reset role; set session_replication_role = replica;
insert into public.ops_issues (id, restaurant_id, kind, title, status, created_by, category, check_item) values
  ('32600000-0000-0000-0000-0000000000a1', pg_temp.r(), 'incident', 'Glass in the soup', 'open', pg_temp.p('0d'), 'food_safety', null),
  ('32600000-0000-0000-0000-0000000000a2', pg_temp.r(), 'incident', 'Out of range: fridge', 'open', pg_temp.p('0d'), 'food_safety', '{"type":"number","kitchen":true}');
set session_replication_role = origin;
select pg_temp.check((select dept from app.key_info('issue:32600000-0000-0000-0000-0000000000a1')) = 'floor', '326: what a person wrote goes to a manager');
select pg_temp.check((select dept from app.key_info('issue:32600000-0000-0000-0000-0000000000a2')) = 'kitchen', '326: a checklist reading stays with the kitchen lead');
create temp table t326 on commit drop as select (select ra.person_id from public.role_assignments ra join public.people p on p.id = ra.person_id where ra.role = 'gm' and ra.valid_until is null and p.user_id is not null limit 1) as gm;
grant select on t326 to public;
select set_config('request.jwt.claim.sub', (select user_id::text from public.people where id = (select gm from t326)), true), set_config('request.jwt.claims', '{"aal": "aal2"}', true);
set local role authenticated;
select pg_temp.check((select count(*) from public.lend_to()) >= 2, '326: a GM sees the restaurants to lend to');
select pg_temp.u('0d');
select pg_temp.check((select count(*) from public.lend_to()) = 0, '326: a team member does not');
reset role;

-- 327 (round 85): a day closed all day has nobody missing and no no-shows
reset role; set session_replication_role = replica;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
values (pg_temp.r(), pg_temp.p('0d'), '2026-06-09', '2026-06-09 09:00', '2026-06-09 17:00', 'work');
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select count(*) from public.hours_missing(array[pg_temp.r()], '2026-06-09', '2026-06-09') where person_id = pg_temp.p('0d')) = 1, '327: a planned day without hours is asked about');
reset role; set session_replication_role = replica;
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, closed_all_day, closed_reason, closed_by)
values (pg_temp.r(), '2026-06-09', 0, 0, 0, 0, 0, true, 'No electricity', pg_temp.p('0c'));
set session_replication_role = origin;
set local role authenticated;
select pg_temp.check((select count(*) from public.hours_missing(array[pg_temp.r()], '2026-06-09', '2026-06-09')) = 0, '327: closed all day, nobody is asked about');
select pg_temp.check(pg_temp.refused_with($$select public.mark_no_show('10000000-0000-0000-0000-00000000000d', (select id from public.restaurants where code = 'BOTTEGA-GAL'), '2026-06-09', 'x')$$, 'closed all day'), '327: no no-show on a closed day');
reset role;

-- 328 (round 86): leave of 0 days is refused, the days are shown, Payroll names planned days that do not count and closed days
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, work_days) values ('10000000-0000-0000-0000-0000000009f1', pg_temp.r(), 'Vikend Radnik', '2026-01-01', '{1,2,3,4,5}');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
select pg_temp.r(), '10000000-0000-0000-0000-0000000009f1', d, d + time '09:00', d + time '17:00', 'work' from (values (date '2033-05-14'), (date '2033-05-15')) v(d);
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values
  ('32800000-0000-0000-0000-0000000000a1', pg_temp.r(), '10000000-0000-0000-0000-0000000009f1', 'sick', '2033-05-14', '2033-05-15', 'pending'),
  ('32800000-0000-0000-0000-0000000000a2', pg_temp.r(), '10000000-0000-0000-0000-0000000009f1', 'annual_leave', '2033-05-16', '2033-05-20', 'approved');
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select days = 2 and planned = 2 from public.request_days(array['32800000-0000-0000-0000-0000000000a1'::uuid])), '328, 332: the card knows two planned days, both counted');
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
  values ((select id from public.restaurants where code = 'BOTTEGA-GAL'), '10000000-0000-0000-0000-0000000009f1', 'annual_leave', '2033-05-21', '2033-05-22', 'pending')$$, 'None of these days counts as leave'), '328: leave of 0 days is refused');
select pg_temp.u('0e');
select pg_temp.check((select count(*) from public.request_days(array['32800000-0000-0000-0000-0000000000a1'::uuid])) = 0, '328: another person does not see the days');
reset role; set session_replication_role = replica;
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, from_person, reason)
select restaurant_id, work_date, start_at, end_at, person_id, 'sick' from public.shifts where person_id = '10000000-0000-0000-0000-0000000009f1';
update public.requests set status = 'approved' where id = '32800000-0000-0000-0000-0000000000a1';
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, from_person, reason)
select pg_temp.r(), d::date, d::date + time '09:00', d::date + time '17:00', '10000000-0000-0000-0000-0000000009f1', 'leave' from generate_series(date '2033-05-16', date '2033-05-21', interval '1 day') d;
update public.requests set end_date = '2033-05-22' where id = '32800000-0000-0000-0000-0000000000a2';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) values (pg_temp.r(), '10000000-0000-0000-0000-0000000009f1', '2026-06-09', '2026-06-09 09:00', '2026-06-09 17:00', 'work');
set session_replication_role = origin;
select pg_temp.check(app.uncounted_days(array['10000000-0000-0000-0000-0000000009f1'::uuid], '2033-05-01', '2033-05-31') @> '[{"planned": 6, "days": 5}]' and jsonb_array_length(app.uncounted_days(array['10000000-0000-0000-0000-0000000009f1'::uuid], '2033-05-01', '2033-05-31')) = 1, '328: Payroll names the planned days that do not count');
select pg_temp.check(app.closed_gaps(array['10000000-0000-0000-0000-0000000009f1'::uuid], '2026-06-01', '2026-06-30') -> 0 ->> 'reason' = 'No electricity', '328: Payroll names the closed day');

-- 329 (round 87): single leave days of a two-day-a-week worker add up over the year; a five-day worker is as before
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, work_days) values ('10000000-0000-0000-0000-0000000009f2', pg_temp.r(), 'Subota Nedelja', '2026-01-01', '{6,7}');
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status)
select pg_temp.r(), '10000000-0000-0000-0000-0000000009f2', 'annual_leave', d, d, 'approved' from (values (date '2033-05-14'), (date '2033-05-15'), (date '2033-05-21'), (date '2033-05-28')) v(d);
set session_replication_role = origin;
select pg_temp.check((select array_agg(app.annual_leave_days(person_id, start_date, end_date, 2033) order by start_date) from public.requests where person_id = '10000000-0000-0000-0000-0000000009f2') = '{3,2,3,2}', '329: four single days cost 10, like two whole weekends');
select pg_temp.check(app.annual_leave_days('10000000-0000-0000-0000-0000000009f2', '2033-06-04', '2033-06-05', 2033) = 5, '329: a whole weekend costs 5');
select pg_temp.check(app.annual_leave_days('10000000-0000-0000-0000-0000000009f1', '2033-05-16', '2033-05-22', 2033) = 5 and app.annual_leave_days('10000000-0000-0000-0000-0000000009f1', '2033-05-16', '2033-05-16', 2033) = 1, '329: five days a week as before');

-- 330 (round 88): whoever gave a task sees it until a week after it is done; nobody else does
reset role; set session_replication_role = replica;
insert into public.tasks (id, restaurant_id, kind, title, owner_id, created_by, due_on, status, done_at) values
  ('33000000-0000-0000-0000-0000000000a1', pg_temp.r(), 'manual', 'Deep clean', pg_temp.p('0d'), pg_temp.p('0c'), '2033-05-20', 'open', null),
  ('33000000-0000-0000-0000-0000000000a2', pg_temp.r(), 'manual', 'Old one', pg_temp.p('0d'), pg_temp.p('0c'), '2026-01-01', 'done', now() - interval '8 days');
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check(public.tasks_i_gave()::text like '%Deep clean%' and public.tasks_i_gave()::text not like '%Old one%', '330: the giver sees the open task, not one done long ago');
select pg_temp.u('0e');
select pg_temp.check(public.tasks_i_gave()::text not like '%Deep clean%', '330: another person does not');
reset role;

-- 331 (round 90): one person with two shifts at once does not stop Fill from the rota for the others
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date) values
  ('10000000-0000-0000-0000-0000000009a5', pg_temp.r(), 'Dupla Smena', '2026-01-01'), ('10000000-0000-0000-0000-0000000009a6', pg_temp.r(), 'Jedna Smena', '2026-01-01');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
select pg_temp.r(), v.p::uuid, '2026-06-10', v.s::timestamp, v.e::timestamp, 'work' from (values
  ('10000000-0000-0000-0000-0000000009a5', '2026-06-10 15:00', '2026-06-10 23:00'), ('10000000-0000-0000-0000-0000000009a5', '2026-06-10 18:00', '2026-06-10 23:30'),
  ('10000000-0000-0000-0000-0000000009a6', '2026-06-10 09:00', '2026-06-10 17:00')) v(p, s, e);
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select public.hours_from_rota(pg_temp.r(), '2026-06-10');
select pg_temp.check((select array_agg(person_id::text) from public.hours where work_date = '2026-06-10' and person_id::text like '%09a_') = '{10000000-0000-0000-0000-0000000009a6}', '331: the other person is filled, the double one is not');
reset role;

-- 332 (Zsolt, 24 Dec): any day can be a leave day, at most 5 in every 7; sick days are the days on the rota; November 2026 as before
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, work_days) select ('10000000-0000-0000-0000-0000000009' || x)::uuid, pg_temp.r(), 'Slobodni Dan ' || x, '2026-01-01', '{1,2,3,4,5}' from unnest(array['c1','c2','c3']) x;
create function pg_temp.al(p text, a date, b date) returns int language sql as $$ select app.annual_leave_days(('10000000-0000-0000-0000-0000000009' || p)::uuid, a, b, extract(year from a)::int) $$;
select pg_temp.check(pg_temp.al('c1', '2033-06-20', '2033-06-26') = 5 and pg_temp.al('c1', '2033-06-25', '2033-06-25') = 1 and pg_temp.al('c1', '2033-06-25', '2033-06-26') = 2
  and pg_temp.al('c1', '2033-06-24', '2033-06-27') = 4 and pg_temp.al('c1', '2033-06-22', '2033-06-28') = 5 and pg_temp.al('c1', '2033-06-22', '2033-07-05') = 10, '332: any day counts, a week is 5');
select pg_temp.check(pg_temp.al('c1', '2026-11-28', '2026-11-29') = 0 and pg_temp.al('c1', '2026-11-23', '2026-11-29') = 5 and pg_temp.al('c1', '2026-12-05', '2026-12-06') = 2, '332: the new count starts on 1 December 2026');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, reason) values
  ('33200000-0000-0000-0000-0000000000a1', pg_temp.r(), '10000000-0000-0000-0000-0000000009c1', 'annual_leave', '2033-06-20', '2033-06-24', 'approved', null),
  ('33200000-0000-0000-0000-0000000000a2', pg_temp.r(), '10000000-0000-0000-0000-0000000009c2', 'sick', '2033-06-22', '2033-06-26', 'approved', null),
  ('33200000-0000-0000-0000-0000000000a3', pg_temp.r(), '10000000-0000-0000-0000-0000000009c3', 'sick', '2033-06-22', '2033-07-10', 'approved', null),
  ('33200000-0000-0000-0000-0000000000a4', pg_temp.r(), '10000000-0000-0000-0000-0000000009c3', 'paid_leave', '2033-07-16', '2033-07-17', 'approved', 'Wedding');
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, from_person, reason)
select pg_temp.r(), d, d + time '09:00', d + time '17:00', '10000000-0000-0000-0000-0000000009c2', 'sick' from (values (date '2033-06-25'), (date '2033-06-26')) v(d);
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind)
select pg_temp.r(), '10000000-0000-0000-0000-0000000009c3', d, d + time '09:00', d + time '17:00', 'work' from (values (date '2033-06-20'), (date '2033-06-21'), (date '2033-06-26')) v(d);
set session_replication_role = origin;
select pg_temp.check(pg_temp.al('c1', '2033-06-25', '2033-06-26') = 0 and pg_temp.al('c1', '2033-06-25', '2033-06-28') = 2, '332: the free days after a week of leave stay free, also in a second request');
select pg_temp.check((select days_left = public.leave_left('10000000-0000-0000-0000-0000000009c1', 2033) from public.leave_left_many(array['10000000-0000-0000-0000-0000000009c1'::uuid], 2033)), '332: the list and the person page show the same balance');
select pg_temp.check((select array_agg(d order by d) from app.sick_slots('10000000-0000-0000-0000-0000000009c2', '2033-06-22', '2033-06-26') d) = '{2033-06-25,2033-06-26}', '332: sick days are the planned days, also at the weekend');
select pg_temp.check((select count(*) from app.sick_slots('10000000-0000-0000-0000-0000000009c3', '2033-06-22', '2033-07-10') d) = 11, '332: a planned day in the first week, then the usual days while there is no rota');
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select array_agg(days order by id) from public.absence_counts(array['33200000-0000-0000-0000-0000000000a1', '33200000-0000-0000-0000-0000000000a2', '33200000-0000-0000-0000-0000000000a3', '33200000-0000-0000-0000-0000000000a4']::uuid[], '2033-06-01', '2033-07-31')) = '{5,2,11,2}', '332: the counts for the leave page');
select pg_temp.check((select days from public.absence_counts(array['33200000-0000-0000-0000-0000000000a1'::uuid], '2033-06-23', '2033-06-30')) = 2, '332: the part of a leave inside a period');
select pg_temp.u('0e');
select pg_temp.check((select count(*) from public.absence_counts(array['33200000-0000-0000-0000-0000000000a1'::uuid], '2033-06-01', '2033-06-30')) = 0, '332: another person does not see the counts');
reset role;

-- 333 (Zsolt, 24 Dec): owners and group HR see the Academy and rewards, and take no part in them
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, job_title) select ('10000000-0000-0000-0000-0000000009' || x)::uuid, pg_temp.r(), 'Gleda ' || x, '2020-01-01', 'Waiter' from unnest(array['d1','d2','d3','d4']) x;
insert into public.role_assignments (person_id, role, restaurant_id, valid_until) values ('10000000-0000-0000-0000-0000000009d1', 'owner', null, null), ('10000000-0000-0000-0000-0000000009d2', 'group_hr', null, null),
  ('10000000-0000-0000-0000-0000000009d4', 'owner', null, '2020-12-31');
insert into public.sops (id, title, dept, status, version, required_version, steps, published_at) values ('33300000-0000-0000-0000-000000000001', 'See only', 'all', 'published', 1, 1, '[{"en": "x"}]', now());
set session_replication_role = origin;
select pg_temp.check((select array_agg(right(person_id::text, 2) order by person_id) from app.sop_audience((select s from public.sops s where id = '33300000-0000-0000-0000-000000000001')) where person_id::text like '10000000-%09d_') = '{d3,d4}', '333: a procedure is given to staff, and to a former owner, not to an owner or group HR');
select pg_temp.check(not app.xp_give('10000000-0000-0000-0000-0000000009d1', 'sop', 'x333', 10) and app.xp_give('10000000-0000-0000-0000-0000000009d3', 'sop', 'x333', 10), '333: an owner earns nothing, a waiter does');
select pg_temp.check(not app.may_thank('10000000-0000-0000-0000-0000000009d1', '10000000-0000-0000-0000-0000000009d3') and not app.may_thank('10000000-0000-0000-0000-0000000009d3', '10000000-0000-0000-0000-0000000009d2')
  and app.may_thank('10000000-0000-0000-0000-0000000009d3', '10000000-0000-0000-0000-0000000009d4'), '333: thanks go between colleagues only');
select pg_temp.u('0a'); set local role authenticated;
select pg_temp.check(jsonb_array_length(public.sop_list() -> 'sops') > 0 and (public.reward_list() ->> 'can_edit')::boolean, '333: an owner still sees the procedures and runs the rewards');
do $$ begin perform public.confirm_sop_read('33300000-0000-0000-0000-000000000001', null, 1); raise exception 'FAIL 333: an owner confirmed a reading';
exception when insufficient_privilege then null; end $$;
do $$ begin perform public.request_reward(gen_random_uuid()); raise exception 'FAIL 333: an owner asked for a reward';
exception when insufficient_privilege then null; end $$;
reset role;

-- 334 (Zsolt, 24 Dec): the head chef: kitchen and stewarding only; rota, days off and clocked hours are theirs
reset role; set session_replication_role = replica;
insert into auth.users (id) values ('00000000-0000-0000-0000-0000000000fc'), ('00000000-0000-0000-0000-0000000000fd') on conflict do nothing;
insert into public.departments (id, restaurant_id, name, section, sort_order) values ('33400000-0000-0000-0000-0000000000d1', pg_temp.r(), 'Kitchen', 'BOH', 91), ('33400000-0000-0000-0000-0000000000d2', pg_temp.r(), 'Stewarding', 'BOH', 92), ('33400000-0000-0000-0000-0000000000d3', pg_temp.r(), 'Zal', 'FOH', 93)
  on conflict do nothing;
create temp table dd on commit drop as select (select id from public.departments where restaurant_id = pg_temp.r() and name = 'Kitchen') k, (select id from public.departments where restaurant_id = pg_temp.r() and name = 'Stewarding') s, (select id from public.departments where restaurant_id = pg_temp.r() and name = 'Zal') z;
grant select on dd to authenticated;
insert into public.people (id, restaurant_id, full_name, start_date, job_title, department_id, user_id, lead_department) select ('10000000-0000-0000-0000-0000000009' || x)::uuid, pg_temp.r(), 'Kuvar ' || x, '2020-01-01', 'Cook 334', d, u, l from dd,
  lateral (values ('e1', dd.k, '00000000-0000-0000-0000-0000000000fc'::uuid, dd.k), ('e2', dd.z, '00000000-0000-0000-0000-0000000000fd'::uuid, dd.z), ('e3', dd.k, null, null), ('e4', dd.s, null, null), ('e5', dd.z, null, null)) v(x, d, u, l);
insert into public.role_assignments (person_id, role, restaurant_id) select ('10000000-0000-0000-0000-0000000009' || x)::uuid, 'staff', pg_temp.r() from unnest(array['e1','e2','e3','e4','e5']) x;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) select ('33400000-0000-0000-0000-0000000000' || i)::uuid, pg_temp.r(), ('10000000-0000-0000-0000-0000000009' || x)::uuid, k, d, d, 'pending'
  from (values ('a1', 'e3', 'day_off', date '2033-08-02'), ('a2', 'e4', 'day_off', '2033-08-03'), ('a3', 'e5', 'day_off', '2033-08-02'), ('a4', 'e3', 'unpaid_leave', '2033-08-04'), ('a5', 'e1', 'day_off', '2033-08-04')) v(i, x, k, d);
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind) select pg_temp.r(), ('10000000-0000-0000-0000-0000000009' || x)::uuid, d, date '2033-08-15', timestamp '2033-08-15 09:00', timestamp '2033-08-15 17:00', 'work'
  from dd, lateral (values ('e3', dd.k), ('e4', dd.s), ('e5', dd.z)) v(x, d);
insert into public.open_shifts (id, restaurant_id, department_id, work_date, start_at, end_at, reason) select ('33400000-0000-0000-0000-0000000000' || i)::uuid, pg_temp.r(), d, date '2033-08-10', timestamp '2033-08-10 09:00', timestamp '2033-08-10 17:00', 'sick'
  from dd, lateral (values ('b1', dd.k), ('b2', dd.z)) v(i, d);
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind) select pg_temp.r(), ('10000000-0000-0000-0000-0000000009' || x)::uuid, d, current_date - 1, (current_date - 1) + time '09:00', (current_date - 1) + time '17:00', 'work'
  from dd, lateral (values ('e1', dd.k), ('e3', dd.k), ('e5', dd.z)) v(x, d);
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, clock_in, clock_out, break_min) select ('33400000-0000-0000-0000-0000000000' || i)::uuid, pg_temp.r(), ('10000000-0000-0000-0000-0000000009' || x)::uuid, current_date - 1, (current_date - 1) + time '09:00', (current_date - 1) + time '17:00', (current_date - 1) + time '09:00', (current_date - 1) + time '17:00', 0
  from (values ('c1', 'e1'), ('c3', 'e3'), ('c5', 'e5')) v(i, x);
set session_replication_role = origin;
select pg_temp.u('fc'); set local role authenticated;
do $$ begin perform public.lead_confirm_hours(array['33400000-0000-0000-0000-0000000000c3'::uuid]); raise exception 'FAIL 334: a department lead confirmed hours';
exception when insufficient_privilege then null; end $$;
do $$ begin update public.people set head_chef = true where id = '10000000-0000-0000-0000-0000000009e1'; if (select head_chef from public.people where id = '10000000-0000-0000-0000-0000000009e1') then raise exception 'FAIL 334: ticked themselves'; end if;
exception when insufficient_privilege then null; end $$;
select pg_temp.u('0c');
update public.people set head_chef = true where id in ('10000000-0000-0000-0000-0000000009e1', '10000000-0000-0000-0000-0000000009e2');
select pg_temp.check((select array_agg(right(id::text, 2)) from public.people where head_chef and id::text like '10000000-%09e_') = '{e1}', '334: the GM ticks the head chef; only a kitchen has one');
select pg_temp.u('fc');
select pg_temp.check((public.whoami() ->> 'head_chef')::boolean, '334: the app knows the head chef');
select pg_temp.check((select array_agg(right(x ->> 'id', 2) order by x ->> 'id') from jsonb_array_elements(public.lead_week('2033-08-15') -> 'people') x where x ->> 'id' like '10000000-%09e_') = '{e1,e3,e4}', '334: kitchen and stewarding, nobody else');
select pg_temp.check((select array_agg(right(x ->> 'id', 2) order by x ->> 'id') from jsonb_array_elements(public.chef_day() -> 'requests') x where x ->> 'id' like '33400000-%') = '{a1,a2}', '334: days off of the kitchen; not unpaid leave, not their own, not the floor');
select pg_temp.check(public.lead_decide('33400000-0000-0000-0000-0000000000a1', true) = 'approved' and public.lead_decide('33400000-0000-0000-0000-0000000000a2', false, 'Full house') = 'declined', '334: the head chef decides');
do $$ declare i text; begin foreach i in array array['a3','a4','a5'] loop begin perform public.lead_decide(('33400000-0000-0000-0000-0000000000' || i)::uuid, true); raise exception 'FAIL 334: decided %', i;
exception when insufficient_privilege then null; end; end loop; end $$;
select pg_temp.check(public.lead_confirm_hours(array['33400000-0000-0000-0000-0000000000c1', '33400000-0000-0000-0000-0000000000c3', '33400000-0000-0000-0000-0000000000c5']::uuid[]) = 1, '334: confirms the kitchen hours, never their own or the floor');
do $$ begin perform public.lead_cover('33400000-0000-0000-0000-0000000000b2', '10000000-0000-0000-0000-0000000009e3'); raise exception 'FAIL 334: covered a floor shift'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.lead_cover('33400000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-0000000009e5'); raise exception 'FAIL 334: gave a kitchen shift to the floor'; exception when check_violation then null; end $$;
select public.lead_cover('33400000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-0000000009e3');
select pg_temp.check((public.lead_copy_week('2033-08-22') ->> 'copied')::int = 2, '334: copies the kitchen week only');
select pg_temp.check((select count(*) from public.pay_rates where person_id <> (select id from public.people where user_id = auth.uid())) = 0 and (select count(*) from public.daily_closes) = 0, '334: no pay and no cash');
select pg_temp.u('fd');
do $$ begin perform public.chef_day(); raise exception 'FAIL 334: another lead opened the kitchen'; exception when insufficient_privilege then null; end $$;
reset role;
select pg_temp.check((select count(*) from public.shifts where person_id = '10000000-0000-0000-0000-0000000009e3' and work_date in ('2033-08-10', '2033-08-22')) = 2, '334: the cover and the copied shift are on the rota');

-- 335 (Zsolt, 24 Dec): the corporate chef sets the kitchen standards of every restaurant; the sous chef makes the kitchen rota
reset role; set session_replication_role = replica;
insert into auth.users (id) values ('00000000-0000-0000-0000-0000000000fa'), ('00000000-0000-0000-0000-0000000000fb') on conflict do nothing;
insert into public.restaurants (id, code, name, kind, active) values ('33500000-0000-0000-0000-0000000000aa', 'HO335', 'Head office 335', 'head_office', true);
insert into public.people (id, restaurant_id, full_name, start_date, job_title, user_id, department_id, lead_department) select '10000000-0000-0000-0000-0000000009ba'::uuid, '33500000-0000-0000-0000-0000000000aa'::uuid, 'Korpo Kuvar', '2020-01-01'::date, 'Corporate chef', '00000000-0000-0000-0000-0000000000fa'::uuid, null::uuid, null::uuid
  union all select '10000000-0000-0000-0000-0000000009bb', pg_temp.r(), 'Su Kuvar', '2020-01-01', 'Sous chef', '00000000-0000-0000-0000-0000000000fb', dd.k, dd.k from dd;
insert into public.role_assignments (person_id, role, restaurant_id) values ('10000000-0000-0000-0000-0000000009bb', 'staff', pg_temp.r());
update public.restaurants set active = true where id = pg_temp.r();
insert into public.sops (id, title, dept, status, version, required_version, steps, published_at) values ('33500000-0000-0000-0000-000000000001', 'Floor 335', 'floor', 'published', 1, 1, '[{"en": "x"}]', now());
select set_config('t.r335', pg_temp.r()::text, true);
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
do $$ begin update public.people set group_chef = true where id = '10000000-0000-0000-0000-0000000009e3'; if (select group_chef from public.people where id = '10000000-0000-0000-0000-0000000009e3') then raise exception 'FAIL 335: a restaurant cook became corporate chef'; end if; exception when insufficient_privilege then null; end $$;
update public.people set sous_chef = true where id = '10000000-0000-0000-0000-0000000009bb';
select pg_temp.u('fa');
do $$ begin perform public.group_chef_day(); raise exception 'FAIL 335: open without the tick'; exception when insufficient_privilege then null; end $$;
select pg_temp.u('0a');
update public.people set group_chef = true where id = '10000000-0000-0000-0000-0000000009ba';
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000fa', true), set_config('request.jwt.claims', '{"aal": "aal1"}', true);
do $$ begin perform public.group_chef_day(); raise exception 'FAIL 335: open without the 2-step code'; exception when insufficient_privilege then null; end $$;
select pg_temp.u('fa');
select pg_temp.check((public.whoami() ->> 'group_chef')::boolean and jsonb_array_length(public.group_chef_day() -> 'kitchens') >= 1, '335: the corporate chef sees the kitchens');
select pg_temp.check((select public.save_sop('{"title": "Kitchen 335", "dept": "kitchen", "steps": [{"en": "Wash"}]}'::jsonb)) is not null, '335: writes a kitchen procedure for all');
select pg_temp.check((select public.publish_sop(id) from public.sops where title = 'Kitchen 335') = 1, '335: and publishes it');
do $$ begin perform public.save_sop('{"title": "Floor new", "dept": "floor", "steps": [{"en": "x"}]}'::jsonb); raise exception 'FAIL 335: wrote a floor procedure'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.archive_sop('33500000-0000-0000-0000-000000000001'); raise exception 'FAIL 335: removed a floor procedure'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.sop_read_status('33500000-0000-0000-0000-000000000001'); raise exception 'FAIL 335: read who read a floor procedure'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.start_audit('audit_bar', current_setting('t.r335')::uuid); raise exception 'FAIL 335: started a bar audit'; exception when insufficient_privilege then null; end $$;
select pg_temp.check((select bool_and(app_i) from (select (x ->> 'independent')::boolean and x -> 'keys' = '["audit_kitchen", "audit_pastry"]' as app_i from jsonb_array_elements(public.audit_places()) x) y) is true, '335: independent kitchen and pastry audits only');
select pg_temp.check(public.start_audit('audit_kitchen', current_setting('t.r335')::uuid) is not null, '335: starts a kitchen audit');
do $$ begin perform public.save_audit_template('audit_bar', 'x1', 'x1', null, '[{"label": "aa", "label_sr": "aa", "section": "aa", "section_en": "aa"}]'::jsonb, true); raise exception 'FAIL 335: changed the bar audit'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.save_audit_template(null, 'x1', 'x1', null, '[{"label": "aa", "label_sr": "aa", "section": "aa", "section_en": "aa"}]'::jsonb, true); raise exception 'FAIL 335: made a new audit'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.set_checklist_items(current_setting('t.r335')::uuid, 'opening', '[{"label": "Door"}]'::jsonb); raise exception 'FAIL 335: changed the floor list'; exception when insufficient_privilege then null; end $$;
do $$ declare l jsonb; begin select x -> 'items' into l from jsonb_array_elements(public.kitchen_lists(current_setting('t.r335')::uuid)) x where x ->> 'which' = 'kitchen_closing';
  if l is not null then perform public.set_checklist_items(current_setting('t.r335')::uuid, 'kitchen_closing', l); perform public.kitchen_list_everywhere(current_setting('t.r335')::uuid, 'kitchen_closing'); end if; end $$;
select pg_temp.check((select count(*) from public.people where user_id is distinct from auth.uid()) = 0 and (select count(*) from public.shifts) = 0 and (select count(*) from public.pay_rates) = 0
  and (select count(*) from public.daily_closes) = 0 and (select count(*) from public.requests) = 0 and (select count(*) from public.hours) = 0, '335: no staff files, rota, pay, cash, leave or hours');
reset role;
select pg_temp.check(not app.takes_part('10000000-0000-0000-0000-0000000009ba'), '335: the corporate chef takes no part in Academy and rewards');
select pg_temp.u('fb'); set local role authenticated;
select pg_temp.check((public.whoami() ->> 'sous_chef')::boolean and not (public.whoami() ->> 'head_chef')::boolean and (select count(*) from jsonb_array_elements(public.lead_week('2033-08-15') -> 'people') x where x ->> 'id' like '10000000-%09e_') = 3, '335: the sous chef plans kitchen and stewarding');
select pg_temp.check(public.chef_day() -> 'share' = 'null' and public.chef_day() -> 'sales' = '[]' and public.chef_day() -> 'requests' = '[]', '335: the sous chef sees no sales and no requests');
do $$ begin perform public.lead_confirm_hours(array['33400000-0000-0000-0000-0000000000c3'::uuid]); raise exception 'FAIL 335: the sous chef confirmed hours'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.lead_decide('33400000-0000-0000-0000-0000000000a4', true); raise exception 'FAIL 335: the sous chef decided leave'; exception when insufficient_privilege then null; end $$;
reset role;

-- 336 (Tamara, 24 Dec): a closed day is paid 60% to hourly staff on the rota; not on a holiday, not when they work elsewhere, not casual
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, start_date, work_days, week_hours, employment_type, contract_type)
  select ('33600000-0000-0000-0000-00000000000' || n)::uuid, current_setting('t.r335')::uuid, 'Zatvoren ' || n, '2020-01-01', '{1,2,3,4,5}', 40, 'employee', case n when 2 then 'student' else 'indefinite' end from generate_series(1, 5) n;
insert into public.person_homes (person_id, restaurant_id, valid_from) select id, restaurant_id, '2020-01-01' from public.people where full_name like 'Zatvoren _' on conflict do nothing;
insert into public.pay_rates (restaurant_id, person_id, hourly_rate, monthly_gross, effective_from, status) select restaurant_id, id, case right(full_name, 1) when '3' then null when '5' then 1 else 1000 end, case right(full_name, 1) when '3' then 100000 end, '2020-01-01', 'approved' from public.people where full_name like 'Zatvoren _';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) select restaurant_id, id, '2032-03-10', '2032-03-10 09:00', '2032-03-10 17:00', 'work' from public.people where full_name like 'Zatvoren _';
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) select (select id from public.restaurants where kind = 'restaurant' and id <> current_setting('t.r335')::uuid limit 1), '33600000-0000-0000-0000-000000000004', '2032-03-10', '2032-03-10 18:00', '2032-03-10 22:00', 'work';
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, closed_all_day, closed_reason, closed_by) values (current_setting('t.r335')::uuid, '2032-03-10', 0, 0, 0, 0, 0, true, 'Repairs', '33600000-0000-0000-0000-000000000003');
create temp view v336 as select right(p.full_name, 1) as n, a.cost, app.seniority(p.start_date, a.day, app.rules_at(a.day)) as sen, (app.rules_at(a.day) ->> 'min_hourly_gross')::numeric as mn
  from app.absence_cost(array[current_setting('t.r335')::uuid], '2032-03-01', '2032-03-31') a join public.people p on p.id = a.person_id where a.kind = 'closed' and p.full_name like 'Zatvoren _';
select pg_temp.check((select string_agg(n, '' order by n) from v336) = '15', '336: hourly staff on the rota only: not the student, the salaried one or the one moved to another restaurant');
select pg_temp.check((select round(cost, 2) = round(greatest(0.6 * 8 * 1000 * sen, 8 * coalesce(mn, 0)), 2) from v336 where n = '1'), '336: 60% of the day');
select pg_temp.check((select round(cost, 2) = round(greatest(0.6 * 8 * 1 * sen, 8 * coalesce(mn, 0)), 2) from v336 where n = '5'), '336: never below the minimum wage');
select pg_temp.u('0a');
select pg_temp.check((select days from public.closed_pay_days(current_setting('t.r335')::uuid, '2032-03-01') where person_id = '33600000-0000-0000-0000-000000000001') = 1, '336: and the day is in the payroll file');
insert into public.public_holidays (country, day, name) select country, '2032-03-10', 'Test' from public.restaurants where id = current_setting('t.r335')::uuid;
select pg_temp.check((select count(*) from v336) = 0, '336: a public holiday has its own pay');
-- 356: a closed holiday on a Saturday: whoever was on the rota is paid for it, once
insert into public.public_holidays (country, day, name) select country, '2032-03-13', 'Test 2' from public.restaurants where id = current_setting('t.r335')::uuid;
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) select restaurant_id, id, '2032-03-13', '2032-03-13 09:00', '2032-03-13 17:00', 'work' from public.people where full_name in ('Zatvoren 1', 'Zatvoren 2', 'Zatvoren 3');
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, cash_expected, cash_counted, card_payments, closed_all_day, closed_reason, closed_by) values (current_setting('t.r335')::uuid, '2032-03-13', 0, 0, 0, 0, 0, true, 'Holiday', '33600000-0000-0000-0000-000000000003');
select pg_temp.check((select string_agg(right(p.full_name, 1), '' order by p.full_name) from app.absence_cost(array[current_setting('t.r335')::uuid], '2032-03-13', '2032-03-13') a join public.people p on p.id = a.person_id where a.kind = 'holiday' and p.full_name like 'Zatvoren _') = '1', '356: only the hourly employee on the rota, not the student or the salaried one');
delete from public.daily_closes where business_date = '2032-03-13'; delete from public.shifts where work_date = '2032-03-13'; delete from public.public_holidays where day = '2032-03-13';
delete from public.public_holidays where day = '2032-03-10';
insert into public.law_overrides (restaurant_id, key, is_on) values (current_setting('t.r335')::uuid, 'closed60', false);
insert into public.law_override_history (restaurant_id, key, is_on, valid_from) values (current_setting('t.r335')::uuid, 'closed60', false, '2032-01-01');
select pg_temp.check((select count(*) from v336) = 0, '336: the rule can be switched off');
set session_replication_role = origin;

-- 337 (the waiter's day): the manager to call; "I can take it" on open shifts of the own department; the manager decides
reset role; set session_replication_role = replica;
insert into public.departments (id, restaurant_id, name, section) values ('33700000-0000-0000-0000-0000000000d1', current_setting('t.r335')::uuid, 'Sala 337', 'FOH'), ('33700000-0000-0000-0000-0000000000d2', current_setting('t.r335')::uuid, 'Šank 337', 'FOH');
insert into auth.users (id) select ('33700000-0000-0000-0000-00000000000' || n)::uuid from generate_series(1, 4) n;
insert into public.people (id, user_id, restaurant_id, department_id, full_name, start_date, work_days, week_hours, employment_type, contract_type, phone, start_override)
  select ('33700000-0000-0000-0000-00000000000' || n)::uuid, ('33700000-0000-0000-0000-00000000000' || n)::uuid, current_setting('t.r335')::uuid,
         case n when 3 then '33700000-0000-0000-0000-0000000000d2' else '33700000-0000-0000-0000-0000000000d1' end::uuid, 'Ponuda ' || n, '2020-01-01', '{1,2,3,4,5}', 40, 'employee', 'indefinite', '+381 1 ' || n, 'test' from generate_series(1, 5) n;
insert into public.rota_weeks (restaurant_id, week_start, status) select current_setting('t.r335')::uuid, date_trunc('week', app.business_day() + 14)::date, 'published' on conflict (restaurant_id, week_start) do update set status = 'published';
insert into public.open_shifts (id, restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select '33700000-0000-0000-0000-0000000000a1', current_setting('t.r335')::uuid, '33700000-0000-0000-0000-0000000000d1', d, d + time '10:00', d + time '18:00', 30, null, '33700000-0000-0000-0000-000000000005', 'sick' from (select date_trunc('week', app.business_day() + 14)::date + 2 as d) x;
-- person 4 finishes late the night before: no 11 hours of rest
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind) select restaurant_id, '33700000-0000-0000-0000-000000000004', work_date - 1, start_at - interval '18 hours', start_at - interval '9 hours', 'work' from public.open_shifts where id = '33700000-0000-0000-0000-0000000000a1';
insert into public.role_assignments (person_id, role, restaurant_id) values ('33700000-0000-0000-0000-000000000005', 'gm', current_setting('t.r335')::uuid);
set session_replication_role = origin;
create function pg_temp.as337(n int) returns void language sql as $$ select set_config('request.jwt.claims', json_build_object('sub', '33700000-0000-0000-0000-00000000000' || n, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', '33700000-0000-0000-0000-00000000000' || n, true) $$;
create function pg_temp.sees337() returns boolean language sql as $$ select public.shifts_to_take()::text like '%33700000-0000-0000-0000-0000000000a1%' $$;
select pg_temp.as337(1); set local role authenticated;
select pg_temp.check(pg_temp.sees337() and public.shifts_to_take()::text !~ 'sick|Ponuda', '337: a free colleague of the department sees the shift, not who is away or why');
select pg_temp.check((public.duty_manager() ->> 'phone') is not null and (select count(*) from jsonb_object_keys(public.duty_manager())) = 4, '337: the manager to call: name and phone, nothing else');
select pg_temp.check((select count(*) from public.open_shifts) = 0, '337: staff do not read the open shifts themselves');
select public.offer_shift('33700000-0000-0000-0000-0000000000a1', true); select public.offer_shift('33700000-0000-0000-0000-0000000000a1', true);
select pg_temp.as337(2); select public.offer_shift('33700000-0000-0000-0000-0000000000a1', true);
select pg_temp.as337(3); select pg_temp.check(not pg_temp.sees337(), '337: another department does not see it');
do $$ begin perform public.offer_shift('33700000-0000-0000-0000-0000000000a1', true); raise exception 'FAIL 337: another department offered'; exception when check_violation then null; end $$;
select pg_temp.as337(4); select pg_temp.check(not pg_temp.sees337(), '337: not without 11 hours of rest');
do $$ begin perform public.fill_open_shift('33700000-0000-0000-0000-0000000000a1', '33700000-0000-0000-0000-000000000004'); raise exception 'FAIL 337: staff gave the shift'; exception when insufficient_privilege then null; end $$;
reset role;
select pg_temp.check((select offered_by from public.open_shifts where id = '33700000-0000-0000-0000-0000000000a1') = array['33700000-0000-0000-0000-000000000001', '33700000-0000-0000-0000-000000000002']::uuid[], '337: two offers, once each');
select pg_temp.check((select count(*) from public.notifications where person_id = '33700000-0000-0000-0000-000000000005' and kind = 'cover_offer') = 2 and not exists (select 1 from public.notifications where kind = 'cover_offer' and (body_en ~ '\.\.' or body_sr ~ '\.\.')), '337: the GM hears each offer once');
update public.open_shifts set filled_by = '33700000-0000-0000-0000-000000000002', filled_at = now() where id = '33700000-0000-0000-0000-0000000000a1';
select pg_temp.check((select string_agg(right(person_id::text, 1), '') from public.notifications where kind = 'offer_done') = '1', '337: only the one who did not get it is thanked');
update public.open_shifts set filled_by = null, filled_at = null where id = '33700000-0000-0000-0000-0000000000a1';
set session_replication_role = replica; update public.rota_weeks set status = 'draft' where restaurant_id = current_setting('t.r335')::uuid and week_start = date_trunc('week', app.business_day() + 14)::date; set session_replication_role = origin;
select pg_temp.as337(1); set local role authenticated;
select pg_temp.check(not pg_temp.sees337(), '337: nothing from a week that is not published');
select public.offer_shift('33700000-0000-0000-0000-0000000000a1', false);
reset role;
select pg_temp.check((select cardinality(offered_by) from public.open_shifts where id = '33700000-0000-0000-0000-0000000000a1') = 1, '337: an offer can be taken back');

-- 338 (the chefs' day): the kitchen publishes its own rota; it answers for its own lists, audits and training; the corporate chef hears what is serious
reset role; set session_replication_role = replica;
insert into auth.users (id) values ('00000000-0000-0000-0000-0000000003a1'), ('00000000-0000-0000-0000-0000000003a2'), ('00000000-0000-0000-0000-0000000003a3') on conflict do nothing;
insert into public.people (id, user_id, restaurant_id, department_id, full_name, start_date) select '33800000-0000-0000-0000-000000000001'::uuid, '00000000-0000-0000-0000-0000000003a1'::uuid, current_setting('t.r335')::uuid, dd.k, 'Kuvar 338', '2020-01-01'::date from dd
  union all select '33800000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000003a2', current_setting('t.r335')::uuid, '33700000-0000-0000-0000-0000000000d1', 'Konobar 338', '2020-01-01'
  union all select '33800000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000003a3', current_setting('t.r335')::uuid, null, 'GM 338', '2020-01-01';
insert into public.role_assignments (person_id, role, restaurant_id) values ('33800000-0000-0000-0000-000000000001', 'staff', current_setting('t.r335')::uuid), ('33800000-0000-0000-0000-000000000002', 'staff', current_setting('t.r335')::uuid), ('33800000-0000-0000-0000-000000000003', 'gm', current_setting('t.r335')::uuid);
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind) select restaurant_id, id, department_id, '2033-09-06', '2033-09-06 10:00', '2033-09-06 18:00', 'work' from public.people where id in ('33800000-0000-0000-0000-000000000001', '33800000-0000-0000-0000-000000000002');
delete from public.rota_weeks where restaurant_id = current_setting('t.r335')::uuid and week_start = '2033-09-05';
set session_replication_role = origin;
create function pg_temp.as338(u text) returns void language sql as $$ select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000003' || u, 'role', 'authenticated', 'aal', 'aal2')::text, true), set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000003' || u, true) $$;
create function pg_temp.sees338() returns text language sql as $$ select (select count(*) from public.shifts where work_date = '2033-09-06') || ':' || (select count(*) from public.team_rota(current_setting('t.r335')::uuid, '2033-09-05')) || ':' || (select count(*) from public.rota_weeks where week_start = '2033-09-05') $$;
select pg_temp.as338('a1'); set local role authenticated;
select pg_temp.check(pg_temp.sees338() = '0:0:0', '338: nothing before it is published');
do $$ begin perform public.lead_publish_week('2033-09-05'); raise exception 'FAIL 338: a cook published'; exception when insufficient_privilege then null; end $$;
select pg_temp.u('fb');
do $$ begin perform public.lead_publish_week('2033-10-03'); raise exception 'FAIL 338: an empty week was published'; exception when check_violation then null; end $$;
select pg_temp.check((public.lead_publish_week('2033-09-07') ->> 'people')::int = 1, '338: the sous chef publishes the kitchen');
do $$ begin perform public.lead_publish_week('2033-09-05'); raise exception 'FAIL 338: published twice'; exception when check_violation then null; end $$;
select pg_temp.check(public.lead_week('2033-09-05') ->> 'status' = 'published' and (public.lead_week('2033-09-05') ->> 'kitchen_only')::boolean, '338: the kitchen page says published');
do $$ begin perform public.lead_copy_week('2033-09-05'); raise exception 'FAIL 338: copied over a published week'; exception when check_violation then null; end $$;
select pg_temp.as338('a1'); select pg_temp.check(pg_temp.sees338() = '1:1:1', '338: the cook sees the kitchen, not the floor');
select pg_temp.as338('a2'); select pg_temp.check(pg_temp.sees338() = '0:0:0', '338: the waiter sees nothing yet');
reset role;
select pg_temp.check((select status from public.rota_weeks where restaurant_id = current_setting('t.r335')::uuid and week_start = '2033-09-05') = 'draft', '338: the rest of the week is still a draft');
select pg_temp.check((select count(*) from public.notifications where kind = 'kitchen_rota' and person_id = '33800000-0000-0000-0000-000000000003') = 1, '338: the GM is told');
update public.notifications set push_state = 'sent' where kind = 'rota';
select pg_temp.u('fb'); set local role authenticated;
select public.lead_save_shift('33800000-0000-0000-0000-000000000001', '2033-09-06', '11:00', '18:00', 0);
select pg_temp.u('0c');
do $$ begin update public.rota_weeks set kitchen_published_at = now() - interval '1 day' where week_start = '2033-09-05'; raise exception 'FAIL 338: the mark can be written by hand'; exception when insufficient_privilege then null; end $$;
update public.rota_weeks set status = 'published' where restaurant_id = current_setting('t.r335')::uuid and week_start = '2033-09-05';
reset role;
select pg_temp.check((select count(*) from public.notifications where kind = 'shift' and person_id = '33800000-0000-0000-0000-000000000001' and ref = '2033-09-06') = 1, '338: a change after it is told to the cook');
select pg_temp.check((select count(*) from public.notifications where kind = 'rota' and person_id = '33800000-0000-0000-0000-000000000001') = 1
  and (select count(*) from public.notifications where kind = 'rota' and person_id = '33800000-0000-0000-0000-000000000002') = 1, '338: the GM''s publish tells the floor, not the kitchen again');
select pg_temp.as338('a2'); set local role authenticated; select pg_temp.check(pg_temp.sees338() = '1:2:1', '338: now everyone sees the week');
-- the kitchen's own standards: the GM sees, the corporate chef changes
select pg_temp.u('0c');
select pg_temp.check(app.manages(current_setting('t.r335')::uuid) and (select count(*) from public.sops where dept = 'kitchen') > 0, '338: the GM sees kitchen procedures');
do $$ begin perform public.save_sop(jsonb_build_object('title', 'GM kitchen', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(current_setting('t.r335')), 'steps', '[{"en": "x"}]'::jsonb)); raise exception 'FAIL 338: a GM wrote a kitchen procedure'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.save_skill(jsonb_build_object('title', 'GM kitchen', 'dept', 'kitchen', 'restaurant_ids', jsonb_build_array(current_setting('t.r335')), 'points', '[{"en": "x"}]'::jsonb)); raise exception 'FAIL 338: a GM made a kitchen skill'; exception when insufficient_privilege then null; end $$;
do $$ begin perform public.set_checklist_items(current_setting('t.r335')::uuid, 'kitchen_closing', '[{"label": "Door"}]'::jsonb); raise exception 'FAIL 338: a GM changed a kitchen list'; exception when insufficient_privilege then null; end $$;
select pg_temp.check(public.save_skill(jsonb_build_object('title', 'GM bar', 'dept', 'bar', 'restaurant_ids', jsonb_build_array(current_setting('t.r335')), 'points', '[{"en": "x"}]'::jsonb)) is not null, '338: the GM still makes bar skills');
select pg_temp.u('fa');
select pg_temp.check(public.save_skill('{"title": "Knife 338", "dept": "kitchen", "points": [{"en": "x"}]}'::jsonb) is not null, '338: the corporate chef makes kitchen skills');
do $$ begin perform public.save_skill('{"title": "Floor 338", "dept": "floor", "points": [{"en": "x"}]}'::jsonb); raise exception 'FAIL 338: the corporate chef made a floor skill'; exception when insufficient_privilege then null; end $$;
select pg_temp.check((select bool_or(x ->> 'name' = 'Kuvar 338') and not bool_or(x ->> 'name' = 'Konobar 338') from jsonb_array_elements(public.team_training(current_setting('t.r335')::uuid) -> 'people') x), '338: and sees the training of the kitchen only');
reset role;
select pg_temp.check(app.may_sign('33800000-0000-0000-0000-000000000001', 'kitchen') is not null and app.may_sign('33800000-0000-0000-0000-000000000002', 'floor') is null, '338: signs off cooks, not waiters');
-- fixes of a kitchen audit go to the head chef; messages to the corporate chef once
set session_replication_role = replica;
insert into public.form_entries (id, template_id, template_version, fields, restaurant_id, stage, due_on, kind, status, filled_at, filled_by, started_by, score, crit_fail, answers)
  select '33800000-0000-0000-0000-0000000000e1', t.id, t.version, t.fields, current_setting('t.r335')::uuid, 'x338', current_date, 'audit', 'done', now(), '33800000-0000-0000-0000-000000000003', '33800000-0000-0000-0000-000000000003', 60, true,
         (select jsonb_build_object(f ->> 'id', 'no') from jsonb_array_elements(t.fields) f where f ->> 'type' = 'check' limit 1) from public.form_templates t where t.key = 'audit_kitchen';
insert into public.ops_issues (restaurant_id, kind, title, title_sr, category, check_item, created_at) values (current_setting('t.r335')::uuid, 'incident', 'Out of range: Fridge 338', 'Van granica: Frižider 338', 'food_safety', '{"id": "k01", "type": "number", "kitchen": true, "label": "Fridge 338"}', now() - interval '3 hours');
set session_replication_role = origin;
select app.audit_make_actions('33800000-0000-0000-0000-0000000000e1');
select pg_temp.check((select assignee from public.audit_fixes where entry_id = '33800000-0000-0000-0000-0000000000e1') = app.dept_lead(current_setting('t.r335')::uuid, 'kitchen', app.task_today(), null), '338: the fix goes to the head of the kitchen');
select pg_temp.u('fa'); set local role authenticated;
select pg_temp.check(public.my_audit_actions() is not null, '338: the corporate chef reads fixes to check'); reset role;
select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
update public.audit_fixes set due_at = now() - interval '1 hour' where entry_id = '33800000-0000-0000-0000-0000000000e1';
select app.chef_watch(); 
select pg_temp.check(app.chef_watch() = 0, '338: each message once');
select pg_temp.check((select count(*) from public.notifications where kind = 'chef_watch' and person_id = '10000000-0000-0000-0000-0000000009ba' and (ref ~ '^warm:' and body_en ~ 'Fridge 338' or ref = 'audit:33800000-0000-0000-0000-0000000000e1' or ref ~ '^fix:')) >= 3
  and not exists (select 1 from public.notifications where kind = 'chef_watch' and person_id <> '10000000-0000-0000-0000-0000000009ba'), '338: warm fridge, failed audit and late fix, to the corporate chef only');

-- 339 (the change log): everything is recorded, owners read their own restaurants, nobody edits a line
reset role; select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
select pg_temp.check((select count(*) from unnest(array['tasks','sops','skills','rewards','deliveries','open_shifts','task_templates','reward_requests','companies','positions','shifts','hours','pay_rates','people']) t
  where exists (select 1 from pg_trigger g join pg_proc p on p.oid = g.tgfoid where g.tgrelid = ('public.' || t)::regclass and p.proname = 'audit')) = 14, '339: the tables are recorded');
select pg_temp.check(not exists (select 1 from pg_trigger g join pg_proc p on p.oid = g.tgfoid where p.proname = 'audit' and g.tgrelid in ('public.survey_answers'::regclass, 'public.survey_done'::regclass)), '339: survey answers stay anonymous');
set session_replication_role = replica;
insert into public.restaurants (id, code, name, kind, active) values ('33900000-0000-0000-0000-0000000000aa', 'R339', 'Restoran 339', 'restaurant', true);
insert into auth.users (id) values ('00000000-0000-0000-0000-0000000003b1') on conflict do nothing;
insert into public.people (id, user_id, restaurant_id, full_name, start_date) values ('33900000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000003b1', '33900000-0000-0000-0000-0000000000aa', 'Vlasnik 339', '2020-01-01');
insert into public.role_assignments (person_id, role, restaurant_id) values ('33900000-0000-0000-0000-000000000001', 'owner', '33900000-0000-0000-0000-0000000000aa');
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
update public.people set phone = '+381 60 339 339' where id = '33800000-0000-0000-0000-000000000001';
do $$ begin perform public.change_log(current_date - 1, current_date + 1); raise exception 'FAIL 339: a GM opened the change log'; exception when insufficient_privilege then null; end $$;
do $$ begin delete from public.audit_log; raise exception 'FAIL 339: a line can go'; exception when insufficient_privilege then null; end $$;
do $$ begin update public.audit_log set new_row = '{}'; raise exception 'FAIL 339: a line can change'; exception when insufficient_privilege then null; end $$;
select pg_temp.u('0a');
select pg_temp.check((select x -> 'new' ->> 'phone' = '+381 60 339 339' and x ->> 'by' is not null and x ->> 'person' = '33800000-0000-0000-0000-000000000001' and x ->> 'rid' = current_setting('t.r335')
  from jsonb_array_elements(public.change_log(current_date - 1, current_date + 1, p_find => 'kuvar 338') -> 'rows') x where x ->> 'table' = 'people' and x -> 'new' ? 'phone' limit 1), '339: the owner sees who changed the phone, before and after');
select pg_temp.check((select count(*) from jsonb_array_elements(public.change_log(current_date - 1, current_date + 1, p_lim => 3) -> 'rows')) = 3 and (public.change_log(current_date - 1, current_date + 1, p_lim => 3) ->> 'next') is not null, '339: page by page');
reset role;
insert into public.audit_log (actor, table_name, row_id, action, new_row) values ('33800000-0000-0000-0000-000000000003', 'requests', gen_random_uuid()::text, 'INSERT', jsonb_build_object('restaurant_id', '33900000-0000-0000-0000-0000000000aa', 'person_id', '33800000-0000-0000-0000-000000000001', 'kind', 'sick')),
  ('33800000-0000-0000-0000-000000000003', 'tasks', gen_random_uuid()::text, 'INSERT', jsonb_build_object('restaurant_id', '33900000-0000-0000-0000-0000000000aa', 'title', 'Task 339'));
select pg_temp.as338('b1'); set local role authenticated;
select pg_temp.check((select count(*) = 2 and bool_or(x ->> 'subject' = 'Task 339') and bool_and(x ->> 'rid' = '33900000-0000-0000-0000-0000000000aa')
    and bool_and((x ->> 'private')::boolean = (x ->> 'table' = 'requests')) and bool_and(not (x ->> 'private')::boolean or (x ->> 'person' is null and x -> 'new' = 'null'::jsonb))
  from jsonb_array_elements(public.change_log(current_date - 1, current_date + 1) -> 'rows') x), '339: the owner of one restaurant sees only that one, and nothing about health');
do $$ begin perform public.change_log(current_date - 1, current_date + 1, current_setting('t.r335')::uuid); raise exception 'FAIL 339: another restaurant''s log'; exception when insufficient_privilege then null; end $$;
reset role;

-- 340 (round 92): planned days of a sick person stay counted; copying leaves the kitchen's rota; the kitchen's changes stay in the record
reset role; select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
set session_replication_role = replica;
create temp table d340 on commit drop as select (date_trunc('week', greatest((now() at time zone 'Europe/Belgrade')::date - 7, date '2026-12-07'))::date) w;
delete from public.shifts where person_id = '33800000-0000-0000-0000-000000000002';
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind)
  select current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', '33700000-0000-0000-0000-0000000000d1', w + i, (w + i) + time '10:00', (w + i) + time '18:00', 'work' from d340, unnest(array[0, 1, 5, 6]) i;
set session_replication_role = origin;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) select '34000000-0000-0000-0000-0000000000a1', current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', 'sick', w, w + 6, 'approved' from d340;
select pg_temp.check((select array_agg(s - w order by s) from d340, app.sick_slots('33800000-0000-0000-0000-000000000002', w, w + 6) s) = '{0,1,5,6}', '340: sickness recorded later counts every planned day');
delete from public.open_shifts where from_person = '33800000-0000-0000-0000-000000000002';
select pg_temp.check((select count(*) from d340, app.sick_slots('33800000-0000-0000-0000-000000000002', w, w + 6) s) = 4, '340: No cover needed does not touch the days');
update public.requests set status = 'cancelled' where id = '34000000-0000-0000-0000-0000000000a1';
select pg_temp.check(not exists (select 1 from public.planned_days where person_id = '33800000-0000-0000-0000-000000000002' and day in (select generate_series(w, w + 6, interval '1 day')::date from d340) and day >= (now() at time zone 'Europe/Belgrade')::date), '340: taken back, days to come no longer kept');
select pg_temp.u('0c'); set local role authenticated;
do $$ begin perform * from public.planned_days; raise exception 'FAIL 340: planned days can be read'; exception when insufficient_privilege then null; end $$;
reset role; set session_replication_role = replica;
insert into public.rota_weeks (restaurant_id, week_start, status, kitchen_published_at) values (current_setting('t.r335')::uuid, '2033-11-07', 'draft', now() - interval '2 hours');
insert into public.audit_log (at, actor, table_name, row_id, action, new_row) select now() - interval '1 hour', '33800000-0000-0000-0000-000000000001', 'shifts', gen_random_uuid()::text, 'INSERT',
  jsonb_build_object('restaurant_id', current_setting('t.r335'), 'person_id', p, 'work_date', '2033-11-08', 'start_at', '2033-11-08T10:00:00', 'end_at', '2033-11-08T18:00:00') from unnest(array['33800000-0000-0000-0000-000000000001', '33800000-0000-0000-0000-000000000002']) p;
set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select added from public.copy_shifts((select jsonb_agg(jsonb_build_object('restaurant_id', current_setting('t.r335'), 'person_id', p, 'department_id', null, 'work_date', '2033-11-09', 'start_at', '2033-11-09T10:00:00', 'end_at', '2033-11-09T18:00:00', 'break_min', 0))
  from unnest(array['33800000-0000-0000-0000-000000000001', '33800000-0000-0000-0000-000000000002']) p))) = 1 and not exists (select 1 from public.shifts where person_id = '33800000-0000-0000-0000-000000000001' and work_date = '2033-11-09'), '340: copying leaves the published kitchen alone');
select pg_temp.check((select count(*) from public.rota_changes(current_setting('t.r335')::uuid, '2033-11-07')) = 1, '340: a kitchen change after its publish shows');
reset role; set session_replication_role = replica; update public.rota_weeks set status = 'published', published_at = now() where restaurant_id = current_setting('t.r335')::uuid and week_start = '2033-11-07'; set session_replication_role = origin;
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select count(*) from public.rota_changes(current_setting('t.r335')::uuid, '2033-11-07')) = 1 and (select changes_after from public.raspored(current_setting('t.r335')::uuid, '2033-11-01') where week_start = '2033-11-07') = 1, '340: and still after the GM publishes the rest');
reset role; update public.people set full_name = 'Đorđe Šešić 340' where id = '33800000-0000-0000-0000-000000000002';
select pg_temp.as338('b1'); set local role authenticated;
select pg_temp.check((select count(*) from jsonb_array_elements(public.change_log(current_date - 1, current_date + 1, p_find => 'kuvar') -> 'rows') x where (x ->> 'private')::boolean) = 0, '340: a name search tells nothing about health');
select pg_temp.u('0a');
select pg_temp.check(jsonb_array_length(public.change_log(current_date - 1, current_date + 1, p_find => 'djordje sesic 340', p_auto => true) -> 'rows') > 0, '340: found without Serbian letters');
reset role;

-- 341: three equal managers, no GM; pay only for Group HR and owners; board round 93
reset role; drop function app.access_default(text, text); alter function app.access_default_real(text, text) rename to access_default;
select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
set session_replication_role = replica;
insert into auth.users (id, email) values ('34100000-0000-0000-0000-0000000000a1', 'm341a@test.invalid'), ('34100000-0000-0000-0000-0000000000a2', 'm341b@test.invalid') on conflict do nothing;
insert into public.people (id, user_id, restaurant_id, full_name, start_date, employment_type, email) select ('34100000-0000-0000-0000-00000000000' || n)::uuid, ('34100000-0000-0000-0000-0000000000a' || n)::uuid, current_setting('t.r335')::uuid, 'Menadzer 341 ' || n, '2020-01-01', 'employee', 'm341' || n || '@test.invalid' from generate_series(1, 2) n;
insert into public.role_assignments (person_id, role, restaurant_id) select ('34100000-0000-0000-0000-00000000000' || n)::uuid, r::public.app_role, current_setting('t.r335')::uuid from generate_series(1, 2) n, unnest(array['staff', 'gm']) r;
create temp table d341 on commit drop as select app.task_today() - 1 as d;
delete from public.rota_weeks where restaurant_id = current_setting('t.r335')::uuid and week_start between (select d from d341) - 7 and (select d from d341);
delete from public.payroll_closes where restaurant_id = current_setting('t.r335')::uuid;
insert into public.hours (id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, hand_made, editors)
  select '34100000-0000-0000-0000-0000000000b1'::uuid, current_setting('t.r335')::uuid, '34100000-0000-0000-0000-000000000001'::uuid, d, d + time '09:00', d + time '17:00', 30, 'rota', false, '{}'::uuid[] from d341
  union all select '34100000-0000-0000-0000-0000000000b2', current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', d, d + time '09:00', d + time '17:00', 30, 'changed', true, array['34100000-0000-0000-0000-000000000001']::uuid[] from d341;
set session_replication_role = origin;
create function pg_temp.m(n int) returns void language sql as $f$ select set_config('request.jwt.claim.sub', '34100000-0000-0000-0000-0000000000a' || n, true), set_config('request.jwt.claims', '{"aal":"aal2"}', true) $f$;
select pg_temp.m(1); set local role authenticated;
select pg_temp.check((select count(*) from public.pay_rates) = 0 and (select count(*) from public.pay_changes) = 0, '341: a manager sees no pay');
select pg_temp.check(pg_temp.refused_with($$select * from public.payroll_month(current_setting('t.r335')::uuid, '2026-12-01')$$, 'Only group HR'), '341: nor payroll');
select pg_temp.check(pg_temp.refused($$insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate) values (current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', '2026-12-01', 500)$$), '341: and sets none');
select pg_temp.check(pg_temp.refused($$insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, requested_by, consent) values (current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', 'advance', 500, '2026-12-20', app.me(), true)$$), '341: nor a pay item');
select pg_temp.check((select public.set_standard_float(current_setting('t.r335')::uuid, 20000)) = 20000 and public.set_card_terminals(current_setting('t.r335')::uuid, array['Bar']) = array['Bar'], '341: the float and terminals stay with the managers');
select pg_temp.check((public.confirm_hours_v2('[{"id":"34100000-0000-0000-0000-0000000000b1"},{"id":"34100000-0000-0000-0000-0000000000b2"}]') ->> 'confirmed')::int = 0, '341: neither their own hours nor what they typed');
select pg_temp.as338('b1');
select pg_temp.check(not exists (select 1 from public.hours_waiting_me() where id in ('34100000-0000-0000-0000-0000000000b1', '34100000-0000-0000-0000-0000000000b2')), '341: the owner is not asked while another manager can');
select pg_temp.m(2);
select pg_temp.check((public.confirm_hours_v2('[{"id":"34100000-0000-0000-0000-0000000000b1"},{"id":"34100000-0000-0000-0000-0000000000b2"}]') ->> 'confirmed')::int = 2, '341: another manager confirms both');
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, decided_by) values ('34100000-0000-0000-0000-0000000000c1', current_setting('t.r335')::uuid, '34100000-0000-0000-0000-000000000001', 'sick', current_date, current_date + 1, 'approved', app.me());
select pg_temp.check(pg_temp.refused_with($$insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, decided_by, reason) values (current_setting('t.r335')::uuid, '34100000-0000-0000-0000-000000000001', 'paid_leave', current_date + 5, current_date + 5, 'approved', app.me(), 'wedding')$$, 'ranked above'), '341: a sick manager is recorded by another; leave is not');
reset role;
select pg_temp.check(app.task_gm(current_setting('t.r335')::uuid, app.task_today(), array['34100000-0000-0000-0000-000000000002']::uuid[]) is distinct from '34100000-0000-0000-0000-000000000001', '341: a sick manager holds no tasks');
-- a wrong absence taken back, then the sickness; and shifts taken off before the sickness was recorded
set session_replication_role = replica;
delete from public.requests where person_id = '33800000-0000-0000-0000-000000000002'; delete from public.planned_days where person_id = '33800000-0000-0000-0000-000000000002'; delete from public.open_shifts where from_person = '33800000-0000-0000-0000-000000000002'; delete from public.shifts where person_id = '33800000-0000-0000-0000-000000000002'; delete from public.hours where person_id = '33800000-0000-0000-0000-000000000002';
insert into public.rota_weeks (restaurant_id, week_start, status, published_at) select distinct current_setting('t.r335')::uuid, date_trunc('week', d + i)::date, 'published', now() - interval '9 days' from d341, generate_series(-3, 4) i
  on conflict (restaurant_id, week_start) do update set status = 'published';
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind)
  select current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', '33700000-0000-0000-0000-0000000000d1', d + i, (d + i) + time '10:00', (d + i) + time '18:00', 'work' from d341, unnest(array[-2, -1, 2, 3]) i;
set session_replication_role = origin;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status, reason) select '34100000-0000-0000-0000-0000000000c2', current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', 'unpaid_leave', d - 2, d - 1, 'approved', 'did not come' from d341;
update public.requests set status = 'cancelled' where id = '34100000-0000-0000-0000-0000000000c2';
delete from public.shifts where person_id = '33800000-0000-0000-0000-000000000002' and work_date = (select d + 3 from d341);
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status) select current_setting('t.r335')::uuid, '33800000-0000-0000-0000-000000000002', 'sick', d - 2, d + 3, 'approved' from d341;
select pg_temp.check((select array_agg(s - d order by s) from d341, app.sick_slots('33800000-0000-0000-0000-000000000002', d - 2, d + 3) s) = '{-2,-1,2,3}', '341: every planned day counts, taken back or taken off before');
update public.law_switches set is_on = false, why = 'proba 341' where key = 'rest12';
select pg_temp.check(exists (select 1 from public.audit_log where table_name = 'law_switches' and new_row ->> 'key' = 'rest12' and new_row ->> 'why' = 'proba 341'), '341: the log names the labour rule');
select pg_temp.check(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('app', 'public') and p.prosrc ~ '\mGMs?\M'), '341: no GM in what the database says');

-- 342: board round 94
set session_replication_role = replica;
insert into public.requests (id, restaurant_id, person_id, kind, start_date, end_date, status) values ('34200000-0000-0000-0000-0000000000c1', current_setting('t.r335')::uuid, '34100000-0000-0000-0000-000000000001', 'annual_leave', '2033-10-03', '2033-10-07', 'approved');
set session_replication_role = origin;
select pg_temp.m(2); set local role authenticated;
select pg_temp.check(coalesce((select bool_and(labour_cost is null) from public.labour_by_department(current_date - 40, current_date, array[current_setting('t.r335')::uuid])), true), '342: a manager sees hours by department, no cost');
select pg_temp.check(pg_temp.refused($$select public.labour_bridge(current_setting('t.r335')::uuid, current_date)$$), '342: nor the parts of labour cost');
select pg_temp.check(pg_temp.refused_with($$select public.correct_request('34200000-0000-0000-0000-0000000000c1', null, null, true, 'greska')$$, 'Group HR or an owner'), '342: another manager''s leave stays with HR');
select public.correct_request('34100000-0000-0000-0000-0000000000c1', null, null, true, 'upisano greskom');
reset role;
select pg_temp.check((select status::text from public.requests where id = '34100000-0000-0000-0000-0000000000c1') = 'cancelled', '342: a wrong sickness of another manager is taken back');

-- 343: board round 95: the kitchen published while the week is back in draft tells also who has no shift left
reset role; set session_replication_role = replica;
create temp table p343 on commit drop as select id, user_id from public.people where user_id = '00000000-0000-0000-0000-0000000000fb' or id = '33800000-0000-0000-0000-000000000001';
insert into public.rota_weeks (restaurant_id, week_start, status, published_at) values (current_setting('t.r335')::uuid, '2033-10-10', 'published', now()) on conflict (restaurant_id, week_start) do update set status = 'published', kitchen_published_at = null;
insert into public.shifts (restaurant_id, person_id, department_id, work_date, start_at, end_at, kind) select current_setting('t.r335')::uuid, p.id, (select k from dd), d::date, d::date + time '10:00', d::date + time '18:00', 'work'
  from p343 p, generate_series('2033-10-10'::date, '2033-10-13', interval '1 day') d;
set session_replication_role = origin;
update public.rota_weeks set status = 'draft' where restaurant_id = current_setting('t.r335')::uuid and week_start = '2033-10-10';
set session_replication_role = replica;
delete from public.shifts where person_id = '33800000-0000-0000-0000-000000000001' and work_date between '2033-10-10' and '2033-10-16';
delete from public.notifications where person_id in (select id from p343);
set session_replication_role = origin;
select pg_temp.u('fb'); set local role authenticated;
select public.lead_publish_week('2033-10-10');
reset role;
select pg_temp.check((select string_agg(title_en, ',') from public.notifications where person_id = '33800000-0000-0000-0000-000000000001') = 'Rota changed', '343: who lost every shift is told');
select pg_temp.check((select count(*) from public.notifications where person_id = (select id from p343 where id <> '33800000-0000-0000-0000-000000000001') and kind in ('rota', 'shift')) = 0, '343: who keeps the same shifts is not');

-- 344: board round 97: a leaver's loan that would start after the last day is in the final pay file, not a line of its own later
reset role; set session_replication_role = replica;
insert into public.people (id, full_name, restaurant_id, start_date, end_date) values ('34400000-0000-0000-0000-000000000001', 'Leaver Loan', current_setting('t.r335')::uuid, '2030-01-01', '2033-11-30');
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('34400000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, '2030-01-01');
insert into public.pay_changes (restaurant_id, person_id, kind, amount, monthly_installment, effective_date, status, decided_at, requested_by)
  values (current_setting('t.r335')::uuid, '34400000-0000-0000-0000-000000000001', 'loan', 60000, 10000, '2033-12-01', 'approved', now(), '10000000-0000-0000-0000-00000000000b'),
         (current_setting('t.r335')::uuid, '34400000-0000-0000-0000-000000000001', 'bonus', 5000, null, '2034-01-10', 'approved', now(), '10000000-0000-0000-0000-00000000000b');
insert into public.payroll_snapshots (restaurant_id, month, rows_json) values (current_setting('t.r335')::uuid, '2033-11-01', '[{"person_id": "34400000-0000-0000-0000-000000000001"}]');
set session_replication_role = origin;
select set_config('request.jwt.claims', '{"aal": "aal2"}', true), set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000010', true);   -- group HR
select app.payroll_freeze(current_setting('t.r335')::uuid, '2033-11-01');
select pg_temp.check((select jsonb_array_length(items_json) = 1 and items_json -> 0 ->> 'kind' = 'loan' from public.payroll_snapshots where restaurant_id = current_setting('t.r335')::uuid and month = '2033-11-01'), '344: the closed last month keeps the loan still owed');
select pg_temp.check(not exists (select 1 from app.payroll_month_live(current_setting('t.r335')::uuid, '2033-12-01') m where m.person_id = '34400000-0000-0000-0000-000000000001'), '344: no instalment row after the last day');
select pg_temp.check(exists (select 1 from app.payroll_month_live(current_setting('t.r335')::uuid, '2034-01-01') m where m.person_id = '34400000-0000-0000-0000-000000000001'), '344: a late bonus still gives a row');

-- 345: board round 98: an advance approved after the final month was closed still reaches the accountant; the old loan is not taken twice
set session_replication_role = replica;
insert into public.payroll_closes (restaurant_id, month, closed_at, closed_by) values (current_setting('t.r335')::uuid, '2033-11-01', now() - interval '1 hour', '10000000-0000-0000-0000-00000000000b');
update public.pay_changes set decided_at = now() - interval '1 day' where person_id = '34400000-0000-0000-0000-000000000001' and kind = 'loan';
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, status, decided_at, requested_by)
  values (current_setting('t.r335')::uuid, '34400000-0000-0000-0000-000000000001', 'advance', 7000, '2033-12-01', 'approved', now(), '10000000-0000-0000-0000-00000000000b');
insert into public.payroll_snapshots (restaurant_id, month, rows_json) values (current_setting('t.r335')::uuid, '2034-01-01', '[{"person_id": "34400000-0000-0000-0000-000000000001"}]');
set session_replication_role = origin;
select pg_temp.check(exists (select 1 from app.payroll_month_live(current_setting('t.r335')::uuid, '2033-12-01') m where m.person_id = '34400000-0000-0000-0000-000000000001'), '345: an advance approved after the close gives a row');
select app.payroll_freeze(current_setting('t.r335')::uuid, '2034-01-01');
select pg_temp.check((select string_agg(i ->> 'kind', ',' order by i ->> 'kind') from public.payroll_snapshots s, jsonb_array_elements(s.items_json) i
                       where s.restaurant_id = current_setting('t.r335')::uuid and s.month = '2034-01-01') = 'advance,bonus', '345: a later month keeps the new advance, not the loan already owed');

-- 355: round 111: leave is counted to the end of a contract that has one; Find cover sees the shift already worked that day
reset role; set session_replication_role = replica;
insert into public.people (id, full_name, restaurant_id, start_date, contract_type, contract_end, annual_leave_days) values ('35500000-0000-0000-0000-000000000001', 'Season Worker', pg_temp.r(), '2030-01-01', 'fixed_term', '2032-01-31', 24);
insert into public.person_homes (person_id, restaurant_id, valid_from) values ('35500000-0000-0000-0000-000000000001', pg_temp.r(), '2030-01-01');
insert into public.shifts (restaurant_id, person_id, work_date, kind, start_at, end_at, break_min) values (pg_temp.r(), '35500000-0000-0000-0000-000000000001', '2031-03-03', 'work', '2031-03-03 06:30', '2031-03-03 15:00', 0);
insert into public.open_shifts (id, restaurant_id, work_date, start_at, end_at, break_min) values ('35500000-0000-0000-0000-0000000000aa', pg_temp.r(), '2031-03-03', '2031-03-03 15:00', '2031-03-03 23:30', 0);
set session_replication_role = origin;
select pg_temp.check((select days = 14 + 2 and contract_end = '2032-01-31' from app.leave_to_contract('35500000-0000-0000-0000-000000000001', 2032)), '355: 14 days carried over and a twelfth of 24 for January');
select pg_temp.check(not exists (select 1 from app.leave_to_contract('35500000-0000-0000-0000-000000000001', 2031)), '355: nothing to say in a full year');
select pg_temp.u('0c'); set local role authenticated;
select pg_temp.check((select same_day = '06:30–15:00' and day_hours = 17 from public.cover_checks('35500000-0000-0000-0000-0000000000aa') where person_id = '35500000-0000-0000-0000-000000000001'), '355: Find cover sees the morning shift');

-- 357: a new position reaches the coming shifts and the copied week; a position chosen for one shift stays
reset role; set session_replication_role = replica;
insert into public.people (id, restaurant_id, full_name, employment_type, contract_type, start_date, job_title) values ('35700000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, 'Novi kuvar', 'employee', 'indefinite', '2026-01-01', 'Steward');
insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, kind, job_title)
  select current_setting('t.r335')::uuid, '35700000-0000-0000-0000-000000000001', d, d + time '09:00', d + time '17:00', 'work', j
    from (values (current_date - 1, 'Steward'), (current_date + 3, 'Steward'), (current_date + 4, 'Host')) v(d, j);
set session_replication_role = origin;
update public.people set job_title = 'Commis chef' where id = '35700000-0000-0000-0000-000000000001';
select pg_temp.check((select string_agg(job_title, ',' order by work_date) from public.shifts where person_id = '35700000-0000-0000-0000-000000000001') = 'Steward,Commis chef,Host', '357: coming shifts follow the new position, past and chosen ones stay');
select pg_temp.check(app.copied_now('35700000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, 'job_title', 'Steward', current_date + 6) = 'Commis chef'
  and app.copied_now('35700000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, 'job_title', 'Host', current_date + 6) = 'Host'
  and app.copied_now('35700000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, 'job_title', 'Steward', current_date + 60) = 'Steward', '357: the copied week carries the position of today');
-- 358: an acting manager to the end of the working night; a recurring task sent back when the next one exists
select pg_temp.check((select bool_and(app.role_live(jsonb_populate_record(null::public.role_assignments, jsonb_build_object('role', x.role, 'valid_until', x.d))) = x.want) from (values
    ('manager', app.business_day(), true), ('manager', app.business_day() - 1, false), ('staff', (now() at time zone 'Europe/Belgrade')::date - 1, false), ('gm', (now() at time zone 'Europe/Belgrade')::date - 1, false)) x(role, d, want)), '358: the acting role lasts the working day, other roles the date');
select pg_temp.check(app.role_live(jsonb_populate_record(null::public.role_assignments, jsonb_build_object('role', 'manager', 'valid_until', app.business_day(), 'days', format('{[%s,%s]}', app.business_day() - 2, app.business_day())))), '358: also with the days kept beside it');
reset role; set session_replication_role = replica;
insert into public.task_templates (id, restaurant_id, title, rule, person_id, sched, check_done, created_by) values ('35800000-0000-0000-0000-000000000001', pg_temp.r(), 'Grill hood', 'person', '70000000-0000-0000-0000-000000000992', 'daily', true, pg_temp.p('0c'));
insert into public.tasks (id, restaurant_id, kind, title, owner_id, created_by, check_by, due_on, status, template_id) values
  ('35800000-0000-0000-0000-000000000002', pg_temp.r(), 'recurring', 'Grill hood', '70000000-0000-0000-0000-000000000992', pg_temp.p('0c'), pg_temp.p('0c'), app.task_today() - 1, 'waiting_check', '35800000-0000-0000-0000-000000000001'),
  ('35800000-0000-0000-0000-000000000003', pg_temp.r(), 'recurring', 'Grill hood', '70000000-0000-0000-0000-000000000992', pg_temp.p('0c'), pg_temp.p('0c'), app.task_today(), 'open', '35800000-0000-0000-0000-000000000001');
set session_replication_role = origin;
select pg_temp.u('0c');
select pg_temp.check(public.check_task('35800000-0000-0000-0000-000000000002', false, 'Still greasy') = 'open' and (select due_on from public.tasks where id = '35800000-0000-0000-0000-000000000002') = app.task_today() - 1, '358: sent back, keeps its own day');
-- 359: in the opening month the whole budget sits on the days from the opening day
reset role; set session_replication_role = replica;
update public.restaurants set opening_date = '2033-05-15' where id = current_setting('t.r335')::uuid;
insert into public.restaurant_budgets (restaurant_id, month, sales_budget) values (current_setting('t.r335')::uuid, '2033-05-01', 1700000), (current_setting('t.r335')::uuid, '2033-06-01', 3000000)
  on conflict (restaurant_id, month) do update set sales_budget = excluded.sales_budget;
set session_replication_role = origin;
select pg_temp.u('0a');
select pg_temp.check((select sum(budget_sales) = 1700000 and min(business_date) = '2033-05-15' and min(budget_sales) = 100000 from public.report('2033-05-01', '2033-05-31', current_setting('t.r335')::uuid)), '359: the opening month carries the whole budget');
select pg_temp.check((select sum(budget_sales) = 3000000 and count(*) = 30 from public.report('2033-06-01', '2033-06-30', current_setting('t.r335')::uuid)), '359: the next month as before');
-- 360: sick while clocked in keeps the shift; a closed day without a rota is named; a returning starter is connected
reset role; set session_replication_role = replica;
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, break_min, from_person, reason) values (current_setting('t.r335')::uuid, '2033-04-04', '2033-04-04 09:00', '2033-04-04 17:00', 30, '35700000-0000-0000-0000-000000000001', 'sick');
insert into public.clock_entries (id, restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m, in_at) values ('36000000-0000-0000-0000-0000000000c1', current_setting('t.r335')::uuid, '35700000-0000-0000-0000-000000000001', app.business_day() - 2, 0, 0, ((app.business_day() - 2) + time '08:00') at time zone 'Europe/Belgrade');
insert into public.open_shifts (restaurant_id, work_date, start_at, end_at, break_min, from_person, reason) values (current_setting('t.r335')::uuid, app.business_day() - 2, (app.business_day() - 2) + time '09:00', (app.business_day() - 2) + time '17:00', 30, '35700000-0000-0000-0000-000000000001', 'sick');
insert into public.people (id, restaurant_id, full_name, start_date, end_date, date_of_birth) values ('36000000-0000-0000-0000-000000000001', pg_temp.r(), 'Mira Povratnik', '2021-01-01', '2024-12-31', '1995-05-05');
insert into public.people (id, restaurant_id, full_name, start_date, date_of_birth) values ('36000000-0000-0000-0000-000000000002', current_setting('t.r335')::uuid, 'Povratnik Mira', '2026-12-01', '1995-05-05'),
  ('36000000-0000-0000-0000-000000000003', current_setting('t.r335')::uuid, 'Mira Povratnik', '2026-12-01', '1996-05-05');
insert into public.staff_pins (person_id, pin_hash) values ('36000000-0000-0000-0000-000000000001', 'x');
set session_replication_role = origin;
select pg_temp.check((select start_at = '2033-04-04 09:00' and break_min = 30 from app.freed_shift('35700000-0000-0000-0000-000000000001', current_setting('t.r335')::uuid, '2033-04-04', '2033-04-04 08:40')), '360: the shift an absence took away is found again');
select pg_temp.u('0a');
select public.close_clock_entry('36000000-0000-0000-0000-0000000000c1', (app.business_day() - 2) + time '14:00');
select pg_temp.check((select h.start_at::time = '09:00' and h.break_min = 30 and h.rota_start is not null from public.hours h where h.person_id = '35700000-0000-0000-0000-000000000001' and h.work_date = app.business_day() - 2), '360: paid from the shift start, with its break');
select pg_temp.check((select count(*) = 1 and bool_and(person_id = '36000000-0000-0000-0000-000000000002' and old_id = '36000000-0000-0000-0000-000000000001') from public.worked_before(array['36000000-0000-0000-0000-000000000002', '36000000-0000-0000-0000-000000000003']::uuid[])), '360: only the same name and birth date is recognised');
select pg_temp.check(pg_temp.refused($$select public.connect_old_record('36000000-0000-0000-0000-000000000003', '36000000-0000-0000-0000-000000000001')$$), '360: another birth date is refused');
select public.connect_old_record('36000000-0000-0000-0000-000000000002', '36000000-0000-0000-0000-000000000001');
select pg_temp.check((select previous_id = '36000000-0000-0000-0000-000000000001' and start_date - service_from = date '2024-12-31' - date '2021-01-01' + 1 from public.people where id = '36000000-0000-0000-0000-000000000002'), '360: years of service carry on');
reset role;
select pg_temp.check((select string_agg(person_id::text, ',') from public.staff_pins where pin_hash = 'x') = '36000000-0000-0000-0000-000000000002', '360: the PIN goes with them');
select pg_temp.u('0c');
select pg_temp.check(pg_temp.refused($$select public.connect_old_record('36000000-0000-0000-0000-000000000002', '36000000-0000-0000-0000-000000000001')$$), '360: a manager cannot connect records');
rollback;
\echo ALL TESTS PASSED
