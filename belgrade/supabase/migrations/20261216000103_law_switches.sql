-- Labour law switches (Zsolt, 16 Dec 2026): group HR turns each Serbian labour-law rule on or off on the HR hub's
-- Settings tab. Off means the app stops blocking or warning on that rule; records are still kept. Every change is logged.
begin;

-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000103'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000103 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create table if not exists public.law_switches (
  key text primary key check (key ~ '^[a-z0-9]{2,12}$'),
  is_on boolean not null default true,
  changed_by uuid references public.people(id),
  changed_at timestamptz,
  why text check (why is null or length(why) <= 300)
);
insert into public.law_switches (key) values
  ('day'), ('week'), ('contract'), ('rest12'), ('rest36'), ('notice'), ('max16'),
  ('u18night'), ('u18day'), ('protnight'),
  ('croso'), ('health'), ('safety'), ('fixed'),
  ('al20'), ('al15'), ('alcap'), ('paid5'), ('sicknote'), ('sick31'),
  ('third'), ('disc20'), ('nofines'), ('loanok'),
  ('lock'), ('above'), ('keep')
on conflict (key) do nothing;
alter table public.law_switches enable row level security;
revoke all on public.law_switches from anon, authenticated;
grant select on public.law_switches to authenticated;
drop policy if exists everyone_reads on public.law_switches;
create policy everyone_reads on public.law_switches for select to authenticated using (true);
drop trigger if exists audit on public.law_switches;
create trigger audit after insert or delete or update on public.law_switches for each row execute function app.audit();

-- is a rule switched on? (an unknown key counts as on: the safe side)
create or replace function app.law(k text) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select is_on from public.law_switches where key = k), true)
$$;
grant execute on function app.law(text) to authenticated, anon;

create or replace function public.set_law_switch(k text, v boolean, reason text default null) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Group HR switches the labour law rules' using errcode = '42501';
  end if;
  if not v and coalesce(trim(reason), '') = '' then
    raise exception 'Say why this rule is switched off' using errcode = '23514';
  end if;
  update public.law_switches set is_on = v, changed_by = app.me(), changed_at = now(), why = nullif(trim(reason), '')
   where key = k and is_on is distinct from v;
  if not found and not exists (select 1 from public.law_switches where key = k) then
    raise exception 'Unknown rule' using errcode = '22023';
  end if;
end $$;
revoke all on function public.set_law_switch(text, boolean, text) from public, anon;
grant execute on function public.set_law_switch(text, boolean, text) to authenticated;

CREATE OR REPLACE FUNCTION app.rota_warnings_base(rid uuid, week date) RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
           -- daily rest is measured from the last shift of an earlier working day: the gap inside a
           -- split shift (breakfast, then dinner) is a break, not daily rest
           (select max(s2.end_at) from s s2 where s2.person_id = s.person_id and s2.work_date < s.work_date and s2.start_at < s.start_at) as prev_end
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
  where d.h > (r.j ->> 'max_day_hours')::numeric and app.law('day')
  union all
  select w.person_id, p.full_name, null::date,
         format('%s h this week%s: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                case when w.elsewhere then ', counting another restaurant' else '' end,
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric and app.law('week')
  union all
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((app.real_minutes(gp.prev_end, gp.start_at) / 60)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date between week and week + 6 and gp.prev_end is not null and gp.start_at > gp.prev_end
    and not exists (select 1 from s s3 where s3.person_id = gp.person_id and s3.work_date = gp.work_date and s3.start_at < gp.start_at)
    and app.real_minutes(gp.prev_end, gp.start_at) < 720 and app.law('rest12')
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
  where rs.longest < 36 and app.law('rest36')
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
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft') and app.law('notice')
  order by 3 nulls first, 2
$$;
CREATE OR REPLACE FUNCTION public.rota_warnings(rid uuid, week date) RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor where night_m > 0 and app.law('u18night')
   union all
   select person_id, full_name, work_date, format('Under 18: %s h on one day; the limit is 8 h', round(h, 1)) from minor_day where h > 8 and app.law('u18day')
   union all
   select person_id, min(full_name), null::date, format('Under 18: %s h this week; the limit is 35 h', round(sum(h), 1))
     from minor where app.law('u18day') group by person_id having sum(h) > 35
   union all
   select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' from prot where night_m > 0 and app.law('protnight')
   union all
   select person_id, min(full_name), null::date, format('Protected period: %s h this week; no overtime above 40 h', round(sum(h), 1))
     from prot where app.law('protnight') group by person_id having sum(h) > 40
   union all
   select person_id, min(full_name), null::date, format('%s h this week; the contract is %s h', round(sum(h), 1), round(min(week_hours), 1))
     from s where week_hours is not null and app.law('contract') group by person_id having sum(h) > min(week_hours))
$$;
CREATE OR REPLACE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('u18night')
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('protnight')
      then 'Protected period: no work between 22:00 and 06:00'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
         and app.law('u18day')
      then 'Under 18: no more than 8 h on one day'
  end
  from public.people p where p.id = pid
$$;
CREATE OR REPLACE FUNCTION app.clock_night_block(pid uuid, rid uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case when not app.rules_on(rid) then null
              when (now() at time zone r.timezone)::time >= '22:00' or (now() at time zone r.timezone)::time < '06:00' then
                case when p.date_of_birth is not null and age((now() at time zone r.timezone)::date, p.date_of_birth) < interval '18 years' and app.law('u18night')
                       then 'people under 18 cannot work between 22:00 and 06:00'
                     when p.no_nights_until is not null and (now() at time zone r.timezone)::date <= p.no_nights_until and app.law('protnight')
                       then 'no work between 22:00 and 06:00 in a protected period' end end
  from public.people p, public.restaurants r where p.id = pid and r.id = rid
$$;
CREATE OR REPLACE FUNCTION app.starter_block(pid uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when p.start_override is not null or not app.law('croso') then null
    when p.start_date is null or p.start_date < (select starter_checks_from from public.group_settings limit 1) then null
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
         and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'the contract is not signed and CROSO registration is not done'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
      then 'the contract is not signed'
    when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
      then 'CROSO registration is not done'
  end
  from public.people p where p.id = pid
$$;
CREATE OR REPLACE FUNCTION public.hr_alerts() RETURNS TABLE(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30))
  select p.id, p.full_name, p.restaurant_id, x.what, x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end, false),
    ('Probation ends', p.probation_end, false),
    ('Health certificate expires', case when app.law('health') then (select c.expires_on from public.person_checks c where c.person_id = p.id and c.item = 'health_check') end, true),
    ('No night work or overtime until', p.no_nights_until, false)
  ) x(what, due, keep)
  where x.due is not null and x.due <= t.d + 30 and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Cannot work yet: ' || app.starter_block(p.id), p.start_date, (p.start_date - t.d)::int
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and app.starter_block(p.id) is not null
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where app.law('health') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null
  from p cross join t
  where app.law('safety') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'safety_training' and c.done_on is not null)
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
  where app.law('fixed') and p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$$;
CREATE OR REPLACE FUNCTION app.check_annual_leave(rid_req uuid, pid uuid, s date, e date) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare yr int; want int; want_h1 int; pend int; pend_h1 int; appr_h1 int; pend_prev int; base numeric; carry numeric; avail numeric;
begin
  if not app.law('alcap') then return; end if;
  for yr in select generate_series(extract(year from s)::int, extract(year from e)::int) loop
    want := app.annual_leave_days(pid, s, e, yr);
    want_h1 := case when s <= make_date(yr, 6, 30) then app.annual_leave_days(pid, s, least(e, make_date(yr, 6, 30)), yr) else 0 end;
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr)), 0),
           coalesce(sum(case when q.start_date <= make_date(yr, 6, 30)
                             then app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr) else 0 end), 0)
      into pend, pend_h1
      from public.requests q
     where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) into appr_h1
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1);
    select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, q.end_date, yr - 1)), 0) into pend_prev
      from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'pending' and q.id is distinct from rid_req
       and q.start_date <= make_date(yr - 1, 12, 31) and q.end_date >= make_date(yr - 1, 1, 1);
    base := app.leave_base(pid, yr);
    if base is null then continue; end if;
    carry := greatest(0, app.carry_in(pid, yr) - pend_prev);
    avail := base + least(carry, appr_h1 + pend_h1 + want_h1);
    if want + pend > avail then
      raise exception 'This is % leave days in %, but only % are left (% already waiting for approval)',
        want, yr, greatest(0, avail - pend), pend using errcode = '22023';
    end if;
  end loop;
end $$;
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
  -- annual leave is asked for at least 15 days ahead (a manager recording it for someone may do it sooner)
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15')
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and app.law('paid5') then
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
CREATE OR REPLACE FUNCTION app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare pay numeric; hr numeric; mg numeric; avg3 numeric; per_month numeric; months int; worst numeric; m0 date := date_trunc('month', p_eff)::date;
begin
  if p_kind not in ('advance', 'loan', 'deduction') then return; end if;
  select x.monthly_gross, x.hourly_rate into mg, hr from app.rate_on(p_person, p_eff) x;
  -- hourly staff: their average pay of the last 3 full months (confirmed hours x rate), else a full-time month
  if mg is null and hr is not null then
    select sum(h.hours) * hr / 3 into avg3 from public.hours_detail h
     where h.person_id = p_person and h.confirmed_by is not null
       and h.work_date >= (date_trunc('month', p_eff) - interval '3 months')::date and h.work_date < date_trunc('month', p_eff)::date;
  end if;
  pay := coalesce(mg, nullif(avg3, 0), hr * coalesce((app.rules(rid) ->> 'salaried_month_hours')::numeric, 173.33));
  if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
  per_month := least(p_amount, coalesce(p_inst, p_amount));
  months := greatest(1, ceil(p_amount / per_month)::int);
  if p_kind = 'deduction' and app.law('disc20') and (per_month > pay * 0.2 or months > 3) then
    if p_numbers then
      raise exception 'A disciplinary deduction is at most 20%% of base pay (% RSD a month) for up to 3 months', round(pay * 0.2) using errcode = '23514';
    end if;
    raise exception 'A disciplinary deduction is at most 20%% of base pay for up to 3 months' using errcode = '23514';
  end if;
  select max(per_month + coalesce((
           select sum(least(c.amount, coalesce(c.monthly_installment, c.amount))) from public.pay_changes c
            where c.person_id = p_person and c.id is distinct from p_excl and c.status in ('pending', 'approved')
              and c.kind in ('advance', 'loan', 'deduction', 'fine')
              and date_trunc('month', c.effective_date) <= m
              and date_trunc('month', c.effective_date) + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
    into worst
    from generate_series(m0, m0 + ((months - 1) * interval '1 month'), interval '1 month') m;
  if worst > pay / 3 and app.law('third') then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
        round(worst), round(pay / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of pay. Spread them over more months' using errcode = '23514';
  end if;
end $$;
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
  if new.kind = 'fine' and app.law('nofines') then
    raise exception 'Fines are recorded as a disciplinary deduction, with the written decision' using errcode = '23514';
  end if;
  if new.kind = 'deduction' and coalesce(trim(new.decision_ref), '') = '' and app.law('disc20') then
    raise exception 'A disciplinary deduction needs the number and date of the written decision' using errcode = '23514';
  end if;
  if new.kind in ('advance', 'loan') and not new.consent and app.law('loanok') then
    raise exception 'An advance or loan is paid back from pay only with the person''s signed consent' using errcode = '23514';
  end if;
  -- HR sees the limits at once; for anyone else they are checked when HR approves.
  if app.can(new.restaurant_id, 'payroll', 2) then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  return new;
end $$;
CREATE OR REPLACE FUNCTION app.outranks(pid uuid, rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  -- with the 'above' rule switched off a peer may decide too; never your own
  select pid is distinct from app.me() and (app.is_owner() or app.my_rank(rid) > app.person_rank(pid)
                                            or (not app.law('above') and app.my_rank(rid) >= app.person_rank(pid)))
$$;
CREATE OR REPLACE FUNCTION app.auto_lock_weeks() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare n int := 0; w record; today date := (now() at time zone 'Europe/Belgrade')::date;
        cut int := coalesce((select payroll_cutoff_day from public.group_settings limit 1), 5);
begin
  if not app.law('lock') then return 0; end if;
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
end $$;
CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null then raise exception 'This clock-in is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if not (app.can(e.restaurant_id, 'hours', 2) or app.is_shift_lead(e.restaurant_id)) then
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
  if local_out > local_in + interval '16 hours' and app.law('max16') then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          'Clocked out by a manager')
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $$;
CREATE OR REPLACE FUNCTION app.salary_day_factor(pid uuid, d date) RETURNS numeric
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case when q.kind in ('unpaid_leave', 'maternity') then 0
                when not app.law('sick31') or d < app.sick_chain_start(pid, d) + 30 then case when q.at_work then 1 else coalesce((app.rules(q.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 end
                else 0 end
    from public.requests q
    where q.person_id = pid and q.status = 'approved' and q.kind in ('sick', 'unpaid_leave', 'maternity')
      and d between q.start_date and q.end_date
    order by (q.kind = 'sick') limit 1), 1)
$$;
CREATE OR REPLACE FUNCTION app.payroll_month_live(rid uuid, month date) RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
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
           case when q.kind = 'sick' and app.law('sick31') and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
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
end $$;
-- at least 20 days of annual leave: a rule that can be switched, so a trigger instead of a fixed check
alter table public.people drop constraint if exists people_leave_days_min;
create or replace function app.guard_leave_days_min() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if new.annual_leave_days is not null and new.annual_leave_days < 20 and app.law('al20')
     and (tg_op = 'INSERT' or new.annual_leave_days is distinct from old.annual_leave_days) then
    raise exception 'Annual leave is at least 20 days a year' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_leave_days_min on public.people;
create trigger guard_leave_days_min before insert or update of annual_leave_days on public.people
  for each row execute function app.guard_leave_days_min();

CREATE OR REPLACE FUNCTION public.anonymise_leavers(years integer DEFAULT 3) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare n int; ids uuid[]; uids uuid[];
begin
  if not app.is_owner() then raise exception 'Only an owner can anonymise records' using errcode = '42501'; end if;
  if years < 1 and app.law('keep') then raise exception 'Keep at least one year' using errcode = '22023'; end if;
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
  alter table public.requests disable trigger guard_requests_decide;
  update public.requests set reason = null, note = null, decline_reason = null where person_id = any (ids);
  alter table public.requests enable trigger guard_requests_decide;
  if to_regclass('storage.objects') is not null then
    delete from storage.objects where bucket_id = 'profile-photos' and split_part(name, '/', 1) in (select unnest(ids)::text);
  end if;
  update public.audit_log a set old_row = null, new_row = null
   where a.row_id in (select unnest(ids)::text)
      or split_part(a.row_id, ':', 1) in (select unnest(ids)::text)
      or (a.old_row ->> 'person_id') in (select unnest(ids)::text)
      or (a.new_row ->> 'person_id') in (select unnest(ids)::text);
  if uids is not null then delete from auth.users where id = any (uids); end if;
  return n;
end $$;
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
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;
commit;
