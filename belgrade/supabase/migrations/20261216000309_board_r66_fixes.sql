-- Five boards, round 66: nobody changes the contracted hours on their own record; a GM who has left is no auditor; a restaurant that
-- borrowed someone is told when they cannot come; loan instalments wait in months without pay. No existing row is changed.
begin;
-- 1. Nobody but an owner changes the contracted hours on their own record
CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title)
     or (old.id = app.me() and not app.is_owner() and (new.work_days is distinct from old.work_days or new.week_hours is distinct from old.week_hours)) then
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
    if old.user_id is not null and old.id <> app.me()
       and not exists (select 1 from auth.users u where u.id = old.user_id and u.email like 'staff-%@pin.lafayette.rs') then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;
-- 2. A GM who has left is no GM and no auditor
CREATE OR REPLACE FUNCTION app.has_gm_role(pid uuid, rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text = 'gm' and app.role_live(ra)
                   and exists (select 1 from public.people p where p.id = pid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
                   and (rid is null or ra.restaurant_id = rid or ra.restaurant_id is null))
$function$;
-- 3. A borrowed person is away: the restaurant that borrowed them is told, without the reason
create or replace function app.tell_borrower(pid uuid, d0 date, d1 date) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare x record; nm text; t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  select full_name into nm from public.people where id = pid;
  for x in select o.restaurant_id as rid, r.name as rn, count(*) as n, min(o.work_date) as first_day
             from public.open_shifts o join public.restaurants r on r.id = o.restaurant_id
            where o.from_person = pid and o.filled_at is null and o.work_date between greatest(d0, t) and d1 and o.restaurant_id <> app.home_on(pid, o.work_date)
            group by 1, 2 loop
    perform app.notify(m.person_id, 'borrow_away', pid::text || ':' || x.rid::text || ':' || x.first_day::text, 'Borrowed shift to cover again',
        format('%s cannot come to %s. Shifts to cover: %s, the first on %s', nm, x.rn, x.n, app.day_en(x.first_day)),
        'Smena na pozajmici ponovo bez osobe',
        format('%s ne može da dođe u restoran %s. Smene za pokrivanje: %s, prva %s', nm, x.rn, x.n, app.day_sr(x.first_day)),
        '#/rota?r=' || x.rid || '&w=' || (x.first_day - (extract(isodow from x.first_day)::int - 1)))
      from (select distinct ra.person_id from public.role_assignments ra
             where ra.restaurant_id = x.rid and ra.role::text in ('gm', 'manager') and app.role_live(ra) and ra.person_id <> pid and ra.person_id is distinct from app.me()) m;
  end loop;
end $function$;
revoke execute on function app.tell_borrower(uuid, date, date) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.leave_frees_shifts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved'
       and new.start_date = old.start_date and new.end_date = old.end_date) then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  update public.open_shifts set reason = case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
   where from_person = new.person_id and reason = 'no_show' and filled_at is null and work_date between new.start_date and new.end_date;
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
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1
    and not exists (select 1 from public.open_shifts o where o.restaurant_id = g.restaurant_id and o.from_person = g.person_id
                     and o.work_date = g.work_date and o.start_at = g.start_at);
  perform set_config('app.quiet', 'off', true);
  perform app.tell_borrower(new.person_id, new.start_date, new.end_date);
  return new;
end $function$;
-- 4. An instalment is not taken in a month with no pay (maternity, unpaid leave, sickness from day 31 the whole month): the plan moves on
create or replace function app.no_pay_month(pid uuid, m date) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  with p as (select p.*, date_trunc('month', m)::date as m0, (date_trunc('month', m) + interval '1 month - 1 day')::date as m1 from public.people p where p.id = pid),
  d as (select g::date as day from p cross join lateral generate_series(greatest(p.m0, coalesce(p.start_date, p.m0)), least(p.m1, coalesce(p.end_date, p.m1)), interval '1 day') g
         where extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[])))
  select exists (select 1 from d)
     and not exists (select 1 from public.hours h, p where h.person_id = pid and h.work_date between p.m0 and p.m1 and not coalesce(h.no_show, false))
     and not exists (select 1 from d where not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and d.day between q.start_date and q.end_date
                       and (q.kind in ('maternity', 'unpaid_leave')
                            or q.kind = 'sick' and d.day >= app.sick_chain_start(pid, d.day) + 30 and app.law_at('sick31', d.day, app.home_on(pid, d.day)))))
$function$;
-- the months without pay between the first month of an instalment plan and a month, both included
create or replace function app.pay_pauses(pid uuid, d0 date, upto date) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select coalesce(jsonb_agg(to_char(g, 'YYYY-MM-DD') order by g), '[]'::jsonb)
    from generate_series(date_trunc('month', d0), date_trunc('month', least(upto, d0 + 1830)), interval '1 month') g where app.no_pay_month(pid, g::date)
$function$;
create or replace function public.pay_pauses(p_people uuid[], p_upto date) returns table(person_id uuid, months jsonb) language sql stable set search_path to 'public', 'pg_temp' as $function$
  select c.person_id, app.pay_pauses(c.person_id, min(c.effective_date), p_upto) from public.pay_changes c
   where c.person_id = any (p_people[1:500]) and c.status = 'approved' and c.monthly_installment is not null and c.monthly_installment < c.amount and c.effective_date <= p_upto
   group by c.person_id
$function$;
revoke execute on function app.no_pay_month(uuid, date), app.pay_pauses(uuid, date, date), public.pay_pauses(uuid[], date) from public, anon;
revoke execute on function app.no_pay_month(uuid, date) from authenticated;
grant execute on function app.pay_pauses(uuid, date, date), public.pay_pauses(uuid[], date) to authenticated;
CREATE OR REPLACE FUNCTION app.payroll_freeze(rid uuid, m0 date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m1 date := (m0 + interval '1 month - 1 day')::date; ex jsonb; ids uuid[];
begin
  select array_agg(distinct (e ->> 'person_id')::uuid) into ids
    from public.payroll_snapshots s cross join lateral jsonb_array_elements(s.rows_json) e
   where s.restaurant_id = rid and s.month = m0;
  ids := coalesce(ids, '{}');
  -- payroll_extras before the snapshot carries extras_json: the live figures
  select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) into ex from public.payroll_extras(rid, m0) e;
  update public.payroll_snapshots s set periods_json = (select coalesce(jsonb_agg(to_jsonb(pp)), '[]'::jsonb) from app.payroll_rate_periods_live(rid, m0) pp),
    extras_json = ex,
    spells_json = (select coalesce(jsonb_agg(to_jsonb(ss)), '[]'::jsonb) from app.sick_spells_live(rid, m0) ss),
    people_json = (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'payroll_no', p.payroll_no,
                     'maternity_days', coalesce((select sum(least(q.end_date, m1) - greatest(q.start_date, m0) + 1) from public.requests q
                                                  where q.person_id = p.id and q.restaurant_id = rid and q.kind = 'maternity' and q.status = 'approved'
                                                    and q.start_date <= m1 and q.end_date >= m0), 0),
                     'child_birth_date', (select q.child_birth_date from public.requests q where q.person_id = p.id and q.restaurant_id = rid
                                            and q.kind = 'maternity' and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
                                            and q.child_birth_date is not null order by q.start_date limit 1))), '[]'::jsonb)
                   from public.people p where p.id = any (ids)),
    items_json = (select coalesce(jsonb_agg(jsonb_build_object('person_id', c.person_id, 'restaurant_id', c.restaurant_id, 'kind', c.kind,
                     'amount', c.amount, 'allowance_type', c.allowance_type, 'monthly_installment', c.monthly_installment,
                     'pauses', case when c.monthly_installment < c.amount then app.pay_pauses(c.person_id, c.effective_date, m0) else '[]'::jsonb end, 'effective_date', c.effective_date, 'decided_at', c.decided_at) order by c.id), '[]'::jsonb)
                  from public.pay_changes c where c.status = 'approved' and c.kind <> 'rate_change' and c.effective_date <= m1 and c.person_id = any (ids))
  where s.restaurant_id = rid and s.month = m0 and s.extras_json is null;
end $function$;
CREATE OR REPLACE FUNCTION public.stop_pay_item(item uuid, why text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c record; home uuid; nm text; whose text; m date; k int := 0; paid numeric; o uuid; t date := (now() at time zone 'Europe/Belgrade')::date; msg_en text; msg_sr text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or an owner stops a pay item' using errcode = '42501'; end if;
  select * into c from public.pay_changes where id = item for update;
  if c is null then raise exception 'Pay item not found' using errcode = 'P0002'; end if;
  if c.kind = 'rate_change' or c.status <> 'approved' then raise exception 'Only an approved pay item can be stopped' using errcode = '23514'; end if;
  if c.person_id = app.me() or not app.outranks(c.person_id, c.restaurant_id) then raise exception 'Only someone ranked above this person can decide their pay' using errcode = '42501'; end if;
  if c.requested_by = app.me() then raise exception 'You asked for this item, so someone else stops it' using errcode = '42501'; end if;
  if length(trim(coalesce(why, ''))) < 3 then raise exception 'Give a reason' using errcode = '23514'; end if;
  select restaurant_id, full_name into home, whose from public.people where id = c.person_id;
  -- months already sent to payroll
  m := date_trunc('month', c.effective_date)::date;
  while exists (select 1 from public.payroll_closes x where x.restaurant_id = home and x.month = m) loop
    -- only a month whose file had them: not the ones closed after they left or while they were away (round 62)
    -- nor a month without pay: no instalment is taken in it (round 66)
    if c.monthly_installment < c.amount and app.no_pay_month(c.person_id, m) then null;
    elsif not exists (select 1 from public.payroll_snapshots s where s.restaurant_id = home and s.month = m)
       or exists (select 1 from public.payroll_snapshots s, jsonb_array_elements(s.rows_json) j where s.restaurant_id = home and s.month = m and j ->> 'person_id' = c.person_id::text) then k := k + 1; end if;
    m := (m + interval '1 month')::date;
  end loop;
  paid := least(c.amount, k * coalesce(c.monthly_installment, c.amount));
  if paid >= c.amount then raise exception 'This item is already in a closed payroll. Put the difference in as a new pay item' using errcode = '23514'; end if;
  select full_name into nm from public.people where id = app.me();
  perform set_config('app.stop_item', item::text, true);
  update public.pay_changes set status = case when paid = 0 then 'rejected' else status end, amount = case when paid = 0 then amount else paid end,
         note = trim(coalesce(note, '') || format(' (Stopped / Zaustavljeno %s, %s: %s. %s RSD)', to_char(t, 'DD.MM.YYYY'), nm, trim(why), to_char(c.amount, 'FM999999999990')))
   where id = item;
  perform set_config('app.stop_item', '', true);
  msg_en := format('%s stopped a pay item of %s: %s RSD from %s. Reason: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  msg_sr := format('%s je zaustavio/la stavku zarade za %s: %s RSD od %s. Razlog: %s', nm, whose, to_char(c.amount, 'FM999999999990'), to_char(c.effective_date, 'DD.MM.YYYY'), trim(why));
  for o in select x from app.owner_ids(c.restaurant_id) x where x <> c.person_id union select c.requested_by where c.requested_by <> c.person_id loop
    perform app.notify(o, 'pay_item_stopped', item::text, 'Pay item stopped', msg_en, 'Stavka zarade zaustavljena', msg_sr, '#/person?id=' || c.person_id || '&section=pay');
  end loop;
  return case when paid = 0 then 'removed' else 'ended' end;
end $function$;
commit;
