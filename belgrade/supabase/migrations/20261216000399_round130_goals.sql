-- 399: review round 130, the Goals page: no high, 15 medium findings.
-- Who held a role and since when. A score belongs to those who had the role at the end of the month and for at least 30 days, not to whoever has it on the day of counting.
create table if not exists public.goal_holders (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade, role text not null, person_id uuid not null references public.people(id) on delete cascade,
  first_on date not null, last_on date not null, primary key (restaurant_id, role, person_id, first_on));
alter table public.goal_holders enable row level security;
revoke all on public.goal_holders from public, anon, authenticated;
create index if not exists goal_holders_person on public.goal_holders (person_id);
alter table public.goal_plans add column if not exists carried boolean not null default false;   -- the goals of the last quarter go on, nobody changed them

create or replace function app.goal_holders_mark(rid uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := app.business_day(); x text;
begin
  foreach x in array array['mgr', 'head', 'sous', 'waiter', 'bar'] loop
    -- a morning that was missed does not break the time somebody had the role
    update public.goal_holders h set last_on = d where h.restaurant_id = rid and h.role = x and h.last_on between d - 10 and d - 1 and h.person_id = any (app.goal_people(rid, x));
    insert into public.goal_holders (restaurant_id, role, person_id, first_on, last_on)
      select rid, x, u, d, d from unnest(app.goal_people(rid, x)) u where not exists (select 1 from public.goal_holders h where h.restaurant_id = rid and h.role = x and h.person_id = u and h.last_on >= d) on conflict do nothing;
  end loop;
end $$;
create or replace function app.goal_held(rid uuid, p_role text, at_ date) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when exists (select 1 from public.goal_holders h where h.restaurant_id = rid and h.role = p_role and h.first_on <= at_)
    then (select coalesce(array_agg(distinct h.person_id), '{}') from public.goal_holders h where h.restaurant_id = rid and h.role = p_role and h.first_on <= at_ - 29 and h.last_on >= at_)
    else app.goal_people(rid, p_role) end $$;
-- Nothing older is known: those who have a role today have had it since the start of this quarter.
insert into public.goal_holders (restaurant_id, role, person_id, first_on, last_on)
  select r.id, x, u, date_trunc('quarter', app.business_day())::date, app.business_day() from public.restaurants r, unnest(array['mgr', 'head', 'sous', 'waiter', 'bar']) x, unnest(app.goal_people(r.id, x)) u
   where r.active and r.kind = 'restaurant' and not exists (select 1 from public.goal_holders) on conflict do nothing;

create or replace function app.goal_measures(rid uuid, a date, b date) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' set jit to 'off' as $$
declare m jsonb := '{}'; g text; v numeric; n numeric; r record; sfx text; ids uuid[]; deps uuid[]; bz text := 'Europe/Belgrade'; opened date := coalesce((select opening_date from public.restaurants where id = rid), a);
begin
  if b < a then return m; end if;
  select 100 * sum(c.sales_ex_vat) / nullif(sum(d.budget), 0), count(*) into v, n from public.daily_closes c join app.budget_days(rid, a, b) d on d.day = c.business_date
   where c.restaurant_id = rid and c.business_date between a and b and not coalesce(c.closed_all_day, false) and c.sales_ex_vat is not null and d.budget > 0;
  m := m || jsonb_build_object('sales', jsonb_build_array(round(v, 1), n));
  -- the rule of Reports: all labour cost since the first close, closed days too, over the sales. A person without a pay rate would make it look too good
  select 100 * z.cost / nullif(y.sales, 0), case when y.sales > 0 and (z.cost = 0 or z.miss > 0) then -1 else y.n end into v, n
    from (select coalesce(sum(l.cost), 0) as cost, coalesce(sum(l.missing_rates), 0) as miss from app.labour(array[rid], greatest(a, coalesce((select min(business_date) from public.daily_closes where restaurant_id = rid), a)), b) l) z,
         (select sum(c.sales_ex_vat) as sales, count(*) as n from public.daily_closes c where c.restaurant_id = rid and c.business_date between a and b and c.sales_ex_vat > 0) y;
  if n = -1 then v := null; end if;
  m := m || jsonb_build_object('labour', jsonb_build_array(round(v, 1), n));
  select sum(x.rating * x.reviews) / nullif(sum(x.reviews), 0) as g, coalesce(sum(x.reviews), 0) as n,
         sum(x.food * x.reviews) / nullif(sum(x.reviews) filter (where x.food is not null), 0) as f, sum(x.service * x.reviews) / nullif(sum(x.reviews) filter (where x.service is not null), 0) as s,
         sum(x.drinks * x.reviews) / nullif(sum(x.reviews) filter (where x.drinks is not null), 0) as d
    into r from public.google_ratings x where x.restaurant_id = rid and x.month between date_trunc('month', a)::date and b;
  -- fewer than 20 new reviews say too little
  m := m || jsonb_build_object('guest', jsonb_build_array(case when r.n >= 20 then round(r.g, 2) end, r.n), 'g_food', jsonb_build_array(case when r.n >= 20 then round(r.f) end, r.n),
    'g_service', jsonb_build_array(case when r.n >= 20 then round(r.s) end, r.n), 'g_drinks', jsonb_build_array(case when r.n >= 20 then round(r.d) end, r.n));
  m := m || jsonb_build_object('spend', jsonb_build_array(app.goal_spend(rid, a, b), null), 'flow', jsonb_build_array(app.goal_flow(rid, a, b), null));
  -- the survey: only closed ones, and each needs five answers of its own (else two surveys side by side give one person's answer away)
  select sum(y.s) / nullif(sum(y.c), 0), sum(y.n) into v, n from (select z.sid, sum(z.v) as s, count(*) as c, count(distinct z.id) as n from (select s.id as sid, sa.id, (app.survey_ans_of(sa) ->> (q ->> 'k'))::numeric as v from public.surveys s join public.survey_answers sa on sa.survey_id = s.id and sa.restaurant_id = rid
      cross join lateral jsonb_array_elements(app.survey_qs(s)) q where q ->> 'type' = 'scale' and s.closes_on between a and b and not app.survey_open(s)) z where z.v is not null group by z.sid having count(distinct z.id) >= 5) y;
  m := m || jsonb_build_object('survey', jsonb_build_array(round(v, 1), coalesce(n, 0)));
  foreach g in array array['', 'k', 'f', 'b'] loop
    sfx := case g when '' then '' else '_' || g end;
    -- audits: only by someone from outside the team; a critical failure counts 0
    select avg(case when e.crit_fail then 0 else e.score end), count(*) into v, n from public.form_entries e join public.form_templates t on t.id = e.template_id
     where e.restaurant_id = rid and e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.independent and not e.is_short and not (e.low_coverage and not e.crit_fail) and e.score is not null
       and (e.filled_at at time zone bz)::date between a and b and app.goal_audit(t.key, g);
    m := m || jsonb_build_object('audit' || sfx, jsonb_build_array(round(v, 1), n));
    select 100.0 * count(*) filter (where f.fix_on <= coalesce(f.first_due, f.due_at)) / nullif(count(*), 0) as v, count(*) as n,
           count(*) filter (where f.severity = 'critical' and coalesce(f.first_due, f.due_at) < now() and (f.fix_on is null or (f.fix_on at time zone bz)::date > b)) as crit
      into r from (select y.*, case when y.status <> 'open' then y.fixed_at end as fix_on from public.audit_fixes y where y.restaurant_id = rid and y.status <> 'cancelled') f join public.form_entries e on e.id = f.entry_id join public.form_templates t on t.id = e.template_id
     where f.restaurant_id = rid and e.voided_at is null and app.goal_audit(t.key, g) and (coalesce(f.first_due, f.due_at) at time zone bz)::date <= b
       and ((coalesce(f.first_due, f.due_at) at time zone bz)::date >= a or f.fix_on is null);
    m := m || jsonb_build_object('fixes' || sfx, jsonb_build_array(round(r.v), r.n), 'crit' || sfx, r.crit);
  end loop;
  -- people who stay: of the team on the first day, who is still here at the end. A planned end and a move to another restaurant are not leaving.
  foreach g in array array['', 'k'] loop
    deps := app.goal_deps(rid, g);
    select 100.0 * count(*) filter (where p.end_date is null or p.end_date > b or exists (select 1 from public.leaving_reasons x where x.person_id = p.id and x.reason = 'planned')) / nullif(count(*), 0), count(*)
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
  return jsonb_build_object('score', case when crit and s is not null then least(80, s) else s end, 'capped', coalesce(crit and s > 80, false), 'crit', crit, 'items', items, 'focus', focus);
end $$;
create or replace function public.goals_page(p_rid uuid default null, p_q date default null) returns jsonb language plpgsql volatile security definer set search_path to 'public', 'pg_temp' as $$
declare d date := app.business_day(); cur date := date_trunc('quarter', app.business_day())::date; q date := date_trunc('quarter', coalesce(p_q, app.business_day()))::date; b date; rid uuid := p_rid; pl jsonb; m jsonb; x text; rt text; roles jsonb := '[]';
  gp public.goal_plans; fin public.goal_results; res jsonb; first_ date; goals jsonb; edit boolean := false; own boolean; held uuid[]; hid boolean;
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
    -- somebody new in a role does not see the score of the one before; their lead, the owners and Group HR do
    own := rt = 'read' and app.me() = any (app.goal_people(rid, x));
    held := case when q >= cur then app.goal_people(rid, x) when fin.month is not null then fin.people else app.goal_held(rid, x, (q + interval '3 months - 1 day')::date) end;
    hid := own and q < cur and not app.me() = any (held);
    if hid then res := '{"items": [], "score": null, "crit": false}'; gp := null; held := '{}';
    elsif fin.month is not null then res := fin.res || jsonb_build_object('final', true, 'firm', d > (q + interval '3 months 14 days')::date);
    else
      goals := app.goal_plan(rid, x, q);
      if m is null and b >= q then m := app.goal_measures(rid, q, b); end if;
      res := app.goal_score(x, goals, coalesce(m, '{}'));
    end if;
    roles := roles || jsonb_build_object('role', x, 'right', rt, 'rev', coalesce(gp.rev, 0), 'saved', gp.id is not null, 'hidden', hid, 'carried', coalesce(gp.carried, gp.id is null and exists (select 1 from public.goal_plans g where g.restaurant_id = rid and g.role = x and g.quarter < q)), 'set_at', gp.set_at, 'set_by', (select full_name from public.people where id = gp.set_by), 'res', res,
      'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'me', p.id = app.me(), 'agreed', (select a.at from public.goal_agreed a where a.plan_id = gp.id and a.person_id = p.id and a.rev = gp.rev)) order by p.full_name), '[]')
                   from public.people p where p.id = any (held)),
      'months', (select coalesce(jsonb_agg(jsonb_build_object('month', g.month, 'score', g.score) order by g.month), '[]') from public.goal_results g where g.restaurant_id = rid and g.role = x and g.month between q and (q + interval '2 months')::date and (not own or app.me() = any (g.people))),
      'quarters', (select coalesce(jsonb_agg(jsonb_build_object('q', date_trunc('quarter', g.month)::date, 'score', g.score) order by g.month), '[]') from public.goal_results g where g.restaurant_id = rid and g.role = x and extract(month from g.month)::int % 3 = 0 and g.month >= q - 370 and g.month < q and (not own or app.me() = any (g.people))));
  end loop;
  return jsonb_build_object('places', pl, 'rid', rid, 'quarter', q, 'first', first_, 'current', cur, 'to', case when b >= q then b end, 'edit', edit, 'roles', roles,
    'google', case when edit then (select coalesce(jsonb_agg(jsonb_build_object('month', mm::date, 'rating', g.rating, 'reviews', g.reviews, 'food', g.food, 'service', g.service, 'drinks', g.drinks) order by mm), '[]')
        from generate_series(q, least(q + interval '2 months', date_trunc('month', d)), interval '1 month') mm left join public.google_ratings g on g.restaurant_id = rid and g.month = mm::date) end);
end $$;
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
  if o.id is not null and o.goals = clean and not o.carried then return; end if;
  insert into public.goal_plans (restaurant_id, role, quarter, goals, set_by) values (p_rid, p_role, q, clean, app.me())
    on conflict (restaurant_id, role, quarter) do update set goals = excluded.goals, rev = goal_plans.rev + 1, set_by = excluded.set_by, set_at = now(), carried = false;
  select name into rn from public.restaurants where id = p_rid; per := 'Q' || extract(quarter from q) || ' ' || extract(year from q);
  foreach pid in array app.goal_people(p_rid, p_role) loop
    perform app.notify(pid, 'goals_set', p_rid::text || p_role || q, case when o.id is null then 'Your goals are set' else 'Your goals changed' end, format('%s, %s. Look at them and tap "I agree".', rn, per),
      case when o.id is null then 'Tvoji ciljevi su postavljeni' else 'Tvoji ciljevi su promenjeni' end, format('%s, %s. Pogledaj ih i dodirni „Slažem se“.', rn, per), '#/goals?r=' || p_rid || '&q=' || q || '&g=' || p_role);
  end loop;
end $$;
-- Count one restaurant for the month mth. A score is told once, the first time there is one.
create or replace function app.goals_count(rid uuid, mth date) returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q date := date_trunc('quarter', mth)::date; mend date := (mth + interval '1 month - 1 day')::date; x text; m jsonb; res jsonb; ppl uuid[]; pid uuid; fresh boolean; n int := 0; fin boolean := extract(month from mth)::int % 3 = 0; per text; f text; mon_en text; mon_sr text; b_en text; b_sr text;
begin
  mon_en := btrim(to_char(mth, 'TMMonth')); mon_sr := (array['januar', 'februar', 'mart', 'april', 'maj', 'jun', 'jul', 'avgust', 'septembar', 'oktobar', 'novembar', 'decembar'])[extract(month from mth)::int];
  per := 'Q' || extract(quarter from q) || ' ' || extract(year from q);
  m := app.goal_measures(rid, q, mend);
  foreach x in array array['mgr', 'head', 'sous', 'waiter', 'bar'] loop
    ppl := app.goal_held(rid, x, mend); fresh := not exists (select 1 from public.goal_results g where g.restaurant_id = rid and g.role = x and g.month = mth and g.score is not null);
    continue when cardinality(ppl) = 0 and cardinality(app.goal_people(rid, x)) = 0 and not exists (select 1 from public.goal_results g where g.restaurant_id = rid and g.role = x and g.month = mth);
    res := app.goal_score(x, app.goal_plan(rid, x, q), m);
    insert into public.goal_results (restaurant_id, role, month, score, res, people) values (rid, x, mth, (res ->> 'score')::numeric, res, ppl)
      on conflict (restaurant_id, role, month) do update set score = excluded.score, res = excluded.res, made_at = now();
    n := n + 1;
    continue when not fresh or res ->> 'score' is null;
    f := res ->> 'focus';
    b_en := case when (res ->> 'crit')::boolean then 'A critical audit failure is open past its deadline: look at it first.' when f is null then 'Everything is as desired.' else format('Look first at: %s.', app.goal_names(f, false)) end;
    b_sr := case when (res ->> 'crit')::boolean then 'Kritičan propust sa kontrole nije rešen u roku: prvo njega pogledaj.' when f is null then 'Sve je kako treba.' else format('Prvo pogledaj: %s.', app.goal_names(f, true)) end;
    foreach pid in array ppl loop
      continue when not pid = any (app.goal_people(rid, x));   -- no longer in the role: the page is closed for them
      perform app.notify(pid, 'goals_month', rid::text || x || mth, case when fin then 'Your score for ' || per || ' is ready' else 'Your goals after ' || mon_en end, b_en,
        case when fin then 'Tvoj rezultat za ' || per || ' je spreman' else 'Tvoji ciljevi: ' || mon_sr end, b_sr, '#/goals?r=' || rid || '&q=' || q || '&g=' || x);
    end loop;
  end loop;
  return n;
end $$;
create or replace function app.goals_daily() returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := app.business_day(); dom int := extract(day from app.business_day()); mth date := (date_trunc('month', app.business_day()) - interval '1 month')::date; q date := date_trunc('quarter', (date_trunc('month', app.business_day()) - interval '1 month'))::date;
  cur date := date_trunc('quarter', app.business_day())::date; r record; x text; pid uuid; n int := 0; mon_en text; mon_sr text; o public.goal_plans; per text := 'Q' || extract(quarter from app.business_day()) || ' ' || extract(year from app.business_day());
begin
  mon_en := btrim(to_char(mth, 'TMMonth')); mon_sr := (array['januar', 'februar', 'mart', 'april', 'maj', 'jun', 'jul', 'avgust', 'septembar', 'oktobar', 'novembar', 'decembar'])[extract(month from mth)::int];
  -- also a restaurant that has not opened yet: its team has its roles already
  perform app.goal_holders_mark(z.id) from public.restaurants z where z.active and z.kind = 'restaurant';
  for r in select z.id, z.name from public.restaurants z where z.active and z.kind = 'restaurant' and coalesce(z.opening_date, q) <= mth loop
    -- the Google numbers of last month, once, to Group HR; also when they were typed in before the month was over
    if dom between 1 and 4 and not exists (select 1 from public.google_ratings g where g.restaurant_id = r.id and g.month = mth and (g.set_at at time zone 'Europe/Belgrade')::date >= (mth + interval '1 month')::date) then
      for pid in select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'group_hr' and app.role_live(ra) loop
        continue when exists (select 1 from public.notifications y where y.person_id = pid and y.kind = 'goals_google' and y.ref = r.id::text || mth);
        perform app.notify(pid, 'goals_google', r.id::text || mth, 'Enter the Google reviews', format('%s, %s: the average and the number of new reviews, before the 5th.', r.name, mon_en), 'Unesi Google recenzije', format('%s, %s: prosek i broj novih recenzija, pre petog.', r.name, mon_sr), '#/goals?r=' || r.id || '&q=' || q);
      end loop;
    end if;
    -- a new quarter: the owners look at the goals once
    if d - cur between 0 and 6 and not exists (select 1 from public.goal_plans g where g.restaurant_id = r.id and g.quarter = cur and not g.carried) then
      for pid in select app.owner_ids(r.id) loop
        continue when exists (select 1 from public.notifications y where y.person_id = pid and y.kind = 'goals_new' and y.ref = r.id::text || cur);
        perform app.notify(pid, 'goals_new', r.id::text || cur, 'A new quarter: look at the goals', format('%s: the goals go on as they were. Change what you want and save them.', r.name), 'Nov kvartal: pogledaj ciljeve', format('%s: ciljevi važe kao do sada. Promeni šta želiš i sačuvaj.', r.name), '#/goals?r=' || r.id || '&q=' || cur);
      end loop;
    end if;
    -- a week later the goals of the last quarter go on, and each person can agree
    if d - cur >= 7 then
      foreach x in array array['mgr', 'head', 'sous', 'waiter', 'bar'] loop
        continue when cardinality(app.goal_people(r.id, x)) = 0 or exists (select 1 from public.goal_plans g where g.restaurant_id = r.id and g.role = x and g.quarter = cur);
        o := null; select * into o from public.goal_plans g where g.restaurant_id = r.id and g.role = x and g.quarter < cur order by g.quarter desc limit 1; continue when o.id is null;
        insert into public.goal_plans (restaurant_id, role, quarter, goals, set_by, carried) values (r.id, x, cur, app.goal_plan(r.id, x, cur), o.set_by, true) on conflict do nothing;
        foreach pid in array app.goal_people(r.id, x) loop
          perform app.notify(pid, 'goals_set', r.id::text || x || cur, 'Your goals go on', format('%s, %s: the same as last quarter. Look at them and tap "I agree".', r.name, per), 'Tvoji ciljevi važe i dalje', format('%s, %s: isti kao prošlog kvartala. Pogledaj ih i dodirni „Slažem se“.', r.name, per), '#/goals?r=' || r.id || '&q=' || cur || '&g=' || x);
        end loop;
      end loop;
    end if;
    continue when dom not between 5 and 15;
    n := n + app.goals_count(r.id, mth);
  end loop;
  return n;
end $$;
create or replace function public.save_google(p_rid uuid, p_month date, p_rating numeric, p_reviews int, p_food numeric default null, p_service numeric default null, p_drinks numeric default null) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare lm date := (date_trunc('month', app.business_day()) - interval '1 month')::date;
begin
  if app.goal_right(p_rid, 'mgr') is distinct from 'edit' then raise exception 'Owners and Group HR enter the Google reviews' using errcode = '42501'; end if;
  if p_month <> date_trunc('month', p_month)::date or p_month > app.business_day() then raise exception 'Choose a month that has started' using errcode = '22023'; end if;
  if exists (select 1 from public.goal_results g where g.restaurant_id = p_rid and g.month = (date_trunc('quarter', p_month) + interval '2 months')::date and app.business_day() > (date_trunc('quarter', p_month) + interval '3 months 14 days')::date) then
    raise exception 'This quarter is closed: its score no longer changes' using errcode = '22023'; end if;
  if p_reviews is null or p_reviews < 0 or p_reviews > 5000 or (p_reviews > 0 and (p_rating is null or p_rating not between 1 and 5)) or not coalesce(p_food between 0 and 100, true) or not coalesce(p_service between 0 and 100, true) or not coalesce(p_drinks between 0 and 100, true) then
    raise exception 'Check the numbers: the rating is 1 to 5, the shares 0 to 100' using errcode = '22023'; end if;
  insert into public.google_ratings (restaurant_id, month, rating, reviews, food, service, drinks, set_by) values (p_rid, p_month, case when p_reviews > 0 then p_rating end, p_reviews, p_food, p_service, p_drinks, app.me())
    on conflict (restaurant_id, month) do update set rating = excluded.rating, reviews = excluded.reviews, food = excluded.food, service = excluded.service, drinks = excluded.drinks, set_by = excluded.set_by, set_at = now();
  -- last month is counted already: count it again now, tomorrow may be too late
  if extract(day from app.business_day()) <= 15 and p_month between date_trunc('quarter', lm)::date and lm and exists (select 1 from public.goal_results g where g.restaurant_id = p_rid and g.month = lm) then perform app.goals_count(p_rid, lm); end if;
end $$;

-- A person's own data: the scores, the goals they agreed to and the roles. Why they left is only in the copy Group HR makes.
create or replace function app.goals_data_of(pid uuid) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select jsonb_build_object(
    'scores', (select coalesce(jsonb_agg(jsonb_build_object('restaurant', r.name, 'role', g.role, 'month', g.month, 'score', g.score, 'goals', g.res -> 'items') order by g.month), '[]') from public.goal_results g join public.restaurants r on r.id = g.restaurant_id where pid = any (g.people)),
    'agreed', (select coalesce(jsonb_agg(jsonb_build_object('restaurant', r.name, 'role', p.role, 'quarter', p.quarter, 'at', a.at) order by a.at), '[]') from public.goal_agreed a join public.goal_plans p on p.id = a.plan_id join public.restaurants r on r.id = p.restaurant_id where a.person_id = pid),
    'roles', (select coalesce(jsonb_agg(jsonb_build_object('restaurant', r.name, 'role', h.role, 'from', h.first_on, 'until', h.last_on) order by h.first_on), '[]') from public.goal_holders h join public.restaurants r on r.id = h.restaurant_id where h.person_id = pid)) $$;
do $$ declare d text; x record; begin
  for x in select * from (values
    ('public.my_data_more()', $a$|| jsonb_build_object('earlier_records', app.earlier_records(app.me()))$a$, $b$|| jsonb_build_object('earlier_records', app.earlier_records(app.me()), 'goals', app.goals_data_of(app.me()))$b$),
    ('public.person_export(uuid)', $a$|| jsonb_build_object('earlier_records', app.earlier_records(p_person))$a$,
      $b$|| jsonb_build_object('earlier_records', app.earlier_records(p_person), 'goals', app.goals_data_of(p_person), 'why_they_left', (select jsonb_build_object('reason', w.reason, 'at', w.set_at) from public.leaving_reasons w where w.person_id = p_person))$b$)) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.a in d) > 0 then execute replace(d, x.a, x.b); elsif position(x.b in d) = 0 then raise exception 'text not found in %', x.fn; end if;
  end loop;
end $$;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'app' and (p.proname like 'goal\_%' or p.proname like 'goals\_%') loop
    execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end $$;
notify pgrst, 'reload schema';
