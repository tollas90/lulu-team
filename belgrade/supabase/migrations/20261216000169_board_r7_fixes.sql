-- Fresh board round 7 fixes (23 Dec).
-- H1 Hours typed by hand (close someone's clock-in, forgot to clock out): the typist is an editor, so someone else confirms.
-- H2 Department lead: never changes their own published shift; a lengthened published shift is told to the GM and its
--    hours are never clean.
-- H3 Audit void: independent only by an owner or its auditor; open actions are cancelled, not done; owners told.
-- H4 Doctor's note: group HR checks and accepts; the GM only sees that HR has it.
-- H5 Out-of-range reading alerts on every save; shift leads see food safety issues.
-- H6 Privacy: notes about people on the close are read by managers and group HR only; photos in the notice, with
--    retention enforced by the read rules; every open of a health or incident photo is logged; HR export of one person.
-- H7 Serbian numbers in messages. H8 Opening, closing and settings of restaurants; audit templates copied; setup list.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000169'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000169 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.close_notes') is not null then
    raise exception 'Migration 20261216000169 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- H1 hours typed by hand ------------------------------------------------------------------------------------------------
select pg_temp.patch('public.close_clock_entry(uuid,timestamp without time zone)'::regprocedure,
  $a$  update public.hours set hand_made = true, edited_by = app.me() where id = hid;$a$,
  $b$  update public.hours set hand_made = true, edited_by = app.me(),
         editors = (select array_agg(distinct x) from unnest(editors || app.me()) x) where id = hid;
  perform app.notify(e.person_id, 'hours_changed', hid::text || ':o',
    'Your clock-out was typed for you', format('%s: out at %s, typed by %s. Open My hours and ask to fix if it is wrong.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'a manager')),
    'Odjavu je neko upisao za tebe', format('%s: odjava u %s, upisao/la %s. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(e.work_date, 'DD.MM.YYYY'), to_char(local_out, 'HH24:MI'), coalesce((select full_name from public.people where id = app.me()), 'menadžer')),
    '#/myhours');$b$);
select pg_temp.patch('public.forgot_clock_out(uuid,timestamp without time zone)'::regprocedure,
  $a$  update public.hours set hand_made = true, edited_by = e.person_id where id = hid;$a$,
  $b$  update public.hours set hand_made = true, edited_by = e.person_id,
         editors = (select array_agg(distinct x) from unnest(editors || e.person_id) x) where id = hid;$b$);

-- H2 department lead ----------------------------------------------------------------------------------------------------
create table app.lead_stretch (
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  work_date date not null, lead_id uuid, at timestamptz not null default now(),
  primary key (person_id, restaurant_id, work_date));
alter table app.lead_stretch enable row level security;
revoke all on app.lead_stretch from public, anon, authenticated;
alter table public.hours add column if not exists lead_stretched boolean not null default false;
create or replace function app.hours_stretched() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  new.lead_stretched := exists (select 1 from app.lead_stretch s where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id and s.work_date = new.work_date);
  return new;
end $$;
revoke all on function app.hours_stretched() from public, anon, authenticated;
create trigger zz_hours_stretched before insert or update on public.hours for each row execute function app.hours_stretched();

create or replace function public.lead_save_shift(p_pid uuid, p_day date, p_start time default null, p_end time default null, p_break integer default 0)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare l record; p public.people; s public.shifts; s_at timestamp; e_at timestamp; published boolean; was int := 0; will int;
  who text; pname text; brk int := greatest(coalesce(p_break, 0), 0);
begin
  select * into l from app.lead_dept();
  select * into p from public.people where id = p_pid;
  if l.dep is null or p.id is null or p.department_id is distinct from l.dep or p.restaurant_id <> l.rid or p.off_rota or app.person_rank(p.id) > 0 then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if p_day < (now() at time zone 'Europe/Belgrade')::date then raise exception 'Past days are not planned any more' using errcode = '23514'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'locked') then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  published := exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'published');
  if published and p_pid = app.me() then
    raise exception 'Your own published shift is changed by the GM' using errcode = '42501';
  end if;
  if (select count(*) from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid) > 1 then
    raise exception 'This day has a split shift: the manager changes it' using errcode = '23514';
  end if;
  if exists (select 1 from public.clock_entries c where c.person_id = p_pid and c.work_date = p_day) then
    raise exception 'This day is already clocked in: the manager changes the shift' using errcode = '23514';
  end if;
  select * into s from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid;
  if s.id is not null and s.kind <> 'work' then raise exception 'This day is marked off or leave: the manager changes it' using errcode = '23514'; end if;
  if p_start is null or p_end is null then
    if s.id is not null then delete from public.shifts where id = s.id; end if;
    perform app.lead_tell_gm(p_day);
    return;
  end if;
  s_at := p_day + p_start; e_at := p_day + p_end + case when p_end <= p_start then interval '1 day' else interval '0' end;
  if s.id is not null then was := app.real_minutes(s.start_at, s.end_at) - s.break_min; end if;
  will := app.real_minutes(s_at, e_at) - brk;
  if s.id is null then
    insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind, department_id)
    values (l.rid, p_pid, p_day, s_at, e_at, brk, 'work', l.dep);
  else
    update public.shifts set start_at = s_at, end_at = e_at, break_min = brk where id = s.id;
  end if;
  if published and will > was then
    insert into app.lead_stretch (person_id, restaurant_id, work_date, lead_id) values (p_pid, l.rid, p_day, app.me()) on conflict do nothing;
    update public.hours set lead_stretched = true where person_id = p_pid and restaurant_id = l.rid and work_date = p_day;
    select full_name into who from public.people where id = app.me();
    pname := p.full_name;
    perform app.notify(ra.person_id, 'lead_longer', p_pid::text || ':' || p_day || ':' || extract(epoch from now())::bigint,
        'A published shift was made longer',
        format('%s made the shift of %s on %s longer: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        'Objavljena smena je produžena',
        format('%s je produžio/la smenu za %s, %s: %s–%s.', who, pname, to_char(p_day, 'DD.MM.'), to_char(s_at, 'HH24:MI'), to_char(e_at, 'HH24:MI')),
        '#/rota?r=' || l.rid || '&w=' || (p_day - (extract(isodow from p_day)::int - 1)))
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  perform app.lead_tell_gm(p_day);
end $$;
select pg_temp.patch('app.lead_may_confirm(public.hours)'::regprocedure,
  $a$select coalesce($a$, $b$select not h.lead_stretched and coalesce($b$);

-- H3 audit void ---------------------------------------------------------------------------------------------------------
alter table public.audit_fixes drop constraint audit_fixes_status_check;
alter table public.audit_fixes add constraint audit_fixes_status_check check (status in ('open', 'verify', 'done', 'cancelled'));
create or replace function public.void_audit(entry uuid, reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; why text := left(trim(coalesce(reason, '')), 500); rn text; tt text; tsr text;
begin
  select * into e from public.form_entries where id = entry and kind = 'audit' for update;
  if e.id is null or e.status <> 'done' or e.voided_at is not null then raise exception 'This audit is not finished, or already voided' using errcode = 'P0002'; end if;
  if coalesce(e.independent, false) then
    if not coalesce(app.is_owner() or e.filled_by = app.me(), false) then
      raise exception 'Only an owner or its auditor voids an independent audit' using errcode = '42501';
    end if;
  else
    if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR or the owner voids an audit' using errcode = '42501'; end if;
    if e.filled_by = app.me() then raise exception 'Someone else voids an audit you did' using errcode = '42501'; end if;
  end if;
  if length(why) < 3 then raise exception 'Say why this audit is voided' using errcode = '23514'; end if;
  update public.form_entries set voided_at = now(), voided_by = app.me(), void_reason = why where id = entry;
  update public.audit_fixes set status = 'cancelled', fix_note = left('Audit voided: ' || why, 500) where entry_id = entry and status <> 'done';
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'form_entries', entry::text, 'AUDIT VOIDED', jsonb_build_object('reason', why));
  select name into rn from public.restaurants where id = e.restaurant_id;
  select t.title, coalesce(t.title_sr, t.title) into tt, tsr from public.form_templates t where t.id = e.template_id;
  perform app.tell_owners('audit_voided', entry::text, 'An audit was voided', format('%s: %s. Reason: %s', rn, tt, why),
    'Kontrola je poništena', format('%s: %s. Razlog: %s', rn, tsr, why), '#/audits?r=' || e.restaurant_id);
  if e.filled_by is distinct from app.me() then
    perform app.notify(e.filled_by, 'audit_voided', entry::text || ':a', 'An audit was voided', format('%s: %s. Reason: %s', rn, tt, why),
      'Kontrola je poništena', format('%s: %s. Razlog: %s', rn, tsr, why), '#/audits?r=' || e.restaurant_id);
  end if;
end $$;
select pg_temp.patch('public.set_audit_action(uuid,uuid,timestamp with time zone,text)'::regprocedure,
  $a$a.status = 'done'$a$, $b$a.status in ('done', 'cancelled')$b$);
select pg_temp.patch('public.audit_attention()'::regprocedure,
  $a$where f.is_repeat and f.status <> 'done' group by 2$a$, $b$where f.is_repeat and f.status not in ('done', 'cancelled') group by 2$b$);
select pg_temp.patch('public.audit_attention()'::regprocedure,
  $a$f.severity = 'critical' and f.status <> 'done')$a$, $b$f.severity = 'critical' and f.status not in ('done', 'cancelled'))$b$);
select pg_temp.patch('public.my_audit_actions()'::regprocedure, $a$f.status <> 'done'$a$, $b$f.status not in ('done', 'cancelled')$b$);

-- H4 doctor's note: group HR checks it ----------------------------------------------------------------------------------
do $$ declare def text := pg_get_functiondef('public.set_doctor_note_file(uuid,text)'::regprocedure); a int; b int;
begin
  a := position('  -- G5: a self-upload waits' in def); b := position(E'  insert into public.notifications (person_id, kind, ref' in def);
  if a = 0 or b = 0 or b < a then raise exception 'patch: set_doctor_note_file'; end if;
  def := replace(def, 'app.is_group_hr() and r.person_id <> app.me()', 'app.is_hr_role() and r.person_id <> app.me()');
  a := position('  -- G5: a self-upload waits' in def); b := position(E'  insert into public.notifications (person_id, kind, ref' in def);
  def := left(def, a - 1) || $b$  -- H4: a self-upload waits for group HR
  if r.person_id = app.me() then
    perform app.notify(ra.person_id, 'doctor_note', req::text || ':' || extract(epoch from now())::bigint, 'Doctor''s note to check',
      'Open the Inbox to accept it or ask for a new one.', 'Proveri lekarsku doznaku', 'Otvori Inbox: prihvati je ili zatraži novu.', '#/inbox')
      from (select distinct person_id from public.role_assignments x where x.role::text = 'group_hr' and app.role_live(x) and x.person_id <> app.me()) ra;
  end if;
end $function$
$b$;
  execute def;
end $$;
create or replace function public.accept_doctor_note(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if r.person_id = app.me() or not coalesce(app.is_hr_role(), false) then
    raise exception 'Group HR accepts a doctor''s note' using errcode = '42501';
  end if;
  update public.requests set doctor_note = true where id = req;
end $$;
create or replace function public.ask_doctor_note_again(req uuid, why text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.requests; w text := nullif(left(trim(coalesce(why, '')), 200), '');
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if r.person_id = app.me() or not coalesce(app.is_hr_role(), false) then
    raise exception 'Group HR accepts a doctor''s note' using errcode = '42501';
  end if;
  perform app.queue_delete('sick-notes', r.doctor_note_file);
  update public.requests set doctor_note_file = null, doctor_note = false where id = req;
  perform app.notify(r.person_id, 'doctor_note', req::text || ':again:' || extract(epoch from now())::bigint,
    'Send your doctor''s note again', coalesce(w, 'HR could not accept the photo. Add a new one.'),
    'Pošalji ponovo lekarsku doznaku', coalesce(w, 'HR nije mogao da prihvati fotografiju. Dodaj novu.'), '#/leave');
end $$;
revoke all on function public.ask_doctor_note_again(uuid, text) from public, anon;
grant execute on function public.ask_doctor_note_again(uuid, text) to authenticated;
create or replace function public.doctor_notes_waiting() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'person_id', q.person_id, 'name', p.full_name, 'restaurant_id', q.restaurant_id,
           'from', q.start_date, 'to', q.end_date, 'file', q.doctor_note_file) order by q.start_date), '[]'::jsonb)
    from public.requests q join public.people p on p.id = q.person_id
   where app.me() is not null and app.is_hr_role() and q.kind = 'sick' and q.status = 'approved'
     and q.doctor_note_file is not null and not coalesce(q.doctor_note, false) and q.person_id <> app.me()
$$;
revoke all on function public.doctor_notes_waiting() from public, anon;
grant execute on function public.doctor_notes_waiting() to authenticated;

-- H5 readings -----------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure,
  $a$
       and (p_finish or e.status = 'done' or length(coalesce(clean ->> (k || '_note'), '')) >= 2) then$a$, $b$ then$b$);
create or replace function app.checklist_alert(entry uuid, f jsonb, val text, note text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; key uuid := md5(entry::text || (f ->> 'id'))::uuid; iid uuid; rn text; u text := coalesce(f ->> 'unit', '');
  t_en text; t_sr text;
begin
  select * into e from public.form_entries where id = entry;
  t_en := left(format('Out of range: %s %s %s', f ->> 'label', val, u), 120);
  t_sr := left(format('Van granica: %s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u), 120);
  -- a later save corrects the open issue instead of a second one (a note typed after the reading, a mistyped value)
  update public.ops_issues set title = t_en, title_sr = t_sr, detail = coalesce(nullif(note, ''), detail)
   where client_key = key and status = 'open';
  if found or exists (select 1 from public.ops_issues o where o.client_key = key) then return; end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key)
  values (e.restaurant_id, 'incident', t_en, t_sr, nullif(note, ''), app.me(), 'food_safety', true, key)
  on conflict do nothing returning id into iid;
  if iid is null then return; end if;
  select name into rn from public.restaurants where id = e.restaurant_id;
  perform app.notify(x.pid, 'checklist_out', iid::text, 'Reading out of range', format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u),
      'Vrednost van granica', format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u), '#/issues?r=' || e.restaurant_id)
    from (select ra.person_id as pid from public.role_assignments ra
           where ra.restaurant_id = e.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)
          union select p.id from public.people p where p.restaurant_id = e.restaurant_id and p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;
end $$;
create or replace function app.sees_food_issue(rid uuid, st text, hurt boolean, cat text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(st = 'open' and not hurt and cat = 'food_safety' and app.is_shift_lead(rid), false)
$$;
revoke all on function app.sees_food_issue(uuid, text, boolean, text) from public, anon;
grant execute on function app.sees_food_issue(uuid, text, boolean, text) to authenticated;
drop policy ops_issues_sel on public.ops_issues;
create policy ops_issues_sel on public.ops_issues for select to authenticated
  using (app.sees_issue(restaurant_id, status, injury, created_by, kind) or app.sees_food_issue(restaurant_id, status, injury, category));
select pg_temp.patch('public.issues_list()'::regprocedure,
  $a$and app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind)))$a$,
  $b$and (app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind) or app.sees_food_issue(i.restaurant_id, i.status, i.injury, i.category))))$b$);

-- H6 close notes about people -------------------------------------------------------------------------------------------
create table public.close_notes (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  business_date date not null,
  note_staff text, note_incidents text, notes text,
  primary key (restaurant_id, business_date));
alter table public.close_notes enable row level security;
revoke all on public.close_notes from public, anon;
grant select on public.close_notes to authenticated;
create or replace function app.may_close_notes(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.me() is not null and app.strong_session() and (app.is_hr_role() or app.gm_or_manager(rid) or app.is_shift_lead(rid)
         or (app.can(rid, 'end_of_day', 2) and not app.is_owner() and not app.is_ceo())), false)
$$;
revoke all on function app.may_close_notes(uuid) from public, anon;
grant execute on function app.may_close_notes(uuid) to authenticated;
create policy close_notes_read on public.close_notes for select to authenticated using (app.may_close_notes(restaurant_id));
create or replace function app.move_close_notes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare may boolean := auth.uid() is null or app.may_close_notes(new.restaurant_id);
begin
  if new.note_staff is not null or new.note_incidents is not null or new.notes is not null then
    insert into public.close_notes (restaurant_id, business_date, note_staff, note_incidents, notes)
    values (new.restaurant_id, new.business_date, nullif(new.note_staff, ''), nullif(new.note_incidents, ''), nullif(new.notes, ''))
    on conflict (restaurant_id, business_date) do update set
      note_staff = case when new.note_staff is null or (new.note_staff = '' and not may) then close_notes.note_staff else nullif(new.note_staff, '') end,
      note_incidents = case when new.note_incidents is null or (new.note_incidents = '' and not may) then close_notes.note_incidents else nullif(new.note_incidents, '') end,
      notes = case when new.notes is null or (new.notes = '' and not may) then close_notes.notes else nullif(new.notes, '') end;
    new.note_staff := null; new.note_incidents := null; new.notes := null;
  end if;
  return new;
end $$;
revoke all on function app.move_close_notes() from public, anon, authenticated;
create or replace function app.drop_close_notes() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin delete from public.close_notes where restaurant_id = old.restaurant_id and business_date = old.business_date; return old; end $$;
revoke all on function app.drop_close_notes() from public, anon, authenticated;
alter table public.daily_closes disable trigger user;
insert into public.close_notes (restaurant_id, business_date, note_staff, note_incidents, notes)
  select restaurant_id, business_date, nullif(note_staff, ''), nullif(note_incidents, ''), nullif(notes, '') from public.daily_closes
   where coalesce(note_staff, note_incidents, notes) is not null;
update public.daily_closes set note_staff = null, note_incidents = null, notes = null where coalesce(note_staff, note_incidents, notes) is not null;
alter table public.daily_closes enable trigger user;
update public.audit_log set old_row = old_row - 'note_staff' - 'note_incidents' - 'notes', new_row = new_row - 'note_staff' - 'note_incidents' - 'notes'
 where table_name = 'daily_closes';
create trigger zz_close_notes before insert or update on public.daily_closes for each row execute function app.move_close_notes();
create trigger zz_close_notes_gone after delete on public.daily_closes for each row execute function app.drop_close_notes();
select pg_temp.patch('public.report(date,date,uuid)'::regprocedure, 'c.note_incidents,',
  '(select n.note_incidents from public.close_notes n where n.restaurant_id = r.id and n.business_date = lab.work_date and app.may_close_notes(r.id)),');

-- H6 photos: who opened what, and how long they are kept ----------------------------------------------------------------
create table public.photo_opens (
  id bigint generated always as identity primary key,
  bucket text not null, path text not null, person_id uuid, restaurant_id uuid,
  reader_id uuid, reader_uid uuid not null, opened_at timestamptz not null default now(), until timestamptz not null);
create index photo_opens_grant on public.photo_opens (reader_uid, path, until);
create index photo_opens_at on public.photo_opens (opened_at desc);
alter table public.photo_opens enable row level security;
revoke all on public.photo_opens from public, anon, authenticated;

-- the same rules as the storage policies, so the log never grants more than they do
create or replace function app.may_see_file(bkt text, p text) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare a text[] := string_to_array(p, '/'); r uuid := app.try_uuid(a[1]); x uuid := app.try_uuid(a[2]);
begin
  if app.me() is null or r is null or x is null then return false; end if;
  if bkt = 'sick-notes' then return x = app.me() or app.is_hr_role(); end if;
  if bkt = 'issue-photos' then return x = app.me() or app.manages(r) or app.is_group_hr(); end if;
  if bkt = 'audit-photos' then
    return app.can(r, 'rota_edit', 2) or app.can(r, 'control_centre', 1) or app.is_auditor() or app.lead_audit_entry(x)
           or exists (select 1 from public.audit_fixes f where f.entry_id = x and f.assignee = app.me());
  end if;
  return false;
end $$;
revoke all on function app.may_see_file(text, text) from public, anon;
grant execute on function app.may_see_file(text, text) to authenticated;
create or replace function app.file_expired(bkt text, p text, made timestamptz) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if bkt = 'clock-photos' then return made < now() - interval '90 days'; end if;
  if bkt = 'issue-photos' then return made < now() - interval '5 years'; end if;
  if bkt = 'audit-photos' then
    return made < now() - interval '3 years' or (made < now() - interval '90 days'
      and not exists (select 1 from public.form_entries e where e.id = app.try_uuid(split_part(p, '/', 2))
                        and (e.answers ->> split_part(split_part(p, '/', 3), '-', 1)) in ('partly', 'no'))
      and not exists (select 1 from public.audit_fixes a where a.fix_photo = p));
  end if;
  return false;
end $$;
revoke all on function app.file_expired(text, text, timestamptz) from public, anon;
grant execute on function app.file_expired(text, text, timestamptz) to authenticated;
create or replace function app.file_granted(bkt text, p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.photo_opens o where o.reader_uid = auth.uid() and o.bucket = bkt and o.path = p and o.until > now())
$$;
revoke all on function app.file_granted(text, text) from public, anon;
grant execute on function app.file_granted(text, text) to authenticated;
create or replace function public.log_photo_open(p_bucket text, p_path text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a text[] := string_to_array(p_path, '/');
begin
  if not coalesce(app.may_see_file(p_bucket, p_path), false) then raise exception 'You cannot open this file' using errcode = '42501'; end if;
  if (select count(*) from public.photo_opens where reader_uid = auth.uid() and opened_at > now() - interval '1 hour') >= 600 then
    raise exception 'Too many files opened. Wait a while' using errcode = '23514';
  end if;
  insert into public.photo_opens (bucket, path, person_id, restaurant_id, reader_id, reader_uid, until)
  values (p_bucket, p_path, case when p_bucket = 'audit-photos' then null else app.try_uuid(a[2]) end, app.try_uuid(a[1]), app.me(), auth.uid(), now() + interval '3 minutes');
end $$;
revoke all on function public.log_photo_open(text, text) from public, anon;
grant execute on function public.log_photo_open(text, text) to authenticated;
create or replace function public.photo_open_log() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.is_hr_role() then
    (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       select jsonb_build_object('at', o.opened_at, 'kind', o.bucket, 'by', coalesce(rp.full_name, '-'), 'about', ap.full_name, 'restaurant', r.name) as x
         from public.photo_opens o left join public.people rp on rp.id = o.reader_id left join public.people ap on ap.id = o.person_id
         left join public.restaurants r on r.id = o.restaurant_id order by o.opened_at desc limit 500) y) end
$$;
revoke all on function public.photo_open_log() from public, anon;
grant execute on function public.photo_open_log() to authenticated;
create or replace function public.my_doc_reads()
returns table (opened_at timestamptz, by_name text, as_hr boolean, title text)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from (
    select r.opened_at, coalesce(rp.full_name, '-'), r.as_hr, d.title
      from public.doc_reads r left join public.people rp on rp.id = r.reader_id left join public.hr_documents d on d.id = r.doc_id
     where r.person_id = app.me() and r.reader_id is distinct from app.me()
    union all
    select o.opened_at, coalesce(rp.full_name, '-'), o.bucket = 'sick-notes', case when o.bucket = 'sick-notes' then 'Doctor''s note' else 'Incident photo' end
      from public.photo_opens o left join public.people rp on rp.id = o.reader_id
     where o.person_id = app.me() and o.reader_id is distinct from app.me()) x(opened_at, by_name, as_hr, title)
   order by 1 desc limit 200
$$;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists sick_notes_read on storage.objects';
    execute $p$create policy sick_notes_read on storage.objects for select to authenticated
      using (bucket_id = 'sick-notes' and app.may_see_file(bucket_id, name)
             and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.file_granted(bucket_id, name) or created_at > now() - interval '1 minute'))$p$;
    execute 'drop policy if exists issue_photos_read on storage.objects';
    execute $p$create policy issue_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'issue-photos' and app.may_see_file(bucket_id, name) and not app.file_expired(bucket_id, name, created_at)
             and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.file_granted(bucket_id, name) or created_at > now() - interval '1 minute'))$p$;
    execute 'drop policy if exists audit_photos_read on storage.objects';
    execute $p$create policy audit_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'audit-photos' and app.may_see_file(bucket_id, name) and not app.file_expired(bucket_id, name, created_at)
             and (app.file_granted(bucket_id, name) or created_at > now() - interval '1 minute'))$p$;
    execute 'drop policy if exists clock_photos_read on storage.objects';
    execute $p$create policy clock_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'clock-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and created_at > now() - interval '90 days'
             and (app.try_uuid((storage.foldername(name))[2]) = app.me()
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'hours'::text, 2)))$p$;
  end if;
end $$;
create or replace function app.trim_issue_photos() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0;
begin
  perform app.queue_delete('issue-photos', i.photo) from public.ops_issues i where i.photo is not null and i.created_at < now() - interval '5 years';
  update public.ops_issues set photo = null where photo is not null and created_at < now() - interval '5 years';
  get diagnostics n = row_count;
  delete from public.photo_opens where opened_at < now() - interval '5 years';
  return n;
end $$;
revoke all on function app.trim_issue_photos() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-issue-photos', '40 3 * * *', 'select app.trim_issue_photos()');
  end if;
end $$;

-- the privacy notice changed (photos and their retention, notes on the close, the open log): everyone confirms again
create or replace function app.privacy_wording_now() returns integer language sql immutable as $$ select 4 $$;

-- H7 Serbian numbers in messages: 630.000 and 4,5 -----------------------------------------------------------------------
create or replace function app.sr_num(t text) returns text language sql immutable as $$
  select regexp_replace(regexp_replace(regexp_replace(t,
           '(\d),(?=\d{3}(?:\D|$))', '\1.', 'g'),
           '(^|[^0-9.,:])(\d+)\.(\d{1,2})(?=(?:\s*(?:°C|h\y|%|RSD)))', '\1\2,\3', 'g'),
           '(\d{1,2}\.\d{1,2})\.\.(?!\.)', '\1.', 'g')
$$;
revoke all on function app.sr_num(text) from public, anon, authenticated;
create or replace function app.notification_sr_numbers() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  new.title_sr := app.sr_num(new.title_sr); new.body_sr := app.sr_num(new.body_sr);
  return new;
end $$;
revoke all on function app.notification_sr_numbers() from public, anon, authenticated;
create trigger zz_notification_sr before insert on public.notifications for each row execute function app.notification_sr_numbers();
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$when 'void' then 'odobrio storna i gratis'$a$, $b$when 'void' then 'odobrio/la storna i gratis'$b$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$when 'paid_out' then 'odobrio isplate iz kase' else 'odobrio izmenu cifara'$a$, $b$when 'paid_out' then 'odobrio/la isplate iz kase' else 'odobrio/la izmenu cifara'$b$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure,
  $a$format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY'),$a$,
  $b$format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY.'),$b$);

-- a department lead is not told why someone cannot be planned (health, pregnancy)
select pg_temp.patch('app.lead_warnings(uuid,uuid,date)'::regprocedure,
  $a$select w.person_id, w.full_name, w.work_date, w.warning from public.rota_warnings(rid, w0) w$a$,
  $b$select w.person_id, w.full_name, w.work_date,
           case when w.warning ~* '(protected period|sick leave|pregnan|small child|maternity)' then 'Not allowed for this person: ask the manager' else w.warning end as warning
      from public.rota_warnings(rid, w0) w$b$);
do $$ declare def text := pg_get_functiondef('public.lead_save_shift(uuid,date,time without time zone,time without time zone,integer)'::regprocedure); begin
  if position('  if published and will > was then' in def) = 0 then raise exception 'patch: lead_save_shift'; end if;
  def := replace(def, E'  if s.id is null then\n    insert into public.shifts', E'  begin\n  if s.id is null then\n    insert into public.shifts');
  def := replace(def, E'  end if;\n  if published and will > was then', E'  end if;\n  exception when others then\n    if sqlerrm ~* ''(protected period|sick leave|pregnan|small child|maternity)'' then raise exception ''Not allowed for this person: ask the manager'' using errcode = ''23514''; end if;\n    raise;\n  end;\n  if published and will > was then');
  execute def;
end $$;

-- H6 one person's data, for group HR (leavers cannot sign in) -----------------------------------------------------------
create or replace function app.person_data_more(pid uuid) returns jsonb
language sql stable security definer set search_path = public, app, pg_temp as $$
  select jsonb_build_object(
    'contract_terms', (select coalesce(jsonb_agg(to_jsonb(x) - 'changed_by' order by x.changed_at), '[]') from public.contract_terms x where x.person_id = pid),
    'leave_balances', (select coalesce(jsonb_agg(to_jsonb(x) - 'set_by'), '[]') from public.leave_balances x where x.person_id = pid),
    'work_places', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.person_homes x where x.person_id = pid),
    'corrective_actions', (select coalesce(jsonb_agg(jsonb_build_object('at', f.created_at, 'what', f.label, 'due', f.due_at, 'status', f.status, 'note', f.fix_note, 'assigned_to_them', f.assignee = pid,
                             'done_by_them', coalesce(f.fixed_by = pid, false), 'checked_by_them', coalesce(f.verified_by = pid, false), 'photo', f.fix_photo) order by f.created_at), '[]')
                           from public.audit_fixes f where pid in (f.assignee, f.fixed_by, f.verified_by)),
    'audits_and_checklists_done', (select coalesce(jsonb_agg(jsonb_build_object('at', e.created_at, 'kind', e.kind, 'title', t.title, 'status', e.status, 'score', e.score) order by e.created_at), '[]')
                  from public.form_entries e join public.form_templates t on t.id = e.template_id
                 where e.kind <> 'hr' and e.person_id is null and pid in (e.filled_by, e.started_by, e.corrected_by)),
    'may_audit', (select coalesce(jsonb_agg(to_jsonb(x) - 'granted_by'), '[]') from public.audit_auditors x where x.person_id = pid),
    'incidents', (select coalesce(jsonb_agg(jsonb_build_object('at', i.created_at, 'kind', i.kind, 'title', i.title, 'detail', i.detail, 'injury', i.injury, 'photo', i.photo,
                             'reported_by_them', coalesce(i.created_by = pid, false), 'closed_by_them', coalesce(i.closed_by = pid, false)) order by i.created_at), '[]')
                  from public.ops_issues i, public.people p where p.id = pid and (i.created_by = pid or i.closed_by = pid
                       or (length(p.full_name) >= 5 and (i.title ilike '%' || p.full_name || '%' or i.detail ilike '%' || p.full_name || '%' or i.closed_note ilike '%' || p.full_name || '%')))),
    'closes', (select coalesce(jsonb_agg(jsonb_build_object('day', c.business_date, 'closed_by_them', c.closed_by = pid, 'witness', coalesce(c.witness_id = pid, false),
                             'approved_voids', coalesce(c.void_approver_id = pid, false), 'approved_paid_outs', coalesce(c.paid_out_approver_id = pid, false)) order by c.business_date), '[]')
                  from public.daily_closes c where pid in (c.closed_by, c.witness_id, c.void_approver_id, c.paid_out_approver_id, c.edit_approver_id, c.edited_by, c.slip_checked_by)),
    'close_confirmations', (select coalesce(jsonb_agg(to_jsonb(x) order by x.asked_at), '[]') from public.close_signoffs x where x.person_id = pid),
    'hours_fix_requests', (select coalesce(jsonb_agg(to_jsonb(x) order by x.work_date), '[]') from public.hour_fix_requests x where x.person_id = pid),
    'extra_hours', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.extra_hours x where x.person_id = pid),
    'hours_removed', (select coalesce(jsonb_agg(to_jsonb(x) - 'deleted_by'), '[]') from public.hours_deletions x where x.person_id = pid),
    'payroll_corrections', (select coalesce(jsonb_agg(to_jsonb(x) - 'done_by'), '[]') from public.payroll_fix_log x where x.person_id = pid),
    'payroll_adjustments', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.payroll_adjustments_sent x where x.person_id = pid),
    'open_shifts', (select coalesce(jsonb_agg(jsonb_build_object('day', o.work_date, 'given_up', coalesce(o.from_person = pid, false), 'taken', coalesce(o.filled_by = pid, false), 'reason', o.reason)), '[]')
                  from public.open_shifts o where pid in (o.from_person, o.filled_by)),
    'cover_asks', (select coalesce(jsonb_agg(to_jsonb(x) - 'asked_by' - 'answered_by'), '[]') from public.borrow_asks x where x.person_id = pid),
    'rota_groups', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.rota_group_members x where x.person_id = pid),
    'calendar_notes_written', (select coalesce(jsonb_agg(jsonb_build_object('day', n.day, 'title', n.title, 'detail', n.detail)), '[]') from public.rota_notes n where n.created_by = pid),
    'surveys_answered', (select coalesce(jsonb_agg(x.survey_id), '[]') from public.survey_done x where x.person_id = pid),
    'clock_photo_notice', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.photo_notices x where x.person_id = pid),
    'phone_notifications', (select coalesce(jsonb_agg(to_jsonb(x) - 'p256dh' - 'auth' - 'endpoint'), '[]') from public.push_subscriptions x where x.person_id = pid),
    'pin', (select jsonb_build_object('set_at', s.set_at) from public.staff_pins s where s.person_id = pid),
    'files_opened_by_them', (select coalesce(jsonb_agg(jsonb_build_object('at', o.opened_at, 'kind', o.bucket)), '[]') from public.photo_opens o where o.reader_id = pid),
    'files', (select coalesce(jsonb_agg(f), '[]') from (
                select jsonb_build_object('kind', 'clock photo', 'path', c.in_photo) as f from public.clock_entries c where c.person_id = pid and c.in_photo is not null
                union all select jsonb_build_object('kind', 'doctor note', 'path', q.doctor_note_file) from public.requests q where q.person_id = pid and q.doctor_note_file is not null
                union all select jsonb_build_object('kind', 'document', 'path', d.file_path) from public.hr_documents d where d.person_id = pid and d.removed_at is null
                union all select jsonb_build_object('kind', 'incident photo', 'path', i.photo) from public.ops_issues i where i.created_by = pid and i.photo is not null) y))
$$;
revoke all on function app.person_data_more(uuid) from public, anon, authenticated;
do $$ declare def text; fn text;
begin
  -- the two existing exports, for any person
  foreach fn in array array['my_data', 'my_data_more'] loop
    def := pg_get_functiondef(('public.' || fn || '()')::regprocedure);
    def := replace(def, 'public.' || fn || '()', 'app.' || fn || '_of(pid uuid)');
    def := replace(def, 'app.me()', 'pid');
    def := replace(def, 'where pid is not null', 'where pid is not null');
    execute def;
    execute format('revoke all on function app.%I(uuid) from public, anon, authenticated', fn || '_of');
  end loop;
end $$;
create or replace function public.my_data() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$ select case when app.me() is not null then app.my_data_of(app.me()) end $$;
create or replace function public.my_data_more() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$ select case when app.me() is not null then app.my_data_more_of(app.me()) || app.person_data_more(app.me()) end $$;
create or replace function public.person_export(p_person uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare j jsonb;
begin
  if not coalesce(app.is_hr_role(), false) then raise exception 'Only group HR exports a person''s data' using errcode = '42501'; end if;
  if not exists (select 1 from public.people where id = p_person) then raise exception 'This person is not on the list' using errcode = 'P0002'; end if;
  j := app.my_data_of(p_person) || app.my_data_more_of(p_person) || app.person_data_more(p_person);
  insert into public.export_log (person_id, file, row_count) values (app.me(), 'person-data ' || p_person::text, 1);
  return j;
end $$;
revoke all on function public.person_export(uuid) from public, anon;
grant execute on function public.person_export(uuid) to authenticated;

-- H8 restaurants: opening date, closing date, settings ------------------------------------------------------------------
alter table public.restaurants add column if not exists opening_date date;
alter table public.restaurants add column if not exists closed_on date;
create or replace function app.theme_ok(t jsonb) returns boolean language sql immutable as $$
  select jsonb_typeof(t) = 'object'
     and not exists (select 1 from jsonb_object_keys(t) k where k not in ('logo', 'header', 'text', 'accent', 'tone'))
     and (coalesce(t->>'logo', '/logos/x.png') ~ '^/logos/[a-z0-9-]+\.(png|svg)$'
          or (t->>'logo' ~ '^data:image/(png|jpeg|webp);base64,[A-Za-z0-9+/]+=*$' and length(t->>'logo') <= 90000))
     and coalesce(t->>'header', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'text', '#ffffff') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'accent', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'tone', 'dark') in ('dark', 'light')
     -- readability guard (board 3, decision 13): header text and accent at least 3:1 (WCAG large text and controls)
     and app.contrast(coalesce(t->>'header', '#000000'), coalesce(t->>'text', '#ffffff')) >= 3
     and app.contrast(coalesce(t->>'accent', '#000000'), '#ffffff') >= 3
$$;
drop function public.add_restaurant(text, text, text, text, uuid);
create function public.add_restaurant(p_name text, p_code text, p_slug text, p_location text, p_company uuid, p_opening date default null)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid; sl text := nullif(lower(trim(p_slug)), '');
begin
  if not app.is_owner() then raise exception 'Only the owner can open a restaurant here' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' or coalesce(trim(p_code), '') = '' then
    raise exception 'Give a name and a short code' using errcode = '23514';
  end if;
  if exists (select 1 from public.restaurants where lower(trim(name)) = lower(trim(p_name)) or code = upper(trim(p_code))) then
    raise exception 'A restaurant with this name or short code already exists' using errcode = '23505';
  end if;
  if sl is not null and sl !~ '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$' then raise exception 'The web address uses small letters, numbers and dashes' using errcode = '23514'; end if;
  if exists (select 1 from public.restaurants where slug = sl) then raise exception 'This web address is already used' using errcode = '23505'; end if;
  insert into public.restaurants (name, code, slug, location, company_id, kind, theme, active, opening_date)
  values (trim(p_name), upper(trim(p_code)), sl, nullif(trim(p_location), ''), p_company, 'restaurant', '{}'::jsonb, true, p_opening)
  returning id into rid;
  insert into public.departments (restaurant_id, name, section, sort_order)
  select rid, d.name, d.section, d.o from (values ('Floor', 'FOH', 1), ('Bar', 'FOH', 2), ('Kitchen', 'BOH', 3)) d(name, section, o);
  return rid;
end $$;
revoke all on function public.add_restaurant(text, text, text, text, uuid, date) from public, anon;
grant execute on function public.add_restaurant(text, text, text, text, uuid, date) to authenticated;
create or replace function public.set_restaurant(p_rid uuid, p_name text, p_slug text, p_location text, p_opening date, p_closing date, p_theme jsonb default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.restaurants; sl text := nullif(lower(trim(p_slug)), ''); n int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not coalesce(app.strong_session() and app.is_owner(), false) then raise exception 'Only an owner changes a restaurant here' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = p_rid and kind = 'restaurant' for update;
  if r.id is null then raise exception 'This restaurant is not on the list' using errcode = 'P0002'; end if;
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'Give a name and a short code' using errcode = '23514'; end if;
  if exists (select 1 from public.restaurants where id <> p_rid and lower(trim(name)) = lower(trim(p_name))) then raise exception 'A restaurant with this name or short code already exists' using errcode = '23505'; end if;
  if sl is not null and sl !~ '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$' then raise exception 'The web address uses small letters, numbers and dashes' using errcode = '23514'; end if;
  if exists (select 1 from public.restaurants where id <> p_rid and slug = sl) then raise exception 'This web address is already used' using errcode = '23505'; end if;
  if p_theme is not null and not app.theme_ok(p_theme) then raise exception 'These colours are hard to read, or the logo is too large' using errcode = '23514'; end if;
  if p_closing is not null and p_closing is distinct from r.closed_on then
    select count(*) into n from public.people p where p.restaurant_id = p_rid and not p.is_system and (p.end_date is null or p.end_date > p_closing);
    if n > 0 then raise exception '% people still work here after that day: end their contracts or move them first', n using errcode = '23514'; end if;
  end if;
  update public.restaurants set name = trim(p_name), slug = sl, location = nullif(trim(p_location), ''), opening_date = p_opening,
         closed_on = p_closing, active = p_closing is null or p_closing >= today, theme = coalesce(p_theme, theme)
   where id = p_rid;
end $$;
revoke all on function public.set_restaurant(uuid, text, text, text, date, date, jsonb) from public, anon;
grant execute on function public.set_restaurant(uuid, text, text, text, date, date, jsonb) to authenticated;
create or replace function app.apply_closures() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  update public.restaurants set active = false where active and closed_on < (now() at time zone 'Europe/Belgrade')::date;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function app.apply_closures() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-closures', '10 3 * * *', 'select app.apply_closures()');
  end if;
end $$;
-- nothing is missing before a restaurant opens
select pg_temp.patch('public.report(date,date,uuid)'::regprocedure, 'order by r.name, lab.work_date;',
  $b$where lab.work_date >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), lab.work_date)
  order by r.name, lab.work_date;$b$);
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$from unnest(rids) r(id) cross join generate_series(1, 7) i
   where not exists$a$,
  $b$from unnest(rids) r(id) cross join generate_series(1, 7) i
   where bd - i >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), bd - i) and not exists$b$);

create or replace function public.restaurant_setup() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.strong_session() and (app.is_owner() or app.is_group_hr()) then (
    select coalesce(jsonb_object_agg(r.id, jsonb_build_object(
      'company', coalesce(c.pib is not null and c.mb is not null and coalesce(c.signatory_name, '') <> '', false),
      'team', t.n, 'no_pay', t.no_pay, 'no_contract', t.no_contract, 'no_pin', t.no_pin,
      'rota', exists (select 1 from public.rota_weeks w where w.restaurant_id = r.id and w.status in ('published', 'locked')),
      'closed', exists (select 1 from public.daily_closes d where d.restaurant_id = r.id))), '{}'::jsonb)
    from public.restaurants r left join public.companies c on c.id = r.company_id
    cross join lateral (
      select count(*)::int as n,
             count(*) filter (where not exists (select 1 from public.pay_rates x where x.person_id = p.id and x.status = 'approved'))::int as no_pay,
             count(*) filter (where (select count(*) from public.person_checks k where k.person_id = p.id and k.item in ('contract_signed', 'croso_registered') and k.done_on is not null) < 2)::int as no_contract,
             count(*) filter (where not exists (select 1 from public.staff_pins s where s.person_id = p.id)
                                and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)))::int as no_pin
        from public.people p where p.restaurant_id = r.id and not p.off_rota and not p.is_system and p.end_date is null) t
    where r.kind = 'restaurant') end
$$;
revoke all on function public.restaurant_setup() from public, anon;
grant execute on function public.restaurant_setup() to authenticated;

-- H8 audit templates for another restaurant -----------------------------------------------------------------------------
create or replace function app.audit_base_key(k text) returns text language sql immutable as $$ select regexp_replace(k, '_[0-9a-f]{8}$', '') $$;
grant execute on function app.audit_base_key(text) to authenticated;
select pg_temp.patch('app.lead_audit(uuid,uuid)'::regprocedure, 't.key = any (app.lead_keys())', 'app.audit_base_key(t.key) = any (app.lead_keys())');
select pg_temp.patch('public.start_audit(text,uuid)'::regprocedure, 'tkey = any (app.lead_keys())', 'app.audit_base_key(tkey) = any (app.lead_keys())');
select pg_temp.patch('public.start_audit(text,uuid)'::regprocedure,
  $a$where not coalesce((f ->> 'retired')::boolean, false)),$a$,
  $b$where not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', rid::text) = rid::text),$b$);
select pg_temp.patch('app.audit_recurring_rows()'::regprocedure, 'select t.key, f.item_id', 'select app.audit_base_key(t.key), f.item_id');
select pg_temp.patch('app.audit_recurring_rows()'::regprocedure, 'group by t.key, f.item_id', 'group by app.audit_base_key(t.key), f.item_id');
select pg_temp.patch('app.audit_recurring_rows()'::regprocedure, $a$(f.status <> 'done' or f.is_repeat)$a$, $b$(f.status not in ('done', 'cancelled') or f.is_repeat)$b$);
-- editing a template keeps which items are only one restaurant's
select pg_temp.patch('public.save_audit_template(text,text,text,uuid,jsonb,boolean)'::regprocedure,
  $a$'retired', case when coalesce((x ->> 'retired')::boolean, false) then true end));$a$,
  $b$'retired', case when coalesce((x ->> 'retired')::boolean, false) then true end,
              'only', (select f ->> 'only' from jsonb_array_elements(t.fields) f where f ->> 'id' = iid)));$b$);
create or replace function public.copy_audit_template(p_template uuid, p_rid uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; k text; nid uuid;
begin
  if not coalesce(app.strong_session() and (app.is_owner() or app.is_group_hr()), false) then raise exception 'Only an owner or group HR copies audit templates' using errcode = '42501'; end if;
  select * into t from public.form_templates where id = p_template and kind = 'audit';
  if t.id is null then raise exception 'This audit is not set up for this restaurant'; end if;
  if not exists (select 1 from public.restaurants where id = p_rid and kind = 'restaurant' and active) then raise exception 'This restaurant is not on the list' using errcode = 'P0002'; end if;
  if exists (select 1 from public.form_templates x where x.kind = 'audit' and x.active and app.audit_base_key(x.key) = app.audit_base_key(t.key)
               and (x.restaurant_id is null or x.restaurant_id = p_rid)) then
    raise exception 'This restaurant already has this audit' using errcode = '23505';
  end if;
  k := left(app.audit_base_key(t.key), 31) || '_' || left(replace(p_rid::text, '-', ''), 8);
  insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields)
  values (k, 'audit', t.title, t.title_sr, p_rid,
          (select jsonb_agg(f - 'only' order by o) from jsonb_array_elements(t.fields) with ordinality x(f, o)
            where not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', p_rid::text) = p_rid::text))
  on conflict (key) do update set active = true, fields = excluded.fields, version = form_templates.version + 1, updated_at = now()
  returning id into nid;
  return nid;
end $$;
revoke all on function public.copy_audit_template(uuid, uuid) from public, anon;
grant execute on function public.copy_audit_template(uuid, uuid) to authenticated;

-- the shared kitchen audit keeps only what every kitchen has; the lower store and the named suppliers stay Bottega's
create or replace function app.split_kitchen_audit() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare b uuid;
begin
  select id into b from public.restaurants where code = 'BOTTEGA-GAL' or slug = 'bottega' limit 1;
  if b is null or exists (select 1 from public.form_templates t, jsonb_array_elements(t.fields) f where t.key = 'audit_kitchen' and f ? 'only') then return; end if;
  update public.form_templates t set version = t.version + 1, updated_at = now(), fields = (
      select jsonb_agg(case
               when f ->> 'id' = 'k77' then f || '{"label": "Pest control record", "label_sr": "Evidencija suzbijanja štetočina"}'::jsonb
               when f ->> 'id' in ('k65', 'k66', 'k67', 'k68', 'k69', 'k70', 'k71', 'k78', 'k79', 'k80', 'k81') then f || jsonb_build_object('only', b)
               else f end order by o)
        from jsonb_array_elements(t.fields) with ordinality x(f, o))
   where t.key = 'audit_kitchen' and t.restaurant_id is null;
end $$;
revoke all on function app.split_kitchen_audit() from public, anon, authenticated;
select app.split_kitchen_audit();


-- app 86 confirms the old privacy wording and opens photos without logging the open, which storage now refuses
create or replace function public.app_min_version() returns integer language sql stable as $$ select 87 $$;

commit;
