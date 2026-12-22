-- Fresh board round 6 fixes (22 Dec).
-- G1 Hours: any change by a person to a clocked row is a change by hand (never "clean", not confirmed by who changed it).
-- G2 Checklists: an out-of-range reading opens a food safety issue and tells managers; compliance view shows all four lists.
-- G3 Audits: independent findings verified by the auditor or an owner with a photo where flagged; verifiers are told;
--    deadlines move with a reason and history; repeats per audit kind; owners hear about critical failures and overdue ones;
--    two people on one audit no longer overwrite each other; finishing twice is harmless; staff can upload the fix photo.
-- G4 Department lead: rota warnings, own-shift and long-hours limits; kitchen audits, checklist history and certificates.
-- G5 Doctor's note uploaded by the person counts only once group HR or the GM accepted it.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000168'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000168 is older than one already applied: running it again would undo later fixes';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'audit_fixes' and column_name = 'due_history') then
    raise exception 'Migration 20261216000168 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- G1 hours --------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  $a$covered := tg_op = 'UPDATE' and not old.hand_made$a$,
  $b$covered := false and tg_op = 'UPDATE' and not old.hand_made$b$);
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  $a$  -- I4: the home GM hears about hours booked at another restaurant$a$,
  $b$  if tg_op = 'UPDATE' and old.confirmed_by is null and old.clock_in is not null and times_changed and new.hand_made then
    perform app.notify(new.person_id, 'hours_changed', new.id::text || ':c' || extract(epoch from now())::bigint,
      'Your clocked hours were changed', format('%s: now %s–%s, break %s min. Open My hours and ask to fix if it is wrong.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI'), new.break_min),
      'Tvoji otkucani sati su promenjeni', format('%s: sada %s–%s, pauza %s min. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI'), new.break_min),
      '#/myhours');
  end if;
  -- I4: the home GM hears about hours booked at another restaurant$b$);

-- G2 checklists ---------------------------------------------------------------------------------------------------------
alter table public.ops_issues add column if not exists title_sr text check (length(title_sr) <= 120);
select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure, $a$'kind', i.kind, 'title', i.title,$a$, $b$'kind', i.kind, 'title', i.title, 'title_sr', i.title_sr,$b$);
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$o.injury or (o.urgent and o.kind = 'maintenance') as injury$a$,
  $b$o.injury or (o.urgent and (o.kind = 'maintenance' or o.category = 'food_safety')) as injury$b$);

-- One issue per reading and day, whoever saves it; the managers of the restaurant and the shift leads are told.
create or replace function app.checklist_alert(entry uuid, f jsonb, val text, note text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; key uuid := md5(entry::text || (f ->> 'id'))::uuid; iid uuid; rn text; u text := coalesce(f ->> 'unit', '');
begin
  select * into e from public.form_entries where id = entry;
  if exists (select 1 from public.ops_issues o where o.client_key = key) then return; end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key)
  values (e.restaurant_id, 'incident',
          left(format('Out of range: %s %s %s', f ->> 'label', val, u), 120),
          left(format('Van granica: %s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), val, u), 120),
          nullif(note, ''), app.me(), 'food_safety', true, key)
  on conflict do nothing returning id into iid;
  if iid is null then return; end if;
  select name into rn from public.restaurants where id = e.restaurant_id;
  perform app.notify(x.pid, 'checklist_out', iid::text, 'Reading out of range', rn || ': open the app and act now',
      'Vrednost van granica', rn || ': otvori aplikaciju i reaguj odmah', '#/issues?r=' || e.restaurant_id)
    from (select ra.person_id as pid from public.role_assignments ra
           where ra.restaurant_id = e.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)
          union select p.id from public.people p where p.restaurant_id = e.restaurant_id and p.shift_lead) x;
end $$;
revoke all on function app.checklist_alert(uuid, jsonb, text, text) from public, anon, authenticated;
select pg_temp.patch('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure,
  $a$   where id = e.id;
  return jsonb_build_object$a$,
  $b$   where id = e.id;
  -- G2: a bad reading is acted on: once it has its note, or at the finish
  for f in select * from jsonb_array_elements(e.fields) loop
    k := f ->> 'id';
    if f ->> 'type' = 'number' and clean ? k
       and (coalesce((clean ->> k)::numeric < (f ->> 'min')::numeric, false) or coalesce((clean ->> k)::numeric > (f ->> 'max')::numeric, false))
       and (p_finish or e.status = 'done' or length(coalesce(clean ->> (k || '_note'), '')) >= 2) then
      perform app.checklist_alert(e.id, f, clean ->> k, clean ->> (k || '_note'));
    end if;
  end loop;
  return jsonb_build_object$b$);

-- The daily checklists for the opening and closing audit: all four lists, readings, out of range.
drop function public.checklist_days(uuid, int);
create function public.checklist_days(p_rid uuid, p_days int default 14)
returns table (day date, which text, done boolean, at timestamptz, by_name text, noes int, items int, out_of_range int, readings jsonb)
language sql stable security definer set search_path = public, pg_temp as $$
  select d::date, w.which, coalesce(e.status = 'done', false), e.filled_at, p.full_name,
         (select count(*)::int from jsonb_array_elements(e.fields) f where e.answers ->> (f ->> 'id') = 'no'),
         jsonb_array_length(coalesce(e.fields, t.fields)), r.bad, r.list
    from generate_series(app.business_day() - least(greatest(p_days, 1), 60), app.business_day() - 1, interval '1 day') d
    cross join (values ('opening', 1), ('kitchen_opening', 2), ('closing', 3), ('kitchen_closing', 4)) w(which, o)
    join public.form_templates t on t.key = app.check_key(w.which, p_rid) and t.restaurant_id = p_rid and t.active and d::date >= t.since
    left join public.form_entries e on e.template_id = t.id and e.restaurant_id = p_rid and e.person_id is null and e.stage = d::date::text
    left join public.people p on p.id = e.filled_by
    cross join lateral (
      select count(*) filter (where x.bad)::int as bad,
             jsonb_agg(jsonb_build_object('label', x.f ->> 'label', 'label_sr', x.f ->> 'label_sr', 'v', x.v, 'unit', x.f ->> 'unit', 'bad', x.bad)) as list
        from (select f, e.answers ->> (f ->> 'id') as v,
                     coalesce((e.answers ->> (f ->> 'id'))::numeric < (f ->> 'min')::numeric, false)
                       or coalesce((e.answers ->> (f ->> 'id'))::numeric > (f ->> 'max')::numeric, false) as bad
                from jsonb_array_elements(e.fields) f where f ->> 'type' = 'number' and e.answers ? (f ->> 'id')) x) r
   where app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.can(p_rid, 'control_centre', 1), false)
                                   or coalesce(app.may_audit_outside(p_rid), false))
   order by 1 desc, w.o
$$;
revoke all on function public.checklist_days(uuid, int) from public, anon;
grant execute on function public.checklist_days(uuid, int) to authenticated;

-- G4 department lead: which audits their department runs -----------------------------------------------------------------
create or replace function app.lead_keys() returns text[]
language sql stable security definer set search_path = public, pg_temp as $$
  select case when d.name ~* 'pastry|poslast' then array['audit_pastry']
              when d.name ~* 'kitchen|kuhinj' then array['audit_kitchen', 'audit_pastry']
              when d.name ~* '(^|\s)(bar|šank)' then array['audit_bar'] end
    from app.lead_dept() l join public.departments d on d.id = l.dep
$$;
revoke all on function app.lead_keys() from public, anon, authenticated;
create or replace function app.lead_audit(rid uuid, tid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select l.rid = lead_audit.rid and t.key = any (app.lead_keys())
                     from app.lead_dept() l, public.form_templates t where t.id = tid and t.kind = 'audit'), false)
$$;
revoke all on function app.lead_audit(uuid, uuid) from public, anon;
grant execute on function app.lead_audit(uuid, uuid) to authenticated;
create or replace function app.lead_audit_entry(entry uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select not coalesce(e.independent, false) and app.lead_audit(e.restaurant_id, e.template_id)
                     from public.form_entries e where e.id = entry and e.kind = 'audit'), false)
$$;
revoke all on function app.lead_audit_entry(uuid) from public, anon;
grant execute on function app.lead_audit_entry(uuid) to authenticated;
create or replace function app.lead_kitchen(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select l.rid = lead_kitchen.rid and 'audit_kitchen' = any (app.lead_keys()) from app.lead_dept() l), false)
$$;
revoke all on function app.lead_kitchen(uuid) from public, anon, authenticated;

drop policy form_entries_sel_audit on public.form_entries;
create policy form_entries_sel_audit on public.form_entries for select to authenticated
  using (kind = 'audit' and (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1)
                             or started_by = app.me() or app.is_auditor()
                             or (not coalesce(independent, false) and app.lead_audit(restaurant_id, template_id))));
drop policy audit_fixes_sel on public.audit_fixes;
create policy audit_fixes_sel on public.audit_fixes for select to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1) or app.can(restaurant_id, 'hr_records', 2)
         or assignee = app.me() or app.is_auditor() or app.lead_audit_entry(entry_id));

create or replace function public.audit_places() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(x order by x ->> 'name'), '[]'::jsonb) from (
    select jsonb_build_object('id', r.id, 'name', r.name,
             'self', coalesce(app.can(r.id, 'rota_edit', 2), false) and not app.audit_independent(app.me(), r.id),
             'independent', (coalesce(app.can(r.id, 'rota_edit', 2), false) and app.audit_independent(app.me(), r.id)) or app.may_audit_outside(r.id),
             'manages', app.audit_manages(r.id)) as x
      from public.restaurants r
     where app.me() is not null and app.strong_session() and r.active and not app.is_head_office(r.id)
       and (app.can(r.id, 'rota_edit', 2) or app.can(r.id, 'control_centre', 1) or app.may_audit_outside(r.id))
    union all
    select jsonb_build_object('id', r.id, 'name', r.name, 'self', true, 'independent', false, 'manages', false, 'lead', true, 'keys', to_jsonb(app.lead_keys()))
      from app.lead_dept() l join public.restaurants r on r.id = l.rid
     where r.active and app.lead_keys() is not null and not coalesce(app.can(r.id, 'rota_edit', 2), false)) y
$$;

create or replace function public.audit_people(p_rid uuid) returns table (id uuid, full_name text, is_gm boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.full_name, app.has_gm_role(p.id, p_rid)
    from public.people p
   where app.audit_assignable(p.id, p_rid)
     and ((app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.may_audit_outside(p_rid), false)))
          or exists (select 1 from app.lead_dept() l where l.rid = p_rid and app.lead_keys() is not null and p.department_id = l.dep))
   order by 3 desc, 2
$$;

select pg_temp.patch('app.may_fill_audit(uuid)'::regprocedure,
  $a$else app.can(e.restaurant_id, 'rota_edit', 2) end$a$,
  $b$else app.can(e.restaurant_id, 'rota_edit', 2) or app.lead_audit(e.restaurant_id, e.template_id) end$b$);

create or replace function public.start_audit(tkey text, rid uuid) returns uuid
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare t public.form_templates; eid uuid; ind boolean;
begin
  if not (coalesce(app.can(rid, 'rota_edit', 2), false) or coalesce(app.may_audit_outside(rid), false)
          or exists (select 1 from app.lead_dept() l where l.rid = start_audit.rid and tkey = any (app.lead_keys()))) then
    raise exception 'Only the restaurant''s managers do audits' using errcode = '42501';
  end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid);
  if t.id is null or app.is_head_office(rid) then raise exception 'This audit is not set up for this restaurant'; end if;
  ind := app.audit_independent(app.me(), rid);
  -- two people tapping at once get the same open form
  perform pg_advisory_xact_lock(hashtext('audit:' || t.id::text || rid::text));
  select id into eid from public.form_entries where template_id = t.id and restaurant_id = rid and status = 'open'
     and coalesce(independent, false) = ind and (not ind or started_by = app.me()) order by created_at desc limit 1;
  if eid is not null then return eid; end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by, independent)
  values (t.id, t.version, (select jsonb_agg(f order by o) from jsonb_array_elements(t.fields) with ordinality x(f, o) where not coalesce((f ->> 'retired')::boolean, false)),
          rid, to_char(clock_timestamp() at time zone 'Europe/Belgrade', 'YYYY-MM-DD HH24:MI:SS.US'),
          (now() at time zone 'Europe/Belgrade')::date, 'audit', app.me(), ind)
  returning id into eid;
  return eid;
end $$;

create or replace function public.discard_audit(entry uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  delete from public.form_entries where id = entry and kind = 'audit' and status = 'open' and app.may_fill_audit(entry)
    and (started_by = app.me() or coalesce(app.can(restaurant_id, 'rota_edit', 2), false));
  if not found then raise exception 'Only an open audit of your restaurant can be discarded' using errcode = '42501'; end if;
end $$;

-- Kitchen history and the team's certificates for a department lead.
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$not app.can_inspect(p_rid) then$a$, $b$not (app.can_inspect(p_rid) or app.lead_kitchen(p_rid)) then$b$);
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active;
  select$a$,
  $b$where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active and (app.can_inspect(p_rid) or t.key like 'k%');
  select$b$);
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$and e.person_id is null and e.stage = d::date::text), '{}'::jsonb))$a$,
  $b$and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%')), '{}'::jsonb))$b$);
select pg_temp.patch('public.cert_register(uuid)'::regprocedure,
  $a$if not app.can_inspect(rid) then$a$,
  $b$if not (app.can_inspect(rid) or exists (select 1 from app.lead_dept() l where l.rid = cert_register.rid)) then$b$);
select pg_temp.patch('public.cert_register(uuid)'::regprocedure,
  $a$   where p.restaurant_id = rid and not p.off_rota and not p.is_system$a$,
  $b$   where p.restaurant_id = rid and not p.off_rota and not p.is_system
     and (app.can_inspect(rid) or p.department_id = (select l.dep from app.lead_dept() l))$b$);

-- G3 audits -------------------------------------------------------------------------------------------------------------
alter table public.form_entries add column if not exists rev integer not null default 0;
alter table public.audit_fixes add column due_history jsonb not null default '[]'::jsonb;
alter table public.audit_fixes add column if not exists first_due timestamptz;
alter table public.audit_fixes add column if not exists owner_told_at timestamptz;
update public.audit_fixes set first_due = due_at where first_due is null;
-- already overdue on the day of the change: owners see them on Today, no burst of old notifications
update public.audit_fixes set owner_told_at = now() where severity = 'critical' and status <> 'done' and due_at < now();

-- repeats are counted within one kind of audit: a self-assessment cannot wash out what independent audits found
select pg_temp.patch('app.audit_make_actions(uuid)'::regprocedure,
  $a$and x.voided_at is null and x.filled_at <= e.filled_at$a$,
  $b$and x.voided_at is null and x.filled_at <= e.filled_at and coalesce(x.independent, false) = coalesce(e.independent, false)$b$);
select pg_temp.patch('app.audit_make_actions(uuid)'::regprocedure,
  $a$  on conflict (entry_id, item_id) do nothing;$a$,
  $b$  on conflict (entry_id, item_id) do nothing;
  update public.audit_fixes set first_due = due_at where entry_id = entry and first_due is null;$b$);

create or replace function app.tell_owners(p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.notify(x.person_id, p_kind, p_ref, t_en, b_en, t_sr, b_sr, p_url)
    from (select distinct ra.person_id from public.role_assignments ra
           where ra.restaurant_id is null and ra.role::text in ('owner', 'ceo') and app.role_live(ra)) x;
end $$;
revoke all on function app.tell_owners(text, text, text, text, text, text, text) from public, anon, authenticated;

-- Who can check a fix that waits: independent audit -> the auditor, else the owners; self-assessment -> the auditor
-- and the GM, else the owners. Never the person who fixed it.
create or replace function app.audit_verifiers(p_fix uuid) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  with a as (select f.restaurant_id, f.fixed_by, e.filled_by, coalesce(e.independent, false) as ind
               from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where f.id = p_fix),
  live as (select id from public.people where end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date),
  first as (
    select a.filled_by as pid from a join live on live.id = a.filled_by
     where a.filled_by is distinct from a.fixed_by
       and (a.ind or app.has_gm_role(a.filled_by, a.restaurant_id)
            or exists (select 1 from public.role_assignments r where r.person_id = a.filled_by and r.restaurant_id = a.restaurant_id and r.role::text = 'manager' and app.role_live(r)))
    union
    select r.person_id from a join public.role_assignments r on r.restaurant_id = a.restaurant_id and r.role::text = 'gm' and app.role_live(r)
      join live on live.id = r.person_id where not a.ind and r.person_id is distinct from a.fixed_by)
  select pid from first
  union
  select r.person_id from a join public.role_assignments r on r.restaurant_id is null and r.role::text = 'owner' and app.role_live(r)
    join live on live.id = r.person_id
   where r.person_id is distinct from a.fixed_by and not exists (select 1 from first)
$$;
revoke all on function app.audit_verifiers(uuid) from public, anon, authenticated;

create or replace function public.fix_audit_item(fix uuid, note_text text default null, photo_path text default null) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare a public.audit_fixes; e public.form_entries; needs_check boolean;
begin
  select * into a from public.audit_fixes where id = fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or app.me() is null or not coalesce(a.assignee = app.me() or app.audit_manages(a.restaurant_id)
                                                       or (e.filled_by = app.me() and e.independent), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if a.status <> 'open' then return; end if;
  if coalesce(photo_path, '') <> '' and (photo_path !~ ('^' || a.restaurant_id || '/' || a.entry_id || '/[a-z0-9_]+-[0-9]+\.jpg$')
                                         or not app.storage_has('audit-photos', photo_path)) then
    raise exception 'That photo does not belong to this audit';
  end if;
  if coalesce(e.independent, false) and coalesce(photo_path, '') = ''
     and exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'id' = a.item_id and coalesce((f ->> 'photo_required')::boolean, false)) then
    raise exception 'A photo of the fix is needed for this finding' using errcode = '23514';
  end if;
  needs_check := a.severity = 'critical' or coalesce(e.independent, false);
  update public.audit_fixes set status = case when needs_check then 'verify' else 'done' end, fixed_by = app.me(), fixed_at = now(),
         fix_note = nullif(left(note_text, 500), ''), fix_photo = nullif(photo_path, ''), verify_note = null where id = fix;
  if needs_check then
    perform app.notify(v, 'audit_verify', fix::text,
      'Check a corrective action', format('%s is marked done. Verify it.', a.label),
      'Proveri korektivnu meru', format('%s je označeno kao urađeno. Potvrdi.', coalesce(a.label_sr, a.label)), '#/audits?r=' || a.restaurant_id)
      from app.audit_verifiers(fix) v;
  end if;
end $$;

create or replace function public.verify_audit_action(p_fix uuid, p_ok boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.fixed_by = app.me() then raise exception 'Someone else verifies what you fixed' using errcode = '42501'; end if;
  if a.id is null or not coalesce(app.strong_session() and (app.is_owner() or e.filled_by = app.me()
       or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), a.restaurant_id))), false) then
    raise exception 'Only the auditor or an owner verifies this (for a self-assessment also the GM)' using errcode = '42501';
  end if;
  if a.status <> 'verify' then raise exception 'This action is not waiting for verification'; end if;
  if not p_ok and length(coalesce(trim(p_note), '')) < 3 then raise exception 'Say what is still wrong'; end if;
  if p_ok then
    update public.audit_fixes set status = 'done', verified_by = app.me(), verified_at = now(), verify_note = nullif(left(trim(p_note), 500), '') where id = p_fix;
  else
    update public.audit_fixes set status = 'open', verify_note = left(trim(p_note), 500) where id = p_fix;
    perform app.notify(a.assignee, 'audit_action', p_fix::text,
      'Corrective action sent back', format('%s: %s', a.label, trim(p_note)),
      'Korektivna mera vraćena', format('%s: %s', coalesce(a.label_sr, a.label), trim(p_note)), '#/');
  end if;
end $$;

-- A deadline moves with a reason and leaves a trail; without an owner at most one more default period (2x in all).
drop function public.set_audit_action(uuid, uuid, timestamptz);
create function public.set_audit_action(p_fix uuid, p_assignee uuid, p_due timestamptz, p_reason text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.audit_fixes; e public.form_entries; moved boolean; top timestamptz;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or a.status = 'done' or not coalesce(app.strong_session() and (app.audit_manages(a.restaurant_id) or e.filled_by = app.me()), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if p_assignee is null or not app.audit_assignable(p_assignee, a.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
  moved := date_trunc('minute', p_due) is distinct from date_trunc('minute', a.due_at);
  if p_due is null or (moved and (p_due > now() + interval '90 days' or p_due < now())) then raise exception 'Pick a deadline in the next 90 days'; end if;
  if moved then
    if coalesce(e.independent, false) and not (app.is_owner() or e.filled_by = app.me()) then
      raise exception 'Only the auditor or an owner moves this deadline' using errcode = '42501';
    end if;
    if length(coalesce(trim(p_reason), '')) < 3 then raise exception 'Say why the deadline moves' using errcode = '23514'; end if;
    top := coalesce(a.first_due, a.due_at) + (app.audit_deadline(a.severity, a.created_at) - a.created_at);
    if not app.is_owner() and p_due > top then
      raise exception 'Without an owner the deadline can be at latest %', to_char(top at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI') using errcode = '23514';
    end if;
  end if;
  update public.audit_fixes set assignee = p_assignee, due_at = case when moved then p_due else due_at end, first_due = coalesce(first_due, a.due_at),
         owner_told_at = case when moved then null else owner_told_at end,
         due_history = case when moved then due_history || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
                                                                             'from', a.due_at, 'to', p_due, 'reason', left(trim(p_reason), 300)) else due_history end
   where id = p_fix;
  if p_assignee is distinct from a.assignee then
    perform app.notify(p_assignee, 'audit_action', p_fix::text,
      'Corrective action for you', format('%s. Deadline %s.', a.label, to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
      'Korektivna mera za tebe', format('%s. Rok %s.', coalesce(a.label_sr, a.label), to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), '#/');
  end if;
end $$;
revoke all on function public.set_audit_action(uuid, uuid, timestamptz, text) from public, anon;
grant execute on function public.set_audit_action(uuid, uuid, timestamptz, text) to authenticated;

create or replace function public.my_audit_actions() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'entry_id', f.entry_id, 'restaurant_id', f.restaurant_id, 'restaurant', r.name,
           'label', f.label, 'label_sr', f.label_sr, 'severity', f.severity, 'due_at', f.due_at, 'status', f.status, 'note', f.note, 'photo', f.photo,
           'fix_note', f.fix_note, 'fix_photo', f.fix_photo, 'independent', coalesce(e.independent, false),
           'photo_needed', coalesce(e.independent, false) and exists (select 1 from jsonb_array_elements(e.fields) x where x ->> 'id' = f.item_id and coalesce((x ->> 'photo_required')::boolean, false)),
           'verify_note', f.verify_note, 'mine', f.assignee = app.me(), 'overdue', f.status = 'open' and f.due_at < now()) order by f.due_at), '[]'::jsonb)
    from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id join public.form_entries e on e.id = f.entry_id
   where app.me() is not null and f.status <> 'done'
     and ((f.assignee = app.me() and f.status = 'open')
          or (f.status = 'verify' and f.fixed_by is distinct from app.me() and app.strong_session()
              and (app.is_owner() or e.filled_by = app.me() or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), f.restaurant_id)))))
$$;

-- Saving: a version number stops two people overwriting each other; finishing again after a lost answer is harmless.
drop function public.save_form(uuid, jsonb, boolean);
create function public.save_form(entry uuid, ans jsonb, finish boolean default true, base_rev integer default null) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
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
        'Korektivna mera za tebe', format('%s%s. Rok %s.', a.label_sr, case when a.n > 1 then format(' i još %s', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), '#/');
    end loop;
    if res.crit_fail then
      perform app.tell_owners('audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kritičan pad na kontroli',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id);
    end if;
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', res.score,
                            'crit_fail', coalesce(res.crit_fail, false), 'low_coverage', coalesce(res.low_coverage, false), 'rev', e.rev + 1);
end $$;
revoke all on function public.save_form(uuid, jsonb, boolean, integer) from public, anon;
grant execute on function public.save_form(uuid, jsonb, boolean, integer) to authenticated;

-- A critical action past its deadline reaches the owners' phones, once.
create or replace function app.audit_overdue_push() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare a record; n int := 0;
begin
  for a in update public.audit_fixes f set owner_told_at = now()
            where f.severity = 'critical' and f.status = 'open' and f.due_at < now() and f.owner_told_at is null
            returning f.id, f.restaurant_id, f.label, coalesce(f.label_sr, f.label) as label_sr loop
    perform app.tell_owners('audit_overdue', a.id::text, 'Critical action overdue',
      format('%s: %s', (select name from public.restaurants where id = a.restaurant_id), a.label),
      'Kritična mera kasni', format('%s: %s', (select name from public.restaurants where id = a.restaurant_id), a.label_sr), '#/audits?r=' || a.restaurant_id);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function app.audit_overdue_push() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-audit-overdue', '25 * * * *', 'select app.audit_overdue_push()');
  end if;
end $$;

create or replace function app.audit_recurring_rows()
returns table (key text, item_id text, label text, label_sr text, title text, title_sr text, restaurants text, n int, times int)
language sql stable security definer set search_path = public, pg_temp as $$
  select t.key, f.item_id, max(f.label), max(f.label_sr), max(t.title), max(t.title_sr),
         string_agg(distinct r.name, ', '), count(distinct f.restaurant_id)::int, count(*)::int
    from public.audit_fixes f join public.form_entries e on e.id = f.entry_id join public.form_templates t on t.id = e.template_id
    join public.restaurants r on r.id = f.restaurant_id
   where e.voided_at is null and e.filled_at >= now() - interval '60 days' and f.severity in ('critical', 'major')
     and (f.status <> 'done' or f.is_repeat)
   group by t.key, f.item_id
  having count(distinct f.restaurant_id) >= 2
   order by count(distinct f.restaurant_id) desc, count(*) desc
$$;

create or replace function public.audit_attention()
returns table (kind text, restaurant_id uuid, n int)
language sql stable security definer set search_path = public, pg_temp as $$
  with ok as (select app.is_owner() or app.is_ceo() or app.is_group_hr() as y),
  rs as (select r.id from public.restaurants r, ok where ok.y and r.active and not app.is_head_office(r.id)
           and exists (select 1 from public.form_templates t where t.kind = 'audit' and t.active and (t.restaurant_id is null or t.restaurant_id = r.id)))
  select 'critical', e.restaurant_id, count(*)::int from public.form_entries e join rs on rs.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.crit_fail and e.filled_at >= now() - interval '7 days'
     and exists (select 1 from public.audit_fixes f where f.entry_id = e.id and f.severity = 'critical' and f.status <> 'done') group by 2
  union all
  select 'overdue', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.status = 'open' and ((f.severity = 'critical' and f.due_at < now()) or (f.severity = 'major' and f.due_at < now() - interval '7 days')) group by 2
  union all
  select 'repeat', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.is_repeat and f.status <> 'done' group by 2
  union all
  select 'recurring', null::uuid, count(*)::int from app.audit_recurring_rows() x, ok where ok.y having count(*) > 0
  union all
  select 'stale', rs.id, 0 from rs where not exists (select 1 from public.form_entries e where e.restaurant_id = rs.id and e.kind = 'audit'
      and e.status = 'done' and e.voided_at is null and e.independent and e.filled_at >= now() - interval '60 days')
$$;

-- The person doing a fix can upload its photo: the audit row is looked up past their own row rights.
create or replace function app.audit_entry_at(entry uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.me() is not null and exists (select 1 from public.form_entries e where e.id = entry and e.restaurant_id = rid and e.kind = 'audit')
$$;
revoke all on function app.audit_entry_at(uuid, uuid) from public, anon;
grant execute on function app.audit_entry_at(uuid, uuid) to authenticated;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists audit_photos_read on storage.objects';
    execute 'drop policy if exists audit_photos_add on storage.objects';
    execute $p$create policy audit_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'control_centre'::text, 1)
                  or app.is_auditor() or app.lead_audit_entry(app.try_uuid((storage.foldername(name))[2]))
                  or exists (select 1 from public.audit_fixes f where f.entry_id = app.try_uuid((storage.foldername(name))[2]) and f.assignee = app.me())))$p$;
    execute $p$create policy audit_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.audit_entry_at(app.try_uuid((storage.foldername(name))[2]), app.try_uuid((storage.foldername(name))[1]))
                  and (app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                       or app.may_fill_audit(app.try_uuid((storage.foldername(name))[2]))
                       or exists (select 1 from public.audit_fixes f where f.entry_id = app.try_uuid((storage.foldername(name))[2])
                                    and f.assignee = app.me() and f.status <> 'done')))$p$;
  end if;
end $$;

-- G4 department lead: rota and hours ------------------------------------------------------------------------------------
-- The same warnings the manager sees. The switch is set only inside app.lead_warnings (never from the API).
do $$ declare fn regprocedure; def text;
begin
  foreach fn in array array['app.rota_warnings_base(uuid,date)', 'app.rota_cert_warnings(uuid,date)', 'public.rota_warnings(uuid,date)']::regprocedure[] loop
    def := pg_get_functiondef(fn);
    if position($a$app.can(rid, 'rota_edit', 1)$a$ in def) = 0 then raise exception 'patch: % has no rota check', fn; end if;
    execute replace(def, $a$app.can(rid, 'rota_edit', 1)$a$, $b$(app.can(rid, 'rota_edit', 1) or current_setting('app.lead_warn', true) = 'on')$b$);
  end loop;
end $$;
create or replace function app.lead_warnings(rid uuid, dep uuid, w0 date) returns jsonb
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare out_ jsonb;
begin
  perform set_config('app.lead_warn', 'on', true);
  select coalesce(jsonb_agg(to_jsonb(x) order by x.work_date nulls first, x.full_name), '[]'::jsonb) into out_ from (
    select w.person_id, w.full_name, w.work_date, w.warning from public.rota_warnings(rid, w0) w
      join public.people p on p.id = w.person_id where p.department_id = dep
    union all
    select p.id, p.full_name, null::date, format('%s h this week; over 40 h', round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1))
      from public.shifts s join public.people p on p.id = s.person_id
     where p.department_id = dep and s.kind = 'work' and s.work_date between w0 and w0 + 6 and p.week_hours is null
     group by p.id, p.full_name having sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) > 40 * 60) x;
  perform set_config('app.lead_warn', 'off', true);
  return out_;
end $$;
revoke all on function app.lead_warnings(uuid, uuid, date) from public, anon, authenticated;

-- a lead confirms only what is close to the plan: at most 30 minutes longer than the rota shift of that day, up to 12 h
create or replace function app.lead_may_confirm(h public.hours) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.real_minutes(h.start_at, h.end_at) - h.break_min <= 720
    and app.real_minutes(h.start_at, h.end_at) - h.break_min <= 30 + (select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)
          from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work'), false)
$$;
revoke all on function app.lead_may_confirm(public.hours) from public, anon, authenticated;
alter function public.lead_week(date) volatile;
select pg_temp.patch('public.lead_week(date)'::regprocedure,
  $a$and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date)) order by$a$,
  $b$and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)) order by$b$);
select pg_temp.patch('public.lead_week(date)'::regprocedure,
  $a$'shifts', (select$a$,
  $b$'warnings', app.lead_warnings(l.rid, l.dep, w0),
    'week_hours', (select coalesce(jsonb_object_agg(y.person_id, y.h), '{}'::jsonb) from (
        select s.person_id, round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1) as h
          from public.shifts s join public.people p on p.id = s.person_id
         where p.department_id = l.dep and p.restaurant_id = l.rid and s.kind = 'work' and s.work_date between w0 and w0 + 6 group by s.person_id) y),
    'shifts', (select$b$);
select pg_temp.patch('public.lead_confirm_hours(uuid[])'::regprocedure,
  $a$     and not app.week_locked(h.restaurant_id, h.work_date);
  get diagnostics n = row_count;$a$,
  $b$     and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h);
  get diagnostics n = row_count;
  if n > 0 then
    perform app.notify(ra.person_id, 'lead_confirmed', app.me()::text || ':' || (now() at time zone 'Europe/Belgrade')::date, 'Hours confirmed by a department lead',
        format('%s confirmed %s clocked rows.', (select full_name from public.people where id = app.me()), n),
        'Sate potvrdio vođa odeljenja', format('%s je potvrdio/la otkucane redove: %s.', (select full_name from public.people where id = app.me()), n), '#/weekhours?r=' || l.rid)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;$b$);
select pg_temp.patch('public.lead_save_shift(uuid,date,time without time zone,time without time zone,integer)'::regprocedure,
  $a$  select * into s from public.shifts x where x.person_id = p_pid$a$,
  $b$  if exists (select 1 from public.clock_entries c where c.person_id = p_pid and c.work_date = p_day) then
    raise exception 'This day is already clocked in: the manager changes the shift' using errcode = '23514';
  end if;
  select * into s from public.shifts x where x.person_id = p_pid$b$);
-- the GM hears when a published week changed by a lead breaks a rule
create or replace function app.lead_tell_gm(p_day date) returns void
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare l record; w0 date := p_day - (extract(isodow from p_day)::int - 1); n int;
begin
  select * into l from app.lead_dept();
  if not exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0 and w.status = 'published') then return; end if;
  n := jsonb_array_length(app.lead_warnings(l.rid, l.dep, w0));
  if n = 0 then return; end if;
  perform app.notify(ra.person_id, 'lead_rota', l.rid::text || ':' || w0, 'Department rota has warnings',
      format('%s changed the published rota of the week of %s: %s warnings.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), n),
      'Raspored odeljenja ima upozorenja', format('%s je promenio/la objavljen raspored za nedelju od %s: upozorenja: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), n),
      '#/rota?r=' || l.rid || '&w=' || w0)
    from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
end $$;
revoke all on function app.lead_tell_gm(date) from public, anon, authenticated;
select pg_temp.patch('public.lead_save_shift(uuid,date,time without time zone,time without time zone,integer)'::regprocedure,
  $a$    if s.id is not null then delete from public.shifts where id = s.id; end if;
    return;$a$,
  $b$    if s.id is not null then delete from public.shifts where id = s.id; end if;
    perform app.lead_tell_gm(p_day);
    return;$b$);
select pg_temp.patch('public.lead_save_shift(uuid,date,time without time zone,time without time zone,integer)'::regprocedure,
  $a$where id = s.id;
  end if;
end$a$,
  $b$where id = s.id;
  end if;
  perform app.lead_tell_gm(p_day);
end$b$);
-- and when someone who is not the GM publishes a week with warnings
create or replace function app.tell_gm_publish() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  if new.status <> 'published' or old.status = 'published' or jsonb_typeof(new.publish_warnings) is distinct from 'array' then return null; end if;
  n := jsonb_array_length(new.publish_warnings);
  if n = 0 then return null; end if;
  perform app.notify(ra.person_id, 'publish_warnings', new.id::text, 'Rota published with warnings',
      format('The week of %s was published with %s labour rule warnings.', to_char(new.week_start, 'DD.MM.'), n),
      'Raspored objavljen sa upozorenjima', format('Nedelja od %s objavljena je sa upozorenjima: %s.', to_char(new.week_start, 'DD.MM.'), n),
      '#/rota?r=' || new.restaurant_id || '&w=' || new.week_start)
    from public.role_assignments ra where ra.restaurant_id = new.restaurant_id and ra.role::text = 'gm' and app.role_live(ra);
  return null;
end $$;
revoke all on function app.tell_gm_publish() from public, anon, authenticated;
drop trigger if exists zz_tell_gm_publish on public.rota_weeks;
create trigger zz_tell_gm_publish after update of status on public.rota_weeks for each row execute function app.tell_gm_publish();

-- G5 doctor's note ------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.set_doctor_note_file(uuid,text)'::regprocedure,
  $a$set doctor_note_file = path, doctor_note = true where id = req;$a$,
  $b$set doctor_note_file = path, doctor_note = coalesce(app.is_group_hr() and r.person_id <> app.me(), false) where id = req;
  -- G5: a self-upload waits for group HR or the GM
  if r.person_id = app.me() then
    perform app.notify(ra.person_id, 'doctor_note', req::text || ':check', 'Doctor''s note to check', 'Open the person''s page and accept it if the paper is in order.',
      'Proveri lekarsku doznaku', 'Otvori stranu zaposlenog i prihvati ako je dokument u redu.', '#/person?id=' || r.person_id)
      from public.role_assignments ra where ra.restaurant_id = r.restaurant_id and ra.role::text = 'gm' and app.role_live(ra);
  end if;$b$);
create or replace function public.accept_doctor_note(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if r.person_id = app.me() or not coalesce(app.strong_session() and (app.is_group_hr() or app.has_gm_role(app.me(), r.restaurant_id)), false) then
    raise exception 'Group HR or the GM accepts a doctor''s note' using errcode = '42501';
  end if;
  update public.requests set doctor_note = true where id = req;
end $$;
revoke all on function public.accept_doctor_note(uuid) from public, anon;
grant execute on function public.accept_doctor_note(uuid) to authenticated;
drop function public.request_health(uuid[]);
create function public.request_health(ids uuid[])
returns table (id uuid, note text, doctor_note boolean, at_work boolean, doctor_note_file text, note_waiting boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.id, case when f.own then n.note end, q.doctor_note, case when f.own then q.at_work end, case when f.own then q.doctor_note_file end,
         q.doctor_note_file is not null and not coalesce(q.doctor_note, false)
    from public.requests q
    left join public.request_notes n on n.request_id = q.id
    cross join lateral (select q.person_id = app.me() or app.is_hr_role() as own) f
   where app.me() is not null and q.id = any (ids) and q.kind in ('sick', 'maternity') and (f.own or app.gm_or_manager(q.restaurant_id))
$$;
revoke all on function public.request_health(uuid[]) from public, anon;
grant execute on function public.request_health(uuid[]) to authenticated;

commit;
