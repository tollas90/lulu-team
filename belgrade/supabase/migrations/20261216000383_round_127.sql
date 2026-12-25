-- v250: the findings of round 127. No new rights.

-- sick notes and injury reports of others need the 2-step code, like everything else a manager reads
CREATE OR REPLACE FUNCTION app.gm_or_manager(rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- round 60: not after their last day (app.me() stays valid 90 days for their own papers)
  select app.strong_session() and exists (select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
                  where p.id = app.me() and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                    and ra.role::text in ('gm', 'manager', 'area_manager')
                    and (ra.restaurant_id = rid or ra.restaurant_id is null) and app.role_live(ra))
$function$;

-- no English item name in a Serbian sentence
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
    if v !~ '^-?[0-9]{1,3}(\.[0-9]{1,2})?$' then raise exception 'Type a number for the temperature' using errcode = '22023'; end if;
    val := v::numeric;
  end if;
  bad := coalesce(val < (f ->> 'min')::numeric, false) or coalesce(val > (f ->> 'max')::numeric, false);
  if (bad or coalesce(p_refused, false)) and length(why) < 2 then raise exception 'Add a short note about this delivery' using errcode = '23514'; end if;
end $function$;

-- every bad delivery has its own report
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
  if c.bad then perform app.delivery_alert(p_rid, c.tpl, c.f || jsonb_build_object('dkey', new_id), c.sup, c.val, c.why, no); end if;
  if no then perform app.delivery_refused(new_id); end if;
end $function$;

-- a correction stays in the report of its own delivery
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
      perform app.delivery_alert(d.restaurant_id, c.tpl, c.f || jsonb_build_object('dkey', p_id), c.sup, c.val, c.why, n.refused);
    end if;
  end if;
  if n.refused and not d.refused and n.removed_at is null then perform app.delivery_refused(p_id); end if;
end $function$;

-- the same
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
  perform app.checklist_alert(e.id, f || jsonb_build_object('delivery', true, 'id', (f ->> 'id') || coalesce(':' || (f ->> 'dkey'), '')), val::text,
    sup || ': ' || case when p_refused then 'Refused, sent back / Odbijeno, vraćeno. ' else '' end || why, true);
end $function$;

-- a second bad delivery within the hour is told too
CREATE OR REPLACE FUNCTION app.checklist_tell(iid uuid, rid uuid, f jsonb, val text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; u text := coalesce(f ->> 'unit', ''); num boolean := f ->> 'type' = 'number';
  kit boolean := coalesce(f ->> 'kitchen' = 'true', false); x record; prev uuid; line_en text; line_sr text;
begin
  select name into rn from public.restaurants where id = rid;
  update public.ops_issues set alerted_at = now() where id = iid;
  line_en := case when num then format('%s %s %s', f ->> 'label', val, u) else format('No: "%s"', f ->> 'label') end;
  line_sr := case when num then format('%s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                  else format('Ne: „%s“', coalesce(f ->> 'label_sr', f ->> 'label')) end;
  for x in
    select ra.person_id as pid from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
    union select p.id from public.people p
     where p.restaurant_id = rid and p.shift_lead and (not num or app.chat_side(p.id) = 'kitchen') and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    union select p.id from public.people p join public.departments d on d.id = p.lead_department
     where p.restaurant_id = rid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and case when num and not kit then false   -- a fridge alarm: managers and the kitchen only (Zsolt, 25 Dec 2026)
                when kit then d.name ~* 'kitchen|kuhinj' and d.name !~* 'pastry|poslast'
                else d.name ~* '(^|\s)(bar|šank|floor|sala|service|servis)' end
  loop
    -- one alert per checklist per hour: a later item is added to the message already sent
    select n.id into prev from public.notifications n join public.ops_issues i on i.id::text = n.ref
     where n.person_id = x.pid and n.kind = 'checklist_out' and n.created_at > now() - interval '1 hour'
       and i.id <> iid and i.restaurant_id = rid and i.check_item ->> 'list' = f ->> 'list'
       and not coalesce((f ->> 'delivery')::boolean, false)   -- a second bad delivery is its own message
     order by n.created_at desc limit 1;
    if prev is not null then
      update public.notifications set body_en = left(rtrim(body_en, '.') || '. Also: ' || line_en, 600),
             body_sr = left(rtrim(body_sr, '.') || '. Takođe: ' || line_sr, 600), read_at = null where id = prev;
    else
      perform app.notify(x.pid, 'checklist_out', iid::text, case when num then 'Reading out of range' else 'Checklist problem' end,
          case when num then format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u) else format('%s: answered No to "%s". Act now.', rn, f ->> 'label') end,
          case when num then 'Vrednost van granica' else 'Problem na listi' end,
          case when num then format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u)
               else format('%s: odgovor Ne na „%s“. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label')) end, '#/issues?r=' || rid);
    end if;
  end loop;
end $function$;

-- the figure is the difference, not the card takings
CREATE OR REPLACE FUNCTION app.closed_day_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who text; d text; tol numeric := (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g); why text;
begin
  if new.closed_all_day and (tg_op = 'INSERT' or not old.closed_all_day) then perform app.notify_closed_day(new, 'set'); end if;
  if tg_op = 'INSERT' and not new.closed_all_day and auth.uid() is not null and (new.business_date < app.business_day() - 7
     -- rounds 120 and 121: owners look at 8:30, with the morning brief, so a difference entered after that is told (without one, only after a week)
     or new.business_date < (now() at time zone 'Europe/Belgrade' - interval '8 hours 30 minutes')::date and greatest(abs(coalesce(new.cash_diff, 0)), abs(coalesce(new.card_diff, 0)), abs(coalesce(new.pay_gap, 0))) > tol) and not app.owns(new.restaurant_id) then
    select name into rn from public.restaurants where id = new.restaurant_id;
    who := coalesce((select full_name from public.people where id = app.me()), '?'); d := to_char(new.business_date, 'DD.MM.YYYY');
    why := coalesce(nullif(concat_ws('; ', nullif(trim(new.late_reason), ''), nullif(trim(new.diff_reason), ''), nullif(trim(new.card_diff_reason), ''), nullif(trim(new.pay_gap_reason), '')), ''), '-');
    perform app.tell_owners('late_close', new.id::text, 'A day was closed late',
      format('%s, %s: entered by %s. Sales %s RSD, cash counted %s RSD, cash difference %s RSD, card difference %s RSD, payments vs sales %s RSD. Reason: %s', rn, d, who,
             to_char(round(coalesce(new.net_sales, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_counted, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.card_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.pay_gap, 0)), 'FM999,999,999,990'), why),
      'Dan je zatvoren naknadno',
      format('%s, %s: uneo/la %s. Promet %s RSD, prebrojano %s RSD, razlika u gotovini %s RSD, razlika na karticama %s RSD, plaćanja prema prometu %s RSD. Razlog: %s', rn, d, who,
             to_char(round(coalesce(new.net_sales, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_counted, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.card_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.pay_gap, 0)), 'FM999,999,999,990'), why),
      '#/end?r=' || new.restaurant_id || '&d=' || new.business_date);
  end if;
  return null;
end $function$;

-- one word for the budget
CREATE OR REPLACE FUNCTION app.budget_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := coalesce(new.restaurant_id, old.restaurant_id); m date := coalesce(new.month, old.month); rn text; a text; b text; x text; y text;
begin
  if auth.uid() is null or app.owns(rid) then return null; end if;
  if tg_op = 'UPDATE' and row(new.sales_budget, new.labour_target_pct) is not distinct from row(old.sales_budget, old.labour_target_pct) then return null; end if;
  select name into rn from public.restaurants where id = rid;
  if rn is null then return null; end if;
  a := coalesce(round(old.sales_budget)::text, '-'); b := coalesce(round(new.sales_budget)::text, '-');
  x := coalesce(old.labour_target_pct::text || '%', '-'); y := coalesce(new.labour_target_pct::text || '%', '-');
  perform app.tell_owners('budget_changed', format('%s:%s:%s:%s', rid, m, b, y), 'Budget changed',
    format('%s, %s: sales budget %s to %s RSD, labour target %s to %s.', rn, to_char(m, 'MM.YYYY'), a, b, x, y),
    'Budžet je izmenjen',
    format('%s, %s: budžet prometa sa %s na %s RSD, cilj za trošak rada sa %s na %s.', rn, to_char(m, 'MM.YYYY.'), a, b, x, y),
    '#/budget?r=' || rid);
  return null;
end $function$;

-- group HR hears about a manager's contract too; the other managers do not
CREATE OR REPLACE FUNCTION app.contract_end_tell()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w record; today date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for w in select p.id, p.full_name, p.restaurant_id, p.contract_end, r.name as rn from public.people p join public.restaurants r on r.id = p.restaurant_id
            where p.contract_type <> 'indefinite' and p.end_date is null and not coalesce(p.agency, false)
              and p.contract_end between today - 7 and today - 1
              and not exists (select 1 from public.notifications x where x.kind = 'contract_ended' and x.ref = p.id::text || ':' || p.contract_end::text)
  loop
    perform app.notify(x.person_id, 'contract_ended', w.id::text || ':' || w.contract_end::text,
        'Fixed-term contract has ended', format(case when x.hr then '%s, %s: ended on %s. Extend it or set the last day.' else '%s, %s: ended on %s. Ask group HR to extend it or set the last day.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        'Ugovor na određeno je istekao', format(case when x.hr then '%s, %s: istekao %s. Produži ga ili upiši poslednji dan.' else '%s, %s: istekao %s. Zatraži od HR-a grupe da ga produži ili upiše poslednji dan.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select ra.person_id, bool_or(ra.role::text = 'group_hr') as hr from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id) or ra.role::text = 'group_hr') group by 1) x;
    n := n + 1;
  end loop;
  -- the managers know whether the person should stay: 30 days before a contract, 14 days before a probation ends
  for w in select p.id, p.full_name, p.restaurant_id, r.name as rn, e.kind, e.due, e.t_en, e.t_sr from public.people p join public.restaurants r on r.id = p.restaurant_id
             cross join lateral (values
               ('contract_ending', case when p.contract_type <> 'indefinite' then p.contract_end end, 30, 'A contract ends soon', 'Ugovor uskoro ističe'),
               ('probation_ending', p.probation_end, 14, 'Probation ends soon', 'Probni rad se uskoro završava')) e(kind, due, ahead, t_en, t_sr)
            where r.kind = 'restaurant' and p.end_date is null and not coalesce(p.agency, false) and (e.kind = 'contract_ending' or app.person_rank(p.id) = 0) and e.due between today and today + e.ahead
              and not exists (select 1 from public.notifications x where x.kind = e.kind and x.ref = p.id::text || ':' || e.due::text)
  loop
    perform app.notify(x.person_id, w.kind, w.id::text || ':' || w.due::text,
        w.t_en, format(case when x.hr then '%s, %s: on %s. Extend it in time or set the last day.' else '%s, %s: on %s. Tell group HR in time if they stay.' end, w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        w.t_sr, format(case when x.hr then '%s, %s: %s. Produži ga na vreme ili upiši poslednji dan.' else '%s, %s: %s. Javi HR-u grupe na vreme da li ostaje.' end, w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select ra.person_id, bool_or(ra.role::text = 'group_hr') as hr from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id and app.person_rank(w.id) = 0) or (ra.role::text = 'group_hr' and w.kind = 'contract_ending')) group by 1) x;
    n := n + 1;
  end loop;
  return n;
end $function$;

-- entered or confirmed hours are safe
CREATE OR REPLACE FUNCTION public.mark_no_show(pid uuid, rid uuid, day date, why text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare sh record; hid uuid; clocked boolean; here_ timestamp := now() at time zone 'Europe/Belgrade';
begin
  if not (app.can(rid, 'hours', 2) or app.is_shift_lead(rid)) then
    raise exception 'Only a manager or the shift lead can mark a no-show' using errcode = '42501';
  end if;
  if pid = app.me() then raise exception 'Someone else marks your own no-show' using errcode = '42501'; end if;
  if app.week_locked(rid, day) then raise exception 'The week of % is locked', to_char(day, 'DD.MM.YYYY') using errcode = '42501'; end if;
  if exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = day and c.closed_all_day) then
    raise exception 'The restaurant was closed all day, so nobody missed a shift' using errcode = '23514';
  end if;
  clocked := exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid);
  -- round 57: a split day has two shifts. The one they missed is the one with no clock-in on it; after a first half worked, only once it has started
  select * into sh from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = day and s.kind = 'work'
     and (not clocked or (s.start_at <= here_ and not exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = day and c.restaurant_id = rid
            and (c.in_at at time zone 'Europe/Belgrade') < s.end_at and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))))
   order by (here_ between s.start_at and s.end_at) desc,
            exists (select 1 from public.hours h where h.person_id = pid and h.work_date = day and h.start_at = s.start_at), s.start_at limit 1;
  if sh is null and clocked then raise exception 'This person clocked in that day' using errcode = '23514'; end if;
  if sh is null then raise exception 'This person has no shift that day' using errcode = '23514'; end if;
  select h.id into hid from public.hours h where h.person_id = pid and h.work_date = day
     and (h.start_at = sh.start_at or (h.restaurant_id = rid and not h.no_show and h.start_at < sh.end_at and h.end_at > sh.start_at)) order by (h.start_at = sh.start_at) desc limit 1;
  -- hours somebody already entered are not wiped by a tap on a list
  if exists (select 1 from public.hours h where h.id = hid and not h.no_show and h.confirmed_by is not null) then
    raise exception 'These hours are already confirmed. Correct them on End of day' using errcode = '23514';
  end if;
  if not app.can(rid, 'hours', 2) and exists (select 1 from public.hours h where h.id = hid and not h.no_show) then
    raise exception 'A manager already entered the hours of this person. Ask the manager' using errcode = '42501';
  end if;
  if hid is null then
    insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, no_show, note)
    values (rid, pid, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), 'rota', true, nullif(trim(why), ''))
    returning id into hid;
  else
    update public.hours set no_show = true, note = coalesce(nullif(trim(why), ''), note) where id = hid;
  end if;
  -- round 83: a shift that is over needs nobody to cover it
  if sh.end_at > here_ and not exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.work_date = day and o.from_person = pid
                   and o.start_at = sh.start_at and o.filled_by is null) then
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    values (rid, sh.department_id, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), sh.job_title, pid, 'no_show');
  end if;
  return hid;
end $function$;

-- the shift lead's list leaves out people whose hours are already entered
create or replace function public.lead_entered(rid uuid) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(array_agg(distinct h.person_id), '{}') from public.hours h
   where (app.is_shift_lead(rid) or app.can(rid, 'hours', 2)) and h.restaurant_id = rid and not h.no_show
     and h.work_date = (select (now() at time zone r.timezone - interval '6 hours')::date from public.restaurants r where r.id = rid)
$$;
revoke all on function public.lead_entered(uuid) from public, anon;
grant execute on function public.lead_entered(uuid) to authenticated;

-- cooks lent to this kitchen for the week: by a dated loan or by a kitchen shift here
create or replace function app.lead_guests(rid uuid, dep uuid, w0 date) returns uuid[] language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(array_agg(p.id), '{}') from public.people p
   where p.restaurant_id <> rid and app.kitchen_dep(dep) and not p.off_rota and not p.is_system and (p.end_date is null or p.end_date >= w0)
     and (exists (select 1 from public.shifts s left join public.departments d on d.id = s.department_id and d.restaurant_id = rid
                   where s.person_id = p.id and s.restaurant_id = rid and s.work_date between w0 and w0 + 6 and app.kitchen_dep(coalesce(d.id, p.department_id)))
       or (app.kitchen_dep(p.department_id) and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = rid and ra.role = 'staff' and ra.valid_until is not null
             and coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) && daterange(w0, w0 + 6, '[]'))))
$$;
revoke all on function app.lead_guests(uuid, uuid, date) from public, anon, authenticated;

-- days on which this department's people are lent elsewhere or have a shift there
create or replace function app.lead_elsewhere(rid uuid, deps uuid[], w0 date) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'day', y.day, 'at', r.name, 'start', to_char(y.s, 'HH24:MI'), 'end', to_char(y.e, 'HH24:MI')) order by y.day, y.s), '[]'::jsonb)
    from (select s.person_id, s.work_date as day, s.restaurant_id, s.start_at as s, s.end_at as e from public.shifts s
           where s.kind = 'work' and s.restaurant_id <> rid and s.work_date between w0 and w0 + 6
          union all
          select ra.person_id, w0 + i, ra.restaurant_id, null, null from public.role_assignments ra cross join generate_series(0, 6) i
           where ra.role = 'staff' and ra.restaurant_id <> rid and ra.valid_until is not null
             and coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) @> (w0 + i)
             and not exists (select 1 from public.shifts s where s.person_id = ra.person_id and s.restaurant_id = ra.restaurant_id and s.work_date = w0 + i and s.kind = 'work')) y
    join public.people p on p.id = y.person_id and p.restaurant_id = rid and p.department_id = any (deps)
    join public.restaurants r on r.id = y.restaurant_id
$$;
revoke all on function app.lead_elsewhere(uuid, uuid[], date) from public, anon, authenticated;

-- the kitchen that borrows a cook sees them on its week, the kitchen that lends sees the days away
CREATE OR REPLACE FUNCTION public.lead_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; gs uuid[]; w0 date := week - (extract(isodow from week)::int - 1);
begin
  select * into l from app.lead_dept();
  if l.dep is null then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  gs := app.lead_guests(l.rid, l.dep, w0);
  return jsonb_build_object('restaurant_id', l.rid, 'department', (select name from public.departments where id = l.dep), 'week', w0,
    'status', (select case when w.status = 'draft' and w.kitchen_published_at is not null and (app.plans_kitchen() or app.kitchen_dep(l.dep)) then 'published' else w.status end
                 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0),
    'kitchen_only', coalesce((select w.status = 'draft' and w.kitchen_published_at is not null from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0), false),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'dept', (select d.name from public.departments d where d.id = p.department_id), 'manager', app.person_rank(p.id) > 0) order by p.full_name), '[]'::jsonb)
                 from public.people p where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system
                  and (p.end_date is null or p.end_date >= w0))
      || (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'dept', (select name from public.departments where id = l.dep), 'manager', false, 'guest', h.name) order by p.full_name), '[]'::jsonb)
            from public.people p join public.restaurants h on h.id = p.restaurant_id where p.id = any (gs)),
    'elsewhere', app.lead_elsewhere(l.rid, app.lead_deps(), w0),
    'warnings', app.lead_warnings(l.rid, l.dep, w0),
    'missing', (select coalesce(jsonb_object_agg(p.id, m.miss), '{}'::jsonb) from public.people p
                  cross join lateral (select app.skill_missing(l.rid, p.job_title, p.department_id, p.id) as miss) m
                 where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system and m.miss is not null),
    'gaps', app.lead_gaps(l.rid, l.dep, w0),
    -- dates and a plain kind only: sickness and maternity show as "away"
    'away', (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'from', q.start_date, 'to', q.end_date, 'pending', q.status = 'pending',
                      'what', case when q.kind = 'day_off' then 'day off' when q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave') then 'leave' else 'away' end)
                      order by q.start_date), '[]'::jsonb)
               from public.requests q join public.people p on p.id = q.person_id
              where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and q.kind <> 'swap' and q.status in ('pending', 'approved')
                and q.start_date <= w0 + 6 and q.end_date >= w0),
    'week_hours', (select coalesce(jsonb_object_agg(y.person_id, y.h), '{}'::jsonb) from (
        select s.person_id, round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1) as h
          from public.shifts s join public.people p on p.id = s.person_id
         where ((p.department_id = any (app.lead_deps()) and p.restaurant_id = l.rid) or (p.id = any (gs) and s.restaurant_id = l.rid)) and s.kind = 'work' and s.work_date between w0 and w0 + 6 group by s.person_id) y),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'person_id', s.person_id, 'day', s.work_date, 'kind', s.kind,
                        'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'), 'break_min', s.break_min) order by s.start_at), '[]'::jsonb)
                 from public.shifts s join public.people p on p.id = s.person_id
                where s.restaurant_id = l.rid and (p.department_id = any (app.lead_deps()) or p.id = any (gs)) and s.work_date between w0 and w0 + 6),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person_id', h.person_id, 'name', p.full_name, 'day', h.work_date,
                       'start', to_char(h.start_at, 'HH24:MI'), 'end', to_char(h.end_at, 'HH24:MI'), 'break_min', h.break_min, 'clocked', h.clock_out is not null,
                       'late', case when h.clock_in > h.rota_start + interval '5 minutes' then app.real_minutes(h.rota_start, h.clock_in) end,
                       'early', case when h.clock_out < (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start) - interval '10 minutes'
                                    then app.real_minutes(h.clock_out, (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start)) end,
                       'confirmed', h.confirmed_by is not null,
                       'can', app.is_head_chef() and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and h.person_id <> app.me()
                              and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)) order by h.work_date, p.full_name), '[]'::jsonb)
                from public.hours h join public.people p on p.id = h.person_id
               where h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.work_date between w0 and w0 + 6 and not app.is_group_chef()));
end $function$;

-- the chefs of both kitchens hear about a loan with dates
create or replace function app.tell_chefs_loan() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare p public.people; there text; home text; en text; sr text; w0 date;
begin
  if auth.uid() is null or new.role <> 'staff' or new.valid_until is null or new.valid_until < app.business_day() then return null; end if;
  if tg_op = 'UPDATE' and (new.restaurant_id, new.valid_from, new.valid_until, new.days) is not distinct from (old.restaurant_id, old.valid_from, old.valid_until, old.days) then return null; end if;
  select * into p from public.people where id = new.person_id;
  if p.restaurant_id = new.restaurant_id or not app.kitchen_dep(p.department_id) then return null; end if;
  select name into there from public.restaurants where id = new.restaurant_id; select name into home from public.restaurants where id = p.restaurant_id;
  w0 := greatest(coalesce(new.valid_from, app.business_day()), app.business_day()); w0 := w0 - (extract(isodow from w0)::int - 1);
  en := format('%s from %s works at %s: %s to %s.', p.full_name, home, there, to_char(coalesce(new.valid_from, app.business_day()), 'DD.MM.'), to_char(new.valid_until, 'DD.MM.'));
  sr := format('%s (%s) radi u restoranu %s: od %s do %s', p.full_name, home, there, to_char(coalesce(new.valid_from, app.business_day()), 'DD.MM.'), to_char(new.valid_until, 'DD.MM.'));
  perform app.notify(c.id, 'cook_lent', new.id::text || ':' || coalesce(new.days::text, new.valid_until::text), 'A cook is lent', en, 'Kuvar na pozajmici', sr, '#/lead?w=' || w0)
    from public.people c where c.restaurant_id in (p.restaurant_id, new.restaurant_id) and (c.head_chef or c.sous_chef) and c.id <> p.id and c.id is distinct from app.me()
     and (c.end_date is null or c.end_date >= app.business_day());
  return null;
end $$;
revoke all on function app.tell_chefs_loan() from public, anon, authenticated;
create or replace trigger zz_tell_chefs_loan after insert or update on public.role_assignments for each row execute function app.tell_chefs_loan();
