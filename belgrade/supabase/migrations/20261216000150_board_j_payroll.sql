-- Fresh board round 2, package J (18 Dec): payroll and owner numbers.
-- J1 contract hours and working days are dated. A change counts from the day it is made (or from the date HR gives
--    with set_contract_terms, never inside a closed payroll month); earlier days keep the terms they had. Pay, leave,
--    sick and maternity day counts, the 12-month average and the corrections file read the terms of each day, so an
--    annex no longer re-prices closed months.
-- J2 a closed month's file is frozen whole: the extra columns (days worked, holidays not worked, contract hours, last
--    day, unused leave), each person's šifra, maternity calendar days and birth date, and the pay items it went out
--    with are saved at the close. payroll_extras and payroll_frozen serve only those for a closed month.
-- J3 maternity work days leave out public holidays, as unpaid days do.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000150'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000150 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- ---------------------------------------------------------------- J1 dated contract terms
-- Each row holds the terms that applied up to and including valid_until; after the last row, people.week_hours and
-- people.work_days apply.
create table if not exists public.contract_terms (
  id bigint generated always as identity primary key,
  person_id uuid not null references public.people(id) on delete cascade,
  valid_until date not null,
  week_hours numeric,
  work_days smallint[],
  changed_at timestamptz not null default now(),
  changed_by uuid,
  reason text
);
create index if not exists contract_terms_person on public.contract_terms (person_id, valid_until);
alter table public.contract_terms enable row level security;
revoke all on public.contract_terms from anon, authenticated;
grant select on public.contract_terms to authenticated;
drop policy if exists contract_terms_read on public.contract_terms;
create policy contract_terms_read on public.contract_terms for select to authenticated
  using (app.is_group_hr() or app.is_owner()
         or app.can((select p.restaurant_id from public.people p where p.id = contract_terms.person_id), 'hr_records', 1));

-- The terms on a day: the first saved row that still covers it, else the person's current terms (cur).
create or replace function app.wh_on(pid uuid, d date, cur numeric) returns numeric
language sql stable as $$
  select case when exists (select 1 from public.contract_terms t where t.person_id = pid and t.valid_until >= d)
              then (select t.week_hours from public.contract_terms t where t.person_id = pid and t.valid_until >= d order by t.valid_until limit 1)
              else cur end
$$;
create or replace function app.wd_on(pid uuid, d date, cur smallint[]) returns smallint[]
language sql stable as $$
  select case when exists (select 1 from public.contract_terms t where t.person_id = pid and t.valid_until >= d)
              then (select t.work_days from public.contract_terms t where t.person_id = pid and t.valid_until >= d order by t.valid_until limit 1)
              else cur end
$$;
revoke all on function app.wh_on(uuid, date, numeric) from public, anon;
revoke all on function app.wd_on(uuid, date, smallint[]) from public, anon;
grant execute on function app.wh_on(uuid, date, numeric) to authenticated, service_role;
grant execute on function app.wd_on(uuid, date, smallint[]) to authenticated, service_role;

-- A change keeps the old terms for the days before it starts (today, or app.terms_from set by set_contract_terms).
create or replace function app.track_contract_terms() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare f date := coalesce(nullif(current_setting('app.terms_from', true), '')::date, (now() at time zone 'Europe/Belgrade')::date);
        wh numeric; wd smallint[];
begin
  if new.week_hours is not distinct from old.week_hours and new.work_days is not distinct from old.work_days then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  -- not started before the change: nothing earlier to keep
  if old.start_date is not null and old.start_date >= f then return new; end if;
  wh := app.wh_on(old.id, f - 1, old.week_hours);
  wd := app.wd_on(old.id, f - 1, old.work_days);
  -- the new terms replace any saved history from the change on
  delete from public.contract_terms t where t.person_id = old.id and t.valid_until >= f - 1;
  insert into public.contract_terms (person_id, valid_until, week_hours, work_days, changed_by, reason)
  values (old.id, f - 1, wh, wd, app.me(), nullif(current_setting('app.terms_reason', true), ''));
  return new;
end $$;
revoke all on function app.track_contract_terms() from public, anon, authenticated;
drop trigger if exists zz_contract_terms on public.people;
create trigger zz_contract_terms after update of week_hours, work_days on public.people
  for each row execute function app.track_contract_terms();

-- HR: new contract hours / working days from a date (an annex). Not inside a month already closed for payroll.
create or replace function public.set_contract_terms(pid uuid, p_week_hours numeric, p_work_days smallint[], p_from date, p_reason text default null)
returns jsonb language plpgsql set search_path = public, pg_temp as $$
declare rid uuid; closed date;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  if p_from > (now() at time zone 'Europe/Belgrade')::date + 366 then raise exception 'Choose a start date within a year' using errcode = '22023'; end if;
  if p_work_days is not null and cardinality(p_work_days) = 0 then raise exception 'Tick at least one working day' using errcode = '22023'; end if;
  rid := coalesce(app.home_on(pid, p_from), (select p.restaurant_id from public.people p where p.id = pid));
  select max(c.month) into closed from public.payroll_closes c where c.restaurant_id = rid and c.month >= date_trunc('month', p_from)::date;
  if closed is not null then
    raise exception 'Payroll for % is already closed. The change can start from %', to_char(closed, 'MM.YYYY'),
      to_char((closed + interval '1 month')::date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  perform set_config('app.terms_from', p_from::text, true);
  perform set_config('app.terms_reason', coalesce(p_reason, ''), true);
  update public.people set week_hours = p_week_hours, work_days = coalesce(p_work_days, work_days) where id = pid;
  if not found then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  perform set_config('app.terms_from', '', true);
  perform set_config('app.terms_reason', '', true);
  return jsonb_build_object('person_id', pid, 'from', p_from);
end $$;
revoke all on function public.set_contract_terms(uuid, numeric, smallint[], date, text) from public, anon;
grant execute on function public.set_contract_terms(uuid, numeric, smallint[], date, text) to authenticated;

-- The money and day counts read the terms of each day.
select pg_temp.patch('app.hour_rows(uuid[], date, date)', 'p.week_hours', 'app.wh_on(p.id, hd.work_date, p.week_hours)');
select pg_temp.patch('app.payroll_month_live(uuid, date)', 'pp.week_hours', 'app.wh_on(pp.id, w.work_date, pp.week_hours)');
select pg_temp.patch('app.payroll_month_live(uuid, date)', 'pw.week_hours', 'app.wh_on(pw.id, w.work_date, pw.week_hours)');
select pg_temp.patch('app.payroll_month_live(uuid, date)', 'any (coalesce(p.work_days,', 'any (coalesce(app.wd_on(p.id, dd::date, p.work_days),');
select pg_temp.patch('app.absence_cost(uuid[], date, date)',
  $a$coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q$a$,
  $a$coalesce(app.wd_on(p.id, q.start_date, p.work_days), '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q$a$);
select pg_temp.patch('app.absence_cost(uuid[], date, date)',
  $a$extract(isodow from dd)::smallint = any (coalesce(p.work_days,$a$,
  $a$extract(isodow from dd)::smallint = any (coalesce(app.wd_on(p.id, dd::date, p.work_days),$a$);
select pg_temp.patch('app.absence_cost(uuid[], date, date)',
  $a$coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph$a$,
  $a$coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph$a$);
select pg_temp.patch('app.absence_cost(uuid[], date, date)',
  $a$extract(isodow from ph.day)::smallint = any (coalesce(p.work_days,$a$,
  $a$extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days),$a$);
select pg_temp.patch('app.absence_cost(uuid[], date, date)', 'xp.week_hours as cw', 'app.wh_on(xp.id, x.ref, xp.week_hours) as cw');
select pg_temp.patch('app.absence_cost(uuid[], date, date)', 'pp.week_hours', 'app.wh_on(pp.id, x.day, pp.week_hours)');
select pg_temp.patch('app.salary_day_factor(uuid, date)', '(select nullif(week_hours, 0) from public.people where id = pid)',
  '(select nullif(app.wh_on(id, d, week_hours), 0) from public.people where id = pid)');
select pg_temp.patch('app.leave_days(uuid, date, date, integer)', 'any (p.work_days)', 'any (app.wd_on(p.id, d::date, p.work_days))');
select pg_temp.patch('app.annual_leave_days(uuid, date, date, integer)',
  $a$select d::date as day, date_trunc('week', d)::date as wk$a$,
  $a$select d::date as day, date_trunc('week', d)::date as wk, cardinality(coalesce(app.wd_on(pid, d::date, p.wd), p.wd)) as nwd$a$);
select pg_temp.patch('app.annual_leave_days(uuid, date, date, integer)',
  'where extract(isodow from d)::smallint = any (p.wd)',
  'where extract(isodow from d)::smallint = any (coalesce(app.wd_on(pid, d::date, p.wd), p.wd))');
select pg_temp.patch('app.annual_leave_days(uuid, date, date, integer)',
  $a$greatest(1, cardinality((select wd from p)))))), 0)::int
  from (select wk, count(*) as n from d group by wk) w$a$,
  $a$greatest(1, w.nwd)))), 0)::int
  from (select wk, count(*) as n, max(nwd) as nwd from d group by wk) w$a$);

-- ---------------------------------------------------------------- J2 the closed file is frozen whole
alter table public.payroll_snapshots add column if not exists extras_json jsonb;
alter table public.payroll_snapshots add column if not exists people_json jsonb;
alter table public.payroll_snapshots add column if not exists items_json jsonb;

create or replace function public.payroll_extras(rid uuid, p_month date)
 RETURNS TABLE(person_id uuid, holiday_off_days integer, holiday_off_hours numeric, days_worked integer, week_hours numeric, maternity_work_days integer, end_date date, unused_leave_days numeric)
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  -- a closed month: what went out with it
  select s.extras_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  if snap is not null then
    return query select x.person_id, x.holiday_off_days, x.holiday_off_hours, x.days_worked, x.week_hours, x.maternity_work_days, x.end_date, x.unused_leave_days
      from jsonb_to_recordset(snap) as x(person_id uuid, holiday_off_days integer, holiday_off_hours numeric, days_worked integer, week_hours numeric,
                                         maternity_work_days integer, end_date date, unused_leave_days numeric);
    return;
  end if;
  return query
  with ppl as (select pm.person_id from app.payroll_month_live(rid, m0) pm),
  hol as (select ac.person_id, count(*)::int as n from app.absence_cost(array[rid], m0, m1) ac where ac.kind = 'holiday' group by 1),
  wd as (select h.person_id, count(distinct h.work_date)::int as n from public.hours h
          where h.work_date between m0 and m1 and not coalesce(h.no_show, false) and h.person_id in (select ppl.person_id from ppl)
          group by 1),
  -- maternity work days: the person's working days, public holidays left out (as for unpaid days)
  mat as (select q.person_id, count(*)::int as n
            from public.requests q join public.people p on p.id = q.person_id
            join public.restaurants rr on rr.id = q.restaurant_id
            cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
           where q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
             and q.person_id in (select ppl.person_id from ppl)
             and extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
             and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = g::date)
           group by 1),
  t as (select p.id, app.wh_on(p.id, m1, p.week_hours) as wh, coalesce(app.wd_on(p.id, m1, p.work_days), '{1,2,3,4,5}'::smallint[]) as wdays,
               p.end_date from ppl join public.people p on p.id = ppl.person_id)
  select t.id, coalesce(hol.n, 0),
         round(coalesce(hol.n, 0) * case when t.wh > 0 then t.wh / greatest(cardinality(t.wdays), 1)
                                         else coalesce((app.rules_at(m0) ->> 'week_hours')::numeric, 40) / 5 end, 2),
         coalesce(wd.n, 0), t.wh, coalesce(mat.n, 0),
         case when t.end_date between m0 and m1 then t.end_date end,
         case when t.end_date between m0 and m1 then public.leave_left(t.id, extract(year from t.end_date)::int) end
  from t
  left join hol on hol.person_id = t.id left join wd on wd.person_id = t.id left join mat on mat.person_id = t.id;
end $function$;

-- What a closed month went out with beyond the figures: šifra, maternity calendar days and birth date, pay items.
-- null = the month is open (or closed before this was kept): read live.
create or replace function public.payroll_frozen(rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s record;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  select x.people_json, x.items_json into s from public.payroll_snapshots x where x.restaurant_id = rid and x.month = date_trunc('month', p_month)::date;
  if s.people_json is null then return null; end if;
  return jsonb_build_object('people', s.people_json, 'items', coalesce(s.items_json, '[]'::jsonb));
end $$;
revoke all on function public.payroll_frozen(uuid, date) from public, anon;
grant execute on function public.payroll_frozen(uuid, date) to authenticated;

create or replace function app.payroll_freeze(rid uuid, m0 date) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m1 date := (m0 + interval '1 month - 1 day')::date; ex jsonb; ids uuid[];
begin
  select array_agg(distinct (e ->> 'person_id')::uuid) into ids
    from public.payroll_snapshots s cross join lateral jsonb_array_elements(s.rows_json) e
   where s.restaurant_id = rid and s.month = m0;
  ids := coalesce(ids, '{}');
  -- payroll_extras before the snapshot carries extras_json: the live figures
  select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) into ex from public.payroll_extras(rid, m0) e;
  update public.payroll_snapshots s set extras_json = ex,
    people_json = (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'payroll_no', p.payroll_no,
                     'maternity_days', coalesce((select sum(least(q.end_date, m1) - greatest(q.start_date, m0) + 1) from public.requests q
                                                  where q.person_id = p.id and q.restaurant_id = rid and q.kind = 'maternity' and q.status = 'approved'
                                                    and q.start_date <= m1 and q.end_date >= m0), 0),
                     'child_birth_date', (select q.child_birth_date from public.requests q where q.person_id = p.id and q.restaurant_id = rid
                                            and q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
                                            and q.child_birth_date is not null order by q.start_date limit 1))), '[]'::jsonb)
                   from public.people p where p.id = any (ids)),
    items_json = (select coalesce(jsonb_agg(jsonb_build_object('person_id', c.person_id, 'restaurant_id', c.restaurant_id, 'kind', c.kind,
                     'amount', c.amount, 'monthly_installment', c.monthly_installment, 'effective_date', c.effective_date, 'decided_at', c.decided_at) order by c.id), '[]'::jsonb)
                  from public.pay_changes c where c.status = 'approved' and c.kind <> 'rate_change' and c.effective_date <= m1 and c.person_id = any (ids))
  where s.restaurant_id = rid and s.month = m0 and s.extras_json is null;
end $$;
revoke all on function app.payroll_freeze(uuid, date) from public, anon, authenticated;

select pg_temp.patch('public.close_payroll_month(uuid, date)',
  $a$  on conflict (restaurant_id, month) do nothing;
  return jsonb_build_object('restaurant_id', rid, 'month', m0);$a$,
  $a$  on conflict (restaurant_id, month) do nothing;
  perform app.payroll_freeze(rid, m0);
  return jsonb_build_object('restaurant_id', rid, 'month', m0);$a$);

commit;
