-- The corporate chef's Kitchens page: who works on each of the next seven days, guests expected, labour and audit
-- against the time before, next week's rota, rest warnings and shifts to cover, so the page can say what needs them.
create or replace function app.kitchen_rota_out(rid uuid, w0 date) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = w0 and (w.status <> 'draft' or w.kitchen_published_at is not null))
$$;
revoke all on function app.kitchen_rota_out(uuid, date) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION public.group_chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date := app.business_day(); r record; res jsonb := '[]'::jsonb; share numeric; prev numeric; deps uuid[]; w0 date := d - (extract(isodow from d)::int - 1); warn jsonb; nxt jsonb; kdep uuid;
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  for r in select x.id, x.name from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and (y.name ~* app.dept_re('kitchen') or y.name ~* app.dept_re('stewarding')));
    perform set_config('app.chef_day', 'on', true);
    select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
      cross join lateral (select sum(z.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[r.id]) z where z.department_id = any (deps)) l
     where c.restaurant_id = r.id and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
    -- the seven days before that, for the arrow beside the number
    select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into prev from public.daily_closes c
      cross join lateral (select sum(z.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[r.id]) z where z.department_id = any (deps)) l
     where c.restaurant_id = r.id and c.business_date between d - 14 and d - 8 and not c.closed_all_day;
    perform set_config('app.chef_day', 'off', true);
    -- the same labour warnings the kitchen rota shows, from today on
    perform set_config('app.kitchen_rid', r.id::text, true);
    select l.dep into kdep from app.lead_dept() l;
    warn := case when kdep is null then '[]'::jsonb else app.lead_warnings(r.id, kdep, w0) end;
    nxt := case when kdep is null then '[]'::jsonb else app.lead_warnings(r.id, kdep, w0 + 7) end;
    perform set_config('app.kitchen_rid', '', true);
    res := res || jsonb_build_object('id', r.id, 'name', r.name, 'share', share, 'share_prev', prev, 'plans', kdep is not null,
      'warn', (select count(*) from jsonb_array_elements(warn) x where x ->> 'work_date' is null or (x ->> 'work_date')::date >= d), 'warn_next', jsonb_array_length(nxt),
      'week', w0, 'published', app.kitchen_rota_out(r.id, w0), 'published_next', app.kitchen_rota_out(r.id, w0 + 7),
      'next_n', (select count(*) from public.shifts s where s.restaurant_id = r.id and s.kind = 'work' and s.department_id = any (deps) and s.work_date between w0 + 7 and w0 + 13),
      'cover', (select count(*) from public.open_shifts o where o.restaurant_id = r.id and o.filled_at is null and o.department_id = any (deps) and o.end_at > (now() at time zone 'Europe/Belgrade') and o.work_date <= d + 7),
      'days', (select jsonb_agg(jsonb_build_object('day', g::date,
          'guests', coalesce((select o.covers from public.forecast_overrides o where o.restaurant_id = r.id and o.day = g::date),
                      (select round(avg(c.covers)) from public.daily_closes c where c.restaurant_id = r.id and not c.closed_all_day and c.business_date in (g::date - 7, g::date - 14, g::date - 21, g::date - 28))),
          'closed', exists (select 1 from public.daily_closes z where z.restaurant_id = r.id and z.business_date = g::date and z.closed_all_day),
          'team', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', s.job_title, 'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'),
                     'in', g::date = d and exists (select 1 from public.clock_entries c where c.person_id = p.id and c.restaurant_id = r.id and c.work_date = d and c.out_at is null),
                     'late', g::date = d and s.start_at < (now() at time zone 'Europe/Belgrade') - interval '10 minutes' and s.end_at > (now() at time zone 'Europe/Belgrade')
                       and not exists (select 1 from public.clock_entries c where c.person_id = p.id and c.work_date = d and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))
                       and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = d and h.no_show)) order by s.start_at, p.full_name), '[]'::jsonb)
                     from public.shifts s join public.people p on p.id = s.person_id where s.restaurant_id = r.id and s.work_date = g::date and s.kind = 'work' and s.department_id = any (deps))) order by g)
          from generate_series(d, d + 6, interval '1 day') g),
      'safety', app.kitchen_safety(r.id),
      'head_chef_id', (select p.id from public.people p where p.restaurant_id = r.id and p.head_chef and p.user_id is not null and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'head_chef', (select p.full_name from public.people p where p.restaurant_id = r.id and p.head_chef and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'audits', (select coalesce(jsonb_agg(jsonb_build_object('title', a.title, 'title_sr', a.title_sr, 'id', a.id, 'score', a.score, 'prev', (select e2.score from public.form_entries e2 join public.form_templates t2 on t2.id = e2.template_id
            where e2.restaurant_id = r.id and app.audit_base_key(t2.key) = a.base and e2.status = 'done' and e2.voided_at is null and not e2.is_short and e2.filled_at < a.filled_at order by e2.filled_at desc limit 1), 'crit', a.crit_fail, 'low', a.low_coverage, 'at', a.filled_at) order by a.base), '[]'::jsonb)
        from (select distinct on (app.audit_base_key(t.key)) app.audit_base_key(t.key) as base, t.title, t.title_sr, e.id, e.score, e.crit_fail, e.low_coverage, e.filled_at
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.status = 'done' and e.voided_at is null and not e.is_short
               where t.kind = 'audit' and t.active and app.chef_audit(t.key) and (t.restaurant_id is null or t.restaurant_id = r.id)
               order by app.audit_base_key(t.key), e.filled_at desc nulls last) a),
      'fixes', (select jsonb_build_object('open', count(*), 'late', count(*) filter (where f.due_at < now()), 'critical', count(*) filter (where f.severity = 'critical'))
                  from public.audit_fixes f where f.restaurant_id = r.id and f.status in ('open', 'verify') and app.chef_audit_entry(f.entry_id)),
      'checks', (select jsonb_build_object('due', count(*), 'done', count(*) filter (where e.status = 'done'))
                   from generate_series(d - 7, d - 1, interval '1 day') g
                   join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= t.since
                   left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = g::date::text
                  where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = g::date and c.closed_all_day)),
      'reading', (select jsonb_build_object('of', count(*), 'done', count(*) filter (where app.sop_state(s.id, u.person_id) = 'read'))
                    from public.sops s cross join lateral app.sop_audience(s) u where s.status = 'published' and s.dept in ('kitchen', 'stewarding') and u.restaurant_id = r.id));
  end loop;
  return jsonb_build_object('day', d, 'kitchens', res,
    'drafts', (select count(*) from public.sop_drafts x join public.sops s on s.id = x.sop_id where s.dept in ('kitchen', 'stewarding') and s.status <> 'archived'));
end $function$;
notify pgrst, 'reload schema';
