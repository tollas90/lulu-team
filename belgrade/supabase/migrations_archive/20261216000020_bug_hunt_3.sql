-- Bug hunt 3 (15 Dec 2026): pay rates, pay items, cash, clock-out, speed, privacy, Serbian law.

-- Columns used further down
alter table public.people add column if not exists work_days smallint[] not null default '{1,2,3,4,5}';
alter table public.staff_pins add column if not exists must_change boolean not null default false;
alter table public.restaurants add column if not exists standard_float numeric(14,2) check (standard_float is null or standard_float >= 0);
alter table public.daily_closes add column if not exists float_reason text;

-- 1 Pay rates: nobody sets their own, and only for people below their level (owners excepted).
CREATE OR REPLACE FUNCTION app.guard_pay_rates()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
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
  if last_locked is not null and (
       (tg_op <> 'INSERT' and old.effective_from <= last_locked)
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  new.set_by := app.me();
  new.set_at := now();
  return new;
end $fn$;

-- 2 Labour by department: the restaurant list is worked out once, not again for every hours row (12 s -> 0.7 s at 20 restaurants).
CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and (app.is_manager(id) or app.is_hr(id))
  ),
  rids as (select array_agg(id) as a from r),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (array(select id from r)) and h2.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.department_id,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = hd.person_id and x.restaurant_id = hd.restaurant_id
                         and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
  ),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           sum(x.hours) filter (where x.confirmed_by is not null) as hours,
           coalesce(sum(x.hours) filter (where x.confirmed_by is null), 0) as unconfirmed,
           coalesce(sum(
             case when x.confirmed_by is null or x.rate_h is null then 0 else
               x.rate_h * (
                   case when x.monthly_gross is null then x.hours else 0 end
                 + x.night_hours   * coalesce((x.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + x.holiday_hours * coalesce((x.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(x.hours, x.wtd - coalesce((x.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((x.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when x.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost
    from rated x
    where x.work_date between d_from and d_to and x.restaurant_id = any (array(select id from r))
    group by 1, 2
  ),
  salaried as (
    select pr.restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(pr.restaurant_id)) * 12 / 365) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null
    where pr.restaurant_id = any (array(select id from r))
    group by 1, 2
  ),
  absence as (
    select q.restaurant_id, p.department_id,
           sum(case q.kind when 'sick' then coalesce((app.rules(q.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 else 1 end
               * coalesce(avgd.h, 8) * pr.hourly_rate * app.seniority(p.start_date, dd::date, app.rules(q.restaurant_id))) as cost
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                  where x.person_id = q.person_id and x.effective_from <= dd::date
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is null and pr.hourly_rate is not null
    left join lateral (select nullif(sum(h3.hours), 0) / 65.0 as h from public.hours_detail h3
                       where h3.person_id = q.person_id and h3.confirmed_by is not null
                         and h3.work_date between q.start_date - 91 and q.start_date - 1) avgd on true
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick')
      and q.restaurant_id = any (array(select id from r)) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and (q.kind <> 'sick' or dd::date < q.start_date + 30)   -- after day 30 the health fund (RFZO) pays
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0)) * (1 + (select contrib from g) / 100), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  order by r.name, d.section nulls last, d.sort_order nulls last, d.name;
end $fn$;

-- 3 Pay items: only for people of the restaurant they are filed under; amounts above zero;
--   the one-third limit by pay month (as payroll counts them), checked when HR approves, so a manager
--   cannot find someone's pay by trying amounts; disciplinary deductions at most 20% of base pay for 3 months (Art. 179a).
drop policy if exists manager_request on public.pay_changes;
create policy manager_request on public.pay_changes for insert to authenticated
  with check ((app.is_manager(restaurant_id) or app.is_hr(restaurant_id)) and app.works_at(person_id, restaurant_id)
              and requested_by = app.me() and status = 'pending' and decided_by is null);
drop policy if exists hr_decide on public.pay_changes;
create policy hr_decide on public.pay_changes for update to authenticated
  using (app.is_hr(restaurant_id) and requested_by <> app.me() and person_id <> app.me() and status = 'pending')
  with check (app.is_hr(restaurant_id) and app.works_at(person_id, restaurant_id) and requested_by <> app.me()
              and person_id <> app.me() and decided_by = app.me());
alter table public.pay_changes drop constraint if exists pay_changes_amount_positive;
alter table public.pay_changes add constraint pay_changes_amount_positive check (amount > 0 and (monthly_installment is null or monthly_installment > 0));

create or replace function app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric,
                                                       p_eff date, p_excl uuid, p_numbers boolean) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
declare pay numeric; per_month numeric; months int; worst numeric; m0 date := date_trunc('month', p_eff)::date;
begin
  if p_kind not in ('advance', 'loan', 'deduction') then return; end if;
  select coalesce(x.monthly_gross, x.hourly_rate * coalesce((app.rules(rid) ->> 'salaried_month_hours')::numeric, 173.33))
    into pay from public.pay_rates x
   where x.person_id = p_person and x.effective_from <= p_eff
   order by x.effective_from desc limit 1;
  if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
  per_month := least(p_amount, coalesce(p_inst, p_amount));
  months := greatest(1, ceil(p_amount / per_month)::int);
  if p_kind = 'deduction' and (per_month > pay * 0.2 or months > 3) then
    if p_numbers then
      raise exception 'A disciplinary deduction is at most 20%% of base pay (% RSD a month) for up to 3 months', round(pay * 0.2) using errcode = '23514';
    end if;
    raise exception 'A disciplinary deduction is at most 20%% of base pay for up to 3 months' using errcode = '23514';
  end if;
  -- the heaviest pay month while the new item runs (items count from the month they start, as payroll does)
  select max(per_month + coalesce((
           select sum(least(c.amount, coalesce(c.monthly_installment, c.amount))) from public.pay_changes c
            where c.person_id = p_person and c.id is distinct from p_excl and c.status in ('pending', 'approved')
              and c.kind in ('advance', 'loan', 'deduction', 'fine')
              and date_trunc('month', c.effective_date) <= m
              and date_trunc('month', c.effective_date) + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
    into worst
    from generate_series(m0, m0 + ((months - 1) * interval '1 month'), interval '1 month') m;
  if worst > pay / 3 then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
        round(worst), round(pay / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of pay. Spread them over more months' using errcode = '23514';
  end if;
end $fn$;
revoke all on function app.check_deduction_limits(uuid, uuid, text, numeric, numeric, date, uuid, boolean) from public, anon, authenticated;

create or replace function app.guard_pay_change_new() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  if auth.uid() is null then return new; end if;
  if new.kind = 'fine' then
    raise exception 'Fines are recorded as a disciplinary deduction, with the written decision' using errcode = '23514';
  end if;
  if new.kind = 'deduction' and coalesce(trim(new.decision_ref), '') = '' then
    raise exception 'A disciplinary deduction needs the number and date of the written decision' using errcode = '23514';
  end if;
  if new.kind in ('advance', 'loan') and not new.consent then
    raise exception 'An advance or loan is paid back from pay only with the person''s signed consent' using errcode = '23514';
  end if;
  -- HR sees the limits at once; for anyone else they are checked when HR approves.
  if app.is_hr(new.restaurant_id) then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  return new;
end $fn$;

CREATE OR REPLACE FUNCTION app.guard_pay_changes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $fn$;

-- 4 Cash: card tips paid out in cash can't be more than the card tips (it would hide a shortage);
--   the Z number can't be blanked later.
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare lim numeric; t jsonb; tot numeric := 0;
begin
  -- terminals: the card terminal total is their sum
  if new.terminals is not null and jsonb_typeof(new.terminals) = 'array' and jsonb_array_length(new.terminals) > 0 then
    for t in select * from jsonb_array_elements(new.terminals) loop
      if coalesce(trim(t ->> 'name'), '') = '' or (t ->> 'amount') is null or (t ->> 'amount')::numeric < 0 then
        raise exception 'Each card terminal needs a name and an amount of 0 or more' using errcode = '23514';
      end if;
      tot := tot + (t ->> 'amount')::numeric;
    end loop;
    new.card_terminal := tot;
  elsif new.terminals is not null and jsonb_typeof(new.terminals) <> 'array' then
    raise exception 'Card terminals must be a list' using errcode = '23514';
  end if;

  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  if app.week_locked(new.restaurant_id, new.business_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.business_date, 'DD.MM.YYYY')
      using errcode = '42501';
  end if;
  if new.witness_id is not null and not app.works_at(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if not app.works_at(new.void_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and coalesce(trim(new.float_reason), '') = ''
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount) then
    raise exception 'The float is not the usual % RSD. Give a reason', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '') then
    raise exception 'Enter the Z report number' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    new.edited_by := app.me();
    new.edited_at := now();
  end if;
  return new;
end $fn$;

-- 5 Clock out works when the manager already confirmed that shift: the clocked times replace it and it goes back to be checked.
CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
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
    -- Business day: before 06:00 a clock-in belongs to the day before (a night shift running on),
    -- unless the person has a rota shift today that starts within 3 hours (an early start).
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
    -- the day's unconfirmed rota row for this same shift (starting within 4 hours) takes the clocked times
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and not no_show
       and ((start_at between local_in - interval '4 hours' and local_in + interval '4 hours')
            or (start_at < local_out and end_at > local_in))
     order by (start_at < local_out and end_at > local_in) desc, (confirmed_by is not null) desc, (source = 'clock'),
              abs(extract(epoch from (start_at - local_in))) limit 1;
    if hid is not null and not exists (select 1 from public.clock_entries where hours_id = hid) then
      update public.hours set start_at = local_in, end_at = local_out, source = 'clock',
             confirmed_by = null, confirmed_at = null, week_approved_by = null, week_approved_at = null where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
      values (rid, pid, e.work_date, local_in, local_out, 0, 'clock')
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock'
      returning id into hid;
    end if;
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round((extract(epoch from (local_out - local_in)) / 3600)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $fn$;

-- 6 Only a week that has ended can be locked (a tap on this week blocked End of day for everyone).
CREATE OR REPLACE FUNCTION app.guard_rota_weeks()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status = 'locked' then raise exception 'A locked week cannot be deleted' using errcode = '42501'; end if;
    return old;
  end if;
  if old.status = 'locked' and new.status <> 'locked' then
    if not app.is_hr(old.restaurant_id) then
      raise exception 'This week is locked. HR can reopen it with a reason' using errcode = '42501';
    end if;
    if coalesce(trim(new.reopen_reason), '') = '' or new.reopen_reason is not distinct from old.reopen_reason then
      raise exception 'Give a reason to reopen the week' using errcode = '23514';
    end if;
    new.reopened_by := app.me();
    new.reopened_at := now();
  elsif old.status = 'locked' and row(new.week_start, new.restaurant_id) is distinct from row(old.week_start, old.restaurant_id) then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now(); new.published_by := app.me();
  end if;
  if new.status = 'locked' and (tg_op = 'INSERT' or old.status <> 'locked') then
    if new.week_start + 6 >= (now() at time zone 'Europe/Belgrade')::date then
      raise exception 'A week can be locked once it has ended' using errcode = '23514';
    end if;
    new.locked_by := app.me();
    new.locked_at := now();
  end if;
  return new;
end $fn$;

-- 7 Labour cost: sickness during approved leave is costed once (as sickness), as Labour by department already does.
CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = hd.person_id and x.restaurant_id = hd.restaurant_id
                         and x.effective_from <= hd.work_date
                       order by x.effective_from desc limit 1) pr on true
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) filter (where r.confirmed_by is not null) as hours,
           sum(r.night_hours) filter (where r.confirmed_by is not null) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.confirmed_by is null or r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null then r.hours else 0 end
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when r.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost,
           count(distinct r.person_id) filter (where r.confirmed_by is not null and r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to and r.restaurant_id = any (rids)
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select pr.restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(pr.restaurant_id)) * 12 / 365) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= dd.day
                  order by x.effective_from desc limit 1) pr
      on pr.monthly_gross is not null and pr.restaurant_id = any (rids)
    group by 1, 2
  ),
  -- Approved paid absences of hourly staff: their average day (confirmed hours of the 13 weeks before, over
  -- 65 working days; 8 h when there is no history) at their rate; sick days at 65%. Weekdays that are not
  -- public holidays only. Salaried staff are already in their monthly cost.
  absence as (
    select q.restaurant_id, dd::date as day,
           sum(case q.kind when 'sick' then coalesce((app.rules(q.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 else 1 end
               * coalesce(avgd.h, 8) * pr.hourly_rate * app.seniority(p.start_date, dd::date, app.rules(q.restaurant_id))) as cost
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                  where x.person_id = q.person_id and x.effective_from <= dd::date
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is null and pr.hourly_rate is not null
    left join lateral (select nullif(sum(h3.hours), 0) / 65.0 as h from public.hours_detail h3
                       where h3.person_id = q.person_id and h3.confirmed_by is not null
                         and h3.work_date between q.start_date - 91 and q.start_date - 1) avgd on true
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick')
      and q.restaurant_id = any (rids) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and (q.kind <> 'sick' or dd::date < q.start_date + 30)   -- after day 30 the health fund (RFZO) pays
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0)) * (1 + (select contrib from g) / 100), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
$fn$;

-- 8 Payroll month: each day at that day's rate (a raise mid-month counts from its date), salaries only for the
--   days employed in the month, and sick days not counted again as leave.
CREATE OR REPLACE FUNCTION public.payroll_month(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  return query
  with hd as (
    select hd.*, hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between m0 - 6 and m1
      and hd.person_id in (select h2.person_id from public.hours h2 where h2.restaurant_id = rid and h2.work_date between m0 and m1)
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
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = w.person_id and x.restaurant_id = rid and x.effective_from <= w.work_date
                       order by x.effective_from desc limit 1) pr on true
    where w.restaurant_id = rid and w.work_date between m0 and m1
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
           sum(x.monthly_gross * app.seniority(pp.start_date, dd::date, j)) / extract(day from m1) as c
    from public.people pp
    cross join lateral generate_series(greatest(m0, coalesce(pp.start_date, m0)), least(m1, coalesce(pp.end_date, m1)), interval '1 day') dd
    join lateral (select y.monthly_gross from public.pay_rates y
                  where y.person_id = pp.id and y.restaurant_id = rid and y.effective_from <= dd::date
                  order by y.effective_from desc limit 1) x on x.monthly_gross is not null
    where pp.restaurant_id = rid or pp.id in (select y.person_id from public.pay_rates y where y.restaurant_id = rid and y.monthly_gross is not null)
    group by 1
  ),
  hrs as (
    select w.person_id,
           sum(w.hours) filter (where w.confirmed_by is not null) as hours,
           sum(w.night_hours) filter (where w.confirmed_by is not null) as night,
           sum(w.holiday_hours) filter (where w.confirmed_by is not null) as hol,
           sum(greatest(0, least(w.hours, w.wtd - coalesce((j ->> 'week_hours')::numeric, 40)))) filter (where w.confirmed_by is not null) as ot,
           coalesce(sum(w.hours) filter (where w.confirmed_by is null), 0) as unconf
    from w where w.restaurant_id = rid and w.work_date between m0 and m1
    group by w.person_id
  ),
  absd as (
    select q.person_id, q.kind, count(*)::int as n
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where q.restaurant_id = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and (q.kind <> 'sick' or dd::date < q.start_date + 30)   -- after day 30 the health fund (RFZO) pays
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
    group by 1, 2
  ),
  who as (
    select p.id, p.full_name, p.employment_type, p.start_date
    from public.people p
    where p.restaurant_id = rid and (p.start_date is null or p.start_date <= m1) and (p.end_date is null or p.end_date >= m0)
    union
    select p.id, p.full_name, p.employment_type, p.start_date from public.people p where p.id in (select h.person_id from hrs h)
  ),
  cost as (
    select l.restaurant_id, sum(l.cost) as c from app.labour(array[rid], m0, m1) l group by 1
  )
  select who.id, who.full_name, who.employment_type, who.start_date,
         greatest(0, coalesce(extract(year from age(m1, who.start_date)), 0))::int,
         pr.hourly_rate, pr.monthly_gross,
         round(coalesce(hrs.hours, 0), 2), round(coalesce(hrs.night, 0), 2), round(coalesce(hrs.hol, 0), 2),
         round(coalesce(hrs.ot, 0), 2), round(coalesce(hrs.unconf, 0), 2),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'annual_leave'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'paid_leave'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind = 'sick'), 0),
         coalesce((select n from absd where absd.person_id = who.id and kind in ('unpaid_leave', 'maternity')), 0),
         -- gross cost for the person, before employer contributions: hours at each day's rate, salaries for days employed
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0), 0)
  from who
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                     where x.person_id = who.id and x.restaurant_id = rid and x.effective_from <= m1
                     order by x.effective_from desc limit 1) pr on true
  order by who.full_name;
end $fn$;

-- 9 Anonymising leavers also removes their photo, leave reasons and notes, and every audit row about them.
CREATE OR REPLACE FUNCTION public.anonymise_leavers(years integer DEFAULT 3)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare n int; ids uuid[]; uids uuid[];
begin
  if not app.is_owner() then raise exception 'Only an owner can anonymise records' using errcode = '42501'; end if;
  if years < 1 then raise exception 'Keep at least one year' using errcode = '22023'; end if;
  select array_agg(p.id), array_agg(p.user_id) filter (where p.user_id is not null) into ids, uids
    from public.people p
   where p.end_date < (now() at time zone 'Europe/Belgrade')::date - make_interval(years => years)
     and p.full_name not like 'Former employee %';
  if ids is null then return 0; end if;
  perform set_config('app.linking', 'on', true);          -- lets guard_people clear the sign-in link
  alter table public.people disable trigger guard_people_names;
  update public.people p set full_name = 'Former employee ' || left(p.id::text, 8), email = null, phone = null,
         date_of_birth = null, no_nights_until = null, user_id = null, photo_path = null
   where p.id = any (ids);
  get diagnostics n = row_count;
  alter table public.people enable trigger guard_people_names;
  perform set_config('app.linking', 'off', true);
  delete from public.staff_pins where person_id = any (ids);
  delete from public.person_checks where person_id = any (ids);
  update public.requests set reason = null, note = null, decline_reason = null where person_id = any (ids);
  if to_regclass('storage.objects') is not null then
    delete from storage.objects where bucket_id = 'profile-photos' and split_part(name, '/', 1) in (select unnest(ids)::text);
  end if;
  -- the audit trail keeps that something changed, not the old name, health notes, reasons or date of birth
  update public.audit_log a set old_row = null, new_row = null
   where a.row_id in (select unnest(ids)::text)
      or split_part(a.row_id, ':', 1) in (select unnest(ids)::text)
      or (a.old_row ->> 'person_id') in (select unnest(ids)::text)
      or (a.new_row ->> 'person_id') in (select unnest(ids)::text);
  if uids is not null then delete from auth.users where id = any (uids); end if;
  return n;
end $fn$;

-- 10 A swap can't move a shift to someone who has left by then.
CREATE OR REPLACE FUNCTION app.apply_swap()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare moved int;
begin
  if new.kind <> 'swap' or new.status <> 'approved' or old.status = 'approved' then return new; end if;
  if new.swap_agreed_at is null then
    raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.swap_person_id = app.me() then
    raise exception 'The person who agrees to a swap cannot approve it' using errcode = '42501';
  end if;
  if not app.works_at(new.swap_person_id, new.restaurant_id) then
    raise exception 'The colleague must work in this restaurant, and cannot approve their own swap' using errcode = '23514';
  end if;
  if exists (select 1 from public.people c where c.id = new.swap_person_id and c.end_date is not null and c.end_date < new.end_date) then
    raise exception 'The colleague has left by then' using errcode = '23514';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = new.swap_person_id and s.kind = 'work'
               and s.work_date between new.start_date and new.end_date) then
    raise exception 'The colleague already has a shift that day. Change the rota by hand' using errcode = '23505';
  end if;
  update public.shifts s set person_id = new.swap_person_id
   where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id and s.kind = 'work'
     and s.work_date between new.start_date and new.end_date;
  get diagnostics moved = row_count;
  if moved = 0 then raise exception 'There is no shift to swap on that day' using errcode = '23514'; end if;
  return new;
end $fn$;

-- 11 Paid leave (Art. 77): the 5 days a year are for wedding, birth and illness in the family; a death in the
--    close family is up to 5 more days, and each blood donation 2 days, outside that limit.
CREATE OR REPLACE FUNCTION app.guard_requests()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  if new.kind <> 'swap' and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind <> 'swap'
          and not (new.kind in ('sick', 'maternity') and q.kind in ('annual_leave', 'day_off'))
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if new.person_id = app.me() and new.start_date < today - (case when new.kind = 'sick' then 7 else 0 end) then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ilike 'death%' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ilike 'blood donation%' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') not ilike 'death%' and coalesce(q.reason, '') not ilike 'blood donation%';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
      want := app.leave_days(new.person_id, new.start_date, new.end_date, yr);
      select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into pend
        from public.requests q
       where q.person_id = new.person_id and q.kind = 'annual_leave' and q.status = 'pending' and q.id <> new.id;
      left_now := public.leave_left(new.person_id, yr);
      if left_now is not null and want > left_now - pend then
        raise exception 'This is % leave days in %, but only % are left (% already waiting for approval)',
          want, yr, greatest(0, left_now - pend), pend using errcode = '22023';
      end if;
    end loop;
  end if;
  return new;
end $fn$;

-- 12 Temporary, student and supplementary work carry no annual leave.
CREATE OR REPLACE FUNCTION app.leave_base(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $fn$
  with p as (
    select p.*, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(p.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.contract_type in ('temporary', 'student', 'supplementary') then 0
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(
             (select count(*) from generate_series(greatest(q.start_date, make_date(yr, 1, 1)),
                                                   least(q.end_date, make_date(yr, 12, 31)), interval '1 day') d
              where extract(isodow from d)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
                and not exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country
                                where rr.id = p.restaurant_id and ph.day = d::date)
                and not exists (select 1 from public.requests s where s.person_id = p.id and s.kind = 'sick'
                                  and s.status = 'approved' and d::date between s.start_date and s.end_date)))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'), 0)
  from p
$fn$;

-- 13 Rota warnings: a shift on any approved absence (sick, paid, unpaid, maternity leave), not only annual leave and days off.
CREATE OR REPLACE FUNCTION app.rota_warnings_base(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
  with r as (select app.rules(rid) as j where app.rules_on(rid) and app.is_manager(rid)),
  here as (select distinct sh.person_id from public.shifts sh
           where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date between week and week + 6),
  s as (
    select sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at,
           (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.person_id in (select person_id from here) and sh.kind = 'work'
      and sh.work_date between week - 2 and week + 7
  ),
  wk as (select * from s where work_date between week and week + 6),
  day_tot as (select person_id, work_date, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1, 2),
  week_tot as (select person_id, sum(h) as h, bool_or(restaurant_id <> rid) as elsewhere from wk group by 1),
  gaps as (
    select s.person_id, s.work_date, s.start_at, s.restaurant_id,
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.start_at < s.start_at) as prev_end
    from s
  ),
  ovl as (
    select person_id, work_date, start_at, restaurant_id,
           lag(end_at) over (partition by person_id order by start_at) as prev_end
    from s
  ),
  -- Longest break between two shifts that touches this week (a break running into the next week counts in full;
  -- with no shift planned before or after, the break is taken as long enough).
  rest as (
    select x.person_id, max(app.real_minutes(x.a, x.b)) / 60.0 as longest
    from (
      select person_id, max(end_at) over (partition by person_id order by start_at, end_at
                                             rows between unbounded preceding and 1 preceding) as a, start_at as b
      from (select person_id, start_at, end_at from s
            union all select person_id, (week - 3)::timestamp, (week - 3)::timestamp from here
            union all select person_id, (week + 10)::timestamp, (week + 10)::timestamp from here) t
    ) x
    where x.a is not null and x.b > x.a and x.b > week::timestamp and x.a < (week + 7)::timestamp
    group by x.person_id
  )
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day%s; the limit is %s h', round(d.h::numeric, 1),
                case when d.elsewhere then ', counting another restaurant' else '' end, (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric
  union all
  select w.person_id, p.full_name, null::date,
         format('%s h this week%s: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                case when w.elsewhere then ', counting another restaurant' else '' end,
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric
  union all
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((app.real_minutes(gp.prev_end, gp.start_at) / 60)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date between week and week + 6 and gp.prev_end is not null and gp.start_at > gp.prev_end
    and app.real_minutes(gp.prev_end, gp.start_at) < 720
  union all
  select o.person_id, p.full_name, o.work_date,
         case when o.restaurant_id = rid then 'overlaps another shift' else 'overlaps a shift in another restaurant' end
  from ovl o join public.people p on p.id = o.person_id
  where o.work_date between week and week + 6 and o.prev_end is not null and o.start_at < o.prev_end
    and app.is_manager(rid)
  union all
  select rs.person_id, p.full_name, null::date,
         format('longest rest this week is %s h; at least 36 h in a row is needed (24 h + 12 h)', round(rs.longest::numeric, 1))
  from rest rs cross join r join public.people p on p.id = rs.person_id
  where rs.longest < 36
  union all
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' when 'sick' then 'sick leave'
                                             when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                                             when 'maternity' then 'maternity leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  where wk.restaurant_id = rid and app.is_manager(rid)
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead (48 h only in exceptional cases)',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$fn$;

-- 14 Sign-in: only failed tries count against a connection (a busy shift change on the mall wifi no longer locks
--    everyone out), refused tries don't extend the wait, and a locked PIN opens again after at most 30 minutes.
create or replace function public.login_allowed(ip text) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare k text := coalesce(nullif(trim(ip), ''), 'unknown'); n int;
begin
  select count(*) into n from app.login_attempts where login_attempts.ip = k and at > now() - interval '15 minutes';
  if n >= 30 then return false; end if;
  insert into app.login_attempts (ip) values (k);
  return true;
end $fn$;
create or replace function public.login_succeeded(ip text) returns void
language sql security definer set search_path = public, pg_temp as $fn$
  delete from app.login_attempts a
   where a.ctid = (select b.ctid from app.login_attempts b where b.ip = coalesce(nullif(trim(ip), ''), 'unknown') order by b.at desc limit 1)
$fn$;
revoke all on function public.login_succeeded(text) from public, anon, authenticated;
grant execute on function public.login_succeeded(text) to service_role;
CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $fn$;

-- 15 Only HR or an owner puts an email on a new person (a manager could otherwise set an address and take over the sign-in).
CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.is_hr(new.restaurant_id) or app.is_owner()) then
      raise exception 'Only HR can add an email address' using errcode = '42501';
    end if;
    new.user_id := null;
    return new;
  end if;
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if old.id = app.me() and not app.is_owner()
     and row(new.restaurant_id, new.department_id, new.full_name, new.employment_type, new.start_date, new.end_date,
             new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth, new.no_nights_until, new.job_title)
         is distinct from
         row(old.restaurant_id, old.department_id, old.full_name, old.employment_type, old.start_date, old.end_date,
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title) then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not (app.is_hr(old.restaurant_id) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.employment_type, old.work_days) then
    raise exception 'Start date, leave days, contract, date of birth and working days are changed by HR or the GM' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.is_hr(old.restaurant_id) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me() then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $fn$;

-- 16 Membership ends on the Belgrade date, the same as roles.
CREATE OR REPLACE FUNCTION app.is_member(rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
  select exists (select 1 from public.people where user_id = auth.uid() and restaurant_id = rid
                   and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date))
      or (exists (select 1 from public.people where user_id = auth.uid()
                    and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date))
          and app.has_role(rid, enum_range(null::public.app_role)))
$fn$;
create or replace view public.colleagues as
  select p.id, p.restaurant_id, p.full_name, p.department_id from public.people p
   where app.is_member(p.restaurant_id) and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date);

-- 17 Serbian public holidays 2026 and 2028 (2027 was loaded before). Easter: 12 Apr 2026, 16 Apr 2028.
insert into public.public_holidays (country, day, name) values
  ('RS', '2026-01-01', 'New Year'), ('RS', '2026-01-02', 'New Year'), ('RS', '2026-01-07', 'Orthodox Christmas'),
  ('RS', '2026-02-15', 'Statehood Day'), ('RS', '2026-02-16', 'Statehood Day'), ('RS', '2026-02-17', 'Statehood Day moved from Sunday'),
  ('RS', '2026-04-10', 'Orthodox Good Friday'), ('RS', '2026-04-11', 'Holy Saturday'), ('RS', '2026-04-12', 'Orthodox Easter'),
  ('RS', '2026-04-13', 'Orthodox Easter Monday'), ('RS', '2026-05-01', 'Labour Day'), ('RS', '2026-05-02', 'Labour Day'),
  ('RS', '2026-11-11', 'Armistice Day'),
  ('RS', '2028-01-01', 'New Year'), ('RS', '2028-01-02', 'New Year'), ('RS', '2028-01-03', 'New Year moved from Sunday'),
  ('RS', '2028-01-07', 'Orthodox Christmas'), ('RS', '2028-02-15', 'Statehood Day'), ('RS', '2028-02-16', 'Statehood Day'),
  ('RS', '2028-04-14', 'Orthodox Good Friday'), ('RS', '2028-04-15', 'Holy Saturday'), ('RS', '2028-04-16', 'Orthodox Easter'),
  ('RS', '2028-04-17', 'Orthodox Easter Monday'), ('RS', '2028-05-01', 'Labour Day'), ('RS', '2028-05-02', 'Labour Day'),
  ('RS', '2028-11-11', 'Armistice Day')
on conflict do nothing;

-- 18 Decisions (15 Dec, Zsolt: as recommended) ------------------------------------------------------------
-- 18a Working days per person: leave, sick and paid days count on the days the person normally works
--     (Monday to Friday unless HR sets another pattern, e.g. Wednesday to Sunday).
alter table public.people drop constraint if exists people_work_days_ok;
alter table public.people add constraint people_work_days_ok check (cardinality(work_days) between 1 and 7 and work_days <@ '{1,2,3,4,5,6,7}'::smallint[]);
alter table public.people drop constraint if exists people_leave_days_min;
alter table public.people add constraint people_leave_days_min check (annual_leave_days is null or annual_leave_days >= 20) not valid;
alter table public.people drop constraint if exists people_probation_max;
alter table public.people add constraint people_probation_max check (probation_end is null or start_date is null or probation_end <= start_date + interval '6 months') not valid;
create or replace function app.leave_days(pid uuid, a date, b date, yr integer) returns integer
language sql stable security definer set search_path = public, pg_temp as $fn$
  select count(*)::int
  from public.people p
  cross join generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
  where p.id = pid
    and extract(isodow from d)::smallint = any (p.work_days)
    and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                    where r.id = p.restaurant_id and ph.day = d::date)
$fn$;

-- 18b Unused annual leave carries over to 30 June of the next year (Art. 73): it counts for leave taken by then.
revoke all on function app.leave_base(uuid, integer) from public, anon;
create or replace function public.leave_left(pid uuid, yr integer default (extract(year from (now() at time zone 'Europe/Belgrade')))::integer)
returns numeric language sql stable set search_path = public, pg_temp as $fn$
  with c as (select greatest(0, coalesce(app.leave_base(pid, yr - 1), 0)) as carry
             where exists (select 1 from public.people p where p.id = pid and (p.start_date is null or p.start_date < make_date(yr, 1, 1)))
               and yr > 2027),          -- 2026 leave was not all in the app: carry-over counts from 2027 into 2028
  early as (select coalesce(sum(app.leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) as used
            from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
              and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1))
  select app.leave_base(pid, yr)
       + coalesce((select case when (now() at time zone 'Europe/Belgrade')::date <= make_date(yr, 6, 30) then c.carry
                               else least(c.carry, (select used from early)) end from c), 0)
$fn$;
grant execute on function public.leave_left(uuid, integer) to authenticated;

-- 18c Leaver and registration ticks are HR's; managers keep the starter items. Under-18 starters need written
--     parental consent and a medical fitness finding (Art. 25).
alter table public.person_checks drop constraint if exists person_checks_item_check;
alter table public.person_checks add constraint person_checks_item_check check (item in ('contract_signed', 'croso_registered', 'safety_training',
  'health_check', 'croso_deregistered', 'final_pay', 'unused_leave_paid', 'equipment_returned', 'parental_consent', 'medical_fitness'));
drop policy if exists write_checks on public.person_checks;
create policy write_checks on public.person_checks for all to authenticated
  using (exists (select 1 from public.people p where p.id = person_checks.person_id
                 and (app.is_hr(p.restaurant_id) or (app.is_manager(p.restaurant_id)
                      and person_checks.item not in ('croso_registered', 'croso_deregistered', 'final_pay', 'unused_leave_paid')))))
  with check (exists (select 1 from public.people p where p.id = person_checks.person_id
                 and (app.is_hr(p.restaurant_id) or (app.is_manager(p.restaurant_id)
                      and person_checks.item not in ('croso_registered', 'croso_deregistered', 'final_pay', 'unused_leave_paid')))));

-- 18d A PIN set by a manager or HR works once: the person chooses their own at that first sign-in, so nobody
--     else knows a working PIN (a manager could otherwise sign in as them and see their pay).
alter table public.staff_pins add column if not exists must_change boolean not null default false;
CREATE OR REPLACE FUNCTION public.set_pin(pid uuid, pin text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.is_manager(rid) or app.is_hr(rid)) then raise exception 'Only a manager can set a PIN'; end if;
  if exists (select 1 from public.role_assignments where person_id = pid and role <> 'staff') then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs') then
    raise exception 'This person signs in with their email, so a PIN cannot be set';
  end if;
  if pin !~ '^[0-9]{6}$' then raise exception 'A PIN is 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%'
     or pin ~ '^(\d\d)\1\1$' or pin ~ '^(\d\d\d)\1$' then
    raise exception 'That PIN is too easy to guess';
  end if;
  insert into public.staff_pins (person_id, pin_hash, must_change, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, must_change = true, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, 'SET PIN', jsonb_build_object('person_id', pid));
end $fn$;
drop function if exists public.pin_login(text, text, text);
CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text default null)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and app.norm_name(full_name) = app.norm_name(uname);
  if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  if sp.must_change then
    if new_pin is null then
      update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
      return jsonb_build_object('status', 'choose_pin');
    end if;
    if new_pin !~ '^[0-9]{6}$' or new_pin = upin or new_pin ~ '^(\d)\1+$' or '0123456789012' like '%' || new_pin || '%'
       or '9876543210987' like '%' || new_pin || '%' or new_pin ~ '^(\d\d)\1\1$' or new_pin ~ '^(\d\d\d)\1$' then
      return jsonb_build_object('status', 'bad_new_pin');
    end if;
    update public.staff_pins set pin_hash = crypt(new_pin, gen_salt('bf', 8)), must_change = false where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $fn$;
revoke all on function public.pin_login(text, text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text, text) to service_role;

-- 18e Hours in a locked week can't be changed by anyone until HR reopens the week with a reason.
CREATE OR REPLACE FUNCTION app.guard_hours()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $fn$
begin
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  if app.week_locked(new.restaurant_id, new.work_date)
     or (tg_op = 'UPDATE' and app.week_locked(old.restaurant_id, old.work_date)) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- Your own confirmed hours changed by you (clocking out late): back to "to check", never self-confirmed.
  if tg_op = 'UPDATE' and new.person_id = app.me() and old.confirmed_by is not null
     and new.confirmed_by is not distinct from old.confirmed_by
     and row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min) then
    new.confirmed_by := null; new.confirmed_at := null;
    new.week_approved_by := null; new.week_approved_at := null;
    return new;
  end if;
  if new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null or new.confirmed_by <> old.confirmed_by
                                        or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min)) then
    if new.person_id = app.me() then
      raise exception 'Someone else must confirm your own hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $fn$;

-- 18f A usual float per restaurant; a different float on End of day needs a reason.
alter table public.restaurants add column if not exists standard_float numeric(14,2) check (standard_float is null or standard_float >= 0);
alter table public.daily_closes add column if not exists float_reason text;
create or replace function public.set_standard_float(rid uuid, amount numeric) returns numeric
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can set the float' using errcode = '42501'; end if;
  if amount is not null and amount < 0 then raise exception 'The float cannot be below zero' using errcode = '22023'; end if;
  update public.restaurants set standard_float = amount where id = rid;
  return amount;
end $fn$;
revoke all on function public.set_standard_float(uuid, numeric) from public, anon;
grant execute on function public.set_standard_float(uuid, numeric) to authenticated;

-- 18g Group HR sees Labour by department like the rest of HR (see the function above).

-- 18h The colleague asked to take a swap can say no.
create or replace function public.decline_swap(req uuid, why text) returns void
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  update public.requests set status = 'declined', decline_reason = coalesce(nullif(trim(why), ''), 'Your colleague cannot take this shift')
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
end $fn$;
revoke all on function public.decline_swap(uuid, text) from public, anon;
grant execute on function public.decline_swap(uuid, text) to authenticated;

-- 19 Long periods in the control centre (a year, last year's compare) read days older than 5 weeks from the
--    nightly summary instead of working out every hours row again (a year took 9 s at 20 restaurants).
alter table public.daily_summary add column if not exists night_hours numeric(10,2);
CREATE OR REPLACE FUNCTION app.build_daily_summary(d date DEFAULT (((now() AT TIME ZONE 'Europe/Belgrade'::text))::date - 1))
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
declare n int;
begin
  insert into public.daily_summary as ds (restaurant_id, business_date, net_sales, covers, avg_spend, hours_worked,
                                          labour_cost, night_hours, labour_pct, voids_comps_pct, cash_diff, open_requests,
                                          open_pay_items, closed, built_at)
  select r.id, d, c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 2) end,
         lab.hours, lab.cost, lab.night_hours,
         case when c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 2) end,
         case when c.sales_ex_vat > 0 then round(100 * (c.voids + c.comps) / c.sales_ex_vat, 2) end,
         c.cash_diff,
         (select count(*) from public.requests q where q.restaurant_id = r.id and q.status = 'pending'),
         (select count(*) from public.pay_changes pc where pc.restaurant_id = r.id and pc.status = 'pending'),
         c.id is not null, now()
  from public.restaurants r
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = d
  left join app.labour(array(select id from public.restaurants where active), d, d) lab on lab.restaurant_id = r.id
  where r.active
  on conflict (restaurant_id, business_date) do update set
    net_sales = excluded.net_sales, covers = excluded.covers, avg_spend = excluded.avg_spend,
    hours_worked = excluded.hours_worked, labour_cost = excluded.labour_cost, night_hours = excluded.night_hours, labour_pct = excluded.labour_pct,
    voids_comps_pct = excluded.voids_comps_pct, cash_diff = excluded.cash_diff,
    open_requests = excluded.open_requests, open_pay_items = excluded.open_pay_items,
    closed = excluded.closed, built_at = excluded.built_at;
  get diagnostics n = row_count;
  return n;
end $fn$;
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $fn$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  cut as (select case when d_to - d_from > 62 then least(d_to + 1, greatest(d_from, (now() at time zone 'Europe/Belgrade')::date - 35))
                      else d_from end as d),
  lab as (
    select * from app.labour(array(select id from r), (select d from cut), d_to) where (select d from cut) <= d_to
    union all
    select ds.restaurant_id, ds.business_date, coalesce(ds.hours_worked, 0), coalesce(ds.night_hours, 0), 0::numeric, coalesce(ds.labour_cost, 0), 0
    from public.daily_summary ds
    where ds.restaurant_id in (select id from r) and ds.business_date >= d_from and ds.business_date < (select d from cut)
  )
  select r.id, r.name, lab.work_date, c.id is not null,
         c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 1) end,
         case when lab.hours > 0 and c.sales_ex_vat is not null then round(c.sales_ex_vat / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         coalesce(b.labour_target_pct, (select labour_target_pct from public.group_settings limit 1)),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents,
         c.net_sales,
         round(b.sales_budget / extract(day from (date_trunc('month', lab.work_date) + interval '1 month - 1 day'))::numeric, 0),
         ly.sales_ex_vat,
         c.report_file is not null
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $fn$;

-- rebuild the summaries with the corrected labour cost (sick over leave, sick pay to day 30, working days)
do $$ declare d date; begin
  for d in select generate_series(coalesce((select min(work_date) from public.hours), (now() at time zone 'Europe/Belgrade')::date - 1),
                                  (now() at time zone 'Europe/Belgrade')::date - 1, interval '1 day')::date loop
    perform app.build_daily_summary(d);
  end loop;
end $$;
