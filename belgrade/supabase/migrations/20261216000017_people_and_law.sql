-- 360 decisions, batch 3: people and Serbian labour law, swaps, privacy, audit log, sign-in limits.
-- Safe to run more than once.
--  1. Contract type, contract end, probation end; date of birth; "no night work or overtime until" (protected
--     periods such as pregnancy or a doctor's order). Alerts 30 and 7 days ahead.
--  2. Starter and leaver checklists with dates; the health certificate (sanitarni pregled) has an expiry.
--  3. Rota warnings for under-18s (8 h a day, 35 h a week, no nights) and protected periods (no nights, no overtime).
--  4. Pay items: "fine" becomes a disciplinary deduction tied to its written decision; advances and loans need
--     signed consent; any monthly deduction is at most 1/3 of monthly pay.
--  5. Leave decision 15 days ahead (rule pack value; the page warns and prints the decision letter).
--  6. Swaps: the manager approves only after the colleague agreed; approving moves the shift.
--  7. Privacy: "my data" export, anonymising leavers after the retention period.
--  8. Audit log keeps only the fields that changed, for 12 months.
--  9. Staff sign-in: at most 30 tries per connection in 15 minutes (used by the staff-login function).

-- 1 ------------------------------------------------------------------------------------------------
alter table public.people
  add column if not exists contract_type   text not null default 'indefinite',
  add column if not exists contract_end    date,
  add column if not exists probation_end   date,
  add column if not exists date_of_birth   date,
  add column if not exists no_nights_until date;
alter table public.people drop constraint if exists people_contract_type_ok;
alter table public.people add constraint people_contract_type_ok
  check (contract_type in ('indefinite', 'fixed_term', 'temporary', 'student', 'supplementary', 'part_time'));
alter table public.people drop constraint if exists people_contract_end_ok;   -- the page asks for an end date; no hard rule
alter table public.people drop constraint if exists people_birth_ok;
alter table public.people add constraint people_birth_ok
  check (date_of_birth is null or date_of_birth between date '1930-01-01' and current_date - interval '15 years') not valid;
update public.people set contract_type = 'temporary' where employment_type = 'casual' and contract_type = 'indefinite';
grant insert (contract_type, contract_end, probation_end, date_of_birth, no_nights_until) on public.people to authenticated;
grant update (contract_type, contract_end, probation_end, date_of_birth, no_nights_until) on public.people to authenticated;

-- 2 ------------------------------------------------------------------------------------------------
create table if not exists public.person_checks (
  person_id  uuid not null references public.people(id) on delete cascade,
  item       text not null check (item in ('contract_signed', 'croso_registered', 'safety_training', 'health_check',
                                          'croso_deregistered', 'final_pay', 'unused_leave_paid', 'equipment_returned')),
  done_on    date,
  expires_on date,
  note       text,
  set_by     uuid references public.people(id),
  set_at     timestamptz not null default now(),
  primary key (person_id, item)
);
alter table public.person_checks enable row level security;
alter table public.person_checks force row level security;
revoke all on public.person_checks from anon;
grant select, insert, update, delete on public.person_checks to authenticated;
drop policy if exists read_checks on public.person_checks;
create policy read_checks on public.person_checks for select to authenticated
  using (person_id = app.me() or exists (select 1 from public.people p where p.id = person_id and app.is_manager(p.restaurant_id)));
drop policy if exists write_checks on public.person_checks;
create policy write_checks on public.person_checks for all to authenticated
  using (exists (select 1 from public.people p where p.id = person_id and app.is_manager(p.restaurant_id)))
  with check (exists (select 1 from public.people p where p.id = person_id and app.is_manager(p.restaurant_id)));
drop trigger if exists stamp on public.person_checks;
create trigger stamp before insert or update on public.person_checks for each row execute function app.stamp_setter();
drop trigger if exists audit on public.person_checks;
create trigger audit after insert or update or delete on public.person_checks for each row execute function app.audit();

-- What needs HR's attention in the restaurants this person manages.
create or replace function public.hr_alerts()
returns table (person_id uuid, full_name text, restaurant_id uuid, what text, due date, days int)
language sql stable security definer set search_path = public, pg_temp as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where app.is_manager(p.restaurant_id) and (p.end_date is null or p.end_date >= t.d - 30))
  select p.id, p.full_name, p.restaurant_id, x.what, x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end),
    ('Probation ends', p.probation_end),
    ('Health certificate expires', (select c.expires_on from public.person_checks c where c.person_id = p.id and c.item = 'health_check')),
    ('No night work or overtime until', p.no_nights_until)
  ) x(what, due)
  where x.due is not null and x.due between t.d - 3 and t.d + 30 and (p.end_date is null or p.end_date >= t.d)
  union all
  -- food staff with no health certificate at all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  -- leavers in the last 30 days with their leaver list not finished
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  order by 6 nulls first, 2
$$;
revoke execute on function public.hr_alerts() from public, anon;
grant execute on function public.hr_alerts() to authenticated;

-- 3 ------------------------------------------------------------------------------------------------
do $$ begin
  if to_regprocedure('app.rota_warnings_base(uuid, date)') is null then
    alter function public.rota_warnings(uuid, date) set schema app;
    alter function app.rota_warnings(uuid, date) rename to rota_warnings_base;
  end if;
end $$;
revoke execute on function app.rota_warnings_base(uuid, date) from public, anon, authenticated;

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
     where sh.restaurant_id = rid and sh.kind = 'work' and sh.work_date between week and week + 6 and app.is_manager(rid)
   ),
   minor as (select * from s where date_of_birth is not null and age(work_date, date_of_birth) < interval '18 years'),
   prot as (select * from s where no_nights_until is not null and work_date <= no_nights_until)
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor where night_m > 0
   union all
   select person_id, full_name, work_date, format('Under 18: %s h on one day; the limit is 8 h', round(h, 1)) from minor where h > 8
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

-- 4 ------------------------------------------------------------------------------------------------
alter table public.pay_changes
  add column if not exists decision_ref        text,      -- number and date of the written decision (rešenje)
  add column if not exists consent             boolean not null default false,   -- signed consent received
  add column if not exists monthly_installment numeric(12,2) check (monthly_installment > 0);
alter table public.pay_changes drop constraint if exists pay_changes_kind_check;
alter table public.pay_changes add constraint pay_changes_kind_check
  check (kind in ('rate_change', 'advance', 'loan', 'fine', 'deduction', 'bonus', 'settlement'));

create or replace function app.guard_pay_change_new() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare pay numeric; per_month numeric; others numeric;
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
    -- other approved or waiting deductions still running in that month
    select coalesce(sum(coalesce(c.monthly_installment, c.amount)), 0) into others from public.pay_changes c
     where c.person_id = new.person_id and c.id <> new.id and c.status in ('pending', 'approved')
       and c.kind in ('advance', 'loan', 'deduction', 'fine')
       and c.effective_date <= new.effective_date
       and c.effective_date + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > new.effective_date;
    if per_month + others > pay / 3 then
      raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
        round(per_month + others), round(pay / 3) using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_pay_change_new on public.pay_changes;
create trigger guard_pay_change_new before insert on public.pay_changes
  for each row execute function app.guard_pay_change_new();

-- 5 ------------------------------------------------------------------------------------------------
update public.rule_packs set rules = rules || jsonb_build_object('leave_notice_days', 15, 'sick_pay_pct', 65)
 where code = 'RS' and (rules ->> 'leave_notice_days' is distinct from '15' or rules ->> 'sick_pay_pct' is null);

-- 6 ------------------------------------------------------------------------------------------------
create or replace function app.apply_swap() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare moved int;
begin
  if new.kind <> 'swap' or new.status <> 'approved' or old.status = 'approved' then return new; end if;
  if new.swap_agreed_at is null then
    raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514';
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
drop trigger if exists apply_swap on public.requests;
create trigger apply_swap before update on public.requests
  for each row execute function app.apply_swap();

-- 7 ------------------------------------------------------------------------------------------------
create or replace function public.my_data() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'exported_at', now(),
    'person', (select to_jsonb(p) - 'user_id' from public.people p where p.id = app.me()),
    'access', (select coalesce(jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant', r.name)), '[]') from public.role_assignments ra
               left join public.restaurants r on r.id = ra.restaurant_id where ra.person_id = app.me()),
    'pay_rates', (select coalesce(jsonb_agg(to_jsonb(x) - 'set_by' order by x.effective_from), '[]') from public.pay_rates x where x.person_id = app.me()),
    'pay_items', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'amount', c.amount, 'date', c.effective_date, 'status', c.status, 'note', c.note) order by c.effective_date), '[]')
                  from public.pay_changes c where c.person_id = app.me()),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('day', s.work_date, 'kind', s.kind, 'start', s.start_at, 'end', s.end_at, 'break_min', s.break_min) order by s.work_date), '[]')
               from public.shifts s where s.person_id = app.me()),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('day', h.work_date, 'start', h.start_at, 'end', h.end_at, 'break_min', h.break_min, 'confirmed', h.confirmed_by is not null) order by h.work_date), '[]')
              from public.hours h where h.person_id = app.me()),
    'clock', (select coalesce(jsonb_agg(jsonb_build_object('day', c.work_date, 'in', c.in_at, 'out', c.out_at, 'distance_m', c.in_distance_m) order by c.in_at), '[]')
              from public.clock_entries c where c.person_id = app.me()),
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('kind', q.kind, 'from', q.start_date, 'to', q.end_date, 'status', q.status, 'note', q.note, 'reason', q.reason) order by q.start_date), '[]')
                 from public.requests q where q.person_id = app.me()),
    'checks', (select coalesce(jsonb_agg(jsonb_build_object('item', c.item, 'done_on', c.done_on, 'expires_on', c.expires_on)), '[]')
               from public.person_checks c where c.person_id = app.me()))
  where app.me() is not null
$$;
revoke execute on function public.my_data() from public, anon;
grant execute on function public.my_data() to authenticated;

-- Leavers older than the retention period lose their name and personal details; worked hours and money stay
-- for the accounts, under "Former employee". Only an owner runs it, after counsel confirms the period.
create or replace function public.anonymise_leavers(years int default 3) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  if not app.is_owner() then raise exception 'Only an owner can anonymise records' using errcode = '42501'; end if;
  if years < 1 then raise exception 'Keep at least one year' using errcode = '22023'; end if;
  alter table public.people disable trigger guard_people_names;
  update public.people p set full_name = 'Former employee ' || left(p.id::text, 8), email = null, phone = null,
         date_of_birth = null, no_nights_until = null, user_id = null
   where p.end_date < (now() at time zone 'Europe/Belgrade')::date - make_interval(years => years)
     and p.full_name not like 'Former employee %';
  get diagnostics n = row_count;
  alter table public.people enable trigger guard_people_names;
  delete from public.staff_pins sp using public.people p where p.id = sp.person_id and p.full_name like 'Former employee %';
  delete from public.person_checks c using public.people p where p.id = c.person_id and p.full_name like 'Former employee %';
  -- clock entries keep only the distance from the restaurant, never coordinates, so they stay as they are
  return n;
end $$;
revoke execute on function public.anonymise_leavers(int) from public, anon;
grant execute on function public.anonymise_leavers(int) to authenticated;

-- 8 ------------------------------------------------------------------------------------------------
create or replace function app.audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare o jsonb; n jsonb; k text;
begin
  if tg_op = 'UPDATE' then
    o := to_jsonb(old); n := to_jsonb(new);
    -- keep only the fields that changed (plus nothing at all when nothing changed)
    for k in select key from jsonb_each(n) loop
      if o -> k is not distinct from n -> k then o := o - k; n := n - k; end if;
    end loop;
    if n = '{}'::jsonb then return new; end if;
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), tg_table_name, coalesce(to_jsonb(new) ->> 'id', to_jsonb(new) ->> 'person_id', ''), tg_op, o, n);
    return new;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), tg_table_name,
          coalesce((case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end) ->> 'id',
                   (case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end) ->> 'person_id', ''),
          tg_op,
          case when tg_op = 'DELETE' then to_jsonb(old) end,
          case when tg_op = 'INSERT' then to_jsonb(new) end);
  return coalesce(new, old);
end $$;
create index if not exists audit_log_at on public.audit_log (at);

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-audit-trim';
  perform cron.schedule('belgrade-audit-trim', '15 3 1 * *', $j$delete from public.audit_log where at < now() - interval '12 months'$j$);
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-login-trim';
  perform cron.schedule('belgrade-login-trim', '45 * * * *', $j$delete from app.login_attempts where at < now() - interval '1 day'$j$);
exception when others then
  raise notice 'Audit trim not scheduled here (%). On Supabase it needs the pg_cron extension.', sqlerrm;
end $$;

-- 9 ------------------------------------------------------------------------------------------------
create table if not exists app.login_attempts (
  ip text not null,
  at timestamptz not null default now()
);
create index if not exists login_attempts_ip_at on app.login_attempts (ip, at);
revoke all on app.login_attempts from public, anon, authenticated;

-- Called by the staff-login function (service role) before each PIN check.
create or replace function public.login_allowed(ip text) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  if coalesce(ip, '') = '' then return true; end if;
  select count(*) into n from app.login_attempts a where a.ip = login_allowed.ip and a.at > now() - interval '15 minutes';
  insert into app.login_attempts (ip) values (login_allowed.ip);
  return n < 30;
end $$;
revoke execute on function public.login_allowed(text) from public, anon, authenticated;

-- re-run the earlier cron block now that the table exists (first run of this file)
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-login-trim';
  perform cron.schedule('belgrade-login-trim', '45 * * * *', $j$delete from app.login_attempts where at < now() - interval '1 day'$j$);
exception when others then null;
end $$;
