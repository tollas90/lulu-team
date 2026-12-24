-- Five boards, round 65: a contract change dated ahead does not touch the rota or leave before its day; a wrong contract or its
-- date can be corrected; a manager's notice of a corrective action opens Audits. No existing row is changed.
begin;
-- 1. A contract change dated ahead does not touch the rota, leave or payroll before its day. The hours a week that hold for a whole
--    week: the higher of its first and last day (none = full time), so the week in which they change is not blocked.
create or replace function app.wh_week(pid uuid, d date, cur numeric) returns numeric language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select case when a is null or b is null then null else greatest(a, b) end
    from (select app.wh_on(pid, d - (extract(isodow from d)::int - 1), cur) as a, app.wh_on(pid, d - (extract(isodow from d)::int - 1) + 6, cur) as b) x
$function$;
-- the last day of employment: the last day, or the day before employment became casual, student or second-job work
create or replace function app.employed_until(pid uuid, ended date, ct text) returns date language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select case when ct in ('temporary', 'student', 'supplementary')
              then least(ended, coalesce((select max(t.valid_until) from public.contract_terms t where t.person_id = pid and t.contract_type not in ('temporary', 'student', 'supplementary')), date '1900-01-01'))
              else ended end
$function$;
revoke execute on function app.wh_week(uuid, date, numeric), app.employed_until(uuid, date, text) from public, anon;
grant execute on function app.wh_week(uuid, date, numeric), app.employed_until(uuid, date, text) to authenticated;
CREATE OR REPLACE FUNCTION app.shift_legal_block(pid uuid, rid uuid, d date, s timestamp without time zone, e timestamp without time zone, brk integer, skip uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when app.permit_block(pid, d) is not null then app.permit_block(pid, d)
    when app.contract_block(pid, d) is not null then app.contract_block(pid, d)
    when not app.rules_on(rid) or s is null or e is null then null
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('u18night', rid)
      then 'Under 18: no work between 22:00 and 06:00'
    when p.no_nights_until is not null and d <= p.no_nights_until and app.night_minutes(s, e, '22:00', '06:00') > 0
         and app.law('protnight', rid)
      then case when app.sees_family(pid) then 'Protected period: no work between 22:00 and 06:00' else 'Needs a document from HR before this shift' end
    when p.no_nights_until is not null and app.law('protnight', rid) and (
           (d <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)) <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then case when app.sees_family(pid) then 'Protected period: no overtime (over 8 h a day or 40 h a week)' else 'Needs a document from HR before this shift' end
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years'
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0)) > 480
         and app.law('u18day', rid)
      then 'Under 18: no more than 8 h on one day'
    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.law('u18day', rid)
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)) > 35 * 60
      then 'Under 18: no more than 35 h in a week'
    when app.night_minutes(s, e, '22:00', '06:00') > 0 and app.law('protnight', rid) and app.night_consent_missing(pid, d)
      then case when app.sees_family(pid) then 'Parent of a young child: night work (22:00 to 06:00) needs their written consent. Group HR or the GM records it on their page'
                else 'Needs a document from HR before this shift' end
    when app.law('protnight', rid) and (
           (app.night_consent_missing(pid, d)
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (app.night_consent_missing(pid, greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)))
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then case when app.sees_family(pid) then 'Parent of a young child: overtime (over 8 h a day or 40 h a week) needs their written consent. Group HR or the GM records it on their page'
                else 'Needs a document from HR before this shift' end
    when wk.h is not null and wk.h < coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.law('contract', rid)
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0))
           > (wk.h + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                         and eh.week_start = d - (extract(isodow from d)::int - 1)), 0)) * 60
      then format('Above %s''s part-time contract (%s h a week). Ask them to agree to extra hours, ask HR to change the contract, or give the shift to someone else', p.full_name,
                  round(wk.h + coalesce((select sum(eh.hours) from public.extra_hours eh where eh.person_id = pid and eh.agreed_at is not null
                                                  and eh.week_start = d - (extract(isodow from d)::int - 1)), 0), 1))
  end
  from public.people p cross join lateral (select app.wh_week(p.id, d, p.week_hours) as h) wk where p.id = pid
$function$;
CREATE OR REPLACE FUNCTION public.rota_warnings(rid uuid, week date)
 RETURNS TABLE(person_id uuid, full_name text, work_date date, warning text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select * from app.rota_warnings_base(rid, week)
  union all
  select * from app.rota_cert_warnings(rid, week)
  union all
  (with s as (
     select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until, app.wh_week(p.id, week, p.week_hours) as week_hours, sh.restaurant_id,
            (app.real_minutes(sh.start_at, sh.end_at) - sh.break_min) / 60.0 as h,
            app.night_minutes(sh.start_at, sh.end_at, '22:00', '06:00') as night_m
     from public.shifts sh join public.people p on p.id = sh.person_id
     where sh.kind = 'work' and sh.work_date between week and week + 6 and (app.can(rid, 'rota_edit', 1) or current_setting('app.lead_warn', true) = 'on')
       and sh.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid
                              and s2.work_date between week and week + 6)
   ),
   minor as (select * from s where date_of_birth is not null and age(work_date, date_of_birth) < interval '18 years'),
   prot as (select * from s where no_nights_until is not null and work_date <= no_nights_until),
   minor_day as (select person_id, min(full_name) as full_name, work_date, sum(h) as h from minor group by person_id, work_date)
   select distinct f.person_id, f.full_name, f.work_date,
          case when app.sees_family(f.person_id) then f.warning else 'Needs a document from HR before this shift' end
     from (select person_id, full_name, work_date, 'Parent of a young child: night work needs their written consent' as warning from s
     where night_m > 0 and restaurant_id = rid and app.law('protnight', rid) and app.night_consent_missing(person_id, work_date)
   union all
   select person_id, min(full_name), work_date, format('Parent of a young child: %s h on one day; over 8 h needs their written consent', round(sum(h), 1))
     from s where app.law('protnight', rid) group by person_id, work_date having sum(h) > 8 and app.night_consent_missing(person_id, work_date)
   union all
   select person_id, min(full_name), null::date, format('Parent of a young child: %s h this week; over %s h needs their written consent',
            round(sum(h), 1), round(coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)))
     from s where app.law('protnight', rid) group by person_id
     having sum(h) > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.night_consent_missing(person_id, max(work_date))) f
   union all
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor where night_m > 0 and app.law('u18night', rid)
   union all
   select person_id, full_name, work_date, format('Under 18: %s h on one day; the limit is 8 h', round(h, 1)) from minor_day where h > 8 and app.law('u18day', rid)
   union all
   select person_id, min(full_name), null::date, format('Under 18: %s h this week; the limit is 35 h', round(sum(h), 1))
     from minor where app.law('u18day', rid) group by person_id having sum(h) > 35
   union all
   select distinct g.person_id, g.full_name, g.work_date,
          case when app.sees_family(g.person_id) then g.warning else 'Needs a document from HR before this shift' end
     from (select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' as warning from prot where night_m > 0 and app.law('protnight', rid)
   union all
   select person_id, min(full_name), work_date, format('Protected period: %s h on one day; no overtime above 8 h', round(sum(h), 1))
     from prot where app.law('protnight', rid) group by person_id, work_date having sum(h) > 8
   union all
   select person_id, min(full_name), null::date, format('Protected period: %s h this week; no overtime above %s h',
            round(sum(h), 1), round(coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)))
     from prot where app.law('protnight', rid) group by person_id having sum(h) > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)) g
   union all
   select person_id, min(full_name), null::date, format('%s h this week; the contract is %s h', round(sum(h), 1), round(min(week_hours), 1))
     from s where week_hours is not null and app.law('contract', rid) group by person_id having sum(h) > min(week_hours))
$function$;
CREATE OR REPLACE FUNCTION app.lead_warnings(rid uuid, dep uuid, w0 date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare out_ jsonb;
begin
  perform set_config('app.lead_warn', 'on', true);
  select coalesce(jsonb_agg(to_jsonb(x) order by x.work_date nulls first, x.full_name), '[]'::jsonb) into out_ from (
    select w.person_id, w.full_name, w.work_date,
           case when w.warning ~* '(protected period|sick leave|pregnan|small child|maternity)' then 'Not allowed for this person: ask the manager' else w.warning end as warning
      from public.rota_warnings(rid, w0) w
      join public.people p on p.id = w.person_id where p.department_id = dep
    union all
    select p.id, p.full_name, null::date, format('%s h this week; over 40 h', round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1))
      from public.shifts s join public.people p on p.id = s.person_id
     where p.department_id = dep and s.kind = 'work' and s.work_date between w0 and w0 + 6 and app.wh_week(p.id, w0, p.week_hours) is null
     group by p.id, p.full_name having sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) > 40 * 60) x;
  perform set_config('app.lead_warn', 'off', true);
  return out_;
end $function$;
CREATE OR REPLACE FUNCTION public.ask_extra_hours(pid uuid, week date, hrs numeric, at_rid uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text; p record;
        fw numeric := coalesce((app.rules_at(week) ->> 'week_hours')::numeric, 40); x record; agreed numeric; asker uuid;
        mon date := (now() at time zone 'Europe/Belgrade')::date - (extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 1);
begin
  -- the asking restaurant: the home restaurant, or the restaurant where the shift is
  asker := case when at_rid is not null and at_rid <> rid then at_rid else rid end;
  if not app.can(asker, 'rota_edit', 2) then
    raise exception 'Only a manager of their restaurant, or of the restaurant where the shift is, asks for this' using errcode = '42501';
  end if;
  -- a cover restaurant asks only for someone who worked there in the last 8 weeks, or whom the home restaurant lent to it
  -- for that week (a shift it adds itself does not count)
  if asker <> rid and not exists (select 1 from public.hours h where h.person_id = pid and h.restaurant_id = asker and not h.no_show
                                     and coalesce(h.calc_hours, 0) > 0 and h.work_date between wk - 56 and wk + 6)
                  and not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = asker
                                     and (ra.valid_from is null or ra.valid_from <= wk + 6) and (ra.valid_until is null or ra.valid_until >= wk)) then
    raise exception 'They have not worked at your restaurant in the last 8 weeks and are not lent to it. Ask their home restaurant to lend them to you or to ask' using errcode = '23514';
  end if;
  select * into p from public.people where id = pid;
  p.week_hours := app.wh_week(pid, wk, p.week_hours);
  if p is null or p.agency or p.week_hours is null or p.week_hours <= 0 or p.week_hours >= fw then
    raise exception 'Extra hours are only for staff on a part-time contract' using errcode = '23514';
  end if;
  if p.end_date is not null and p.end_date < wk then raise exception 'This person has left' using errcode = '23514'; end if;
  if wk < mon then raise exception 'That week is over. Agree extra hours before they are worked' using errcode = '23514'; end if;
  select coalesce(sum(hours), 0) into agreed from public.extra_hours where person_id = pid and week_start = wk and agreed_at is not null;
  if hrs is null or hrs <= 0 or p.week_hours + agreed + hrs > fw then
    raise exception 'Ask for at most % extra hours: the contract plus all extra hours that week cannot go over full time',
      greatest(0, round(fw - p.week_hours - agreed, 1)) using errcode = '22023';
  end if;
  select * into x from public.extra_hours where person_id = pid and week_start = wk and declined_at is null and agreed_at is null for update;
  -- the home restaurant comes first: its ask replaces a cover restaurant's waiting ask
  if x.id is not null and x.restaurant_id is distinct from asker and asker <> rid then
    raise exception 'Another restaurant is already waiting for their answer for that week' using errcode = '23514';
  end if;
  if x.id is not null then
    update public.extra_hours set hours = hrs, asked_by = app.me(), restaurant_id = asker where id = x.id returning id into nid;
    delete from public.notifications where kind in ('extra_hours', 'extra_hours_cover') and ref = nid::text and read_at is null;
    if x.restaurant_id is distinct from asker then
      -- the cover restaurant's ask was replaced by the home restaurant's: tell whoever asked
      insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
      select x.asked_by, 'extra_hours_replaced', nid::text, 'Extra hours ask replaced',
             format('%s replaced your ask to %s for the week of %s. Their home restaurant asks for %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             'Zahtev za dodatne sate zamenjen',
             format('%s je zamenio tvoj zahtev za %s za nedelju od %s. Matični restoran traži %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             '#/rota?r=' || x.restaurant_id || '&w=' || wk
       where x.asked_by is not null and x.asked_by <> app.me()
      on conflict do nothing;
      insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
      values (app.me(), 'extra_hours', nid::text, 'EXTRA HOURS REPLACED', jsonb_build_object('restaurant', x.restaurant_id, 'hours', x.hours),
              jsonb_build_object('restaurant', asker, 'hours', hrs));
    end if;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, asker, wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s (%s) asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s (%s) pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid)
  on conflict do nothing;
  -- a cover restaurant's ask is shown to the home restaurant's managers too
  if asker <> rid then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'extra_hours_cover', nid::text, 'Extra hours asked by another restaurant',
           format('%s asked %s for %s h more in the week of %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           'Dodatni sati iz drugog restorana',
           format('%s je tražio od %s %s h više u nedelji od %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           '#/rota?r=' || rid || '&w=' || wk
      from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role in ('manager', 'gm') and (ra.valid_until is null or ra.valid_until >= current_date)
       and ra.person_id <> app.me()
    on conflict do nothing;
  end if;
  return nid;
end $function$;
CREATE OR REPLACE FUNCTION public.rota_plan(rid uuid, week date)
 RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, planned_pct numeric, target_pct numeric, forecast_set boolean, forecast_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ok as (select app.can(rid, 'rota_edit', 1) as m, app.can(rid, 'pay', 2) as pay, app.rules_at(week) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, coalesce(round(avg(c.sales_ex_vat) filter (where not c.closed_all_day), 0), 0) as sales,
           coalesce(round(avg(c.covers) filter (where not c.closed_all_day), 0), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.restaurant_id as at_r, s.person_id, app.home_on(s.person_id, s.work_date) as home, p.agency as ag, app.wh_on(p.id, s.work_date, p.week_hours) as cw,
           (app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0 as h,
           least((app.real_minutes(s.start_at, s.end_at, ok.tz) - s.break_min) / 60.0,
                 app.night_minutes(s.start_at, s.end_at, coalesce((ok.j ->> 'night_start')::time, '22:00'),
                                   coalesce((ok.j ->> 'night_end')::time, '06:00')) / 60.0) as night_h,
           coalesce((select sum(app.real_minutes(greatest(s.start_at, ph.day::timestamp), least(s.end_at, (ph.day + 1)::timestamp), ok.tz)) / 60
                     from public.public_holidays ph
                     where ph.country = ok.country and ph.day between s.start_at::date and s.end_at::date
                       and least(s.end_at, (ph.day + 1)::timestamp) > greatest(s.start_at, ph.day::timestamp)), 0) as hol_h,
           pr.hourly_rate, case when p.end_date is null and p.contract_end < s.work_date and app.salary_ended(p.id, s.work_date) then null else pr.monthly_gross end as monthly_gross,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j) as sen,
           app.seniority(coalesce(p.service_from, p.start_date), s.work_date, ok.j)
           * case when pr.monthly_gross is null then pr.hourly_rate
                  else coalesce(pr.hourly_rate, pr.monthly_gross / case when app.wh_on(p.id, s.work_date, p.week_hours) > 0 and app.wh_on(p.id, s.work_date, p.week_hours) < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                                                                         then app.wh_on(p.id, s.work_date, p.week_hours) * 4.333 else coalesce((ok.j ->> 'salaried_month_hours')::numeric, 173.33) end) end as rate_h,
           s.start_at
    from public.shifts s cross join ok
    join public.people p on p.id = s.person_id
    left join lateral app.rate_on(s.person_id, s.work_date) pr on true
    where s.kind = 'work' and s.work_date between week and week + 6
      and s.person_id in (select s2.person_id from public.shifts s2 where s2.restaurant_id = rid and s2.kind = 'work' and s2.work_date between week and week + 6
                          union select p2.id from public.people p2 where app.home_on(p2.id, week) = rid)
  ),
  wt0 as (select sh.*, sum(h) over (partition by person_id order by day, start_at) as wtd from sh),
  wt as (select wt0.*, greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) as ot_h,
                case when wt0.cw > 0 and wt0.cw < coalesce((ok.j ->> 'week_hours')::numeric, 40)
                     then greatest(0, least(wt0.h, wt0.wtd - wt0.cw)) - greatest(0, least(wt0.h, wt0.wtd - coalesce((ok.j ->> 'week_hours')::numeric, 40))) else 0 end as band_h,
                coalesce((ok.j ->> 'overtime_premium_pct')::numeric, 26) / 100 as otp
         from wt0 cross join ok),
  pl as (
    select wt.day,
           sum(wt.h) filter (where wt.at_r = rid) as hours, (count(distinct wt.person_id) filter (where wt.at_r = rid))::int as heads,
           sum(case when wt.ag or wt.at_r <> rid then 0 else coalesce(wt.rate_h, 0) * (
                 case when wt.monthly_gross is null then wt.h when wt.home <> rid then wt.h - wt.ot_h - wt.band_h else 0 end
               + wt.night_h * coalesce((ok.j ->> 'night_premium_pct')::numeric, 26) / 100
               + wt.hol_h   * coalesce((ok.j ->> 'holiday_premium_pct')::numeric, 110) / 100
               + (wt.ot_h + wt.band_h) * (wt.otp + case when wt.monthly_gross is not null then 1 else 0 end)) end)
           -- a salaried person of this restaurant working elsewhere: their contract hours there are charged to the other restaurant
           - sum(case when not wt.ag and wt.at_r <> rid and wt.home = rid and wt.monthly_gross is not null
                      then coalesce(wt.rate_h, 0) * (wt.h - wt.ot_h - wt.band_h) else 0 end) as hourly_cost,
           sum(case when wt.ag and wt.at_r = rid then coalesce(wt.rate_h, 0) * wt.h else 0 end) as ag_cost
    from wt cross join ok group by wt.day
  ),
  sal as (
    select d.day, sum(pr.monthly_gross * app.seniority(coalesce(p.service_from, p.start_date), d.day, (select j from ok)) / app.month_days(d.day)
                      * app.salary_day_factor(p.id, d.day)) as cost
    from d join public.people p on app.home_on(p.id, d.day) = rid and not p.agency
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  ab as (select ac.day, sum(ac.cost) as cost from app.absence_cost(array[rid], week, week + 6) ac group by 1),
  oth as (select d.day, o.amount / app.month_days(o.month) as cost
          from d join public.other_labour_costs o on o.restaurant_id = rid and o.month = date_trunc('month', d.day)::date),
  bt as (select b.labour_target_pct from public.restaurant_budgets b
         where b.restaurant_id = rid and b.month = date_trunc('month', week)::date),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  ),
  tot as (
    select d.day, (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0) + coalesce(ab.cost, 0)) * (1 + g.contrib / 100)
                  + coalesce(pl.ag_cost, 0) + coalesce(oth.cost, 0) as cost
    from d cross join g left join pl on pl.day = d.day left join sal on sal.day = d.day
    left join ab on ab.day = d.day left join oth on oth.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round(tot.cost, 0) end,
         case when ok.pay and f.sales > 0 then round(100 * tot.cost / f.sales, 1) end,
         coalesce((select labour_target_pct from bt), g.target),
         f.set_by_hand, f.note
  from d cross join ok cross join g
  left join f on f.day = d.day left join pl on pl.day = d.day left join tot on tot.day = d.day
  where ok.m
  order by d.day
$function$;
CREATE OR REPLACE FUNCTION app.away(pid uuid, d date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce((select
    case
      when (p.end_date is not null and p.end_date < d) or (p.start_date is not null and p.start_date > d) then true
      when app.off_today(p.id, d) then true
      when exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = d and s.kind = 'work') then false
      when exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = d) then true
      when not p.off_rota and exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
             and s.work_date between date_trunc('week', d)::date and date_trunc('week', d)::date + 6) then true
      else not (extract(isodow from d)::int = any (app.wd_on(p.id, d, p.work_days)))
    end from public.people p where p.id = pid), true)
$function$;
CREATE OR REPLACE FUNCTION public.request_leave_info(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
   where extract(isodow from g)::smallint = any (coalesce(app.wd_on(q.person_id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object('days', days, 'per_year', py, 'back', back, 'work_days', coalesce(app.wd_on(q.person_id, q.start_date, p.work_days), '{1,2,3,4,5}'::smallint[]));
end $function$;
CREATE OR REPLACE FUNCTION app.leave_letter_data_core(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  q record; p record; co record; ap text; rname text; yr int; d int; per jsonb := '{}'; total int := 0;
  ent numeric; big_before boolean; part text; back date; carry numeric; used_before numeric; h1 int; from_prev int := 0; d_old int; d_new int; fp2 int; split jsonb := '{}';
begin
  select * into q from public.requests where id = req;
  if q is null or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') or q.status <> 'approved' then return null; end if;
  -- they did not come and asked for nothing: unpaid, but no decision that grants leave
  if q.kind = 'unpaid_leave' and q.reason = 'Did not come to work' and coalesce(q.decided_at, q.created_at) = q.created_at then return null; end if;
  select * into p from public.people where id = q.person_id;
  select c.* into co from public.companies c
   where c.id = coalesce(p.employer_id, (select r.company_id from public.restaurants r where r.id = q.restaurant_id));
  select full_name into ap from public.people where id = q.decided_by;
  select name into rname from public.restaurants where id = q.restaurant_id;
  -- fresh board B: paid leave (Art. 77) and unpaid leave (Art. 78) get the same written decision
  if q.kind in ('paid_leave', 'unpaid_leave') then
    select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
     where extract(isodow from g)::smallint = any (coalesce(app.wd_on(q.person_id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
       and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                       where r.id = q.restaurant_id and ph.day = g::date);
    return jsonb_build_object(
      'kind', q.kind, 'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
      'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                   'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
      'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
      'asked_on', case when q.decided_at > q.created_at then (q.created_at at time zone 'Europe/Belgrade')::date end,   -- empty: the employer entered it
      'start', q.start_date, 'end', q.end_date, 'back', back,
      'days', case when q.kind = 'paid_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.start_date)::int)
                   + case when extract(year from q.end_date) > extract(year from q.start_date) then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.end_date)::int) else 0 end
                   else (q.end_date - q.start_date + 1) end,
      'reason', nullif(trim(coalesce(q.reason, '')), ''), 'year', extract(year from q.start_date)::int, 'wording', 1);
  end if;
  yr := extract(year from q.start_date)::int;
  for d in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    total := total + app.annual_leave_days(q.person_id, q.start_date, q.end_date, d);
    if app.annual_leave_days(q.person_id, q.start_date, q.end_date, d) > 0 then
      per := per || jsonb_build_object(d::text, app.annual_leave_days(q.person_id, q.start_date, q.end_date, d));
    end if;
  end loop;
  if not per ? yr::text and per ? (yr + 1)::text then yr := yr + 1; end if;   -- only free days before New Year
  -- Days carried over from last year are used first, up to 30 June (Art. 73): label them with last year.
  carry := coalesce(app.carry_in(q.person_id, yr), 0);
  if carry > 0 and q.start_date <= app.carry_until(q.person_id, yr) then
    select coalesce(sum(app.annual_leave_days(x.person_id, x.start_date, least(x.end_date, app.carry_until(q.person_id, yr)), yr)), 0) into used_before
      from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
       and x.id <> q.id and x.start_date < q.start_date and x.start_date >= make_date(yr, 1, 1);
    h1 := app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, app.carry_until(q.person_id, yr)), yr);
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
  if per ? yr::text and per ? (yr + 1)::text then
    d_new := (per ->> (yr + 1)::text)::int;
    fp2 := least(greatest(coalesce(app.carry_in(q.person_id, yr + 1), 0), 0), d_new)::int;   -- January uses last year's days first (Art. 73)
    d_old := (per ->> yr::text)::int + fp2; d_new := d_new - fp2;
    if d_new > 0 then
      part := null;
      split := jsonb_build_object('two_years', jsonb_build_object('days', d_old, 'next_days', d_new, 'next_entitlement', app.leave_entitlement(q.person_id, yr + 1)));
    end if;
  end if;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(app.wd_on(q.person_id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object(
    'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
    'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                 'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
    'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
    'start', q.start_date, 'end', q.end_date, 'back', back, 'days', total, 'per_year', per,
    'from_last_year', from_prev, 'year', yr, 'entitlement', ent, 'part', part, 'wording', 1) || split;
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
        from app.missing_hours(null, (select coalesce(array_agg(distinct b.person_id), '{}'::uuid[]) from jsonb_to_recordset(base) as b(person_id uuid, monthly_gross numeric) where b.monthly_gross is null), m0, m1) g group by 1, 2) y), 'late_hours', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from app.late_unconfirmed(rid, m0) l), 'pending_items', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'kind', c.kind, 'allowance_type', c.allowance_type, 'amount', c.amount) order by p.full_name, c.created_at), '[]'::jsonb)
      from public.pay_changes c join public.people p on p.id = c.person_id
     where c.restaurant_id = rid and c.status = 'pending' and c.kind <> 'rate_change' and c.effective_date <= m1),
    'pending', pend, 'below_min', low, 'contract_ended', ended, 'contract_changed',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', t.valid_until + 1, 'was', t.contract_type, 'now', app.ct_on(p.id, t.valid_until + 1, p.contract_type)) order by p.full_name, t.valid_until), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid) join public.people p on p.id = x.person_id join public.contract_terms t on t.person_id = p.id
      where t.valid_until >= m0 and t.valid_until < m1 and t.contract_type is not null and t.contract_type <> app.ct_on(p.id, t.valid_until + 1, p.contract_type)), 'part_no_hours',
    (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name) order by p.full_name), '[]'::jsonb)
       from jsonb_to_recordset(base) as x(person_id uuid, full_name text, hourly_rate numeric, monthly_gross numeric) join public.people p on p.id = x.person_id
      where app.ct_on(p.id, m1, p.contract_type) = 'part_time' and coalesce(app.wh_on(p.id, m1, p.week_hours), 40) >= 40));
end $function$;
-- leave is earned for the employed part of the year only
CREATE OR REPLACE FUNCTION app.leave_base(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (
    select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(app.employed_from(p.id, p.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(app.employed_until(p.id, p.end_date, p.contract_type), make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid
  )
  select case
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
       - coalesce((select sum(app.annual_leave_days(p.id, q.start_date, q.end_date, yr))
           from public.requests q
           where q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
             and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)), 0)
  from p
$function$;
CREATE OR REPLACE FUNCTION app.leave_entitlement(pid uuid, yr integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (
    select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20) as full_days,
           greatest(coalesce(app.employed_from(p.id, p.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(app.employed_until(p.id, p.end_date, p.contract_type), make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid)
  select case
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
  from p
$function$;
CREATE OR REPLACE FUNCTION app.carry_in(pid uuid, yr integer)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o numeric; p record; c_prev numeric; base numeric; used_h1 numeric; full_days numeric;
begin
  select * into p from public.people where id = pid;
  if p is null then return 0; end if;
  if auth.uid() is not null and pid is distinct from app.me() and not (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) then
    return 0;
  end if;
  select carry_days into o from public.leave_balances where person_id = pid and year = yr;
  if found then return o; end if;
  if yr <= 2027 or coalesce(app.employed_from(pid, p.start_date) >= make_date(yr, 1, 1), false) then return 0; end if;
  if coalesce(app.employed_until(pid, null, p.contract_type) < make_date(yr, 1, 1), false) then return 0; end if;
  c_prev := app.carry_in(pid, yr - 1);
  base := app.leave_base(pid, yr - 1);
  select coalesce(sum(app.annual_leave_days(pid, q.start_date, least(q.end_date, app.carry_until(pid, yr - 1)), yr - 1)), 0) into used_h1
    from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
     and q.start_date <= app.carry_until(pid, yr - 1) and q.end_date >= make_date(yr - 1, 1, 1);
  full_days := coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20);
  if app.carry_until(pid, yr) = make_date(yr, 12, 31) then
    return greatest(0, base + case when exists (select 1 from public.requests q where q.person_id = pid and q.kind = 'maternity'
             and q.status = 'approved' and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date >= make_date(yr - 1, 1, 1))
           then c_prev else least(c_prev, used_h1) end);
  end if;
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));
end $function$;
CREATE OR REPLACE FUNCTION public.leave_left_many(pids uuid[], yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS TABLE(person_id uuid, days_left numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ids as materialized (select distinct x.pid from unnest(pids[1:500]) x(pid)),
  sees as materialized (select app.can_ids('rota_edit', 2) || app.can_ids('hr_records', 1) as rids, app.me() as me),
  p as materialized (
    select q.id, q.restaurant_id, q.contract_type::text as contract_type, app.employed_from(q.id, q.start_date) as start_date, coalesce(q.work_days, '{1,2,3,4,5}'::smallint[]) as wd,
           coalesce(q.annual_leave_days, (app.rules(q.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(app.employed_from(q.id, q.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(app.employed_until(q.id, q.end_date, q.contract_type), make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t,
           (select r.country from public.restaurants r where r.id = q.restaurant_id) as country,
           app.carry_until(q.id, yr) as until
      from ids join public.people q on q.id = ids.pid cross join sees
     where auth.uid() is null or q.id = sees.me or q.restaurant_id = any (sees.rids)),
  d as (
    select q.id as req, p.id as pid, g::date as day, date_trunc('week', g)::date as wk,
           coalesce((select t.work_days from public.contract_terms t where t.person_id = p.id and t.valid_until >= g::date order by t.valid_until limit 1), p.wd) as wdays
      from p join public.requests q on q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
                                   and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)
      cross join lateral generate_series(greatest(q.start_date, make_date(yr, 1, 1)), least(q.end_date, make_date(yr, 12, 31)), interval '1 day') g),
  w as (
    select d.req, d.pid, d.wk, count(*) as n, max(cardinality(d.wdays)) as nwd,
           count(*) filter (where d.day <= p.until) as n1, max(cardinality(d.wdays)) filter (where d.day <= p.until) as nwd1
      from d join p on p.id = d.pid
     where extract(isodow from d.day)::smallint = any (d.wdays)
       and not exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d.day)
       and not exists (select 1 from public.requests s where s.person_id = d.pid and s.kind in ('sick', 'maternity') and s.status = 'approved' and d.day between s.start_date and s.end_date)
     group by d.req, d.pid, d.wk),
  used as (
    select w.pid, sum(least(5, round(w.n * 5.0 / greatest(1, w.nwd)))) as all_,
           coalesce(sum(least(5, round(w.n1 * 5.0 / greatest(1, w.nwd1)))) filter (where w.n1 > 0), 0) as h1
      from w group by w.pid),
  c as (
    select p.id, coalesce(b.carry_days, case when yr <= 2027 or p.start_date >= make_date(yr, 1, 1) or coalesce(app.employed_until(p.id, null, p.contract_type) < make_date(yr, 1, 1), false) then 0
                                             else app.carry_in(p.id, yr) end) as carry
      from p left join public.leave_balances b on b.person_id = p.id and b.year = yr)
  select ids.pid,
         case when p.id is null then null else
           (case when p.t < p.f then 0
                 when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
                 else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12) end
            - coalesce(u.all_, 0))
           + case when (now() at time zone 'Europe/Belgrade')::date <= p.until then c.carry else least(c.carry, coalesce(u.h1, 0)) end
         end
    from ids left join p on p.id = ids.pid left join used u on u.pid = ids.pid left join c on c.id = ids.pid
$function$;
-- 2. A wrong contract, hours or date can be corrected: saving the same terms again with another first day moves the day of the change
CREATE OR REPLACE FUNCTION app.track_contract_terms()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare f date := coalesce(nullif(current_setting('app.terms_from', true), '')::date, (now() at time zone 'Europe/Belgrade')::date);
        wh numeric; wd smallint[]; ct text; last_ record; moved boolean := false;
begin
  if new.week_hours is not distinct from old.week_hours and new.work_days is not distinct from old.work_days
     and new.contract_type is not distinct from old.contract_type then
    if coalesce(current_setting('app.terms_moved', true), '') <> 'on' then return new; end if;
    moved := true;
  end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if moved then
    select t.id, t.valid_until into last_ from public.contract_terms t where t.person_id = old.id order by t.valid_until desc limit 1;
    if last_.id is null then return new; end if;
    if last_.valid_until < f then
      update public.contract_terms set valid_until = f - 1, changed_by = app.me(), changed_at = now() where id = last_.id;
      return new;
    end if;
  end if;
  wh := app.wh_on(old.id, f - 1, old.week_hours);
  wd := app.wd_on(old.id, f - 1, old.work_days);
  ct := app.ct_on(old.id, f - 1, old.contract_type);
  -- the new terms replace any saved history from the change on
  delete from public.contract_terms t where t.person_id = old.id and t.valid_until >= f - 1;
  -- not started before the change, or the same as before: nothing earlier to keep
  if old.start_date >= f or (wh is not distinct from new.week_hours and wd is not distinct from new.work_days and ct is not distinct from new.contract_type) then return new; end if;
  insert into public.contract_terms (person_id, valid_until, week_hours, work_days, contract_type, changed_by, reason)
  values (old.id, f - 1, wh, wd, ct, app.me(), nullif(current_setting('app.terms_reason', true), ''));
  return new;
end $function$;
CREATE OR REPLACE FUNCTION public.set_contract(pid uuid, p_contract text, p_contract_end date, p_week_hours numeric, p_work_days smallint[], p_from date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; closed date; since date := p_from; o record;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  if p_from > (now() at time zone 'Europe/Belgrade')::date + 366 then raise exception 'Choose a start date within a year' using errcode = '22023'; end if;
  if p_work_days is not null and cardinality(p_work_days) = 0 then raise exception 'Tick at least one working day' using errcode = '22023'; end if;
  if p_contract in ('fixed_term', 'temporary') and p_contract_end is null then raise exception 'A fixed-term or temporary contract needs the date it ends' using errcode = '23514'; end if;
  -- the same terms with another first day: the days between the old and the new day change too
  select p.contract_type, p.week_hours, p.work_days into o from public.people p where p.id = pid;
  if o.contract_type is not distinct from p_contract and o.week_hours is not distinct from p_week_hours and o.work_days is not distinct from coalesce(p_work_days, o.work_days) then
    select least(p_from, max(t.valid_until) + 1) into since from public.contract_terms t where t.person_id = pid;
    since := coalesce(since, p_from);
  end if;
  rid := coalesce(app.home_on(pid, since), (select p.restaurant_id from public.people p where p.id = pid));
  select max(c.month) into closed from public.payroll_closes c where c.restaurant_id = rid and c.month >= date_trunc('month', since)::date;
  if closed is not null then
    raise exception 'Payroll for % is already closed. The change can start from %', to_char(closed, 'MM.YYYY'),
      to_char((closed + interval '1 month')::date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  perform set_config('app.terms_from', p_from::text, true);
  perform set_config('app.terms_moved', 'on', true);
  update public.people set contract_type = p_contract, contract_end = p_contract_end, week_hours = p_week_hours, work_days = coalesce(p_work_days, work_days),
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end
   where id = pid;
  if not found then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  perform set_config('app.terms_from', '', true);
  perform set_config('app.terms_moved', '', true);
  return jsonb_build_object('person_id', pid, 'from', p_from);
end $function$;
create or replace trigger audit after insert or update on public.contract_terms for each row execute function app.audit();
-- 3. The notice of a corrective action opens the page where it can be marked done: Today for staff, Audits for a manager
create or replace function app.action_url(pid uuid, rid uuid) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select case when exists (select 1 from public.role_assignments a where a.person_id = pid and a.role <> 'staff' and (a.restaurant_id is null or a.restaurant_id = rid)
                              and (a.valid_from is null or a.valid_from <= current_date) and (a.valid_until is null or a.valid_until >= current_date))
              then '#/audits?r=' || rid else '#/' end
$function$;
revoke execute on function app.action_url(uuid, uuid) from public, anon;
CREATE OR REPLACE FUNCTION public.set_audit_action(p_fix uuid, p_assignee uuid, p_due timestamp with time zone, p_reason text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries; moved boolean; top timestamptz;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or a.status in ('done', 'cancelled') or not coalesce(app.strong_session() and (app.audit_manages(a.restaurant_id) or e.filled_by = app.me()), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if p_assignee is null or not app.audit_assignable(p_assignee, a.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
  moved := date_trunc('minute', p_due) is distinct from date_trunc('minute', a.due_at);
  if p_due is null or (moved and (p_due > now() + interval '90 days' or p_due < now())) then raise exception 'Pick a deadline in the next 90 days'; end if;
  if moved then
    if coalesce(e.independent, false) and not (app.owns(a.restaurant_id) or e.filled_by = app.me()) then
      raise exception 'Only the auditor or an owner moves this deadline' using errcode = '42501';
    end if;
    if length(coalesce(trim(p_reason), '')) < 3 then raise exception 'Say why the deadline moves' using errcode = '23514'; end if;
    top := coalesce(a.first_due, a.due_at) + (app.audit_deadline(a.severity, a.created_at) - a.created_at);
    if not app.owns(a.restaurant_id) and p_due > top then
      raise exception 'Without an owner the deadline can be at latest %', to_char(top at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI') using errcode = '23514';
    end if;
  end if;
  update public.audit_fixes set assignee = p_assignee, due_at = case when moved then p_due else due_at end, first_due = coalesce(first_due, a.due_at),
         owner_told_at = case when moved then null else owner_told_at end,
         due_history = case when moved then due_history || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
                                                                             'from', a.due_at, 'to', p_due, 'reason', left(trim(p_reason), 300)) else due_history end
   where id = p_fix;
  if p_assignee is distinct from a.assignee then
    perform app.notify(p_assignee, 'audit_action', p_fix::text,
      'Corrective action for you', format('%s. Deadline %s.', a.label, to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
      'Korektivna mera za tebe', format('%s. Rok %s.', coalesce(a.label_sr, a.label), to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), app.action_url(p_assignee, a.restaurant_id));
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean DEFAULT true, base_rev integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; k text; missing text[] := '{}'; crit_na text[] := '{}';
        nophoto text[] := '{}'; noreason text[] := '{}'; res record; a record;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or e.person_id is not distinct from app.me()
     or not coalesce(case when e.kind = 'audit' then app.may_fill_audit(e.id)
                          else app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2) end, false) then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.kind = 'checklist' then raise exception 'Checklists are filled in on the checklist page' using errcode = '42501'; end if;
  if e.status = 'done' and e.kind = 'audit' then
    if finish and e.filled_by = app.me() and jsonb_strip_nulls(coalesce(ans, '{}'::jsonb)) @> e.answers then
      return jsonb_build_object('status', 'done', 'score', e.score, 'crit_fail', e.crit_fail, 'low_coverage', e.low_coverage, 'rev', e.rev);
    end if;
    raise exception 'This audit is already saved. Open it from Done audits' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if e.kind = 'audit' and base_rev is not null and base_rev <> e.rev then
    raise exception 'Someone else saved this audit since you opened it. Load it again: what you changed here is kept' using errcode = '40001';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    k := fld ->> 'id';
    v := ans -> k;
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(k, v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (k || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(k || '_note', x);
      end if;
      x := ans ->> (k || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') or not app.storage_has('audit-photos', x) then
          raise exception 'That photo does not belong to this audit';
        end if;
        clean := clean || jsonb_build_object(k || '_photo', x);
      end if;
      x := ans ->> (k || '_who');
      if coalesce(x, '') <> '' then
        if app.try_uuid(x) is null or not app.audit_assignable(app.try_uuid(x), e.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
        clean := clean || jsonb_build_object(k || '_who', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> k in ('na', 'partly')
         and length(coalesce(trim(clean ->> (k || '_note')), '')) < 5 then
        crit_na := crit_na || (fld ->> 'label');
      elsif clean ->> k = 'na' and length(coalesce(trim(clean ->> (k || '_note')), '')) < 3 then
        noreason := noreason || (fld ->> 'label');
      end if;
      if clean ->> k in ('no', 'partly') and coalesce((fld ->> 'photo_required')::boolean, false) and not clean ? (k || '_photo') then
        nophoto := nophoto || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and exists (select 1 from jsonb_array_elements(e.fields) f
                                              where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') then
    raise exception 'A critical item cannot be Not applicable. Answer Yes, Partly or No: %',
      (select string_agg(f ->> 'label', '; ') from jsonb_array_elements(e.fields) f
        where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Partly or Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit'
     and (select count(*) filter (where clean ->> (f ->> 'id') = 'na') * 2 > count(*) from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    raise exception 'More than half of the items are marked Not applicable. Answer the items that you checked' using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  if finish and e.kind = 'audit' and array_length(noreason, 1) > 0 then
    raise exception 'Say why it is not applicable: %', array_to_string(noreason[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(nophoto, 1) > 0 then
    raise exception 'A photo is needed for: %', array_to_string(nophoto[1:5], '; ') using errcode = '23514';
  end if;
  select * into res from app.audit_result(e.fields, clean);
  update public.form_entries
     set answers = clean, sections = res.sections, score = res.score, rev = rev + 1,
         crit_fail = coalesce(res.crit_fail, false), low_coverage = coalesce(res.low_coverage, false),
         independent = case when e.kind = 'audit' and finish then coalesce(e.independent, false) and app.audit_independent(app.me(), e.restaurant_id) else independent end,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a corrective action with a person and a deadline; one message per person.
  if finish and e.kind = 'audit' then
    perform app.audit_make_actions(entry);
    for a in select f.assignee, count(*) as n, (array_agg(f.label order by f.due_at))[1] as label, (array_agg(coalesce(f.label_sr, f.label) order by f.due_at))[1] as label_sr,
                    min(f.due_at) as due, (array_agg(f.id order by f.due_at))[1] as id
               from public.audit_fixes f where f.entry_id = entry group by f.assignee loop
      perform app.notify(a.assignee, 'audit_action', a.id::text,
        'Corrective action for you', format('%s%s. Deadline %s.', a.label, case when a.n > 1 then format(' and %s more', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
        'Korektivna mera za tebe', format('%s%s. Rok %s.', a.label_sr, case when a.n > 1 then format(' i još %s', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), app.action_url(a.assignee, e.restaurant_id));
    end loop;
    if res.crit_fail then
      perform app.tell_owners('audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kontrola nije prošla: kritičan propust',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id);
    end if;
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', res.score,
                            'crit_fail', coalesce(res.crit_fail, false), 'low_coverage', coalesce(res.low_coverage, false), 'rev', e.rev + 1);
end $function$;
commit;
