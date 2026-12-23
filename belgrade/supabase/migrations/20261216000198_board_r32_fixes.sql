-- Board round 32 fixes (23 Dec). No rows are deleted.
-- H2 The delivery log depends on the line k05 of the kitchen opening list: it can no longer be removed or changed to Yes/No
--    (wording and limits stay editable). Where it is missing it is added back.
-- M3 Kitchen lists and Deliveries are open before the opening date (managers, and people with a shift or clock-in that day);
--    history and prints show the days that have entries. "Missed" still starts at the opening date.
-- M4 A refused delivery is also told to the managers whose department is the kitchen (the head chef).
-- M6 Test data: any pay, contract, clock-in, document, payslip or leave row of a real person, or a delivery or checklist
--    recorded by a real person who is not an owner or group HR, counts as real data.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000198'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000198 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- H2 ----------------------------------------------------------------------------------------------------------------
-- the line stays optional: it is answered by the day's deliveries, so it never blocks Finish
select pg_temp.patch('public.set_checklist_items(uuid,text,jsonb)'::regprocedure,
  $a$    out_ := out_ || it;
  end loop;$a$,
  $b$    if p_which = 'kitchen_opening' and iid = 'k05' and it ->> 'type' = 'number' then it := it || '{"optional": true}'::jsonb; end if;
    out_ := out_ || it;
  end loop;
  if p_which = 'kitchen_opening' and not exists (select 1 from jsonb_array_elements(out_) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') then
    raise exception 'The delivery temperature line stays: the delivery log needs it. You can change its wording and limits';
  end if;$b$);

-- Restore. A k05 changed to Yes/No keeps its question under a new id; the number line is added. A list already started
-- today gets the line too, so deliveries work at once.
do $$
declare t record; line jsonb := '{"id":"k05","type":"number","unit":"°C","min":-30,"max":5,"optional":true,"label":"Temperature of chilled goods received","label_sr":"Temperatura primljene hlađene robe"}';
begin
  for t in select id, fields from public.form_templates f where f.kind = 'checklist' and f.restaurant_id is not null and f.key = app.check_key('kitchen_opening', f.restaurant_id)
             and not exists (select 1 from jsonb_array_elements(f.fields) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') loop
    update public.form_templates set version = version + 1, updated_at = now(),
      fields = (select coalesce(jsonb_agg(case when o ->> 'id' = 'k05' then o || jsonb_build_object('id', 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10)) else o end order by n), '[]'::jsonb)
                  from jsonb_array_elements(t.fields) with ordinality x(o, n)) || line
     where id = t.id;
  end loop;
  update public.form_entries e set fields = e.fields || line
    from public.form_templates f
   where f.id = e.template_id and f.kind = 'checklist' and f.restaurant_id = e.restaurant_id and f.key = app.check_key('kitchen_opening', e.restaurant_id)
     and e.person_id is null and e.stage = app.business_day()::text
     and not exists (select 1 from jsonb_array_elements(e.fields) o where o ->> 'id' = 'k05');
end $$;

-- M3 ----------------------------------------------------------------------------------------------------------------
-- kitchen list keys start with k (kopen_, kclose_); "before_opening" lets the app leave these lists out of the to-do list
select pg_temp.patch('public.today_checklists()'::regprocedure,
  $a$and coalesce(r.opening_date, app.business_day()) <= app.business_day()$a$,
  $b$and (coalesce(r.opening_date, app.business_day()) <= app.business_day() or t.key like 'k%')$b$);
select pg_temp.patch('public.today_checklists()'::regprocedure,
  $a$'can_edit', app.can(r.id, 'hr_records', 2))$a$,
  $b$'can_edit', app.can(r.id, 'hr_records', 2),
      'before_opening', coalesce(r.opening_date > app.business_day(), false))$b$);

-- a list is never "Missed" before the opening date ("since" of each list), and earlier days show only when they hold something
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$'since', t.since, 'fields'$a$,
  $b$'since', greatest(t.since, (select o.opening_date from public.restaurants o where o.id = p_rid)), 'fields'$b$);
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$    from generate_series(greatest(m0, (select o.opening_date from public.restaurants o where o.id = p_rid), coalesce((select min(t.since) from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active), m0)),
                         least(m1, bd), interval '1 day') d;$a$,
  $b$    from generate_series(m0, least(m1, bd), interval '1 day') d
   where d::date >= greatest((select o.opening_date from public.restaurants o where o.id = p_rid), coalesce((select min(t.since) from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active), m0))
      or exists (select 1 from public.form_entries e join public.form_templates t on t.id = e.template_id
                  where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%'))
      or exists (select 1 from public.deliveries x where x.restaurant_id = p_rid and x.business_date = d::date);$b$);

-- M4 ----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.delivery_refused(uuid)'::regprocedure,
  $a$and dp.name !~* 'pastry|poslast'
  loop$a$,
  $b$and dp.name !~* 'pastry|poslast'
    union select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id join public.departments dp on dp.id = p.department_id
     where ra.restaurant_id = d.restaurant_id and ra.role::text = 'manager' and app.role_live(ra)
       and dp.restaurant_id = d.restaurant_id and dp.name ~* 'kitchen|kuhinj' and dp.name !~* 'pastry|poslast'
  loop$b$);

-- M6 ----------------------------------------------------------------------------------------------------------------
create or replace function app.td_real_data() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  with real_ as (select p.id from public.people p where not p.is_system and (p.email is null or p.email not like '%.invalid')),
  -- owners and group HR may try deliveries and checklists without it counting
  staff_ as (select id from real_ r where not exists (select 1 from public.role_assignments ra where ra.person_id = r.id and ra.restaurant_id is null
                                                        and ra.role::text in ('owner', 'ceo', 'group_hr') and app.role_live(ra)))
  select exists (select 1 from public.daily_closes c left join public.people p on p.id = c.closed_by
                  where p.email is null or p.email not like '%.invalid')
      or exists (select 1 from public.hours x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.shifts x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.pay_rates x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.pay_changes x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.contract_terms x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.clock_entries x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.hr_documents x join real_ r on r.id = x.person_id)   -- payslips are documents
      or exists (select 1 from public.requests x join real_ r on r.id = x.person_id)
      or exists (select 1 from public.deliveries x join staff_ s on s.id = x.recorded_by)
      or exists (select 1 from public.form_entries x join staff_ s on s.id in (x.started_by, x.filled_by, x.corrected_by) where x.kind = 'checklist')
$$;
revoke all on function app.td_real_data() from public, anon, authenticated;

commit;
