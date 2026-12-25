-- v243: smart audits, steps 1 and 2. Weak spots first, a short audit with its own score, last time next to the question,
-- a lasting fix when the same thing fails a third time, and honest scores for owners and group HR.
alter table public.form_entries add column if not exists is_short boolean not null default false;
alter table public.form_entries add column if not exists first_answer_at timestamptz;
alter table public.audit_fixes add column if not exists lasting jsonb;
comment on column public.form_entries.is_short is 'A short audit (about 18 questions): own score, never in rankings, trends or the Cup';
comment on column public.form_entries.first_answer_at is 'When the first answer of an audit was given, to tell a rushed audit';
comment on column public.audit_fixes.lasting is 'Lasting fixes chosen for a finding that keeps coming back: [{kind, at, by, what}]';

CREATE OR REPLACE FUNCTION public.audit_scores(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, key text, title text, audits integer, avg_score numeric, last_score numeric, last_at timestamp with time zone, self_check boolean, last_failed boolean, last_low boolean, crit_fails integer, rank_audits integer, rank_score numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select e.restaurant_id, t.key, t.title, count(*)::int, round(avg(e.score), 1),
         (array_agg(e.score order by e.filled_at desc))[1], max(e.filled_at), not coalesce(e.independent, false),
         (array_agg(e.crit_fail order by e.filled_at desc))[1], (array_agg(e.low_coverage order by e.filled_at desc))[1],
         count(*) filter (where e.crit_fail)::int, count(*) filter (where not e.low_coverage or e.crit_fail)::int,
         round(avg(case when e.crit_fail then 0 else e.score end) filter (where not e.low_coverage or e.crit_fail), 1)
    from public.form_entries e join public.form_templates t on t.id = e.template_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and not e.is_short
     and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor() or (app.is_group_chef() and app.chef_audit(t.key)))
   group by e.restaurant_id, t.key, t.title, not coalesce(e.independent, false)
$function$;

CREATE OR REPLACE FUNCTION public.audit_trend(p_months integer DEFAULT 6)
 RETURNS TABLE(restaurant_id uuid, restaurant text, key text, title text, title_sr text, month date, independent boolean, audits integer, avg_score numeric, crit_fails integer, low integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select e.restaurant_id, r.name, t.key, t.title, t.title_sr, date_trunc('month', e.filled_at at time zone 'Europe/Belgrade')::date,
         coalesce(e.independent, false), count(*)::int, round(avg(e.score), 1), count(*) filter (where e.crit_fail)::int,
         count(*) filter (where e.low_coverage)::int
    from public.form_entries e join public.form_templates t on t.id = e.template_id join public.restaurants r on r.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and not e.is_short
     and e.filled_at >= date_trunc('month', now()) - make_interval(months => least(greatest(p_months, 1), 24) - 1)
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor() or (app.is_group_chef() and app.chef_audit(t.key)))
   group by 1, 2, 3, 4, 5, 6, 7
   order by 2, 4, 6, 7
$function$;

CREATE OR REPLACE FUNCTION app.cup_calc(q0 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with q as (select q0 as a, (q0 + interval '3 months')::date - 1 as b),
  span as (select a, b, least(b, app.task_today()) as upto from q),
  ppl as (
    select p.id, p.restaurant_id, p.department_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active and r.kind = 'restaurant', span
     where not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= span.upto) and (p.start_date is null or p.start_date <= span.upto)
       and 2 * (select coalesce(sum(least(x.end_date, span.upto) - greatest(x.start_date, span.a) + 1), 0) from public.requests x
                 where x.person_id = p.id and x.status = 'approved' and x.kind <> 'swap' and x.start_date <= span.upto and x.end_date >= span.a) <= span.upto - span.a + 1),
  xp as (select l.person_id, sum(l.xp) as xp from public.xp_ledger l, q where l.source <> 'loyalty' and (l.at at time zone 'Europe/Belgrade')::date between q.a and q.b group by l.person_id),
  items as (
    select p.restaurant_id, exists (select 1 from public.sop_reads sr where sr.sop_id = s.id and sr.person_id = a.person_id and sr.version >= s.required_version) as done
      from public.sops s cross join lateral app.sop_audience(s) a join ppl p on p.id = a.person_id where s.status = 'published'
    union all
    select p.restaurant_id, app.item_done(i.t, i.id, p.id) from ppl p cross join lateral app.path_items(p.id) i where i.t <> 'sop'),
  tr as (select restaurant_id, round(100.0 * count(*) filter (where done) / count(*), 1) as pct from items group by restaurant_id),
  au as (select e.restaurant_id, round(avg(case when e.crit_fail then 0 else e.score end), 1) as score from public.form_entries e, q
          where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and not e.is_short and (not e.low_coverage or e.crit_fail)
            and (e.filled_at at time zone 'Europe/Belgrade')::date between q.a and q.b group by e.restaurant_id),
  per as (select p.restaurant_id, count(*) as people, round(avg(coalesce(xp.xp, 0)), 1) as xp_avg from ppl p left join xp on xp.person_id = p.id group by p.restaurant_id),
  part as (select per.restaurant_id, per.people, per.xp_avg, au.score as audit, tr.pct as training,
             case when max(per.xp_avg) over () > 0 then round(100.0 * per.xp_avg / max(per.xp_avg) over (), 1) else 0 end as xp_part
             from per left join au using (restaurant_id) left join tr using (restaurant_id)),
  res as (select part.*, r.name, app.cup_index(xp_part, audit, training) as idx,
                 case when part.people < 5 then 'people' when audit is null then 'audit' when training is null then 'training' end as why
            from part join public.restaurants r on r.id = part.restaurant_id),
  dep as (select lower(btrim(d.name)) as k, min(d.name) as department, p.restaurant_id, avg(coalesce(xp.xp, 0)) as a
            from ppl p join public.departments d on d.id = p.department_id left join xp on xp.person_id = p.id
           group by lower(btrim(d.name)), p.restaurant_id having count(*) >= 3),
  lead as (select distinct on (k) k, department, restaurant_id from dep where a > 0 order by k, a desc, restaurant_id)
  select jsonb_build_object(
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', restaurant_id, 'name', name, 'idx', idx, 'xp_avg', xp_avg, 'xp_part', xp_part, 'audit', audit,
                      'training', training, 'people', people, 'why', why) order by (why is null) desc, idx desc, name), '[]'::jsonb) from res),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('department', l.department, 'restaurant', r.name) order by l.department), '[]'::jsonb)
                from lead l join public.restaurants r on r.id = l.restaurant_id))
$function$;

CREATE OR REPLACE FUNCTION app.challenge_eval(cid uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c public.challenges; s record; t date := app.task_today(); won boolean := false; pid uuid; ver int := 0; pay boolean;
begin
  select * into c from public.challenges where id = cid for update;
  if c.id is null or c.status <> 'active' or t < c.starts_on then return; end if;
  -- one restaurant at a time: two challenges must not use the same thanks
  perform pg_advisory_xact_lock(hashtext('challenge:' || c.restaurant_id));
  s := app.challenge_state(c);
  if c.goal = 'audit_clean' then
    won := t > c.ends_on and not s.failed and exists (select 1 from public.form_entries e where e.restaurant_id = c.restaurant_id and e.kind = 'audit'
        and e.status = 'done' and e.voided_at is null and not e.is_short and (e.filled_at at time zone 'Europe/Belgrade' - interval '5 hours')::date between c.starts_on and c.ends_on
        and not exists (select 1 from public.challenge_uses u where u.kind = 'audit' and u.src = e.id::text));
  else
    won := t <= c.ends_on and s.total > 0 and s.done >= s.total;
  end if;
  if won then
    update public.challenges set status = 'won', done_at = now() where id = cid;
    if c.goal = 'thanks' then
      insert into public.challenge_uses (kind, src, challenge_id) select 'thanks', h.id::text, cid from public.thanks h
       where h.from_id = any (s.took) and h.at >= c.created_at and (h.at at time zone 'Europe/Belgrade' - interval '5 hours')::date between c.starts_on and c.ends_on on conflict do nothing;
    elsif c.goal = 'audit_clean' then
      insert into public.challenge_uses (kind, src, challenge_id) select 'audit', e.id::text, cid from public.form_entries e
       where e.restaurant_id = c.restaurant_id and e.kind = 'audit' and e.status = 'done' and (e.filled_at at time zone 'Europe/Belgrade' - interval '5 hours')::date between c.starts_on and c.ends_on
      on conflict do nothing;
    else
      ver := coalesce((select required_version from public.checks where id = c.ref), (select required_version from public.sops where id = c.ref), 0);
    end if;
    foreach pid in array s.took loop
      pay := pid is distinct from c.created_by and (select count(*) from public.xp_ledger l where l.person_id = pid and l.source = 'challenge'
               and date_trunc('month', l.at at time zone 'Europe/Belgrade') = date_trunc('month', now() at time zone 'Europe/Belgrade')) < 2;
      if pay and c.goal in ('check_all', 'sop_all') then
        insert into public.challenge_uses (kind, src, challenge_id) values ('item', pid || ':' || c.ref || ':' || ver, cid) on conflict do nothing;
        pay := found;
      end if;
      if pay then perform app.xp_give(pid, 'challenge', cid::text, 30); end if;
      perform app.notify(pid, 'challenge', cid::text, 'Your team did it', c.title, 'Tvoj tim je uspeo', c.title, '#/journey');
    end loop;
  elsif t > c.ends_on then
    update public.challenges set status = 'ended' where id = cid;
  end if;
end $function$;

CREATE OR REPLACE FUNCTION app.chef_watch()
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
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_en(d - 1)), string_agg(case when app.check_which(t.key) = 'kitchen_opening' then 'opening list' else 'closing list' end, ', ' order by t.key desc)),
             'Lista kuhinje nije završena',
             format('%s, %s: %s.', r.name, trim(trailing '.' from app.day_sr0(d - 1)), string_agg(case when app.check_which(t.key) = 'kitchen_opening' then 'lista za otvaranje' else 'lista za zatvaranje' end, ', ' order by t.key desc)),
             '#/checkhistory?r=' || r.id
        from public.restaurants r join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and d - 1 >= t.since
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

CREATE OR REPLACE FUNCTION public.audit_attention()
 RETURNS TABLE(kind text, restaurant_id uuid, n integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with ok as (select app.is_owner() or app.is_ceo() or app.is_group_hr() as y),
  rs as (select r.id from public.restaurants r, ok where (ok.y or app.owns(r.id)) and r.active and not app.is_head_office(r.id) and coalesce(r.opening_date, '-infinity') <= (now() at time zone 'Europe/Belgrade')::date
           and exists (select 1 from public.form_templates t where t.kind = 'audit' and t.active and (t.restaurant_id is null or t.restaurant_id = r.id)))
  select 'critical', e.restaurant_id, count(*)::int from public.form_entries e join rs on rs.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.crit_fail and e.filled_at >= now() - interval '7 days'
     and exists (select 1 from public.audit_fixes f where f.entry_id = e.id and f.severity = 'critical' and f.status not in ('done', 'cancelled')) group by 2
  union all
  select 'overdue', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.status = 'open' and ((f.severity = 'critical' and f.due_at < now()) or (f.severity = 'major' and f.due_at < now() - interval '7 days')) group by 2
  union all
  select 'repeat', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.is_repeat and f.status not in ('done', 'cancelled') group by 2
  union all
  select 'recurring', null::uuid, count(*)::int from app.audit_recurring_rows() x, ok where ok.y having count(*) > 0
  union all
  select 'stale', rs.id, 0 from rs where coalesce((select o.opening_date from public.restaurants o where o.id = rs.id), '-infinity') <= (now() at time zone 'Europe/Belgrade')::date - 60 and not exists (select 1 from public.form_entries e where e.restaurant_id = rs.id and e.kind = 'audit'
      and e.status = 'done' and e.voided_at is null and not e.is_short and e.independent and e.filled_at >= now() - interval '60 days')
$function$;

CREATE OR REPLACE FUNCTION public.group_chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d date := app.business_day(); r record; res jsonb := '[]'::jsonb; share numeric; deps uuid[];
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  for r in select x.id, x.name from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and (y.name ~* app.dept_re('kitchen') or y.name ~* app.dept_re('stewarding')));
    perform set_config('app.chef_day', 'on', true);
    select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
      cross join lateral (select sum(z.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[r.id]) z where z.department_id = any (deps)) l
     where c.restaurant_id = r.id and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
    perform set_config('app.chef_day', 'off', true);
    res := res || jsonb_build_object('id', r.id, 'name', r.name, 'share', share, 'safety', app.kitchen_safety(r.id),
      'head_chef', (select p.full_name from public.people p where p.restaurant_id = r.id and p.head_chef and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'audits', (select coalesce(jsonb_agg(jsonb_build_object('title', a.title, 'title_sr', a.title_sr, 'id', a.id, 'score', a.score, 'crit', a.crit_fail, 'low', a.low_coverage, 'at', a.filled_at) order by a.base), '[]'::jsonb)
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

CREATE OR REPLACE FUNCTION app.audit_make_actions(entry uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e public.form_entries;
begin
  select * into e from public.form_entries where id = entry;
  insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo, photos, severity, assignee, due_at, is_repeat, created_at)
  select e.id, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', e.answers ->> (f ->> 'id'),
         e.answers ->> (f ->> 'id' || '_note'), e.answers ->> (f ->> 'id' || '_photo'), e.answers -> (f ->> 'id' || '_more'), app.audit_severity(f),
         coalesce(app.try_uuid(e.answers ->> (f ->> 'id' || '_who')), case when app.chef_audit_entry(e.id) then app.dept_lead(e.restaurant_id, 'kitchen', app.task_today(), null) end,
                  app.audit_default_assignee(e.restaurant_id, e.filled_by)),
         app.audit_deadline(app.audit_severity(f), coalesce(e.filled_at, now())),
         (select count(*) filter (where l.a in ('no', 'partly')) >= 2 from (
             select x.answers ->> (f ->> 'id') as a from public.form_entries x
              where x.template_id = e.template_id and x.restaurant_id = e.restaurant_id and x.kind = 'audit' and x.status = 'done'
                and x.voided_at is null and x.answers ->> (f ->> 'id') in ('yes', 'partly', 'no') and x.filled_at <= e.filled_at and coalesce(x.independent, false) = coalesce(e.independent, false)
              order by x.filled_at desc limit 3) l),
         coalesce(e.filled_at, now())
  from jsonb_array_elements(e.fields) f
  where f ->> 'type' = 'check' and e.answers ->> (f ->> 'id') in ('partly', 'no')
  on conflict (entry_id, item_id) do nothing;
  update public.audit_fixes set first_due = due_at where entry_id = entry and first_due is null;
end $function$;

CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean DEFAULT true, base_rev integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; k text; missing text[] := '{}'; crit_na text[] := '{}';
        nophoto text[] := '{}'; noreason text[] := '{}'; res record; a record;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or e.person_id is not distinct from app.me()
     or not coalesce(case when e.kind = 'audit' then app.may_fill_audit(e.id)
                          else app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2) end, false) then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.kind = 'checklist' then raise exception 'Checklists are filled in on the checklist page' using errcode = '42501'; end if;
  if e.status = 'done' and e.kind = 'audit' then
    if finish and e.filled_by = app.me() and jsonb_strip_nulls(coalesce(ans, '{}'::jsonb)) @> e.answers then
      return jsonb_build_object('status', 'done', 'score', e.score, 'crit_fail', e.crit_fail, 'low_coverage', e.low_coverage, 'rev', e.rev);
    end if;
    raise exception 'This audit is already saved. Open it from Done audits' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if e.kind = 'audit' and base_rev is not null and base_rev <> e.rev then
    raise exception 'Someone else saved this audit since you opened it. Load it again: what you changed here is kept' using errcode = '40001';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    k := fld ->> 'id';
    v := ans -> k;
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(k, v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (k || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(k || '_note', x);
      end if;
      x := ans ->> (k || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') or not app.storage_has('audit-photos', x) then
          raise exception 'That photo does not belong to this audit';
        end if;
        clean := clean || jsonb_build_object(k || '_photo', x);
      end if;
      v := ans -> (k || '_more');
      if coalesce(jsonb_typeof(v), 'null') <> 'null' and v <> '[]'::jsonb then
        if jsonb_typeof(v) <> 'array' or jsonb_array_length(v) > 5 or not clean ? (k || '_photo') then raise exception 'At most 6 photos for one question' using errcode = '22023'; end if;
        for x in select t #>> '{}' from jsonb_array_elements(v) t loop
          if x is null or x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') or not app.storage_has('audit-photos', x) then
            raise exception 'That photo does not belong to this audit';
          end if;
        end loop;
        clean := clean || jsonb_build_object(k || '_more', v);
      end if;
      x := ans ->> (k || '_who');
      if coalesce(x, '') <> '' then
        if app.try_uuid(x) is null or not app.audit_assignable(app.try_uuid(x), e.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
        clean := clean || jsonb_build_object(k || '_who', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> k in ('na', 'partly')
         and length(coalesce(trim(clean ->> (k || '_note')), '')) < 5 then
        crit_na := crit_na || (fld ->> 'label');
      elsif clean ->> k = 'na' and length(coalesce(trim(clean ->> (k || '_note')), '')) < 3 then
        noreason := noreason || (fld ->> 'label');
      end if;
      if clean ->> k in ('no', 'partly') and coalesce((fld ->> 'photo_required')::boolean, false) and not clean ? (k || '_photo') then
        nophoto := nophoto || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and exists (select 1 from jsonb_array_elements(e.fields) f
                                              where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') then
    raise exception 'A critical item cannot be Not applicable. Answer Yes, Partly or No: %',
      (select string_agg(f ->> 'label', '; ') from jsonb_array_elements(e.fields) f
        where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Partly or Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit'
     and (select count(*) filter (where clean ->> (f ->> 'id') = 'na') * 2 > count(*) from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    raise exception 'More than half of the items are marked Not applicable. Answer the items that you checked' using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  if finish and e.kind = 'audit' and array_length(noreason, 1) > 0 then
    raise exception 'Say why it is not applicable: %', array_to_string(noreason[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(nophoto, 1) > 0 then
    raise exception 'A photo is needed for: %', array_to_string(nophoto[1:5], '; ') using errcode = '23514';
  end if;
  select * into res from app.audit_result(e.fields, clean);
  update public.form_entries
     set answers = clean, sections = res.sections, score = res.score, rev = rev + 1,
         crit_fail = coalesce(res.crit_fail, false), low_coverage = coalesce(res.low_coverage, false),
         independent = case when e.kind = 'audit' and finish then coalesce(e.independent, false) and app.audit_independent(app.me(), e.restaurant_id) else independent end,
         status = case when finish then 'done' else status end,
         first_answer_at = case when e.kind = 'audit' then coalesce(first_answer_at, least(now(), greatest(e.created_at,
           coalesce(case when ans ->> '_began' ~ '^20[0-9]{2}-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9][.0-9]*Z$' then (ans ->> '_began')::timestamptz end, now())))) end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a corrective action with a person and a deadline; one message per person.
  if finish and e.kind = 'audit' then
    perform app.audit_make_actions(entry);
    for a in select f.assignee, count(*) as n, (array_agg(f.label order by f.due_at))[1] as label, (array_agg(coalesce(f.label_sr, f.label) order by f.due_at))[1] as label_sr,
                    min(f.due_at) as due, (array_agg(f.id order by f.due_at))[1] as id
               from public.audit_fixes f where f.entry_id = entry group by f.assignee loop
      perform app.notify(a.assignee, 'audit_action', a.id::text,
        'Corrective action for you', format('%s%s. Deadline %s.', a.label, case when a.n > 1 then format(' and %s more', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
        'Korektivna mera za tebe', format('%s%s. Rok %s.', a.label_sr, case when a.n > 1 then format(' i još %s', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), app.action_url(a.assignee, e.restaurant_id));
    end loop;
    if res.crit_fail then
      perform app.tell_owners('audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kontrola nije prošla: kritičan propust',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id);
      -- that restaurant's managers hear it too, not only the owners
      perform app.notify(ra.person_id, 'audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kontrola nije prošla: kritičan propust',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id)
        from (select distinct g.person_id from public.role_assignments g where g.restaurant_id = e.restaurant_id and g.role::text in ('gm', 'manager') and app.role_live(g)) ra;
    end if;
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', res.score,
                            'crit_fail', coalesce(res.crit_fail, false), 'low_coverage', coalesce(res.low_coverage, false), 'rev', e.rev + 1);
end $function$;


-- who may start this audit here (the rule start_audit had)
create or replace function app.may_start_audit(tkey text, rid uuid) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(coalesce(app.can(rid, 'rota_edit', 2), false) or (coalesce(app.may_audit_outside(rid), false) and (app.owns(rid) or app.is_auditor() or app.chef_audit(tkey)))
          or exists (select 1 from app.lead_dept() l where l.rid = may_start_audit.rid and app.audit_base_key(tkey) = any (app.lead_keys())), false)
$$;

-- What this restaurant's audit should look at: every question that failed lately, waits for its fix, or was fixed and never checked since.
create or replace function app.audit_watch_rows(tid uuid, p_rid uuid)
returns table(id text, critical boolean, fails int, asked int, open boolean, late boolean, unchecked boolean, last_answer text, last_note text, last_photos jsonb, last_at timestamptz, last_fail timestamptz)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with it as (select f ->> 'id' as id, coalesce((f ->> 'critical')::boolean, false) as critical from public.form_templates t, jsonb_array_elements(t.fields) f
               where t.id = tid and f ->> 'type' = 'check' and not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', p_rid::text) = p_rid::text),
  h as (select it.id, e.answers ->> it.id as a, e.answers ->> (it.id || '_note') as note, e.answers ->> (it.id || '_photo') as photo, e.answers -> (it.id || '_more') as more, e.filled_at,
               row_number() over (partition by it.id order by e.filled_at desc) as n
          from it join public.form_entries e on e.template_id = tid and e.restaurant_id = p_rid and e.kind = 'audit' and e.status = 'done' and e.voided_at is null
           and e.filled_at > now() - interval '1 year' and e.answers ->> it.id in ('yes', 'partly', 'no')),
  g as (select h.id, count(*) filter (where n <= 4 and a <> 'yes')::int as fails, count(*) filter (where n <= 4)::int as asked, max(filled_at) filter (where a <> 'yes') as last_fail from h group by h.id),
  x as (select f.item_id, bool_or(f.status in ('open', 'verify')) as open, bool_or(f.status = 'open' and f.due_at < now()) as late, max(f.fixed_at) filter (where f.status = 'done') as fixed
          from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where e.template_id = tid and f.restaurant_id = p_rid and f.status <> 'cancelled'
           and f.created_at > now() - interval '1 year' group by f.item_id)
  select it.id, it.critical, coalesce(g.fails, 0), coalesce(g.asked, 0), coalesce(x.open, false), coalesce(x.late, false),
         coalesce(not x.open and x.fixed is not null and l.a <> 'yes', false), l.a, l.note,
         case when l.photo is not null then jsonb_build_array(l.photo) || coalesce(l.more, '[]'::jsonb) end, l.filled_at, g.last_fail
    from it left join g on g.id = it.id left join x on x.item_id = it.id left join h l on l.id = it.id and l.n = 1
$$;

create or replace function public.audit_watch(p_key text, p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare t public.form_templates; warm jsonb; nwarm int;
begin
  if not app.may_start_audit(p_key, p_rid) then raise exception 'Only the restaurant''s managers do audits' using errcode = '42501'; end if;
  select * into t from public.form_templates x where x.key = p_key and x.kind = 'audit' and x.active and (x.restaurant_id is null or x.restaurant_id = p_rid);
  if t.id is null then return jsonb_build_object('items', '[]'::jsonb, 'warm', '[]'::jsonb, 'questions', 0); end if;
  -- readings out of range in the daily checklists of the last 7 days: the kitchen's for a kitchen audit, the others for the rest
  select coalesce(jsonb_agg(jsonb_build_object('label', y.label, 'label_sr', y.label_sr, 'n', y.n) order by y.n desc), '[]'::jsonb), coalesce(sum(y.n), 0)::int into warm, nwarm from (
    select f ->> 'label' as label, max(f ->> 'label_sr') as label_sr, count(distinct e.stage)::int as n
      from public.form_entries e join public.form_templates c on c.id = e.template_id, jsonb_array_elements(e.fields) f
     where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.created_at > now() - interval '8 days'
       and (app.check_which(c.key) like 'kitchen%') = app.chef_audit(p_key) and f ->> 'type' = 'number' and e.answers ->> (f ->> 'id') ~ '^-?[0-9]+([.][0-9]+)?$'
       and (coalesce((e.answers ->> (f ->> 'id'))::numeric < (f ->> 'min')::numeric, false) or coalesce((e.answers ->> (f ->> 'id'))::numeric > (f ->> 'max')::numeric, false))
     group by f ->> 'label' order by 3 desc limit 3) y;
  return jsonb_build_object('warm', warm,
    'questions', (select count(*) from app.audit_watch_rows(t.id, p_rid)),
    'items', (select coalesce(jsonb_agg(to_jsonb(w) || jsonb_build_object('label', f.f ->> 'label', 'label_sr', f.f ->> 'label_sr')
                       order by w.late desc, w.fails * 4 + w.open::int * 3 + w.unchecked::int * 3 + w.critical::int * 2 desc, w.last_fail desc nulls last), '[]'::jsonb)
                from app.audit_watch_rows(t.id, p_rid) w cross join lateral (select f from jsonb_array_elements(t.fields) f where f ->> 'id' = w.id limit 1) f
               where w.fails > 0 or w.open or w.unchecked));
end $$;

-- One way to start an audit; a short one asks the critical questions, the weak spots (up to 6) and at least 3 surprises, 18 in all when it can.
create or replace function app.audit_start(tkey text, rid uuid, short boolean) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare t public.form_templates; eid uuid; ind boolean; flds jsonb; pick text[];
begin
  if not app.may_start_audit(tkey, rid) then raise exception 'Only the restaurant''s managers do audits' using errcode = '42501'; end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid);
  if t.id is null or app.is_head_office(rid) then raise exception 'This audit is not set up for this restaurant'; end if;
  ind := app.audit_independent(app.me(), rid);
  -- two people tapping at once get the same open form
  perform pg_advisory_xact_lock(hashtext('audit:' || t.id::text || rid::text));
  select id into eid from public.form_entries where template_id = t.id and restaurant_id = rid and status = 'open' and is_short = short
     and coalesce(independent, false) = ind and (not ind or started_by = app.me()) order by created_at desc limit 1;
  if eid is not null then return eid; end if;
  select jsonb_agg(f order by o) into flds from jsonb_array_elements(t.fields) with ordinality x(f, o)
   where not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', rid::text) = rid::text;
  if short then
    if (select count(*) from jsonb_array_elements(flds) f where f ->> 'type' = 'check') < 28 then raise exception 'This audit is short already' using errcode = '22023'; end if;
    with w as (select * from app.audit_watch_rows(t.id, rid)),
    c as (select id from w where critical),
    k as (select id from w where not critical and (fails > 0 or open or unchecked) order by late desc, fails * 4 + open::int * 3 + unchecked::int * 3 desc, last_fail desc nulls last limit 6),
    b as (select id from c union select id from k),
    s as (select id from w where id not in (select id from b) order by random() limit greatest(3, 18 - (select count(*) from b)))
    select array_agg(id) into pick from (select id from b union all select id from s) z;
    select jsonb_agg(f order by o) into flds from jsonb_array_elements(flds) with ordinality x(f, o) where f ->> 'type' <> 'check' or f ->> 'id' = any (pick);
  end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by, independent, is_short)
  values (t.id, t.version, flds, rid, to_char(clock_timestamp() at time zone 'Europe/Belgrade', 'YYYY-MM-DD HH24:MI:SS.US'),
          (now() at time zone 'Europe/Belgrade')::date, 'audit', app.me(), ind, short)
  returning id into eid;
  return eid;
end $$;
create or replace function public.start_audit(tkey text, rid uuid) returns uuid
language sql security definer set search_path to 'public', 'pg_temp' as $$ select app.audit_start(tkey, rid, false) $$;
create or replace function public.start_short_audit(tkey text, rid uuid) returns uuid
language sql security definer set search_path to 'public', 'pg_temp' as $$ select app.audit_start(tkey, rid, true) $$;

-- Open findings that came back: how often in half a year, which lasting fixes were chosen before, and what this person may choose now.
create or replace function public.audit_repeats(p_rid uuid) returns table(fix_id uuid, times int, before jsonb, may text[])
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with f as (select x.*, app.audit_base_key(t.key) as base from public.audit_fixes x join public.form_entries e on e.id = x.entry_id join public.form_templates t on t.id = e.template_id
              where x.restaurant_id = p_rid and x.status <> 'cancelled' and x.created_at > now() - interval '180 days'),
  o as (select f.*, (select count(*)::int from f g where g.base = f.base and g.item_id = f.item_id and g.created_at <= f.created_at) as times,
               (select jsonb_agg(l order by l ->> 'at') from f g, jsonb_array_elements(g.lasting) l where g.base = f.base and g.item_id = f.item_id and g.created_at < f.created_at) as before
          from f where f.status in ('open', 'verify'))
  select o.id, o.times, o.before,
         array_remove(array[
           case when case when app.chef_audit(o.base) and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef() else app.can(p_rid, 'hr_records', 2) end then 'checklist' end,
           case when app.task_level(app.me(), p_rid) in (2, 3) then 'weekly' end,
           case when app.manages(p_rid) or app.is_group_hr() or app.is_owner() then 'reread' end,
           case when app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid) then 'repair' end], null)
    from o where o.times >= 3 and app.me() is not null and app.strong_session()
     and (app.audit_manages(p_rid) or app.is_group_hr() or app.runs_kitchen_fix(o.entry_id, p_rid))
$$;

-- The lasting fix that was chosen. A checklist line and a repeating task are made here; a procedure or a repair by its own function first.
create or replace function public.audit_lasting(p_fix uuid, p_kind text, p_where text default null) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare a public.audit_fixes; k text; items jsonb; sr text; what text;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select t.key into k from public.form_entries e join public.form_templates t on t.id = e.template_id where e.id = a.entry_id;
  if a.id is null or a.status in ('done', 'cancelled') or p_kind is null
     or not exists (select 1 from public.audit_repeats(a.restaurant_id) r where r.fix_id = p_fix and p_kind = any (r.may)) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  sr := coalesce(nullif(a.label_sr, ''), a.label);
  if p_kind = 'checklist' then
    if (p_where like 'kitchen%') is distinct from app.chef_audit(k) then raise exception 'Choose a checklist' using errcode = '22023'; end if;
    select fields into items from public.form_templates where kind = 'checklist' and restaurant_id = a.restaurant_id and key = app.check_key(p_where, a.restaurant_id);
    if items is null then raise exception 'This checklist is not set up for this restaurant' using errcode = '22023'; end if;
    if exists (select 1 from jsonb_array_elements(items) i where i ->> 'label' = left(a.label, 200)) then raise exception 'This line is on the checklist already' using errcode = '22023'; end if;
    perform public.set_checklist_items(a.restaurant_id, p_where, items || jsonb_build_object('type', 'yesno', 'label', left(a.label, 200), 'label_sr', left(sr, 200)));
    what := p_where;
  elsif p_kind = 'weekly' then
    if p_where !~ '^[1-7]$' then raise exception 'Choose when it repeats' using errcode = '22023'; end if;
    perform public.save_task_template(jsonb_build_object('restaurant_id', a.restaurant_id, 'title', left('Check: ' || a.label, 120), 'title_sr', left('Proveri: ' || sr, 120),
      'rule', case when app.chef_audit(k) then 'head_chef' when app.audit_base_key(k) = 'audit_bar' then 'bar_lead' else 'mod' end,
      'dept', case when app.chef_audit(k) then 'kitchen' when app.audit_base_key(k) = 'audit_bar' then 'bar' else 'floor' end,
      'sched', 'weekly', 'weekdays', jsonb_build_array(p_where::int), 'needs_photo', true));
    what := p_where;
  end if;
  update public.audit_fixes set lasting = coalesce(lasting, '[]'::jsonb) || jsonb_build_object('kind', p_kind, 'what', what, 'at', now(), 'by', (select full_name from public.people where id = app.me())) where id = p_fix;
end $$;

-- For owners and group HR: a self-assessment far above the independent audit, and an audit answered faster than anyone can look.
create or replace function public.audit_honest() returns table(kind text, entry_id uuid, restaurant_id uuid, restaurant text, title text, title_sr text, self_score numeric, ind_score numeric, ind_failed boolean, minutes int, questions int, at timestamptz)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with rs as (select r.id, r.name from public.restaurants r where r.active and app.strong_session() and (app.is_group_hr() or app.is_ceo() or app.owns(r.id)) and not app.is_head_office(r.id)),
  d as (select e.*, t.title as tt, t.title_sr as ts, rs.name as rn, row_number() over (partition by e.restaurant_id, e.template_id, coalesce(e.independent, false) order by e.filled_at desc) as n
          from public.form_entries e join rs on rs.id = e.restaurant_id join public.form_templates t on t.id = e.template_id
         where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and not e.is_short and e.score is not null and e.filled_at > now() - interval '60 days')
  select 'gap', s.id, s.restaurant_id, s.rn, s.tt, s.ts, s.score, i.score, i.crit_fail, null::int, null::int, s.filled_at
    from d s join d i on i.restaurant_id = s.restaurant_id and i.template_id = s.template_id and i.independent and i.n = 1
   where not coalesce(s.independent, false) and s.n = 1 and (s.score - i.score >= 10 or (i.crit_fail and not s.crit_fail))
  union all
  select 'fast', e.id, e.restaurant_id, rs.name, t.title, t.title_sr, null, null, null, greatest(1, round(extract(epoch from e.filled_at - e.first_answer_at) / 60))::int, c.n, e.filled_at
    from public.form_entries e join rs on rs.id = e.restaurant_id join public.form_templates t on t.id = e.template_id
    cross join lateral (select count(*)::int as n from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') c
   where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.filled_at > now() - interval '30 days' and e.first_answer_at is not null and c.n >= 10
     and extract(epoch from e.filled_at - e.first_answer_at) < 4 * c.n
   order by 12 desc
$$;

revoke all on function public.audit_watch(text, uuid), public.start_short_audit(text, uuid), public.audit_repeats(uuid), public.audit_lasting(uuid, text, text), public.audit_honest() from public, anon;
grant execute on function public.audit_watch(text, uuid), public.start_short_audit(text, uuid), public.audit_repeats(uuid), public.audit_lasting(uuid, text, text), public.audit_honest() to authenticated;
revoke all on function app.may_start_audit(text, uuid), app.audit_watch_rows(uuid, uuid), app.audit_start(text, uuid, boolean) from public, anon, authenticated;
