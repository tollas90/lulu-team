-- Fresh board round 3, package O (21 Dec): labour inspector.
-- O3 (decision 4) evidencija counts over 8 h a day and over 40 h a week per person across all restaurants, by the
--    real week (also across months).
-- O4 Weekly rest (Art. 67: 24 h + 12 h daily rest) under 36 h in the 7 days to a work day is flagged (weekly_rest_short).
-- O6 Hand-typed or changed hours are marked with who changed them.
-- O2 The app reads the record in pages (no 1,000-row cut). O1 print layout is in the app (landscape).
-- O5 rota_changes(rid, week): each shift change after publishing with who and when; raspored flags late publishing
--    (less than 5 days before the week starts).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000156'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000156 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;


drop function if exists public.evidencija(uuid, date);
create function public.evidencija(rid uuid, month date)
 returns table(person_id uuid, full_name text, job_title text, work_date date, code text, start_at timestamp, end_at timestamp, break_min integer,
               hours numeric, night_hours numeric, holiday_hours numeric, over_8 numeric, clock_in timestamp, clock_out timestamp, source text,
               confirmed_by text, confirmed_at timestamptz, note text, day_hours numeric, week_over_40 numeric, rest_hours numeric,
               hand_made boolean, changed_by text, weekly_rest_short boolean, week_hours numeric)
 language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', month)::date; m1 date := (date_trunc('month', month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  with ppl as (select distinct h.person_id from public.hours h where h.restaurant_id = rid and h.work_date between m0 and m1),
  -- every restaurant, from the Monday before the month to the Sunday after it: real weeks and the 7 days before each day
  allh as (
    select h.person_id, h.work_date, h.start_at, h.end_at,
           round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs
      from public.hours h
     where h.person_id in (select ppl.person_id from ppl) and not coalesce(h.no_show, false)
       and h.work_date between m0 - 13 and m1 + 6),
  dsum as (select a.person_id, a.work_date, sum(a.hrs) s from allh a group by 1, 2),
  wsum as (select a.person_id, date_trunc('week', a.work_date)::date wk, sum(a.hrs) s from allh a group by 1, 2),
  gaps as (select a.person_id, a.start_at, extract(epoch from a.start_at - lag(a.end_at) over (partition by a.person_id order by a.start_at)) / 3600.0 g from allh a),
  h as (
    select h.*, p.full_name as pname, p.job_title as pjob,
           round(coalesce(h.calc_hours, (app.real_minutes(h.start_at, h.end_at) - h.break_min) / 60.0), 2) as hrs
      from public.hours h join public.people p on p.id = h.person_id
     where h.restaurant_id = rid and h.work_date between m0 and m1 and not coalesce(h.no_show, false)
  ),
  hx as (
    select h.*,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at desc, h.id desc) as rn_last,
           row_number() over (partition by h.person_id, h.work_date order by h.start_at, h.id) as rn_first,
           row_number() over (partition by h.person_id, date_trunc('week', h.work_date) order by h.work_date desc, h.start_at desc, h.id desc) as rn_wlast
      from h
  )
  select hx.person_id, hx.pname, hx.pjob, hx.work_date, 'RAD'::text, hx.start_at, hx.end_at, hx.break_min, hx.hrs,
         round(coalesce(hx.calc_night, app.night_minutes(hx.start_at, hx.end_at, '22:00', '06:00') / 60.0), 2),
         round(coalesce(hx.calc_holiday, 0), 2),
         case when hx.rn_last = 1 then greatest(round(ds.s - 8, 2), 0) else 0 end,
         hx.clock_in, hx.clock_out, hx.source, cb.full_name, hx.confirmed_at, hx.note,
         case when hx.rn_last = 1 then round(ds.s, 2) end,
         case when hx.rn_wlast = 1 and ws.s > 40 then round(ws.s - 40, 2) end,
         case when hx.rn_first = 1 then
           (select case when x.g < 12 then round(x.g, 1) end from (
              select extract(epoch from hx.start_at - max(h2.end_at)) / 3600.0 as g
                from public.hours h2 where h2.person_id = hx.person_id and not coalesce(h2.no_show, false)
                 and h2.work_date < hx.work_date and h2.work_date >= hx.work_date - 2 and h2.end_at <= hx.start_at) x) end,
         hx.hand_made, ed.full_name,
         case when hx.rn_first = 1 then
           -- worked on 7 days in a row, or no break of 36 h in the 7 days up to this one
           (select count(distinct a.work_date) >= 7 from allh a where a.person_id = hx.person_id and a.work_date between hx.work_date - 6 and hx.work_date)
           or ((select min(a.work_date) from allh a where a.person_id = hx.person_id and a.work_date between hx.work_date - 6 and hx.work_date) = hx.work_date - 6
               and coalesce((select max(gp.g) from gaps gp where gp.person_id = hx.person_id
                              and gp.start_at::date between hx.work_date - 5 and hx.work_date), 0) < 36)
         end,
         case when hx.rn_wlast = 1 then round(ws.s, 2) end
    from hx
    left join public.people cb on cb.id = hx.confirmed_by
    left join public.people ed on ed.id = hx.edited_by
    left join dsum ds on ds.person_id = hx.person_id and ds.work_date = hx.work_date
    left join wsum ws on ws.person_id = hx.person_id and ws.wk = date_trunc('week', hx.work_date)::date
  union all
  select q.person_id, p.full_name, p.job_title, g::date,
         case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end,
         null, null, null, null, null, null, null, null, null, q.kind, dp.full_name, q.decided_at, nullif(trim(coalesce(q.reason, '')), ''),
         null, null, null, null, null, null, null
    from public.requests q join public.people p on p.id = q.person_id
    left join public.people dp on dp.id = q.decided_by
    cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, m1), interval '1 day') g
   where q.restaurant_id = rid and q.status = 'approved' and q.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity')
     and q.start_date <= m1 and q.end_date >= m0
     and not (q.checked_days is not null and g::date = any (q.checked_days))
  union all
  select p.id, p.full_name, p.job_title, ph.day, 'DP'::text,
         null, null, null, null, null, null, null, null, null, 'holiday', null, null, ph.name, null, null, null, null, null, null, null
    from public.public_holidays ph
    join public.restaurants rr on rr.id = rid and rr.country = ph.country
    join public.people p on not coalesce(p.is_system, false) and not coalesce(p.agency, false) and not coalesce(p.off_rota, false)
                        and (p.start_date is null or p.start_date <= ph.day) and (p.end_date is null or p.end_date >= ph.day)
                        and app.home_on(p.id, ph.day) = rid
   where ph.day between m0 and m1
     and extract(isodow from ph.day)::smallint = any (coalesce(app.wd_on(p.id, ph.day, p.work_days), '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = ph.day and not coalesce(h.no_show, false))
     and not exists (select 1 from public.requests s where s.person_id = p.id and s.status = 'approved'
                       and s.kind in ('annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity') and ph.day between s.start_date and s.end_date)
  order by 2, 4, 6 nulls last;
end $$;
revoke all on function public.evidencija(uuid, date) from public, anon;
grant execute on function public.evidencija(uuid, date) to authenticated;

-- O5 rota changes after publishing, one by one
create or replace function public.rota_changes(rid uuid, p_week date)
returns table (at timestamptz, who text, action text, person text, work_date date, was text, now_is text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare w public.rota_weeks;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select * into w from public.rota_weeks x where x.restaurant_id = rid and x.week_start = p_week;
  if w.published_at is null then return; end if;
  return query
  select a.at, coalesce(pa.full_name, 'System'), a.action,
         (select full_name from public.people where id = coalesce(a.new_row ->> 'person_id', a.old_row ->> 'person_id')::uuid),
         coalesce(a.new_row ->> 'work_date', a.old_row ->> 'work_date')::date,
         case when a.old_row is not null then to_char((a.old_row ->> 'start_at')::timestamp, 'HH24:MI') || '–' || to_char((a.old_row ->> 'end_at')::timestamp, 'HH24:MI') end,
         case when a.new_row is not null and a.action <> 'DELETE' then to_char((a.new_row ->> 'start_at')::timestamp, 'HH24:MI') || '–' || to_char((a.new_row ->> 'end_at')::timestamp, 'HH24:MI') end
    from public.audit_log a left join public.people pa on pa.id = a.actor
   where a.table_name = 'shifts' and a.at > w.published_at
     and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
     and coalesce(a.new_row ->> 'work_date', a.old_row ->> 'work_date')::date between w.week_start and w.week_start + 6
   order by a.at;
end $$;
revoke all on function public.rota_changes(uuid, date) from public, anon;
grant execute on function public.rota_changes(uuid, date) to authenticated;

drop function if exists public.raspored(uuid, date);
create function public.raspored(rid uuid, p_month date)
 returns table(week_start date, status text, published_at timestamptz, published_by text, warnings jsonb, changes_after integer, last_change timestamptz, late_publish boolean)
 language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select w.week_start, w.status, w.published_at, pb.full_name, w.publish_warnings, ch.n, ch.last,
         w.published_at is not null and (w.published_at at time zone 'Europe/Belgrade')::date > w.week_start - 5
    from public.rota_weeks w
    left join public.people pb on pb.id = w.published_by
    left join lateral (
      select count(*)::int as n, max(a.at) as last from public.audit_log a
       where a.table_name = 'shifts' and w.published_at is not null and a.at > w.published_at
         and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
         and coalesce(a.new_row ->> 'work_date', a.old_row ->> 'work_date')::date between w.week_start and w.week_start + 6) ch on true
   where w.restaurant_id = rid and w.week_start between m0 - 6 and m1
   order by w.week_start;
end $$;
revoke all on function public.raspored(uuid, date) from public, anon;
grant execute on function public.raspored(uuid, date) to authenticated;

commit;
