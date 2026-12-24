-- Five boards, round 68: days worked before the first pay rate are named and stop the payroll close; clocking in again right after a
-- clock-out no longer blocks the next one; a locked week can always be reopened; kitchen and bar managers write procedures. No existing row is changed.
begin;
-- 1. days worked before the first pay rate
create or replace function app.unrated(rid uuid, p_month date) returns table(person_id uuid, name text, first_day date, hours numeric, days int, rate_from date) language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  with m as (select date_trunc('month', p_month)::date as m0, (date_trunc('month', p_month) + interval '1 month - 1 day')::date as m1),
  home as (select distinct p.id, p.full_name, p.start_date, p.end_date, p.work_days from m, public.person_homes ph join public.people p on p.id = ph.person_id
            where ph.restaurant_id = unrated.rid and not coalesce(p.agency, false) and ph.valid_from <= m.m1 and (ph.valid_to is null or ph.valid_to >= m.m0)),
  h as (select d.person_id, min(d.work_date) as f, sum(d.hours) as n from m, public.hours_detail d
         where d.person_id in (select id from home) and d.work_date between m.m0 and m.m1 and d.confirmed_by is not null and d.hours > 0
           and app.home_on(d.person_id, d.work_date) = unrated.rid and not exists (select 1 from app.rate_on(d.person_id, d.work_date)) group by 1),
  fr as (select x.id, r.effective_from, r.monthly_gross from home x cross join lateral (select y.effective_from, y.monthly_gross from public.pay_rates y where y.person_id = x.id and y.status = 'approved' order by y.effective_from limit 1) r),
  s as (select x.id as person_id, min(g::date) as f, count(*)::int as n
          from m, home x join fr on fr.id = x.id and fr.monthly_gross is not null
          cross join lateral generate_series(greatest(m.m0, x.start_date), least(m.m1, fr.effective_from - 1, coalesce(x.end_date, m.m1)), interval '1 day') g
         where app.home_on(x.id, g::date) = unrated.rid and extract(isodow from g)::smallint = any (coalesce(app.wd_on(x.id, g::date, x.work_days), '{1,2,3,4,5}'::smallint[]))
           and app.salary_day_factor(x.id, g::date) > 0 group by 1)
  select x.id, x.full_name, least(h.f, s.f), coalesce(h.n, 0), coalesce(s.n, 0), fr.effective_from
    from home x left join h on h.person_id = x.id left join s on s.person_id = x.id left join fr on fr.id = x.id
   where h.person_id is not null or s.person_id is not null order by x.full_name
$function$;
revoke execute on function app.unrated(uuid, date) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.payroll_warnings(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb; base jsonb;
begin
  j := app.rules_at(m1);
  -- the month is worked out once and used by every list below (round 43)
  select coalesce(jsonb_agg(jsonb_build_object('person_id', x.person_id, 'full_name', x.full_name, 'hourly_rate', x.hourly_rate, 'monthly_gross', x.monthly_gross)), '[]'::jsonb) into base from app.payroll_month_live(rid, m0) x;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric));
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name), '[]'::jsonb) into ended
    from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('salaried_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.n) order by y.full_name), '[]'::jsonb) from (
      select x.person_id, x.full_name, count(distinct d.day) as n
        from (select distinct b.person_id, b.full_name from jsonb_to_recordset(base) as b(person_id uuid, full_name text, monthly_gross numeric) where b.monthly_gross is not null) x
        join lateral (select s.work_date as day from public.shifts s where s.person_id = x.person_id and s.kind = 'work' and s.work_date between m0 and m1
                      union select h.work_date from public.hours h where h.person_id = x.person_id and h.no_show and h.work_date between m0 and m1) d
          on d.day < app.business_day()
       where not exists (select 1 from public.hours h where h.person_id = x.person_id and h.work_date = d.day and not coalesce(h.no_show, false))
         and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and d.day between q.start_date and q.end_date)
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'unrated', (select coalesce(jsonb_agg(to_jsonb(u)), '[]'::jsonb) from app.unrated(rid, m0) u), 'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare oc record; m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; missing text; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if exists (select 1 from public.payroll_closes x where x.restaurant_id = rid and x.month = m0) then
    raise exception 'This month is already closed for payroll' using errcode = '23514';
  end if;
  if m1 >= (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'The month has not ended yet' using errcode = '23514';
  end if;
  -- a week that runs into next month and has not ended yet cannot lock; its days in this month must be clean instead
  select min(w::date) into not_ended from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where w::date + 6 >= (now() at time zone 'Europe/Belgrade')::date
     and not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and (exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and not coalesce(h.no_show, false)
                   and h.work_date between greatest(w::date, m0) and m1)
          or exists (select 1 from public.clock_entries c where c.restaurant_id = rid and c.out_at is null
                   and c.work_date between greatest(w::date, m0) and m1));
  select p.full_name, r.name as rname, c.work_date into oc
    from public.clock_entries c join public.people p on p.id = c.person_id join public.restaurants r on r.id = c.restaurant_id
   where c.out_at is null and c.work_date between m0 and m1 and app.home_on(c.person_id, c.work_date) = rid
   order by c.work_date limit 1;
  if oc.full_name is not null then
    raise exception '% is still clocked in at % since %. Clock them out on End of day there first', oc.full_name, oc.rname, to_char(oc.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
  if not_ended is not null then
    raise exception 'The week of % has not ended yet and has hours to confirm or someone clocked in on days in this month. Sort them on End of day first',
      to_char(not_ended, 'DD.MM.') using errcode = '23514';
  end if;
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1), m1, interval '7 days') w
   where not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
     and w::date + 6 < (now() at time zone 'Europe/Belgrade')::date
     and exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if open_weeks > 0 then
    raise exception '% week(s) with hours in this month still have hours to confirm or someone clocked in. Sort them on End of day first', open_weeks using errcode = '23514';
  end if;
  -- hours this restaurant's people worked elsewhere count too: those weeks must be locked as well
  select count(*) into open_weeks from (
    select distinct h.restaurant_id, h.work_date - (extract(isodow from h.work_date)::int - 1) as wk
    from public.hours h join public.people p on p.id = h.person_id
    where p.restaurant_id = rid and h.restaurant_id <> rid and h.work_date between m0 and (m0 + interval '1 month - 1 day')::date) x
   where not exists (select 1 from public.rota_weeks w where w.restaurant_id = x.restaurant_id and w.week_start = x.wk and w.status = 'locked');
  if open_weeks > 0 then
    raise exception '% week(s) where your people covered at another restaurant are not locked yet. Ask that restaurant to lock them first', open_weeks using errcode = '23514';
  end if;
  select string_agg(l.full_name || ' (' || to_char(l.work_date, 'DD.MM.YYYY') || ', ' || l.restaurant || ')', ', ') into missing from app.late_unconfirmed(rid, m0) l;
  if missing is not null then
    raise exception 'Hours corrected after an earlier month was closed still wait to be confirmed: %. Confirm them on End of day first', missing using errcode = '23514';
  end if;
  -- fresh board P1 (decision 2): every person in the file has a šifra before the month closes
  select string_agg(distinct x.full_name, ', ' order by x.full_name) into missing
    from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id
   where nullif(trim(p.payroll_no), '') is null and not coalesce(p.agency, false);
  if missing is not null then
    raise exception 'Payroll numbers (šifra) are missing for: %. Group HR adds them on each person''s page, then close the month', missing
      using errcode = '23514';
  end if;
  -- nobody's confirmed hours or salary days are closed at 0 because the first rate starts later (round 68)
  select string_agg(u.name || ' (' || to_char(u.first_day, 'DD.MM.YYYY') || ')', ', ') into missing from app.unrated(rid, m0) u;
  if missing is not null then
    raise exception 'Days worked before the first pay rate would be paid 0: %. Add a pay rate from that day on their page and have it approved, then close the month', missing
      using errcode = '23514';
  end if;
  -- the corrections this month's file carries are frozen with it
  insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, full_name, employer_id, hours, night_hours,
         holiday_hours, overtime_hours, leave_days, paid_leave_days, sick_days, unpaid_days, cost, sick_fund_days, injury_days)
  select rid, a.for_month, m0, a.person_id, a.full_name, a.employer_id, a.hours, a.night_hours, a.holiday_hours, a.overtime_hours,
         a.leave_days, a.paid_leave_days, a.sick_days, a.unpaid_days, a.cost, a.sick_fund_days, a.injury_days
  from app.payroll_adj_calc(rid, m0) a
  on conflict do nothing;
  update public.payroll_adjustments_sent x set spells_json = (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from app.adj_spells_calc(rid, m0) s
           where s.person_id = x.person_id and s.for_month = x.for_month)
   where x.restaurant_id = rid and x.reported_in = m0;
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  -- the figures as they are now: what the closed month shows and exports from now on
  insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select rid, m0, coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) from app.payroll_month_live(rid, m0) x
  on conflict (restaurant_id, month) do nothing;
  perform app.payroll_freeze(rid, m0);
  -- last days recorded after an earlier month closed go out once, with this month (round 40)
  update public.payroll_snapshots s set leavers_json = (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_leavers_calc(rid, m0) l)
   where s.restaurant_id = rid and s.month = m0;
  perform app.reward_freeze(rid, m0);
  return jsonb_build_object('restaurant_id', rid, 'month', m0) || app.payroll_warnings(rid, m0);
end $function$;
-- the first rate may start in a locked week (the days have no rate yet), as long as payroll for that month is open
CREATE OR REPLACE FUNCTION app.guard_pay_rates()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op <> 'DELETE' and new.hourly_rate > 5000 and (tg_op = 'INSERT' or new.hourly_rate is distinct from old.hourly_rate) then
    raise exception 'An hourly rate over 5,000 RSD is not accepted: for a monthly salary choose a monthly amount' using errcode = '23514';
  end if;
  if not app.is_owner() then
    if coalesce(new.person_id, old.person_id) = app.me() then
      raise exception 'You cannot set your own pay. HR or the owner does it' using errcode = '42501';
    end if;
    if app.person_rank(coalesce(new.person_id, old.person_id)) >= app.my_rank(coalesce(new.restaurant_id, old.restaurant_id)) then
      raise exception 'You cannot set pay for someone at your level or above' using errcode = '42501';
    end if;
  end if;
  select max(w.week_start) + 6 into last_locked from public.rota_weeks w
   where w.restaurant_id = coalesce(new.restaurant_id, old.restaurant_id) and w.status = 'locked';
  if last_locked is not null and tg_op <> 'DELETE' and (tg_op = 'INSERT' or old.status <> 'approved')
     and not exists (select 1 from public.pay_rates x where x.person_id = new.person_id and x.status = 'approved' and x.effective_from <= new.effective_from)
     and not exists (select 1 from public.payroll_closes c where c.restaurant_id in (new.restaurant_id, app.home_on(new.person_id, new.effective_from)) and c.month >= date_trunc('month', new.effective_from)::date) then
    last_locked := null;
  end if;
  if last_locked is not null and not (tg_op = 'UPDATE' and old.status = 'pending' and new.status in ('approved', 'rejected')
       and row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
           is not distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross)) and (
       (tg_op <> 'INSERT' and old.effective_from <= last_locked and old.status = 'approved')
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    if old.status = 'approved' and not app.is_group_hr() then
      raise exception 'An approved rate is removed by group HR' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.set_by := app.me();
    new.set_at := now();
    -- every new rate waits for a second person (group HR or owner) to approve it
    new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    if not (app.is_group_hr() or app.is_owner()) then new.import_id := null; end if;
    return new;
  end if;
  -- round 60: a rate that was turned down can be asked again for the same day, with a new figure
  if old.status = 'rejected' and new.status = 'rejected' then
    new.status := 'pending'; new.set_by := app.me(); new.set_at := now(); new.approved_by := null; new.approved_at := null; new.import_id := null;
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  new.import_id := old.import_id;
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    new.status := 'pending';
    new.set_by := app.me(); new.set_at := now();
    new.import_id := null;
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' or new.status not in ('approved', 'rejected') then
      raise exception 'Only a waiting rate can be approved or turned down' using errcode = '42501';
    end if;
    if not app.is_group_hr() then
      raise exception 'Group HR approves pay rates' using errcode = '42501';
    end if;
    if old.set_by = app.me() then
      raise exception 'Someone else must approve a rate you asked for' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can approve their pay' using errcode = '42501';
    end if;
    new.approved_by := app.me(); new.approved_at := now();
  else
    new.approved_by := old.approved_by; new.approved_at := old.approved_at;
  end if;
  return new;
end $function$;
-- 2. clocked in again right after a clock-out: the second row starts where the first one ends
create or replace function app.clocked_before(pid uuid, d date, local_in timestamp, pay_in timestamp, out hid uuid, out until timestamp, out paid numeric) language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select h.id, h.end_at, round(((extract(epoch from (h.end_at - h.start_at)) / 60 - coalesce(h.break_min, 0)) / 60)::numeric, 2) from public.hours h
   where h.person_id = pid and h.work_date between d - 1 and d and not coalesce(h.no_show, false) and h.clock_out <= local_in + interval '1 minute'
     and h.start_at <= local_in + interval '15 minutes' and h.end_at > pay_in
   order by h.end_at desc limit 1
$function$;
revoke execute on function app.clocked_before(uuid, date, timestamp, timestamp) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric, photo text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
  sh record; pay_in timestamp; pay_out timestamp; why text; brk int; cb record;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('clock:' || pid::text));   -- two taps at once make one entry
  select * into r from public.restaurants where id = rid and active;
  if r is null or (not app.is_member(rid) and not (act = 'out' and exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.out_at is null))) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if act = 'in' then
    if exists (select 1 from public.people p where p.id = pid and p.hr_pending) then
      raise exception 'You cannot clock in yet: group HR has not confirmed you as a new starter. Ask your manager to get group HR or an owner to press Done for you' using errcode = '42501';
    end if;
    why := app.starter_block(pid);
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.contract_block(pid, app.business_day());
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.clock_night_block(pid, rid);
    if why is not null then
      raise exception 'You cannot clock in now: %', why using errcode = '42501';
    end if;
    if exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved'
                and (now() at time zone 'Europe/Belgrade')::date between q.start_date and q.end_date
                and (q.kind = 'maternity' or (q.kind = 'sick' and (now() at time zone 'Europe/Belgrade')::date > q.start_date))) then
      raise exception 'You are on sick leave or maternity leave today. If you are back, ask a manager (sick leave) or HR (maternity leave) to end it on your page, then clock in' using errcode = '23514';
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
    -- fresh board A: a restaurant can ask for a photo at clock-in
    if r.clock_photo and app.home_on(pid, bd) is distinct from rid
       and not exists (select 1 from public.photo_notices n where n.person_id = pid and n.restaurant_id = rid) then
      raise exception 'Read the clock-in photo notice of this restaurant first' using errcode = '23514';
    end if;
    if r.clock_photo and photo is null then
      return jsonb_build_object('status', 'photo_needed');
    end if;
    if photo is not null and (photo not like rid::text || '/' || pid::text || '/%' or not app.storage_has('clock-photos', photo)) then
      raise exception 'That photo was not uploaded. Take it again' using errcode = '23514';
    end if;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m, in_photo)
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)), photo);
    -- marked as a no-show but here after all: the absence goes, the clock-out writes the worked hours
    perform set_config('app.clocking', 'on', true);
    update public.hours set no_show = false, confirmed_by = null, confirmed_at = null
     where person_id = pid and restaurant_id = rid and work_date = bd and no_show;
    perform set_config('app.clocking', 'off', true);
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
    select * into cb from app.clocked_before(pid, e.work_date, local_in, pay_in);
    if cb.until >= pay_out then
      update public.clock_entries set hours_id = cb.hid where id = e.id;
      return jsonb_build_object('status', 'out', 'at', now(), 'hours', cb.paid);
    end if;
    pay_in := coalesce(cb.until, pay_in);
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
             hand_made = false, edited_by = null, editors = '{}',
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start)
      values (rid, pid, e.work_date, pay_in, pay_out, brk, 'clock', local_in, local_out, sh.start_at)
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock', no_show = false,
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
CREATE OR REPLACE FUNCTION public.forgot_clock_out(entry uuid, out_local timestamp without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int; cb record;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null or e.person_id is distinct from app.me() then raise exception 'This clock-in is not yours' using errcode = '42501'; end if;
  if e.out_at is not null then raise exception 'You are already clocked out' using errcode = 'P0001'; end if;
  if e.in_at <= now() - interval '3 days' then raise exception 'This clock-in is too old. Ask your manager to close it' using errcode = 'P0001'; end if;
  select * into r from public.restaurants where id = e.restaurant_id;
  local_in := date_trunc('minute', e.in_at at time zone r.timezone);
  local_out := date_trunc('minute', out_local);
  if local_out is null or local_out <= local_in then
    raise exception 'The time you left must be after your clock-in at %', to_char(local_in, 'HH24:MI') using errcode = '22023';
  end if;
  if local_out > local_in + interval '16 hours' then raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023'; end if;
  if local_out > (now() at time zone r.timezone) then raise exception 'The time cannot be in the future' using errcode = '22023'; end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone, closed_by = app.me(), closed_at = now(), out_told = true where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  select * into cb from app.clocked_before(e.person_id, e.work_date, local_in, pay_in);
  if cb.until >= pay_out then
    update public.clock_entries set hours_id = cb.hid where id = e.id;
    return jsonb_build_object('status', 'out', 'hours_id', cb.hid);
  end if;
  pay_in := coalesce(cb.until, pay_in);
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  perform set_config('app.clock_close', 'on', true);
  -- hours filled from the rota (no clock) for this shift: the told time replaces them
  delete from public.hours x where x.person_id = e.person_id and x.work_date = e.work_date and x.clock_in is null and not x.no_show
     and x.confirmed_by is null and x.start_at < pay_out and x.end_at > pay_in;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          format('Forgot to clock out: said they left at %s (told %s)', to_char(local_out, 'HH24:MI'), to_char(now() at time zone r.timezone, 'DD.MM. HH24:MI')))
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, note = excluded.note, confirmed_by = null, confirmed_at = null
  returning id into hid;
  update public.hours set hand_made = true, edited_by = e.person_id,
         editors = (select array_agg(distinct x) from unnest(editors || e.person_id) x) where id = hid;
  perform set_config('app.clock_close', 'off', true);
  update public.clock_entries set hours_id = hid where id = e.id;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'forgot_out', e.id::text, 'Forgot to clock out',
         format('%s forgot to clock out on %s and says they left at %s. Check the hours.', (select full_name from public.people where id = e.person_id),
                to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI')),
         'Zaboravljena odjava',
         format('%s je zaboravio/la da se odjavi %s i kaže da je otišao/la u %s. Proveri sate.', (select full_name from public.people where id = e.person_id),
                to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI')),
         '#/end?r=' || e.restaurant_id || '&d=' || e.work_date || '&at=hours'
    from public.role_assignments ra
   where ra.restaurant_id = e.restaurant_id and ra.role in ('gm', 'manager')
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> e.person_id
  on conflict do nothing;
  return jsonb_build_object('status', 'out', 'hours_id', hid);
end $function$;
CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int; cb record;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null then raise exception 'This clock-in is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if not (app.can(e.restaurant_id, 'hours', 2) or app.is_shift_lead(e.restaurant_id) or app.is_group_hr()) then
    raise exception 'Only a manager of this restaurant can clock someone out' using errcode = '42501';
  end if;
  if e.person_id = app.me() then
    raise exception 'Another manager closes your own clock-in' using errcode = '42501';
  end if;
  if e.out_at is not null then raise exception 'This person is already clocked out' using errcode = 'P0001'; end if;
  select * into r from public.restaurants where id = e.restaurant_id;
  local_in := date_trunc('minute', e.in_at at time zone r.timezone);
  local_out := date_trunc('minute', out_local);
  if local_out is null or local_out <= local_in then
    raise exception 'The clock-out time must be after the clock-in at %', to_char(local_in, 'HH24:MI') using errcode = '22023';
  end if;
  if local_out > local_in + interval '16 hours' and app.law('max16', e.restaurant_id) then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone, closed_by = app.me(), closed_at = now() where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  select * into cb from app.clocked_before(e.person_id, e.work_date, local_in, pay_in);
  if cb.until >= pay_out then
    update public.clock_entries set hours_id = cb.hid where id = e.id;
    return jsonb_build_object('status', 'out', 'hours_id', cb.hid, 'hours', cb.paid);
  end if;
  pay_in := coalesce(cb.until, pay_in);
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  perform set_config('app.clock_close', 'on', true);
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          format('Clocked out afterwards by %s (%s), %s', coalesce((select full_name from public.people where id = app.me()), 'a manager'),
                 case when app.can(e.restaurant_id, 'hours', 2) or app.is_group_hr() then 'manager' else 'shift lead' end,
                 to_char(now() at time zone r.timezone, 'DD.MM. HH24:MI')))
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  update public.hours set hand_made = true, edited_by = app.me(),
         editors = (select array_agg(distinct x) from unnest(editors || app.me()) x) where id = hid;
  perform app.notify(e.person_id, 'hours_changed', hid::text || ':o',
    'Your clock-out was typed for you', format('%s: out at %s, typed by %s. Open My hours and ask to fix if it is wrong.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'a manager')),
    'Odjavu je neko upisao za tebe', format('%s: odjava u %s, upisao/la %s. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'menadžer')),
    '#/myhours');
  perform set_config('app.clock_close', 'off', true);
  -- a shift lead or another manager closing someone's clock-in: the GM hears about it
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'clocked_out_by', e.id::text, 'Clocked out by someone else',
         format('%s clocked %s out at %s (clocked in %s). Check the hours.', coalesce((select full_name from public.people where id = app.me()), 'Someone'),
                (select full_name from public.people where id = e.person_id), to_char(local_out, 'HH24:MI'), to_char(local_in, 'HH24:MI')),
         'Odjavio/la ga je neko drugi',
         format('%s je odjavio/la osobu %s u %s (prijava u %s). Proveri sate.', coalesce((select full_name from public.people where id = app.me()), 'Neko'),
                (select full_name from public.people where id = e.person_id), to_char(local_out, 'HH24:MI'), to_char(local_in, 'HH24:MI')),
         '#/end?r=' || e.restaurant_id || '&d=' || e.work_date || '&at=hours'
    from public.role_assignments ra
   where ra.restaurant_id = e.restaurant_id and ra.role = 'gm'
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
  on conflict do nothing;
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $function$;
-- 3. a locked week can be reopened: the rules of the day were checked when it was published
CREATE OR REPLACE FUNCTION app.guard_publish_legal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare bad record;
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status = 'draft') then
    select x.*, p.full_name into bad from (
      select sh.person_id, sh.work_date, app.shift_legal_block(sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min, sh.id) as why
      from public.shifts sh where sh.restaurant_id = new.restaurant_id and sh.kind = 'work'
        and sh.work_date between new.week_start and new.week_start + 6) x
      join public.people p on p.id = x.person_id
     where x.why is not null limit 1;
    if bad.person_id is not null then
      raise exception 'This week cannot be published: % on %: %. Change that shift first', bad.full_name, to_char(bad.work_date, 'DD.MM.'), bad.why using errcode = '23514';
    end if;
  end if;
  return new;
end $function$;
-- 4. a manager of the kitchen or the bar writes its procedures and tests, like a ticked lead; the GM still publishes
create or replace function app.sop_depts() returns table(rid uuid, dep uuid) language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select l.rid, l.dep from app.lead_dept() l where l.dep is not null
  union
  select p.restaurant_id, p.department_id from public.people p join public.role_assignments ra on ra.person_id = p.id and ra.restaurant_id = p.restaurant_id and ra.role::text = 'manager' and app.role_live(ra)
   where p.id = app.me() and p.department_id is not null and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
$function$;
revoke execute on function app.sop_depts() from public, anon;
grant execute on function app.sop_depts() to authenticated;
CREATE OR REPLACE FUNCTION app.sop_editor()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(app.is_group_hr() or app.is_owner()
    or exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and app.is_gm(ra.restaurant_id))
    or exists (select 1 from app.sop_depts() l join public.departments dp on dp.id = l.dep
                where dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')), false)
$function$;
CREATE OR REPLACE FUNCTION app.sop_may_draft(d text, rids uuid[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.sop_may_publish(rids) or coalesce(d in ('kitchen', 'bar') and cardinality(rids) = 1 and exists (
    select 1 from app.sop_depts() l join public.departments dp on dp.id = l.dep
     where l.rid = rids[1] and dp.name ~* app.dept_re(d)), false)
$function$;
CREATE OR REPLACE FUNCTION public.sop_editor_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare g boolean := app.is_group_hr() or app.is_owner(); l record; gm_of uuid[]; mine uuid[]; depts text[];
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  select x.rid, x.dep into l from app.sop_depts() x join public.departments dp on dp.id = x.dep order by (dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')) desc limit 1;
  select coalesce(array_agg(r.id), '{}') into gm_of from public.restaurants r where r.active and app.is_gm(r.id);
  if g or cardinality(gm_of) > 0 then
    depts := '{kitchen,bar,floor,stewarding,management,all}';
    mine := case when g then array(select id from public.restaurants where active) else gm_of end;
  else
    select coalesce(array_agg(d), '{}') into depts from unnest('{kitchen,bar}'::text[]) d
      where exists (select 1 from public.departments dp where dp.id = l.dep and dp.name ~* app.dept_re(d));
    mine := array[l.rid];
  end if;
  return jsonb_build_object('group', g, 'depts', to_jsonb(depts),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb)
                      from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(n order by n), '[]'::jsonb) from (
        select distinct on (lower(n)) n from (
          select btrim(name) as n from public.positions where restaurant_id = any (mine)
          union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null
                  and (end_date is null or end_date >= app.task_today())) z
        where n <> '' order by lower(n), n) y),
    'owners', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name) order by p.full_name, p.id), '[]'::jsonb) from public.people p
                where not p.is_system and (p.end_date is null or p.end_date >= app.task_today())
                  and (p.id = app.me() or (p.restaurant_id = any (mine) and p.lead_department is not null)
                       or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)
                                   and (ra.role::text = 'group_hr' or (ra.role::text = 'gm' and ra.restaurant_id = any (mine)))))));
end $function$;
commit;
