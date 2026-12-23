-- Board round 56 (24 Dec), five boards of ten.
-- 1 A person sees their own published shifts in every restaurant, so a shift at the other restaurant shows before the day itself.
-- 2 A new start keeps "no nights or overtime until", the parent details and the person's own leave days.
-- 3 An accident is always an incident, never a repair.
-- 4 Someone who has left gets no more staff notices, only those about their own payslips and absences.
-- No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000298'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000298 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.week_out(rid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.rota_weeks w where w.restaurant_id = rid
                   and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft')
$$;
revoke all on function app.week_out(uuid, date) from public, anon;
grant execute on function app.week_out(uuid, date) to authenticated, service_role;
alter policy members_read on public.shifts
  using (restaurant_id = any ((select app.can_ids('rota_view'::text, 2))::uuid[]) or (person_id = app.me() and app.week_out(restaurant_id, work_date)));

-- the names of the places where I have a shift coming, also before the loan starts
create or replace function public.my_shift_places() returns table (id uuid, name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select r.id, r.name from public.restaurants r
   where r.id in (select s.restaurant_id from public.shifts s where s.person_id = app.me()
                     and s.work_date between (now() at time zone 'Europe/Belgrade')::date - 7 and (now() at time zone 'Europe/Belgrade')::date + 60
                     and app.week_out(s.restaurant_id, s.work_date))
$$;
revoke all on function public.my_shift_places() from public, anon;
grant execute on function public.my_shift_places() to authenticated, service_role;

CREATE OR REPLACE FUNCTION app.notify_shift()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pid uuid; txt_en text; txt_sr text; d date; away boolean;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not exists (select 1 from public.rota_weeks w
                    where w.restaurant_id = case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end
                      and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft') then
      continue;
    end if;
    select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI')
             || case when x.restaurant_id is distinct from p.restaurant_id then ' (' || r.name || ')' else '' end, ', ' order by x.start_at),
           bool_or(x.restaurant_id is distinct from p.restaurant_id) into txt_en, away
      from public.shifts x join public.people p on p.id = x.person_id join public.restaurants r on r.id = x.restaurant_id where x.person_id = pid and x.kind = 'work' and x.work_date = d;
    txt_sr := txt_en;
    perform app.notify(pid, 'shift', d::text,
      'Shift changed: ' || app.day_en(d),
      case when txt_en is null then format('You no longer have a shift on %s.', app.day_en(d))
           else format('Your shift on %s is now %s.', app.day_en(d), txt_en) end,
      'Promena smene: ' || app.day_sr(d),
      case when txt_sr is null then format('Više nemaš smenu %s.', app.day_sr(d))
           else format('Tvoja smena %s je sada %s.', app.day_sr(d), txt_sr) end,
      case when away then '#/' else '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text end);
  end loop;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION public.rehire_person(old_id uuid, new_rid uuid, new_start date, new_employer uuid DEFAULT NULL::uuid, new_agency boolean DEFAULT false, new_dep uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o record; nid uuid; svc date; emp uuid;
begin
  if not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Only group HR makes a new start' using errcode = '42501';
  end if;
  select * into o from public.people where id = old_id for update;
  if o is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if o.end_date is null or o.end_date >= new_start then
    raise exception 'Put their last day first. The new start must be after it' using errcode = '23514';
  end if;
  if exists (select 1 from public.people where previous_id = old_id) then
    raise exception 'This record already has a new start' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  emp := coalesce(new_employer, o.employer_id, (select company_id from public.restaurants where id = new_rid));
  -- years with the group's companies carry on (ZOR čl. 108: related employers count); agency time does not
  svc := case when o.agency or coalesce(new_agency, false) then null
              else new_start - (o.end_date - coalesce(o.service_from, o.start_date, o.end_date) + 1) end;
  perform set_config('app.linking', 'on', true);
  update public.people set email = null, user_id = null where id = old_id;
  insert into public.people (restaurant_id, department_id, full_name, email, phone, employment_type, start_date, contract_type,
                             date_of_birth, job_title, photo_path, work_days, employer_id, week_hours, agency, user_id,
                             service_from, previous_id, privacy_seen_at, payslip_consent_at, docs_locked,
                             no_nights_until, gender, child_born, single_parent, annual_leave_days)
  values (new_rid, new_dep, o.full_name, o.email, o.phone, o.employment_type, new_start, o.contract_type,
          o.date_of_birth, o.job_title, o.photo_path, o.work_days, emp, o.week_hours, coalesce(new_agency, false), o.user_id,
          case when svc < new_start then svc end, old_id,
          case when emp is not distinct from o.employer_id then o.privacy_seen_at end,
          case when emp is not distinct from o.employer_id then o.payslip_consent_at end, o.docs_locked,
          -- round 56: protection of a pregnant person or a parent does not stop at a new start; the signed night consent is asked again
          case when o.no_nights_until >= new_start then o.no_nights_until end, o.gender, o.child_born, coalesce(o.single_parent, false),
          case when not coalesce(new_agency, false) then o.annual_leave_days end)
  returning id into nid;
  -- the home record starts on the new start, not before
  update public.person_homes set valid_from = new_start where person_id = nid and valid_from < new_start;
  -- same person, same PIN
  insert into public.staff_pins (person_id, pin_hash, failed, locked_until, set_at, set_by, lock_count, must_change, is_reset)
  select nid, sp.pin_hash, 0, null, sp.set_at, case when sp.set_by = old_id then nid else sp.set_by end, 0, sp.must_change, sp.is_reset
    from public.staff_pins sp where sp.person_id = old_id
  on conflict do nothing;
  update public.people set docs_ok_at = o.docs_ok_at where id = nid;
  update app.doc_codes set person_id = nid where person_id = old_id;
  insert into public.person_checks (person_id, item, done_on, expires_on, note, set_by)
  select nid, c.item, c.done_on, c.expires_on, c.note, c.set_by from public.person_checks c
   where c.person_id = old_id and (c.item in ('health_check', 'hygiene_minimum', 'work_permit', 'medical_fitness')
                                   or (c.item = 'safety_training' and emp is not distinct from o.employer_id))
  on conflict do nothing;
  delete from public.staff_pins where person_id = old_id;
  -- their documents and payslips stay theirs
  update public.hr_documents set person_id = nid where person_id = old_id;
  -- the old record's roles end on the last day; the new one starts as staff
  update public.role_assignments set valid_until = greatest(o.end_date, coalesce(valid_from, o.end_date)) where person_id = old_id and (valid_until is null or valid_until > o.end_date);
  insert into public.role_assignments (person_id, role, restaurant_id) values (nid, 'staff', new_rid) on conflict do nothing;
  perform set_config('app.linking', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', nid::text, 'NEW START', jsonb_build_object('previous', old_id, 'start', new_start, 'service_from', svc));
  return nid;
end $function$;

CREATE OR REPLACE FUNCTION public.report_issue(p_rid uuid, p_kind text, p_title text, p_detail text DEFAULT NULL::text, p_injury boolean DEFAULT false, p_category text DEFAULT NULL::text, p_urgent boolean DEFAULT NULL::boolean, p_photo text DEFAULT NULL::text, p_key uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare iid uuid; hurt boolean := coalesce(p_injury, false) and p_kind = 'incident'; ttl text := left(btrim(coalesce(p_title, '')), 120); rn text;
        urg boolean := coalesce(p_urgent, p_kind = 'incident') or (coalesce(p_injury, false) and p_kind = 'incident');
        cat text := coalesce(p_category, case when p_kind = 'maintenance' then 'equipment' when coalesce(p_injury, false) then 'accident' else 'other' end);
begin
  if app.me() is null or p_rid is null or app.is_head_office(p_rid) or not (app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid)) then
    raise exception 'You do not work at this restaurant' using errcode = '42501';
  end if;
  if p_kind not in ('incident', 'maintenance') then raise exception 'Pick incident or repair'; end if;
  -- round 56: an accident is never a repair, whatever was ticked above it
  if p_kind = 'maintenance' and p_category = 'accident' then p_kind := 'incident'; hurt := true; urg := true; end if;
  if length(ttl) < 2 then raise exception 'Say what happened' using errcode = '23514'; end if;
  perform pg_advisory_xact_lock(hashtext('issue:' || app.me()::text));
  if p_key is not null then
    select id into iid from public.ops_issues where created_by = app.me() and client_key = p_key;
    if iid is not null then return iid; end if;
  end if;
  if (select count(*) from public.ops_issues where created_by = app.me() and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'That is a lot of reports in one hour. Tell your manager directly' using errcode = '23514';
  end if;
  if p_photo is not null and (p_photo not like p_rid::text || '/' || app.me()::text || '/%' or not app.storage_has('issue-photos', p_photo)) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, created_by, category, urgent, photo, client_key)
  values (p_rid, p_kind, ttl, nullif(left(btrim(coalesce(p_detail, '')), 2000), ''), hurt, app.me(), cat, urg, p_photo, p_key) returning id into iid;
  perform app.issue_tell(iid);
  return iid;
end $function$;

create or replace function app.skip_left() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.url not in ('#/me', '#/leave')
     and exists (select 1 from public.people p where p.id = new.person_id and p.end_date < (now() at time zone 'Europe/Belgrade')::date) then
    return null;
  end if;
  return new;
end $$;
revoke all on function app.skip_left() from public, anon, authenticated;
drop trigger if exists aa_skip_left on public.notifications;
create trigger aa_skip_left before insert on public.notifications for each row execute function app.skip_left();

commit;
