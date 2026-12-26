-- 26 Dec 2026, Zsolt: "how can checklist beeing created?" and "process needs to be easy and simple these people are always at work".
-- A chef or a manager makes a checklist of their own, on chosen days; the corporate chef for one kitchen or all. The corporate chef also gives a task to a cook or a head chef.
alter table public.form_templates add column if not exists days smallint[], add column if not exists month_day smallint;
alter table public.form_templates add constraint form_templates_when check ((days is null or (cardinality(days) between 1 and 7 and days <@ '{1,2,3,4,5,6,7}'::smallint[])) and (month_day is null or month_day between 1 and 31) and not (days is not null and month_day is not null));

create or replace function app.list_due(p_days smallint[], p_month_day smallint, d date) returns boolean language sql immutable set search_path to 'public', 'pg_temp' as $$
  select (p_days is null or extract(isodow from d)::smallint = any (p_days))
     and (p_month_day is null or extract(day from d)::int = least(p_month_day, extract(day from (date_trunc('month', d) + interval '1 month - 1 day'))::int)) $$;

-- Own lists: kx_ (kitchen) or fx_ (floor and bar) and ten signs, the same in every restaurant that has the list; the key adds the restaurant.
create or replace function app.check_which(k text) returns text language sql immutable as $$
  select case when k ~ '^(kx|fx)_' then left(k, 13) when k like 'kopen\_%' then 'kitchen_opening' when k like 'kclose\_%' then 'kitchen_closing'
              when k like 'open\_%' then 'opening' else 'closing' end $$;
create or replace function app.check_key(p_which text, rid uuid) returns text language sql immutable as $$
  select case when p_which ~ '^(kx|fx)_[0-9a-f]{10}$' then p_which || '_' || left(replace(rid::text, '-', ''), 16)
         else case p_which when 'opening' then 'open_' when 'closing' then 'close_' when 'kitchen_opening' then 'kopen_'
         when 'kitchen_closing' then 'kclose_' end || replace(rid::text, '-', '') end $$;

create or replace FUNCTION public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text; it jsonb; mn numeric; mx numeric;
begin
  if p_rid is null or not coalesce(case when p_which like 'k%' and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef() else app.can(p_rid, 'hr_records', 2) end, false) then raise exception '%', case when p_which like 'k%' and app.group_chef_id() is not null then 'The corporate chef changes the kitchen checklists' else 'Only a manager or an owner changes the checklist' end using errcode = '42501'; end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    it := jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
    if x ->> 'type' = 'number' then
      mn := nullif(btrim(coalesce(x ->> 'min', '')), '')::numeric; mx := nullif(btrim(coalesce(x ->> 'max', '')), '')::numeric;
      if mn > mx then raise exception 'The lowest value is above the highest for: %', en; end if;
      it := it || jsonb_strip_nulls(jsonb_build_object('type', 'number', 'unit', left(btrim(coalesce(x ->> 'unit', '')), 10), 'min', mn, 'max', mx,
              'optional', case when (x ->> 'optional')::boolean then true end));
    end if;
    if it ->> 'type' = 'yesno' then
      -- an app that does not send the box keeps what the item had
      if x ? 'alert' then
        if coalesce((x ->> 'alert')::boolean, false) then it := it || '{"alert":true}'::jsonb; else it := it || '{"alert":false}'::jsonb; end if;
      else
        it := it || jsonb_build_object('alert', coalesce((select (o ->> 'alert')::boolean from public.form_templates t, jsonb_array_elements(t.fields) o
                  where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and o ->> 'id' = iid), app.safety_item(iid)));
      end if;
    end if;
    if p_which = 'kitchen_opening' and iid = 'k05' and it ->> 'type' = 'number' then it := it || '{"optional": true}'::jsonb; end if;
    out_ := out_ || it;
  end loop;
  if p_which = 'kitchen_opening' and not exists (select 1 from jsonb_array_elements(out_) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') then
    raise exception 'The delivery temperature line stays: the delivery log needs it. You can change its wording and limits';
  end if;
  perform app.checklist_diff(p_rid, p_which, out_);
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $function$;

create or replace FUNCTION public.kitchens_compare()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
          join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= greatest(t.since, r.opened) and app.list_due(t.days, t.month_day, g::date)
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

create or replace FUNCTION public.group_chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date := app.business_day(); r record; res jsonb := '[]'::jsonb; share numeric; prev numeric; deps uuid[]; w0 date := d - (extract(isodow from d)::int - 1); warn jsonb; kdep uuid; own uuid;
begin
  -- a head chef and a sous chef get the same page for their own kitchen only
  if not app.is_group_chef() then
    if app.plans_kitchen() then select l.rid into own from app.lead_dept() l; end if;
    if own is null then raise exception 'Only the chefs open this' using errcode = '42501'; end if;
  end if;
  for r in select x.id, x.name from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d and (own is null or x.id = own) order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and (y.name ~* app.dept_re('kitchen') or y.name ~* app.dept_re('stewarding')));
    perform set_config('app.chef_day', 'on', true);
    share := app.kitchen_share(r.id, deps, d - 7, d - 1);
    -- the seven days before that, for the arrow beside the number
    prev := app.kitchen_share(r.id, deps, d - 14, d - 8);
    perform set_config('app.chef_day', 'off', true);
    -- the same labour warnings the kitchen rota shows, from today on
    if own is null then perform set_config('app.kitchen_rid', r.id::text, true); end if;
    select l.dep into kdep from app.lead_dept() l;
    warn := case when kdep is null then '[]'::jsonb else app.lead_warnings(r.id, kdep, w0) end;
    perform set_config('app.kitchen_rid', '', true);
    res := res || jsonb_build_object('id', r.id, 'name', r.name, 'share', share, 'share_prev', prev, 'plans', kdep is not null,
      'warn', (select count(*) from jsonb_array_elements(warn) x where x ->> 'work_date' is null or (x ->> 'work_date')::date >= d),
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
                   join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= t.since and app.list_due(t.days, t.month_day, g::date)
                   left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = g::date::text
                  where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = g::date and c.closed_all_day)),
      'reading', (select jsonb_build_object('of', count(*), 'done', count(*) filter (where app.sop_state(s.id, u.person_id) = 'read'))
                    from public.sops s cross join lateral app.sop_audience(s) u where s.status = 'published' and s.dept in ('kitchen', 'stewarding') and u.restaurant_id = r.id));
  end loop;
  return jsonb_build_object('day', d, 'kitchens', res, 'group_chef_id', case when own is not null then app.group_chef_id() end,
    'drafts', (select count(*) from public.sop_drafts x join public.sops s on s.id = x.sop_id where s.dept in ('kitchen', 'stewarding') and s.status <> 'archived' and own is null));
end $function$;

create or replace FUNCTION app.chef_watch()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record; m record; n int := 0; d date := app.business_day();
begin
  for p in select id from public.people where group_chef and not is_system and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) loop
    for m in
      select 'warm:' || o.id as ref, 'Still out of range' as te, format('%s: %s. Not solved for 2 hours.', r.name, o.title) as be,
             'I dalje van granica' as ts, format('%s: %s. Nije rešeno 2 sata.', r.name, coalesce(o.title_sr, o.title)) as bs, '#/kitchens' as url
        from public.ops_issues o join public.restaurants r on r.id = o.restaurant_id
       where o.status = 'open' and o.done_by is null and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'
         and o.created_at between now() - interval '3 days' and now() - interval '2 hours'
      union all
      select 'missed:' || r.id || ':' || (d - 1), 'Kitchen checklist not finished',
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_en(d - 1)), string_agg(case app.check_which(t.key) when 'kitchen_opening' then 'opening list' when 'kitchen_closing' then 'closing list' else t.title end, ', ' order by t.key desc)),
             'Lista kuhinje nije završena',
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_sr0(d - 1)), string_agg(case app.check_which(t.key) when 'kitchen_opening' then 'lista za otvaranje' when 'kitchen_closing' then 'lista za zatvaranje' else coalesce(t.title_sr, t.title) end, ', ' order by t.key desc)),
             '#/checkhistory?r=' || r.id
        from public.restaurants r join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and d - 1 >= t.since and app.list_due(t.days, t.month_day, d - 1)
        left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = (d - 1)::text
       where r.active and r.kind = 'restaurant' and coalesce(r.opening_date, d) <= d - 1 and e.status is distinct from 'done'
         and (now() at time zone 'Europe/Belgrade')::time >= '09:00'
         and not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = d - 1 and c.closed_all_day)
       group by r.id, r.name
      union all
      select 'audit:' || e.id, 'Kitchen audit failed', format('%s: %s, %s%%%s.', r.name, t.title, round(e.score), case when e.crit_fail then ', critical point failed' else '' end),
             'Kontrola kuhinje nije prošla', format('%s: %s, %s%%%s.', r.name, coalesce(t.title_sr, t.title), round(e.score), case when e.crit_fail then ', pala je kritična stavka' else '' end), '#/form?id=' || e.id
        from public.form_entries e join public.form_templates t on t.id = e.template_id join public.restaurants r on r.id = e.restaurant_id
       where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and app.chef_audit(t.key) and (e.crit_fail or (e.score < 80 and not e.is_short))
         and e.filled_at > now() - interval '3 days' and e.started_by is distinct from p.id
      union all
      select 'fix:' || f.id, 'A kitchen fix is late', format('%s: %s. Due %s', r.name, f.label, to_char(f.due_at at time zone 'Europe/Belgrade', 'DD.MM.')),
             'Mera u kuhinji kasni', format('%s: %s. Rok %s', r.name, coalesce(f.label_sr, f.label), to_char(f.due_at at time zone 'Europe/Belgrade', 'DD.MM.')), '#/audits?r=' || r.id
        from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id
       where f.status = 'open' and f.due_at < now() and f.due_at > now() - interval '7 days' and app.chef_audit_entry(f.entry_id)
    loop
      if exists (select 1 from public.notifications x where x.person_id = p.id and x.kind = 'chef_watch' and x.ref = m.ref) then continue; end if;
      perform app.notify(p.id, 'chef_watch', m.ref, m.te, left(m.be, 600), m.ts, left(m.bs, 600), m.url);
      n := n + 1;
    end loop;
  end loop;
  return n;
end $function$;

create or replace FUNCTION app.kitchen_safety(rid uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'read', (select count(*) from public.form_templates t join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text,
                    jsonb_array_elements(e.fields) x
              where t.restaurant_id = rid and t.kind = 'checklist' and t.key like 'k%' and x ->> 'type' = 'number' and x ->> 'id' <> 'k05' and coalesce(e.answers ->> (x ->> 'id'), '') <> ''),
    'lists', (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'status', e.status, 'title', t.title, 'title_sr', t.title_sr) order by t.key desc), '[]'::jsonb)
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text
               where t.restaurant_id = rid and t.kind = 'checklist' and t.active and t.key like 'k%' and app.list_due(t.days, t.month_day, app.list_day(app.check_which(t.key)))),
    'out', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'label', o.check_item ->> 'label', 'label_sr', o.check_item ->> 'label_sr', 'title', o.title, 'title_sr', o.title_sr, 'since', o.created_at, 'fixed', o.done_by is not null) order by o.created_at), '[]'::jsonb)
              from public.ops_issues o where o.restaurant_id = rid and o.status = 'open' and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'))
$function$;

create or replace FUNCTION public.kitchen_lists(p_rid uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'items', t.fields, 'can_edit', true, 'title', t.title, 'title_sr', t.title_sr,
      'days', t.days, 'month_day', t.month_day, 'places', case when t.key like 'kx\_%' then (select jsonb_agg(o.restaurant_id) from public.form_templates o where o.kind = 'checklist' and o.active and app.check_which(o.key) = app.check_which(t.key)) end)
      order by t.key like 'kx\_%', case when t.key like 'kx\_%' then t.title end, t.key desc), '[]'::jsonb)
    from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active and t.key like 'k%');
end $function$;

create or replace FUNCTION public.today_checklists()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
      'which', app.check_which(t.key),
      'title', t.title, 'title_sr', t.title_sr, 'days', t.days, 'month_day', t.month_day, 'fields', coalesce(e.fields, t.fields), 'items', t.fields, 'answers', coalesce(e.answers, '{}'::jsonb),
      'done', coalesce(e.status = 'done', false), 'by', p.full_name, 'at', e.filled_at,
      'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'original', case when e.corrected_at is not null then e.original_answers end,
      'can_edit', app.can(r.id, 'hr_records', 2) and (t.key not like 'k%' or app.group_chef_id() is null or app.ac_group()),
      'before_opening', coalesce(r.opening_date > app.business_day(), false))
      order by r.name, array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key)), t.title), '[]'::jsonb)
  from public.restaurants r
  join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active
  left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text
  left join public.people p on p.id = e.filled_by
  left join public.people c on c.id = e.corrected_by
  where auth.uid() is not null and app.list_due(t.days, t.month_day, app.list_day(app.check_which(t.key))) and app.me() is not null and r.active and not app.is_head_office(r.id) and (coalesce(r.opening_date, app.business_day()) <= app.business_day() or t.key like 'k%')
    and (app.manages(r.id) or app.on_shift(r.id))
$function$;

create or replace FUNCTION public.checklist_history(p_rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; bd date := app.business_day(); days jsonb; lists jsonb;
begin
  if p_rid is null or not (app.can_inspect(p_rid) or app.lead_kitchen(p_rid) or app.is_group_chef()) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'since', greatest(t.since, (select o.opening_date from public.restaurants o where o.id = p_rid)), 'fields', t.fields, 'title', t.title, 'title_sr', t.title_sr, 'days', t.days, 'month_day', t.month_day, 'active', t.active)
           order by array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key)), t.title), '[]'::jsonb) into lists
    from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist'
     -- a list that was stopped stays in the months it was filled in
     and (t.active or exists (select 1 from public.form_entries e where e.template_id = t.id and e.restaurant_id = p_rid and e.stage between m0::text and m1::text))
     and (app.can_inspect(p_rid) or t.key like 'k%');
  select coalesce(jsonb_agg(jsonb_build_object('day', d::date,
           'closed', exists (select 1 from public.daily_closes c where c.restaurant_id = p_rid and c.business_date = d::date and c.closed_all_day),
           'lists', coalesce((select jsonb_object_agg(app.check_which(t.key), jsonb_build_object('done', e.status = 'done', 'by', p.full_name, 'at', e.filled_at,
                       'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'fields', e.fields, 'answers', e.answers,
                       'original', case when e.corrected_at is not null then e.original_answers end))
                     from public.form_entries e join public.form_templates t on t.id = e.template_id
                     left join public.people p on p.id = coalesce(e.filled_by, e.started_by) left join public.people c on c.id = e.corrected_by
                    where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%')), '{}'::jsonb))
         order by d desc), '[]'::jsonb) into days
    from generate_series(m0, least(m1, bd), interval '1 day') d
   where d::date >= greatest((select o.opening_date from public.restaurants o where o.id = p_rid), coalesce((select min(t.since) from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active), m0))
      or exists (select 1 from public.form_entries e join public.form_templates t on t.id = e.template_id
                  where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%'))
      or exists (select 1 from public.deliveries x where x.restaurant_id = p_rid and x.business_date = d::date);
  return jsonb_build_object('restaurant', (select name from public.restaurants where id = p_rid), 'today', bd, 'lists', lists, 'days', days,
    'changes', (select coalesce(jsonb_agg(jsonb_build_object('which', c.which, 'label', c.label, 'label_sr', c.label_sr, 'old', c.old_text, 'new', c.new_text, 'by', c.changed_by_name, 'at', c.changed_at) order by c.changed_at), '[]'::jsonb)
                  from public.checklist_changes c where c.restaurant_id = p_rid and app.can_inspect(p_rid)
                   and (c.changed_at at time zone 'Europe/Belgrade')::date between m0 and m1));
end $function$;

create or replace FUNCTION app.key_info(k text)
 RETURNS TABLE(src text, rid uuid, dept text, not_ids uuid[], who uuid, is_open boolean, title text, title_sr text, url text, staff_ok boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  a text[] := string_to_array(k, ':');
  t date := app.task_today();
  id1 uuid := app.try_uuid(a[2]);
  d date; i record; n text;
begin
  src := a[1]; not_ids := '{}'; staff_ok := false;
  if id1 is null then return; end if;
  if src in ('close', 'hours', 'slip', 'rota') then
    rid := id1; d := app.try_date(a[3]);
    if d is null then return; end if;
  end if;
  if src = 'close' then
    is_open := not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d);
    title := 'Close the day ' || to_char(d, 'DD.MM.'); title_sr := 'Zatvori dan ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d;
  elsif src = 'hours' then
    is_open := exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t);
    select coalesce(array_agg(distinct x), '{}') into not_ids from public.hours h, unnest(array[h.edited_by] || h.editors) x
      where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and x is not null;
    if is_open and not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6
        and h.work_date < t and ((app.person_rank(h.person_id) < app.role_rank('gm') and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm')))
             or (app.person_rank(h.person_id) <= app.role_rank('gm') and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) > app.role_rank('gm'))
                 and app.peer_left(rid, h.editors || h.person_id)))) then
      dept := 'group';
      select not_ids || coalesce(array_agg(distinct h.person_id), '{}') into not_ids from public.hours h
       where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6;
    end if;
    -- only one person's hours wait: not a task for that person
    select not_ids || coalesce(case when count(distinct h.person_id) = 1 then array_agg(distinct h.person_id) end, '{}') into not_ids from public.hours h
     where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t;
    title := 'Confirm hours, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Potvrdi sate, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/weekhours?r=' || rid || '&w=' || d;
  elsif src = 'slip' then
    select c.slip_checked_at is null, array_remove(array[c.closed_by, c.witness_id], null) into is_open, not_ids
      from public.daily_closes c where c.restaurant_id = rid and c.business_date = d;
    is_open := coalesce(is_open, false); not_ids := coalesce(not_ids, '{}');
    title := 'Check the card slip ' || to_char(d, 'DD.MM.'); title_sr := 'Proveri slip sa terminala ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d || '&at=takings';
  elsif src = 'rota' then
    is_open := not exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d and w.status <> 'draft');
    title := 'Publish the rota, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Objavi raspored, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/rota?r=' || rid || '&w=' || d;
  elsif src = 'cover' then
    rid := id1; staff_ok := false;
    is_open := exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.work_date >= t);
    title := 'Shifts to cover'; title_sr := 'Smene koje treba pokriti'; url := '#/rota?r=' || rid || '&cover=1';
  elsif src = 'check' then
    rid := id1; d := app.try_date(a[4]); staff_ok := true;
    if a[3] is null or not (a[3] in ('opening', 'closing', 'kitchen_opening', 'kitchen_closing') or a[3] ~ '^(kx|fx)_[0-9a-f]{10}$') or d is null then rid := null; return; end if;
    dept := case when a[3] like 'k%' then 'kitchen' else 'floor' end;
    is_open := d = t and not exists (select 1 from public.form_entries e join public.form_templates f on f.id = e.template_id
      where e.restaurant_id = rid and f.kind = 'checklist' and app.check_which(f.key) = a[3] and e.stage = d::text and e.status = 'done');
    title := case a[3] when 'opening' then 'Opening checklist' when 'closing' then 'Closing checklist' when 'kitchen_opening' then 'Kitchen opening checklist' else 'Kitchen closing checklist' end;
    title_sr := case a[3] when 'opening' then 'Lista za otvaranje' when 'closing' then 'Lista za zatvaranje' when 'kitchen_opening' then 'Kuhinja: lista za otvaranje' else 'Kuhinja: lista za zatvaranje' end;
    if a[3] ~ '^(kx|fx)_' then
      select f.title, coalesce(f.title_sr, f.title) into title, title_sr from public.form_templates f where f.kind = 'checklist' and f.active and f.key = app.check_key(a[3], key_info.rid);
      if title is null then rid := null; return; end if;
    end if;
    url := '#/checklists?r=' || rid || '&k=' || a[3];
  elsif src = 'issue' then
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts, o.done_by into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    -- round 84: the lead can read and close a checklist reading only; what a person wrote is for a manager
    dept := case when i.check_item is not null and (i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true') then 'kitchen' else 'floor' end;
    -- fixed and waiting for a second check: another manager looks, not the person who did it
    if i.done_by is not null then not_ids := array[i.done_by]; dept := null; staff_ok := false; end if;
    title := case when i.kind = 'maintenance' then left('Repair: ' || i.tt, 160) else 'Incident' end;
    title_sr := case when i.kind = 'maintenance' then left('Kvar: ' || coalesce(i.ts, i.tt), 160) else 'Incident' end;
    url := '#/issues?r=' || rid;
  elsif src = 'fix' then
    select f.restaurant_id as r, f.status, f.person_id as p, f.work_date into i from public.hour_fix_requests f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; not_ids := array[i.p];
    select full_name into n from public.people where id = i.p;
    title := 'Hours to fix: ' || n; title_sr := 'Ispravka sati: ' || n; url := '#/end?r=' || rid || '&d=' || i.work_date || '&at=hours';
  elsif src = 'request' then
    select q.restaurant_id as r, q.status, q.person_id as p, q.swap_person_id as s into i from public.requests q where q.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'pending'; not_ids := array_remove(array[i.p, i.s], null);
    -- a manager's own request is for an owner, not for a manager below them (round 57)
    if app.person_rank(i.p) >= app.role_rank('gm') then dept := 'group'; end if;
    select full_name into n from public.people where id = i.p;
    title := 'Day-off or leave request: ' || n; title_sr := 'Zahtev za slobodan dan ili odsustvo: ' || n; url := '#/tasks?f=requests';
  elsif src in ('form', 'audit') then
    select e.restaurant_id as r, e.status, e.person_id as p, e.stage, e.started_by into i from public.form_entries e where e.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; url := '#/form?id=' || id1;
    if src = 'audit' then who := i.started_by; title := 'Finish the audit'; title_sr := 'Završi kontrolu';
    else
      if i.stage = 'probation' then src := 'probation'; end if;
      not_ids := array_remove(array[i.p], null);
      select full_name into n from public.people where id = i.p;
      title := 'Staff form: ' || coalesce(n, ''); title_sr := 'Formular za zaposlenog: ' || coalesce(n, '');
    end if;
  elsif src = 'auditfix' then
    select f.restaurant_id as r, f.status, f.assignee, f.fixed_by into i from public.audit_fixes f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status not in ('done', 'cancelled'); url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; dept := case when app.chef_audit(a[3]) then 'kitchen' end; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
  elsif src in ('alert', 'leavework') then
    select p.restaurant_id, p.full_name into rid, n from public.people p where p.id = id1;
    if rid is null then return; end if;
    not_ids := array[id1]; url := '#/person?id=' || id1;
    title := case when src = 'alert' then 'Papers to check: ' else 'Worked during leave: ' end || n;
    title_sr := case when src = 'alert' then 'Proveri papire: ' else 'Rad tokom odsustva: ' end || n;
  elsif src = 'late' then
    rid := id1; d := app.try_date(a[3]); staff_ok := true;
    if d is null or app.try_uuid(a[4]) is null then rid := null; return; end if;
    not_ids := array[app.try_uuid(a[4])];
    is_open := d = t and not exists (select 1 from public.clock_entries c where c.person_id = app.try_uuid(a[4]) and c.restaurant_id = rid and c.work_date = d
        and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity')))
      and not exists (select 1 from public.hours h where h.person_id = app.try_uuid(a[4]) and h.restaurant_id = rid and h.work_date = d and h.no_show
        and h.start_at >= coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity'));
    select full_name into n from public.people where id = app.try_uuid(a[4]);
    title := 'Not clocked in: ' || coalesce(n, ''); title_sr := 'Nije prijavljen dolazak: ' || coalesce(n, ''); url := '#/';
  else
    return;
  end if;
  if rid is null or not exists (select 1 from public.restaurants r where r.id = rid) then rid := null; return; end if;
  return next;
end $function$;

create or replace FUNCTION app.td_checklists(rid uuid, d date, which text[] DEFAULT '{opening,kitchen_opening,closing,kitchen_closing}'::text[])
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t record; ans jsonb; f jsonb; who uuid; at_ timestamptz; n int := 0; w text;
begin
  for t in select * from public.form_templates x where x.restaurant_id = rid and x.kind = 'checklist' and x.active loop
    continue when not app.list_due(t.days, t.month_day, d) or d < t.since;
    w := app.check_which(t.key);
    -- a list of the kitchen's or the restaurant's own is filled in by the evening
    if w like 'kx\_%' then w := 'kitchen_closing'; elsif w like 'fx\_%' then w := 'closing'; end if;
    continue when not (w = any (which))
               or exists (select 1 from public.form_entries e where e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = d::text);
    ans := '{}';
    for f in select * from jsonb_array_elements(t.fields) loop
      continue when coalesce((f ->> 'retired')::boolean, false);
      if f ->> 'type' = 'number' then
        continue when coalesce((f ->> 'optional')::boolean, false) and app.td_n(rid::text || d || (f ->> 'id')) < 500;
        ans := ans || jsonb_build_object(f ->> 'id', round(coalesce((f ->> 'min')::numeric, 0)
                 + (coalesce((f ->> 'max')::numeric, 10) - coalesce((f ->> 'min')::numeric, 0)) * (0.35 + (app.td_n(rid::text || d || (f ->> 'id')) % 30) / 100.0), 1)::text);
      elsif not coalesce((f ->> 'optional')::boolean, false) then
        ans := ans || jsonb_build_object(f ->> 'id', 'yes');
      end if;
    end loop;
    who := case when w = 'closing' then app.td_on_duty(rid, d, true)
                else (select s.person_id from public.shifts s join public.people p on p.id = s.person_id left join public.departments dp on dp.id = p.department_id
                       where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
                         and (dp.name = 'Kitchen') = (w like 'kitchen%')
                         and not (w like 'kitchen%' and app.person_rank(p.id) = 0 and not p.shift_lead and p.lead_department is null and p.job_title not like 'Sous%')
                       order by case when w like '%closing' then s.end_at end desc nulls last, s.start_at, app.person_rank(p.id) desc, p.id limit 1) end;
    who := coalesce(who, app.td_on_duty(rid, d, w like '%closing'), app.td_role(rid, 'gm'));
    at_ := ((case when w like '%closing' then d + 1 + time '00:20' else d + time '09:15' end) + make_interval(mins => app.td_n(t.id::text || d) % 40)) at time zone 'Europe/Belgrade';
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, status, answers, original_answers,
                                     started_by, filled_by, filled_at, created_at)
    values (t.id, t.version, t.fields, rid, d::text, d, 'checklist', 'done', ans, ans, who, who, least(now(), at_), least(now(), at_ - interval '25 minutes'));
    n := n + 1;
  end loop;
  return n;
end $function$;

create or replace FUNCTION app.may_task(rid uuid, to_ uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(app.task_level(to_, rid) is not null and case
    -- owners and group HR: anyone at that restaurant (Zsolt, 25 Dec 2026)
    when app.task_level(app.me(), rid) = 5 then app.task_level(to_, rid) <= 3 and (app.owns(rid) or app.is_group_hr())
    when app.task_level(app.me(), rid) in (2, 3) then app.task_level(to_, rid) <= app.task_level(app.me(), rid)
    when app.task_level(app.me(), rid) = 1 then to_ = app.me() or exists (select 1 from public.people a, public.people b
      where a.id = app.me() and b.id = to_ and b.restaurant_id = rid and b.department_id = any (app.lead_deps()) and app.task_level(to_, rid) = 0)
    -- the corporate chef: the kitchen of every restaurant
    when app.is_group_chef() then exists (select 1 from public.people b left join public.departments d on d.id = b.department_id
      where b.id = to_ and b.restaurant_id = rid and (b.head_chef or b.sous_chef or d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding')))
    else false end, false)
$function$;

create or replace FUNCTION public.task_people(p_task text DEFAULT NULL::text, p_rid uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := p_rid; so boolean := true; t public.tasks; i record; d date := app.task_today(); me_ uuid := app.me(); creating boolean := p_task is null;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if not creating then
    select * into t from public.tasks x where x.id = app.try_uuid(p_task) or x.source_key = p_task;
    if t.id is not null then rid := t.restaurant_id; end if;
    if coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end) is not null then
      select * into i from app.key_info(coalesce(t.source_key, p_task));
      rid := coalesce(rid, i.rid); so := i.staff_ok;
    end if;
  end if;
  if rid is null or (app.task_level(me_, rid) is null and not app.is_group_chef()) then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'photo', p.photo_path,
            'role', case app.task_level(p.id, rid) when 3 then 'Manager' when 2 then 'Acting manager' when 1 then 'Department lead' else coalesce(p.job_title, 'Staff') end, 'chef', p.head_chef,
            'on_shift', exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
            'up', case when creating then false else g.up end, 'off', app.away(p.id, d))
          order by app.task_level(p.id, rid) desc, p.full_name), '[]'::jsonb)
    from public.people p
    cross join lateral app.task_may_give(rid, p.id, coalesce(so, true)) g
    where (p.restaurant_id = rid or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = rid and app.role_live(ra)))
      and not p.is_system and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d)
      and case when creating then app.may_task(rid, p.id) else g.ok
            and not p.id = any (app.key_not_ids(coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end))) end);
end $function$;

create or replace FUNCTION public.tasks_i_gave()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status = 'done', t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and t.created_by = app.me() and t.kind = 'manual' and t.owner_id <> app.me()
     and (t.status in ('open', 'stuck') and app.task_holder(t) is distinct from app.me()
       or t.status = 'waiting_check' and t.check_by is distinct from app.me() and app.task_checker(t) is distinct from app.me()
       or t.status = 'done' and t.done_at > now() - interval '7 days')
     and (app.task_level(app.me(), t.restaurant_id) is not null or app.is_group_chef())
$function$;

-- One call makes a list in one kitchen or more, changes its name and days in one place, copies it to other kitchens or stops it in one place.
-- Every kitchen keeps its own copy (Zsolt: "kitchens are different in each restaurant ... some need more some less"). Questions are changed in the usual editor.
create or replace function public.save_own_list(p jsonb) returns text language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w text := p ->> 'which'; isnew boolean := p ->> 'which' is null; kit boolean; ti text := btrim(coalesce(p ->> 'title', '')); ts text := nullif(btrim(coalesce(p ->> 'title_sr', '')), '');
  dd smallint[]; md smallint := nullif(p ->> 'month_day', '')::smallint; rids uuid[]; r uuid; src uuid := app.try_uuid(p ->> 'from'); o public.form_templates; rn text;
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  kit := case when isnew then coalesce((p ->> 'kitchen')::boolean, false) else w like 'kx\_%' end;
  if not isnew and w !~ '^(kx|fx)_[0-9a-f]{10}$' then raise exception 'This checklist is no longer used' using errcode = '22023'; end if;
  select array_agg(distinct x::uuid) into rids from jsonb_array_elements_text(case when jsonb_typeof(p -> 'places') = 'array' then p -> 'places' else '[]' end) x;
  if rids is null then raise exception 'Choose where the list is used' using errcode = '22023'; end if;
  if kit and not (app.is_group_chef() or app.ac_group()) then raise exception 'The corporate chef changes the kitchen checklists' using errcode = '42501'; end if;
  if exists (select 1 from unnest(rids || src) x where x is not null and (not exists (select 1 from public.restaurants y where y.id = x and y.active and y.kind = 'restaurant')
       or not kit and not coalesce(app.can(x, 'hr_records', 2), false))) then raise exception 'Only a manager or an owner changes the checklist' using errcode = '42501'; end if;
  if not isnew then
    select * into o from public.form_templates where kind = 'checklist' and active and key = app.check_key(w, coalesce(src, rids[1]));
    if o.id is null then raise exception 'This checklist is no longer used' using errcode = '22023'; end if;
  end if;
  if not isnew and src is null then
    if cardinality(rids) > 1 then raise exception 'Choose one restaurant' using errcode = '22023'; end if;
    if coalesce((p ->> 'stop')::boolean, false) then update public.form_templates set active = false, updated_at = now() where id = o.id; return w; end if;
  end if;
  if src is not null then ti := o.title; ts := o.title_sr; dd := o.days; md := o.month_day;
  else
    if length(ti) not between 2 and 80 or length(ts) > 80 then raise exception 'Give the checklist a name' using errcode = '22023'; end if;
    select array_agg(distinct x::smallint order by x::smallint) into dd from jsonb_array_elements_text(case when jsonb_typeof(p -> 'days') = 'array' then p -> 'days' else '[]' end) x;
    if md is not null or cardinality(dd) = 7 then dd := null; end if;
  end if;
  if not isnew and src is null then
    -- other days count from today; the days before stay as they were filled in
    update public.form_templates set title = ti, title_sr = coalesce(ts, ti), days = dd, month_day = md, updated_at = now(),
      since = case when days is not distinct from dd and month_day is not distinct from md then since else app.business_day() end where id = o.id;
    return w;
  end if;
  if isnew then
    if jsonb_typeof(p -> 'items') is distinct from 'array' or jsonb_array_length(p -> 'items') not between 1 and 30 then raise exception 'A checklist has 1 to 30 items' using errcode = '22023'; end if;
    w := case when kit then 'kx_' else 'fx_' end || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  end if;
  foreach r in array rids loop
    continue when r is not distinct from src;
    if (select count(*) from public.form_templates t where t.kind = 'checklist' and t.active and t.restaurant_id = r and t.key ~ '^(kx|fx)_') >= 20 then
      raise exception 'There are already 20 lists here. Stop one first' using errcode = '22023'; end if;
    if kit and not exists (select 1 from public.form_templates t where t.key = app.check_key(w, r) and t.active) then
      select name into rn from public.restaurants where id = r;
      perform app.notify(x, 'own_list', w || ':' || r, 'New kitchen checklist', left(rn || ': ' || ti, 300), 'Nova lista za kuhinju', left(rn || ': ' || coalesce(ts, ti), 300), '#/checklists?r=' || r || '&k=' || w) from unnest(app.plans_who(r)) x;
    end if;
    insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields, days, month_day)
    values (app.check_key(w, r), 'checklist', ti, coalesce(ts, ti), r, coalesce(o.fields, '[{"id":"new","type":"yesno","label":"New","label_sr":"Novo"}]'), dd, md)
    on conflict (key) do update set title = excluded.title, title_sr = excluded.title_sr, days = excluded.days, month_day = excluded.month_day, active = true, updated_at = now(),
      since = case when form_templates.active and form_templates.days is not distinct from excluded.days and form_templates.month_day is not distinct from excluded.month_day then form_templates.since else app.business_day() end;
    perform public.set_checklist_items(r, w, case when isnew then p -> 'items' else o.fields end);
  end loop;
  return w;
end $$;
-- who hears about a new kitchen list: the head chef and the sous chefs
create or replace function app.plans_who(rid uuid) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select array_agg(p.id) from public.people p where p.restaurant_id = rid and (p.head_chef or p.sous_chef) and not p.is_system and (p.end_date is null or p.end_date >= app.business_day()) $$;
revoke all on function public.save_own_list(jsonb), app.plans_who(uuid), app.list_due(smallint[], smallint, date) from public, anon;
grant execute on function public.save_own_list(jsonb) to authenticated, service_role;
grant execute on function app.list_due(smallint[], smallint, date) to authenticated, service_role;
revoke all on function app.plans_who(uuid) from authenticated;
notify pgrst, 'reload schema';
