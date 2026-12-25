-- v245: Claude helps with audits: looks at one photo and drafts the note, compares the photo of a fix with the one of the finding,
-- and writes a short summary of a finished audit. It never answers a question, gives points or closes a fix.
-- Only the comparison and the summary are kept, next to what they are about. The names in the notes are taken out before anything is sent.
alter table public.ai_runs drop constraint ai_runs_kind_check;
alter table public.ai_runs add constraint ai_runs_kind_check check (kind in ('sop_questions', 'assistant', 'audit_photo', 'audit_compare', 'audit_summary'));
alter table public.audit_fixes add column ai_look jsonb;
alter table public.form_entries add column ai_summary jsonb;
comment on column public.audit_fixes.ai_look is 'What Claude saw when it compared the two photos: {fix_photo, clear, same, en, sr, left_en, left_sr}. A person verifies';
comment on column public.form_entries.ai_summary is 'The one-minute summary of a finished audit, written by Claude: {at, better, weak, needs}, each a list of {en, sr}';

create function public.ai_audit_photo_start(p_entry uuid, p_item text, p_path text) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare e public.form_entries; f jsonb;
begin
  select * into e from public.form_entries where id = p_entry and kind = 'audit';
  if e.id is null or not app.strong_session() or not app.may_fill_audit(p_entry) then raise exception 'You cannot fill in this form' using errcode = '42501'; end if;
  if e.status <> 'open' then raise exception 'This audit is already saved. Open it from Done audits' using errcode = '22023'; end if;
  select x into f from jsonb_array_elements(e.fields) x where x ->> 'id' = p_item and x ->> 'type' = 'check';
  if f is null or p_path is null or left(p_path, length(e.restaurant_id::text || '/' || e.id || '/' || p_item || '-')) <> e.restaurant_id::text || '/' || e.id || '/' || p_item || '-'
     or not app.storage_has('audit-photos', p_path) then
    raise exception 'That photo does not belong to this audit' using errcode = '22023';
  end if;
  return jsonb_build_object('run', app.ai_open('audit_photo', null, 200), 'path', p_path, 'label', f ->> 'label', 'label_sr', f ->> 'label_sr', 'section', coalesce(f ->> 'section_en', f ->> 'section'));
end $f$;

create function public.ai_audit_compare_start(p_fix uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix;
  select * into e from public.form_entries where id = a.entry_id;
  if a.id is null or not coalesce(app.strong_session() and (app.audit_manages(a.restaurant_id) or app.is_group_hr() or e.filled_by = app.me() or app.runs_kitchen_fix(a.entry_id, a.restaurant_id)), false) then
    raise exception 'You cannot open this file' using errcode = '42501';
  end if;
  if a.photo is null or a.fix_photo is null or a.status not in ('verify', 'done') or not app.storage_has('audit-photos', a.photo) or not app.storage_has('audit-photos', a.fix_photo) then
    raise exception 'Both photos are needed: of the finding and of the fix' using errcode = '22023';
  end if;
  if a.ai_look ->> 'fix_photo' = a.fix_photo then return jsonb_build_object('look', a.ai_look); end if;
  perform public.log_photo_open('audit-photos', a.photo); perform public.log_photo_open('audit-photos', a.fix_photo);
  return jsonb_build_object('run', app.ai_open('audit_compare', null, 60), 'before', a.photo, 'after', a.fix_photo, 'label', a.label, 'label_sr', a.label_sr, 'note', a.note, 'fix_note', a.fix_note);
end $f$;

-- The facts for the summary come from the database: Claude only puts them into words.
create function public.ai_audit_summary_start(p_entry uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare e public.form_entries; t public.form_templates; q jsonb; late jsonb; prev numeric;
begin
  select * into e from public.form_entries where id = p_entry and kind = 'audit';
  if e.id is null or not coalesce(app.strong_session() and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_group_hr() or e.filled_by = app.me()
       or app.lead_audit_entry(p_entry) or (app.is_group_chef() and app.chef_audit_entry(p_entry))), false) then
    raise exception 'You cannot open this audit' using errcode = '42501';
  end if;
  if e.status <> 'done' or e.voided_at is not null then raise exception 'Finish the audit first' using errcode = '22023'; end if;
  if e.ai_summary is not null then return jsonb_build_object('summary', e.ai_summary); end if;
  select * into t from public.form_templates where id = e.template_id;
  -- every question of this audit that is not right now, or was not right the last time it was asked
  select jsonb_agg(jsonb_build_object('q', x.lab, 'q_sr', x.lab_sr, 'critical', x.crit, 'now', x.a, 'note', x.note, 'before', x.b,
           'times', (select count(*) from public.audit_fixes z join public.form_entries y on y.id = z.entry_id where y.template_id = e.template_id and z.restaurant_id = e.restaurant_id and z.item_id = x.id
                        and z.status <> 'cancelled' and z.created_at > e.filled_at - interval '180 days' and z.created_at <= e.filled_at)) order by x.crit desc, x.pts desc) into q
    from (select f ->> 'id' as id, f ->> 'label' as lab, f ->> 'label_sr' as lab_sr, coalesce((f ->> 'critical')::boolean, false) as crit, coalesce((f ->> 'points')::numeric, 0) as pts,
                 e.answers ->> (f ->> 'id') as a, e.answers ->> (f ->> 'id' || '_note') as note,
                 (select p.answers ->> (f ->> 'id') from public.form_entries p where p.template_id = e.template_id and p.restaurant_id = e.restaurant_id and p.kind = 'audit' and p.status = 'done'
                     and p.voided_at is null and p.filled_at < e.filled_at and p.answers ->> (f ->> 'id') in ('yes', 'partly', 'no') order by p.filled_at desc limit 1) as b
            from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') x
   where x.a in ('partly', 'no') or (x.a = 'yes' and x.b in ('partly', 'no'));
  select jsonb_agg(jsonb_build_object('q', z.label, 'q_sr', z.label_sr, 'due', (z.due_at at time zone 'Europe/Belgrade')::date) order by z.due_at) into late
    from (select a.* from public.audit_fixes a join public.form_entries y on y.id = a.entry_id where y.template_id = e.template_id and a.restaurant_id = e.restaurant_id and a.status = 'open' and a.due_at < now() order by a.due_at limit 8) z;
  -- only the same kind of audit is compared: full with full, by the same side
  if not e.is_short then
    select p.score into prev from public.form_entries p where p.template_id = e.template_id and p.restaurant_id = e.restaurant_id and p.kind = 'audit' and p.status = 'done' and p.voided_at is null and not p.is_short
       and coalesce(p.independent, false) = coalesce(e.independent, false) and p.filled_at < e.filled_at order by p.filled_at desc limit 1;
  end if;
  return jsonb_build_object('run', app.ai_open('audit_summary', null, 40), 'title', t.title, 'score', e.score, 'previous', prev, 'failed', e.crit_fail, 'short', e.is_short,
    'asked', (select count(*) from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check'), 'items', coalesce(q, '[]'::jsonb), 'late', coalesce(late, '[]'::jsonb));
end $f$;

-- Kept by the function itself, after the request was opened with the person's own rights.
create function public.ai_audit_keep(p_run uuid, p_fix uuid, p_entry uuid, p_data jsonb) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if not exists (select 1 from public.ai_runs where id = p_run and status = 'running' and kind = case when p_fix is not null then 'audit_compare' else 'audit_summary' end) then return; end if;
  if p_fix is not null then update public.audit_fixes set ai_look = p_data where id = p_fix and fix_photo = p_data ->> 'fix_photo';
  else update public.form_entries set ai_summary = p_data where id = p_entry and status = 'done' and ai_summary is null; end if;
end $f$;

revoke all on function public.ai_audit_photo_start(uuid, text, text), public.ai_audit_compare_start(uuid), public.ai_audit_summary_start(uuid), public.ai_audit_keep(uuid, uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function public.ai_audit_photo_start(uuid, text, text), public.ai_audit_compare_start(uuid), public.ai_audit_summary_start(uuid) to authenticated;
grant execute on function public.ai_audit_keep(uuid, uuid, uuid, jsonb) to service_role;
