-- Test data: 25 December is an ordinary working day in Belgrade restaurants, so the test rota has shifts on it too.


CREATE OR REPLACE FUNCTION app.td_week(rid uuid, wk date, st text, d_from date DEFAULT NULL::date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record; d date; i int; wi int := (wk - date '2026-01-05') / 7; nd int; len numeric; brk int; s time; e time; n int := 0;
        am boolean; pm boolean; days int[]; miya boolean; gm uuid := app.td_role(rid, 'gm');
begin
  if extract(isodow from wk) <> 1 then raise exception 'td_week: % is not a Monday', wk; end if;
  select r.code like 'MIYA%' into miya from public.restaurants r where r.id = rid;
  insert into public.rota_weeks (restaurant_id, week_start, status) values (rid, wk, 'draft') on conflict (restaurant_id, week_start) do nothing;
  if not exists (select 1 from public.shifts x where x.restaurant_id = rid and x.work_date between wk and wk + 6) then
    for p in select pe.*, coalesce(dp.name, '') as dept from public.people pe left join public.departments dp on dp.id = pe.department_id
              where pe.restaurant_id = rid and pe.email like '%.invalid' and not pe.is_system and not pe.off_rota
                and (pe.end_date is null or pe.end_date >= wk) and (pe.start_date is null or pe.start_date <= wk + 6) loop
      nd := case when p.contract_type = 'part_time' and coalesce(p.week_hours, 40) <= 20 then 4
                 when p.contract_type = 'part_time' then least(5, ceil(coalesce(p.week_hours, 40) / 8.0)::int)
                 when p.date_of_birth > wk - interval '18 years' then 4 else 5 end;
      len := case when p.contract_type = 'part_time' then coalesce(p.week_hours, 40) / nd
                  when p.date_of_birth > wk - interval '18 years' then 5.5 else 8 end;
      days := case p.job_title when 'Restaurant manager' then '{1,2,3,4,5}' when 'Assistant manager' then '{3,4,5,6,7}'
                               when 'Floor supervisor' then '{1,2,5,6,7}' when 'Breakfast supervisor' then '{1,2,5,6,7}'
                               when 'Head chef' then '{2,3,4,5,6}' end;
      if days is null then
        select array_agg(x order by x) into days from (
          select x from generate_series(1, 7) x
           order by app.td_n(p.id::text || ':' || wi || ':' || x) + case when x in (5, 6) then 800 when x = 7 then 350 else 0 end desc
           limit nd) y;
      end if;
      am := (app.td_n(p.id::text) + wi) % 2 = 0;
      for i in 0..6 loop
        d := wk + i;
        continue when not (extract(isodow from d)::int = any (days)) or (d_from is not null and d < d_from)
                   or d < coalesce(p.start_date, d) or d > coalesce(p.end_date, d)
                   or exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                                and d between q.start_date and q.end_date);
        if p.job_title = 'Restaurant manager' then s := '10:00';
        elsif p.job_title = 'Assistant manager' then s := '15:30';
        elsif p.job_title = 'Floor supervisor' then s := '16:00';
        elsif p.job_title = 'Breakfast supervisor' then s := '06:30';
        elsif p.job_title = 'Head chef' then s := '10:00';
        elsif p.date_of_birth > wk - interval '18 years' then s := '10:00';
        elsif p.contract_type = 'part_time' and len < 6 then s := '11:00';
        else
          -- the late shift when the early one would leave less than 12 hours' rest after the day before
          s := case when p.dept = 'Kitchen' then '08:00' when p.dept = 'Bar' then '10:00' when p.dept = 'Stewarding' then (case when miya then '07:30' else '11:00' end)
                    else (case when miya then '07:00' else '10:30' end) end;
          pm := not am or coalesce((select max(x.end_at) from public.shifts x where x.person_id = p.id and x.work_date < d and x.work_date >= d - 2 and x.kind = 'work')
                                   > d + s - interval '12 hours', false);
          if p.dept = 'Kitchen' then s := case when not pm then '08:00' else '15:00' end;
          elsif p.dept = 'Bar' then s := case when not pm then '10:00' when miya then '15:30' else '17:00' end;
          elsif p.dept = 'Stewarding' then s := case when not pm then (case when miya then '07:30' else '11:00' end) when miya then '15:30' else '17:00' end;
          else s := case when not pm then (case when miya then '07:00' else '10:30' end) when miya then '15:00' else '16:00' end;
          end if;
        end if;
        brk := case when len >= 6 then 30 when len >= 5 then 30 else 0 end;
        e := s + make_interval(mins => (len * 60)::int + brk);
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min)
        values (rid, p.id, p.department_id, d, 'work', d + s, case when e <= s then d + 1 + e else d + e end, brk);
        n := n + 1;
      end loop;
    end loop;
  end if;
  if st in ('published', 'locked') then
    update public.rota_weeks set status = 'published', published_by = coalesce(published_by, gm),
           published_at = coalesce(published_at, least(now(), ((wk - 10) + time '14:00') at time zone 'Europe/Belgrade'))
     where restaurant_id = rid and week_start = wk and status = 'draft';
  end if;
  return n;
end $function$;
