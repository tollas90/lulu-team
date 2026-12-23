-- Migration 197: the test data rolls forward by itself until real data starts.
-- app.test_data_roll() runs every morning at 03:30 UTC (pg_cron job 'belgrade-test-data-roll') and brings every restaurant whose
-- data is all test people (email ending .invalid) up to "yesterday closed, today in progress", as a well-run group would:
--   yesterday's clock-ins and outs, hours confirmed by the right person (one row left for the manager to check), checklists,
--   deliveries and End of day; leave asked more than a day ago decided by the GM and a new request waiting; on Fridays the rota
--   for the week after next published; on Mondays last week locked; from the 3rd the previous payroll month closed by group HR.
-- app.test_data_clock() (job 'belgrade-test-data-clock', every 20 minutes in the day) clocks people in and out as their shifts
-- start and end, and fills in the opening checklists, so Today shows a day in progress.
-- Nothing happens when group_settings.test_data_roll is false, or once any real data exists (End of day, hours or shifts of a
-- person whose email does not end .invalid). Turn it off before real data: update public.group_settings set test_data_roll = false;
-- testdata/fresh_group.sql uses the same functions to build the history from 1 November.
begin;

alter table public.group_settings add column if not exists test_data_roll boolean not null default true;
comment on column public.group_settings.test_data_roll is 'Test data rolls forward every morning (migration 197). Set false before real data.';

-- 0..999 from any text: the same text always gives the same number (deterministic test data)
create or replace function app.td_n(k text) returns int language sql immutable as $$ select abs(hashtext(k)) % 1000 $$;

-- any real data anywhere: End of day, hours or shifts of someone whose email does not end .invalid
create or replace function app.td_real_data() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.daily_closes c left join public.people p on p.id = c.closed_by
                  where p.email is null or p.email not like '%.invalid')
      or exists (select 1 from public.hours h join public.people p on p.id = h.person_id
                  where not p.is_system and (p.email is null or p.email not like '%.invalid'))
      or exists (select 1 from public.shifts s join public.people p on p.id = s.person_id
                  where p.email is null or p.email not like '%.invalid')
$$;

-- a restaurant run only by test people
create or replace function app.td_test_restaurant(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.restaurants r where r.id = rid and r.kind = 'restaurant' and r.active)
     and exists (select 1 from public.people p where p.restaurant_id = rid and p.email like '%.invalid' and p.end_date is null)
     and not exists (select 1 from public.people p where p.restaurant_id = rid and not p.is_system and p.end_date is null
                       and (p.email is null or p.email not like '%.invalid')
                       and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff'))
$$;

-- the test person holding a role at a restaurant
create or replace function app.td_role(rid uuid, r text) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
   where ra.restaurant_id = rid and ra.role::text = r and app.role_live(ra) and p.email like '%.invalid' and p.end_date is null
   order by ra.valid_until nulls first, p.start_date, p.id limit 1
$$;

-- group HR (or an owner) who signs in: confirms a GM's hours and closes payroll
create or replace function app.td_hr() returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
   where ra.restaurant_id is null and ra.role::text in ('group_hr', 'owner') and app.role_live(ra) and p.user_id is not null
     and p.end_date is null
   order by (ra.role::text = 'group_hr') desc, p.created_at limit 1
$$;

-- a manager (or the GM) working that day; latest = the one on the latest shift (the closer)
create or replace function app.td_on_duty(rid uuid, d date, latest boolean, not_ uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select s.person_id from public.shifts s
   where s.restaurant_id = rid and s.work_date = d and s.kind = 'work' and not (s.person_id = any (not_))
     and exists (select 1 from public.role_assignments ra where ra.person_id = s.person_id and ra.restaurant_id = rid
                   and ra.role in ('manager', 'gm') and app.role_live(ra))
   order by case when latest then s.end_at end desc nulls last, s.start_at, s.person_id limit 1
$$;

-- who confirms this person's hours: group HR for the GM, the GM for a manager, the manager on duty (or the GM) for the team
create or replace function app.td_confirmer(rid uuid, pid uuid, d date) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.person_rank(pid) >= app.role_rank('gm') then app.td_hr()
              when app.person_rank(pid) >= app.role_rank('manager') then app.td_role(rid, 'gm')
              else coalesce(app.td_on_duty(rid, d, false, array[pid]), app.td_role(rid, 'gm')) end
$$;

-- 1. The rota of one week: five shifts a week for full time (part time by their hours, under-18 day shifts only),
--    managers on fixed days so every day has a closer, days off mostly Monday to Thursday, nobody on approved leave,
--    closed on 25 December. Published 10 days ahead by the GM (on the Friday), or left as a draft.
create or replace function app.td_week(rid uuid, wk date, st text, d_from date default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record; d date; i int; wi int := (wk - date '2026-01-05') / 7; nd int; len numeric; brk int; s time; e time; n int := 0;
        am boolean; pm boolean; days int[]; miya boolean; gm uuid := app.td_role(rid, 'gm');
begin
  if extract(isodow from wk) <> 1 then raise exception 'td_week: % is not a Monday', wk; end if;
  select r.code like 'MIYA%' into miya from public.restaurants r where r.id = rid;
  insert into public.rota_weeks (restaurant_id, week_start, status) values (rid, wk, 'draft') on conflict (restaurant_id, week_start) do nothing;
  if not exists (select 1 from public.shifts x where x.restaurant_id = rid and x.work_date between wk and wk + 6) then
    for p in select pe.*, coalesce(dp.name, '') as dept from public.people pe left join public.departments dp on dp.id = pe.department_id
              where pe.restaurant_id = rid and pe.email like '%.invalid' and not pe.is_system and not pe.off_rota
                and (pe.end_date is null or pe.end_date >= wk) and (pe.start_date is null or pe.start_date <= wk + 6) loop
      nd := case when p.contract_type = 'part_time' and coalesce(p.week_hours, 40) <= 20 then 4
                 when p.contract_type = 'part_time' then least(5, ceil(coalesce(p.week_hours, 40) / 8.0)::int)
                 when p.date_of_birth > wk - interval '18 years' then 4 else 5 end;
      len := case when p.contract_type = 'part_time' then coalesce(p.week_hours, 40) / nd
                  when p.date_of_birth > wk - interval '18 years' then 5.5 else 8 end;
      days := case p.job_title when 'Restaurant manager' then '{1,2,3,4,5}' when 'Assistant manager' then '{3,4,5,6,7}'
                               when 'Floor supervisor' then '{1,2,5,6,7}' when 'Breakfast supervisor' then '{1,2,5,6,7}'
                               when 'Head chef' then '{2,3,4,5,6}' end;
      if days is null then
        select array_agg(x order by x) into days from (
          select x from generate_series(1, 7) x
           order by app.td_n(p.id::text || ':' || wi || ':' || x) + case when x in (5, 6) then 800 when x = 7 then 350 else 0 end desc
           limit nd) y;
      end if;
      am := (app.td_n(p.id::text) + wi) % 2 = 0;
      for i in 0..6 loop
        d := wk + i;
        continue when not (extract(isodow from d)::int = any (days)) or (d_from is not null and d < d_from)
                   or d < coalesce(p.start_date, d) or d > coalesce(p.end_date, d) or (extract(month from d) = 12 and extract(day from d) = 25)
                   or exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                                and d between q.start_date and q.end_date);
        if p.job_title = 'Restaurant manager' then s := '10:00';
        elsif p.job_title = 'Assistant manager' then s := '15:30';
        elsif p.job_title = 'Floor supervisor' then s := '16:00';
        elsif p.job_title = 'Breakfast supervisor' then s := '06:30';
        elsif p.job_title = 'Head chef' then s := '10:00';
        elsif p.date_of_birth > wk - interval '18 years' then s := '10:00';
        elsif p.contract_type = 'part_time' and len < 6 then s := '11:00';
        else
          -- the late shift when the early one would leave less than 12 hours' rest after the day before
          s := case when p.dept = 'Kitchen' then '08:00' when p.dept = 'Bar' then '10:00' when p.dept = 'Stewarding' then (case when miya then '07:30' else '11:00' end)
                    else (case when miya then '07:00' else '10:30' end) end;
          pm := not am or coalesce((select max(x.end_at) from public.shifts x where x.person_id = p.id and x.work_date < d and x.work_date >= d - 2 and x.kind = 'work')
                                   > d + s - interval '12 hours', false);
          if p.dept = 'Kitchen' then s := case when not pm then '08:00' else '15:00' end;
          elsif p.dept = 'Bar' then s := case when not pm then '10:00' when miya then '15:30' else '17:00' end;
          elsif p.dept = 'Stewarding' then s := case when not pm then (case when miya then '07:30' else '11:00' end) when miya then '15:30' else '17:00' end;
          else s := case when not pm then (case when miya then '07:00' else '10:30' end) when miya then '15:00' else '16:00' end;
          end if;
        end if;
        brk := case when len >= 6 then 30 when len >= 5 then 30 else 0 end;
        e := s + make_interval(mins => (len * 60)::int + brk);
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
        values (rid, p.id, p.department_id, d, 'work', d + s, case when e <= s then d + 1 + e else d + e end, brk);
        n := n + 1;
      end loop;
    end loop;
  end if;
  if st in ('published', 'locked') then
    update public.rota_weeks set status = 'published', published_by = coalesce(published_by, gm),
           published_at = coalesce(published_at, least(now(), ((wk - 10) + time '14:00') at time zone 'Europe/Belgrade'))
     where restaurant_id = rid and week_start = wk and status = 'draft';
  end if;
  return n;
end $$;

-- 2. Clock-ins and outs as people arrive and leave (up to "upto", local time; null = the whole day), with the hours the clock
--    writes: paid from the rota start (or a late clock-in, to the quarter hour) to the clock-out, to the quarter hour.
--    Most clock in a few minutes early and out on time; a few stay on to help or arrive a few minutes late.
create or replace function app.td_work(rid uuid, d date, upto timestamp default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare s record; r1 int; r2 int; cin timestamp; cout timestamp; ce uuid; hid uuid; n int := 0; pin timestamp; pout timestamp;
begin
  for s in select x.*, c.id as ceid, (c.in_at at time zone 'Europe/Belgrade') as cin0
             from public.shifts x
             left join public.clock_entries c on c.person_id = x.person_id and c.work_date = x.work_date and c.restaurant_id = x.restaurant_id
            where x.restaurant_id = rid and x.work_date = d and x.kind = 'work'
              and not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = x.work_date)
            order by x.start_at loop
    r1 := app.td_n(s.id::text || 'in'); r2 := app.td_n(s.id::text || 'out');
    cin := coalesce(s.cin0, s.start_at - make_interval(mins => 1 + r1 % 8));
    if s.cin0 is null and r1 < 25 then cin := s.start_at + make_interval(mins => 4 + r1 % 9); end if;
    cout := s.end_at + make_interval(mins => r2 % 7);
    if r2 < 55 then cout := s.end_at + make_interval(mins => 20 + r2 % 26); end if;
    continue when upto is not null and cin > upto;
    ce := s.ceid;
    if ce is null then
      insert into public.clock_entries (restaurant_id, person_id, work_date, in_at, in_distance_m, in_accuracy_m)
      values (rid, s.person_id, d, cin at time zone 'Europe/Belgrade', 4 + r1 % 31, 6 + r2 % 14) returning id into ce;
    end if;
    continue when upto is not null and cout > upto;
    update public.clock_entries set out_at = cout at time zone 'Europe/Belgrade', out_distance_m = 3 + r2 % 29, out_accuracy_m = 5 + r1 % 12
     where id = ce and out_at is null;
    pin := case when date_trunc('minute', cin) <= s.start_at then s.start_at else app.q15(date_trunc('minute', cin)) end;
    pout := app.q15(date_trunc('minute', cout));
    if pout <= pin then pout := pin + interval '15 minutes'; end if;
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
    values (rid, s.person_id, d, pin, pout, case when s.break_min * interval '1 minute' < pout - pin then s.break_min else 0 end, 'clock',
            date_trunc('minute', cin), date_trunc('minute', cout), s.start_at)
    returning id into hid;
    update public.clock_entries set hours_id = hid where id = ce;
    n := n + 1;
  end loop;
  return n;
end $$;

-- 3. Hours confirmed the next morning by the right person (never their own, never a peer or someone above).
--    keep_one leaves the row that most needs a look (someone who stayed on) for the manager's Today.
create or replace function app.td_confirm(rid uuid, d date, keep_one boolean default false) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare h record; c uuid; n int := 0; skip uuid;
begin
  if keep_one then
    select x.id into skip from public.hours x where x.restaurant_id = rid and x.work_date = d and x.confirmed_by is null and not x.no_show
       and app.person_rank(x.person_id) = 0
     order by (x.end_at - x.start_at) desc, x.id limit 1;
  end if;
  for h in select x.* from public.hours x where x.restaurant_id = rid and x.work_date = d and x.confirmed_by is null and not x.no_show
              and x.id is distinct from skip loop
    c := app.td_confirmer(rid, h.person_id, d);
    continue when c is null or c = h.person_id;
    update public.hours set confirmed_by = c,
           confirmed_at = least(now(), ((d + 1) + time '09:40' + make_interval(mins => app.td_n(h.id::text) % 90)) at time zone 'Europe/Belgrade')
     where id = h.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- 4. Checklists of a day, all answered and in range: opening and kitchen opening in the morning, closing at night.
create or replace function app.td_checklists(rid uuid, d date, which text[] default '{opening,kitchen_opening,closing,kitchen_closing}') returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare t record; ans jsonb; f jsonb; who uuid; at_ timestamptz; n int := 0; w text;
begin
  for t in select * from public.form_templates x where x.restaurant_id = rid and x.kind = 'checklist' and x.active loop
    w := app.check_which(t.key);
    continue when not (w = any (which))
               or exists (select 1 from public.form_entries e where e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = d::text);
    ans := '{}';
    for f in select * from jsonb_array_elements(t.fields) loop
      continue when coalesce((f ->> 'retired')::boolean, false);
      if f ->> 'type' = 'number' then
        continue when coalesce((f ->> 'optional')::boolean, false) and app.td_n(rid::text || d || (f ->> 'id')) < 500;
        ans := ans || jsonb_build_object(f ->> 'id', round(coalesce((f ->> 'min')::numeric, 0)
                 + (coalesce((f ->> 'max')::numeric, 10) - coalesce((f ->> 'min')::numeric, 0)) * (0.35 + (app.td_n(rid::text || d || (f ->> 'id')) % 30) / 100.0), 1)::text);
      elsif not coalesce((f ->> 'optional')::boolean, false) then
        ans := ans || jsonb_build_object(f ->> 'id', 'yes');
      end if;
    end loop;
    who := case when w = 'closing' then app.td_on_duty(rid, d, true)
                else (select s.person_id from public.shifts s join public.people p on p.id = s.person_id left join public.departments dp on dp.id = p.department_id
                       where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
                         and (dp.name = 'Kitchen') = (w like 'kitchen%')
                         and not (w like 'kitchen%' and app.person_rank(p.id) = 0 and not p.shift_lead and p.lead_department is null and p.job_title not like 'Sous%')
                       order by case when w like '%closing' then s.end_at end desc nulls last, s.start_at, app.person_rank(p.id) desc, p.id limit 1) end;
    who := coalesce(who, app.td_on_duty(rid, d, w like '%closing'), app.td_role(rid, 'gm'));
    at_ := ((case when w like '%closing' then d + 1 + time '00:20' else d + time '09:15' end) + make_interval(mins => app.td_n(t.id::text || d) % 40)) at time zone 'Europe/Belgrade';
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, status, answers, original_answers,
                                     started_by, filled_by, filled_at, created_at)
    values (t.id, t.version, t.fields, rid, d::text, d, 'checklist', 'done', ans, ans, who, who, least(now(), at_), least(now(), at_ - interval '25 minutes'));
    n := n + 1;
  end loop;
  return n;
end $$;

-- 5. Deliveries Monday to Saturday: chilled every day, frozen on Tuesday and Friday, dry goods on Monday and Thursday.
create or replace function app.td_deliveries(rid uuid, d date) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid; dow int := extract(isodow from d); k int := app.td_n(rid::text || d); n int := 0;
begin
  if dow = 7 or exists (select 1 from public.deliveries x where x.restaurant_id = rid and x.business_date = d)
     or not exists (select 1 from public.shifts s where s.restaurant_id = rid and s.work_date = d and s.kind = 'work') then return 0; end if;
  select s.person_id into who from public.shifts s join public.people p on p.id = s.person_id join public.departments dp on dp.id = p.department_id
   where s.restaurant_id = rid and s.work_date = d and s.kind = 'work' and dp.name = 'Kitchen'
   order by s.start_at, app.person_rank(p.id) desc, p.lead_department is not null desc, p.id limit 1;
  insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, min_temp, max_temp, kind, recorded_by, created_at)
  select rid, d, x.t::time, x.sup, x.temp, x.mn, x.mx, x.kind, who, least(now(), (d + x.t::time + interval '4 minutes') at time zone 'Europe/Belgrade')
    from (values ('08:20', (array['Mesara Zlatiborac', 'Mlekara Subotica', 'Ribarnica Adriatic', 'Povrće Kalenić'])[1 + k % 4], round(2.0 + (k % 23) / 10.0, 1), 0::numeric, 5::numeric, 'chilled', true),
                 ('09:10', 'Frikom', round(-21.0 + (k % 25) / 10.0, 1), -30, -18, 'frozen', dow in (2, 5)),
                 ('10:30', 'Metro Cash & Carry', null, null, null, 'dry', dow in (1, 4)),
                 ('11:15', 'Pekara Trpković', null, null, null, 'dry', dow in (2, 3, 5, 6))) x(t, sup, temp, mn, mx, kind, today_)
   where x.today_;
  get diagnostics n = row_count;
  return n;
end $$;

-- 6. End of day: sales by the weekday pattern around the month's budget, cards on three terminals, cash counted to the dinar
--    (or a few dinars out, inside the tolerance), the float, Z numbers in sequence, the card slip checked the next morning by a
--    second manager; a named approver signs off any voids over the limit. 25 December: closed all day.
create or replace function app.td_close(rid uuid, d date) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare cid uuid; closer uuid; checker uuid; k int := app.td_n(rid::text || d); dow int := extract(isodow from d);
        bud numeric; f numeric; net numeric; card numeric; ktips numeric; terms text[]; z int; po numeric := 0; po_why text;
        vo numeric; co numeric; diff numeric := 0; appr uuid; at_ timestamptz; miya boolean;
begin
  if exists (select 1 from public.daily_closes x where x.restaurant_id = rid and x.business_date = d) then return null; end if;
  select r.code like 'MIYA%', coalesce(nullif(r.card_terminals, '{}'), array['Bar', 'Floor', 'Terrace']) into miya, terms from public.restaurants r where r.id = rid;
  closer := coalesce(app.td_on_duty(rid, d, true), app.td_role(rid, 'gm'));
  if not exists (select 1 from public.shifts s where s.restaurant_id = rid and s.work_date = d and s.kind = 'work') then
    insert into public.daily_closes (restaurant_id, business_date, net_sales, covers, closed_all_day, closed_reason, closed_by, closed_at, cash_expected, cash_counted, card_payments)
    values (rid, d, 0, 0, true, case when extract(month from d) = 12 and extract(day from d) = 25 then 'Christmas Day: closed, the team is off' else 'Closed all day' end,
            app.td_role(rid, 'gm'), least(now(), (d + time '12:00') at time zone 'Europe/Belgrade'), 0, 0, 0)
    returning id into cid;
    return cid;
  end if;
  -- the month's budget (sales without VAT) spread over the days, weighted by weekday; 760 000 a day with VAT when there is none
  select b.sales_budget into bud from public.restaurant_budgets b where b.restaurant_id = rid and b.month = date_trunc('month', d)::date;
  f := case dow when 1 then 0.80 when 2 then 0.84 when 3 then 0.90 when 4 then 0.97 when 5 then 1.30 when 6 then 1.42 else 1.02 end / 1.0357;
  net := round(coalesce(bud * 1.2 / extract(day from (date_trunc('month', d) + interval '1 month - 1 day')), 760000) * f * (0.93 + (k % 140) / 1000.0), -2);
  card := round(net * (0.71 + (k % 90) / 1000.0), -1);
  ktips := round(card * 0.032 / 10) * 10;
  vo := case when dow = 6 then 3800 else least(2400, round(net * 0.0025, -1)) end;
  co := case when dow = 6 then 2600 else least(1800, round(net * 0.0018, -1)) end;
  if vo + co > coalesce((select void_approval_limit from public.group_settings limit 1), 5000) then
    appr := coalesce(app.td_on_duty(rid, d, false, array[closer]), app.td_role(rid, 'gm'));
    if appr = closer then appr := null; vo := 2400; co := 1800; end if;
  end if;
  if k % 9 = 0 then po := 1200 + (k % 30) * 100; po_why := (array['Lemons, limes and ice from the market', 'Flowers for the tables', 'Batteries for the card terminals', 'Parking for the wine delivery'])[1 + k % 4]; end if;
  if k % 7 = 0 then diff := (k % 3 - 1) * (20 + k % 130); end if;
  select coalesce(max(nullif(regexp_replace(coalesce(c.z_number, ''), '\D', '', 'g'), '')::int), 3100 + app.td_n(rid::text) * 3) + 1 into z
    from public.daily_closes c where c.restaurant_id = rid and c.business_date < d;
  checker := coalesce(case when closer is distinct from app.td_role(rid, 'gm') then app.td_role(rid, 'gm') end,
                      app.td_on_duty(rid, d + 1, false, array[closer]), app.td_role(rid, 'manager'));
  if checker = closer then checker := null; end if;
  at_ := least(now(), (d + 1 + time '00:35' + make_interval(mins => k % 50)) at time zone 'Europe/Belgrade');
  insert into public.daily_closes (restaurant_id, business_date, net_sales, gross_sales, covers, voids, discounts, comps, refunds, vat_20, vat_10,
                                   float_amount, paid_outs, paid_out_reason, tips_paid_cash, z_number, void_approver_id, void_reason,
                                   cash_expected, cash_counted, card_payments, terminals, other_payments, cash_tips, card_tips,
                                   note_service, note_kitchen, note_staff, closed_by, closed_at,
                                   slip_checked_by, slip_checked_at, slip_ok)
  values (rid, d, net, net + round(net * 0.015, -1) + co, round(net / (case when miya then 2350 else 2850 end + k % 300))::int,
          vo, round(net * 0.015, -1), co, 0, round(net * 20 / 120, 2), 0,
          20000, po, po_why, 0, 'Z-' || lpad(z::text, 5, '0'),
          appr, case when appr is not null then 'Two mains sent back and a wrong bottle keyed on a busy Saturday' end,
          net - card, 20000 + (net - card) - po + diff, card,
          (select jsonb_agg(jsonb_build_object('name', terms[i], 'amount',
                   case when i = cardinality(terms) then (card + ktips) - (select coalesce(sum(round((card + ktips) * (case j when 1 then 0.32 else 0.5 end))), 0) from generate_series(1, cardinality(terms) - 1) j)
                        else round((card + ktips) * (case i when 1 then 0.32 else 0.5 end)) end) order by i)
             from generate_series(1, cardinality(terms)) i),
          0, round((net - card) * 0.045, -1), ktips,
          case when k % 17 = 0 then 'Birthday table of 12, very happy, left a five-star review.' when dow = 6 and k % 3 = 0 then 'Full house from 20:00, waiting list kept moving, no complaints.' end,
          case when k % 23 = 0 then 'Ran out of sea bass at 22:00. Ordered more for tomorrow.' end,
          case when k % 29 = 0 then 'One waiter swapped shifts with a colleague, all covered.' end,
          closer, at_,
          checker, case when checker is not null then least(now(), (d + 1 + time '11:10' + make_interval(mins => k % 40)) at time zone 'Europe/Belgrade') end,
          case when checker is not null then true end)
  returning id into cid;
  -- the named approver confirms it was them; their message is answered, so it is not left on a list
  update public.close_signoffs set answer = 'yes', answered_at = least(now(), at_ + interval '9 hours'), note = 'Yes, I approved it'
   where close_id = cid and answer is null;
  delete from public.notifications n where n.kind = 'close_signoff' and n.ref in (select id::text from public.close_signoffs where close_id = cid);
  return cid;
end $$;

-- 7. Acting as group HR for one step (closing payroll needs it); the caller's own sign-in is put back afterwards
create or replace function app.td_close_payroll(rid uuid, m date) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare hr uuid := app.td_hr(); uid uuid; oc text := current_setting('request.jwt.claims', true); os text := current_setting('request.jwt.claim.sub', true); res jsonb;
begin
  if exists (select 1 from public.payroll_closes x where x.restaurant_id = rid and x.month = date_trunc('month', m)::date) then return null; end if;
  select user_id into uid from public.people where id = hr;
  if uid is null then return jsonb_build_object('error', 'no group HR or owner with a sign-in'); end if;
  perform set_config('request.jwt.claims', jsonb_build_object('sub', uid, 'role', 'authenticated', 'aal', 'aal2')::text, true);
  perform set_config('request.jwt.claim.sub', uid::text, true);
  begin
    res := public.close_payroll_month(rid, date_trunc('month', m)::date);
  exception when others then
    res := jsonb_build_object('error', sqlerrm);
  end;
  perform set_config('request.jwt.claims', coalesce(oc, ''), true);
  perform set_config('request.jwt.claim.sub', coalesce(os, ''), true);
  return res;
end $$;

-- 8. Leave: requests waiting two days are approved by the GM (the Rešenje is confirmed by PIN in the app); when nothing
--    waits, a team member asks for a few days in three weeks, so the GM's Today has a request to decide.
create or replace function app.td_requests(rid uuid, today date) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare q record; gm uuid := app.td_role(rid, 'gm'); pid uuid; s date; n int := 0;
begin
  for q in select * from public.requests x where x.restaurant_id = rid and x.status = 'pending' and x.kind in ('annual_leave', 'day_off')
              and x.created_at < now() - interval '44 hours' and x.start_date > today and x.person_id is distinct from gm loop
    update public.requests set status = 'approved', decided_by = gm, decided_at = now() where id = q.id;
    update public.leave_letters set received_at = now() + interval '3 hours', received_how = 'app' where request_id = q.id and voided_at is null and received_at is null;
    n := n + 1;
  end loop;
  if not exists (select 1 from public.requests x where x.restaurant_id = rid and x.status = 'pending') then
    s := today + 21 + app.td_n(rid::text || today) % 6;
    select p.id into pid from public.people p
     where p.restaurant_id = rid and p.email like '%.invalid' and p.end_date is null and not p.is_system and not p.agency
       and app.person_rank(p.id) = 0 and p.date_of_birth <= today - interval '18 years'
       and not exists (select 1 from public.requests x where x.person_id = p.id and x.end_date >= today - 60)
     order by app.td_n(p.id::text || today) limit 1;
    if pid is not null then
      insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, note, status, created_at)
      values (rid, pid, 'annual_leave', s, s + 2 + app.td_n(pid::text) % 3,
              (array['Family visit in Niš', 'Short trip to Kopaonik', 'Moving flat', 'My sister''s wedding'])[1 + app.td_n(pid::text) % 4], 'pending', now());
      n := n + 1;
    end if;
  end if;
  return n;
end $$;

-- 9. Today in progress: clock-ins (and outs) up to now, the opening checklists once the morning is under way
create or replace function app.test_data_clock() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; now_l timestamp := now() at time zone 'Europe/Belgrade'; today date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  if not coalesce((select test_data_roll from public.group_settings limit 1), false) or app.td_real_data() then return 0; end if;
  for r in select id from public.restaurants where app.td_test_restaurant(id) loop
    n := n + app.td_work(r.id, today - 1, now_l) + app.td_work(r.id, today, now_l);
    if now_l::time >= time '10:30' then perform app.td_checklists(r.id, today, '{opening,kitchen_opening}'); end if;
  end loop;
  return n;
end $$;

-- 10. The morning roll
create or replace function app.test_data_roll() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; today date := (now() at time zone 'Europe/Belgrade')::date; wk0 date; d date; w record; out_ jsonb := '{}'; last_ date; pr jsonb; locked int;
begin
  if not coalesce((select test_data_roll from public.group_settings limit 1), false) then return jsonb_build_object('roll', 'off'); end if;
  if app.td_real_data() then return jsonb_build_object('roll', 'real data found: nothing done'); end if;
  perform set_config('app.recog_quiet', '1', true);
  wk0 := today - (extract(isodow from today)::int - 1);
  for r in select id, code from public.restaurants where app.td_test_restaurant(id) order by code loop
    -- rota: this week and next published, the week after drafted; on Fridays the week after next is published
    perform app.td_week(r.id, wk0, 'published');
    perform app.td_week(r.id, wk0 + 7, 'published');
    perform app.td_week(r.id, wk0 + 14, case when extract(isodow from today) >= 5 then 'published' else 'draft' end);
    -- yesterday (and any day missed, up to two weeks): worked, confirmed, checklists, deliveries, closed
    select max(business_date) into last_ from public.daily_closes where restaurant_id = r.id;
    for d in select g::date from generate_series(greatest(coalesce(last_ + 1, today - 1), today - 14), today - 1, interval '1 day') g loop
      perform app.td_work(r.id, d);
      perform app.td_confirm(r.id, d - 1);
      perform app.td_confirm(r.id, d, d = today - 1 and extract(isodow from d) <> 7 and extract(day from today) <> 1);
      perform app.td_checklists(r.id, d);
      perform app.td_deliveries(r.id, d);
      perform app.td_close(r.id, d);
    end loop;
    perform app.td_confirm(r.id, today - 2);
    -- Mondays: last week is locked (older weeks too, if a Monday was missed)
    locked := 0;
    for w in select x.week_start from public.rota_weeks x where x.restaurant_id = r.id and x.status <> 'locked'
                and x.week_start + 6 < today and x.week_start >= today - 63
                and (extract(isodow from today) = 1 or x.week_start + 13 < today) order by x.week_start loop
      update public.rota_weeks set locked_by = coalesce(locked_by, app.td_role(r.id, 'gm')) where restaurant_id = r.id and week_start = w.week_start;
      if app.lock_week(r.id, w.week_start) then locked := locked + 1; end if;
    end loop;
    -- from the 3rd: last month's payroll closed by group HR
    pr := null;
    if extract(day from today) between 3 and 12 then pr := app.td_close_payroll(r.id, (date_trunc('month', today) - interval '1 month')::date); end if;
    perform app.td_requests(r.id, today);
    out_ := out_ || jsonb_build_object(r.code, jsonb_build_object('closed_to', today - 1, 'weeks_locked', locked, 'payroll', pr));
  end loop;
  perform app.test_data_clock();
  return out_;
end $$;

revoke all on function app.td_n(text), app.td_real_data(), app.td_test_restaurant(uuid), app.td_role(uuid, text), app.td_hr(),
  app.td_on_duty(uuid, date, boolean, uuid[]), app.td_confirmer(uuid, uuid, date), app.td_week(uuid, date, text, date),
  app.td_work(uuid, date, timestamp), app.td_confirm(uuid, date, boolean), app.td_checklists(uuid, date, text[]),
  app.td_deliveries(uuid, date), app.td_close(uuid, date), app.td_close_payroll(uuid, date), app.td_requests(uuid, date),
  app.test_data_clock(), app.test_data_roll() from public, anon, authenticated;

do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname in ('belgrade-test-data-roll', 'belgrade-test-data-clock');
    perform cron.schedule('belgrade-test-data-roll', '30 3 * * *', 'select app.test_data_roll()');
    perform cron.schedule('belgrade-test-data-clock', '*/20 5-22 * * *', 'select app.test_data_clock()');
  end if;
end $cron$;

commit;
