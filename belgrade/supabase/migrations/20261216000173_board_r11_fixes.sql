-- Fresh board round 11 fixes.
-- M  A day missed for more than 7 days can be closed by group HR (with a reason) or an owner; it stays on the to-do lists until closed.
-- M  The budget and labour target of this month or a past month are the owner's; a GM sets future months and owners are told.
-- M  No salary after an ended fixed-term contract with no last day; payroll warnings and month close list these people.
-- M  A department lead sees finished independent audits of their department.
-- M  A reading out of range on a kitchen list is told and shown to the kitchen department lead.
-- L  One alert when a bad reading reopens yesterday's report; the 5-year job also blanks what was done.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000173'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000173 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('public.unclosed_days()') is not null then
    raise exception 'Migration 20261216000173 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. a day missed for more than 7 days -------------------------------------------------------------------------------------
alter table public.daily_closes add column late_reason text check (length(late_reason) <= 300);

create or replace function app.guard_close_date() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  -- the insert half of an upsert on a day already closed is not a new close
  if exists (select 1 from public.daily_closes d where d.restaurant_id = new.restaurant_id and d.business_date = new.business_date) then return new; end if;
  if new.business_date > app.business_day() then
    raise exception 'A day that has not happened yet cannot be closed' using errcode = '23514';
  end if;
  if new.business_date < app.business_day() - 7 then
    if not (app.is_group_hr() or app.is_owner()) then
      raise exception 'That day is more than 7 days ago. Ask group HR or an owner to close it' using errcode = '42501';
    end if;
    if not app.is_owner() and length(btrim(coalesce(new.late_reason, ''))) < 3 then
      raise exception 'Say why this day is closed late' using errcode = '23514';
    end if;
  else
    new.late_reason := null;
  end if;
  return new;
end $$;
revoke all on function app.guard_close_date() from public, anon, authenticated;

create policy late_hr_insert on public.daily_closes for insert to authenticated
  with check (app.is_group_hr() and closed_by = app.me() and business_date < app.business_day() - 7);
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists z_reports_late_add on storage.objects';
    execute $p$create policy z_reports_late_add on storage.objects for insert to authenticated
      with check (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.is_group_hr() and storage.filename(name) ~ '^\d{4}-\d\d-\d\d'
                  and left(storage.filename(name), 10)::date < app.business_day() - 7
                  and not app.week_locked(app.try_uuid((storage.foldername(name))[1]), left(storage.filename(name), 10)::date))$p$;
  end if;
end $$;
select pg_temp.patch('app.guard_closed_day()'::regprocedure,
  $a$and not app.is_owner() then$a$,
  $b$and not app.is_owner() and not (app.is_group_hr() and new.business_date < app.business_day() - 7) then$b$);

-- days older than a week that were never closed (the last week is already on the to-do list)
create or replace function public.unclosed_days()
returns table(restaurant_id uuid, restaurant text, business_date date)
language sql stable security definer set search_path = public, pg_temp as $$
  with rs as (
    select r.id, r.name, greatest(coalesce(r.opening_date, f.d), f.d, app.business_day() - 400) as from_day
      from public.restaurants r
      cross join lateral (select min(c.business_date) as d from public.daily_closes c where c.restaurant_id = r.id) f
     where r.active and not app.is_head_office(r.id) and f.d is not null
       and (coalesce(app.can(r.id, 'end_of_day', 2), false) or app.is_group_hr() or app.is_owner()))
  select rs.id, rs.name, g::date from rs cross join lateral generate_series(rs.from_day, app.business_day() - 8, interval '1 day') g
   where not exists (select 1 from public.daily_closes c where c.restaurant_id = rs.id and c.business_date = g::date)
   order by 2, 3
$$;
revoke all on function public.unclosed_days() from public, anon;
grant execute on function public.unclosed_days() to authenticated;

-- 2. budgets and labour targets --------------------------------------------------------------------------------------------
create or replace function app.guard_budget() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare m date := coalesce(new.month, old.month); o public.restaurant_budgets;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'INSERT' then
    -- an upsert of a month that is there already is judged as an update
    if exists (select 1 from public.restaurant_budgets b where b.restaurant_id = new.restaurant_id and b.month = new.month) then return new; end if;
  elsif tg_op = 'UPDATE' then
    -- saving the page again with the same figures changes nothing
    if new.restaurant_id = old.restaurant_id and new.month = old.month
       and row(round(new.sales_budget), new.labour_target_pct) is not distinct from row(round(old.sales_budget), old.labour_target_pct) then
      return old;
    end if;
    m := least(new.month, old.month);
  end if;
  if m <= date_trunc('month', app.business_day())::date and not app.is_owner() then
    raise exception 'Only an owner can change the budget or labour target of this month or a past month' using errcode = '42501';
  end if;
  return coalesce(new, old);
end $$;
revoke all on function app.guard_budget() from public, anon, authenticated;
create trigger guard_budget before insert or update or delete on public.restaurant_budgets for each row execute function app.guard_budget();

create or replace function app.budget_told() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid := coalesce(new.restaurant_id, old.restaurant_id); m date := coalesce(new.month, old.month); rn text; a text; b text; x text; y text;
begin
  if auth.uid() is null or app.is_owner() then return null; end if;
  if tg_op = 'UPDATE' and row(new.sales_budget, new.labour_target_pct) is not distinct from row(old.sales_budget, old.labour_target_pct) then return null; end if;
  select name into rn from public.restaurants where id = rid;
  if rn is null then return null; end if;
  a := coalesce(round(old.sales_budget)::text, '-'); b := coalesce(round(new.sales_budget)::text, '-');
  x := coalesce(old.labour_target_pct::text || '%', '-'); y := coalesce(new.labour_target_pct::text || '%', '-');
  perform app.tell_owners('budget_changed', format('%s:%s:%s:%s', rid, m, b, y), 'Budget changed',
    format('%s, %s: sales budget %s to %s RSD, labour target %s to %s.', rn, to_char(m, 'MM.YYYY'), a, b, x, y),
    'Budžet je izmenjen',
    format('%s, %s: budžet prodaje sa %s na %s RSD, cilj za trošak rada sa %s na %s.', rn, to_char(m, 'MM.YYYY.'), a, b, x, y),
    '#/people?r=' || rid);
  return null;
end $$;
revoke all on function app.budget_told() from public, anon, authenticated;
create trigger zz_budget_told after insert or update or delete on public.restaurant_budgets for each row execute function app.budget_told();

-- 3. salary after an ended fixed-term contract -----------------------------------------------------------------------------
create or replace function app.salary_ended(pid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select p.end_date is null and app.contract_block(p.id, d) is not null from public.people p where p.id = pid), false)
$$;
revoke all on function app.salary_ended(uuid, date) from public, anon, authenticated;
-- the salary share of a day is used by payroll, labour cost and the rota forecast alike
do $$ declare def text := pg_get_functiondef('app.salary_day_factor(uuid,date)'::regprocedure);
  a text := $a$  select coalesce(($a$; z text := $z$order by (q.kind = 'sick') limit 1), 1)$z$;
begin
  if position(a in def) = 0 or position(z in def) = 0 then raise exception 'patch: salary_day_factor text not found'; end if;
  execute replace(replace(def, a, $b$  select case when app.salary_ended(pid, d) then 0 else coalesce(($b$), z, z || ' end');
end $$;
-- leave, sick and holiday premiums of a salaried person stop the same day
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure, $a$join rdays rq on rq.day = x.day$a$,
  $b$join rdays rq on rq.day = x.day
  where pr.monthly_gross is null or not app.salary_ended(x.person_id, x.day)$b$);

create or replace function app.payroll_warnings(rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb; ended jsonb;
begin
  j := app.rules_at(m1);
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from app.payroll_month_live(rid, m0) x);
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end) order by p.full_name), '[]'::jsonb) into ended
    from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id
   where app.salary_ended(p.id, m1 + 1);
  return jsonb_build_object('pending', pend, 'below_min', low, 'contract_ended', ended);
end $$;
revoke all on function app.payroll_warnings(uuid, date) from public, anon, authenticated;

-- 4. the department lead sees finished independent audits -------------------------------------------------------------------
create or replace function app.lead_audit(rid uuid, tid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select l.rid = lead_audit.rid and regexp_replace(t.key, '_[0-9a-f]{8}$', '') = any (app.lead_keys())
                     from app.lead_dept() l, public.form_templates t where t.id = tid and t.kind = 'audit'), false)
$$;
create or replace function app.lead_audit_entry(entry uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select (not coalesce(e.independent, false) or e.status = 'done') and app.lead_audit(e.restaurant_id, e.template_id)
                     from public.form_entries e where e.id = entry and e.kind = 'audit'), false)
$$;
drop policy form_entries_sel_audit on public.form_entries;
create policy form_entries_sel_audit on public.form_entries for select to authenticated
  using (kind = 'audit' and (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1)
                             or started_by = app.me() or app.is_auditor()
                             or ((not coalesce(independent, false) or status = 'done') and app.lead_audit(restaurant_id, template_id))));

-- 5. kitchen readings reach the kitchen lead --------------------------------------------------------------------------------
select pg_temp.patch('app.checklist_alert(uuid,jsonb,text,text,boolean)'::regprocedure,
  $a$  t_en := left($a$,
  $b$  if exists (select 1 from public.form_templates t where t.id = e.template_id and t.key like 'k%') then f := f || '{"kitchen": true}'; end if;
  t_en := left($b$);
-- one alert when today's bad value reopens yesterday's report: not a second report for the same thing
select pg_temp.patch('app.checklist_alert(uuid,jsonb,text,text,boolean)'::regprocedure,
  $a$  if st = 'done' then$a$,
  $b$  if exists (select 1 from public.ops_issues where restaurant_id = e.restaurant_id and status = 'open' and done_by is null
              and check_item ->> 'id' = f ->> 'id' and client_key is distinct from key and detail like '%Bad again after:%'
              and fresh) then return; end if;
  if st = 'done' then$b$);
select pg_temp.patch('app.checklist_tell(uuid,uuid,jsonb,text)'::regprocedure,
  $a$p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;$a$,
  $b$p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
          union select p.id from public.people p join public.departments d on d.id = p.lead_department
           where p.restaurant_id = rid and f ->> 'type' = 'number' and f ->> 'kitchen' = 'true'
             and d.name ~* 'kitchen|kuhinj' and d.name !~* 'pastry|poslast'
             and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;$b$);
create or replace function app.sees_kitchen_reading(rid uuid, st text, hurt boolean, ci jsonb) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(st = 'open' and not hurt and ci ->> 'type' = 'number' and ci ->> 'kitchen' = 'true' and app.lead_kitchen(rid), false)
$$;
revoke all on function app.sees_kitchen_reading(uuid, text, boolean, jsonb) from public, anon;
grant execute on function app.sees_kitchen_reading(uuid, text, boolean, jsonb) to authenticated;
drop policy ops_issues_sel on public.ops_issues;
create policy ops_issues_sel on public.ops_issues for select to authenticated
  using (app.sees_issue(restaurant_id, status, injury, created_by, kind) or app.sees_food_issue(restaurant_id, status, injury, category)
         or app.sees_kitchen_reading(restaurant_id, status, injury, check_item));
select pg_temp.patch('public.issues_list()'::regprocedure,
  $a$app.sees_food_issue(i.restaurant_id, i.status, i.injury, i.category)$a$,
  $b$app.sees_food_issue(i.restaurant_id, i.status, i.injury, i.category) or app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item)$b$);
-- reports already open from a kitchen list
alter table public.ops_issues disable trigger user;
update public.ops_issues i set check_item = i.check_item || '{"kitchen": true}'
 where i.status = 'open' and i.check_item is not null and exists (select 1 from public.form_templates t, jsonb_array_elements(t.fields) q
   where t.restaurant_id = i.restaurant_id and t.kind = 'checklist' and t.key like 'k%' and q ->> 'id' = i.check_item ->> 'id');
alter table public.ops_issues enable trigger user;

-- 6. the 5-year job also blanks what was done -------------------------------------------------------------------------------
select pg_temp.patch('app.trim_issue_photos()'::regprocedure, $a$or i.title <> 'Report text removed after 5 years');$a$,
  $b$or i.done_note is not null or i.title <> 'Report text removed after 5 years');$b$);
select pg_temp.patch('app.trim_issue_photos()'::regprocedure, $a$closed_note = null, photo = null,$a$,
  $b$closed_note = null, done_note = null, done_by = null, done_at = null, photo = null,$b$);
commit;
