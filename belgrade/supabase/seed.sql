-- Belgrade group back office: starting data.
-- Rule pack values are from a 2026 summary of the Serbian Labour Law and must be checked by a
-- Serbian employment lawyer or the payroll provider before go-live. Change values here, not in code.

insert into public.rule_packs (code, name, rules) values
('RS', 'Serbia, Labour Law', jsonb_build_object(
  'week_hours',              40,     -- full-time week
  'overtime_max_week_hours', 8,      -- overtime allowed per week
  'max_day_hours',           12,     -- total per day, overtime included
  'overtime_premium_pct',    26,     -- at least 26% of base
  'night_start',             '22:00',
  'night_end',               '06:00',
  'night_premium_pct',       26,     -- at least 26% of base
  'holiday_premium_pct',     110,    -- at least 110% of base on a public holiday
  'seniority_pct_per_year',  0.4,    -- minuli rad, per full year of service
  'annual_leave_min_days',   20,
  'rota_notice_days',        5,      -- rota published at least 5 days ahead
  'day_off_notice_hours',    72,     -- LULU setting: day-off request at least 72 h ahead
  'leave_notice_days',       14      -- LULU setting: annual leave request at least 14 days ahead
))
on conflict (code) do update set rules = excluded.rules, name = excluded.name;

insert into public.group_settings (id, group_name, rules_on, rule_pack)
values (true, 'Belgrade group', true, 'RS')
on conflict (id) do nothing;

-- Serbian public holidays (non-working days), 2027.
-- Orthodox Easter 2027 is Sunday 2 May; Labour Day falls on the same weekend.
-- The extra day off when a holiday falls on a Sunday (4 May) must be confirmed against the official calendar.
insert into public.public_holidays (country, day, name) values
('RS', '2027-01-01', 'New Year'),
('RS', '2027-01-02', 'New Year'),
('RS', '2027-01-07', 'Orthodox Christmas'),
('RS', '2027-02-15', 'Statehood Day'),
('RS', '2027-02-16', 'Statehood Day'),
('RS', '2027-04-30', 'Orthodox Good Friday'),
('RS', '2027-05-01', 'Labour Day / Holy Saturday'),
('RS', '2027-05-02', 'Labour Day / Orthodox Easter'),
('RS', '2027-05-03', 'Orthodox Easter Monday'),
('RS', '2027-05-04', 'Labour Day moved from Sunday (to confirm)'),
('RS', '2027-11-11', 'Armistice Day')
on conflict do nothing;

-- Pilot restaurant. POS type is not known yet.
insert into public.restaurants (code, name, pos_type, slug, location, theme)
values ('BOTTEGA-GAL', 'Bottega, Galerija', null, 'bottega', 'Galerija · Belgrade',
        '{"logo":"/logos/bottega.png","header":"#0b0b0b","text":"#ffffff","accent":"#0b0b0b","tone":"dark"}')
on conflict (code) do nothing;

-- Starting departments; the manager can rename, add and remove them in the app.
insert into public.departments (restaurant_id, name, section, sort_order)
select r.id, d.name, d.section, d.sort_order
from public.restaurants r,
     (values ('Floor', 'FOH', 1), ('Bar', 'FOH', 2), ('Kitchen', 'BOH', 3), ('Stewarding', 'BOH', 4))
       as d(name, section, sort_order)
where r.code = 'BOTTEGA-GAL'
on conflict do nothing;

-- Two sample procedures for local testing of the SOP library (migration 182). Drafts: staff see nothing until someone
-- publishes them. They are not starting data for the live site.
insert into public.sops (id, title, title_sr, dept, restaurant_ids, steps)
select 'a0000000-0000-4000-8000-000000000001', 'Sample: washing hands', 'Primer: pranje ruku', 'all', null,
  '[{"en": "Wet your hands and use soap.", "sr": "Pokvasi ruke i uzmi sapun.", "critical": false},
    {"en": "Scrub for 20 seconds, also between the fingers.", "sr": "Trljaj 20 sekundi, i između prstiju.", "critical": true},
    {"en": "Dry with a paper towel.", "sr": "Obriši papirnim ubrusom.", "critical": false}]'::jsonb
on conflict (id) do nothing;
insert into public.sops (id, title, title_sr, dept, restaurant_ids, steps)
select 'a0000000-0000-4000-8000-000000000002', 'Sample: closing the kitchen', 'Primer: zatvaranje kuhinje', 'kitchen', array[r.id],
  '[{"en": "Turn off the gas at the main valve.", "sr": "Zatvori gas na glavnom ventilu.", "critical": true},
    {"en": "Label and date everything in the fridge.", "sr": "Označi i upiši datum na sve u frižideru.", "critical": false}]'::jsonb
  from public.restaurants r where r.code = 'BOTTEGA-GAL'
on conflict (id) do nothing;
