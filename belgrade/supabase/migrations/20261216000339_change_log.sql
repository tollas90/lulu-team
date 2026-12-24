-- 339 (Zsolt, 24 Dec 2026: "every move has to be logged somewhere so whatever is changing anywhere it can be tracked back, it should be
-- visible for owners"): the change log also covers what it missed (tasks, procedures, skills, rewards, deliveries, open shifts ...), and
-- public.change_log reads it: a owner for the restaurants they own, group HR for all. Nobody can change or remove a line in the app.
begin;
do $t$ declare t text; begin
  foreach t in array array['borrow_asks','career_steps','challenges','checks','close_notes','close_signoffs','companies','deliveries','extra_hours','leave_balances','open_shifts','paths',
    'payroll_closes','positions','recog_budgets','recog_settings','rewards','reward_requests','rota_groups','rota_group_members','sick_types','skills','skill_needs','skill_checks','sops','surveys','task_templates','tasks'] loop
    execute format('create trigger audit after insert or update or delete on public.%I for each row execute function app.audit()', t);
  end loop;
end $t$;
create index audit_log_by_person on public.audit_log (id desc) where actor is not null;

CREATE OR REPLACE FUNCTION app.audit_is_health(t text, rid text, o jsonb, n jsonb)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case t
    when 'sick_types' then true
    when 'close_notes' then true
    when 'person_checks' then app.health_item(coalesce(n ->> 'item', o ->> 'item'))
    when 'requests' then coalesce(n ->> 'kind', o ->> 'kind', (select q.kind from public.requests q where q.id = app.try_uuid(rid))) in ('sick', 'maternity')
    when 'hr_documents' then coalesce(n ->> 'kind', o ->> 'kind', (select d.kind from public.hr_documents d where d.id = app.try_uuid(rid))) = 'health'
    when 'ops_issues' then coalesce(n ->> 'kind', o ->> 'kind', (select i.kind from public.ops_issues i where i.id = app.try_uuid(rid))) = 'incident' or coalesce((select i.injury from public.ops_issues i where i.id = app.try_uuid(rid)), coalesce((o ->> 'injury')::boolean, false))
    else false end
$function$;

-- which restaurant a line belongs to; null = the whole group
create function app.log_place(t text, rid text, o jsonb, n jsonb) returns uuid language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare r uuid := app.try_uuid(coalesce(n ->> 'restaurant_id', o ->> 'restaurant_id')); p uuid;
begin
  if r is not null then return r; end if;
  if t = 'restaurants' then return app.try_uuid(rid); end if;
  p := app.try_uuid(case when t in ('people', 'staff_pins') then rid else coalesce(n ->> 'person_id', o ->> 'person_id') end);
  if p is not null then return (select x.restaurant_id from public.people x where x.id = p); end if;
  if t in ('requests', 'hr_documents') then
    execute format('select restaurant_id from public.%I where id = $1', t) into r using app.try_uuid(rid);
  end if;
  return r;
end $f$;

create function public.change_log(p_from date, p_to date, p_rid uuid default null, p_tables text[] default null, p_find text default null,
    p_auto boolean default false, p_before bigint default null, p_lim integer default 50) returns jsonb
  language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare g boolean := app.is_group_hr() or app.is_hr_role(); hr boolean := app.is_hr_role(); mine uuid[]; lim int := least(greatest(coalesce(p_lim, 50), 1), 200);
        a record; out_ jsonb := '[]'; n int := 0; seen int := 0; last_ bigint; place uuid; health boolean; o jsonb; w jsonb; subj text; who uuid; ids uuid[] := '{}'; more boolean := false;
        f timestamptz := p_from::timestamp at time zone 'Europe/Belgrade'; t timestamptz := (p_to + 1)::timestamp at time zone 'Europe/Belgrade';
        q text := nullif(btrim(coalesce(p_find, '')), ''); found_ uuid[]; js jsonb;
begin
  mine := array(select r.id from public.restaurants r where g or app.owns(r.id));
  if not g and not exists (select 1 from public.restaurants r where app.owns(r.id)) then raise exception 'Only owners and Group HR open the change log' using errcode = '42501'; end if;
  if p_rid is not null and not p_rid = any (mine) then raise exception 'Not your restaurant' using errcode = '42501'; end if;
  if q is not null then found_ := array(select p.id from public.people p where p.full_name ilike '%' || replace(replace(replace(q, '\', '\\'), '%', '\%'), '_', '\_') || '%'); end if;
  for a in select l.* from public.audit_log l
            where l.at >= f and l.at < t and (p_before is null or l.id < p_before) and (p_auto or l.actor is not null)
              and (p_tables is null or l.table_name = any (p_tables))
              and (q is null or l.actor = any (found_) or app.try_uuid(coalesce(l.new_row ->> 'person_id', l.old_row ->> 'person_id')) = any (found_)
                   or (l.table_name in ('people', 'staff_pins') and app.try_uuid(l.row_id) = any (found_)))
            order by l.id desc loop
    -- a rare filter on a busy period: stop after a while and let the page ask on from here
    seen := seen + 1;
    if seen > 5000 then more := true; exit; end if;
    place := app.log_place(a.table_name, a.row_id, a.old_row, a.new_row);
    if not g and (place is null or not place = any (mine)) then last_ := a.id; continue; end if;
    if p_rid is not null and place is distinct from p_rid then last_ := a.id; continue; end if;
    if n = lim then more := true; exit; end if;
    n := n + 1; last_ := a.id;
    health := not hr and app.audit_is_health(a.table_name, a.row_id, a.old_row, a.new_row);
    o := a.old_row - array['pin_hash', 'client_key']; w := a.new_row - array['pin_hash', 'client_key']; subj := null; who := null;
    if health then o := null; w := null;   -- only that something changed, never what or for whom
    else
      who := app.try_uuid(case when a.table_name in ('people', 'staff_pins') then a.row_id else coalesce(w ->> 'person_id', o ->> 'person_id') end);
      js := null;
      if a.table_name <> 'people' and app.try_uuid(a.row_id) is not null and to_regclass('public.' || quote_ident(a.table_name)) is not null
         and exists (select 1 from pg_attribute x where x.attrelid = to_regclass('public.' || quote_ident(a.table_name)) and x.attname = 'id' and x.atttypid = 'uuid'::regtype) then
        execute format('select to_jsonb(z) from public.%I z where z.id = $1', a.table_name) into js using app.try_uuid(a.row_id);
      end if;
      js := coalesce(js, '{}') || coalesce(o, '{}') || coalesce(w, '{}');
      if a.table_name in ('form_entries', 'skill_checks', 'skill_needs') then
        js := coalesce((select jsonb_build_object('title', t.title, 'title_sr', t.title_sr) from public.form_templates t where t.id = app.try_uuid(js ->> 'template_id')),
                       (select jsonb_build_object('title', k.title, 'title_sr', k.title_sr) from public.skills k where k.id = app.try_uuid(js ->> 'skill_id')), '{}') || js;
      end if;
      who := coalesce(who, app.try_uuid(js ->> 'person_id'));
      subj := coalesce(js ->> 'title', js ->> 'label', js ->> 'name', js ->> 'supplier', js ->> 'key', js ->> 'item', '');
      ids := ids || array(select app.try_uuid(v.value) from (select value from jsonb_each_text(coalesce(o, '{}')) union all select value from jsonb_each_text(coalesce(w, '{}'))) v where app.try_uuid(v.value) is not null);
    end if;
    ids := ids || array_remove(array[a.actor, who], null);
    out_ := out_ || jsonb_build_array(jsonb_build_object('id', a.id, 'at', a.at, 'by', a.actor, 'table', a.table_name, 'action', a.action, 'rid', place, 'person', who, 'private', health,
      'subject', nullif(subj, ''), 'subject_sr', case when not health then coalesce(js ->> 'title_sr', js ->> 'label_sr') end,
      'day', case when not health then left(coalesce(js ->> 'work_date', js ->> 'business_date', js ->> 'week_start', js ->> 'start_date', js ->> 'effective_from', js ->> 'effective_date', js ->> 'day', js ->> 'month'), 10) end,
      'q', case when a.table_name = 'form_entries' and a.action = 'UPDATE' and not health and (w ? 'answers') then
        (select jsonb_object_agg(z ->> 'id', jsonb_build_array(z ->> 'label', z ->> 'label_sr')) from jsonb_array_elements(case when jsonb_typeof(js -> 'fields') = 'array' then js -> 'fields' else '[]' end) z where z ->> 'id' is not null) end,
      'old', o, 'new', w));
  end loop;
  return jsonb_build_object('rows', out_, 'next', case when more then last_ end,
    'names', (select coalesce(jsonb_object_agg(z.id, z.n), '{}') from (
        select p.id, p.full_name n from public.people p where p.id = any (ids)
        union all select d.id, d.name from public.departments d where d.id = any (ids)
        union all select r.id, r.name from public.restaurants r where r.id = any (ids)) z));
end $f$;
revoke all on function app.log_place(text, text, jsonb, jsonb), public.change_log(date, date, uuid, text[], text, boolean, bigint, integer) from public, anon;
revoke all on function app.log_place(text, text, jsonb, jsonb) from authenticated;
grant execute on function public.change_log(date, date, uuid, text[], text, boolean, bigint, integer) to authenticated;
commit;
