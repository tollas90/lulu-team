-- v242: an audit question can hold up to six photos (the first in <id>_photo as before, the others in <id>_more), and a corrective
-- action carries them all. A photo nobody uses any more (replaced or removed) is kept 90 days, like the photos of items that were fine.
alter table public.audit_fixes add column if not exists photos jsonb;
comment on column public.audit_fixes.photos is 'The further photos of the finding; the first one is in photo';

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
                and x.voided_at is null and x.filled_at <= e.filled_at and coalesce(x.independent, false) = coalesce(e.independent, false)
              order by x.filled_at desc limit 3) l),
         coalesce(e.filled_at, now())
  from jsonb_array_elements(e.fields) f
  where f ->> 'type' = 'check' and e.answers ->> (f ->> 'id') in ('partly', 'no')
  on conflict (entry_id, item_id) do nothing;
  update public.audit_fixes set first_due = due_at where entry_id = entry and first_due is null;
end $function$;

CREATE OR REPLACE FUNCTION public.my_audit_actions()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'entry_id', f.entry_id, 'restaurant_id', f.restaurant_id, 'restaurant', r.name,
           'label', f.label, 'label_sr', f.label_sr, 'severity', f.severity, 'due_at', f.due_at, 'status', f.status, 'note', f.note, 'photo', f.photo, 'photos', f.photos,
           'fix_note', f.fix_note, 'fix_photo', f.fix_photo, 'independent', coalesce(e.independent, false),
           'photo_needed', coalesce(e.independent, false) and exists (select 1 from jsonb_array_elements(e.fields) x where x ->> 'id' = f.item_id and coalesce((x ->> 'photo_required')::boolean, false)),
           'verify_note', f.verify_note, 'mine', f.assignee = app.me(), 'overdue', f.status = 'open' and f.due_at < now()) order by f.due_at), '[]'::jsonb)
    from public.audit_fixes f join public.restaurants r on r.id = f.restaurant_id join public.form_entries e on e.id = f.entry_id
   where app.me() is not null and f.status not in ('done', 'cancelled')
     and ((f.assignee = app.me() and f.status = 'open')
          or (f.status = 'verify' and f.fixed_by is distinct from app.me() and app.strong_session()
              and (app.owns(f.restaurant_id) or e.filled_by = app.me() or (app.is_group_chef() and app.chef_audit_entry(f.entry_id)) or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), f.restaurant_id)))))
$function$;

CREATE OR REPLACE FUNCTION app.trim_audit_photos()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int := 0;
begin
  if to_regclass('storage.objects') is null then return 0; end if;
  insert into app.storage_delete_queue (bucket, path) select o.bucket_id, o.name from storage.objects o
  where o.bucket_id = 'audit-photos' and (
        o.created_at < now() - interval '3 years'
     or (o.created_at < now() - interval '90 days' and not exists (
           select 1 from public.form_entries e
           where e.id = app.try_uuid((storage.foldername(o.name))[2])
             and (e.answers ->> split_part(storage.filename(o.name), '-', 1)) in ('partly', 'no')
             and strpos(e.answers::text, o.name) > 0)
         and not exists (select 1 from public.audit_fixes a where a.fix_photo = o.name)))
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
exception when others then
  raise notice 'Audit photos not trimmed (%).', sqlerrm;
  return 0;
end $function$;

CREATE OR REPLACE FUNCTION app.file_expired(bkt text, p text, made timestamp with time zone)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if bkt = 'clock-photos' then return made < now() - interval '90 days'; end if;
  if bkt = 'issue-photos' then return made < now() - interval '5 years'; end if;
  if bkt = 'audit-photos' then
    return made < now() - interval '3 years' or (made < now() - interval '90 days'
      and not exists (select 1 from public.form_entries e where e.id = app.try_uuid(split_part(p, '/', 2))
                        and (e.answers ->> split_part(split_part(p, '/', 3), '-', 1)) in ('partly', 'no') and strpos(e.answers::text, p) > 0)
      and not exists (select 1 from public.audit_fixes a where a.fix_photo = p));
  end if;
  return false;
end $function$;
