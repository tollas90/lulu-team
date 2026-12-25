-- Review round 112: a public holiday on which the restaurant was closed all day. Whoever was on the rota gets their holiday pay also when
-- the day is not one of their contract days (a Saturday), from January 2027; and Payroll says "paid as a public holiday", not "no pay".
begin;
-- paid by the hour and on the rota of a restaurant that was closed all that holiday
create function app.holiday_rota(pid uuid, d date)
 returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select d >= date '2027-01-01'
     and exists (select 1 from public.shifts s join public.daily_closes c on c.restaurant_id = s.restaurant_id and c.business_date = s.work_date and c.closed_all_day
                  where s.person_id = pid and s.work_date = d and s.kind = 'work')
     and not exists (select 1 from public.shifts o where o.person_id = pid and o.work_date = d and o.kind = 'work'
                        and not exists (select 1 from public.daily_closes oc where oc.restaurant_id = o.restaurant_id and oc.business_date = d and oc.closed_all_day))
     and exists (select 1 from app.rate_on(pid, d) x where x.monthly_gross is null and x.hourly_rate is not null)
$function$;
revoke all on function app.holiday_rota(uuid, date) from public, anon, authenticated;
do $x$
declare s text := pg_get_functiondef('app.absence_cost(uuid[],date,date)'::regprocedure);
        a text := 'and extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), ''{1,2,3,4,5}''::smallint[]))';
begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'absence_cost changed'; end if;
  execute replace(s, a, 'and (extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), ''{1,2,3,4,5}''::smallint[])) or app.holiday_rota(p.id, ph.day))');
end $x$;
create or replace function app.closed_gaps(pids uuid[], m0 date, m1 date)
 returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  with g as (
    select m.*, c.closed_reason, app.home_on(m.person_id, m.work_date) as home
      from app.missing_hours(null, pids, m0, m1) m join public.daily_closes c on c.restaurant_id = m.restaurant_id and c.business_date = m.work_date and c.closed_all_day),
  hol as (
    select distinct k.person_id, k.day
      from (select g.work_date, array_agg(distinct g.home) as homes from g join public.restaurants r on r.id = g.home
             where exists (select 1 from public.public_holidays h where h.country = r.country and h.day = g.work_date) group by 1) d
      cross join lateral app.absence_cost(d.homes, d.work_date, d.work_date) k where k.kind = 'holiday' and k.cost > 0)
  select coalesce(jsonb_agg(jsonb_build_object('day', y.work_date, 'reason', y.closed_reason, 'people', y.people) order by y.work_date), '[]'::jsonb) from (
    select g.work_date, g.closed_reason, jsonb_agg(distinct jsonb_build_object('person_id', g.person_id, 'name', g.full_name, 'paid', app.closed_paid(g.person_id, g.work_date),
             'holiday', exists (select 1 from hol where hol.person_id = g.person_id and hol.day = g.work_date))) as people
      from g group by 1, 2) y
$function$;
commit;
