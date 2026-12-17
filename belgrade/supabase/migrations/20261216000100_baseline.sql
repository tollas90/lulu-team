-- Starting point (16 Dec 2026): the whole database as it stood after migrations 1-41, in one file.
-- Simplify board decision 12. The 41 step-by-step files are kept in ../migrations_archive for reference.
-- Made with pg_dump from a fresh local build of those 41 files, plus the rows they added (access levels,
-- departments, public holidays, Miya and the head office line, the "Automatic check" person), plus the parts
-- that live outside our own schemas (sign-in triggers, photo and Z-report storage, scheduled jobs).
-- Checked: a fresh build from this file has the same tables, functions, rights, access rules and rows as one
-- built from the 41 files, and the same functions and access rules as the live project.
-- New changes go in new migration files after this one, as before.

-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000100'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000100 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create extension if not exists pgcrypto;

-- Supabase gives the API roles rights on everything new in the public schema. Pause that while this file
-- runs, so every object gets exactly the rights written below (switched back on at the end).
alter default privileges in schema public revoke all on tables from anon, authenticated, service_role;
alter default privileges in schema public revoke all on sequences from anon, authenticated, service_role;
alter default privileges in schema public revoke all on functions from anon, authenticated, service_role;



SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: app; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA IF NOT EXISTS app;


--
-- Name: payroll_row; Type: TYPE; Schema: app; Owner: -
--

CREATE TYPE app.payroll_row AS (
	person_id uuid,
	full_name text,
	employment_type text,
	start_date date,
	seniority_years integer,
	hourly_rate numeric,
	monthly_gross numeric,
	hours numeric,
	night_hours numeric,
	holiday_hours numeric,
	overtime_hours numeric,
	unconfirmed_hours numeric,
	leave_days integer,
	paid_leave_days integer,
	sick_days integer,
	unpaid_days integer,
	cost numeric,
	employer text,
	employer_pib text,
	employer_id uuid,
	contract_type text,
	person_code text,
	hours_elsewhere numeric,
	pending_rate boolean,
	sick_fund_days integer,
	injury_days integer,
	above_contract_hours numeric,
	long_days integer,
	long_weeks integer
);


--
-- Name: app_role; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.app_role AS ENUM (
    'staff',
    'supervisor',
    'manager',
    'gm',
    'area_manager',
    'group_hr',
    'owner',
    'ceo'
);


--
-- Name: absence_cost(uuid[], date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, person_id uuid, day date, kind text, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
  with req as (
    select q.restaurant_id, q.person_id, q.kind::text as kind, q.at_work, q.start_date as ref, dd::date as day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.requests q
    join public.people p on p.id = q.person_id
    join public.restaurants rr on rr.id = q.restaurant_id
    cross join lateral generate_series(greatest(q.start_date, d_from), least(q.end_date, d_to), interval '1 day') dd
    where q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'sick')
      and q.restaurant_id = any (rids) and q.start_date <= d_to and q.end_date >= d_from
      and extract(isodow from dd)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick' or not exists (select 1 from public.requests s where s.person_id = q.person_id and s.kind = 'sick'
                                            and s.status = 'approved' and dd::date between s.start_date and s.end_date))
  ),
  hol as (
    select p.restaurant_id, p.id as person_id, 'holiday'::text as kind, false as at_work, ph.day as ref, ph.day, p.start_date as p_start,
           coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd, rr.country
    from public.public_holidays ph
    join public.restaurants rr on rr.country = ph.country and rr.id = any (rids)
    join public.people p on p.restaurant_id = rr.id and (p.start_date is null or p.start_date <= ph.day)
                        and (p.end_date is null or p.end_date >= ph.day)
    where ph.day between d_from and d_to
      and extract(isodow from ph.day)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
      and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
      and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                        and s.kind in ('sick', 'unpaid_leave', 'maternity', 'annual_leave', 'paid_leave')
                        and ph.day between s.start_date and s.end_date)
  ),
  x as (select * from req union all select * from hol),
  -- the usual hours a day are worked out once per absence (or holiday), not once for each day of it
  refs as (select distinct x.person_id, x.ref, x.p_start, x.wd, x.country from x),
  av as (
    select refs.person_id, refs.ref, refs.country, avgd.h
    from refs
    left join lateral (
      select nullif(sum(h3.hours), 0)
             / nullif((select count(*) from generate_series(greatest(refs.ref - 91, coalesce(refs.p_start, refs.ref - 91)), refs.ref - 1, interval '1 day') g
                       where extract(isodow from g)::smallint = any (refs.wd)
                         and not exists (select 1 from public.public_holidays ph2 where ph2.country = refs.country and ph2.day = g::date)), 0) as h
      from public.hours_detail h3
      where h3.person_id = refs.person_id and h3.confirmed_by is not null and h3.work_date between refs.ref - 91 and refs.ref - 1) avgd on true
  )
  select x.restaurant_id, x.person_id, x.day, x.kind,
         case when x.kind = 'sick' then
                case when x.day < app.sick_chain_start(x.person_id, x.day) + 30
                     then case when x.at_work then 1 else coalesce((app.rules(x.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 end else 0 end
              else 1 end
         * coalesce(avgd.h, 8) * pr.hourly_rate * app.seniority(x.p_start, x.day, app.rules(x.restaurant_id))
  from x
  join lateral app.rate_on(x.person_id, x.day) pr on pr.monthly_gross is null and pr.hourly_rate is not null
  left join av avgd on avgd.person_id = x.person_id and avgd.ref = x.ref and avgd.country = x.country
$$;


--
-- Name: access(uuid, text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.access(rid uuid, p_area text) RETURNS smallint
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
    -- a shift lead sees the whole day and the clock (no pay, no confirming), also with their PIN
    case when p_area in ('rota_view', 'hours') and app.is_shift_lead(rid) then 1 end
  ), 0)::smallint
$$;


--
-- Name: access_default(text, text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.access_default(p_role text, p_area text) RETURNS smallint
    LANGUAGE sql IMMUTABLE
    AS $$
  select ((case p_area
    --                         staff sup mgr gm area hr ceo owner
    when 'own'            then '{2,2,2,2,2,2,2,2}'
    when 'rota_view'      then '{1,1,2,2,2,1,2,2}'
    when 'rota_edit'      then '{0,1,2,2,2,0,2,2}'
    when 'hours'          then '{0,1,2,2,2,1,2,2}'
    when 'end_of_day'     then '{0,1,2,2,2,1,2,2}'
    when 'sales'          then '{0,0,1,2,2,0,2,2}'
    when 'labour'         then '{0,0,1,2,2,2,2,2}'
    when 'pay'            then '{0,0,0,2,0,2,2,2}'
    when 'hr_records'     then '{0,0,1,2,1,2,2,2}'
    when 'payroll'        then '{0,0,0,2,0,2,2,2}'
    when 'control_centre' then '{0,0,1,2,2,1,2,2}'
    when 'group'          then '{0,0,0,0,1,1,2,2}'
    when 'access'         then '{0,0,0,0,0,2,2,2}'   -- decision 3: group HR gives levels
  end)::smallint[])[array_position(array['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'], p_role)]
$$;


--
-- Name: add_position(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.add_position() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if coalesce(trim(new.job_title), '') <> '' and length(trim(new.job_title)) <= 60 and new.restaurant_id is not null then
    insert into public.positions (restaurant_id, name, rank)
    values (new.restaurant_id, trim(new.job_title), app.position_rank_default(new.job_title))
    on conflict (restaurant_id, name) do nothing;
  end if;
  return new;
end $$;


--
-- Name: annual_leave_days(uuid, date, date, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  d as (
    select d::date as day, date_trunc('week', d)::date as wk
    from p cross join generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
    where extract(isodow from d)::smallint = any (p.wd)
      and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = d::date)
      and not exists (select 1 from public.requests s where s.person_id = pid and s.kind = 'sick' and s.status = 'approved'
                        and d::date between s.start_date and s.end_date)
  )
  select coalesce(sum(least(5, round(n * 5.0 / greatest(1, cardinality((select wd from p)))))), 0)::int
  from (select wk, count(*) as n from d group by wk) w
$$;


--
-- Name: apply_swap(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.apply_swap() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare moved int; before text[]; after_w text;
begin
  if new.kind <> 'swap' or new.status <> 'approved' or old.status = 'approved' then return new; end if;
  if new.swap_agreed_at is null then
    raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.swap_person_id = app.me() and current_setting('app.auto_decide', true) is distinct from 'on' then
    raise exception 'The person who agrees to a swap cannot approve it' using errcode = '42501';
  end if;
  if not app.works_at(new.swap_person_id, new.restaurant_id) then
    raise exception 'The colleague must work in this restaurant, and cannot approve their own swap' using errcode = '23514';
  end if;
  if exists (select 1 from public.people c where c.id = new.swap_person_id and c.end_date is not null and c.end_date < new.end_date) then
    raise exception 'The colleague has left by then' using errcode = '23514';
  end if;
  if exists (select 1 from public.requests q where q.person_id = new.swap_person_id and q.status = 'approved' and q.kind <> 'swap'
               and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'The colleague is off on that day' using errcode = '23514';
  end if;
  select coalesce(array_agg(w.warning || coalesce(w.work_date::text, '')), '{}') into before
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id;
  if exists (select 1 from public.shifts s where s.person_id = new.swap_person_id and s.kind = 'work'
               and s.work_date between new.start_date and new.end_date) then
    raise exception 'The colleague already has a shift that day. Change the rota by hand' using errcode = '23505';
  end if;
  update public.shifts s set person_id = new.swap_person_id
   where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id and s.kind = 'work'
     and s.work_date between new.start_date and new.end_date;
  get diagnostics moved = row_count;
  if moved = 0 then raise exception 'There is no shift to swap on that day' using errcode = '23514'; end if;
  select w.warning into after_w
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id and not (w.warning || coalesce(w.work_date::text, '') = any (before)) limit 1;
  if after_w is not null then
    raise exception 'This swap breaks a labour rule for the colleague: %', after_w using errcode = '23514';
  end if;
  return new;
end $$;


--
-- Name: audit(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.audit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare o jsonb; n jsonb; k text; j jsonb; rid text;
begin
  -- the rota is a record once the week is published; draft edits are not kept (decision 13)
  if tg_table_name = 'shifts' then
    j := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
    if not exists (select 1 from public.rota_weeks w where w.restaurant_id = (j ->> 'restaurant_id')::uuid
         and w.week_start = (j ->> 'work_date')::date - (extract(isodow from (j ->> 'work_date')::date)::int - 1) and w.status <> 'draft') then
      return case when tg_op = 'DELETE' then old else new end;
    end if;
  end if;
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


--
-- Name: auto_confirm_hours(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.auto_confirm_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  -- only when the clock writes the row (clocking out), never on a manager's edit
  if current_setting('app.clocking', true) is distinct from 'on' or new.confirmed_by is not null then return new; end if;
  if app.hours_clean(new) and app.system_person() is not null then
    new.confirmed_by := app.system_person();
    new.confirmed_at := now();
  end if;
  return new;
end $$;


--
-- Name: auto_lock_weeks(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.auto_lock_weeks() RETURNS integer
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
    if today >= (date_trunc('month', w.wk + 6) + interval '1 month')::date + cut - 1
       and not exists (select 1 from public.rota_weeks x where x.restaurant_id = w.rid and x.week_start = w.wk and x.status = 'locked')
       and app.lock_week(w.rid, w.wk) then
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;


--
-- Name: back_office(uuid, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.back_office(pid uuid, rid uuid DEFAULT NULL::uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.restaurants r
                 where r.id = coalesce(rid, (select restaurant_id from public.people where id = pid)) and r.kind = 'head_office')
      or exists (select 1 from public.role_assignments ra
                 where ra.person_id = pid and ra.role in ('owner', 'ceo', 'group_hr', 'area_manager') and app.role_live(ra))
$$;


--
-- Name: can(uuid, text, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.can(rid uuid, p_area text, p_level integer DEFAULT 1) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$ select app.access(rid, p_area) >= p_level $$;


--
-- Name: can_grant(uuid, public.app_role, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.can_grant(pid uuid, r public.app_role, rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when app.is_owner() then true
    when pid = app.me() then false
    when app.is_ceo() then app.role_rank(r) <= 5
    -- decision 3: access levels are given by group HR (a GM can no longer make managers)
    when not app.is_group_hr() then false
    else app.role_rank(r) < app.my_rank(rid) and app.role_rank(r) < 5
  end
$$;


--
-- Name: can_ids(text, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.can_ids(p_area text, p_level integer DEFAULT 1) RETURNS uuid[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(array_agg(r.id), '{}') from public.restaurants r where app.access(r.id, p_area) >= p_level
$$;


--
-- Name: can_lend(uuid, public.app_role, uuid, date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.can_lend(pid uuid, r public.app_role, rid uuid, v_from date, v_until date) RETURNS boolean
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
            -- lent as team to another restaurant of the same employer
            or (r = 'staff' and rid <> p.restaurant_id and there.kind = 'restaurant'
                and coalesce(p.employer_id, home.company_id) is not distinct from there.company_id)))
$$;


--
-- Name: carry_in(uuid, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.carry_in(pid uuid, yr integer) RETURNS numeric
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
end $$;


--
-- Name: check_annual_leave(uuid, uuid, date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.check_annual_leave(rid_req uuid, pid uuid, s date, e date) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare yr int; want int; want_h1 int; pend int; pend_h1 int; appr_h1 int; pend_prev int; base numeric; carry numeric; avail numeric;
begin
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


--
-- Name: check_deduction_limits(uuid, uuid, text, numeric, numeric, date, uuid, boolean); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean) RETURNS void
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
  if p_kind = 'deduction' and (per_month > pay * 0.2 or months > 3) then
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
  if worst > pay / 3 then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of pay, % RSD. Spread it over more months',
        round(worst), round(pay / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of pay. Spread them over more months' using errcode = '23514';
  end if;
end $$;


--
-- Name: check_rota_group(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.check_rota_group() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if tg_table_name = 'rota_groups' then
    if not exists (select 1 from public.departments d where d.id = new.department_id and d.restaurant_id = new.restaurant_id) then
      raise exception 'That department is in another restaurant' using errcode = '22023';
    end if;
  else
    if not exists (select 1 from public.rota_groups g where g.id = new.group_id and g.restaurant_id = new.restaurant_id)
       or not exists (select 1 from public.people p where p.id = new.person_id and p.restaurant_id = new.restaurant_id) then
      raise exception 'That person or group is in another restaurant' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;


--
-- Name: check_void_approver(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.check_void_approver() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric;
begin
  if auth.uid() is null or new.void_approver_id is null then return new; end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or new.void_approver_id is distinct from old.void_approver_id
          or row(new.voids, new.comps) is distinct from row(old.voids, old.comps))
     and (new.void_approver_id = coalesce(new.closed_by, app.me()) or new.void_approver_id = app.me()
          or app.person_rank(new.void_approver_id) < 2) then
    raise exception 'The approver must be a manager, and not the person closing' using errcode = '23514';
  end if;
  return new;
end $$;


--
-- Name: clock_night_block(uuid, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.clock_night_block(pid uuid, rid uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case when not app.rules_on(rid) then null
              when (now() at time zone r.timezone)::time >= '22:00' or (now() at time zone r.timezone)::time < '06:00' then
                case when p.date_of_birth is not null and age((now() at time zone r.timezone)::date, p.date_of_birth) < interval '18 years'
                       then 'people under 18 cannot work between 22:00 and 06:00'
                     when p.no_nights_until is not null and (now() at time zone r.timezone)::date <= p.no_nights_until
                       then 'no work between 22:00 and 06:00 in a protected period' end end
  from public.people p, public.restaurants r where p.id = pid and r.id = rid
$$;


--
-- Name: day_en(date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.day_en(d date) RETURNS text
    LANGUAGE sql IMMUTABLE
    AS $$ select to_char(d, 'Dy DD.MM.') $$;


--
-- Name: day_sr(date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.day_sr(d date) RETURNS text
    LANGUAGE sql IMMUTABLE
    AS $$
  select (array['pon', 'uto', 'sre', 'čet', 'pet', 'sub', 'ned'])[extract(isodow from d)::int] || ' ' || to_char(d, 'DD.MM.')
$$;


--
-- Name: default_company(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.default_company() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.kind = 'restaurant' and new.company_id is null then
    insert into public.companies (name, pib) values (coalesce(nullif(trim(new.company_name), ''), new.name), new.pib)
    returning id into new.company_id;
  end if;
  return new;
end $$;


--
-- Name: default_employer(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.default_employer() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if tg_op = 'INSERT' and new.employer_id is null then
    select company_id into new.employer_id from public.restaurants where id = new.restaurant_id;
  end if;
  if tg_op = 'UPDATE' and new.employer_id is distinct from old.employer_id and auth.uid() is not null
     and not (app.is_group_hr() or app.can(old.restaurant_id, 'hr_records', 2)) then
    raise exception 'The employer is changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: distance_m(numeric, numeric, numeric, numeric); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    AS $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))
$$;


--
-- Name: guard_closes(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0;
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
    new.edited_by := app.me();
    new.edited_at := now();
  end if;
  return new;
end $$;


--
-- Name: guard_department_delete(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_department_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if exists (select 1 from public.people where department_id = old.id)
     or exists (select 1 from public.shifts where department_id = old.id) then
    raise exception 'Move everyone out of this department first: it still has people or shifts' using errcode = '23503';
  end if;
  return old;
end $$;


--
-- Name: guard_hours(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  -- the stored hour figures are being worked out again (holiday or rule change): nothing else changes
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on'
     and to_jsonb(new) - '{calc_hours,calc_night,calc_holiday}'::text[] = to_jsonb(old) - '{calc_hours,calc_night,calc_holiday}'::text[] then
    return new;
  end if;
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
  -- clock times are written only by the clock itself
  if tg_op = 'UPDATE' and row(new.clock_in, new.clock_out, new.rota_start) is distinct from row(old.clock_in, old.clock_out, old.rota_start)
     and current_setting('app.clocking', true) is distinct from 'on' then
    raise exception 'Clock times cannot be changed' using errcode = '42501';
  end if;
  -- an early start is paid only when a manager ranked above the person approves it
  if new.early_ok and (tg_op = 'INSERT' or not old.early_ok) and current_setting('app.clocking', true) is distinct from 'on'
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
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
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $$;


--
-- Name: guard_off_rota(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_off_rota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if app.back_office(new.id, new.restaurant_id) then new.off_rota := true; end if;
  if tg_op = 'UPDATE' and new.off_rota is distinct from old.off_rota
     and auth.uid() is not null and current_setting('app.linking', true) is distinct from 'on'
     and not (app.is_hr(old.restaurant_id) or app.is_owner() or app.is_group_hr()) then
    raise exception 'Only HR can change who is on the rota' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: guard_owner_role(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_owner_role() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if old.role <> 'owner' then return coalesce(new, old); end if;
  if tg_op = 'UPDATE' and new.role = 'owner' and new.person_id = old.person_id then return new; end if;
  if not exists (select 1 from public.role_assignments where role = 'owner' and id <> old.id) then
    raise exception 'This is the last owner. Make someone else owner first' using errcode = '42501';
  end if;
  if auth.uid() is not null and old.person_id = app.me() then
    raise exception 'You cannot remove your own owner level. Another owner can' using errcode = '42501';
  end if;
  return coalesce(new, old);
end $$;


--
-- Name: guard_pay_change_new(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_pay_change_new() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
end $$;


--
-- Name: guard_pay_changes(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_pay_changes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.amount, new.effective_date, new.requested_by,
         new.monthly_installment, new.consent, new.decision_ref)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.amount, old.effective_date, old.requested_by,
         old.monthly_installment, old.consent, old.decision_ref) then
    raise exception 'A pay change cannot be edited while deciding it. Reject it and ask again' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $$;


--
-- Name: guard_pay_rates(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_pay_rates() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
       (tg_op <> 'INSERT' and old.effective_from <= last_locked and old.status = 'approved')
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    if old.status = 'approved' and not app.is_group_hr() then
      raise exception 'An approved rate is removed by group HR' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.set_by := app.me();
    new.set_at := now();
    if app.is_group_hr() then
      new.status := 'approved'; new.approved_by := app.me(); new.approved_at := now();
    else
      new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    end if;
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    if not app.is_group_hr() then new.status := 'pending'; end if;
    new.set_by := app.me(); new.set_at := now();
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' or new.status not in ('approved', 'rejected') then
      raise exception 'Only a waiting rate can be approved or turned down' using errcode = '42501';
    end if;
    if not app.is_group_hr() then
      raise exception 'Group HR approves pay rates' using errcode = '42501';
    end if;
    if old.set_by = app.me() and not app.is_owner() then
      raise exception 'Someone else must approve a rate you asked for' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can approve their pay' using errcode = '42501';
    end if;
    new.approved_by := app.me(); new.approved_at := now();
  else
    new.approved_by := old.approved_by; new.approved_at := old.approved_at;
  end if;
  return new;
end $$;


--
-- Name: guard_people(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_people() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
     and row(new.start_date, new.end_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.no_nights_until, new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.end_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.no_nights_until, old.employment_type, old.work_days) then
    raise exception 'Start date, last day, leave days, contract, date of birth and working days are changed by HR' using errcode = '42501';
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
end $$;


--
-- Name: guard_people_delete(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_people_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return old; end if;   -- set-up and clean-up scripts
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


--
-- Name: guard_people_names(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_people_names() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.end_date is not null and new.end_date < (now() at time zone 'Europe/Belgrade')::date then return new; end if;
  if tg_op = 'UPDATE' and new.full_name is not distinct from old.full_name
     and new.restaurant_id is not distinct from old.restaurant_id and old.end_date is not distinct from new.end_date then
    return new;
  end if;
  if exists (select 1 from public.people p
              where p.restaurant_id = new.restaurant_id and p.id <> new.id
                and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                and app.norm_name(p.full_name) = app.norm_name(new.full_name)) then
    raise exception 'Someone here already has the name %. Add something to tell them apart, e.g. "% (bar)", and tell them to sign in with it',
      new.full_name, new.full_name using errcode = '23505';
  end if;
  return new;
end $$;


--
-- Name: guard_people_simplify(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_people_simplify() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if new.is_system is distinct from (case when tg_op = 'UPDATE' then old.is_system else false end) then
    raise exception 'This is set by the system' using errcode = '42501';
  end if;
  if new.shift_lead is distinct from (case when tg_op = 'UPDATE' then old.shift_lead else false end)
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who is a shift lead' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: guard_people_week_hours(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_people_week_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.week_hours is distinct from old.week_hours and not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
    raise exception 'Contracted hours are changed by HR' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: guard_publish_legal(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_publish_legal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare bad record;
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    select x.*, p.full_name into bad from (
      select sh.person_id, sh.work_date, app.shift_legal_block(sh.person_id, sh.restaurant_id, sh.work_date, sh.start_at, sh.end_at, sh.break_min, sh.id) as why
      from public.shifts sh where sh.restaurant_id = new.restaurant_id and sh.kind = 'work'
        and sh.work_date between new.week_start and new.week_start + 6) x
      join public.people p on p.id = x.person_id
     where x.why is not null limit 1;
    if bad.person_id is not null then
      raise exception 'This week cannot be published: %. Change that shift first', bad.why using errcode = '23514';
    end if;
  end if;
  return new;
end $$;


--
-- Name: guard_requests(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_requests() RETURNS trigger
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
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: guard_requests_decide(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: guard_requests_rank(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_requests_rank() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if new.status = 'approved' and new.person_id <> app.me() and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can record this for them' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: guard_rota_weeks(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_rota_weeks() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status = 'locked' then raise exception 'A locked week cannot be deleted' using errcode = '42501'; end if;
    if old.status = 'published' and old.week_start <= today then
      raise exception 'This week has started. Change the shifts instead' using errcode = '42501';
    end if;
    return old;
  end if;
  if old.status = 'locked' and new.status <> 'locked' then
    if not (app.is_group_hr()
            or (app.my_rank(old.restaurant_id) >= app.role_rank('gm') and today <= app.reopen_deadline(old.restaurant_id, old.week_start))) then
      raise exception 'Payroll for this week has been cut off (%). Group HR can reopen it with a reason',
        to_char(app.reopen_deadline(old.restaurant_id, old.week_start), 'DD.MM.YYYY') using errcode = '42501';
    end if;
    if coalesce(trim(new.reopen_reason), '') = '' or new.reopen_reason is not distinct from old.reopen_reason then
      raise exception 'Give a reason to reopen the week' using errcode = '23514';
    end if;
    new.reopened_by := app.me();
    new.reopened_at := now();
  elsif old.status = 'locked' and row(new.week_start, new.restaurant_id) is distinct from row(old.week_start, old.restaurant_id) then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.status = 'published' and new.status = 'draft' and old.week_start <= today then
    raise exception 'This week has started, so it stays published. Change the shifts instead' using errcode = '42501';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now(); new.published_by := app.me();
  end if;
  if new.status = 'locked' and (tg_op = 'INSERT' or old.status <> 'locked') then
    if new.week_start + 6 >= today then
      raise exception 'A week can be locked once it has ended' using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.restaurant_id = new.restaurant_id and h.confirmed_by is null and not coalesce(h.no_show, false)
                 and h.work_date between new.week_start and new.week_start + 6) then
      raise exception 'Confirm all hours in this week first: % still to confirm',
        (select count(*) from public.hours h where h.restaurant_id = new.restaurant_id and h.confirmed_by is null and not coalesce(h.no_show, false)
           and h.work_date between new.week_start and new.week_start + 6) using errcode = '23514';
    end if;
    if exists (select 1 from public.clock_entries c where c.restaurant_id = new.restaurant_id and c.out_at is null
                 and c.work_date between new.week_start and new.week_start + 6) then
      raise exception 'Someone is still clocked in this week. Clock them out on End of day first' using errcode = '23514';
    end if;
    new.locked_by := app.me();
    new.locked_at := now();
  end if;
  return new;
end $$;


--
-- Name: guard_shift_legal(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_shift_legal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare why text;
begin
  if auth.uid() is null or new.kind <> 'work' then return new; end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.work_date, new.start_at, new.end_at, new.break_min, new.kind)
                          is not distinct from row(old.person_id, old.work_date, old.start_at, old.end_at, old.break_min, old.kind) then
    return new;
  end if;
  why := app.shift_legal_block(new.person_id, new.restaurant_id, new.work_date, new.start_at, new.end_at, new.break_min, new.id);
  if why is not null then
    raise exception '%. This is a legal limit, so the shift cannot be saved', why using errcode = '23514';
  end if;
  return new;
end $$;


--
-- Name: guard_shift_off_rota(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_shift_off_rota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.kind = 'work' and exists (select 1 from public.people where id = new.person_id and off_rota) then
    raise exception 'Back office staff are not on the rota' using errcode = '23514';
  end if;
  return new;
end $$;


--
-- Name: guard_shift_starter(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_shift_starter() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare why text;
begin
  if auth.uid() is null or new.kind <> 'work' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.kind = old.kind then return new; end if;
  why := app.starter_block(new.person_id);
  if why is not null then
    raise exception '% cannot be put on the rota yet: %. HR can allow it with a reason',
      (select full_name from public.people where id = new.person_id), why using errcode = '23514';
  end if;
  return new;
end $$;


--
-- Name: guard_start_override(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.guard_start_override() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if row(new.start_override, new.start_override_by, new.start_override_at)
     is distinct from row(old.start_override, old.start_override_by, old.start_override_at) then
    raise exception 'HR allows an early start with a reason' using errcode = '42501';
  end if;
  return new;
end $$;


--
-- Name: has_role(uuid, public.app_role[]); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.has_role(rid uuid, roles public.app_role[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra)
      and (ra.role = any (roles) or (ra.role::text = 'ceo' and 'owner'::public.app_role = any (roles)))
      and (ra.restaurant_id is null or ra.restaurant_id = rid)
      and (ra.role = 'staff' or app.strong_session())
  )
$$;


--
-- Name: hours_calc(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.hours_calc() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  select f.hours, f.night, f.holiday into new.calc_hours, new.calc_night, new.calc_holiday
  from app.hours_figures(new.start_at, new.end_at, new.break_min, new.no_show, new.restaurant_id) f;
  return new;
end $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: hours; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hours (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    work_date date NOT NULL,
    start_at timestamp without time zone NOT NULL,
    end_at timestamp without time zone NOT NULL,
    break_min integer DEFAULT 0 NOT NULL,
    source text DEFAULT 'rota'::text NOT NULL,
    confirmed_by uuid,
    confirmed_at timestamp with time zone,
    week_approved_by uuid,
    week_approved_at timestamp with time zone,
    no_show boolean DEFAULT false NOT NULL,
    note text,
    clock_in timestamp without time zone,
    clock_out timestamp without time zone,
    rota_start timestamp without time zone,
    early_ok boolean DEFAULT false NOT NULL,
    calc_hours numeric(8,2),
    calc_night numeric(8,2),
    calc_holiday numeric(8,2),
    CONSTRAINT hours_break_fits CHECK ((no_show OR ((break_min >= 0) AND (((break_min)::double precision * '00:01:00'::interval) < (end_at - start_at))))),
    CONSTRAINT hours_break_min_check CHECK ((break_min >= 0)),
    CONSTRAINT hours_check CHECK ((end_at > start_at)),
    CONSTRAINT hours_no_show_reason CHECK (((NOT no_show) OR (COALESCE(TRIM(BOTH FROM note), ''::text) <> ''::text))),
    CONSTRAINT hours_on_their_day CHECK (((((start_at)::date >= (work_date - 1)) AND ((start_at)::date <= (work_date + 1))) AND (end_at > start_at) AND ((end_at - start_at) <= '16:00:00'::interval))),
    CONSTRAINT hours_source_check CHECK ((source = ANY (ARRAY['rota'::text, 'changed'::text, 'clock'::text])))
);

ALTER TABLE ONLY public.hours FORCE ROW LEVEL SECURITY;


--
-- Name: TABLE hours; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.hours IS 'breaks reset 2026-12-15: break_min is unpaid break only';


--
-- Name: COLUMN hours.break_min; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.hours.break_min IS 'Extra UNPAID break in minutes. The statutory break is paid working time and is not entered.';


--
-- Name: hours_clean(public.hours); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.hours_clean(h public.hours) RETURNS boolean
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
                    and h.clock_out <= s.end_at + interval '15 minutes')
$$;


--
-- Name: hours_figures(timestamp without time zone, timestamp without time zone, integer, boolean, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.hours_figures(s timestamp without time zone, e timestamp without time zone, break_min integer, no_show boolean, rid uuid, OUT hours numeric, OUT night numeric, OUT holiday numeric) RETURNS record
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare tz text; ctry text; j jsonb; worked numeric;
begin
  if coalesce(no_show, false) or s is null or e is null then
    hours := 0; night := 0; holiday := 0; return;
  end if;
  select r.timezone, r.country into tz, ctry from public.restaurants r where r.id = rid;
  j := app.rules(rid);
  worked := (app.real_minutes(s, e, coalesce(tz, 'Europe/Belgrade')) - coalesce(break_min, 0)) / 60;
  hours := round(worked, 2);
  night := round(least(worked, app.night_minutes(s, e,
             coalesce((j ->> 'night_start')::time, '22:00'), coalesce((j ->> 'night_end')::time, '06:00'))::numeric / 60.0), 2);
  holiday := round(least(worked, coalesce((
               select sum(app.real_minutes(greatest(s, ph.day::timestamp), least(e, (ph.day + 1)::timestamp), coalesce(tz, 'Europe/Belgrade'))) / 60
               from public.public_holidays ph
               where ph.country = ctry and ph.day between s::date and e::date
                 and least(e, (ph.day + 1)::timestamp) > greatest(s, ph.day::timestamp)), 0)), 2);
end $$;


--
-- Name: is_ceo(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_ceo() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.role::text = 'ceo' and app.strong_session()
  )
$$;


--
-- Name: is_group_hr(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_group_hr() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid() and ra.restaurant_id is null and ra.role::text in ('group_hr', 'ceo', 'owner')
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra) and app.strong_session())
$$;


--
-- Name: is_hr(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_hr(rid uuid) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$ select app.can(rid, 'hr_records', 2) $$;


--
-- Name: is_manager(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_manager(rid uuid) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$ select app.can(rid, 'rota_edit', 2) $$;


--
-- Name: is_member(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_member(rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.people where user_id = auth.uid() and restaurant_id = rid
                   and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date))
      or (exists (select 1 from public.people where user_id = auth.uid()
                    and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date))
          and app.has_role(rid, enum_range(null::public.app_role)))
$$;


--
-- Name: is_owner(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_owner() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from public.role_assignments ra
    join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid()
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.role = 'owner' and ra.restaurant_id is null
      and app.strong_session()
  )
$$;


--
-- Name: is_shift_lead(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.is_shift_lead(rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.people p
                  where p.user_id = auth.uid() and p.shift_lead and p.restaurant_id = rid
                    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
$$;


--
-- Name: labour(uuid[], date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.labour(rids uuid[], d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, work_date date, hours numeric, night_hours numeric, unconfirmed_hours numeric, cost numeric, missing_rates integer)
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
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select r.restaurant_id, r.work_date,
           sum(r.hours) filter (where r.confirmed_by is not null) as hours,
           sum(r.night_hours) filter (where r.confirmed_by is not null) as night_hours,
           coalesce(sum(r.hours) filter (where r.confirmed_by is null), 0) as unconfirmed_hours,
           coalesce(sum(
             case when r.confirmed_by is null or r.rate_h is null then 0 else
               r.rate_h * (
                   case when r.monthly_gross is null or r.restaurant_id <> r.home then r.hours else 0 end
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
  credit as (
    select r.home as restaurant_id, r.work_date, -sum(r.rate_h * r.hours) as cost
    from rated r
    where r.work_date between d_from and d_to and r.home = any (rids) and r.restaurant_id <> r.home
      and r.confirmed_by is not null and r.monthly_gross is not null and r.rate_h is not null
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


--
-- Name: leave_base(uuid, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.leave_base(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
       - coalesce((select sum(app.annual_leave_days(p.id, q.start_date, q.end_date, yr))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
             and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)), 0)
  from p
$$;


--
-- Name: leave_days(uuid, date, date, integer); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.leave_days(pid uuid, a date, b date, yr integer) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select count(*)::int
  from public.people p
  cross join generate_series(greatest(a, make_date(yr, 1, 1)), least(b, make_date(yr, 12, 31)), interval '1 day') d
  where p.id = pid
    and extract(isodow from d)::smallint = any (p.work_days)
    and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                    where r.id = p.restaurant_id and ph.day = d::date)
$$;


--
-- Name: leave_frees_shifts(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.leave_frees_shifts() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved') then return new; end if;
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


--
-- Name: link_new_user(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.link_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.email_confirmed_at is null then return new; end if;
  if exists (select 1 from public.people where user_id = new.id) then return new; end if;
  perform set_config('app.linking', 'on', true);
  update public.people
     set user_id = new.id
   where user_id is null
     and email is not null
     and lower(trim(email)) = lower(trim(new.email));
  perform set_config('app.linking', 'off', true);
  return new;
end $$;


--
-- Name: lock_week(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.lock_week(rid uuid, wk date) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if wk + 6 >= (now() at time zone 'Europe/Belgrade')::date or not app.week_clean(rid, wk) then return false; end if;
  insert into public.rota_weeks (restaurant_id, week_start, status, locked_at)
  values (rid, wk, 'locked', now())
  on conflict (restaurant_id, week_start) do update set status = 'locked', locked_at = coalesce(public.rota_weeks.locked_at, now())
    where public.rota_weeks.status <> 'locked';
  return true;
end $$;


--
-- Name: me(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.me() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select id from public.people where user_id = auth.uid()
$$;


--
-- Name: month_days(date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.month_days(d date) RETURNS integer
    LANGUAGE sql IMMUTABLE
    AS $$ select extract(day from (date_trunc('month', d) + interval '1 month - 1 day'))::int $$;


--
-- Name: my_rank(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.my_rank(rid uuid) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(max(app.role_rank(ra.role)), -1)
  from public.role_assignments ra join public.people p on p.id = ra.person_id
  where p.user_id = auth.uid() and (ra.restaurant_id is null or ra.restaurant_id = rid)
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and app.role_live(ra)
    and (ra.role = 'staff' or app.strong_session())
$$;


--
-- Name: night_minutes(timestamp without time zone, timestamp without time zone, time without time zone, time without time zone); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.night_minutes(s timestamp without time zone, e timestamp without time zone, night_start time without time zone DEFAULT '22:00:00'::time without time zone, night_end time without time zone DEFAULT '06:00:00'::time without time zone) RETURNS integer
    LANGUAGE sql IMMUTABLE
    AS $$
  select coalesce(sum(greatest(0, extract(epoch from (least(e, w_end) - greatest(s, w_start))) / 60))::int, 0)
  from (
    select d + night_start as w_start, d + interval '1 day' + night_end as w_end
    from generate_series((s::date - 1)::timestamp, e::date::timestamp, interval '1 day') as g(d)
  ) w
$$;


--
-- Name: norm_name(text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.norm_name(t text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog'
    AS $$
  select coalesce(array_to_string(array(
           select w from unnest(regexp_split_to_array(
             trim(regexp_replace(
               translate(
                 replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(lower(coalesce(t, '')),
                   'đ', 'dj'), 'Đ', 'dj'), 'ђ', 'dj'), 'Ђ', 'dj'), 'љ', 'lj'), 'Љ', 'lj'), 'њ', 'nj'), 'Њ', 'nj'), 'џ', 'dz'), 'Џ', 'dz'),
                 'абвгдежзијклмнопрстћуфхцчшАБВГДЕЖЗИЈКЛМНОПРСТЋУФХЦЧШčćšžČĆŠŽáàäâéèëêíìïîóòöôúùüûñÁÀÄÂÉÈËÊÍÌÏÎÓÒÖÔÚÙÜÛÑ',
                 'abvgdezzijklmnoprstcufhccsabvgdezzijklmnoprstcufhccsccszccszaaaaeeeeiiiioooouuuunaaaaeeeeiiiioooouuuun'),
               '[^a-z ]+', ' ', 'g')), '\s+')) w
           where w <> '' order by w), ' '), '')
$$;


--
-- Name: notify(uuid, text, text, text, text, text, text, text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.notify(pid uuid, p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if pid is null or pid is not distinct from app.me() then return; end if;
  if not exists (select 1 from public.people where id = pid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)) then
    return;
  end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, p_kind, coalesce(p_ref, ''), t_en, b_en, t_sr, b_sr, coalesce(p_url, '#/'))
  on conflict (person_id, kind, ref) where read_at is null and push_state = 'waiting'
  do update set title_en = excluded.title_en, body_en = excluded.body_en, title_sr = excluded.title_sr,
                body_sr = excluded.body_sr, url = excluded.url, created_at = now();
end $$;


--
-- Name: notify_request(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.notify_request() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare who text; k_en text; k_sr text;
begin
  if auth.uid() is null then return null; end if;
  k_en := case new.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'swap' then 'swap'
                        when 'sick' then 'sick leave' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                        when 'maternity' then 'maternity leave' else new.kind end;
  k_sr := case new.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'swap' then 'zamena'
                        when 'sick' then 'bolovanje' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo'
                        when 'maternity' then 'porodiljsko' else new.kind end;
  if tg_op = 'INSERT' and new.kind = 'swap' and new.status = 'pending' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap', new.id::text,
      'Swap asked', format('%s asks you to take their shift on %s.', who, app.day_en(new.start_date)),
      'Zahtev za zamenu', format('%s te moli da preuzmeš smenu %s.', who, app.day_sr(new.start_date)), '#/');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform app.notify(new.person_id, 'request', new.id::text,
      case when new.status = 'approved' then 'Request approved' else 'Request declined' end,
      format('Your %s from %s was %s%s.', k_en, app.day_en(new.start_date), new.status,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      case when new.status = 'approved' then 'Zahtev odobren' else 'Zahtev odbijen' end,
      format('Tvoj zahtev (%s) od %s je %s%s.', k_sr, app.day_sr(new.start_date),
             case when new.status = 'approved' then 'odobren' else 'odbijen' end,
             case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end),
      '#/leave');
  end if;
  return null;
end $$;


--
-- Name: notify_rota(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.notify_rota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare pid uuid; rname text;
begin
  if auth.uid() is null or new.status <> 'published' or (tg_op = 'UPDATE' and old.status <> 'draft') then return new; end if;
  select name into rname from public.restaurants where id = new.restaurant_id;
  for pid in select distinct s.person_id from public.shifts s
              where s.restaurant_id = new.restaurant_id and s.kind = 'work' and s.work_date between new.week_start and new.week_start + 6 loop
    perform app.notify(pid, 'rota', new.restaurant_id::text || new.week_start::text,
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM.')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/team?w=' || new.week_start::text);
  end loop;
  return new;
end $$;


--
-- Name: notify_shift(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.notify_shift() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare pid uuid; txt_en text; txt_sr text; d date;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not exists (select 1 from public.rota_weeks w
                    where w.restaurant_id = case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end
                      and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft') then
      continue;
    end if;
    select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI'), ', ' order by x.start_at) into txt_en
      from public.shifts x where x.person_id = pid and x.kind = 'work' and x.work_date = d;
    txt_sr := txt_en;
    perform app.notify(pid, 'shift', d::text,
      'Shift changed: ' || app.day_en(d),
      case when txt_en is null then format('You no longer have a shift on %s.', app.day_en(d))
           else format('Your shift on %s is now %s.', app.day_en(d), txt_en) end,
      'Promena smene: ' || app.day_sr(d),
      case when txt_sr is null then format('Više nemaš smenu %s.', app.day_sr(d))
           else format('Tvoja smena %s je sada %s.', app.day_sr(d), txt_sr) end,
      '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text);
  end loop;
  return null;
end $$;


--
-- Name: only_known_emails(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.only_known_emails() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.email is null then
    raise exception 'A sign-in needs an email address' using errcode = '42501';
  end if;
  if lower(new.email) like 'staff-%@pin.lafayette.rs' then return new; end if;
  if exists (select 1 from public.people where email is not null and lower(trim(email)) = lower(trim(new.email))) then
    return new;
  end if;
  raise exception 'This email is not on the staff list. Ask HR to add it first' using errcode = '42501';
end $$;


--
-- Name: outranks(uuid, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.outranks(pid uuid, rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select pid is distinct from app.me() and (app.is_owner() or app.my_rank(rid) > app.person_rank(pid))
$$;


--
-- Name: payroll_month_live(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.payroll_month_live(rid uuid, month date) RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer)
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
           case when q.kind = 'sick' and dd::date >= app.sick_chain_start(q.person_id, dd::date) + 30 then 'sick_fund'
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


--
-- Name: person_rank(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.person_rank(pid uuid) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(max(app.role_rank(ra.role)), 0) from public.role_assignments ra where ra.person_id = pid and app.role_live(ra)
$$;


--
-- Name: position_rank_default(text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.position_rank_default(t text) RETURNS integer
    LANGUAGE sql IMMUTABLE
    AS $$
  select case
    when t is null or trim(t) = '' then 99
    when lower(t) ~ '(general|restaurant|operations) manager|executive chef|direktor' then 10
    when lower(t) ~ '^head chef|chef de cuisine' then 12
    when lower(t) ~ 'assistant manager|deputy manager' then 20
    when lower(t) ~ 'sous chef' then 22
    when lower(t) ~ 'manager' then 25
    when lower(t) ~ 'supervisor' then 30
    when lower(t) ~ '^head ' then 40
    when lower(t) ~ 'sommelier' then 50
    when lower(t) ~ 'chef de partie' then 50
    when lower(t) ~ '(fish|grill|pastry|breakfast|sauce|cold|hot) chef' then 55
    when lower(t) ~ 'bartender|waiter|waitress' then 60
    when lower(t) ~ 'host' then 65
    when lower(t) ~ 'barista|commis' then 70
    when lower(t) ~ 'runner|bar back|prep|steward|dishwash' then 80
    when lower(t) ~ 'cleaner|porter' then 90
    else 75 end
$$;


--
-- Name: q15(timestamp without time zone); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.q15(t timestamp without time zone) RETURNS timestamp without time zone
    LANGUAGE sql IMMUTABLE
    AS $$
  select date_trunc('hour', t) + make_interval(mins => (round(extract(minute from t)::numeric / 15) * 15)::int)
$$;


--
-- Name: rate_on(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.rate_on(pid uuid, d date) RETURNS TABLE(hourly_rate numeric, monthly_gross numeric, restaurant_id uuid)
    LANGUAGE sql STABLE ROWS 1
    AS $$
  select x.hourly_rate, x.monthly_gross, x.restaurant_id from public.pay_rates x
  where x.person_id = pid and x.status = 'approved' and x.effective_from <= d
  order by x.effective_from desc, x.set_at desc limit 1
$$;


--
-- Name: real_minutes(timestamp without time zone, timestamp without time zone, text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.real_minutes(a timestamp without time zone, b timestamp without time zone, tz text DEFAULT 'Europe/Belgrade'::text) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    AS $$
  select (extract(epoch from ((b at time zone tz) - (a at time zone tz))) / 60)::numeric
$$;


--
-- Name: recalc_hours(uuid[], date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.recalc_hours(rids uuid[], d_from date, d_to date) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare n int;
begin
  perform set_config('app.recalc', 'on', true);
  update public.hours h set calc_hours = null
   where (rids is null or h.restaurant_id = any (rids))
     and (d_from is null or h.work_date >= d_from) and (d_to is null or h.work_date <= d_to);
  get diagnostics n = row_count;
  perform set_config('app.recalc', 'off', true);
  return n;
end $$;


--
-- Name: recalc_on_change(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.recalc_on_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if tg_table_name = 'public_holidays' then
    perform app.recalc_hours(array(select r.id from public.restaurants r
                                   where r.country in (coalesce(old.country, ''), coalesce(new.country, ''))),
                             least(old.day, new.day) - 1, greatest(old.day, new.day) + 1);
  elsif tg_table_name = 'restaurants' then
    perform app.recalc_hours(array[new.id], null, null);
  else
    perform app.recalc_hours(null, null, null);
  end if;
  return null;
end $$;


--
-- Name: reopen_deadline(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.reopen_deadline(rid uuid, week date) RETURNS date
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select least(
    (date_trunc('month', week + 6) + interval '1 month')::date + (select payroll_cutoff_day from public.group_settings limit 1) - 1,
    (select min((c.closed_at at time zone 'Europe/Belgrade')::date) - 1 from public.payroll_closes c
      where c.restaurant_id = rid and c.month in (date_trunc('month', week)::date, date_trunc('month', week + 6)::date)))
$$;


--
-- Name: request_in_locked_week(uuid, date, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.request_in_locked_week(rid uuid, s date, e date) RETURNS date
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select min(g::date) from generate_series(s, e, interval '1 day') g where app.week_locked(rid, g::date)
$$;


--
-- Name: role_assignments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_assignments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    person_id uuid NOT NULL,
    role public.app_role NOT NULL,
    restaurant_id uuid,
    edits_rota_department uuid,
    valid_from date,
    valid_until date,
    CONSTRAINT role_assignments_dates_ok CHECK (((valid_until IS NULL) OR (valid_from IS NULL) OR (valid_until >= valid_from)))
);

ALTER TABLE ONLY public.role_assignments FORCE ROW LEVEL SECURITY;


--
-- Name: role_live(public.role_assignments); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.role_live(ra public.role_assignments) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  select (ra.valid_from is null or ra.valid_from <= (now() at time zone 'Europe/Belgrade')::date)
     and (ra.valid_until is null or ra.valid_until >= (now() at time zone 'Europe/Belgrade')::date)
$$;


--
-- Name: role_off_rota(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.role_off_rota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.role in ('owner', 'ceo', 'group_hr', 'area_manager') then
    perform set_config('app.linking', 'on', true);
    update public.people set off_rota = true where id = new.person_id and not off_rota;
    perform set_config('app.linking', 'off', true);
  end if;
  return new;
end $$;


--
-- Name: role_rank(public.app_role); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.role_rank(r public.app_role) RETURNS integer
    LANGUAGE sql IMMUTABLE
    AS $$
  select case r::text when 'staff' then 0 when 'supervisor' then 1 when 'manager' then 2 when 'gm' then 3
                      when 'area_manager' then 4 when 'group_hr' then 5 when 'ceo' then 6 when 'owner' then 7 end
$$;


--
-- Name: rota_edit_ok(uuid, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.rota_edit_ok(rid uuid, dep uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select app.can(rid, 'rota_edit', 2)
      or (app.can(rid, 'rota_edit', 1) and dep is not null
          and dep = (select department_id from public.people where id = app.me()))
$$;


--
-- Name: rota_warnings_base(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.rota_warnings_base(rid uuid, week date) RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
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
    and not exists (select 1 from s s3 where s3.person_id = gp.person_id and s3.work_date = gp.work_date and s3.start_at < gp.start_at)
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
$$;


--
-- Name: rules(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.rules(rid uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select rp.rules from public.group_settings g join public.rule_packs rp on rp.code = g.rule_pack
$$;


--
-- Name: rules_on(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.rules_on(rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(r.rules_override, g.rules_on)
  from public.restaurants r cross join public.group_settings g
  where r.id = rid
$$;


--
-- Name: salary_day_factor(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.salary_day_factor(pid uuid, d date) RETURNS numeric
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case when q.kind in ('unpaid_leave', 'maternity') then 0
                when d < app.sick_chain_start(pid, d) + 30 then case when q.at_work then 1 else coalesce((app.rules(q.restaurant_id) ->> 'sick_pay_pct')::numeric, 65) / 100 end
                else 0 end
    from public.requests q
    where q.person_id = pid and q.status = 'approved' and q.kind in ('sick', 'unpaid_leave', 'maternity')
      and d between q.start_date and q.end_date
    order by (q.kind = 'sick') limit 1), 1)
$$;


--
-- Name: seniority(date, date, jsonb); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.seniority(start_d date, d date, j jsonb) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    AS $$
  select 1 + coalesce((j ->> 'seniority_pct_per_year')::numeric, 0.4) / 100
           * greatest(0, coalesce(extract(year from age(d, start_d)), 0))
$$;


--
-- Name: shift_legal_block(uuid, uuid, date, timestamp without time zone, timestamp without time zone, integer, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
      then 'Protected period: no work between 22:00 and 06:00'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
      then 'Under 18: no more than 8 h on one day'
  end
  from public.people p where p.id = pid
$$;


--
-- Name: shift_position(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.shift_position() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.job_title is null and (tg_op = 'INSERT' or new.person_id is distinct from old.person_id) then
    select job_title into new.job_title from public.people where id = new.person_id;
  end if;
  return new;
end $$;


--
-- Name: sick_chain_start(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.sick_chain_start(pid uuid, d date) RETURNS date
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare s date; p date; n int := 0;
begin
  select min(q.start_date) into s from public.requests q
   where q.person_id = pid and q.kind = 'sick' and q.status = 'approved' and d between q.start_date and q.end_date;
  if s is null then return d; end if;
  loop
    select min(q.start_date) into p from public.requests q
     where q.person_id = pid and q.kind = 'sick' and q.status = 'approved' and q.start_date < s and q.end_date >= s - 1;
    exit when p is null or n > 50;
    s := p; n := n + 1;
  end loop;
  return s;
end $$;


--
-- Name: sick_notice(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.sick_notice() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.kind = 'sick' and new.status = 'pending' then
    new.status := 'approved';
    new.decided_at := now();
  end if;
  return new;
end $$;


--
-- Name: stamp_setter(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.stamp_setter() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is not null then new.set_by := app.me(); end if;
  new.set_at := now();
  return new;
end $$;


--
-- Name: starter_block(uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.starter_block(pid uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when p.start_override is not null then null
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


--
-- Name: strong_session(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.strong_session() RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
      or exists (select 1 from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]'::jsonb)) m
                 where m ->> 'method' in ('passkey', 'webauthn'))
$$;


--
-- Name: system_person(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.system_person() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select id from public.people where is_system order by created_at limit 1
$$;


--
-- Name: theme_ok(jsonb); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.theme_ok(t jsonb) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    AS $_$
  select jsonb_typeof(t) = 'object'
     and not exists (select 1 from jsonb_object_keys(t) k where k not in ('logo', 'header', 'text', 'accent', 'tone'))
     and coalesce(t->>'logo', '/logos/x.png') ~ '^/logos/[a-z0-9-]+\.(png|svg)$'
     and coalesce(t->>'header', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'text', '#ffffff') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'accent', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'tone', 'dark') in ('dark', 'light')
$_$;


--
-- Name: try_uuid(text); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.try_uuid(t text) RETURNS uuid
    LANGUAGE plpgsql IMMUTABLE
    AS $$
begin return t::uuid; exception when others then return null; end $$;


--
-- Name: unlink_pin_account(); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.unlink_pin_account() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.role <> 'staff' then
    perform set_config('app.linking', 'on', true);
    update public.people set user_id = null
     where id = new.person_id
       and user_id in (select id from auth.users where email like '%@pin.lafayette.rs');
    perform set_config('app.linking', 'off', true);
    delete from public.staff_pins where person_id = new.person_id;
  end if;
  return new;
end $$;


--
-- Name: week_clean(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.week_clean(rid uuid, wk date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and not coalesce(h.no_show, false)
                       and h.work_date between wk and wk + 6)
     and not exists (select 1 from public.clock_entries c where c.restaurant_id = rid and c.out_at is null
                       and c.work_date between wk and wk + 6)
$$;


--
-- Name: week_locked(uuid, date); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.week_locked(rid uuid, d date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.rota_weeks
                 where restaurant_id = rid and week_start = d - (extract(isodow from d)::int - 1) and status = 'locked')
$$;


--
-- Name: works_at(uuid, uuid); Type: FUNCTION; Schema: app; Owner: -
--

CREATE FUNCTION app.works_at(pid uuid, rid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.people where id = pid and restaurant_id = rid)
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid and app.role_live(ra))
$$;


--
-- Name: add_restaurant(text, text, text, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare rid uuid;
begin
  if not app.is_owner() then raise exception 'Only the owner can open a restaurant here' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' or coalesce(trim(p_code), '') = '' then
    raise exception 'Give a name and a short code' using errcode = '23514';
  end if;
  insert into public.restaurants (name, code, slug, location, company_id, kind, theme, active)
  values (trim(p_name), upper(trim(p_code)), nullif(lower(trim(p_slug)), ''), nullif(trim(p_location), ''), p_company,
          'restaurant', '{}'::jsonb, true)
  returning id into rid;
  insert into public.departments (restaurant_id, name, section, sort_order)
  select rid, d.name, d.section, d.o from (values ('Floor', 'foh', 1), ('Bar', 'foh', 2), ('Kitchen', 'boh', 3)) d(name, section, o);
  return rid;
end $$;


--
-- Name: adoption(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.adoption(d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, restaurant text, staff integer, with_pin integer, signed_in_30d integer, shifts integer, shifts_clocked integer, days integer, closes integer, closes_by_11 integer, weeks integer, rota_by_thursday integer, requests_decided integer, requests_in_48h integer)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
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
end $$;


--
-- Name: agree_swap(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.agree_swap(req uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update public.requests set swap_agreed_at = now()
  where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you'; end if;
  -- agreed: the shift moves straight away. If it cannot (a clash, a locked week), it waits for the manager.
  begin
    perform set_config('app.auto_decide', 'on', true);
    update public.requests set status = 'approved' where id = req;
    perform set_config('app.auto_decide', 'off', true);
  exception when others then
    perform set_config('app.auto_decide', 'off', true);
    raise notice 'Swap % waits for the manager: %', req, sqlerrm;
  end;
end $$;


--
-- Name: allow_start(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.allow_start(pid uuid, why text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) or pid = app.me() then
    raise exception 'HR only' using errcode = '42501';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Give a reason' using errcode = '23514'; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set start_override = trim(why), start_override_by = app.me(), start_override_at = now() where id = pid;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'START ALLOWED BEFORE CHECKS', jsonb_build_object('reason', trim(why)));
end $$;


--
-- Name: anonymise_leavers(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.anonymise_leavers(years integer DEFAULT 3) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: approve_early_start(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.approve_early_start(hid uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare h record;
begin
  select * into h from public.hours where id = hid;
  if h is null or not app.can(h.restaurant_id, 'hours', 2) then raise exception 'Managers only' using errcode = '42501'; end if;
  if h.clock_in is null or h.rota_start is null or h.clock_in >= h.rota_start then
    raise exception 'There is no early start on these hours' using errcode = '23514';
  end if;
  update public.hours set start_at = app.q15(h.clock_in), early_ok = true where id = hid;
end $$;


--
-- Name: cancel_request(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cancel_request(req uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update public.requests set status = 'cancelled'
  where id = req and person_id = app.me() and status = 'pending';
  if not found then raise exception 'Only your own pending request can be cancelled'; end if;
end $$;


--
-- Name: claim_push_notices(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_push_notices(max_n integer DEFAULT 200) RETURNS TABLE(id uuid, person_id uuid, title_en text, body_en text, title_sr text, body_sr text, url text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  update public.notifications n set push_state = 'sending', pushed_at = now()
  where n.id in (select x.id from public.notifications x
                 where x.created_at > now() - interval '1 day'
                   and (x.push_state = 'waiting' or (x.push_state = 'sending' and x.pushed_at < now() - interval '10 minutes'))
                 order by x.created_at limit max_n
                 for update skip locked)
  returning n.id, n.person_id, n.title_en, n.body_en, n.title_sr, n.body_sr, n.url
$$;


--
-- Name: clock(uuid, text, numeric, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) RETURNS jsonb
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
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock',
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


--
-- Name: clock_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.clock_status() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null and c.in_at > now() - interval '16 hours'
             order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '16 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere) order by r.name)
             from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
$$;


--
-- Name: close_clock_entry(uuid, timestamp without time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) RETURNS jsonb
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
  if local_out > local_in + interval '16 hours' then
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


--
-- Name: close_payroll_month(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.close_payroll_month(rid uuid, p_month date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare m0 date := date_trunc('month', p_month)::date; open_weeks int;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  select count(*) into open_weeks from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
   where not exists (select 1 from public.rota_weeks x where x.restaurant_id = rid and x.week_start = w::date and x.status = 'locked')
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


--
-- Name: cover_candidates(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cover_candidates(oid uuid) RETURNS TABLE(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o)
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1),
         app.starter_block(p.id)
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person and not p.off_rota
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 5 desc, 7 nulls first, 6, 2
  limit 40
$$;


--
-- Name: cover_recharge(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cover_recharge(month date) RETURNS TABLE(person_id uuid, full_name text, home_restaurant text, employer text, host_restaurant text, host_company text, same_company boolean, hours numeric, cost numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
  with m as (select date_trunc('month', month)::date as m0, (date_trunc('month', month) + interval '1 month - 1 day')::date as m1),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
  x as (
    select hd.*, p.full_name, p.restaurant_id as home, p.employer_id, p.start_date, app.rules(hd.restaurant_id) as j
    from public.hours_detail hd cross join m
    join public.people p on p.id = hd.person_id
    where hd.work_date between m.m0 and m.m1 and hd.confirmed_by is not null and hd.restaurant_id <> p.restaurant_id
      and (app.is_group_hr() or app.can(hd.restaurant_id, 'payroll', 1) or app.can(p.restaurant_id, 'payroll', 1))
  )
  select x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id is not distinct from hc.id,
         round(sum(x.hours), 2),
         round(sum(app.seniority(x.start_date, x.work_date, x.j)
                   * case when pr.monthly_gross is null then pr.hourly_rate
                          else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((x.j ->> 'salaried_month_hours')::numeric, 173.33)) end
                   * (x.hours + x.night_hours * coalesce((x.j ->> 'night_premium_pct')::numeric, 26) / 100
                              + x.holiday_hours * coalesce((x.j ->> 'holiday_premium_pct')::numeric, 110) / 100))
               * (1 + (select contrib from g) / 100), 0)
  from x
  left join lateral app.rate_on(x.person_id, x.work_date) pr on true
  join public.restaurants rr on rr.id = x.restaurant_id
  join public.restaurants hr on hr.id = x.home
  left join public.companies ec on ec.id = x.employer_id
  left join public.companies hc on hc.id = rr.company_id
  group by x.person_id, x.full_name, hr.name, ec.name, rr.name, hc.name, ec.id, hc.id
  order by ec.name nulls last, rr.name, x.full_name
$$;


--
-- Name: decline_swap(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.decline_swap(req uuid, why text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update public.requests set status = 'declined', decline_reason = coalesce(nullif(trim(why), ''), 'Your colleague cannot take this shift')
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending';
  if not found then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
end $$;


--
-- Name: delete_push_subscription(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_push_subscription(p_endpoint text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  delete from public.push_subscriptions where endpoint = p_endpoint and person_id = app.me()
$$;


--
-- Name: fill_open_shift(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.fill_open_shift(oid uuid, pid uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare o record; sid uuid;
begin
  select * into o from public.open_shifts where id = oid and filled_at is null for update;
  if o is null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not app.rota_edit_ok(o.restaurant_id, o.department_id) then raise exception 'Managers only' using errcode = '42501'; end if;
  if not app.works_at(pid, o.restaurant_id) then raise exception 'This person does not work here' using errcode = '23514'; end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = pid, filled_at = now() where id = oid;
  return sid;
end $$;


--
-- Name: grant_extra_access(uuid, uuid, text, smallint, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.grant_extra_access(p_person uuid, p_rid uuid, p_area text, p_level smallint, p_until date DEFAULT NULL::date, p_note text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_id uuid;
begin
  if p_person = app.me() then raise exception 'You can''t change your own access.' using errcode = '42501'; end if;
  if not (app.can(p_rid, 'access', 1) or app.is_ceo()) then raise exception 'Only HR, the CEO or an Owner can give extra access.' using errcode = '42501'; end if;
  if p_area = 'group' and not (app.is_owner() or app.is_ceo()) then
    raise exception 'Only the CEO or an Owner can give group reporting.' using errcode = '42501'; end if;
  if p_level > app.access(p_rid, p_area) then raise exception 'You can''t give more access than you have.' using errcode = '42501'; end if;
  if p_until is not null and p_until < (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'The end date is in the past.' using errcode = '22023'; end if;
  if not exists (select 1 from public.people where id = p_person and (end_date is null or end_date >= current_date)) then
    raise exception 'This person no longer works here.' using errcode = '22023'; end if;
  if not app.works_at(p_person, p_rid) then
    raise exception 'This person does not work at this restaurant.' using errcode = '22023'; end if;
  if exists (select 1 from public.access_extras x where x.person_id = p_person and x.restaurant_id = p_rid and x.area = p_area
             and app.person_rank(x.granted_by) > app.my_rank(p_rid)) and not app.is_owner() then
    raise exception 'Someone more senior gave this access; ask them to change it.' using errcode = '42501'; end if;
  insert into public.access_extras (person_id, restaurant_id, area, level, until, note, granted_by)
  values (p_person, p_rid, p_area, p_level, p_until, nullif(trim(p_note), ''), app.me())
  on conflict (person_id, restaurant_id, area)
  do update set level = excluded.level, until = excluded.until, note = excluded.note, granted_by = excluded.granted_by, created_at = now()
  returning id into v_id;
  return v_id;
end $$;


--
-- Name: hours_from_rota(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.hours_from_rota(rid uuid, d date) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;


--
-- Name: hr_alerts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.hr_alerts() RETURNS TABLE(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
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
    ('Health certificate expires', (select c.expires_on from public.person_checks c where c.person_id = p.id and c.item = 'health_check'), true),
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
$$;


--
-- Name: labour_by_department(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.labour_by_department(d_from date, d_to date) RETURNS TABLE(restaurant_id uuid, restaurant text, department_id uuid, department text, section text, people integer, hours numeric, unconfirmed_hours numeric, labour_cost numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
#variable_conflict use_column
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 186 then raise exception 'Choose up to 6 months at a time for departments' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and app.can(id, 'labour', 1)
  ),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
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
                           where h2.restaurant_id = any (array(select id from r)) and h2.work_date between d_from and d_to
                           union
                           select h3.person_id from public.hours h3 join public.people p3 on p3.id = h3.person_id
                           where p3.restaurant_id = any (array(select id from r)) and h3.restaurant_id <> p3.restaurant_id
                             and h3.work_date between d_from and d_to)
  ),
  rated as (
    select hd.*, p.department_id, p.restaurant_id as home,
           pr.hourly_rate, pr.monthly_gross,
           app.seniority(p.start_date, hd.work_date, hd.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / coalesce((hd.j ->> 'salaried_month_hours')::numeric, 173.33)) end as rate_h,
           sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
             over (partition by hd.person_id, hd.wk order by hd.work_date, hd.id) as wtd
    from hd
    join public.people p on p.id = hd.person_id
    left join rp pr on pr.person_id = hd.person_id and hd.work_date >= pr.f and (pr.t is null or hd.work_date < pr.t)
  ),
  hourly as (
    select x.restaurant_id, x.department_id,
           count(distinct x.person_id) filter (where x.hours > 0) as people,
           sum(x.hours) filter (where x.confirmed_by is not null) as hours,
           coalesce(sum(x.hours) filter (where x.confirmed_by is null), 0) as unconfirmed,
           coalesce(sum(
             case when x.confirmed_by is null or x.rate_h is null then 0 else
               x.rate_h * (
                   case when x.monthly_gross is null or x.restaurant_id <> x.home then x.hours else 0 end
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
  credit as (
    select x.home as restaurant_id, x.department_id, -sum(x.rate_h * x.hours) as cost
    from rated x
    where x.work_date between d_from and d_to and x.home = any (array(select id from r)) and x.restaurant_id <> x.home
      and x.confirmed_by is not null and x.monthly_gross is not null and x.rate_h is not null
    group by 1, 2
  ),
  salaried as (
    select p.restaurant_id, p.department_id,
           sum(pr.monthly_gross * app.seniority(p.start_date, dd.day, (select j from rl)) / app.month_days(dd.day)
               * app.salary_day_factor(p.id, dd.day)) as cost
    from (select g3::date as day from generate_series(d_from, d_to, interval '1 day') g3) dd
    join public.people p on p.restaurant_id = any (array(select id from r))
                        and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
                        and (p.start_date is null or p.start_date <= dd.day) and (p.end_date is null or p.end_date >= dd.day)
    join lateral app.rate_on(p.id, dd.day) pr on pr.monthly_gross is not null
    group by 1, 2
  ),
  absence as (
    select ac.restaurant_id, p.department_id, sum(ac.cost) as cost
    from app.absence_cost(array(select id from r), d_from, d_to) ac join public.people p on p.id = ac.person_id
    group by 1, 2
  ),
  keys as (
    select restaurant_id, department_id from hourly union select restaurant_id, department_id from salaried
    union select restaurant_id, department_id from absence union select restaurant_id, department_id from credit
  )
  select r.id, r.name, k.department_id, coalesce(d.name, 'No department'), d.section,
         coalesce(h.people, 0)::int, coalesce(h.hours, 0), coalesce(h.unconfirmed, 0),
         case when r.pay then round((coalesce(h.cost, 0) + coalesce(s.cost, 0) + coalesce(a.cost, 0) + coalesce(c.cost, 0))
                                    * (1 + (select contrib from g) / 100), 0) end
  from keys k
  join r on r.id = k.restaurant_id
  left join public.departments d on d.id = k.department_id
  left join hourly h on h.restaurant_id = k.restaurant_id and h.department_id is not distinct from k.department_id
  left join salaried s on s.restaurant_id = k.restaurant_id and s.department_id is not distinct from k.department_id
  left join absence a on a.restaurant_id = k.restaurant_id and a.department_id is not distinct from k.department_id
  left join credit c on c.restaurant_id = k.restaurant_id and c.department_id is not distinct from k.department_id
  order by r.name, d.section nulls last, d.sort_order nulls last, d.name;
end $$;


--
-- Name: leave_left(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.leave_left(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with c as (select app.carry_in(pid, yr) as carry),
  early as (select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr)), 0) as used
            from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
              and q.start_date <= make_date(yr, 6, 30) and q.end_date >= make_date(yr, 1, 1))
  select app.leave_base(pid, yr)
       + (select case when (now() at time zone 'Europe/Belgrade')::date <= make_date(yr, 6, 30) then c.carry
                      else least(c.carry, (select used from early)) end from c)
$$;


--
-- Name: leave_left_many(uuid[], integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.leave_left_many(pids uuid[], yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer) RETURNS TABLE(person_id uuid, days_left numeric)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select p.pid, public.leave_left(p.pid, yr) from unnest(pids[1:500]) as p(pid)
$$;


--
-- Name: link_me(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.link_me() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare em text;
begin
  select email into em from auth.users where id = auth.uid() and email_confirmed_at is not null;
  if em is null then return; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set user_id = auth.uid()
   where user_id is null and lower(trim(email)) = lower(trim(em))
     and not exists (select 1 from public.people where user_id = auth.uid());
  perform set_config('app.linking', 'off', true);
end $$;


--
-- Name: loans(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.loans() RETURNS TABLE(id uuid, person_id uuid, full_name text, home text, role public.app_role, restaurant text, valid_from date, valid_until date)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select ra.id, p.id, p.full_name, home.name, ra.role, there.name, ra.valid_from, ra.valid_until
  from public.role_assignments ra
  join public.people p on p.id = ra.person_id
  join public.restaurants home on home.id = p.restaurant_id
  join public.restaurants there on there.id = ra.restaurant_id
  where ra.valid_until is not null and ra.valid_until >= (now() at time zone 'Europe/Belgrade')::date - 31
    and (app.is_group_hr() or app.is_owner() or app.can(p.restaurant_id, 'hr_records', 2) or app.can(ra.restaurant_id, 'hr_records', 2))
  order by ra.valid_until desc, p.full_name
$$;


--
-- Name: login_allowed(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.login_allowed(ip text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare k text := coalesce(nullif(trim(ip), ''), 'unknown'); n int;
begin
  select count(*) into n from app.login_attempts where login_attempts.ip = k and at > now() - interval '15 minutes';
  if n >= 30 then return false; end if;
  insert into app.login_attempts (ip) values (k);
  return true;
end $$;


--
-- Name: login_restaurants(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.login_restaurants() RETURNS TABLE(code text, name text, slug text, location text, theme jsonb)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select code, name, slug, location, theme from public.restaurants where active and kind = 'restaurant' order by name
$$;


--
-- Name: login_succeeded(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.login_succeeded(ip text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  delete from app.login_attempts a
   where a.ctid = (select b.ctid from app.login_attempts b where b.ip = coalesce(nullif(trim(ip), ''), 'unknown') order by b.at desc limit 1)
$$;


--
-- Name: mark_no_show(uuid, uuid, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare sh record; hid uuid;
begin
  if not (app.can(rid, 'hours', 2) or app.is_shift_lead(rid)) then
    raise exception 'Only a manager or the shift lead can mark a no-show' using errcode = '42501';
  end if;
  if pid = app.me() then raise exception 'Someone else marks your own no-show' using errcode = '42501'; end if;
  if app.week_locked(rid, day) then raise exception 'The week of % is locked', to_char(day, 'DD.MM.YYYY') using errcode = '42501'; end if;
  if exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid) then
    raise exception 'This person clocked in that day' using errcode = '23514';
  end if;
  select * into sh from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = day and s.kind = 'work'
   order by s.start_at limit 1;
  if sh is null then raise exception 'This person has no shift that day' using errcode = '23514'; end if;
  select id into hid from public.hours where person_id = pid and work_date = day and start_at = sh.start_at;
  if hid is null then
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
    values (rid, pid, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), 'rota', true, nullif(trim(why), ''))
    returning id into hid;
  else
    update public.hours set no_show = true, note = coalesce(nullif(trim(why), ''), note) where id = hid;
  end if;
  return hid;
end $$;


--
-- Name: mark_notifications_read(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_notifications_read(ids uuid[]) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  update public.notifications set read_at = now()
   where person_id = app.me() and read_at is null and (ids is null or id = any (ids))
$$;


--
-- Name: my_access(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_access(rid uuid) RETURNS TABLE(area text, level smallint)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select a, app.access(rid, a)
  from unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                    'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
$$;


--
-- Name: my_access_all(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_access_all() RETURNS TABLE(restaurant_id uuid, area text, level smallint)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select r.id, a, app.access(r.id, a)
  from public.restaurants r,
       unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay',
                    'hr_records', 'payroll', 'control_centre', 'group', 'access']) a
  where r.active and app.is_member(r.id) and app.access(r.id, a) > 0
$$;


--
-- Name: my_data(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_data() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: payroll_month(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.payroll_month(rid uuid, month date) RETURNS TABLE(person_id uuid, full_name text, employment_type text, start_date date, seniority_years integer, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, holiday_hours numeric, overtime_hours numeric, unconfirmed_hours numeric, leave_days integer, paid_leave_days integer, sick_days integer, unpaid_days integer, cost numeric, employer text, employer_pib text, employer_id uuid, contract_type text, person_code text, hours_elsewhere numeric, pending_rate boolean, sick_fund_days integer, injury_days integer, above_contract_hours numeric, long_days integer, long_weeks integer, closed boolean)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
declare snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  select s.rows_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = date_trunc('month', payroll_month.month)::date;
  if snap is not null then
    return query select x.*, true from jsonb_populate_recordset(null::app.payroll_row, snap) x order by x.full_name;
  else
    return query select x.*, false from app.payroll_month_live(rid, payroll_month.month) x;
  end if;
end $$;


--
-- Name: pin_login(text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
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
  if sp.must_change and sp.set_at < now() - interval '7 days' then
    return jsonb_build_object('status', 'expired');          -- a PIN set by someone else works for 7 days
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
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid, 'pin_set_by', sp.set_by, 'pin_set_at', sp.set_at));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'email', (select email from auth.users where id = p.user_id));
end $_$;


--
-- Name: pin_status(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.pin_status(rid uuid) RETURNS TABLE(person_id uuid, has_pin boolean, locked boolean, set_at timestamp with time zone)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select p.id, sp.person_id is not null, coalesce(sp.locked_until > now(), false), sp.set_at
  from public.people p left join public.staff_pins sp on sp.person_id = p.id
  where p.restaurant_id = rid and (app.can(rid, 'rota_edit', 2) or app.can(rid, 'hr_records', 1))
$$;


--
-- Name: push_public_key(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.push_public_key() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select vapid->>'publicRaw' from app.push_config limit 1
$$;


--
-- Name: push_token_ok(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.push_token_ok(t text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from app.push_config where token = t)
$$;


--
-- Name: push_vapid(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.push_vapid() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select vapid from app.push_config limit 1
$$;


--
-- Name: remove_extra_access(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.remove_extra_access(p_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare x public.access_extras;
begin
  select * into x from public.access_extras where id = p_id;
  if not found then return; end if;
  if x.person_id = app.me() then raise exception 'You can''t change your own access.' using errcode = '42501'; end if;
  if not (app.can(x.restaurant_id, 'access', 1) or app.is_ceo()) then raise exception 'Only HR, the CEO or an Owner can remove extra access.' using errcode = '42501'; end if;
  if app.person_rank(x.granted_by) > app.my_rank(x.restaurant_id) and not app.is_owner() then
    raise exception 'Someone more senior gave this access; ask them to change it.' using errcode = '42501'; end if;
  delete from public.access_extras where id = p_id;
end $$;


--
-- Name: report(date, date, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric)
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
    from public.restaurants where active and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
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
         c.paid_outs, c.tips_paid_cash
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;


--
-- Name: request_leave_info(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.request_leave_info(req uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
end $$;


--
-- Name: reset_access_presets(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reset_access_presets() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not app.is_owner() then raise exception 'Only an Owner can change the access presets.' using errcode = '42501'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  select app.me(), 'access_presets', role || ':' || area, 'UPDATE', jsonb_build_object('level', level),
         jsonb_build_object('level', app.access_default(role, area), 'reset', true)
  from public.access_presets where level <> app.access_default(role, area);
  update public.access_presets set level = app.access_default(role, area), updated_by = app.me(), updated_at = now()
  where level <> app.access_default(role, area);
end $$;


--
-- Name: rota_plan(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rota_plan(rid uuid, week date) RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    AS $$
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
    select s.work_date as day, s.person_id, p.restaurant_id as home,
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
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  wt as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  pl as (
    select wt.day, sum(wt.h) as hours, count(distinct wt.person_id)::int as heads,
           sum(coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null or wt.home <> rid then wt.h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + greatest(0, least(wt.h, wt.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40)))
                   * (coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100
                      + case when wt.monthly_gross is not null then 1 else 0 end))) as hourly_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(p.start_date, d.day, (select j from ok)) / extract(day from (date_trunc('month', d.day) + interval '1 month - 1 day'))) as cost
    from d join public.people p on p.restaurant_id = rid
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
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


--
-- Name: rota_warnings(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rota_warnings(rid uuid, week date) RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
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
     from prot group by person_id having sum(h) > 40
   union all
   select person_id, min(full_name), null::date, format('%s h this week; the contract is %s h', round(sum(h), 1), round(min(week_hours), 1))
     from s where week_hours is not null group by person_id having sum(h) > min(week_hours))
$$;


--
-- Name: save_push_subscription(text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  insert into public.push_subscriptions (person_id, endpoint, p256dh, auth, lang)
  values (app.me(), p_endpoint, p_p256dh, p_auth, case when p_lang = 'sr' then 'sr' else 'en' end)
  on conflict (endpoint) do update set person_id = excluded.person_id, p256dh = excluded.p256dh, auth = excluded.auth,
                                       lang = excluded.lang, created_at = now();
end $$;


--
-- Name: set_access_preset(text, text, smallint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_access_preset(p_role text, p_area text, p_level smallint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not app.is_owner() then raise exception 'Only an Owner can change the access presets.' using errcode = '42501'; end if;
  if p_area = 'own' or p_role = 'owner' then raise exception 'This one always stays Full.' using errcode = '22023'; end if;
  if p_level is null or p_level not between 0 and 2 then raise exception 'Unknown level or area.' using errcode = '22023'; end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  select app.me(), 'access_presets', role || ':' || area, 'UPDATE', jsonb_build_object('level', level), jsonb_build_object('level', p_level)
  from public.access_presets where role = p_role and area = p_area and level <> p_level;
  update public.access_presets set level = p_level, updated_by = app.me(), updated_at = now()
  where role = p_role and area = p_area;
  if not found then raise exception 'Unknown level or area.' using errcode = '22023'; end if;
end $$;


--
-- Name: set_card_terminals(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_card_terminals(rid uuid, names text[]) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare clean text[];
begin
  if not app.can(rid, 'payroll', 2) then raise exception 'Only the GM or HR can set card terminals' using errcode = '42501'; end if;
  select coalesce(array_agg(x.n order by x.o), '{}') into clean
    from (select trim(n) as n, min(o) as o from unnest(names) with ordinality u(n, o) where trim(n) <> '' group by trim(n)) x;
  if cardinality(clean) > 8 then raise exception 'Up to 8 terminals' using errcode = '22023'; end if;
  update public.restaurants set card_terminals = clean where id = rid;
  return clean;
end $$;


--
-- Name: set_my_photo(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_my_photo(p_path text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
declare pid uuid := app.me(); old text;
begin
  if pid is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if p_path is not null and p_path !~ ('^' || pid::text || '/[A-Za-z0-9._-]+$') then
    raise exception 'That photo is not yours' using errcode = '42501';
  end if;
  if p_path is not null and to_regclass('storage.objects') is not null
     and not exists (select 1 from storage.objects where bucket_id = 'profile-photos' and name = p_path) then
    raise exception 'Upload the photo first' using errcode = '22023';
  end if;
  select photo_path into old from public.people where id = pid;
  perform set_config('app.linking', 'on', true);
  update public.people set photo_path = p_path where id = pid;
  perform set_config('app.linking', 'off', true);
  return old;   -- the page removes the old file
end $_$;


--
-- Name: set_pin(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_pin(pid uuid, pin text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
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
end $_$;


--
-- Name: set_push_vapid(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_push_vapid(k jsonb) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with u as (update app.push_config set vapid = k where vapid is null returning 1) select exists (select 1 from u)
$$;


--
-- Name: set_restaurant_design(uuid, jsonb, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_restaurant_design(rid uuid, p_theme jsonb, p_location text, p_company text DEFAULT NULL::text, p_pib text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
begin
  if not app.is_owner() then
    raise exception 'Only an Owner can change a restaurant''s design' using errcode = '42501';
  end if;
  if not app.theme_ok(coalesce(p_theme, '{}'::jsonb)) then
    raise exception 'This design has a value that is not allowed' using errcode = '22023';
  end if;
  if p_pib is not null and p_pib !~ '^[0-9]{9}$' then
    raise exception 'PIB must be 9 digits' using errcode = '22023';
  end if;
  update public.restaurants set theme = p_theme, location = nullif(trim(p_location), ''),
         company_name = nullif(trim(p_company), ''), pib = nullif(trim(p_pib), '')
  where id = rid;
end $_$;


--
-- Name: set_restaurant_location(uuid, numeric, numeric, numeric, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer DEFAULT NULL::integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not app.can(rid, 'hr_records', 2) then raise exception 'Only the GM or HR can set the restaurant location' using errcode = '42501'; end if;
  if coalesce(acc, 9999) > 100 then
    raise exception 'The location is too rough (about % m). Step near a window or outside the entrance and try again', round(coalesce(acc, 0))
      using errcode = 'P0001';
  end if;
  update public.restaurants set latitude = round(lat, 6), longitude = round(lng, 6),
         clock_radius_m = coalesce(radius, clock_radius_m)
   where id = rid;
end $$;


--
-- Name: set_standard_float(uuid, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_standard_float(rid uuid, amount numeric) RETURNS numeric
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not app.can(rid, 'payroll', 2) then raise exception 'Only the GM or HR can set the float' using errcode = '42501'; end if;
  if amount is not null and (amount = 'NaN'::numeric or amount < 0) then raise exception 'The float cannot be below zero' using errcode = '22023'; end if;
  update public.restaurants set standard_float = amount where id = rid;
  return amount;
end $$;


--
-- Name: start_login_reset(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.start_login_reset(pid uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
end $$;


--
-- Name: team_rota(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.team_rota(rid uuid, week date) RETURNS TABLE(person_id uuid, full_name text, department text, job_title text, work_date date, start_at timestamp without time zone, end_at timestamp without time zone)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with w0 as (select week - (extract(isodow from week)::int - 1) as wk)
  select s.person_id, p.full_name, d.name, coalesce(s.job_title, p.job_title), s.work_date, s.start_at, s.end_at
  from w0, public.shifts s
  join public.people p on p.id = s.person_id
  left join public.departments d on d.id = coalesce(s.department_id, p.department_id)
  where s.restaurant_id = rid and s.kind = 'work' and s.work_date between w0.wk and w0.wk + 6
    and app.is_member(rid)
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = w0.wk and w.status <> 'draft')
  order by d.sort_order nulls last, d.name, p.full_name, s.work_date, s.start_at
$$;


--
-- Name: transfer_person(uuid, uuid, uuid, date, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) RETURNS void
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
  update public.people set restaurant_id = new_rid, department_id = new_dep,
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


--
-- Name: update_my_details(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_my_details(p_phone text, p_email text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
declare
  pid uuid := app.me();
  old_email text;
  ph text := nullif(regexp_replace(trim(coalesce(p_phone, '')), '\s+', ' ', 'g'), '');
  em text := nullif(lower(trim(coalesce(p_email, ''))), '');
begin
  if pid is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if ph is not null and (ph !~ '^\+?[0-9 ()/-]{6,24}$' or length(regexp_replace(ph, '\D', '', 'g')) < 6) then
    raise exception 'That phone number does not look right. Use digits, for example +381 64 123 4567' using errcode = '22023';
  end if;
  if em is not null and (length(em) > 120 or em !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$') then
    raise exception 'That email address does not look right' using errcode = '22023';
  end if;
  select email into old_email from public.people where id = pid;
  if em is distinct from lower(old_email) then
    if app.person_rank(pid) > 0 then
      raise exception 'You sign in with your email, so HR changes it for you' using errcode = '42501';
    end if;
    if em like '%@pin.lafayette.rs' or em like '%.invalid' then
      raise exception 'That email address cannot be used' using errcode = '22023';
    end if;
    if em is not null and exists (select 1 from public.people where lower(email) = em and id <> pid) then
      raise exception 'Someone else already uses that email address' using errcode = '23505';
    end if;
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set phone = ph, email = case when em is distinct from lower(old_email) then em else email end where id = pid;
  perform set_config('app.linking', 'off', true);
  return jsonb_build_object('phone', ph, 'email', (select email from public.people where id = pid));
end $_$;


--
-- Name: whoami(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.whoami() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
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
$$;


--
-- Name: login_attempts; Type: TABLE; Schema: app; Owner: -
--

CREATE TABLE app.login_attempts (
    ip text NOT NULL,
    at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: push_config; Type: TABLE; Schema: app; Owner: -
--

CREATE TABLE app.push_config (
    id boolean DEFAULT true NOT NULL,
    token text NOT NULL,
    url text NOT NULL,
    vapid jsonb,
    CONSTRAINT push_config_id_check CHECK (id)
);


--
-- Name: access_extras; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.access_extras (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    person_id uuid NOT NULL,
    restaurant_id uuid NOT NULL,
    area text NOT NULL,
    level smallint NOT NULL,
    until date,
    note text,
    granted_by uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT access_extras_area_check CHECK ((area = ANY (ARRAY['rota_view'::text, 'rota_edit'::text, 'hours'::text, 'end_of_day'::text, 'sales'::text, 'labour'::text, 'pay'::text, 'hr_records'::text, 'payroll'::text, 'control_centre'::text, 'group'::text]))),
    CONSTRAINT access_extras_level_check CHECK (((level >= 1) AND (level <= 2))),
    CONSTRAINT access_extras_note_check CHECK ((length(note) <= 300))
);


--
-- Name: access_presets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.access_presets (
    role text NOT NULL,
    area text NOT NULL,
    level smallint NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT access_presets_area_check CHECK ((area = ANY (ARRAY['own'::text, 'rota_view'::text, 'rota_edit'::text, 'hours'::text, 'end_of_day'::text, 'sales'::text, 'labour'::text, 'pay'::text, 'hr_records'::text, 'payroll'::text, 'control_centre'::text, 'group'::text, 'access'::text]))),
    CONSTRAINT access_presets_level_check CHECK (((level >= 0) AND (level <= 2))),
    CONSTRAINT access_presets_role_check CHECK ((role = ANY (ARRAY['staff'::text, 'supervisor'::text, 'manager'::text, 'gm'::text, 'area_manager'::text, 'group_hr'::text, 'ceo'::text, 'owner'::text])))
);


--
-- Name: audit_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_log (
    id bigint NOT NULL,
    at timestamp with time zone DEFAULT now() NOT NULL,
    actor_user uuid DEFAULT auth.uid(),
    actor uuid,
    table_name text NOT NULL,
    row_id text,
    action text NOT NULL,
    old_row jsonb,
    new_row jsonb
);

ALTER TABLE ONLY public.audit_log FORCE ROW LEVEL SECURITY;


--
-- Name: audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.audit_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: clock_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.clock_entries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    work_date date NOT NULL,
    in_at timestamp with time zone DEFAULT now() NOT NULL,
    in_distance_m integer NOT NULL,
    in_accuracy_m integer,
    out_at timestamp with time zone,
    out_distance_m integer,
    out_accuracy_m integer,
    hours_id uuid,
    CONSTRAINT clock_entries_check CHECK (((out_at IS NULL) OR (out_at > in_at)))
);

ALTER TABLE ONLY public.clock_entries FORCE ROW LEVEL SECURITY;


--
-- Name: people; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.people (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    restaurant_id uuid NOT NULL,
    department_id uuid,
    full_name text NOT NULL,
    email text,
    phone text,
    employment_type text DEFAULT 'employee'::text NOT NULL,
    start_date date,
    end_date date,
    annual_leave_days numeric(5,1),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    contract_type text DEFAULT 'indefinite'::text NOT NULL,
    contract_end date,
    probation_end date,
    date_of_birth date,
    no_nights_until date,
    job_title text,
    photo_path text,
    work_days smallint[] DEFAULT '{1,2,3,4,5}'::smallint[] NOT NULL,
    employer_id uuid,
    start_override text,
    start_override_by uuid,
    start_override_at timestamp with time zone,
    off_rota boolean DEFAULT false NOT NULL,
    week_hours numeric(4,1),
    shift_lead boolean DEFAULT false NOT NULL,
    is_system boolean DEFAULT false NOT NULL,
    CONSTRAINT people_contract_type_ok CHECK ((contract_type = ANY (ARRAY['indefinite'::text, 'fixed_term'::text, 'temporary'::text, 'student'::text, 'supplementary'::text, 'part_time'::text]))),
    CONSTRAINT people_dates_ok CHECK (((end_date IS NULL) OR (start_date IS NULL) OR (end_date >= start_date))),
    CONSTRAINT people_employment_type_check CHECK ((employment_type = ANY (ARRAY['employee'::text, 'casual'::text]))),
    CONSTRAINT people_job_title_check CHECK (((job_title IS NULL) OR ((length(TRIM(BOTH FROM job_title)) >= 1) AND (length(TRIM(BOTH FROM job_title)) <= 60)))),
    CONSTRAINT people_photo_path_check CHECK (((photo_path IS NULL) OR (((length(photo_path) >= 10) AND (length(photo_path) <= 200)) AND (photo_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]+$'::text)))),
    CONSTRAINT people_week_hours_range CHECK (((week_hours IS NULL) OR ((week_hours >= (1)::numeric) AND (week_hours <= (40)::numeric)))),
    CONSTRAINT people_work_days_ok CHECK ((((cardinality(work_days) >= 1) AND (cardinality(work_days) <= 7)) AND (work_days <@ '{1,2,3,4,5,6,7}'::smallint[])))
);

ALTER TABLE ONLY public.people FORCE ROW LEVEL SECURITY;


--
-- Name: colleagues; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.colleagues AS
 SELECT id,
    restaurant_id,
    full_name,
    department_id
   FROM public.people p
  WHERE (app.is_member(restaurant_id) AND ((end_date IS NULL) OR (end_date >= ((now() AT TIME ZONE 'Europe/Belgrade'::text))::date)));


--
-- Name: companies; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.companies (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    pib text,
    mb text,
    address text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT companies_address_check CHECK (((address IS NULL) OR (length(address) <= 200))),
    CONSTRAINT companies_mb_check CHECK (((mb IS NULL) OR (mb ~ '^[0-9]{8}$'::text))),
    CONSTRAINT companies_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 2) AND (length(TRIM(BOTH FROM name)) <= 120))),
    CONSTRAINT companies_pib_check CHECK (((pib IS NULL) OR (pib ~ '^[0-9]{9}$'::text)))
);


--
-- Name: daily_closes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.daily_closes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    business_date date NOT NULL,
    net_sales numeric(14,2) DEFAULT 0 NOT NULL,
    covers integer DEFAULT 0 NOT NULL,
    voids numeric(14,2) DEFAULT 0 NOT NULL,
    discounts numeric(14,2) DEFAULT 0 NOT NULL,
    comps numeric(14,2) DEFAULT 0 NOT NULL,
    refunds numeric(14,2) DEFAULT 0 NOT NULL,
    cash_expected numeric(14,2) DEFAULT 0 NOT NULL,
    cash_counted numeric(14,2) DEFAULT 0 NOT NULL,
    diff_reason text,
    witness_id uuid,
    report_file text,
    notes text,
    closed_by uuid NOT NULL,
    closed_at timestamp with time zone DEFAULT now() NOT NULL,
    gross_sales numeric(14,2),
    card_payments numeric(14,2) DEFAULT 0 NOT NULL,
    card_terminal numeric(14,2),
    card_diff_reason text,
    other_payments numeric(14,2) DEFAULT 0 NOT NULL,
    cash_tips numeric(14,2) DEFAULT 0 NOT NULL,
    card_tips numeric(14,2) DEFAULT 0 NOT NULL,
    note_service text,
    note_kitchen text,
    note_staff text,
    note_maintenance text,
    note_incidents text,
    vat_20 numeric(14,2) DEFAULT 0 NOT NULL,
    vat_10 numeric(14,2) DEFAULT 0 NOT NULL,
    float_amount numeric(14,2) DEFAULT 0 NOT NULL,
    paid_outs numeric(14,2) DEFAULT 0 NOT NULL,
    paid_out_reason text,
    tips_paid_cash numeric(14,2) DEFAULT 0 NOT NULL,
    terminals jsonb,
    z_number text,
    void_approver_id uuid,
    void_reason text,
    edited_by uuid,
    edited_at timestamp with time zone,
    sales_ex_vat numeric(14,2) GENERATED ALWAYS AS (((net_sales - vat_20) - vat_10)) STORED,
    cash_diff numeric(14,2) GENERATED ALWAYS AS (((cash_counted - float_amount) - ((cash_expected - paid_outs) - tips_paid_cash))) STORED,
    float_reason text,
    paid_out_approver_id uuid,
    card_diff numeric(14,2) GENERATED ALWAYS AS (((card_terminal - card_payments) - card_tips)) STORED,
    CONSTRAINT daily_closes_amounts_ok CHECK (((net_sales >= (0)::numeric) AND (covers >= 0) AND (voids >= (0)::numeric) AND (discounts >= (0)::numeric) AND (comps >= (0)::numeric) AND (refunds >= (0)::numeric) AND (cash_expected >= (0)::numeric) AND (cash_counted >= (0)::numeric) AND (card_payments >= (0)::numeric) AND (other_payments >= (0)::numeric) AND (COALESCE(card_terminal, (0)::numeric) >= (0)::numeric) AND (COALESCE(gross_sales, (0)::numeric) >= (0)::numeric) AND (cash_tips >= (0)::numeric) AND (card_tips >= (0)::numeric))),
    CONSTRAINT daily_closes_cash_diff_reason CHECK (((cash_diff = (0)::numeric) OR ((COALESCE(TRIM(BOTH FROM diff_reason), ''::text) <> ''::text) AND (witness_id IS NOT NULL) AND (witness_id <> closed_by)))),
    CONSTRAINT daily_closes_money_ok CHECK (((vat_20 >= (0)::numeric) AND (vat_10 >= (0)::numeric) AND ((vat_20 + vat_10) <= net_sales) AND (float_amount >= (0)::numeric) AND (paid_outs >= (0)::numeric) AND (tips_paid_cash >= (0)::numeric) AND ((paid_outs = (0)::numeric) OR (COALESCE(TRIM(BOTH FROM paid_out_reason), ''::text) <> ''::text))))
);

ALTER TABLE ONLY public.daily_closes FORCE ROW LEVEL SECURITY;


--
-- Name: departments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.departments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    section text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    CONSTRAINT departments_section_check CHECK ((section = ANY (ARRAY['FOH'::text, 'BOH'::text])))
);

ALTER TABLE ONLY public.departments FORCE ROW LEVEL SECURITY;


--
-- Name: forecast_overrides; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.forecast_overrides (
    restaurant_id uuid NOT NULL,
    day date NOT NULL,
    sales numeric(14,2),
    covers integer,
    note text,
    set_by uuid,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT forecast_overrides_check CHECK (((sales IS NOT NULL) OR (covers IS NOT NULL))),
    CONSTRAINT forecast_overrides_covers_check CHECK ((covers >= 0)),
    CONSTRAINT forecast_overrides_sales_check CHECK ((sales >= (0)::numeric))
);

ALTER TABLE ONLY public.forecast_overrides FORCE ROW LEVEL SECURITY;


--
-- Name: group_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_settings (
    id boolean DEFAULT true NOT NULL,
    group_name text DEFAULT 'Group'::text NOT NULL,
    rules_on boolean DEFAULT true NOT NULL,
    rule_pack text DEFAULT 'RS'::text NOT NULL,
    employer_contrib_pct numeric(5,2) DEFAULT 15.15 NOT NULL,
    labour_target_pct numeric(5,2) DEFAULT 28 NOT NULL,
    void_approval_limit numeric(14,2) DEFAULT 5000 NOT NULL,
    paid_out_limit numeric(14,2) DEFAULT 5000 NOT NULL,
    starter_checks_from date DEFAULT '2026-12-01'::date NOT NULL,
    payroll_cutoff_day integer DEFAULT 5 NOT NULL,
    CONSTRAINT group_settings_cutoff_ok CHECK (((payroll_cutoff_day >= 1) AND (payroll_cutoff_day <= 28))),
    CONSTRAINT group_settings_id_check CHECK (id)
);

ALTER TABLE ONLY public.group_settings FORCE ROW LEVEL SECURITY;


--
-- Name: COLUMN group_settings.employer_contrib_pct; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.group_settings.employer_contrib_pct IS 'Employer social contributions on gross pay, % (2026: pension 10 + health 5.15). Confirm with the payroll provider.';


--
-- Name: COLUMN group_settings.void_approval_limit; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.group_settings.void_approval_limit IS 'Voids plus comps above this (RSD, per night) need a named approver and a reason on the close.';


--
-- Name: hours_detail; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.hours_detail WITH (security_invoker='true') AS
 SELECT id,
    restaurant_id,
    person_id,
    work_date,
        CASE
            WHEN no_show THEN (0)::numeric
            ELSE (calc_hours)::numeric
        END AS hours,
        CASE
            WHEN no_show THEN (0)::numeric
            ELSE (calc_night)::numeric
        END AS night_hours,
        CASE
            WHEN no_show THEN (0)::numeric
            ELSE (calc_holiday)::numeric
        END AS holiday_hours,
    source,
    confirmed_by,
    week_approved_by,
    no_show
   FROM public.hours h;


--
-- Name: hours_weekly; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.hours_weekly WITH (security_invoker='true') AS
 SELECT restaurant_id,
    person_id,
    (work_date - ((EXTRACT(isodow FROM work_date))::integer - 1)) AS week_start,
    sum(hours) AS hours,
    sum(night_hours) AS night_hours,
    sum(holiday_hours) AS holiday_hours,
    GREATEST((0)::numeric, (sum(hours) - COALESCE(((app.rules(restaurant_id) ->> 'week_hours'::text))::numeric, (40)::numeric))) AS overtime_hours
   FROM public.hours_detail
  GROUP BY restaurant_id, person_id, (work_date - ((EXTRACT(isodow FROM work_date))::integer - 1));


--
-- Name: leave_balances; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.leave_balances (
    person_id uuid NOT NULL,
    year integer NOT NULL,
    carry_days numeric(5,1) NOT NULL,
    set_by uuid,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT leave_balances_carry_days_check CHECK (((carry_days >= (0)::numeric) AND (carry_days <= (60)::numeric))),
    CONSTRAINT leave_balances_year_check CHECK (((year >= 2020) AND (year <= 2100)))
);


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notifications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    person_id uuid NOT NULL,
    kind text NOT NULL,
    ref text DEFAULT ''::text NOT NULL,
    title_en text NOT NULL,
    body_en text NOT NULL,
    title_sr text NOT NULL,
    body_sr text NOT NULL,
    url text DEFAULT '#/'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    read_at timestamp with time zone,
    push_state text DEFAULT 'waiting'::text NOT NULL,
    pushed_at timestamp with time zone,
    CONSTRAINT notifications_push_state_check CHECK ((push_state = ANY (ARRAY['waiting'::text, 'sending'::text, 'sent'::text, 'none'::text, 'failed'::text])))
);


--
-- Name: open_shifts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.open_shifts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    department_id uuid,
    work_date date NOT NULL,
    start_at timestamp without time zone NOT NULL,
    end_at timestamp without time zone NOT NULL,
    break_min integer DEFAULT 0 NOT NULL,
    job_title text,
    from_person uuid,
    reason text,
    filled_by uuid,
    filled_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: pay_changes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_changes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    kind text NOT NULL,
    amount numeric(12,2) NOT NULL,
    effective_date date NOT NULL,
    note text,
    status text DEFAULT 'pending'::text NOT NULL,
    requested_by uuid NOT NULL,
    decided_by uuid,
    decided_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    decision_ref text,
    consent boolean DEFAULT false NOT NULL,
    monthly_installment numeric(12,2),
    CONSTRAINT pay_changes_amount_positive CHECK (((amount > (0)::numeric) AND ((monthly_installment IS NULL) OR (monthly_installment > (0)::numeric)))),
    CONSTRAINT pay_changes_check CHECK (((decided_by IS NULL) OR (decided_by <> requested_by))),
    CONSTRAINT pay_changes_kind_check CHECK ((kind = ANY (ARRAY['rate_change'::text, 'advance'::text, 'loan'::text, 'fine'::text, 'deduction'::text, 'bonus'::text, 'settlement'::text]))),
    CONSTRAINT pay_changes_monthly_installment_check CHECK ((monthly_installment > (0)::numeric)),
    CONSTRAINT pay_changes_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'rejected'::text])))
);

ALTER TABLE ONLY public.pay_changes FORCE ROW LEVEL SECURITY;


--
-- Name: pay_rates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_rates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    effective_from date NOT NULL,
    hourly_rate numeric(12,2),
    monthly_gross numeric(12,2),
    set_by uuid,
    set_at timestamp with time zone DEFAULT now(),
    status text DEFAULT 'approved'::text NOT NULL,
    approved_by uuid,
    approved_at timestamp with time zone,
    reason text,
    CONSTRAINT pay_rates_amounts_ok CHECK ((((hourly_rate IS NOT NULL) OR (monthly_gross IS NOT NULL)) AND (COALESCE(hourly_rate, (0)::numeric) >= (0)::numeric) AND (COALESCE(monthly_gross, (0)::numeric) >= (0)::numeric) AND (effective_from >= '2020-01-01'::date))),
    CONSTRAINT pay_rates_status_ok CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'rejected'::text])))
);

ALTER TABLE ONLY public.pay_rates FORCE ROW LEVEL SECURITY;


--
-- Name: payroll_closes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_closes (
    restaurant_id uuid NOT NULL,
    month date NOT NULL,
    closed_by uuid,
    closed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payroll_closes_month_check CHECK ((EXTRACT(day FROM month) = (1)::numeric))
);


--
-- Name: payroll_snapshots; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_snapshots (
    restaurant_id uuid NOT NULL,
    month date NOT NULL,
    rows_json jsonb NOT NULL,
    made_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: person_checks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.person_checks (
    person_id uuid NOT NULL,
    item text NOT NULL,
    done_on date,
    expires_on date,
    note text,
    set_by uuid,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT person_checks_item_check CHECK ((item = ANY (ARRAY['contract_signed'::text, 'croso_registered'::text, 'safety_training'::text, 'health_check'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text, 'equipment_returned'::text, 'parental_consent'::text, 'medical_fitness'::text])))
);

ALTER TABLE ONLY public.person_checks FORCE ROW LEVEL SECURITY;


--
-- Name: positions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.positions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    rank integer DEFAULT 75 NOT NULL,
    CONSTRAINT positions_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 1) AND (length(TRIM(BOTH FROM name)) <= 60))),
    CONSTRAINT positions_rank_check CHECK (((rank >= 1) AND (rank <= 999)))
);


--
-- Name: public_holidays; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.public_holidays (
    country text NOT NULL,
    day date NOT NULL,
    name text NOT NULL
);

ALTER TABLE ONLY public.public_holidays FORCE ROW LEVEL SECURITY;


--
-- Name: push_subscriptions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    person_id uuid NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth text NOT NULL,
    lang text DEFAULT 'en'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_ok_at timestamp with time zone,
    CONSTRAINT push_subscriptions_auth_check CHECK ((length(auth) < 100)),
    CONSTRAINT push_subscriptions_endpoint_check CHECK (((endpoint ~ '^https://'::text) AND (length(endpoint) < 1000))),
    CONSTRAINT push_subscriptions_lang_check CHECK ((lang = ANY (ARRAY['en'::text, 'sr'::text]))),
    CONSTRAINT push_subscriptions_p256dh_check CHECK ((length(p256dh) < 200))
);


--
-- Name: requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    kind text NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    swap_person_id uuid,
    swap_agreed_at timestamp with time zone,
    note text,
    status text DEFAULT 'pending'::text NOT NULL,
    decided_by uuid,
    decided_at timestamp with time zone,
    decline_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    doctor_note boolean DEFAULT false NOT NULL,
    reason text,
    at_work boolean DEFAULT false NOT NULL,
    CONSTRAINT requests_at_work_sick CHECK (((NOT at_work) OR (kind = 'sick'::text))),
    CONSTRAINT requests_check CHECK ((end_date >= start_date)),
    CONSTRAINT requests_check1 CHECK (((kind <> 'swap'::text) OR (swap_person_id IS NOT NULL))),
    CONSTRAINT requests_check2 CHECK (((status <> 'declined'::text) OR (COALESCE(TRIM(BOTH FROM decline_reason), ''::text) <> ''::text))),
    CONSTRAINT requests_check3 CHECK (((decided_by IS NULL) OR (decided_by <> person_id))),
    CONSTRAINT requests_kind_check CHECK ((kind = ANY (ARRAY['day_off'::text, 'annual_leave'::text, 'swap'::text, 'sick'::text, 'paid_leave'::text, 'unpaid_leave'::text, 'maternity'::text]))),
    CONSTRAINT requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'declined'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY public.requests FORCE ROW LEVEL SECURITY;


--
-- Name: restaurant_budgets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.restaurant_budgets (
    restaurant_id uuid NOT NULL,
    month date NOT NULL,
    sales_budget numeric(14,2),
    labour_target_pct numeric(5,2),
    set_by uuid,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT restaurant_budgets_labour_target_pct_check CHECK (((labour_target_pct > (0)::numeric) AND (labour_target_pct < (100)::numeric))),
    CONSTRAINT restaurant_budgets_month_check CHECK ((EXTRACT(day FROM month) = (1)::numeric)),
    CONSTRAINT restaurant_budgets_sales_budget_check CHECK ((sales_budget >= (0)::numeric))
);

ALTER TABLE ONLY public.restaurant_budgets FORCE ROW LEVEL SECURITY;


--
-- Name: restaurants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.restaurants (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    country text DEFAULT 'RS'::text NOT NULL,
    timezone text DEFAULT 'Europe/Belgrade'::text NOT NULL,
    currency text DEFAULT 'RSD'::text NOT NULL,
    pos_type text,
    rules_override boolean,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    latitude numeric(9,6),
    longitude numeric(9,6),
    clock_radius_m integer DEFAULT 50 NOT NULL,
    clock_anywhere boolean DEFAULT false NOT NULL,
    card_terminals text[] DEFAULT '{}'::text[] NOT NULL,
    standard_float numeric(14,2),
    slug text,
    location text,
    theme jsonb DEFAULT '{}'::jsonb NOT NULL,
    company_name text,
    pib text,
    company_id uuid,
    kind text DEFAULT 'restaurant'::text NOT NULL,
    CONSTRAINT restaurants_clock_radius_m_check CHECK (((clock_radius_m >= 20) AND (clock_radius_m <= 500))),
    CONSTRAINT restaurants_kind_ok CHECK ((kind = ANY (ARRAY['restaurant'::text, 'head_office'::text]))),
    CONSTRAINT restaurants_standard_float_check CHECK (((standard_float IS NULL) OR (standard_float >= (0)::numeric)))
);

ALTER TABLE ONLY public.restaurants FORCE ROW LEVEL SECURITY;


--
-- Name: rota_group_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rota_group_members (
    person_id uuid NOT NULL,
    group_id uuid NOT NULL,
    restaurant_id uuid NOT NULL
);


--
-- Name: rota_groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rota_groups (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    department_id uuid NOT NULL,
    name text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    CONSTRAINT rota_groups_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 1) AND (length(TRIM(BOTH FROM name)) <= 40)))
);


--
-- Name: rota_notes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rota_notes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    day date NOT NULL,
    kind text DEFAULT 'info'::text NOT NULL,
    title text NOT NULL,
    detail text,
    department_id uuid,
    created_by uuid DEFAULT app.me(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rota_notes_detail_check CHECK (((detail IS NULL) OR (length(detail) <= 1000))),
    CONSTRAINT rota_notes_kind_check CHECK ((kind = ANY (ARRAY['event'::text, 'vip'::text, 'delivery'::text, 'maintenance'::text, 'training'::text, 'info'::text]))),
    CONSTRAINT rota_notes_title_check CHECK (((length(TRIM(BOTH FROM title)) >= 1) AND (length(TRIM(BOTH FROM title)) <= 120)))
);

ALTER TABLE ONLY public.rota_notes FORCE ROW LEVEL SECURITY;


--
-- Name: rota_weeks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rota_weeks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    week_start date NOT NULL,
    status text DEFAULT 'draft'::text NOT NULL,
    published_at timestamp with time zone,
    published_by uuid,
    locked_at timestamp with time zone,
    locked_by uuid,
    reopen_reason text,
    reopened_by uuid,
    reopened_at timestamp with time zone,
    CONSTRAINT rota_weeks_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'locked'::text]))),
    CONSTRAINT rota_weeks_week_start_check CHECK ((EXTRACT(isodow FROM week_start) = (1)::numeric))
);

ALTER TABLE ONLY public.rota_weeks FORCE ROW LEVEL SECURITY;


--
-- Name: rule_packs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rule_packs (
    code text NOT NULL,
    name text NOT NULL,
    rules jsonb NOT NULL
);

ALTER TABLE ONLY public.rule_packs FORCE ROW LEVEL SECURITY;


--
-- Name: shifts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shifts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    person_id uuid NOT NULL,
    department_id uuid,
    work_date date NOT NULL,
    kind text DEFAULT 'work'::text NOT NULL,
    start_at timestamp without time zone,
    end_at timestamp without time zone,
    break_min integer DEFAULT 0 NOT NULL,
    note text,
    job_title text,
    CONSTRAINT shifts_break_fits CHECK (((kind <> 'work'::text) OR (start_at IS NULL) OR (end_at IS NULL) OR ((break_min >= 0) AND (((break_min)::double precision * '00:01:00'::interval) < (end_at - start_at))))),
    CONSTRAINT shifts_break_min_check CHECK ((break_min >= 0)),
    CONSTRAINT shifts_check CHECK (((kind <> 'work'::text) OR ((start_at IS NOT NULL) AND (end_at IS NOT NULL) AND (end_at > start_at)))),
    CONSTRAINT shifts_job_title_check CHECK (((job_title IS NULL) OR ((length(TRIM(BOTH FROM job_title)) >= 1) AND (length(TRIM(BOTH FROM job_title)) <= 60)))),
    CONSTRAINT shifts_kind_check CHECK ((kind = ANY (ARRAY['work'::text, 'off'::text, 'annual_leave'::text, 'sick'::text])))
);

ALTER TABLE ONLY public.shifts FORCE ROW LEVEL SECURITY;


--
-- Name: COLUMN shifts.break_min; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shifts.break_min IS 'Extra UNPAID break in minutes. The statutory break is paid working time and is not entered.';


--
-- Name: staff_pins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.staff_pins (
    person_id uuid NOT NULL,
    pin_hash text NOT NULL,
    failed integer DEFAULT 0 NOT NULL,
    locked_until timestamp with time zone,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    set_by uuid,
    lock_count integer DEFAULT 0 NOT NULL,
    must_change boolean DEFAULT false NOT NULL
);


--
-- Name: SCHEMA app; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA app TO authenticated;


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION absence_cost(rids uuid[], d_from date, d_to date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.absence_cost(rids uuid[], d_from date, d_to date) FROM PUBLIC;


--
-- Name: FUNCTION annual_leave_days(pid uuid, a date, b date, yr integer); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer) TO authenticated;


--
-- Name: FUNCTION audit(); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.audit() TO authenticated;


--
-- Name: FUNCTION auto_lock_weeks(); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.auto_lock_weeks() FROM PUBLIC;


--
-- Name: FUNCTION back_office(pid uuid, rid uuid); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.back_office(pid uuid, rid uuid) FROM PUBLIC;


--
-- Name: FUNCTION can_ids(p_area text, p_level integer); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.can_ids(p_area text, p_level integer) TO authenticated;


--
-- Name: FUNCTION carry_in(pid uuid, yr integer); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.carry_in(pid uuid, yr integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.carry_in(pid uuid, yr integer) TO authenticated;


--
-- Name: FUNCTION check_annual_leave(rid_req uuid, pid uuid, s date, e date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.check_annual_leave(rid_req uuid, pid uuid, s date, e date) FROM PUBLIC;


--
-- Name: FUNCTION check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean) FROM PUBLIC;


--
-- Name: FUNCTION clock_night_block(pid uuid, rid uuid); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.clock_night_block(pid uuid, rid uuid) FROM PUBLIC;


--
-- Name: FUNCTION distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric) FROM PUBLIC;


--
-- Name: FUNCTION has_role(rid uuid, roles public.app_role[]); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.has_role(rid uuid, roles public.app_role[]) TO authenticated;


--
-- Name: TABLE hours; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.hours TO authenticated;
GRANT ALL ON TABLE public.hours TO service_role;


--
-- Name: FUNCTION hours_figures(s timestamp without time zone, e timestamp without time zone, break_min integer, no_show boolean, rid uuid, OUT hours numeric, OUT night numeric, OUT holiday numeric); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.hours_figures(s timestamp without time zone, e timestamp without time zone, break_min integer, no_show boolean, rid uuid, OUT hours numeric, OUT night numeric, OUT holiday numeric) FROM PUBLIC;


--
-- Name: FUNCTION is_hr(rid uuid); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.is_hr(rid uuid) TO authenticated;


--
-- Name: FUNCTION is_manager(rid uuid); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.is_manager(rid uuid) TO authenticated;


--
-- Name: FUNCTION is_member(rid uuid); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.is_member(rid uuid) TO authenticated;


--
-- Name: FUNCTION is_owner(); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.is_owner() TO authenticated;


--
-- Name: FUNCTION labour(rids uuid[], d_from date, d_to date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.labour(rids uuid[], d_from date, d_to date) FROM PUBLIC;


--
-- Name: FUNCTION leave_base(pid uuid, yr integer); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.leave_base(pid uuid, yr integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.leave_base(pid uuid, yr integer) TO authenticated;


--
-- Name: FUNCTION lock_week(rid uuid, wk date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.lock_week(rid uuid, wk date) FROM PUBLIC;


--
-- Name: FUNCTION me(); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.me() TO authenticated;


--
-- Name: FUNCTION notify(pid uuid, p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.notify(pid uuid, p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text) FROM PUBLIC;


--
-- Name: FUNCTION payroll_month_live(rid uuid, month date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.payroll_month_live(rid uuid, month date) FROM PUBLIC;


--
-- Name: FUNCTION recalc_hours(rids uuid[], d_from date, d_to date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.recalc_hours(rids uuid[], d_from date, d_to date) FROM PUBLIC;


--
-- Name: FUNCTION request_in_locked_week(rid uuid, s date, e date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.request_in_locked_week(rid uuid, s date, e date) FROM PUBLIC;


--
-- Name: TABLE role_assignments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.role_assignments TO authenticated;
GRANT ALL ON TABLE public.role_assignments TO service_role;


--
-- Name: FUNCTION rota_warnings_base(rid uuid, week date); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.rota_warnings_base(rid uuid, week date) FROM PUBLIC;
GRANT ALL ON FUNCTION app.rota_warnings_base(rid uuid, week date) TO service_role;


--
-- Name: FUNCTION rules(rid uuid); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.rules(rid uuid) TO authenticated;


--
-- Name: FUNCTION rules_on(rid uuid); Type: ACL; Schema: app; Owner: -
--

GRANT ALL ON FUNCTION app.rules_on(rid uuid) TO authenticated;


--
-- Name: FUNCTION shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid); Type: ACL; Schema: app; Owner: -
--

REVOKE ALL ON FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid) FROM PUBLIC;


--
-- Name: FUNCTION add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid) TO authenticated;
GRANT ALL ON FUNCTION public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid) TO service_role;


--
-- Name: FUNCTION adoption(d_from date, d_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.adoption(d_from date, d_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.adoption(d_from date, d_to date) TO authenticated;
GRANT ALL ON FUNCTION public.adoption(d_from date, d_to date) TO service_role;


--
-- Name: FUNCTION agree_swap(req uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.agree_swap(req uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.agree_swap(req uuid) TO authenticated;
GRANT ALL ON FUNCTION public.agree_swap(req uuid) TO service_role;


--
-- Name: FUNCTION allow_start(pid uuid, why text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.allow_start(pid uuid, why text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.allow_start(pid uuid, why text) TO authenticated;
GRANT ALL ON FUNCTION public.allow_start(pid uuid, why text) TO service_role;


--
-- Name: FUNCTION anonymise_leavers(years integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.anonymise_leavers(years integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.anonymise_leavers(years integer) TO authenticated;
GRANT ALL ON FUNCTION public.anonymise_leavers(years integer) TO service_role;


--
-- Name: FUNCTION approve_early_start(hid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.approve_early_start(hid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.approve_early_start(hid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.approve_early_start(hid uuid) TO service_role;


--
-- Name: FUNCTION cancel_request(req uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cancel_request(req uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cancel_request(req uuid) TO authenticated;
GRANT ALL ON FUNCTION public.cancel_request(req uuid) TO service_role;


--
-- Name: FUNCTION claim_push_notices(max_n integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_push_notices(max_n integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_push_notices(max_n integer) TO service_role;


--
-- Name: FUNCTION clock(rid uuid, act text, lat numeric, lng numeric, acc numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) TO authenticated;
GRANT ALL ON FUNCTION public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) TO service_role;


--
-- Name: FUNCTION clock_status(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.clock_status() FROM PUBLIC;
GRANT ALL ON FUNCTION public.clock_status() TO authenticated;
GRANT ALL ON FUNCTION public.clock_status() TO service_role;


--
-- Name: FUNCTION close_clock_entry(entry uuid, out_local timestamp without time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) TO authenticated;
GRANT ALL ON FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) TO service_role;


--
-- Name: FUNCTION close_payroll_month(rid uuid, p_month date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.close_payroll_month(rid uuid, p_month date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.close_payroll_month(rid uuid, p_month date) TO authenticated;
GRANT ALL ON FUNCTION public.close_payroll_month(rid uuid, p_month date) TO service_role;


--
-- Name: FUNCTION cover_candidates(oid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cover_candidates(oid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cover_candidates(oid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.cover_candidates(oid uuid) TO service_role;


--
-- Name: FUNCTION cover_recharge(month date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cover_recharge(month date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cover_recharge(month date) TO authenticated;
GRANT ALL ON FUNCTION public.cover_recharge(month date) TO service_role;


--
-- Name: FUNCTION decline_swap(req uuid, why text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.decline_swap(req uuid, why text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.decline_swap(req uuid, why text) TO authenticated;
GRANT ALL ON FUNCTION public.decline_swap(req uuid, why text) TO service_role;


--
-- Name: FUNCTION delete_push_subscription(p_endpoint text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_push_subscription(p_endpoint text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_push_subscription(p_endpoint text) TO authenticated;
GRANT ALL ON FUNCTION public.delete_push_subscription(p_endpoint text) TO service_role;


--
-- Name: FUNCTION fill_open_shift(oid uuid, pid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.fill_open_shift(oid uuid, pid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.fill_open_shift(oid uuid, pid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.fill_open_shift(oid uuid, pid uuid) TO service_role;


--
-- Name: FUNCTION grant_extra_access(p_person uuid, p_rid uuid, p_area text, p_level smallint, p_until date, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.grant_extra_access(p_person uuid, p_rid uuid, p_area text, p_level smallint, p_until date, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.grant_extra_access(p_person uuid, p_rid uuid, p_area text, p_level smallint, p_until date, p_note text) TO service_role;


--
-- Name: FUNCTION hours_from_rota(rid uuid, d date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.hours_from_rota(rid uuid, d date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.hours_from_rota(rid uuid, d date) TO authenticated;
GRANT ALL ON FUNCTION public.hours_from_rota(rid uuid, d date) TO service_role;


--
-- Name: FUNCTION hr_alerts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.hr_alerts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.hr_alerts() TO authenticated;
GRANT ALL ON FUNCTION public.hr_alerts() TO service_role;


--
-- Name: FUNCTION labour_by_department(d_from date, d_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.labour_by_department(d_from date, d_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.labour_by_department(d_from date, d_to date) TO authenticated;
GRANT ALL ON FUNCTION public.labour_by_department(d_from date, d_to date) TO service_role;


--
-- Name: FUNCTION leave_left(pid uuid, yr integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.leave_left(pid uuid, yr integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.leave_left(pid uuid, yr integer) TO authenticated;
GRANT ALL ON FUNCTION public.leave_left(pid uuid, yr integer) TO service_role;


--
-- Name: FUNCTION leave_left_many(pids uuid[], yr integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.leave_left_many(pids uuid[], yr integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.leave_left_many(pids uuid[], yr integer) TO authenticated;
GRANT ALL ON FUNCTION public.leave_left_many(pids uuid[], yr integer) TO service_role;


--
-- Name: FUNCTION link_me(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.link_me() FROM PUBLIC;
GRANT ALL ON FUNCTION public.link_me() TO authenticated;
GRANT ALL ON FUNCTION public.link_me() TO service_role;


--
-- Name: FUNCTION loans(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.loans() FROM PUBLIC;
GRANT ALL ON FUNCTION public.loans() TO authenticated;
GRANT ALL ON FUNCTION public.loans() TO service_role;


--
-- Name: FUNCTION login_allowed(ip text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.login_allowed(ip text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.login_allowed(ip text) TO service_role;


--
-- Name: FUNCTION login_restaurants(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.login_restaurants() TO anon;
GRANT ALL ON FUNCTION public.login_restaurants() TO authenticated;
GRANT ALL ON FUNCTION public.login_restaurants() TO service_role;


--
-- Name: FUNCTION login_succeeded(ip text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.login_succeeded(ip text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.login_succeeded(ip text) TO service_role;


--
-- Name: FUNCTION mark_no_show(pid uuid, rid uuid, day date, why text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text) TO authenticated;
GRANT ALL ON FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text) TO service_role;


--
-- Name: FUNCTION mark_notifications_read(ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.mark_notifications_read(ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.mark_notifications_read(ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.mark_notifications_read(ids uuid[]) TO service_role;


--
-- Name: FUNCTION my_access(rid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_access(rid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_access(rid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.my_access(rid uuid) TO service_role;


--
-- Name: FUNCTION my_access_all(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_access_all() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_access_all() TO authenticated;
GRANT ALL ON FUNCTION public.my_access_all() TO service_role;


--
-- Name: FUNCTION my_data(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_data() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_data() TO authenticated;
GRANT ALL ON FUNCTION public.my_data() TO service_role;


--
-- Name: FUNCTION payroll_month(rid uuid, month date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.payroll_month(rid uuid, month date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.payroll_month(rid uuid, month date) TO authenticated;
GRANT ALL ON FUNCTION public.payroll_month(rid uuid, month date) TO service_role;


--
-- Name: FUNCTION pin_login(rcode text, uname text, upin text, new_pin text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text) TO service_role;


--
-- Name: FUNCTION pin_status(rid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.pin_status(rid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.pin_status(rid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.pin_status(rid uuid) TO service_role;


--
-- Name: FUNCTION push_public_key(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.push_public_key() FROM PUBLIC;
GRANT ALL ON FUNCTION public.push_public_key() TO authenticated;
GRANT ALL ON FUNCTION public.push_public_key() TO service_role;


--
-- Name: FUNCTION push_token_ok(t text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.push_token_ok(t text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.push_token_ok(t text) TO service_role;


--
-- Name: FUNCTION push_vapid(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.push_vapid() FROM PUBLIC;
GRANT ALL ON FUNCTION public.push_vapid() TO service_role;


--
-- Name: FUNCTION remove_extra_access(p_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.remove_extra_access(p_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.remove_extra_access(p_id uuid) TO service_role;


--
-- Name: FUNCTION report(d_from date, d_to date, only_rid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.report(d_from date, d_to date, only_rid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.report(d_from date, d_to date, only_rid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.report(d_from date, d_to date, only_rid uuid) TO service_role;


--
-- Name: FUNCTION request_leave_info(req uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.request_leave_info(req uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.request_leave_info(req uuid) TO authenticated;
GRANT ALL ON FUNCTION public.request_leave_info(req uuid) TO service_role;


--
-- Name: FUNCTION reset_access_presets(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reset_access_presets() FROM PUBLIC;
GRANT ALL ON FUNCTION public.reset_access_presets() TO service_role;


--
-- Name: FUNCTION rota_plan(rid uuid, week date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rota_plan(rid uuid, week date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.rota_plan(rid uuid, week date) TO authenticated;
GRANT ALL ON FUNCTION public.rota_plan(rid uuid, week date) TO service_role;


--
-- Name: FUNCTION rota_warnings(rid uuid, week date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rota_warnings(rid uuid, week date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.rota_warnings(rid uuid, week date) TO authenticated;
GRANT ALL ON FUNCTION public.rota_warnings(rid uuid, week date) TO service_role;


--
-- Name: FUNCTION save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text) TO authenticated;
GRANT ALL ON FUNCTION public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text) TO service_role;


--
-- Name: FUNCTION set_access_preset(p_role text, p_area text, p_level smallint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_access_preset(p_role text, p_area text, p_level smallint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_access_preset(p_role text, p_area text, p_level smallint) TO service_role;


--
-- Name: FUNCTION set_card_terminals(rid uuid, names text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_card_terminals(rid uuid, names text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_card_terminals(rid uuid, names text[]) TO authenticated;
GRANT ALL ON FUNCTION public.set_card_terminals(rid uuid, names text[]) TO service_role;


--
-- Name: FUNCTION set_my_photo(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_my_photo(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_my_photo(p_path text) TO authenticated;
GRANT ALL ON FUNCTION public.set_my_photo(p_path text) TO service_role;


--
-- Name: FUNCTION set_pin(pid uuid, pin text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_pin(pid uuid, pin text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_pin(pid uuid, pin text) TO authenticated;
GRANT ALL ON FUNCTION public.set_pin(pid uuid, pin text) TO service_role;


--
-- Name: FUNCTION set_push_vapid(k jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_push_vapid(k jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_push_vapid(k jsonb) TO service_role;


--
-- Name: FUNCTION set_restaurant_design(rid uuid, p_theme jsonb, p_location text, p_company text, p_pib text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_restaurant_design(rid uuid, p_theme jsonb, p_location text, p_company text, p_pib text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_restaurant_design(rid uuid, p_theme jsonb, p_location text, p_company text, p_pib text) TO authenticated;
GRANT ALL ON FUNCTION public.set_restaurant_design(rid uuid, p_theme jsonb, p_location text, p_company text, p_pib text) TO service_role;


--
-- Name: FUNCTION set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer) TO authenticated;
GRANT ALL ON FUNCTION public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius integer) TO service_role;


--
-- Name: FUNCTION set_standard_float(rid uuid, amount numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_standard_float(rid uuid, amount numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_standard_float(rid uuid, amount numeric) TO authenticated;
GRANT ALL ON FUNCTION public.set_standard_float(rid uuid, amount numeric) TO service_role;


--
-- Name: FUNCTION start_login_reset(pid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.start_login_reset(pid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.start_login_reset(pid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.start_login_reset(pid uuid) TO service_role;


--
-- Name: FUNCTION team_rota(rid uuid, week date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.team_rota(rid uuid, week date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.team_rota(rid uuid, week date) TO authenticated;
GRANT ALL ON FUNCTION public.team_rota(rid uuid, week date) TO service_role;


--
-- Name: FUNCTION transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) TO authenticated;
GRANT ALL ON FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) TO service_role;


--
-- Name: FUNCTION update_my_details(p_phone text, p_email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.update_my_details(p_phone text, p_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.update_my_details(p_phone text, p_email text) TO authenticated;
GRANT ALL ON FUNCTION public.update_my_details(p_phone text, p_email text) TO service_role;


--
-- Name: FUNCTION whoami(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.whoami() FROM PUBLIC;
GRANT ALL ON FUNCTION public.whoami() TO authenticated;
GRANT ALL ON FUNCTION public.whoami() TO service_role;


--
-- Name: TABLE access_extras; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.access_extras TO anon;
GRANT ALL ON TABLE public.access_extras TO authenticated;
GRANT ALL ON TABLE public.access_extras TO service_role;


--
-- Name: TABLE access_presets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.access_presets TO anon;
GRANT ALL ON TABLE public.access_presets TO authenticated;
GRANT ALL ON TABLE public.access_presets TO service_role;


--
-- Name: TABLE audit_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE ON TABLE public.audit_log TO authenticated;
GRANT ALL ON TABLE public.audit_log TO service_role;


--
-- Name: SEQUENCE audit_log_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.audit_log_id_seq TO anon;
GRANT ALL ON SEQUENCE public.audit_log_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.audit_log_id_seq TO service_role;


--
-- Name: TABLE clock_entries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE ON TABLE public.clock_entries TO authenticated;
GRANT ALL ON TABLE public.clock_entries TO service_role;


--
-- Name: TABLE people; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE ON TABLE public.people TO authenticated;
GRANT ALL ON TABLE public.people TO service_role;


--
-- Name: COLUMN people.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.department_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(department_id),UPDATE(department_id) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.full_name; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(full_name),UPDATE(full_name) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.email; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(email),UPDATE(email) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.phone; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(phone),UPDATE(phone) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.employment_type; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(employment_type),UPDATE(employment_type) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.start_date; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(start_date),UPDATE(start_date) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.end_date; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(end_date),UPDATE(end_date) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.annual_leave_days; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(annual_leave_days),UPDATE(annual_leave_days) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.contract_type; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(contract_type),UPDATE(contract_type) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.contract_end; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(contract_end),UPDATE(contract_end) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.probation_end; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(probation_end),UPDATE(probation_end) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.date_of_birth; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(date_of_birth),UPDATE(date_of_birth) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.no_nights_until; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(no_nights_until),UPDATE(no_nights_until) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.job_title; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(job_title),UPDATE(job_title) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.work_days; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(work_days),UPDATE(work_days) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.off_rota; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(off_rota) ON TABLE public.people TO authenticated;


--
-- Name: COLUMN people.shift_lead; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(shift_lead) ON TABLE public.people TO authenticated;


--
-- Name: TABLE colleagues; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.colleagues TO authenticated;
GRANT ALL ON TABLE public.colleagues TO service_role;


--
-- Name: TABLE companies; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.companies TO anon;
GRANT ALL ON TABLE public.companies TO authenticated;
GRANT ALL ON TABLE public.companies TO service_role;


--
-- Name: TABLE daily_closes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.daily_closes TO authenticated;
GRANT ALL ON TABLE public.daily_closes TO service_role;


--
-- Name: TABLE departments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.departments TO authenticated;
GRANT ALL ON TABLE public.departments TO service_role;


--
-- Name: TABLE forecast_overrides; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.forecast_overrides TO authenticated;
GRANT ALL ON TABLE public.forecast_overrides TO service_role;


--
-- Name: TABLE group_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.group_settings TO authenticated;
GRANT ALL ON TABLE public.group_settings TO service_role;


--
-- Name: TABLE hours_detail; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.hours_detail TO authenticated;
GRANT ALL ON TABLE public.hours_detail TO service_role;


--
-- Name: TABLE hours_weekly; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.hours_weekly TO authenticated;
GRANT ALL ON TABLE public.hours_weekly TO service_role;


--
-- Name: TABLE leave_balances; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.leave_balances TO anon;
GRANT ALL ON TABLE public.leave_balances TO authenticated;
GRANT ALL ON TABLE public.leave_balances TO service_role;


--
-- Name: TABLE notifications; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.notifications TO anon;
GRANT ALL ON TABLE public.notifications TO authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;


--
-- Name: TABLE open_shifts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.open_shifts TO anon;
GRANT ALL ON TABLE public.open_shifts TO authenticated;
GRANT ALL ON TABLE public.open_shifts TO service_role;


--
-- Name: TABLE pay_changes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.pay_changes TO authenticated;
GRANT ALL ON TABLE public.pay_changes TO service_role;


--
-- Name: TABLE pay_rates; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.pay_rates TO authenticated;
GRANT ALL ON TABLE public.pay_rates TO service_role;


--
-- Name: TABLE payroll_closes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.payroll_closes TO anon;
GRANT ALL ON TABLE public.payroll_closes TO authenticated;
GRANT ALL ON TABLE public.payroll_closes TO service_role;


--
-- Name: TABLE payroll_snapshots; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.payroll_snapshots TO service_role;


--
-- Name: TABLE person_checks; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.person_checks TO authenticated;
GRANT ALL ON TABLE public.person_checks TO service_role;


--
-- Name: TABLE positions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.positions TO anon;
GRANT ALL ON TABLE public.positions TO authenticated;
GRANT ALL ON TABLE public.positions TO service_role;


--
-- Name: TABLE public_holidays; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.public_holidays TO authenticated;
GRANT ALL ON TABLE public.public_holidays TO service_role;


--
-- Name: TABLE push_subscriptions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.push_subscriptions TO anon;
GRANT ALL ON TABLE public.push_subscriptions TO authenticated;
GRANT ALL ON TABLE public.push_subscriptions TO service_role;


--
-- Name: TABLE requests; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.requests TO authenticated;
GRANT ALL ON TABLE public.requests TO service_role;


--
-- Name: TABLE restaurant_budgets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.restaurant_budgets TO authenticated;
GRANT ALL ON TABLE public.restaurant_budgets TO service_role;


--
-- Name: TABLE restaurants; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.restaurants TO authenticated;
GRANT ALL ON TABLE public.restaurants TO service_role;


--
-- Name: TABLE rota_group_members; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rota_group_members TO anon;
GRANT ALL ON TABLE public.rota_group_members TO authenticated;
GRANT ALL ON TABLE public.rota_group_members TO service_role;


--
-- Name: TABLE rota_groups; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rota_groups TO anon;
GRANT ALL ON TABLE public.rota_groups TO authenticated;
GRANT ALL ON TABLE public.rota_groups TO service_role;


--
-- Name: TABLE rota_notes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rota_notes TO authenticated;
GRANT ALL ON TABLE public.rota_notes TO service_role;


--
-- Name: TABLE rota_weeks; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rota_weeks TO authenticated;
GRANT ALL ON TABLE public.rota_weeks TO service_role;


--
-- Name: TABLE rule_packs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rule_packs TO authenticated;
GRANT ALL ON TABLE public.rule_packs TO service_role;


--
-- Name: TABLE shifts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shifts TO authenticated;
GRANT ALL ON TABLE public.shifts TO service_role;


--
-- Name: TABLE staff_pins; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.staff_pins TO service_role;





-- Rows the migrations added



--
-- Data for Name: companies; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.companies (id, name, pib, mb, address, created_at) VALUES ('99e96167-4e0b-4d00-8307-e370277a40cc', 'Miya, Galerija', NULL, NULL, NULL, '2026-12-16 00:31:59.291566+00');


--
-- Data for Name: restaurants; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.restaurants (id, code, name, country, timezone, currency, pos_type, rules_override, active, created_at, latitude, longitude, clock_radius_m, clock_anywhere, card_terminals, standard_float, slug, location, theme, company_name, pib, company_id, kind) VALUES ('618cd262-9e3e-4ffc-a464-dec76d758e93', 'MIYA-GAL', 'Miya, Galerija', 'RS', 'Europe/Belgrade', 'RSD', NULL, NULL, true, '2026-12-16 00:31:58.997151+00', NULL, NULL, 50, false, '{}', NULL, 'miya', 'Galerija · Belgrade', '{"logo": "/logos/miya.png", "text": "#68789a", "tone": "light", "accent": "#68789a", "header": "#ffffff"}', NULL, NULL, '99e96167-4e0b-4d00-8307-e370277a40cc', 'restaurant');
INSERT INTO public.restaurants (id, code, name, country, timezone, currency, pos_type, rules_override, active, created_at, latitude, longitude, clock_radius_m, clock_anywhere, card_terminals, standard_float, slug, location, theme, company_name, pib, company_id, kind) VALUES ('ad22c303-22f0-449c-bdd8-24c2dfa0cbd4', 'LAF-HO', 'Lafayette head office', 'RS', 'Europe/Belgrade', 'RSD', NULL, NULL, true, '2026-12-16 00:31:59.296377+00', NULL, NULL, 50, false, '{}', NULL, 'head-office', 'Belgrade', '{}', NULL, NULL, NULL, 'head_office');


--
-- Data for Name: departments; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.departments (id, restaurant_id, name, section, sort_order) VALUES ('966ab5f8-cf4d-499b-a4e9-3e7faedafcf2', '618cd262-9e3e-4ffc-a464-dec76d758e93', 'Floor', 'FOH', 1);
INSERT INTO public.departments (id, restaurant_id, name, section, sort_order) VALUES ('44881c05-435f-4bfa-81c5-9eb9673771e8', '618cd262-9e3e-4ffc-a464-dec76d758e93', 'Bar', 'FOH', 2);
INSERT INTO public.departments (id, restaurant_id, name, section, sort_order) VALUES ('02483eae-5075-42e9-b560-e38f11a38a49', '618cd262-9e3e-4ffc-a464-dec76d758e93', 'Kitchen', 'BOH', 3);
INSERT INTO public.departments (id, restaurant_id, name, section, sort_order) VALUES ('50255934-660c-4fe9-8fe9-cc1bf28a7080', '618cd262-9e3e-4ffc-a464-dec76d758e93', 'Stewarding', 'BOH', 4);


--
-- Data for Name: people; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.people (id, user_id, restaurant_id, department_id, full_name, email, phone, employment_type, start_date, end_date, annual_leave_days, created_at, contract_type, contract_end, probation_end, date_of_birth, no_nights_until, job_title, photo_path, work_days, employer_id, start_override, start_override_by, start_override_at, off_rota, week_hours, shift_lead, is_system) VALUES ('426cd540-abdc-45dd-8e43-1c2c0af0b3b0', NULL, 'ad22c303-22f0-449c-bdd8-24c2dfa0cbd4', NULL, 'Automatic check', NULL, NULL, 'employee', '2000-01-01', '2000-01-01', NULL, '2026-12-16 00:31:59.777512+00', 'indefinite', NULL, NULL, NULL, NULL, NULL, NULL, '{1,2,3,4,5}', NULL, NULL, NULL, NULL, true, NULL, false, true);


--
-- Data for Name: access_presets; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'rota_view', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'rota_edit', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'hours', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'end_of_day', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'sales', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'labour', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'pay', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'hr_records', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'payroll', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'control_centre', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'group', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('staff', 'access', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'rota_view', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'rota_edit', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'hours', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'end_of_day', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'sales', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'labour', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'pay', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'hr_records', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'payroll', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'control_centre', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'group', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('supervisor', 'access', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'rota_view', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'rota_edit', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'hours', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'end_of_day', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'sales', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'labour', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'pay', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'hr_records', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'payroll', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'control_centre', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'group', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('manager', 'access', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'rota_view', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'rota_edit', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'hours', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'end_of_day', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'sales', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'labour', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'pay', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'hr_records', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'payroll', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'control_centre', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'group', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'rota_view', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'rota_edit', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'hours', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'end_of_day', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'sales', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'labour', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'pay', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'hr_records', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'payroll', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'control_centre', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'group', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('area_manager', 'access', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'rota_view', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'rota_edit', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'hours', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'end_of_day', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'sales', 0, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'labour', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'pay', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'hr_records', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'payroll', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'control_centre', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'group', 1, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('group_hr', 'access', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'rota_view', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'rota_edit', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'hours', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'end_of_day', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'sales', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'labour', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'pay', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'hr_records', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'payroll', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'control_centre', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'group', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('ceo', 'access', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'own', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'rota_view', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'rota_edit', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'hours', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'end_of_day', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'sales', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'labour', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'pay', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'hr_records', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'payroll', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'control_centre', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'group', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('owner', 'access', 2, NULL, '2026-12-16 00:31:59.037024+00');
INSERT INTO public.access_presets (role, area, level, updated_by, updated_at) VALUES ('gm', 'access', 0, NULL, '2026-12-16 00:31:59.037024+00');


--
-- Data for Name: public_holidays; Type: TABLE DATA; Schema: public; Owner: -
--

INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-01-01', 'New Year');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-01-02', 'New Year');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-01-07', 'Orthodox Christmas');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-02-15', 'Statehood Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-02-16', 'Statehood Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-02-17', 'Statehood Day moved from Sunday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-04-10', 'Orthodox Good Friday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-04-11', 'Holy Saturday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-04-12', 'Orthodox Easter');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-04-13', 'Orthodox Easter Monday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-05-01', 'Labour Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-05-02', 'Labour Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2026-11-11', 'Armistice Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-01-01', 'New Year');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-01-02', 'New Year');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-01-03', 'New Year moved from Sunday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-01-07', 'Orthodox Christmas');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-02-15', 'Statehood Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-02-16', 'Statehood Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-04-14', 'Orthodox Good Friday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-04-15', 'Holy Saturday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-04-16', 'Orthodox Easter');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-04-17', 'Orthodox Easter Monday');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-05-01', 'Labour Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-05-02', 'Labour Day');
INSERT INTO public.public_holidays (country, day, name) VALUES ('RS', '2028-11-11', 'Armistice Day');







SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

SET default_tablespace = '';

--
-- Name: push_config push_config_pkey; Type: CONSTRAINT; Schema: app; Owner: -
--

ALTER TABLE ONLY app.push_config
    ADD CONSTRAINT push_config_pkey PRIMARY KEY (id);


--
-- Name: access_extras access_extras_person_id_restaurant_id_area_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_extras
    ADD CONSTRAINT access_extras_person_id_restaurant_id_area_key UNIQUE (person_id, restaurant_id, area);


--
-- Name: access_extras access_extras_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_extras
    ADD CONSTRAINT access_extras_pkey PRIMARY KEY (id);


--
-- Name: access_presets access_presets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_presets
    ADD CONSTRAINT access_presets_pkey PRIMARY KEY (role, area);


--
-- Name: audit_log audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_log
    ADD CONSTRAINT audit_log_pkey PRIMARY KEY (id);


--
-- Name: clock_entries clock_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_entries
    ADD CONSTRAINT clock_entries_pkey PRIMARY KEY (id);


--
-- Name: companies companies_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.companies
    ADD CONSTRAINT companies_pkey PRIMARY KEY (id);


--
-- Name: daily_closes daily_closes_amounts_not_negative; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.daily_closes
    ADD CONSTRAINT daily_closes_amounts_not_negative CHECK (((COALESCE(gross_sales, (0)::numeric) >= (0)::numeric) AND (card_payments >= (0)::numeric) AND (COALESCE(card_terminal, (0)::numeric) >= (0)::numeric) AND (other_payments >= (0)::numeric) AND (cash_tips >= (0)::numeric) AND (card_tips >= (0)::numeric))) NOT VALID;


--
-- Name: daily_closes daily_closes_card_diff_reason; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.daily_closes
    ADD CONSTRAINT daily_closes_card_diff_reason CHECK (((card_terminal IS NULL) OR (card_terminal = (card_payments + card_tips)) OR (COALESCE(TRIM(BOTH FROM card_diff_reason), ''::text) <> ''::text))) NOT VALID;


--
-- Name: daily_closes daily_closes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_pkey PRIMARY KEY (id);


--
-- Name: daily_closes daily_closes_restaurant_id_business_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_restaurant_id_business_date_key UNIQUE (restaurant_id, business_date);


--
-- Name: daily_closes daily_closes_vat_share; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.daily_closes
    ADD CONSTRAINT daily_closes_vat_share CHECK (((vat_20 <= (round(((net_sales * (20)::numeric) / (120)::numeric), 2) + (1)::numeric)) AND (vat_10 <= (round(((net_sales * (10)::numeric) / (110)::numeric), 2) + (1)::numeric)))) NOT VALID;


--
-- Name: departments departments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.departments
    ADD CONSTRAINT departments_pkey PRIMARY KEY (id);


--
-- Name: departments departments_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.departments
    ADD CONSTRAINT departments_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: forecast_overrides forecast_overrides_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.forecast_overrides
    ADD CONSTRAINT forecast_overrides_pkey PRIMARY KEY (restaurant_id, day);


--
-- Name: group_settings group_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_settings
    ADD CONSTRAINT group_settings_pkey PRIMARY KEY (id);


--
-- Name: hours hours_person_id_work_date_start_at_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_person_id_work_date_start_at_key UNIQUE (person_id, work_date, start_at);


--
-- Name: hours hours_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_pkey PRIMARY KEY (id);


--
-- Name: leave_balances leave_balances_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_pkey PRIMARY KEY (person_id, year);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: open_shifts open_shifts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.open_shifts
    ADD CONSTRAINT open_shifts_pkey PRIMARY KEY (id);


--
-- Name: pay_changes pay_changes_not_own; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.pay_changes
    ADD CONSTRAINT pay_changes_not_own CHECK (((decided_by IS NULL) OR (decided_by <> person_id))) NOT VALID;


--
-- Name: pay_changes pay_changes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_changes
    ADD CONSTRAINT pay_changes_pkey PRIMARY KEY (id);


--
-- Name: pay_rates pay_rates_person_id_effective_from_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_person_id_effective_from_key UNIQUE (person_id, effective_from);


--
-- Name: pay_rates pay_rates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_pkey PRIMARY KEY (id);


--
-- Name: payroll_closes payroll_closes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_closes
    ADD CONSTRAINT payroll_closes_pkey PRIMARY KEY (restaurant_id, month);


--
-- Name: payroll_snapshots payroll_snapshots_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_snapshots
    ADD CONSTRAINT payroll_snapshots_pkey PRIMARY KEY (restaurant_id, month);


--
-- Name: people people_birth_ok; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.people
    ADD CONSTRAINT people_birth_ok CHECK (((date_of_birth IS NULL) OR ((date_of_birth >= '1930-01-01'::date) AND (date_of_birth <= (CURRENT_DATE - '15 years'::interval))))) NOT VALID;


--
-- Name: people people_leave_days_min; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.people
    ADD CONSTRAINT people_leave_days_min CHECK (((annual_leave_days IS NULL) OR (annual_leave_days >= (20)::numeric))) NOT VALID;


--
-- Name: people people_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_pkey PRIMARY KEY (id);


--
-- Name: people people_probation_max; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.people
    ADD CONSTRAINT people_probation_max CHECK (((probation_end IS NULL) OR (start_date IS NULL) OR (probation_end <= (start_date + '6 mons'::interval)))) NOT VALID;


--
-- Name: people people_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_user_id_key UNIQUE (user_id);


--
-- Name: person_checks person_checks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.person_checks
    ADD CONSTRAINT person_checks_pkey PRIMARY KEY (person_id, item);


--
-- Name: positions positions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.positions
    ADD CONSTRAINT positions_pkey PRIMARY KEY (id);


--
-- Name: positions positions_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.positions
    ADD CONSTRAINT positions_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: public_holidays public_holidays_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.public_holidays
    ADD CONSTRAINT public_holidays_pkey PRIMARY KEY (country, day);


--
-- Name: push_subscriptions push_subscriptions_endpoint_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_endpoint_key UNIQUE (endpoint);


--
-- Name: push_subscriptions push_subscriptions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: requests requests_paid_leave_reason; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.requests
    ADD CONSTRAINT requests_paid_leave_reason CHECK (((kind <> 'paid_leave'::text) OR (COALESCE(TRIM(BOTH FROM reason), ''::text) <> ''::text))) NOT VALID;


--
-- Name: requests requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.requests
    ADD CONSTRAINT requests_pkey PRIMARY KEY (id);


--
-- Name: restaurant_budgets restaurant_budgets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurant_budgets
    ADD CONSTRAINT restaurant_budgets_pkey PRIMARY KEY (restaurant_id, month);


--
-- Name: restaurants restaurants_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurants
    ADD CONSTRAINT restaurants_code_key UNIQUE (code);


--
-- Name: restaurants restaurants_pib_format; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.restaurants
    ADD CONSTRAINT restaurants_pib_format CHECK (((pib IS NULL) OR (pib ~ '^[0-9]{9}$'::text))) NOT VALID;


--
-- Name: restaurants restaurants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurants
    ADD CONSTRAINT restaurants_pkey PRIMARY KEY (id);


--
-- Name: restaurants restaurants_slug_format; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.restaurants
    ADD CONSTRAINT restaurants_slug_format CHECK (((slug IS NULL) OR (slug ~ '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$'::text))) NOT VALID;


--
-- Name: restaurants restaurants_theme_ok; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.restaurants
    ADD CONSTRAINT restaurants_theme_ok CHECK (app.theme_ok(theme)) NOT VALID;


--
-- Name: role_assignments role_assignments_ceo_group; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.role_assignments
    ADD CONSTRAINT role_assignments_ceo_group CHECK ((((role)::text <> 'ceo'::text) OR (restaurant_id IS NULL))) NOT VALID;


--
-- Name: role_assignments role_assignments_person_id_role_restaurant_id_edits_rota_de_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignments
    ADD CONSTRAINT role_assignments_person_id_role_restaurant_id_edits_rota_de_key UNIQUE NULLS NOT DISTINCT (person_id, role, restaurant_id, edits_rota_department);


--
-- Name: role_assignments role_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignments
    ADD CONSTRAINT role_assignments_pkey PRIMARY KEY (id);


--
-- Name: rota_group_members rota_group_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_group_members
    ADD CONSTRAINT rota_group_members_pkey PRIMARY KEY (person_id);


--
-- Name: rota_groups rota_groups_department_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_groups
    ADD CONSTRAINT rota_groups_department_id_name_key UNIQUE (department_id, name);


--
-- Name: rota_groups rota_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_groups
    ADD CONSTRAINT rota_groups_pkey PRIMARY KEY (id);


--
-- Name: rota_notes rota_notes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_notes
    ADD CONSTRAINT rota_notes_pkey PRIMARY KEY (id);


--
-- Name: rota_weeks rota_weeks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_pkey PRIMARY KEY (id);


--
-- Name: rota_weeks rota_weeks_restaurant_id_week_start_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_restaurant_id_week_start_key UNIQUE (restaurant_id, week_start);


--
-- Name: rule_packs rule_packs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rule_packs
    ADD CONSTRAINT rule_packs_pkey PRIMARY KEY (code);


--
-- Name: shifts shifts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_pkey PRIMARY KEY (id);


--
-- Name: staff_pins staff_pins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_pins
    ADD CONSTRAINT staff_pins_pkey PRIMARY KEY (person_id);


--
-- Name: login_attempts_ip_at; Type: INDEX; Schema: app; Owner: -
--

CREATE INDEX login_attempts_ip_at ON app.login_attempts USING btree (ip, at);


--
-- Name: access_extras_person; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX access_extras_person ON public.access_extras USING btree (person_id);


--
-- Name: audit_log_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_log_at ON public.audit_log USING btree (at);


--
-- Name: clock_entries_day; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX clock_entries_day ON public.clock_entries USING btree (restaurant_id, work_date);


--
-- Name: clock_entries_open; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX clock_entries_open ON public.clock_entries USING btree (person_id) WHERE (out_at IS NULL);


--
-- Name: clock_entries_person_day; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX clock_entries_person_day ON public.clock_entries USING btree (person_id, work_date);


--
-- Name: hours_restaurant_id_work_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX hours_restaurant_id_work_date_idx ON public.hours USING btree (restaurant_id, work_date);


--
-- Name: notifications_open_ref; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX notifications_open_ref ON public.notifications USING btree (person_id, kind, ref) WHERE ((read_at IS NULL) AND (push_state = 'waiting'::text));


--
-- Name: notifications_person_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_person_idx ON public.notifications USING btree (person_id, created_at DESC);


--
-- Name: notifications_waiting_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_waiting_idx ON public.notifications USING btree (created_at) WHERE (push_state = 'waiting'::text);


--
-- Name: open_shifts_open_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX open_shifts_open_idx ON public.open_shifts USING btree (restaurant_id, work_date) WHERE (filled_at IS NULL);


--
-- Name: people_email_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX people_email_unique ON public.people USING btree (lower(TRIM(BOTH FROM email))) WHERE (email IS NOT NULL);


--
-- Name: people_employer_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX people_employer_idx ON public.people USING btree (employer_id);


--
-- Name: people_restaurant_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX people_restaurant_id_idx ON public.people USING btree (restaurant_id);


--
-- Name: requests_person_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX requests_person_status ON public.requests USING btree (person_id, status);


--
-- Name: requests_restaurant_id_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX requests_restaurant_id_status_idx ON public.requests USING btree (restaurant_id, status);


--
-- Name: restaurants_slug_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX restaurants_slug_key ON public.restaurants USING btree (slug) WHERE (slug IS NOT NULL);


--
-- Name: rota_group_members_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX rota_group_members_group ON public.rota_group_members USING btree (group_id);


--
-- Name: rota_notes_day; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX rota_notes_day ON public.rota_notes USING btree (restaurant_id, day);


--
-- Name: shifts_person_id_work_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX shifts_person_id_work_date_idx ON public.shifts USING btree (person_id, work_date);


--
-- Name: shifts_restaurant_id_work_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX shifts_restaurant_id_work_date_idx ON public.shifts USING btree (restaurant_id, work_date);


--
-- Name: requests apply_swap; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER apply_swap BEFORE UPDATE ON public.requests FOR EACH ROW EXECUTE FUNCTION app.apply_swap();


--
-- Name: access_extras audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.access_extras FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: clock_entries audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.clock_entries FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: daily_closes audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.daily_closes FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: departments audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.departments FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: forecast_overrides audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.forecast_overrides FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: group_settings audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.group_settings FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: hours audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.hours FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: pay_changes audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.pay_changes FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: pay_rates audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.pay_rates FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: people audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: person_checks audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.person_checks FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: public_holidays audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.public_holidays FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: requests audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.requests FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: restaurant_budgets audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.restaurant_budgets FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: restaurants audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.restaurants FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: role_assignments audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.role_assignments FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: rota_notes audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.rota_notes FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: rota_weeks audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.rota_weeks FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: rule_packs audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.rule_packs FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: shifts audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.audit();


--
-- Name: daily_closes check_void_approver; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER check_void_approver BEFORE INSERT OR UPDATE ON public.daily_closes FOR EACH ROW EXECUTE FUNCTION app.check_void_approver();


--
-- Name: restaurants default_company; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER default_company BEFORE INSERT ON public.restaurants FOR EACH ROW EXECUTE FUNCTION app.default_company();


--
-- Name: people default_employer; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER default_employer BEFORE INSERT OR UPDATE OF employer_id ON public.people FOR EACH ROW EXECUTE FUNCTION app.default_employer();


--
-- Name: departments departments_guard_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER departments_guard_delete BEFORE DELETE ON public.departments FOR EACH ROW EXECUTE FUNCTION app.guard_department_delete();


--
-- Name: daily_closes guard_closes; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_closes BEFORE INSERT OR UPDATE ON public.daily_closes FOR EACH ROW EXECUTE FUNCTION app.guard_closes();


--
-- Name: hours guard_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_hours BEFORE INSERT OR UPDATE ON public.hours FOR EACH ROW EXECUTE FUNCTION app.guard_hours();


--
-- Name: role_assignments guard_owner_role; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_owner_role BEFORE DELETE OR UPDATE ON public.role_assignments FOR EACH ROW EXECUTE FUNCTION app.guard_owner_role();


--
-- Name: pay_changes guard_pay_change_new; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_pay_change_new BEFORE INSERT ON public.pay_changes FOR EACH ROW EXECUTE FUNCTION app.guard_pay_change_new();


--
-- Name: pay_changes guard_pay_changes; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_pay_changes BEFORE UPDATE ON public.pay_changes FOR EACH ROW EXECUTE FUNCTION app.guard_pay_changes();


--
-- Name: pay_rates guard_pay_rates; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_pay_rates BEFORE INSERT OR DELETE OR UPDATE ON public.pay_rates FOR EACH ROW EXECUTE FUNCTION app.guard_pay_rates();


--
-- Name: people guard_people; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_people BEFORE INSERT OR UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_people();


--
-- Name: people guard_people_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_people_delete BEFORE DELETE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_people_delete();


--
-- Name: people guard_people_names; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_people_names BEFORE INSERT OR UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_people_names();


--
-- Name: people guard_people_simplify; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_people_simplify BEFORE INSERT OR UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_people_simplify();


--
-- Name: people guard_people_week_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_people_week_hours BEFORE UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_people_week_hours();


--
-- Name: rota_weeks guard_publish_legal; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_publish_legal BEFORE INSERT OR UPDATE ON public.rota_weeks FOR EACH ROW EXECUTE FUNCTION app.guard_publish_legal();


--
-- Name: requests guard_requests; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_requests BEFORE INSERT ON public.requests FOR EACH ROW EXECUTE FUNCTION app.guard_requests();


--
-- Name: requests guard_requests_decide; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_requests_decide BEFORE UPDATE ON public.requests FOR EACH ROW EXECUTE FUNCTION app.guard_requests_decide();


--
-- Name: requests guard_requests_rank; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_requests_rank BEFORE INSERT ON public.requests FOR EACH ROW EXECUTE FUNCTION app.guard_requests_rank();


--
-- Name: rota_weeks guard_rota_weeks; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_rota_weeks BEFORE DELETE OR UPDATE ON public.rota_weeks FOR EACH ROW EXECUTE FUNCTION app.guard_rota_weeks();


--
-- Name: shifts guard_shift_legal; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_shift_legal BEFORE INSERT OR UPDATE ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.guard_shift_legal();


--
-- Name: shifts guard_shift_starter; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_shift_starter BEFORE INSERT OR UPDATE OF person_id, kind ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.guard_shift_starter();


--
-- Name: people guard_start_override; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER guard_start_override BEFORE UPDATE ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_start_override();


--
-- Name: requests leave_frees_shifts; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER leave_frees_shifts AFTER INSERT OR UPDATE OF status ON public.requests FOR EACH ROW EXECUTE FUNCTION app.leave_frees_shifts();


--
-- Name: requests notify_request; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER notify_request AFTER INSERT OR UPDATE OF status ON public.requests FOR EACH ROW EXECUTE FUNCTION app.notify_request();


--
-- Name: rota_weeks notify_rota; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER notify_rota AFTER INSERT OR UPDATE OF status ON public.rota_weeks FOR EACH ROW EXECUTE FUNCTION app.notify_rota();


--
-- Name: shifts notify_shift; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER notify_shift AFTER INSERT OR DELETE OR UPDATE ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.notify_shift();


--
-- Name: people people_add_position; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER people_add_position AFTER INSERT OR UPDATE OF job_title ON public.people FOR EACH ROW EXECUTE FUNCTION app.add_position();


--
-- Name: people people_off_rota; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER people_off_rota BEFORE INSERT OR UPDATE OF off_rota, restaurant_id ON public.people FOR EACH ROW EXECUTE FUNCTION app.guard_off_rota();


--
-- Name: group_settings recalc_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER recalc_hours AFTER UPDATE OF rule_pack ON public.group_settings FOR EACH ROW WHEN ((old.rule_pack IS DISTINCT FROM new.rule_pack)) EXECUTE FUNCTION app.recalc_on_change();


--
-- Name: public_holidays recalc_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER recalc_hours AFTER INSERT OR DELETE OR UPDATE ON public.public_holidays FOR EACH ROW EXECUTE FUNCTION app.recalc_on_change();


--
-- Name: restaurants recalc_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER recalc_hours AFTER UPDATE OF timezone, country ON public.restaurants FOR EACH ROW WHEN (((old.timezone IS DISTINCT FROM new.timezone) OR (old.country IS DISTINCT FROM new.country))) EXECUTE FUNCTION app.recalc_on_change();


--
-- Name: rule_packs recalc_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER recalc_hours AFTER UPDATE OF rules ON public.rule_packs FOR EACH ROW WHEN ((((old.rules -> 'night_start'::text) IS DISTINCT FROM (new.rules -> 'night_start'::text)) OR ((old.rules -> 'night_end'::text) IS DISTINCT FROM (new.rules -> 'night_end'::text)))) EXECUTE FUNCTION app.recalc_on_change();


--
-- Name: role_assignments role_off_rota; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER role_off_rota AFTER INSERT OR UPDATE OF role ON public.role_assignments FOR EACH ROW EXECUTE FUNCTION app.role_off_rota();


--
-- Name: rota_group_members rota_group_members_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER rota_group_members_check BEFORE INSERT OR UPDATE ON public.rota_group_members FOR EACH ROW EXECUTE FUNCTION app.check_rota_group();


--
-- Name: rota_groups rota_groups_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER rota_groups_check BEFORE INSERT OR UPDATE ON public.rota_groups FOR EACH ROW EXECUTE FUNCTION app.check_rota_group();


--
-- Name: shifts shift_position; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER shift_position BEFORE INSERT OR UPDATE ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.shift_position();


--
-- Name: shifts shifts_off_rota; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER shifts_off_rota BEFORE INSERT OR UPDATE OF person_id, kind ON public.shifts FOR EACH ROW EXECUTE FUNCTION app.guard_shift_off_rota();


--
-- Name: forecast_overrides stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER stamp BEFORE INSERT OR UPDATE ON public.forecast_overrides FOR EACH ROW EXECUTE FUNCTION app.stamp_setter();


--
-- Name: person_checks stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER stamp BEFORE INSERT OR UPDATE ON public.person_checks FOR EACH ROW EXECUTE FUNCTION app.stamp_setter();


--
-- Name: restaurant_budgets stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER stamp BEFORE INSERT OR UPDATE ON public.restaurant_budgets FOR EACH ROW EXECUTE FUNCTION app.stamp_setter();


--
-- Name: role_assignments unlink_pin_account; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER unlink_pin_account AFTER INSERT OR UPDATE ON public.role_assignments FOR EACH ROW EXECUTE FUNCTION app.unlink_pin_account();


--
-- Name: hours zy_auto_confirm; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER zy_auto_confirm BEFORE INSERT OR UPDATE ON public.hours FOR EACH ROW EXECUTE FUNCTION app.auto_confirm_hours();


--
-- Name: hours zz_hours_calc; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER zz_hours_calc BEFORE INSERT OR UPDATE ON public.hours FOR EACH ROW EXECUTE FUNCTION app.hours_calc();


--
-- Name: requests zz_sick_notice; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER zz_sick_notice BEFORE INSERT ON public.requests FOR EACH ROW EXECUTE FUNCTION app.sick_notice();


--
-- Name: access_extras access_extras_granted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_extras
    ADD CONSTRAINT access_extras_granted_by_fkey FOREIGN KEY (granted_by) REFERENCES public.people(id);


--
-- Name: access_extras access_extras_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_extras
    ADD CONSTRAINT access_extras_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: access_extras access_extras_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_extras
    ADD CONSTRAINT access_extras_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: access_presets access_presets_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.access_presets
    ADD CONSTRAINT access_presets_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.people(id);


--
-- Name: clock_entries clock_entries_hours_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_entries
    ADD CONSTRAINT clock_entries_hours_id_fkey FOREIGN KEY (hours_id) REFERENCES public.hours(id) ON DELETE SET NULL;


--
-- Name: clock_entries clock_entries_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_entries
    ADD CONSTRAINT clock_entries_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id);


--
-- Name: clock_entries clock_entries_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_entries
    ADD CONSTRAINT clock_entries_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: daily_closes daily_closes_closed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_closed_by_fkey FOREIGN KEY (closed_by) REFERENCES public.people(id);


--
-- Name: daily_closes daily_closes_edited_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_edited_by_fkey FOREIGN KEY (edited_by) REFERENCES public.people(id);


--
-- Name: daily_closes daily_closes_paid_out_approver_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_paid_out_approver_id_fkey FOREIGN KEY (paid_out_approver_id) REFERENCES public.people(id);


--
-- Name: daily_closes daily_closes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: daily_closes daily_closes_void_approver_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_void_approver_id_fkey FOREIGN KEY (void_approver_id) REFERENCES public.people(id);


--
-- Name: daily_closes daily_closes_witness_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.daily_closes
    ADD CONSTRAINT daily_closes_witness_id_fkey FOREIGN KEY (witness_id) REFERENCES public.people(id);


--
-- Name: departments departments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.departments
    ADD CONSTRAINT departments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: forecast_overrides forecast_overrides_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.forecast_overrides
    ADD CONSTRAINT forecast_overrides_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: forecast_overrides forecast_overrides_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.forecast_overrides
    ADD CONSTRAINT forecast_overrides_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id);


--
-- Name: group_settings group_settings_rule_pack_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_settings
    ADD CONSTRAINT group_settings_rule_pack_fkey FOREIGN KEY (rule_pack) REFERENCES public.rule_packs(code);


--
-- Name: hours hours_confirmed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_confirmed_by_fkey FOREIGN KEY (confirmed_by) REFERENCES public.people(id);


--
-- Name: hours hours_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: hours hours_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: hours hours_week_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hours
    ADD CONSTRAINT hours_week_approved_by_fkey FOREIGN KEY (week_approved_by) REFERENCES public.people(id);


--
-- Name: leave_balances leave_balances_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: leave_balances leave_balances_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id);


--
-- Name: notifications notifications_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: open_shifts open_shifts_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.open_shifts
    ADD CONSTRAINT open_shifts_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id);


--
-- Name: open_shifts open_shifts_filled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.open_shifts
    ADD CONSTRAINT open_shifts_filled_by_fkey FOREIGN KEY (filled_by) REFERENCES public.people(id);


--
-- Name: open_shifts open_shifts_from_person_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.open_shifts
    ADD CONSTRAINT open_shifts_from_person_fkey FOREIGN KEY (from_person) REFERENCES public.people(id);


--
-- Name: open_shifts open_shifts_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.open_shifts
    ADD CONSTRAINT open_shifts_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: pay_changes pay_changes_decided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_changes
    ADD CONSTRAINT pay_changes_decided_by_fkey FOREIGN KEY (decided_by) REFERENCES public.people(id);


--
-- Name: pay_changes pay_changes_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_changes
    ADD CONSTRAINT pay_changes_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: pay_changes pay_changes_requested_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_changes
    ADD CONSTRAINT pay_changes_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES public.people(id);


--
-- Name: pay_changes pay_changes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_changes
    ADD CONSTRAINT pay_changes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: pay_rates pay_rates_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES public.people(id);


--
-- Name: pay_rates pay_rates_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: pay_rates pay_rates_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: pay_rates pay_rates_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_rates
    ADD CONSTRAINT pay_rates_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id);


--
-- Name: payroll_closes payroll_closes_closed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_closes
    ADD CONSTRAINT payroll_closes_closed_by_fkey FOREIGN KEY (closed_by) REFERENCES public.people(id);


--
-- Name: payroll_closes payroll_closes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_closes
    ADD CONSTRAINT payroll_closes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: payroll_snapshots payroll_snapshots_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_snapshots
    ADD CONSTRAINT payroll_snapshots_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: people people_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE SET NULL;


--
-- Name: people people_employer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_employer_id_fkey FOREIGN KEY (employer_id) REFERENCES public.companies(id);


--
-- Name: people people_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: people people_start_override_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_start_override_by_fkey FOREIGN KEY (start_override_by) REFERENCES public.people(id);


--
-- Name: people people_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.people
    ADD CONSTRAINT people_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: person_checks person_checks_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.person_checks
    ADD CONSTRAINT person_checks_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: person_checks person_checks_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.person_checks
    ADD CONSTRAINT person_checks_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id);


--
-- Name: positions positions_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.positions
    ADD CONSTRAINT positions_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: push_subscriptions push_subscriptions_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: requests requests_decided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.requests
    ADD CONSTRAINT requests_decided_by_fkey FOREIGN KEY (decided_by) REFERENCES public.people(id);


--
-- Name: requests requests_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.requests
    ADD CONSTRAINT requests_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: requests requests_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.requests
    ADD CONSTRAINT requests_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: requests requests_swap_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.requests
    ADD CONSTRAINT requests_swap_person_id_fkey FOREIGN KEY (swap_person_id) REFERENCES public.people(id);


--
-- Name: restaurant_budgets restaurant_budgets_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurant_budgets
    ADD CONSTRAINT restaurant_budgets_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: restaurant_budgets restaurant_budgets_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurant_budgets
    ADD CONSTRAINT restaurant_budgets_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id);


--
-- Name: restaurants restaurants_company_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurants
    ADD CONSTRAINT restaurants_company_id_fkey FOREIGN KEY (company_id) REFERENCES public.companies(id);


--
-- Name: role_assignments role_assignments_edits_rota_department_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignments
    ADD CONSTRAINT role_assignments_edits_rota_department_fkey FOREIGN KEY (edits_rota_department) REFERENCES public.departments(id) ON DELETE RESTRICT;


--
-- Name: role_assignments role_assignments_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignments
    ADD CONSTRAINT role_assignments_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: role_assignments role_assignments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignments
    ADD CONSTRAINT role_assignments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: rota_group_members rota_group_members_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_group_members
    ADD CONSTRAINT rota_group_members_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.rota_groups(id) ON DELETE CASCADE;


--
-- Name: rota_group_members rota_group_members_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_group_members
    ADD CONSTRAINT rota_group_members_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: rota_group_members rota_group_members_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_group_members
    ADD CONSTRAINT rota_group_members_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: rota_groups rota_groups_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_groups
    ADD CONSTRAINT rota_groups_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE CASCADE;


--
-- Name: rota_groups rota_groups_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_groups
    ADD CONSTRAINT rota_groups_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: rota_notes rota_notes_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_notes
    ADD CONSTRAINT rota_notes_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.people(id);


--
-- Name: rota_notes rota_notes_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_notes
    ADD CONSTRAINT rota_notes_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE SET NULL;


--
-- Name: rota_notes rota_notes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_notes
    ADD CONSTRAINT rota_notes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: rota_weeks rota_weeks_locked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_locked_by_fkey FOREIGN KEY (locked_by) REFERENCES public.people(id);


--
-- Name: rota_weeks rota_weeks_published_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_published_by_fkey FOREIGN KEY (published_by) REFERENCES public.people(id);


--
-- Name: rota_weeks rota_weeks_reopened_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_reopened_by_fkey FOREIGN KEY (reopened_by) REFERENCES public.people(id);


--
-- Name: rota_weeks rota_weeks_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rota_weeks
    ADD CONSTRAINT rota_weeks_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: shifts shifts_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE SET NULL;


--
-- Name: shifts shifts_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: shifts shifts_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id) ON DELETE CASCADE;


--
-- Name: staff_pins staff_pins_person_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_pins
    ADD CONSTRAINT staff_pins_person_id_fkey FOREIGN KEY (person_id) REFERENCES public.people(id) ON DELETE CASCADE;


--
-- Name: staff_pins staff_pins_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_pins
    ADD CONSTRAINT staff_pins_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.people(id) ON DELETE SET NULL;


--
-- Name: push_config; Type: ROW SECURITY; Schema: app; Owner: -
--

ALTER TABLE app.push_config ENABLE ROW LEVEL SECURITY;

--
-- Name: access_extras; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.access_extras ENABLE ROW LEVEL SECURITY;

--
-- Name: access_presets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.access_presets ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_log audit_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY audit_read ON public.audit_log FOR SELECT TO authenticated USING (app.has_role(NULL::uuid, ARRAY['owner'::public.app_role, 'group_hr'::public.app_role]));


--
-- Name: clock_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.clock_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: companies; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.companies ENABLE ROW LEVEL SECURITY;

--
-- Name: companies companies_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY companies_read ON public.companies FOR SELECT TO authenticated USING ((app.is_group_hr() OR (EXISTS ( SELECT 1
   FROM public.restaurants r
  WHERE ((r.company_id = companies.id) AND app.can(r.id, 'hr_records'::text, 1)))) OR (EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.employer_id = companies.id) AND (p.user_id = auth.uid()))))));


--
-- Name: companies companies_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY companies_write_del ON public.companies FOR DELETE TO authenticated USING (app.is_group_hr());


--
-- Name: companies companies_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY companies_write_ins ON public.companies FOR INSERT TO authenticated WITH CHECK (app.is_group_hr());


--
-- Name: companies companies_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY companies_write_upd ON public.companies FOR UPDATE TO authenticated USING (app.is_group_hr()) WITH CHECK (app.is_group_hr());


--
-- Name: daily_closes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.daily_closes ENABLE ROW LEVEL SECURITY;

--
-- Name: departments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.departments ENABLE ROW LEVEL SECURITY;

--
-- Name: open_shifts dismiss_open; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dismiss_open ON public.open_shifts FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: forecast_overrides; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.forecast_overrides ENABLE ROW LEVEL SECURITY;

--
-- Name: role_assignments gm_lend_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY gm_lend_del ON public.role_assignments FOR DELETE TO authenticated USING (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until));


--
-- Name: role_assignments gm_lend_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY gm_lend_ins ON public.role_assignments FOR INSERT TO authenticated WITH CHECK (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until));


--
-- Name: role_assignments gm_lend_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY gm_lend_upd ON public.role_assignments FOR UPDATE TO authenticated USING (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until)) WITH CHECK (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until));


--
-- Name: group_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.group_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: hours; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hours ENABLE ROW LEVEL SECURITY;

--
-- Name: pay_changes hr_decide; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_decide ON public.pay_changes FOR UPDATE TO authenticated USING ((app.is_group_hr() AND (requested_by <> app.me()) AND (person_id <> app.me()) AND (status = 'pending'::text))) WITH CHECK ((app.is_group_hr() AND app.works_at(person_id, restaurant_id) AND (requested_by <> app.me()) AND (person_id <> app.me()) AND (decided_by = app.me())));


--
-- Name: people hr_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_delete ON public.people FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 2) AS can_ids)::uuid[])));


--
-- Name: leave_balances hr_write_balances_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_balances_del ON public.leave_balances FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records'::text, 2)))));


--
-- Name: leave_balances hr_write_balances_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_balances_ins ON public.leave_balances FOR INSERT TO authenticated WITH CHECK (((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records'::text, 2)))) AND (person_id <> app.me()) AND (set_by = app.me())));


--
-- Name: leave_balances hr_write_balances_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_balances_upd ON public.leave_balances FOR UPDATE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records'::text, 2))))) WITH CHECK (((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = leave_balances.person_id) AND app.can(p.restaurant_id, 'hr_records'::text, 2)))) AND (person_id <> app.me()) AND (set_by = app.me())));


--
-- Name: role_assignments hr_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_del ON public.role_assignments FOR DELETE TO authenticated USING (app.can_grant(person_id, role, restaurant_id));


--
-- Name: role_assignments hr_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_ins ON public.role_assignments FOR INSERT TO authenticated WITH CHECK (app.can_grant(person_id, role, restaurant_id));


--
-- Name: role_assignments hr_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hr_write_upd ON public.role_assignments FOR UPDATE TO authenticated USING (app.can_grant(person_id, role, restaurant_id)) WITH CHECK (app.can_grant(person_id, role, restaurant_id));


--
-- Name: forecast_overrides leaders_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_del ON public.forecast_overrides FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])));


--
-- Name: restaurant_budgets leaders_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_del ON public.restaurant_budgets FOR DELETE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))));


--
-- Name: forecast_overrides leaders_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_ins ON public.forecast_overrides FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])));


--
-- Name: restaurant_budgets leaders_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_ins ON public.restaurant_budgets FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))));


--
-- Name: forecast_overrides leaders_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_upd ON public.forecast_overrides FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])));


--
-- Name: restaurant_budgets leaders_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY leaders_write_upd ON public.restaurant_budgets FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[])))) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))));


--
-- Name: leave_balances; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.leave_balances ENABLE ROW LEVEL SECURITY;

--
-- Name: requests manager_decide; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_decide ON public.requests FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) AND (person_id <> app.me()) AND (status = 'pending'::text))) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) AND (person_id <> app.me()) AND (status = ANY (ARRAY['approved'::text, 'declined'::text]))));


--
-- Name: daily_closes manager_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_insert ON public.daily_closes FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('end_of_day'::text, 2) AS can_ids)::uuid[])) AND (closed_by = app.me())));


--
-- Name: requests manager_note; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_note ON public.requests FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) AND (person_id <> app.me()) AND (kind = 'sick'::text) AND (status = 'approved'::text))) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) AND (person_id <> app.me()) AND (kind = 'sick'::text) AND (status = 'approved'::text)));


--
-- Name: daily_closes manager_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_read ON public.daily_closes FOR SELECT TO authenticated USING ((((restaurant_id = ANY (( SELECT app.can_ids('end_of_day'::text, 1) AS can_ids)::uuid[])) AND ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[])))) OR ((restaurant_id = ANY (( SELECT app.can_ids('end_of_day'::text, 1) AS can_ids)::uuid[])) AND ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))))));


--
-- Name: requests manager_record; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_record ON public.requests FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) AND (person_id <> app.me()) AND app.works_at(person_id, restaurant_id) AND (kind = ANY (ARRAY['sick'::text, 'paid_leave'::text, 'unpaid_leave'::text, 'maternity'::text])) AND (swap_agreed_at IS NULL) AND ((decided_by IS NULL) OR (decided_by = app.me())) AND (status = ANY (ARRAY['pending'::text, 'approved'::text]))));


--
-- Name: pay_changes manager_request; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_request ON public.pay_changes FOR INSERT TO authenticated WITH CHECK ((((restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 1) AS can_ids)::uuid[]))) AND app.works_at(person_id, restaurant_id) AND (requested_by = app.me()) AND (status = 'pending'::text) AND (decided_by IS NULL)));


--
-- Name: daily_closes manager_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_update ON public.daily_closes FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('end_of_day'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('end_of_day'::text, 2) AS can_ids)::uuid[])));


--
-- Name: people manager_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_update ON public.people FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[])))) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: people manager_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write ON public.people FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: departments manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.departments FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: hours manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.hours FOR DELETE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[])))));


--
-- Name: positions manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.positions FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_group_members manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.rota_group_members FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_groups manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.rota_groups FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_notes manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.rota_notes FOR DELETE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_weeks manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.rota_weeks FOR DELETE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: shifts manager_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_del ON public.shifts FOR DELETE TO authenticated USING ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text)))))));


--
-- Name: departments manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.departments FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: hours manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.hours FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) AND app.works_at(person_id, restaurant_id) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[])))));


--
-- Name: positions manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.positions FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_group_members manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.rota_group_members FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_groups manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.rota_groups FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_notes manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.rota_notes FOR INSERT TO authenticated WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_weeks manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.rota_weeks FOR INSERT TO authenticated WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: shifts manager_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_ins ON public.shifts FOR INSERT TO authenticated WITH CHECK ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text)))))));


--
-- Name: departments manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.departments FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: hours manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.hours FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))))) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) AND app.works_at(person_id, restaurant_id) AND ((NOT app.week_locked(restaurant_id, work_date)) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[])))));


--
-- Name: positions manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.positions FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_group_members manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.rota_group_members FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_groups manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.rota_groups FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_notes manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.rota_notes FOR UPDATE TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[]))) WITH CHECK ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])));


--
-- Name: rota_weeks manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.rota_weeks FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr())) WITH CHECK (((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: shifts manager_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY manager_write_upd ON public.shifts FOR UPDATE TO authenticated USING ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text))))))) WITH CHECK ((app.rota_edit_ok(restaurant_id, department_id) AND (NOT (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status = 'locked'::text)))))));


--
-- Name: forecast_overrides managers_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY managers_read ON public.forecast_overrides FOR SELECT TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 1) AS can_ids)::uuid[])));


--
-- Name: restaurant_budgets managers_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY managers_read ON public.restaurant_budgets FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('sales'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 2) AS can_ids)::uuid[]))));


--
-- Name: departments members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.departments FOR SELECT TO authenticated USING (app.is_member(restaurant_id));


--
-- Name: positions members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.positions FOR SELECT TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 1) AS can_ids)::uuid[])));


--
-- Name: restaurants members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.restaurants FOR SELECT TO authenticated USING (app.is_member(id));


--
-- Name: rota_group_members members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.rota_group_members FOR SELECT TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 1) AS can_ids)::uuid[])));


--
-- Name: rota_groups members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.rota_groups FOR SELECT TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 1) AS can_ids)::uuid[])));


--
-- Name: rota_notes members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.rota_notes FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 2) AS can_ids)::uuid[])) OR (app.is_member(restaurant_id) AND (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = rota_notes.restaurant_id) AND (w.week_start = (rota_notes.day - ((EXTRACT(isodow FROM rota_notes.day))::integer - 1))) AND (w.status <> 'draft'::text)))))));


--
-- Name: rota_weeks members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.rota_weeks FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 2) AS can_ids)::uuid[])) OR (app.is_member(restaurant_id) AND (status <> 'draft'::text))));


--
-- Name: shifts members_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY members_read ON public.shifts FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('rota_view'::text, 2) AS can_ids)::uuid[])) OR ((person_id = app.me()) AND app.is_member(restaurant_id) AND (EXISTS ( SELECT 1
   FROM public.rota_weeks w
  WHERE ((w.restaurant_id = shifts.restaurant_id) AND (w.week_start = (shifts.work_date - ((EXTRACT(isodow FROM shifts.work_date))::integer - 1))) AND (w.status <> 'draft'::text)))))));


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: open_shifts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.open_shifts ENABLE ROW LEVEL SECURITY;

--
-- Name: requests own_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_insert ON public.requests FOR INSERT TO authenticated WITH CHECK (((person_id = app.me()) AND app.is_member(restaurant_id) AND (decided_by IS NULL) AND (swap_agreed_at IS NULL) AND ((status = 'pending'::text) OR ((kind = 'sick'::text) AND (status = 'approved'::text)))));


--
-- Name: pay_changes own_or_hr_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_hr_read ON public.pay_changes FOR SELECT TO authenticated USING (((requested_by = app.me()) OR (restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 1) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: role_assignments own_or_hr_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_hr_read ON public.role_assignments FOR SELECT TO authenticated USING (((person_id = app.me()) OR ((restaurant_id = ANY (( SELECT app.can_ids('access'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 2) AS can_ids)::uuid[]))) OR app.is_owner()));


--
-- Name: clock_entries own_or_manager_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_manager_read ON public.clock_entries FOR SELECT TO authenticated USING (((person_id = app.me()) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: hours own_or_manager_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_manager_read ON public.hours FOR SELECT TO authenticated USING (((person_id = app.me()) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: people own_or_manager_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_manager_read ON public.people FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 1) AS can_ids)::uuid[]))) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: requests own_or_manager_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_or_manager_read ON public.requests FOR SELECT TO authenticated USING (((person_id = app.me()) OR (swap_person_id = app.me()) OR (restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 2) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hr_records'::text, 1) AS can_ids)::uuid[]))));


--
-- Name: notifications own_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_read ON public.notifications FOR SELECT TO authenticated USING ((person_id = app.me()));


--
-- Name: push_subscriptions own_subs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY own_subs ON public.push_subscriptions FOR SELECT TO authenticated USING ((person_id = app.me()));


--
-- Name: public_holidays owner_all_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_del ON public.public_holidays FOR DELETE TO authenticated USING (app.is_owner());


--
-- Name: rule_packs owner_all_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_del ON public.rule_packs FOR DELETE TO authenticated USING (app.is_owner());


--
-- Name: public_holidays owner_all_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_ins ON public.public_holidays FOR INSERT TO authenticated WITH CHECK (app.is_owner());


--
-- Name: rule_packs owner_all_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_ins ON public.rule_packs FOR INSERT TO authenticated WITH CHECK (app.is_owner());


--
-- Name: public_holidays owner_all_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_upd ON public.public_holidays FOR UPDATE TO authenticated USING (app.is_owner()) WITH CHECK (app.is_owner());


--
-- Name: rule_packs owner_all_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_all_upd ON public.rule_packs FOR UPDATE TO authenticated USING (app.is_owner()) WITH CHECK (app.is_owner());


--
-- Name: daily_closes owner_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_delete ON public.daily_closes FOR DELETE TO authenticated USING ((app.is_owner() AND (NOT app.week_locked(restaurant_id, business_date))));


--
-- Name: group_settings owner_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_upd ON public.group_settings FOR UPDATE TO authenticated USING (app.is_owner()) WITH CHECK (app.is_owner());


--
-- Name: restaurants owner_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_write_del ON public.restaurants FOR DELETE TO authenticated USING (app.is_owner());


--
-- Name: restaurants owner_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_write_ins ON public.restaurants FOR INSERT TO authenticated WITH CHECK (app.is_owner());


--
-- Name: restaurants owner_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY owner_write_upd ON public.restaurants FOR UPDATE TO authenticated USING (app.is_owner()) WITH CHECK (app.is_owner());


--
-- Name: pay_changes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pay_changes ENABLE ROW LEVEL SECURITY;

--
-- Name: pay_rates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pay_rates ENABLE ROW LEVEL SECURITY;

--
-- Name: pay_rates pay_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_read ON public.pay_rates FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('pay'::text, 1) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: pay_rates pay_write_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_write_del ON public.pay_rates FOR DELETE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('pay'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: pay_rates pay_write_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_write_ins ON public.pay_rates FOR INSERT TO authenticated WITH CHECK ((((restaurant_id = ANY (( SELECT app.can_ids('pay'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()) AND app.works_at(person_id, restaurant_id)));


--
-- Name: pay_rates pay_write_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_write_upd ON public.pay_rates FOR UPDATE TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('pay'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr())) WITH CHECK ((((restaurant_id = ANY (( SELECT app.can_ids('pay'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()) AND app.works_at(person_id, restaurant_id)));


--
-- Name: payroll_closes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payroll_closes ENABLE ROW LEVEL SECURITY;

--
-- Name: payroll_snapshots; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payroll_snapshots ENABLE ROW LEVEL SECURITY;

--
-- Name: people; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.people ENABLE ROW LEVEL SECURITY;

--
-- Name: person_checks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.person_checks ENABLE ROW LEVEL SECURITY;

--
-- Name: positions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.positions ENABLE ROW LEVEL SECURITY;

--
-- Name: public_holidays; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.public_holidays ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: group_settings read_all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_all ON public.group_settings FOR SELECT TO authenticated USING (true);


--
-- Name: public_holidays read_all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_all ON public.public_holidays FOR SELECT TO authenticated USING (true);


--
-- Name: rule_packs read_all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_all ON public.rule_packs FOR SELECT TO authenticated USING (true);


--
-- Name: leave_balances read_balances; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_balances ON public.leave_balances FOR SELECT TO authenticated USING (((person_id = app.me()) OR (EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = leave_balances.person_id) AND (app.can(p.restaurant_id, 'rota_edit'::text, 2) OR app.can(p.restaurant_id, 'hr_records'::text, 1)))))));


--
-- Name: person_checks read_checks; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_checks ON public.person_checks FOR SELECT TO authenticated USING (((person_id = app.me()) OR (EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = person_checks.person_id) AND app.can(p.restaurant_id, 'hr_records'::text, 1))))));


--
-- Name: payroll_closes read_closes; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_closes ON public.payroll_closes FOR SELECT TO authenticated USING (((restaurant_id = ANY (( SELECT app.can_ids('payroll'::text, 1) AS can_ids)::uuid[])) OR (restaurant_id = ANY (( SELECT app.can_ids('hours'::text, 2) AS can_ids)::uuid[])) OR app.is_group_hr()));


--
-- Name: access_extras read_extras; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_extras ON public.access_extras FOR SELECT TO authenticated USING (((person_id = app.me()) OR (restaurant_id = ANY (( SELECT app.can_ids('access'::text, 1) AS can_ids)::uuid[])) OR app.is_ceo()));


--
-- Name: open_shifts read_open; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_open ON public.open_shifts FOR SELECT TO authenticated USING ((restaurant_id = ANY (( SELECT app.can_ids('rota_edit'::text, 1) AS can_ids)::uuid[])));


--
-- Name: access_presets read_presets; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY read_presets ON public.access_presets FOR SELECT TO authenticated USING (true);


--
-- Name: requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.requests ENABLE ROW LEVEL SECURITY;

--
-- Name: restaurant_budgets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.restaurant_budgets ENABLE ROW LEVEL SECURITY;

--
-- Name: restaurants; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.restaurants ENABLE ROW LEVEL SECURITY;

--
-- Name: role_assignments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: rota_group_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rota_group_members ENABLE ROW LEVEL SECURITY;

--
-- Name: rota_groups; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rota_groups ENABLE ROW LEVEL SECURITY;

--
-- Name: rota_notes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rota_notes ENABLE ROW LEVEL SECURITY;

--
-- Name: rota_weeks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rota_weeks ENABLE ROW LEVEL SECURITY;

--
-- Name: rule_packs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rule_packs ENABLE ROW LEVEL SECURITY;

--
-- Name: shifts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shifts ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_pins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.staff_pins ENABLE ROW LEVEL SECURITY;

--
-- Name: person_checks write_checks_del; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY write_checks_del ON public.person_checks FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records'::text, 2) OR (app.can(p.restaurant_id, 'hr_records'::text, 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text]))))))));


--
-- Name: person_checks write_checks_ins; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY write_checks_ins ON public.person_checks FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records'::text, 2) OR (app.can(p.restaurant_id, 'hr_records'::text, 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text]))))))));


--
-- Name: person_checks write_checks_upd; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY write_checks_upd ON public.person_checks FOR UPDATE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records'::text, 2) OR (app.can(p.restaurant_id, 'hr_records'::text, 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text])))))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.people p
  WHERE ((p.id = person_checks.person_id) AND (app.can(p.restaurant_id, 'hr_records'::text, 2) OR (app.can(p.restaurant_id, 'hr_records'::text, 1) AND (person_checks.item <> ALL (ARRAY['croso_registered'::text, 'croso_deregistered'::text, 'final_pay'::text, 'unused_leave_paid'::text]))))))));



-- Push sending: a random token kept only in the database (the push keys are made by the send-push function).
set search_path = public, extensions;
INSERT INTO app.push_config (token, url)
VALUES (encode(gen_random_bytes(24), 'hex'), 'https://ojdgaybgykunyxogmqoj.supabase.co/functions/v1/send-push')
ON CONFLICT (id) DO NOTHING;
SELECT pg_catalog.set_config('search_path', '', false);


-- ============================================================================================
-- Outside our own schemas
-- ============================================================================================
set search_path = public, extensions;

-- Sign-in: link a new login to its person, and only let known emails sign up.
drop trigger if exists link_person on auth.users;
create trigger link_person after insert on auth.users for each row execute function app.link_new_user();
drop trigger if exists link_person_confirmed on auth.users;
create trigger link_person_confirmed after update of email_confirmed_at on auth.users for each row
  when (old.email_confirmed_at is null and new.email_confirmed_at is not null) execute function app.link_new_user();
drop trigger if exists only_known_emails on auth.users;
create trigger only_known_emails before insert on auth.users for each row execute function app.only_known_emails();

-- Signing someone out everywhere (used by the create-manager-login function; Supabase only).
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

-- Storage: Z-report photos and profile photos (private buckets).
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('z-reports', 'z-reports', false, 3145728, array['image/jpeg', 'image/png', 'image/webp']),
           ('profile-photos', 'profile-photos', false, 524288, array['image/jpeg', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                                   allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists z_reports_read on storage.objects';
    execute 'drop policy if exists z_reports_add on storage.objects';
    execute 'drop policy if exists profile_photos_read on storage.objects';
    execute 'drop policy if exists profile_photos_add on storage.objects';
    execute 'drop policy if exists profile_photos_remove on storage.objects';
    execute $p$create policy z_reports_read on storage.objects for select to authenticated
      using (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
             and app.can(app.try_uuid((storage.foldername(name))[1]), 'end_of_day'::text, 1)
             and app.can(app.try_uuid((storage.foldername(name))[1]), 'sales'::text, 1))$p$;
    execute $p$create policy z_reports_add on storage.objects for insert to authenticated
      with check (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.can(app.try_uuid((storage.foldername(name))[1]), 'end_of_day'::text, 2)
                  and storage.filename(name) ~ '^\d{4}-\d\d-\d\d'
                  and not app.week_locked(app.try_uuid((storage.foldername(name))[1]), left(storage.filename(name), 10)::date))$p$;
    execute $p$create policy profile_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.try_uuid((storage.foldername(name))[1]) = app.me()
                  or exists (select 1 from public.people p where p.id = app.try_uuid((storage.foldername(name))[1])
                             and (app.is_manager(p.restaurant_id) or app.is_hr(p.restaurant_id)))))$p$;
    execute $p$create policy profile_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) = app.me())$p$;
    execute $p$create policy profile_photos_remove on storage.objects for delete to authenticated
      using (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) = app.me())$p$;
  end if;
end $$;

-- Scheduled jobs (Supabase only: pg_cron and pg_net).
do $$
begin
  create extension if not exists pg_cron;
  create extension if not exists pg_net;
  perform cron.unschedule(jobid) from cron.job
    where jobname in ('belgrade-audit-trim', 'belgrade-login-trim', 'belgrade-push', 'belgrade-autolock');
  perform cron.schedule('belgrade-audit-trim', '15 3 1 * *', $j$delete from public.audit_log where at < now() - interval '12 months'$j$);
  perform cron.schedule('belgrade-login-trim', '45 * * * *', $j$delete from app.login_attempts where at < now() - interval '1 day'$j$);
  perform cron.schedule('belgrade-autolock', '15 4 * * *', 'select app.auto_lock_weeks()');
  perform cron.schedule('belgrade-push', '* * * * *', $j$
    select net.http_post(url := c.url, body := '{}'::jsonb,
                         headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-token', c.token))
    from app.push_config c
    where c.vapid is null
       or exists (select 1 from public.notifications n join public.push_subscriptions s on s.person_id = n.person_id
                  where n.push_state = 'waiting' and n.created_at > now() - interval '1 day')$j$);
exception when others then
  raise notice 'Scheduled jobs not set here (%). On Supabase they need pg_cron and pg_net.', sqlerrm;
end $$;

-- Back to Supabase's usual rights for new objects in the public schema.
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
