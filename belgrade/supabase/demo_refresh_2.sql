-- DEMO DATA ONLY (17 Dec 2026). Brings the test data up to what the app does now: worked hours and End of day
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
from generate_series(current_date - 3, current_date - 1, interval '1 day') g(dd)
cross join lateral (select g.dd::date as day) d
join public.daily_closes c on c.business_date = d.day - 7
join public.restaurants r on r.id = c.restaurant_id and r.code in ('BOTTEGA-GAL', 'MIYA-GAL')
where not exists (select 1 from public.daily_closes x where x.restaurant_id = c.restaurant_id and x.business_date = d.day)
order by d.day;

-- 3. One finished audit per checklist and restaurant, 5 days ago: mostly Yes, a few Partly and one No on items
--    that are not critical. Scored the way the app scores; every Partly and No becomes a fix on Today.
create temp table t_aud on commit drop as
select t.id as template_id, t.version, t.fields, r.id as restaurant_id,
       (select ra.person_id from public.role_assignments ra join public.people p on p.id = ra.person_id
        where ra.restaurant_id = r.id and ra.role in ('gm', 'manager') and p.email like '%.invalid' order by ra.role, p.start_date limit 1) as filler,
       gen_random_uuid() as eid
from public.form_templates t
join public.restaurants r on r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and (t.restaurant_id is null or t.restaurant_id = r.id)
where t.kind = 'audit' and t.active
  and not exists (select 1 from public.form_entries e where e.template_id = t.id and e.restaurant_id = r.id and e.kind = 'audit' and e.status = 'done');

create temp table t_ans on commit drop as
select a.eid, f ->> 'id' as item_id, f ->> 'section' as sec, f ->> 'label' as label, ord,
       (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit,
       case when coalesce((f ->> 'critical')::boolean, false) then 'yes'
            when ord = case when a.restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL') then 11 else 9 end then 'no'
            when ord in (4, 17) then 'partly' else 'yes' end as ans
from t_aud a cross join lateral jsonb_array_elements(a.fields) with ordinality x(f, ord)
where f ->> 'type' = 'check';

insert into public.form_entries (id, template_id, template_version, fields, restaurant_id, stage, due_on, kind, status,
  answers, sections, score, filled_by, filled_at, started_by)
select a.eid, a.template_id, a.version, a.fields, a.restaurant_id,
       to_char((current_date - 5) + time '10:30', 'YYYY-MM-DD HH24:MI:SS'), current_date - 5, 'audit', 'done',
       (select jsonb_object_agg(item_id, ans) from t_ans x where x.eid = a.eid),
       s.secs, s.sc, a.filler, (current_date - 5) + time '11:40', a.filler
from t_aud a
cross join lateral (
  select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o) as secs,
         round(100 * sum(earned) / nullif(sum(mx), 0), 1) as sc
  from (select sec, min(ord) o, sum(pts) mx,
               case when bool_or(crit and ans in ('no', 'partly')) then 0
                    else sum(case ans when 'yes' then pts when 'partly' then pts / 2 else 0 end) end earned
        from t_ans x where x.eid = a.eid group by sec) z) s
where a.filler is not null;

insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note)
select x.eid, a.restaurant_id, x.item_id, x.sec, x.label, x.ans,
       case x.ans when 'no' then 'Not done on the day, GM to follow up.' else 'Only partly in order.' end
from t_ans x join t_aud a on a.eid = x.eid
where x.ans in ('partly', 'no') and a.filler is not null
  and exists (select 1 from public.form_entries e where e.id = x.eid);

-- 4. A closed anonymous staff survey per restaurant, answered by about 60% of the test team.
create temp table t_sv on commit drop as
select r.id as restaurant_id, gen_random_uuid() as sid
from public.restaurants r
where r.code in ('BOTTEGA-GAL', 'MIYA-GAL')
  and not exists (select 1 from public.surveys s where s.restaurant_id = r.id and s.title = 'Team mood, December (test)');

insert into public.surveys (id, title, restaurant_id, closes_on, created_at, closed_at, invited)
select v.sid, 'Team mood, December (test)', v.restaurant_id, current_date - 1, now() - interval '8 days', now() - interval '1 day',
       (select count(*) from public.people p where p.restaurant_id = v.restaurant_id and p.email like '%.invalid' and not p.is_system
          and (p.end_date is null or p.end_date >= current_date))
from t_sv v;

create temp table t_resp on commit drop as
select v.sid, p.id as person_id, p.restaurant_id, p.department_id, abs(hashtext(p.id::text)) as h
from t_sv v join public.people p on p.restaurant_id = v.restaurant_id
where p.email like '%.invalid' and not p.is_system and (p.end_date is null or p.end_date >= current_date)
  and abs(hashtext(p.id::text || 'sv')) % 10 < 6;

insert into public.survey_done (survey_id, person_id) select sid, person_id from t_resp;
insert into public.survey_answers (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment)
select sid, restaurant_id, department_id,
       3 + h % 3, 3 + (h / 3) % 3, 2 + (h / 9) % 3, 2 + (h / 27) % 4, 3 + (h / 81) % 3,
       case h % 9 when 0 then 'More notice when the rota changes, please.' when 4 then 'Great team, but Saturdays are too long.'
                  when 7 then 'Would like more wine training.' end
from t_resp order by md5(person_id::text);

-- 4b. Part-time contracts carry their weekly hours (20), as the app now needs for pay above contract and extra hours.
update public.people p set week_hours = 20
from public.restaurants r
where r.id = p.restaurant_id and r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and p.email like '%.invalid'
  and p.contract_type = 'part_time' and p.employment_type = 'employee' and p.week_hours is null;

-- 4c. Every test employee gets a payroll number (šifra) from the payroll provider: 4 digits, per employer.
update public.people p set payroll_no = lpad((1000 + x.n)::text, 4, '0')
from (select p2.id, row_number() over (partition by p2.restaurant_id order by p2.start_date, p2.id) as n
      from public.people p2 join public.restaurants r on r.id = p2.restaurant_id
      where r.code in ('BOTTEGA-GAL', 'MIYA-GAL') and p2.email like '%.invalid' and not p2.is_system and p2.employment_type = 'employee') x
where x.id = p.id and p.payroll_no is null;

-- 5. An extra-hours question for one part-timer at Bottega for next week, waiting for their answer.
insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
select p.id, p.restaurant_id, date_trunc('week', current_date)::date + 7, 4,
       (select ra.person_id from public.role_assignments ra where ra.restaurant_id = p.restaurant_id and ra.role = 'gm' limit 1)
from public.people p join public.restaurants r on r.id = p.restaurant_id and r.code = 'BOTTEGA-GAL'
where p.email like '%.invalid' and p.week_hours is not null and p.week_hours < 40 and not p.is_system
  and (p.end_date is null or p.end_date >= current_date + 14)
  and not exists (select 1 from public.extra_hours x where x.restaurant_id = p.restaurant_id)
order by p.start_date, p.id limit 1;

select (select max(work_date) from public.hours h join public.restaurants r on r.id = h.restaurant_id where r.code = 'BOTTEGA-GAL') bottega_hours,
       (select max(business_date) from public.daily_closes c join public.restaurants r on r.id = c.restaurant_id where r.code = 'MIYA-GAL') miya_close,
       (select count(*) from public.form_entries where kind = 'audit' and status = 'done') audits,
       (select count(*) from public.audit_fixes where status = 'open') fixes,
       (select count(*) from public.survey_answers) survey_answers,
       (select count(*) from public.extra_hours) extra_hours;
commit;
