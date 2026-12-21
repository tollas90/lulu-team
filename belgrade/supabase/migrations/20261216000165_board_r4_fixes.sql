-- Fresh board round 4 fixes (21 Dec).
-- R1 Health privacy: sickness free text moves to request_notes (the person and group HR); at_work, doctor_note and the note
--    file are read through request_health(); doctor's-note photos only the person and group HR (Replace queues the old file);
--    change log and health certificates hidden from owners/CEO without group HR; neutral notifications.
--    Retention: doctor's notes are removed with the other identity and health copies one year after leaving.
-- R2 Injuries: details to the reporter, that restaurant's GM/managers and group HR; owners a count. Staff see open repairs,
--    titles only. A repair notifies the GM/managers and is in the inbox at once. Closed reports stay findable.
-- R3 Closed all day: owners told, no future dates, no clock-in, a day with money cannot be switched, the GM can undo.
-- R4 No-show over a clock-in needs an owner or group HR; the GM is told.

-- R5 "Done" on an hours request needs the hours to match, or a written answer.
-- R6 Raspored: time changes and swaps after publishing are listed and counted.
-- R7 Evidencija: over 40 h a week is shown once, on the week's real last worked day.
-- R8 Payroll rate periods split on pay and contract changes even with no hours.
-- R9 Files are no longer deleted by SQL: app.storage_delete_queue + a health row and a setup item.
-- R10 Owner float/clock link, group HR given by an update, 08:30 sales against the same restaurants' budgets.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000165'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000165 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- a typed decline reason stays in the app, never on the lock screen
do $$
declare def text := pg_get_functiondef('app.notify_request()'::regprocedure);
begin
  def := replace(def, $a$case when new.status = 'declined' and coalesce(new.decline_reason, '') <> '' then ': ' || new.decline_reason else '' end$a$,
                      $a$case when new.status = 'declined' then '. Open the app to see why' else '' end$a$);
  def := regexp_replace(def, '(odobren'' else ''odbijen'' end,\s+)case when new\.status = ''declined''[^\n]*else '''' end\),', '\1case when new.status = ''declined'' then ''. Otvori aplikaciju da vidiš zašto'' else '''' end),');
  execute def;
end $$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- R9 ----------------------------------------------------------------------------------------------------------------
create table if not exists app.storage_delete_queue (
  bucket text not null,
  path text not null,
  queued_at timestamptz not null default now(),
  primary key (bucket, path));
revoke all on app.storage_delete_queue from public, anon, authenticated;

create or replace function app.queue_delete(b text, p text) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into app.storage_delete_queue (bucket, path) select b, p where p is not null on conflict do nothing
$$;
revoke all on function app.queue_delete(text, text) from public, anon, authenticated;

create or replace function app.clean_clock_photos() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0;
begin
  perform app.queue_delete('clock-photos', c.in_photo) from public.clock_entries c where c.in_photo is not null and c.in_at < now() - interval '90 days';
  if to_regclass('storage.objects') is not null then
    insert into app.storage_delete_queue (bucket, path)
    select o.bucket_id, o.name from storage.objects o where o.bucket_id = 'clock-photos' and o.created_at < now() - interval '90 days'
    on conflict do nothing;
  end if;
  update public.clock_entries set in_photo = null where in_photo is not null and in_at < now() - interval '90 days';
  get diagnostics n = row_count;
  return n;
end $$;

do $$
declare def text;
begin
  def := pg_get_functiondef('app.clean_leavers()'::regprocedure);
  def := regexp_replace(def, 'if to_regclass\(''storage\.objects''\) is not null then\s+delete from storage\.objects.*?end if;\s+delete from public\.hr_documents',
    $r$perform app.queue_delete('hr-docs', d.file_path) from public.hr_documents d
       where d.person_id = any (ids1) and d.kind in ('id_card', 'bank', 'health', 'cv', 'certificate', 'permit');
    perform app.queue_delete('profile-photos', p.photo_path) from public.people p where p.id = any (ids1);
    perform app.queue_delete('clock-photos', c.in_photo) from public.clock_entries c where c.person_id = any (ids1) and c.in_photo is not null;
    update public.clock_entries set in_photo = null where person_id = any (ids1) and in_photo is not null;
    -- retention: doctor's-note photos go with the other health copies
    perform app.queue_delete('sick-notes', q.doctor_note_file) from public.requests q where q.person_id = any (ids1) and q.doctor_note_file is not null;
    alter table public.requests disable trigger user;
    update public.requests set doctor_note_file = null where person_id = any (ids1) and doctor_note_file is not null;
    alter table public.requests enable trigger user;
    if to_regclass('storage.objects') is not null then
      insert into app.storage_delete_queue (bucket, path)
      select o.bucket_id, o.name from storage.objects o
       where (o.bucket_id = 'profile-photos' and split_part(o.name, '/', 1) in (select unnest(ids1)::text))
          or (o.bucket_id in ('clock-photos', 'sick-notes') and split_part(o.name, '/', 2) in (select unnest(ids1)::text))
      on conflict do nothing;
    end if;
    delete from public.hr_documents$r$);
  def := regexp_replace(def, 'if to_regclass\(''storage\.objects''\) is not null then\s+delete from storage\.objects where bucket_id = ''clock-photos'' and created_at.*?end if;\s+update public\.clock_entries set in_photo = null where in_photo is not null and in_at < now\(\) - interval ''90 days'';',
    'np := app.clean_clock_photos();');
  def := replace(def, 'delete from public.person_checks where person_id = any (ids2);',
    'delete from public.person_checks where person_id = any (ids2);
    delete from public.request_notes n using public.requests q where q.id = n.request_id and q.person_id = any (ids2);');
  if def ~* 'delete from storage' then raise exception 'clean_leavers still deletes storage rows'; end if;
  execute def;
end $$;

select pg_temp.patch('public.remove_hr_document(uuid)'::regprocedure,
  $a$  begin
    perform set_config('storage.allow_delete_query', 'true', true);
    delete from storage.objects where bucket_id = 'hr-docs' and name = d.file_path;
  exception when others then
    raise notice 'File kept in storage (%).', sqlerrm;
  end;$a$, $a$  perform app.queue_delete('hr-docs', d.file_path);$a$);
do $$
declare def text := pg_get_functiondef('app.trim_audit_photos()'::regprocedure);
begin
  def := regexp_replace(def, 'perform set_config\(''storage\.allow_delete_query''[^;]*;\s+delete from storage\.objects o\s+where',
    'insert into app.storage_delete_queue (bucket, path) select o.bucket_id, o.name from storage.objects o
  where');
  def := replace(def, E'a.fix_photo = o.name)));', E'a.fix_photo = o.name)))\n  on conflict do nothing;');
  if def ~* 'delete from storage' or def !~ 'on conflict do nothing' then raise exception 'trim_audit_photos not patched'; end if;
  execute def;
end $$;

alter table public.group_settings add column if not exists storage_job_confirmed boolean not null default false;
select pg_temp.patch('app.health_check()'::regprocedure, '"check" := ''migrations'';',
  '"check" := ''file_queue'';
  select count(*)::int into n from app.storage_delete_queue;
  ok := null;
  detail_en := case when n = 0 then ''No files waiting for deletion'' else format(''%s files waiting for deletion: needs the Storage clean-up job'', n) end;
  detail_sr := case when n = 0 then ''Nema fajlova koji čekaju brisanje'' else format(''Fajlovi koji čekaju brisanje: %s. Potreban je posao za čišćenje skladišta'', n) end;
  return next;

  "check" := ''migrations'';');
select pg_temp.patch('public.setup_report()'::regprocedure, '(4, ''staging_confirmed'', g.staging_confirmed)',
  '(4, ''staging_confirmed'', g.staging_confirmed), (5, ''storage_job_confirmed'', g.storage_job_confirmed)');
select pg_temp.patch('public.set_setup_flag(text,boolean)'::regprocedure, '''staging_confirmed'')', '''staging_confirmed'', ''storage_job_confirmed'')');

-- R1 ----------------------------------------------------------------------------------------------------------------
create table if not exists public.request_notes (
  request_id uuid primary key references public.requests(id) on delete cascade deferrable initially deferred,
  note text not null);
alter table public.request_notes enable row level security;
alter table public.request_notes force row level security;
revoke all on public.request_notes from anon, authenticated;
grant select on public.request_notes to authenticated;
drop policy if exists request_notes_read on public.request_notes;
create policy request_notes_read on public.request_notes for select to authenticated
  using (app.is_hr_role() or exists (select 1 from public.requests q where q.id = request_id and q.person_id = app.me()));

create or replace function app.split_health_note() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind in ('sick', 'maternity') then
    if nullif(btrim(coalesce(new.note, '') || coalesce(new.decline_reason, '')), '') is not null and new.note is not null then
      insert into public.request_notes (request_id, note) values (new.id, left(new.note, 1000))
      on conflict (request_id) do update set note = left(concat_ws(' · ', public.request_notes.note, excluded.note), 1000)
        where public.request_notes.note is distinct from excluded.note;
    end if;
    new.note := null;
  end if;
  -- only a photo (or group HR, who saw the paper) makes the doctor's note "in"
  if new.kind = 'sick' and new.doctor_note and new.doctor_note_file is null and auth.uid() is not null and not app.is_hr_role()
     and (tg_op = 'INSERT' or not coalesce(old.doctor_note, false)) then
    new.doctor_note := false;
  end if;
  return new;
end $$;

select pg_temp.patch('public.hr_approve_request(uuid,text)'::regprocedure,
  'case when coalesce(note, '''') = '''' then trim(note_text) else note || '' · HR: '' || trim(note_text) end',
  'case when coalesce(note, '''') = '''' and not exists (select 1 from public.request_notes n where n.request_id = req) then trim(note_text) else concat_ws('' · '', nullif(note, ''''), ''HR: '' || trim(note_text)) end');

-- the note kept for putting an absence back after a last day is withdrawn
select pg_temp.patch('app.cut_leave_at_last_day()'::regprocedure, 'select new.id, r.id, r.end_date, r.status, r.note,',
  'select new.id, r.id, r.end_date, r.status, coalesce(r.note, (select n.note from public.request_notes n where n.request_id = r.id)),');
select pg_temp.patch('app.cut_leave_at_last_day()'::regprocedure, 'status = x.old_status, note = x.old_note where id = x.request_id;',
  'status = x.old_status, note = x.old_note where id = x.request_id;
      if x.kind in (''sick'', ''maternity'') then
        if x.old_note is null then delete from public.request_notes n where n.request_id = x.request_id;
        else update public.request_notes n set note = x.old_note where n.request_id = x.request_id; end if;
      end if;');

-- a late HR record in a locked week still counts its note
select pg_temp.patch('app.guard_requests()'::regprocedure, 'coalesce(trim(new.note), '''') <> ''''',
  '(coalesce(trim(new.note), '''') <> '''' or exists (select 1 from public.request_notes rn where rn.request_id = new.id))');

alter table public.requests disable trigger user;
insert into public.request_notes (request_id, note)
  select id, left(note, 1000) from public.requests where kind in ('sick', 'maternity') and nullif(btrim(note), '') is not null on conflict do nothing;
update public.requests set note = null where kind in ('sick', 'maternity') and note is not null;
alter table public.requests enable trigger user;
drop trigger if exists zz_health_split on public.requests;
create trigger zz_health_split before insert or update on public.requests for each row execute function app.split_health_note();

do $$ declare cols text; begin
  select string_agg(quote_ident(column_name), ', ') into cols from information_schema.columns
   where table_schema = 'public' and table_name = 'requests' and column_name not in ('doctor_note', 'at_work', 'doctor_note_file');
  execute 'revoke select on public.requests from authenticated, anon';
  execute format('grant select (%s) on public.requests to authenticated', cols);
end $$;

create or replace function app.gm_or_manager(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and ra.role::text in ('gm', 'manager', 'area_manager')
                   and (ra.restaurant_id = rid or ra.restaurant_id is null) and app.role_live(ra))
$$;
revoke all on function app.gm_or_manager(uuid) from public, anon;
grant execute on function app.gm_or_manager(uuid) to authenticated;

-- What the caller may see of an absence: the person and group HR all of it; a GM or manager only "note in or missing".
create or replace function public.request_health(ids uuid[])
returns table (id uuid, note text, doctor_note boolean, at_work boolean, doctor_note_file text)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.id, case when f.own then n.note end, q.doctor_note, case when f.own then q.at_work end, case when f.own then q.doctor_note_file end
    from public.requests q
    left join public.request_notes n on n.request_id = q.id
    cross join lateral (select q.person_id = app.me() or app.is_hr_role() as own) f
   where app.me() is not null and q.id = any (ids) and q.kind in ('sick', 'maternity') and (f.own or app.gm_or_manager(q.restaurant_id))
$$;
revoke all on function public.request_health(uuid[]) from public, anon;
grant execute on function public.request_health(uuid[]) to authenticated;

select pg_temp.patch('public.my_data()'::regprocedure, '''note'', q.note, ''reason'', q.reason',
  '''note'', coalesce(q.note, (select n.note from public.request_notes n where n.request_id = q.id)), ''reason'', q.reason');

create or replace function public.sick_notes_missing(rid uuid, p_month date)
returns table (person_id uuid, spells integer)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.person_id, count(*)::int from public.requests q
   where (app.is_hr_role() or app.gm_or_manager(rid))
     and q.restaurant_id = rid and q.kind = 'sick' and q.status = 'approved' and not coalesce(q.doctor_note, false)
     and q.start_date <= (date_trunc('month', p_month) + interval '1 month - 1 day')::date and q.end_date >= date_trunc('month', p_month)::date
   group by q.person_id
$$;

create or replace function public.set_doctor_note_file(req uuid, path text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if not coalesce(r.person_id = app.me() or app.is_hr_role(), false) then
    raise exception 'Only the person or group HR adds the doctor''s note' using errcode = '42501';
  end if;
  if path not like r.restaurant_id::text || '/' || r.person_id::text || '/%' or not app.storage_has('sick-notes', path) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  if r.doctor_note_file is distinct from path then perform app.queue_delete('sick-notes', r.doctor_note_file); end if;
  update public.requests set doctor_note_file = path, doctor_note = true where id = req;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'doctor_note', req::text || ':' || extract(epoch from now())::bigint,
         'Document added', 'A document was added to an absence. Open the person''s page.',
         'Dodat dokument', 'Dodat je dokument uz odsustvo. Otvori stranu zaposlenog.', '#/person?id=' || r.person_id
    from public.role_assignments ra where ra.role::text = 'group_hr' and app.role_live(ra) and ra.person_id <> app.me() and r.person_id = app.me()
  on conflict do nothing;
end $$;

do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists sick_notes_read on storage.objects';
    execute 'drop policy if exists sick_notes_add on storage.objects';
    execute $p$create policy sick_notes_read on storage.objects for select to authenticated
      using (bucket_id = 'sick-notes' and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.is_hr_role()))$p$;
    execute $p$create policy sick_notes_add on storage.objects for insert to authenticated
      with check (bucket_id = 'sick-notes' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.is_hr_role()))$p$;
  end if;
end $$;

-- health certificates: the CEO as well as owners (without group HR)
drop policy if exists read_checks on public.person_checks;
create policy read_checks on public.person_checks for select to authenticated
  using (person_id = app.me()
         or exists (select 1 from public.people p where p.id = person_checks.person_id and app.can(p.restaurant_id, 'hr_records', 1)
                    and (not app.health_item(person_checks.item) or app.is_hr_role() or app.gm_or_manager(p.restaurant_id)
                         or not app.has_role(null::uuid, array['owner'::app_role, 'ceo'::app_role]))));

create or replace function app.audit_is_health(t text, rid text, o jsonb, n jsonb) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select case t
    when 'person_checks' then app.health_item(coalesce(n ->> 'item', o ->> 'item'))
    when 'requests' then coalesce(n ->> 'kind', o ->> 'kind', (select q.kind from public.requests q where q.id = app.try_uuid(rid))) in ('sick', 'maternity')
    when 'hr_documents' then coalesce(n ->> 'kind', o ->> 'kind', (select d.kind from public.hr_documents d where d.id = app.try_uuid(rid))) = 'health'
    when 'ops_issues' then coalesce((select i.injury from public.ops_issues i where i.id = app.try_uuid(rid)), coalesce((o ->> 'injury')::boolean, false))
    else false end
$$;
revoke all on function app.audit_is_health(text, text, jsonb, jsonb) from public, anon;
grant execute on function app.audit_is_health(text, text, jsonb, jsonb) to authenticated;
drop policy if exists audit_read on public.audit_log;
create policy audit_read on public.audit_log for select to authenticated
  using (app.has_role(null::uuid, array['owner'::app_role, 'group_hr'::app_role])
         and (app.is_hr_role() or not app.audit_is_health(table_name, row_id, old_row, new_row)));

-- neutral wording: no sickness word and no typed reason in messages
do $$
declare def text := pg_get_functiondef('public.correct_request(uuid,date,date,boolean,text)'::regprocedure); a int; b int;
begin
  a := position('  if q.kind in (''sick'', ''maternity'') then
    insert into public.notifications' in def);
  b := position('  insert into public.audit_log' in def);
  if a = 0 or b <= a then raise exception 'patch: correct_request'; end if;
  def := left(def, a - 1) || $r$  if q.kind in ('sick', 'maternity') then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (q.person_id, 'absence_corrected', q.id::text || ':' || extract(epoch from now())::bigint,
            'An absence record changed', 'An absence record changed. Open the app.',
            'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/leave')
    on conflict do nothing;
  end if;
  if shorter then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', q.id::text || ':hr:' || extract(epoch from now())::bigint,
           'An absence record changed', 'An absence record changed. Open the app.',
           'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/person?id=' || q.person_id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
    on conflict do nothing;
  end if;
$r$ || substr(def, b);
  execute def;
  def := pg_get_functiondef('public.end_absence_early(uuid,date)'::regprocedure);
  a := position('  insert into public.notifications' in def);
  b := position(E'end $function$' in def);
  if a = 0 or b <= a then raise exception 'patch: end_absence_early'; end if;
  def := left(def, a - 1) || $r$  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'absence_ended', q.id::text, 'An absence record changed', 'An absence record changed. Open the app.',
         'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/person?id=' || q.person_id
    from public.role_assignments ra
   where ((ra.restaurant_id = home and ra.role = 'gm') or (ra.restaurant_id is null and ra.role::text = 'group_hr'))
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
  on conflict do nothing;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (q.person_id, 'absence_ended', q.id::text || ':me', 'An absence record changed', 'An absence record changed. Open the app.',
          'Promenjen zapis o odsustvu', 'Promenjen je zapis o odsustvu. Otvori aplikaciju.', '#/leave')
  on conflict do nothing;
$r$ || substr(def, b);
  execute def;
  def := pg_get_functiondef('public.ask_hours_fix(date,text,time without time zone,time without time zone,uuid)'::regprocedure);
  def := replace(def, $a$format('%s asks you to fix the hours of %s: %s', nm, to_char(d, 'DD.MM.YYYY'), left(btrim(p_note), 200))$a$,
                      $a$format('%s asks you to fix the hours of %s.', nm, to_char(d, 'DD.MM.YYYY'))$a$);
  def := replace(def, $a$format('%s traži da popraviš sate za %s: %s', nm, to_char(d, 'DD.MM.YYYY'), left(btrim(p_note), 200))$a$,
                      $a$format('%s traži da popraviš sate za %s.', nm, to_char(d, 'DD.MM.YYYY'))$a$);
  if def ~ 'left\(btrim\(p_note\), 200\)' then raise exception 'patch: ask_hours_fix'; end if;
  execute def;
  def := pg_get_functiondef('public.answer_hours_fix(uuid,boolean,text)'::regprocedure);
  def := replace(def, $a$|| coalesce(' ' || why, '')
         else format('Your request for %s was declined: %s', day, why) end$a$, $a$
         else format('Your request for %s was declined. Open My hours to read why.', day) end$a$);
  def := replace(def, $a$|| coalesce(' ' || why, '')
         else format('Tvoj zahtev za %s je odbijen: %s', day, why) end$a$, $a$
         else format('Tvoj zahtev za %s je odbijen. Razlog vidiš u Mojim satima.', day) end$a$);
  if def ~ 'coalesce\('' '' \|\| why' then raise exception 'patch: answer_hours_fix'; end if;
  execute def;
end $$;

-- R5 "Done" means the hours were dealt with
select pg_temp.patch('public.answer_hours_fix(uuid,boolean,text)'::regprocedure,
  'if not ok and why is null then',
  'if ok and why is null and not exists (select 1 from public.hours h where h.person_id = f.person_id and h.work_date = f.work_date
        and h.restaurant_id = f.restaurant_id and not h.no_show
        and (f.suggested_start is null or h.start_at::time = f.suggested_start)
        and (f.suggested_end is null or h.end_at::time = f.suggested_end)
        and (coalesce(f.suggested_start, f.suggested_end) is not null or exists (select 1 from public.audit_log a
              where a.table_name = ''hours'' and a.row_id = h.id::text and a.at >= f.created_at))) then
    raise exception ''Save the corrected hours first, or write an answer'' using errcode = ''23514'';
  end if;
  if not ok and why is null then');

-- R2 ----------------------------------------------------------------------------------------------------------------
create or replace function app.sees_issue(rid uuid, st text, hurt boolean, by_ uuid, k text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select auth.uid() is not null and coalesce(by_ = app.me()
    or case when hurt then app.is_hr_role() or app.gm_or_manager(rid)
            else app.manages(rid) or app.can(rid, 'control_centre', 1) or (st = 'open' and k = 'maintenance' and (app.is_member(rid) or app.on_shift(rid))) end, false)
$$;
revoke all on function app.sees_issue(uuid, text, boolean, uuid, text) from public, anon;
grant execute on function app.sees_issue(uuid, text, boolean, uuid, text) to authenticated;
drop policy if exists ops_issues_sel on public.ops_issues;
create policy ops_issues_sel on public.ops_issues for select to authenticated using (app.sees_issue(restaurant_id, status, injury, created_by, kind));
-- the typed details are read only through issues_list(), which leaves them out for staff
revoke select on public.ops_issues from authenticated, anon;
grant select (id, restaurant_id, kind, title, injury, status, created_by, created_at, closed_by, closed_at) on public.ops_issues to authenticated;

create or replace function app.issue_json(i public.ops_issues) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind, 'title', i.title, 'detail', case when f.full_ then i.detail end, 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'by', (select full_name from public.people where id = i.created_by), 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ then i.closed_note end)
  from (select coalesce(i.created_by = app.me() or app.manages(i.restaurant_id) or app.can(i.restaurant_id, 'control_centre', 1)
                        or app.is_hr_role() or app.gm_or_manager(i.restaurant_id), false) as full_) f
$$;
revoke all on function app.issue_json(public.ops_issues) from public, anon, authenticated;

create or replace function public.issues_list() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'places', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'manager', app.manages(r.id)) order by r.name), '[]'::jsonb)
       from public.restaurants r where app.me() is not null and r.active and not app.is_head_office(r.id)
        and (app.manages(r.id) or app.is_member(r.id) or app.on_shift(r.id))),
    'injuries_hidden', (select coalesce(jsonb_object_agg(x.restaurant_id, x.n), '{}'::jsonb) from (
       select i.restaurant_id, count(*) n from public.ops_issues i
        where i.status = 'open' and i.injury and app.has_role(null::uuid, array['owner'::app_role, 'ceo'::app_role])
          and not app.sees_issue(i.restaurant_id, i.status, true, i.created_by, i.kind) group by 1) x),
    'issues', (select coalesce(jsonb_agg(app.issue_json(i) order by i.created_at desc), '[]'::jsonb) from public.ops_issues i
      where (i.status = 'open' or i.injury or i.closed_at > now() - interval '60 days')
        and app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind)))
$$;

create or replace function public.issues_closed(p_rid uuid, p_offset int default 0) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.issue_json(x) order by x.closed_at desc, x.id), '[]'::jsonb) from (
    select i.* from public.ops_issues i
     where i.restaurant_id = p_rid and i.status = 'done' and app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind)
     order by i.closed_at desc, i.id offset greatest(coalesce(p_offset, 0), 0) limit 51) x
$$;
revoke all on function public.issues_closed(uuid, int) from public, anon;
grant execute on function public.issues_closed(uuid, int) to authenticated;

create or replace function public.report_issue(p_rid uuid, p_kind text, p_title text, p_detail text default null, p_injury boolean default false) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare iid uuid; hurt boolean := coalesce(p_injury, false) and p_kind = 'incident'; ttl text := left(btrim(coalesce(p_title, '')), 120); rn text;
begin
  if app.me() is null or p_rid is null or app.is_head_office(p_rid) or not (app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid)) then
    raise exception 'You do not work at this restaurant' using errcode = '42501';
  end if;
  if p_kind not in ('incident', 'maintenance') then raise exception 'Pick incident or repair'; end if;
  if length(ttl) < 2 then raise exception 'Say what happened' using errcode = '23514'; end if;
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, created_by)
  values (p_rid, p_kind, ttl, nullif(left(btrim(coalesce(p_detail, '')), 2000), ''), hurt, app.me()) returning id into iid;
  select name into rn from public.restaurants where id = p_rid;
  -- nothing typed goes to a lock screen
  perform app.notify(x.person_id, case when p_kind = 'incident' then 'incident' else 'repair' end, iid::text,
      case when hurt then 'Injury reported' when p_kind = 'incident' then 'New incident' else 'Something is broken' end, rn || ': open the app to see it',
      case when hurt then 'Prijavljena povreda' when p_kind = 'incident' then 'Novi incident' else 'Nešto je pokvareno' end, rn || ': otvori aplikaciju da vidiš',
      '#/issues?r=' || p_rid)
    from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra) and ra.person_id <> app.me()
           and ((ra.role::text in ('gm', 'manager') and ra.restaurant_id = p_rid) or (hurt and ra.role::text in ('owner', 'group_hr')))) x;
  return iid;
end $$;

select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure, 'i.day < bd - 3 and i.day >= bd - 10', 'i.day >= bd - 10');

-- R3 ----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.guard_closed_day()'::regprocedure,
  '  if coalesce(new.net_sales, 0) <> 0 or',
  '  if tg_op = ''UPDATE'' and not old.closed_all_day and (coalesce(old.net_sales, 0) <> 0 or coalesce(old.gross_sales, 0) <> 0
       or coalesce(old.card_payments, 0) <> 0 or coalesce(old.other_payments, 0) <> 0 or coalesce(old.cash_tips, 0) <> 0
       or coalesce(old.card_tips, 0) <> 0 or coalesce(old.paid_outs, 0) <> 0 or coalesce(old.cash_expected, 0) <> 0) then
    raise exception ''This day has sales or money recorded, so it cannot be marked closed all day'' using errcode = ''23514'';
  end if;
  if coalesce(new.net_sales, 0) <> 0 or');

select pg_temp.patch('app.guard_closed_day()'::regprocedure, '  new.float_amount :=',
  '  if new.business_date > app.business_day() then
    raise exception ''A day that has not happened yet cannot be marked closed'' using errcode = ''23514'';
  end if;
  new.float_amount :=');

create or replace function app.notify_closed_day(c public.daily_closes, what text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; who text := coalesce((select full_name from public.people where id = app.me()), 'System'); d text := to_char(c.business_date, 'DD.MM.YYYY');
begin
  select name into rn from public.restaurants where id = c.restaurant_id;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'closed_day', c.id::text || ':' || what || ':' || extract(epoch from clock_timestamp())::bigint,
         case when what = 'undo' then 'Closed all day undone' else 'Closed all day' end,
         format(case when what = 'undo' then '%s: %s removed "closed all day" for %s.' else '%s: %s marked %s as closed all day.' end, rn, who, d),
         case when what = 'undo' then 'Poništeno "zatvoreno ceo dan"' else 'Zatvoreno ceo dan' end,
         format(case when what = 'undo' then '%s: %s je poništio/la "zatvoreno ceo dan" za %s.' else '%s: %s je označio/la da je %s bilo zatvoreno ceo dan.' end, rn, who, d),
         '#/cc/cash?r=' || c.restaurant_id
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text = 'owner' and app.role_live(ra) and ra.person_id is distinct from app.me()
  on conflict do nothing;
end $$;
revoke all on function app.notify_closed_day(public.daily_closes, text) from public, anon, authenticated;
create or replace function app.closed_day_told() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.closed_all_day and (tg_op = 'INSERT' or not old.closed_all_day) then perform app.notify_closed_day(new, 'set'); end if;
  return null;
end $$;
drop trigger if exists zz_closed_day_told on public.daily_closes;
create trigger zz_closed_day_told after insert or update on public.daily_closes for each row execute function app.closed_day_told();

create or replace function public.undo_closed_day(p_close uuid, why text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.daily_closes;
begin
  select * into c from public.daily_closes where id = p_close for update;
  if c.id is null or not c.closed_all_day then raise exception 'This day is not marked closed all day' using errcode = '22023'; end if;
  if not coalesce(app.is_owner() or app.my_rank(c.restaurant_id) >= app.role_rank('gm'), false) then
    raise exception 'Only the GM or an owner can undo this' using errcode = '42501';
  end if;
  if length(btrim(coalesce(why, ''))) < 3 then raise exception 'Say why you undo it' using errcode = '23514'; end if;
  if not app.is_owner() and app.business_day() > greatest(c.business_date, (c.closed_at at time zone 'Europe/Belgrade' - interval '6 hours')::date) + 1 then
    raise exception 'Too late to undo here. Ask an owner' using errcode = '23514';
  end if;
  if app.week_locked(c.restaurant_id, c.business_date) then raise exception 'That week is locked' using errcode = '23514'; end if;
  perform app.notify_closed_day(c, 'undo');
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'daily_closes', c.id::text, 'UNDO CLOSED', to_jsonb(c), jsonb_build_object('reason', btrim(why)));
  delete from public.daily_closes where id = p_close;
end $$;
revoke all on function public.undo_closed_day(uuid, text) from public, anon;
grant execute on function public.undo_closed_day(uuid, text) to authenticated;

create or replace function app.no_clock_when_closed() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null and exists (select 1 from public.daily_closes c where c.restaurant_id = new.restaurant_id
       and c.business_date = new.work_date and c.closed_all_day) then
    raise exception 'The restaurant is marked closed all day. Ask the GM to undo that first' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists guard_closed_clock on public.clock_entries;
create trigger guard_closed_clock before insert on public.clock_entries for each row execute function app.no_clock_when_closed();

-- R4 ----------------------------------------------------------------------------------------------------------------
create or replace function app.guard_no_show() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare clocked boolean;
begin
  if auth.uid() is null or not coalesce(new.no_show, false) or coalesce(old.no_show, false) then return new; end if;
  clocked := exists (select 1 from public.clock_entries c where c.person_id = new.person_id and c.work_date = new.work_date);
  if clocked and not coalesce(app.is_owner() or app.is_group_hr(), false) then
    raise exception 'They clocked in that day, so this is not a no-show. Ask an owner or group HR' using errcode = '42501';
  end if;
  if clocked or old.confirmed_by is not null then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'no_show', new.id::text || ':' || extract(epoch from now())::bigint,
           'Hours marked as no-show', format('%s marked a day of %s as no-show (%s).', coalesce((select full_name from public.people where id = app.me()), 'Someone'),
             (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Sati označeni kao nedolazak', format('%s je označio/la nedolazak za %s (%s).', coalesce((select full_name from public.people where id = app.me()), 'Neko'),
             (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/end?r=' || new.restaurant_id || '&d=' || new.work_date || '&at=hours'
      from public.role_assignments ra
     where ra.restaurant_id = new.restaurant_id and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id is distinct from app.me()
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists guard_hours_noshow on public.hours;
create trigger guard_hours_noshow before update on public.hours for each row execute function app.guard_no_show();

-- R6 ----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.audit()'::regprocedure, '''month'', ''day'') and o -> k',
  '''month'', ''day'') and not (tg_table_name = ''shifts'' and k in (''work_date'', ''start_at'', ''end_at'')) and o -> k');
-- the day of a changed shift: from the log row, the shift itself, or (older rows of a deleted shift) its delete record
create or replace function app.shift_field(row_id_ text, o jsonb, n jsonb, f text) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(n ->> f, o ->> f,
    (select to_jsonb(s) ->> f from public.shifts s where s.id::text = row_id_),
    (select d.old_row ->> f from public.audit_log d where d.table_name = 'shifts' and d.row_id = row_id_ and d.action = 'DELETE' limit 1))
$$;
revoke all on function app.shift_field(text, jsonb, jsonb, text) from public, anon, authenticated;
select pg_temp.patch('public.raspored(uuid,date)'::regprocedure,
  'coalesce(a.new_row ->> ''work_date'', a.old_row ->> ''work_date'')::date between',
  'app.shift_field(a.row_id, a.old_row, a.new_row, ''work_date'')::date between');
create or replace function public.rota_changes(rid uuid, p_week date)
returns table (at timestamptz, who text, action text, person text, work_date date, was text, now_is text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare w public.rota_weeks;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select * into w from public.rota_weeks x where x.restaurant_id = rid and x.week_start = p_week;
  if w.published_at is null then return; end if;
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
   where a.table_name = 'shifts' and a.at > w.published_at
     and coalesce(a.new_row ->> 'restaurant_id', a.old_row ->> 'restaurant_id') = rid::text
     and app.shift_field(a.row_id, a.old_row, a.new_row, 'work_date')::date between w.week_start and w.week_start + 6
   order by a.at;
end $$;

-- R7 ----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure, 'select h.person_id, h.work_date, h.start_at, h.end_at,',
  'select h.id, h.person_id, h.work_date, h.start_at, h.end_at,');
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure, 'dsum as (',
  'wlast as (select distinct on (a.person_id, date_trunc(''week'', a.work_date)) a.id from allh a
             order by a.person_id, date_trunc(''week'', a.work_date), a.work_date desc, a.start_at desc, a.id desc),
  dsum as (');
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure, 'case when hx.rn_wlast = 1 and ws.s > 40',
  'case when hx.id in (select wlast.id from wlast) and ws.s > 40');
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure, 'case when hx.rn_wlast = 1 then round(ws.s, 2) end',
  'case when hx.id in (select wlast.id from wlast) then round(ws.s, 2) end');
select pg_temp.patch('public.evidencija(uuid,date)'::regprocedure, 'nullif(trim(coalesce(q.reason, '''')), '''')',
  'case when q.kind not in (''sick'', ''maternity'') then nullif(trim(coalesce(q.reason, '''')), '''') end');

-- the hand-typed list is read in pages: a stable order
select pg_temp.patch('public.hand_hours(date,date)'::regprocedure, 'order by r.name, h.work_date, p.full_name', 'order by r.name, h.work_date, p.full_name, h.id');

-- R8 ----------------------------------------------------------------------------------------------------------------
drop function if exists public.payroll_rate_periods(uuid, date);
drop function if exists app.payroll_rate_periods_live(uuid, date) cascade;
create function app.payroll_rate_periods_live(rid uuid, m0 date)
returns table (person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, week_hours numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with m as (select (m0 + interval '1 month - 1 day')::date as m1),
  ppl as (select distinct x.person_id from app.payroll_month_live(rid, m0) x),
  cuts as (
    select ppl.person_id, m0 as d from ppl
    union select r.person_id, r.effective_from from public.pay_rates r, m where r.status = 'approved' and r.effective_from > m0 and r.effective_from <= m.m1 and r.person_id in (select ppl.person_id from ppl)
    union select t.person_id, t.valid_until + 1 from public.contract_terms t, m where t.valid_until >= m0 and t.valid_until < m.m1 and t.person_id in (select ppl.person_id from ppl)),
  seg as (select c.person_id, c.d as f, coalesce(lead(c.d) over (partition by c.person_id order by c.d) - 1, m.m1) as t from cuts c, m),
  h as (select h.person_id, h.work_date, h.hours, h.night_hours from app.hour_rows(array[rid], m0, (select m1 from m)) h where h.home = rid),
  v as (
    select s.person_id, s.f, s.t, r.hourly_rate as hr, r.monthly_gross as mg, app.wh_on(s.person_id, s.f, p.week_hours) as wh,
           coalesce((select sum(h.hours) from h where h.person_id = s.person_id and h.work_date between s.f and s.t), 0) as hours,
           coalesce((select sum(h.night_hours) from h where h.person_id = s.person_id and h.work_date between s.f and s.t), 0) as night
      from seg s join public.people p on p.id = s.person_id
      left join lateral app.rate_on(s.person_id, s.f) r on true),
  g as (select v.*, row_number() over (partition by v.person_id order by v.f) - row_number() over (partition by v.person_id, v.hr, v.mg, v.wh order by v.f) as grp
          from v where v.hr is not null or v.mg is not null or v.hours > 0),
  pp as (select g.person_id, min(g.f) f, max(g.t) t, g.hr, g.mg, g.wh, sum(g.hours) hours, sum(g.night) night from g group by g.person_id, g.hr, g.mg, g.wh, g.grp)
  select pp.person_id, pp.f, pp.t, pp.hr, pp.mg, round(pp.hours, 2), round(pp.night, 2), pp.wh from pp
   where pp.person_id in (select pp.person_id from pp group by pp.person_id having count(*) > 1)
   order by pp.person_id, pp.f
$$;
create function public.payroll_rate_periods(rid uuid, p_month date)
returns table (person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, week_hours numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_owner() or app.is_group_hr()) then
    raise exception 'No access to payroll here' using errcode = '42501';
  end if;
  select s.periods_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  if snap is not null then
    return query select (e ->> 'person_id')::uuid, (e ->> 'period_from')::date, (e ->> 'period_to')::date, (e ->> 'hourly_rate')::numeric,
                        (e ->> 'monthly_gross')::numeric, (e ->> 'hours')::numeric, (e ->> 'night_hours')::numeric, (e ->> 'week_hours')::numeric
                   from jsonb_array_elements(snap) e;
  else
    return query select * from app.payroll_rate_periods_live(rid, m0);
  end if;
end $$;
revoke all on function public.payroll_rate_periods(uuid, date) from public, anon;
grant execute on function public.payroll_rate_periods(uuid, date) to authenticated;

-- R10 ---------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.notify_restaurant_controls()'::regprocedure, '''#/cash?r=''', '''#/cc/cash?r=''');
update public.notifications set url = replace(url, '#/cash?', '#/cc/cash?') where url like '#/cash?%';

select pg_temp.patch('app.notify_group_hr_grant()'::regprocedure,
  'if new.role::text <> ''group_hr'' or new.restaurant_id is not null then return new; end if;',
  'if new.role::text <> ''group_hr'' or new.restaurant_id is not null then return new; end if;
  if tg_op = ''UPDATE'' then
    if old.role::text = ''group_hr'' and old.restaurant_id is null and old.person_id = new.person_id
       and (old.valid_until is null or old.valid_until >= current_date) then return new; end if;
    -- a reason left over from the old role does not count
    if auth.uid() is not null and new.reason is not distinct from old.reason then new.reason := null; end if;
  end if;');
drop trigger if exists zz_notify_group_hr_grant on public.role_assignments;
create trigger zz_notify_group_hr_grant after insert or update on public.role_assignments for each row execute function app.notify_group_hr_grant();

-- 08:30: the percentage compares the restaurants that have a budget with their own budget
select pg_temp.patch('app.morning_brief_push(boolean)'::regprocedure, 'n_rest int; n_closed int;', 'n_rest int; n_closed int; n_bud int; s_bud numeric; of_en text; of_sr text;');
select pg_temp.patch('app.morning_brief_push(boolean)'::regprocedure, '  t_en := ''Morning brief, ''',
  '  select count(*), coalesce(sum(c.net_sales), 0) into n_bud, s_bud from public.daily_closes c
    where c.business_date = y and not c.closed_all_day and not app.is_head_office(c.restaurant_id)
      and exists (select 1 from public.restaurant_budgets b where b.restaurant_id = c.restaurant_id and b.month = date_trunc(''month'', y)::date and b.sales_budget > 0);
  of_en := case when n_bud < n_closed then format(''%s of %s: '', n_bud, n_closed) else '''' end;
  of_sr := case when n_bud < n_closed then format(''%s od %s: '', n_bud, n_closed) else '''' end;
  t_en := ''Morning brief, ''');
select pg_temp.patch('app.morning_brief_push(boolean)'::regprocedure,
  '''+'' else '''' end || round((sales / budget - 1) * 100) || ''% vs budget)''', '''+'' else '''' end || round((s_bud / budget - 1) * 100) || ''% vs budget)''');
select pg_temp.patch('app.morning_brief_push(boolean)'::regprocedure,
  'case when budget > 0 then '' ('' || case when sales >= budget then ''+'' else '''' end || round((s_bud / budget - 1) * 100) || ''% vs budget)''',
  'case when budget > 0 then '' ('' || of_en || case when s_bud >= budget then ''+'' else '''' end || round((s_bud / budget - 1) * 100) || ''% vs budget)''');
select pg_temp.patch('app.morning_brief_push(boolean)'::regprocedure,
  'case when budget > 0 then '' ('' || case when sales >= budget then ''+'' else '''' end || round((sales / budget - 1) * 100) || ''% u odnosu na budžet)''',
  'case when budget > 0 then '' ('' || of_sr || case when s_bud >= budget then ''+'' else '''' end || round((s_bud / budget - 1) * 100) || ''% u odnosu na budžet)''');

commit;
