-- 400: the Goals page opened in about 3.5 s: the kitchen departments are looked up once, not for every hours row, and only days with guests are read.
create or replace function app.goal_flow(rid uuid, a date, b date) returns numeric language sql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
  with k as materialized (select app.goal_deps(rid, 'k') as ids),
  c as materialized (select business_date as d, covers from public.daily_closes where restaurant_id = rid and business_date between a and b and not coalesce(closed_all_day, false) and covers > 0),
  h as (select sum(x.hours) as hours from app.hour_rows(array[rid], (select min(d) from c), (select max(d) from c)) x where x.restaurant_id = rid and x.department_id = any ((select ids from k)::uuid[]) and x.work_date in (select d from c))
  select round((select sum(covers) from c) / nullif(h.hours, 0), 2) from h $$;
revoke all on function app.goal_flow(uuid, date, date) from public, anon, authenticated;
