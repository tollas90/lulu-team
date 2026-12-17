-- HR phase 4: Bottega's three scored audits (Kitchen, Bar, Pastry) on the forms engine, replacing Bitreport.
-- * Items, sections and points as in Bottega's Bitreport checklists (December 2026).
-- * Answers: Yes (full points), Partly (half), No (0), Not applicable (left out of the maximum).
--   A "No" on a critical item (out-of-use label) makes its whole section 0, as Bitreport's "critical fail".
-- * Every Partly or No becomes a fix on Today for the restaurant's managers until someone marks it fixed.
-- * Scores feed Ranking. Photos are optional: fail and fix photos kept 3 years, pass photos 90 days.
-- * Two weeks side by side with Bitreport (decision 8). No cross-site audits (decision 9).
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000109'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000109 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- Forms are written only through the functions below (default privileges had granted more).
revoke insert, update, delete, truncate, references, trigger on public.form_entries from authenticated;
revoke delete, truncate, references, trigger on public.form_templates from authenticated;

alter table public.form_entries add column if not exists kind text not null default 'hr' check (kind in ('hr', 'audit'));
alter table public.form_entries add column if not exists sections jsonb;          -- audits: [{name, earned, max}]
alter table public.form_entries add column if not exists started_by uuid references public.people(id);
create index if not exists form_entries_audit_done on public.form_entries (restaurant_id, filled_at) where kind = 'audit' and status = 'done';

-- Audits (open or done) are seen by the restaurant's managers too, not only HR.
drop policy if exists form_entries_sel_audit on public.form_entries;
create policy form_entries_sel_audit on public.form_entries for select to authenticated
  using (kind = 'audit' and (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1)));

create table if not exists public.audit_fixes (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null references public.form_entries(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  item_id text not null,
  section text,
  label text not null,
  answer text not null check (answer in ('partly', 'no')),
  note text,
  photo text,
  status text not null default 'open' check (status in ('open', 'done')),
  fix_note text check (length(fix_note) <= 500),
  fix_photo text,
  fixed_by uuid references public.people(id),
  fixed_at timestamptz,
  created_at timestamptz not null default now(),
  unique (entry_id, item_id)
);
create index if not exists audit_fixes_open on public.audit_fixes (restaurant_id) where status = 'open';
alter table public.audit_fixes enable row level security;
alter table public.audit_fixes force row level security;
create policy audit_fixes_sel on public.audit_fixes for select to authenticated
  using (app.can(restaurant_id, 'rota_edit', 2) or app.can(restaurant_id, 'control_centre', 1) or app.can(restaurant_id, 'hr_records', 2));
revoke all on public.audit_fixes from anon, authenticated;
grant select on public.audit_fixes to authenticated;   -- written only through save_form() and fix_audit_item()
drop trigger if exists audit on public.audit_fixes;
create trigger audit after insert or delete or update on public.audit_fixes for each row execute function app.audit();

-- Fill in or finish a form. Required questions must be answered to finish; only known question ids are kept.
-- Audit items ('check') are always required; each may carry a note (<id>_note) and a photo (<id>_photo).
create or replace function public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; missing text[] := '{}';
        secs jsonb; sc numeric;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (fld ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(fld ->> 'id', v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (fld ->> 'id' || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_note', x);
      end if;
      x := ans ->> (fld ->> 'id' || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_photo', x);
      end if;
    end if;
  end loop;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  -- Score: per section, Yes = full points, Partly = half, No = 0, Not applicable left out; a critical No zeroes the section.
  if exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    with items as (
      select f ->> 'section' as sec, ord, (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit, clean ->> (f ->> 'id') as a
      from jsonb_array_elements(e.fields) with ordinality t(f, ord) where f ->> 'type' = 'check'),
    s as (
      select sec, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx,
             case when bool_or(crit and a = 'no') then 0
                  else sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end) end as earned
      from items group by sec)
    select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o),
           round(100 * sum(earned) / nullif(sum(mx), 0), 1)
      into secs, sc from s;
  end if;
  update public.form_entries
     set answers = clean, sections = secs, score = sc,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a fix on Today; a corrected answer closes or reopens it.
  if finish and e.kind = 'audit' then
    delete from public.audit_fixes a where a.entry_id = entry and a.status = 'open'
      and coalesce(clean ->> a.item_id, '') not in ('partly', 'no');
    insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo)
    select entry, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', clean ->> (f ->> 'id'),
           clean ->> (f ->> 'id' || '_note'), clean ->> (f ->> 'id' || '_photo')
    from jsonb_array_elements(e.fields) f
    where f ->> 'type' = 'check' and clean ->> (f ->> 'id') in ('partly', 'no')
    on conflict (entry_id, item_id) do update set answer = excluded.answer, note = excluded.note, photo = excluded.photo
      where audit_fixes.status = 'open';
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', sc);
end $$;
revoke all on function public.save_form(uuid, jsonb, boolean) from public, anon;
grant execute on function public.save_form(uuid, jsonb, boolean) to authenticated;

-- Start an audit (or carry on with the one already open for that checklist).
create or replace function public.start_audit(tkey text, rid uuid) returns uuid
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare t public.form_templates; eid uuid;
begin
  if not app.can(rid, 'rota_edit', 2) then raise exception 'Only the restaurant''s managers do audits' using errcode = '42501'; end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid);
  if t.id is null then raise exception 'This audit is not set up for this restaurant'; end if;
  select id into eid from public.form_entries where template_id = t.id and restaurant_id = rid and status = 'open' order by created_at desc limit 1;
  if eid is not null then return eid; end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
  values (t.id, t.version, t.fields, rid, to_char(now() at time zone 'Europe/Belgrade', 'YYYY-MM-DD HH24:MI:SS'),
          (now() at time zone 'Europe/Belgrade')::date, 'audit', app.me())
  returning id into eid;
  return eid;
end $$;
revoke all on function public.start_audit(text, uuid) from public, anon;
grant execute on function public.start_audit(text, uuid) to authenticated;

-- Drop an audit started by mistake (only while open, nothing kept).
create or replace function public.discard_audit(entry uuid) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  delete from public.form_entries where id = entry and kind = 'audit' and status = 'open' and app.can(restaurant_id, 'rota_edit', 2);
  if not found then raise exception 'Only an open audit of your restaurant can be discarded' using errcode = '42501'; end if;
end $$;
revoke all on function public.discard_audit(uuid) from public, anon;
grant execute on function public.discard_audit(uuid) to authenticated;

-- Mark a fix done, with an optional note and photo.
create or replace function public.fix_audit_item(fix uuid, note_text text default null, photo_path text default null) returns void
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare a public.audit_fixes;
begin
  select * into a from public.audit_fixes where id = fix for update;
  if a.id is null or not app.can(a.restaurant_id, 'rota_edit', 2) then raise exception 'You cannot change this fix' using errcode = '42501'; end if;
  if a.status = 'done' then return; end if;
  if coalesce(photo_path, '') <> '' and photo_path !~ ('^' || a.restaurant_id || '/' || a.entry_id || '/[a-z0-9_]+-[0-9]+\.jpg$') then
    raise exception 'That photo does not belong to this audit';
  end if;
  update public.audit_fixes set status = 'done', fixed_by = app.me(), fixed_at = now(),
         fix_note = nullif(left(note_text, 500), ''), fix_photo = nullif(photo_path, '') where id = fix;
end $$;
revoke all on function public.fix_audit_item(uuid, text, text) from public, anon;
grant execute on function public.fix_audit_item(uuid, text, text) to authenticated;

-- Audit scores per restaurant and checklist for Ranking and the audits page.
create or replace function public.audit_scores(d_from date, d_to date)
    returns table (restaurant_id uuid, key text, title text, audits int, avg_score numeric, last_score numeric, last_at timestamptz)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select e.restaurant_id, t.key, t.title, count(*)::int, round(avg(e.score), 1),
         (array_agg(e.score order by e.filled_at desc))[1], max(e.filled_at)
  from public.form_entries e join public.form_templates t on t.id = e.template_id
  where e.kind = 'audit' and e.status = 'done' and e.score is not null
    and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
    and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1))
  group by e.restaurant_id, t.key, t.title
$$;
revoke all on function public.audit_scores(date, date) from public, anon;
grant execute on function public.audit_scores(date, date) to authenticated;

-- Photos: private, per restaurant and audit. Managers of the restaurant add and see them; reporting sees them too.
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('audit-photos', 'audit-photos', false, 3145728, array['image/jpeg'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists audit_photos_read on storage.objects';
    execute 'drop policy if exists audit_photos_add on storage.objects';
    execute $p$create policy audit_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'control_centre'::text, 1)))$p$;
    execute $p$create policy audit_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'audit-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and app.can(app.try_uuid((storage.foldername(name))[1]), 'rota_edit'::text, 2)
                  and exists (select 1 from public.form_entries e where e.id = app.try_uuid((storage.foldername(name))[2])
                              and e.restaurant_id = app.try_uuid((storage.foldername(name))[1]) and e.kind = 'audit'))$p$;
  end if;
end $$;

-- Retention (decision 8): fail and fix photos 3 years, pass photos 90 days. Weekly.
create or replace function app.trim_audit_photos() returns int
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare n int := 0;
begin
  if to_regclass('storage.objects') is null then return 0; end if;
  perform set_config('storage.allow_delete_query', 'true', true);
  delete from storage.objects o
  where o.bucket_id = 'audit-photos' and (
        o.created_at < now() - interval '3 years'
     or (o.created_at < now() - interval '90 days' and not exists (
           select 1 from public.form_entries e
           where e.id = app.try_uuid((storage.foldername(o.name))[2])
             and (e.answers ->> split_part(storage.filename(o.name), '-', 1)) in ('partly', 'no'))
         and not exists (select 1 from public.audit_fixes a where a.fix_photo = o.name)));
  get diagnostics n = row_count;
  return n;
exception when others then
  raise notice 'Audit photos not trimmed (%).', sqlerrm;
  return 0;
end $$;
revoke all on function app.trim_audit_photos() from public;

-- Bottega's three checklists. Group HR or an owner can change them later; a started audit keeps its wording.
insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields) values
('audit_kitchen', 'audit', 'Kitchen audit', 'Kontrola: kuhinja', (select id from public.restaurants where code = 'BOTTEGA-GAL'), $j$[
{"id": "k01", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena radnih površina"},
{"id": "k02", "type": "check", "section": "Higijensko stanje", "points": 30, "label": "Higijena rashladnih uređaja"},
{"id": "k03", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Urednost temperatura rashladnih uređaja"},
{"id": "k04", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena servisnog dela, police, tanjiri"},
{"id": "k05", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Urednost čuvanja pribora za rad"},
{"id": "k06", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena pribora za rad"},
{"id": "k07", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena opreme za rad"},
{"id": "k08", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena zidova"},
{"id": "k09", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena poda"},
{"id": "k10", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena plafona (cevi ventilacije)"},
{"id": "k11", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena stepenica"},
{"id": "k12", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena suvog magacina"},
{"id": "k13", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena plusne komore"},
{"id": "k14", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena pretkomore"},
{"id": "k15", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena minusne komore"},
{"id": "k16", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena mesare"},
{"id": "k17", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena garderobera"},
{"id": "k18", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena toaleta za zaposlene"},
{"id": "k19", "type": "check", "section": "Higijensko stanje", "points": 30, "label": "Higijena izložbene vitrine za ribu"},
{"id": "k20", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Radna uniforma"},
{"id": "k21", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena ventilacionog sistema"},
{"id": "k22", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena smećare"},
{"id": "k23", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Korišćenje korita za hlor"},
{"id": "k24", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Kante za smeće"},
{"id": "k25", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Menjanje ulja u fritezama"},
{"id": "k26", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Urednost čuvanja pribora za čišćenje"},
{"id": "k27", "type": "check", "section": "Higijensko stanje", "points": 50, "label": "Radna kapa"},
{"id": "k28", "type": "check", "section": "Prijem namirnica", "points": 10, "label": "Urednost otpremnica"},
{"id": "k29", "type": "check", "section": "Prijem namirnica", "points": 30, "label": "Postojanje potpune deklaracije"},
{"id": "k30", "type": "check", "section": "Prijem namirnica", "points": 50, "label": "Urednost roka važenja"},
{"id": "k31", "type": "check", "section": "Prijem namirnica", "points": 10, "label": "Urednost namirnice koja je stigla"},
{"id": "k32", "type": "check", "section": "Prijem namirnica", "points": 20, "label": "Držanje transportnih ambalaža na radnoj površini"},
{"id": "k33", "type": "check", "section": "Prijem namirnica", "points": 20, "label": "Blagovremeno skladištenje robe u odgovarajući temperaturni režim"},
{"id": "k34", "type": "check", "section": "Prijem namirnica", "points": 30, "label": "FIFO"},
{"id": "k35", "type": "check", "section": "Prijem namirnica", "points": 30, "label": "Pravilno zamrzavanje svežih namirnica"},
{"id": "k36", "type": "check", "section": "Prijem namirnica", "points": 10, "label": "Povrat dobavljaču"},
{"id": "k37", "type": "check", "section": "Skladištenje namirnica", "points": 20, "label": "Prebir povrća i voća"},
{"id": "k38", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Transportna ambalaža/kartonska/drvena"},
{"id": "k39", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Odgovarajući temperaturni režim"},
{"id": "k40", "type": "check", "section": "Skladištenje namirnica", "points": 20, "label": "Pravilna upotreba/rokovi"},
{"id": "k41", "type": "check", "section": "Skladištenje namirnica", "points": 30, "label": "Oznaka van upotrebe", "critical": true},
{"id": "k42", "type": "check", "section": "Skladištenje namirnica", "points": 30, "label": "Urednost čuvanja namirnica"},
{"id": "k43", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Oznaka probe"},
{"id": "k44", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Otvorene namirnice u suvom magacinu"},
{"id": "k45", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Roba na podu"},
{"id": "k46", "type": "check", "section": "Skladištenje namirnica", "points": 10, "label": "Blagovremena upotreba reslova/kala"},
{"id": "k47", "type": "check", "section": "Priprema pre početka rada", "points": 30, "label": "Pregled namirnica u rashladnim uređajima"},
{"id": "k48", "type": "check", "section": "Priprema pre početka rada", "points": 30, "label": "Prebacivanje namirnica u nove čiste lodne"},
{"id": "k49", "type": "check", "section": "Priprema pre početka rada", "points": 20, "label": "Postojanje stikera"},
{"id": "k50", "type": "check", "section": "Priprema pre početka rada", "points": 20, "label": "Postojanje internih deklaracija"},
{"id": "k51", "type": "check", "section": "Priprema pre početka rada", "points": 30, "label": "Datumi odleđivanja"},
{"id": "k52", "type": "check", "section": "Priprema pre početka rada", "points": 30, "label": "Zdravstvena ispravnost namirnica"},
{"id": "k53", "type": "check", "section": "Urednost u toku rada", "points": 20, "label": "Pokrivene lodne/namirnice"},
{"id": "k54", "type": "check", "section": "Urednost u toku rada", "points": 30, "label": "Lodna u lodni bez zaštite između namirnica"},
{"id": "k55", "type": "check", "section": "Urednost u toku rada", "points": 30, "label": "Zaostale kašičice u namirnicama"},
{"id": "k56", "type": "check", "section": "Urednost u toku rada", "points": 20, "label": "Zaštita namirnica u frižideru sa kondenzom"},
{"id": "k57", "type": "check", "section": "Urednost u toku rada", "points": 20, "label": "Pokrivena jaja/kartonska ambalaža"},
{"id": "k58", "type": "check", "section": "Urednost u toku rada", "points": 20, "label": "Redovno menjanje daske za sečenje"},
{"id": "k59", "type": "check", "section": "Urednost u toku rada", "points": 10, "label": "Podloge za daske"},
{"id": "k60", "type": "check", "section": "Urednost u toku rada", "points": 10, "label": "Urednost krpa"},
{"id": "k61", "type": "check", "section": "Urednost u toku rada", "points": 30, "label": "Korišćenje dezinfekcionih sredstava"},
{"id": "k62", "type": "check", "section": "Urednost u toku rada", "points": 30, "label": "Pravilno korišćenje hemijskih sredstava"},
{"id": "k63", "type": "check", "section": "Urednost u toku rada", "points": 10, "label": "Urednost sosijera, dasaka za servis i sl"},
{"id": "k64", "type": "check", "section": "Urednost u toku rada", "points": 10, "label": "Skidanje starih stikera"},
{"id": "k65", "type": "check", "section": "Donji magacin", "points": 20, "label": "Monitoring sledljivosti"},
{"id": "k66", "type": "check", "section": "Donji magacin", "points": 30, "label": "Higijena komora"},
{"id": "k67", "type": "check", "section": "Donji magacin", "points": 10, "label": "Higijena poda"},
{"id": "k68", "type": "check", "section": "Donji magacin", "points": 10, "label": "Higijena polica"},
{"id": "k69", "type": "check", "section": "Donji magacin", "points": 10, "label": "Rokovi trajanja"},
{"id": "k70", "type": "check", "section": "Donji magacin", "points": 20, "label": "Blagovremeno skladištenje robe u odgovarajući temperaturni režim"},
{"id": "k71", "type": "check", "section": "Donji magacin", "points": 30, "label": "FIFO"},
{"id": "k72", "type": "check", "section": "Dokumentacija", "points": 30, "label": "Čuvanje originalnih deklaracija"},
{"id": "k73", "type": "check", "section": "Dokumentacija", "points": 20, "label": "Temperaturne liste"},
{"id": "k74", "type": "check", "section": "Dokumentacija", "points": 10, "label": "Liste svakodnevnog održavanja higijene"},
{"id": "k75", "type": "check", "section": "Dokumentacija", "points": 10, "label": "Liste generalnog čišćenja"},
{"id": "k76", "type": "check", "section": "Dokumentacija", "points": 10, "label": "Otpisne liste"},
{"id": "k77", "type": "check", "section": "Dokumentacija administracija", "points": 10, "label": "Intervent"},
{"id": "k78", "type": "check", "section": "Dokumentacija administracija", "points": 10, "label": "CIN"},
{"id": "k79", "type": "check", "section": "Dokumentacija administracija", "points": 10, "label": "Frost"},
{"id": "k80", "type": "check", "section": "Dokumentacija administracija", "points": 10, "label": "Silbo otpremnice"},
{"id": "k81", "type": "check", "section": "Dokumentacija administracija", "points": 10, "label": "Otpisne liste/tabele"},
{"id": "faults", "type": "text", "label": "Technical faults for maintenance", "label_sr": "Tehničke nepravilnosti"},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}
]$j$::jsonb),
('audit_bar', 'audit', 'Bar audit', 'Kontrola: šank', (select id from public.restaurants where code = 'BOTTEGA-GAL'), $j$[
{"id": "b01", "type": "check", "section": "Šank", "points": 20, "label": "Higijena radnih površina"},
{"id": "b02", "type": "check", "section": "Šank", "points": 30, "label": "Higijena rashladnih uređaja"},
{"id": "b03", "type": "check", "section": "Šank", "points": 10, "label": "Higijena suvog magacina šank"},
{"id": "b04", "type": "check", "section": "Šank", "points": 10, "label": "Higijena kod pranja suđa"},
{"id": "b05", "type": "check", "section": "Šank", "points": 50, "label": "Urednost čuvanja namirnica"},
{"id": "b06", "type": "check", "section": "Šank", "points": 20, "label": "Higijena pribora za rad"},
{"id": "b07", "type": "check", "section": "Šank", "points": 30, "label": "Higijena opreme za rad"},
{"id": "b08", "type": "check", "section": "Šank", "points": 10, "label": "Higijena zidova"},
{"id": "b09", "type": "check", "section": "Šank", "points": 10, "label": "Higijena poda"},
{"id": "b10", "type": "check", "section": "Šank", "points": 10, "label": "Higijena polica sa flašama"},
{"id": "b11", "type": "check", "section": "Šank", "points": 20, "label": "Ledomati"},
{"id": "b12", "type": "check", "section": "Šank", "points": 10, "label": "Urednost bočnog šanka"},
{"id": "b13", "type": "check", "section": "Šank", "points": 20, "label": "Higijena rashladni uređaji bek"},
{"id": "b14", "type": "check", "section": "Šank", "points": 50, "label": "Zdravstvena ispravnost namirnica"},
{"id": "b15", "type": "check", "section": "Šank", "points": 50, "label": "Rokovi originalnih deklaracija"},
{"id": "b16", "type": "check", "section": "Šank", "points": 30, "label": "Stikeri sokovi, voće, topinzi i sl."},
{"id": "b17", "type": "check", "section": "Šank", "points": 50, "label": "Zaostale kašičice u namirnicama"},
{"id": "b18", "type": "check", "section": "Šank", "points": 20, "label": "Čuvanje namirnica na odgovarajućem temperaturnom režimu"},
{"id": "b19", "type": "check", "section": "Šank", "points": 50, "label": "Deklaracije kolači, sosevi, topinzi"},
{"id": "b20", "type": "check", "section": "Šank", "points": 50, "label": "Deklaracije sladoled"},
{"id": "b21", "type": "check", "section": "Šank", "points": 10, "label": "Monitorinzi higijene"},
{"id": "b22", "type": "check", "section": "Šank", "points": 10, "label": "Temperaturne liste"},
{"id": "b23", "type": "check", "section": "Šank", "points": 50, "label": "Urednost čuvanja makaza za pizze-konobari"},
{"id": "b24", "type": "check", "section": "Šank", "points": 20, "label": "Rastvor dezinfekcionog sredstva u kiblama za pribor"},
{"id": "b25", "type": "check", "section": "Šank", "points": 30, "label": "Pravilno korišćenje hemijskih sredstava"},
{"id": "b26", "type": "check", "section": "Šank", "points": 50, "label": "Urednost korpica za hleb-konobari"},
{"id": "b27", "type": "check", "section": "Šank", "points": 50, "label": "Urednost čuvanja pribora za ručavanje-konobari"},
{"id": "b28", "type": "check", "section": "Šank", "points": 10, "label": "Transportna ambalaža/kartonska/drvena"},
{"id": "b29", "type": "check", "section": "Šank", "points": 30, "label": "Urednost komore šank"},
{"id": "b30", "type": "check", "section": "Šank", "points": 10, "label": "Roba na podu"},
{"id": "faults", "type": "text", "label": "Technical faults for maintenance", "label_sr": "Tehničke nepravilnosti"},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}
]$j$::jsonb),
('audit_pastry', 'audit', 'Pastry audit', 'Kontrola: poslastičarnica', (select id from public.restaurants where code = 'BOTTEGA-GAL'), $j$[
{"id": "p01", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena radnih površina"},
{"id": "p02", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Higijena poda"},
{"id": "p03", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena pribora za rad"},
{"id": "p04", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Urednost čuvanja pribora za rad"},
{"id": "p05", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Higijena rashladnih uređaja"},
{"id": "p06", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Urednost temperatura rashladnih uređaja"},
{"id": "p07", "type": "check", "section": "Higijensko stanje", "points": 30, "label": "Higijena posuda u kojima se čuvaju kolači"},
{"id": "p08", "type": "check", "section": "Higijensko stanje", "points": 20, "label": "Pravilna upotreba hemijskih sredstava"},
{"id": "p09", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Kante za smeće"},
{"id": "p10", "type": "check", "section": "Higijensko stanje", "points": 10, "label": "Roba na podu"},
{"id": "p11", "type": "check", "section": "Kvalitet kolača", "points": 30, "label": "Odgovarajući kvalitet kolača"},
{"id": "p12", "type": "check", "section": "Kvalitet kolača", "points": 30, "label": "Odgovarajući kvalitet sladoleda"},
{"id": "p13", "type": "check", "section": "Kvalitet kolača", "points": 50, "label": "Rok upotrebe kolača"},
{"id": "p14", "type": "check", "section": "Kvalitet kolača", "points": 50, "label": "Rok upotrebe sladoleda"},
{"id": "p15", "type": "check", "section": "Kvalitet kolača", "points": 50, "label": "Deklaracija kolača"},
{"id": "p16", "type": "check", "section": "Kvalitet kolača", "points": 50, "label": "Deklaracije soseva, topinga i dekoracija"},
{"id": "p17", "type": "check", "section": "Kvalitet kolača", "points": 50, "label": "Deklaracija sladoleda"},
{"id": "p18", "type": "check", "section": "Prijem kolača i sladoleda", "points": 10, "label": "Urednost roka važenja"},
{"id": "p19", "type": "check", "section": "Prijem kolača i sladoleda", "points": 20, "label": "Urednost kolača koji je stigao"},
{"id": "p20", "type": "check", "section": "Prijem kolača i sladoleda", "points": 20, "label": "Držanje transportnih ambalaža na radnoj površini"},
{"id": "p21", "type": "check", "section": "Prijem kolača i sladoleda", "points": 20, "label": "Blagovremeno skladištenje robe u odgovarajući temperaturni režim"},
{"id": "p22", "type": "check", "section": "Urednost tokom rada", "points": 50, "label": "Oznaka van upotrebe", "critical": true},
{"id": "p23", "type": "check", "section": "Urednost tokom rada", "points": 30, "label": "Provera kolača u rashladnom uređaju"},
{"id": "p24", "type": "check", "section": "Urednost tokom rada", "points": 30, "label": "Provera sladoleda u zamrzivačima"},
{"id": "p25", "type": "check", "section": "Urednost tokom rada", "points": 30, "label": "Urednost čuvanja namirnica"},
{"id": "p26", "type": "check", "section": "Urednost tokom rada", "points": 50, "label": "Zdravstvena ispravnost namirnica"},
{"id": "p27", "type": "check", "section": "Urednost tokom rada", "points": 30, "label": "Zaostale kašičice u namirnicama"},
{"id": "p28", "type": "check", "section": "Urednost tokom rada", "points": 50, "label": "FIFO"},
{"id": "p29", "type": "check", "section": "Dokumentacija", "points": 20, "label": "Otpremnice"},
{"id": "p30", "type": "check", "section": "Dokumentacija", "points": 20, "label": "Temperaturne liste"},
{"id": "p31", "type": "check", "section": "Dokumentacija", "points": 20, "label": "Liste generalnog čišćenja"},
{"id": "p32", "type": "check", "section": "Dokumentacija", "points": 20, "label": "Otpisne liste"},
{"id": "faults", "type": "text", "label": "Technical faults for maintenance", "label_sr": "Tehničke nepravilnosti"},
{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}
]$j$::jsonb)
on conflict (key) do nothing;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-audit-photos';
  perform cron.schedule('belgrade-audit-photos', '0 3 * * 0', 'select app.trim_audit_photos()');
exception when others then
  raise notice 'Audit photo job not scheduled here (%).', sqlerrm;
end $$;

commit;
