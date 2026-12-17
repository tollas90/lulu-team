-- Board 3 (16 Dec 2026): the ten bugs to fix now, as one package.
-- 1 adding a person, 2 shift lead PIN privacy, 3 provisional labour %, 4 cash edits after the close,
-- 5 sickness by managers, 6 correcting an absence, 7 pay items in a closed month, 8 loans,
-- 9 payroll close when the month ends on a Monday or Tuesday, 10 head office is not a restaurant.
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000102'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000102 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1. The person form sends contracted hours, off-rota and employer: let it, the guards decide who may.
grant insert (week_hours, off_rota, employer_id) on public.people to authenticated;
grant update (week_hours, employer_id) on public.people to authenticated;

CREATE OR REPLACE FUNCTION app.guard_people_week_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.week_hours is distinct from (case when tg_op = 'UPDATE' then old.week_hours end)
     and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_group_hr() or app.is_owner()) then
    raise exception 'Contracted hours are changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_week_hours on public.people;
create trigger guard_people_week_hours before insert or update on public.people for each row execute function app.guard_people_week_hours();

CREATE OR REPLACE FUNCTION app.default_employer() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if tg_op = 'INSERT' and new.employer_id is null then
    select company_id into new.employer_id from public.restaurants where id = new.restaurant_id;
  elsif tg_op = 'INSERT' and auth.uid() is not null and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2))
        and new.employer_id is distinct from (select company_id from public.restaurants where id = new.restaurant_id) then
    raise exception 'The employer is changed by HR' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and new.employer_id is distinct from old.employer_id and auth.uid() is not null
     and not (app.is_group_hr() or app.can(old.restaurant_id, 'hr_records', 2)) then
    raise exception 'The employer is changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;
CREATE OR REPLACE FUNCTION app.access(rid uuid, p_area text) RETURNS smallint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(greatest(
    (select max(ap.level)
       from public.role_assignments ra
       join public.people p on p.id = ra.person_id
       join public.access_presets ap on ap.role = ra.role::text and ap.area = p_area
      where p.user_id = auth.uid()
        and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
        and app.role_live(ra)
        and (ra.restaurant_id is null or ra.restaurant_id = rid)
        -- PIN sign-ins (no second step) only ever get the Team basics, whatever the Team preset says
        and ((ra.role = 'staff' and p_area in ('own', 'rota_view')) or app.strong_session())),
    -- a shift lead gets no extra reading rights: today's names, times and clock come from public.lead_today (board 3, decision 2)
    null::smallint
  ), 0)::smallint
$$;
create or replace function public.lead_today(rid uuid)
returns table(person_id uuid, full_name text, start_at timestamp, end_at timestamp, entry_id uuid, in_at timestamptz, out_at timestamptz, no_show boolean)
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare d date;
begin
  if not (app.is_shift_lead(rid) or app.can(rid, 'hours', 2)) then
    raise exception 'Only the shift lead or a manager sees this' using errcode = '42501';
  end if;
  select (now() at time zone r.timezone - interval '6 hours')::date into d from public.restaurants r where r.id = rid;
  return query
  with who as (
    select s.person_id from public.shifts s where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    union select c.person_id from public.clock_entries c where c.restaurant_id = rid and c.work_date = d
  )
  select w.person_id, p.full_name,
         (select min(s.start_at) from public.shifts s where s.person_id = w.person_id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
         (select max(s.end_at) from public.shifts s where s.person_id = w.person_id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
         c.id, c.in_at, c.out_at,
         coalesce((select bool_or(h.no_show) from public.hours h where h.person_id = w.person_id and h.restaurant_id = rid and h.work_date = d), false)
  from who w join public.people p on p.id = w.person_id
  left join lateral (select c.id, c.in_at, c.out_at from public.clock_entries c
                      where c.person_id = w.person_id and c.restaurant_id = rid and c.work_date = d order by c.in_at desc limit 1) c on true
  order by 3 nulls last, 2;
end $$;
revoke all on function public.lead_today(uuid) from public, anon;
grant execute on function public.lead_today(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.whoami() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;CREATE OR REPLACE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  rl as (select app.rules(null) as j),
  -- each approved pay rate with the day it stops (the same answer as app.rate_on, worked out once)
  rp as (
    select x.person_id, x.hourly_rate, x.monthly_gross, x.effective_from as f,
           lead(x.effective_from) over (partition by x.person_id order by x.effective_from, x.set_at) as t
    from public.pay_rates x where x.status = 'approved'
  ),
  hd as (
    select hd.*, (select j from rl) as j,
           hd.work_date - (extract(isodow from hd.work_date)::int - 1) as wk
    from public.hours_detail hd
    where hd.work_date between d_from - (extract(isodow from d_from)::int - 1) and d_to
      and hd.person_id in (select h2.person_id from public.hours h2
                           where h2.restaurant_id = any (rids) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3 join public.people p3 on p3.id = h3.person_id
                           where p3.restaurant_id = any (rids) and h3.restaurant_id <> p3.restaurant_id
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.restaurant_id as home, pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(coalesce(hd.hours, 0)) over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           -- hours still to confirm are costed too (provisional): leaving them out understated labour % every morning
           sum(r.hours) as hours,
           sum(r.night_hours) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null or r.restaurant_id <> r.home then r.hours else 0 end
                 + r.night_hours   * coalesce((r.j ->> 'night_premium_pct')::numeric, 26) / 100
                 + r.holiday_hours * coalesce((r.j ->> 'holiday_premium_pct')::numeric, 110) / 100
                 + greatest(0, least(r.hours, r.wtd - coalesce((r.j ->> 'week_hours')::numeric, 40)))
                     * (coalesce((r.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                        + case when r.monthly_gross is not null then 1 else 0 end))
             end), 0) as cost,
           count(distinct r.person_id) filter (where r.hours > 0
                                                and r.hourly_rate is null and r.monthly_gross is null)::int as missing
    from rated r
    where r.work_date between d_from and d_to and r.restaurant_id = any (rids)
    group by 1, 2
  ),
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.rate_h * r.hours) as cost
    from rated r
    where r.work_date between d_from and d_to and r.home = any (rids) and r.restaurant_id <> r.home
      and r.monthly_gross is not null and r.rate_h is not null
    group by 1, 2
  ),
  days as (
    select rid as restaurant_id, g2::date as day
    from unnest(rids) rid cross join generate_series(d_from, d_to, interval '1 day') g2
  ),
  salaried as (
    select p.restaurant_id, dd.day,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, (select j from rl)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.restaurant_id = any (rids)
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, ac.day, sum(ac.cost) as cost from app.absence_cost(rids, d_from, d_to) ac group by 1, 2
  )
  select dd.restaurant_id, dd.day,
         coalesce(h.hours, 0), coalesce(h.night_hours, 0), coalesce(h.unconfirmed_hours, 0),
         round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0)) * (1 + (select contrib from g) / 100), 2),
         coalesce(h.missing, 0)
  from days dd
  left join hourly h on h.restaurant_id = dd.restaurant_id and h.work_date = dd.day
  left join salaried s on s.restaurant_id = dd.restaurant_id and s.day = dd.day
  left join absence a on a.restaurant_id = dd.restaurant_id and a.day = dd.day
  left join credit c on c.restaurant_id = dd.restaurant_id and c.work_date = dd.day
$$;
-- 4. Cash: a small tolerance, and any change after the first save needs a second manager and stays visible.
alter table public.group_settings add column if not exists cash_tolerance numeric(10,2) not null default 300
  check (cash_tolerance between 0 and 5000);
alter table public.daily_closes add column if not exists original_cash_diff numeric(14,2),
  add column if not exists changed_after_close boolean not null default false,
  add column if not exists edit_reason text check (edit_reason is null or length(edit_reason) <= 300),
  add column if not exists edit_approver_id uuid references public.people(id);
grant insert (edit_reason, edit_approver_id) on public.daily_closes to authenticated;
grant update (edit_reason, edit_approver_id) on public.daily_closes to authenticated;
alter table public.daily_closes drop constraint if exists daily_closes_cash_diff_reason;

CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at'];
begin
  -- an empty float means the usual float
  if new.float_amount is null then
    select r.standard_float into new.float_amount from public.restaurants r where r.id = new.restaurant_id;
  end if;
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
  -- a cash difference above the tolerance needs a reason and a witness who is not the closer
  diff := (new.cash_counted - new.float_amount) - ((new.cash_expected - new.paid_outs) - new.tips_paid_cash);
  select coalesce(cash_tolerance, 300) into tol from public.group_settings limit 1;
  if abs(coalesce(diff, 0)) > coalesce(tol, 300)
     and (coalesce(trim(new.diff_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The cash is % RSD out. Above % RSD it needs a reason and a witness who is not the closer', round(diff), round(coalesce(tol, 300))
      using errcode = '23514';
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
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if not app.works_at(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '') then
    raise exception 'Enter the Z report number' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- a reason or witness, once given, cannot be taken away
    if (coalesce(trim(old.diff_reason), '') <> '' and coalesce(trim(new.diff_reason), '') = '')
       or (old.witness_id is not null and new.witness_id is null) then
      raise exception 'A cash reason or witness cannot be removed once saved' using errcode = '23514';
    end if;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_at(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
  end if;
  return new;
end $$;-- 5. Sickness is recorded by a manager ranked above, as approved, up to 7 days back, never in a locked week
--    (group HR may, with a note); the old auto-approve trigger is gone.
drop trigger if exists zz_sick_notice on public.requests;
drop function if exists app.sick_notice();
drop policy if exists manager_record on public.requests;
create policy manager_record on public.requests for insert to authenticated
  with check (restaurant_id = any ((select app.can_ids('rota_edit', 2))::uuid[]) and person_id <> app.me()
              and app.works_at(person_id, restaurant_id)
              and kind = any (array['sick', 'paid_leave', 'unpaid_leave', 'maternity']) and swap_agreed_at is null
              and (decided_by is null or decided_by = app.me())
              and (status = 'approved' or (status = 'pending' and kind <> 'sick')));

CREATE OR REPLACE FUNCTION app.guard_requests() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
  if new.kind = 'sick' and new.person_id <> app.me() and new.start_date < today - 7
     and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2)) then
    raise exception 'A manager records sickness up to 7 days back. Older days go through HR' using errcode = '22023';
  end if;
  if new.kind <> 'swap' and exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                                     where c.restaurant_id = p.restaurant_id and c.month between date_trunc('month', new.start_date)::date
                                                                                        and date_trunc('month', new.end_date)::date)
     and new.status = 'approved' then
    raise exception 'Payroll for that month is already closed' using errcode = '23514';
  end if;
  if new.kind = 'paid_leave' then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ~* '^\s*(death|smrt|preminu)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ~* '^\s*(blood donation|davanje krvi|dobrovoljno davanje)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje)';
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
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (new.kind = 'sick' and app.is_group_hr() and coalesce(trim(new.note), '') <> '') then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;
-- 6. HR or the GM corrects the dates of, or cancels, a recorded absence or approved leave, with a reason.
create or replace function public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; a date; b date;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', a)::date and date_trunc('month', b)::date) then
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  if app.request_in_locked_week(q.restaurant_id, a, b) is not null and not app.is_group_hr() then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(q.restaurant_id, a, b), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if not p_cancel and exists (select 1 from public.requests x where x.person_id = q.person_id and x.id <> q.id
        and x.status in ('pending', 'approved') and x.kind <> 'swap'
        and not (q.kind in ('sick', 'maternity') and x.kind in ('annual_leave', 'day_off'))
        and x.start_date <= p_end and x.end_date >= p_start) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  perform set_config('app.correcting', 'on', true);
  if p_cancel then
    update public.requests set status = 'cancelled', note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: ' || trim(why)), 500) where id = q.id;
  else
    update public.requests set start_date = p_start, end_date = p_end,
           note = left(concat_ws(' · ', nullif(note, ''), 'Corrected: ' || trim(why)), 500) where id = q.id;
    if q.kind = 'annual_leave' then perform app.check_annual_leave(q.id, q.person_id, p_start, p_end); end if;
  end if;
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $$;
revoke all on function public.correct_request(uuid, date, date, boolean, text) from public, anon;
grant execute on function public.correct_request(uuid, date, date, boolean, text) to authenticated;

CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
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
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id)
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
      raise exception 'The week of % is locked. HR can reopen it with a reason',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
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
CREATE OR REPLACE FUNCTION app.leave_frees_shifts() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved'
       and new.start_date = old.start_date and new.end_date = old.end_date) then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
  perform set_config('app.quiet', 'off', true);
  return new;
end $$;
drop trigger if exists leave_frees_shifts on public.requests;
create trigger leave_frees_shifts after insert or update of status, start_date, end_date on public.requests
  for each row execute function app.leave_frees_shifts();

CREATE OR REPLACE FUNCTION app.guard_pay_change_new() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
              where c.restaurant_id = p.restaurant_id and c.month = date_trunc('month', new.effective_date)::date) then
    raise exception 'Payroll for % is already closed. Date it in the next month and say which month it adjusts',
      to_char(new.effective_date, 'MM.YYYY') using errcode = '23514';
  end if;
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
end $$;-- 5. Sickness is recorded by a manager ranked above, as approved, up to 7 days back, never in a locked week
--    (group HR may, with a note); the old auto-approve trigger is gone.
drop trigger if exists zz_sick_notice on public.requests;
drop function if exists app.sick_notice();
drop policy if exists manager_record on public.requests;
create policy manager_record on public.requests for insert to authenticated
  with check (restaurant_id = any ((select app.can_ids('rota_edit', 2))::uuid[]) and person_id <> app.me()
              and app.works_at(person_id, restaurant_id)
              and kind = any (array['sick', 'paid_leave', 'unpaid_leave', 'maternity']) and swap_agreed_at is null
              and (decided_by is null or decided_by = app.me())
              and (status = 'approved' or (status = 'pending' and kind <> 'sick')));

CREATE OR REPLACE FUNCTION app.guard_requests() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
  if new.kind = 'sick' and new.person_id <> app.me() and new.start_date < today - 7
     and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2)) then
    raise exception 'A manager records sickness up to 7 days back. Older days go through HR' using errcode = '22023';
  end if;
  if new.kind <> 'swap' and exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                                     where c.restaurant_id = p.restaurant_id and c.month between date_trunc('month', new.start_date)::date
                                                                                        and date_trunc('month', new.end_date)::date)
     and new.status = 'approved' then
    raise exception 'Payroll for that month is already closed' using errcode = '23514';
  end if;
  if new.kind = 'paid_leave' then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ~* '^\s*(death|smrt|preminu)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ~* '^\s*(blood donation|davanje krvi|dobrovoljno davanje)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje)';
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
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (new.kind = 'sick' and app.is_group_hr() and coalesce(trim(new.note), '') <> '') then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;
-- 6. HR or the GM corrects the dates of, or cancels, a recorded absence or approved leave, with a reason.
create or replace function public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q record; home uuid; a date; b date;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', a)::date and date_trunc('month', b)::date) then
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  if app.request_in_locked_week(q.restaurant_id, a, b) is not null and not app.is_group_hr() then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(q.restaurant_id, a, b), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if not p_cancel and exists (select 1 from public.requests x where x.person_id = q.person_id and x.id <> q.id
        and x.status in ('pending', 'approved') and x.kind <> 'swap'
        and not (q.kind in ('sick', 'maternity') and x.kind in ('annual_leave', 'day_off'))
        and x.start_date <= p_end and x.end_date >= p_start) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  perform set_config('app.correcting', 'on', true);
  if p_cancel then
    update public.requests set status = 'cancelled', note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: ' || trim(why)), 500) where id = q.id;
  else
    update public.requests set start_date = p_start, end_date = p_end,
           note = left(concat_ws(' · ', nullif(note, ''), 'Corrected: ' || trim(why)), 500) where id = q.id;
    if q.kind = 'annual_leave' then perform app.check_annual_leave(q.id, q.person_id, p_start, p_end); end if;
  end if;
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $$;
revoke all on function public.correct_request(uuid, date, date, boolean, text) from public, anon;
grant execute on function public.correct_request(uuid, date, date, boolean, text) to authenticated;

CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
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
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id)
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
      raise exception 'The week of % is locked. HR can reopen it with a reason',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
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
CREATE OR REPLACE FUNCTION app.leave_frees_shifts() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved'
       and new.start_date = old.start_date and new.end_date = old.end_date) then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;
  perform set_config('app.quiet', 'off', true);
  return new;
end $$;
drop trigger if exists leave_frees_shifts on public.requests;
create trigger leave_frees_shifts after insert or update of status, start_date, end_date on public.requests
  for each row execute function app.leave_frees_shifts();

CREATE OR REPLACE FUNCTION app.guard_pay_change_new() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
              where c.restaurant_id = p.restaurant_id and c.month = date_trunc('month', new.effective_date)::date) then
    raise exception 'Payroll for % is already closed. Date it in the next month and say which month it adjusts',
      to_char(new.effective_date, 'MM.YYYY') using errcode = '23514';
  end if;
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
end $$;
create or replace function app.guard_pay_rate_closed() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null then return new; end if;
  if exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
              where c.restaurant_id = p.restaurant_id and c.month >= date_trunc('month', new.effective_from)::date) then
    raise exception 'Payroll is already closed for that month. A new rate starts in a month that is still open' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_pay_rate_closed on public.pay_rates;
create trigger guard_pay_rate_closed before insert on public.pay_rates for each row execute function app.guard_pay_rate_closed();

CREATE OR REPLACE FUNCTION app.can_lend(pid uuid, r public.app_role, rid uuid, v_from date, v_until date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select v_until is not null
     and v_until - coalesce(v_from, (now() at time zone 'Europe/Belgrade')::date) between 0 and 92
     and pid <> app.me()
     and exists (
       select 1 from public.people p
         join public.restaurants home on home.id = p.restaurant_id
         join public.restaurants there on there.id = rid
        where p.id = pid and not p.is_system
          and app.my_rank(p.restaurant_id) >= app.role_rank('gm')
          and (
            -- acting manager at their own restaurant
            (r = 'manager' and rid = p.restaurant_id)
            -- lent as team to another restaurant of the group, any company: the hours are charged where they are worked
            or (r = 'staff' and rid <> p.restaurant_id and there.kind = 'restaurant' and home.kind = 'restaurant')))
$$;
-- the lending GM sees, changes and ends the loans of their own people
drop policy if exists gm_lend_read on public.role_assignments;
create policy gm_lend_read on public.role_assignments for select to authenticated
  using (exists (select 1 from public.people p where p.id = role_assignments.person_id and not p.is_system
                 and app.my_rank(p.restaurant_id) >= app.role_rank('gm')));

-- people working at this restaurant on a loan, for the rota grid (name, position, where they come from)
create or replace function public.rota_guests(rid uuid, week date)
returns table(id uuid, full_name text, department_id uuid, end_date date, job_title text, home text, valid_until date)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select p.id, p.full_name,
         (select s.department_id from public.shifts s where s.person_id = p.id and s.restaurant_id = rid
            and s.work_date between week and week + 6 and s.department_id is not null order by s.work_date limit 1),
         least(p.end_date, ra.valid_until), p.job_title, h.name, ra.valid_until
  from public.role_assignments ra
  join public.people p on p.id = ra.person_id
  join public.restaurants h on h.id = p.restaurant_id
  where ra.restaurant_id = rid and ra.role = 'staff' and p.restaurant_id <> rid and not p.off_rota
    and coalesce(ra.valid_from, week) <= week + 6 and (ra.valid_until is null or ra.valid_until >= week)
    and (p.end_date is null or p.end_date >= week)
    and app.can(rid, 'rota_view', 2)
$$;
revoke all on function public.rota_guests(uuid, date) from public, anon;
grant execute on function public.rota_guests(uuid, date) to authenticated;

CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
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
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  -- the figures as they are now: what the closed month shows and exports from now on
  insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select rid, m0, coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) from app.payroll_month_live(rid, m0) x
  on conflict (restaurant_id, month) do nothing;
  return jsonb_build_object('restaurant_id', rid, 'month', m0);
end $$;
CREATE OR REPLACE FUNCTION app.auto_lock_weeks() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare n int := 0; w record; today date := (now() at time zone 'Europe/Belgrade')::date;
        cut int := coalesce((select payroll_cutoff_day from public.group_settings limit 1), 5);
begin
  for w in
    select distinct h.restaurant_id as rid, (h.work_date - (extract(isodow from h.work_date)::int - 1))::date as wk
    from public.hours h
    where h.work_date >= today - 120 and h.work_date < today - 6
  loop
    -- a week locks on the cut-off day after the month of its first day (a week across New Year locks in early January)
    if today >= (date_trunc('month', w.wk) + interval '1 month')::date + cut - 1
       and not exists (select 1 from public.rota_weeks x where x.restaurant_id = w.rid and x.week_start = w.wk and x.status = 'locked')
       and app.lock_week(w.rid, w.wk) then
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;drop function if exists public.report(date, date, uuid);
CREATE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and kind <> 'head_office' and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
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
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;
revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated, service_role;

CREATE OR REPLACE FUNCTION public.adoption(d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, restaurant text, staff integer, with_pin integer, signed_in_30d integer, shifts integer, shifts_clocked integer, days integer, closes integer, closes_by_11 integer, weeks integer, rota_by_thursday integer, requests_decided integer, requests_in_48h integer)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
begin
  if d_to < d_from or d_to - d_from > 120 then raise exception 'Choose up to 120 days' using errcode = '22023'; end if;
  return query
  with r as (select id, name from public.restaurants where active and kind <> 'head_office' and (app.can(id, 'control_centre', 1) and app.can(id, 'sales', 1))),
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
-- Smaller bugs the board found: draft shifts never auto-confirm, a late arrival clears the no-show,
-- a transfer drops the shift-lead tick, the system person cannot be deleted, no TRUNCATE from the API roles.
CREATE OR REPLACE FUNCTION app.hours_clean(h public.hours) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select not coalesce(h.no_show, false) and h.clock_in is not null and h.clock_out is not null and h.rota_start is not null
     and h.clock_in <= h.rota_start + interval '5 minutes'
     and extract(epoch from (h.end_at - h.start_at)) / 3600 - coalesce(h.break_min, 0) / 60.0 <= 12
     and exists (select 1 from public.shifts s
                  where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date
                    and s.kind = 'work' and s.start_at = h.rota_start
                    and h.clock_out >= s.end_at - interval '10 minutes'
                    and h.clock_out <= s.end_at + interval '15 minutes'
                    and exists (select 1 from public.rota_weeks w where w.restaurant_id = s.restaurant_id
                                  and w.week_start = s.work_date - (extract(isodow from s.work_date)::int - 1) and w.status <> 'draft'))
$$;
CREATE OR REPLACE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
end $$;
CREATE OR REPLACE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p record;
begin
  select * into p from public.people where id = pid for update;
  if p is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if pid = app.me() then raise exception 'You cannot transfer yourself' using errcode = '42501'; end if;
  if not (app.is_group_hr() or (app.can(p.restaurant_id, 'hr_records', 2) and app.can(new_rid, 'hr_records', 2))) then
    raise exception 'HR of both restaurants, or group HR, makes a transfer' using errcode = '42501';
  end if;
  if not app.outranks(pid, p.restaurant_id) then
    raise exception 'You cannot transfer someone at your level or above' using errcode = '42501';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (p.restaurant_id, new_rid)
               and c.month >= date_trunc('month', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date))::date) then
    raise exception 'Payroll is already closed for that month. Choose a date in a month that is still open' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set restaurant_id = new_rid, department_id = new_dep, shift_lead = false,
         employer_id = coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id)
   where id = pid;
  perform set_config('app.linking', 'off', true);
  -- access in the old restaurant ends the day before; team access moves with the person
  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id;
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $$;
CREATE OR REPLACE FUNCTION app.guard_people_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return old; end if;   -- set-up and clean-up scripts
  if old.is_system then
    raise exception 'This record is used by the system and cannot be deleted' using errcode = '42501';
  end if;
  if old.id = app.me() then
    raise exception 'You cannot delete your own record' using errcode = '42501';
  end if;
  if not app.is_owner() and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot delete someone at your level or above' using errcode = '42501';
  end if;
  if exists (select 1 from public.hours where person_id = old.id)
     or exists (select 1 from public.shifts where person_id = old.id)
     or exists (select 1 from public.pay_rates where person_id = old.id)
     or exists (select 1 from public.requests where person_id = old.id)
     or exists (select 1 from public.clock_entries where person_id = old.id)
     or exists (select 1 from public.daily_closes where closed_by = old.id or witness_id = old.id) then
    raise exception '% has worked hours, shifts, pay or requests on record. Set a last day instead of deleting', old.full_name
      using errcode = '23503';
  end if;
  return old;
end $$;
revoke truncate on all tables in schema public from anon, authenticated;-- who can approve a change to a close: managers of this restaurant (or above), not yourself
create or replace function public.close_approvers(rid uuid)
returns table(id uuid, full_name text)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select p.id, p.full_name from public.people p
  where app.can(rid, 'end_of_day', 2) and p.id is distinct from app.me() and not p.is_system
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and app.person_rank(p.id) >= app.role_rank('manager')
    and (app.works_at(p.id, rid) or app.person_rank(p.id) >= app.role_rank('area_manager'))
  order by p.full_name
$$;
revoke all on function public.close_approvers(uuid) from public, anon;
grant execute on function public.close_approvers(uuid) to authenticated;
commit;
