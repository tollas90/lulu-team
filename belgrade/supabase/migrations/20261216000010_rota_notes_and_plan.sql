-- Smarter rota: day notes staff can see, a sales forecast against planned labour, and more warnings
-- (approved leave clashes, too little rest between shifts). Safe to run more than once.

-- ---------------------------------------------------------------------------
-- Day notes: events, VIPs, deliveries, maintenance, training, anything staff should know
-- ---------------------------------------------------------------------------
create table if not exists public.rota_notes (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id),
  day           date not null,
  kind          text not null default 'info' check (kind in ('event', 'vip', 'delivery', 'maintenance', 'training', 'info')),
  title         text not null check (length(trim(title)) between 1 and 120),
  detail        text check (detail is null or length(detail) <= 1000),
  department_id uuid references public.departments(id) on delete set null,   -- null = everyone
  created_by    uuid references public.people(id) default app.me(),
  created_at    timestamptz not null default now()
);
create index if not exists rota_notes_day on public.rota_notes (restaurant_id, day);

alter table public.rota_notes enable row level security;
alter table public.rota_notes force row level security;
revoke all on public.rota_notes from anon;
grant select, insert, update, delete on public.rota_notes to authenticated;

drop policy if exists members_read on public.rota_notes;
create policy members_read on public.rota_notes for select to authenticated
  using (app.is_manager(restaurant_id)
         or (app.is_member(restaurant_id) and exists (
               select 1 from public.rota_weeks w
               where w.restaurant_id = rota_notes.restaurant_id
                 and w.week_start = rota_notes.day - (extract(isodow from rota_notes.day)::int - 1)
                 and w.status <> 'draft')));
drop policy if exists manager_write on public.rota_notes;
create policy manager_write on public.rota_notes for all to authenticated
  using (app.is_manager(restaurant_id)) with check (app.is_manager(restaurant_id));

do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'audit' and tgrelid = 'public.rota_notes'::regclass) then
    create trigger audit after insert or update or delete on public.rota_notes for each row execute function app.audit();
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Plan for a week: forecast from the same weekday of the last 4 weeks, against what is rostered
-- ---------------------------------------------------------------------------
create or replace function public.rota_plan(rid uuid, week date)
returns table (day date, forecast_sales numeric, forecast_covers numeric, planned_hours numeric, headcount int,
               planned_cost numeric, planned_pct numeric, target_pct numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with ok as (select app.is_manager(rid) as m, app.is_hr(rid) as pay),
  g as (select employer_contrib_pct as contrib, labour_target_pct as target from public.group_settings limit 1),
  d as (select (week + i) as day from generate_series(0, 6) i),
  fc as (
    select d.day, round(avg(c.net_sales), 0) as sales, round(avg(c.covers), 0) as covers
    from d join public.daily_closes c
      on c.restaurant_id = rid and c.business_date in (d.day - 7, d.day - 14, d.day - 21, d.day - 28)
    group by d.day
  ),
  sh as (
    select s.work_date as day, s.person_id,
           (extract(epoch from (s.end_at - s.start_at)) / 60 - s.break_min) / 60.0 as h,
           pr.hourly_rate, pr.monthly_gross
    from public.shifts s
    left join lateral (select x.hourly_rate, x.monthly_gross from public.pay_rates x
                       where x.person_id = s.person_id and x.restaurant_id = rid and x.effective_from <= s.work_date
                       order by x.effective_from desc limit 1) pr on true
    where s.restaurant_id = rid and s.kind = 'work' and s.work_date between week and week + 6
  ),
  pl as (
    select day, sum(h) as hours, count(distinct person_id)::int as heads,
           sum(case when monthly_gross is null then h * coalesce(hourly_rate, 0) else 0 end) as hourly_cost
    from sh group by day
  ),
  sal as (   -- salaried staff of this restaurant accrue every calendar day
    select d.day, sum(pr.monthly_gross * 12 / 365) as cost
    from d join public.people p on p.restaurant_id = rid
              and (p.start_date is null or p.start_date <= d.day) and (p.end_date is null or p.end_date >= d.day)
    join lateral (select x.monthly_gross from public.pay_rates x
                  where x.person_id = p.id and x.restaurant_id = rid and x.effective_from <= d.day
                  order by x.effective_from desc limit 1) pr on pr.monthly_gross is not null
    group by d.day
  )
  select d.day, fc.sales, fc.covers, round(coalesce(pl.hours, 0), 1), coalesce(pl.heads, 0),
         case when ok.pay then round((coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100), 0) end,
         case when ok.pay and fc.sales > 0
              then round(100 * (coalesce(pl.hourly_cost, 0) + coalesce(sal.cost, 0)) * (1 + g.contrib / 100) / fc.sales, 1) end,
         g.target
  from d cross join ok cross join g
  left join fc on fc.day = d.day left join pl on pl.day = d.day left join sal on sal.day = d.day
  where ok.m
  order by d.day
$$;
revoke execute on function public.rota_plan(uuid, date) from public, anon;
grant execute on function public.rota_plan(uuid, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Rota warnings: labour rules (only with the switch on) plus clashes that always matter
-- ---------------------------------------------------------------------------
create or replace function public.rota_warnings(rid uuid, week date)
returns table (person_id uuid, full_name text, work_date date, warning text)
language sql stable security invoker set search_path = public, pg_temp as $$
  with r as (select app.rules(rid) as j where app.rules_on(rid)),
  s as (
    select sh.person_id, sh.work_date, sh.start_at, sh.end_at,
           (extract(epoch from (sh.end_at - sh.start_at)) / 60 - sh.break_min) / 60.0 as h
    from public.shifts sh
    where sh.restaurant_id = rid and sh.kind = 'work'
      and sh.work_date between week - 1 and week + 6
  ),
  wk as (select * from s where work_date >= week),
  day_tot as (select person_id, work_date, sum(h) as h from wk group by 1, 2),
  week_tot as (select person_id, sum(h) as h from wk group by 1),
  gaps as (
    select person_id, work_date, start_at,
           lag(end_at) over (partition by person_id order by start_at) as prev_end
    from s
  )
  -- more than 12 hours in a day, overtime included
  select d.person_id, p.full_name, d.work_date,
         format('%s h on one day; the limit is %s h', round(d.h::numeric, 1), (r.j ->> 'max_day_hours'))
  from day_tot d cross join r join public.people p on p.id = d.person_id
  where d.h > (r.j ->> 'max_day_hours')::numeric
  union all
  -- more than 8 hours of overtime in the week
  select w.person_id, p.full_name, null::date,
         format('%s h this week: %s h overtime; the limit is %s h', round(w.h::numeric, 1),
                round((w.h - (r.j ->> 'week_hours')::numeric)::numeric, 1), (r.j ->> 'overtime_max_week_hours'))
  from week_tot w cross join r join public.people p on p.id = w.person_id
  where w.h - (r.j ->> 'week_hours')::numeric > (r.j ->> 'overtime_max_week_hours')::numeric
  union all
  -- less than 12 hours' rest between two shifts (Art. 66)
  select gp.person_id, p.full_name, gp.work_date,
         format('only %s h rest before this shift; at least 12 h is needed',
                round((extract(epoch from (gp.start_at - gp.prev_end)) / 3600)::numeric, 1))
  from gaps gp cross join r join public.people p on p.id = gp.person_id
  where gp.work_date >= week and gp.prev_end is not null and gp.start_at > gp.prev_end
    and gp.start_at - gp.prev_end < interval '12 hours'
  union all
  -- no day off in the week (weekly rest, Art. 67)
  select w.person_id, p.full_name, null::date, 'works all 7 days; weekly rest of at least 24 h is needed'
  from (select person_id from wk group by person_id having count(distinct work_date) = 7) w
  cross join r join public.people p on p.id = w.person_id
  union all
  -- rostered on approved leave or an approved day off (always shown)
  select distinct wk.person_id, p.full_name, wk.work_date,
         format('rostered on approved %s', case q.kind when 'annual_leave' then 'annual leave' else 'day off' end)
  from wk join public.requests q on q.person_id = wk.person_id and q.status = 'approved'
       and q.kind in ('annual_leave', 'day_off') and wk.work_date between q.start_date and q.end_date
  join public.people p on p.id = wk.person_id
  union all
  -- published too late: staff must get the rota at least N days ahead
  select null::uuid, null::text, week,
         format('Week starts in %s days; the rota must be published %s days ahead',
                week - (now() at time zone 'Europe/Belgrade')::date, (r.j ->> 'rota_notice_days'))
  from r
  where week - (now() at time zone 'Europe/Belgrade')::date < (r.j ->> 'rota_notice_days')::int
    and exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = week and w.status = 'draft')
  order by 3 nulls first, 2
$$;
grant execute on function public.rota_warnings(uuid, date) to authenticated;
