-- TEST DATA for Miya, Galerija: 55 made-up employees (50 working now, 2 leavers, a starter, a future starter
-- and an under-18 student), built the same way as Bottega's test data: contracts, checks, rotas and hours from
-- the start of last month, leave and sick requests, pay rates and items, Close the day, budgets and forecasts.
-- Miya serves a breakfast buffet and dinner, so shifts start early and the average spend is lower.
-- Every test person has an email ending in @test.miya.invalid; test_data_remove.sql takes it all out again.
-- Needs migration 23 (Miya and its departments). Safe to run more than once. Run as the database owner.
-- No PINs are set here: set test PINs by SQL outside the repo.

begin;

-- 0. safety: never run once the restaurant has real End of day records (closed by someone who is not a test person)
do $$ begin
  if exists (select 1 from public.daily_closes c join public.restaurants r on r.id = c.restaurant_id
             left join public.people p on p.id = c.closed_by
             where r.code = 'MIYA-GAL' and (p.email is null or p.email not like '%@test.miya.invalid')) then
    raise exception 'This restaurant has real End of day records, so test data is not loaded here. Use the staging project.';
  end if;
end $$;

-- 1. remove an earlier run ------------------------------------------------------------------------
delete from public.clock_entries where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.hours         where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.shifts        where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.requests      where person_id in (select id from public.people where email like '%@test.miya.invalid')
                                    or swap_person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.person_checks where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.restaurant_budgets where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.forecast_overrides where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.rota_notes    where created_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.daily_summary where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.daily_closes  where closed_by in (select id from public.people where email like '%@test.miya.invalid');
update public.rota_weeks set published_by = null, locked_by = null, reopened_by = null where published_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.rota_weeks where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.pay_rates   where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.pay_changes where requested_by in (select id from public.people where email like '%@test.miya.invalid')
                                 or person_id   in (select id from public.people where email like '%@test.miya.invalid');
update public.requests set decided_by = null where decided_by in (select id from public.people where email like '%@test.miya.invalid');
update public.hours set confirmed_by = null, week_approved_by = null
  where confirmed_by in (select id from public.people where email like '%@test.miya.invalid')
     or week_approved_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.people where email like '%@test.miya.invalid';

-- 2. people -----------------------------------------------------------------------------------------
-- (name, department, job, role, hourly RSD, monthly RSD, years of service, casual)
create temp table tp (n int, full_name text, dept text, job text, role text, hourly numeric, monthly numeric, yrs numeric, casual boolean) on commit drop;
insert into tp values
 ( 1,'Nikola Radosavljević','Floor','Restaurant manager','gm',null,250000,5,false),
 ( 2,'Sanja Milenković','Floor','Assistant manager','manager',null,175000,3,false),
 ( 3,'Vladan Jeremić','Floor','Breakfast supervisor','manager',null,145000,2,false),
 ( 4,'Maja Stefanović','Floor','Head waiter','staff',710,null,4,false),
 ( 5,'Tanja Lazarević','Floor','Waiter','staff',610,null,2,false),
 ( 6,'Bogdan Zarić','Floor','Waiter','staff',610,null,3,false),
 ( 7,'Emilija Pantić','Floor','Waiter','staff',590,null,1,false),
 ( 8,'Viktor Kocić','Floor','Waiter','staff',590,null,1,false),
 ( 9,'Lena Rakić','Floor','Waiter','staff',590,null,0.5,false),
 (10,'Igor Despotović','Floor','Waiter','staff',570,null,0.3,true),
 (11,'Hana Maksimović','Floor','Hostess','staff',550,null,2,false),
 (12,'Lara Dimitrijević','Floor','Hostess','staff',550,null,1,false),
 (13,'Đorđe Tasić','Floor','Runner','staff',510,null,1,false),
 (14,'Ksenija Urošević','Floor','Runner','staff',510,null,0.4,true),
 (15,'Pavle Ignjatović','Floor','Runner','staff',510,null,0.2,true),
 (16,'Isidora Gligorić','Floor','Sommelier','staff',770,null,3,false),
 (17,'Ema Bošković','Floor','Waiter','staff',590,null,2,false),
 (18,'Relja Vučković','Floor','Waiter','staff',590,null,1.5,false),
 (19,'Dušan Ćosić','Bar','Head bartender','staff',750,null,4,false),
 (20,'Natalija Mirković','Bar','Bartender','staff',640,null,3,false),
 (21,'Andrija Šarić','Bar','Bartender','staff',640,null,2,false),
 (22,'Olivera Babić','Bar','Bartender','staff',620,null,1,false),
 (23,'Matija Jakšić','Bar','Barista','staff',570,null,1,false),
 (24,'Sofija Rajković','Bar','Barista','staff',570,null,0.5,false),
 (25,'Lazar Vulić','Bar','Bar back','staff',510,null,0.3,true),
 (26,'Mia Tošić','Bar','Bar back','staff',510,null,0.2,true),
 (27,'Predrag Simonović','Kitchen','Head chef','manager',null,275000,6,false),
 (28,'Darko Veljković','Kitchen','Sous chef','staff',890,null,4,false),
 (29,'Nebojša Cvetković','Kitchen','Sous chef','staff',870,null,3,false),
 (30,'Saša Milutinović','Kitchen','Chef de partie','staff',750,null,3,false),
 (31,'Vanja Perišić','Kitchen','Chef de partie','staff',750,null,2,false),
 (32,'Marina Kecman','Kitchen','Chef de partie','staff',730,null,2,false),
 (33,'Stevan Aleksić','Kitchen','Fish chef','staff',760,null,4,false),
 (34,'Bojana Đokić','Kitchen','Breakfast chef','staff',700,null,1,false),
 (35,'Kosta Ivković','Kitchen','Pastry chef','staff',750,null,3,false),
 (36,'Jana Spasić','Kitchen','Commis chef','staff',590,null,1,false),
 (37,'Momčilo Rašić','Kitchen','Commis chef','staff',590,null,1,false),
 (38,'Teodora Vasiljević','Kitchen','Commis chef','staff',570,null,0.5,false),
 (39,'Vukašin Đurović','Kitchen','Commis chef','staff',570,null,0.4,false),
 (40,'Aleksandra Mijatović','Kitchen','Breakfast chef','staff',700,null,2,false),
 (41,'Radoš Bulatović','Kitchen','Prep cook','staff',550,null,1,false),
 (42,'Gordana Pejović','Kitchen','Prep cook','staff',550,null,2,false),
 (43,'Miroslav Tadić','Kitchen','Prep cook','staff',530,null,0.3,true),
 (44,'Nenad Kovač','Kitchen','Grill chef','staff',730,null,3,false),
 (45,'Dragana Paunović','Stewarding','Head steward','staff',550,null,5,false),
 (46,'Zorica Mandić','Stewarding','Steward','staff',490,null,3,false),
 (47,'Milorad Stojković','Stewarding','Steward','staff',490,null,2,false),
 (48,'Svetlana Obrenović','Stewarding','Steward','staff',490,null,1,false),
 (49,'Živko Andrić','Stewarding','Steward','staff',480,null,0.5,true),
 (50,'Desanka Nikolić','Stewarding','Cleaner','staff',480,null,4,false),
 (51,'Jelisaveta Ranđelović','Floor','Waiter','staff',590,null,1.2,false),
 (52,'Bratislav Marić','Kitchen','Commis chef','staff',570,null,0.8,false),
 (53,'Tara Milojević','Floor','Waiter','staff',590,null,0.014,false),
 (54,'Ognjen Stamenković','Kitchen','Commis chef','staff',570,null,-0.02,false),
 (55,'Lana Jevtić','Floor','Runner','staff',470,null,0.25,true);

create temp table tpp on commit drop as
select tp.*, gen_random_uuid() as id from tp;

insert into public.people (id, restaurant_id, department_id, full_name, email, phone, employment_type, start_date, annual_leave_days,
                           job_title, contract_type, date_of_birth)
select t.id, r.id, d.id, t.full_name,
       lower(translate(split_part(t.full_name, ' ', 1) || '.' || split_part(t.full_name, ' ', 2),
                       'čćđšžČĆĐŠŽ', 'ccdszCCDSZ')) || '@test.miya.invalid',
       '+381 6' || (t.n % 5) || ' ' || lpad(((t.n * 7919) % 1000000)::text, 6, '0'),
       case when t.casual then 'casual' else 'employee' end,
       (current_date - (t.yrs * 365)::int),
       case when t.role in ('gm', 'manager') then 22 else null end,
       t.job, case when t.casual then 'temporary' else 'indefinite' end,
       (current_date - make_interval(years => 20 + (t.n * 37) % 28, days => (t.n * 11) % 360))::date
from tpp t
join public.restaurants r on r.code = 'MIYA-GAL'
join public.departments d on d.restaurant_id = r.id and d.name = t.dept;

insert into public.role_assignments (person_id, role, restaurant_id)
select t.id, 'staff', r.id from tpp t, public.restaurants r where r.code = 'MIYA-GAL'
union all
select t.id, t.role::public.app_role, r.id from tpp t, public.restaurants r where r.code = 'MIYA-GAL' and t.role <> 'staff';

-- Hourly staff get an hourly rate; salaried staff a monthly gross (costed per calendar day).
insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, monthly_gross)
select r.id, t.id, date_trunc('year', current_date)::date - 365,
       case when t.monthly is null then t.hourly end, t.monthly
from tpp t, public.restaurants r where r.code = 'MIYA-GAL';

-- 2b. contracts, leavers, the under-18 student, starter and health checks -----------------------------
-- Leavers: Milena left 20 days ago, Rade left during last month. Iva started 5 days ago, Teodor starts next week.
update public.people p set end_date = current_date - 20 from tpp t where t.id = p.id and t.n = 51;
update public.people p set end_date = date_trunc('month', current_date - interval '1 month')::date + 10 from tpp t where t.id = p.id and t.n = 52;
-- Fixed-term contracts, some ending soon and one already past its end date (alert: becomes permanent by law)
update public.people p set contract_type = 'fixed_term', contract_end = current_date + x.d
from tpp t join (values (7, 12), (9, 5), (12, 25), (18, 80), (24, 40), (38, 150), (39, -3), (53, 180), (54, 187)) x(n, d) on x.n = t.n
where t.id = p.id;
update public.people p set contract_type = 'fixed_term', contract_end = p.end_date from tpp t where t.id = p.id and t.n in (51, 52);
update public.people p set contract_type = 'student' from tpp t where t.id = p.id and t.n in (15, 55);
update public.people p set contract_type = 'part_time' from tpp t where t.id = p.id and t.n in (26, 50);
-- Under 18: no night work until the 18th birthday (rota warns)
update public.people p set date_of_birth = (current_date - interval '17 years 3 months')::date,
                           no_nights_until = (current_date - interval '17 years 3 months' + interval '18 years')::date
from tpp t where t.id = p.id and t.n = 55;
-- Probation: 3 months from the start for everyone who started in the last 6 months
update public.people p set probation_end = p.start_date + 90 from tpp t where t.id = p.id and p.start_date > current_date - 180;

-- Checks: contract, CROSO and safety training at the start; health check every 6 months.
-- New starter Iva and the student Nađa are missing some; three health checks run out soon, one has run out.
insert into public.person_checks (person_id, item, done_on, expires_on)
select t.id, c.item, p.start_date + c.lag, null
from tpp t join public.people p on p.id = t.id
cross join (values ('contract_signed', 0), ('croso_registered', 0), ('safety_training', 3)) c(item, lag)
where p.start_date <= current_date and p.start_date + c.lag <= current_date
  and not (t.n = 53 and c.item in ('croso_registered', 'safety_training'))
  and not (t.n = 55 and c.item = 'safety_training');
insert into public.person_checks (person_id, item, done_on, expires_on)
select t.id, 'health_check', h.done, (h.done + interval '6 months')::date
from tpp t join public.people p on p.id = t.id
cross join lateral (select (current_date - case t.n when 11 then 195 when 29 then 176 when 41 then 166 when 45 then 160
                                                    else (t.n * 23) % 140 end)::date as done) h
where p.start_date <= current_date and t.n not in (53, 54);
insert into public.person_checks (person_id, item, done_on, note)
select t.id, x.item, p.end_date + x.lag, x.note
from tpp t join public.people p on p.id = t.id
join (values (51, 'croso_deregistered', 1, null), (51, 'equipment_returned', 0, 'Apron and locker key'),
             (52, 'croso_deregistered', 1, null), (52, 'equipment_returned', 0, null),
             (52, 'final_pay', 15, null), (52, 'unused_leave_paid', 15, '6 days paid out')) x(n, item, lag, note) on x.n = t.n
where t.id = p.id;

-- 3. rota: from the start of last month (weeks before last week locked), this week and next published,
--    the week after a draft ------------------------------------------------------------------------
do $$
declare
  rid uuid := (select id from public.restaurants where code = 'MIYA-GAL');
  gm  uuid := (select id from tpp where n = 1);
  wk0 date := date_trunc('week', current_date)::date;   -- this Monday
  m1  date := date_trunc('month', current_date - interval '1 month')::date;   -- first day of last month
  first_i int := (date_trunc('week', m1)::date - wk0) / 7;
  w date; i int; d date; p record; slot int; s time; e time; k text;
begin
  perform setseed(0.57);
  for i in first_i..2 loop
    w := wk0 + i * 7;
    insert into public.rota_weeks (restaurant_id, week_start, status, published_at, published_by)
    values (rid, w, case when i < 2 then 'published' else 'draft' end,
            case when i < 2 then (w - 6)::timestamptz + interval '14 hours' end, case when i < 2 then gm end);
    for p in select t.*, pe.department_id, pe.start_date, pe.end_date from tpp t join public.people pe on pe.id = t.id loop
      for slot in 0..6 loop
        d := w + slot;
        if d < p.start_date or d > coalesce(p.end_date, d) then continue; end if;
        -- two days off a week, rotating by person; casuals work three or four days
        if (slot = (p.n % 7)) or (slot = ((p.n + 3) % 7)) or (p.casual and slot = ((p.n + 5) % 7)) then
          insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind)
          values (rid, p.id, p.department_id, d, 'off');
          continue;
        end if;
        if p.n = 55 then s := '11:00'; e := '17:00';             -- under 18: day shifts only
        elsif p.dept = 'Kitchen' then
          if p.n % 2 = 0 then s := '06:00'; e := '14:30'; else s := '15:00'; e := '23:30'; end if;
        elsif p.dept = 'Stewarding' then
          if p.n % 2 = 0 then s := '07:00'; e := '15:30'; else s := '16:30'; e := '01:00'; end if;
        elsif p.dept = 'Bar' then
          if p.n % 2 = 0 then s := '07:00'; e := '15:00'; else s := '16:30'; e := '00:30'; end if;
        else
          if p.role in ('gm', 'manager') then s := case when p.n = 3 then '06:30' else '11:00' end; e := case when p.n = 3 then '15:00' else '20:00' end;
          elsif p.n % 2 = 0 then s := '06:30'; e := '14:30'; else s := '16:00'; e := '00:30'; end if;
        end if;
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
        values (rid, p.id, p.department_id, d, 'work', d + s,
                case when e < s then d + 1 + e else d + e end, 0);
      end loop;
    end loop;
  end loop;

  -- one long double shift on a Saturday so a labour rule warning shows next week
  update public.shifts set start_at = (wk0 + 12) + time '09:00', end_at = (wk0 + 12) + time '23:30'
  where person_id = (select id from tpp where n = 44) and work_date = wk0 + 12 and kind = 'work';
  if not found then
    delete from public.shifts where person_id = (select id from tpp where n = 44) and work_date = wk0 + 12;
    insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
    select rid, id, department_id, wk0 + 12, 'work', (wk0 + 12) + time '09:00', (wk0 + 12) + time '23:30', 0
    from public.people where id = (select id from tpp where n = 44);
  end if;

  -- a close-then-open next week (under 12 h rest) and one person rostered all 7 days, so the rota warnings show
  delete from public.shifts where person_id = (select id from tpp where n = 40) and work_date in (wk0 + 8, wk0 + 9);
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
  select rid, id, department_id, wk0 + 8, 'work', (wk0 + 8) + time '16:30', (wk0 + 9) + time '01:00', 0 from public.people where id = (select id from tpp where n = 40)
  union all
  select rid, id, department_id, wk0 + 9, 'work', (wk0 + 9) + time '10:00', (wk0 + 9) + time '18:30', 0 from public.people where id = (select id from tpp where n = 40);
  delete from public.shifts where person_id = (select id from tpp where n = 27) and work_date between wk0 + 7 and wk0 + 13 and kind <> 'work';
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
  select rid, pe.id, pe.department_id, g::date, 'work', g::date + time '10:30', g::date + time '16:30', 0
  from public.people pe, generate_series(wk0 + 7, wk0 + 13, interval '1 day') g
  where pe.id = (select id from tpp where n = 27)
    and not exists (select 1 from public.shifts x where x.person_id = pe.id and x.work_date = g::date);

  -- 4. clock-ins and hours actually worked, up to yesterday ---------------------------------------------
  -- Most people clock within a few minutes of the rota; some are late, some stay longer, a few forget.
  -- Hours come from the clock (source 'clock') or, when someone forgot, from the rota.
  -- Everything up to 2 days ago is confirmed by the GM; yesterday is left for the GM to check.
  create temp table tclock (restaurant_id uuid, person_id uuid, work_date date, start_at timestamp, end_at timestamp,
                            break_min int, cin timestamp, cout timestamp) on commit drop;
  insert into tclock
  select sh.restaurant_id, sh.person_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min,
         case when r1 < 0.06 then null                                   -- forgot to clock
              else sh.start_at + make_interval(mins => case when r2 < 0.12 then 8 + floor(r3 * 25)::int   -- late
                                                            else -floor(r3 * 12)::int end) end as cin,
         sh.end_at + make_interval(mins => case when r4 < 0.15 then 20 + floor(r3 * 50)::int            -- stayed on
                                                 when r4 < 0.20 then -(10 + floor(r3 * 30)::int)          -- left early
                                                 else floor(r3 * 10)::int end) as cout
  from public.shifts sh
  cross join lateral (select random() + 0 * extract(day from sh.work_date) as r1, random() as r2, random() as r3, random() as r4) rr
  where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date < current_date and sh.work_date >= wk0 + first_i * 7;

  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, confirmed_at)
  select restaurant_id, person_id, work_date,
         coalesce(date_trunc('minute', cin), start_at), case when cin is null then end_at else date_trunc('minute', cout) end,
         break_min, case when cin is null then 'rota' else 'clock' end,
         case when work_date >= current_date - 1 then null when person_id = gm then (select id from tpp where n = 2) else gm end,
         case when work_date >= current_date - 1 then null else work_date + 1 + time '10:00' end
  from tclock;

  insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m, out_at, out_distance_m, out_accuracy_m, hours_id)
  select t.restaurant_id, t.person_id, t.work_date,
         t.cin at time zone 'Europe/Belgrade', 5 + floor(random() * 30)::int, 8 + floor(random() * 15)::int,
         t.cout at time zone 'Europe/Belgrade', 5 + floor(random() * 30)::int, 8 + floor(random() * 15)::int, h.id
  from tclock t join public.hours h on h.person_id = t.person_id and h.work_date = t.work_date
  where t.cin is not null;

  -- today: people whose shift has started are clocked in now
  insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m)
  select sh.restaurant_id, sh.person_id, sh.work_date,
         (sh.start_at + make_interval(mins => floor(random() * 9)::int - 4)) at time zone 'Europe/Belgrade', 5 + floor(random() * 30)::int, 10
  from public.shifts sh
  where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date = current_date
    and sh.start_at < (now() at time zone 'Europe/Belgrade') and sh.end_at > (now() at time zone 'Europe/Belgrade');

  -- 5. Close the day from the start of last month ---------------------------------------------------
  -- Yesterday is left open, so the GM's Today list shows "Close yesterday" and "Confirm hours".
  -- Sales include VAT (20% and a little 10%); three card terminals; a 20,000 float; some paid-outs;
  -- card tips paid out in cash on Fridays and Saturdays; voids over 5,000 RSD approved by the GM.
  for i in 2..(current_date - m1) loop
    d := current_date - i;
    insert into public.daily_closes (restaurant_id, business_date, net_sales, gross_sales, covers, voids, discounts, comps, refunds,
                                     vat_20, vat_10, float_amount, paid_outs, paid_out_reason, tips_paid_cash, z_number,
                                     void_approver_id, void_reason,
                                     cash_expected, cash_counted, card_payments, terminals, card_terminal, card_diff_reason, other_payments,
                                     cash_tips, card_tips, diff_reason, witness_id,
                                     note_service, note_kitchen, note_staff, note_maintenance, note_incidents, notes, closed_by, closed_at)
    select rid, d, x.sales, x.sales + round(x.sales * 0.02) + round(x.sales * 0.008), x.covers,
           round(x.sales * 0.004), round(x.sales * 0.02), round(x.sales * 0.003), case when i = 6 then 4800 else 0 end,
           round(x.sales * 0.155), round(x.sales * 0.006), 20000,
           case when i % 5 = 0 then 3500 else 0 end, case when i % 5 = 0 then 'Fresh herbs and lemons from the market' end,
           x.tpc, 'Z-' || lpad((2300 - i)::text, 5, '0'),
           case when round(x.sales * 0.004) + round(x.sales * 0.003) > 5000 then (select id from tpp where n = 1) end,
           case when round(x.sales * 0.004) + round(x.sales * 0.003) > 5000 then 'Two mains keyed to the wrong table during the dinner rush' end,
           x.cash,
           x.cash - case when i % 5 = 0 then 3500 else 0 end - x.tpc + 20000 + case when i = 3 then -1200 when i = 9 then 500 else 0 end,
           x.sales - x.cash - x.other,
           case when i = 12 then null else jsonb_build_array(
             jsonb_build_object('name', 'Bar',     'amount', round((x.sales - x.cash - x.other) * 0.3)),
             jsonb_build_object('name', 'Floor',   'amount', round((x.sales - x.cash - x.other) * 0.55)),
             jsonb_build_object('name', 'Breakfast', 'amount', (x.sales - x.cash - x.other) - round((x.sales - x.cash - x.other) * 0.3)
                                                             - round((x.sales - x.cash - x.other) * 0.55) + x.ktips + case when i = 5 then -2400 else 0 end)) end,
           -- card tips go through the terminals too (terminal total = card payments + card tips)
           case when i = 12 then null else x.sales - x.cash - x.other + x.ktips + case when i = 5 then -2400 else 0 end end,
           case when i = 5 then 'One card payment cancelled on the terminal but not on the POS (table 22)' end,
           x.other, x.ctips, x.ktips,
           case when i = 3 then 'Change given wrong on table 9, checked with the waiter'
                when i = 9 then 'Tip left in the cash drawer' end,
           case when i in (3, 9) then (select id from tpp where n = 4) end,
           case when extract(isodow from d) in (5, 6) and i <= 15 then 'Full house at dinner, waiting list from 20:30. Table 5 waited 30 min for mains, dessert comped.'
                when i = 4 then 'Breakfast buffet busy with a hotel group of 35, refilled twice.' end,
           case when i = 2 then 'Ran out of octopus at 21:45 (86). Order more for the weekend.'
                when i = 8 then 'Fish delivery 40 min late, breakfast eggs from the backup supplier.' end,
           case when i = 2 then 'One runner sent home sick at 19:00, covered by the bar back.'
                when i = 10 then 'Two waiters late (bus strike).' end,
           case when i in (2, 3, 4) then 'Coffee machine group 2 dripping. Technician booked.'
                when i = 11 then 'Buffet hot plate 2 not heating evenly.' end,
           case when i = 7 then 'Guest slipped near the buffet, no injury, floor sign put out. Incident form filled.' end,
           null,
           case when i % 2 = 0 then (select id from tpp where n = 2) else (select id from tpp where n = 3) end,
           d + 1 + time '00:45' + case when i = 8 then interval '11 hours' else interval '0' end
    from (select round((case when extract(isodow from d) in (5, 6) then 1100000 when extract(isodow from d) = 7 then 950000
                             else 700000 end) * (0.9 + random() * 0.2)) as sales) s0,
         lateral (select s0.sales, round(s0.sales / (1900 + random() * 400))::int as covers,
                         round(s0.sales * (0.15 + random() * 0.06)) as cash, round(s0.sales * 0.04) as other,
                         round(s0.sales * (0.006 + random() * 0.004) / 10) * 10 as ctips,
                         round(s0.sales * (0.03 + random() * 0.02) / 10) * 10 as ktips) x0,
         lateral (select x0.*, case when extract(isodow from d) in (5, 6) then x0.ktips else 0 end as tpc) x;
  end loop;

  -- lock every week that ended before last Monday (as HR would); later weeks stay open for changes
  update public.rota_weeks set status = 'locked', locked_at = (week_start + 9)::timestamptz + interval '10 hours', locked_by = gm
  where restaurant_id = rid and week_start + 6 < wk0 - 7;

  -- 5b. notes for the team on the rota: this week and next ---------------------------------------------
  insert into public.rota_notes (restaurant_id, day, kind, title, detail, department_id, created_by)
  select rid, wk0 + x.d, x.kind, x.title, x.detail, (select id from public.departments where restaurant_id = rid and name = x.dept), gm
  from (values ( 1, 'delivery',    'Wine delivery 09:00',              'Bar team to check and sign',               'Bar'),
               ( 3, 'training',    'New Mediterranean menu tasting 15:00',    'All floor staff, 30 min before shift',     null),
               ( 4, 'vip',         'VIP table 4 at 20:30',            'Owner''s guests, champagne on arrival',    null),
               ( 5, 'event',       'Private party, 30 guests from 19:00', 'Set menu, back room closed',              null),
               ( 8, 'maintenance', 'Oven service 15:00-17:00',   'Kitchen: grill and plancha only',        'Kitchen'),
               (10, 'event',       'Hotel group breakfast, 50 guests', 'Buffet opens 06:30, extra runner', null),
               (11, 'info',        'Mall open until 01:00',            'Late close for the Christmas market',      null),
               (12, 'vip',         'Food critic booked, 2 guests 20:00', null,                                     null)) as x(d, kind, title, detail, dept);
end $$;

-- 6. requests: some waiting, some decided ------------------------------------------------------------
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, status, decided_by, decided_at, decline_reason)
select r.id, (select id from tpp where n = x.n), x.kind,
       current_date + x.s, current_date + x.e, x.note, x.status,
       case when x.status in ('approved', 'declined') then (select id from tpp where n = 1) end,
       case when x.status in ('approved', 'declined') then now() - interval '2 days' end,
       x.reason
from public.restaurants r,
     (values ( 5, 'annual_leave', 21, 25, 'Family trip to Kopaonik', 'pending', null),
             ( 9, 'day_off',       9,  9, 'Exam at the university',    'pending', null),
             (20, 'day_off',      11, 11, null,                        'pending', null),
             (31, 'annual_leave', 30, 36, 'Wedding in Novi Sad',            'pending', null),
             (36, 'day_off',       8,  8, 'Doctor appointment',        'pending', null),
             (47, 'day_off',      12, 12, null,                        'pending', null),
             (16, 'annual_leave', 40, 47, 'Olive oil fair in Split',       'pending', null),
             ( 6, 'annual_leave',  2,  4, null,                        'approved', null),
             (28, 'day_off',       5,  5, 'Moving flat',               'approved', null),
             (13, 'day_off',       6,  6, null,                        'declined', 'New Year dinner, everyone on'),
             (22, 'annual_leave', 15, 19, null,                        'declined', 'Two bartenders already on leave that week'),
             (41, 'day_off',      -3, -3, null,                        'approved', null)) as x(n, kind, s, e, note, status, reason)
where r.code = 'MIYA-GAL';

-- 6b. leave, sickness and paid leave already taken (last month and this month), plus a sick note waiting
--     and a shift swap the colleague has agreed to. The rota shows these days as leave or sick.
insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, reason, doctor_note, status, decided_by, decided_at)
select r.id, (select id from tpp where n = x.n), x.kind, x.s, x.e, x.note, x.reason, x.doc, x.status,
       case when x.status = 'approved' then (select id from tpp where n = 1) end,
       case when x.status = 'approved' then x.s - 14 end
from public.restaurants r,
     (values ( 6, 'annual_leave', date_trunc('month', current_date - interval '1 month')::date + 3,  date_trunc('month', current_date - interval '1 month')::date + 7,  'Family visit', null, false, 'approved'),
             (35, 'annual_leave', date_trunc('month', current_date - interval '1 month')::date + 12, date_trunc('month', current_date - interval '1 month')::date + 16, null, null, false, 'approved'),
             (28, 'annual_leave', current_date - 12, current_date - 10, null, null, false, 'approved'),
             (33, 'sick',         date_trunc('month', current_date - interval '1 month')::date + 15, date_trunc('month', current_date - interval '1 month')::date + 18, 'Flu', null, true, 'approved'),
             (46, 'sick',         current_date - 6, current_date - 5, null, null, true, 'approved'),
             (20, 'paid_leave',   date_trunc('month', current_date - interval '1 month')::date + 20, date_trunc('month', current_date - interval '1 month')::date + 21, null, 'Own wedding', false, 'approved'),
             (43, 'unpaid_leave', current_date - 9, current_date - 9, 'Personal matter', null, false, 'approved'),
             (10, 'sick',         current_date - 1, current_date + 1, 'Called in sick, note to follow', null, false, 'pending')) as x(n, kind, s, e, note, reason, doc, status)
where r.code = 'MIYA-GAL';

update public.shifts sh set kind = case q.kind when 'annual_leave' then 'annual_leave' when 'sick' then 'sick' else 'off' end,
                           start_at = null, end_at = null, break_min = 0
from public.requests q
where q.person_id = sh.person_id and q.status = 'approved' and q.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave')
  and sh.work_date between q.start_date and q.end_date and q.person_id in (select id from tpp);
delete from public.clock_entries ce using public.shifts sh
where sh.person_id = ce.person_id and sh.work_date = ce.work_date and sh.kind <> 'work' and ce.person_id in (select id from tpp);
delete from public.hours h using public.shifts sh
where sh.person_id = h.person_id and sh.work_date = h.work_date and sh.kind <> 'work' and h.person_id in (select id from tpp);

insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, status, swap_person_id, swap_agreed_at)
select r.id, (select id from tpp where n = 7), 'swap', sh.work_date, sh.work_date, 'Can Relja take my Saturday? I have a family lunch',
       'pending', (select id from tpp where n = 18), now() - interval '3 hours'
from public.restaurants r
join public.shifts sh on sh.person_id = (select id from tpp where n = 7) and sh.kind = 'work'
 and sh.work_date between date_trunc('week', current_date)::date + 7 and date_trunc('week', current_date)::date + 13
where r.code = 'MIYA-GAL'
  and not exists (select 1 from public.shifts s2 where s2.person_id = (select id from tpp where n = 18) and s2.work_date = sh.work_date and s2.kind = 'work')
order by sh.work_date desc limit 1;

-- 7. pay items: some waiting for the GM, some approved last month (they show in last month's payroll) ---
insert into public.pay_changes (restaurant_id, person_id, kind, amount, effective_date, note, status, requested_by, decided_by, decided_at,
                                consent, monthly_installment, decision_ref)
select r.id, (select id from tpp where n = x.n), x.kind, x.amount, x.eff, x.note, x.status,
       (select id from tpp where n = 2), case when x.status = 'approved' then (select id from tpp where n = 1) end,
       case when x.status = 'approved' then x.eff - 2 end, x.consent, x.inst, x.ref
from public.restaurants r,
     (values (36, 'advance',     15000, current_date + 3, 'Advance on this month''s pay, paid back over 3 months', 'pending', true, 5000, null),
             (21, 'bonus',       10000, current_date + 10, 'Best upselling this month', 'pending', false, null, null),
             (30, 'rate_change', 800,   current_date + 1, 'Promotion: new hourly rate', 'pending', false, null, null),
             ( 4, 'bonus',       12000, date_trunc('month', current_date - interval '1 month')::date + 25, 'Best guest reviews last month', 'approved', false, null, null),
             (44, 'loan',        60000, date_trunc('month', current_date - interval '1 month')::date, 'Loan for a flat deposit', 'approved', true, 10000, null),
             ( 8, 'deduction',   3000,  date_trunc('month', current_date - interval '1 month')::date + 20, 'Disciplinary deduction: repeated late arrival', 'approved', false, null, 'Rešenje 3/2026 od 19.11.2026.'),
             (52, 'settlement',  21000, date_trunc('month', current_date - interval '1 month')::date + 10, 'Unused leave paid out on leaving', 'approved', false, null, null)
     ) as x(n, kind, amount, eff, note, status, consent, inst, ref)
where r.code = 'MIYA-GAL';

-- 7b. budgets for last month, this month and next; forecast overrides for the holidays; card terminal names
insert into public.restaurant_budgets (restaurant_id, month, sales_budget, labour_target_pct)
select r.id, x.m, x.b, x.t from public.restaurants r,
  (values (date_trunc('month', current_date - interval '1 month')::date, 20500000, 29.0),
          (date_trunc('month', current_date)::date, 22000000, 29.0),
          (date_trunc('month', current_date + interval '1 month')::date, 19000000, 30.0)) x(m, b, t)
where r.code = 'MIYA-GAL';
insert into public.forecast_overrides (restaurant_id, day, sales, covers, note)
select r.id, x.d, x.s, x.c, x.note from public.restaurants r,
  (values (make_date(extract(year from current_date)::int, 12, 24), 1300000, 420, 'Christmas Eve dinner, fully booked'),
          (make_date(extract(year from current_date)::int, 12, 25), 1100000, 380, 'Christmas Day brunch'),
          (make_date(extract(year from current_date)::int, 12, 31), 2000000, 300, 'New Year''s Eve dinner, set menu')) x(d, s, c, note)
where r.code = 'MIYA-GAL' and x.d >= current_date;
update public.restaurants set card_terminals = array['Bar', 'Floor', 'Breakfast'] where code = 'MIYA-GAL';

-- 8. mother board rows from the start of last month -------------------------------------------------------------
select app.build_daily_summary(current_date - g)
from generate_series(1, current_date - date_trunc('month', current_date - interval '1 month')::date) g;

commit;

-- Quick check
select (select count(*) from public.people where email like '%@test.miya.invalid') as test_people,
       (select count(*) from public.shifts s join public.people p on p.id = s.person_id where p.email like '%@test.miya.invalid') as shifts,
       (select count(*) from public.hours h join public.people p on p.id = h.person_id where p.email like '%@test.miya.invalid') as hours_rows,
       (select count(*) from public.requests where status = 'pending') as pending_requests,
       (select count(*) from public.daily_closes) as closes,
       (select count(*) from public.clock_entries ce join public.people p on p.id = ce.person_id where p.email like '%@test.miya.invalid') as clock_entries,
       (select count(*) from public.rota_notes where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL')) as rota_notes,
       (select count(*) from public.daily_summary) as summary_rows,
       (select count(*) from public.person_checks c join public.people p on p.id = c.person_id where p.email like '%@test.miya.invalid') as checks,
       (select count(*) from public.rota_weeks where status = 'locked' and restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL')) as locked_weeks;
