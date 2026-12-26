-- 26 Dec 2026, review round 128 on the welcome pack and the talks: 2 high and 13 medium findings.

-- ------------------------------------------------------------------ the talks
-- Who reads a talk: head office's own reviews (about a manager or a head chef) only group HR and the owners, never the managers beside that person.
create or replace function app.reads_talk(rid uuid, hq boolean) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(case when hq then app.is_group_hr() or app.owns(rid) else app.can(rid, 'hr_records', 2) end, false) $$;
-- the person has left or went to another restaurant: an open talk is no longer anybody's work
create or replace function app.talk_off(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select pid is not null and not exists (select 1 from public.people p where p.id = pid and p.restaurant_id = rid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) $$;
-- my record and the earlier ones, after a new start in the other restaurant
create or replace function app.my_records() returns setof uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with recursive c(id, n) as (select app.me(), 1 union all select p.previous_id, c.n + 1 from c join public.people p on p.id = c.id where p.previous_id is not null and c.n < 20) select id from c where id is not null $$;

create or replace function app.fills_form(p_entry uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select case when e.by_hq then app.is_group_hr() or app.owns(e.restaurant_id) when app.chef_talks(e.person_id, e.restaurant_id) then app.chef_opens(e.person_id, e.restaurant_id)
      else app.is_manager_at(app.me(), e.restaurant_id) and app.can(e.restaurant_id, 'rota_edit', 2) end
    and e.person_id is distinct from app.me() and not app.talk_off(e.person_id, e.restaurant_id) from public.form_entries e where e.id = p_entry), false) $$;
create or replace function public.form_side(p_id uuid) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when e.by_hq then 'hq' when app.chef_talks(e.person_id, e.restaurant_id) then 'chef' else 'mgr' end from public.form_entries e
   where e.id = p_id and e.kind = 'hr' and (app.reads_talk(e.restaurant_id, e.by_hq) or (not e.by_hq and app.chef_opens(e.person_id, e.restaurant_id))) $$;
alter policy form_entries_sel on public.form_entries using (
  case when kind = 'hr' then person_id is distinct from (select app.me()) and (app.reads_talk(restaurant_id, by_hq) or (not by_hq and (status = 'open' or filled_by = (select app.me())) and app.can(restaurant_id, 'rota_edit', 2)))
       else app.can(restaurant_id, 'hr_records', 2) or filled_by = (select app.me()) or (status = 'open' and app.can(restaurant_id, 'rota_edit', 2)) end);
alter policy form_entries_sel_talks on public.form_entries using (kind = 'hr' and person_id is not null and not by_hq and app.chef_opens(person_id, restaurant_id));

alter table public.form_entries add column if not exists due_base date;
-- Before the forms are listed or made: a talk follows the person's level, and waits for somebody who is away for two weeks or more.
create or replace function app.tidy_talks() returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  update public.form_entries e set by_hq = not e.by_hq
   where e.kind = 'hr' and e.status = 'open' and e.person_id is not null and not app.talk_off(e.person_id, e.restaurant_id) and e.by_hq is distinct from app.hq_talks(e.person_id, e.restaurant_id);
  -- due_base keeps the date from before the leave, so a leave that is shortened or cancelled brings it back. The talk before probation ends has a legal date and never waits.
  update public.form_entries e set due_on = coalesce(x.back + 7, x.base), due_base = case when x.back is not null then x.base end, told_at = null
    from (select b.id, b.base, (select max(r.end_date) from public.requests r where r.person_id = b.person_id and r.status = 'approved' and r.kind not in ('swap', 'day_off')
                                   and r.end_date - r.start_date >= 13 and r.start_date <= greatest(b.base, t) and r.end_date >= b.base) as back
            from (select f.id, f.person_id, coalesce(f.due_base, f.due_on) as base from public.form_entries f
                   where f.kind = 'hr' and f.status = 'open' and f.stage in ('day30', 'year1')) b) x
   where e.id = x.id and e.due_on <> coalesce(x.back + 7, x.base);
end $$;

create or replace function public.review_tracker(p_rid uuid default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.due_on desc, x.person), '[]') from (
    select e.id, e.restaurant_id, r.name as restaurant, p.full_name as person, p.job_title as job, f.key, f.title, f.title_sr, e.stage, e.due_on, e.status, e.by_hq, b.full_name as filled_by, e.filled_at, e.told_at, e.shared_at, e.read_at,
           e.answers ->> 'meets' as meets, case when e.person_id is null then left(e.answers ->> 'issues', 90) end as brief,
           case when e.by_hq then 'hq' when app.chef_talks(e.person_id, e.restaurant_id) then 'chef' else 'mgr' end as side, e.status = 'open' and app.fills_form(e.id) as mine
      from public.form_entries e join public.form_templates f on f.id = e.template_id join public.restaurants r on r.id = e.restaurant_id left join public.people p on p.id = e.person_id left join public.people b on b.id = e.filled_by
     where e.kind = 'hr' and e.due_on >= t - 365 and (p_rid is null or e.restaurant_id = p_rid) and e.person_id is distinct from app.me()
       and (app.reads_talk(e.restaurant_id, e.by_hq) or (not e.by_hq and app.chef_opens(e.person_id, e.restaurant_id)))
       and not (e.status = 'open' and app.talk_off(e.person_id, e.restaurant_id))
    union all
    select null, d.restaurant_id, r.name, p.full_name, p.job_title, f.key, f.title, f.title_sr, d.stage, d.due_on, 'soon', h.hq, null, null, null, null, null, null, null,
           case when h.hq then 'hq' when app.chef_talks(p.id, d.restaurant_id) then 'chef' else 'mgr' end, false
      from app.form_dates(t, t + 60) d join public.form_templates f on f.key = d.key and f.active join public.restaurants r on r.id = d.restaurant_id join public.people p on p.id = d.person_id
      cross join lateral (select app.hq_talks(p.id, d.restaurant_id) as hq) h
     where (p_rid is null or d.restaurant_id = p_rid) and d.person_id is distinct from app.me() and (app.reads_talk(d.restaurant_id, h.hq) or (not h.hq and app.chef_opens(d.person_id, d.restaurant_id)))
       and not exists (select 1 from public.form_entries e where e.person_id = d.person_id and e.stage = d.stage and e.restaurant_id = d.restaurant_id)) x);
end $$;

-- "I have read it" counts for the text that was on the screen, not for a later correction.
create or replace function public.read_review(p_id uuid, p_rev integer) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e public.form_entries;
begin
  select * into e from public.form_entries where id = p_id and kind = 'hr' and person_id in (select app.my_records()) and shared_at is not null for update;
  if e.id is null then raise exception 'This copy is not there' using errcode = 'P0002'; end if;
  if e.read_at is null and e.rev is distinct from p_rev then raise exception 'The text was corrected after you opened it. Read it again, then confirm' using errcode = '40001'; end if;
  update public.form_entries set read_at = coalesce(read_at, now()) where id = p_id;
end $$;
-- the app from before today does not say which text it showed: it may confirm only a text that was never corrected
create or replace function public.read_review(p_id uuid) returns void language sql security definer set search_path to 'public', 'pg_temp' as $$ select public.read_review(p_id, 1) $$;
-- what the person may read of the answers
create or replace function app.open_part(fields jsonb, a jsonb) returns jsonb language sql immutable set search_path to 'public', 'pg_temp' as $$
  select a - coalesce((select array_agg(f ->> 'id') from jsonb_array_elements(fields) f where coalesce((f ->> 'hr_only')::boolean, false)), '{}') $$;
create or replace function app.form_fixed(p_entry uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e public.form_entries;
begin
  select * into e from public.form_entries where id = p_entry;
  if e.person_id is null or e.shared_at is null then return; end if;
  perform app.notify(e.person_id, 'review_copy', e.id::text, 'Your copy of the talk was corrected', 'Read the new text and confirm that you have read it.', 'Tvoja kopija razgovora je ispravljena', 'Pročitaj novi tekst i potvrdi da si pročitao/la.', '#/myreviews');
end $$;
-- The head chef hears about a talk when the person does, and once more when it is late: chefs get no morning list like the managers.
create or replace function app.tell_chef(p_entry uuid, late boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e public.form_entries; n text; d text; k text;
begin
  select * into e from public.form_entries where id = p_entry;
  if e.by_hq or not app.chef_talks(e.person_id, e.restaurant_id) then return; end if;
  select full_name into n from public.people where id = e.person_id;
  d := to_char(e.due_on, 'DD.MM.'); k := e.id::text || case when late then ':late' else '' end;
  perform app.notify(c.id, 'talk_due', k, case when late then 'A talk is late' else 'A talk with your team is coming' end, format('Talk with %s, due %s', n, d),
      case when late then 'Razgovor kasni' else 'Uskoro razgovor sa tvojim timom' end, format('Razgovor: %s, rok %s', n, d), '#/form?id=' || e.id)
    from public.people c where c.restaurant_id = e.restaurant_id and c.head_chef and app.is_chef_at(c.id, e.restaurant_id, true)
     and not exists (select 1 from public.notifications o where o.person_id = c.id and o.kind = 'talk_due' and o.ref = k);
end $$;

-- "Download my data": the person gets the talks as in their copy. The lines for HR, and a talk not shared yet, are only in the file group HR makes.
create or replace function app.talk_lines(e public.form_entries) returns jsonb language sql stable set search_path to 'public', 'pg_temp' as $$
  select case when e.kind <> 'hr' then e.answers when e.shared_at is null then null
    else app.open_part(e.fields, e.answers) end $$;
create or replace function app.talks_full(pid uuid) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with recursive c(id, n) as (select pid, 1 union all select p.previous_id, c.n + 1 from c join public.people p on p.id = c.id where p.previous_id is not null and c.n < 20)
  select coalesce(jsonb_agg(jsonb_build_object('stage', f.stage, 'due_on', f.due_on, 'status', f.status, 'answers', f.answers, 'filled_at', f.filled_at) order by f.due_on), '[]') from public.form_entries f join c on c.id = f.person_id where f.kind = 'hr' $$;

-- ------------------------------------------------------------------ the welcome pack
-- the link does not open any more: 14 days are over, or too many wrong codes
create or replace function app.welcome_dead(p uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select not exists (select 1 from app.welcome_keys k where k.pack_id = p and k.expires_at > now() and k.all_tries < 15) $$;
-- everything HR asked for again is there: back to HR, without another "Send"
create or replace function app.welcome_back(p uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  update public.welcome_packs set status = 'filled', filled_at = now() where id = p and status = 'sent' and filled_at is not null and redo = '{}' returning * into w;
  if w.id is null then return; end if;
  perform app.notify(x, 'welcome_filled', w.id::text, 'What you asked for has arrived', w.full_name || ': check the details and papers.', 'Stiglo je ono što ste tražili', w.full_name || ': proveri podatke i papire.', '#/hr/new?id=' || w.id) from app.hr_people() x;
end $$;
-- A new first day on the person's page: their link, the buddy, the managers and the open talks follow.
create or replace function app.first_day_moved() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  -- a corrected date of somebody who has been here for years moves nothing into the past
  update public.form_entries e set due_on = x.d, due_base = null, told_at = null
    from (select f.id, case f.stage when 'day30' then new.start_date + 30 else (new.start_date + interval '1 year')::date end as d from public.form_entries f
           where f.person_id = new.id and f.kind = 'hr' and f.status = 'open' and f.stage in ('day30', 'year1')) x
   where e.id = x.id and x.d >= app.business_day() - 7;
  update public.welcome_packs set first_day = new.start_date where person_id = new.id and status = 'accepted' and first_day <> new.start_date returning * into w;
  if w.id is null then return null; end if;
  update app.welcome_keys set expires_at = greatest(w.first_day, app.business_day()) + interval '2 days' where pack_id = w.id;
  if w.first_day >= app.business_day() then
    perform app.tell_buddy(w);
    perform app.notify(x.person_id, 'welcome_new', w.id::text, 'New first day', format('%s starts on %s.', w.full_name, to_char(w.first_day, 'DD.MM.')), 'Novi prvi dan', format('%s počinje %s', w.full_name, to_char(w.first_day, 'DD.MM.')), '#/staff')
      from (select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id and app.role_live(ra)
            union select p.id from public.people p join public.departments d on d.id = w.department_id where p.restaurant_id = w.restaurant_id and p.head_chef and d.section = 'boh') x;
  end if;
  return null;
end $$;
create or replace trigger zz_first_day_moved after update of start_date on public.people for each row when (new.start_date is not null and new.start_date is distinct from old.start_date) execute function app.first_day_moved();
-- HR also hears about a pack that is filled in and waits for them, and a week before anything is deleted.
create or replace function app.welcome_waits() returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs; today date := app.business_day(); k text; d text;
begin
  for w in select * from public.welcome_packs where status in ('sent', 'filled') loop
    d := to_char(w.first_day, 'DD.MM.');
    if w.first_day <= today - 23 then
      k := w.id::text || ':gone';
      perform app.notify(x, 'welcome_wait', k, 'A welcome pack will be deleted', format('%s: accept it or close it. Everything is deleted on %s', w.full_name, to_char(w.first_day + 31, 'DD.MM.')),
          'Paket dobrodošlice biće obrisan', format('%s: prihvati ili zatvori. Sve se briše %s', w.full_name, to_char(w.first_day + 31, 'DD.MM.')), '#/hr/new?id=' || w.id)
        from app.hr_people() x where not exists (select 1 from public.notifications o where o.person_id = x and o.kind = 'welcome_wait' and o.ref = k);
    elsif w.status = 'filled' and (w.filled_at < now() - interval '2 days' or w.first_day <= today + 5) then
      k := w.id::text || case when w.first_day <= today + 5 then ':check5' else ':check' end;
      perform app.notify(x, 'welcome_wait', k, 'A welcome pack waits for you', format('%s starts on %s and is not on the team list yet. Check and accept.', w.full_name, d),
          'Paket dobrodošlice čeka tebe', format('%s počinje %s, a još nije u timu. Proveri i prihvati.', w.full_name, d), '#/hr/new?id=' || w.id)
        from app.hr_people() x where not exists (select 1 from public.notifications o where o.person_id = x and o.kind = 'welcome_wait' and o.ref = k);
    end if;
  end loop;
end $$;

do $$
declare x record; d text;
begin
  for x in select * from (values
    ('app.make_hr_forms()', '  -- 30 days in, 14 days', '  perform app.tidy_talks();' || E'\n  -- 30 days in, 14 days'),
    ('app.forms_daily()', 'f.told_at is null and f.due_on', 'f.told_at is null and not app.talk_off(f.person_id, f.restaurant_id) and f.due_on'),
    ('app.forms_daily()', 'update public.form_entries set told_at = now() where id = e.id;', 'perform app.tell_chef(e.id, false);' || E'\n    update public.form_entries set told_at = now() where id = e.id;'),
    ('app.forms_daily()', '  return n;', '  perform app.tell_chef(f.id, true) from public.form_entries f where f.kind = ''hr'' and f.status = ''open'' and f.person_id is not null and f.due_on between t - 3 and t - 1 and not app.talk_off(f.person_id, f.restaurant_id);' || E'\n  return n;'),
    ('app.forms_daily()', 'by %s. Think', 'by %s Think'),
    ('app.key_info(text)', 'rid := i.r; is_open := i.status = ''open''; url := ''#/form?id='' || id1;', 'rid := i.r; is_open := i.status = ''open'' and not app.talk_off(i.p, i.r); url := ''#/form?id='' || id1;'),
    ('app.inbox_counts(uuid)', 'and not f.by_hq and', 'and not f.by_hq and not app.talk_off(f.person_id, f.restaurant_id) and'),
    ('public.save_form(uuid, jsonb, boolean, integer)', '-- Every Partly or No becomes', 'if finish and e.kind = ''hr'' and e.status = ''done'' and app.open_part(e.fields, clean) is distinct from app.open_part(e.fields, e.answers) then perform app.form_fixed(entry); end if;' || E'\n  -- Every Partly or No becomes'),
    ('public.save_form(uuid, jsonb, boolean, integer)', 'score = res.score, rev = rev + 1,', 'score = res.score, rev = rev + case when e.kind = ''hr'' and e.status = ''done'' and app.open_part(e.fields, clean) is not distinct from app.open_part(e.fields, e.answers) then 0 else 1 end,'),
    ('public.my_reviews()', '''read_at'', e.read_at,', '''read_at'', e.read_at, ''rev'', e.rev,'),
    ('public.my_reviews()', 'e.person_id = app.me() and', 'e.person_id in (select app.my_records()) and'),
    ('public.my_reviews()', 'and e.told_at is not null)', 'and e.told_at is not null and not app.talk_off(e.person_id, e.restaurant_id))'),
    ('app.my_data_more_of(uuid)', '''answers'', f.answers,', '''answers'', app.talk_lines(f),'),
    ('public.person_export(uuid)', '|| jsonb_build_object(''earlier_records''', '|| jsonb_build_object(''talks_with_lines_only_for_hr'', app.talks_full(p_person)) || jsonb_build_object(''earlier_records'''),
    ('public.hr_alerts()', 'c.item = ''health_check'' and c.done_on is not null)', 'c.item = ''health_check'' and (c.done_on is not null or c.expires_on is not null))'),
    ('public.save_welcome(jsonb)', 'full_name = n, phone', 'full_name = n, answers = case when n <> full_name and answers ? ''full_name'' then answers || jsonb_build_object(''full_name'', n) else answers end, phone'),
    ('public.welcome_list(uuid)', '''opened'', w.opened_at is not null,', '''opened'', w.opened_at is not null, ''dead'', w.status = ''sent'' and app.welcome_dead(w.id),'),
    ('public.welcome_pack(uuid)', '''before'', (select', '''dead'', app.welcome_dead(w.id),' || E'\n    ''works'', (select jsonb_build_object(''id'', p.id, ''restaurant'', r.name) from public.people p join public.restaurants r on r.id = p.restaurant_id where (p.end_date is null or p.end_date >= app.business_day()) and p.date_of_birth = app.try_date(w.answers ->> ''date_of_birth'') and app.norm_name(p.full_name) = app.norm_name(coalesce(w.answers ->> ''full_name'', w.full_name)) and p.id <> w.person_id limit 1),' || E'\n    ''before'', (select'),
    ('public.welcome_pack(uuid)', 'where p.end_date is not null and p.date_of_birth', 'where p.end_date < app.business_day() and p.date_of_birth'),
    ('public.welcome_again(uuid, text, boolean)', 'status = case when p_on then ''sent'' else status end where id = p_id;', 'status = case when p_on then ''sent'' else status end, sent_at = case when p_on then now() else sent_at end where id = p_id;' || E'\n  if not p_on then update public.welcome_packs set status = ''filled'' where id = p_id and status = ''sent'' and filled_at is not null and redo = ''{}''; end if;'),
    ('public.welcome_in(text, text, text, jsonb)', 'update public.welcome_packs set answers = w.answers, redo = w.redo where id = w.id;', 'update public.welcome_packs set answers = w.answers, redo = w.redo where id = w.id; perform app.welcome_back(w.id);'),
    ('public.welcome_in(text, text, text, jsonb)', 'redo = array_remove(redo, s) where id = w.id returning * into w;' || E'\n    if w.status = ''filled'' then', 'redo = array_remove(redo, s) where id = w.id returning * into w; perform app.welcome_back(w.id);' || E'\n    if w.status = ''filled'' then'),
    ('public.welcome_in(text, text, text, jsonb)', 'set status = ''filled'', filled_at = now() where id = w.id', 'set status = ''filled'', filled_at = now(), redo = ''{}'' where id = w.id'),
    ('app.welcome_daily()', '  for w in select * from public.welcome_packs where (status', '  perform app.welcome_waits();' || E'\n  for w in select * from public.welcome_packs where (status'),
    ('app.welcome_daily()', '''welcome_wait'', w.id::text || '':2'', ''Welcome', '''welcome_wait'', w.id::text || '':2:'' || w.sent_at::date, ''Welcome'),
    ('app.welcome_daily()', 'o.ref = w.id::text || '':2'')', 'o.ref = w.id::text || '':2:'' || w.sent_at::date)')) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.b in d) = 0 then
      if position(x.a in d) = 0 then raise exception 'text not found in %: %', x.fn, x.a; end if;
      execute replace(d, x.a, x.b);
    end if;
  end loop;
end $$;

revoke all on function app.reads_talk(uuid, boolean), app.talk_off(uuid, uuid), app.my_records(), app.tidy_talks(), app.open_part(jsonb, jsonb), app.form_fixed(uuid), app.tell_chef(uuid, boolean), app.talk_lines(public.form_entries), app.talks_full(uuid), app.welcome_dead(uuid),
  app.welcome_back(uuid), app.first_day_moved(), app.welcome_waits() from public, anon, authenticated;
grant execute on function app.reads_talk(uuid, boolean) to authenticated;   -- the read rule above calls it
revoke all on function public.read_review(uuid, integer) from public, anon;
grant execute on function public.read_review(uuid, integer) to authenticated, service_role;
notify pgrst, 'reload schema';
