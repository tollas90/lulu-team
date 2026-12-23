-- Board round 45 (23 Dec).
-- 1 A person lent for a day (or moved since) keeps that day: their hours there can be confirmed, corrected and filled from the rota afterwards,
--   and a person lent from a later day can be planned on it. The check looks at the day of the shift, not at today.
-- 2 The same person can be lent to the same restaurant again: the finished loan is used again for the new day.
-- 3 Who may not write a week, a close, a budget or a pay rate is refused before the checks speak, so no names or facts come back.
-- 4 A corrected day of a closed month that still waits to be confirmed is not sent to the payroll provider as minus hours: the correction waits
--   for the confirmation, the payroll page names it and the next month does not close without it.
-- No existing row is changed by this migration.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000211'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000211 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.works_on(pid uuid, rid uuid, d date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.home_on(pid, d) = rid
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid
                   and (ra.valid_from is null or ra.valid_from <= d) and (ra.valid_until is null or ra.valid_until >= d))
      -- a loan that was used again for a later day: the shift or the clock on that day says they worked here
      or exists (select 1 from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = d and s.kind = 'work')
      or exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.work_date = d)
$function$;

-- the same rows as before, with the day of the hours instead of today
alter policy manager_write_ins on public.hours with check (((restaurant_id = ANY ((select app.can_ids('hours'::text, 2))::uuid[])) AND (app.works_on(person_id, restaurant_id, work_date) or app.works_at(person_id, restaurant_id)) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY ((select app.can_ids('payroll'::text, 2))::uuid[])))));
alter policy manager_write_upd on public.hours with check (((restaurant_id = ANY ((select app.can_ids('hours'::text, 2))::uuid[])) AND (app.works_on(person_id, restaurant_id, work_date) or app.works_at(person_id, restaurant_id)) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY ((select app.can_ids('payroll'::text, 2))::uuid[])))));

CREATE OR REPLACE FUNCTION app.may_write_first()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare may boolean; here boolean;
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.restaurant_id = old.restaurant_id then return new; end if;
  if tg_table_name = 'requests' then
    if new.person_id = app.me() then return new; end if;
    may := new.restaurant_id = any (app.can_ids('rota_edit', 2));
  elsif tg_table_name = 'shifts' then may := app.rota_edit_ok(new.restaurant_id, new.department_id);
  elsif tg_table_name = 'hours' then may := new.restaurant_id = any (app.can_ids('hours', 2));
  elsif tg_table_name = 'pay_rates' then may := new.restaurant_id = any (app.can_ids('pay', 2)) or app.is_group_hr();
  else may := new.restaurant_id = any (app.can_ids('hours', 2)) or new.restaurant_id = any (app.can_ids('payroll', 1));
  end if;
  if may is not true then raise exception 'new row violates row-level security policy for table "%"', tg_table_name using errcode = '42501'; end if;
  if tg_table_name in ('shifts', 'hours') then here := app.works_on(new.person_id, new.restaurant_id, new.work_date) or app.works_at(new.person_id, new.restaurant_id);
  else here := app.works_at(new.person_id, new.restaurant_id);
  end if;
  -- lent here before: may be planned again, as until now; a pay item follows the home restaurant on its date
  if not coalesce(here, false) and tg_table_name = 'shifts' then
    here := exists (select 1 from public.shifts s where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id);
  elsif not coalesce(here, false) and tg_table_name = 'pay_changes' then
    here := app.home_on(new.person_id, new.effective_date) = new.restaurant_id;
  elsif not coalesce(here, false) and tg_table_name = 'pay_rates' then
    here := app.home_on(new.person_id, new.effective_from) = new.restaurant_id;
  end if;
  if here is not true then raise exception 'This person does not work at this restaurant.' using errcode = '42501'; end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.rota_guests(rid uuid, week date)
 RETURNS TABLE(id uuid, full_name text, department_id uuid, end_date date, job_title text, home text, valid_until date)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, p.full_name,
         (select s.department_id from public.shifts s where s.person_id = p.id and s.restaurant_id = rid
            and s.work_date between week and week + 6 and s.department_id is not null order by s.work_date limit 1),
         least(p.end_date, x.until), p.job_title, h.name, x.until
  from public.people p
  join public.restaurants h on h.id = p.restaurant_id
  cross join lateral (
    (select ra.valid_until as until from public.role_assignments ra
      where ra.person_id = p.id and ra.restaurant_id = rid and ra.role = 'staff'
        and coalesce(ra.valid_from, week) <= week + 6 and (ra.valid_until is null or ra.valid_until >= week) limit 1)
    union all
    -- lent that week, the loan was used again for a later day since: the week still shows them
    (select max(s.work_date) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date between week and week + 6
      having max(s.work_date) is not null)
    limit 1) x
  where p.restaurant_id <> rid and not p.off_rota
    and (p.end_date is null or p.end_date >= week)
    and app.can(rid, 'rota_view', 2)
$function$;

-- 2 -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.answer_borrow(aid uuid, yes boolean, why text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare b record; o record; p record; here text; sid uuid;
begin
  select * into b from public.borrow_asks where id = aid for update;
  if b is null or b.answer is not null then raise exception 'This ask has already been answered' using errcode = '23505'; end if;
  if app.my_rank(b.from_restaurant) < app.role_rank('gm') or b.person_id = app.me() then
    raise exception 'Only the GM of their restaurant can answer' using errcode = '42501';
  end if;
  select * into o from public.open_shifts where id = b.open_shift_id for update;
  select * into p from public.people where id = b.person_id;
  select name into here from public.restaurants where id = b.to_restaurant;
  if not yes then
    update public.borrow_asks set answer = 'no', answer_note = nullif(trim(coalesce(why, '')), ''), answered_by = app.me(), answered_at = now() where id = aid;
    perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: no',
      format('%s cannot come to %s on %s%s', p.full_name, here, app.day_en(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')),
      'Ispomoć: ne',
      format('%s ne može da dođe u %s %s%s', p.full_name, here, app.day_sr(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')), '#/');
    return 'no';
  end if;
  if o.filled_at is not null then
    update public.borrow_asks set answer = 'gone', answered_by = app.me(), answered_at = now() where id = aid;
    return 'gone';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = b.person_id and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
    raise exception '% already has a shift at that time', p.full_name using errcode = '23505';
  end if;
  -- lent for that day only, the same way a GM lends a person on their page (app.can_lend)
  if not app.works_on(b.person_id, b.to_restaurant, o.work_date) then
    -- one loan row per person and restaurant: a finished one takes the new day, one still open is made longer
    update public.role_assignments ra
       set valid_from = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_from is null then null else least(ra.valid_from, o.work_date) end,
           valid_until = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_until is null then null else greatest(ra.valid_until, o.work_date) end
     where ra.person_id = b.person_id and ra.role = 'staff' and ra.restaurant_id = b.to_restaurant and ra.edits_rota_department is null;
    if not found then
      insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
      values (b.person_id, 'staff', b.to_restaurant, o.work_date, o.work_date);
    end if;
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, b.person_id, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = b.person_id, filled_at = now() where id = o.id;
  update public.borrow_asks set answer = 'yes', answered_by = app.me(), answered_at = now() where id = aid;
  update public.borrow_asks set answer = 'gone', answered_at = now() where open_shift_id = o.id and answer is null;
  perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: yes',
    format('%s comes to %s on %s, %s-%s. The shift is on your rota.', p.full_name, here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Ispomoć: da',
    format('%s dolazi u %s %s, %s-%s. Smena je u tvom rasporedu.', p.full_name, here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/rota');
  perform app.notify(b.person_id, 'shift', 'borrow:' || aid::text, 'Extra shift at ' || here,
    format('You work at %s on %s, %s-%s.', here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Dodatna smena: ' || here,
    format('Radiš u restoranu %s %s, %s-%s.', here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/');
  return 'yes';
end $function$;

-- 3 -------------------------------------------------------------------------------------------------------------
-- As app.may_write_first, for rows that belong to a restaurant and not to a person. Not security definer on purpose.
create or replace function app.may_write_here() returns trigger
language plpgsql set search_path = public, pg_temp as $$
declare may boolean;
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'UPDATE' and new.restaurant_id = old.restaurant_id then return new; end if;
  if tg_table_name = 'rota_weeks' then may := new.restaurant_id = any (app.can_ids('rota_edit', 2)) or app.is_group_hr();
  elsif tg_table_name = 'daily_closes' then may := new.restaurant_id = any (app.can_ids('end_of_day', 2)) or app.is_group_hr();
  else may := new.restaurant_id = any (app.can_ids('sales', 2)) or new.restaurant_id = any (app.can_ids('payroll', 2));
  end if;
  if may is not true then raise exception 'new row violates row-level security policy for table "%"', tg_table_name using errcode = '42501'; end if;
  return new;
end $$;
create or replace trigger aa_may_write_first before insert or update of restaurant_id on public.rota_weeks for each row execute function app.may_write_here();
create or replace trigger aa_may_write_first before insert or update of restaurant_id on public.daily_closes for each row execute function app.may_write_here();
create or replace trigger aa_may_write_first before insert or update of restaurant_id on public.restaurant_budgets for each row execute function app.may_write_here();
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id on public.pay_rates for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id on public.requests for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id on public.shifts for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id on public.hours for each row execute function app.may_write_first();
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id on public.pay_changes for each row execute function app.may_write_first();

-- 4 -------------------------------------------------------------------------------------------------------------
-- Hours of a month already closed that wait to be confirmed again, for this restaurant's own people, wherever they worked.
create or replace function app.late_unconfirmed(rid uuid, p_month date)
returns table (person_id uuid, full_name text, work_date date, restaurant_id uuid, restaurant text)
language sql stable security definer set search_path = public, pg_temp as $$
  with open as materialized (
    select h.person_id, h.work_date, h.restaurant_id from public.hours h
     where h.confirmed_by is null and not coalesce(h.no_show, false)
       and h.work_date >= (date_trunc('month', p_month) - interval '6 months')::date and h.work_date < date_trunc('month', p_month)::date
       and exists (select 1 from public.payroll_snapshots s where s.restaurant_id = rid and s.month = date_trunc('month', h.work_date)::date))
  select o.person_id, p.full_name, o.work_date, o.restaurant_id, r.name
    from open o join public.people p on p.id = o.person_id join public.restaurants r on r.id = o.restaurant_id
   where app.home_on(o.person_id, o.work_date) = rid
   order by o.work_date, p.full_name
$$;
revoke all on function app.late_unconfirmed(uuid, date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.payroll_adj_calc(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, full_name text, employer_id uuid, for_month date, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, sick_fund_days integer, injury_days integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; c record;
begin
  for c in select s.month, s.rows_json from public.payroll_snapshots s
            where s.restaurant_id = rid and s.month < m0 and s.month >= (m0 - interval '6 months')::date order by s.month loop
    return query
    with o as (select * from jsonb_populate_recordset(null::app.payroll_row, c.rows_json)),
         n as (select * from app.payroll_month_live(rid, c.month)),
         sent as (select x.person_id, sum(x.hours) hours, sum(x.night_hours) night_hours, sum(x.holiday_hours) holiday_hours,
                         sum(x.overtime_hours) overtime_hours, sum(x.leave_days)::int leave_days, sum(x.paid_leave_days)::int paid_leave_days,
                         sum(x.sick_days)::int sick_days, sum(x.unpaid_days)::int unpaid_days, sum(x.cost) cost,
                         coalesce(sum(x.sick_fund_days), 0)::int sick_fund_days, coalesce(sum(x.injury_days), 0)::int injury_days
                  from public.payroll_adjustments_sent x where x.restaurant_id = rid and x.for_month = c.month and x.reported_in < m0
                  group by x.person_id),
         d as (
           select coalesce(n.person_id, o.person_id) as pid, coalesce(n.full_name, o.full_name) as nm, coalesce(n.employer_id, o.employer_id) as emp,
                  coalesce(n.hours, 0) - coalesce(o.hours, 0) - coalesce(s.hours, 0) as h,
                  coalesce(n.night_hours, 0) - coalesce(o.night_hours, 0) - coalesce(s.night_hours, 0) as nh,
                  coalesce(n.holiday_hours, 0) - coalesce(o.holiday_hours, 0) - coalesce(s.holiday_hours, 0) as hh,
                  coalesce(n.overtime_hours, 0) - coalesce(o.overtime_hours, 0) - coalesce(s.overtime_hours, 0) as oh,
                  coalesce(n.leave_days, 0) - coalesce(o.leave_days, 0) - coalesce(s.leave_days, 0) as ld,
                  coalesce(n.paid_leave_days, 0) - coalesce(o.paid_leave_days, 0) - coalesce(s.paid_leave_days, 0) as pd,
                  coalesce(n.sick_days, 0) - coalesce(o.sick_days, 0) - coalesce(s.sick_days, 0) as sd,
                  coalesce(n.unpaid_days, 0) - coalesce(o.unpaid_days, 0) - coalesce(s.unpaid_days, 0) as ud,
                  round(coalesce(n.cost, 0) - coalesce(o.cost, 0) - coalesce(s.cost, 0), 2) as co,
                  coalesce(n.sick_fund_days, 0) - coalesce(o.sick_fund_days, 0) - coalesce(s.sick_fund_days, 0) as fd,
                  coalesce(n.injury_days, 0) - coalesce(o.injury_days, 0) - coalesce(s.injury_days, 0) as idd
           from n full join o on o.person_id = n.person_id
           left join sent s on s.person_id = coalesce(n.person_id, o.person_id))
    select d.pid, d.nm, d.emp, c.month, d.h, d.nh, d.hh, d.oh, d.ld, d.pd, d.sd, d.ud, d.co, d.fd, d.idd
    from d where not exists (select 1 from app.late_unconfirmed(rid, m0) w where w.person_id = d.pid and date_trunc('month', w.work_date)::date = c.month)
      and (d.h <> 0 or d.nh <> 0 or d.hh <> 0 or d.oh <> 0 or d.ld <> 0 or d.pd <> 0 or d.sd <> 0 or d.ud <> 0 or d.co <> 0 or d.fd <> 0 or d.idd <> 0);
  end loop;
end $function$;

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
  return jsonb_build_object('late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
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

commit;
