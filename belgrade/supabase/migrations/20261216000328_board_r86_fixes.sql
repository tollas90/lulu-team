-- Round 86. Leave that would count 0 working days is refused; requests show the days they use; Payroll names absences
-- on planned days that do not count, and days the restaurant was closed all day; group HR is told of a closed day.
begin;
create or replace function public.request_days(reqs uuid[]) returns table (id uuid, days integer, planned integer) language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id,
         (select coalesce(sum(case when q.kind = 'annual_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, y) else app.leave_days(q.person_id, q.start_date, q.end_date, y) end), 0)::int
            from generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) y),
         (select count(distinct s.work_date)::int from public.shifts s where s.person_id = q.person_id and s.kind = 'work' and s.work_date between q.start_date and q.end_date
             and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = q.restaurant_id and ph.day = s.work_date))
    from public.requests q
   where q.id = any (reqs[1:500]) and q.end_date <= q.start_date + 730
     and (q.person_id = app.me() or app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1))
$$;
revoke all on function public.request_days(uuid[]) from public, anon;
grant execute on function public.request_days(uuid[]) to authenticated;
-- the lists for Payroll: hourly people on the rota of a day closed all day, and absences whose planned days do not all count
create or replace function app.closed_gaps(pids uuid[], m0 date, m1 date) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('day', y.work_date, 'reason', y.closed_reason, 'people', y.people) order by y.work_date), '[]'::jsonb) from (
    select g.work_date, c.closed_reason, jsonb_agg(distinct jsonb_build_object('person_id', g.person_id, 'name', g.full_name)) as people
      from app.missing_hours(null, pids, m0, m1) g join public.daily_closes c on c.restaurant_id = g.restaurant_id and c.business_date = g.work_date and c.closed_all_day
     group by 1, 2) y
$$;
create or replace function app.uncounted_days(pids uuid[], m0 date, m1 date) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('person_id', z.person_id, 'name', z.full_name, 'from', z.a, 'to', z.b, 'planned', z.planned, 'days', z.days) order by z.full_name, z.a), '[]'::jsonb) from (
    select q.person_id, p.full_name, x.a, x.b,
           (select count(distinct o.work_date) from public.open_shifts o where o.from_person = q.person_id and o.reason in ('sick', 'leave') and o.work_date between x.a and x.b
               and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country where r.id = p.restaurant_id and ph.day = o.work_date)) as planned,
           app.leave_days(q.person_id, x.a, x.b, extract(year from m0)::int) as days
      from public.requests q join public.people p on p.id = q.person_id
      cross join lateral (select greatest(q.start_date, m0) as a, least(q.end_date, m1) as b) x
     where q.person_id = any (pids) and q.status = 'approved' and q.kind in ('sick', 'annual_leave', 'paid_leave') and x.a <= x.b) z
   where z.planned > z.days
$$;
revoke all on function app.closed_gaps(uuid[], date, date), app.uncounted_days(uuid[], date, date) from public, anon, authenticated;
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
       group by 1, 2) y), 'hourly_gaps', (select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'days', y.days) order by y.full_name), '[]'::jsonb) from (
      select g.person_id, g.full_name, jsonb_agg(distinct g.work_date) as days
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g
       where not exists (select 1 from public.daily_closes c where c.restaurant_id = g.restaurant_id and c.business_date = g.work_date and c.closed_all_day) group by 1, 2) y),
    'closed_gaps', app.closed_gaps((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'uncounted', app.uncounted_days((select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1),
    'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'unrated', (select coalesce(jsonb_agg(to_jsonb(u)), '[]'::jsonb) from app.unrated(rid, m0) u),
    'unrated_closed', (select coalesce(jsonb_agg(to_jsonb(u) || jsonb_build_object('month', c.month) order by c.month), '[]'::jsonb) from public.payroll_closes c cross join lateral app.unrated(c.restaurant_id, c.month) u
                        where c.restaurant_id = rid and c.month < m0 and c.month >= (m0 - interval '6 months')::date and (u.hours > 0 or u.rate_from is not null)), 'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
CREATE OR REPLACE FUNCTION app.notify_closed_day(c daily_closes, what text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who text := coalesce((select full_name from public.people where id = app.me()), 'System'); d text := to_char(c.business_date, 'DD.MM.YYYY');
begin
  select name into rn from public.restaurants where id = c.restaurant_id;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'closed_day', c.id::text || ':' || what || ':' || extract(epoch from clock_timestamp())::bigint,
         case when what = 'undo' then 'Closed all day undone' else 'Closed all day' end,
         format(case when what = 'undo' then '%s: %s removed "closed all day" for %s.' else '%s: %s marked %s as closed all day.' end, rn, who, d),
         case when what = 'undo' then 'Poništeno "zatvoreno ceo dan"' else 'Zatvoreno ceo dan' end,
         format(case when what = 'undo' then '%s: %s je poništio/la "zatvoreno ceo dan" za %s.' else '%s: %s je označio/la da je %s bilo zatvoreno ceo dan.' end, rn, who, d),
         '#/end?r=' || c.restaurant_id || '&d=' || c.business_date
    from public.role_assignments ra
   where (ra.restaurant_id is null or ra.restaurant_id = c.restaurant_id) and ra.role::text in ('owner', 'group_hr') and app.role_live(ra) and ra.person_id is distinct from app.me()
  on conflict do nothing;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_requests()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  if new.end_date > new.start_date + 730 then raise exception 'These dates are too far apart' using errcode = '22023'; end if;
  -- an agency or student-service worker is not our employee: their agency gives leave, here only the rota changes
  if (new.kind in ('annual_leave', 'paid_leave', 'maternity') or (new.kind = 'unpaid_leave' and new.reason is distinct from 'Did not come to work'))
     and exists (select 1 from public.people p where p.id = new.person_id and p.agency) then
    raise exception 'The agency gives its workers their leave. Here they ask for a day off, so the rota is right' using errcode = '23514';
  end if;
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
     and new.status = 'approved' and not (app.is_group_hr() or app.hr_late()) then
    raise exception 'Payroll for that month is already closed. Group HR records it, and it goes into the next file as a correction' using errcode = '23514';
  end if;
  -- annual leave is asked for at least 15 days ahead (a manager recording it for someone may do it sooner)
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15', new.restaurant_id)
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and new.reason ~* '^\s*(religious holiday|verski praznik)' then
    if current_setting('app.taking_out', true) is distinct from 'on' then
      new.reason := app.guard_religious(new);
    end if;
  elsif new.kind = 'paid_leave' and new.reason ~* '^\s*(called to court|poziv suda)' then
    null;   -- a summons by a court or state body is paid (Art. 114) and not one of the 5 days
  elsif new.kind = 'paid_leave' and app.law('paid5', new.restaurant_id) then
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
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje|religious holiday|called to court|poziv suda)';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
      using errcode = '23514';
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    -- round 86: leave that uses no day would give a decision for 0 days and no pay
    if (select coalesce(sum(app.annual_leave_days(new.person_id, new.start_date, new.end_date, y)), 0) from generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) y) = 0
       and not exists (select 1 from public.requests s where s.person_id = new.person_id and s.kind in ('sick', 'maternity') and s.status = 'approved' and s.start_date <= new.end_date and s.end_date >= new.start_date) then
      raise exception 'None of these days counts as leave: they are not your usual working days, or they are public holidays. Ask for a day off, or ask HR to check the usual working days' using errcode = '22023';
    end if;
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (app.hr_late() and (coalesce(trim(new.note), '') <> '' or exists (select 1 from public.request_notes rn where rn.request_id = new.id)))
     and not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr()) then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $function$;
commit;
