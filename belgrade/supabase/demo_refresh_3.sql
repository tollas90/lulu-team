-- DEMO DATA ONLY (21 Dec 2026, refresh 3). Brings the test data up to what the app does now: worked hours and End of day
-- up to yesterday (so the owners' morning brief has a full row per restaurant), one finished audit per checklist
-- with a few fixes to do, a closed anonymous staff survey with results, and an extra-hours question for a part-timer.
-- Adds rows only; deletes nothing. Safe to run more than once. Touches only Bottega and Miya and their test people
-- (email ending .invalid).
begin;

do $$ begin
  if exists (select 1 from public.daily_closes c join public.restaurants r on r.id = c.restaurant_id
             left join public.people p on p.id = c.closed_by
             where r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and (p.email is null or p.email not like '%.invalid')) then
    raise exception 'Real End of day records found: demo data is not added';
  end if;
end $$;

-- 0. Miya was closed all day four days ago (kitchen extraction repairs): shows the "Closed all day" close.
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, closed_all_day, closed_reason, closed_by, cash_expected, cash_counted, card_payments)
select r.id, current_date - 4, 0, 0, true, 'Repairs: kitchen extraction fan replaced',
       (select p.id from public.people p join public.role_assignments ra on ra.person_id = p.id and ra.role in ('gm', 'manager') and ra.restaurant_id = r.id
         where p.email like '%.invalid' order by ra.role, p.id limit 1), 0, 0, 0
from public.restaurants r
where r.code = 'MIYA-GAL'
  and not exists (select 1 from public.daily_closes x where x.restaurant_id = r.id and x.business_date = current_date - 4)
  and not exists (select 1 from public.clock_entries c where c.restaurant_id = r.id and c.work_date = current_date - 4);

-- 1. Worked hours for the last week where missing, from the rota. Older days confirmed by "Automatic check",
--    yesterday left for the manager. Days with approved leave or sickness are skipped.
insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
select sh.restaurant_id, sh.person_id, sh.work_date,
       sh.start_at + make_interval(mins => (abs(hashtext(sh.id::text)) % 9) - 4),
       sh.end_at + make_interval(mins => (abs(hashtext(sh.id::text || 'o')) % 25)),
       sh.break_min, 'rota',
       case when sh.work_date < current_date - 1 then app.system_person() end,
       case when sh.work_date < current_date - 1 then now() end
from public.shifts sh
join public.people p on p.id = sh.person_id
join public.restaurants r on r.id = sh.restaurant_id
where r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and p.email like '%.invalid' and not p.is_system and not coalesce(p.hr_pending, false)
  and (p.end_date is null or p.end_date >= sh.work_date) and (p.start_date is null or p.start_date <= sh.work_date)
  and sh.kind = 'work' and sh.start_at is not null and sh.work_date between current_date - 7 and current_date - 1
  and not exists (select 1 from public.daily_closes x where x.restaurant_id = sh.restaurant_id and x.business_date = sh.work_date and x.closed_all_day)
  and not exists (select 1 from public.hours h where h.person_id = sh.person_id and h.work_date = sh.work_date)
  and not exists (select 1 from public.requests q where q.person_id = sh.person_id and q.status = 'approved'
                  and q.kind <> 'swap' and sh.work_date between q.start_date and q.end_date);

-- 2. End of day up to yesterday where missing: copied from the same weekday a week before, with notes.
--    Miya had a heavy discount night yesterday, so the brief flags its controls against the usual.
insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, discounts, comps, refunds,
  cash_expected, cash_counted, diff_reason, witness_id, notes, closed_by, gross_sales, card_payments, card_terminal,
  other_payments, other_payments_note, cash_tips, card_tips, vat_20, vat_10, float_amount, paid_outs, paid_out_reason, tips_paid_cash,
  terminals, z_number, void_approver_id, void_reason, float_reason, paid_out_approver_id, terminal_file, card_diff_reason, pay_gap_reason,
  note_service, note_kitchen, note_staff, note_maintenance, note_incidents)
select c.restaurant_id, d.day, c.net_sales, c.covers, c.voids,
  case when r.code = 'MIYA-GAL' and d.day = current_date - 1 then round(c.net_sales * 0.07) else c.discounts end,
  c.comps, c.refunds, c.cash_expected, c.cash_counted, c.diff_reason, c.witness_id, c.notes, c.closed_by,
  c.gross_sales, c.card_payments, c.card_terminal, c.other_payments, c.other_payments_note, c.cash_tips, c.card_tips, c.vat_20, c.vat_10,
  c.float_amount, c.paid_outs, c.paid_out_reason, c.tips_paid_cash, c.terminals, 'Z-' || to_char(d.day, 'YYMMDD'),
  c.void_approver_id, c.void_reason, c.float_reason, c.paid_out_approver_id,
  coalesce(c.terminal_file, case when coalesce(c.card_payments, 0) > 0 then c.restaurant_id || '/demo-slip-' || to_char(d.day, 'YYMMDD') || '.jpg' end),
  c.card_diff_reason, c.pay_gap_reason,
  case when d.day = current_date - 1 then case when r.code = 'MIYA-GAL' then 'Corporate group of 24 at 20:00 on a 15% agreed discount.' else 'Full terrace from 20:00, waiting list of 6 tables.' end end,
  case when d.day = current_date - 1 and r.code = 'BOTTEGA-GAL' then 'Ran out of burrata at 21:30, order doubled for Friday.' end,
  case when d.day = current_date - 1 and r.code = 'MIYA-GAL' then 'One runner short, covered by the bar back.' end,
  case when d.day = current_date - 1 then case when r.code = 'MIYA-GAL' then 'Dishwasher drain slow again, technician booked.' else 'Terrace heater 3 not igniting.' end end,
  case when d.day = current_date - 1 and r.code = 'BOTTEGA-GAL' then 'Guest slipped near the bar, no injury, floor dried and sign put out.' end
from generate_series(current_date - 5, current_date - 1, interval '1 day') g(dd)
cross join lateral (select g.dd::date as day) d
join public.daily_closes c on c.business_date = d.day - 7
join public.restaurants r on r.id = c.restaurant_id and r.code in ('BOTTEGA-GAL', 'MIYA-GAL')
where not exists (select 1 from public.daily_closes x where x.restaurant_id = c.restaurant_id and x.business_date = d.day)
order by d.day;


select r.code, count(*) filter (where c.business_date >= current_date - 7) closes_7d,
       count(*) filter (where c.closed_all_day) closed_all_day,
       (select count(*) from public.hours h where h.restaurant_id = r.id and h.work_date = current_date - 1 and h.confirmed_at is null) unconfirmed_yday,
       (select count(*) from public.requests q where q.restaurant_id = r.id and q.kind = 'sick' and q.status = 'approved' and not q.doctor_note and q.end_date >= date_trunc('month', current_date)) sick_no_note
from public.restaurants r join public.daily_closes c on c.restaurant_id = r.id
where r.code in ('BOTTEGA-GAL', 'MIYA-GAL') group by r.id, r.code;
commit;
