-- DEMO DATA ONLY (22 Dec 2026, refresh 4). Adds data for packages T and V so they are easy to try:
-- clock-ins for yesterday at Bottega (clocked vs paid times), one open "fix my hours" request, one open repair at Miya
-- and one closed incident at Bottega. Adds rows only; deletes nothing. Test people only (email ending .invalid).
begin;

-- 1. Clock-ins yesterday at Bottega for up to 6 test people who have hours then and no clock-in yet.
insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m, out_at, out_distance_m, out_accuracy_m, hours_id)
select h.restaurant_id, h.person_id, h.work_date,
       h.start_at + make_interval(mins => 2 + abs(hashtext(h.id::text)) % 6), 18, 12,
       h.end_at + make_interval(mins => 1 + abs(hashtext(h.id::text || 'o')) % 9), 22, 15, h.id
from public.hours h
join public.people p on p.id = h.person_id and p.email like '%.invalid'
join public.restaurants r on r.id = h.restaurant_id and r.code = 'BOTTEGA-GAL'
where h.work_date = current_date - 1 and not coalesce(h.no_show, false) and h.start_at is not null and h.end_at is not null
  and not exists (select 1 from public.clock_entries c where c.person_id = h.person_id and c.work_date = h.work_date)
order by h.start_at limit 6;

-- 2. One open "fix my hours" request from a Bottega test person, two days ago.
insert into public.hour_fix_requests (restaurant_id, person_id, work_date, hours_id, suggested_start, suggested_end, note)
select h.restaurant_id, h.person_id, h.work_date, h.id, '16:00', '23:30', 'I stayed until 23:30 to help close the terrace.'
from public.hours h
join public.people p on p.id = h.person_id and p.email like '%.invalid'
join public.restaurants r on r.id = h.restaurant_id and r.code = 'BOTTEGA-GAL'
where h.work_date = current_date - 2
  and not exists (select 1 from public.hour_fix_requests f where f.restaurant_id = h.restaurant_id)
order by h.start_at limit 1;

-- 3. One open repair at Miya and one closed incident at Bottega (no injury).
insert into public.ops_issues (restaurant_id, kind, title, detail, injury, status, created_by, created_at)
select r.id, 'maintenance', 'Dishwasher drain slow', 'Water stays in the bottom after each cycle. Technician called.', false, 'open',
       (select p.id from public.people p where p.restaurant_id = r.id and p.email like '%.invalid' order by p.id limit 1), now() - interval '4 days'
from public.restaurants r where r.code = 'MIYA-GAL'
  and not exists (select 1 from public.ops_issues i where i.restaurant_id = r.id);
insert into public.ops_issues (restaurant_id, kind, title, detail, injury, status, created_by, created_at, closed_by, closed_at, closed_note)
select r.id, 'incident', 'Guest slipped near the bar', 'No injury. Floor dried and sign put out.', false, 'done',
       (select p.id from public.people p where p.restaurant_id = r.id and p.email like '%.invalid' order by p.id limit 1), now() - interval '5 days',
       (select ra.person_id from public.role_assignments ra where ra.restaurant_id = r.id and ra.role in ('gm', 'manager') order by ra.role limit 1),
       now() - interval '5 days' + interval '2 hours', 'Talked to the team about the mop routine.'
from public.restaurants r where r.code = 'BOTTEGA-GAL'
  and not exists (select 1 from public.ops_issues i where i.restaurant_id = r.id);

select (select count(*) from public.clock_entries where work_date = current_date - 1) clock_yday,
       (select count(*) from public.hour_fix_requests where status = 'open') fix_open,
       (select count(*) from public.ops_issues) issues;
commit;
