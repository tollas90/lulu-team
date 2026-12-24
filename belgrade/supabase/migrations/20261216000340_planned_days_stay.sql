-- 340 (board round 92): the days a sick person was planned for are kept when their shifts are taken off, so late-recorded sickness and
-- "No cover needed" no longer cut sick pay; copying a week leaves the kitchen's published rota alone; changes after the kitchen's own
-- publish stay in the record; the change log finds names typed without Serbian letters.
begin;
create table public.planned_days (
  person_id uuid not null references public.people(id) on delete cascade,
  day date not null,
  primary key (person_id, day)
);
alter table public.planned_days enable row level security;
revoke all on public.planned_days from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.leave_frees_shifts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- an absence taken back: the days are no longer kept for it
  if tg_op = 'UPDATE' and old.status = 'approved' and new.status <> 'approved' and old.kind <> 'day_off' then
    delete from public.planned_days k where k.person_id = old.person_id and k.day between old.start_date and old.end_date;
  end if;
  if new.status <> 'approved' or (tg_op = 'UPDATE' and old.status = 'approved'
       and new.start_date = old.start_date and new.end_date = old.end_date) then return new; end if;
  if new.kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'day_off') then return new; end if;
  perform set_config('app.quiet', 'on', true);
  -- what they were planned for: sick pay counts these days, whatever happens to the shift afterwards
  if new.kind <> 'day_off' then
    insert into public.planned_days (person_id, day)
      select s.person_id, s.work_date from public.shifts s where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
      union select o.from_person, o.work_date from public.open_shifts o where o.from_person = new.person_id and o.reason in ('sick', 'leave', 'no_show') and o.work_date between new.start_date and new.end_date
    on conflict do nothing;
  end if;
  update public.open_shifts set reason = case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
   where from_person = new.person_id and reason = 'no_show' and filled_at is null and work_date between new.start_date and new.end_date;
  with gone as (
    delete from public.shifts s
     where s.person_id = new.person_id and s.kind = 'work' and s.work_date between new.start_date and new.end_date
       and not app.week_locked(s.restaurant_id, s.work_date)
    returning s.*
  )
  insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
  select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id,
         case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
  from gone g
  where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1
    and not exists (select 1 from public.open_shifts o where o.restaurant_id = g.restaurant_id and o.from_person = g.person_id
                     and o.work_date = g.work_date and o.start_at = g.start_at);
  perform set_config('app.quiet', 'off', true);
  perform app.tell_borrower(new.person_id, new.start_date, new.end_date);
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.sick_slots(pid uuid, a date, b date)
 RETURNS SETOF date
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select x.id, coalesce(x.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people x where x.id = pid),
  -- the days planned for them in the weeks of this sickness, on the rota or already taken off it
  pl as materialized (
    select s.work_date as day from public.shifts s where s.person_id = pid and s.kind = 'work'
       and s.work_date between greatest(date_trunc('week', a)::date, date '2026-12-01') and date_trunc('week', b)::date + 6
    union
    select k.day from public.planned_days k where k.person_id = pid
       and k.day between greatest(date_trunc('week', a)::date, date '2026-12-01') and date_trunc('week', b)::date + 6
    union
    select o.work_date from public.open_shifts o where o.from_person = pid and o.reason in ('sick', 'leave')
       and o.work_date between greatest(date_trunc('week', a)::date, date '2026-12-01') and date_trunc('week', b)::date + 6),
  d as (
    select g::date as day, date_trunc('week', g)::date as wk, w.wd, extract(isodow from g)::smallint = any (w.wd) as usual, exists (select 1 from pl where pl.day = g::date) as planned
      from p cross join lateral generate_series(a, b, interval '1 day') g
      cross join lateral (select coalesce(app.wd_on(p.id, g::date, p.wd), '{1,2,3,4,5}'::smallint[]) as wd) w),
  w as (
    select d.wk, bool_or(d.planned) as any_planned, max(cardinality(d.wd)) as cap,
           (select count(*) from pl where pl.day between d.wk and d.wk + 6 and pl.day not between a and b)::int as others
      from d group by d.wk),
  n as (
    -- none of these days was planned for them (no rota yet): the usual working days, up to the contract's days with the rest of that week
    select d.day, row_number() over (partition by d.wk order by d.day) as i from d join w using (wk)
     where d.day >= date '2026-12-01' and d.usual and not w.any_planned)
  select d.day from d where d.day < date '2026-12-01' and d.usual
  union all
  select d.day from d where d.day >= date '2026-12-01' and d.planned
  union all
  select n.day from n join d on d.day = n.day join w on w.wk = d.wk where n.i <= w.cap - w.others
$function$;
-- what is known today is kept from now on
insert into public.planned_days (person_id, day)
  select o.from_person, o.work_date from public.open_shifts o where o.from_person is not null and o.reason in ('sick', 'leave') and o.work_date >= date '2026-12-01'
  on conflict do nothing;

-- the kitchen that published its own rota keeps it as it is
CREATE OR REPLACE FUNCTION public.copy_shifts(rows jsonb)
 RETURNS TABLE(added integer, skipped jsonb)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r jsonb; n int := 0; sk jsonb := '[]'::jsonb; nm text;
begin
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 500 then raise exception 'Copy up to 500 shifts at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    continue when exists (select 1 from public.rota_weeks w where w.restaurant_id = (r ->> 'restaurant_id')::uuid and w.week_start = date_trunc('week', (r ->> 'work_date')::date)::date
                            and w.status = 'draft' and w.kitchen_published_at is not null)
      and app.shift_out((r ->> 'restaurant_id')::uuid, (r ->> 'work_date')::date, nullif(r ->> 'department_id', '')::uuid, (r ->> 'person_id')::uuid);
    continue when exists (select 1 from public.shifts s where s.restaurant_id = (r ->> 'restaurant_id')::uuid and s.person_id = (r ->> 'person_id')::uuid and s.work_date = (r ->> 'work_date')::date
      and s.kind = coalesce(r ->> 'kind', 'work')
      and (s.start_at is null or (s.start_at < (r ->> 'end_at')::timestamp and s.end_at > (r ->> 'start_at')::timestamp)));
    begin
      insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note, job_title)
      values ((r ->> 'restaurant_id')::uuid, (r ->> 'person_id')::uuid, nullif(r ->> 'department_id', '')::uuid, (r ->> 'work_date')::date,
              coalesce(r ->> 'kind', 'work'), (r ->> 'start_at')::timestamp, (r ->> 'end_at')::timestamp,
              coalesce((r ->> 'break_min')::int, 0), r ->> 'note', r ->> 'job_title');
      n := n + 1;
    exception when others then
      select full_name into nm from public.people where id = (r ->> 'person_id')::uuid;
      sk := sk || jsonb_build_object('person_id', r ->> 'person_id', 'person', coalesce(nm, ''), 'date', r ->> 'work_date',
                                     'why', case when sqlstate = '42501' and sqlerrm like '%row-level security%' then 'You cannot plan this person here' else sqlerrm end);
    end;
  end loop;
  return query select n, sk;
end $function$;

-- from when a shift counts as changed after publishing: the kitchen's own publish, when it came first
create function app.shift_out_since(w public.rota_weeks, a public.audit_log) returns timestamptz language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select case when w.kitchen_published_at is not null and app.kitchen_dep(coalesce(app.try_uuid(app.shift_field(a.row_id, a.old_row, a.new_row, 'department_id')),
                     (select p.department_id from public.people p where p.id = app.try_uuid(app.shift_field(a.row_id, a.old_row, a.new_row, 'person_id')))))
              then least(w.kitchen_published_at, w.published_at) else w.published_at end
$f$;
revoke all on function app.shift_out_since(public.rota_weeks, public.audit_log) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION public.rota_changes(rid uuid, p_week date)
 RETURNS TABLE(at timestamp with time zone, who text, action text, person text, work_date date, was text, now_is text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w public.rota_weeks;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select * into w from public.rota_weeks x where x.restaurant_id = rid and x.week_start = p_week;
  if coalesce(w.published_at, w.kitchen_published_at) is null then return; end if;
  return query
  select a.at, coalesce(pa.full_name, 'System'), a.action,
         (select full_name from public.people where id = app.shift_field(a.row_id, a.old_row, a.new_row, 'person_id')::uuid),
         app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date,
         case when a.old_row is not null then concat_ws(' ',
            case when a.action = 'UPDATE' and a.old_row ->> 'person_id' is distinct from a.new_row ->> 'person_id'
                 then (select full_name from public.people where id = (a.old_row ->> 'person_id')::uuid) end,
            to_char(app.shift_field(a.row_id, null, a.old_row, 'start_at')::timestamp, 'HH24:MI') || '–' || to_char(app.shift_field(a.row_id, null, a.old_row, 'end_at')::timestamp, 'HH24:MI')) end,
         case when a.new_row is not null and a.action <> 'DELETE' then
            to_char(app.shift_field(a.row_id, null, a.new_row, 'start_at')::timestamp, 'HH24:MI') || '–' || to_char(app.shift_field(a.row_id, null, a.new_row, 'end_at')::timestamp, 'HH24:MI') end
    from public.audit_log a left join public.people pa on pa.id = a.actor
   where a.table_name = 'shifts' and a.at > least(w.published_at, w.kitchen_published_at) and a.at > app.shift_out_since(w, a)
     and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
     and app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date between w.week_start and w.week_start + 6
   order by a.at;
end $function$;
CREATE OR REPLACE FUNCTION public.raspored(rid uuid, p_month date)
 RETURNS TABLE(week_start date, status text, published_at timestamp with time zone, published_by text, warnings jsonb, changes_after integer, last_change timestamp with time zone, late_publish boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select w.week_start, w.status, w.published_at, pb.full_name, w.publish_warnings, ch.n, ch.last,
         w.published_at is not null and (w.published_at at time zone 'Europe/Belgrade')::date > w.week_start - 5
    from public.rota_weeks w
    left join public.people pb on pb.id = w.published_by
    left join lateral (
      select count(*)::int as n, max(a.at) as last from public.audit_log a
       where a.table_name = 'shifts' and a.at > least(w.published_at, w.kitchen_published_at) and a.at > app.shift_out_since(w, a)
         and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
         and app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date between w.week_start and w.week_start + 6) ch on true
   where w.restaurant_id = rid and w.week_start between m0 - 6 and m1
   order by w.week_start;
end $function$;

CREATE OR REPLACE FUNCTION public.sop_editor_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare g boolean := app.is_group_hr() or app.is_owner(); l record; gm_of uuid[]; mine uuid[]; depts text[];
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  select x.rid, x.dep into l from app.sop_depts() x join public.departments dp on dp.id = x.dep order by (dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')) desc limit 1;
  select coalesce(array_agg(r.id), '{}') into gm_of from public.restaurants r where r.active and app.is_gm(r.id);
  if not g and app.is_group_chef() then
    g := true; depts := '{kitchen,stewarding}'; mine := array(select id from public.restaurants where active);
  elsif g or cardinality(gm_of) > 0 then
    depts := case when g or app.group_chef_id() is null then '{kitchen,bar,floor,stewarding,management,all}'::text[] else '{bar,floor,management,all}'::text[] end;
    mine := case when g then array(select id from public.restaurants where active) else gm_of end;
  else
    select coalesce(array_agg(d), '{}') into depts from unnest('{kitchen,bar}'::text[]) d
      where exists (select 1 from public.departments dp where dp.id = l.dep and dp.name ~* app.dept_re(d));
    mine := array[l.rid];
  end if;
  return jsonb_build_object('group', g, 'chef', app.group_chef_id() is not null, 'depts', to_jsonb(depts),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb)
                      from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(n order by n), '[]'::jsonb) from (
        select distinct on (lower(n)) n from (
          select btrim(name) as n from public.positions where restaurant_id = any (mine)
          union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null
                  and (end_date is null or end_date >= app.task_today())) z
        where n <> '' order by lower(n), n) y),
    'owners', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name) order by p.full_name, p.id), '[]'::jsonb) from public.people p
                where not p.is_system and (p.end_date is null or p.end_date >= app.task_today())
                  and (p.id = app.me() or (p.restaurant_id = any (mine) and p.lead_department is not null)
                       or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)
                                   and (ra.role::text = 'group_hr' or (ra.role::text = 'gm' and ra.restaurant_id = any (mine)))))));
end $function$;

-- Pesic finds Pešić, Djordje finds Đorđe
create function app.fold_name(t text) returns text language sql immutable set search_path to 'public', 'pg_temp' as $f$
  select replace(translate(lower(t), 'šćčžŠĆČŽĐ', 'sccz' || 'scczđ'), 'đ', 'dj')
$f$;
revoke all on function app.fold_name(text) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION public.change_log(p_from date, p_to date, p_rid uuid DEFAULT NULL::uuid, p_tables text[] DEFAULT NULL::text[], p_find text DEFAULT NULL::text, p_auto boolean DEFAULT false, p_before bigint DEFAULT NULL::bigint, p_lim integer DEFAULT 50)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare g boolean := app.is_group_hr() or app.is_hr_role(); hr boolean := app.is_hr_role(); mine uuid[]; lim int := least(greatest(coalesce(p_lim, 50), 1), 200);
        a record; out_ jsonb := '[]'; n int := 0; seen int := 0; last_ bigint; place uuid; health boolean; o jsonb; w jsonb; subj text; who uuid; ids uuid[] := '{}'; more boolean := false;
        f timestamptz := p_from::timestamp at time zone 'Europe/Belgrade'; t timestamptz := (p_to + 1)::timestamp at time zone 'Europe/Belgrade';
        q text := nullif(btrim(coalesce(p_find, '')), ''); found_ uuid[]; js jsonb;
begin
  mine := array(select r.id from public.restaurants r where g or app.owns(r.id));
  if not g and not exists (select 1 from public.restaurants r where app.owns(r.id)) then raise exception 'Only owners and Group HR open the change log' using errcode = '42501'; end if;
  if p_rid is not null and not p_rid = any (mine) then raise exception 'Not your restaurant' using errcode = '42501'; end if;
  if q is not null then found_ := array(select p.id from public.people p where position(app.fold_name(q) in app.fold_name(p.full_name)) > 0); end if;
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
    health := not hr and app.audit_is_health(a.table_name, a.row_id, a.old_row, a.new_row);
    -- a search by name must not tell whose health record it is
    if health and q is not null and not coalesce(a.actor = any (found_), false) then last_ := a.id; continue; end if;
    if n = lim then more := true; exit; end if;
    n := n + 1; last_ := a.id;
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
end $function$;
commit;
