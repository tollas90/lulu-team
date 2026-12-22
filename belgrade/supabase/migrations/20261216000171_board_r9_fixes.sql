-- Fresh board round 9 fixes.
-- M  Sending a closed day again (ON CONFLICT) writes nothing by itself: every change to its notes goes through the one rule.
-- M  Incidents noted at close: details are due until given; words about someone hurt make it an injury report.
-- M  Leave left for 500 people is one set-based query.
-- M  Payroll file: one row for a transferred person's pay items, sickness reason and dates.
-- M  Food safety: "No" answers raise the alert, limit changes are logged and told, closing needs a reading and a second person.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000171'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000171 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.checklist_changes') is not null then
    raise exception 'Migration 20261216000171 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- closed-day notes: the insert half of an upsert has no side effects ------------------------------------------------------
-- Postgres runs BEFORE INSERT triggers even when ON CONFLICT then inserts nothing. When the day is already closed the
-- trigger leaves the row alone: a plain insert fails on the unique key, DO NOTHING changes nothing, and DO UPDATE goes
-- on to the update trigger, which asks for the reason, keeps the old text and tells the GM. The lock makes two first
-- closes sent at once take turns.
select pg_temp.patch('app.move_close_notes()'::regprocedure,
  $a$begin
  new.note_reason := null;$a$,
  $b$begin
  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtextextended('close:' || new.restaurant_id::text || new.business_date::text, 0));
    if exists (select 1 from public.daily_closes d where d.restaurant_id = new.restaurant_id and d.business_date = new.business_date) then return new; end if;
  end if;
  new.note_reason := null;$b$);
revoke insert, update, delete, truncate on public.close_notes from public, anon, authenticated;
-- the same for a sickness note added to a request that is already there
select pg_temp.patch('app.split_health_note()'::regprocedure,
  $a$begin
  if new.kind in ('sick', 'maternity') then$a$,
  $b$begin
  if tg_op = 'INSERT' and exists (select 1 from public.requests r where r.id = new.id) then return new; end if;
  if new.kind in ('sick', 'maternity') then$b$);

-- incidents noted at close ------------------------------------------------------------------------------------------------
alter table public.ops_issues add column if not exists details_due boolean not null default false;
alter table public.ops_issues add column if not exists check_item jsonb;
alter table public.ops_issues add column if not exists done_by uuid references public.people(id) on delete set null;
alter table public.ops_issues add column if not exists done_at timestamptz;
alter table public.ops_issues add column if not exists done_note text check (length(done_note) <= 500);
alter table public.ops_issues add column if not exists closed_reading numeric;
alter table public.ops_issues add column if not exists verified_by uuid references public.people(id) on delete set null;

-- words about a person being hurt, English and Serbian; "nobody was hurt" does not count
create or replace function app.says_hurt(txt text) returns boolean language sql immutable as $$
  select regexp_replace(lower(coalesce(txt, '')),
           '(no ?one|nobody) (was |got |is )?(hurt|injured)|no (injury|injuries)|niko (nije |se nije )?(povređen|povredjen|povrijeđen|povredio|povredila)[a-z]*|(nema|bez) povre[a-zđ]*', '', 'g')
         ~ '\m(hurt|injur[a-z]*|ambulance|bleeding|fainted|(broke|broken) (an? |his |her |my )?(arm|leg|finger|wrist|ankle)|(cut|burnt?|burned) (his|her|my)|(cut|burnt?|burned) [a-z]* ?(hand|finger|arm)|(fell|slipped) (down|on|off|over)|povred[a-z]*|povređ[a-zđ]*|povredj[a-z]*|posek[a-z]*|posjek[a-z]*|isekao|isekla|opekao|opekla|opekot[a-z]*|krvari[a-z]*|hitn[au] pomoć|onesvest[a-z]*|slomio|slomila|uganu[a-z]*|(pao|pala) (sa|na|je)|okliznu[a-z]*)'
$$;
revoke all on function app.says_hurt(text) from public, anon;
grant execute on function app.says_hurt(text) to authenticated;

-- the latest report a close made for this day and kind (a later note after closing makes a new one)
create or replace function app.close_issue_latest(rid uuid, d date, kind text) returns uuid
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare key uuid := app.close_issue_key(rid, d, kind); nxt uuid;
begin
  for n in 1..50 loop
    nxt := md5(key::text || 'next')::uuid;
    exit when not exists (select 1 from public.ops_issues where client_key = nxt);
    key := nxt;
  end loop;
  return key;
end $$;
revoke all on function app.close_issue_latest(uuid, date, text) from public, anon, authenticated;

create or replace function app.issue_from_close(rid uuid, d date, p_kind text, txt text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare key uuid := app.close_issue_latest(rid, d, p_kind); iid uuid; day_ text := to_char(d, 'DD.MM.YYYY'); i public.ops_issues;
  hurt boolean := p_kind = 'incident' and app.says_hurt(txt);
begin
  select * into i from public.ops_issues where client_key = key;
  if i.id is not null and i.status = 'open' then
    if length(btrim(split_part(txt, E'\n', 1))) < 2 then return; end if;
    update public.ops_issues set
        title = case when p_kind = 'maintenance' then left(split_part(txt, E'\n', 1), 120) else title end,
        detail = left(txt, 2000), injury = injury or hurt, category = case when hurt and not injury then 'accident' else category end
     where id = i.id;
    if hurt and not i.injury then
      delete from public.notifications where ref = i.id::text and kind = 'incident' and read_at is null and push_state = 'waiting';
      perform app.issue_tell(i.id);
    end if;
    return;
  end if;
  if i.id is not null then
    if i.detail is not distinct from left(txt, 2000) or length(btrim(split_part(txt, E'\n', 1))) < 2 then return; end if;
    key := md5(key::text || 'next')::uuid;
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key, injury, details_due)
  values (rid, p_kind,
          case when p_kind = 'incident' then 'Incident noted at close, ' || day_
               when length(btrim(split_part(txt, E'\n', 1))) >= 2 then left(btrim(split_part(txt, E'\n', 1)), 120) else 'Repair noted at close, ' || day_ end,
          case when p_kind = 'incident' then 'Incident upisan na zatvaranju, ' || day_ end,
          left(txt, 2000), app.me(), case when p_kind <> 'incident' then 'equipment' when hurt then 'accident' else 'other' end, p_kind = 'incident', key,
          hurt, p_kind = 'incident')
  on conflict do nothing returning id into iid;
  if iid is not null then perform app.issue_tell(iid); end if;
end $$;

-- was someone hurt, and what kind: asked until a manager says
create or replace function public.incident_details(p_id uuid, p_injury boolean, p_category text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues;
begin
  select * into i from public.ops_issues where id = p_id for update;
  if i.id is null or not coalesce(app.may_close_notes(i.restaurant_id), false) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if p_category not in ('food_safety', 'accident', 'security', 'equipment', 'other') then raise exception 'Pick incident or repair'; end if;
  if i.kind <> 'incident' or i.status <> 'open' then raise exception 'This report is already closed or not there' using errcode = 'P0002'; end if;
  update public.ops_issues set injury = case when details_due then coalesce(p_injury, false) else injury or coalesce(p_injury, false) end,
         category = p_category, details_due = false where id = i.id;
  if coalesce(p_injury, false) and not i.injury then
    delete from public.notifications where ref = i.id::text and kind = 'incident' and read_at is null and push_state = 'waiting';
    perform app.issue_tell(i.id);
  end if;
end $$;
revoke all on function public.incident_details(uuid, boolean, text) from public, anon;
grant execute on function public.incident_details(uuid, boolean, text) to authenticated;

create or replace function public.close_incident_details(p_rid uuid, p_day date, p_injury boolean, p_category text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare iid uuid;
begin
  if not coalesce(app.may_close_notes(p_rid), false) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  select id into iid from public.ops_issues where client_key = app.close_issue_latest(p_rid, p_day, 'incident');
  if iid is null then raise exception 'This report is already closed or not there' using errcode = 'P0002'; end if;
  perform public.incident_details(iid, p_injury, p_category);
end $$;
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$o.category = 'food_safety')) as injury$a$, $b$o.category = 'food_safety')) or o.details_due as injury$b$);

-- closing: a new reading for a temperature, 10 characters for food safety, a second person for urgent food safety ----------
drop function public.close_issue(uuid, text);
create function public.close_issue(p_id uuid, p_note text, p_reading text default null) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues; note text := btrim(coalesce(p_note, '')); r numeric; v text := replace(btrim(coalesce(p_reading, '')), ',', '.'); food boolean;
begin
  select * into i from public.ops_issues where id = p_id for update;
  if i.id is null or app.me() is null or not app.manages(i.restaurant_id) then raise exception 'Only a manager of the restaurant closes this' using errcode = '42501'; end if;
  if i.status = 'done' then return 'done'; end if;
  if i.done_by is not null then raise exception 'Already marked as done: a second person checks it' using errcode = '23514'; end if;
  if i.details_due then raise exception 'Add the details first: was someone hurt, and what kind?' using errcode = '23514'; end if;
  food := i.category = 'food_safety';
  if i.check_item ->> 'type' = 'number' then
    if v !~ '^-?[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'Measure again and type the new reading' using errcode = '23514'; end if;
    r := v::numeric;
    if coalesce(r < (i.check_item ->> 'min')::numeric, false) or coalesce(r > (i.check_item ->> 'max')::numeric, false) then
      raise exception 'The new reading is still out of range: fix it first, then measure again' using errcode = '23514';
    end if;
  end if;
  if food and length(note) < 10 then raise exception 'Write what was done (10 characters or more)' using errcode = '23514'; end if;
  if length(note) < 2 then raise exception 'Say what was done' using errcode = '23514'; end if;
  if food and i.urgent then
    update public.ops_issues set done_by = app.me(), done_at = now(), done_note = left(note, 500), closed_reading = r where id = p_id;
    perform app.notify(x.person_id, 'issue_check', p_id::text, 'Check a food-safety fix', (select name from public.restaurants where id = i.restaurant_id) || ': open the app and confirm it',
        'Proveri rešenje (bezbednost hrane)', (select name from public.restaurants where id = i.restaurant_id) || ': otvori aplikaciju i potvrdi', '#/issues?r=' || i.restaurant_id)
      from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra)
             and ((ra.role::text in ('gm', 'manager') and ra.restaurant_id = i.restaurant_id) or ra.role::text in ('owner', 'group_hr'))) x;
    return 'check';
  end if;
  update public.ops_issues set status = 'done', closed_by = app.me(), closed_at = now(), closed_note = left(note, 500), closed_reading = r where id = p_id;
  perform app.notify(i.created_by, 'issue_closed', p_id::text, 'Your report is closed', 'Open the app to see what was done.',
    'Tvoja prijava je zatvorena', 'Otvori aplikaciju da vidiš šta je urađeno.', '#/issues?r=' || i.restaurant_id);
  return 'done';
end $$;
revoke all on function public.close_issue(uuid, text, text) from public, anon;
grant execute on function public.close_issue(uuid, text, text) to authenticated;

create or replace function public.verify_issue(p_id uuid, p_ok boolean, p_note text default null) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues; note text := btrim(coalesce(p_note, ''));
begin
  select * into i from public.ops_issues where id = p_id for update;
  if i.id is null or app.me() is null or not (app.manages(i.restaurant_id) or app.is_hr_role() or app.is_owner()) then
    raise exception 'Only a manager of the restaurant closes this' using errcode = '42501';
  end if;
  if i.status = 'done' then return 'done'; end if;
  if i.done_by is null then raise exception 'This report is already closed or not there' using errcode = 'P0002'; end if;
  if i.done_by = app.me() then raise exception 'Someone else has to check it' using errcode = '42501'; end if;
  if coalesce(p_ok, false) then
    update public.ops_issues set status = 'done', closed_by = i.done_by, closed_at = now(), closed_note = i.done_note, verified_by = app.me() where id = p_id;
    perform app.notify(i.created_by, 'issue_closed', p_id::text, 'Your report is closed', 'Open the app to see what was done.',
      'Tvoja prijava je zatvorena', 'Otvori aplikaciju da vidiš šta je urađeno.', '#/issues?r=' || i.restaurant_id);
    return 'done';
  end if;
  if length(note) < 2 then raise exception 'Say what is still wrong' using errcode = '23514'; end if;
  update public.ops_issues set done_by = null, done_at = null, done_note = null, closed_reading = null,
         detail = left(concat_ws(E'\n', detail, 'Not fixed: ' || note), 2000) where id = p_id;
  perform app.notify(i.done_by, 'issue_check', p_id::text || ':back', 'Not fixed yet', 'Open the app to see why.',
    'Još nije rešeno', 'Otvori aplikaciju da vidiš zašto.', '#/issues?r=' || i.restaurant_id);
  return 'open';
end $$;
revoke all on function public.verify_issue(uuid, boolean, text) from public, anon;
grant execute on function public.verify_issue(uuid, boolean, text) to authenticated;

select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure,
  $a$'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ then i.closed_note end)$a$,
  $b$'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ then i.closed_note end,
    'details_due', i.details_due, 'needs_reading', coalesce(i.check_item ->> 'type' = 'number', false), 'unit', i.check_item ->> 'unit',
    'min', i.check_item -> 'min', 'max', i.check_item -> 'max', 'closed_reading', i.closed_reading,
    'done_by', (select full_name from public.people where id = i.done_by), 'done_note', case when f.full_ then i.done_note end,
    'done_mine', i.done_by is not null and i.done_by = app.me(),
    'can_verify', i.status = 'open' and i.done_by is not null and i.done_by <> app.me() and (app.manages(i.restaurant_id) or app.is_hr_role() or app.is_owner()),
    'verified_by', (select full_name from public.people where id = i.verified_by))$b$);

-- checklists: "No" on a safety item is a problem ---------------------------------------------------------------------------
-- pests, allergens, cleaning and temperature control, by the ids the app set the lists up with
create or replace function app.safety_item(iid text) returns boolean language sql immutable as $$
  select iid in ('k04', 'k06', 'k07', 'k08', 'k11', 'k16', 'o06', 'o07', 'o11', 'c05')
$$;
revoke all on function app.safety_item(text) from public, anon;
grant execute on function app.safety_item(text) to authenticated;
create or replace function app.safety_fields(fields jsonb) returns jsonb language sql immutable as $$
  select coalesce(jsonb_agg(case when app.safety_item(f ->> 'id') and coalesce(f ->> 'type', 'yesno') = 'yesno' and not f ? 'alert'
                                 then f || '{"alert":true}'::jsonb else f end order by n), '[]'::jsonb)
    from jsonb_array_elements(fields) with ordinality x(f, n)
$$;
revoke all on function app.safety_fields(jsonb) from public, anon;
grant execute on function app.safety_fields(jsonb) to authenticated;
create or replace function app.checklist_safety() returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  if new.kind = 'checklist' then new.fields := app.safety_fields(new.fields); end if;
  return new;
end $$;
revoke all on function app.checklist_safety() from public, anon, authenticated;
drop trigger if exists checklist_safety on public.form_templates;
create trigger checklist_safety before insert on public.form_templates for each row execute function app.checklist_safety();
update public.form_templates set fields = app.safety_fields(fields), version = version + 1, updated_at = now()
 where kind = 'checklist' and fields is distinct from app.safety_fields(fields);
update public.form_entries set fields = app.safety_fields(fields) where kind = 'checklist' and status = 'open' and fields is distinct from app.safety_fields(fields);
-- open reports made from a reading know their item, so closing them asks for a new one
alter table public.ops_issues disable trigger user;
update public.ops_issues o set check_item = f
  from public.form_entries e cross join lateral jsonb_array_elements(e.fields) f
 where e.kind = 'checklist' and o.status = 'open' and o.client_key = md5(e.id::text || (f ->> 'id'))::uuid;
alter table public.ops_issues enable trigger user;

drop function app.checklist_alert(uuid, jsonb, text, text);
create function app.checklist_alert(entry uuid, f jsonb, val text, note text, fresh boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; key uuid := md5(entry::text || (f ->> 'id'))::uuid; iid uuid; rn text; u text := coalesce(f ->> 'unit', '');
  num boolean := f ->> 'type' = 'number'; t_en text; t_sr text; st text; old_r numeric; n int := 0;
begin
  select * into e from public.form_entries where id = entry;
  t_en := left(case when num then format('Out of range: %s %s %s', f ->> 'label', val, u) else format('Answered No: %s', f ->> 'label') end, 120);
  t_sr := left(case when num then format('Van granica: %s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                    else format('Odgovor Ne: %s', coalesce(f ->> 'label_sr', f ->> 'label')) end, 120);
  loop
    select status into st from public.ops_issues where client_key = key;
    exit when st is null or st = 'open' or n > 50 or not exists (select 1 from public.ops_issues where client_key = md5(key::text || 'next')::uuid);
    key := md5(key::text || 'next')::uuid; n := n + 1;
  end loop;
  -- a later save corrects the open issue instead of a second one (a note typed after the reading, a mistyped value)
  update public.ops_issues set title = t_en, title_sr = t_sr, detail = coalesce(nullif(note, ''), detail), check_item = f
   where client_key = key and status = 'open';
  if found then return; end if;
  if st = 'done' then
    -- closed: a new bad value entered after it is a new problem
    if not fresh then return; end if;
    key := md5(key::text || 'next')::uuid;
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key, check_item)
  values (e.restaurant_id, 'incident', t_en, t_sr, nullif(note, ''), app.me(), 'food_safety', true, key, f)
  on conflict do nothing returning id into iid;
  if iid is null then return; end if;
  select name into rn from public.restaurants where id = e.restaurant_id;
  perform app.notify(x.pid, 'checklist_out', iid::text, case when num then 'Reading out of range' else 'Checklist problem' end,
      case when num then format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u) else format('%s: answered No to "%s". Act now.', rn, f ->> 'label') end,
      case when num then 'Vrednost van granica' else 'Problem na listi' end,
      case when num then format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u)
           else format('%s: odgovor Ne na „%s“. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label')) end, '#/issues?r=' || e.restaurant_id)
    from (select ra.person_id as pid from public.role_assignments ra
           where ra.restaurant_id = e.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)
          union select p.id from public.people p where p.restaurant_id = e.restaurant_id and p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;
end $$;
revoke all on function app.checklist_alert(uuid, jsonb, text, text, boolean) from public, anon, authenticated;

do $$ declare def text := pg_get_functiondef('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure); a int; b int;
begin
  a := position('  -- G2: a bad reading is acted on' in def); b := position('  return jsonb_build_object(''done''' in def);
  if a = 0 or b < a then raise exception 'patch: save_checklist'; end if;
  execute left(def, a - 1) || $new$  -- a bad reading, or No on a safety item, is acted on; put right, it is said on the open report
  for f in select * from jsonb_array_elements(e.fields) loop
    k := f ->> 'id';
    continue when not clean ? k or not (f ->> 'type' = 'number' or coalesce((f ->> 'alert')::boolean, false));
    bad := case when f ->> 'type' = 'number' then coalesce((clean ->> k)::numeric < (f ->> 'min')::numeric, false) or coalesce((clean ->> k)::numeric > (f ->> 'max')::numeric, false)
                else clean ->> k = 'no' end;
    if bad then
      perform app.checklist_alert(e.id, f, clean ->> k, clean ->> (k || '_note'), (clean ->> k) is distinct from (e.answers ->> k));
    else
      update public.ops_issues set title = left(format('%s, now %s', split_part(title, ', now ', 1), case when f ->> 'type' = 'number' then clean ->> k else 'Yes' end), 120),
             title_sr = left(format('%s, sada %s', split_part(title_sr, ', sada ', 1), case when f ->> 'type' = 'number' then replace(clean ->> k, '.', ',') else 'Da' end), 120)
       where client_key in (md5(e.id::text || k)::uuid, md5(md5(e.id::text || k)::uuid::text || 'next')::uuid) and status = 'open';
    end if;
  end loop;
$new$ || substr(def, b);
end $$;

-- who changed which limit, from what to what
create table public.checklist_changes (
  id bigint generated always as identity primary key,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  which text not null, label text not null, label_sr text, old_text text not null, new_text text not null,
  changed_by uuid references public.people(id) on delete set null, changed_by_name text,
  changed_at timestamptz not null default now());
create index checklist_changes_r on public.checklist_changes (restaurant_id, changed_at);
alter table public.checklist_changes enable row level security;
revoke all on public.checklist_changes from public, anon, authenticated;
grant select on public.checklist_changes to authenticated;
create policy checklist_changes_read on public.checklist_changes for select to authenticated using (app.strong_session() and app.can_inspect(restaurant_id));

create or replace function app.limit_text(f jsonb) returns text language sql immutable as $$
  select case when f is null then 'removed'
              when f ->> 'type' = 'number' then btrim(concat_ws(' … ', f ->> 'min', f ->> 'max') || ' ' || coalesce(f ->> 'unit', ''))
              when coalesce((f ->> 'alert')::boolean, false) then 'alert on No' else 'no alert' end
$$;
revoke all on function app.limit_text(jsonb) from public, anon;
grant execute on function app.limit_text(jsonb) to authenticated;

select pg_temp.patch('public.set_checklist_items(uuid,text,jsonb)'::regprocedure,
  $a$    out_ := out_ || it;
  end loop;$a$,
  $b$    if it ->> 'type' = 'yesno' then
      -- an app that does not send the box keeps what the item had
      if x ? 'alert' then
        if coalesce((x ->> 'alert')::boolean, false) then it := it || '{"alert":true}'::jsonb; else it := it || '{"alert":false}'::jsonb; end if;
      else
        it := it || jsonb_build_object('alert', coalesce((select (o ->> 'alert')::boolean from public.form_templates t, jsonb_array_elements(t.fields) o
                  where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and o ->> 'id' = iid), app.safety_item(iid)));
      end if;
    end if;
    out_ := out_ || it;
  end loop;
  perform app.checklist_diff(p_rid, p_which, out_);$b$);
create or replace function app.checklist_diff(rid uuid, p_which text, new_ jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; who text; rn text; lines text := '';
begin
  select full_name into who from public.people where id = app.me();
  select name into rn from public.restaurants where id = rid;
  for c in
    select o as was, n.f as now_ from public.form_templates t cross join lateral jsonb_array_elements(t.fields) o
      left join lateral (select f from jsonb_array_elements(new_) f where f ->> 'id' = o ->> 'id') n on true
     where t.kind = 'checklist' and t.restaurant_id = rid and t.key = app.check_key(p_which, rid)
       and (o ->> 'type' = 'number' or coalesce((o ->> 'alert')::boolean, false))
       and app.limit_text(o) is distinct from app.limit_text(n.f)
  loop
    insert into public.checklist_changes (restaurant_id, which, label, label_sr, old_text, new_text, changed_by, changed_by_name)
    values (rid, p_which, c.was ->> 'label', c.was ->> 'label_sr', app.limit_text(c.was), app.limit_text(c.now_), app.me(), who);
    lines := lines || format('%s: %s → %s. ', c.was ->> 'label', app.limit_text(c.was), app.limit_text(c.now_));
  end loop;
  if lines = '' then return; end if;
  perform app.notify(x.person_id, 'limits_changed', rid::text || ':' || extract(epoch from clock_timestamp())::bigint,
      'Food-safety limits changed', left(rn || ': ' || lines, 300), 'Promenjene granice na listi', left(rn || ': ' || lines, 300), '#/checkhistory?r=' || rid)
    from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra) and ra.role::text in ('owner', 'group_hr')) x;
end $$;
revoke all on function app.checklist_diff(uuid, text, jsonb) from public, anon, authenticated;
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure,
  $a$'lists', lists, 'days', days);$a$,
  $b$'lists', lists, 'days', days,
    'changes', (select coalesce(jsonb_agg(jsonb_build_object('which', c.which, 'label', c.label, 'label_sr', c.label_sr, 'old', c.old_text, 'new', c.new_text, 'by', c.changed_by_name, 'at', c.changed_at) order by c.changed_at), '[]'::jsonb)
                  from public.checklist_changes c where c.restaurant_id = p_rid and app.can_inspect(p_rid)
                   and (c.changed_at at time zone 'Europe/Belgrade')::date between m0 and m1));$b$);

-- leave left for many people in one go ------------------------------------------------------------------------------------
-- The same figures as leave_left, one person at a time, worked out as sets. Who may see them is checked once.
create or replace function public.leave_left_many(pids uuid[], yr integer default (extract(year from (now() at time zone 'Europe/Belgrade')))::integer)
returns table(person_id uuid, days_left numeric)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with ids as materialized (select distinct x.pid from unnest(pids[1:500]) x(pid)),
  sees as materialized (select app.can_ids('rota_edit', 2) || app.can_ids('hr_records', 1) as rids, app.me() as me),
  p as materialized (
    select q.id, q.restaurant_id, q.contract_type::text as contract_type, q.start_date, coalesce(q.work_days, '{1,2,3,4,5}'::smallint[]) as wd,
           coalesce(q.annual_leave_days, (app.rules(q.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(q.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(q.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t,
           (select r.country from public.restaurants r where r.id = q.restaurant_id) as country
      from ids join public.people q on q.id = ids.pid cross join sees
     where auth.uid() is null or q.id = sees.me or q.restaurant_id = any (sees.rids)),
  d as (
    select q.id as req, p.id as pid, g::date as day, date_trunc('week', g)::date as wk,
           coalesce((select t.work_days from public.contract_terms t where t.person_id = p.id and t.valid_until >= g::date order by t.valid_until limit 1), p.wd) as wdays
      from p join public.requests q on q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
                                   and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)
      cross join lateral generate_series(greatest(q.start_date, make_date(yr, 1, 1)), least(q.end_date, make_date(yr, 12, 31)), interval '1 day') g),
  w as (
    select d.req, d.pid, d.wk, count(*) as n, max(cardinality(d.wdays)) as nwd,
           count(*) filter (where d.day <= make_date(yr, 6, 30)) as n1, max(cardinality(d.wdays)) filter (where d.day <= make_date(yr, 6, 30)) as nwd1
      from d join p on p.id = d.pid
     where extract(isodow from d.day)::smallint = any (d.wdays)
       and not exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d.day)
       and not exists (select 1 from public.requests s where s.person_id = d.pid and s.kind = 'sick' and s.status = 'approved' and d.day between s.start_date and s.end_date)
     group by d.req, d.pid, d.wk),
  used as (
    select w.pid, sum(least(5, round(w.n * 5.0 / greatest(1, w.nwd)))) as all_,
           coalesce(sum(least(5, round(w.n1 * 5.0 / greatest(1, w.nwd1)))) filter (where w.n1 > 0), 0) as h1
      from w group by w.pid),
  c as (
    select p.id, coalesce(b.carry_days, case when yr <= 2027 or p.start_date >= make_date(yr, 1, 1) or p.contract_type in ('temporary', 'student', 'supplementary') then 0
                                             else app.carry_in(p.id, yr) end) as carry
      from p left join public.leave_balances b on b.person_id = p.id and b.year = yr)
  select ids.pid,
         case when p.id is null then null else
           (case when p.contract_type in ('temporary', 'student', 'supplementary') or p.t < p.f then 0
                 when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
                 else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12) end
            - coalesce(u.all_, 0))
           + case when (now() at time zone 'Europe/Belgrade')::date <= make_date(yr, 6, 30) then c.carry else least(c.carry, coalesce(u.h1, 0)) end
         end
    from ids left join p on p.id = ids.pid left join used u on u.pid = ids.pid left join c on c.id = ids.pid
$$;
revoke all on function public.leave_left_many(uuid[], integer) from public, anon;
grant execute on function public.leave_left_many(uuid[], integer) to authenticated;

-- payroll file --------------------------------------------------------------------------------------------------------------
-- A person transferred within the month has a row in each restaurant: where each worked, and where they are home last,
-- so that their bonuses, allowances and repayments go on one row only.
create or replace function public.payroll_homes(p_month date, p_people uuid[])
returns table(person_id uuid, restaurants uuid[], home uuid)
language sql stable security definer set search_path = public, pg_temp as $$
  with m as (select date_trunc('month', p_month)::date as m0, (date_trunc('month', p_month) + interval '1 month - 1 day')::date as m1)
  select h.person_id, array_agg(distinct h.restaurant_id), (array_agg(h.restaurant_id order by h.valid_from desc))[1]
    from public.person_homes h cross join m
   where h.person_id = any (p_people) and h.valid_from <= m.m1 and (h.valid_to is null or h.valid_to >= m.m0)
   group by h.person_id
  having app.is_group_hr() or bool_or(app.can(h.restaurant_id, 'payroll', 1))
$$;
revoke all on function public.payroll_homes(date, uuid[]) from public, anon;
grant execute on function public.payroll_homes(date, uuid[]) to authenticated;

-- why someone is off sick is health data: kept apart, read and written by group HR only
create table public.sick_types (
  request_id uuid primary key references public.requests(id) on delete cascade,
  code text not null check (code in ('pregnancy', 'donation', 'care')),
  set_by uuid references public.people(id) on delete set null, set_at timestamptz not null default now());
alter table public.sick_types enable row level security;
revoke all on public.sick_types from public, anon, authenticated;
grant select on public.sick_types to authenticated;
create policy sick_types_read on public.sick_types for select to authenticated using (app.is_hr_role());
drop trigger if exists audit on public.sick_types;
create or replace function public.set_sick_type(req uuid, p_code text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.requests;
begin
  if not app.is_hr_role() then raise exception 'Group HR sets the kind of sickness' using errcode = '42501'; end if;
  select * into q from public.requests where id = req;
  if q.id is null or q.kind <> 'sick' then raise exception 'Only an approved sickness has these details' using errcode = '22023'; end if;
  if coalesce(p_code, 'illness') = 'illness' then delete from public.sick_types where request_id = req;
  else
    insert into public.sick_types (request_id, code, set_by) values (req, p_code, app.me())
    on conflict (request_id) do update set code = excluded.code, set_by = excluded.set_by, set_at = now();
  end if;
end $$;
revoke all on function public.set_sick_type(uuid, text) from public, anon;
grant execute on function public.set_sick_type(uuid, text) to authenticated;

-- sick spells of the month, split where the fund takes over (day 31)
create or replace function app.sick_spells_live(rid uuid, m0 date)
returns table(person_id uuid, request_id uuid, d_from date, d_to date, at_work boolean, fund boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  with x as (
    select q.person_id, q.id, q.at_work, g::date as day, g::date >= app.sick_chain_start(q.person_id, g::date) + 30 and app.law_at('sick31', g::date) as fund
      from public.requests q
      cross join lateral generate_series(greatest(q.start_date, m0), least(q.end_date, (m0 + interval '1 month - 1 day')::date), interval '1 day') g
     where q.kind = 'sick' and q.status = 'approved' and q.start_date <= (m0 + interval '1 month - 1 day')::date and q.end_date >= m0
       and app.home_on(q.person_id, g::date) = rid)
  select x.person_id, x.id, min(x.day), max(x.day), x.at_work, x.fund from x group by x.person_id, x.id, x.at_work, x.fund
$$;
revoke all on function app.sick_spells_live(uuid, date) from public, anon, authenticated;
alter table public.payroll_snapshots add column if not exists spells_json jsonb;
select pg_temp.patch('app.payroll_freeze(uuid,date)'::regprocedure,
  $a$    extras_json = ex,$a$,
  $b$    extras_json = ex,
    spells_json = (select coalesce(jsonb_agg(to_jsonb(ss)), '[]'::jsonb) from app.sick_spells_live(rid, m0) ss),$b$);
create or replace function public.payroll_sick_spells(rid uuid, p_month date)
returns table(person_id uuid, d_from date, d_to date, code text, pct numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  select s.spells_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  return query
  with s as (
    select * from app.sick_spells_live(rid, m0) where snap is null
    union all
    select * from jsonb_to_recordset(snap) as y(person_id uuid, request_id uuid, d_from date, d_to date, at_work boolean, fund boolean))
  select s.person_id, s.d_from, s.d_to,
         case when s.at_work then 'work_injury' when s.fund then 'fund'
              when t.code is null then 'illness' when app.is_hr_role() then t.code else 'restricted' end,
         case when s.fund then 0 when s.at_work then 100 else coalesce((app.rules_at(s.d_from) ->> 'sick_pay_pct')::numeric, 65) end
    from s left join public.sick_types t on t.request_id = s.request_id
   order by 1, 2;
end $$;
revoke all on function public.payroll_sick_spells(uuid, date) from public, anon;
grant execute on function public.payroll_sick_spells(uuid, date) to authenticated;

-- an app older than 89 cannot close a temperature report and doubles a moved person's pay items
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 89 $$;
commit;
