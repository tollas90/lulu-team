-- TEST DATA for Bottega, Galerija: 50 made-up employees with rotas, hours, requests,
-- pay rates, pay changes, Close the day records and mother board rows.
-- Every test person has an email ending in @test.bottega.invalid, so nobody real can sign in as them
-- and test_data_remove.sql can take it all out again before the pilot.
-- Safe to run more than once: it removes the previous test data first.
-- Run in the Supabase SQL Editor (as the database owner). Dates are relative to the day it is run.

begin;

-- 1. remove an earlier run ------------------------------------------------------------------------
delete from public.daily_summary where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL');
delete from public.daily_closes  where closed_by in (select id from public.people where email like '%@test.bottega.invalid');
update public.rota_weeks set published_by = null where published_by in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.rota_weeks where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL');
delete from public.pay_changes where requested_by in (select id from public.people where email like '%@test.bottega.invalid')
                                 or person_id   in (select id from public.people where email like '%@test.bottega.invalid');
update public.requests set decided_by = null where decided_by in (select id from public.people where email like '%@test.bottega.invalid');
update public.hours set confirmed_by = null, week_approved_by = null
  where confirmed_by in (select id from public.people where email like '%@test.bottega.invalid')
     or week_approved_by in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.people where email like '%@test.bottega.invalid';

-- 2. people -----------------------------------------------------------------------------------------
-- (name, department, job, role, hourly RSD, monthly RSD, years of service, casual)
create temp table tp (n int, full_name text, dept text, job text, role text, hourly numeric, monthly numeric, yrs numeric, casual boolean) on commit drop;
insert into tp values
 ( 1,'Stefan Nikolić','Floor','Restaurant manager','gm',null,260000,6,false),
 ( 2,'Milica Jovanović','Floor','Assistant manager','manager',null,180000,4,false),
 ( 3,'Lazar Petrović','Floor','Floor supervisor','manager',null,150000,3,false),
 ( 4,'Ana Marković','Floor','Head waiter','staff',720,null,5,false),
 ( 5,'Jovana Đorđević','Floor','Waiter','staff',620,null,2,false),
 ( 6,'Nemanja Stojanović','Floor','Waiter','staff',620,null,3,false),
 ( 7,'Teodora Ilić','Floor','Waiter','staff',600,null,1,false),
 ( 8,'Luka Pavlović','Floor','Waiter','staff',600,null,1,false),
 ( 9,'Katarina Milošević','Floor','Waiter','staff',600,null,0.5,false),
 (10,'Vuk Popović','Floor','Waiter','staff',580,null,0.3,true),
 (11,'Sara Kovačević','Floor','Hostess','staff',560,null,2,false),
 (12,'Dunja Todorović','Floor','Hostess','staff',560,null,1,false),
 (13,'Filip Ristić','Floor','Runner','staff',520,null,1,false),
 (14,'Marija Stanković','Floor','Runner','staff',520,null,0.4,true),
 (15,'Aleksa Lukić','Floor','Runner','staff',520,null,0.2,true),
 (16,'Nina Simić','Floor','Sommelier','staff',780,null,4,false),
 (17,'Ivana Kostić','Floor','Waiter','staff',600,null,2,false),
 (18,'Uroš Tomić','Floor','Waiter','staff',600,null,1.5,false),
 (19,'Marko Obradović','Bar','Head bartender','staff',760,null,5,false),
 (20,'Jelena Vasić','Bar','Bartender','staff',650,null,3,false),
 (21,'Petar Mitrović','Bar','Bartender','staff',650,null,2,false),
 (22,'Andrea Živković','Bar','Bartender','staff',630,null,1,false),
 (23,'Đorđe Savić','Bar','Barista','staff',580,null,1,false),
 (24,'Tamara Radović','Bar','Barista','staff',580,null,0.5,false),
 (25,'Nikola Gajić','Bar','Bar back','staff',520,null,0.3,true),
 (26,'Mina Bogdanović','Bar','Bar back','staff',520,null,0.2,true),
 (27,'Dragan Milić','Kitchen','Head chef','manager',null,280000,7,false),
 (28,'Bojan Ivanović','Kitchen','Sous chef','staff',900,null,4,false),
 (29,'Milan Đukić','Kitchen','Sous chef','staff',880,null,3,false),
 (30,'Aleksandar Pešić','Kitchen','Chef de partie','staff',760,null,3,false),
 (31,'Jovan Krstić','Kitchen','Chef de partie','staff',760,null,2,false),
 (32,'Ivan Marjanović','Kitchen','Chef de partie','staff',740,null,2,false),
 (33,'Danilo Antić','Kitchen','Pizza chef','staff',740,null,4,false),
 (34,'Miloš Zdravković','Kitchen','Pizza chef','staff',720,null,1,false),
 (35,'Vladimir Lazić','Kitchen','Pastry chef','staff',760,null,3,false),
 (36,'Anđela Filipović','Kitchen','Commis chef','staff',600,null,1,false),
 (37,'Strahinja Jović','Kitchen','Commis chef','staff',600,null,1,false),
 (38,'Kristina Nedeljković','Kitchen','Commis chef','staff',580,null,0.5,false),
 (39,'Mihajlo Ćirić','Kitchen','Commis chef','staff',580,null,0.4,false),
 (40,'Ognjen Vuković','Kitchen','Pasta chef','staff',720,null,2,false),
 (41,'Tijana Mladenović','Kitchen','Prep cook','staff',560,null,1,false),
 (42,'Dejan Stevanović','Kitchen','Prep cook','staff',560,null,2,false),
 (43,'Goran Matić','Kitchen','Prep cook','staff',540,null,0.3,true),
 (44,'Zoran Jakovljević','Kitchen','Grill chef','staff',740,null,3,false),
 (45,'Snežana Blagojević','Stewarding','Head steward','staff',560,null,6,false),
 (46,'Radmila Arsić','Stewarding','Steward','staff',500,null,3,false),
 (47,'Branko Milovanović','Stewarding','Steward','staff',500,null,2,false),
 (48,'Vesna Ranković','Stewarding','Steward','staff',500,null,1,false),
 (49,'Slobodan Đurić','Stewarding','Steward','staff',490,null,0.5,true),
 (50,'Ljiljana Vidić','Stewarding','Cleaner','staff',490,null,4,false);

create temp table tpp on commit drop as
select tp.*, gen_random_uuid() as id from tp;

insert into public.people (id, restaurant_id, department_id, full_name, email, phone, employment_type, start_date, annual_leave_days)
select t.id, r.id, d.id, t.full_name,
       lower(translate(split_part(t.full_name, ' ', 1) || '.' || split_part(t.full_name, ' ', 2),
                       'čćđšžČĆĐŠŽ', 'ccdszCCDSZ')) || '@test.bottega.invalid',
       '+381 6' || (t.n % 5) || ' ' || lpad(((t.n * 7919) % 1000000)::text, 6, '0'),
       case when t.casual then 'casual' else 'employee' end,
       (current_date - (t.yrs * 365)::int),
       case when t.role in ('gm', 'manager') then 22 else null end
from tpp t
join public.restaurants r on r.code = 'BOTTEGA-GAL'
join public.departments d on d.restaurant_id = r.id and d.name = t.dept;

insert into public.role_assignments (person_id, role, restaurant_id)
select t.id, 'staff', r.id from tpp t, public.restaurants r where r.code = 'BOTTEGA-GAL'
union all
select t.id, t.role::public.app_role, r.id from tpp t, public.restaurants r where r.code = 'BOTTEGA-GAL' and t.role <> 'staff';

-- Salaried staff get an hourly equivalent too (monthly / 174 h), so labour cost covers everyone.
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, monthly_gross)
select r.id, t.id, date_trunc('year', current_date)::date - 365,
       coalesce(t.hourly, round(t.monthly / 174, 2)), t.monthly
from tpp t, public.restaurants r where r.code = 'BOTTEGA-GAL';

-- 3. rota: 2 weeks back (locked), this week and next (published), the week after (draft) -----------
do $$
declare
  rid uuid := (select id from public.restaurants where code = 'BOTTEGA-GAL');
  gm  uuid := (select id from tpp where n = 1);
  wk0 date := date_trunc('week', current_date)::date;   -- this Monday
  w date; i int; d date; p record; slot int; s time; e time; k text;
begin
  perform setseed(0.42);
  for i in -2..2 loop
    w := wk0 + i * 7;
    insert into public.rota_weeks (restaurant_id, week_start, status, published_at, published_by)
    values (rid, w, case when i < 0 then 'locked' when i < 2 then 'published' else 'draft' end,
            case when i < 2 then (w - 6)::timestamptz + interval '14 hours' end, case when i < 2 then gm end);
    for p in select t.*, pe.department_id from tpp t join public.people pe on pe.id = t.id loop
      for slot in 0..6 loop
        d := w + slot;
        -- two days off a week, rotating by person; casuals work three or four days
        if (slot = (p.n % 7)) or (slot = ((p.n + 3) % 7)) or (p.casual and slot = ((p.n + 5) % 7)) then
          insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind)
          values (rid, p.id, p.department_id, d, 'off');
          continue;
        end if;
        -- a little leave and sickness
        if random() < 0.02 then
          k := case when random() < 0.6 then 'annual_leave' else 'sick' end;
          insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind)
          values (rid, p.id, p.department_id, d, k);
          continue;
        end if;
        if p.dept = 'Kitchen' then
          if (p.n + slot) % 2 = 0 then s := '09:00'; e := '17:30'; else s := '15:00'; e := '23:30'; end if;
        elsif p.dept = 'Stewarding' then
          if (p.n + slot) % 2 = 0 then s := '11:00'; e := '19:30'; else s := '17:00'; e := '01:30'; end if;
        elsif p.dept = 'Bar' then
          if (p.n + slot) % 2 = 0 then s := '10:00'; e := '18:30'; else s := '16:30'; e := '01:00'; end if;
        else
          if p.role in ('gm', 'manager') then s := '11:00'; e := '20:00';
          elsif (p.n + slot) % 2 = 0 then s := '10:30'; e := '18:30'; else s := '16:00'; e := '00:30'; end if;
        end if;
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
        values (rid, p.id, p.department_id, d, 'work', d + s,
                case when e < s then d + 1 + e else d + e end, 30);
      end loop;
    end loop;
  end loop;

  -- one long double shift on a Saturday so a labour rule warning shows next week
  update public.shifts set start_at = (wk0 + 12) + time '09:00', end_at = (wk0 + 12) + time '23:30'
  where person_id = (select id from tpp where n = 44) and work_date = wk0 + 12 and kind = 'work';
  if not found then
    delete from public.shifts where person_id = (select id from tpp where n = 44) and work_date = wk0 + 12;
    insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
    select rid, id, department_id, wk0 + 12, 'work', (wk0 + 12) + time '09:00', (wk0 + 12) + time '23:30', 30
    from public.people where id = (select id from tpp where n = 44);
  end if;

  -- 4. hours actually worked: the rota up to yesterday, a few changed, all confirmed by the GM ---------
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
  select sh.restaurant_id, sh.person_id, sh.work_date, sh.start_at,
         sh.end_at + case when x.late then interval '30 minutes' else interval '0' end,
         sh.break_min, case when x.late then 'changed' else 'rota' end,
         case when sh.person_id = gm then (select id from tpp where n = 2) else gm end,
         sh.work_date + 1 + time '10:00'
  from public.shifts sh
  cross join lateral (select (random() + 0 * extract(day from sh.work_date)) < 0.15 as late) x
  where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date < current_date and sh.work_date >= wk0 - 14;

  -- 5. Close the day for the last 14 nights ----------------------------------------------------------
  for i in 1..14 loop
    d := current_date - i;
    insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, voids, discounts, comps, refunds,
                                     cash_expected, cash_counted, diff_reason, witness_id, notes, closed_by, closed_at)
    select rid, d, x.sales, x.covers, round(x.sales * 0.006), round(x.sales * 0.02), round(x.sales * 0.008), 0,
           round(x.sales * 0.18),
           round(x.sales * 0.18) + case when i = 3 then -1200 when i = 9 then 500 else 0 end,
           case when i = 3 then 'Change given wrong on table 14, checked with the waiter'
                when i = 9 then 'Tip left in the cash drawer' end,
           case when i in (3, 9) then (select id from tpp where n = 4) end,
           case when extract(isodow from d) in (5, 6) then 'Full house, waiting list from 20:00' end,
           case when i % 2 = 0 then (select id from tpp where n = 2) else (select id from tpp where n = 3) end,
           d + 1 + time '00:45'
    from (select round((case when extract(isodow from d) in (5, 6) then 1150000 when extract(isodow from d) = 7 then 900000
                             else 680000 end) * (0.9 + random() * 0.2)) as sales) s0,
         lateral (select s0.sales, round(s0.sales / (2600 + random() * 500))::int as covers) x;
  end loop;
end $$;

-- 6. requests: some waiting, some decided ------------------------------------------------------------
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, status, decided_by, decided_at, decline_reason)
select r.id, (select id from tpp where n = x.n), x.kind,
       current_date + x.s, current_date + x.e, x.note, x.status,
       case when x.status in ('approved', 'declined') then (select id from tpp where n = 1) end,
       case when x.status in ('approved', 'declined') then now() - interval '2 days' end,
       x.reason
from public.restaurants r,
     (values ( 5, 'annual_leave', 21, 25, 'Family trip to Montenegro', 'pending', null),
             ( 9, 'day_off',       9,  9, 'Exam at the university',    'pending', null),
             (20, 'day_off',      11, 11, null,                        'pending', null),
             (31, 'annual_leave', 30, 36, 'Wedding in Niš',            'pending', null),
             (36, 'day_off',       8,  8, 'Doctor appointment',        'pending', null),
             (47, 'day_off',      12, 12, null,                        'pending', null),
             (16, 'annual_leave', 40, 47, 'Wine fair in Verona',       'pending', null),
             ( 6, 'annual_leave',  2,  4, null,                        'approved', null),
             (28, 'day_off',       5,  5, 'Moving flat',               'approved', null),
             (13, 'day_off',       6,  6, null,                        'declined', 'New Year private event, everyone on'),
             (22, 'annual_leave', 15, 19, null,                        'declined', 'Two bartenders already on leave that week'),
             (41, 'day_off',      -3, -3, null,                        'approved', null)) as x(n, kind, s, e, note, status, reason)
where r.code = 'BOTTEGA-GAL';

-- 7. pay changes: two waiting for the GM, one approved -------------------------------------------------
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, note, status, requested_by, decided_by, decided_at)
select r.id, (select id from tpp where n = x.n), x.kind, x.amount, current_date + x.d, x.note, x.status,
       (select id from tpp where n = 2), case when x.status = 'approved' then (select id from tpp where n = 1) end,
       case when x.status = 'approved' then now() - interval '1 day' end
from public.restaurants r,
     (values (36, 'advance', 15000, 3, 'Advance on December pay', 'pending'),
             (21, 'bonus',   10000, 10, 'Best upselling in November', 'pending'),
             (30, 'rate_change', 800, 1, 'Promotion: new hourly rate', 'approved')) as x(n, kind, amount, d, note, status)
where r.code = 'BOTTEGA-GAL';

-- 8. mother board rows for the last 14 days -------------------------------------------------------------
select app.build_daily_summary(current_date - g) from generate_series(1, 14) g;

commit;

-- Quick check
select (select count(*) from public.people where email like '%@test.bottega.invalid') as test_people,
       (select count(*) from public.shifts s join public.people p on p.id = s.person_id where p.email like '%@test.bottega.invalid') as shifts,
       (select count(*) from public.hours h join public.people p on p.id = h.person_id where p.email like '%@test.bottega.invalid') as hours_rows,
       (select count(*) from public.requests where status = 'pending') as pending_requests,
       (select count(*) from public.daily_closes) as closes,
       (select count(*) from public.daily_summary) as summary_rows;
