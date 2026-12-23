-- Board round 28 (v114).
-- H  Confirming a day no longer fails as a whole when it holds hours of someone of the same or a higher rank: the rest are
--    confirmed and those rows are returned with a name and who has to confirm them. hours_not_mine() lets the screen say so.
-- M  A delivery is chilled, frozen or dry, each with its own limits (chilled 0..5, frozen -15 or colder, dry no temperature).
-- M  A refused delivery is told to the GM and the head chef.
-- M  whoami() says whether the person works in the kitchen (the Delivery card on Today).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000193'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000193 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('public.hours_not_mine(uuid[])') is not null then
    raise exception 'Migration 20261216000193 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Hours: rows of someone the caller does not outrank (or the caller's own) are left for someone else, not an error.
create function public.hours_not_mine(ids uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person', p.full_name,
           'why', case when h.person_id = app.me() then 'self'
                       when app.person_rank(h.person_id) >= app.role_rank('gm') then 'rank_owner' else 'rank_gm' end)
           order by p.full_name, h.work_date), '[]'::jsonb)
    from public.hours h join public.people p on p.id = h.person_id
   where h.id = any(ids) and app.me() is not null and app.manages(h.restaurant_id)
     and not app.outranks(h.person_id, h.restaurant_id)
$$;
revoke all on function public.hours_not_mine(uuid[]) from public, anon;
grant execute on function public.hours_not_mine(uuid[]) to authenticated;

create or replace function public.confirm_hours_v2(rows jsonb) returns jsonb
language plpgsql set search_path = public, pg_temp as $$
declare eds uuid[]; r jsonb; hid uuid; ed uuid; pid uuid; conf uuid; n int := 0; waiting jsonb := '[]'; who uuid := app.me(); nm text;
  no jsonb; changed boolean; done boolean;
begin
  if who is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 300 then raise exception 'Confirm up to 300 rows at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    no := public.hours_not_mine(array[(r ->> 'id')::uuid]) -> 0;
    if no is not null then
      select coalesce((r ->> 'start_at')::timestamp, h.start_at) <> h.start_at or coalesce((r ->> 'end_at')::timestamp, h.end_at) <> h.end_at
             or coalesce((r ->> 'break_min')::int, h.break_min) <> h.break_min, h.confirmed_by is not null
        into changed, done from public.hours h where h.id = (r ->> 'id')::uuid;
      -- nothing to save, or confirmed hours that only someone ranked above may change: left as they are
      if not coalesce(changed, false) or (done and no ->> 'why' <> 'self') then
        if changed or not done then waiting := waiting || (no || jsonb_build_object('saved', not changed)); end if;
        continue;
      end if;
    end if;
    update public.hours x set
      start_at = coalesce((r ->> 'start_at')::timestamp, x.start_at),
      end_at = coalesce((r ->> 'end_at')::timestamp, x.end_at),
      break_min = coalesce((r ->> 'break_min')::int, x.break_min)
    where x.id = (r ->> 'id')::uuid
    returning x.id, x.edited_by, x.person_id, x.confirmed_by, x.editors into hid, ed, pid, conf, eds;
    if hid is null then
      select p.full_name into nm from public.hours h2 join public.people p on p.id = h2.person_id where h2.id = (r ->> 'id')::uuid;
      raise exception '% hours could not be saved: the week may be locked. Ask HR.', coalesce(nm, 'These') using errcode = '42501';
    end if;
    if no is not null then
      waiting := waiting || (no || jsonb_build_object('saved', true));
    elsif app.may_confirm_edits(eds) then
      if conf is null then
        update public.hours set confirmed_by = who, confirmed_at = now() where id = hid;
      end if;
      n := n + 1;
    else
      waiting := waiting || jsonb_build_object('id', hid, 'person', (select full_name from public.people where id = pid),
                                               'why', case when who = any(eds) then 'own' else 'gm' end, 'saved', true);
    end if;
    hid := null;
  end loop;
  return jsonb_build_object('confirmed', n, 'waiting', waiting);
end $$;

-- =============================================================================================================================
-- Deliveries: chilled, frozen or dry. Refused ones are told.
alter table public.deliveries
  add column kind text not null default 'chilled' check (kind in ('chilled', 'frozen', 'dry')),
  alter column temp drop not null,
  add constraint deliveries_temp check (temp is not null or kind = 'dry');

drop function public.add_delivery(uuid, text, text, text, text, boolean, uuid);
drop function public.fix_delivery(uuid, text, boolean, text, text, text, text, boolean);
drop function public.delivery_list(uuid, date, date);
drop function app.delivery_check(uuid, text, text, text, text, boolean);

-- what a delivery line may hold; f carries the limits and the name of this kind of goods
create function app.delivery_check(p_rid uuid, p_kind text, p_supplier text, p_time text, p_temp text, p_note text, p_refused boolean,
  out f jsonb, out tpl uuid, out sup text, out at_t time, out val numeric, out why text, out bad boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; v text := replace(btrim(coalesce(p_temp, '')), ',', '.');
begin
  sup := left(btrim(coalesce(p_supplier, '')), 80); why := left(btrim(coalesce(p_note, '')), 200);
  if p_kind is null or p_kind not in ('chilled', 'frozen', 'dry') then raise exception 'Choose chilled, frozen or dry goods' using errcode = '22023'; end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key('kitchen_opening', p_rid);
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = app.business_day()::text;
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
end $$;
revoke all on function app.delivery_check(uuid, text, text, text, text, text, boolean) from public, anon, authenticated;

-- a refused delivery: the GM and the head chef are told (whoever refused it is not)
create function app.delivery_refused(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare d public.deliveries; rn text; x record;
begin
  select * into d from public.deliveries where id = p_id;
  select name into rn from public.restaurants where id = d.restaurant_id;
  for x in
    select ra.person_id as pid from public.role_assignments ra where ra.restaurant_id = d.restaurant_id and ra.role::text = 'gm' and app.role_live(ra)
    union select p.id from public.people p join public.departments dp on dp.id = p.lead_department
     where p.restaurant_id = d.restaurant_id and dp.name ~* 'kitchen|kuhinj' and dp.name !~* 'pastry|poslast'
  loop
    perform app.notify(x.pid, 'delivery_refused', d.id::text, 'Delivery refused', format('%s: %s, refused and sent back. %s', rn, d.supplier, coalesce(d.note, '')),
      'Isporuka odbijena', format('%s: %s, odbijeno i vraćeno. %s', rn, d.supplier, coalesce(d.note, '')), '#/checkhistory?r=' || d.restaurant_id);
  end loop;
end $$;
revoke all on function app.delivery_refused(uuid) from public, anon, authenticated;

create function public.add_delivery(p_rid uuid, p_supplier text, p_time text, p_temp text, p_note text default null,
  p_refused boolean default false, p_key uuid default null, p_kind text default 'chilled') returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; bd date := app.business_day(); no boolean := coalesce(p_refused, false); new_id uuid;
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
end $$;
revoke all on function public.add_delivery(uuid, text, text, text, text, boolean, uuid, text) from public, anon;
grant execute on function public.add_delivery(uuid, text, text, text, text, boolean, uuid, text) to authenticated;

create function public.fix_delivery(p_id uuid, p_reason text, p_remove boolean default false, p_supplier text default null,
  p_time text default null, p_temp text default null, p_note text default null, p_refused boolean default false, p_kind text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare d public.deliveries; n public.deliveries; c record; why text := left(btrim(coalesce(p_reason, '')), 200); old jsonb;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not app.may_fix_delivery(d) then
    raise exception 'Only who entered it (the same day) or the GM corrects a delivery' using errcode = '42501';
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
  if not coalesce(p_remove, false) and c.bad and row(n.temp, n.kind) is distinct from row(d.temp, d.kind) and d.business_date = app.business_day() then
    perform app.delivery_alert(d.restaurant_id, c.tpl, c.f, c.sup, c.val, c.why, n.refused);
  end if;
  if n.refused and not d.refused and n.removed_at is null then perform app.delivery_refused(p_id); end if;
end $$;
revoke all on function public.fix_delivery(uuid, text, boolean, text, text, text, text, boolean, text) from public, anon;
grant execute on function public.fix_delivery(uuid, text, boolean, text, text, text, text, boolean, text) to authenticated;

create function public.delivery_list(p_rid uuid, p_from date, p_to date)
returns table (business_date date, at_time text, supplier text, temp numeric, min_temp numeric, max_temp numeric, note text, by_name text,
               id uuid, refused boolean, removed boolean, changes jsonb, can_fix boolean, kind text)
language sql stable security definer set search_path = public, pg_temp as $$
  select d.business_date, to_char(d.at_time, 'HH24:MI'), d.supplier, d.temp, d.min_temp, d.max_temp, d.note, p.full_name,
         d.id, d.refused, d.removed_at is not null, d.changes, app.may_fix_delivery(d), d.kind
    from public.deliveries d left join public.people p on p.id = d.recorded_by
   where d.restaurant_id = p_rid and d.business_date between p_from and p_to and app.me() is not null
     -- the history readers; people on shift read today's
     and (app.can_inspect(p_rid) or app.lead_kitchen(p_rid)
          or (d.business_date = app.business_day() and (app.manages(p_rid) or app.on_shift(p_rid))))
   order by d.business_date, d.at_time, d.created_at
$$;
revoke all on function public.delivery_list(uuid, date, date) from public, anon;
grant execute on function public.delivery_list(uuid, date, date) to authenticated;

select pg_temp.patch('public.whoami()'::regprocedure, $a$'agency', p.agency,$a$,
  $b$'agency', p.agency,
    'kitchen', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and d.name ~* 'kitchen|kuhinj|pastry|poslast'),$b$);

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 114 $$;

commit;
