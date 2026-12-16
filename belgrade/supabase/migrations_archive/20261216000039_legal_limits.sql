-- Legal limits and part-time hours (fresh panel 1: F6, F7, F8; 16 Dec 2026).
-- 1. people.week_hours: contracted hours a week (empty = full time). HR sets it. The rota warns when a part-timer
--    is planned above the contract, and payroll shows the hours above the contract (pay unchanged: decision pending).
-- 2. Absolute limits become hard stops on every shift save (publish, copy, swaps): no night work (22:00-06:00) for
--    under-18s or people in a protected period, no more than 8 h a day for under-18s. Clock-in at night is refused too.
-- 3. Payroll flags days over 12 h and weeks over 48 h (long_days, long_weeks).

alter table public.people add column if not exists week_hours numeric(4,1);
alter table public.people drop constraint if exists people_week_hours_range;
alter table public.people add constraint people_week_hours_range check (week_hours is null or week_hours between 1 and 40);

-- contracted hours are an HR field like the contract itself
create or replace function app.guard_people_week_hours() returns trigger
 language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.week_hours is distinct from old.week_hours and not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
    raise exception 'Contracted hours are changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_week_hours on public.people;
create trigger guard_people_week_hours before update on public.people for each row execute function app.guard_people_week_hours();

-- the absolute rules: checked on every work shift that is saved
create or replace function app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp, e timestamp, brk int, skip uuid)
 returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
      then 'Protected period: no work between 22:00 and 06:00'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
      then 'Under 18: no more than 8 h on one day'
  end
  from public.people p where p.id = pid
$$;
revoke all on function app.shift_legal_block(uuid, uuid, date, timestamp, timestamp, int, uuid) from public, anon, authenticated;

create or replace function app.guard_shift_legal() returns trigger
 language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare why text;
begin
  if auth.uid() is null or new.kind <> 'work' then return new; end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.work_date, new.start_at, new.end_at, new.break_min, new.kind)
                          is not distinct from row(old.person_id, old.work_date, old.start_at, old.end_at, old.break_min, old.kind) then
    return new;
  end if;
  why := app.shift_legal_block(new.person_id, new.restaurant_id, new.work_date, new.start_at, new.end_at, new.break_min, new.id);
  if why is not null then
    raise exception '%. This is a legal limit, so the shift cannot be saved', why using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_shift_legal on public.shifts;
create trigger guard_shift_legal before insert or update on public.shifts for each row execute function app.guard_shift_legal();

-- publishing a week also checks the shifts already in it (made before this rule existed)
create or replace function app.guard_publish_legal() returns trigger
 language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare bad record;
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    select x.*, p.full_name into bad from (
      select sh.person_id, sh.work_date, app.shift_legal_block(sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min, sh.id) as why
      from public.shifts sh where sh.restaurant_id = new.restaurant_id and sh.kind = 'work'
        and sh.work_date between new.week_start and new.week_start + 6) x
      join public.people p on p.id = x.person_id
     where x.why is not null limit 1;
    if bad.person_id is not null then
      raise exception 'This week cannot be published: %. Change that shift first', bad.why using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_publish_legal on public.rota_weeks;
create trigger guard_publish_legal before insert or update on public.rota_weeks for each row execute function app.guard_publish_legal();

-- the rota also warns when a part-timer is planned above the contract
create or replace function public.rota_warnings(rid uuid, week date)
 returns table(person_id uuid, full_name text, work_date date, warning text)
 language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select * from app.rota_warnings_base(rid, week)
  union all
  (with s as (
     select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until, p.week_hours,
            (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h,
            app.night_minutes(sh.start_at, sh.end_at, '22:00', '06:00') as night_m
     from public.shifts sh join public.people p on p.id = sh.person_id
     where sh.kind = 'work' and sh.work_date between week and week + 6 and app.can(rid, 'rota_edit', 1)
       and sh.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid
                              and s2.work_date between week and week + 6)
   ),
   minor as (select * from s where date_of_birth is not null and age(work_date, date_of_birth) < interval '18 years'),
   prot as (select * from s where no_nights_until is not null and work_date <= no_nights_until),
   minor_day as (select person_id, min(full_name) as full_name, work_date, sum(h) as h from minor group by person_id, work_date)
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor where night_m > 0
   union all
   select person_id, full_name, work_date, format('Under 18: %s h on one day; the limit is 8 h', round(h, 1)) from minor_day where h > 8
   union all
   select person_id, min(full_name), null::date, format('Under 18: %s h this week; the limit is 35 h', round(sum(h), 1))
     from minor group by person_id having sum(h) > 35
   union all
   select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' from prot where night_m > 0
   union all
   select person_id, min(full_name), null::date, format('Protected period: %s h this week; no overtime above 40 h', round(sum(h), 1))
     from prot group by person_id having sum(h) > 40
   union all
   select person_id, min(full_name), null::date, format('%s h this week; the contract is %s h', round(sum(h), 1), round(min(week_hours), 1))
     from s where week_hours is not null group by person_id having sum(h) > min(week_hours))
$$;

-- clocking in at night is refused for under-18s and people in a protected period
create or replace function app.clock_night_block(pid uuid, rid uuid) returns text
 language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when not app.rules_on(rid) then null
              when (now() at time zone r.timezone)::time >= '22:00' or (now() at time zone r.timezone)::time < '06:00' then
                case when p.date_of_birth is not null and age((now() at time zone r.timezone)::date, p.date_of_birth) < interval '18 years'
                       then 'people under 18 cannot work between 22:00 and 06:00'
                     when p.no_nights_until is not null and (now() at time zone r.timezone)::date <= p.no_nights_until
                       then 'no work between 22:00 and 06:00 in a protected period' end end
  from public.people p, public.restaurants r where p.id = pid and r.id = rid
$$;
revoke all on function app.clock_night_block(uuid, uuid) from public, anon, authenticated;

drop type if exists app.payroll_row cascade;
create type app.payroll_row as (person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer);

drop function if exists app.payroll_month_live(uuid, date);
CREATE OR REPLACE FUNCTION app.payroll_month_live(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  return query
  with home as (select p.id from public.people p where p.restaurant_id = rid),
  hd as (
    select hd.*, hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between m0 - 6 and m1 and hd.person_id in (select id from home)
  ),
  w as (
    select hd.*, sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
                   over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
  ),
  rated as (
    select w.*, pr.hourly_rate as hr_d, pr.monthly_gross as mg_d,
           app.seniority(pp.start_date, w.work_date, j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h
    from w
    join public.people pp on pp.id = w.person_id
    left join lateral app.rate_on(w.person_id, w.work_date) pr on true
    where w.work_date between m0 and m1
  ),
  hcost as (
    select r2.person_id, coalesce(sum(case when r2.confirmed_by is null or r2.rate_h is null then 0 else
             r2.rate_h * (
                 case when r2.mg_d is null then r2.hours else 0 end
               + r2.night_hours   * coalesce((j ->> 'night_premium_pct')::numeric, 26) / 100
               + r2.holiday_hours * coalesce((j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(r2.hours, r2.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100 + case when r2.mg_d is not null then 1 else 0 end))
           end), 0) as c
    from rated r2 group by 1
  ),
  scost as (
    select pp.id as person_id,
           sum(x.monthly_gross * app.seniority(pp.start_date, dd::date, j) * app.salary_day_factor(pp.id, dd::date)) / extract(day from m1) as c
    from public.people pp
    cross join lateral generate_series(greatest(m0, coalesce(pp.start_date, m0)), least(m1, coalesce(pp.end_date, m1)), interval '1 day') dd
    join lateral app.rate_on(pp.id, dd::date) x on x.monthly_gross is not null
    where pp.restaurant_id = rid
    group by 1
  ),
  hrs as (
    select w.person_id,
           sum(w.hours) filter (where w.confirmed_by is not null) as hours,
           sum(w.night_hours) filter (where w.confirmed_by is not null) as night,
           sum(w.holiday_hours) filter (where w.confirmed_by is not null) as hol,
           sum(greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))) filter (where w.confirmed_by is not null) as ot,
           coalesce(sum(w.hours) filter (where w.confirmed_by is null), 0) as unconf,
           coalesce(sum(w.hours) filter (where w.confirmed_by is not null and w.restaurant_id <> rid), 0) as away,
           -- part-time: hours above the person's contract but below full time (above full time is overtime)
           coalesce(sum(greatest(0, least(w.hours, w.wtd - coalesce(pw.week_hours, coalesce((j ->> 'week_hours')::numeric, 40))))
                      - greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40))))
                    filter (where w.confirmed_by is not null), 0) as above
    from w join public.people pw on pw.id = w.person_id
    where w.work_date between m0 and m1
    group by w.person_id
  ),
  -- legal limits: days over the daily maximum (12 h) and weeks over full time + the overtime cap (48 h)
  lim_d as (
    select hd.person_id, count(*)::int as n from (
      select hd.person_id, hd.work_date from hd where hd.confirmed_by is not null and hd.work_date between m0 and m1
      group by 1, 2 having sum(hd.hours) > coalesce((j ->> 'max_day_hours')::numeric, 12)) hd group by 1
  ),
  lim_w as (
    select x.person_id, count(*)::int as n from (
      select hd.person_id, hd.wk from hd where hd.confirmed_by is not null and hd.wk + 6 between m0 and m1
      group by 1, 2 having sum(hd.hours) > coalesce((j ->> 'week_hours')::numeric, 40) + coalesce((j ->> 'overtime_max_week_hours')::numeric, 8)) x group by 1
  ),
  absd as (
    select q.person_id,
           case when q.kind = 'sick' and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
                else q.kind end as kind,
           count(*) filter (where q.kind = 'sick' and q.at_work)::int as inj,
           count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where p.restaurant_id = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
    from public.people p
    where p.restaurant_id = rid and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date, p.contract_type, p.employer_id
    from public.people p where p.id in (select h.person_id from hrs h)
  ),
  acost as (
    select ac.person_id, sum(ac.cost) as c from app.absence_cost(array[rid], m0, m1) ac group by 1
  )
  select who.id, who.full_name, who.employment_type, who.start_date,
         greatest(0, coalesce(extract(year from age(m1, who.start_date)), 0))::int,
         pr.hourly_rate, pr.monthly_gross,
         round(coalesce(hrs.hours, 0), 2), round(coalesce(hrs.night, 0), 2), round(coalesce(hrs.hol, 0), 2),
         round(coalesce(hrs.ot, 0), 2), round(coalesce(hrs.unconf, 0), 2),
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'annual_leave'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'paid_leave'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'sick'), 0)::int,
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind in ('unpaid_leave', 'maternity')), 0)::int,
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0) + coalesce(acost.c, 0), 0),
         co.name, co.pib, who.employer_id, who.contract_type, upper(left(who.id::text, 8)),
         round(coalesce(hrs.away, 0), 2),
         exists (select 1 from public.pay_rates x where x.person_id = who.id and x.status = 'pending'),
         -- from day 31 of a sickness the employer pays and claims it back from the health fund (RFZO)
         coalesce((select sum(n) from absd where absd.person_id = who.id and kind = 'sick_fund'), 0)::int,
         coalesce((select sum(inj) from absd where absd.person_id = who.id), 0)::int,
         round(coalesce(hrs.above, 0), 2),
         coalesce((select n from lim_d where lim_d.person_id = who.id), 0),
         coalesce((select n from lim_w where lim_w.person_id = who.id), 0)
  from who
  left join public.companies co on co.id = who.employer_id
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join acost on acost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral app.rate_on(who.id, m1) pr on true
  order by who.full_name;
end $function$;

CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
    why := app.starter_block(pid);
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.clock_night_block(pid, rid);
    if why is not null then
      raise exception 'You cannot clock in now: %', why using errcode = '42501';
    end if;
  end if;
  if r.latitude is null and not r.clock_anywhere then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if not r.clock_anywhere and (lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180) then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := case when r.latitude is not null and lat is not null and lng is not null
               then app.distance_m(lat, lng, r.latitude, r.longitude) else 0 end;
  if r.clock_anywhere then null;
  elsif coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  if not r.clock_anywhere and dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
    return jsonb_build_object('status', 'too_far', 'distance_m', round(dist), 'radius_m', r.clock_radius_m);
  end if;
  select * into e from public.clock_entries where person_id = pid and out_at is null order by in_at desc limit 1 for update;
  if act = 'in' then
    if e.id is not null and e.in_at > now() - interval '16 hours' then
      return jsonb_build_object('status', 'already_in', 'in_at', e.in_at);
    end if;
    local_in := now() at time zone r.timezone;
    bd := local_in::date;
    if local_in::time < '06:00' and not exists (
         select 1 from public.shifts s
          where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = local_in::date
            and s.start_at between local_in - interval '3 hours' and local_in + interval '3 hours') then
      bd := bd - 1;
    end if;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)));
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(coalesce(acc, 0))
     where id = e.id;
    local_in := date_trunc('minute', e.in_at at time zone r.timezone);
    local_out := date_trunc('minute', now() at time zone r.timezone);
    if local_out <= local_in then local_out := local_in + interval '1 minute'; end if;
    -- the rota shift this clock-in belongs to (a split shift has two: take the nearest start)
    select s.* into sh from public.shifts s
     where s.person_id = pid and s.restaurant_id = rid and s.kind = 'work' and s.work_date = e.work_date
       and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
     order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
    -- paid from the rota start (an early clock-in is paid only once a manager approves it), or from a later clock-in
    pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
    pay_out := app.q15(local_out);
    if pay_out <= pay_in then pay_in := least(pay_in, local_in); pay_out := greatest(pay_out, local_out); end if;
    if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
       and not exists (select 1 from public.clock_entries c where c.hours_id = hours.id)
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    brk := coalesce(case when hid is not null then (select break_min from public.hours where id = hid) end, sh.break_min, 0);
    if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
    perform set_config('app.clocking', 'on', true);
    if hid is not null then
      update public.hours set start_at = pay_in, end_at = pay_out, break_min = brk, source = 'clock',
             clock_in = local_in, clock_out = local_out, rota_start = coalesce(sh.start_at, rota_start), early_ok = false,
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
      values (rid, pid, e.work_date, pay_in, pay_out, brk, 'clock', local_in, local_out, sh.start_at)
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock',
             clock_in = excluded.clock_in, clock_out = excluded.clock_out, rota_start = excluded.rota_start
      returning id into hid;
    end if;
    perform set_config('app.clocking', 'off', true);
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $function$;

drop function if exists public.payroll_month(uuid, date);
create function public.payroll_month(rid uuid, month date)
 returns table(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer, closed boolean)
 language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off'
as $function$
declare snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  select s.rows_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = date_trunc('month', payroll_month.month)::date;
  if snap is not null then
    return query select x.*, true from jsonb_populate_recordset(null::app.payroll_row, snap) x order by x.full_name;
  else
    return query select x.*, false from app.payroll_month_live(rid, payroll_month.month) x;
  end if;
end $function$;
revoke all on function public.payroll_month(uuid, date) from public, anon;
grant execute on function public.payroll_month(uuid, date) to authenticated;
revoke all on function app.payroll_month_live(uuid, date) from public, anon, authenticated;
