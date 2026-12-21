-- Package W (21 Dec): headcount, FTE and turnover for owners and group HR.
-- W1 headcount_report(): one row per restaurant the caller may see HR records of (owners, group HR, hr_records access).
--    Head office, agency staff and system records are left out. FTE: weekly contract hours / 40 (full time when none is set);
--    casuals: hours worked in the last 28 days / 160. Turnover: leavers in 12 months / average headcount (13 month points).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000163'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000163 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function public.headcount_report()
returns table (restaurant_id uuid, restaurant text, headcount integer, fte numeric, starters_month integer, leavers_month integer,
               starters_year integer, leavers_year integer, avg_headcount numeric, turnover_pct numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  r as (select x.id, x.name from public.restaurants x
         where x.active and x.kind <> 'head_office'
           and (app.is_owner() or app.is_group_hr() or app.can(x.id, 'hr_records', 2))),
  p as (select x.id, x.restaurant_id, x.start_date, x.end_date, x.employment_type, x.week_hours
          from public.people x where x.restaurant_id in (select r.id from r) and not x.agency and not x.is_system),
  worked as (select h.person_id, sum(h.hours) as hours from public.hours_detail h, t
              where h.restaurant_id in (select r.id from r) and h.work_date > t.d - 28 and h.work_date <= t.d group by h.person_id),
  cur as (select p.restaurant_id, count(*)::int as n,
                 sum(case when p.employment_type = 'casual' then coalesce(w.hours, 0) / 160.0
                          else coalesce(app.wh_on(p.id, t.d, p.week_hours), 40) / 40.0 end) as fte
            from p cross join t left join worked w on w.person_id = p.id
           where (p.start_date is null or p.start_date <= t.d) and (p.end_date is null or p.end_date >= t.d)
           group by p.restaurant_id),
  moves as (select p.restaurant_id,
                   count(*) filter (where p.start_date >= date_trunc('month', t.d)::date and p.start_date <= t.d)::int as sm,
                   count(*) filter (where p.end_date >= date_trunc('month', t.d)::date and p.end_date <= t.d)::int as lm,
                   count(*) filter (where p.start_date > (t.d - interval '12 months')::date and p.start_date <= t.d)::int as sy,
                   count(*) filter (where p.end_date > (t.d - interval '12 months')::date and p.end_date <= t.d)::int as ly
              from p cross join t group by p.restaurant_id),
  av as (select p.restaurant_id, count(*) / 13.0 as n
           from t cross join generate_series(0, 12) k
           join p on (p.start_date is null or p.start_date <= (t.d - make_interval(months => k))::date)
                 and (p.end_date is null or p.end_date >= (t.d - make_interval(months => k))::date)
          group by p.restaurant_id)
  select r.id, r.name, coalesce(cur.n, 0), round(coalesce(cur.fte, 0), 1), coalesce(moves.sm, 0), coalesce(moves.lm, 0),
         coalesce(moves.sy, 0), coalesce(moves.ly, 0), round(coalesce(av.n, 0), 2),
         round(100 * coalesce(moves.ly, 0) / nullif(av.n, 0), 1)
    from r left join cur on cur.restaurant_id = r.id left join moves on moves.restaurant_id = r.id
    left join av on av.restaurant_id = r.id
   order by r.name
$$;
revoke all on function public.headcount_report() from public, anon;
grant execute on function public.headcount_report() to authenticated;

commit;
