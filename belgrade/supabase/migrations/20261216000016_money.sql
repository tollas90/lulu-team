-- 360 decisions, batch 2: money and End of day. Safe to run more than once.
--  1. VAT: the 20% and 10% VAT from the Z report; every report uses sales without VAT.
--  2. Float, paid-outs (with a reason) and card tips paid out in cash: expected cash is worked out.
--  3. Card terminals: named per restaurant, one batch total each.
--  4. Voids and comps over a limit need a named approver and a reason; Z report number and photo.
--  5. Closes and pay rates lock with the week; HR reopens a week only with a reason; who changed a close and when.
--  6. Monthly sales budget and labour target per restaurant; "vs last year" (same weekday, 364 days back).
--  7. Seniority (minuli rad) 0.4% a year on top of the pay entered.
--  8. Absence types (sick with a doctor's note tick, paid, unpaid, maternity); approved leave costed at the
--     person's average day, sick days at 65%.
--  9. Manual forecast per day.
-- 10. Payroll month per person (for the CSV), adoption figures for the control centre.
-- 11. Requests: only the decision can change again (the update guard had been replaced by the insert guard).

-- 1-2 ----------------------------------------------------------------------------------------------
alter table public.daily_closes
  add column if not exists vat_20          numeric(14,2) not null default 0,
  add column if not exists vat_10          numeric(14,2) not null default 0,
  add column if not exists float_amount    numeric(14,2) not null default 0,   -- change left in the till, taken off the count
  add column if not exists paid_outs       numeric(14,2) not null default 0,   -- cash taken from the till for a purchase
  add column if not exists paid_out_reason text,
  add column if not exists tips_paid_cash  numeric(14,2) not null default 0,   -- card tips handed to staff from the till
  add column if not exists terminals       jsonb,                              -- [{"name": "Bar", "amount": 123}]
  add column if not exists z_number        text,
  add column if not exists void_approver_id uuid references public.people(id),
  add column if not exists void_reason     text,
  add column if not exists edited_by       uuid references public.people(id),
  add column if not exists edited_at       timestamptz;

do $$ begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'daily_closes' and column_name = 'sales_ex_vat') then
    alter table public.daily_closes add column sales_ex_vat numeric(14,2) generated always as (net_sales - vat_20 - vat_10) stored;
  end if;
  -- Cash difference: (counted minus float) against (POS cash minus paid-outs minus card tips paid in cash).
  if not exists (select 1 from pg_attribute a where a.attrelid = 'public.daily_closes'::regclass and a.attname = 'cash_diff'
                 and pg_get_expr((select adbin from pg_attrdef d where d.adrelid = a.attrelid and d.adnum = a.attnum), a.attrelid) like '%float_amount%') then
    alter table public.daily_closes drop constraint if exists daily_closes_check;
    alter table public.daily_closes drop column cash_diff;
    alter table public.daily_closes add column cash_diff numeric(14,2)
      generated always as ((cash_counted - float_amount) - (cash_expected - paid_outs - tips_paid_cash)) stored;
  end if;
end $$;

alter table public.daily_closes drop constraint if exists daily_closes_cash_diff_reason;
alter table public.daily_closes add constraint daily_closes_cash_diff_reason
  check (cash_diff = 0 or (coalesce(trim(diff_reason), '') <> '' and witness_id is not null and witness_id <> closed_by)) not valid;
alter table public.daily_closes drop constraint if exists daily_closes_money_ok;
alter table public.daily_closes add constraint daily_closes_money_ok
  check (vat_20 >= 0 and vat_10 >= 0 and vat_20 + vat_10 <= net_sales and float_amount >= 0 and paid_outs >= 0
         and tips_paid_cash >= 0 and (paid_outs = 0 or coalesce(trim(paid_out_reason), '') <> '')) not valid;
do $$ begin
  begin alter table public.daily_closes validate constraint daily_closes_cash_diff_reason; exception when check_violation then null; end;
  begin alter table public.daily_closes validate constraint daily_closes_money_ok; exception when check_violation then null; end;
end $$;

-- 3-4 ----------------------------------------------------------------------------------------------
alter table public.restaurants add column if not exists card_terminals text[] not null default '{}';
alter table public.group_settings add column if not exists void_approval_limit numeric(14,2) not null default 5000;
comment on column public.group_settings.void_approval_limit is
  'Voids plus comps above this (RSD, per night) need a named approver and a reason on the close.';

-- Terminals are set by the GM or HR (restaurants are otherwise owner-only to change).
create or replace function public.set_card_terminals(rid uuid, names text[]) returns text[]
language plpgsql security definer set search_path = public, pg_temp as $$
declare clean text[];
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can set card terminals' using errcode = '42501'; end if;
  select coalesce(array_agg(x.n order by x.o), '{}') into clean
    from (select trim(n) as n, min(o) as o from unnest(names) with ordinality u(n, o) where trim(n) <> '' group by trim(n)) x;
  if cardinality(clean) > 8 then raise exception 'Up to 8 terminals' using errcode = '22023'; end if;
  update public.restaurants set card_terminals = clean where id = rid;
  return clean;
end $$;
revoke execute on function public.set_card_terminals(uuid, text[]) from public, anon;
grant execute on function public.set_card_terminals(uuid, text[]) to authenticated;

-- 5 ------------------------------------------------------------------------------------------------
alter table public.rota_weeks
  add column if not exists locked_at     timestamptz,
  add column if not exists locked_by     uuid references public.people(id),
  add column if not exists reopen_reason text,
  add column if not exists reopened_by   uuid references public.people(id),
  add column if not exists reopened_at   timestamptz;

create or replace function app.guard_rota_weeks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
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
  if new.status = 'locked' and old.status <> 'locked' then
    new.locked_by := app.me();
    new.locked_at := now();
  end if;
  return new;
end $$;

-- Pay rates: none dated inside or before a locked week of that restaurant.
alter table public.pay_rates
  add column if not exists set_by uuid references public.people(id),
  add column if not exists set_at timestamptz default now();

create or replace function app.guard_pay_rates() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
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
end $$;
drop trigger if exists guard_pay_rates on public.pay_rates;
create trigger guard_pay_rates before insert or update or delete on public.pay_rates
  for each row execute function app.guard_pay_rates();

-- Close the day: locked with its week; voids over the limit; terminals add up; who changed it.
create or replace function app.guard_closes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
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
  if tg_op = 'INSERT' and coalesce(trim(new.z_number), '') = '' then
    raise exception 'Enter the Z report number' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    new.edited_by := app.me();
    new.edited_at := now();
  end if;
  return new;
end $$;
drop trigger if exists guard_closes on public.daily_closes;
create trigger guard_closes before insert or update on public.daily_closes
  for each row execute function app.guard_closes();

drop policy if exists owner_delete on public.daily_closes;
create policy owner_delete on public.daily_closes for delete to authenticated
  using (app.is_owner() and not app.week_locked(restaurant_id, business_date));

-- Z report photos: private bucket, one folder per restaurant, managers of that restaurant only.
create or replace function app.try_uuid(t text) returns uuid
language plpgsql immutable as $$
begin return t::uuid; exception when others then return null; end $$;

do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('z-reports', 'z-reports', false, 3145728, array['image/jpeg', 'image/png', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                                   allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists z_reports_read on storage.objects';
    execute 'drop policy if exists z_reports_add on storage.objects';
    execute 'drop policy if exists z_reports_replace on storage.objects';
    execute $p$create policy z_reports_read on storage.objects for select to authenticated
      using (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
             and app.is_manager(app.try_uuid((storage.foldername(name))[1])))$p$;
    execute $p$create policy z_reports_add on storage.objects for insert to authenticated
      with check (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.is_manager(app.try_uuid((storage.foldername(name))[1])))$p$;
    execute $p$create policy z_reports_replace on storage.objects for update to authenticated
      using (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
             and app.is_manager(app.try_uuid((storage.foldername(name))[1])))$p$;
  end if;
end $$;

-- 6 ------------------------------------------------------------------------------------------------
create table if not exists public.restaurant_budgets (
  restaurant_id     uuid not null references public.restaurants(id) on delete cascade,
  month             date not null check (extract(day from month) = 1),
  sales_budget      numeric(14,2) check (sales_budget >= 0),          -- sales without VAT
  labour_target_pct numeric(5,2) check (labour_target_pct > 0 and labour_target_pct < 100),
  set_by            uuid references public.people(id),
  set_at            timestamptz not null default now(),
  primary key (restaurant_id, month)
);
alter table public.restaurant_budgets enable row level security;
alter table public.restaurant_budgets force row level security;
revoke all on public.restaurant_budgets from anon;
grant select, insert, update, delete on public.restaurant_budgets to authenticated;
drop policy if exists managers_read on public.restaurant_budgets;
create policy managers_read on public.restaurant_budgets for select to authenticated using (app.is_manager(restaurant_id));
drop policy if exists leaders_write on public.restaurant_budgets;
create policy leaders_write on public.restaurant_budgets for all to authenticated
  using (app.has_role(restaurant_id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]))
  with check (app.has_role(restaurant_id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]));

-- 9 ------------------------------------------------------------------------------------------------
create table if not exists public.forecast_overrides (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  day           date not null,
  sales         numeric(14,2) check (sales >= 0),       -- without VAT
  covers        int check (covers >= 0),
  note          text,
  set_by        uuid references public.people(id),
  set_at        timestamptz not null default now(),
  primary key (restaurant_id, day),
  check (sales is not null or covers is not null)
);
alter table public.forecast_overrides enable row level security;
alter table public.forecast_overrides force row level security;
revoke all on public.forecast_overrides from anon;
grant select, insert, update, delete on public.forecast_overrides to authenticated;
drop policy if exists managers_read on public.forecast_overrides;
create policy managers_read on public.forecast_overrides for select to authenticated using (app.is_manager(restaurant_id));
drop policy if exists leaders_write on public.forecast_overrides;
create policy leaders_write on public.forecast_overrides for all to authenticated
  using (app.has_role(restaurant_id, array['gm', 'area_manager', 'owner']::public.app_role[]))
  with check (app.has_role(restaurant_id, array['gm', 'area_manager', 'owner']::public.app_role[]));

create or replace function app.stamp_setter() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null then new.set_by := app.me(); end if;
  new.set_at := now();
  return new;
end $$;
drop trigger if exists stamp on public.restaurant_budgets;
create trigger stamp before insert or update on public.restaurant_budgets for each row execute function app.stamp_setter();
drop trigger if exists stamp on public.forecast_overrides;
create trigger stamp before insert or update on public.forecast_overrides for each row execute function app.stamp_setter();
drop trigger if exists audit on public.restaurant_budgets;
create trigger audit after insert or update or delete on public.restaurant_budgets for each row execute function app.audit();
drop trigger if exists audit on public.forecast_overrides;
create trigger audit after insert or update or delete on public.forecast_overrides for each row execute function app.audit();

-- 8 ------------------------------------------------------------------------------------------------
alter table public.requests drop constraint if exists requests_kind_check;
alter table public.requests add constraint requests_kind_check
  check (kind in ('day_off', 'annual_leave', 'swap', 'sick', 'paid_leave', 'unpaid_leave', 'maternity'));
alter table public.requests
  add column if not exists doctor_note boolean not null default false,
  add column if not exists reason      text;   -- paid leave: wedding, birth, death of a family member...
alter table public.requests drop constraint if exists requests_paid_leave_reason;
alter table public.requests add constraint requests_paid_leave_reason
  check (kind <> 'paid_leave' or coalesce(trim(reason), '') <> '') not valid;

-- Managers record sickness and other absences for their staff; staff can also tell them.
drop policy if exists manager_record on public.requests;
create policy manager_record on public.requests for insert to authenticated
  with check (app.is_manager(restaurant_id) and person_id <> app.me() and app.works_at(person_id, restaurant_id)
              and kind in ('sick', 'paid_leave', 'unpaid_leave', 'maternity')
              and swap_agreed_at is null and (decided_by is null or decided_by = app.me())
              and status in ('pending', 'approved'));

create or replace function app.guard_requests() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare yr int; want int; pend int; left_now numeric; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if new.kind <> 'swap' and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind <> 'swap'
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  -- Sickness can be reported for the last 7 days; everything else is asked ahead.
  if new.person_id = app.me() and new.start_date < today - (case when new.kind = 'sick' then 7 else 0 end) then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
     + (case when extract(year from new.end_date) <> extract(year from new.start_date)
             then app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int) else 0 end) > 5 then
      raise exception 'Paid leave is up to 5 working days' using errcode = '22023';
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
end $$;
drop trigger if exists guard_requests on public.requests;
create trigger guard_requests before insert on public.requests
  for each row execute function app.guard_requests();

-- 11: when deciding, only the decision changes (the doctor's note tick can still be set by a manager).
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
  if new.status is distinct from old.status then
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  return new;
end $$;
drop trigger if exists guard_requests_decide on public.requests;
create trigger guard_requests_decide before update on public.requests
  for each row execute function app.guard_requests_decide();

-- Managers can tick "doctor's note received" on an approved sick record.
drop policy if exists manager_note on public.requests;
create policy manager_note on public.requests for update to authenticated
  using (app.is_manager(restaurant_id) and person_id <> app.me() and kind = 'sick' and status = 'approved')
  with check (app.is_manager(restaurant_id) and person_id <> app.me() and kind = 'sick' and status = 'approved');

-- 7-8 Labour cost --------------------------------------------------------------------------------------
-- Seniority: full years since the start date, 0.4% each (rule pack value seniority_pct_per_year).
create or replace function app.seniority(start_d date, d date, j jsonb) returns numeric
language sql immutable as $$
  select 1 + coalesce((j ->> 'seniority_pct_per_year')::numeric, 0.4) / 100
           * greatest(0, coalesce(extract(year from age(d, start_d)), 0))
$$;

create or replace function app.labour(rids uuid[], d_from date, d_to date)
returns table (restaurant_id uuid, work_date date, hours numeric, night_hours numeric,
               unconfirmed_hours numeric, cost numeric, missing_rates int)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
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
      and extract(isodow from dd) < 6
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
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
$$;
revoke execute on function app.labour(uuid[], date, date) from public, anon, authenticated;

-- 9 Rota plan: sales without VAT, a typed forecast wins, seniority in planned cost.
drop function if exists public.rota_plan(uuid, date);
create function public.rota_plan(rid uuid, week date)
returns table (day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount int,
               planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with ok as (select app.is_manager(rid) as m, app.is_hr(rid) as pay, app.rules(rid) as j,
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
$$;
revoke execute on function public.rota_plan(uuid, date) from public, anon;
grant execute on function public.rota_plan(uuid, date) to authenticated;

-- 1, 6 Control centre report: sales without VAT, budget for the day, last year, target per restaurant.
drop function if exists public.report(date, date);
create function public.report(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, business_date date, closed boolean,
               net_sales numeric, covers int, avg_spend numeric, voids_comps numeric, discounts numeric,
               cash_diff numeric, diff_reason text, hours numeric, night_hours numeric,
               labour_cost numeric, labour_pct numeric, sales_per_hour numeric,
               unconfirmed_hours numeric, missing_rates int, labour_target numeric,
               card_diff numeric, card_diff_reason text, tips numeric, incidents text,
               sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.has_role(id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]) as pay
    from public.restaurants where active and app.is_manager(id)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to))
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
end $$;
revoke execute on function public.report(date, date) from public, anon;
grant execute on function public.report(date, date) to authenticated;

-- Nightly rows use sales without VAT too.
create or replace function app.build_daily_summary(d date default ((now() at time zone 'Europe/Belgrade')::date - 1)) returns int
language plpgsql security definer set search_path = public, pg_temp set jit = off as $$
declare n int;
begin
  insert into public.daily_summary as ds (restaurant_id, business_date, net_sales, covers, avg_spend, hours_worked,
                                          labour_cost, labour_pct, voids_comps_pct, cash_diff, open_requests,
                                          open_pay_items, closed, built_at)
  select r.id, d, c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 2) end,
         lab.hours, lab.cost,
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
    hours_worked = excluded.hours_worked, labour_cost = excluded.labour_cost, labour_pct = excluded.labour_pct,
    voids_comps_pct = excluded.voids_comps_pct, cash_diff = excluded.cash_diff,
    open_requests = excluded.open_requests, open_pay_items = excluded.open_pay_items,
    closed = excluded.closed, built_at = excluded.built_at;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function app.build_daily_summary(date) from authenticated, public;

-- 10 Payroll month: one row per person who worked, was paid or was absent in the month (HR level only).
create or replace function public.payroll_month(rid uuid, month date)
returns table (person_id uuid, full_name text, employment_type text, start_date date, seniority_years int,
               hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric,
               overtime_hours numeric, unconfirmed_hours numeric, leave_days int, paid_leave_days int, sick_days int,
               unpaid_days int, cost numeric)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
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
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') dd
    where q.restaurant_id = rid and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and q.kind in ('annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity')
      and extract(isodow from dd) < 6
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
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
         -- gross cost for the person, before employer contributions
         round(app.seniority(who.start_date, m1, j) * (
           case when pr.monthly_gross is not null then pr.monthly_gross
                  + coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((j ->> 'salaried_month_hours')::numeric, 173.33))
                    * (coalesce(hrs.night, 0) * coalesce((j ->> 'night_premium_pct')::numeric, 26) / 100
                     + coalesce(hrs.hol, 0)   * coalesce((j ->> 'holiday_premium_pct')::numeric, 110) / 100
                     + coalesce(hrs.ot, 0)    * (1 + coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100))
                else coalesce(pr.hourly_rate, 0)
                    * (coalesce(hrs.hours, 0)
                     + coalesce(hrs.night, 0) * coalesce((j ->> 'night_premium_pct')::numeric, 26) / 100
                     + coalesce(hrs.hol, 0)   * coalesce((j ->> 'holiday_premium_pct')::numeric, 110) / 100
                     + coalesce(hrs.ot, 0)    * coalesce((j ->> 'overtime_premium_pct')::numeric, 26) / 100)
           end), 0)
  from who
  left join hrs on hrs.person_id = who.id
  left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                     where x.person_id = who.id and x.restaurant_id = rid and x.effective_from <= m1
                     order by x.effective_from desc limit 1) pr on true
  order by who.full_name;
end $$;
revoke execute on function public.payroll_month(uuid, date) from public, anon;
grant execute on function public.payroll_month(uuid, date) to authenticated;

-- 10 Adoption: is the app being used? Per restaurant the manager can see.
create or replace function public.adoption(d_from date, d_to date)
returns table (restaurant_id uuid, restaurant text, staff int, with_pin int, signed_in_30d int,
               shifts int, shifts_clocked int, days int, closes int, closes_by_11 int,
               weeks int, rota_by_thursday int, requests_decided int, requests_in_48h int)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
begin
  if d_to < d_from or d_to - d_from > 120 then raise exception 'Choose up to 120 days' using errcode = '22023'; end if;
  return query
  with r as (select id, name from public.restaurants where active and app.is_manager(id)),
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
end $$;
revoke execute on function public.adoption(date, date) from public, anon;
grant execute on function public.adoption(date, date) to authenticated;
