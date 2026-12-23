-- Board round 38 (23 Dec): the incident list, the closed list and the printout work out a person's rights once per restaurant
-- instead of once per report (5 to 10 s for an owner at 10 restaurants, close to the 8 s limit). Who sees what is unchanged.
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000206'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000206 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- Everything the incident rules ask about the signed-in person at one restaurant.
create or replace function app.issue_rights(rid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('me', app.me(), 'signed', auth.uid() is not null, 'manages', app.manages(rid), 'cc', coalesce(app.can(rid, 'control_centre', 1), false),
    'hr', app.is_hr_role(), 'gm', app.gm_or_manager(rid), 'owns', app.owns(rid), 'ceo', app.is_ceo(), 'strong', coalesce(app.strong_session(), false),
    'here', coalesce(app.is_member(rid) or app.on_shift(rid), false), 'kitchen', app.lead_kitchen(rid), 'foh', app.lead_foh(rid),
    'lead', app.is_shift_lead(rid), 'notes', coalesce(app.may_close_notes(rid), false),
    'boss', app.has_role(rid, array['owner'::public.app_role, 'ceo'::public.app_role]))
$$;

-- Reads an incident (the free text), as app.reads_incident.
create or replace function app.issue_reads(i public.ops_issues, r jsonb) returns boolean language sql stable as $$
  select coalesce(i.created_by = (r ->> 'me')::uuid, false) or (r ->> 'gm')::boolean or (r ->> 'hr')::boolean
      or (((r ->> 'manages')::boolean or (r ->> 'cc')::boolean) and not (r ->> 'owns')::boolean and not (r ->> 'ceo')::boolean)
$$;
-- An open reading the kitchen or floor lead may correct, as app.sees_kitchen_reading.
create or replace function app.issue_reading(i public.ops_issues, r jsonb) returns boolean language sql stable as $$
  select i.status = 'open' and not i.injury and i.check_item is not null
     and case when i.check_item ->> 'kitchen' = 'true' then (r ->> 'kitchen')::boolean else (r ->> 'foh')::boolean end
$$;
-- app.sees_issue, or an owner's line about an incident (app.sees_incident_flag).
create or replace function app.issue_seen(i public.ops_issues, r jsonb) returns boolean language sql stable as $$
  select ((r ->> 'signed')::boolean and (coalesce(i.created_by = (r ->> 'me')::uuid, false)
      or case when i.injury then (r ->> 'hr')::boolean or (r ->> 'gm')::boolean
              else (case when i.kind = 'incident' then app.issue_reads(i, r) else (r ->> 'manages')::boolean or (r ->> 'cc')::boolean end)
                or (i.status = 'open' and i.kind = 'maintenance' and (r ->> 'here')::boolean) end))
    or (i.kind = 'incident' and not i.injury and (r ->> 'strong')::boolean and ((r ->> 'owns')::boolean or (r ->> 'ceo')::boolean))
$$;

create or replace function app.issue_json(i public.ops_issues, r jsonb) returns jsonb language sql stable as $$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind,
    'title', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title else 'Incident: ' || app.cat_word(i.category, false) end,
    'title_sr', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title_sr else 'Incident: ' || app.cat_word(i.category, true) end,
    'detail', case when f.full_ or f.read_ then i.detail end,
    'can_close', f.read_ or (not i.injury and i.status = 'open' and app.holds_issue(i.id)), 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'category', i.category, 'urgent', i.urgent, 'photo', case when f.full_ then i.photo end,
    'by', case when f.full_ or i.kind <> 'incident' then (select full_name from public.people where id = i.created_by) end, 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ or f.fix_ then i.closed_note end,
    'details_due', i.details_due, 'can_details', (r ->> 'notes')::boolean,
    'needs_reading', coalesce(i.check_item ->> 'type' = 'number' and i.check_item ->> 'delivery' is null, false), 'delivery', i.check_item ->> 'delivery' is not null, 'unit', i.check_item ->> 'unit',
    'min', i.check_item -> 'min', 'max', i.check_item -> 'max', 'closed_reading', i.closed_reading,
    'done_by', (select full_name from public.people where id = i.done_by), 'done_note', case when f.full_ or f.fix_ or f.read_ then i.done_note end,
    'done_mine', i.done_by is not null and i.done_by = (r ->> 'me')::uuid,
    'can_verify', i.status = 'open' and i.done_by is not null and i.done_by <> (r ->> 'me')::uuid and ((r ->> 'manages')::boolean or (r ->> 'hr')::boolean or (r ->> 'owns')::boolean)
                  and (f.full_ or f.fix_ or i.kind <> 'incident'),
    'verified_by', (select full_name from public.people where id = i.verified_by))
  from (select case when i.kind = 'incident' then app.issue_reads(i, r)
                    else coalesce(i.created_by = (r ->> 'me')::uuid, false) or (r ->> 'manages')::boolean or (r ->> 'cc')::boolean or (r ->> 'hr')::boolean or (r ->> 'gm')::boolean end as full_,
               coalesce(i.ever_food, false) and not i.injury and ((r ->> 'owns')::boolean or (r ->> 'ceo')::boolean) as fix_,
               app.issue_reading(i, r) as read_ offset 0) f
$$;
create or replace function app.issue_json(i public.ops_issues) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$ select app.issue_json(i, app.issue_rights(i.restaurant_id)) $$;

create or replace function public.issues_list() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with rights as materialized (select id, app.issue_rights(id) as r from public.restaurants)
  select jsonb_build_object(
    'places', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'manager', app.manages(r.id)) order by r.name), '[]'::jsonb)
       from public.restaurants r where app.me() is not null and r.active and not app.is_head_office(r.id)
        and (app.manages(r.id) or app.is_member(r.id) or app.on_shift(r.id))),
    'injuries_hidden', (select coalesce(jsonb_object_agg(x.restaurant_id, x.n), '{}'::jsonb) from (
       select i.restaurant_id, count(*) n from public.ops_issues i join rights t on t.id = i.restaurant_id
        where i.status = 'open' and i.injury and (t.r ->> 'boss')::boolean
          and not ((t.r ->> 'signed')::boolean and (coalesce(i.created_by = (t.r ->> 'me')::uuid, false) or (t.r ->> 'hr')::boolean or (t.r ->> 'gm')::boolean)) group by 1) x),
    'issues', (select coalesce(jsonb_agg(app.issue_json(i, t.r) order by i.created_at desc), '[]'::jsonb) from public.ops_issues i join rights t on t.id = i.restaurant_id
      where (i.status = 'open' or i.injury or i.closed_at > now() - interval '60 days')
        and (app.issue_seen(i, t.r) or app.issue_reading(i, t.r)
          or (i.status = 'open' and not i.injury and i.category = 'food_safety' and (t.r ->> 'lead')::boolean))))
$$;

create or replace function public.issues_register(p_rid uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare r jsonb;
begin
  if p_rid is null or not app.can_inspect(p_rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  r := app.issue_rights(p_rid);
  return (select coalesce(jsonb_agg(app.issue_json(i, r) order by i.created_at), '[]'::jsonb) from public.ops_issues i
           where i.restaurant_id = p_rid and (i.created_at at time zone 'Europe/Belgrade')::date between p_from and p_to and app.issue_seen(i, r));
end $$;

create or replace function public.issues_closed(p_rid uuid, p_offset integer default 0) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with t as materialized (select app.issue_rights(p_rid) as r)
  select coalesce(jsonb_agg(app.issue_json(x.i, t.r) order by (x.i).closed_at desc, (x.i).id), '[]'::jsonb) from t, lateral (
    select i from public.ops_issues i
     where i.restaurant_id = p_rid and i.status = 'done' and app.issue_seen(i, t.r)
     order by i.closed_at desc, i.id offset greatest(coalesce(p_offset, 0), 0) limit 51) x
$$;

revoke all on function app.issue_rights(uuid), app.issue_reads(public.ops_issues, jsonb), app.issue_reading(public.ops_issues, jsonb), app.issue_seen(public.ops_issues, jsonb),
  app.issue_json(public.ops_issues, jsonb), app.issue_json(public.ops_issues) from public, anon, authenticated;

-- A login reset looked only at the person's home restaurant: an owner of one restaurant could reset someone who manages another one too.
create or replace function public.start_login_reset(pid uuid) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not (app.can(p.restaurant_id, 'hr_records', 2) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id))) then
    return false;
  end if;
  if exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)
              and ra.restaurant_id is not null and not app.can(ra.restaurant_id, 'hr_records', 2)) then return false; end if;
  if not app.standing_manager(pid, null) then
    update public.people set docs_locked = true, docs_ok_at = null where id = pid;
    delete from app.doc_codes where person_id = pid;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', p.restaurant_id));
  return true;
end $$;

commit;
