-- Round 122: opening lists and deliveries before 06:00 belong to the new day; the witness reads the float reason and what the other payments were.

-- the day an opening list or a delivery belongs to: from 04:00 the new day, for the baker and the breakfast crew; closing lists follow the trading day (06:00)
create or replace function app.list_day(which text) returns date language sql stable set search_path = public, pg_temp as
$$ select case when which like '%opening' then (now() at time zone 'Europe/Belgrade' - interval '4 hours')::date else app.business_day() end $$;
revoke all on function app.list_day(text) from public;

CREATE OR REPLACE FUNCTION public.today_checklists()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
      'which', app.check_which(t.key),
      'fields', coalesce(e.fields, t.fields), 'items', t.fields, 'answers', coalesce(e.answers, '{}'::jsonb),
      'done', coalesce(e.status = 'done', false), 'by', p.full_name, 'at', e.filled_at,
      'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'original', case when e.corrected_at is not null then e.original_answers end,
      'can_edit', app.can(r.id, 'hr_records', 2) and (t.key not like 'k%' or app.group_chef_id() is null or app.ac_group()),
      'before_opening', coalesce(r.opening_date > app.business_day(), false))
      order by r.name, array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key))), '[]'::jsonb)
  from public.restaurants r
  join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active
  left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text
  left join public.people p on p.id = e.filled_by
  left join public.people c on c.id = e.corrected_by
  where auth.uid() is not null and app.me() is not null and r.active and not app.is_head_office(r.id) and (coalesce(r.opening_date, app.business_day()) <= app.business_day() or t.key like 'k%')
    and (app.manages(r.id) or app.on_shift(r.id))
$function$;

CREATE OR REPLACE FUNCTION public.save_checklist(p_rid uuid, p_which text, p_ans jsonb, p_finish boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; e public.form_entries; bd date := app.list_day(p_which); clean jsonb; f jsonb; k text; v text; missing int := 0; nonote text; bad boolean; changed boolean;
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(coalesce(p_ans, '{}'::jsonb)) <> 'object' then raise exception 'Pick the opening or the closing checklist'; end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if t.id is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
  values (t.id, t.version, t.fields, p_rid, bd::text, bd, 'checklist', app.me())
  on conflict do nothing;
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text for update;
  if e.status = 'done' and not app.manages(p_rid) then raise exception 'This checklist is already finished. A manager can correct it' using errcode = '42501'; end if;
  clean := e.answers;
  for f in select * from jsonb_array_elements(e.fields) loop
    k := f ->> 'id';
    if coalesce(p_ans, '{}') ? k then
      v := btrim(coalesce(p_ans ->> k, ''));
      if v = '' then clean := clean - k;
      elsif f ->> 'type' = 'number' then
        v := replace(v, ',', '.');
        if v !~ '^-?[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'Type a number for: %', f ->> 'label' using errcode = '22023'; end if;
        clean := clean || jsonb_build_object(k, v);
      elsif v in ('yes', 'no') then clean := clean || jsonb_build_object(k, v);
      else raise exception 'Pick Yes or No for: %', f ->> 'label'; end if;
    end if;
    if coalesce(p_ans, '{}') ? (k || '_note') then
      v := left(btrim(coalesce(p_ans ->> (k || '_note'), '')), 200);
      if v = '' then clean := clean - (k || '_note'); else clean := clean || jsonb_build_object(k || '_note', v); end if;
    end if;
    bad := case when not clean ? k then false
                when f ->> 'type' = 'number' then coalesce((clean ->> k)::numeric < (f ->> 'min')::numeric, false) or coalesce((clean ->> k)::numeric > (f ->> 'max')::numeric, false)
                else clean ->> k = 'no' end;
    if not clean ? k then
      if not coalesce((f ->> 'optional')::boolean, false) then missing := missing + 1; end if;
    elsif bad and length(coalesce(clean ->> (k || '_note'), '')) < 2 then nonote := coalesce(nonote, f ->> 'label'); end if;
  end loop;
  if p_finish or e.status = 'done' then
    if missing > 0 then raise exception 'Answer every item first (% left)', missing using errcode = '23514'; end if;
    if nonote is not null then raise exception 'Add a short note for: %', nonote using errcode = '23514'; end if;
  end if;
  changed := e.status = 'done' and clean is distinct from e.answers;
  update public.form_entries set answers = clean,
    status = case when p_finish then 'done' else status end,
    filled_by = case when p_finish and e.status = 'open' then app.me() else filled_by end,
    filled_at = case when p_finish and e.status = 'open' then now() else filled_at end,
    original_answers = case when p_finish and e.status = 'open' then clean when changed then coalesce(original_answers, e.answers) else original_answers end,
    corrected_by = case when changed then app.me() else corrected_by end,
    corrected_at = case when changed then now() else corrected_at end
   where id = e.id;
  -- a bad reading, or No on a safety item, is acted on; put right, it is said on the open report
  for f in select * from jsonb_array_elements(e.fields) loop
    k := f ->> 'id';
    continue when not clean ? k or not (f ->> 'type' = 'number' or coalesce((f ->> 'alert')::boolean, false));
    bad := case when f ->> 'type' = 'number' then coalesce((clean ->> k)::numeric < (f ->> 'min')::numeric, false) or coalesce((clean ->> k)::numeric > (f ->> 'max')::numeric, false)
                else clean ->> k = 'no' end;
    if bad then
      perform app.checklist_alert(e.id, f, clean ->> k, clean ->> (k || '_note'), (clean ->> k) is distinct from (e.answers ->> k));
    else
      if f ->> 'type' is distinct from 'number' and e.answers ->> k = 'no' then perform app.withdraw_mistap(e.id, k); end if;
      update public.ops_issues set title = left(format('%s, now %s', split_part(title, ', now ', 1), case when f ->> 'type' = 'number' then clean ->> k else 'Yes' end), 120),
             title_sr = left(format('%s, sada %s', split_part(title_sr, ', sada ', 1), case when f ->> 'type' = 'number' then replace(clean ->> k, '.', ',') else 'Da' end), 120)
       where (client_key in (md5(e.id::text || k)::uuid, md5(md5(e.id::text || k)::uuid::text || 'next')::uuid)
              or ((clean ->> k) is distinct from (e.answers ->> k) and restaurant_id = e.restaurant_id and check_item ->> 'id' = k and done_by is null))
         and status = 'open';
    end if;
  end loop;
  return jsonb_build_object('done', p_finish or e.status = 'done');
end $function$;

CREATE OR REPLACE FUNCTION app.kitchen_safety(rid uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'lists', (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'status', e.status) order by t.key desc), '[]'::jsonb)
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text
               where t.restaurant_id = rid and t.kind = 'checklist' and t.active and t.key like 'k%'),
    'out', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'label', o.check_item ->> 'label', 'label_sr', o.check_item ->> 'label_sr', 'title', o.title, 'title_sr', o.title_sr, 'since', o.created_at, 'fixed', o.done_by is not null) order by o.created_at), '[]'::jsonb)
              from public.ops_issues o where o.restaurant_id = rid and o.status = 'open' and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'))
$function$;

CREATE OR REPLACE FUNCTION app.delivery_alert(p_rid uuid, tpl uuid, f jsonb, sup text, val numeric, why text, p_refused boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; e public.form_entries; bd date := app.list_day('kitchen_opening');
begin
  select * into t from public.form_templates where id = tpl;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
  values (t.id, t.version, t.fields, p_rid, bd::text, bd, 'checklist', app.me())
  on conflict do nothing;
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text;
  perform app.checklist_alert(e.id, f || '{"delivery": true}', val::text,
    sup || ': ' || case when p_refused then 'Refused, sent back / Odbijeno, vraćeno. ' else '' end || why, true);
end $function$;

CREATE OR REPLACE FUNCTION app.delivery_check(p_rid uuid, p_kind text, p_supplier text, p_time text, p_temp text, p_note text, p_refused boolean, OUT f jsonb, OUT tpl uuid, OUT sup text, OUT at_t time without time zone, OUT val numeric, OUT why text, OUT bad boolean)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; e public.form_entries; v text := replace(btrim(coalesce(p_temp, '')), ',', '.');
begin
  sup := left(btrim(coalesce(p_supplier, '')), 80); why := left(btrim(coalesce(p_note, '')), 200);
  if p_kind is null or p_kind not in ('chilled', 'frozen', 'dry') then raise exception 'Choose chilled, frozen or dry goods' using errcode = '22023'; end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key('kitchen_opening', p_rid);
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = app.list_day('kitchen_opening')::text;
  select x into f from jsonb_array_elements(coalesce(e.fields, t.fields)) x where x ->> 'id' = 'k05' and x ->> 'type' = 'number';
  if f is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  tpl := t.id;
  if p_kind = 'chilled' then
    f := f || jsonb_build_object('min', greatest(coalesce((f ->> 'min')::numeric, 0), 0), 'max', coalesce((f ->> 'max')::numeric, 5));
  elsif p_kind = 'frozen' then
    f := f || '{"min": null, "max": -15, "label": "Temperature of frozen goods received", "label_sr": "Temperatura primljene smrznute robe"}';
  else
    f := f || '{"min": null, "max": null, "label": "Dry goods received", "label_sr": "Primljena suva roba"}';
  end if;
  if length(sup) < 2 then raise exception 'Type the supplier' using errcode = '23514'; end if;
  if btrim(coalesce(p_time, '')) !~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'Type the time of the delivery' using errcode = '22023'; end if;
  at_t := btrim(p_time)::time;
  if p_kind <> 'dry' then
    if v !~ '^-?[0-9]{1,3}(\.[0-9]{1,2})?$' then raise exception 'Type a number for: %', f ->> 'label' using errcode = '22023'; end if;
    val := v::numeric;
  end if;
  bad := coalesce(val < (f ->> 'min')::numeric, false) or coalesce(val > (f ->> 'max')::numeric, false);
  if (bad or coalesce(p_refused, false)) and length(why) < 2 then raise exception 'Add a short note for: %', f ->> 'label' using errcode = '23514'; end if;
end $function$;

CREATE OR REPLACE FUNCTION app.may_fix_delivery(d deliveries)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select d.removed_at is null and app.me() is not null
     and (app.is_gm(d.restaurant_id) or (d.recorded_by = app.me() and d.business_date = app.list_day('kitchen_opening')))
$function$;

CREATE OR REPLACE FUNCTION public.add_delivery(p_rid uuid, p_supplier text, p_time text, p_temp text, p_note text DEFAULT NULL::text, p_refused boolean DEFAULT false, p_key uuid DEFAULT NULL::uuid, p_kind text DEFAULT 'chilled'::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c record; bd date := app.list_day('kitchen_opening'); no boolean := coalesce(p_refused, false); new_id uuid;
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  select * into c from app.delivery_check(p_rid, p_kind, p_supplier, p_time, p_temp, p_note, no);
  -- one line per delivery: the same send again, or the same supplier, kind, time and temperature within a minute, is that line
  perform pg_advisory_xact_lock(hashtext('delivery' || p_rid::text));
  if exists (select 1 from public.deliveries d where d.client_key = p_key)
     or exists (select 1 from public.deliveries d where d.restaurant_id = p_rid and d.business_date = bd and d.removed_at is null
                 and lower(d.supplier) = lower(c.sup) and d.kind = p_kind and d.at_time = c.at_t and d.temp is not distinct from c.val and d.refused = no
                 and d.created_at > now() - interval '1 minute') then
    return;
  end if;
  insert into public.deliveries (restaurant_id, business_date, at_time, supplier, kind, temp, min_temp, max_temp, note, recorded_by, refused, client_key)
  values (p_rid, bd, c.at_t, c.sup, p_kind, c.val, (c.f ->> 'min')::numeric, (c.f ->> 'max')::numeric, nullif(c.why, ''), app.me(), no, p_key)
  returning id into new_id;
  if c.bad then perform app.delivery_alert(p_rid, c.tpl, c.f, c.sup, c.val, c.why, no); end if;
  if no then perform app.delivery_refused(new_id); end if;
end $function$;

CREATE OR REPLACE FUNCTION public.fix_delivery(p_id uuid, p_reason text, p_remove boolean DEFAULT false, p_supplier text DEFAULT NULL::text, p_time text DEFAULT NULL::text, p_temp text DEFAULT NULL::text, p_note text DEFAULT NULL::text, p_refused boolean DEFAULT false, p_kind text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d public.deliveries; n public.deliveries; c record; why text := left(btrim(coalesce(p_reason, '')), 200); old jsonb;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not app.may_fix_delivery(d) then
    raise exception 'Only who entered it (the same day) or a manager corrects a delivery' using errcode = '42501';
  end if;
  if length(why) < 2 then raise exception 'Say why' using errcode = '23514'; end if;
  old := jsonb_build_object('supplier', d.supplier, 'at_time', to_char(d.at_time, 'HH24:MI'), 'kind', d.kind, 'temp', d.temp, 'note', d.note, 'refused', d.refused);
  if coalesce(p_remove, false) then
    update public.deliveries set removed_at = now() where id = p_id returning * into n;
  else
    select * into c from app.delivery_check(d.restaurant_id, coalesce(p_kind, d.kind), p_supplier, p_time, p_temp, p_note, p_refused);
    -- nothing changed (a repeat send): nothing to keep
    if row(c.sup, c.at_t, coalesce(p_kind, d.kind), c.val, nullif(c.why, ''), coalesce(p_refused, false))
       is not distinct from row(d.supplier, d.at_time, d.kind, d.temp, d.note, d.refused) then return; end if;
    update public.deliveries set supplier = c.sup, at_time = c.at_t, kind = coalesce(p_kind, d.kind), temp = c.val, note = nullif(c.why, ''), refused = coalesce(p_refused, false),
           min_temp = (c.f ->> 'min')::numeric, max_temp = (c.f ->> 'max')::numeric
     where id = p_id returning * into n;
  end if;
  update public.deliveries set changes = changes || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
    'reason', why, 'removed', coalesce(p_remove, false), 'old', old) where id = p_id;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'deliveries', p_id::text, case when coalesce(p_remove, false) then 'REMOVE' else 'CORRECT' end, to_jsonb(d), to_jsonb(n) || jsonb_build_object('reason', why));
  -- a corrected reading that is out of range is reported like a new one
  if not coalesce(p_remove, false) then
    if c.bad and row(n.temp, n.kind) is distinct from row(d.temp, d.kind) and d.business_date = app.list_day('kitchen_opening') then
      perform app.delivery_alert(d.restaurant_id, c.tpl, c.f, c.sup, c.val, c.why, n.refused);
    end if;
  end if;
  if n.refused and not d.refused and n.removed_at is null then perform app.delivery_refused(p_id); end if;
end $function$;

CREATE OR REPLACE FUNCTION public.delivery_list(p_rid uuid, p_from date, p_to date)
 RETURNS TABLE(business_date date, at_time text, supplier text, temp numeric, min_temp numeric, max_temp numeric, note text, by_name text, id uuid, refused boolean, removed boolean, changes jsonb, can_fix boolean, kind text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select d.business_date, to_char(d.at_time, 'HH24:MI'), d.supplier, d.temp, d.min_temp, d.max_temp, d.note, p.full_name,
         d.id, d.refused, d.removed_at is not null, d.changes, app.may_fix_delivery(d), d.kind
    from public.deliveries d left join public.people p on p.id = d.recorded_by
   where d.restaurant_id = p_rid and d.business_date between p_from and p_to and app.me() is not null
     -- the history readers; people on shift read today's
     and (app.can_inspect(p_rid) or app.lead_kitchen(p_rid) or app.is_group_chef()
          or (d.business_date = app.list_day('kitchen_opening') and (app.manages(p_rid) or app.on_shift(p_rid))))
   order by d.business_date, d.at_time, d.created_at
$function$;

CREATE OR REPLACE FUNCTION app.close_signoff_ask()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who uuid := coalesce(app.me(), new.closed_by); x record; sid uuid; lbl_en text; lbl_sr text; det_sr text; extra text; extra_sr text; again boolean;
begin
  select name into rn from public.restaurants where id = new.restaurant_id;
  -- round 122: the witness also reads what the other payments were and why the float differs, in the words typed
  extra := concat(case when new.other_payments > 0 then ' “' || nullif(translate(left(btrim(new.other_payments_note), 200), '“”', ''), '') || '”' end,
                  ' · float ' || to_char(round(new.float_amount), 'FM999,999,999,990') || ' RSD “' || nullif(translate(left(btrim(new.float_reason), 200), '“”', ''), '') || '”');
  extra_sr := replace(extra, ' · float ' || to_char(round(new.float_amount), 'FM999,999,999,990'), ' · depozit u kasi ' || to_char(round(new.float_amount), 'FM999,999,999,990'));
  for x in
    select * from (values
      ('witness', new.witness_id, case when tg_op = 'UPDATE' then old.witness_id end,
        concat_ws(' · ', 'counted ' || to_char(round(new.cash_counted), 'FM999,999,999,990') || ' RSD', case when abs(new.cash_diff) > 0 then 'cash ' || case when new.cash_diff > 0 then '+' else '' end || to_char(round(new.cash_diff), 'FM999,999,999,990') || ' RSD' end,
                         case when abs(new.card_diff) > 0 then 'cards ' || case when new.card_diff > 0 then '+' else '' end || to_char(round(new.card_diff), 'FM999,999,999,990') || ' RSD' end,
                         case when coalesce(trim(new.pay_gap_reason), '') <> '' then 'payments vs sales ' || to_char(round(new.pay_gap), 'FM999,999,999,990') || ' RSD' end,
                         case when new.other_payments > 0 then 'other payments ' || to_char(round(new.other_payments), 'FM999,999,999,990') || ' RSD' end)),
      ('void', new.void_approver_id, case when tg_op = 'UPDATE' then old.void_approver_id end, 'voids and comps ' || to_char(round(new.voids + new.comps), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.voids + new.comps <> old.voids + old.comps then ' (before: ' || to_char(round(old.voids + old.comps), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('paid_out', new.paid_out_approver_id, case when tg_op = 'UPDATE' then old.paid_out_approver_id end, 'paid-outs ' || to_char(round(new.paid_outs), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.paid_outs <> old.paid_outs then ' (before: ' || to_char(round(old.paid_outs), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid,
        concat_ws(' · ', new.edit_reason, case when tg_op = 'UPDATE' then nullif(app.money_text(old, new, 'en'), '') end))
    ) v(role, pid, old_pid, detail)
  loop
    -- the same approver, another amount: they are asked again about the new one; a "not me" stays as it is (round 72)
    again := tg_op = 'UPDATE' and case x.role when 'paid_out' then new.paid_outs <> old.paid_outs when 'void' then new.voids + new.comps <> old.voids + old.comps
      when 'witness' then new.cash_counted is distinct from old.cash_counted or coalesce(new.card_diff, 0) <> coalesce(old.card_diff, 0) else false end;
    continue when x.pid is null or (x.pid is not distinct from x.old_pid and not again) or x.pid = who;
    insert into public.close_signoffs (close_id, restaurant_id, business_date, role, person_id, named_by, detail)
    values (new.id, new.restaurant_id, new.business_date, x.role, x.pid, who, x.detail || case when x.role = 'witness' then extra else '' end)
    on conflict (close_id, role, person_id) where role <> 'edit' do update set detail = excluded.detail, named_by = excluded.named_by, asked_at = now(),
      answer = null, answered_at = null, note = null, escalated_at = null
      where again and public.close_signoffs.answer is distinct from 'no'
    returning id into sid;
    continue when sid is null;
    update public.notifications set read_at = now() where person_id = x.pid and kind = 'close_signoff' and ref = sid::text and read_at is null;
    lbl_en := case x.role when 'witness' then 'witness to the cash count' when 'void' then 'approver of voids and comps'
                          when 'paid_out' then 'approver of paid-outs' else 'approver of a change to the figures' end;
    lbl_sr := case x.role when 'witness' then 'svedok brojanja kase' when 'void' then 'odobrio/la storna i gratis'
                          when 'paid_out' then 'odobrio/la isplate iz kase' else 'odobrio/la izmenu cifara' end;
    det_sr := replace(replace(replace(replace(replace(coalesce(x.detail, ''), 'payments vs sales', 'plaćanja prema prometu'), 'other payments', 'ostala plaćanja'),
                      'voids and comps', 'storna i gratis'), 'paid-outs', 'isplate iz kase'), 'cash ', 'kasa ');
    det_sr := replace(replace(det_sr, 'counted ', 'izbrojano '), 'cards ', 'kartice ');
    det_sr := replace(det_sr, '(before:', '(pre:');
    if x.role = 'edit' then det_sr := concat_ws(' · ', new.edit_reason, nullif(app.money_text(old, new, 'sr'), '')); end if;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.pid, 'close_signoff', sid::text,
            'Confirm the close',
            format('%s, %s: %s named you as %s (%s). Confirm it was you.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'A manager'), lbl_en, coalesce(x.detail, '') || case when x.role = 'witness' then extra else '' end),
            'Potvrdi zatvaranje dana',
            format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY.'),
                   coalesce((select full_name from public.people where id = who), 'Menadžer'), lbl_sr, det_sr || case when x.role = 'witness' then extra_sr else '' end),
            '#/signoff?id=' || sid);
    sid := null;
  end loop;
  if tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and (new.net_sales < old.net_sales or new.cash_counted < old.cash_counted or new.paid_outs > old.paid_outs or new.voids + new.comps > old.voids + old.comps
      or greatest(abs(abs(coalesce(old.cash_diff, 0)) - abs(coalesce(new.cash_diff, 0))), abs(abs(coalesce(old.card_diff, 0)) - abs(coalesce(new.card_diff, 0))), abs(coalesce(new.pay_gap, 0)) - abs(coalesce(old.pay_gap, 0))) > (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g)) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Figures lowered after the close' else 'Figures changed after the close' end,
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Cifre smanjene posle zatvaranja' else 'Cifre promenjene posle zatvaranja' end, format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end $function$;
