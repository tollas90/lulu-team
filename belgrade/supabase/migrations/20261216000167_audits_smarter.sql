-- Audits, smarter (21 Dec). Owner's request:
--   * checklists reviewed; three new ones (front of house, cleanliness, opening/closing), for every restaurant;
--   * self-assessments and independent audits are stored apart; owners and granted GMs ("cross-restaurant auditor")
--     run independent audits; a GM never independently audits their own restaurant;
--   * every failed item becomes a corrective action with a person, a deadline, photo evidence on flagged items and,
--     for critical ones, verification by a second person;
--   * repeat failures, recurring problems, monthly trends, one "Audits" line for owners only when something needs them;
--   * a critical failure is "Failed - critical" whatever the percentage; N/A needs a reason;
--   * templates are edited centrally (owners and group HR), versioned: an audit keeps the items it started with.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000167'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000167 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- Templates are changed only through save_audit_template() (versioned).
revoke insert, update on public.form_templates from authenticated;

alter table public.form_entries add column if not exists independent boolean;
alter table public.form_entries add column if not exists crit_fail boolean not null default false;
alter table public.form_entries add column if not exists low_coverage boolean not null default false;

alter table public.audit_fixes drop constraint if exists audit_fixes_status_check;
alter table public.audit_fixes add constraint audit_fixes_status_check check (status in ('open', 'verify', 'done'));
alter table public.audit_fixes add column if not exists severity text not null default 'minor' check (severity in ('critical', 'major', 'minor'));
alter table public.audit_fixes add column if not exists assignee uuid references public.people(id) on delete set null;
alter table public.audit_fixes add column if not exists due_at timestamptz;
alter table public.audit_fixes add column if not exists is_repeat boolean not null default false;
alter table public.audit_fixes add column if not exists verified_by uuid references public.people(id) on delete set null;
alter table public.audit_fixes add column if not exists verified_at timestamptz;
alter table public.audit_fixes add column if not exists verify_note text check (length(verify_note) <= 500);
create index if not exists audit_fixes_assignee on public.audit_fixes (assignee) where status <> 'done';

-- "Cross-restaurant auditor": an owner gives a GM this, with a reason.
create table if not exists public.audit_auditors (
  person_id uuid primary key references public.people(id) on delete cascade,
  reason text not null check (length(trim(reason)) between 3 and 300),
  granted_by uuid references public.people(id) on delete set null,
  granted_at timestamptz not null default now());
alter table public.audit_auditors enable row level security;
alter table public.audit_auditors force row level security;
create policy audit_auditors_sel on public.audit_auditors for select to authenticated
  using (person_id = app.me() or app.is_owner() or app.is_group_hr());
revoke all on public.audit_auditors from anon, authenticated;
grant select on public.audit_auditors to authenticated;
drop trigger if exists audit on public.audit_auditors;
create trigger audit after insert or delete or update on public.audit_auditors for each row execute function app.audit();

-- Who is who ---------------------------------------------------------------------------------------------------------
create or replace function app.has_gm_role(pid uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text = 'gm' and app.role_live(ra)
                   and (rid is null or ra.restaurant_id = rid or ra.restaurant_id is null))
$$;
revoke all on function app.has_gm_role(uuid, uuid) from public, anon, authenticated;

create or replace function app.is_auditor() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.strong_session() and exists (select 1 from public.audit_auditors a where a.person_id = app.me()) and app.has_gm_role(app.me(), null)
$$;
revoke all on function app.is_auditor() from public, anon;
grant execute on function app.is_auditor() to authenticated;

-- Would an audit by this person at this restaurant be independent? Not if they work there. An owner is independent
-- unless they also hold a role at that very restaurant.
create or replace function app.audit_independent(pid uuid, rid uuid, d date default null) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select pid is not null and (
       not coalesce(app.works_on(pid, rid, coalesce(d, (now() at time zone 'Europe/Belgrade')::date)), true)
    or (exists (select 1 from public.role_assignments o where o.person_id = pid and o.role::text = 'owner' and o.restaurant_id is null)
        and not exists (select 1 from public.role_assignments x where x.person_id = pid and x.restaurant_id = rid and app.role_live(x))))
$$;
revoke all on function app.audit_independent(uuid, uuid, date) from public, anon, authenticated;

create or replace function app.may_audit_outside(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select (app.is_owner() or app.is_auditor()) and app.audit_independent(app.me(), rid) and not app.is_head_office(rid)
     and exists (select 1 from public.restaurants r where r.id = rid and r.active)
$$;
revoke all on function app.may_audit_outside(uuid) from public, anon;
grant execute on function app.may_audit_outside(uuid) to authenticated;

-- May this signed-in person fill in (or discard) this audit? An independent one belongs to whoever started it.
create or replace function app.may_fill_audit(entry uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select case when e.independent then e.started_by = app.me() and (app.can(e.restaurant_id, 'rota_edit', 2) or app.may_audit_outside(e.restaurant_id))
                               else app.can(e.restaurant_id, 'rota_edit', 2) end
                     from public.form_entries e where e.id = entry and e.kind = 'audit'), false)
$$;
revoke all on function app.may_fill_audit(uuid) from public, anon;
grant execute on function app.may_fill_audit(uuid) to authenticated;

-- May this person run a restaurant's corrective actions (its managers, an owner)?
create or replace function app.audit_manages(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.can(rid, 'rota_edit', 2), false) or app.is_owner()
$$;
revoke all on function app.audit_manages(uuid) from public, anon;
grant execute on function app.audit_manages(uuid) to authenticated;

drop policy if exists form_entries_sel_audit on public.form_entries;
create policy form_entries_sel_audit on public.form_entries for select to authenticated
  using (kind = 'audit' and (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1)
                             or started_by = app.me() or app.is_auditor()));
drop policy if exists audit_fixes_sel on public.audit_fixes;
create policy audit_fixes_sel on public.audit_fixes for select to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1) or app.can(restaurant_id, 'hr_records', 2)
         or assignee = app.me() or app.is_auditor());

do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists audit_photos_read on storage.objects';
    execute 'drop policy if exists audit_photos_add on storage.objects';
    execute $p$create policy audit_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'control_centre'::text, 1)
                  or app.is_auditor()
                  or exists (select 1 from public.audit_fixes f where f.entry_id = app.try_uuid((storage.foldername(name))[2]) and f.assignee = app.me())))$p$;
    execute $p$create policy audit_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and exists (select 1 from public.form_entries e where e.id = app.try_uuid((storage.foldername(name))[2])
                              and e.restaurant_id = app.try_uuid((storage.foldername(name))[1]) and e.kind = 'audit')
                  and (app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                       or app.may_fill_audit(app.try_uuid((storage.foldername(name))[2]))
                       or exists (select 1 from public.audit_fixes f where f.entry_id = app.try_uuid((storage.foldername(name))[2])
                                    and f.assignee = app.me() and f.status <> 'done')))$p$;
  end if;
end $$;

-- Scoring --------------------------------------------------------------------------------------------------------------
-- Yes = full points, Partly = half, No = 0, N/A left out. The percentage is always the real one; a critical No or Partly
-- marks the audit "Failed - critical" beside it. A section with over 30% of its items N/A has low coverage.
create or replace function app.audit_result(flds jsonb, ans jsonb, out sections jsonb, out score numeric, out crit_fail boolean, out low_coverage boolean)
language sql immutable set search_path = public, pg_temp as $$
  with items as (
    select f ->> 'section' as sec, f ->> 'section_en' as sec_en, ord, (f ->> 'points')::numeric as pts,
           coalesce((f ->> 'critical')::boolean, false) as crit, ans ->> (f ->> 'id') as a
    from jsonb_array_elements(flds) with ordinality t(f, ord) where f ->> 'type' = 'check'),
  s as (
    select sec, max(sec_en) as sec_en, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx,
           coalesce(sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end), 0) as earned,
           coalesce(bool_or(crit and a in ('no', 'partly')), false) as crit_no,
           count(*) filter (where a = 'na') * 10 > count(*) * 3 as low
    from items group by sec)
  select jsonb_agg(jsonb_build_object('name', sec, 'name_en', sec_en, 'earned', earned, 'max', mx, 'crit', crit_no, 'low', low) order by o),
         round(100 * sum(earned) / nullif(sum(mx), 0), 1), coalesce(bool_or(crit_no), false), coalesce(bool_or(low), false)
  from s
$$;
revoke all on function app.audit_result(jsonb, jsonb) from public, anon, authenticated;

create or replace function app.audit_severity(f jsonb) returns text language sql immutable set search_path = public, pg_temp as $$
  select case when coalesce((f ->> 'critical')::boolean, false) then 'critical'
              when f ->> 'severity' in ('major', 'minor') then f ->> 'severity'
              when coalesce((f ->> 'points')::numeric, 0) >= 30 then 'major' else 'minor' end
$$;
create or replace function app.audit_deadline(sev text, from_ts timestamptz) returns timestamptz language sql immutable set search_path = public, pg_temp as $$
  select from_ts + case sev when 'critical' then interval '24 hours' when 'major' then interval '3 days' else interval '7 days' end
$$;

-- Who gets an action when nobody is picked: the GM, else a manager, else whoever did the audit.
create or replace function app.audit_default_assignee(rid uuid, fallback uuid) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
                    where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
                      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                    order by ra.role::text <> 'gm', p.full_name limit 1), fallback)
$$;
revoke all on function app.audit_default_assignee(uuid, uuid) from public, anon, authenticated;

create or replace function app.audit_assignable(pid uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people p where p.id = pid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                   and (p.restaurant_id = rid or app.works_on(p.id, rid, (now() at time zone 'Europe/Belgrade')::date)
                        or app.has_gm_role(p.id, rid)))
$$;
revoke all on function app.audit_assignable(uuid, uuid) from public, anon, authenticated;

-- The corrective actions of one finished audit. "Repeat": the item failed in 2 of the last 3 audits of this checklist here.
create or replace function app.audit_make_actions(entry uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries;
begin
  select * into e from public.form_entries where id = entry;
  insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo, severity, assignee, due_at, is_repeat, created_at)
  select e.id, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', e.answers ->> (f ->> 'id'),
         e.answers ->> (f ->> 'id' || '_note'), e.answers ->> (f ->> 'id' || '_photo'), app.audit_severity(f),
         coalesce(app.try_uuid(e.answers ->> (f ->> 'id' || '_who')), app.audit_default_assignee(e.restaurant_id, e.filled_by)),
         app.audit_deadline(app.audit_severity(f), coalesce(e.filled_at, now())),
         (select count(*) filter (where l.a in ('no', 'partly')) >= 2 from (
             select x.answers ->> (f ->> 'id') as a from public.form_entries x
              where x.template_id = e.template_id and x.restaurant_id = e.restaurant_id and x.kind = 'audit' and x.status = 'done'
                and x.voided_at is null and x.filled_at <= e.filled_at
              order by x.filled_at desc limit 3) l),
         coalesce(e.filled_at, now())
  from jsonb_array_elements(e.fields) f
  where f ->> 'type' = 'check' and e.answers ->> (f ->> 'id') in ('partly', 'no')
  on conflict (entry_id, item_id) do nothing;
end $$;
revoke all on function app.audit_make_actions(uuid) from public, anon, authenticated;

create or replace function public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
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
    raise exception 'A finished audit cannot be changed. Start a new one' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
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
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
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
     set answers = clean, sections = res.sections, score = res.score,
         crit_fail = coalesce(res.crit_fail, false), low_coverage = coalesce(res.low_coverage, false),
         independent = case when e.kind = 'audit' and finish then coalesce(e.independent, false) and app.audit_independent(app.me(), e.restaurant_id) else independent end,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a corrective action with a person and a deadline.
  if finish and e.kind = 'audit' then
    perform app.audit_make_actions(entry);
    for a in select f.* from public.audit_fixes f where f.entry_id = entry loop
      perform app.notify(a.assignee, 'audit_action', a.id::text,
        'Corrective action for you', format('%s. Deadline %s.', a.label, to_char(a.due_at at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
        'Korektivna mera za tebe', format('%s. Rok %s.', coalesce(a.label_sr, a.label), to_char(a.due_at at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), '#/');
    end loop;
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', res.score,
                            'crit_fail', coalesce(res.crit_fail, false), 'low_coverage', coalesce(res.low_coverage, false));
end $$;
revoke all on function public.save_form(uuid, jsonb, boolean) from public, anon;
grant execute on function public.save_form(uuid, jsonb, boolean) to authenticated;

-- Start (or carry on) an audit. Self-assessment and independent audit never share an open form.
create or replace function public.start_audit(tkey text, rid uuid) returns uuid
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare t public.form_templates; eid uuid; ind boolean;
begin
  if not (coalesce(app.can(rid, 'rota_edit', 2), false) or coalesce(app.may_audit_outside(rid), false)) then
    raise exception 'Only the restaurant''s managers do audits' using errcode = '42501';
  end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid);
  if t.id is null or app.is_head_office(rid) then raise exception 'This audit is not set up for this restaurant'; end if;
  ind := app.audit_independent(app.me(), rid);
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
revoke all on function public.start_audit(text, uuid) from public, anon;
grant execute on function public.start_audit(text, uuid) to authenticated;

create or replace function public.discard_audit(entry uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  delete from public.form_entries where id = entry and kind = 'audit' and status = 'open' and app.may_fill_audit(entry);
  if not found then raise exception 'Only an open audit of your restaurant can be discarded' using errcode = '42501'; end if;
end $$;
revoke all on function public.discard_audit(uuid) from public, anon;
grant execute on function public.discard_audit(uuid) to authenticated;

-- Voiding an audit also closes actions that wait for verification.
select pg_temp.patch('public.void_audit(uuid,text)'::regprocedure, 'where entry_id = entry and status = ''open'';', 'where entry_id = entry and status <> ''done'';');

-- Corrective actions ----------------------------------------------------------------------------------------------------
create or replace function public.fix_audit_item(fix uuid, note_text text default null, photo_path text default null) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or app.me() is null or not coalesce(a.assignee = app.me() or app.audit_manages(a.restaurant_id)
                                                       or (e.filled_by = app.me() and e.independent), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if a.status <> 'open' then return; end if;
  if coalesce(photo_path, '') <> '' and photo_path !~ ('^' || a.restaurant_id || '/' || a.entry_id || '/[a-z0-9_]+-[0-9]+\.jpg$') then
    raise exception 'That photo does not belong to this audit';
  end if;
  update public.audit_fixes set status = case when severity = 'critical' then 'verify' else 'done' end, fixed_by = app.me(), fixed_at = now(),
         fix_note = nullif(left(note_text, 500), ''), fix_photo = nullif(photo_path, ''), verify_note = null where id = fix;
  if a.severity = 'critical' and e.filled_by is distinct from app.me() then
    perform app.notify(e.filled_by, 'audit_verify', fix::text,
      'Check a corrective action', format('%s is marked done. Verify it.', a.label),
      'Proveri korektivnu meru', format('%s je označeno kao urađeno. Potvrdi.', coalesce(a.label_sr, a.label)), '#/audits?r=' || a.restaurant_id);
  end if;
end $$;
revoke all on function public.fix_audit_item(uuid, text, text) from public, anon;
grant execute on function public.fix_audit_item(uuid, text, text) to authenticated;

-- A critical action closes only after someone else checked it: the auditor, the GM or an owner.
create or replace function public.verify_audit_action(p_fix uuid, p_ok boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or not coalesce(app.strong_session() and (app.is_owner() or e.filled_by = app.me() or app.has_gm_role(app.me(), a.restaurant_id)), false) then
    raise exception 'Only the auditor, the GM or an owner verifies this' using errcode = '42501';
  end if;
  if a.fixed_by = app.me() then raise exception 'Someone else verifies what you fixed' using errcode = '42501'; end if;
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
revoke all on function public.verify_audit_action(uuid, boolean, text) from public, anon;
grant execute on function public.verify_audit_action(uuid, boolean, text) to authenticated;

-- Change who does it or by when. The deadline of an independent audit's action moves only for the auditor or an owner.
create or replace function public.set_audit_action(p_fix uuid, p_assignee uuid, p_due timestamptz) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or a.status = 'done' or not coalesce(app.strong_session() and (app.audit_manages(a.restaurant_id) or e.filled_by = app.me()), false) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  if p_assignee is null or not app.audit_assignable(p_assignee, a.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
  if p_due is null or p_due > now() + interval '90 days' or (p_due < now() and p_due is distinct from a.due_at) then raise exception 'Pick a deadline in the next 90 days'; end if;
  if date_trunc('minute', p_due) is distinct from date_trunc('minute', a.due_at) and e.independent
     and not (app.is_owner() or e.filled_by = app.me()) then
    raise exception 'Only the auditor or an owner moves this deadline' using errcode = '42501';
  end if;
  update public.audit_fixes set assignee = p_assignee, due_at = p_due where id = p_fix;
  if p_assignee is distinct from a.assignee then
    perform app.notify(p_assignee, 'audit_action', p_fix::text,
      'Corrective action for you', format('%s. Deadline %s.', a.label, to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
      'Korektivna mera za tebe', format('%s. Rok %s.', coalesce(a.label_sr, a.label), to_char(p_due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), '#/');
  end if;
end $$;
revoke all on function public.set_audit_action(uuid, uuid, timestamptz) from public, anon;
grant execute on function public.set_audit_action(uuid, uuid, timestamptz) to authenticated;

-- What is waiting for me: actions given to me (also with a PIN) and, for auditor, GM and owner, ones to verify.
create or replace function public.my_audit_actions() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'entry_id', f.entry_id, 'restaurant_id', f.restaurant_id, 'restaurant', r.name,
           'label', f.label, 'label_sr', f.label_sr, 'severity', f.severity, 'due_at', f.due_at, 'status', f.status, 'note', f.note,
           'verify_note', f.verify_note, 'mine', f.assignee = app.me(), 'overdue', f.status = 'open' and f.due_at < now()) order by f.due_at), '[]'::jsonb)
    from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id join public.form_entries e on e.id = f.entry_id
   where app.me() is not null and f.status <> 'done'
     and (f.assignee = app.me()
          or (f.status = 'verify' and f.fixed_by is distinct from app.me() and app.strong_session()
              and (app.is_owner() or e.filled_by = app.me() or app.has_gm_role(app.me(), f.restaurant_id))))
$$;
revoke all on function public.my_audit_actions() from public, anon;
grant execute on function public.my_audit_actions() to authenticated;

-- Where I can see or do audits.
create or replace function public.audit_places() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(x order by x ->> 'name'), '[]'::jsonb) from (
    select jsonb_build_object('id', r.id, 'name', r.name,
             'self', coalesce(app.can(r.id, 'rota_edit', 2), false) and not app.audit_independent(app.me(), r.id),
             'independent', (coalesce(app.can(r.id, 'rota_edit', 2), false) and app.audit_independent(app.me(), r.id)) or app.may_audit_outside(r.id),
             'manages', app.audit_manages(r.id)) as x
      from public.restaurants r
     where app.me() is not null and app.strong_session() and r.active and not app.is_head_office(r.id)
       and (app.can(r.id, 'rota_edit', 2) or app.can(r.id, 'control_centre', 1) or app.may_audit_outside(r.id))) y
$$;
revoke all on function public.audit_places() from public, anon;
grant execute on function public.audit_places() to authenticated;

create or replace function public.audit_people(p_rid uuid) returns table (id uuid, full_name text, is_gm boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.full_name, app.has_gm_role(p.id, p_rid)
    from public.people p
   where app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.may_audit_outside(p_rid), false))
     and app.audit_assignable(p.id, p_rid)
   order by 3 desc, 2
$$;
revoke all on function public.audit_people(uuid) from public, anon;
grant execute on function public.audit_people(uuid) to authenticated;

-- The daily checklists of the last days, for the opening and closing audit.
create or replace function public.checklist_history(p_rid uuid, p_days int default 14)
returns table (day date, which text, done boolean, at timestamptz, by_name text, noes int, items int)
language sql stable security definer set search_path = public, pg_temp as $$
  select d::date, w.which, coalesce(e.status = 'done', false), e.filled_at, p.full_name,
         (select count(*)::int from jsonb_array_elements(e.fields) f where e.answers ->> (f ->> 'id') = 'no'),
         jsonb_array_length(e.fields)
    from generate_series(app.business_day() - least(greatest(p_days, 1), 60), app.business_day() - 1, interval '1 day') d
    cross join (values ('opening', 'open_'), ('closing', 'close_')) w(which, pre)
    left join public.form_templates t on t.key = w.pre || replace(p_rid::text, '-', '')
    left join public.form_entries e on e.template_id = t.id and e.restaurant_id = p_rid and e.person_id is null and e.stage = d::date::text
    left join public.people p on p.id = e.filled_by
   where app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.can(p_rid, 'control_centre', 1), false)
                                   or coalesce(app.may_audit_outside(p_rid), false))
   order by 1 desc, 2 desc
$$;
revoke all on function public.checklist_history(uuid, int) from public, anon;
grant execute on function public.checklist_history(uuid, int) to authenticated;

-- Scores ---------------------------------------------------------------------------------------------------------------
-- self_check splits self-assessments from independent audits. rank_score (Ranking) counts a critical failure as 0 and
-- leaves audits with low coverage out.
drop function if exists public.audit_scores(date, date);
create function public.audit_scores(d_from date, d_to date)
returns table (restaurant_id uuid, key text, title text, audits integer, avg_score numeric, last_score numeric, last_at timestamptz,
               self_check boolean, last_failed boolean, last_low boolean, crit_fails integer, rank_audits integer, rank_score numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  select e.restaurant_id, t.key, t.title, count(*)::int, round(avg(e.score), 1),
         (array_agg(e.score order by e.filled_at desc))[1], max(e.filled_at), not coalesce(e.independent, false),
         (array_agg(e.crit_fail order by e.filled_at desc))[1], (array_agg(e.low_coverage order by e.filled_at desc))[1],
         count(*) filter (where e.crit_fail)::int, count(*) filter (where not e.low_coverage or e.crit_fail)::int,
         round(avg(case when e.crit_fail then 0 else e.score end) filter (where not e.low_coverage or e.crit_fail), 1)
    from public.form_entries e join public.form_templates t on t.id = e.template_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
     and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor())
   group by e.restaurant_id, t.key, t.title, not coalesce(e.independent, false)
$$;
revoke all on function public.audit_scores(date, date) from public, anon;
grant execute on function public.audit_scores(date, date) to authenticated;

create or replace function public.audit_trend(p_months int default 6)
returns table (restaurant_id uuid, restaurant text, key text, title text, title_sr text, month date, independent boolean,
               audits int, avg_score numeric, crit_fails int, low int)
language sql stable security definer set search_path = public, pg_temp as $$
  select e.restaurant_id, r.name, t.key, t.title, t.title_sr, date_trunc('month', e.filled_at at time zone 'Europe/Belgrade')::date,
         coalesce(e.independent, false), count(*)::int, round(avg(e.score), 1), count(*) filter (where e.crit_fail)::int,
         count(*) filter (where e.low_coverage)::int
    from public.form_entries e join public.form_templates t on t.id = e.template_id join public.restaurants r on r.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
     and e.filled_at >= date_trunc('month', now()) - make_interval(months => least(greatest(p_months, 1), 24) - 1)
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor())
   group by 1, 2, 3, 4, 5, 6, 7
   order by 2, 4, 6, 7
$$;
revoke all on function public.audit_trend(int) from public, anon;
grant execute on function public.audit_trend(int) to authenticated;

-- The same item failed at two or more restaurants in the last 60 days.
create or replace function app.audit_recurring_rows()
returns table (key text, item_id text, label text, label_sr text, title text, title_sr text, restaurants text, n int, times int)
language sql stable security definer set search_path = public, pg_temp as $$
  select t.key, f.item_id, max(f.label), max(f.label_sr), max(t.title), max(t.title_sr),
         string_agg(distinct r.name, ', '), count(distinct f.restaurant_id)::int, count(*)::int
    from public.audit_fixes f join public.form_entries e on e.id = f.entry_id join public.form_templates t on t.id = e.template_id
    join public.restaurants r on r.id = f.restaurant_id
   where e.voided_at is null and e.filled_at >= now() - interval '60 days'
   group by t.key, f.item_id
  having count(distinct f.restaurant_id) >= 2
   order by count(distinct f.restaurant_id) desc, count(*) desc
$$;
revoke all on function app.audit_recurring_rows() from public, anon, authenticated;
create or replace function public.audit_recurring()
returns table (key text, item_id text, label text, label_sr text, title text, title_sr text, restaurants text, n int, times int)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from app.audit_recurring_rows() where app.is_owner() or app.is_ceo() or app.is_group_hr()
$$;
revoke all on function public.audit_recurring() from public, anon;
grant execute on function public.audit_recurring() to authenticated;

-- What needs an owner: empty when all is well.
create or replace function public.audit_attention()
returns table (kind text, restaurant_id uuid, n int)
language sql stable security definer set search_path = public, pg_temp as $$
  with ok as (select app.is_owner() or app.is_ceo() or app.is_group_hr() as y),
  rs as (select r.id from public.restaurants r, ok where ok.y and r.active and not app.is_head_office(r.id)
           and exists (select 1 from public.form_templates t where t.kind = 'audit' and t.active and (t.restaurant_id is null or t.restaurant_id = r.id)))
  select 'critical', e.restaurant_id, count(*)::int from public.form_entries e join rs on rs.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.voided_at is null and e.crit_fail and e.filled_at >= now() - interval '7 days' group by 2
  union all
  select 'overdue', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.severity = 'critical' and f.status <> 'done' and f.due_at < now() group by 2
  union all
  select 'repeat', f.restaurant_id, count(*)::int from public.audit_fixes f join rs on rs.id = f.restaurant_id
   where f.is_repeat and f.status <> 'done' group by 2
  union all
  select 'recurring', null::uuid, count(*)::int from app.audit_recurring_rows() x, ok where ok.y having count(*) > 0
  union all
  select 'stale', rs.id, 0 from rs where not exists (select 1 from public.form_entries e where e.restaurant_id = rs.id and e.kind = 'audit'
      and e.status = 'done' and e.voided_at is null and e.independent and e.filled_at >= now() - interval '60 days')
$$;
revoke all on function public.audit_attention() from public, anon;
grant execute on function public.audit_attention() to authenticated;

-- Cross-restaurant auditors ---------------------------------------------------------------------------------------------
create or replace function public.auditors_list() returns table (person_id uuid, full_name text, restaurant text, granted boolean, reason text, granted_at timestamptz)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.full_name, string_agg(distinct r.name, ', '), a.person_id is not null, a.reason, a.granted_at
    from public.role_assignments ra join public.people p on p.id = ra.person_id
    left join public.restaurants r on r.id = ra.restaurant_id
    left join public.audit_auditors a on a.person_id = p.id
   where (app.is_owner() or app.is_group_hr()) and ra.role::text = 'gm' and app.role_live(ra)
     and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
   group by p.id, p.full_name, a.person_id, a.reason, a.granted_at order by p.full_name
$$;
revoke all on function public.auditors_list() from public, anon;
grant execute on function public.auditors_list() to authenticated;

create or replace function public.set_auditor(p_pid uuid, p_on boolean, p_reason text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not coalesce(app.is_owner(), false) then raise exception 'Only an owner gives cross-restaurant audits' using errcode = '42501'; end if;
  if not p_on then delete from public.audit_auditors where person_id = p_pid; return; end if;
  if not app.has_gm_role(p_pid, null) then raise exception 'Cross-restaurant audits are for GMs' using errcode = '23514'; end if;
  if length(coalesce(trim(p_reason), '')) < 3 then raise exception 'Give a reason' using errcode = '23514'; end if;
  insert into public.audit_auditors (person_id, reason, granted_by) values (p_pid, left(trim(p_reason), 300), app.me())
  on conflict (person_id) do update set reason = excluded.reason, granted_by = excluded.granted_by, granted_at = now();
end $$;
revoke all on function public.set_auditor(uuid, boolean, text) from public, anon;
grant execute on function public.set_auditor(uuid, boolean, text) to authenticated;

-- Central templates -----------------------------------------------------------------------------------------------------
create or replace function public.save_audit_template(p_key text, p_title text, p_title_sr text, p_rid uuid, p_items jsonb, p_active boolean default true) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; live int := 0;
        en text; sr text; sec text; sec_en text; pts int; crit boolean; k text := p_key;
begin
  if not coalesce(app.is_group_hr() or app.is_owner(), false) then raise exception 'Only an owner or group HR changes audit templates' using errcode = '42501'; end if;
  if coalesce(k, '') <> '' then
    select * into t from public.form_templates where key = k and kind = 'audit';
    if t.id is null then raise exception 'This audit template does not exist'; end if;
  end if;
  if length(coalesce(trim(p_title), '')) < 2 or length(coalesce(trim(p_title_sr), '')) < 2 or length(p_title) > 120 or length(p_title_sr) > 120 then
    raise exception 'Give the audit a name in English and Serbian';
  end if;
  if jsonb_typeof(coalesce(p_items, 'null'::jsonb)) <> 'array' or jsonb_array_length(p_items) not between 1 and 150 then raise exception 'A template has 1 to 150 items'; end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    sec := btrim(coalesce(x ->> 'section', '')); sec_en := btrim(coalesce(x ->> 'section_en', ''));
    if length(en) not between 2 and 200 or length(sr) not between 2 and 200 then raise exception 'Each item needs its text in English and Serbian'; end if;
    if length(sec) not between 2 and 80 or length(sec_en) not between 2 and 80 then raise exception 'Each item needs its section in English and Serbian'; end if;
    pts := coalesce((x ->> 'points')::int, 10);
    if pts not between 1 and 100 then raise exception 'Points are 1 to 100'; end if;
    crit := coalesce((x ->> 'critical')::boolean, false);
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9_]{2,20}$' or iid = any(used) or iid in ('notes', 'faults') then iid := 'x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8); end if;
    used := used || iid;
    if not coalesce((x ->> 'retired')::boolean, false) then live := live + 1; end if;
    out_ := out_ || jsonb_strip_nulls(jsonb_build_object('id', iid, 'type', 'check', 'section', sec, 'section_en', sec_en, 'label', en, 'label_sr', sr,
              'points', pts, 'critical', crit, 'photo_required', coalesce((x ->> 'photo_required')::boolean, crit),
              'severity', case when x ->> 'severity' in ('major', 'minor') and not crit then x ->> 'severity' end,
              'retired', case when coalesce((x ->> 'retired')::boolean, false) then true end));
  end loop;
  if live = 0 then raise exception 'Keep at least one item'; end if;
  if t.id is null then
    k := 'audit_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
    insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields, active)
    values (k, 'audit', trim(p_title), trim(p_title_sr), p_rid,
            out_ || '[{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}]'::jsonb, p_active);
  else
    update public.form_templates set title = trim(p_title), title_sr = trim(p_title_sr), restaurant_id = p_rid, active = p_active,
           version = version + 1, updated_at = now(),
           fields = out_ || coalesce((select jsonb_agg(f) from jsonb_array_elements(t.fields) f where f ->> 'type' <> 'check'), '[]'::jsonb)
     where id = t.id;
  end if;
  return k;
end $$;
revoke all on function public.save_audit_template(text, text, text, uuid, jsonb, boolean) from public, anon;
grant execute on function public.save_audit_template(text, text, text, uuid, jsonb, boolean) to authenticated;

-- The daily digest: audit lines were never counted (the area asked for did not exist); overdue actions are "act now".
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure, 'f.kind = ''audit'' and f.status = ''open'' and app.can(f.restaurant_id, ''audits'', 1)',
  'f.kind = ''audit'' and f.status = ''open'' and app.can(f.restaurant_id, ''rota_edit'', 2) and (not coalesce(f.independent, false) or f.started_by = person)');
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure, 'f.status = ''open'' and app.can(f.restaurant_id, ''audits'', 1)',
  'f.status = ''open'' and app.can(f.restaurant_id, ''rota_edit'', 2)');
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure, 'where f.restaurant_id = any(rids) and f.status = ''open'' and f.person_id <> person;
  a := a + x;',
  'where f.restaurant_id = any(rids) and f.status = ''open'' and f.person_id <> person;
  a := a + x;
  select count(*) into x from public.audit_fixes f where f.status = ''open'' and f.due_at < now()
     and (f.assignee = person or (f.restaurant_id = any(rids) and app.has_gm_role(person, f.restaurant_id)));
  a := a + x;');

-- The new and reviewed checklists ----------------------------------------------------------------------------------------
insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields) values
('audit_foh', 'audit', 'Front-of-house service audit', 'Kontrola: usluga u sali', null, $j$[
{"id": "f01", "type": "check", "section": "Doček", "section_en": "Arrival", "points": 20, "label": "Guests are greeted within one minute", "label_sr": "Gosti su pozdravljeni u roku od jednog minuta", "critical": false, "photo_required": false},
{"id": "f02", "type": "check", "section": "Doček", "section_en": "Arrival", "points": 10, "label": "Reservation checked and the table ready on time", "label_sr": "Rezervacija proverena i sto spreman na vreme", "critical": false, "photo_required": false},
{"id": "f03", "type": "check", "section": "Doček", "section_en": "Arrival", "points": 10, "label": "Menus clean, complete and handed to every guest", "label_sr": "Jelovnici čisti, potpuni i uručeni svakom gostu", "critical": false, "photo_required": false},
{"id": "f04", "type": "check", "section": "Doček", "section_en": "Arrival", "points": 20, "label": "Staff uniform and appearance in order", "label_sr": "Uniforma i izgled osoblja uredni", "critical": false, "photo_required": false},
{"id": "f05", "type": "check", "section": "Usluga", "section_en": "Service", "points": 20, "label": "Drinks offered within three minutes", "label_sr": "Piće ponuđeno u roku od tri minuta", "critical": false, "photo_required": false},
{"id": "f06", "type": "check", "section": "Usluga", "section_en": "Service", "points": 30, "label": "Allergen questions answered correctly and passed to the kitchen", "label_sr": "Na pitanja o alergenima tačno odgovoreno i preneto kuhinji", "critical": true, "photo_required": true},
{"id": "f07", "type": "check", "section": "Usluga", "section_en": "Service", "points": 20, "label": "Waiter knows the dishes, specials and what is sold out", "label_sr": "Konobar zna jela, ponudu dana i šta je nestalo", "critical": false, "photo_required": false},
{"id": "f08", "type": "check", "section": "Usluga", "section_en": "Service", "points": 20, "label": "Order repeated back and entered in the till", "label_sr": "Porudžbina ponovljena gostu i otkucana u kasu", "critical": false, "photo_required": false},
{"id": "f09", "type": "check", "section": "Usluga", "section_en": "Service", "points": 20, "label": "Food and drinks served to the right guest without asking", "label_sr": "Jela i pića posluženi pravom gostu bez pitanja", "critical": false, "photo_required": false},
{"id": "f10", "type": "check", "section": "Usluga", "section_en": "Service", "points": 20, "label": "Table checked within two minutes of the main course", "label_sr": "Sto proveren u roku od dva minuta po posluženju glavnog jela", "critical": false, "photo_required": false},
{"id": "f11", "type": "check", "section": "Usluga", "section_en": "Service", "points": 10, "label": "Empty plates and glasses cleared promptly", "label_sr": "Prazni tanjiri i čaše blagovremeno sklonjeni", "critical": false, "photo_required": false},
{"id": "f12", "type": "check", "section": "Usluga", "section_en": "Service", "points": 10, "label": "Dessert or coffee offered", "label_sr": "Ponuđen desert ili kafa", "critical": false, "photo_required": false},
{"id": "f13", "type": "check", "section": "Naplata i ispraćaj", "section_en": "Payment and farewell", "points": 20, "label": "Bill brought quickly and correct", "label_sr": "Račun donet brzo i tačan", "critical": false, "photo_required": false},
{"id": "f14", "type": "check", "section": "Naplata i ispraćaj", "section_en": "Payment and farewell", "points": 30, "label": "Fiscal receipt given to the guest", "label_sr": "Gostu izdat fiskalni račun", "critical": true, "photo_required": true},
{"id": "f15", "type": "check", "section": "Naplata i ispraćaj", "section_en": "Payment and farewell", "points": 20, "label": "Complaints heard, solved and recorded", "label_sr": "Reklamacije saslušane, rešene i zabeležene", "critical": false, "photo_required": false},
{"id": "f16", "type": "check", "section": "Naplata i ispraćaj", "section_en": "Payment and farewell", "points": 10, "label": "Guests thanked and seen off", "label_sr": "Gostima se zahvalilo i ispraćeni su", "critical": false, "photo_required": false},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}]$j$::jsonb),
('audit_clean', 'audit', 'Cleanliness audit', 'Kontrola: čistoća restorana', null, $j$[
{"id": "c01", "type": "check", "section": "Sala", "section_en": "Dining room", "points": 20, "label": "Floor clean, dry and free of litter", "label_sr": "Pod čist, suv i bez otpadaka", "critical": false, "photo_required": true},
{"id": "c02", "type": "check", "section": "Sala", "section_en": "Dining room", "points": 20, "label": "Tables, chairs and banquettes clean", "label_sr": "Stolovi, stolice i separei čisti", "critical": false, "photo_required": true},
{"id": "c03", "type": "check", "section": "Sala", "section_en": "Dining room", "points": 20, "label": "Cutlery, glasses and linen clean", "label_sr": "Escajg, čaše i stoljnaci čisti", "critical": false, "photo_required": false},
{"id": "c04", "type": "check", "section": "Sala", "section_en": "Dining room", "points": 10, "label": "Windows, mirrors and lamps clean", "label_sr": "Prozori, ogledala i lampe čisti", "critical": false, "photo_required": false},
{"id": "c05", "type": "check", "section": "Sala", "section_en": "Dining room", "points": 10, "label": "Menus and condiment sets clean", "label_sr": "Jelovnici i setovi sa začinima čisti", "critical": false, "photo_required": false},
{"id": "c06", "type": "check", "section": "Toaleti", "section_en": "Toilets", "points": 30, "label": "Toilets, basins and floor clean", "label_sr": "Šolje, lavaboi i pod čisti", "critical": true, "photo_required": true},
{"id": "c07", "type": "check", "section": "Toaleti", "section_en": "Toilets", "points": 20, "label": "Soap, paper and hand drying stocked", "label_sr": "Sapun, papir i peškiri dopunjeni", "critical": false, "photo_required": true},
{"id": "c08", "type": "check", "section": "Toaleti", "section_en": "Toilets", "points": 10, "label": "Cleaning record on the door filled in today", "label_sr": "Evidencija čišćenja na vratima popunjena danas", "critical": false, "photo_required": false},
{"id": "c09", "type": "check", "section": "Toaleti", "section_en": "Toilets", "points": 10, "label": "No bad smell, ventilation working", "label_sr": "Nema neprijatnog mirisa, ventilacija radi", "critical": false, "photo_required": false},
{"id": "c10", "type": "check", "section": "Ulaz i terasa", "section_en": "Entrance and terrace", "points": 10, "label": "Entrance and pavement clean", "label_sr": "Ulaz i trotoar čisti", "critical": false, "photo_required": false},
{"id": "c11", "type": "check", "section": "Ulaz i terasa", "section_en": "Entrance and terrace", "points": 10, "label": "Terrace furniture, ashtrays and planters clean", "label_sr": "Nameštaj na terasi, pepeljare i žardinjere čisti", "critical": false, "photo_required": false},
{"id": "c12", "type": "check", "section": "Pozadina", "section_en": "Back of house", "points": 20, "label": "Staff room and changing room clean and tidy", "label_sr": "Prostorija za osoblje i garderoba čiste i uredne", "critical": false, "photo_required": false},
{"id": "c13", "type": "check", "section": "Pozadina", "section_en": "Back of house", "points": 20, "label": "Storage areas tidy, nothing on the floor", "label_sr": "Magacini uredni, ništa nije na podu", "critical": false, "photo_required": true},
{"id": "c14", "type": "check", "section": "Pozadina", "section_en": "Back of house", "points": 20, "label": "Cleaning chemicals labelled and stored away from food", "label_sr": "Hemija za čišćenje obeležena i odvojena od hrane", "critical": true, "photo_required": true},
{"id": "c15", "type": "check", "section": "Pozadina", "section_en": "Back of house", "points": 10, "label": "Mops and cloths clean and stored dry", "label_sr": "Džogeri i krpe čisti i odloženi suvi", "critical": false, "photo_required": false},
{"id": "c16", "type": "check", "section": "Otpad i štetočine", "section_en": "Bins and pests", "points": 20, "label": "Bins closed, emptied and clean", "label_sr": "Kante zatvorene, ispražnjene i čiste", "critical": false, "photo_required": true},
{"id": "c17", "type": "check", "section": "Otpad i štetočine", "section_en": "Bins and pests", "points": 30, "label": "No signs of insects or rodents", "label_sr": "Nema tragova insekata ni glodara", "critical": true, "photo_required": true},
{"id": "c18", "type": "check", "section": "Otpad i štetočine", "section_en": "Bins and pests", "points": 10, "label": "Grease trap and drains clean", "label_sr": "Separator masti i slivnici čisti", "critical": false, "photo_required": false},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}]$j$::jsonb),
('audit_openclose', 'audit', 'Opening and closing audit', 'Kontrola: otvaranje i zatvaranje', null, $j$[
{"id": "o01", "type": "check", "section": "Otvaranje", "section_en": "Opening", "points": 30, "label": "Opening checklist finished every day in the last 14 days", "label_sr": "Lista za otvaranje završena svakog dana u poslednjih 14 dana", "critical": false, "photo_required": false},
{"id": "o02", "type": "check", "section": "Otvaranje", "section_en": "Opening", "points": 20, "label": "Opening checklist finished before guests arrive", "label_sr": "Lista za otvaranje završena pre dolaska gostiju", "critical": false, "photo_required": false},
{"id": "o03", "type": "check", "section": "Otvaranje", "section_en": "Opening", "points": 30, "label": "Fridge and freezer temperatures written down at opening", "label_sr": "Temperature frižidera i zamrzivača upisane pri otvaranju", "critical": true, "photo_required": true},
{"id": "o04", "type": "check", "section": "Otvaranje", "section_en": "Opening", "points": 10, "label": "Cash float counted and recorded", "label_sr": "Kusur prebrojan i upisan", "critical": false, "photo_required": false},
{"id": "o05", "type": "check", "section": "Zatvaranje", "section_en": "Closing", "points": 30, "label": "Closing checklist finished every day in the last 14 days", "label_sr": "Lista za zatvaranje završena svakog dana u poslednjih 14 dana", "critical": false, "photo_required": false},
{"id": "o06", "type": "check", "section": "Zatvaranje", "section_en": "Closing", "points": 30, "label": "Gas, ovens and fryers confirmed off", "label_sr": "Potvrđeno da su gas, rerne i friteze isključeni", "critical": true, "photo_required": true},
{"id": "o07", "type": "check", "section": "Zatvaranje", "section_en": "Closing", "points": 20, "label": "Doors locked and alarm set", "label_sr": "Vrata zaključana i alarm uključen", "critical": false, "photo_required": false},
{"id": "o08", "type": "check", "section": "Zatvaranje", "section_en": "Closing", "points": 20, "label": "Food covered, dated and put away", "label_sr": "Hrana pokrivena, datirana i odložena", "critical": false, "photo_required": true},
{"id": "o09", "type": "check", "section": "Kvalitet provere", "section_en": "Quality of the checks", "points": 20, "label": "Every No has a note and was followed up", "label_sr": "Svako Ne ima napomenu i nešto je preduzeto", "critical": false, "photo_required": false},
{"id": "o10", "type": "check", "section": "Kvalitet provere", "section_en": "Quality of the checks", "points": 30, "label": "What is ticked matches what you find on a walk-through", "label_sr": "Ono što je štiklirano odgovara stanju na licu mesta", "critical": false, "photo_required": true},
{"id": "o11", "type": "check", "section": "Kvalitet provere", "section_en": "Quality of the checks", "points": 10, "label": "Checklist filled in by the person who did the check", "label_sr": "Listu popunjava osoba koja je proverila", "critical": false, "photo_required": false},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}]$j$::jsonb)
on conflict (key) do nothing;
create temp table g_rev (key text, id text, en text, sr text, retire boolean, photo boolean) on commit drop;
insert into g_rev values
('audit_kitchen', 'k09', null, null, false, true),
('audit_kitchen', 'k18', null, null, false, true),
('audit_kitchen', 'k24', null, null, false, true),
('audit_kitchen', 'k38', 'No cardboard or wooden crates in food storage', 'Bez kartonske i drvene ambalaže u skladištu namirnica', false, false),
('audit_kitchen', 'k39', 'Food kept at the right temperature', 'Namirnice na odgovarajućoj temperaturi', false, false),
('audit_kitchen', 'k40', 'Food used correctly and within its use-by date', 'Pravilna upotreba namirnica u roku', false, false),
('audit_kitchen', 'k54', 'No containers stacked straight onto food', 'Lodne se ne slažu direktno na hranu', false, false),
('audit_kitchen', 'k66', 'Lower store: cold rooms clean', 'Donji magacin: higijena komora', false, false),
('audit_kitchen', 'k67', 'Lower store: floor clean', 'Donji magacin: higijena poda', false, false),
('audit_kitchen', 'k68', 'Lower store: shelves clean', 'Donji magacin: higijena polica', false, false),
('audit_kitchen', 'k69', 'Lower store: use-by dates in order', 'Donji magacin: rokovi trajanja', false, false),
('audit_kitchen', 'k70', 'Lower store: goods put away cold in time', 'Donji magacin: roba blagovremeno rashlađena', false, false),
('audit_kitchen', 'k71', 'Lower store: first in, first out', 'Donji magacin: FIFO', false, false),
('audit_kitchen', 'k77', 'Pest control record (Intervent)', 'Evidencija dezinsekcije i deratizacije (Intervent)', false, false),
('audit_kitchen', 'k81', null, null, true, false),
('audit_bar', 'b09', null, null, false, true),
('audit_bar', 'b12', 'Service station tidy', 'Urednost bočnog šanka', false, false),
('audit_pastry', 'p02', null, null, false, true),
('audit_pastry', 'p09', null, null, false, true),
('audit_pastry', 'p18', 'Delivered goods within use-by dates', 'Rokovi isporučene robe u redu', false, false);
create temp table g_add (key text primary key, items jsonb) on commit drop;
insert into g_add values
('audit_kitchen', $j$[
{"id": "k82", "type": "check", "section": "Higijensko stanje", "section_en": "Hygiene", "points": 30, "label": "Hand wash station stocked and hands washed", "label_sr": "Mesto za pranje ruku opremljeno i ruke se peru", "critical": true, "photo_required": true},
{"id": "k83", "type": "check", "section": "Urednost u toku rada", "section_en": "Tidiness during service", "points": 30, "label": "Raw and cooked food kept apart, separate boards", "label_sr": "Sirova i termički obrađena hrana odvojene, posebne daske", "critical": true, "photo_required": true},
{"id": "k84", "type": "check", "section": "Higijensko stanje", "section_en": "Hygiene", "points": 30, "label": "No signs of insects or rodents", "label_sr": "Nema tragova insekata ni glodara", "critical": true, "photo_required": true},
{"id": "k85", "type": "check", "section": "Urednost u toku rada", "section_en": "Tidiness during service", "points": 20, "label": "Allergens known and marked", "label_sr": "Alergeni poznati i obeleženi", "critical": false, "photo_required": false},
{"id": "k86", "type": "check", "section": "Urednost u toku rada", "section_en": "Tidiness during service", "points": 20, "label": "Cooling and reheating done in time and recorded", "label_sr": "Hlađenje i podgrevanje na vreme i evidentirano", "critical": false, "photo_required": false},
{"id": "k87", "type": "check", "section": "Urednost u toku rada", "section_en": "Tidiness during service", "points": 10, "label": "Cuts covered; nobody ill handles food", "label_sr": "Posekotine pokrivene; bolestan ne radi sa hranom", "critical": false, "photo_required": false}]$j$::jsonb),
('audit_bar', $j$[
{"id": "b31", "type": "check", "section": "Šank", "section_en": "Bar", "points": 30, "label": "Ice scoop kept outside the ice", "label_sr": "Lopatica za led stoji van leda", "critical": false, "photo_required": false},
{"id": "b32", "type": "check", "section": "Šank", "section_en": "Bar", "points": 20, "label": "Glasses clean and not chipped", "label_sr": "Čaše čiste i neokrnjene", "critical": false, "photo_required": false},
{"id": "b33", "type": "check", "section": "Šank", "section_en": "Bar", "points": 30, "label": "Hand wash station stocked and used", "label_sr": "Mesto za pranje ruku opremljeno i koristi se", "critical": true, "photo_required": true}]$j$::jsonb),
('audit_pastry', $j$[
{"id": "p33", "type": "check", "section": "Higijensko stanje", "section_en": "Hygiene", "points": 30, "label": "Hand wash station stocked and used", "label_sr": "Mesto za pranje ruku opremljeno i koristi se", "critical": true, "photo_required": true},
{"id": "p34", "type": "check", "section": "Kvalitet kolača", "section_en": "Cake quality", "points": 30, "label": "Allergens (nuts, egg, gluten, milk) marked on every cake", "label_sr": "Alergeni (orašasti plodovi, jaja, gluten, mleko) obeleženi na svakom kolaču", "critical": true, "photo_required": true},
{"id": "p35", "type": "check", "section": "Kvalitet kolača", "section_en": "Cake quality", "points": 30, "label": "Cream and egg products kept chilled", "label_sr": "Kremovi i proizvodi sa jajima na hladnom", "critical": false, "photo_required": false}]$j$::jsonb);
update public.form_templates t set version = t.version + 1, updated_at = now(), fields = (
    select jsonb_agg(x.f order by x.o, x.o2) from (
      select case when y.f ->> 'type' = 'check' then 0 else 2 end as o, y.o as o2,
             y.f || case when y.f ->> 'type' = 'check' then jsonb_build_object('photo_required', coalesce((y.f ->> 'critical')::boolean, false) or coalesce(r.photo, false)) else '{}'::jsonb end
                 || coalesce(case when r.en is not null then jsonb_build_object('label', r.en, 'label_sr', r.sr) end, '{}'::jsonb)
                 || case when coalesce(r.retire, false) then '{"retired": true}'::jsonb else '{}'::jsonb end as f
        from jsonb_array_elements(t.fields) with ordinality y(f, o) left join g_rev r on r.key = t.key and r.id = y.f ->> 'id'
      union all
      select 1, a.o, a.f from g_add g, jsonb_array_elements(g.items) with ordinality a(f, o)
       where g.key = t.key and not exists (select 1 from jsonb_array_elements(t.fields) z where z ->> 'id' = a.f ->> 'id')) x)
 where t.kind = 'audit' and t.key in ('audit_kitchen', 'audit_bar', 'audit_pastry');

-- Audits already done: real percentage beside "Failed - critical", self or independent, and actions with a deadline.
do $$ begin
  perform set_config('app.linking', 'on', true);
  update public.form_entries e set independent = app.audit_independent(coalesce(e.filled_by, e.started_by), e.restaurant_id,
      coalesce((e.filled_at at time zone 'Europe/Belgrade')::date, e.due_on)) where e.kind = 'audit';
  update public.form_entries e set (sections, score, crit_fail, low_coverage) =
      (select r.sections, r.score, r.crit_fail, r.low_coverage from app.audit_result(e.fields, e.answers) r)
   where e.kind = 'audit' and e.status = 'done';
  perform set_config('app.linking', 'off', true);
end $$;
update public.audit_fixes a set
    severity = coalesce((select app.audit_severity(f) from public.form_entries e, jsonb_array_elements(e.fields) f where e.id = a.entry_id and f ->> 'id' = a.item_id limit 1), 'minor'),
    assignee = app.audit_default_assignee(a.restaurant_id, (select e.filled_by from public.form_entries e where e.id = a.entry_id));
-- old open actions get their time from today, so nothing is born overdue
update public.audit_fixes set due_at = app.audit_deadline(severity, case when status = 'open' then now() else created_at end) where due_at is null;

commit;
