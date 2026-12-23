-- Board round 27 (v113).
-- H  A delivery that was refused and sent back is recorded as that, with its real temperature. A food report raised by a
--    delivery is closed by saying what was done: there is nothing left to measure again.
-- M  A mistyped delivery is corrected or removed by who entered it (the same day) or the GM, with a reason; the old value
--    stays on the list and in the change log. A repeat send does not make a second line.
-- M  "No nights or overtime until" is no longer readable through the table or the HR dates: parent_details() for those who
--    see family details (app.sees_family).
-- M  An import_id stays on a pay rate only as imported by group HR or an owner: any later change takes it out of the batch.
--    An hourly rate above 5,000 RSD is refused (a monthly salary typed in the wrong place).
-- M  payroll_many() reads one part of the payroll page for several restaurants in one call.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000192'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000192 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('public.payroll_many(text,date,uuid[])') is not null then
    raise exception 'Migration 20261216000192 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Deliveries: refused, one line per send, corrected or removed with the old value kept.
alter table public.deliveries
  add column refused boolean not null default false,
  add column client_key uuid unique,
  add column removed_at timestamptz,
  add column changes jsonb not null default '[]'::jsonb;

drop function public.add_delivery(uuid, text, text, text, text);
drop function public.delivery_list(uuid, date, date);

-- what a delivery line may hold, the same for a new line and a corrected one
create function app.delivery_check(p_rid uuid, p_supplier text, p_time text, p_temp text, p_note text, p_refused boolean,
  out f jsonb, out tpl uuid, out sup text, out at_t time, out val numeric, out why text, out bad boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; v text := replace(btrim(coalesce(p_temp, '')), ',', '.');
begin
  sup := left(btrim(coalesce(p_supplier, '')), 80); why := left(btrim(coalesce(p_note, '')), 200);
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key('kitchen_opening', p_rid);
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = app.business_day()::text;
  select x into f from jsonb_array_elements(coalesce(e.fields, t.fields)) x where x ->> 'id' = 'k05' and x ->> 'type' = 'number';
  if f is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  tpl := t.id;
  if length(sup) < 2 then raise exception 'Type the supplier' using errcode = '23514'; end if;
  if btrim(coalesce(p_time, '')) !~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'Type the time of the delivery' using errcode = '22023'; end if;
  at_t := btrim(p_time)::time;
  if v !~ '^-?[0-9]{1,3}(\.[0-9]{1,2})?$' then raise exception 'Type a number for: %', f ->> 'label' using errcode = '22023'; end if;
  val := v::numeric;
  bad := coalesce(val < (f ->> 'min')::numeric, false) or coalesce(val > (f ->> 'max')::numeric, false);
  if (bad or coalesce(p_refused, false)) and length(why) < 2 then raise exception 'Add a short note for: %', f ->> 'label' using errcode = '23514'; end if;
end $$;
revoke all on function app.delivery_check(uuid, text, text, text, text, boolean) from public, anon, authenticated;

-- out of range: the same food report as a bad reading on the list, marked as a delivery (no new reading to take)
create function app.delivery_alert(p_rid uuid, tpl uuid, f jsonb, sup text, val numeric, why text, p_refused boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; bd date := app.business_day();
begin
  select * into t from public.form_templates where id = tpl;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
  values (t.id, t.version, t.fields, p_rid, bd::text, bd, 'checklist', app.me())
  on conflict do nothing;
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text;
  perform app.checklist_alert(e.id, f || '{"delivery": true}', val::text,
    sup || ': ' || case when p_refused then 'Refused, sent back / Odbijeno, vraćeno. ' else '' end || why, true);
end $$;
revoke all on function app.delivery_alert(uuid, uuid, jsonb, text, numeric, text, boolean) from public, anon, authenticated;

create function public.add_delivery(p_rid uuid, p_supplier text, p_time text, p_temp text, p_note text default null,
  p_refused boolean default false, p_key uuid default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; bd date := app.business_day(); no boolean := coalesce(p_refused, false);
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  select * into c from app.delivery_check(p_rid, p_supplier, p_time, p_temp, p_note, no);
  -- one line per delivery: the same send again, or the same supplier, time and temperature within a minute, is that line
  perform pg_advisory_xact_lock(hashtext('delivery' || p_rid::text));
  if exists (select 1 from public.deliveries d where d.client_key = p_key)
     or exists (select 1 from public.deliveries d where d.restaurant_id = p_rid and d.business_date = bd and d.removed_at is null
                 and lower(d.supplier) = lower(c.sup) and d.at_time = c.at_t and d.temp = c.val and d.refused = no
                 and d.created_at > now() - interval '1 minute') then
    return;
  end if;
  insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, min_temp, max_temp, note, recorded_by, refused, client_key)
  values (p_rid, bd, c.at_t, c.sup, c.val, (c.f ->> 'min')::numeric, (c.f ->> 'max')::numeric, nullif(c.why, ''), app.me(), no, p_key);
  if c.bad then perform app.delivery_alert(p_rid, c.tpl, c.f, c.sup, c.val, c.why, no); end if;
end $$;
revoke all on function public.add_delivery(uuid, text, text, text, text, boolean, uuid) from public, anon;
grant execute on function public.add_delivery(uuid, text, text, text, text, boolean, uuid) to authenticated;

create function app.may_fix_delivery(d public.deliveries) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select d.removed_at is null and app.me() is not null
     and (app.is_gm(d.restaurant_id) or (d.recorded_by = app.me() and d.business_date = app.business_day()))
$$;
revoke all on function app.may_fix_delivery(public.deliveries) from public, anon, authenticated;

create function public.fix_delivery(p_id uuid, p_reason text, p_remove boolean default false, p_supplier text default null,
  p_time text default null, p_temp text default null, p_note text default null, p_refused boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare d public.deliveries; n public.deliveries; c record; why text := left(btrim(coalesce(p_reason, '')), 200); old jsonb;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not app.may_fix_delivery(d) then
    raise exception 'Only who entered it (the same day) or the GM corrects a delivery' using errcode = '42501';
  end if;
  if length(why) < 2 then raise exception 'Say why' using errcode = '23514'; end if;
  old := jsonb_build_object('supplier', d.supplier, 'at_time', to_char(d.at_time, 'HH24:MI'), 'temp', d.temp, 'note', d.note, 'refused', d.refused);
  if coalesce(p_remove, false) then
    update public.deliveries set removed_at = now() where id = p_id returning * into n;
  else
    select * into c from app.delivery_check(d.restaurant_id, p_supplier, p_time, p_temp, p_note, p_refused);
    -- nothing changed (a repeat send): nothing to keep
    if row(c.sup, c.at_t, c.val, nullif(c.why, ''), coalesce(p_refused, false)) is not distinct from row(d.supplier, d.at_time, d.temp, d.note, d.refused) then return; end if;
    update public.deliveries set supplier = c.sup, at_time = c.at_t, temp = c.val, note = nullif(c.why, ''), refused = coalesce(p_refused, false)
     where id = p_id returning * into n;
  end if;
  update public.deliveries set changes = changes || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
    'reason', why, 'removed', coalesce(p_remove, false), 'old', old) where id = p_id;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'deliveries', p_id::text, case when coalesce(p_remove, false) then 'REMOVE' else 'CORRECT' end, to_jsonb(d), to_jsonb(n) || jsonb_build_object('reason', why));
  -- a corrected temperature that is out of range is reported like a new one (checked against the limits of the line)
  if not coalesce(p_remove, false) and c.bad and n.temp is distinct from d.temp and d.business_date = app.business_day() then
    perform app.delivery_alert(d.restaurant_id, c.tpl, c.f, c.sup, c.val, c.why, n.refused);
  end if;
end $$;
revoke all on function public.fix_delivery(uuid, text, boolean, text, text, text, text, boolean) from public, anon;
grant execute on function public.fix_delivery(uuid, text, boolean, text, text, text, text, boolean) to authenticated;

create function public.delivery_list(p_rid uuid, p_from date, p_to date)
returns table (business_date date, at_time text, supplier text, temp numeric, min_temp numeric, max_temp numeric, note text, by_name text,
               id uuid, refused boolean, removed boolean, changes jsonb, can_fix boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select d.business_date, to_char(d.at_time, 'HH24:MI'), d.supplier, d.temp, d.min_temp, d.max_temp, d.note, p.full_name,
         d.id, d.refused, d.removed_at is not null, d.changes, app.may_fix_delivery(d)
    from public.deliveries d left join public.people p on p.id = d.recorded_by
   where d.restaurant_id = p_rid and d.business_date between p_from and p_to and app.me() is not null
     -- the history readers; people on shift read today's
     and (app.can_inspect(p_rid) or app.lead_kitchen(p_rid)
          or (d.business_date = app.business_day() and (app.manages(p_rid) or app.on_shift(p_rid))))
   order by d.business_date, d.at_time, d.created_at
$$;
revoke all on function public.delivery_list(uuid, date, date) from public, anon;
grant execute on function public.delivery_list(uuid, date, date) to authenticated;

-- closing a report raised by a delivery asks what was done, not for a new reading
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$if i.check_item ->> 'type' = 'number' then$a$,
  $b$if i.check_item ->> 'type' = 'number' and not coalesce((i.check_item ->> 'delivery')::boolean, false) then$b$);
select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure,
  $a$'needs_reading', coalesce(i.check_item ->> 'type' = 'number', false),$a$,
  $b$'needs_reading', coalesce(i.check_item ->> 'type' = 'number' and i.check_item ->> 'delivery' is null, false), 'delivery', i.check_item ->> 'delivery' is not null,$b$);
-- reports already open that a delivery raised
update public.ops_issues o set check_item = o.check_item || '{"delivery": true}'
 where o.status = 'open' and o.check_item ->> 'id' = 'k05'
   and exists (select 1 from public.deliveries d where d.restaurant_id = o.restaurant_id and position(d.supplier || ': ' in coalesce(o.detail, '')) > 0);

-- =============================================================================================================================
-- "No nights or overtime until": health data, read like the other family details.
revoke select (no_nights_until) on public.people from authenticated;
drop function public.parent_details(uuid);
create function public.parent_details(pid uuid) returns table(child_born date, single_parent boolean, night_consent_at date, no_nights_until date)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.child_born, p.single_parent, p.night_consent_at, p.no_nights_until from public.people p
   where p.id = pid and (p.id = app.me() or app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner())
$$;
revoke all on function public.parent_details(uuid) from public, anon;
grant execute on function public.parent_details(uuid) to authenticated;
select pg_temp.patch('public.hr_alerts()'::regprocedure,
  $a$('No night work or overtime until', p.no_nights_until, false, 30)$a$,
  $b$('No night work or overtime until', case when app.sees_family(p.id) then p.no_nights_until end, false, 30)$b$);

-- =============================================================================================================================
-- Pay rates: the import mark means "exactly as the spreadsheet had it".
select pg_temp.patch('app.guard_pay_rates()'::regprocedure,
  $a$if auth.uid() is null then return coalesce(new, old); end if;$a$,
  $b$if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op <> 'DELETE' and new.hourly_rate > 5000 and (tg_op = 'INSERT' or new.hourly_rate is distinct from old.hourly_rate) then
    raise exception 'An hourly rate over 5,000 RSD is not accepted: for a monthly salary choose a monthly amount' using errcode = '23514';
  end if;$b$);
select pg_temp.patch('app.guard_pay_rates()'::regprocedure,
  $a$new.status := 'pending'; new.approved_by := null; new.approved_at := null;$a$,
  $b$new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    if not (app.is_group_hr() or app.is_owner()) then new.import_id := null; end if;$b$);
select pg_temp.patch('app.guard_pay_rates()'::regprocedure,
  $a$-- UPDATE: only the decision on a waiting rate$a$,
  $b$-- UPDATE: only the decision on a waiting rate
  new.import_id := old.import_id;$b$);
select pg_temp.patch('app.guard_pay_rates()'::regprocedure,
  $a$new.set_by := app.me(); new.set_at := now();
  end if;$a$,
  $b$new.set_by := app.me(); new.set_at := now();
    new.import_id := null;
  end if;$b$);

-- =============================================================================================================================
-- One part of the payroll page for up to 10 restaurants. Each is read by the single-restaurant function, which checks access;
-- one that fails says so without losing the others.
create function public.payroll_many(p_part text, p_month date, rids uuid[]) returns jsonb
language plpgsql set search_path = public, pg_temp as $$
declare r uuid; x jsonb; res jsonb := '{}';
begin
  if coalesce(cardinality(rids), 0) > 10 then raise exception 'At most 10 restaurants at a time' using errcode = '22023'; end if;
  foreach r in array coalesce(rids, '{}') loop
    begin
      case p_part
        when 'month' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_month(r, p_month) t;
        when 'extras' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_extras(r, p_month) t;
        when 'periods' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_rate_periods(r, p_month) t;
        when 'notes' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.sick_notes_missing(r, p_month) t;
        when 'spells' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_sick_spells(r, p_month) t;
        when 'adjustments' then select coalesce(jsonb_agg(to_jsonb(t)), '[]') into x from public.payroll_adjustments(r, p_month) t;
        when 'adj_spells' then select coalesce(jsonb_agg(to_jsonb(t) order by t.person_id, t.for_month, t.d_from, t.d_to, t.removed), '[]') into x from public.payroll_adj_spells(r, p_month) t;
        when 'warnings' then x := public.payroll_close_warnings(r, p_month);
        when 'bridge' then x := public.labour_bridge(r, p_month);
        when 'rewards' then x := public.reward_payroll(r, p_month);
        when 'frozen' then x := public.payroll_frozen(r, p_month);
        else raise exception 'Unknown part of the payroll';
      end case;
      res := res || jsonb_build_object(r::text, jsonb_build_object('data', x));
    exception when others then
      res := res || jsonb_build_object(r::text, jsonb_build_object('error', sqlerrm));
    end;
  end loop;
  return res;
end $$;
revoke all on function public.payroll_many(text, date, uuid[]) from public, anon;
grant execute on function public.payroll_many(text, date, uuid[]) to authenticated;

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 113 $$;

commit;
