-- Review round 111: Labour inspection "Here today" keeps the working day until 06:00; Find cover says who already works that day and
-- which rest or day limit the shift would break; a leave request says how many days are due until a contract that has an end.
begin;
do $x$
declare s text := pg_get_functiondef('public.inspection_today(uuid)'::regprocedure);
        a text := 'declare d date := (now() at time zone ''Europe/Belgrade'')::date;';
begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'inspection_today changed'; end if;
  execute replace(s, a, 'declare d date := app.business_day();');
end $x$;

-- beside cover_candidates: what each of them already works that day, and what the shift would make of the day and of the rest
create function public.cover_checks(oid uuid)
 returns table(person_id uuid, same_day text, day_hours numeric, rest_hours numeric, over_day boolean, short_rest boolean)
 language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  with o as (select os.*, app.rules(os.restaurant_id) as j from public.open_shifts os where os.id = oid and app.can(os.restaurant_id, 'rota_edit', 1)),
  x as (
    select p.id, o.restaurant_id as rid, o.j, app.rules_on(o.restaurant_id) as on_,
           (select string_agg(to_char(s.start_at, 'HH24:MI') || '–' || to_char(s.end_at, 'HH24:MI'), ', ' order by s.start_at)
              from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date = o.work_date) as same_day,
           (app.real_minutes(o.start_at, o.end_at) - coalesce(o.break_min, 0)
             + coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) from public.shifts s
                          where s.person_id = p.id and s.kind = 'work' and s.work_date = o.work_date), 0)) / 60.0 as h,
           -- rest between two working days: before the first shift of the day, and after the last one
           app.real_minutes((select max(s.end_at) from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date between o.work_date - 2 and o.work_date - 1),
             (select least(o.start_at, min(s.start_at)) from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date = o.work_date)) / 60.0 as before,
           app.real_minutes((select greatest(o.end_at, max(s.end_at)) from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date = o.work_date),
             (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date between o.work_date + 1 and o.work_date + 2)) / 60.0 as after
      from o join public.people p on app.works_at(p.id, o.restaurant_id)
     where not p.off_rota)
  select x.id, x.same_day, round(x.h::numeric, 1), round(least(x.before, x.after)::numeric, 1),
         x.on_ and app.law('day', x.rid) and x.h > (x.j ->> 'max_day_hours')::numeric,
         x.on_ and app.law('rest12', x.rid) and coalesce(least(x.before, x.after) < 12, false)
    from x
$function$;

-- leave still free in a year if the contract is not extended: the usual balance, with the year's right cut at the contract's end
create function app.leave_to_contract(pid uuid, yr integer)
 returns table(contract_end date, days numeric)
 language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  with p as (
    select p.id, p.contract_end, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20) as full_days,
           greatest(coalesce(app.employed_from(p.id, p.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f
      from public.people p
     where p.id = pid and p.end_date is null and not coalesce(p.agency, false) and p.contract_type = 'fixed_term'
       and p.contract_end < make_date(yr, 12, 31)),
  d as (
    select p.*, case when p.contract_end < p.f then 0
                     else ceil(p.full_days * least(12, extract(year from age(p.contract_end + 1, p.f)) * 12 + extract(month from age(p.contract_end + 1, p.f)))::numeric / 12) end as due
      from p)
  select d.contract_end, public.leave_left(pid, yr) - greatest(app.leave_entitlement(pid, yr) - d.due, 0) from d
$function$;
revoke all on function app.leave_to_contract(uuid, integer) from public, anon, authenticated;

create function public.request_contract(reqs uuid[])
 returns table(id uuid, contract_end date, days numeric, asked integer)
 language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select q.id, c.contract_end, c.days, app.annual_leave_days(q.person_id, q.start_date, q.end_date, y.yr)
    from public.requests q
    cross join lateral (select extract(year from q.start_date)::int as yr) y
    cross join lateral app.leave_to_contract(q.person_id, y.yr) c
   where q.id = any (reqs[1:500]) and q.kind = 'annual_leave' and q.status = 'pending'
     and app.annual_leave_days(q.person_id, q.start_date, q.end_date, y.yr) > c.days
     and (app.can(q.restaurant_id, 'rota_edit', 2) or app.can(q.restaurant_id, 'hr_records', 1) or coalesce(app.chef_decides(q), false))
$function$;

create function public.my_contract_leave()
 returns table(yr integer, contract_end date, days numeric)
 language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select y.yr, c.contract_end, c.days
    from (select extract(year from (now() at time zone 'Europe/Belgrade'))::int + g as yr from generate_series(0, 1) g) y
    cross join lateral app.leave_to_contract(app.me(), y.yr) c
$function$;
revoke all on function public.cover_checks(uuid), public.request_contract(uuid[]), public.my_contract_leave() from public, anon;
grant execute on function public.cover_checks(uuid), public.request_contract(uuid[]), public.my_contract_leave() to authenticated;
commit;
