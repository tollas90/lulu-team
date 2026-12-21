-- DEMO DATA ONLY: audits (migration 167). Three months of self-assessments and independent audits at Bottega and Miya,
-- with one open critical failure, one verified corrective action, one repeat failure and one recurring problem.
-- Adds rows only; deletes nothing; safe to run again. Test people only (email ending .invalid): load test_data.sql and
-- test_data_miya.sql first. The test GM of each restaurant gets "cross-restaurant auditor" for the other one.
-- Demo audits carry no photo files.
begin;

create temp table demo_who on commit drop as
select r.id as rid, r.code,
       (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
         where ra.restaurant_id = r.id and ra.role = 'gm' and p.email like '%.invalid' and p.end_date is null order by p.full_name limit 1) as gm,
       (select p.id from public.people p where p.restaurant_id = r.id and p.email like '%.invalid' and p.end_date is null
         and not exists (select 1 from public.role_assignments x where x.person_id = p.id and x.role in ('gm', 'manager')) order by p.full_name limit 1) as cook
  from public.restaurants r where r.code in ('BOTTEGA-GAL', 'MIYA-GAL');

do $$ begin
  if (select count(*) from demo_who where gm is not null and cook is not null) <> 2 then
    raise exception 'Load test_data.sql and test_data_miya.sql first (a test GM and test staff at Bottega and Miya)';
  end if;
end $$;

insert into public.audit_auditors (person_id, reason) select gm, 'Demo: audits the sister restaurant' from demo_who
on conflict (person_id) do nothing;

-- one finished audit, days_ago days back; "fails" is {"item": "no" | "partly"}
create function pg_temp.demo_audit(tag text, tkey text, place text, indep boolean, days_ago int, fails jsonb default '{}', remark text default null) returns void
language plpgsql as $$
declare t public.form_templates; w record; o record; eid uuid; flds jsonb; ans jsonb; ts timestamptz; res record;
begin
  select * into w from demo_who where code = place;
  select * into o from demo_who where code <> place;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and (restaurant_id is null or restaurant_id = w.rid);
  if t.id is null or exists (select 1 from public.form_entries where template_id = t.id and restaurant_id = w.rid and stage = 'demo-' || tag) then return; end if;
  select jsonb_agg(f order by n) into flds from jsonb_array_elements(t.fields) with ordinality x(f, n) where not coalesce((f ->> 'retired')::boolean, false);
  select jsonb_object_agg(f ->> 'id', coalesce(fails ->> (f ->> 'id'), 'yes')) into ans from jsonb_array_elements(flds) f where f ->> 'type' = 'check';
  ans := ans || coalesce((select jsonb_object_agg(key || '_note', coalesce(remark, 'Seen on the walk-through')) from jsonb_each(fails)), '{}'::jsonb);
  ts := ((current_date - days_ago) + time '11:00') at time zone 'Europe/Belgrade';
  select * into res from app.audit_result(flds, ans);
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, status, answers, sections, score,
                                   crit_fail, low_coverage, independent, started_by, filled_by, filled_at, created_at)
  values (t.id, t.version, flds, w.rid, 'demo-' || tag, current_date - days_ago, 'audit', 'done', ans, res.sections, res.score,
          res.crit_fail, res.low_coverage, indep, case when indep then o.gm else w.gm end, case when indep then o.gm else w.gm end, ts, ts)
  returning id into eid;
  perform app.audit_make_actions(eid);
  -- older actions were done in time; critical ones were checked by the other GM (or the restaurant's own GM for a self-assessment)
  update public.audit_fixes a set status = 'done', fixed_by = w.cook, assignee = w.cook, fixed_at = least(a.due_at - interval '2 hours', now()),
         fix_note = 'Done and shown to the team',
         verified_by = case when a.severity = 'critical' then case when indep then o.gm else w.gm end end,
         verified_at = case when a.severity = 'critical' then least(a.due_at - interval '1 hour', now()) end
   where a.entry_id = eid;
end $$;

-- oldest first, so repeats are counted as they would have been
select pg_temp.demo_audit('clean-i1', 'audit_clean', 'BOTTEGA-GAL', true, 84);
select pg_temp.demo_audit('clean-i1', 'audit_clean', 'MIYA-GAL', true, 83, '{"c04": "partly"}');
select pg_temp.demo_audit('clean-s1', 'audit_clean', 'BOTTEGA-GAL', false, 80);
select pg_temp.demo_audit('clean-s1', 'audit_clean', 'MIYA-GAL', false, 79);
select pg_temp.demo_audit('foh-i1', 'audit_foh', 'BOTTEGA-GAL', true, 76, '{"f12": "partly"}');
select pg_temp.demo_audit('foh-i1', 'audit_foh', 'MIYA-GAL', true, 75);
select pg_temp.demo_audit('kitchen-s1', 'audit_kitchen', 'BOTTEGA-GAL', false, 70, '{"k08": "partly"}');
select pg_temp.demo_audit('bar-i1', 'audit_bar', 'BOTTEGA-GAL', true, 66);
select pg_temp.demo_audit('open-s1', 'audit_openclose', 'BOTTEGA-GAL', false, 62);
select pg_temp.demo_audit('open-s1', 'audit_openclose', 'MIYA-GAL', false, 61, '{"o10": "partly"}');
select pg_temp.demo_audit('clean-i2', 'audit_clean', 'BOTTEGA-GAL', true, 52, '{"c01": "partly"}', 'Crumbs under the banquettes');
select pg_temp.demo_audit('clean-i2', 'audit_clean', 'MIYA-GAL', true, 51);
select pg_temp.demo_audit('kitchen-i2', 'audit_kitchen', 'BOTTEGA-GAL', true, 45, '{"k41": "no"}', 'Tray of sauce without the out-of-use mark');  -- critical, later verified
select pg_temp.demo_audit('foh-s2', 'audit_foh', 'BOTTEGA-GAL', false, 44);
select pg_temp.demo_audit('foh-s2', 'audit_foh', 'MIYA-GAL', false, 43);
select pg_temp.demo_audit('clean-s2', 'audit_clean', 'BOTTEGA-GAL', false, 38);
select pg_temp.demo_audit('clean-s2', 'audit_clean', 'MIYA-GAL', false, 37);
select pg_temp.demo_audit('foh-i2', 'audit_foh', 'BOTTEGA-GAL', true, 30);
select pg_temp.demo_audit('foh-i2', 'audit_foh', 'MIYA-GAL', true, 29, '{"f08": "partly"}');
select pg_temp.demo_audit('open-i2', 'audit_openclose', 'MIYA-GAL', true, 24);
select pg_temp.demo_audit('clean-i3', 'audit_clean', 'MIYA-GAL', true, 16, '{"c01": "partly"}', 'Floor by the terrace door not swept');  -- recurring with Bottega
select pg_temp.demo_audit('bar-s3', 'audit_bar', 'BOTTEGA-GAL', false, 12);
select pg_temp.demo_audit('clean-i3', 'audit_clean', 'BOTTEGA-GAL', true, 9, '{"c01": "no"}', 'Floor behind the host desk dirty again');  -- repeat
select pg_temp.demo_audit('open-i3', 'audit_openclose', 'BOTTEGA-GAL', true, 8);
select pg_temp.demo_audit('foh-s3', 'audit_foh', 'BOTTEGA-GAL', false, 6);
select pg_temp.demo_audit('foh-s3', 'audit_foh', 'MIYA-GAL', false, 5);
select pg_temp.demo_audit('clean-s3', 'audit_clean', 'BOTTEGA-GAL', false, 4);
select pg_temp.demo_audit('clean-i4', 'audit_clean', 'MIYA-GAL', true, 2, '{"c06": "no"}', 'Ladies'' toilet not cleaned after the lunch rush');  -- critical, open

-- the two that are still open: the repeat at Bottega and the critical one at Miya (to the GM, not yet due)
update public.audit_fixes a set status = 'open', fixed_by = null, fixed_at = null, fix_note = null, verified_by = null, verified_at = null,
       assignee = w.gm, due_at = case when a.item_id = 'c06' then now() + interval '20 hours' else now() + interval '4 days' end
  from public.form_entries e, demo_who w
 where e.id = a.entry_id and w.rid = e.restaurant_id and a.status = 'done' and a.verify_note is null
   and ((e.stage = 'demo-clean-i3' and w.code = 'BOTTEGA-GAL' and a.item_id = 'c01') or (e.stage = 'demo-clean-i4' and w.code = 'MIYA-GAL' and a.item_id = 'c06'))
   and e.filled_at > now() - interval '30 days' and a.fix_note = 'Done and shown to the team';

select (select count(*) from public.form_entries where stage like 'demo-%') audits,
       (select count(*) from public.audit_fixes where status <> 'done') open_actions,
       (select count(*) from public.audit_fixes where verified_by is not null) verified,
       (select count(*) from public.audit_fixes where is_repeat) repeats,
       (select count(*) from app.audit_recurring_rows()) recurring;
commit;
