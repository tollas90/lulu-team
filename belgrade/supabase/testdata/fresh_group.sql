-- FRESH TEST DATA: a well-run group, from 1 November to today (Bottega and Miya, Galerija).
-- =============================================================================================================================
-- Run order on a database: migration 20261216000197_test_data_roll.sql first (it holds the generators this script calls),
-- then this file in the Supabase SQL Editor (one transaction; about a minute). Safe to run again: it starts from scratch.
-- Dates are relative to the day it runs (Europe/Belgrade).
--
-- WHAT IT KEEPS: restaurants, companies, departments, positions, group settings, law switches, rule packs, holidays, form,
--   audit and checklist templates, academy content, recognition settings and badges, rewards, task templates, the real people
--   (owners, group HR, "Automatic check") and their roles, every sign-in (auth.users) and the person it links to: the demo PIN
--   logins (and anyone with a PIN) keep their person, PIN and sign-in (they get a place in the new team, staff level). audit_log history is not touched.
-- WHAT IT REMOVES: every test person not linked to a sign-in, and all operational data of the restaurants and of test people:
--   rota, shifts, hours, clock-ins, End of day and sign-offs, requests and leave letters, notifications, tasks, audits and
--   checklists, deliveries, issues, surveys, recognition (XP, points, badges, thanks), payroll closes and snapshots, pay rates
--   and pay changes, checks, budgets and forecasts. A copy of every table it empties or changes is kept first in schema
--   archive_20261223 (made once: a second run keeps the first copy).
-- WHAT IT LOADS: about 45 people per restaurant with every HR paper in order, and from 1 November: rotas published on time,
--   clock-ins matching the rota, hours confirmed by the right person, every day closed and signed off, checklists, deliveries,
--   audits with high scores, training, recognition, a closed staff survey, leave with Rešenje letters, a sick spell, a swap,
--   a covered no-show, a borrowed bartender, extra hours. November is closed for payroll; December is up to date.
--   Today: morning clock-ins, a leave request to decide, one hours row to check, no delivery logged yet.
-- WHAT KEEPS IT CURRENT: the daily roll (migration 197, pg_cron 'belgrade-test-data-roll' at 03:30 UTC, and
--   'belgrade-test-data-clock' during the day). It stops by itself once any real data exists.
-- BEFORE REAL DATA: turn the roll off, then remove the test people with test_data_remove.sql:
--     update public.group_settings set test_data_roll = false;
-- The load is written to audit_log like any other change (the change log is never switched off).
-- =============================================================================================================================
begin;
set local statement_timeout = 0;
set local lock_timeout = '20s';

-- 0. safety: never on real data, and the generators of migration 197 must be there ------------------------------------------
do $$ begin
  if to_regprocedure('app.td_week(uuid,date,text,date)') is null then
    raise exception 'Run migration 20261216000197_test_data_roll.sql first';
  end if;
  if app.td_real_data() then
    raise exception 'A restaurant has real data (End of day, hours or shifts of someone without a .invalid email). Test data is not loaded here.';
  end if;
  if app.td_hr() is null then raise exception 'No group HR or owner with a sign-in: needed to close payroll'; end if;
end $$;

create temp table td_r on commit drop as
  select id, code, company_id from public.restaurants where kind = 'restaurant' and code in ('BOTTEGA-GAL', 'MIYA-GAL');
create temp table td_test on commit drop as select id from public.people where email like '%.invalid' and not is_system;
create temp table td_keep on commit drop as select id from td_test t where exists (select 1 from public.people p where p.id = t.id and p.user_id is not null)
  or exists (select 1 from public.staff_pins s where s.person_id = t.id);  -- a PIN not used yet has no sign-in to link to

-- 1. archive (once) ------------------------------------------------------------------------------------------------------------
create schema if not exists archive_20261223;
revoke all on schema archive_20261223 from public, anon, authenticated;
do $$ declare t record; has boolean; begin
  for t in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind = 'r' and c.relname <> 'audit_log' loop
    if to_regclass('archive_20261223.' || quote_ident(t.relname)) is null then
      execute format('select exists (select 1 from public.%I)', t.relname) into has;
      continue when not has;
      execute format('create table archive_20261223.%I as select * from public.%I', t.relname, t.relname);
    end if;
  end loop;
end $$;

select set_config('app.recog_quiet', '1', true);

-- 2. remove what is not needed ---------------------------------------------------------------------------------------------------
-- every operational row of the two restaurants and of test people (templates, settings and content are kept)
do $$
declare t record; pass int := 0; left_ int; done_ text[] := '{}'; keep text[] := array['restaurants', 'companies', 'departments', 'positions',
  'group_settings', 'rule_packs', 'rule_pack_versions', 'law_switches', 'law_switch_history', 'public_holidays', 'religious_holidays',
  'form_templates', 'sops', 'sop_versions', 'sop_drafts', 'checks', 'paths', 'skills', 'skill_needs', 'career_steps', 'recog_badges',
  'recog_settings', 'recog_budgets', 'recog_budget_months', 'rewards', 'task_templates', 'access_presets', 'push_config', 'staff_pins',
  'people', 'person_homes', 'audit_log', 'rota_groups', 'rota_group_members', 'audit_auditors'];
begin
  loop
    pass := pass + 1; left_ := 0;
    for t in select c.relname,
                    exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'restaurant_id' and not a.attisdropped) as has_r,
                    exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'person_id' and not a.attisdropped) as has_p
               from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname = 'public' and c.relkind = 'r' and not (c.relname = any (keep)) and not (c.relname = any (done_)) loop
      continue when not (t.has_r or t.has_p);
      begin
        if t.relname = 'role_assignments' then
          delete from public.role_assignments where person_id in (select id from td_test);
        elsif t.has_r and t.has_p then
          execute format('delete from public.%I where restaurant_id in (select id from td_r) or person_id in (select id from td_test)', t.relname);
        elsif t.has_r then
          execute format('delete from public.%I where restaurant_id in (select id from td_r)', t.relname);
        else
          execute format('delete from public.%I where person_id in (select id from td_test)', t.relname);
        end if;
        done_ := done_ || t.relname::text;
      exception when foreign_key_violation then left_ := left_ + 1;
      end;
    end loop;
    exit when left_ = 0;
    if pass > 12 then raise exception 'Could not empty the operational tables (links between them)'; end if;
  end loop;
end $$;
delete from public.cup_results;
delete from public.audit_auditors where person_id in (select id from td_test);

-- test people without a sign-in, and whatever still points at them (generic: new tables are covered)
create or replace function pg_temp.purge(tbl regclass, col text, ids uuid[], depth int default 0) returns void
language plpgsql as $$
declare fk record; child uuid[];
begin
  if depth > 6 or ids is null or cardinality(ids) = 0 then return; end if;
  for fk in
    select c.conrelid::regclass as rtbl, a.attname as rcol, a.attnotnull as notnull, c.confdeltype as ondel
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    join pg_attribute ra on ra.attrelid = c.confrelid and ra.attnum = c.confkey[1]
    where c.contype = 'f' and c.confrelid = tbl and cardinality(c.conkey) = 1 and ra.attname = 'id'
  loop
    continue when fk.ondel in ('c', 'n', 'd');
    if not fk.notnull then
      begin
        execute format('update %s set %I = null where %I = any ($1)', fk.rtbl, fk.rcol, fk.rcol) using ids;
        continue;
      exception when check_violation or not_null_violation or raise_exception then null;
      end;
    end if;
    if exists (select 1 from pg_attribute where attrelid = fk.rtbl and attname = 'id' and not attisdropped) then
      execute format('select array_agg(id) from %s where %I = any ($1)', fk.rtbl, fk.rcol) into child using ids;
      perform pg_temp.purge(fk.rtbl, 'id', child, depth + 1);
    else
      execute format('delete from %s where %I = any ($1)', fk.rtbl, fk.rcol) using ids;
    end if;
  end loop;
  execute format('delete from %s where %I = any ($1)', tbl, col) using ids;
end $$;
select pg_temp.purge('public.people', 'id', (select array_agg(id) from td_test where id not in (select id from td_keep)));

-- head office people (owners, group HR) who were once listed at a restaurant but never worked, clocked in or were paid there:
-- their home is head office from the start, so no restaurant's payroll counts them (the old rows are in the archive)
create temp table td_ho on commit drop as
  select p.id, p.restaurant_id as ho from public.people p join public.restaurants r on r.id = p.restaurant_id
   where r.kind = 'head_office' and p.id not in (select id from td_test)
     and exists (select 1 from public.person_homes h where h.person_id = p.id and h.restaurant_id <> p.restaurant_id)
     and not exists (select 1 from public.pay_rates x where x.person_id = p.id)
     and not exists (select 1 from public.hours x where x.person_id = p.id)
     and not exists (select 1 from public.shifts x where x.person_id = p.id);
delete from public.person_homes h using td_ho t where h.person_id = t.id and h.restaurant_id <> t.ho;
update public.person_homes h set valid_from = date '2000-01-01' from td_ho t
 where h.person_id = t.id and h.valid_from = (select min(x.valid_from) from public.person_homes x where x.person_id = t.id);

-- 3. the team -------------------------------------------------------------------------------------------------------------------
-- a Management department for the GM and the assistant manager
insert into public.departments (restaurant_id, name, section, sort_order)
select id, 'Management', 'FOH', 0 from td_r on conflict (restaurant_id, name) do nothing;
-- Bottega's employer gets placeholder company details, clearly marked TEST (only when they are empty)
update public.companies c set name = 'Bottega Galerija doo (TEST)', pib = '100000017', mb = '20000017', address = 'Bulevar vojvode Bojovića 6, Beograd (TEST)',
       signatory_name = 'Stefan Nikolić (TEST)', signatory_title = 'Direktor', court_city = coalesce(c.court_city, 'Beogradu')
 where c.id = (select company_id from td_r where code = 'BOTTEGA-GAL') and coalesce(c.pib, '') = '';
update public.restaurants set card_terminals = array['Bar', 'Floor', 'Terrace'] where code = 'BOTTEGA-GAL' and coalesce(card_terminals, '{}') = '{}';
update public.restaurants set card_terminals = array['Bar', 'Floor', 'Breakfast'] where code = 'MIYA-GAL' and coalesce(card_terminals, '{}') = '{}';

-- (restaurant, n, name, gender, department, job, role, hourly RSD or monthly gross, years of service, special)
-- special: lead = department lead and shift lead; pt20/pt24/pt30 = part time with those weekly hours; u18 = under 18 with the
-- parent's consent and medical fitness; parent = single parent with a young child, night-work consent recorded; fixed = fixed-term
-- contract; agency = agency worker; permit = foreign worker with a valid work permit; hc45 = health certificate runs out in 45 days
create temp table td_roster (rc text, n int, full_name text, g text, dept text, job text, role text, rate numeric, yrs numeric, flag text, id uuid) on commit drop;
insert into td_roster (rc, n, full_name, g, dept, job, role, rate, yrs, flag) values
 ('BOTTEGA-GAL', 1,'Stefan Nikolić','m','Management','Restaurant manager','gm',260000,6,''),
 ('BOTTEGA-GAL', 2,'Milica Jovanović','f','Management','Assistant manager','manager',185000,4,''),
 ('BOTTEGA-GAL', 3,'Lazar Petrović','m','Floor','Floor supervisor','manager',860,3,''),
 ('BOTTEGA-GAL', 4,'Ana Marković','f','Floor','Head waiter','staff',740,5,'lead'),
 ('BOTTEGA-GAL', 5,'Jovana Đorđević','f','Floor','Waiter','staff',640,2,''),
 ('BOTTEGA-GAL', 6,'Nemanja Stojanović','m','Floor','Waiter','staff',640,3,''),
 ('BOTTEGA-GAL', 7,'Teodora Ilić','f','Floor','Waiter','staff',620,0.45,'fixed'),
 ('BOTTEGA-GAL', 8,'Luka Pavlović','m','Floor','Waiter','staff',620,1,''),
 ('BOTTEGA-GAL', 9,'Katarina Milošević','f','Floor','Waiter','staff',620,1.5,'parent'),
 ('BOTTEGA-GAL',17,'Ivana Kostić','f','Floor','Waiter','staff',620,2,''),
 ('BOTTEGA-GAL',18,'Uroš Tomić','m','Floor','Waiter','staff',620,1.5,''),
 ('BOTTEGA-GAL',11,'Sara Kovačević','f','Floor','Hostess','staff',580,2,''),
 ('BOTTEGA-GAL',12,'Dunja Todorović','f','Floor','Hostess','staff',580,1,'pt30'),
 ('BOTTEGA-GAL',13,'Filip Ristić','m','Floor','Runner','staff',540,1,''),
 ('BOTTEGA-GAL',14,'Marija Stanković','f','Floor','Runner','staff',540,0.8,''),
 ('BOTTEGA-GAL',16,'Nina Simić','f','Floor','Sommelier','staff',800,4,''),
 ('BOTTEGA-GAL',55,'Nađa Perić','f','Floor','Runner','staff',520,0.6,'u18'),
 ('BOTTEGA-GAL',19,'Marko Obradović','m','Bar','Head bartender','staff',780,5,'lead'),
 ('BOTTEGA-GAL',20,'Jelena Vasić','f','Bar','Bartender','staff',670,3,''),
 ('BOTTEGA-GAL',21,'Petar Mitrović','m','Bar','Bartender','staff',670,2,''),
 ('BOTTEGA-GAL',22,'Andrea Živković','f','Bar','Bartender','staff',650,1,''),
 ('BOTTEGA-GAL',23,'Đorđe Savić','m','Bar','Barista','staff',600,1,''),
 ('BOTTEGA-GAL',24,'Tamara Radović','f','Bar','Barista','staff',600,1.2,''),
 ('BOTTEGA-GAL',25,'Nikola Gajić','m','Bar','Bar back','staff',540,0.9,'pt24'),
 ('BOTTEGA-GAL',27,'Dragan Milić','m','Kitchen','Head chef','manager',1150,7,''),
 ('BOTTEGA-GAL',28,'Bojan Ivanović','m','Kitchen','Sous chef','staff',920,4,'lead'),
 ('BOTTEGA-GAL',29,'Milan Đukić','m','Kitchen','Sous chef','staff',900,3,''),
 ('BOTTEGA-GAL',30,'Aleksandar Pešić','m','Kitchen','Chef de partie','staff',780,3,''),
 ('BOTTEGA-GAL',31,'Jovan Krstić','m','Kitchen','Chef de partie','staff',780,2,''),
 ('BOTTEGA-GAL',32,'Ivan Marjanović','m','Kitchen','Chef de partie','staff',760,2,''),
 ('BOTTEGA-GAL',33,'Danilo Antić','m','Kitchen','Pizza chef','staff',760,4,''),
 ('BOTTEGA-GAL',34,'Miloš Zdravković','m','Kitchen','Pizza chef','staff',740,1,''),
 ('BOTTEGA-GAL',35,'Vladimir Lazić','m','Kitchen','Pastry chef','staff',780,3,''),
 ('BOTTEGA-GAL',36,'Anđela Filipović','f','Kitchen','Commis chef','staff',620,1,''),
 ('BOTTEGA-GAL',37,'Strahinja Jović','m','Kitchen','Commis chef','staff',620,1,''),
 ('BOTTEGA-GAL',38,'Kristina Nedeljković','f','Kitchen','Commis chef','staff',600,0.7,''),
 ('BOTTEGA-GAL',40,'Ognjen Vuković','m','Kitchen','Pasta chef','staff',740,2,''),
 ('BOTTEGA-GAL',41,'Tijana Mladenović','f','Kitchen','Prep cook','staff',580,1,''),
 ('BOTTEGA-GAL',42,'Dejan Stevanović','m','Kitchen','Prep cook','staff',580,2,'hc45'),
 ('BOTTEGA-GAL',44,'Zoran Jakovljević','m','Kitchen','Grill chef','staff',760,3,''),
 ('BOTTEGA-GAL',60,'Bishal Gurung','m','Kitchen','Prep cook','staff',580,1.1,'permit'),
 ('BOTTEGA-GAL',45,'Snežana Blagojević','f','Stewarding','Head steward','staff',580,6,'lead'),
 ('BOTTEGA-GAL',46,'Radmila Arsić','f','Stewarding','Steward','staff',520,3,''),
 ('BOTTEGA-GAL',47,'Branko Milovanović','m','Stewarding','Steward','staff',520,2,''),
 ('BOTTEGA-GAL',48,'Vesna Ranković','f','Stewarding','Steward','staff',520,1,''),
 ('BOTTEGA-GAL',49,'Slobodan Đurić','m','Stewarding','Steward','staff',510,0.5,'agency'),
 ('BOTTEGA-GAL',50,'Ljiljana Vidić','f','Stewarding','Cleaner','staff',510,4,'pt20'),
 ('MIYA-GAL', 1,'Nikola Radosavljević','m','Management','Restaurant manager','gm',250000,5,''),
 ('MIYA-GAL', 2,'Sanja Milenković','f','Management','Assistant manager','manager',178000,3,''),
 ('MIYA-GAL', 3,'Vladan Jeremić','m','Floor','Breakfast supervisor','manager',840,2,''),
 ('MIYA-GAL', 4,'Maja Stefanović','f','Floor','Head waiter','staff',730,4,'lead'),
 ('MIYA-GAL', 5,'Tanja Lazarević','f','Floor','Waiter','staff',630,2,''),
 ('MIYA-GAL', 6,'Bogdan Zarić','m','Floor','Waiter','staff',630,3,''),
 ('MIYA-GAL', 7,'Emilija Pantić','f','Floor','Waiter','staff',610,1,''),
 ('MIYA-GAL', 8,'Viktor Kocić','m','Floor','Waiter','staff',610,0.4,'fixed'),
 ('MIYA-GAL', 9,'Lena Rakić','f','Floor','Waiter','staff',610,1.4,'parent'),
 ('MIYA-GAL',17,'Ema Bošković','f','Floor','Waiter','staff',610,2,''),
 ('MIYA-GAL',18,'Relja Vučković','m','Floor','Waiter','staff',610,1.5,''),
 ('MIYA-GAL',11,'Hana Maksimović','f','Floor','Hostess','staff',570,2,''),
 ('MIYA-GAL',12,'Lara Dimitrijević','f','Floor','Hostess','staff',570,1,'pt30'),
 ('MIYA-GAL',13,'Đorđe Tasić','m','Floor','Runner','staff',530,1,''),
 ('MIYA-GAL',16,'Isidora Gligorić','f','Floor','Sommelier','staff',790,3,''),
 ('MIYA-GAL',55,'Lana Jevtić','f','Floor','Runner','staff',510,0.6,'u18'),
 ('MIYA-GAL',19,'Dušan Ćosić','m','Bar','Head bartender','staff',770,4,'lead'),
 ('MIYA-GAL',20,'Natalija Mirković','f','Bar','Bartender','staff',660,3,''),
 ('MIYA-GAL',21,'Andrija Šarić','m','Bar','Bartender','staff',660,2,''),
 ('MIYA-GAL',22,'Olivera Babić','f','Bar','Bartender','staff',640,1,''),
 ('MIYA-GAL',23,'Matija Jakšić','m','Bar','Barista','staff',590,1,''),
 ('MIYA-GAL',24,'Sofija Rajković','f','Bar','Barista','staff',590,1.1,''),
 ('MIYA-GAL',25,'Lazar Vulić','m','Bar','Bar back','staff',530,0.9,'pt24'),
 ('MIYA-GAL',27,'Predrag Simonović','m','Kitchen','Head chef','manager',1130,6,''),
 ('MIYA-GAL',28,'Darko Veljković','m','Kitchen','Sous chef','staff',910,4,'lead'),
 ('MIYA-GAL',29,'Nebojša Cvetković','m','Kitchen','Sous chef','staff',890,3,''),
 ('MIYA-GAL',30,'Saša Milutinović','m','Kitchen','Chef de partie','staff',770,3,''),
 ('MIYA-GAL',31,'Vanja Perišić','f','Kitchen','Chef de partie','staff',770,2,''),
 ('MIYA-GAL',32,'Marina Kecman','f','Kitchen','Chef de partie','staff',750,2,''),
 ('MIYA-GAL',33,'Stevan Aleksić','m','Kitchen','Fish chef','staff',780,4,''),
 ('MIYA-GAL',34,'Bojana Đokić','f','Kitchen','Breakfast chef','staff',720,1,''),
 ('MIYA-GAL',35,'Kosta Ivković','m','Kitchen','Pastry chef','staff',770,3,''),
 ('MIYA-GAL',36,'Jana Spasić','f','Kitchen','Commis chef','staff',610,1,''),
 ('MIYA-GAL',37,'Momčilo Rašić','m','Kitchen','Commis chef','staff',610,1,'hc45'),
 ('MIYA-GAL',40,'Aleksandra Mijatović','f','Kitchen','Breakfast chef','staff',720,2,''),
 ('MIYA-GAL',41,'Radoš Bulatović','m','Kitchen','Prep cook','staff',570,1,''),
 ('MIYA-GAL',42,'Gordana Pejović','f','Kitchen','Prep cook','staff',570,2,''),
 ('MIYA-GAL',44,'Nenad Kovač','m','Kitchen','Grill chef','staff',750,3,''),
 ('MIYA-GAL',60,'Ramesh Tamang','m','Kitchen','Prep cook','staff',570,1.2,'permit'),
 ('MIYA-GAL',45,'Dragana Paunović','f','Stewarding','Head steward','staff',570,5,'lead'),
 ('MIYA-GAL',46,'Zorica Mandić','f','Stewarding','Steward','staff',510,3,''),
 ('MIYA-GAL',47,'Milorad Stojković','m','Stewarding','Steward','staff',510,2,''),
 ('MIYA-GAL',48,'Svetlana Obrenović','f','Stewarding','Steward','staff',510,1,''),
 ('MIYA-GAL',49,'Živko Andrić','m','Stewarding','Steward','staff',500,0.5,'agency'),
 ('MIYA-GAL',50,'Desanka Nikolić','f','Stewarding','Cleaner','staff',500,4,'pt20');

-- the demo PIN logins keep their person: matched by name, or added to the team as staff
update td_roster t set id = p.id from public.people p join td_r r on r.id = p.restaurant_id
 where p.id in (select id from td_keep) and p.full_name = t.full_name and r.code = t.rc;
insert into td_roster (rc, n, full_name, g, dept, job, role, rate, yrs, flag, id)
select r.code, 900 + row_number() over (order by p.full_name), p.full_name, coalesce(p.gender, 'f'),
       coalesce((select d.name from public.departments d where d.id = p.department_id and d.name <> 'Management'), 'Floor'),
       coalesce(nullif(p.job_title, ''), 'Waiter'), 'staff', 620,
       greatest(0.5, round(((current_date - coalesce(p.start_date, current_date - 400)) / 365.0)::numeric, 2)), '', p.id
  from public.people p join td_r r on r.id = p.restaurant_id
 where p.id in (select id from td_keep) and p.id not in (select id from td_roster where id is not null);
update td_roster set id = gen_random_uuid() where id is null;
-- a kept PIN login stays at staff level (a manager level would end its PIN sign-in): they lead shifts instead
update td_roster set role = 'staff', flag = 'lead' where id in (select id from td_keep) and role <> 'staff';

insert into public.people (id, restaurant_id, full_name, email, employment_type, start_date)
select t.id, r.id, t.full_name,
       lower(translate(split_part(t.full_name, ' ', 1) || '.' || split_part(t.full_name, ' ', 2), 'čćđšžČĆĐŠŽ', 'ccdszCCDSZ'))
         || case when t.rc = 'BOTTEGA-GAL' then '@test.bottega.invalid' else '@test.miya.invalid' end,
       'employee', current_date - (t.yrs * 365)::int
  from td_roster t join td_r r on r.code = t.rc
 where not exists (select 1 from public.people p where p.id = t.id);

-- the contract is as set here from the start (no earlier terms to keep)
select set_config('app.terms_from', '2000-01-01', true);
update public.people p set
  department_id = d.id, job_title = t.job, gender = t.g,
  phone = coalesce(p.phone, '+381 6' || (t.n % 5) || ' ' || lpad(((t.n * 7919 + length(t.rc) * 131) % 1000000)::text, 6, '0')),
  employment_type = 'employee',
  start_date = current_date - (t.yrs * 365)::int, service_from = null, end_date = null,
  annual_leave_days = 20 + least(4, floor(t.yrs / 2)::int),
  contract_type = case when t.flag like 'pt%' then 'part_time' when t.flag = 'u18' then 'student' when t.flag = 'fixed' then 'fixed_term' else 'indefinite' end,
  contract_end = case when t.flag = 'fixed' then date '2027-06-30' end,
  probation_end = case when t.yrs < 0.5 then current_date - (t.yrs * 365)::int + 90 end,
  week_hours = case t.flag when 'pt20' then 20 when 'pt24' then 24 when 'pt30' then 30 end,
  date_of_birth = case when t.flag = 'u18' then (current_date - interval '17 years 2 months')::date
                       else (current_date - make_interval(years => 21 + (t.n * 37 + length(t.full_name)) % 24, days => (t.n * 11) % 360))::date end,
  no_nights_until = case when t.flag = 'u18' then (current_date - interval '17 years 2 months' + interval '18 years')::date end,
  single_parent = t.flag = 'parent', child_born = case when t.flag = 'parent' then date '2022-03-14' end,
  night_consent_at = case when t.flag = 'parent' then date '2026-09-01' end,
  agency = t.flag = 'agency', off_rota = false, hr_pending = false,
  shift_lead = t.flag = 'lead', lead_department = case when t.flag = 'lead' then d.id end,
  employer_id = r.company_id,
  payroll_no = case when t.rc = 'BOTTEGA-GAL' then 'BOT-' else 'MIY-' end || lpad(t.n::text, 3, '0'),
  privacy_seen_at = coalesce(p.privacy_seen_at, (current_date - (t.yrs * 365)::int + 1)::timestamptz),
  payslip_consent_at = coalesce(p.payslip_consent_at, (current_date - (t.yrs * 365)::int + 1)::timestamptz),
  permit_ok_until = null, permit_ok_reason = null, start_override = null
from td_roster t join td_r r on r.code = t.rc join public.departments d on d.restaurant_id = r.id and d.name = t.dept
where p.id = t.id;
select set_config('app.terms_from', '', true);

insert into public.role_assignments (person_id, role, restaurant_id)
select t.id, 'staff'::public.app_role, r.id from td_roster t join td_r r on r.code = t.rc
union all
select t.id, t.role::public.app_role, r.id from td_roster t join td_r r on r.code = t.rc where t.role <> 'staff';

-- hourly staff an hourly rate, the GM and assistant manager a monthly gross; from 1 January (or their start)
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, monthly_gross, status, set_by, set_at, approved_by, approved_at, reason)
select r.id, t.id, greatest(date '2026-01-01', current_date - (t.yrs * 365)::int),
       case when t.rate < 10000 then t.rate end, case when t.rate >= 10000 then t.rate end, 'approved',
       app.td_hr(), now() - interval '60 days', app.td_hr(), now() - interval '60 days', 'Contract rate'
  from td_roster t join td_r r on r.code = t.rc;

-- every HR paper in order: contract, CROSO, safety training, hygiene minimum, health certificate (6 months; one runs out in
-- 45 days), the under-18s' consent and fitness, the work permits (valid to September)
insert into public.person_checks (person_id, item, done_on, expires_on, note)
select t.id, c.item, p.start_date + c.lag, null, null
  from td_roster t join public.people p on p.id = t.id
 cross join (values ('contract_signed', 0), ('croso_registered', 0), ('safety_training', 2)) c(item, lag)
union all
select t.id, 'hygiene_minimum', p.start_date + 5, greatest((p.start_date + 5 + interval '4 years')::date, current_date + 400), null
  from td_roster t join public.people p on p.id = t.id where not t.flag = 'agency'
union all
select t.id, 'health_check', h.done, (h.done + interval '6 months')::date, null
  from td_roster t cross join lateral (select case when t.flag = 'hc45' then (current_date + 45 - interval '6 months')::date
                                                     else current_date - 8 - app.td_n(t.id::text || 'hc') % 105 end as done) h
union all
select t.id, x.item, current_date - 220, null, x.note from td_roster t
  cross join (values ('parental_consent', 'Signed by the mother'), ('medical_fitness', 'Fit for work, day shifts')) x(item, note) where t.flag = 'u18'
union all
select t.id, 'work_permit', date '2025-10-01', date '2027-09-30', 'Work permit and residence, renew by August 2027' from td_roster t where t.flag = 'permit';

-- the GMs audit each other's restaurant
insert into public.audit_auditors (person_id, reason, granted_by)
select app.td_role(id, 'gm'), 'Audits the sister restaurant', app.td_hr() from td_r
on conflict (person_id) do nothing;

-- 4. budgets (sales without VAT), labour target 30% ----------------------------------------------------------------------------
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct, set_by, set_at)
select r.id, x.m, case when r.code = 'BOTTEGA-GAL' then x.b else x.mb end, 30, app.td_hr(), now() - interval '50 days'
  from td_r r, (values (date_trunc('month', current_date - interval '1 month')::date, 23000000, 21200000),
                       (date_trunc('month', current_date)::date, 23800000, 21800000),
                       (date_trunc('month', current_date + interval '1 month')::date, 23500000, 21500000)) x(m, b, mb)
on conflict (restaurant_id, month) do update set sales_budget = excluded.sales_budget, labour_target_pct = excluded.labour_target_pct;
insert into public.forecast_overrides (restaurant_id, day, sales, covers, note)
select id, make_date(extract(year from current_date)::int, 12, 31), case when code = 'BOTTEGA-GAL' then 2200000 else 1800000 end,
       case when code = 'BOTTEGA-GAL' then 420 else 380 end, 'New Year''s Eve, set menu, fully booked' from td_r
 where make_date(extract(year from current_date)::int, 12, 31) >= current_date;

-- 5. leave and sickness already decided (before the rota, so nobody is rostered on those days) ----------------------------------
create temp table td_p on commit drop as select t.rc, t.n, t.id from td_roster t;
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, reason, doctor_note, status, decided_by, decided_at, created_at)
select r.id, p.id, x.kind, x.s, x.e, x.note, x.reason, x.doc, 'approved', app.td_role(r.id, 'gm'),
       (x.s - 18 + time '11:00') at time zone 'Europe/Belgrade', (x.s - 20 + time '09:30') at time zone 'Europe/Belgrade'
  from (values ('BOTTEGA-GAL',  6, 'annual_leave', date '2026-11-09', date '2026-11-13', 'Family trip to Montenegro', null, false),
               ('BOTTEGA-GAL', 35, 'annual_leave', date '2026-11-23', date '2026-11-27', null, null, false),
               ('BOTTEGA-GAL', 21, 'paid_leave',   date '2026-11-19', date '2026-11-20', null, 'Own wedding', false),
               ('BOTTEGA-GAL', 20, 'annual_leave', date '2026-12-07', date '2026-12-11', 'Skiing on Kopaonik', null, false),
               ('BOTTEGA-GAL', 31, 'annual_leave', date '2026-12-14', date '2026-12-16', null, null, false),
               ('MIYA-GAL',  5, 'annual_leave', date '2026-11-02', date '2026-11-06', 'Visiting family in Novi Sad', null, false),
               ('MIYA-GAL', 30, 'annual_leave', date '2026-11-16', date '2026-11-20', null, null, false),
               ('MIYA-GAL', 21, 'annual_leave', date '2026-12-01', date '2026-12-04', 'Moving flat', null, false),
               ('MIYA-GAL', 46, 'annual_leave', date '2026-12-09', date '2026-12-11', null, null, false)) x(rc, n, kind, s, e, note, reason, doc)
  join td_r r on r.code = x.rc join td_p p on p.rc = x.rc and p.n = x.n
 where x.e < current_date;
-- sickness with a doctor's note (no approval needed: recorded by the GM)
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, doctor_note, status, decided_by, decided_at, created_at)
select r.id, p.id, 'sick', x.s, x.e, x.note, true, 'approved', app.td_role(r.id, 'gm'), (x.s + time '08:30') at time zone 'Europe/Belgrade',
       (x.s + time '07:10') at time zone 'Europe/Belgrade'
  from (values ('BOTTEGA-GAL', 33, date '2026-11-16', date '2026-11-19', 'Flu, doctor''s note brought on return'),
               ('MIYA-GAL', 36, date '2026-12-02', date '2026-12-04', 'Sore throat and fever, doctor''s note')) x(rc, n, s, e, note)
  join td_r r on r.code = x.rc join td_p p on p.rc = x.rc and p.n = x.n;
update public.leave_letters l set received_at = (q.decided_at + interval '1 day'), received_how = 'app'
  from public.requests q where q.id = l.request_id and l.received_at is null and q.person_id in (select id from td_p);

-- 6. the rota from the week of 1 November to the week after next -----------------------------------------------------------------
do $$
declare r record; wk date; wk0 date := current_date - (extract(isodow from current_date)::int - 1);
        m1 date := date_trunc('month', current_date - interval '1 month')::date;
begin
  for r in select * from td_r loop
    for wk in select g::date from generate_series(m1 - (extract(isodow from m1)::int - 1), wk0 + 14, interval '7 days') g loop
      perform app.td_week(r.id, wk, case when wk <= wk0 + 7 then 'published' else 'draft' end, m1);
    end loop;
  end loop;
end $$;

-- 7. a few moments of a normal month (before the hours are written) ------------------------------------------------------------
do $$
declare b uuid := (select id from td_r where code = 'BOTTEGA-GAL'); m uuid := (select id from td_r where code = 'MIYA-GAL');
        d date; sh record; q uuid; os uuid; wk date;
        m1 date := date_trunc('month', current_date - interval '1 month')::date;
        tp uuid; tp2 uuid;
begin
  -- an approved swap at Bottega: Teodora's shift taken by a colleague who is free around it (agreed, approved by the floor supervisor)
  select id into tp from td_p where rc = 'BOTTEGA-GAL' and n = 7;
  select s.*, c.id as partner into sh from public.shifts s
    join lateral (select t.id from td_roster t where t.rc = 'BOTTEGA-GAL' and t.dept = 'Floor' and t.role = 'staff' and t.id <> tp and t.flag in ('', 'lead', 'pt30')
                     and not exists (select 1 from public.shifts x where x.person_id = t.id and x.kind = 'work'
                                       and (x.work_date = s.work_date or (x.end_at > s.start_at - interval '12 hours' and x.start_at < s.end_at + interval '12 hours')))
                     and (select count(*) from public.shifts x where x.person_id = t.id and x.kind = 'work'
                           and x.work_date between s.work_date - (extract(isodow from s.work_date)::int - 1) and s.work_date - (extract(isodow from s.work_date)::int - 1) + 6) <= 4
                     and not exists (select 1 from public.requests q where q.person_id = t.id and q.status = 'approved' and q.kind <> 'swap'
                                       and s.work_date between q.start_date - 1 and q.end_date + 1)
                   order by (t.n = 18) desc, t.n limit 1) c on true
   where s.person_id = tp and s.kind = 'work' and s.work_date between m1 + 3 and current_date - 3 order by s.work_date desc limit 1;
  if sh.id is not null then
    insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, status, swap_person_id, swap_agreed_at, created_at)
    values (b, tp, 'swap', sh.work_date, sh.work_date, 'Can you take my shift? My brother''s graduation', 'pending', sh.partner,
            (sh.work_date - 4 + time '12:00') at time zone 'Europe/Belgrade', (sh.work_date - 5 + time '18:00') at time zone 'Europe/Belgrade')
    returning id into q;
    update public.requests set status = 'approved', decided_by = app.td_role(b, 'manager'), decided_at = (sh.work_date - 4 + time '15:00') at time zone 'Europe/Belgrade' where id = q;
  end if;

  -- a covered no-show at Miya: Đorđe did not come in; a colleague who was off came in for him
  select id into tp from td_p where rc = 'MIYA-GAL' and n = 13;
  select s.*, c.id as partner into sh from public.shifts s
    join lateral (select t.id from td_roster t where t.rc = 'MIYA-GAL' and t.dept = 'Floor' and t.role = 'staff' and t.id <> tp and t.flag in ('', 'lead', 'pt30')
                     and not exists (select 1 from public.shifts x where x.person_id = t.id and x.kind = 'work'
                                       and (x.work_date = s.work_date or (x.end_at > s.start_at - interval '12 hours' and x.start_at < s.end_at + interval '12 hours')))
                     and (select count(*) from public.shifts x where x.person_id = t.id and x.kind = 'work'
                           and x.work_date between s.work_date - (extract(isodow from s.work_date)::int - 1) and s.work_date - (extract(isodow from s.work_date)::int - 1) + 6) <= 4
                     and not exists (select 1 from public.requests q where q.person_id = t.id and q.status = 'approved' and q.kind <> 'swap'
                                       and s.work_date between q.start_date - 1 and q.end_date + 1)
                   order by (t.n = 18) desc, t.n limit 1) c on true
   where s.person_id = tp and s.kind = 'work' and s.work_date between m1 + 3 and current_date - 3 order by s.work_date limit 1;
  if sh.id is not null then
    tp2 := sh.partner;
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note, rota_start)
    values (m, tp, sh.work_date, sh.start_at, sh.end_at, 0, 'rota', true,
            'Did not come in and did not call. Spoke with him the next day: family emergency, warned, no repeat.', sh.start_at);
    insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note)
    select m, tp2, department_id, sh.work_date, 'work', sh.start_at + interval '30 minutes', sh.end_at, sh.break_min, 'Covered for Đorđe'
      from public.people where id = tp2;
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason, filled_by, filled_at, created_at)
    values (m, sh.department_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min, sh.job_title, tp, 'no_show', tp2,
            (sh.work_date + sh.start_at::time + interval '20 minutes') at time zone 'Europe/Belgrade', (sh.work_date + sh.start_at::time + interval '10 minutes') at time zone 'Europe/Belgrade');
  end if;

  -- Bottega borrows Olivera, a Miya bartender, for a busy Saturday in December
  select id into tp from td_p where rc = 'MIYA-GAL' and n = 22;
  d := coalesce((select g::date from generate_series(m1 + 31, current_date - 3, interval '1 day') g
                  where extract(isodow from g) = 6 and not exists (select 1 from public.shifts x where x.person_id = tp and x.work_date in (g::date, g::date + 1))
                  order by g limit 1),
                (select g::date from generate_series(m1 + 31, current_date - 3, interval '1 day') g where extract(isodow from g) = 6 order by g limit 1 offset 1));
  if d is not null then
    delete from public.shifts where person_id = tp and work_date in (d, d + 1) and start_at < d + 1 + time '13:30';
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, reason, filled_by, filled_at, created_at)
    select b, dp.id, d, d + time '17:00', d + 1 + time '01:30', 30, 'Bartender', 'Private party of 60, one more bartender', tp,
           (d - 3 + time '16:00') at time zone 'Europe/Belgrade', (d - 4 + time '10:00') at time zone 'Europe/Belgrade'
      from public.departments dp where dp.restaurant_id = b and dp.name = 'Bar'
    returning id into os;
    insert into public.borrow_asks (open_shift_id, person_id, from_restaurant, to_restaurant, asked_by, asked_at, note, answer, answer_note, answered_by, answered_at)
    values (os, tp, m, b, app.td_role(b, 'gm'), (d - 4 + time '10:05') at time zone 'Europe/Belgrade', 'Private party on Saturday, can Olivera help at our bar?',
            'yes', 'Yes, she is off that day and happy to help', app.td_role(m, 'gm'), (d - 3 + time '16:00') at time zone 'Europe/Belgrade');
    insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until, reason)
    values (tp, 'staff', b, d, d, 'Lent by Miya for one shift');
    insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
    select b, tp, dp.id, d, 'work', d + time '17:00', d + 1 + time '01:30', 30, 'Bartender', 'From Miya, private party'
      from public.departments dp where dp.restaurant_id = b and dp.name = 'Bar';
  end if;

  -- extra hours asked of a part-timer at Bottega and accepted: one more evening that week
  select id into tp from td_p where rc = 'BOTTEGA-GAL' and n = 25;
  wk := current_date - (extract(isodow from current_date)::int - 1) - 14;
  select g::date into d from generate_series(wk, wk + 6, interval '1 day') g
   where not exists (select 1 from public.shifts x where x.person_id = tp and x.kind = 'work'
                       and x.end_at > g::date + time '17:00' - interval '12 hours' and x.start_at < g::date + time '23:30' + interval '12 hours')
   order by extract(isodow from g) in (4, 5) desc, g limit 1;
  if d is not null then
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by, asked_at, agreed_at)
    values (tp, b, wk, 6, app.td_role(b, 'manager'), (wk - 3 + time '12:00') at time zone 'Europe/Belgrade', (wk - 3 + time '13:30') at time zone 'Europe/Belgrade');
    insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note)
    select b, tp, department_id, d, 'work', d + time '17:00', d + time '23:30', 30, 'Extra hours, agreed' from public.people where id = tp;
  end if;
end $$;

-- 8. every day from 1 November to yesterday: worked, confirmed, checklists, deliveries, closed ---------------------------------
do $$
declare r record; d date; m1 date := date_trunc('month', current_date - interval '1 month')::date;
begin
  for r in select * from td_r loop
    for d in select g::date from generate_series(m1, current_date - 1, interval '1 day') g loop
      perform app.td_work(r.id, d);
      perform app.td_confirm(r.id, d, d = current_date - 1);
      perform app.td_checklists(r.id, d);
      perform app.td_deliveries(r.id, d);
      perform app.td_close(r.id, d);
    end loop;
  end loop;
end $$;

-- 9. small things that went wrong and were put right -------------------------------------------------------------------------
do $$
declare b uuid := (select id from td_r where code = 'BOTTEGA-GAL'); m uuid := (select id from td_r where code = 'MIYA-GAL');
        m1 date := date_trunc('month', current_date - interval '1 month')::date; c record; w uuid; d date;
begin
  -- one cash count 600 RSD short at Bottega: reason given, the head waiter witnessed it and confirmed
  select * into c from public.daily_closes where restaurant_id = b and business_date = m1 + 13;
  select s.person_id into w from public.shifts s join td_p p on p.id = s.person_id and p.rc = 'BOTTEGA-GAL' and p.n = 4
   where s.work_date = c.business_date and s.kind = 'work';
  w := coalesce(w, app.td_on_duty(b, c.business_date, false, array[c.closed_by]));
  if c.id is not null and w is not null and w <> c.closed_by then
    update public.daily_closes set cash_counted = cash_counted - 600, diff_reason = 'Change given wrong on table 14; checked with the waiter, told the guest',
           witness_id = w where id = c.id;
    update public.daily_closes set slip_checked_by = coalesce(slip_checked_by, app.td_role(b, 'gm')), slip_checked_at = coalesce(slip_checked_at, c.closed_at + interval '10 hours'), slip_ok = true
     where id = c.id and app.td_role(b, 'gm') is distinct from c.closed_by;
    update public.close_signoffs set answer = 'yes', answered_at = c.closed_at + interval '8 hours', note = 'Yes, I counted with the manager' where close_id = c.id and answer is null;
    delete from public.notifications where kind = 'close_signoff' and ref in (select id::text from public.close_signoffs where close_id = c.id);
  end if;
  -- a refused delivery at Miya: fish too warm, sent back and delivered again at noon
  d := m1 + 39;
  if d < current_date then
    insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, min_temp, max_temp, kind, refused, note, recorded_by, created_at)
    values (m, d, '07:50', 'Ribarnica Adriatic', 8.4, 0, 5, 'chilled', true, 'Fish at 8.4 °C on arrival: refused and sent back. Supplier delivered again at 12:10, at 2.6 °C.',
            (select recorded_by from public.deliveries where restaurant_id = m and business_date = d limit 1), (d + time '07:55') at time zone 'Europe/Belgrade'),
           (m, d, '12:10', 'Ribarnica Adriatic', 2.6, 0, 5, 'chilled', false, 'Replacement for the morning delivery',
            (select recorded_by from public.deliveries where restaurant_id = m and business_date = d limit 1), (d + time '12:14') at time zone 'Europe/Belgrade');
  end if;
  -- two issues, both fixed and closed
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, status, category, created_by, created_at, done_by, done_at, done_note, closed_by, closed_at, closed_note)
  values (b, 'maintenance', 'Dishwasher leaking at the back', 'Water under the machine after each cycle.', false, 'done', 'equipment',
          app.td_role(b, 'manager'), (m1 + 8 + time '22:10') at time zone 'Europe/Belgrade', app.td_role(b, 'gm'), (m1 + 9 + time '13:00') at time zone 'Europe/Belgrade',
          'Technician replaced the drain hose seal', app.td_role(b, 'gm'), (m1 + 9 + time '13:05') at time zone 'Europe/Belgrade', 'Fixed, checked after the lunch service'),
         (m, 'incident', 'Guest slipped near the bathroom', 'Wet floor after mopping, guest not hurt. Wet-floor sign put out.', false, 'done', 'accident',
          app.td_role(m, 'manager'), (m1 + 27 + time '20:40') at time zone 'Europe/Belgrade', app.td_role(m, 'gm'), (m1 + 28 + time '10:00') at time zone 'Europe/Belgrade',
          'Mopping moved to after closing; sign kept by the door', app.td_role(m, 'gm'), (m1 + 28 + time '10:05') at time zone 'Europe/Belgrade', 'Talked through with the stewards');
end $$;

-- 10. weeks locked up to the last complete week; November closed for payroll by group HR ----------------------------------------
do $$
declare r record; w record; res jsonb; m1 date := date_trunc('month', current_date - interval '1 month')::date;
begin
  for r in select * from td_r loop
    for w in select week_start from public.rota_weeks where restaurant_id = r.id and week_start + 6 < current_date order by week_start loop
      update public.rota_weeks set locked_at = coalesce(locked_at, least(now(), (w.week_start + 7 + time '10:30') at time zone 'Europe/Belgrade')),
             locked_by = coalesce(locked_by, app.td_role(r.id, 'gm'))
       where restaurant_id = r.id and week_start = w.week_start;
      if not app.lock_week(r.id, w.week_start) then raise exception 'Week % at % could not be locked (hours to confirm?)', w.week_start, r.code; end if;
    end loop;
  end loop;
  for r in select * from td_r loop
    res := app.td_close_payroll(r.id, m1);
    if res ? 'error' then raise exception 'Payroll % at % did not close: %', m1, r.code, res ->> 'error'; end if;
    if res -> 'pending' <> '[]' or res -> 'below_min' <> '[]' or res -> 'contract_ended' <> '[]' or res -> 'part_no_hours' <> '[]' then
      raise exception 'Payroll % at % closed with warnings: %', m1, r.code, res;
    end if;
    update public.payroll_closes set closed_at = least(now(), (current_date - extract(day from current_date)::int + 3 + time '11:00') at time zone 'Europe/Belgrade')
     where restaurant_id = r.id and month = m1;
  end loop;
end $$;

-- 11. audits: independent (the other restaurant's GM) and self-checks, high scores, every action done and checked --------------
create or replace function pg_temp.td_audit(rc text, tkey text, indep boolean, d date, fails jsonb default '{}', remark text default null) returns void
language plpgsql as $$
declare rid uuid := (select id from td_r where code = rc); oth uuid := (select id from td_r where code <> rc limit 1);
        t public.form_templates; flds jsonb; ans jsonb; eid uuid; ts timestamptz; res record; who uuid; fixer uuid;
begin
  if d >= current_date then return; end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid) order by restaurant_id nulls last limit 1;
  if t.id is null then return; end if;
  select jsonb_agg(f order by n) into flds from jsonb_array_elements(t.fields) with ordinality x(f, n) where not coalesce((f ->> 'retired')::boolean, false);
  select jsonb_object_agg(f ->> 'id', coalesce(fails ->> (f ->> 'id'), 'yes')) into ans from jsonb_array_elements(flds) f where f ->> 'type' = 'check';
  ans := ans || coalesce((select jsonb_object_agg(key || '_note', coalesce(remark, 'Seen on the walk-through')) from jsonb_each(fails)), '{}'::jsonb);
  ts := (d + time '11:00') at time zone 'Europe/Belgrade';
  who := case when indep then app.td_role(oth, 'gm') else app.td_role(rid, 'gm') end;
  fixer := coalesce(app.td_role(rid, 'manager'), app.td_role(rid, 'gm'));
  select * into res from app.audit_result(flds, ans);
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, status, answers, sections, score,
                                   crit_fail, low_coverage, independent, started_by, filled_by, filled_at, created_at)
  values (t.id, t.version, flds, rid, 'td-' || tkey || '-' || d, d, 'audit', 'done', ans, res.sections, res.score,
          res.crit_fail, res.low_coverage, indep, who, who, ts, ts - interval '50 minutes')
  returning id into eid;
  perform app.audit_make_actions(eid);
  update public.audit_fixes a set status = 'done', assignee = fixer, fixed_by = fixer, fixed_at = least(a.due_at - interval '3 hours', ts + interval '1 day'),
         fix_note = 'Done and shown to the team at the briefing', verified_by = who, verified_at = least(a.due_at - interval '1 hour', ts + interval '2 days'),
         verify_note = 'Checked on the next visit, all good'
   where a.entry_id = eid;
end $$;
do $$ declare m1 date := date_trunc('month', current_date - interval '1 month')::date; begin
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_clean', true, m1 + 5);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_clean', true, m1 + 6, '{"c04": "partly"}', 'Shelf behind the bar dusty');
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_kitchen', false, m1 + 11);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_kitchen', false, m1 + 12);
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_foh', true, m1 + 18, '{"f12": "partly"}', 'Menus at the host desk worn');
  perform pg_temp.td_audit('MIYA-GAL', 'audit_foh', true, m1 + 19);
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_openclose', false, m1 + 25);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_openclose', false, m1 + 26);
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_bar', false, m1 + 33);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_bar', false, m1 + 34);
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_kitchen', true, m1 + 40);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_kitchen', true, m1 + 41);
  perform pg_temp.td_audit('BOTTEGA-GAL', 'audit_clean', false, m1 + 46);
  perform pg_temp.td_audit('MIYA-GAL', 'audit_clean', false, m1 + 47);
end $$;

-- 12. tasks done -----------------------------------------------------------------------------------------------------------------
with x(rc, n, title, title_sr, ago, dept) as (values
  ('BOTTEGA-GAL', 28, 'Deep clean the extraction hood filters', 'Dubinsko čišćenje filtera aspiratora', 30, 'kitchen'),
  ('BOTTEGA-GAL', 19, 'Count the wine cellar for the month end', 'Popis vinskog podruma za kraj meseca', 23, 'bar'),
  ('BOTTEGA-GAL', 4, 'Brief the team on the winter menu', 'Upoznaj tim sa zimskim menijem', 12, 'floor'),
  ('MIYA-GAL', 28, 'Defrost and clean the fish freezer', 'Odmrzni i očisti zamrzivač za ribu', 28, 'kitchen'),
  ('MIYA-GAL', 19, 'New cocktail list: train the bar team', 'Nova karta koktela: obuči tim šanka', 16, 'bar'),
  ('MIYA-GAL', 45, 'Order new wet-floor signs', 'Naruči nove znakove za mokar pod', 9, 'stewarding')),
t as (
  insert into public.tasks (restaurant_id, kind, title, title_sr, dept, owner_id, created_by, due_on, status, done_at, done_by, created_at)
  select r.id, 'manual', x.title, x.title_sr, x.dept, p.id, app.td_role(r.id, 'gm'), current_date - x.ago + 3, 'done',
         (current_date - x.ago + 2 + time '15:00') at time zone 'Europe/Belgrade', p.id, (current_date - x.ago + time '10:00') at time zone 'Europe/Belgrade'
    from x join td_r r on r.code = x.rc join td_p p on p.rc = x.rc and p.n = x.n
  returning id, owner_id, created_by, created_at, done_at)
insert into public.task_events (task_id, at, by_id, what, to_person)
select id, created_at, created_by, 'created', owner_id from t union all select id, done_at, owner_id, 'done', null from t;

-- 13. academy: sample procedures and a quiz (only when the academy has no published content), read and passed by the team -----
do $$
declare s1 uuid; s2 uuid; c1 uuid; gm uuid := (select app.td_role(id, 'gm') from td_r where code = 'BOTTEGA-GAL');
begin
  if not exists (select 1 from public.sops where status = 'published') then
    insert into public.sops (title, title_sr, dept, steps, status, version, required_version, published_at, published_by, created_by, owner_id, review_on)
    values ('Sample: washing hands', 'Primer: pranje ruku', 'all',
            '[{"en": "Wet your hands and use soap.", "sr": "Pokvasi ruke i uzmi sapun.", "critical": false},
              {"en": "Scrub for 20 seconds, also between the fingers.", "sr": "Trljaj 20 sekundi, i između prstiju.", "critical": true},
              {"en": "Dry with a paper towel and close the tap with it.", "sr": "Obriši papirnim ubrusom i njime zatvori slavinu.", "critical": false}]',
            'published', 1, 1, now() - interval '50 days', gm, gm, gm, current_date + 300)
    returning id into s1;
    insert into public.sops (title, title_sr, dept, steps, status, version, required_version, published_at, published_by, created_by, owner_id, review_on)
    values ('Sample: allergens, what to tell the guest', 'Primer: alergeni, šta reći gostu', 'all',
            '[{"en": "Ask every table about allergies when you take the order.", "sr": "Pitaj svaki sto za alergije kad primaš porudžbinu.", "critical": true},
              {"en": "Check the allergen list for today''s menu, never guess.", "sr": "Proveri listu alergena za današnji meni, nikad ne nagađaj.", "critical": true},
              {"en": "Tell the kitchen on the order and say it again at the pass.", "sr": "Napiši kuhinji na porudžbini i ponovi na pasu.", "critical": false}]',
            'published', 1, 1, now() - interval '45 days', gm, gm, gm, current_date + 300)
    returning id into s2;
    insert into public.sop_versions (sop_id, version, content, reread, published_by, published_at)
    select id, 1, jsonb_build_object('title', title, 'title_sr', title_sr, 'steps', steps), false, gm, published_at from public.sops where id in (s1, s2);
    insert into public.checks (title, title_sr, dept, sop_id, pass_mark, questions, status, version, required_version, published_at, published_by, created_by)
    values ('Sample: allergen basics', 'Primer: osnove o alergenima', 'all', s2, 80,
            '[{"id": "q1", "type": "tf", "en": "If you are not sure about an allergen, you check the list or ask the kitchen.", "sr": "Ako nisi siguran/na za alergen, proveriš listu ili pitaš kuhinju.", "critical": true,
               "options": [{"id": "a", "en": "True", "sr": "Tačno"}, {"id": "b", "en": "False", "sr": "Netačno"}], "correct": "a"},
              {"id": "q2", "type": "single", "en": "When do you ask about allergies?", "sr": "Kada pitaš za alergije?", "critical": false,
               "options": [{"id": "a", "en": "When taking the order", "sr": "Kad primaš porudžbinu"}, {"id": "b", "en": "Only if the guest says so", "sr": "Samo ako gost kaže"}, {"id": "c", "en": "At the bill", "sr": "Kod računa"}], "correct": "a"},
              {"id": "q3", "type": "tf", "en": "Removing nuts from the top of a dish makes it safe for a nut allergy.", "sr": "Skidanje oraha sa vrha jela čini ga bezbednim za alergiju na orahe.", "critical": true,
               "options": [{"id": "a", "en": "True", "sr": "Tačno"}, {"id": "b", "en": "False", "sr": "Netačno"}], "correct": "b"}]',
            'published', 1, 1, now() - interval '44 days', gm, gm)
    returning id into c1;
  end if;
  -- read by everyone on the team (a few new ones still to do), quiz passed by most
  insert into public.sop_reads (sop_id, person_id, version, at)
  select s.id, p.id, s.version, s.published_at + make_interval(days => 1 + app.td_n(p.id::text || s.id) % 20, hours => 10)
    from public.sops s cross join td_p p
   where s.status = 'published' and app.td_n(p.id::text || s.id::text) >= 60
     and not exists (select 1 from public.sop_reads x where x.sop_id = s.id and x.person_id = p.id);
  insert into public.check_results (check_id, person_id, version, score, passed, wrong, closed, at)
  select c.id, p.id, c.version, 100, true, '[]', false,
         c.published_at + make_interval(days => 3 + app.td_n(p.id::text || c.id) % 25, hours => 11)
    from public.checks c cross join td_p p
   where c.status = 'published' and app.td_n(p.id::text || c.id::text) >= 120
     and not exists (select 1 from public.check_results x where x.check_id = c.id and x.person_id = p.id);
end $$;

-- 14. recognition: thanks between colleagues, shout-outs from the GM, service milestones ------------------------------------
do $$
declare r record; i int; a uuid; b2 uuid; tid uuid; at_ timestamptz; m1 date := date_trunc('month', current_date - interval '1 month')::date;
        msgs text[] := array['Thank you for covering my tables on Saturday!', 'You saved the night when the dishwasher stopped.', 'Great teamwork on the private party.',
                             'Thanks for training me on the new till.', 'You stayed calm with a difficult table, respect.', 'Thank you for the help with the delivery.'];
        tags text[] := array['teamwork', 'care', 'teamwork', 'excellence', 'hospitality', 'teamwork'];
begin
  for r in select * from td_r loop
    for i in 1..14 loop
      select id into a from td_p where rc = r.code order by app.td_n(id::text || i || 'a') limit 1;
      select id into b2 from td_p where rc = r.code and id <> a order by app.td_n(id::text || i || 'b') limit 1;
      at_ := ((m1 + 2 + i * 3) + time '16:00') at time zone 'Europe/Belgrade';
      continue when at_ > now();
      insert into public.thanks (from_id, to_id, restaurant_id, message, tag, at, seen_at, on_wall, wall_at)
      values (a, b2, r.id, msgs[1 + i % 6], tags[1 + i % 6], at_, at_ + interval '5 hours', true, at_) returning id into tid;
      perform app.xp_give(b2, 'thanks', tid::text, 15, at_);
    end loop;
    for i in 1..3 loop
      select id into b2 from td_p where rc = r.code and n not in (1, 2) order by app.td_n(id::text || i || 's') limit 1;
      at_ := ((m1 + 6 + i * 13) + time '12:00') at time zone 'Europe/Belgrade';
      continue when at_ > now();
      insert into public.shouts (person_id, by_id, restaurant_id, reason, at)
      values (b2, app.td_role(r.id, 'gm'), r.id, (array['Best guest reviews this month', 'Always first to help a new colleague', 'Spotless section every single night'])[i], at_)
      returning id into tid;
      perform app.xp_give(b2, 'shout', tid::text, 25, at_);
    end loop;
  end loop;
  perform app.loyalty_award();
end $$;

-- 15. one closed staff survey per restaurant (November), with answers -------------------------------------------------------------
do $$
declare r record; sid uuid; m1 date := date_trunc('month', current_date - interval '1 month')::date; p record; k int;
        cm text[] := array['Good team, busy weekends are well planned.', 'More training on the new menu would help.', null, 'The rota comes out early, that helps a lot.',
                           null, 'Breaks are respected, thank you.', 'Would like more chances to learn in the kitchen.', null];
begin
  for r in select * from td_r loop
    insert into public.surveys (title, restaurant_id, closes_on, created_by, created_at, closed_at, invited)
    values ('November team pulse', r.id, m1 + 29, app.td_role(r.id, 'gm'), (m1 + 15 + time '10:00') at time zone 'Europe/Belgrade',
            (m1 + 29 + time '23:59') at time zone 'Europe/Belgrade', (select count(*) from td_p where rc = r.code))
    returning id into sid;
    for p in select t.id, pe.department_id from td_p t join public.people pe on pe.id = t.id where t.rc = r.code and app.td_n(t.id::text || 'sv') < 600 loop
      k := app.td_n(p.id::text || 'sv2');
      insert into public.survey_answers (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment)
      values (sid, r.id, p.department_id, 4 + (k % 5 > 0)::int, 4 + (k % 3 > 0)::int, 3 + (k % 4 > 0)::int, 3 + (k % 2), 4 + (k % 4 > 0)::int, cm[1 + k % 8]);
      insert into public.survey_done (survey_id, person_id) values (sid, p.id);
    end loop;
  end loop;
end $$;

-- 16. today: rota published, morning clock-ins, opening checklists once the morning is under way, a leave request to decide,
--     one of yesterday's hours rows to check; no delivery logged yet --------------------------------------------------------------
select app.test_data_clock();
-- what the load wrote to people's messages is history, not news: removed (messages for today's open items come after)
delete from public.notifications where created_at = now();
select app.td_requests(id, current_date) from td_r;
update public.requests set created_at = now() - interval '2 hours' where status = 'pending' and person_id in (select id from td_p);

commit;

-- What was loaded
select r.code,
       (select count(*) from public.people p where p.restaurant_id = r.id and p.email like '%.invalid') as people,
       (select count(*) from public.shifts s where s.restaurant_id = r.id) as shifts,
       (select count(*) from public.hours h where h.restaurant_id = r.id) as hours,
       (select count(*) from public.hours h where h.restaurant_id = r.id and h.confirmed_by is null and not h.no_show) as hours_to_confirm,
       (select count(*) from public.clock_entries c where c.restaurant_id = r.id and c.out_at is null) as clocked_in_now,
       (select count(*) from public.daily_closes c where c.restaurant_id = r.id) as closes,
       (select count(*) from public.rota_weeks w where w.restaurant_id = r.id and w.status = 'locked') as weeks_locked,
       (select string_agg(to_char(month, 'Mon'), ',') from public.payroll_closes x where x.restaurant_id = r.id) as payroll_closed,
       (select count(*) from public.requests q where q.restaurant_id = r.id and q.status = 'pending') as requests_waiting
  from public.restaurants r where r.kind = 'restaurant' order by r.code;
