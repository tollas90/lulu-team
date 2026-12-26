-- 26 Dec 2026, review round 129: no high, 6 medium findings.

-- ------------------------------------------------------------------ the talks
-- The one-year review can also be finished when the person did not want to talk.
update public.form_templates set fields = replace(fields::text, '"options": ["Yes"]', '"options": ["Yes", "They did not want to talk"]')::jsonb, version = version + 1, updated_at = now()
 where key = 'year_review' and fields::text like '%"options": ["Yes"]%';
update public.form_entries e set fields = t.fields, template_version = t.version from public.form_templates t where t.id = e.template_id and t.key = 'year_review' and e.status = 'open' and e.fields is distinct from t.fields;

-- every head chef of this kitchen is on a leave of a week or more
create or replace function app.head_chef_off(rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(bool_and(exists (select 1 from public.requests r where r.person_id = c.id and r.status = 'approved' and r.kind not in ('swap', 'day_off') and r.end_date - r.start_date >= 6
      and (now() at time zone 'Europe/Belgrade')::date between r.start_date and r.end_date)), false)
    from public.people c where c.restaurant_id = rid and c.head_chef and app.is_chef_at(c.id, rid, true) $$;
-- the talk with a sous chef belongs to the head chef; while the head chef is away for a week or more, to group HR or an owner
create or replace function app.hq_talks(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select app.is_manager_at(pid, rid) or app.is_chef_at(pid, rid, true) or (app.is_chef_at(pid, rid) and app.head_chef_off(rid)) $$;
-- a new date is a new message; while the head chef is away the sous chefs hear about it too
create or replace function app.tell_chef(p_entry uuid, late boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e public.form_entries; n text; d text; k text; off boolean;
begin
  select * into e from public.form_entries where id = p_entry;
  if e.by_hq or not app.chef_talks(e.person_id, e.restaurant_id) then return; end if;
  select full_name into n from public.people where id = e.person_id;
  off := app.head_chef_off(e.restaurant_id);
  d := to_char(e.due_on, 'DD.MM.'); k := e.id::text || ':' || e.due_on || case when late then ':late' else '' end;
  perform app.notify(c.id, 'talk_due', k, case when late then 'A talk is late' else 'A talk with your team is coming' end, format('Talk with %s, due %s', n, d),
      case when late then 'Razgovor kasni' else 'Uskoro razgovor sa tvojim timom' end, format('Razgovor: %s, rok %s', n, d), '#/form?id=' || e.id)
    from public.people c where c.restaurant_id = e.restaurant_id and (c.head_chef or (off and c.sous_chef)) and c.id <> e.person_id and app.is_chef_at(c.id, e.restaurant_id, not off)
     and not exists (select 1 from public.notifications o where o.person_id = c.id and o.kind = 'talk_due' and o.ref = k);
end $$;

-- ------------------------------------------------------------------ "Download my data" asks for the PIN, like a payslip
create or replace function app.data_gate() returns boolean language plpgsql stable set search_path to 'public', 'pg_temp' as $$
begin
  if coalesce(current_setting('app.pin_ok', true), '') = 'on' or app.strong_session() then return true; end if;
  raise exception 'Open the newest version of the app, then download again' using errcode = '42501';
end $$;
create or replace function public.my_data() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when app.me() is not null and app.data_gate() then app.my_data_of(app.me()) end $$;
create or replace function public.my_data_more() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when app.me() is not null and app.data_gate() then app.my_data_more_of(app.me()) || app.person_data_more(app.me())
              || jsonb_build_object('earlier_records', app.earlier_records(app.me())) end $$;
-- null: wrong PIN (counted, like everywhere)
create or replace function public.my_data_file(pin text default null) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if app.me() is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  perform app.need_own_pin();
  if not app.check_my_pin(pin) then return null; end if;
  perform set_config('app.pin_ok', 'on', true);
  return coalesce(public.my_data(), '{}') || coalesce(public.my_data_more(), '{}');
end $$;

-- ------------------------------------------------------------------ new people
-- Accepted, but never came: group HR takes the person off the list. Nothing worked, nothing paid.
create or replace function app.never_came(p public.people) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(p.start_date > app.business_day() - 31, false) and p.user_id is null and p.previous_id is null and app.docs_hr()
     and not exists (select 1 from public.hours where person_id = p.id) and not exists (select 1 from public.clock_entries where person_id = p.id)
     and not exists (select 1 from public.extra_hours where person_id = p.id) and not exists (select 1 from public.hr_documents where person_id = p.id and kind = 'payslip')
     and not exists (select 1 from public.daily_closes where closed_by = p.id or witness_id = p.id) $$;
create or replace function app.tell_never_came(p public.people) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  perform app.queue_delete('hr-docs', d.file_path) from public.hr_documents d where d.person_id = p.id;
  update public.welcome_packs set status = 'closed', closed_at = now() where person_id = p.id returning * into w;
  update app.welcome_keys set expires_at = now() where pack_id = w.id;
  perform app.notify(x.id, 'welcome_new', p.id::text || ':off', 'A new person will not start', p.full_name || ' is not coming. Check the rota.', 'Nova osoba ne počinje', p.full_name || ' ipak ne dolazi. Proveri raspored.', '#/staff')
    from (select distinct ra.person_id as id from public.role_assignments ra where ra.role::text = 'gm' and ra.restaurant_id = p.restaurant_id and app.role_live(ra)
          union select c.id from public.people c where c.restaurant_id = p.restaurant_id and c.head_chef and app.kitchen_dep(p.department_id) union select w.buddy_id where w.buddy_id is not null) x;
  perform set_config('app.quiet', 'on', true);
end $$;

do $$
declare x record; d text;
begin
  for x in select * from (values
    ('app.guard_people_delete()', '  if exists (select 1 from public.hours where person_id = old.id)', '  if app.never_came(old) then perform app.tell_never_came(old); return old; end if;' || E'\n  if exists (select 1 from public.hours where person_id = old.id)'),
    -- the details and the bank account also leave the change log, 30 days after "will not start"
    ('app.welcome_daily()', '    perform app.queue_delete(''hr-docs'', v ->> ''path'')', '    if w.status = ''closed'' and not exists (select 1 from public.people where id = w.person_id) then update public.audit_log a set old_row = null, new_row = null where a.table_name = ''person_private'' and a.row_id like w.person_id::text || ''%''; end if;' || E'\n    perform app.queue_delete(''hr-docs'', v ->> ''path'')'),
    ('public.save_welcome(jsonb)', 'case when n <> full_name and answers ? ''full_name'' then', 'case when answers ? ''full_name'' then'),
    ('app.make_hr_forms()', E'  return n;\nend', E'  perform app.tidy_talks();   -- also for the ones made just now\n  return n;\nend'),
    ('app.make_hr_forms()', 'where r.active and r.kind = ''restaurant'' and extract', 'where r.active and r.kind = ''restaurant'' and coalesce(r.opening_date, t) <= t and extract'),
    ('app.tidy_talks()', 'set by_hq = not e.by_hq' || E'\n', 'set by_hq = not e.by_hq, told_at = null' || E'\n'),
    ('app.tell_buddy(public.welcome_packs)', 'starts on %s. Show', 'starts on %s Show'),
    ('app.tell_buddy(public.welcome_packs)', 'počinje %s. Budi', 'počinje %s Budi'),
    ('app.first_day_moved()', '%s starts on %s.', '%s starts on %s'),
    ('public.welcome_accept(uuid, jsonb)', 'starts on %s.', 'starts on %s'),
    ('public.welcome_accept(uuid, jsonb)', 'počinje %s.', 'počinje %s')) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.a in d) > 0 and (position(x.b in d) = 0 or position(x.b in x.a) > 0) then execute replace(d, x.a, x.b);
    elsif position(x.b in d) = 0 then raise exception 'text not found in %: %', x.fn, x.a; end if;
  end loop;
end $$;

revoke all on function app.head_chef_off(uuid), app.data_gate(), app.never_came(public.people), app.tell_never_came(public.people) from public, anon, authenticated;
revoke all on function public.my_data_file(text) from public, anon;
grant execute on function public.my_data_file(text) to authenticated, service_role;
notify pgrst, 'reload schema';
