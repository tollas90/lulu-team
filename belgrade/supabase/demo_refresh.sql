-- DEMO DATA ONLY (16 Dec 2026). Brings the test data up to what the app can do after the simplify board:
-- shift leads, an acting manager, staff lent between restaurants, sick notices that need no approval,
-- clean clock-ins confirmed by "Automatic check", and the last two End of day closes with one note.
-- Adds and updates test rows only; deletes nothing. Safe to run more than once.
-- Everything it touches belongs to test people (email ending .invalid), so test_data_remove.sql still removes it.
begin;

-- 1. One shift lead per restaurant (the longest-serving test team member on the rota).
with pick as (
  select distinct on (p.restaurant_id) p.id
  from public.people p join public.restaurants r on r.id = p.restaurant_id
  where r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and p.email like '%.invalid' and not p.is_system and not p.off_rota
    and (p.end_date is null or p.end_date >= current_date)
    and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff')
  order by p.restaurant_id, p.start_date, p.id)
update public.people p set shift_lead = true from pick where p.id = pick.id and not p.shift_lead;

-- 2. Acting manager at Bottega for the next two weeks (the next longest-serving team member).
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
select p.id, 'manager', p.restaurant_id, current_date, current_date + 14
from public.people p join public.restaurants r on r.id = p.restaurant_id
where r.code = 'BOTTEGA-GAL' and p.email like '%.invalid' and not p.shift_lead and not p.off_rota and not p.is_system
  and (p.end_date is null or p.end_date >= current_date)
  and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff')
  and not exists (select 1 from public.role_assignments ra join public.restaurants r2 on r2.id = ra.restaurant_id
                  where r2.code = 'BOTTEGA-GAL' and ra.role = 'manager' and ra.valid_until is not null)
order by p.start_date, p.id limit 1;

-- 3. A Miya team member lent to Bottega for the next two weeks, with one shift there on Saturday.
insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
select p.id, 'staff', b.id, current_date, current_date + 13
from public.people p join public.restaurants m on m.id = p.restaurant_id and m.code = 'MIYA-GAL'
cross join public.restaurants b
where b.code = 'BOTTEGA-GAL' and p.email like '%.invalid' and not p.shift_lead and not p.off_rota and not p.is_system
  and (p.end_date is null or p.end_date >= current_date)
  and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff')
  and not exists (select 1 from public.role_assignments ra where ra.restaurant_id = b.id and ra.valid_until is not null
                  and ra.role = 'staff' and exists (select 1 from public.people x where x.id = ra.person_id and x.restaurant_id = m.id))
order by p.start_date desc, p.id limit 1;

insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note, job_title)
select ra.restaurant_id, ra.person_id,
       (select d.id from public.departments d where d.restaurant_id = ra.restaurant_id order by d.name limit 1),
       sat, 'work', sat + time '16:00', sat + time '23:30', 30, 'Lent from Miya', p.job_title
from public.role_assignments ra
join public.people p on p.id = ra.person_id
join public.restaurants b on b.id = ra.restaurant_id and b.code = 'BOTTEGA-GAL'
cross join lateral (select (date_trunc('week', current_date)::date + 5) as sat) s
where ra.role = 'staff' and ra.valid_until is not null and p.restaurant_id <> ra.restaurant_id
  and sat between ra.valid_from and ra.valid_until
  and not exists (select 1 from public.shifts x where x.person_id = ra.person_id and x.work_date = sat);

-- 4. Sick notices need no approval now: the old waiting ones are recorded as approved by "Automatic check".
update public.requests r set status = 'approved', decided_by = app.system_person(), decided_at = now()
where r.kind = 'sick' and r.status = 'pending'
  and exists (select 1 from public.people p where p.id = r.person_id and p.email like '%.invalid');

-- 5. Clean clock-ins of the last week confirm themselves (as the clock now does); exceptions stay for the manager.
--    The older test rows were made before hours kept the clock times: copy them from the clock and the rota first.
update public.hours h
set clock_in = c.in_at at time zone 'Europe/Belgrade', clock_out = c.out_at at time zone 'Europe/Belgrade',
    rota_start = s.start_at
from public.clock_entries c, public.shifts s
where c.hours_id = h.id and c.out_at is not null
  and s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work'
  and h.confirmed_by is null and h.clock_in is null and h.work_date between current_date - 7 and current_date - 1
  and exists (select 1 from public.people p where p.id = h.person_id and p.email like '%.invalid');
update public.hours h set confirmed_by = app.system_person(), confirmed_at = now()
where h.confirmed_by is null and h.work_date between current_date - 7 and current_date - 1
  and app.hours_clean(h) and not app.week_locked(h.restaurant_id, h.work_date)
  and exists (select 1 from public.people p where p.id = h.person_id and p.email like '%.invalid');

-- 6. End of day for the last two days, where missing: copied from the same day a week before, one note.
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, discounts, comps, refunds,
  cash_expected, cash_counted, diff_reason, witness_id, notes, closed_by, gross_sales, card_payments, card_terminal,
  other_payments, cash_tips, card_tips, vat_20, vat_10, float_amount, paid_outs, paid_out_reason, tips_paid_cash,
  terminals, z_number, void_approver_id, void_reason, float_reason, paid_out_approver_id)
select c.restaurant_id, d.day, c.net_sales, c.covers, c.voids, c.discounts, c.comps, c.refunds,
  c.cash_expected, c.cash_counted, c.diff_reason, c.witness_id,
  case when d.day = current_date - 1 then 'Busy night, terrace heaters on. All good.' else 'Quiet start, one large table at 21:00.' end,
  c.closed_by, c.gross_sales, c.card_payments, c.card_terminal,
  c.other_payments, c.cash_tips, c.card_tips, c.vat_20, c.vat_10, c.float_amount, c.paid_outs, c.paid_out_reason, c.tips_paid_cash,
  c.terminals, 'Z-' || to_char(d.day, 'YYMMDD'), c.void_approver_id, c.void_reason, c.float_reason, c.paid_out_approver_id
from (values (current_date - 2), (current_date - 1)) as d(day)
join public.daily_closes c on c.business_date = d.day - 7
join public.restaurants r on r.id = c.restaurant_id and r.code in ('BOTTEGA-GAL', 'MIYA-GAL')
where not exists (select 1 from public.daily_closes x where x.restaurant_id = c.restaurant_id and x.business_date = d.day);

select (select count(*) from public.people where shift_lead) shift_leads,
       (select count(*) from public.role_assignments where valid_until is not null) dated_roles,
       (select count(*) from public.requests where kind = 'sick' and status = 'pending') sick_waiting,
       (select count(*) from public.hours where confirmed_by = app.system_person()) auto_confirmed,
       (select count(*) from public.hours where confirmed_by is null and work_date < current_date) hours_for_manager,
       (select max(business_date) from public.daily_closes) last_close;
commit;
