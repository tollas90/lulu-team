-- Test data only: the chefs' rota (v253) gets example groups and notes, kept going by the morning roll.
create or replace function app.td_kitchen(rid uuid, wk date) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare kit uuid; chef uuid; n int := 0; g record; gid uuid; miya boolean;
begin
  select d.id into kit from public.departments d where d.restaurant_id = rid and d.name ~* app.dept_re('kitchen') order by d.sort_order, d.id limit 1;
  select p.id into chef from public.people p where p.restaurant_id = rid and p.head_chef and p.end_date is null and p.email like '%.invalid' order by p.id limit 1;
  if kit is null or chef is null then return 0; end if;
  select x.code like 'MIYA%' into miya from public.restaurants x where x.id = rid;
  -- groups: only where the kitchen has none yet
  if not exists (select 1 from public.rota_groups o where o.department_id = kit) then
    for g in select * from (values
        (10, 'Chefs', array['Head chef', 'Sous chef']),
        (20, 'Hot line', array['Chef de partie', 'Grill chef', 'Pasta chef', 'Fish chef', 'Pizza chef']),
        (30, 'Pastry and breakfast', array['Pastry chef', 'Breakfast chef']),
        (40, 'Prep', array['Commis chef', 'Prep cook'])) v(ord, name, jobs) loop
      insert into public.rota_groups (restaurant_id, department_id, name, sort_order) values (rid, kit, g.name, g.ord) returning id into gid;
      insert into public.rota_group_members (person_id, group_id, restaurant_id)
        select p.id, gid, rid from public.people p where p.restaurant_id = rid and p.department_id = kit and p.end_date is null and p.job_title = any (g.jobs)
        on conflict (person_id) do nothing;
      n := n + 1;
    end loop;
  end if;
  -- notes: only where the kitchen's week has none yet
  if not exists (select 1 from public.rota_notes o where o.restaurant_id = rid and o.department_id = kit and o.day between wk and wk + 6) then
    insert into public.rota_notes (restaurant_id, day, kind, title, detail, department_id, created_by) values
      (rid, wk + 1, 'delivery', case when miya then 'Fish delivery at 8:00' else 'Meat delivery at 8:00' end, 'One person to check temperatures and sign', kit, chef),
      (rid, wk + 3, 'training', case when miya then 'Knife care, 15 minutes before service' else 'Allergens, 15 minutes before service' end, null, kit, chef),
      (rid, wk + 5, 'event', case when miya then 'Table of 14 at 20:00, set menu' else 'Table of 18 at 20:00, set menu' end, 'Prep to start at 14:00', kit, chef);
    n := n + 3;
  end if;
  return n;
end $$;
revoke all on function app.td_kitchen(uuid, date) from public, anon, authenticated;

create or replace function app.test_data_roll() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; today date := (now() at time zone 'Europe/Belgrade')::date; wk0 date; d date; w record; out_ jsonb := '{}'; last_ date; pr jsonb; locked int;
begin
  if not coalesce((select test_data_roll from public.group_settings limit 1), false) then return jsonb_build_object('roll', 'off'); end if;
  if app.td_real_data() then return jsonb_build_object('roll', 'real data found: nothing done'); end if;
  perform set_config('app.recog_quiet', '1', true);
  wk0 := today - (extract(isodow from today)::int - 1);
  for r in select id, code from public.restaurants where app.td_test_restaurant(id) order by code loop
    -- rota: this week and next published, the week after drafted; on Fridays the week after next is published
    perform app.td_week(r.id, wk0, 'published');
    perform app.td_week(r.id, wk0 + 7, 'published');
    perform app.td_week(r.id, wk0 + 14, case when extract(isodow from today) >= 5 then 'published' else 'draft' end);
    -- yesterday (and any day missed, up to two weeks): worked, confirmed, checklists, deliveries, closed
    select max(business_date) into last_ from public.daily_closes where restaurant_id = r.id;
    for d in select g::date from generate_series(greatest(coalesce(last_ + 1, today - 1), today - 14), today - 1, interval '1 day') g loop
      perform app.td_work(r.id, d);
      perform app.td_confirm(r.id, d - 1);
      perform app.td_confirm(r.id, d, d = today - 1 and extract(isodow from d) <> 7 and extract(day from today) <> 1);
      perform app.td_checklists(r.id, d);
      perform app.td_deliveries(r.id, d);
      perform app.td_close(r.id, d);
    end loop;
    perform app.td_confirm(r.id, today - 2);
    -- Mondays: last week is locked (older weeks too, if a Monday was missed)
    locked := 0;
    for w in select x.week_start from public.rota_weeks x where x.restaurant_id = r.id and x.status <> 'locked'
                and x.week_start + 6 < today and x.week_start >= today - 63
                and (extract(isodow from today) = 1 or x.week_start + 13 < today) order by x.week_start loop
      update public.rota_weeks set locked_by = coalesce(locked_by, app.td_role(r.id, 'gm')) where restaurant_id = r.id and week_start = w.week_start;
      if app.lock_week(r.id, w.week_start) then locked := locked + 1; end if;
    end loop;
    -- from the 3rd: last month's payroll closed by group HR
    pr := null;
    if extract(day from today) between 3 and 12 then pr := app.td_close_payroll(r.id, (date_trunc('month', today) - interval '1 month')::date); end if;
    perform app.td_requests(r.id, today);
    -- the chefs' rota: groups once, notes for this week and next
    perform app.td_kitchen(r.id, wk0);
    perform app.td_kitchen(r.id, wk0 + 7);
    out_ := out_ || jsonb_build_object(r.code, jsonb_build_object('closed_to', today - 1, 'weeks_locked', locked, 'payroll', pr));
  end loop;
  perform app.test_data_clock();
  return out_;
end $$;
