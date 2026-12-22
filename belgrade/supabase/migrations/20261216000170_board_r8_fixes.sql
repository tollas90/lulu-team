-- Fresh board round 8 fixes.
-- H1 A public holiday inside annual or paid leave is not a leave day: paid as holiday, DP in the records.
-- H2 Data export: incidents in full only for the person's own reports.
-- M  Changes to a closed day's notes need a reason, keep the old text (GM and group HR read it) and tell the GM.
--    Every incident is logged in Incidents and repairs; owners are told restaurant, category and urgency, no free text.
--    A repair note is its own field. Doctor's note columns are written only through the functions.
--    Retention as the privacy notice says. Restaurants: opening list, pre-opening days, closed restaurants' history.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000170'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000170 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.close_note_history') is not null then
    raise exception 'Migration 20261216000170 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- H1 holiday inside annual / paid leave ---------------------------------------------------------------------------------
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure,
  $a$and s.kind in ('sick', 'unpaid_leave', 'maternity', 'annual_leave', 'paid_leave')
                        and ph.day between s.start_date and s.end_date)$a$,
  $b$and s.kind in ('sick', 'unpaid_leave', 'maternity')
                        and ph.day between s.start_date and s.end_date)$b$);
-- records: that day inside the leave is DP, not GO / PO (the DP branch below still leaves leave days to this one)
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure,
  $a$case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end,$a$,
  $b$case when q.kind in ('annual_leave', 'paid_leave') and not coalesce(p.agency, false)
                and extract(isodow from g)::smallint = any (coalesce(app.wd_on(p.id, g::date, p.work_days), '{1,2,3,4,5}'::smallint[]))
                and exists (select 1 from public.public_holidays ph join public.restaurants rr on rr.country = ph.country where rr.id = rid and ph.day = g::date)
              then 'DP'
              else case q.kind when 'annual_leave' then 'GO' when 'sick' then 'BO' when 'paid_leave' then 'PO' when 'unpaid_leave' then 'NO' else 'PD' end end,$b$);

-- H2 data export: other people's text stays theirs ----------------------------------------------------------------------
select pg_temp.patch('app.person_data_more(uuid)'::regprocedure,
  $a$'incidents', (select coalesce(jsonb_agg(jsonb_build_object('at', i.created_at, 'kind', i.kind, 'title', i.title, 'detail', i.detail, 'injury', i.injury, 'photo', i.photo,
                             'reported_by_them', coalesce(i.created_by = pid, false), 'closed_by_them', coalesce(i.closed_by = pid, false)) order by i.created_at), '[]')
                  from public.ops_issues i, public.people p where p.id = pid and (i.created_by = pid or i.closed_by = pid$a$,
  $b$'incidents', (select coalesce(jsonb_agg(case when i.created_by = pid then
                             jsonb_build_object('at', i.created_at, 'kind', i.kind, 'title', i.title, 'detail', i.detail, 'injury', i.injury, 'photo', i.photo,
                               'reported_by_them', true, 'closed_by_them', coalesce(i.closed_by = pid, false),
                               'closing_note', case when i.closed_by = pid then i.closed_note end)
                           else jsonb_strip_nulls(jsonb_build_object('at', i.created_at, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
                               'category', i.category,
                               'named_in_it', coalesce(i.title ilike '%' || p.full_name || '%' or i.detail ilike '%' || p.full_name || '%' or i.closed_note ilike '%' || p.full_name || '%', false),
                               'closed_by_them', coalesce(i.closed_by = pid, false), 'closing_note', case when i.closed_by = pid then i.closed_note end)) end
                           order by i.created_at), '[]')
                  from public.ops_issues i, public.people p where p.id = pid and (i.created_by = pid or i.closed_by = pid$b$);
-- why a colleague gave up a shift is theirs
select pg_temp.patch('app.person_data_more(uuid)'::regprocedure,
  $a$'reason', o.reason)), '[]')$a$, $b$'reason', case when o.from_person = pid then o.reason end)), '[]')$b$);

-- close notes: history, reason, the GM is told ----------------------------------------------------------------------------
alter table public.daily_closes add column if not exists note_reason text;
create table public.close_note_history (
  id bigint generated always as identity primary key,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  business_date date not null,
  field text not null, old_text text, new_text text, reason text,
  changed_by uuid references public.people(id) on delete set null, changed_by_name text,
  changed_at timestamptz not null default now());
create index close_note_history_day on public.close_note_history (restaurant_id, business_date);
alter table public.close_note_history enable row level security;
revoke all on public.close_note_history from public, anon, authenticated;
grant select on public.close_note_history to authenticated;
create policy close_note_history_read on public.close_note_history for select to authenticated
  using (app.strong_session() and (app.is_hr_role() or app.has_gm_role(app.me(), restaurant_id)));
grant execute on function app.has_gm_role(uuid, uuid) to authenticated;
select pg_temp.patch('app.guard_closes()'::regprocedure, $a$'slip_note'];$a$, $b$'slip_note', 'note_reason'];$b$);

-- every incident is logged, and owners are told: restaurant, category, urgency, never the text
create or replace function app.cat_word(cat text, sr boolean) returns text language sql immutable as $$
  select case when sr then case cat when 'food_safety' then 'Bezbednost hrane' when 'accident' then 'Povreda ili nezgoda' when 'security' then 'Obezbeđenje'
                                    when 'equipment' then 'Oprema ili objekat' else 'Ostalo' end
              else case cat when 'food_safety' then 'Food safety' when 'accident' then 'Accident or injury' when 'security' then 'Security'
                            when 'equipment' then 'Equipment or building' else 'Other' end end
$$;
revoke all on function app.cat_word(text, boolean) from public, anon;
grant execute on function app.cat_word(text, boolean) to authenticated;
create or replace function app.issue_tell(iid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues; rn text; hurt boolean;
begin
  select * into i from public.ops_issues where id = iid;
  if i.id is null then return; end if;
  hurt := i.injury;
  select name into rn from public.restaurants where id = i.restaurant_id;
  -- nothing typed goes to a lock screen
  perform app.notify(x.person_id, case when i.kind = 'incident' then 'incident' else 'repair' end, iid::text,
      case when hurt then 'Injury reported' when i.kind = 'incident' then 'New incident' when i.urgent then 'Urgent: something is broken' else 'Something is broken' end,
      rn || ': ' || app.cat_word(i.category, false) || case when i.urgent then ', urgent' else '' end || '. Open the app.',
      case when hurt then 'Prijavljena povreda' when i.kind = 'incident' then 'Novi incident' when i.urgent then 'Hitno: nešto je pokvareno' else 'Nešto je pokvareno' end,
      rn || ': ' || app.cat_word(i.category, true) || case when i.urgent then ', hitno' else '' end || '. Otvori aplikaciju.',
      '#/issues?r=' || i.restaurant_id)
    from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra)
           and ((ra.role::text in ('gm', 'manager') and ra.restaurant_id = i.restaurant_id)
                or (hurt and ra.role::text in ('owner', 'group_hr'))
                or ((i.kind = 'incident' or (i.urgent and (i.kind = 'maintenance' or i.category = 'food_safety'))) and ra.role::text = 'owner'))) x;
end $$;
revoke all on function app.issue_tell(uuid) from public, anon, authenticated;
do $$ declare def text := pg_get_functiondef('public.report_issue(uuid,text,text,text,boolean,text,boolean,text,uuid)'::regprocedure); a int; b int;
begin
  a := position('  select name into rn from public.restaurants where id = p_rid;' in def); b := position('  return iid;' || E'\n' || 'end' in def);
  if a = 0 or b < a then raise exception 'patch: report_issue'; end if;
  execute left(def, a - 1) || E'  perform app.issue_tell(iid);\n' || substr(def, b);
end $$;
create or replace function app.close_issue_key(rid uuid, d date, kind text) returns uuid language sql immutable as $$
  select md5('close:' || rid::text || d::text || kind)::uuid
$$;
revoke all on function app.close_issue_key(uuid, date, text) from public, anon, authenticated;
create or replace function app.issue_from_close(rid uuid, d date, p_kind text, txt text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare key uuid := app.close_issue_key(rid, d, p_kind); iid uuid; day_ text := to_char(d, 'DD.MM.YYYY');
begin
  if exists (select 1 from public.ops_issues where client_key = key) then
    update public.ops_issues set
        title = case when p_kind = 'maintenance' then left(split_part(txt, E'\n', 1), 120) else title end,
        detail = left(txt, 2000)
     where client_key = key and status = 'open' and length(btrim(split_part(txt, E'\n', 1))) >= 2;
    return;
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key)
  values (rid, p_kind,
          case when p_kind = 'incident' then 'Incident noted at close, ' || day_
               when length(btrim(split_part(txt, E'\n', 1))) >= 2 then left(btrim(split_part(txt, E'\n', 1)), 120) else 'Repair noted at close, ' || day_ end,
          case when p_kind = 'incident' then 'Incident upisan na zatvaranju, ' || day_ end,
          left(txt, 2000), app.me(), case when p_kind = 'incident' then 'other' else 'equipment' end, p_kind = 'incident', key)
  on conflict do nothing returning id into iid;
  if iid is not null then perform app.issue_tell(iid); end if;
end $$;
revoke all on function app.issue_from_close(uuid, date, text, text) from public, anon, authenticated;

create or replace function app.move_close_notes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare may boolean := auth.uid() is null or app.may_close_notes(new.restaurant_id); n public.close_notes;
  why text := left(btrim(coalesce(new.note_reason, '')), 300); c record; changed int := 0; who text;
  v_staff text; v_inc text; v_other text;
begin
  new.note_reason := null;
  select * into n from public.close_notes where restaurant_id = new.restaurant_id and business_date = new.business_date;
  -- an empty note about people from someone who cannot read them keeps the one there
  v_staff := case when new.note_staff is null or (new.note_staff = '' and not may) then n.note_staff else nullif(new.note_staff, '') end;
  v_inc := case when new.note_incidents is null or (new.note_incidents = '' and not may) then n.note_incidents else nullif(new.note_incidents, '') end;
  v_other := case when new.notes is null or (new.notes = '' and not may) then n.notes else nullif(new.notes, '') end;
  if tg_op = 'UPDATE' then
    for c in select * from (values ('note_incidents', n.note_incidents, v_inc), ('note_staff', n.note_staff, v_staff), ('notes', n.notes, v_other),
        ('note_maintenance', old.note_maintenance, new.note_maintenance), ('note_kitchen', old.note_kitchen, new.note_kitchen),
        ('note_service', old.note_service, new.note_service)) x(field, o, v)
      where coalesce(o, '') is distinct from coalesce(v, '')
    loop
      if auth.uid() is not null and length(why) < 3 then
        raise exception 'This day is closed. Say why the note changes' using errcode = '23514';
      end if;
      select full_name into who from public.people where id = app.me();
      insert into public.close_note_history (restaurant_id, business_date, field, old_text, new_text, reason, changed_by, changed_by_name)
      values (new.restaurant_id, new.business_date, c.field, nullif(c.o, ''), nullif(c.v, ''), nullif(why, ''), app.me(), who);
      changed := changed + 1;
    end loop;
    if changed > 0 and app.me() is not null then
      perform app.notify(x.person_id, 'note_changed', new.restaurant_id::text || ':' || new.business_date || ':' || extract(epoch from clock_timestamp())::bigint,
          'A close note was changed', format('%s, %s. Open the day to see what was there before.', (select name from public.restaurants where id = new.restaurant_id), to_char(new.business_date, 'DD.MM.YYYY')),
          'Beleška sa zatvaranja je izmenjena', format('%s, %s. Otvori dan da vidiš šta je pre pisalo.', (select name from public.restaurants where id = new.restaurant_id), to_char(new.business_date, 'DD.MM.YYYY.')),
          '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
        from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra)
               and ((ra.role::text = 'gm' and ra.restaurant_id = new.restaurant_id)
                    or (ra.role::text = 'group_hr' and app.has_gm_role(app.me(), new.restaurant_id)))) x;
    end if;
  end if;
  if app.me() is not null then
    if coalesce(v_inc, '') <> '' and v_inc is distinct from n.note_incidents then
      perform app.issue_from_close(new.restaurant_id, new.business_date, 'incident', v_inc);
    end if;
    if coalesce(new.note_maintenance, '') <> '' and (tg_op = 'INSERT' or new.note_maintenance is distinct from old.note_maintenance) then
      perform app.issue_from_close(new.restaurant_id, new.business_date, 'maintenance', new.note_maintenance);
    end if;
  end if;
  if new.note_staff is not null or new.note_incidents is not null or new.notes is not null then
    insert into public.close_notes (restaurant_id, business_date, note_staff, note_incidents, notes)
    values (new.restaurant_id, new.business_date, v_staff, v_inc, v_other)
    on conflict (restaurant_id, business_date) do update set note_staff = excluded.note_staff, note_incidents = excluded.note_incidents, notes = excluded.notes;
    new.note_staff := null; new.note_incidents := null; new.notes := null;
  end if;
  return new;
end $$;
revoke all on function app.move_close_notes() from public, anon, authenticated;
create or replace function app.drop_close_notes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare who text;
begin
  select full_name into who from public.people where id = app.me();
  insert into public.close_note_history (restaurant_id, business_date, field, old_text, reason, changed_by, changed_by_name)
  select old.restaurant_id, old.business_date, x.field, x.o, 'day removed', app.me(), who
    from public.close_notes n cross join lateral (values ('note_incidents', n.note_incidents), ('note_staff', n.note_staff), ('notes', n.notes)) x(field, o)
   where n.restaurant_id = old.restaurant_id and n.business_date = old.business_date and x.o is not null
     and exists (select 1 from public.restaurants r where r.id = old.restaurant_id);
  delete from public.close_notes where restaurant_id = old.restaurant_id and business_date = old.business_date;
  return old;
end $$;
revoke all on function app.drop_close_notes() from public, anon, authenticated;

-- details added after the close: injury and category, on the report the close made
create or replace function public.close_incident_details(p_rid uuid, p_day date, p_injury boolean, p_category text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues;
begin
  if not coalesce(app.may_close_notes(p_rid), false) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if p_category not in ('food_safety', 'accident', 'security', 'equipment', 'other') then raise exception 'Pick incident or repair'; end if;
  select * into i from public.ops_issues where client_key = app.close_issue_key(p_rid, p_day, 'incident') for update;
  if i.id is null or i.status <> 'open' then raise exception 'This report is already closed or not there' using errcode = 'P0002'; end if;
  update public.ops_issues set injury = injury or coalesce(p_injury, false), category = p_category where id = i.id;
  if coalesce(p_injury, false) and not i.injury then
    delete from public.notifications where ref = i.id::text and kind = 'incident' and read_at is null and push_state = 'waiting';
    perform app.issue_tell(i.id);
  end if;
end $$;
revoke all on function public.close_incident_details(uuid, date, boolean, text) from public, anon;
grant execute on function public.close_incident_details(uuid, date, boolean, text) to authenticated;

-- who reads what was written about an incident: the reporter, the GM and managers, group HR. Owners see that it happened.
create or replace function app.reads_incident(rid uuid, by_ uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(by_ = app.me() or app.gm_or_manager(rid) or app.is_hr_role()
     or ((app.manages(rid) or app.can(rid, 'control_centre', 1)) and not app.is_owner() and not app.is_ceo()), false)
$$;
revoke all on function app.reads_incident(uuid, uuid) from public, anon;
grant execute on function app.reads_incident(uuid, uuid) to authenticated;
select pg_temp.patch('app.sees_issue(uuid,text,boolean,uuid,text)'::regprocedure,
  $a$else app.manages(rid) or app.can(rid, 'control_centre', 1) or$a$,
  $b$else (case when k = 'incident' then app.reads_incident(rid, by_) else app.manages(rid) or app.can(rid, 'control_centre', 1) end) or$b$);
create or replace function app.sees_incident_flag(rid uuid, k text, hurt boolean) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(k = 'incident' and not hurt and app.strong_session() and (app.is_owner() or app.is_ceo()), false)
$$;
revoke all on function app.sees_incident_flag(uuid, text, boolean) from public, anon;
grant execute on function app.sees_incident_flag(uuid, text, boolean) to authenticated;
select pg_temp.patch('public.issues_list()'::regprocedure,
  $a$app.sees_food_issue(i.restaurant_id, i.status, i.injury, i.category))))$a$,
  $b$app.sees_food_issue(i.restaurant_id, i.status, i.injury, i.category) or app.sees_incident_flag(i.restaurant_id, i.kind, i.injury))))$b$);
select pg_temp.patch(p.oid::regprocedure, $a$app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind)$a$,
  $b$(app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind) or app.sees_incident_flag(i.restaurant_id, i.kind, i.injury))$b$)
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('issues_closed', 'issues_register');
create or replace function app.issue_json(i public.ops_issues) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind,
    'title', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title else 'Incident: ' || app.cat_word(i.category, false) end,
    'title_sr', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title_sr else 'Incident: ' || app.cat_word(i.category, true) end,
    'detail', case when f.full_ then i.detail end, 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'category', i.category, 'urgent', i.urgent, 'photo', case when f.full_ then i.photo end,
    'by', case when f.full_ or i.kind <> 'incident' then (select full_name from public.people where id = i.created_by) end, 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ then i.closed_note end)
  from (select case when i.kind = 'incident' then app.reads_incident(i.restaurant_id, i.created_by)
                    else coalesce(i.created_by = app.me() or app.manages(i.restaurant_id) or app.can(i.restaurant_id, 'control_centre', 1)
                        or app.is_hr_role() or app.gm_or_manager(i.restaurant_id), false) end as full_) f
$$;
-- open incidents for the owners' Today: where, what kind, how urgent. No words anyone typed.
create or replace function public.owner_incidents() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.strong_session() and (app.is_owner() or app.is_ceo()) then
    (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', r.name, 'category', i.category,
              'urgent', i.urgent, 'injury', i.injury, 'created_at', i.created_at) order by i.created_at desc), '[]'::jsonb)
       from public.ops_issues i join public.restaurants r on r.id = i.restaurant_id where i.kind = 'incident' and i.status = 'open')
  else '[]'::jsonb end
$$;
revoke all on function public.owner_incidents() from public, anon;
grant execute on function public.owner_incidents() to authenticated;
-- the change log of incident reports holds their text: group HR only
select pg_temp.patch('app.audit_is_health(text,text,jsonb,jsonb)'::regprocedure,
  $a$when 'ops_issues' then coalesce($a$,
  $b$when 'ops_issues' then coalesce(n ->> 'kind', o ->> 'kind', (select i.kind from public.ops_issues i where i.id = app.try_uuid(rid))) = 'incident' or coalesce($b$);
-- and their photos
select pg_temp.patch('app.may_see_file(text,text)'::regprocedure,
  $a$return x = app.me() or app.manages(r) or app.is_group_hr(); end if;$a$,
  $b$return x = app.me() or ((app.manages(r) or app.is_group_hr())
      and (not exists (select 1 from public.ops_issues o where o.photo = p and o.kind = 'incident') or app.reads_incident(r, x))); end if;$b$);
select pg_temp.patch('public.log_photo_open(text,text)'::regprocedure,
  $a$if not coalesce(app.may_see_file(p_bucket, p_path), false) then$a$,
  $b$if not coalesce(app.may_see_file(p_bucket, p_path), false) or not app.storage_has(p_bucket, p_path) then$b$);

-- a reading corrected back into range is said on the open report (reliability)
select pg_temp.patch('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure,
  $a$      perform app.checklist_alert(e.id, f, clean ->> k, clean ->> (k || '_note'));
    end if;$a$,
  $b$      perform app.checklist_alert(e.id, f, clean ->> k, clean ->> (k || '_note'));
    elsif f ->> 'type' = 'number' and clean ? k then
      update public.ops_issues set title = left(format('%s, now %s', split_part(title, ', now ', 1), clean ->> k), 120),
             title_sr = left(format('%s, sada %s', split_part(title_sr, ', sada ', 1), replace(clean ->> k, '.', ',')), 120)
       where client_key = md5(e.id::text || k)::uuid and status = 'open';
    end if;$b$);

-- doctor's note: only through the functions, and only group HR marks it in --------------------------------------------------
revoke update on public.requests from authenticated;
grant update (id, restaurant_id, person_id, kind, start_date, end_date, swap_person_id, swap_agreed_at, note, status, decided_by, decided_at, decline_reason,
              created_at, reason, at_work, checked_days, child_birth_date) on public.requests to authenticated;
revoke insert (doctor_note_file) on public.requests from authenticated;
select pg_temp.patch('app.split_health_note()'::regprocedure,
  $a$if new.kind = 'sick' and new.doctor_note and new.doctor_note_file is null and auth.uid() is not null and not app.is_hr_role()$a$,
  $b$if new.kind = 'sick' and new.doctor_note and auth.uid() is not null and not app.is_hr_role()$b$);
select pg_temp.patch('public.set_sick_details(uuid,boolean,boolean,text)'::regprocedure,
  $a$  if length(why) < 10 then$a$,
  $b$  if coalesce(p_note, false) and not coalesce(q.doctor_note, false) and not app.is_hr_role() then
    raise exception 'Group HR accepts a doctor''s note' using errcode = '42501';
  end if;
  if length(why) < 10 then$b$);

-- retention, as the privacy notice says: report text, photos and close notes 5 years ----------------------------------------
create or replace function app.trim_issue_photos() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0; ids text[]; cut date := ((now() at time zone 'Europe/Belgrade') - interval '5 years')::date;
begin
  perform app.queue_delete('issue-photos', i.photo) from public.ops_issues i where i.photo is not null and i.created_at < cut;
  select array_agg(i.id::text) into ids from public.ops_issues i
   where i.created_at < cut and (i.photo is not null or i.detail is not null or i.closed_note is not null or i.created_by is not null
          or i.closed_by is not null or i.title <> 'Report text removed after 5 years');
  if ids is not null then
    update public.ops_issues set title = 'Report text removed after 5 years', title_sr = 'Tekst prijave uklonjen posle 5 godina',
           detail = null, closed_note = null, photo = null, created_by = null, closed_by = null, client_key = null, status = 'done',
           closed_at = coalesce(closed_at, now())
     where id::text = any (ids);
    get diagnostics n = row_count;
    update public.audit_log set old_row = null, new_row = null where table_name = 'ops_issues' and row_id = any (ids);
  end if;
  delete from public.close_notes where business_date < cut;
  delete from public.close_note_history where business_date < cut;
  alter table public.daily_closes disable trigger user;
  update public.daily_closes set note_service = null, note_kitchen = null, note_maintenance = null
   where business_date < cut and coalesce(note_service, note_kitchen, note_maintenance) is not null;
  alter table public.daily_closes enable trigger user;
  update public.audit_log set old_row = old_row - 'note_service' - 'note_kitchen' - 'note_maintenance', new_row = new_row - 'note_service' - 'note_kitchen' - 'note_maintenance'
   where table_name = 'daily_closes' and coalesce(new_row ->> 'business_date', old_row ->> 'business_date', at::date::text) < cut::text;
  delete from public.photo_opens where opened_at < now() - interval '5 years';
  return n;
end $$;
revoke all on function app.trim_issue_photos() from public, anon, authenticated;

-- the notice says more: owners are told of incidents, note history, retention of notes
create or replace function app.privacy_wording_now() returns integer language sql immutable as $$ select 5 $$;

-- restaurants --------------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.restaurant_setup()'::regprocedure,
  $a$and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)))::int as no_pin$a$,
  $b$and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role::text <> 'staff' and app.role_live(ra)))::int as no_pin,
             count(*) filter (where p.date_of_birth is null and not coalesce(p.agency, false))::int as no_dob$b$);
select pg_temp.patch('public.restaurant_setup()'::regprocedure, $a$'no_pin', t.no_pin,$a$, $b$'no_pin', t.no_pin, 'no_dob', t.no_dob,$b$);
-- nothing is expected of a building still being fitted out
select pg_temp.patch('public.audit_attention()'::regprocedure,
  $a$where ok.y and r.active and not app.is_head_office(r.id)$a$,
  $b$where ok.y and r.active and not app.is_head_office(r.id) and coalesce(r.opening_date, '-infinity') <= (now() at time zone 'Europe/Belgrade')::date$b$);
select pg_temp.patch('public.audit_attention()'::regprocedure,
  $a$select 'stale', rs.id, 0 from rs where not exists$a$,
  $b$select 'stale', rs.id, 0 from rs where coalesce((select o.opening_date from public.restaurants o where o.id = rs.id), '-infinity') <= (now() at time zone 'Europe/Belgrade')::date - 60 and not exists$b$);
select pg_temp.patch('public.today_checklists()'::regprocedure,
  $a$and r.active and not app.is_head_office(r.id)$a$,
  $b$and r.active and not app.is_head_office(r.id) and coalesce(r.opening_date, app.business_day()) <= app.business_day()$b$);
select pg_temp.patch('public.checklist_days(uuid,integer)'::regprocedure,
  $a$and t.active and d::date >= t.since$a$,
  $b$and t.active and d::date >= t.since and d::date >= coalesce((select o.opening_date from public.restaurants o where o.id = p_rid), d::date)$b$);
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$from generate_series(greatest(m0, $a$,
  $b$from generate_series(greatest(m0, (select o.opening_date from public.restaurants o where o.id = p_rid), $b$);
-- soft opening and training days with a close (or hours) count; the app labels them
select pg_temp.patch('public.report(date,date,uuid)'::regprocedure,
  $a$where lab.work_date >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), lab.work_date)$a$,
  $b$where lab.work_date >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), lab.work_date)
     or c.id is not null or lab.hours > 0$b$);
-- a closed restaurant keeps its history and last payroll for the owners and group HR
select pg_temp.patch('public.report(date,date,uuid)'::regprocedure,
  $a$from public.restaurants where active and kind <> 'head_office'$a$,
  $b$from public.restaurants where (active or (closed_on is not null and app.is_group_hr())) and kind <> 'head_office'$b$);
select pg_temp.patch('public.my_access_all()'::regprocedure,
  $a$where r.active and app.is_member(r.id)$a$, $b$where (r.active or (r.closed_on is not null and app.is_group_hr())) and app.is_member(r.id)$b$);
select pg_temp.patch('public.whoami()'::regprocedure,
  $a$'location', r.location, 'theme', r.theme)$a$, $b$'location', r.location, 'theme', r.theme,
                                          'closed', coalesce(r.closed_on < (now() at time zone 'Europe/Belgrade')::date, false))$b$);
select pg_temp.patch('public.whoami()'::regprocedure,
  $a$from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))$a$,
  $b$from public.restaurants r where (r.active or (r.closed_on is not null and app.is_group_hr())) and app.is_member(r.id)), '[]'::jsonb))$b$);
select pg_temp.patch('public.headcount_report'::regproc::regprocedure,
  $a$where x.active and x.kind <> 'head_office'$a$, $b$where (x.active or (x.closed_on is not null and app.is_group_hr())) and x.kind <> 'head_office'$b$);
select pg_temp.patch('public.labour_by_department'::regproc::regprocedure,
  $a$from public.restaurants where active and app.can(id, 'labour', 1)$a$,
  $b$from public.restaurants where (active or (closed_on is not null and app.is_group_hr())) and app.can(id, 'labour', 1)$b$);

select pg_temp.patch('public.save_form(uuid,jsonb,boolean,integer)'::regprocedure, $a$'Kritičan pad na kontroli'$a$, $b$'Kontrola nije prošla: kritičan propust'$b$);

-- an app older than 88 cannot say why a note changes, and confirms the old privacy wording
create or replace function public.app_min_version() returns integer language sql stable as $$ select 88 $$;

commit;
