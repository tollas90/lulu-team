-- The chefs get the managers' rota page for their kitchen: days off, second shifts, positions, notes for the team, groups,
-- guests and labour expected, shifts to cover. Everything stays inside kitchen and stewarding, and no pay is shown.
-- One place that says who hears about a change of the corporate chef.
create or replace function app.kitchen_told(p_rid uuid, w0 date, p_do text, p_pid uuid, p_day date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare who text; rn text; c record; what text; had text;
begin
  -- the chefs and managers of that kitchen hear of a published rota that head office changed, once a day for each week
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = p_rid and w.week_start = w0 and (w.status = 'published' or w.kitchen_published_at is not null)) then
    select full_name into who from public.people where id = app.me(); select name into rn from public.restaurants where id = p_rid;
    select ': ' || full_name || ' ' || to_char(p_day, 'DD.MM.') into what from public.people where p_do = 'lead_save_shift' and id = p_pid;
    for c in select x.id from public.people x where x.restaurant_id = p_rid and (x.head_chef or x.sous_chef) and (x.end_date is null or x.end_date >= app.business_day())
             union select ra.person_id from public.role_assignments ra where p_do = 'lead_save_shift' and ra.restaurant_id = p_rid and ra.role::text = 'gm' and app.role_live(ra) loop
      -- several changes before the message goes out: every name and day stays in it
      select ', ' || split_part(n.body_en, '(corporate executive chef): ', 2) into had from public.notifications n where what is not null and n.person_id = c.id and n.kind = 'kitchen_rota' and n.read_at is null and n.push_state = 'waiting'
         and n.ref = p_rid::text || ':' || w0 || ':' || p_do || ':' || app.business_day() and strpos(n.body_en, substr(what, 3)) = 0 and length(n.body_en) < 300;
      perform app.notify(c.id, 'kitchen_rota', p_rid::text || ':' || w0 || ':' || p_do || ':' || app.business_day(),
        case when p_do = 'lead_publish_week' then 'The kitchen rota is published' else 'The kitchen rota was changed' end,
        format('%s, week of %s, by %s (corporate executive chef)%s', rn, to_char(w0, 'DD.MM.'), who, coalesce(what || coalesce(had, ''), '.')),
        case when p_do = 'lead_publish_week' then 'Raspored kuhinje je objavljen' else 'Raspored kuhinje je izmenjen' end,
        format('%s, nedelja od %s, %s (korporativni izvršni šef kuhinje)%s', rn, to_char(w0, 'DD.MM.'), who, coalesce(what || coalesce(had, ''), '.')),
        case when exists (select 1 from public.people y where y.id = c.id and (y.head_chef or y.sous_chef)) then '#/lead?w=' || w0 else '#/rota?r=' || p_rid || '&w=' || w0 end);
    end loop;
  end if;
end $function$;
CREATE OR REPLACE FUNCTION public.kitchen_rota(p_rid uuid, p_do text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare res jsonb := '{}'; w0 date;
begin
  if not app.is_group_chef() or not exists (select 1 from public.restaurants r where r.id = p_rid and r.kind = 'restaurant' and r.active) then
    raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  perform set_config('app.kitchen_rid', p_rid::text, true);
  if (select l.rid from app.lead_dept() l) is distinct from p_rid then raise exception 'This restaurant has no kitchen department' using errcode = '22023'; end if;
  w0 := coalesce(p ->> 'week', p ->> 'p_day')::date; w0 := w0 - (extract(isodow from w0)::int - 1);
  case p_do
    when 'lead_week' then res := public.lead_week(w0);
    when 'lead_save_shift' then
      perform app.lead_seen(p);
      perform public.lead_save_shift((p ->> 'p_pid')::uuid, (p ->> 'p_day')::date, (p ->> 'p_start')::time, (p ->> 'p_end')::time, coalesce((p ->> 'p_break')::int, 0));
    when 'lead_copy_week' then res := public.lead_copy_week(w0);
    when 'lead_publish_week' then res := public.lead_publish_week(w0);
    else raise exception 'Unknown' using errcode = '22023';
  end case;
  if p_do in ('lead_save_shift', 'lead_publish_week') then
    perform app.kitchen_told(p_rid, w0, p_do, (p ->> 'p_pid')::uuid, (p ->> 'p_day')::date); end if;
  perform set_config('app.kitchen_rid', '', true);
  return res;
end $function$;
-- Planned hours and labour of the kitchen for the week: the managers' plan, only for these departments.
CREATE OR REPLACE FUNCTION app.kitchen_plan(rid uuid, week date, deps uuid[])
 RETURNS TABLE(day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount integer, planned_cost numeric, forecast_set boolean, forecast_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ok as (select app.rules_at(week) as j,
                     (select timezone from public.restaurants where id = rid) as tz,
                     (select country from public.restaurants where id = rid) as country),
  g as (select employer_contrib_pct as contrib from public.group_settings limit 1),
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
      and (p.department_id = any (deps) or exists (select 1 from public.shifts z where z.person_id = p.id and z.restaurant_id = rid and z.kind = 'work' and z.work_date between week and week + 6 and z.department_id = any (deps)))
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
    from d join public.people p on app.home_on(p.id, d.day) = rid and not p.agency and p.department_id = any (deps)
              and p.id in (select x.person_id from public.pay_rates x where x.monthly_gross is not null and x.status = 'approved')
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral app.rate_on(p.id, d.day) pr on pr.monthly_gross is not null
    group by d.day
  ),
  ab as (select ac.day, sum(ac.cost) as cost from app.absence_cost(array[rid], week, week + 6) ac
         where ac.person_id in (select x.id from public.people x where x.department_id = any (deps))
           and (ac.kind <> 'holiday' or not exists (select 1 from sh where sh.person_id = ac.person_id and sh.day = ac.day)) group by 1),
  f as (
    select d.day, coalesce(o.sales, fc.sales) as sales, coalesce(o.covers, fc.covers) as covers,
           o.restaurant_id is not null as set_by_hand, o.note
    from d left join fc on fc.day = d.day
    left join public.forecast_overrides o on o.restaurant_id = rid and o.day = d.day
  ),
  tot as (
    select d.day, (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0) + coalesce(ab.cost, 0)) * (1 + g.contrib / 100)
                  + coalesce(pl.ag_cost, 0) as cost
    from d cross join g left join pl on pl.day = d.day left join sal on sal.day = d.day
    left join ab on ab.day = d.day
  )
  select d.day, f.sales, f.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         round(tot.cost, 0), f.set_by_hand, f.note
  from d
  left join f on f.day = d.day left join pl on pl.day = d.day left join tot on tot.day = d.day
  order by d.day
$function$;
-- One shift of the kitchen rota, new (sid null) or changed, with the same limits as before; split shifts and days off are allowed now.
create or replace function app.kitchen_put(r jsonb, sid uuid) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare l record; p public.people; s public.shifts; d date := (r ->> 'work_date')::date; k text := coalesce(r ->> 'kind', 'work'); w0 date := d - (extract(isodow from d)::int - 1);
  s_at timestamp := (r ->> 'start_at')::timestamp; e_at timestamp := (r ->> 'end_at')::timestamp; brk int := greatest(coalesce((r ->> 'break_min')::int, 0), 0);
  published boolean; was int; will int; who text; dep uuid;
begin
  select * into l from app.lead_dept();
  select * into p from public.people where id = (r ->> 'person_id')::uuid;
  if l.dep is null or p.id is null or not coalesce(p.department_id = any (app.lead_deps()), false) or p.restaurant_id <> l.rid or p.off_rota or app.person_rank(p.id) > 0 then
    raise exception 'You plan only the people of your own department' using errcode = '42501'; end if;
  if d < (now() at time zone 'Europe/Belgrade')::date then raise exception 'Past days are not planned any more' using errcode = '23514'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0 and w.status = 'locked') then raise exception 'This week is locked' using errcode = '42501'; end if;
  published := exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0 and (w.status = 'published' or w.kitchen_published_at is not null));
  if published and p.id = app.me() then raise exception 'Your own published shift is changed by a manager' using errcode = '42501'; end if;
  if exists (select 1 from public.clock_entries c where c.person_id = p.id and c.work_date = d) then
    raise exception 'This day is already clocked in: the manager changes the shift' using errcode = '23514'; end if;
  if sid is not null then
    select * into s from public.shifts x where x.id = sid and x.person_id = p.id and x.restaurant_id = l.rid and x.work_date = d for update;
    if s.id is null then raise exception 'This shift is no longer there: someone else changed the rota. Refresh the page' using errcode = '22023'; end if;
    if s.kind not in ('work', 'off') then raise exception 'This day is marked off or leave: the manager changes it' using errcode = '23514'; end if;
  end if;
  select coalesce(sum(app.real_minutes(x.start_at, x.end_at) - x.break_min), 0) into was from public.shifts x where x.person_id = p.id and x.restaurant_id = l.rid and x.work_date = d and x.kind = 'work';
  if k = 'gone' then
    delete from public.shifts where id = s.id;
  else
    if k not in ('work', 'off') then raise exception 'Unknown' using errcode = '22023'; end if;
    if k = 'work' and exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and d between q.start_date and q.end_date) then
      raise exception 'They have approved leave or a day off then: ask the manager' using errcode = '23514'; end if;
    if k = 'work' and (s_at is null or e_at is null or s_at::date <> d or e_at <= s_at or e_at > s_at + interval '24 hours') then raise exception 'Enter a start and an end time' using errcode = '22023'; end if;
    if k = 'off' then s_at := null; e_at := null; brk := 0; end if;
    dep := coalesce(s.department_id, p.department_id);
    begin
      if s.id is null then
        insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind, department_id, job_title)
        values (l.rid, p.id, d, s_at, e_at, brk, k, dep, nullif(left(btrim(r ->> 'job_title'), 60), ''));
      else
        update public.shifts set start_at = s_at, end_at = e_at, break_min = brk, kind = k, job_title = case when k = 'work' then nullif(left(btrim(r ->> 'job_title'), 60), '') else job_title end where id = s.id;
      end if;
    exception when others then
      if sqlerrm ~* '(protected period|sick leave|pregnan|small child|maternity)' then raise exception 'Not allowed for this person: ask the manager' using errcode = '23514'; end if;
      raise;
    end;
  end if;
  select coalesce(sum(app.real_minutes(x.start_at, x.end_at) - x.break_min), 0) into will from public.shifts x where x.person_id = p.id and x.restaurant_id = l.rid and x.work_date = d and x.kind = 'work';
  if published and will > was then
    -- hours made longer after publishing are confirmed by a manager, and the managers hear of it
    insert into app.lead_stretch (person_id, restaurant_id, work_date, lead_id) values (p.id, l.rid, d, app.me()) on conflict do nothing;
    update public.hours set lead_stretched = true where person_id = p.id and restaurant_id = l.rid and work_date = d;
    select full_name into who from public.people where id = app.me();
    perform app.notify(ra.person_id, 'lead_longer', p.id::text || ':' || d || ':' || extract(epoch from now())::bigint,
        case when was = 0 then 'A shift was added to the published rota' else 'A published shift was made longer' end,
        format(case when was = 0 then '%s added a shift for %s on %s: %s–%s.' else '%s made the shift of %s on %s longer: %s–%s.' end, who, p.full_name, to_char(d, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        case when was = 0 then 'Dodata je smena u objavljen raspored' else 'Objavljena smena je produžena' end,
        format(case when was = 0 then '%s je dodao/la smenu za %s, %s: %s–%s.' else '%s je produžio/la smenu za %s, %s: %s–%s.' end, who, p.full_name, to_char(d, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        '#/rota?r=' || l.rid || '&w=' || w0)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform app.lead_tell_gm(d);
end $function$;
-- The rota page of the kitchen: read ('board') and every change it can make. The head and sous chef for their own kitchen, the corporate chef for each.
create or replace function public.kitchen_board(p_rid uuid, p_do text, p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare grp boolean := app.is_group_chef(); l record; deps uuid[]; w0 date; res jsonb := '{}'; s public.shifts; n public.rota_notes; gs uuid[]; x jsonb; i int := 0; g uuid; dep uuid;
begin
  if grp and not exists (select 1 from public.restaurants r where r.id = p_rid and r.kind = 'restaurant' and r.active) then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  if grp then perform set_config('app.kitchen_rid', p_rid::text, true); end if;
  select * into l from app.lead_dept();
  if l.rid is distinct from p_rid or not app.plans_kitchen() then
    if grp then raise exception 'This restaurant has no kitchen department' using errcode = '22023'; end if;
    raise exception 'You plan only the people of your own department' using errcode = '42501'; end if;
  deps := app.lead_deps();
  w0 := coalesce(p ->> 'week', p ->> 'day', p -> 'rows' -> 0 ->> 'work_date')::date; w0 := w0 - (extract(isodow from w0)::int - 1);
  if p_do = 'board' then
    gs := app.lead_guests(l.rid, l.dep, w0);
    res := jsonb_build_object(
      'depts', (select jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'section', d.section, 'sort_order', d.sort_order) order by d.sort_order, d.name) from public.departments d where d.id = any (deps)),
      'people', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'full_name', q.full_name, 'department_id', q.department_id, 'end_date', q.end_date, 'job_title', q.job_title, 'agency', q.agency, 'hr_pending', q.hr_pending,
                     'fixed', app.person_rank(q.id) > 0) order by q.full_name), '[]'::jsonb)
                   from public.people q where q.restaurant_id = l.rid and q.department_id = any (deps) and not q.off_rota and not q.is_system and (q.end_date is null or q.end_date >= w0)),
      'guests', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'full_name', q.full_name, 'department_id', l.dep, 'job_title', q.job_title, 'home', h.name, 'fixed', true) order by q.full_name), '[]'::jsonb)
                   from public.people q join public.restaurants h on h.id = q.restaurant_id where q.id = any (gs)),
      'week', (select jsonb_build_object('id', w.id, 'status', case when w.status = 'draft' and w.kitchen_published_at is not null then 'published' else w.status end, 'only', w.status = 'draft' and w.kitchen_published_at is not null)
                 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0),
      'shifts', (select coalesce(jsonb_agg(jsonb_build_object('id', z.id, 'person_id', z.person_id, 'department_id', z.department_id, 'work_date', z.work_date, 'kind', z.kind, 'start_at', z.start_at, 'end_at', z.end_at, 'break_min', z.break_min, 'job_title', z.job_title) order by z.start_at), '[]'::jsonb)
                   from public.shifts z join public.people q on q.id = z.person_id where z.restaurant_id = l.rid and z.work_date between w0 and w0 + 6 and ((q.restaurant_id = l.rid and q.department_id = any (deps)) or q.id = any (gs))),
      'warnings', app.lead_warnings(l.rid, l.dep, w0), 'gaps', app.lead_gaps(l.rid, l.dep, w0), 'elsewhere', app.lead_elsewhere(l.rid, deps, w0),
      'clocked', (select coalesce(jsonb_agg(distinct c.person_id || '|' || c.work_date), '[]'::jsonb) from public.clock_entries c join public.people q on q.id = c.person_id and q.restaurant_id = l.rid and q.department_id = any (deps) where c.work_date between w0 and w0 + 6),
      'notes', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'day', o.day, 'kind', o.kind, 'title', o.title, 'detail', o.detail, 'department_id', o.department_id, 'fixed', o.department_id is null) order by o.created_at), '[]'::jsonb)
                  from public.rota_notes o where o.restaurant_id = l.rid and o.day between w0 and w0 + 6 and (o.department_id is null or o.department_id = any (deps))),
      -- labour is a whole percent: enough to plan with, too rough to read somebody's pay from
      'plan', (select jsonb_agg(jsonb_build_object('day', f.day, 'forecast_sales', f.forecast_sales, 'forecast_covers', f.forecast_covers, 'planned_hours', f.planned_hours, 'headcount', f.headcount, 'forecast_set', f.forecast_set, 'forecast_note', f.forecast_note,
                   'planned_pct', case when f.forecast_sales > 0 then round(100 * f.planned_cost / f.forecast_sales) end) order by f.day) from app.kitchen_plan(l.rid, w0, deps) f),
      'plan_pct', (select round(100 * sum(f.planned_cost) / nullif(sum(f.forecast_sales), 0)) from app.kitchen_plan(l.rid, w0, deps) f where f.forecast_sales > 0),
      -- dates and a plain kind only: sickness and maternity show as "away"
      'asks', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'person_id', q.person_id, 'start_date', q.start_date, 'end_date', q.end_date, 'status', q.status, 'can', q.status = 'pending' and app.chef_decides(q),
                     'kind', case when q.kind = 'day_off' then 'day_off' when q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave') then 'leave' else 'away' end) order by q.start_date), '[]'::jsonb)
                 from public.requests q join public.people z on z.id = q.person_id where z.restaurant_id = l.rid and z.department_id = any (deps) and q.kind <> 'swap' and q.status in ('pending', 'approved') and q.start_date <= w0 + 6 and q.end_date >= w0),
      'positions', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'rank', o.rank)), '[]'::jsonb) from public.positions o where o.restaurant_id = l.rid),
      'groups', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'department_id', o.department_id, 'name', o.name, 'sort_order', o.sort_order) order by o.sort_order, o.name), '[]'::jsonb) from public.rota_groups o where o.restaurant_id = l.rid and o.department_id = any (deps)),
      'members', (select coalesce(jsonb_agg(jsonb_build_object('person_id', m.person_id, 'group_id', m.group_id)), '[]'::jsonb) from public.rota_group_members m join public.rota_groups o on o.id = m.group_id where m.restaurant_id = l.rid and o.department_id = any (deps)),
      'open', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'department_id', o.department_id, 'work_date', o.work_date, 'start_at', o.start_at, 'end_at', o.end_at, 'job_title', o.job_title, 'offered_by', o.offered_by,
                     'free', (select coalesce(jsonb_agg(f.v - 'phone' order by f.o), '[]'::jsonb) from jsonb_array_elements(app.chef_free(o)) with ordinality f(v, o))) order by o.work_date, o.start_at), '[]'::jsonb)
                 from public.open_shifts o where o.restaurant_id = l.rid and o.filled_at is null and o.department_id = any (deps) and o.work_date between w0 and w0 + 6 and o.end_at > (now() at time zone 'Europe/Belgrade')),
      'usual', (select coalesce(jsonb_agg(jsonb_build_object('s', u.s, 'e', u.e, 'b', u.b) order by u.s), '[]'::jsonb) from (
                 select to_char(z.start_at, 'HH24:MI') as s, to_char(z.end_at, 'HH24:MI') as e, coalesce(z.break_min, 0) as b from public.shifts z join public.people q on q.id = z.person_id
                  where z.restaurant_id = l.rid and q.department_id = any (deps) and z.kind = 'work' and z.work_date between w0 - 28 and w0 + 6 group by 1, 2, 3 order by count(*) desc limit 6) u),
      'holidays', (select coalesce(jsonb_agg(jsonb_build_object('day', h.day, 'name', h.name)), '[]'::jsonb) from public.public_holidays h where h.country = 'RS' and h.day between w0 and w0 + 6));
  elsif p_do = 'save' then
    if jsonb_array_length(p -> 'rows') not between 1 and 7 then raise exception 'Unknown' using errcode = '22023'; end if;
    perform pg_advisory_xact_lock(hashtextextended('lead:' || (p -> 'rows' -> 0 ->> 'person_id') || (p -> 'rows' -> 0 ->> 'work_date'), 0));
    if p ->> 'id' is not null then
      select * into s from public.shifts where id = (p ->> 'id')::uuid;
      if s.id is null then raise exception 'This shift is no longer there: someone else changed the rota. Refresh the page' using errcode = '22023'; end if;
      if (p -> 'was' ->> 'kind', (p -> 'was' ->> 'start_at')::timestamp, (p -> 'was' ->> 'end_at')::timestamp) is distinct from (s.kind::text, s.start_at::timestamp, s.end_at::timestamp) then
        raise exception 'Someone else changed this shift while you had it open. Refresh the page to see it.' using errcode = '22023'; end if;
    elsif not coalesce((p ->> 'second')::boolean, false) and exists (select 1 from jsonb_array_elements(p -> 'rows') z join public.shifts y on y.person_id = (z ->> 'person_id')::uuid and y.work_date = (z ->> 'work_date')::date and y.restaurant_id = l.rid) then
      raise exception 'Someone else changed this shift while you had it open. Refresh the page to see it.' using errcode = '22023';
    end if;
    for x in select z from jsonb_array_elements(p -> 'rows') z loop
      perform app.kitchen_put(x, case when i = 0 then (p ->> 'id')::uuid end); i := i + 1;
      if grp then perform app.kitchen_told(l.rid, w0, 'lead_save_shift', (x ->> 'person_id')::uuid, (x ->> 'work_date')::date); end if;
    end loop;
  elsif p_do = 'start' then
    if w0 + 6 < app.business_day() then raise exception 'This week is over' using errcode = '23514'; end if;
    insert into public.rota_weeks (restaurant_id, week_start) values (l.rid, w0) on conflict (restaurant_id, week_start) do nothing;
  elsif p_do = 'copy' then
    insert into public.rota_weeks (restaurant_id, week_start) values (l.rid, w0) on conflict (restaurant_id, week_start) do nothing;
    res := public.lead_copy_week(w0);
  elsif p_do = 'publish' then
    res := public.lead_publish_week(w0);
    if grp then perform app.kitchen_told(l.rid, w0, 'lead_publish_week', null, null); end if;
  elsif p_do = 'note' then
    dep := (p ->> 'department_id')::uuid;
    if dep is null or not dep = any (deps) then raise exception 'Notes from the kitchen are for the kitchen teams. Ask a manager for a note to everyone' using errcode = '42501'; end if;
    if btrim(coalesce(p ->> 'title', '')) = '' then raise exception 'Write a title' using errcode = '22023'; end if;
    if p ->> 'id' is not null then
      update public.rota_notes o set kind = p ->> 'kind', title = left(btrim(p ->> 'title'), 120), detail = nullif(left(btrim(p ->> 'detail'), 1000), ''), department_id = dep
       where o.id = (p ->> 'id')::uuid and o.restaurant_id = l.rid and o.department_id = any (deps);
      if not found then raise exception 'This note is not there any more. Refresh the page' using errcode = '22023'; end if;
    else
      insert into public.rota_notes (restaurant_id, day, kind, title, detail, department_id) values (l.rid, (p ->> 'day')::date, coalesce(p ->> 'kind', 'info'), left(btrim(p ->> 'title'), 120), nullif(left(btrim(p ->> 'detail'), 1000), ''), dep);
    end if;
  elsif p_do = 'note_gone' then
    delete from public.rota_notes o where o.id = (p ->> 'id')::uuid and o.restaurant_id = l.rid and o.department_id = any (deps);
    if not found then raise exception 'This note is not there any more. Refresh the page' using errcode = '22023'; end if;
  elsif p_do = 'group' then
    dep := (p ->> 'department_id')::uuid;
    if dep is null or not dep = any (deps) or btrim(coalesce(p ->> 'name', '')) = '' then raise exception 'You plan only the people of your own department' using errcode = '42501'; end if;
    insert into public.rota_groups (restaurant_id, department_id, name, sort_order) values (l.rid, dep, left(btrim(p ->> 'name'), 40), 10 + coalesce((select max(o.sort_order) from public.rota_groups o where o.department_id = dep), 0));
  elsif p_do = 'group_gone' then
    delete from public.rota_groups o where o.id = (p ->> 'id')::uuid and o.restaurant_id = l.rid and o.department_id = any (deps);
  elsif p_do = 'group_order' then
    for g in select z::uuid from jsonb_array_elements_text(p -> 'ids') z loop i := i + 1;
      update public.rota_groups o set sort_order = i * 10 where o.id = g and o.restaurant_id = l.rid and o.department_id = any (deps); end loop;
  elsif p_do = 'group_of' then
    if not exists (select 1 from public.people q where q.id = (p ->> 'person_id')::uuid and q.restaurant_id = l.rid and q.department_id = any (deps)) then raise exception 'You plan only the people of your own department' using errcode = '42501'; end if;
    g := (p ->> 'group_id')::uuid;
    if g is null then delete from public.rota_group_members m where m.person_id = (p ->> 'person_id')::uuid and m.restaurant_id = l.rid;
    elsif not exists (select 1 from public.rota_groups o where o.id = g and o.restaurant_id = l.rid and o.department_id = any (deps)) then raise exception 'You plan only the people of your own department' using errcode = '42501';
    else insert into public.rota_group_members (person_id, group_id, restaurant_id) values ((p ->> 'person_id')::uuid, g, l.rid) on conflict (person_id) do update set group_id = excluded.group_id, restaurant_id = excluded.restaurant_id; end if;
  elsif p_do = 'cover' then
    perform public.lead_cover((p ->> 'oid')::uuid, (p ->> 'pid')::uuid);
  else raise exception 'Unknown' using errcode = '22023';
  end if;
  if grp then perform set_config('app.kitchen_rid', '', true); end if;
  return res;
end $function$;

revoke all on function app.kitchen_told(uuid, date, text, uuid, date), app.kitchen_plan(uuid, date, uuid[]), app.kitchen_put(jsonb, uuid) from public, anon, authenticated;
revoke all on function public.kitchen_board(uuid, text, jsonb) from public, anon;
grant execute on function public.kitchen_board(uuid, text, jsonb) to authenticated, service_role;
-- a week where only the kitchen is out: the kitchen team reads its notes too
alter policy members_read on public.rota_notes using ((restaurant_id = any ((select app.can_ids('rota_view', 2))::uuid[])) or (app.is_member(restaurant_id) and exists (select 1 from public.rota_weeks w
  where w.restaurant_id = rota_notes.restaurant_id and w.week_start = rota_notes.day - (extract(isodow from rota_notes.day)::int - 1)
    and (w.status <> 'draft' or (w.kitchen_published_at is not null and rota_notes.department_id is not null and app.kitchen_dep(rota_notes.department_id) and app.in_kitchen())))));
notify pgrst, 'reload schema';
