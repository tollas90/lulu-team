-- Board round 48 (23 Dec).
-- 1 Ending a loan leaves today and a shift that has begun, tells a move to another restaurant apart from a loan that ended, and lending the
--   person again for the same days gives back the shifts nobody covered yet. A cancelled leave gives back a shift only where they still work.
-- 2 The rota shows leave asked at another restaurant (moved or lent people), and "Shift to cover" can name a person who no longer works there.
-- 3 The payroll page names people on a monthly salary with planned days but no hours and no absence: they are paid in full.
-- No existing row is changed by this migration itself.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000293'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000293 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.loan_frees_shifts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t timestamp := now() at time zone 'Europe/Belgrade'; n int; nm text; rn text; there text; first_day date; moved boolean := false;
begin
  if old.role <> 'staff' or old.restaurant_id is null then return null; end if;
  if not exists (select 1 from public.people p where p.id = old.person_id and p.restaurant_id <> old.restaurant_id) then return null; end if;
  -- a move to another restaurant takes the home row along; it is not a loan
  if tg_op = 'UPDATE' then moved := new.restaurant_id is distinct from old.restaurant_id; end if;
  with gone as (
    delete from public.shifts s
     where s.person_id = old.person_id and s.restaurant_id = old.restaurant_id and s.kind = 'work' and s.start_at > t
       and not app.week_locked(s.restaurant_id, s.work_date) and not app.works_on(s.person_id, s.restaurant_id, s.work_date)
    returning s.*
  ), put as (
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id, case when moved then 'moved' else 'loan' end from gone g
    returning work_date
  )
  select count(*), min(work_date) into n, first_day from put;
  if n > 0 then
    select full_name into nm from public.people where id = old.person_id;
    select name into rn from public.restaurants where id = old.restaurant_id;
    select r.name into there from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id = old.person_id;
    perform app.notify(x.person_id, 'borrow_answer', 'ended:' || old.id::text, case when moved then 'Moved to another restaurant' else 'Loan ended' end,
        format(case when moved then '%1$s moved from %2$s to %5$s. Shifts to cover: %3$s, the first on %4$s' else '%1$s is no longer lent to %2$s. Shifts to cover: %3$s, the first on %4$s' end,
               nm, rn, n, app.day_en(first_day), there),
        case when moved then 'Prelazak u drugi restoran' else 'Pozajmica završena' end,
        format(case when moved then '%1$s sada radi u restoranu %5$s, ne više u restoranu %2$s. Smene za pokrivanje: %3$s, prva %4$s' else '%1$s više nije na pozajmici u restoranu %2$s. Smene za pokrivanje: %3$s, prva %4$s' end,
               nm, rn, n, app.day_sr(first_day), there),
        '#/rota?r=' || old.restaurant_id || '&w=' || (first_day - (extract(isodow from first_day)::int - 1)))
      from (select distinct ra.person_id from public.role_assignments ra
             where ra.restaurant_id = old.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)) x;
  end if;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION app.cover_back(pid uuid, d1 date, d2 date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.open_shifts; n int := 0;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and x.reason is distinct from 'no_show' and app.works_on(pid, x.restaurant_id, x.work_date)
             and x.work_date between d1 and d2 and not app.week_locked(x.restaurant_id, x.work_date)
             and not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and x.work_date between q.start_date and q.end_date) order by x.start_at for update loop
    begin
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now(), from_person = null where id = o.id;
      n := n + 1;
    exception when others then null;  -- stays to cover
    end;
  end loop;
  perform set_config('app.quiet', 'off', true);
  return n;
end $function$;

create or replace function app.loan_gives_back() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare d date;
begin
  if new.role <> 'staff' or new.restaurant_id is null then return null; end if;
  for d in select distinct o.work_date from public.open_shifts o
            where o.from_person = new.person_id and o.restaurant_id = new.restaurant_id and o.reason in ('loan', 'moved') and o.filled_at is null
              and o.start_at > now() at time zone 'Europe/Belgrade' and app.works_on(new.person_id, new.restaurant_id, o.work_date) loop
    perform app.cover_back(new.person_id, d, d);
  end loop;
  return null;
end $$;
revoke all on function app.loan_gives_back() from public, anon, authenticated;
create constraint trigger zz_loan_gives_back after insert or update on public.role_assignments
  deferrable initially deferred for each row execute function app.loan_gives_back();

-- ending a loan with today as its last day is ending it too
alter policy gm_lend_upd on public.role_assignments with check (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until)
  or (valid_until <= (now() at time zone 'Europe/Belgrade')::date and app.can_lend(person_id, role, restaurant_id, valid_until, valid_until)));

-- 2 -------------------------------------------------------------------------------------------------------------
-- approved absences asked at another restaurant, for people who work here that week: the kind only for this restaurant's own people
create or replace function public.rota_away(rid uuid, week date)
returns table (id uuid, person_id uuid, kind text, start_date date, end_date date, status text)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.id, q.person_id, case when p.restaurant_id = rid then q.kind else 'day_off' end, q.start_date, q.end_date, q.status
    from public.requests q join public.people p on p.id = q.person_id
   where app.can(rid, 'rota_view', 2) and q.restaurant_id is distinct from rid and q.status = 'approved' and q.kind <> 'swap'
     and q.start_date <= week + 6 and q.end_date >= week
     and (p.restaurant_id = rid or exists (select 1 from generate_series(0, 6) n where app.works_on(p.id, rid, week + n)))
$$;
revoke all on function public.rota_away(uuid, date) from public, anon;
grant execute on function public.rota_away(uuid, date) to authenticated;

create or replace function public.cover_names(rid uuid) returns table (person_id uuid, full_name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select distinct p.id, p.full_name from public.open_shifts o join public.people p on p.id = o.from_person
   where app.can(rid, 'rota_view', 2) and o.restaurant_id = rid and o.filled_at is null
$$;
revoke all on function public.cover_names(uuid) from public, anon;
grant execute on function public.cover_names(uuid) to authenticated;

-- 3 -------------------------------------------------------------------------------------------------------------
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
       group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;

commit;
