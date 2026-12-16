-- Leave left for many people in one call (HR leave and Requests pages called leave_left once per person).
-- Same rules as leave_left: it runs with the caller's own access, so people they cannot see come back empty.
create or replace function public.leave_left_many(pids uuid[], yr integer default (extract(year from (now() at time zone 'Europe/Belgrade')))::integer)
returns table (person_id uuid, days_left numeric)
language sql stable set search_path = public, pg_temp as $fn$
  select p.pid, public.leave_left(p.pid, yr) from unnest(pids[1:500]) as p(pid)
$fn$;
revoke all on function public.leave_left_many(uuid[], integer) from public, anon;
grant execute on function public.leave_left_many(uuid[], integer) to authenticated;
