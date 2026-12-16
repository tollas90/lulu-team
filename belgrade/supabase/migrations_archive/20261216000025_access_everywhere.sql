-- Access presets everywhere (Zsolt, 15 Dec: "Everything in the database").
-- Every data rule that used a level (manager, GM, HR...) now asks app.can(restaurant, area, level), which reads the
-- presets in access_presets plus the person's extra access. The standard presets copy the old rules, so with no
-- changes in the matrix everyone keeps exactly the access they had. Generated from the live definitions of
-- migrations 1-24 by swapping the level checks only; nothing else in these functions changed.

-- Fallbacks for any rule not listed here (storage, older helpers): manager = makes the rota, HR = full HR records.
create or replace function app.is_manager(rid uuid) returns boolean
language sql stable as $$ select app.can(rid, 'rota_edit', 2) $$;
create or replace function app.is_hr(rid uuid) returns boolean
language sql stable as $$ select app.can(rid, 'hr_records', 2) $$;

alter policy own_or_manager_read on public.clock_entries using (((person_id = app.me()) OR app.can(restaurant_id, 'hours', 1) OR app.can(restaurant_id, 'hours', 1)));

alter policy manager_insert on public.daily_closes with check ((app.can(restaurant_id, 'end_of_day', 2) AND (closed_by = app.me())));

alter policy manager_read on public.daily_closes using (((app.can(restaurant_id, 'end_of_day', 1) and (app.can(restaurant_id, 'sales', 1) or app.can(restaurant_id, 'payroll', 2))) OR (app.can(restaurant_id, 'end_of_day', 1) and (app.can(restaurant_id, 'sales', 1) or app.can(restaurant_id, 'payroll', 2)))));

alter policy manager_update on public.daily_closes using (app.can(restaurant_id, 'end_of_day', 2)) with check (app.can(restaurant_id, 'end_of_day', 2));

alter policy board_read on public.daily_summary using ((app.can(restaurant_id, 'control_centre', 2) or app.can(restaurant_id, 'group', 1)));

alter policy manager_write on public.departments using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));

alter policy leaders_write on public.forecast_overrides using (app.can(restaurant_id, 'sales', 2)) with check (app.can(restaurant_id, 'sales', 2));

alter policy managers_read on public.forecast_overrides using (app.can(restaurant_id, 'sales', 1));

alter policy manager_write on public.hours using ((app.can(restaurant_id, 'hours', 2) AND ((NOT app.week_locked(restaurant_id, work_date)) OR app.can(restaurant_id, 'payroll', 2)))) with check ((app.can(restaurant_id, 'hours', 2) AND app.works_at(person_id, restaurant_id) AND ((NOT app.week_locked(restaurant_id, work_date)) OR app.can(restaurant_id, 'payroll', 2))));

alter policy own_or_manager_read on public.hours using (((person_id = app.me()) OR app.can(restaurant_id, 'hours', 1) OR app.can(restaurant_id, 'hours', 1)));

alter policy hr_write_balances on public.leave_balances using ((EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records', 2))))) with check (((EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records', 2)))) AND (person_id <> app.me()) AND (set_by = app.me())));

alter policy read_balances on public.leave_balances using (((person_id = app.me()) OR (EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = leave_balances.person_id) AND (app.can(p.restaurant_id, 'rota_edit', 2) OR app.can(p.restaurant_id, 'hr_records', 1)))))));

alter policy hr_decide on public.pay_changes using ((app.can(restaurant_id, 'payroll', 2) AND (requested_by <> app.me()) AND (person_id <> app.me()) AND (status = 'pending'::text))) with check ((app.can(restaurant_id, 'payroll', 2) AND app.works_at(person_id, restaurant_id) AND (requested_by <> app.me()) AND (person_id <> app.me()) AND (decided_by = app.me())));

alter policy manager_request on public.pay_changes with check (((app.can(restaurant_id, 'hours', 2) OR app.can(restaurant_id, 'payroll', 1)) AND app.works_at(person_id, restaurant_id) AND (requested_by = app.me()) AND (status = 'pending'::text) AND (decided_by IS NULL)));

alter policy own_or_hr_read on public.pay_changes using (((requested_by = app.me()) OR app.can(restaurant_id, 'payroll', 1)));

drop policy if exists hr_all on public.pay_rates;
drop policy if exists pay_read on public.pay_rates;
drop policy if exists pay_write on public.pay_rates;

create policy pay_read on public.pay_rates for select to authenticated using (app.can(restaurant_id, 'pay', 1));

create policy pay_write on public.pay_rates for all to authenticated using (app.can(restaurant_id, 'pay', 2)) with check (app.can(restaurant_id, 'pay', 2) and app.works_at(person_id, restaurant_id));

alter policy hr_delete on public.people using (app.can(restaurant_id, 'hr_records', 2));

alter policy manager_update on public.people using ((app.can(restaurant_id, 'hr_records', 1) OR app.can(restaurant_id, 'hr_records', 1))) with check ((app.can(restaurant_id, 'hr_records', 1) OR app.can(restaurant_id, 'hr_records', 1)));

alter policy manager_write on public.people with check ((app.can(restaurant_id, 'hr_records', 1) OR app.can(restaurant_id, 'hr_records', 1)));

alter policy own_or_manager_read on public.people using (((user_id = auth.uid()) OR (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'hours', 1)) OR app.can(restaurant_id, 'hr_records', 1)));

alter policy read_checks on public.person_checks using (((person_id = app.me()) OR (EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = person_checks.person_id) AND app.can(p.restaurant_id, 'hr_records', 1))))));

alter policy write_checks on public.person_checks using ((EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records', 2) OR (app.can(p.restaurant_id, 'hr_records', 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text])))))))) with check ((EXISTS ( SELECT 1
   FROM people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records', 2) OR (app.can(p.restaurant_id, 'hr_records', 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text]))))))));

alter policy manager_decide on public.requests using ((app.can(restaurant_id, 'rota_edit', 2) AND (person_id <> app.me()) AND (status = 'pending'::text))) with check ((app.can(restaurant_id, 'rota_edit', 2) AND (person_id <> app.me()) AND (status = ANY (ARRAY['approved'::text, 'declined'::text]))));

alter policy manager_note on public.requests using ((app.can(restaurant_id, 'rota_edit', 2) AND (person_id <> app.me()) AND (kind = 'sick'::text) AND (status = 'approved'::text))) with check ((app.can(restaurant_id, 'rota_edit', 2) AND (person_id <> app.me()) AND (kind = 'sick'::text) AND (status = 'approved'::text)));

alter policy manager_record on public.requests with check ((app.can(restaurant_id, 'rota_edit', 2) AND (person_id <> app.me()) AND app.works_at(person_id, restaurant_id) AND (kind = ANY (ARRAY['sick'::text, 'paid_leave'::text, 'unpaid_leave'::text, 'maternity'::text])) AND (swap_agreed_at IS NULL) AND ((decided_by IS NULL) OR (decided_by = app.me())) AND (status = ANY (ARRAY['pending'::text, 'approved'::text]))));

alter policy own_or_manager_read on public.requests using (((person_id = app.me()) OR (swap_person_id = app.me()) OR app.can(restaurant_id, 'rota_edit', 2) OR app.can(restaurant_id, 'hr_records', 1)));

alter policy leaders_write on public.restaurant_budgets using ((app.can(restaurant_id, 'sales', 2) or app.can(restaurant_id, 'payroll', 2))) with check ((app.can(restaurant_id, 'sales', 2) or app.can(restaurant_id, 'payroll', 2)));

alter policy managers_read on public.restaurant_budgets using ((app.can(restaurant_id, 'sales', 1) or app.can(restaurant_id, 'payroll', 2)));

alter policy own_or_hr_read on public.role_assignments using (((person_id = app.me()) OR (app.can(restaurant_id, 'access', 1) or app.can(restaurant_id, 'hr_records', 2)) OR app.is_owner()));

alter policy manager_write on public.rota_notes using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));

alter policy members_read on public.rota_notes using ((app.can(restaurant_id, 'rota_view', 2) OR (app.is_member(restaurant_id) AND (EXISTS ( SELECT 1
   FROM rota_weeks w
  WHERE ((w.restaurant_id = rota_notes.restaurant_id) AND (w.week_start = (rota_notes.day - ((EXTRACT(isodow FROM rota_notes.day))::integer - 1))) AND (w.status <> 'draft'::text)))))));

alter policy manager_write on public.rota_weeks using (app.can(restaurant_id, 'rota_edit', 2)) with check (app.can(restaurant_id, 'rota_edit', 2));

alter policy members_read on public.rota_weeks using ((app.can(restaurant_id, 'rota_view', 2) OR (app.is_member(restaurant_id) AND (status <> 'draft'::text))));

alter policy manager_write on public.shifts using ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text))))))) with check ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text)))))));

alter policy members_read on public.shifts using ((app.can(restaurant_id, 'rota_view', 2) OR ((person_id = app.me()) AND app.is_member(restaurant_id) AND (EXISTS ( SELECT 1
   FROM rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status <> 'draft'::text)))))));

CREATE OR REPLACE FUNCTION app.carry_in(pid uuid, yr integer)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o numeric; p record; c_prev numeric; base numeric; used_h1 numeric; full_days numeric;
begin
  select * into p from public.people where id = pid;
  if p is null then return 0; end if;
  if auth.uid() is not null and pid is distinct from app.me() and not (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) then
    return 0;
  end if;
  select carry_days into o from public.leave_balances where person_id = pid and year = yr;
  if found then return o; end if;
  if yr <= 2027 or (p.start_date is not null and p.start_date >= make_date(yr, 1, 1)) then return 0; end if;
  if p.contract_type in ('temporary', 'student', 'supplementary') then return 0; end if;
  c_prev := app.carry_in(pid, yr - 1);
  base := app.leave_base(pid, yr - 1);
  select coalesce(sum(app.annual_leave_days(pid, q.start_date, least(q.end_date, make_date(yr - 1, 6, 30)), yr - 1)), 0) into used_h1
    from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
     and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date >= make_date(yr - 1, 1, 1);
  full_days := coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20);
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));
end $function$;

CREATE OR REPLACE FUNCTION app.guard_pay_change_new()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  if app.can(new.restaurant_id, 'payroll', 2) then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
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
  if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.employment_type, old.work_days) then
    raise exception 'Start date, leave days, contract, date of birth and working days are changed by HR or the GM' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me() then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_rota_weeks()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status = 'locked' then raise exception 'A locked week cannot be deleted' using errcode = '42501'; end if;
    return old;
  end if;
  if old.status = 'locked' and new.status <> 'locked' then
    if not app.can(old.restaurant_id, 'payroll', 2) then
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
end $function$;

CREATE OR REPLACE FUNCTION app.rota_warnings_base(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with r as (select app.rules(rid) as j where app.rules_on(rid) and app.can(rid, 'rota_edit', 1)),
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
    and app.can(rid, 'rota_edit', 1)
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
  where wk.restaurant_id = rid and app.can(rid, 'rota_edit', 1)
  union all
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead (48 h only in exceptional cases)',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$function$;

CREATE OR REPLACE FUNCTION public.rota_warnings(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select * from app.rota_warnings_base(rid, week)
  union all
  (with s as (
     select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until,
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
     from prot group by person_id having sum(h) > 40)
$function$;

CREATE OR REPLACE FUNCTION public.adoption(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, staff integer, with_pin integer, signed_in_30d integer, shifts integer, shifts_clocked integer, days integer, closes integer, closes_by_11 integer, weeks integer, rota_by_thursday integer, requests_decided integer, requests_in_48h integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
begin
  if d_to < d_from or d_to - d_from > 120 then raise exception 'Choose up to 120 days' using errcode = '22023'; end if;
  return query
  with r as (select id, name from public.restaurants where active and (app.can(id, 'control_centre', 1) and app.can(id, 'sales', 1))),
  ppl as (select p.id, p.restaurant_id, p.user_id from public.people p
          where p.restaurant_id in (select id from r) and (p.end_date is null or p.end_date >= d_to)
            and (p.start_date is null or p.start_date <= d_to))
  select r.id, r.name,
    (select count(*) from ppl where ppl.restaurant_id = r.id)::int,
    (select count(*) from ppl join public.staff_pins sp on sp.person_id = ppl.id where ppl.restaurant_id = r.id)::int,
    (select count(*) from ppl join auth.users u on u.id = ppl.user_id
      where ppl.restaurant_id = r.id and u.last_sign_in_at > now() - interval '30 days')::int,
    (select count(*) from public.shifts s where s.restaurant_id = r.id and s.kind = 'work' and s.work_date between d_from and d_to)::int,
    (select count(*) from public.shifts s where s.restaurant_id = r.id and s.kind = 'work' and s.work_date between d_from and d_to
       and exists (select 1 from public.clock_entries ce where ce.person_id = s.person_id and ce.restaurant_id = r.id and ce.work_date = s.work_date))::int,
    (d_to - d_from + 1)::int,
    (select count(*) from public.daily_closes c where c.restaurant_id = r.id and c.business_date between d_from and d_to)::int,
    (select count(*) from public.daily_closes c where c.restaurant_id = r.id and c.business_date between d_from and d_to
       and (c.closed_at at time zone 'Europe/Belgrade') < (c.business_date + 1) + time '11:00')::int,
    (select count(*) from generate_series(d_from - (extract(isodow from d_from)::int - 1), d_to, interval '7 days'))::int,
    (select count(*) from public.rota_weeks w where w.restaurant_id = r.id
       and w.week_start between d_from - (extract(isodow from d_from)::int - 1) and d_to
       and w.published_at is not null and (w.published_at at time zone 'Europe/Belgrade') < (w.week_start - 3)::timestamp)::int,
    (select count(*) from public.requests q where q.restaurant_id = r.id and q.decided_at is not null
       and q.created_at::date between d_from and d_to)::int,
    (select count(*) from public.requests q where q.restaurant_id = r.id and q.decided_at is not null
       and q.created_at::date between d_from and d_to and q.decided_at - q.created_at <= interval '48 hours')::int
  from r order by r.name;
end $function$;

CREATE OR REPLACE FUNCTION public.hours_from_rota(rid uuid, d date)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota'
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public.hr_alerts()
 RETURNS TABLE(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30))
  select p.id, p.full_name, p.restaurant_id, x.what, x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end, false),
    ('Probation ends', p.probation_end, false),
    ('Health certificate expires', (select c.expires_on from public.person_checks c where c.person_id = p.id and c.item = 'health_check'), true),
    ('No night work or overtime until', p.no_nights_until, false)
  ) x(what, due, keep)
  where x.due is not null and x.due <= t.d + 30 and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract over 24 months', (p.start_date + interval '24 months')::date,
         ((p.start_date + interval '24 months')::date - t.d)::int
  from p cross join t
  where p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$function$;

CREATE OR REPLACE FUNCTION public.labour_by_department(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and (app.can(id, 'labour', 1) or app.can(id, 'labour', 1))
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
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, app.rules(pr.restaurant_id)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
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
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(array(select id from r), d_from, d_to) ac join public.people p on p.id = ac.person_id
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
end $function$;

CREATE OR REPLACE FUNCTION public.payroll_month(rid uuid, month date)
 RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
        j jsonb := app.rules(rid);
begin
  if not app.can(rid, 'payroll', 1) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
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
           sum(x.monthly_gross * app.seniority(pp.start_date, dd::date, j) * app.salary_day_factor(pp.id, dd::date)) / extract(day from m1) as c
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
      and (q.kind <> 'sick' or dd::date < app.sick_chain_start(q.person_id, dd::date) + 30)   -- after day 30 of a sickness the health fund (RFZO) pays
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
  acost as (
    select ac.person_id, sum(ac.cost) as c from app.absence_cost(array[rid], m0, m1) ac group by 1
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
         round(coalesce(hcost.c, 0) + coalesce(scost.c, 0) + coalesce(acost.c, 0), 0)
  from who
  left join hcost on hcost.person_id = who.id
  left join scost on scost.person_id = who.id
  left join acost on acost.person_id = who.id
  left join hrs on hrs.person_id = who.id
  left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                     where x.person_id = who.id and x.restaurant_id = rid and x.effective_from <= m1
                     order by x.effective_from desc limit 1) pr on true
  order by who.full_name;
end $function$;

CREATE OR REPLACE FUNCTION public.pin_status(rid uuid)
 RETURNS TABLE(person_id uuid, has_pin boolean, locked boolean, set_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, sp.person_id is not null, coalesce(sp.locked_until > now(), false), sp.set_at
  from public.people p left join public.staff_pins sp on sp.person_id = p.id
  where p.restaurant_id = rid and (app.can(rid, 'rota_edit', 2) or app.can(rid, 'hr_records', 1))
$function$;

CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and app.can(id, 'sales', 1)
  ),
  cut as (select case when d_to - d_from > 62 then least(d_to + 1, greatest(d_from, (now() at time zone 'Europe/Belgrade')::date - 35))
                      else d_from end as d),
  summ as (
    select ds.restaurant_id, ds.business_date as work_date, coalesce(ds.hours_worked, 0) as hours, coalesce(ds.night_hours, 0) as night_hours,
           0::numeric as unconfirmed_hours, coalesce(ds.labour_cost, 0) as cost, 0 as missing_rates
    from public.daily_summary ds
    where ds.restaurant_id in (select id from r) and ds.business_date >= d_from and ds.business_date < (select d from cut)
  ),
  missing as (
    select r.id as rid, g::date as day
    from r cross join generate_series(d_from, (select d from cut) - 1, interval '1 day') g
    where not exists (select 1 from summ s where s.restaurant_id = r.id and s.work_date = g::date)
  ),
  lab as (
    select * from app.labour(array(select id from r), (select d from cut), d_to) where (select d from cut) <= d_to
    union all
    select * from summ
    union all
    select l.* from app.labour(array(select distinct rid from missing), (select min(day) from missing), (select max(day) from missing)) l
    where exists (select 1 from missing m where m.rid = l.restaurant_id and m.day = l.work_date)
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
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $function$;

CREATE OR REPLACE FUNCTION public.request_leave_info(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare q record; p record; days int := 0; n int; yr int; back date; py jsonb := '{}';
begin
  select * into q from public.requests where id = req;
  if q is null then return null; end if;
  if not (q.person_id = app.me() or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1)) then return null; end if;
  select * into p from public.people where id = q.person_id;
  for yr in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    n := case when q.kind = 'annual_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)
              else app.leave_days(q.person_id, q.start_date, q.end_date, yr) end;
    days := days + n;
    if n > 0 then py := py || jsonb_build_object(yr::text, n); end if;
  end loop;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object('days', days, 'per_year', py, 'back', back, 'work_days', coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]));
end $function$;

CREATE OR REPLACE FUNCTION public.rota_plan(rid uuid, week date)
 RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'pay', 2) as pay, app.rules(rid) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, round(avg(c.sales_ex_vat), 0) as sales, round(avg(c.covers), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.person_id,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = s.person_id and x.restaurant_id = rid and x.effective_from <= s.work_date
                       order by x.effective_from desc limit 1) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  wt as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  pl as (
    select wt.day, sum(wt.h) as hours, count(distinct wt.person_id)::int as heads,
           sum(coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null then wt.h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                      + case when wt.monthly_gross is not null then 1 else 0 end))) as hourly_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(p.start_date, d.day, (select j from ok)) * 12 / 365) as cost
    from d join public.people p on p.id in (select distinct x.person_id from public.pay_rates x where x.monthly_gross is not null)
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral (select x.restaurant_id, x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.effective_from <= d.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null and pr.restaurant_id = rid
    group by d.day
  ),
  bt as (select b.labour_target_pct from public.restaurant_budgets b
         where b.restaurant_id = rid and b.month = date_trunc('month', week)::date),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round((coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100), 0) end,
         case when ok.pay and f.sales > 0
              then round(100 * (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100) / f.sales, 1) end,
         coalesce((select labour_target_pct from bt), g.target),
         f.set_by_hand, f.note
  from d cross join ok cross join g
  left join f on f.day = d.day left join pl on pl.day = d.day left join sal on sal.day = d.day
  where ok.m
  order by d.day
$function$;

CREATE OR REPLACE FUNCTION public.set_card_terminals(rid uuid, names text[])
 RETURNS text[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare clean text[];
begin
  if not app.can(rid, 'payroll', 2) then raise exception 'Only the GM or HR can set card terminals' using errcode = '42501'; end if;
  select coalesce(array_agg(x.n order by x.o), '{}') into clean
    from (select trim(n) as n, min(o) as o from unnest(names) with ordinality u(n, o) where trim(n) <> '' group by trim(n)) x;
  if cardinality(clean) > 8 then raise exception 'Up to 8 terminals' using errcode = '22023'; end if;
  update public.restaurants set card_terminals = clean where id = rid;
  return clean;
end $function$;

CREATE OR REPLACE FUNCTION public.set_standard_float(rid uuid, amount numeric)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not app.can(rid, 'payroll', 2) then raise exception 'Only the GM or HR can set the float' using errcode = '42501'; end if;
  if amount is not null and (amount = 'NaN'::numeric or amount < 0) then raise exception 'The float cannot be below zero' using errcode = '22023'; end if;
  update public.restaurants set standard_float = amount where id = rid;
  return amount;
end $function$;

CREATE OR REPLACE FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not app.can(rid, 'hr_records', 2) then raise exception 'Only the GM or HR can set the restaurant location' using errcode = '42501'; end if;
  if coalesce(acc, 9999) > 100 then
    raise exception 'The location is too rough (about % m). Step near a window or outside the entrance and try again', round(coalesce(acc, 0))
      using errcode = 'P0001';
  end if;
  update public.restaurants set latitude = round(lat, 6), longitude = round(lng, 6),
         clock_radius_m = coalesce(radius, clock_radius_m)
   where id = rid;
end $function$;

CREATE OR REPLACE FUNCTION public.start_login_reset(pid uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not (app.can(p.restaurant_id, 'hr_records', 2) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id))) then
    return false;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', p.restaurant_id));
  return true;
end $function$;

CREATE OR REPLACE FUNCTION app.can_grant(pid uuid, r app_role, rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when app.is_ceo() then app.role_rank(r) <= 3
    when rid is null then app.can(null, 'access', 2) and app.role_rank(r) < 4
    else app.can(rid, 'access', 1)
         and app.role_rank(r) < app.my_rank(rid)
         and (exists (select 1 from public.people where id = pid and restaurant_id = rid)
              or app.can(null, 'access', 2))
  end
$function$;

CREATE OR REPLACE FUNCTION public.set_pin(pid uuid, pin text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.can(rid, 'rota_edit', 2) or app.can(rid, 'hr_records', 1)) then raise exception 'Only a manager can set a PIN'; end if;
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
  if uid is not null and not app.can(rid, 'hr_records', 2) then
    raise exception 'Only HR can reset the PIN of someone who already signs in' using errcode = '42501';
  end if;
  insert into public.staff_pins (person_id, pin_hash, must_change, failed, locked_until, set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me())
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, must_change = true, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, case when uid is null then 'SET PIN' else 'RESET PIN' end,
          jsonb_build_object('person_id', pid, 'signed_in_before', uid is not null));
  -- a reset signs the person out everywhere
  if uid is not null and to_regclass('auth.sessions') is not null then
    execute 'delete from auth.sessions where user_id = $1' using uid;
  end if;
end $function$;

-- Z report photos follow End of day: Full to add, Limited to look. (Storage exists only on Supabase.)
do $$
begin
  if to_regclass('storage.objects') is null then return; end if;
  execute $p$alter policy z_reports_add on storage.objects with check ((bucket_id = 'z-reports') and (app.try_uuid((storage.foldername(name))[1]) is not null)
    and app.can(app.try_uuid((storage.foldername(name))[1]), 'end_of_day', 2) and (storage.filename(name) ~ '^\d{4}-\d\d-\d\d')
    and (not app.week_locked(app.try_uuid((storage.foldername(name))[1]), (left(storage.filename(name), 10))::date)))$p$;
  execute $p$alter policy z_reports_read on storage.objects using ((bucket_id = 'z-reports') and (app.try_uuid((storage.foldername(name))[1]) is not null)
    and app.can(app.try_uuid((storage.foldername(name))[1]), 'end_of_day', 1) and app.can(app.try_uuid((storage.foldername(name))[1]), 'sales', 1))$p$;
end $$;
