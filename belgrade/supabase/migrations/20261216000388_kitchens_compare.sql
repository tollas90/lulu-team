-- The corporate chef compares the kitchens: the last four weeks against the four before, and the eight weeks one by one.
-- Percentages and counts only: no pay and no sales amounts.
create or replace function public.kitchens_compare() returns jsonb
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare d date := app.business_day(); r record; deps uuid[]; res jsonb := '[]'; one jsonb;
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  perform set_config('app.chef_day', 'on', true);
  for r in select x.id, x.name, coalesce(x.opening_date, date '2000-01-01') as opened from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and app.kitchen_dep(y.id));
    with w as (select k, d - 7 * k as a, d - 7 * k + 6 as b from generate_series(1, 8) k),
    -- labour and guests of the closed days only, so cost, hours, sales and guests are of the same days
    dc as (select w.k, c.business_date as day, c.sales_ex_vat as sales, c.covers from w join public.daily_closes c on c.restaurant_id = r.id and c.business_date between w.a and w.b and not c.closed_all_day),
    runs as (select k, min(day) as a, max(day) as b from (select k, day, day - (row_number() over (partition by k order by day))::int as g from dc) z group by k, g),
    lab as (select u.k, sum(l.labour_cost) as cost, sum(l.hours + l.unconfirmed_hours) as hours from runs u cross join lateral public.labour_by_department(u.a, u.b, array[r.id]) l where l.department_id = any (deps) group by u.k),
    m as (select w.k, w.a, (w.k > 4) as before,
        (select sum(dc.sales) from dc where dc.k = w.k) as sales, (select sum(dc.covers) from dc where dc.k = w.k) as covers, lab.cost, lab.hours,
        au.s as aud, au.n as aud_n, au.c as crit, fx.n as fix_n, fx.ok as fix_ok, ck.n as chk_n, ck.ok as chk_ok, tp.n as temps, ro.s as rota, ro.n as rota_n
      from w left join lab on lab.k = w.k
      cross join lateral (select sum(e.score) as s, count(e.score) as n, count(*) filter (where e.crit_fail) as c from public.form_entries e join public.form_templates t on t.id = e.template_id
          where e.restaurant_id = r.id and t.kind = 'audit' and app.chef_audit(t.key) and e.status = 'done' and e.voided_at is null and not e.is_short and (e.filled_at at time zone 'Europe/Belgrade')::date between w.a and w.b) au
      cross join lateral (select count(*) as n, count(*) filter (where f.fixed_at <= coalesce(f.first_due, f.due_at)) as ok from public.audit_fixes f
          where f.restaurant_id = r.id and (coalesce(f.first_due, f.due_at) at time zone 'Europe/Belgrade')::date between w.a and w.b and app.chef_audit_entry(f.entry_id)) fx
      cross join lateral (select count(*) as n, count(*) filter (where e.status = 'done') as ok from generate_series(w.a, w.b, interval '1 day') g
          join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= greatest(t.since, r.opened)
          left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = g::date::text
         where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = g::date and c.closed_all_day)) ck
      cross join lateral (select count(*) as n from public.ops_issues o where o.restaurant_id = r.id and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'
          and (o.created_at at time zone 'Europe/Belgrade')::date between w.a and w.b) tp
      cross join lateral (select sum(y.week_start - (least(y.published_at, y.kitchen_published_at) at time zone 'Europe/Belgrade')::date) as s, count(*) as n from public.rota_weeks y
          where y.restaurant_id = r.id and y.week_start between w.a and w.b and (y.published_at is not null or y.kitchen_published_at is not null)) ro),
    g as (select k, before, jsonb_build_object('share', round(100 * sum(cost) / nullif(sum(sales), 0), 1), 'flow', round(sum(covers) / nullif(sum(hours), 0), 2), 'audit', round(sum(aud) / nullif(sum(aud_n), 0), 1), 'audits', sum(aud_n), 'crit', sum(crit),
          'fixes', round(100.0 * sum(fix_ok) / nullif(sum(fix_n), 0)), 'fixes_n', sum(fix_n), 'checks', round(100.0 * sum(chk_ok) / nullif(sum(chk_n), 0)), 'temps', case when sum(chk_n) > 0 then sum(temps) end, 'rota', round(sum(rota)::numeric / nullif(sum(rota_n), 0), 1), 'from', min(a)) as v
        from m group by grouping sets ((k), (before)))
    select jsonb_build_object('now', (select v from g where before = false and k is null), 'before', (select v from g where before and k is null), 'weeks', (select jsonb_agg(v order by k desc) from g where k is not null)) into one;
    res := res || (one || jsonb_build_object('id', r.id, 'name', r.name,
      'head_chef_id', (select p.id from public.people p where p.restaurant_id = r.id and p.head_chef and p.user_id is not null and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'head_chef', (select p.full_name from public.people p where p.restaurant_id = r.id and p.head_chef and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'read', (select round(100.0 * count(*) filter (where app.sop_state(s.id, u.person_id) = 'read') / nullif(count(*), 0)) from public.sops s cross join lateral app.sop_audience(s) u where s.status = 'published' and s.dept in ('kitchen', 'stewarding') and u.restaurant_id = r.id)));
  end loop;
  perform set_config('app.chef_day', 'off', true);
  return jsonb_build_object('day', d, 'kitchens', res,
    -- what the audits of the eight weeks found more than once, in one kitchen or in several
    'again', (select coalesce(jsonb_agg(jsonb_build_object('label', z.label, 'label_sr', z.label_sr, 'n', z.n, 'by', z.by) order by z.places desc, z.n desc, z.label), '[]'::jsonb) from (
        select max(y.label) as label, max(y.label_sr) as label_sr, sum(y.n) as n, count(*) as places, jsonb_object_agg(y.restaurant_id, y.n) as by from (
          select app.audit_base_key(t.key) as base, f.item_id, f.restaurant_id, max(f.label) as label, max(f.label_sr) as label_sr, count(*) as n
            from public.audit_fixes f join public.form_entries e on e.id = f.entry_id join public.form_templates t on t.id = e.template_id join public.restaurants x on x.id = f.restaurant_id and x.active
           where app.chef_audit(t.key) and e.voided_at is null and f.created_at >= (d - 56)::timestamp at time zone 'Europe/Belgrade' group by 1, 2, 3) y
         group by y.base, y.item_id having sum(y.n) > 1 order by count(*) desc, sum(y.n) desc limit 6) z));
end $function$;
revoke all on function public.kitchens_compare() from public, anon;
grant execute on function public.kitchens_compare() to authenticated, service_role;
notify pgrst, 'reload schema';
