-- Small findings of rounds 105 to 123, first part: clearer notices, real dates, leave days kept when two records are connected.

-- a mistyped year (0206, 2226) is refused on a person's dates
alter table public.people add constraint people_real_dates check (
  (start_date is null or start_date between '1970-01-01' and '2100-12-31') and (end_date is null or end_date between '1970-01-01' and '2100-12-31')
  and (contract_end is null or contract_end between '1970-01-01' and '2100-12-31') and (probation_end is null or probation_end between '1970-01-01' and '2100-12-31')) not valid;

CREATE OR REPLACE FUNCTION app.shift_note(pid uuid, d date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare txt text; away boolean;
begin
  select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI')
           || case when x.restaurant_id is distinct from p.restaurant_id then ' (' || r.name || ')' else '' end, ', ' order by x.start_at),
         bool_or(x.restaurant_id is distinct from p.restaurant_id) into txt, away
    from public.shifts x join public.people p on p.id = x.person_id join public.restaurants r on r.id = x.restaurant_id where x.person_id = pid and x.kind = 'work' and x.work_date = d;
  perform app.notify(pid, 'shift', d::text,
    case when txt is null then 'Shift removed: ' else 'Your shift: ' end || app.day_en(d),
    case when txt is null then format('You no longer have a shift on %s.', app.day_en(d))
         else format('Your shift on %s: %s.', app.day_en(d), txt) end,
    case when txt is null then 'Smena uklonjena: ' else 'Tvoja smena: ' end || app.day_sr(d),
    case when txt is null then format('Više nemaš smenu %s.', app.day_sr0(d))
         else format('Tvoja smena %s: %s.', app.day_sr(d), txt) end,
    case when away then '#/' else '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text end);
end $function$;

CREATE OR REPLACE FUNCTION app.need_own_pin(asker uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.pin_locked(app.me(), asker) then
    raise exception 'Ask group HR for your code, enter it under Me, then confirm' using errcode = '42501';
  end if;
end $function$;

CREATE OR REPLACE FUNCTION app.notify_restaurant_controls()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare what_en text; what_sr text;
begin
  if new.standard_float is distinct from old.standard_float then
    what_en := format('the standard float from %s to %s RSD', coalesce(to_char(old.standard_float, 'FM999,999,999,990'), 'none'), coalesce(to_char(new.standard_float, 'FM999,999,999,990'), 'none (no float check)'));
    what_sr := format('uobičajeni depozit u kasi sa %s na %s RSD', coalesce(to_char(old.standard_float, 'FM999,999,999,990'), 'nema'), coalesce(to_char(new.standard_float, 'FM999,999,999,990'), 'nema (bez provere)'));
  elsif row(new.latitude, new.longitude, new.clock_radius_m, new.clock_anywhere) is distinct from row(old.latitude, old.longitude, old.clock_radius_m, old.clock_anywhere) then
    what_en := 'where staff can clock in (pin, distance or "anywhere")';
    what_sr := 'gde zaposleni mogu da se prijave (lokacija, udaljenost ili „bilo gde")';
  else
    return new;
  end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'restaurant_control', new.id::text || ':' || extract(epoch from now())::bigint,
         'Cash or clock-in setting changed',
         format('%s changed %s at %s.', coalesce((select full_name from public.people where id = app.me()), 'Someone'), what_en, new.name),
         'Promenjeno podešavanje kase ili prijave',
         format('%s je promenio/la %s u %s.', coalesce((select full_name from public.people where id = app.me()), 'Neko'), what_sr, new.name),
         '#/cc/cash?r=' || new.id
    from public.role_assignments ra
   where (ra.restaurant_id is null or ra.restaurant_id = new.id) and ra.role::text = 'owner' and (ra.valid_until is null or ra.valid_until >= current_date)
     and ra.person_id is distinct from app.me()
  on conflict do nothing;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.kitchen_safety(rid uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'read', (select count(*) from public.form_templates t join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text,
                    jsonb_array_elements(e.fields) x
              where t.restaurant_id = rid and t.kind = 'checklist' and t.key like 'k%' and x ->> 'type' = 'number' and x ->> 'id' <> 'k05' and coalesce(e.answers ->> (x ->> 'id'), '') <> ''),
    'lists', (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'status', e.status) order by t.key desc), '[]'::jsonb)
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = rid and e.person_id is null and e.stage = app.list_day(app.check_which(t.key))::text
               where t.restaurant_id = rid and t.kind = 'checklist' and t.active and t.key like 'k%'),
    'out', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'label', o.check_item ->> 'label', 'label_sr', o.check_item ->> 'label_sr', 'title', o.title, 'title_sr', o.title_sr, 'since', o.created_at, 'fixed', o.done_by is not null) order by o.created_at), '[]'::jsonb)
              from public.ops_issues o where o.restaurant_id = rid and o.status = 'open' and o.check_item ->> 'type' = 'number' and coalesce(o.check_item ->> 'kitchen', '') = 'true'))
$function$;

CREATE OR REPLACE FUNCTION public.connect_old_record(pid uuid, p_old uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.people; n public.people; svc date;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR connects two records' using errcode = '42501'; end if;
  if pid = app.me() then raise exception 'Someone else does this for your own record' using errcode = '42501'; end if;
  perform 1 from public.people where id in (pid, p_old) order by id for update;
  select * into n from public.people where id = pid; select * into o from public.people where id = p_old;
  if not exists (select 1 from public.worked_before(array[pid]) w where w.old_id = p_old) then
    raise exception 'These two records do not belong together: the name and the date of birth must be the same, and the old one must have ended' using errcode = '23514';
  end if;
  -- the same rules as a new start (public.rehire_person)
  svc := case when o.agency or n.agency then null else n.start_date - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = p_old;
  update public.people set previous_id = p_old, service_from = case when svc < n.start_date then svc end,
         email = coalesce(n.email, o.email), user_id = coalesce(n.user_id, o.user_id), phone = coalesce(n.phone, o.phone), photo_path = coalesce(n.photo_path, o.photo_path),
         gender = coalesce(n.gender, o.gender), annual_leave_days = coalesce(n.annual_leave_days, o.annual_leave_days), child_born = coalesce(n.child_born, o.child_born), single_parent = coalesce(n.single_parent, false) or coalesce(o.single_parent, false),
         no_nights_until = coalesce(n.no_nights_until, case when o.no_nights_until >= n.start_date then o.no_nights_until end),
         docs_locked = n.docs_locked or o.docs_locked
   where id = pid;
  -- the PIN they know goes with them, unless the new record has its own (an ended record cannot sign in)
  update public.staff_pins sp set person_id = pid, failed = 0, locked_until = null, lock_count = 0, set_by = case when sp.set_by = p_old then pid else sp.set_by end
   where sp.person_id = p_old and not exists (select 1 from public.staff_pins x where x.person_id = pid);
  update app.doc_codes c set person_id = pid where c.person_id = p_old and not exists (select 1 from app.doc_codes x where x.person_id = pid);
  insert into public.person_checks (person_id, item, done_on, expires_on, note, set_by)
  select pid, c.item, c.done_on, c.expires_on, c.note, c.set_by from public.person_checks c
   where c.person_id = p_old and (c.item in ('health_check', 'hygiene_minimum', 'work_permit', 'medical_fitness')
                                    or (c.item = 'safety_training' and n.employer_id is not distinct from o.employer_id))
  on conflict do nothing;
  update public.hr_documents set person_id = pid where person_id = p_old;
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = p_old and (valid_until is null or valid_until > o.end_date);
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'NEW START', jsonb_build_object('previous', p_old, 'start', n.start_date, 'service_from', svc));
end $function$;

CREATE OR REPLACE FUNCTION public.verify_audit_action(p_fix uuid, p_ok boolean, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; e public.form_entries;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select * into e from public.form_entries where id = a.entry_id;
  if a.fixed_by = app.me() then raise exception 'Someone else verifies what you fixed' using errcode = '42501'; end if;
  if a.id is null or not coalesce(app.strong_session() and (app.owns(a.restaurant_id) or e.filled_by = app.me() or (app.is_group_chef() and app.chef_audit_entry(a.entry_id))
       or (not coalesce(e.independent, false) and app.has_gm_role(app.me(), a.restaurant_id))), false) then
    raise exception 'Only the auditor or an owner verifies this (for a self-assessment also a manager)' using errcode = '42501';
  end if;
  if a.status <> 'verify' then raise exception 'This action is not waiting for verification'; end if;
  if not p_ok and length(coalesce(trim(p_note), '')) < 3 then raise exception 'Say what is still wrong'; end if;
  if p_ok then
    update public.audit_fixes set status = 'done', verified_by = app.me(), verified_at = now(), verify_note = nullif(left(trim(p_note), 500), '') where id = p_fix;
  else
    update public.audit_fixes set status = 'open', verify_note = left(trim(p_note), 500) where id = p_fix;
    perform app.notify(a.assignee, 'audit_action', p_fix::text,
      'Corrective action sent back', format('%s: %s', a.label, trim(p_note)),
      'Korektivna mera vraćena', format('%s: %s', coalesce(a.label_sr, a.label), trim(p_note)), case when app.has_gm_role(a.assignee, a.restaurant_id) then '#/audits?r=' || a.restaurant_id else '#/' end);
  end if;
end $function$;

CREATE OR REPLACE FUNCTION app.tell_acting_manager()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare nm text; who text; rn text; till text;
begin
  if new.role::text not in ('manager', 'gm', 'area_manager') or new.valid_until is null or auth.uid() is null
     or new.valid_until < (now() at time zone 'Europe/Belgrade')::date then return new; end if;
  if tg_op = 'UPDATE' and (new.person_id, new.role, new.restaurant_id, new.valid_until)
     is not distinct from (old.person_id, old.role, old.restaurant_id, old.valid_until) then return new; end if;
  select full_name into nm from public.people where id = new.person_id;
  who := coalesce((select full_name from public.people where id = app.me()), 'System');
  select name into rn from public.restaurants where id = new.restaurant_id;
  till := to_char(new.valid_until, 'DD.MM.YYYY');
  perform app.notify(x.person_id, 'acting_manager', new.id::text || ':' || new.valid_until,
      'Acting manager named', format('%s made %s acting manager at %s until %s.', who, nm, rn, till),
      'Postavljen zamenik menadžera', format('%s: %s je zamenik menadžera u restoranu %s do %s', who, nm, rn, till),
      '#/person?id=' || new.person_id)
    from (select distinct ra.person_id from public.role_assignments ra where ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and app.role_live(ra)) x;
  -- and the person named hears it too
  if new.person_id is distinct from app.me() then
    perform app.notify(new.person_id, 'acting_manager', new.id::text || ':' || new.valid_until || ':me',
      'You are acting manager', format('%s made you acting manager at %s until %s.', who, rn, till),
      'Ti si zamenik menadžera', format('%s: zamenjuješ menadžera u restoranu %s do %s.', who, rn, till), '#/');
  end if;
  return new;
end $function$;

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
      format('%s, %s: entered by %s. Sales %s RSD, cash counted %s RSD, cash difference %s RSD, cards %s RSD, payments vs sales %s RSD. Reason: %s', rn, d, who,
             to_char(round(coalesce(new.net_sales, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_counted, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.card_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.pay_gap, 0)), 'FM999,999,999,990'), why),
      'Dan je zatvoren naknadno',
      format('%s, %s: uneo/la %s. Promet %s RSD, prebrojano %s RSD, razlika u gotovini %s RSD, kartice %s RSD, plaćanja prema prometu %s RSD. Razlog: %s', rn, d, who,
             to_char(round(coalesce(new.net_sales, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_counted, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.cash_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.card_diff, 0)), 'FM999,999,999,990'), to_char(round(coalesce(new.pay_gap, 0)), 'FM999,999,999,990'), why),
      '#/end?r=' || new.restaurant_id || '&d=' || new.business_date);
  end if;
  return null;
end $function$;
