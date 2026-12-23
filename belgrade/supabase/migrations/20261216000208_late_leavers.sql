-- Board round 40 (23 Dec). A last day recorded after that month's payroll was closed never reached the payroll provider: no last day, no unused
-- leave days. It now goes out once, with the corrections of the next month that closes. A last day changed or taken back after it was sent does too.
-- Also: closing a month names the pay items still waiting (decided after it, they are paid a month late), and last month's allowances repeat once only.
-- A last day before hours already recorded is refused. Adds one column to the payroll snapshots and one to pay items; no existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000208'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000208 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.payroll_snapshots add column if not exists leavers_json jsonb;
-- The month a pay item was asked for, when it was approved after that month closed and moved on.
alter table public.pay_changes add column if not exists moved_from date;

create or replace function app.late_leavers_calc(rid uuid, p_month date)
returns table(person_id uuid, full_name text, employer_id uuid, for_month date, end_date date, unused_leave_days numeric, sent_before date, paid_until date)
language sql stable security definer set search_path = public, pg_temp as $$
  with s as (select x.month, x.extras_json, x.leavers_json, x.rows_json from public.payroll_snapshots x
              where x.restaurant_id = rid and x.month < date_trunc('month', p_month)::date and x.extras_json is not null),
  -- what the provider was last told about each person's last day
  told as (select distinct on (t.pid) t.pid, t.last_day from (
      select (e ->> 'person_id')::uuid as pid, (e ->> 'end_date')::date as last_day, s.month, 1 as part from s, jsonb_array_elements(s.extras_json) e where e ->> 'end_date' is not null
      union all
      select (e ->> 'person_id')::uuid, (e ->> 'end_date')::date, s.month, 0 from s, jsonb_array_elements(coalesce(s.leavers_json, '[]'::jsonb)) e) t
    order by t.pid, t.month desc, t.part desc)
  select p.id, p.full_name, p.employer_id, date_trunc('month', coalesce(p.end_date, told.last_day))::date, p.end_date,
         case when p.end_date is not null then public.leave_left(p.id, extract(year from p.end_date)::int) end, told.last_day,
         -- the last closed month this person was paid in: what they still owe on a loan is counted up to there
         (select max(s.month) from s where s.rows_json @> jsonb_build_array(jsonb_build_object('person_id', p.id)))
    from public.people p left join told on told.pid = p.id
   where p.restaurant_id = rid and not coalesce(p.agency, false) and p.end_date is distinct from told.last_day
     and (told.last_day is not null or exists (select 1 from s where s.month = date_trunc('month', p.end_date)::date))
$$;
revoke all on function app.late_leavers_calc(uuid, date) from public, anon, authenticated;

create or replace function public.payroll_late_leavers(rid uuid, p_month date)
returns table(person_id uuid, full_name text, employer_id uuid, for_month date, end_date date, unused_leave_days numeric, sent_before date, paid_until date, closed boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0) then
    return query select x.person_id, x.full_name, x.employer_id, x.for_month, x.end_date, x.unused_leave_days, x.sent_before, x.paid_until, true
      from public.payroll_snapshots s, jsonb_to_recordset(coalesce(s.leavers_json, '[]'::jsonb))
        as x(person_id uuid, full_name text, employer_id uuid, for_month date, end_date date, unused_leave_days numeric, sent_before date, paid_until date)
     where s.restaurant_id = rid and s.month = m0;
    return;
  end if;
  return query select l.*, false from app.late_leavers_calc(rid, m0) l;
end $$;
revoke all on function public.payroll_late_leavers(uuid, date) from public, anon;
grant execute on function public.payroll_late_leavers(uuid, date) to authenticated;

CREATE OR REPLACE FUNCTION public.close_payroll_month(rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare oc record; m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; open_weeks int; missing text; not_ended date;
begin
  if not (app.is_group_hr() and app.can(rid, 'payroll', 1)) and not app.is_owner() then
    raise exception 'Group HR closes payroll' using errcode = '42501';
  end if;
  perform app.lock_week(rid, w::date)
     from generate_series(m0 - (extract(isodow from m0)::int - 1), (m0 + interval '1 month - 1 day')::date, interval '7 days') w
    where exists (select 1 from public.hours h where h.restaurant_id = rid and h.work_date between w::date and w::date + 6);
  if exists (select 1 from public.payroll_closes x where x.restaurant_id = rid and x.month = m0) then
    raise exception 'This month is already closed for payroll' using errcode = '23514';
  end if;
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
  select p.full_name, r.name as rname, c.work_date into oc
    from public.clock_entries c join public.people p on p.id = c.person_id join public.restaurants r on r.id = c.restaurant_id
   where c.out_at is null and c.work_date between m0 and m1 and app.home_on(c.person_id, c.work_date) = rid
   order by c.work_date limit 1;
  if oc.full_name is not null then
    raise exception '% is still clocked in at % since %. Clock them out on End of day there first', oc.full_name, oc.rname, to_char(oc.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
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
  -- fresh board P1 (decision 2): every person in the file has a šifra before the month closes
  select string_agg(distinct x.full_name, ', ' order by x.full_name) into missing
    from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id
   where nullif(trim(p.payroll_no), '') is null and not coalesce(p.agency, false);
  if missing is not null then
    raise exception 'Payroll numbers (šifra) are missing for: %. Group HR adds them on each person''s page, then close the month', missing
      using errcode = '23514';
  end if;
  -- the corrections this month's file carries are frozen with it
  insert into public.payroll_adjustments_sent (restaurant_id, for_month, reported_in, person_id, full_name, employer_id, hours, night_hours,
         holiday_hours, overtime_hours, leave_days, paid_leave_days, sick_days, unpaid_days, cost, sick_fund_days, injury_days)
  select rid, a.for_month, m0, a.person_id, a.full_name, a.employer_id, a.hours, a.night_hours, a.holiday_hours, a.overtime_hours,
         a.leave_days, a.paid_leave_days, a.sick_days, a.unpaid_days, a.cost, a.sick_fund_days, a.injury_days
  from app.payroll_adj_calc(rid, m0) a
  on conflict do nothing;
  update public.payroll_adjustments_sent x set spells_json = (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from app.adj_spells_calc(rid, m0) s
           where s.person_id = x.person_id and s.for_month = x.for_month)
   where x.restaurant_id = rid and x.reported_in = m0;
  insert into public.payroll_closes (restaurant_id, month, closed_by) values (rid, m0, app.me())
  on conflict (restaurant_id, month) do nothing;
  -- the figures as they are now: what the closed month shows and exports from now on
  insert into public.payroll_snapshots (restaurant_id, month, rows_json)
  select rid, m0, coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) from app.payroll_month_live(rid, m0) x
  on conflict (restaurant_id, month) do nothing;
  perform app.payroll_freeze(rid, m0);
  -- last days recorded after an earlier month closed go out once, with this month (round 40)
  update public.payroll_snapshots s set leavers_json = (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_leavers_calc(rid, m0) l)
   where s.restaurant_id = rid and s.month = m0;
  perform app.reward_freeze(rid, m0);
  return jsonb_build_object('restaurant_id', rid, 'month', m0) || app.payroll_warnings(rid, m0);
end $function$;

CREATE OR REPLACE FUNCTION public.payroll_many(p_part text, p_month date, rids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r uuid; x jsonb; res jsonb := '{}';
begin
  if coalesce(cardinality(rids), 0) > 10 then raise exception 'At most 10 restaurants at a time' using errcode = '22023'; end if;
  foreach r in array coalesce(rids, '{}') loop
    begin
      case p_part
        when 'month' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_month(r, p_month) t;
        when 'extras' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_extras(r, p_month) t;
        when 'periods' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_rate_periods(r, p_month) t;
        when 'notes' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.sick_notes_missing(r, p_month) t;
        when 'spells' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_sick_spells(r, p_month) t;
        when 'adjustments' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_adjustments(r, p_month) t;
        when 'leavers' then select coalesce(jsonb_agg(to_jsonb(t) order by t.for_month, t.full_name), '[]') into x from public.payroll_late_leavers(r, p_month) t;
        when 'adj_spells' then select coalesce(jsonb_agg(to_jsonb(t) order by t.person_id, t.for_month, t.d_from, t.d_to, t.removed), '[]') into x from public.payroll_adj_spells(r, p_month) t;
        when 'warnings' then x := public.payroll_close_warnings(r, p_month);
        when 'bridge' then x := public.labour_bridge(r, p_month);
        when 'rewards' then x := public.reward_payroll(r, p_month);
        when 'frozen' then x := public.payroll_frozen(r, p_month);
        else raise exception 'Unknown part of the payroll';
      end case;
      res := res || jsonb_build_object(r::text, jsonb_build_object('data', x));
    exception when others then
      res := res || jsonb_build_object(r::text, jsonb_build_object('error', sqlerrm));
    end;
  end loop;
  return res;
end $function$;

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
  return jsonb_build_object('pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where p.contract_type = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;

CREATE OR REPLACE FUNCTION app.guard_pay_changes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  new.moved_from := old.moved_from;
  if new.status = 'approved' and old.status <> 'approved' then
    -- approved after its month was closed: it goes into the first open month, so the sent file stays as it was
    declare first_open date := date_trunc('month', new.effective_date)::date; moved boolean := false;
    begin
      while exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                     where c.restaurant_id = p.restaurant_id and c.month = first_open) loop
        first_open := (first_open + interval '1 month')::date; moved := true;
      end loop;
      if moved then
        new.note := trim(coalesce(new.note, '') || ' (moved from ' || to_char(new.effective_date, 'MM.YYYY') || ': that payroll was already closed)');
        new.moved_from := old.effective_date;
        new.effective_date := first_open;
      end if;
    end;
    perform app.check_deduction_limits(new.person_id, new.restaurant_id, new.kind, new.amount, new.monthly_installment,
                                       new.effective_date, new.id, true);
  end if;
  new.decided_at := now();
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_last_day()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x record; h record; why text := coalesce(current_setting('app.last_day_reason', true), '');
begin
  if auth.uid() is null or new.end_date is not distinct from old.end_date then return new; end if;
  select * into x from app.last_day_needs(new.id, old.end_date, new.end_date);
  if x.closed is not null then
    if not app.is_group_hr() then
      raise exception 'Payroll for % is closed and this last day changes it. Group HR changes it, with a reason', to_char(x.closed, 'MM.YYYY') using errcode = '42501';
    end if;
    if length(why) < 10 then
      raise exception 'This last day changes the closed payroll for %. Write why (10 characters or more): it goes to the payroll provider as a correction',
        to_char(x.closed, 'MM.YYYY') using errcode = '23514';
    end if;
  end if;
  if x.maternity then
    if not app.is_group_hr() then
      raise exception 'This last day changes a maternity leave. Only group HR changes it' using errcode = '42501';
    end if;
    if length(why) < 10 then
      raise exception 'During maternity leave employment ends only if the employee resigns or agrees (ZOR art. 187). Write who asked and when (10 characters or more)'
        using errcode = '23514';
    end if;
  end if;
  if x.sick_note and length(why) < 10 then
    raise exception 'This last day changes a sickness with a doctor''s note. Write why (10 characters or more)' using errcode = '23514';
  end if;
  -- Hours after the last day would be in the payroll file but not in a salary (round 42).
  if new.end_date is not null and new.end_date >= coalesce(new.start_date, new.end_date) then
    select sum(z.hours) as n, max(z.work_date) as upto into h from public.hours_detail z where z.person_id = new.id and z.work_date > new.end_date and z.hours > 0
       and z.work_date <= (now() at time zone 'Europe/Belgrade')::date;
    if h.n > 0 then
      raise exception '% h are recorded after this day, up to %. Choose a later last day, or correct the hours first', round(h.n, 2), to_char(h.upto, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  end if;
  return new;
end $function$;

alter table public.pay_changes add column if not exists one_off boolean not null default false;
comment on column public.pay_changes.one_off is 'An allowance paid once: Repeat allowances leaves it out';
create index if not exists pay_changes_person_date_idx on public.pay_changes (person_id, effective_date);

-- Last month's allowances again: only for people who have none of that kind in the new month yet (a declined one counts as an answer),
-- so a second tap, a retry after a lost reply or two people at once never ask twice. Row rights decide who may ask, as on the person's page.
create or replace function public.repeat_allowances(p_ids uuid[], p_month date) returns integer
language plpgsql set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; n integer;
begin
  if not app.is_group_hr() then raise exception 'Only group HR repeats allowances' using errcode = '42501'; end if;
  if coalesce(cardinality(p_ids), 0) > 2000 then raise exception 'At most 2000 allowances at a time' using errcode = '22023'; end if;
  if exists (select 1 from public.payroll_closes z join public.pay_changes c on c.restaurant_id = z.restaurant_id where c.id = any (p_ids) and z.month = m0) then
    raise exception 'Payroll for % is already closed', to_char(m0, 'MM.YYYY') using errcode = '23514';
  end if;
  perform pg_advisory_xact_lock(hashtext('repeat_allowances ' || m0));
  insert into public.pay_changes (restaurant_id, person_id, kind, allowance_type, amount, effective_date, requested_by, status)
  select c.restaurant_id, c.person_id, 'allowance', coalesce(c.allowance_type, 'other'), c.amount, m0, app.me(), 'pending'
    from public.pay_changes c join public.people p on p.id = c.person_id
   where c.id = any (p_ids) and c.kind = 'allowance' and c.status = 'approved' and date_trunc('month', coalesce(c.moved_from, c.effective_date)) = m0 - interval '1 month'
     and not c.one_off  -- ticked "pay it once": asked for by hand (round 43; before, any note counted as that)
     and p.restaurant_id = c.restaurant_id and (p.end_date is null or p.end_date >= m0)
     and not exists (select 1 from public.pay_changes x where x.person_id = c.person_id and x.kind = 'allowance'
                      and coalesce(x.allowance_type, 'other') = coalesce(c.allowance_type, 'other') and date_trunc('month', coalesce(x.moved_from, x.effective_date)) = m0);
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.repeat_allowances(uuid[], date) from public, anon;
grant execute on function public.repeat_allowances(uuid[], date) to authenticated;

commit;
