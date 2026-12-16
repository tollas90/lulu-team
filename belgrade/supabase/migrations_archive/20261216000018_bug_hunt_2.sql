-- Bug hunt 2 (15 Dec 2026): fixes from the database, sign-in, money and HR teams,
-- plus the team rota for staff (view only) and labour cost by department.

-- 1 Requests: cancelling your own request works again; a decision is stamped only when it is a decision,
--   and nothing about an earlier decision can be rewritten (doctor's note tick included).
create or replace function app.guard_requests_decide() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := app.me();
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $$;

-- 2 Requests: paid leave is 5 working days a calendar year in total (Art. 77), and sickness can be
--   recorded during annual leave or a day off (the leave days it covers go back to the person).
create or replace function app.guard_requests() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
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
    for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
      select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
        from public.requests q
       where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id;
      if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
        raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
      end if;
    end loop;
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
end $$;

-- Leave days taken: days covered by approved sickness are not used up.
create or replace function public.leave_left(pid uuid, yr int default extract(year from (now() at time zone 'Europe/Belgrade'))::int)
returns numeric language sql stable security invoker set search_path = public, pg_temp as $$
  with p as (
    select p.*, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(p.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(
             (select count(*) from generate_series(greatest(q.start_date, make_date(yr, 1, 1)),
                                                   least(q.end_date, make_date(yr, 12, 31)), interval '1 day') d
              where extract(isodow from d) < 6
                and not exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country
                                where rr.id = p.restaurant_id and ph.day = d::date)
                and not exists (select 1 from public.requests s where s.person_id = p.id and s.kind = 'sick'
                                  and s.status = 'approved' and d::date between s.start_date and s.end_date)))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'), 0)
  from p
$$;
revoke execute on function public.leave_left(uuid, int) from public, anon;
grant execute on function public.leave_left(uuid, int) to authenticated;

-- 3 Swaps: the colleague must work in the restaurant, and the person taking the shift cannot approve it.
create or replace function app.apply_swap() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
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
end $$;

-- 4 Pay items: no pay figures in messages for people who may not see pay; the third-of-pay cap is checked
--   for every month the new item runs, against everything else running in that month.
create or replace function app.guard_pay_change_new() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pay numeric; per_month numeric; months int; worst numeric;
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
  if new.kind in ('advance', 'loan', 'deduction') then
    select coalesce(x.monthly_gross, x.hourly_rate * coalesce((app.rules(new.restaurant_id) ->> 'salaried_month_hours')::numeric, 173.33))
      into pay from public.pay_rates x
     where x.person_id = new.person_id and x.effective_from <= new.effective_date
     order by x.effective_from desc limit 1;
    if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
    per_month := coalesce(new.monthly_installment, new.amount);
    months := greatest(1, ceil(new.amount / per_month)::int);
    -- the heaviest month while the new item runs
    select max(per_month + coalesce((
             select sum(coalesce(c.monthly_installment, c.amount)) from public.pay_changes c
              where c.person_id = new.person_id and c.id <> new.id and c.status in ('pending', 'approved')
                and c.kind in ('advance', 'loan', 'deduction', 'fine')
                and c.effective_date <= m
                and c.effective_date + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
      into worst
      from generate_series(new.effective_date, new.effective_date + ((months - 1) * interval '1 month'), interval '1 month') m;
    if worst > pay / 3 then
      if app.is_hr(new.restaurant_id) then
        raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
          round(worst), round(pay / 3) using errcode = '23514';
      end if;
      raise exception 'The deductions are over the limit of a third of pay. Spread them over more months' using errcode = '23514';
    end if;
  end if;
  return new;
end $$;

-- While deciding, nothing about the item itself changes (instalment, consent and decision number included).
create or replace function app.guard_pay_changes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  new.decided_at := now();
  return new;
end $$;

-- 5 End of day: voids over the limit are approved by a manager, not by the person closing.
create or replace function app.check_void_approver() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare lim numeric;
begin
  if auth.uid() is null or new.void_approver_id is null then return new; end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or new.void_approver_id is distinct from old.void_approver_id
          or row(new.voids, new.comps) is distinct from row(old.voids, old.comps))
     and (new.void_approver_id = coalesce(new.closed_by, app.me()) or new.void_approver_id = app.me()
          or app.person_rank(new.void_approver_id) < 1) then
    raise exception 'The approver must be a manager, and not the person closing' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists check_void_approver on public.daily_closes;
create trigger check_void_approver before insert or update on public.daily_closes
  for each row execute function app.check_void_approver();

-- 6 People: on your own record you change only your contact details; HR changes the rest.
create or replace function app.guard_people() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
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
end $$;

-- 7 Anonymising leavers: really removes the sign-in and the personal details, also from the audit trail.
create or replace function public.anonymise_leavers(years int default 3) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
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
         date_of_birth = null, no_nights_until = null, user_id = null
   where p.id = any (ids);
  get diagnostics n = row_count;
  alter table public.people enable trigger guard_people_names;
  perform set_config('app.linking', 'off', true);
  delete from public.staff_pins where person_id = any (ids);
  delete from public.person_checks where person_id = any (ids);
  -- the audit trail keeps that something changed, not the old name, email or date of birth
  update public.audit_log set old_row = null, new_row = null
   where table_name in ('people', 'person_checks', 'staff_pins') and row_id in (select unnest(ids)::text);
  if uids is not null then delete from auth.users where id = any (uids); end if;
  return n;
end $$;
revoke execute on function public.anonymise_leavers(int) from public, anon;
grant execute on function public.anonymise_leavers(int) to authenticated;

-- 8 Audit: rows of tables without an id can be traced (restaurant and month, person and item).
create or replace function app.audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare o jsonb; n jsonb; k text; j jsonb; rid text;
begin
  j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  rid := coalesce(j ->> 'id', nullif(concat_ws(':', j ->> 'person_id', j ->> 'item', j ->> 'restaurant_id', j ->> 'month', j ->> 'day'), ''), '');
  if tg_op = 'UPDATE' then
    o := to_jsonb(old); n := to_jsonb(new);
    for k in select key from jsonb_each(n) loop
      if k not in ('id', 'person_id', 'restaurant_id', 'item', 'month', 'day') and o -> k is not distinct from n -> k then
        o := o - k; n := n - k;
      end if;
    end loop;
    if o = n then return new; end if;
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), tg_table_name, rid, tg_op, o, n);
    return new;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), tg_table_name, rid, tg_op,
          case when tg_op = 'DELETE' then to_jsonb(old) end,
          case when tg_op = 'INSERT' then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

-- 9 HR alerts: an expired health certificate stays on the list until it is renewed.
create or replace function public.hr_alerts()
returns table (person_id uuid, full_name text, restaurant_id uuid, what text, due date, days int)
language sql stable security definer set search_path = public, pg_temp as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where app.is_manager(p.restaurant_id) and (p.end_date is null or p.end_date >= t.d - 30))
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
  order by 6 nulls first, 2
$$;
revoke execute on function public.hr_alerts() from public, anon;
grant execute on function public.hr_alerts() to authenticated;

-- 10 Under-18 and protected-period warnings count shifts in every group restaurant.
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from app.rota_warnings_base(rid, week)
  union all
  (with s as (
     select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until,
            (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h,
            app.night_minutes(sh.start_at, sh.end_at, '22:00', '06:00') as night_m
     from public.shifts sh join public.people p on p.id = sh.person_id
     where sh.kind = 'work' and sh.work_date between week and week + 6 and app.is_manager(rid)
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
$$;
revoke execute on function public.rota_warnings(uuid, date) from public, anon;
grant execute on function public.rota_warnings(uuid, date) to authenticated;

-- 11 Sign-in: a manager's rank no longer counts once they have left; resetting a manager's sign-in is
--    checked here (not in the edge function) and written to the audit trail; old sessions can be ended.
create or replace function app.my_rank(rid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(max(app.role_rank(ra.role)), -1)
  from public.role_assignments ra join public.people p on p.id = ra.person_id
  where p.user_id = auth.uid() and (ra.restaurant_id is null or ra.restaurant_id = rid)
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and (ra.role = 'staff' or app.strong_session())
$$;

create or replace function public.start_login_reset(pid uuid) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not (app.is_hr(p.restaurant_id) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id))) then
    return false;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', p.restaurant_id));
  return true;
end $$;
revoke execute on function public.start_login_reset(uuid) from public, anon;
grant execute on function public.start_login_reset(uuid) to authenticated;

do $$ begin
  if to_regclass('auth.sessions') is not null then
    execute $f$
      create or replace function public.end_sessions(uid uuid) returns void
      language sql security definer set search_path = public, pg_temp as $b$
        delete from auth.sessions where user_id = uid
      $b$
    $f$;
    execute 'revoke execute on function public.end_sessions(uuid) from public, anon, authenticated';
    execute 'grant execute on function public.end_sessions(uuid) to service_role';
  end if;
end $$;

-- A connection with no address shares one bucket instead of having no limit at all.
create or replace function public.login_allowed(ip text) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare k text := coalesce(nullif(trim(ip), ''), 'unknown'); n int;
begin
  select count(*) into n from app.login_attempts where login_attempts.ip = k and at > now() - interval '15 minutes';
  insert into app.login_attempts (ip) values (k);
  return n < 30;
end $$;
revoke execute on function public.login_allowed(text) from public, anon, authenticated;
grant execute on function public.login_allowed(text) to service_role;

-- PIN checks for unknown names cost the same as real ones (stored PINs use cost 8).
create or replace function public.pin_login(rcode text, uname text, upin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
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
                               then now() + least(interval '8 hours', interval '15 minutes' * power(2, sp.lock_count)) end,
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
end $$;
revoke all on function public.pin_login(text, text, text) from public, anon, authenticated;
grant execute on function public.pin_login(text, text, text) to service_role;

-- 12 Z report photos: a new file each time (never replaced), and none for a locked week.
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists z_reports_replace on storage.objects';
    execute 'drop policy if exists z_reports_add on storage.objects';
    execute $p$create policy z_reports_add on storage.objects for insert to authenticated
      with check (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.is_manager(app.try_uuid((storage.foldername(name))[1]))
                  and storage.filename(name) ~ '^\d{4}-\d\d-\d\d'
                  and not app.week_locked(app.try_uuid((storage.foldername(name))[1]), left(storage.filename(name), 10)::date))$p$;
  end if;
end $$;

-- 13a Position (job title): on the person's record, and on each shift (taken from the person, can differ that day).
alter table public.people add column if not exists job_title text check (job_title is null or length(trim(job_title)) between 1 and 60);
alter table public.shifts add column if not exists job_title text check (job_title is null or length(trim(job_title)) between 1 and 60);
grant insert (job_title) on public.people to authenticated;
grant update (job_title) on public.people to authenticated;
create or replace function app.shift_position() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.job_title is null and (tg_op = 'INSERT' or new.person_id is distinct from old.person_id) then
    select job_title into new.job_title from public.people where id = new.person_id;
  end if;
  return new;
end $$;
drop trigger if exists shift_position on public.shifts;
create trigger shift_position before insert or update on public.shifts
  for each row execute function app.shift_position();

-- 13 Team rota for staff, view only: names, departments and work times of a published week. No notes, no absences.
create or replace function public.team_rota(rid uuid, week date)
returns table (person_id uuid, full_name text, department text, job_title text, work_date date, start_at timestamp, end_at timestamp)
language sql stable security definer set search_path = public, pg_temp as $$
  select s.person_id, p.full_name, d.name, coalesce(s.job_title, p.job_title), s.work_date, s.start_at, s.end_at
  from public.shifts s
  join public.people p on p.id = s.person_id
  left join public.departments d on d.id = coalesce(s.department_id, p.department_id)
  where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
    and app.is_member(rid)
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid
                  and w.week_start = week - (extract(isodow from week)::int - 1) and w.status <> 'draft')
  order by d.sort_order nulls last, d.name, p.full_name, s.work_date, s.start_at
$$;
revoke execute on function public.team_rota(uuid, date) from public, anon;
grant execute on function public.team_rota(uuid, date) to authenticated;

-- 14 Labour by department: the same costing as the control centre (confirmed hours x rate, premiums,
--    salaries per day, paid absences, employer contributions), split by each person's department.
--    Hours for every manager; cost only for GM, area manager, group HR and owner.
create or replace function public.labour_by_department(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, department_id uuid, department text, section text,
               people int, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  rids as (select array_agg(id) as a from r),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  hd as (
    select hd.*, app.rules(hd.restaurant_id) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd, rids
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids.a) and h2.work_date between d_from and d_to)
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
    from rated x, rids
    where x.work_date between d_from and d_to and x.restaurant_id = any (rids.a)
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
    , rids
    where pr.restaurant_id = any (rids.a)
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
    , rids
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick')
      and q.restaurant_id = any (rids.a) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd) < 6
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
end $$;
revoke execute on function public.labour_by_department(date, date) from public, anon;
grant execute on function public.labour_by_department(date, date) to authenticated;
