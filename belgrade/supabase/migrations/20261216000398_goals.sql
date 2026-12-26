-- 398: weighted goals per quarter (Zsolt, 26 Dec 2026). Five roles per restaurant, one score each: the managers share theirs, so do the sous chefs.
-- Owners set the goals, Group HR may change them. 100 = as desired, the minimum gives 50, a great result 120.
create table if not exists public.goal_plans (
  id uuid primary key default gen_random_uuid(), restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  role text not null check (role in ('mgr', 'head', 'sous', 'waiter', 'bar')), quarter date not null check (quarter = date_trunc('quarter', quarter)::date),
  goals jsonb not null, rev int not null default 1, set_by uuid references public.people(id) on delete set null, set_at timestamptz not null default now(), unique (restaurant_id, role, quarter));
create table if not exists public.goal_agreed (
  plan_id uuid not null references public.goal_plans(id) on delete cascade, person_id uuid not null references public.people(id) on delete cascade,
  rev int not null, at timestamptz not null default now(), primary key (plan_id, person_id));
create table if not exists public.goal_results (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade, role text not null, month date not null, score numeric, res jsonb not null,
  people uuid[] not null default '{}', made_at timestamptz not null default now(), primary key (restaurant_id, role, month));
create table if not exists public.google_ratings (
  id uuid primary key default gen_random_uuid(), restaurant_id uuid not null references public.restaurants(id) on delete cascade, month date not null check (extract(day from month) = 1),
  rating numeric(3,2) check (rating between 1 and 5), reviews int not null check (reviews between 0 and 5000),
  food numeric check (food between 0 and 100), service numeric check (service between 0 and 100), drinks numeric check (drinks between 0 and 100),
  set_by uuid references public.people(id) on delete set null, set_at timestamptz not null default now(), unique (restaurant_id, month), check (reviews = 0 or rating is not null));
create table if not exists public.leaving_reasons (
  person_id uuid primary key references public.people(id) on delete cascade, reason text not null check (reason in ('own', 'let_go', 'planned')),
  set_by uuid references public.people(id) on delete set null, set_at timestamptz not null default now());
alter table public.goal_plans enable row level security; alter table public.goal_agreed enable row level security; alter table public.goal_results enable row level security;
alter table public.google_ratings enable row level security; alter table public.leaving_reasons enable row level security;
revoke all on public.goal_plans, public.goal_agreed, public.goal_results, public.google_ratings, public.leaving_reasons from public, anon, authenticated;
create index if not exists goal_agreed_person on public.goal_agreed (person_id);
create or replace trigger audit after insert or update or delete on public.goal_plans for each row execute function app.audit();
create or replace trigger audit after insert or update or delete on public.google_ratings for each row execute function app.audit();
create or replace trigger audit after insert or update or delete on public.leaving_reasons for each row execute function app.audit_names_only();

-- ------------------------------------------------------------ the goals of a role, and what counts as low and great around a desired score
-- [key, weight, desired]. A desired score of null is worked out from the quarter before.
create or replace function app.goal_base(p_role text) returns jsonb language sql immutable as $$
  select case p_role
    when 'mgr' then '[["sales",25,100],["guest",20,4.7],["labour",15,30],["audit",15,90],["stay",15,94],["survey",10,4.1]]'
    when 'head' then '[["audit_k",25,90],["g_food",15,88],["flow",15,null],["stay_k",15,93],["lists_k",15,95],["team_k",15,90]]'
    when 'sous' then '[["audit_k",30,90],["g_food",15,88],["lists_k",25,95],["fixes_k",15,90],["team_c",15,90]]'
    when 'waiter' then '[["audit_f",25,90],["g_service",25,88],["spend",20,null],["team_f",15,90],["lists_f",15,95]]'
    when 'bar' then '[["audit_b",30,90],["g_drinks",20,88],["team_b",20,90],["lists_b",15,95],["fixes_b",15,90]]' end::jsonb $$;
create or replace function app.goal_band(k text, want numeric, out lo numeric, out hi numeric) language sql immutable as $$
  select case when k in ('spend', 'flow') then round(want * case k when 'spend' then .96 else .92 end, 2) else want + x.l end,
         case when k in ('spend', 'flow') then round(want * case k when 'spend' then 1.05 else 1.06 end, 2) when k in ('sales', 'labour') then want + x.h
              when k in ('guest', 'survey') then least(5, want + x.h) else least(100, want + x.h) end
    from (select case split_part(k, '_', 1) when 'sales' then -5 when 'guest' then -.2 when 'g' then -13 when 'labour' then 2 when 'audit' then -10 when 'survey' then -.5 when 'lists' then -10 when 'stay' then case k when 'stay' then -6 else -7 end else -15 end as l,
                 case split_part(k, '_', 1) when 'sales' then 5 when 'guest' then .2 when 'g' then 8 when 'labour' then -1.5 when 'audit' then 6 when 'survey' then .5 when 'lists' then 4 when 'stay' then case k when 'stay' then 4 else 5 end else 10 end as h) x $$;
create or replace function app.goal_points(k text, want numeric, v numeric) returns numeric language sql immutable as $$
  select case when v is null or want is null then null when s * v < s * b.lo then 0 when s * v < s * want then round(50 + 50 * (v - b.lo) / (want - b.lo), 1)
              when b.hi = want then 100 else least(120, round(100 + 20 * (v - want) / (b.hi - want), 1)) end
    from app.goal_band(k, want) b, (select case k when 'labour' then -1 else 1 end as s) z $$;

-- ------------------------------------------------------------ what the app measures between two days
-- The budget of each day, spread by weekday exactly as in public.report.
create or replace function app.budget_days(rid uuid, a date, b date) returns table (day date, budget numeric) language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with ms as (select distinct date_trunc('month', d)::date as month from generate_series(a, b, interval '1 day') d),
  wt0 as (select ms.month, extract(isodow from c.business_date)::int as dow, avg(c.sales_ex_vat) as a, count(*) as n from ms join public.daily_closes c on c.restaurant_id = rid and c.business_date >= ms.month - 84 and c.business_date < ms.month and c.sales_ex_vat > 0 group by 1, 2),
  wt as (select wt0.*, wt0.a / nullif(avg(wt0.a) over (partition by wt0.month), 0) as w from wt0),
  hasw as (select month from wt0 group by 1 having sum(n) >= 28 and min(n) >= 3),
  o as (select opening_date from public.restaurants where id = rid),
  days as (select ms.month, g.d::date as d, case when o.opening_date > g.d::date then null when h.month is null then 1 else coalesce(wt.w, 0) end as w
             from ms cross join o cross join generate_series(ms.month, (ms.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
             left join hasw h on h.month = ms.month left join wt on wt.month = ms.month and wt.dow = extract(isodow from g.d)::int)
  select x.d, round(rb.sales_budget * x.w / nullif(x.tot, 0), 0) from (select days.*, sum(w) over (partition by month) as tot from days) x
    join public.restaurant_budgets rb on rb.restaurant_id = rid and rb.month = x.month where x.d between a and b and x.w is not null $$;
create or replace function app.goal_spend(rid uuid, a date, b date) returns numeric language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select round(sum(sales_ex_vat) / nullif(sum(covers), 0)) from public.daily_closes where restaurant_id = rid and business_date between a and b and not coalesce(closed_all_day, false) and covers > 0 and sales_ex_vat > 0 $$;
create or replace function app.goal_flow(rid uuid, a date, b date) returns numeric language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with c as (select business_date as d, covers from public.daily_closes where restaurant_id = rid and business_date between a and b and not coalesce(closed_all_day, false) and covers > 0),
  h as (select sum(x.hours) as hours from app.hour_rows(array[rid], a, b) x join c on c.d = x.work_date where x.restaurant_id = rid and app.kitchen_dep(x.department_id))
  select round((select sum(covers) from c) / nullif(h.hours, 0), 2) from h $$;
-- The department group of a goal: k kitchen and stewarding, c cooks, f floor, b bar.
create or replace function app.goal_deps(rid uuid, g text) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(array_agg(d.id), '{}') from public.departments d where d.restaurant_id = rid and case g when 'k' then app.kitchen_dep(d.id) when 'c' then d.name ~* app.dept_re('kitchen')
    when 'f' then d.name ~* app.dept_re('floor') and d.name !~* app.dept_re('kitchen') when 'b' then d.name ~* app.dept_re('bar') else true end $$;
create or replace function app.goal_audit(k text, g text) returns boolean language sql immutable as $$
  select case g when 'k' then app.chef_audit(k) when 'f' then app.audit_base_key(k) = 'audit_foh' when 'b' then app.audit_base_key(k) = 'audit_bar' else true end $$;
-- {goal: [value, how many it is made of]}. A goal that cannot be measured is left out, or has no value when there is too little of it.
create or replace function app.goal_measures(rid uuid, a date, b date) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
declare m jsonb := '{}'; g text; v numeric; n numeric; r record; sfx text; ids uuid[]; deps uuid[]; bz text := 'Europe/Belgrade'; opened date := coalesce((select opening_date from public.restaurants where id = rid), a);
begin
  if b < a then return m; end if;
  select 100 * sum(c.sales_ex_vat) / nullif(sum(d.budget), 0), count(*) into v, n from public.daily_closes c join app.budget_days(rid, a, b) d on d.day = c.business_date
   where c.restaurant_id = rid and c.business_date between a and b and not coalesce(c.closed_all_day, false) and c.sales_ex_vat is not null and d.budget > 0;
  m := m || jsonb_build_object('sales', jsonb_build_array(round(v, 1), n));
  select 100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), count(*) into v, n from public.daily_closes c join app.labour(array[rid], a, b) l on l.work_date = c.business_date
   where c.restaurant_id = rid and c.business_date between a and b and not coalesce(c.closed_all_day, false) and c.sales_ex_vat > 0;
  m := m || jsonb_build_object('labour', jsonb_build_array(round(v, 1), n));
  select sum(x.rating * x.reviews) / nullif(sum(x.reviews), 0) as g, coalesce(sum(x.reviews), 0) as n,
         sum(x.food * x.reviews) / nullif(sum(x.reviews) filter (where x.food is not null), 0) as f, sum(x.service * x.reviews) / nullif(sum(x.reviews) filter (where x.service is not null), 0) as s,
         sum(x.drinks * x.reviews) / nullif(sum(x.reviews) filter (where x.drinks is not null), 0) as d
    into r from public.google_ratings x where x.restaurant_id = rid and x.month between date_trunc('month', a)::date and b;
  -- fewer than 20 new reviews say too little
  m := m || jsonb_build_object('guest', jsonb_build_array(case when r.n >= 20 then round(r.g, 2) end, r.n), 'g_food', jsonb_build_array(case when r.n >= 20 then round(r.f) end, r.n),
    'g_service', jsonb_build_array(case when r.n >= 20 then round(r.s) end, r.n), 'g_drinks', jsonb_build_array(case when r.n >= 20 then round(r.d) end, r.n));
  m := m || jsonb_build_object('spend', jsonb_build_array(app.goal_spend(rid, a, b), null), 'flow', jsonb_build_array(app.goal_flow(rid, a, b), null));
  -- the survey: only closed ones, and only from five answers
  select avg(z.v), count(distinct z.id) into v, n from (select sa.id, (app.survey_ans_of(sa) ->> (q ->> 'k'))::numeric as v from public.surveys s join public.survey_answers sa on sa.survey_id = s.id and sa.restaurant_id = rid
      cross join lateral jsonb_array_elements(app.survey_qs(s)) q where q ->> 'type' = 'scale' and s.closes_on between a and b and not app.survey_open(s)) z where z.v is not null;
  m := m || jsonb_build_object('survey', jsonb_build_array(case when n >= 5 then round(v, 1) end, n));
  foreach g in array array['', 'k', 'f', 'b'] loop
    sfx := case g when '' then '' else '_' || g end;
    -- audits: only by someone from outside the team; a critical failure counts 0
    select avg(case when e.crit_fail then 0 else e.score end), count(*) into v, n from public.form_entries e join public.form_templates t on t.id = e.template_id
     where e.restaurant_id = rid and e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.independent and not e.is_short and not (e.low_coverage and not e.crit_fail) and e.score is not null
       and (e.filled_at at time zone bz)::date between a and b and app.goal_audit(t.key, g);
    m := m || jsonb_build_object('audit' || sfx, jsonb_build_array(round(v, 1), n));
    select 100.0 * count(*) filter (where f.fixed_at <= coalesce(f.first_due, f.due_at)) / nullif(count(*), 0) as v, count(*) as n,
           count(*) filter (where f.severity = 'critical' and coalesce(f.first_due, f.due_at) < now() and (f.fixed_at is null or (f.fixed_at at time zone bz)::date > b)) as crit
      into r from public.audit_fixes f join public.form_entries e on e.id = f.entry_id join public.form_templates t on t.id = e.template_id
     where f.restaurant_id = rid and e.voided_at is null and app.goal_audit(t.key, g) and (coalesce(f.first_due, f.due_at) at time zone bz)::date <= b
       and ((coalesce(f.first_due, f.due_at) at time zone bz)::date >= a or f.fixed_at is null);
    m := m || jsonb_build_object('fixes' || sfx, jsonb_build_array(round(r.v), r.n), 'crit' || sfx, r.crit);
  end loop;
  -- people who stay: of the team on the first day, who is still here at the end. A planned end and a move to another restaurant are not leaving.
  foreach g in array array['', 'k'] loop
    deps := app.goal_deps(rid, g);
    select 100.0 * count(*) filter (where p.end_date is null or p.end_date >= b or exists (select 1 from public.leaving_reasons x where x.person_id = p.id and x.reason = 'planned')) / nullif(count(*), 0), count(*)
      into v, n from public.people p where not p.is_system and not p.agency and p.start_date <= greatest(a, opened) and (p.end_date is null or p.end_date >= a) and (g = '' or p.department_id = any (deps))
       and app.home_on(p.id, a) = rid;
    m := m || jsonb_build_object('stay' || case g when '' then '' else '_k' end, jsonb_build_array(case when n >= 3 then round(v) end, n));
  end loop;
  -- lists done on their day
  for r in select x.g, count(*) as n, 100.0 * count(*) filter (where e.status = 'done') / nullif(count(*), 0) as v
      from generate_series(a, b, interval '1 day') d join public.form_templates t on t.restaurant_id = rid and t.kind = 'checklist' and t.active and d::date >= greatest(t.since, opened) and app.list_due(t.days, t.month_day, d::date)
      cross join lateral (select case when t.key like 'k%' then 'k' when t.key like 'fx%' and (t.title ~* '\mbar' or coalesce(t.title_sr, '') ~* '(šank|\mbar)') then 'b' else 'f' end as g) x
      left join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = d::date::text
     where not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d::date and c.closed_all_day) group by 1 loop
    m := m || jsonb_build_object('lists_' || r.g, jsonb_build_array(case when r.n >= 7 then round(r.v) end, r.n));
  end loop;
  -- training as it stands today: procedures to read, checks and skills. The first month of a new person does not count
  foreach g in array array['k', 'c', 'f', 'b'] loop
    deps := app.goal_deps(rid, g);
    with p as (select x.id from public.people x where x.restaurant_id = rid and x.department_id = any (deps) and not x.is_system and (x.end_date is null or x.end_date >= app.task_today()) and coalesce(x.start_date, a) <= app.task_today() - 30),
    i as (select p.id as pid, y.t, y.id from p cross join lateral app.path_items(p.id) y union select p.id, 'sop', s.id from public.sops s cross join lateral app.sop_audience(s) u join p on p.id = u.person_id where s.status = 'published')
    select 100.0 * count(*) filter (where app.item_done(i.t, i.id, i.pid)) / nullif(count(*), 0), count(distinct i.pid) into v, n from i;
    m := m || jsonb_build_object('team_' || g, jsonb_build_array(round(v), n));
  end loop;
  return m;
end $$;

-- ------------------------------------------------------------ plan and score
-- The goals of a quarter: as saved, else as in the last quarter that was saved, else the standard ones.
create or replace function app.goal_plan(rid uuid, p_role text, q date) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare g jsonb; a date := (q - interval '3 months')::date;
begin
  select x.goals into g from public.goal_plans x where x.restaurant_id = rid and x.role = p_role and x.quarter <= q order by x.quarter desc limit 1;
  select jsonb_agg(jsonb_build_object('key', e ->> 0, 'weight', coalesce((s ->> 'weight')::int, (e ->> 1)::int),
           'want', coalesce((s ->> 'want')::numeric, (e ->> 2)::numeric, case e ->> 0 when 'spend' then round(app.goal_spend(rid, a, q - 1), -1) when 'flow' then app.goal_flow(rid, a, q - 1) end)) order by n)
    into g from jsonb_array_elements(app.goal_base(p_role)) with ordinality b(e, n) left join lateral (select x as s from jsonb_array_elements(coalesce(g, '[]')) x where x ->> 'key' = e ->> 0 limit 1) y on true;
  return g;
end $$;
-- A goal without a result leaves its weight to the others. Under half of the weights measured there is no score yet.
create or replace function app.goal_score(p_role text, goals jsonb, m jsonb) returns jsonb language plpgsql stable set search_path to 'public', 'pg_temp' as $$
declare items jsonb; s numeric; w numeric; crit boolean; focus text;
begin
  select jsonb_agg(x || jsonb_build_object('lo', b.lo, 'hi', b.hi, 'v', m -> (x ->> 'key') -> 0, 'n', m -> (x ->> 'key') -> 1, 'pts', app.goal_points(x ->> 'key', (x ->> 'want')::numeric, (m -> (x ->> 'key') ->> 0)::numeric)) order by o)
    into items from jsonb_array_elements(goals) with ordinality g(x, o) cross join lateral app.goal_band(x ->> 'key', (x ->> 'want')::numeric) b;
  select sum((x ->> 'pts')::numeric * (x ->> 'weight')::int), sum((x ->> 'weight')::int) into s, w from jsonb_array_elements(items) x where x ->> 'pts' is not null;
  crit := coalesce((m ->> case p_role when 'mgr' then 'crit' when 'waiter' then 'crit_f' when 'bar' then 'crit_b' else 'crit_k' end)::int, 0) > 0;
  s := case when w >= 50 then round(s / w) end;
  -- the one that costs most points
  select x ->> 'key' into focus from jsonb_array_elements(items) x where (x ->> 'pts')::numeric < 100 and (x ->> 'weight')::int > 0 order by (100 - (x ->> 'pts')::numeric) * (x ->> 'weight')::int desc limit 1;
  return jsonb_build_object('score', case when crit then least(80, s) else s end, 'capped', crit and s > 80, 'crit', crit, 'items', items, 'focus', focus);
end $$;
create or replace function app.goal_people(rid uuid, p_role text) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(array_agg(p.id order by p.full_name, p.id), '{}') from public.people p where not p.is_system and (p.end_date is null or p.end_date >= app.business_day()) and case p_role
    when 'mgr' then exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra))
    when 'head' then p.restaurant_id = rid and p.head_chef when 'sous' then p.restaurant_id = rid and p.sous_chef
    else p.restaurant_id = rid and p.lead_department = any (app.goal_deps(rid, case p_role when 'waiter' then 'f' else 'b' end)) and not p.head_chef and not p.sous_chef end $$;
-- edit: the owners of that restaurant, Group HR and the admin. read: the person and their lead.
create or replace function app.goal_right(rid uuid, p_role text) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when app.me() is null or not exists (select 1 from public.restaurants r where r.id = rid and r.active and r.kind = 'restaurant') then null
    when app.owns(rid) or app.is_group_hr() or app.is_admin() then 'edit'
    when (p_role <> 'mgr' or app.strong_session()) and (p_role not in ('head', 'sous') or app.strong_session()) and app.me() = any (app.goal_people(rid, p_role)) then 'read'
    when p_role in ('head', 'sous') and app.is_group_chef() then 'read'
    when p_role = 'sous' and app.is_head_chef() and app.me() = any (app.goal_people(rid, 'head')) then 'read'
    when p_role in ('waiter', 'bar') and app.manages(rid) then 'read' end $$;
create or replace function app.goal_names(k text, sr boolean) returns text language sql immutable as $$
  select case when sr then (j ->> 1) else j ->> 0 end from (select ('{"sales":["Sales against budget","Promet prema budžetu"],"guest":["Guest satisfaction","Zadovoljstvo gostiju"],"g_food":["Guest satisfaction: food","Zadovoljstvo gostiju: hrana"],"g_service":["Guest satisfaction: service","Zadovoljstvo gostiju: usluga"],"g_drinks":["Guest satisfaction: drinks","Zadovoljstvo gostiju: piće"],"labour":["Labour cost","Trošak rada"],"audit":["Audit score","Ocena kontrola"],"audit_k":["Kitchen audit score","Ocena kontrole kuhinje"],"audit_f":["Service audit score","Ocena kontrole usluge"],"audit_b":["Bar audit score","Ocena kontrole šanka"],"stay":["People who stay","Ljudi koji ostaju"],"stay_k":["People who stay","Ljudi koji ostaju"],"survey":["Team survey","Anketa tima"],"flow":["Guests per kitchen hour","Gosti po satu rada u kuhinji"],"lists_k":["Kitchen lists on time","Liste kuhinje na vreme"],"lists_f":["Opening and closing on time","Otvaranje i zatvaranje na vreme"],"lists_b":["Bar lists on time","Liste šanka na vreme"],"team_k":["Team trained","Tim obučen"],"team_c":["Cooks trained","Kuvari obučeni"],"team_f":["Waiters trained","Konobari obučeni"],"team_b":["Bar team trained","Tim šanka obučen"],"fixes_k":["Problems fixed on time","Problemi rešeni na vreme"],"fixes_b":["Problems fixed on time","Problemi rešeni na vreme"],"spend":["Spend per guest","Potrošnja po gostu"]}'::jsonb) -> k as j) z $$;

-- ------------------------------------------------------------ what the page reads
create or replace function public.goals_page(p_rid uuid default null, p_q date default null) returns jsonb language plpgsql volatile security definer set search_path to 'public', 'pg_temp' as $$
declare d date := app.business_day(); cur date := date_trunc('quarter', app.business_day())::date; q date := date_trunc('quarter', coalesce(p_q, app.business_day()))::date; b date; rid uuid := p_rid; pl jsonb; m jsonb; x text; rt text; roles jsonb := '[]';
  gp public.goal_plans; fin public.goal_results; res jsonb; first_ date; goals jsonb; edit boolean := false;
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name) into pl from public.restaurants r where r.active and r.kind = 'restaurant'
     and exists (select 1 from unnest(array['mgr', 'head', 'sous', 'waiter', 'bar']) z where app.goal_right(r.id, z) is not null);
  if pl is null then raise exception 'You have no goals to see' using errcode = '42501'; end if;
  if rid is null or not exists (select 1 from jsonb_array_elements(pl) e where e ->> 'id' = rid::text) then rid := (pl -> 0 ->> 'id')::uuid; end if;
  first_ := coalesce((select date_trunc('quarter', min(c.business_date))::date from public.daily_closes c where c.restaurant_id = rid), cur);
  q := greatest(first_, least(q, (cur + interval '3 months')::date));
  b := least((q + interval '3 months - 1 day')::date, d - 1);
  foreach x in array array['mgr', 'head', 'sous', 'waiter', 'bar'] loop
    rt := app.goal_right(rid, x); continue when rt is null; edit := edit or rt = 'edit';
    continue when rt = 'read' and cardinality(app.goal_people(rid, x)) = 0;
    gp := null; select * into gp from public.goal_plans g where g.restaurant_id = rid and g.role = x and g.quarter = q;
    fin := null; select * into fin from public.goal_results g where g.restaurant_id = rid and g.role = x and g.month = (q + interval '2 months')::date;
    if fin.month is not null then res := fin.res || jsonb_build_object('final', true);
    else
      goals := app.goal_plan(rid, x, q);
      if m is null and b >= q then m := app.goal_measures(rid, q, b); end if;
      res := app.goal_score(x, goals, coalesce(m, '{}'));
    end if;
    roles := roles || jsonb_build_object('role', x, 'right', rt, 'rev', coalesce(gp.rev, 0), 'saved', gp.id is not null, 'set_at', gp.set_at, 'set_by', (select full_name from public.people where id = gp.set_by), 'res', res,
      'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'me', p.id = app.me(), 'agreed', (select a.at from public.goal_agreed a where a.plan_id = gp.id and a.person_id = p.id and a.rev = gp.rev)) order by p.full_name), '[]')
                   from public.people p where p.id = any (app.goal_people(rid, x))),
      'months', (select coalesce(jsonb_agg(jsonb_build_object('month', g.month, 'score', g.score) order by g.month), '[]') from public.goal_results g where g.restaurant_id = rid and g.role = x and g.month between q and (q + interval '2 months')::date),
      'quarters', (select coalesce(jsonb_agg(jsonb_build_object('q', date_trunc('quarter', g.month)::date, 'score', g.score) order by g.month), '[]') from public.goal_results g where g.restaurant_id = rid and g.role = x and extract(month from g.month)::int % 3 = 0 and g.month >= q - 370 and g.month < q));
  end loop;
  return jsonb_build_object('places', pl, 'rid', rid, 'quarter', q, 'first', first_, 'current', cur, 'to', case when b >= q then b end, 'edit', edit, 'roles', roles,
    'google', case when edit then (select coalesce(jsonb_agg(jsonb_build_object('month', mm::date, 'rating', g.rating, 'reviews', g.reviews, 'food', g.food, 'service', g.service, 'drinks', g.drinks) order by mm), '[]')
        from generate_series(q, least(q + interval '2 months', date_trunc('month', d)), interval '1 month') mm left join public.google_ratings g on g.restaurant_id = rid and g.month = mm::date) end);
end $$;

create or replace function public.has_goals() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.restaurants r, unnest(array['mgr', 'head', 'sous', 'waiter', 'bar']) z where r.active and r.kind = 'restaurant' and app.goal_right(r.id, z) is not null) $$;
create or replace function public.save_goals(p_rid uuid, p_role text, p_q date, p_goals jsonb, p_rev int) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q date := date_trunc('quarter', p_q)::date; cur date := date_trunc('quarter', app.business_day())::date; clean jsonb; o public.goal_plans; pid uuid; rn text; per text;
begin
  if app.goal_right(p_rid, p_role) is distinct from 'edit' then raise exception 'Owners and Group HR set the goals' using errcode = '42501'; end if;
  if q not in (cur, (cur + interval '3 months')::date) then raise exception 'Goals can be changed for this quarter and the next one' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_rid::text || p_role || q, 398));
  select * into o from public.goal_plans g where g.restaurant_id = p_rid and g.role = p_role and g.quarter = q;
  if coalesce(o.rev, 0) <> coalesce(p_rev, 0) then raise exception 'Someone else changed these goals in the meantime. Open the page again.' using errcode = '40001'; end if;
  select jsonb_agg(jsonb_build_object('key', e ->> 0, 'weight', (s ->> 'weight')::int, 'want', (s ->> 'want')::numeric) order by n) into clean
    from jsonb_array_elements(app.goal_base(p_role)) with ordinality b(e, n) left join lateral (select x as s from jsonb_array_elements(case when jsonb_typeof(p_goals) = 'array' then p_goals else '[]' end) x where x ->> 'key' = e ->> 0 limit 1) y on true;
  if exists (select 1 from jsonb_array_elements(clean) x where coalesce((x ->> 'weight')::int, -1) not between 0 and 100) or (select sum((x ->> 'weight')::int) from jsonb_array_elements(clean) x) <> 100 then
    raise exception 'The weights must make 100%% together' using errcode = '22023'; end if;
  if exists (select 1 from jsonb_array_elements(clean) x where (x ->> 'weight')::int > 0 and x ->> 'want' is null and x ->> 'key' not in ('spend', 'flow'))
     or exists (select 1 from jsonb_array_elements(clean) x, lateral (select (x ->> 'want')::numeric as w, split_part(x ->> 'key', '_', 1) as k) z where w is not null and not case when k in ('guest', 'survey') then w between 1 and 5 when k = 'spend' then w between 1 and 1000000 when k = 'flow' then w between .01 and 100
          when k = 'sales' then w between 50 and 200 when k = 'labour' then w between 5 and 80 else w between 20 and 100 end) then
    raise exception 'A desired score is not possible' using errcode = '22023'; end if;
  if o.id is not null and o.goals = clean then return; end if;
  insert into public.goal_plans (restaurant_id, role, quarter, goals, set_by) values (p_rid, p_role, q, clean, app.me())
    on conflict (restaurant_id, role, quarter) do update set goals = excluded.goals, rev = goal_plans.rev + 1, set_by = excluded.set_by, set_at = now();
  select name into rn from public.restaurants where id = p_rid; per := 'Q' || extract(quarter from q) || ' ' || extract(year from q);
  foreach pid in array app.goal_people(p_rid, p_role) loop
    perform app.notify(pid, 'goals_set', p_rid::text || p_role || q, case when o.id is null then 'Your goals are set' else 'Your goals changed' end, format('%s, %s. Look at them and tap "I agree".', rn, per),
      case when o.id is null then 'Tvoji ciljevi su postavljeni' else 'Tvoji ciljevi su promenjeni' end, format('%s, %s. Pogledaj ih i dodirni „Slažem se“.', rn, per), '#/goals?r=' || p_rid || '&q=' || q || '&g=' || p_role);
  end loop;
end $$;
create or replace function public.agree_goals(p_rid uuid, p_role text, p_q date, p_rev int) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare g public.goal_plans;
begin
  if app.goal_right(p_rid, p_role) is null or not app.me() = any (app.goal_people(p_rid, p_role)) then raise exception 'These are not your goals' using errcode = '42501'; end if;
  select * into g from public.goal_plans x where x.restaurant_id = p_rid and x.role = p_role and x.quarter = p_q;
  if g.id is null or g.rev <> p_rev then raise exception 'Someone else changed these goals in the meantime. Open the page again.' using errcode = '40001'; end if;
  insert into public.goal_agreed (plan_id, person_id, rev) values (g.id, app.me(), g.rev) on conflict (plan_id, person_id) do update set rev = excluded.rev, at = now();
end $$;
create or replace function public.save_google(p_rid uuid, p_month date, p_rating numeric, p_reviews int, p_food numeric default null, p_service numeric default null, p_drinks numeric default null) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if app.goal_right(p_rid, 'mgr') is distinct from 'edit' then raise exception 'Owners and Group HR enter the Google reviews' using errcode = '42501'; end if;
  if p_month <> date_trunc('month', p_month)::date or p_month > app.business_day() then raise exception 'Choose a month that has started' using errcode = '22023'; end if;
  if exists (select 1 from public.goal_results g where g.restaurant_id = p_rid and g.month = (date_trunc('quarter', p_month) + interval '2 months')::date and g.made_at < now() and app.business_day() > (date_trunc('quarter', p_month) + interval '3 months 14 days')::date) then
    raise exception 'This quarter is closed: its score no longer changes' using errcode = '22023'; end if;
  if p_reviews is null or p_reviews < 0 or p_reviews > 5000 or (p_reviews > 0 and (p_rating is null or p_rating not between 1 and 5)) or not coalesce(p_food between 0 and 100, true) or not coalesce(p_service between 0 and 100, true) or not coalesce(p_drinks between 0 and 100, true) then
    raise exception 'Check the numbers: the rating is 1 to 5, the shares 0 to 100' using errcode = '22023'; end if;
  insert into public.google_ratings (restaurant_id, month, rating, reviews, food, service, drinks, set_by) values (p_rid, p_month, case when p_reviews > 0 then p_rating end, p_reviews, p_food, p_service, p_drinks, app.me())
    on conflict (restaurant_id, month) do update set rating = excluded.rating, reviews = excluded.reviews, food = excluded.food, service = excluded.service, drinks = excluded.drinks, set_by = excluded.set_by, set_at = now();
end $$;
-- Why someone left: only Group HR sees and sets it.
create or replace function public.leaving_reason(p_pid uuid, p_set text default null) returns text language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if not (app.is_group_hr() or app.is_admin()) then raise exception 'Only Group HR sees this' using errcode = '42501'; end if;
  if p_set is not null then
    if p_set not in ('own', 'let_go', 'planned') or not exists (select 1 from public.people where id = p_pid) then raise exception 'Choose a reason' using errcode = '22023'; end if;
    insert into public.leaving_reasons (person_id, reason, set_by) values (p_pid, p_set, app.me()) on conflict (person_id) do update set reason = excluded.reason, set_by = excluded.set_by, set_at = now() where leaving_reasons.reason <> excluded.reason;
  end if;
  return (select reason from public.leaving_reasons where person_id = p_pid);
end $$;
-- The last four final scores of one person, for the one-year talk.
create or replace function public.goal_history(p_pid uuid) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('q', date_trunc('quarter', z.month)::date, 'role', z.role, 'score', z.score) order by z.month), '[]') from (
    select g.month, g.role, g.score from public.goal_results g where p_pid = any (g.people) and extract(month from g.month)::int % 3 = 0 and g.score is not null and app.goal_right(g.restaurant_id, g.role) is not null order by g.month desc limit 4) z $$;

-- ------------------------------------------------------------ every morning: the month is counted from the 5th, the numbers may still be corrected until the 15th
create or replace function app.goals_daily() returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := app.business_day(); dom int := extract(day from app.business_day()); mth date := (date_trunc('month', app.business_day()) - interval '1 month')::date; q date := date_trunc('quarter', (date_trunc('month', app.business_day()) - interval '1 month'))::date;
  cur date := date_trunc('quarter', app.business_day())::date; r record; x text; m jsonb; res jsonb; ppl uuid[]; pid uuid; fresh boolean; n int := 0; fin boolean; per text; f text; mon_en text; mon_sr text;
begin
  mon_en := btrim(to_char(mth, 'TMMonth')); mon_sr := (array['januar', 'februar', 'mart', 'april', 'maj', 'jun', 'jul', 'avgust', 'septembar', 'oktobar', 'novembar', 'decembar'])[extract(month from mth)::int];
  fin := extract(month from mth)::int % 3 = 0; per := 'Q' || extract(quarter from q) || ' ' || extract(year from q);
  for r in select z.id, z.name from public.restaurants z where z.active and z.kind = 'restaurant' and coalesce(z.opening_date, q) <= mth loop
    -- the Google numbers of last month, once, to Group HR
    if dom between 1 and 4 and not exists (select 1 from public.google_ratings g where g.restaurant_id = r.id and g.month = mth) then
      for pid in select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'group_hr' and app.role_live(ra) loop
        continue when exists (select 1 from public.notifications y where y.person_id = pid and y.kind = 'goals_google' and y.ref = r.id::text || mth);
        perform app.notify(pid, 'goals_google', r.id::text || mth, 'Enter the Google reviews', format('%s, %s: the average and the number of new reviews, before the 5th.', r.name, mon_en), 'Unesi Google recenzije', format('%s, %s: prosek i broj novih recenzija, pre petog.', r.name, mon_sr), '#/goals?r=' || r.id || '&q=' || q);
      end loop;
    end if;
    -- a new quarter: the owners look at the goals once
    if d - cur between 0 and 6 and not exists (select 1 from public.goal_plans g where g.restaurant_id = r.id and g.quarter = cur) then
      for pid in select app.owner_ids(r.id) loop
        continue when exists (select 1 from public.notifications y where y.person_id = pid and y.kind = 'goals_new' and y.ref = r.id::text || cur);
        perform app.notify(pid, 'goals_new', r.id::text || cur, 'A new quarter: look at the goals', format('%s: the goals go on as they were. Change what you want and save them.', r.name), 'Nov kvartal: pogledaj ciljeve', format('%s: ciljevi važe kao do sada. Promeni šta želiš i sačuvaj.', r.name), '#/goals?r=' || r.id || '&q=' || cur);
      end loop;
    end if;
    continue when dom not between 5 and 15;
    m := app.goal_measures(r.id, q, (mth + interval '1 month - 1 day')::date);
    foreach x in array array['mgr', 'head', 'sous', 'waiter', 'bar'] loop
      ppl := app.goal_people(r.id, x); fresh := not exists (select 1 from public.goal_results g where g.restaurant_id = r.id and g.role = x and g.month = mth);
      continue when fresh and cardinality(ppl) = 0;
      res := app.goal_score(x, app.goal_plan(r.id, x, q), m);
      insert into public.goal_results (restaurant_id, role, month, score, res, people) values (r.id, x, mth, (res ->> 'score')::numeric, res, ppl)
        on conflict (restaurant_id, role, month) do update set score = excluded.score, res = excluded.res, made_at = now();
      n := n + 1;
      continue when not fresh or res ->> 'score' is null;
      f := res ->> 'focus';
      foreach pid in array ppl loop
        perform app.notify(pid, 'goals_month', r.id::text || x || mth, case when fin then 'Your score for ' || per || ' is ready' else 'Your goals after ' || mon_en end, case when f is null then 'Everything is as desired.' else format('Look first at: %s.', app.goal_names(f, false)) end,
          case when fin then 'Tvoj rezultat za ' || per || ' je spreman' else 'Tvoji ciljevi: ' || mon_sr end, case when f is null then 'Sve je kako treba.' else format('Prvo pogledaj: %s.', app.goal_names(f, true)) end, '#/goals?r=' || r.id || '&q=' || q || '&g=' || x);
      end loop;
    end loop;
  end loop;
  return n;
end $$;
do $$ declare f text; begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then perform cron.schedule('belgrade-goals', '20 7 * * *', 'select app.goals_daily()'); end if;
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'app' and (p.proname like 'goal\_%' or p.proname in ('goals_daily', 'budget_days')) loop
    execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end $$;
revoke all on function public.has_goals(), public.goals_page(uuid, date), public.save_goals(uuid, text, date, jsonb, int), public.agree_goals(uuid, text, date, int), public.save_google(uuid, date, numeric, int, numeric, numeric, numeric), public.leaving_reason(uuid, text), public.goal_history(uuid) from public, anon;
grant execute on function public.has_goals(), public.goals_page(uuid, date), public.save_goals(uuid, text, date, jsonb, int), public.agree_goals(uuid, text, date, int), public.save_google(uuid, date, numeric, int, numeric, numeric, numeric), public.leaving_reason(uuid, text), public.goal_history(uuid) to authenticated, service_role;
notify pgrst, 'reload schema';
