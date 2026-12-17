-- Fresh board, package B (17 Dec): what a labour inspector asks for.
-- Owner decision 2: an expired work permit is a hard stop (no rota, clock-in or hours) until renewed; group HR can allow
--   work for up to 30 days with a reason (logged on the person).
-- Owner decision 4: paid leave (Art. 77) and unpaid leave (Art. 78) get the same frozen decision letter and PIN receipt
--   as annual leave.
-- Inspector: a read-only inspection page for the manager on duty: who is here today with contract, CROSO, health
--   certificate and permit; the monthly evidencija per person (paid and clocked times, night, holiday, over 8 h,
--   absence codes, who confirmed); the leave decision register with how each was received.
-- Under 18: a new starter needs a date of birth; under-18s need a parent's consent and the medical fitness finding
--   before the rota or clock-in.
-- Owner decision 3: rest and hour limits stay warnings (nothing changes there).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000142'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000142 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- B1 work permit ------------------------------------------------------------------------------------------------
alter table public.people add column if not exists permit_ok_until date;
alter table public.people add column if not exists permit_ok_reason text;
alter table public.people add column if not exists permit_ok_by uuid references public.people(id);
alter table public.people add column if not exists permit_ok_at timestamptz;

-- Why this person may not work on day d because of the work permit (null = fine). Only people with a permit on file.
create or replace function app.permit_block(pid uuid, d date) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select format('the work permit expired on %s', to_char(c.expires_on, 'DD.MM.YYYY'))
    from public.person_checks c join public.people p on p.id = c.person_id
   where c.person_id = pid and c.item = 'work_permit' and c.expires_on is not null and c.expires_on < d
     and not (p.permit_ok_until is not null and p.permit_ok_until >= d)
   limit 1
$$;
revoke all on function app.permit_block(uuid, date) from public, anon;
grant execute on function app.permit_block(uuid, date) to authenticated;

-- Group HR allows work for up to 30 days while a renewal is on its way. The reason stays on the person (audited).
create or replace function public.allow_work_permit(pid uuid, until date, reason_text text) returns date
language plpgsql security definer set search_path = public, pg_temp as $$
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR can allow work with an expired permit' using errcode = '42501'; end if;
  if coalesce(trim(reason_text), '') = '' then raise exception 'Give a reason, for example the renewal application number' using errcode = '23514'; end if;
  if until is null or until < today or until > today + 30 then raise exception 'Choose a date within the next 30 days' using errcode = '22023'; end if;
  perform set_config('app.permit_ok', 'on', true);
  update public.people set permit_ok_until = until, permit_ok_reason = trim(reason_text), permit_ok_by = app.me(), permit_ok_at = now() where id = pid;
  if not found then raise exception 'This person is no longer there' using errcode = 'P0002'; end if;
  perform set_config('app.permit_ok', 'off', true);
  return until;
end $$;
revoke all on function public.allow_work_permit(uuid, date, text) from public, anon;
grant execute on function public.allow_work_permit(uuid, date, text) to authenticated;

-- the override fields are written only by allow_work_permit
create or replace function app.guard_permit_ok() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  if row(new.permit_ok_until, new.permit_ok_reason, new.permit_ok_by, new.permit_ok_at) is distinct from
     row(old.permit_ok_until, old.permit_ok_reason, old.permit_ok_by, old.permit_ok_at)
     and coalesce(current_setting('app.permit_ok', true), '') <> 'on' then
    raise exception 'Use "Allow work while the permit is renewed" (group HR)' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_permit_ok on public.people;
create trigger guard_permit_ok before update of permit_ok_until, permit_ok_reason, permit_ok_by, permit_ok_at on public.people
  for each row execute function app.guard_permit_ok();

-- hours typed for a day the permit had expired are refused (the clock is stopped at clock-in instead)
create or replace function app.guard_hours_permit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare why text;
begin
  if auth.uid() is null or current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on' then return new; end if;
  if coalesce(new.no_show, false) then return new; end if;
  why := app.permit_block(new.person_id, new.work_date);
  if why is not null then
    raise exception '%: %. Group HR can allow work while the permit is renewed', (select full_name from public.people where id = new.person_id), why
      using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_hours_permit on public.hours;
create trigger guard_hours_permit before insert on public.hours for each row execute function app.guard_hours_permit();

-- Starters: the permit (any time), under-18 papers, and a date of birth for new starters, before the rota or clock-in.
create or replace function app.starter_block(pid uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(
    app.permit_block(pid, (now() at time zone 'Europe/Belgrade')::date),
    case
      when p.agency then null
      when p.date_of_birth is not null and age((now() at time zone 'Europe/Belgrade')::date, p.date_of_birth) < interval '18 years'
           and app.law('u18night')
           and (not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'parental_consent' and c.done_on is not null)
                or not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'medical_fitness' and c.done_on is not null))
        then 'under 18: the parent''s written consent and the medical fitness finding are needed first'
      when p.start_override is not null or not app.law('croso') then null
      when p.start_date is null or p.start_date < (select starter_checks_from from public.group_settings limit 1) then null
      when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
           and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
        then 'the contract is not signed and CROSO registration is not done'
      when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed' and c.done_on is not null)
        then 'the contract is not signed'
      when not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered' and c.done_on is not null)
        then 'CROSO registration is not done'
      when p.date_of_birth is null
        then 'the date of birth is missing (the under-18 rules need it)'
    end)
  from public.people p where p.id = pid
$$;

create or replace function app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when app.permit_block(pid, d) is not null then app.permit_block(pid, d)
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
    when p.week_hours is not null and p.week_hours < coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.law('contract')
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0))
           > (p.week_hours + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                         and eh.week_start = d - (extract(isodow from d)::int - 1)), 0)) * 60
      then format('Above %s''s part-time contract (%s h a week). Ask them to agree to extra hours, ask HR to change the contract, or give the shift to someone else', p.full_name,
                  round(p.week_hours + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                                  and eh.week_start = d - (extract(isodow from d)::int - 1)), 0), 1))
  end
  from public.people p where p.id = pid
$function$;


-- B2 paid and unpaid leave letters ------------------------------------------------------------------------------
create or replace function app.leave_letter_data(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  q record; p record; co record; ap text; rname text; yr int; d int; per jsonb := '{}'; total int := 0;
  ent numeric; big_before boolean; part text; back date; carry numeric; used_before numeric; h1 int; from_prev int := 0;
begin
  select * into q from public.requests where id = req;
  if q is null or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') or q.status <> 'approved' then return null; end if;
  select * into p from public.people where id = q.person_id;
  select c.* into co from public.companies c
   where c.id = coalesce(p.employer_id, (select r.company_id from public.restaurants r where r.id = q.restaurant_id));
  select full_name into ap from public.people where id = q.decided_by;
  select name into rname from public.restaurants where id = q.restaurant_id;
  -- fresh board B: paid leave (Art. 77) and unpaid leave (Art. 78) get the same written decision
  if q.kind in ('paid_leave', 'unpaid_leave') then
    select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
     where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
       and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                       where r.id = q.restaurant_id and ph.day = g::date);
    return jsonb_build_object(
      'kind', q.kind, 'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
      'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                   'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
      'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
      'asked_on', (q.created_at at time zone 'Europe/Belgrade')::date,
      'start', q.start_date, 'end', q.end_date, 'back', back,
      'days', case when q.kind = 'paid_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.start_date)::int)
                   + case when extract(year from q.end_date) > extract(year from q.start_date) then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.end_date)::int) else 0 end
                   else (q.end_date - q.start_date + 1) end,
      'reason', nullif(trim(coalesce(q.reason, q.note, '')), ''), 'year', extract(year from q.start_date)::int, 'wording', 1);
  end if;
  yr := extract(year from q.start_date)::int;
  for d in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    total := total + app.annual_leave_days(q.person_id, q.start_date, q.end_date, d);
    if app.annual_leave_days(q.person_id, q.start_date, q.end_date, d) > 0 then
      per := per || jsonb_build_object(d::text, app.annual_leave_days(q.person_id, q.start_date, q.end_date, d));
    end if;
  end loop;
  -- Days carried over from last year are used first, up to 30 June (Art. 73): label them with last year.
  carry := coalesce(app.carry_in(q.person_id, yr), 0);
  if carry > 0 and q.start_date <= make_date(yr, 6, 30) then
    select coalesce(sum(app.annual_leave_days(x.person_id, x.start_date, least(x.end_date, make_date(yr, 6, 30)), yr)), 0) into used_before
      from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
       and x.id <> q.id and x.start_date < q.start_date and x.start_date >= make_date(yr, 1, 1);
    h1 := app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr);
    from_prev := least(greatest(carry - used_before, 0), h1)::int;
  end if;
  ent := app.leave_entitlement(q.person_id, yr);
  -- "Prvi deo" = the first block of at least 10 working days in the year (Art. 73); later leave is "drugi deo".
  select exists (select 1 from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
                   and x.id <> q.id and x.start_date < q.start_date and extract(year from x.start_date) = yr
                   and app.annual_leave_days(x.person_id, x.start_date, x.end_date, yr) >= 10) into big_before;
  part := case when total >= ent and not big_before then 'whole'
               when big_before then 'second'
               when total >= 10 then 'first'
               else null end;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object(
    'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
    'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                 'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
    'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
    'start', q.start_date, 'end', q.end_date, 'back', back, 'days', total, 'per_year', per,
    'from_last_year', from_prev, 'year', yr, 'entitlement', ent, 'part', part, 'wording', 1);
end $function$;
create or replace function app.leave_letter_sync()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare cur record; live boolean; dat jsonb; v int; cid uuid;
begin
  if new.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') then return null; end if;
  select * into cur from public.leave_letters where request_id = new.id and voided_at is null;
  live := found;
  if live and (new.status <> 'approved' or new.start_date::text <> cur.data ->> 'start'
                             or new.end_date::text <> cur.data ->> 'end') then
    update public.leave_letters set voided_at = now(),
           void_reason = case when new.status <> 'approved' then 'Leave ' || new.status else 'Dates corrected' end
     where id = cur.id;
    live := false;
  end if;
  if new.status = 'approved' and not live then
    dat := app.leave_letter_data(new.id);
    if dat is null then return null; end if;
    select coalesce(max(version), 0) + 1 into v from public.leave_letters where request_id = new.id;
    select coalesce(p.employer_id, r.company_id) into cid from public.people p join public.restaurants r on r.id = new.restaurant_id where p.id = new.person_id;
    insert into public.leave_letters (request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
    values (new.id, v, new.person_id, new.restaurant_id, cid,
            upper(left(new.id::text, 8)) || case when v > 1 then '/' || v else '' end,
            dat, encode(digest(dat::text, 'sha256'), 'hex'));
  end if;
  return null;
end $function$

;

-- B3 inspection: read-only, for the manager on duty, the GM, group HR and owners of that restaurant -------------
create or replace function app.can_inspect(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.my_rank(rid) >= app.role_rank('manager') or app.is_group_hr() or app.is_owner()
$$;
revoke all on function app.can_inspect(uuid) from public, anon;
grant execute on function app.can_inspect(uuid) to authenticated;

-- Who is rostered or clocked in today, with the papers an inspector asks to see.
create or replace function public.inspection_today(rid uuid) returns table (
  person_id uuid, full_name text, job_title text, shift_start timestamp, shift_end timestamp, clocked_in timestamptz, clocked_out timestamptz,
  contract_on date, croso_on date, health_until date, permit_until date, permit_ok_until date, under_18 boolean, parental_consent boolean,
  medical_fitness boolean, agency boolean, blocked text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  with who as (
    select s.person_id from public.shifts s where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    union select c.person_id from public.clock_entries c where c.restaurant_id = rid and (c.work_date = d or c.out_at is null) and c.in_at > now() - interval '16 hours'
  )
  select p.id, p.full_name, p.job_title,
         (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
         (select max(s.end_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
         (select min(c.in_at) from public.clock_entries c where c.person_id = p.id and c.restaurant_id = rid and c.in_at > now() - interval '16 hours'),
         (select max(c.out_at) from public.clock_entries c where c.person_id = p.id and c.restaurant_id = rid and c.in_at > now() - interval '16 hours'
            and not exists (select 1 from public.clock_entries c2 where c2.person_id = p.id and c2.out_at is null and c2.in_at > now() - interval '16 hours')),
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'contract_signed'),
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'croso_registered'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'work_permit'),
         p.permit_ok_until,
         p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years',
         exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'parental_consent' and c.done_on is not null),
         exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'medical_fitness' and c.done_on is not null),
         coalesce(p.agency, false),
         app.starter_block(p.id)
    from public.people p join who on who.person_id = p.id
   order by 4 nulls last, p.full_name;
end $$;
revoke all on function public.inspection_today(uuid) from public, anon;
grant execute on function public.inspection_today(uuid) to authenticated;

-- The monthly hours record (evidencija), one row per person and day: worked hours with the clocked times next to the
-- paid ones and who confirmed or changed them, and absence days with their code
-- (GO annual leave, BO sickness, PO paid leave, NO unpaid leave, PD maternity / child care).
create or replace function public.evidencija(rid uuid, month date) returns table (
  person_id uuid, full_name text, job_title text, work_date date, code text, start_at timestamp, end_at timestamp, break_min int,
  hours numeric, night_hours numeric, holiday_hours numeric, over_8 numeric, clock_in timestamp, clock_out timestamp,
  source text, confirmed_by text, confirmed_at timestamptz, note text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select h.person_id, p.full_name, p.job_title, h.work_date, 'RAD'::text, h.start_at, h.end_at, h.break_min,
         round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2),
         round(coalesce(h.calc_night, app.night_minutes(h.start_at, h.end_at, '22:00', '06:00') / 60.0), 2),
         round(coalesce(h.calc_holiday, 0), 2),
         greatest(round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0) - 8, 2), 0),
         h.clock_in, h.clock_out, h.source, cb.full_name, h.confirmed_at, h.note
    from public.hours h join public.people p on p.id = h.person_id
    left join public.people cb on cb.id = h.confirmed_by
   where h.restaurant_id = rid and h.work_date between m0 and m1 and not coalesce(h.no_show, false)
  union all
  select q.person_id, p.full_name, p.job_title, g::date,
         case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end,
         null, null, null, null, null, null, null, null, null, q.kind, dp.full_name, q.decided_at, nullif(trim(coalesce(q.reason, '')), '')
    from public.requests q join public.people p on p.id = q.person_id
    left join public.people dp on dp.id = q.decided_by
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
   where q.restaurant_id = rid and q.status = 'approved' and q.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity')
     and q.start_date <= m1 and q.end_date >= m0
     and not (q.checked_days is not null and g::date = any (q.checked_days))
  order by 2, 4, 6 nulls last;
end $$;
revoke all on function public.evidencija(uuid, date) from public, anon;
grant execute on function public.evidencija(uuid, date) to authenticated;

-- Leave decisions issued in a period, with how and when each was received.
create or replace function public.leave_register(rid uuid, d_from date, d_to date) returns table (
  letter_id uuid, request_id uuid, number text, full_name text, kind text, start_date date, end_date date, days numeric,
  issued_at timestamptz, received_at timestamptz, received_how text, voided_at timestamptz, void_reason text, late boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select l.id, l.request_id, l.number, p.full_name, coalesce(l.data ->> 'kind', 'annual_leave'), (l.data ->> 'start')::date, (l.data ->> 'end')::date,
         (l.data ->> 'days')::numeric, l.issued_at, l.received_at, l.received_how, l.voided_at, l.void_reason,
         coalesce(l.data ->> 'kind', 'annual_leave') = 'annual_leave' and (l.data ->> 'start')::date - (l.issued_at at time zone 'Europe/Belgrade')::date < 15
    from public.leave_letters l join public.people p on p.id = l.person_id
   where l.restaurant_id = rid
     and ((l.issued_at at time zone 'Europe/Belgrade')::date between d_from and d_to
          or ((l.data ->> 'start')::date <= d_to and (l.data ->> 'end')::date >= d_from))
   order by l.issued_at desc;
end $$;
revoke all on function public.leave_register(uuid, date, date) from public, anon;
grant execute on function public.leave_register(uuid, date, date) to authenticated;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 57 $$;

commit;
