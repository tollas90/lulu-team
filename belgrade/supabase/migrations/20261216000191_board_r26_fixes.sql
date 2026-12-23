-- Board round 26 (v112).
-- H  "No nights or overtime until" (pregnancy, doctor's advice) stopped nights only. It now also stops a day over 8 h and a
--    week over 40 h while that date runs, the same hard stop as for parents (189). Why is told only to those who see family
--    details (app.sees_family, 190); everyone else is told that a document from HR is needed.
-- M  Fewer calls, so 30 restaurants stay under the 300 a minute: report_many() and z_gaps_many() answer several restaurants
--    in one call, through report() and z_gaps() with their own access checks. labour_by_department() takes the restaurants
--    to answer for, so one call never has to work out the whole group.
-- M  The pay rates of one spreadsheet import carry the same import_id, so the second person can approve them together.
-- M  Several deliveries a day, each with supplier, time and temperature (it was one box in the kitchen opening list).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000191'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000191 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.deliveries') is not null then
    raise exception 'Migration 20261216000191 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- The protected period: nights (neutral for those who may not know why) and overtime.
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$then 'Protected period: no work between 22:00 and 06:00'$a$,
  $b$then case when app.sees_family(pid) then 'Protected period: no work between 22:00 and 06:00' else 'Needs a document from HR before this shift' end
    when p.no_nights_until is not null and app.law('protnight') and (
           (d <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)) <= p.no_nights_until
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then case when app.sees_family(pid) then 'Protected period: no overtime (over 8 h a day or 40 h a week)' else 'Needs a document from HR before this shift' end$b$);

do $$ declare def text := pg_get_functiondef('public.rota_warnings(uuid,date)'::regprocedure);
  a text := $a$select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' from prot where night_m > 0 and app.law('protnight')$a$;
  z text := $a$from prot where app.law('protnight') group by person_id having sum(h) > 40$a$;
begin
  if position(a in def) = 0 or position(z in def) = 0 then raise exception 'patch: rota_warnings'; end if;
  def := substr(def, 1, position(a in def) - 1)
    || $b$select distinct g.person_id, g.full_name, g.work_date,
          case when app.sees_family(g.person_id) then g.warning else 'Needs a document from HR before this shift' end
     from (select person_id, full_name, work_date, 'Protected period: no work between 22:00 and 06:00' as warning from prot where night_m > 0 and app.law('protnight')
   union all
   select person_id, min(full_name), work_date, format('Protected period: %s h on one day; no overtime above 8 h', round(sum(h), 1))
     from prot where app.law('protnight') group by person_id, work_date having sum(h) > 8
   union all
   select person_id, min(full_name), null::date, format('Protected period: %s h this week; no overtime above %s h',
            round(sum(h), 1), round(coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)))
     from prot where app.law('protnight') group by person_id having sum(h) > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)) g$b$
    || substr(def, position(z in def) + length(z));
  execute def;
end $$;

-- what was kept with published weeks is read by managers who inspect them: the neutral sentence
update public.rota_weeks w set publish_warnings = (
    select jsonb_agg(case when e ->> 'warning' like 'Protected period%'
                          then jsonb_set(e, '{warning}', '"Needs a document from HR before this shift"') else e end)
      from jsonb_array_elements(w.publish_warnings) e)
 where jsonb_typeof(w.publish_warnings) = 'array' and w.publish_warnings::text like '%Protected period%';

-- =============================================================================================================================
-- Several restaurants in one call. Each is read by the single-restaurant function, which checks access.
create function public.report_many(d_from date, d_to date, rids uuid[]) returns jsonb
language plpgsql stable set search_path = public, pg_temp as $$
begin
  if coalesce(cardinality(rids), 0) > 10 then raise exception 'At most 10 restaurants at a time' using errcode = '22023'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
            from unnest(rids) u(id) cross join lateral public.report(d_from, d_to, u.id) x
           where u.id is not null);
end $$;
revoke all on function public.report_many(date, date, uuid[]) from public, anon;
grant execute on function public.report_many(date, date, uuid[]) to authenticated;

create function public.z_gaps_many(rids uuid[], p_from date, p_to date) returns jsonb
language plpgsql stable set search_path = public, pg_temp as $$
begin
  if coalesce(cardinality(rids), 0) > 10 then raise exception 'At most 10 restaurants at a time' using errcode = '22023'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object('restaurant_id', u.id) order by u.id, x.business_date), '[]'::jsonb)
            from unnest(rids) u(id) cross join lateral public.z_gaps(u.id, p_from, p_to) x);
end $$;
revoke all on function public.z_gaps_many(uuid[], date, date) from public, anon;
grant execute on function public.z_gaps_many(uuid[], date, date) to authenticated;

-- labour by department: only the restaurants asked for (all of them when none are named, as before)
do $$ declare def text := pg_get_functiondef('public.labour_by_department(date,date)'::regprocedure);
  h text := 'labour_by_department(d_from date, d_to date)';
  w text := $a$and app.can(id, 'labour', 1));$a$;
begin
  if position(h in def) = 0 or position(w in def) = 0 then raise exception 'patch: labour_by_department'; end if;
  def := replace(def, h, 'labour_by_department(d_from date, d_to date, only_rids uuid[] DEFAULT NULL::uuid[])');
  def := replace(def, w, $b$and app.can(id, 'labour', 1) and (only_rids is null or id = any (only_rids)));$b$);
  drop function public.labour_by_department(date, date);
  execute def;
end $$;
revoke all on function public.labour_by_department(date, date, uuid[]) from public, anon;
grant execute on function public.labour_by_department(date, date, uuid[]) to authenticated, service_role;

-- =============================================================================================================================
alter table public.pay_rates add column import_id uuid;

-- =============================================================================================================================
-- Delivery temperatures. Written and read only through the two functions below.
create table public.deliveries (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  business_date date not null,
  at_time time not null,
  supplier text not null check (length(supplier) between 2 and 80),
  temp numeric(6,2) not null,
  min_temp numeric,
  max_temp numeric,
  note text,
  recorded_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now()
);
create index deliveries_day on public.deliveries (restaurant_id, business_date);
alter table public.deliveries enable row level security;
revoke all on public.deliveries from public, anon, authenticated;

create function public.add_delivery(p_rid uuid, p_supplier text, p_time text, p_temp text, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; f jsonb; bd date := app.business_day(); v text; val numeric; bad boolean;
  sup text := left(btrim(coalesce(p_supplier, '')), 80); why text := left(btrim(coalesce(p_note, '')), 200);
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key('kitchen_opening', p_rid);
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text;
  select x into f from jsonb_array_elements(coalesce(e.fields, t.fields)) x where x ->> 'id' = 'k05' and x ->> 'type' = 'number';
  if f is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  if length(sup) < 2 then raise exception 'Type the supplier' using errcode = '23514'; end if;
  if btrim(coalesce(p_time, '')) !~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'Type the time of the delivery' using errcode = '22023'; end if;
  v := replace(btrim(coalesce(p_temp, '')), ',', '.');
  if v !~ '^-?[0-9]{1,3}(\.[0-9]{1,2})?$' then raise exception 'Type a number for: %', f ->> 'label' using errcode = '22023'; end if;
  val := v::numeric;
  bad := coalesce(val < (f ->> 'min')::numeric, false) or coalesce(val > (f ->> 'max')::numeric, false);
  if bad and length(why) < 2 then raise exception 'Add a short note for: %', f ->> 'label' using errcode = '23514'; end if;
  insert into public.deliveries (restaurant_id, business_date, at_time, supplier, temp, min_temp, max_temp, note, recorded_by)
  values (p_rid, bd, btrim(p_time)::time, sup, val, (f ->> 'min')::numeric, (f ->> 'max')::numeric, nullif(why, ''), app.me());
  -- out of range: the same food report as a bad reading on the list
  if bad then
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
    values (t.id, t.version, t.fields, p_rid, bd::text, bd, 'checklist', app.me())
    on conflict do nothing;
    select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text;
    perform app.checklist_alert(e.id, f, v, sup || ': ' || why, true);
  end if;
end $$;
revoke all on function public.add_delivery(uuid, text, text, text, text) from public, anon;
grant execute on function public.add_delivery(uuid, text, text, text, text) to authenticated;

create function public.delivery_list(p_rid uuid, p_from date, p_to date)
returns table (business_date date, at_time text, supplier text, temp numeric, min_temp numeric, max_temp numeric, note text, by_name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select d.business_date, to_char(d.at_time, 'HH24:MI'), d.supplier, d.temp, d.min_temp, d.max_temp, d.note, p.full_name
    from public.deliveries d left join public.people p on p.id = d.recorded_by
   where d.restaurant_id = p_rid and d.business_date between p_from and p_to and app.me() is not null
     -- the history readers; people on shift read today's
     and (app.can_inspect(p_rid) or app.lead_kitchen(p_rid)
          or (d.business_date = app.business_day() and (app.manages(p_rid) or app.on_shift(p_rid))))
   order by d.business_date, d.at_time, d.created_at
$$;
revoke all on function public.delivery_list(uuid, date, date) from public, anon;
grant execute on function public.delivery_list(uuid, date, date) to authenticated;

commit;
