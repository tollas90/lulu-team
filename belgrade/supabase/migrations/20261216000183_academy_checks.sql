-- Step 4, Academy 2+3: checks, practical check-off, paths, passport, skills in cover (owner-decided 22 Dec).
-- B1 checks (quiz): up to 10 questions, scored by the server; the right answers never reach the phone. 3 tries, then the lead.
-- B2 skills: a manager or the department lead watches and marks; the person confirms with their own PIN.
-- B3 paths: per position, an ordered list of SOP reads, checks and skills; at most 3 open tasks, 7 days each.
-- B4 passport: what a person has. It follows them to another restaurant (a transfer or rehire makes a new record).
-- B5 cover: a position or department can need a skill; others only with a written reason that the GM sees.
-- B6 SOP review date and a lead's draft become tasks; all of this is in the personal data export.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000183'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000183 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.checks') is not null then
    raise exception 'Migration 20261216000183 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- tables. No direct reading or writing at all: everything goes through the functions below (the answers are in here).
create table public.checks (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) <= 160),
  title_sr text check (length(title_sr) <= 160),
  dept text not null check (dept in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all')),
  restaurant_ids uuid[],
  sop_id uuid references public.sops(id) on delete set null,
  pass_mark int not null default 80 check (pass_mark between 50 and 100),
  questions jsonb not null default '[]',
  draft jsonb,
  status text not null default 'draft' check (status in ('draft', 'published', 'archived')),
  version int not null default 0,
  required_version int not null default 0,
  published_at timestamptz,
  published_by uuid references public.people(id) on delete set null,
  saved_by uuid references public.people(id) on delete set null,
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  check (restaurant_ids is null or cardinality(restaurant_ids) >= 1));

create table public.check_results (
  id bigint generated always as identity primary key,
  check_id uuid not null references public.checks(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  version int not null,
  score int not null check (score between 0 and 100),
  passed boolean not null,
  wrong jsonb not null default '[]',
  closed boolean not null default false,   -- a lead gave new tries: this miss no longer counts
  at timestamptz not null default now());
create index check_results_person on public.check_results (person_id, check_id);

create table public.skills (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) <= 120),
  title_sr text check (length(title_sr) <= 120),
  dept text not null check (dept in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all')),
  restaurant_ids uuid[],
  points jsonb not null default '[]',
  status text not null default 'active' check (status in ('active', 'archived')),
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  check (restaurant_ids is null or cardinality(restaurant_ids) >= 1));

create table public.skill_needs (
  id uuid primary key default gen_random_uuid(),
  skill_id uuid not null references public.skills(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  job_title text check (length(job_title) between 1 and 60),
  department_id uuid references public.departments(id) on delete cascade,
  check ((job_title is null) <> (department_id is null)));
create index skill_needs_rest on public.skill_needs (restaurant_id);

create table public.skill_checks (
  id uuid primary key default gen_random_uuid(),
  skill_id uuid not null references public.skills(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid references public.restaurants(id) on delete set null,
  result text not null check (result in ('competent', 'practise', 'again')),
  again_on date,
  note text check (length(note) <= 500),
  by_id uuid references public.people(id) on delete set null,
  at timestamptz not null default clock_timestamp(),
  confirmed_at timestamptz);
create index skill_checks_person on public.skill_checks (person_id, skill_id, at desc);

create table public.paths (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) <= 120),
  title_sr text check (length(title_sr) <= 120),
  position text not null check (length(btrim(position)) between 1 and 60),
  restaurant_id uuid references public.restaurants(id) on delete cascade,   -- null: every restaurant; else that one's extras
  items jsonb not null default '[]',                                         -- [{t: sop|check|skill, id}] in order
  status text not null default 'active' check (status in ('active', 'archived')),
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now());
create unique index paths_once on public.paths (lower(btrim(position)), coalesce(restaurant_id, '00000000-0000-0000-0000-000000000000'::uuid)) where status = 'active';

-- who has been started on their position's path (new starters and position changes; or an editor's "start for everyone")
create table public.person_paths (
  person_id uuid primary key references public.people(id) on delete cascade,
  job_title text,
  restaurant_id uuid,
  at timestamptz not null default now());

create table public.skill_overrides (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  open_shift_id uuid,
  person_id uuid not null references public.people(id) on delete cascade,
  work_date date not null,
  skills text not null,
  reason text not null check (length(btrim(reason)) between 5 and 300),
  by_id uuid references public.people(id) on delete set null,
  at timestamptz not null default now());

do $$ declare t text; begin
  foreach t in array array['checks', 'check_results', 'skills', 'skill_needs', 'skill_checks', 'paths', 'person_paths', 'skill_overrides'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- who ----------------------------------------------------------------------------------------------------------------------
create function app.ac_group() returns boolean language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(app.is_group_hr() or app.is_owner(), false) $$;

create function app.ac_member(rids uuid[]) returns boolean language sql stable security definer set search_path = public, pg_temp as
$$ select rids is null or exists (select 1 from unnest(rids) r where app.is_member(r)) $$;

create function app.check_visible(cid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select app.me() is not null and (app.ac_group()
      or (c.status <> 'archived' and app.sop_may_draft(c.dept, c.restaurant_ids))
      or (c.status = 'published' and app.ac_member(c.restaurant_ids)))
    from public.checks c where c.id = cid), false)
$$;

create function app.check_passed(cid uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.check_results r join public.checks c on c.id = r.check_id
                  where r.check_id = cid and r.person_id = pid and r.passed and r.version >= c.required_version)
$$;

create function app.check_tries_left(cid uuid, pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select greatest(0, 3 - (select count(*) from public.check_results r join public.checks c on c.id = r.check_id
     where r.check_id = cid and r.person_id = pid and not r.passed and not r.closed and r.version >= c.required_version))::int
$$;

-- none | waiting (marked competent, not yet confirmed) | verified | due (verified, date passed) | practise | again
create function app.skill_state(sid uuid, pid uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  with x as (select *, row_number() over (order by at desc, id) n from public.skill_checks where skill_id = sid and person_id = pid),
  -- a new "competent" not yet confirmed does not take away one that is
  l as (select * from x where x.n = 1 and not (x.result = 'competent' and x.confirmed_at is null and exists
          (select 1 from x y where y.n = 2 and y.result = 'competent' and y.confirmed_at is not null))
        union all select * from x where x.n = 2 and x.result = 'competent' and x.confirmed_at is not null
          and exists (select 1 from x z where z.n = 1 and z.result = 'competent' and z.confirmed_at is null))
  select coalesce((select case when result <> 'competent' then result when confirmed_at is null then 'waiting'
                               when again_on is not null and again_on < app.task_today() then 'due' else 'verified' end from l limit 1), 'none')
$$;

-- the restaurant where the person signed in may sign off this person for a skill of this department (null: not allowed)
create function app.may_sign(pid uuid, d text) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select r.id from public.people p join public.restaurants r on r.active and app.works_at(p.id, r.id)
   where p.id = pid and app.me() is not null and p.id <> app.me() and not p.is_system
     and (p.end_date is null or p.end_date >= app.task_today())
     and ((app.task_level(app.me(), r.id) in (2, 3) and app.manages(r.id))
       or exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = l.dep
                   where l.rid = r.id and case when d in ('all', 'management') then p.department_id = l.dep else dp.name ~* app.dept_re(d) end))
   order by r.id = p.restaurant_id desc, r.name limit 1
$$;

-- positions and paths -------------------------------------------------------------------------------------------------------
create function app.path_items(pid uuid) returns table (t text, id uuid, ord bigint)
language sql stable security definer set search_path = public, pg_temp as $$
  with p as (select * from public.people where people.id = pid),
  x as (select e.it ->> 't' as t, app.try_uuid(e.it ->> 'id') as iid, (pa.restaurant_id is not null)::int * 1000 + e.n as ord
          from public.paths pa join p on lower(btrim(pa.position)) = lower(btrim(p.job_title)) and (pa.restaurant_id is null or pa.restaurant_id = p.restaurant_id)
          cross join lateral jsonb_array_elements(pa.items) with ordinality e(it, n) where pa.status = 'active'),
  y as (select distinct on (x.t, x.iid) x.* from x order by x.t, x.iid, x.ord)
  select y.t, y.iid, y.ord from y, p where case y.t
      when 'sop' then exists (select 1 from public.sops s where s.id = y.iid and s.status = 'published' and (s.restaurant_ids is null or p.restaurant_id = any (s.restaurant_ids)))
      when 'check' then exists (select 1 from public.checks c where c.id = y.iid and c.status = 'published' and (c.restaurant_ids is null or p.restaurant_id = any (c.restaurant_ids)))
      when 'skill' then exists (select 1 from public.skills k where k.id = y.iid and k.status = 'active' and (k.restaurant_ids is null or p.restaurant_id = any (k.restaurant_ids)))
      else false end
   order by y.ord
$$;

create function app.item_done(t text, iid uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(case t when 'sop' then app.sop_state(iid, pid) = 'read' when 'check' then app.check_passed(iid, pid)
                         when 'skill' then app.skill_state(iid, pid) = 'verified' end, false)
$$;

create function app.item_prefix(t text, iid uuid, pid uuid) returns text language sql immutable as
$$ select case t when 'sop' then 'sop:' when 'check' then 'quiz:' else 'skill:' end || iid || ':' || pid $$;

create function app.item_names(t text, iid uuid) returns table (title text, title_sr text)
language sql stable security definer set search_path = public, pg_temp as $$
  select s.title, s.title_sr from public.sops s where t = 'sop' and s.id = iid
  union all select c.title, c.title_sr from public.checks c where t = 'check' and c.id = iid
  union all select k.title, k.title_sr from public.skills k where t = 'skill' and k.id = iid
$$;

-- a training task (made, or opened again when the same one was done before)
create function app.ac_task(pid uuid, rid uuid, k text, en text, sr text, link text, asker uuid default null) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks;
begin
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'training', k, left(en, 160), left(sr, 160), link, pid, asker, app.task_today() + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, stuck_reason = null,
    restaurant_id = excluded.restaurant_id, due_on = excluded.due_on where public.tasks.status = 'done'
  returning * into t;
  if t.id is null then return false; end if;
  perform app.task_log(t.id, 'created', pid);
  perform app.task_tell(pid, t, 'New training task', 'Novi zadatak za obuku');
  return true;
end $$;

create function app.ac_close(prefix text, pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t record;
begin
  for t in update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = pid
            where status <> 'done' and source_key like prefix || '%' returning id loop
    perform app.task_log(t.id, 'done');
  end loop;
end $$;

-- the next items of a person's path: at most 3 open at a time, 7 days each
create function app.path_sync(pid uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people; i record; nm record; n int; made int := 0; pre text; k text; link text;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not exists (select 1 from public.person_paths where person_id = pid)
     or (p.end_date is not null and p.end_date < app.task_today()) or (p.start_date is not null and p.start_date > app.task_today()) then return 0; end if;
  delete from public.tasks x where x.kind = 'training' and x.status <> 'done' and x.owner_id = pid and x.source_key like '%:path'
     and not exists (select 1 from app.path_items(pid) q where x.source_key like app.item_prefix(q.t, q.id, pid) || '%');
  for i in select * from app.path_items(pid) loop
    if app.item_done(i.t, i.id, pid) then perform app.ac_close(app.item_prefix(i.t, i.id, pid), pid); end if;
  end loop;
  select count(*) into n from app.path_items(pid) q where not app.item_done(q.t, q.id, pid)
     and exists (select 1 from public.tasks x where x.kind = 'training' and x.status <> 'done' and x.owner_id = pid and x.source_key like app.item_prefix(q.t, q.id, pid) || '%');
  for i in select * from app.path_items(pid) loop
    exit when n >= 3;
    pre := app.item_prefix(i.t, i.id, pid);
    continue when app.item_done(i.t, i.id, pid)
      or exists (select 1 from public.tasks x where x.kind = 'training' and x.status <> 'done' and x.owner_id = pid and x.source_key like pre || '%');
    select * into nm from app.item_names(i.t, i.id);
    k := pre || case i.t when 'sop' then ':' || (select required_version from public.sops where id = i.id)
                         when 'check' then ':' || (select required_version from public.checks where id = i.id) else '' end || ':path';
    link := case i.t when 'sop' then '#/academy/sop?id=' when 'check' then '#/academy/check?id=' else '#/academy/skill?id=' end || i.id;
    if app.ac_task(pid, p.restaurant_id, k,
         case i.t when 'sop' then 'Read SOP: ' when 'check' then 'Take the check: ' else 'Get checked off: ' end || nm.title,
         case i.t when 'sop' then 'Pročitaj SOP: ' when 'check' then 'Uradi proveru: ' else 'Praktična provera: ' end || coalesce(nullif(nm.title_sr, ''), nm.title), link) then
      n := n + 1; made := made + 1;
    end if;
  end loop;
  return made;
end $$;

create function app.path_sync_all() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record; n int := 0;
begin
  -- only people whose position has a path, or who still hold a task from one
  for x in select pp.person_id from public.person_paths pp join public.people q on q.id = pp.person_id
      where exists (select 1 from public.paths pa where pa.status = 'active' and lower(btrim(pa.position)) = lower(btrim(q.job_title)))
         or exists (select 1 from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = pp.person_id and k.source_key like '%:path') loop
    n := n + app.path_sync(x.person_id);
  end loop;
  return n;
end $$;

create function app.path_begin(pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.person_paths (person_id, job_title, restaurant_id) select id, job_title, restaurant_id from public.people where id = pid
  on conflict (person_id) do update set job_title = excluded.job_title, restaurant_id = excluded.restaurant_id, at = now();
  perform app.path_sync(pid);
end $$;

-- A transfer or a rehire makes a new record: receipts, results and skills go with the person.
create function app.academy_follow() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.previous_id is not null and (tg_op = 'INSERT' or new.previous_id is distinct from old.previous_id) then
    update public.sop_reads set person_id = new.id where person_id = new.previous_id;
    update public.check_results set person_id = new.id where person_id = new.previous_id;
    update public.skill_checks set person_id = new.id where person_id = new.previous_id;
    delete from public.tasks where kind = 'training' and status <> 'done' and owner_id = new.previous_id;
    delete from public.person_paths where person_id = new.previous_id;
  end if;
  -- a new starter, or a change of position or restaurant, starts that position's path
  if not new.is_system and new.job_title is not null and (tg_op = 'INSERT'
       or row(new.job_title, new.restaurant_id) is distinct from row(old.job_title, old.restaurant_id)) then
    perform app.path_begin(new.id);
  end if;
  return null;
end $$;
create trigger zz_academy_follow after insert or update of job_title, restaurant_id, previous_id on public.people
  for each row execute function app.academy_follow();

-- B1. checks ----------------------------------------------------------------------------------------------------------------
create function app.check_files(c jsonb) returns setof text language sql immutable as $$
  select x ->> 'photo' from jsonb_array_elements(case when jsonb_typeof(c -> 'questions') = 'array' then c -> 'questions' else '[]' end) x
   where coalesce(x ->> 'photo', '') <> ''
$$;

-- as typed, cleaned and checked. p_correct arrives as the place of the right answer (0 is the first).
create function app.check_clean(c jsonb, cid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  ti text := btrim(coalesce(c ->> 'title', '')); sr text := btrim(coalesce(c ->> 'title_sr', '')); d text := c ->> 'dept';
  sop public.sops; rids uuid[]; pm int; qs jsonb := '[]'; x jsonb; o jsonb; opts jsonb; n int := 0; k int; right_ int; ty text;
  en text; rs text; ph text; known text[]; f text;
begin
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if app.try_uuid(c ->> 'sop_id') is not null then
    select * into sop from public.sops where id = app.try_uuid(c ->> 'sop_id') and status <> 'archived';
    if sop.id is null then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
    d := sop.dept; rids := sop.restaurant_ids;
  else
    if jsonb_typeof(c -> 'restaurant_ids') = 'array' then
      select array_agg(distinct r.id) into rids from jsonb_array_elements_text(c -> 'restaurant_ids') v join public.restaurants r on r.id = app.try_uuid(v);
      if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
    end if;
  end if;
  if d is null or d not in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all') then raise exception 'Choose a department' using errcode = '22023'; end if;
  pm := coalesce(nullif(c ->> 'pass_mark', '')::int, 80);
  if pm < 50 or pm > 100 then raise exception 'The pass mark is between 50 and 100' using errcode = '22023'; end if;
  for x in select * from jsonb_array_elements(case when jsonb_typeof(c -> 'questions') = 'array' then c -> 'questions' else '[]' end) loop
    n := n + 1; ty := coalesce(x ->> 'type', 'single');
    en := left(btrim(coalesce(x ->> 'en', '')), 500); rs := left(btrim(coalesce(x ->> 'sr', '')), 500); ph := nullif(x ->> 'photo', '');
    if ty not in ('single', 'tf', 'photo') then raise exception 'Unknown kind of question' using errcode = '22023'; end if;
    if en = '' and rs = '' then raise exception 'Every question needs a few words' using errcode = '22023'; end if;
    if ty = 'photo' and ph is null then raise exception 'A photo question needs a photo' using errcode = '22023'; end if;
    right_ := nullif(x ->> 'correct', '')::int;
    if ty = 'tf' then
      opts := '[{"id":"a","en":"True","sr":"Tačno"},{"id":"b","en":"False","sr":"Netačno"}]';
    else
      opts := '[]'; k := 0;
      for o in select * from jsonb_array_elements(case when jsonb_typeof(x -> 'options') = 'array' then x -> 'options' else '[]' end) loop
        if btrim(coalesce(o ->> 'en', '')) = '' and btrim(coalesce(o ->> 'sr', '')) = '' then
          raise exception 'Every answer needs a few words' using errcode = '22023';
        end if;
        opts := opts || jsonb_build_array(jsonb_build_object('id', chr(97 + k), 'en', left(btrim(coalesce(o ->> 'en', '')), 300), 'sr', left(btrim(coalesce(o ->> 'sr', '')), 300)));
        k := k + 1;
      end loop;
      if k < 2 or k > 6 then raise exception 'Give 2 to 6 answers' using errcode = '22023'; end if;
    end if;
    if right_ is null or right_ < 0 or right_ >= jsonb_array_length(opts) then raise exception 'Mark the right answer for every question' using errcode = '22023'; end if;
    qs := qs || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('id', 'q' || n, 'type', ty, 'en', en, 'sr', rs, 'photo', ph,
            'critical', coalesce((x ->> 'critical')::boolean, false), 'options', opts, 'correct', chr(97 + right_))));
  end loop;
  if n < 1 or n > 10 then raise exception 'A check has 1 to 10 questions' using errcode = '22023'; end if;
  select coalesce(array_agg(z), '{}') into known from (
    select app.check_files(to_jsonb(k_)) as z from public.checks k_ where k_.id = cid
    union all select app.check_files(k_.draft) from public.checks k_ where k_.id = cid) k2;
  for f in select app.check_files(jsonb_build_object('questions', qs)) loop
    if not (f = any (known)) and not (f ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]+$' and split_part(f, '/', 1) = app.me()::text and app.storage_has('sop-files', f)) then
      raise exception 'A file did not arrive. Add it again' using errcode = '22023';
    end if;
  end loop;
  return jsonb_build_object('title', left(case when length(ti) >= 2 then ti else sr end, 160), 'title_sr', nullif(left(sr, 160), ''), 'dept', d,
    'restaurant_ids', to_jsonb(rids), 'sop_id', sop.id, 'pass_mark', pm, 'questions', qs);
end $$;

create function app.check_apply(cid uuid, c jsonb) returns void
language sql security definer set search_path = public, pg_temp as $$
  update public.checks set title = c ->> 'title', title_sr = c ->> 'title_sr', dept = c ->> 'dept',
    restaurant_ids = case when jsonb_typeof(c -> 'restaurant_ids') = 'array' then array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v) end,
    sop_id = app.try_uuid(c ->> 'sop_id'), pass_mark = (c ->> 'pass_mark')::int, questions = c -> 'questions'
   where id = cid
$$;

create function app.ac_rids(c jsonb) returns uuid[] language sql immutable as $$
  select case when jsonb_typeof(c -> 'restaurant_ids') = 'array' then array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v) end
$$;

create function public.save_check(c jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); cid uuid := app.try_uuid(c ->> 'id'); x public.checks; j jsonb;
begin
  if me_ is null or not app.sop_editor() then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  if cid is not null then
    select * into x from public.checks where id = cid for update;
    if x.id is null or x.status = 'archived' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
    if not app.sop_may_draft(x.dept, x.restaurant_ids) then raise exception 'You cannot change this check' using errcode = '42501'; end if;
  end if;
  j := app.check_clean(c, cid);
  if not app.sop_may_draft(j ->> 'dept', app.ac_rids(j)) then
    raise exception 'Choose your own restaurant and department. Only group HR writes for all restaurants' using errcode = '42501';
  end if;
  if cid is null then
    insert into public.checks (title, dept, created_by) values (j ->> 'title', j ->> 'dept', me_) returning id into cid;
    perform app.check_apply(cid, j);
  elsif x.status = 'draft' then
    perform app.check_apply(cid, j);
  end if;
  update public.checks set draft = j, saved_by = me_ where id = cid;
  return cid;
end $$;

create function app.check_task_for(c public.checks, pid uuid) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people;
begin
  select * into p from public.people where id = pid;
  if p.id is null or p.is_system or (p.end_date is not null and p.end_date < app.task_today())
     or (c.restaurant_ids is not null and not p.restaurant_id = any (c.restaurant_ids)) or app.check_passed(c.id, pid)
     or exists (select 1 from public.tasks k where k.status <> 'done' and k.kind = 'training' and k.owner_id = pid and k.source_key like app.item_prefix('check', c.id, pid) || '%') then
    return false;
  end if;
  return app.ac_task(pid, p.restaurant_id, app.item_prefix('check', c.id, pid) || ':' || c.required_version,
    'Take the check: ' || c.title, 'Uradi proveru: ' || coalesce(nullif(c.title_sr, ''), c.title), '#/academy/check?id=' || c.id, c.published_by);
end $$;

-- the checks of a procedure the person has just confirmed they read
create function app.checks_after_read(sid uuid, pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.checks;
begin
  for c in select * from public.checks where sop_id = sid and status = 'published' loop
    perform app.check_task_for(c, pid);
  end loop;
end $$;

create function public.publish_check(p_id uuid, p_again boolean default false) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.checks; d jsonb; again boolean; r record;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  d := x.draft;
  if app.me() is null or not app.sop_may_publish(x.restaurant_ids) or (d is not null and not app.sop_may_publish(app.ac_rids(d))) then
    raise exception 'A GM publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if d is null and x.version > 0 and not coalesce(p_again, false) then raise exception 'There is nothing new to publish' using errcode = '22023'; end if;
  if d is not null then perform app.check_apply(p_id, d); end if;
  again := x.version = 0 or coalesce(p_again, false);
  update public.checks set status = 'published', version = x.version + 1, required_version = case when again then x.version + 1 else required_version end,
    published_at = now(), published_by = app.me(), draft = null where id = p_id returning * into x;
  if again then delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'quiz:' || p_id || ':%'; end if;
  if x.sop_id is not null then
    for r in select distinct s.person_id from public.sop_reads s where s.sop_id = x.sop_id and app.sop_state(x.sop_id, s.person_id) = 'read' loop
      perform app.check_task_for(x, r.person_id);
    end loop;
  end if;
  perform app.path_sync_all();
  return x.version;
end $$;

create function public.archive_check(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.checks;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish(x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s checks; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.checks set status = 'archived', draft = null where id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'quiz:' || p_id || ':%' or source_key like 'tries:' || p_id || ':%');
  perform app.path_sync_all();
end $$;

create function public.check_list() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  return jsonb_build_object('can_create', app.sop_editor(), 'checks', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'title', c.title, 'title_sr', c.title_sr, 'dept', c.dept, 'status', c.status, 'restaurant_ids', c.restaurant_ids,
      'n', jsonb_array_length(c.questions), 'sop_id', c.sop_id,
      'my', case when app.check_passed(c.id, app.me()) then 'passed' when exists (select 1 from public.check_results r where r.check_id = c.id and r.person_id = app.me()) then 'failed' else 'no' end,
      'can_edit', app.sop_may_draft(c.dept, c.restaurant_ids), 'has_draft', c.draft is not null and app.sop_may_draft(c.dept, c.restaurant_ids))
      order by lower(c.title), c.id), '[]'::jsonb)
    from public.checks c where c.status <> 'archived' and app.check_visible(c.id)));
end $$;

-- what someone taking it sees: no right answers, the answers shuffled
create function public.check_get(p_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare c public.checks; me_ uuid := app.me();
begin
  select * into c from public.checks where id = p_id and status <> 'archived';
  if c.id is null or me_ is null or not app.check_visible(p_id) then return null; end if;
  return jsonb_build_object('id', c.id, 'title', c.title, 'title_sr', c.title_sr, 'dept', c.dept, 'status', c.status, 'version', c.version,
    'pass_mark', c.pass_mark, 'sop_id', c.sop_id, 'sop', (select jsonb_build_object('title', s.title, 'title_sr', s.title_sr) from public.sops s where s.id = c.sop_id),
    'restaurants', (select jsonb_agg(r.name order by r.name) from public.restaurants r where r.id = any (c.restaurant_ids)),
    'questions', (select coalesce(jsonb_agg((q - 'correct') || jsonb_build_object('options',
                    (select jsonb_agg(o order by random()) from jsonb_array_elements(q -> 'options') o)) order by n), '[]'::jsonb)
                    from jsonb_array_elements(c.questions) with ordinality e(q, n)),
    'tries_left', app.check_tries_left(p_id, me_), 'passed', app.check_passed(p_id, me_),
    'last', (select jsonb_build_object('score', r.score, 'passed', r.passed, 'at', r.at) from public.check_results r where r.check_id = p_id and r.person_id = me_ order by r.at desc, r.id desc limit 1),
    'can_edit', app.sop_may_draft(c.dept, c.restaurant_ids), 'can_publish', app.sop_may_publish(c.restaurant_ids), 'has_draft', c.draft is not null and app.sop_may_draft(c.dept, c.restaurant_ids));
end $$;

create function public.check_edit(p_id uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare c public.checks; j jsonb;
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  j := jsonb_build_object('sops', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr) order by lower(s.title)), '[]'::jsonb)
        from public.sops s where s.status <> 'archived' and app.sop_may_draft(s.dept, s.restaurant_ids)));
  if p_id is null then return j; end if;
  select * into c from public.checks where id = p_id and status <> 'archived';
  if c.id is null or not app.sop_may_draft(c.dept, c.restaurant_ids) then return null; end if;
  return j || jsonb_build_object('status', c.status, 'version', c.version, 'can_publish', app.sop_may_publish(c.restaurant_ids), 'check',
    coalesce(c.draft, to_jsonb(c)) || jsonb_build_object('id', c.id));
end $$;

create function public.submit_check(p_id uuid, p_answers jsonb, p_version int default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  me_ uuid := app.me(); c public.checks; q jsonb; n int := 0; good int := 0; wrong jsonb := '[]'; crit boolean := false;
  score int; ok boolean; left_ int; p public.people; boss uuid; t public.tasks;
begin
  select * into c from public.checks where id = p_id for share;
  if me_ is null or c.id is null or c.status <> 'published' or not app.check_visible(p_id) then
    raise exception 'This check is no longer there' using errcode = '42501';
  end if;
  if p_version is not null and p_version <> c.version then raise exception 'It changed while you were answering. Open it again' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext(me_::text || p_id::text));
  if app.check_passed(p_id, me_) then raise exception 'You have already passed this check' using errcode = '22023'; end if;
  if app.check_tries_left(p_id, me_) = 0 then raise exception 'No tries left. Your lead will talk it through with you' using errcode = '22023'; end if;
  for q in select * from jsonb_array_elements(c.questions) loop
    n := n + 1;
    if coalesce(p_answers ->> (q ->> 'id'), '') = '' then raise exception 'Answer every question' using errcode = '22023'; end if;
    if p_answers ->> (q ->> 'id') = q ->> 'correct' then good := good + 1;
    else wrong := wrong || to_jsonb(q ->> 'id'); crit := crit or coalesce((q ->> 'critical')::boolean, false);
    end if;
  end loop;
  score := round(100.0 * good / greatest(n, 1));
  ok := score >= c.pass_mark and not crit;
  insert into public.check_results (check_id, person_id, version, score, passed, wrong) values (p_id, me_, c.version, score, ok, wrong);
  left_ := app.check_tries_left(p_id, me_);
  if ok then
    perform app.ac_close(app.item_prefix('check', p_id, me_), me_);
    perform app.ac_close('tries:' || p_id || ':' || me_, me_);
    perform app.path_sync(me_);
  elsif left_ = 0 then
    select * into p from public.people where id = me_;
    select x.id into boss from public.people x where x.restaurant_id = p.restaurant_id and x.lead_department = p.department_id and x.id <> me_
       and not app.away(x.id, app.task_today()) order by x.id limit 1;
    boss := coalesce(boss, app.task_boss(p.restaurant_id, app.task_today(), array[me_]), app.task_hr(app.task_today(), array[me_]));
    if boss is not null then
      insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
      values (p.restaurant_id, 'manual', 'tries:' || p_id || ':' || me_, left('Three tries, not passed: ' || p.full_name || ' · ' || c.title, 160),
              left('Tri pokušaja bez prolaza: ' || p.full_name || ' · ' || coalesce(nullif(c.title_sr, ''), c.title), 160),
              '#/academy/passport?id=' || me_, boss, app.task_today() + 7)
      on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
      returning * into t;
      perform app.task_log(t.id, 'created', boss);
      -- no name on a lock screen
      perform app.notify(boss, 'task', t.id::text, 'Training needs you', 'Open Tasks to see it.', 'Obuka: treba tvoja pomoć', 'Otvori Zadatke da vidiš.', '#/tasks');
    end if;
  end if;
  return jsonb_build_object('passed', ok, 'score', score, 'pass_mark', c.pass_mark, 'wrong', wrong, 'critical_wrong', crit, 'tries_left', left_);
end $$;

create function public.reset_check_tries(p_id uuid, p_person uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.checks;
begin
  select * into c from public.checks where id = p_id and status = 'published';
  if c.id is null or app.may_sign(p_person, c.dept) is null then raise exception 'Only their manager or department lead can do this' using errcode = '42501'; end if;
  update public.check_results set closed = true where check_id = p_id and person_id = p_person and not passed;
  perform app.ac_close('tries:' || p_id || ':' || p_person, app.me());
  perform app.check_task_for(c, p_person);
end $$;

-- B2. skills ----------------------------------------------------------------------------------------------------------------
create function public.save_skill(s jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); sid uuid := app.try_uuid(s ->> 'id'); x public.skills; rids uuid[]; pts jsonb := '[]'; y jsonb;
  ti text := btrim(coalesce(s ->> 'title', '')); sr text := btrim(coalesce(s ->> 'title_sr', '')); d text := s ->> 'dept'; en text; rs text;
begin
  if sid is not null then
    select * into x from public.skills where id = sid and status = 'active' for update;
    if x.id is null then raise exception 'This skill is no longer there' using errcode = '22023'; end if;
  end if;
  if jsonb_typeof(s -> 'restaurant_ids') = 'array' then
    select array_agg(distinct r.id) into rids from jsonb_array_elements_text(s -> 'restaurant_ids') v join public.restaurants r on r.id = app.try_uuid(v);
    if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
  end if;
  if me_ is null or not app.sop_may_publish(rids) or (sid is not null and not app.sop_may_publish(x.restaurant_ids)) then
    raise exception 'A GM sets up skills for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if d is null or d not in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all') then raise exception 'Choose a department' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(s -> 'points') = 'array' then s -> 'points' else '[]' end) loop
    en := left(btrim(coalesce(y ->> 'en', '')), 300); rs := left(btrim(coalesce(y ->> 'sr', '')), 300);
    continue when en = '' and rs = '';
    pts := pts || jsonb_build_array(jsonb_build_object('en', en, 'sr', rs));
  end loop;
  if jsonb_array_length(pts) < 1 or jsonb_array_length(pts) > 12 then raise exception 'List 1 to 12 things to watch for' using errcode = '22023'; end if;
  if sid is null then insert into public.skills (title, dept, created_by) values (left(ti, 120), d, me_) returning id into sid; end if;
  update public.skills set title = left(case when length(ti) >= 2 then ti else sr end, 120), title_sr = nullif(left(sr, 120), ''), dept = d,
    restaurant_ids = rids, points = pts where id = sid;
  return sid;
end $$;

create function public.archive_skill(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.skills;
begin
  select * into x from public.skills where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish(x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s skills; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.skills set status = 'archived' where id = p_id;
  delete from public.skill_needs where skill_id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'skill:' || p_id || ':%'
     or source_key in (select 'skillok:' || id from public.skill_checks where skill_id = p_id union all select 'recheck:' || id from public.skill_checks where skill_id = p_id));
  perform app.path_sync_all();
end $$;

create function app.skill_visible(sid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select app.me() is not null and s.status = 'active' and (app.ac_group() or app.ac_member(s.restaurant_ids))
    from public.skills s where s.id = sid), false)
$$;

create function public.skill_list() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  return jsonb_build_object('can_create', app.ac_group() or exists (select 1 from public.restaurants r where app.is_gm(r.id)),
    'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept,
        'restaurant_ids', s.restaurant_ids, 'n', jsonb_array_length(s.points), 'my', app.skill_state(s.id, app.me())) order by lower(s.title), s.id), '[]'::jsonb)
      from public.skills s where app.skill_visible(s.id)));
end $$;

create function public.skill_get(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.skills; me_ uuid := app.me(); j jsonb;
begin
  if not app.skill_visible(p_id) then return null; end if;
  select * into s from public.skills where id = p_id;
  j := jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept, 'restaurant_ids', s.restaurant_ids,
    'restaurants', (select jsonb_agg(r.name order by r.name) from public.restaurants r where r.id = any (s.restaurant_ids)),
    'points', s.points, 'my', app.skill_state(p_id, me_), 'can_edit', app.sop_may_publish(s.restaurant_ids),
    -- the people I may sign off, with where they stand
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'restaurant', h.name,
                  'state', app.skill_state(p_id, p.id)) order by h.name, p.full_name, p.id), '[]'::jsonb)
                 from public.people p join public.restaurants h on h.id = p.restaurant_id
                where (s.restaurant_ids is null or p.restaurant_id = any (s.restaurant_ids)) and not p.is_system
                  and (p.end_date is null or p.end_date >= app.task_today()) and app.may_sign(p.id, s.dept) is not null),
    -- "needs this skill to cover", per restaurant I set it for
    'needs', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
                  'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name,
                        'on', exists (select 1 from public.skill_needs n where n.skill_id = p_id and n.department_id = d.id)) order by d.sort_order, d.name), '[]'::jsonb)
                      from public.departments d where d.restaurant_id = r.id),
                  'positions', (select coalesce(jsonb_agg(jsonb_build_object('name', y.n,
                        'on', exists (select 1 from public.skill_needs n where n.skill_id = p_id and n.restaurant_id = r.id and lower(n.job_title) = lower(y.n))) order by y.n), '[]'::jsonb)
                      from (select distinct on (lower(z.n)) z.n from (
                              select btrim(name) as n from public.positions where restaurant_id = r.id
                              union select btrim(job_title) from public.people where restaurant_id = r.id and job_title is not null and (end_date is null or end_date >= app.task_today())
                              union select job_title from public.skill_needs where restaurant_id = r.id and job_title is not null) z
                            where z.n <> '' order by lower(z.n), z.n) y)) order by r.name), '[]'::jsonb)
                 from public.restaurants r where r.active and r.kind = 'restaurant' and (s.restaurant_ids is null or r.id = any (s.restaurant_ids))
                  and (app.ac_group() or app.is_gm(r.id))));
  return j;
end $$;

create function public.set_skill_needs(p_skill uuid, p_rid uuid, p_positions text[] default '{}', p_departments uuid[] default '{}') returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid)) then raise exception 'The GM or group HR sets which shifts need a skill' using errcode = '42501'; end if;
  if not exists (select 1 from public.skills where id = p_skill and status = 'active' and (restaurant_ids is null or p_rid = any (restaurant_ids))) then
    raise exception 'This skill is not for this restaurant' using errcode = '22023';
  end if;
  delete from public.skill_needs where skill_id = p_skill and restaurant_id = p_rid;
  insert into public.skill_needs (skill_id, restaurant_id, job_title)
    select distinct p_skill, p_rid, left(btrim(x), 60) from unnest(coalesce(p_positions, '{}')) x where btrim(x) <> '';
  insert into public.skill_needs (skill_id, restaurant_id, department_id)
    select p_skill, p_rid, d.id from public.departments d where d.restaurant_id = p_rid and d.id = any (coalesce(p_departments, '{}'));
end $$;

create function public.sign_off_skill(p_skill uuid, p_person uuid, p_result text, p_again_on date default null, p_note text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); s public.skills; rid uuid; cid uuid; t public.tasks;
begin
  select * into s from public.skills where id = p_skill and status = 'active';
  if s.id is null then raise exception 'This skill is no longer there' using errcode = '22023'; end if;
  if p_person = me_ then raise exception 'You cannot sign off your own skill' using errcode = '42501'; end if;
  rid := app.may_sign(p_person, s.dept);
  if me_ is null or rid is null or (s.restaurant_ids is not null and not rid = any (s.restaurant_ids)) then
    raise exception 'Only a manager or the lead of this department signs off a skill' using errcode = '42501';
  end if;
  perform app.need_own_pin();
  if p_result is null or p_result not in ('competent', 'practise', 'again') then raise exception 'Choose a result' using errcode = '22023'; end if;
  if p_result = 'again' and p_again_on is null then raise exception 'Choose the day to check again' using errcode = '22023'; end if;
  if p_again_on is not null and p_again_on <= app.task_today() then raise exception 'Choose a day after today' using errcode = '22023'; end if;
  delete from public.tasks k using public.skill_checks o
   where o.skill_id = p_skill and o.person_id = p_person and k.status <> 'done' and k.source_key in ('skillok:' || o.id, 'recheck:' || o.id);
  insert into public.skill_checks (skill_id, person_id, restaurant_id, result, again_on, note, by_id)
  values (p_skill, p_person, rid, p_result, case when p_result <> 'practise' then p_again_on end, nullif(left(btrim(p_note), 500), ''), me_) returning id into cid;
  perform app.ac_task(p_person, rid, 'skillok:' || cid, 'Confirm your check-off: ' || s.title,
    'Potvrdi praktičnu proveru: ' || coalesce(nullif(s.title_sr, ''), s.title), '#/academy/confirm?id=' || cid, me_);
  perform app.recheck_tasks();
  return cid;
end $$;

-- "check again" becomes a task of whoever signed (a week ahead of an end date; at once when not yet passed)
create function app.recheck_tasks() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record; who uuid; n int := 0; tid uuid;
begin
  for x in select c.*, s.title, s.title_sr, p.full_name from public.skill_checks c join public.skills s on s.id = c.skill_id and s.status = 'active'
      join public.people p on p.id = c.person_id and (p.end_date is null or p.end_date >= app.task_today())
     where c.again_on is not null and (c.result = 'again' or c.again_on <= app.task_today() + 7)
       and not exists (select 1 from public.skill_checks n2 where n2.skill_id = c.skill_id and n2.person_id = c.person_id and n2.at > c.at) loop
    who := case when x.by_id is not null and app.task_level(x.by_id, x.restaurant_id) is not null then x.by_id
                else app.task_boss(x.restaurant_id, app.task_today(), array[x.person_id]) end;
    continue when who is null;
    insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
    values (x.restaurant_id, 'manual', 'recheck:' || x.id, left('Check again: ' || x.full_name || ' · ' || x.title, 160),
            left('Proveri ponovo: ' || x.full_name || ' · ' || coalesce(nullif(x.title_sr, ''), x.title), 160),
            '#/academy/signoff?skill=' || x.skill_id || '&person=' || x.person_id, who, greatest(x.again_on, app.task_today()))
    on conflict (source_key) where source_key is not null do nothing returning id into tid;
    if tid is not null then perform app.task_log(tid, 'created', who); n := n + 1; end if;
    tid := null;
  end loop;
  return n;
end $$;

create function public.skill_check_get(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare c public.skill_checks; s public.skills;
begin
  select * into c from public.skill_checks where id = p_id;
  if c.id is null or app.me() is null then return null; end if;
  if not (app.me() in (c.person_id, c.by_id) or app.ac_group() or app.manages(c.restaurant_id)) then return null; end if;
  select * into s from public.skills where id = c.skill_id;
  return jsonb_build_object('id', c.id, 'skill_id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'points', s.points, 'result', c.result,
    'again_on', c.again_on, 'note', c.note, 'at', c.at, 'confirmed_at', c.confirmed_at, 'mine', c.person_id = app.me(),
    'by', (select full_name from public.people where id = c.by_id), 'person', (select full_name from public.people where id = c.person_id),
    'latest', not exists (select 1 from public.skill_checks n where n.skill_id = c.skill_id and n.person_id = c.person_id and n.at > c.at));
end $$;

-- the person confirms that it happened: a tap and their own PIN (managers: their 2-step session). null: wrong PIN
create function public.confirm_skill_check(p_id uuid, p_pin text default null) returns timestamptz
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); c public.skill_checks;
begin
  select * into c from public.skill_checks where id = p_id for update;
  if me_ is null or c.id is null or c.person_id is distinct from me_ then raise exception 'Only the person who was checked confirms it' using errcode = '42501'; end if;
  if c.confirmed_at is not null then return c.confirmed_at; end if;
  if exists (select 1 from public.skill_checks n where n.skill_id = c.skill_id and n.person_id = me_ and n.at > c.at) then
    raise exception 'There is a newer check-off. Open that one' using errcode = '22023';
  end if;
  perform app.need_own_pin(c.by_id);
  if not app.check_my_pin(p_pin) then return null; end if;
  update public.skill_checks set confirmed_at = now() where id = p_id;
  perform app.ac_close('skillok:' || p_id, me_);
  if app.skill_state(c.skill_id, me_) = 'verified' then perform app.ac_close(app.item_prefix('skill', c.skill_id, me_), me_); end if;
  perform app.path_sync(me_);
  return now();
end $$;

-- B3. paths ------------------------------------------------------------------------------------------------------------------
create function app.path_may_edit(rid uuid) returns boolean language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(app.ac_group() or (rid is not null and app.is_gm(rid)), false) $$;

create function public.save_path(p jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); pid uuid := app.try_uuid(p ->> 'id'); x public.paths; rid uuid := app.try_uuid(p ->> 'restaurant_id');
  pos text := btrim(coalesce(p ->> 'position', '')); it jsonb := '[]'; y jsonb; r record;
begin
  if pid is not null then
    select * into x from public.paths where id = pid and status = 'active' for update;
    if x.id is null then raise exception 'This path is no longer there' using errcode = '22023'; end if;
    if not app.path_may_edit(x.restaurant_id) then raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501'; end if;
  end if;
  if me_ is null or not app.path_may_edit(rid) then raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501'; end if;
  if length(pos) < 1 then raise exception 'Choose a position' using errcode = '22023'; end if;
  for y in select * from jsonb_array_elements(case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]' end) loop
    if not exists (select 1 from app.item_names(y ->> 't', app.try_uuid(y ->> 'id'))) then raise exception 'One of the items is no longer there' using errcode = '22023'; end if;
    continue when it @> jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
    it := it || jsonb_build_array(jsonb_build_object('t', y ->> 't', 'id', y ->> 'id'));
  end loop;
  if jsonb_array_length(it) < 1 or jsonb_array_length(it) > 60 then raise exception 'Add 1 to 60 items' using errcode = '22023'; end if;
  if exists (select 1 from public.paths o where o.status = 'active' and lower(btrim(o.position)) = lower(pos) and o.restaurant_id is not distinct from rid and o.id is distinct from pid) then
    raise exception 'This position already has a path: change that one' using errcode = '23505';
  end if;
  if pid is null then insert into public.paths (title, position, created_by) values (pos, left(pos, 60), me_) returning id into pid; end if;
  update public.paths set title = coalesce(nullif(left(btrim(p ->> 'title'), 120), ''), pos), title_sr = nullif(left(btrim(p ->> 'title_sr'), 120), ''),
    position = left(pos, 60), restaurant_id = rid, items = it where id = pid;
  -- people already started on their path get the change
  for r in select pp.person_id from public.person_paths pp join public.people q on q.id = pp.person_id
            where lower(btrim(q.job_title)) in (lower(pos), lower(btrim(x.position))) loop
    perform app.path_sync(r.person_id);
  end loop;
  return pid;
end $$;

create function public.archive_path(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.paths;
begin
  select * into x from public.paths where id = p_id for update;
  if x.id is null or app.me() is null or not app.path_may_edit(x.restaurant_id) then
    raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501';
  end if;
  update public.paths set status = 'archived' where id = p_id;
  perform app.path_sync_all();
end $$;

-- people already in the position before the path existed: an editor starts them
create function public.start_path(p_id uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.paths; r record; n int := 0;
begin
  select * into x from public.paths where id = p_id and status = 'active';
  if x.id is null or app.me() is null or not app.path_may_edit(x.restaurant_id) then
    raise exception 'Group HR or an owner writes group paths; a GM their restaurant''s extras' using errcode = '42501';
  end if;
  for r in select q.id from public.people q join public.restaurants h on h.id = q.restaurant_id and h.active
            where not q.is_system and lower(btrim(q.job_title)) = lower(btrim(x.position)) and (x.restaurant_id is null or q.restaurant_id = x.restaurant_id)
              and (q.end_date is null or q.end_date >= app.task_today()) loop
    perform app.path_begin(r.id); n := n + 1;
  end loop;
  return n;
end $$;

create function public.path_list() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare g boolean := app.ac_group(); mine uuid[];
begin
  mine := array(select r.id from public.restaurants r where r.active and r.kind = 'restaurant' and (g or app.is_gm(r.id)));
  if app.me() is null or cardinality(mine) = 0 then raise exception 'Group HR, owners and GMs look after paths' using errcode = '42501'; end if;
  return jsonb_build_object('group', g,
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb) from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(y.n order by y.n), '[]'::jsonb) from (select distinct on (lower(z.n)) z.n from (
        select btrim(name) as n from public.positions where restaurant_id = any (mine)
        union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null and (end_date is null or end_date >= app.task_today())) z
        where z.n <> '' order by lower(z.n), z.n) y),
    'paths', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'title_sr', p.title_sr, 'position', p.position, 'restaurant_id', p.restaurant_id,
          'restaurant', (select name from public.restaurants where id = p.restaurant_id), 'can_edit', app.path_may_edit(p.restaurant_id),
          'people', (select count(*) from public.people q where not q.is_system and lower(btrim(q.job_title)) = lower(btrim(p.position))
                        and q.restaurant_id = any (mine) and (p.restaurant_id is null or q.restaurant_id = p.restaurant_id) and (q.end_date is null or q.end_date >= app.task_today())),
          'items', (select coalesce(jsonb_agg(jsonb_build_object('t', e.it ->> 't', 'id', e.it ->> 'id', 'title', nm.title, 'title_sr', nm.title_sr) order by e.n), '[]'::jsonb)
                      from jsonb_array_elements(p.items) with ordinality e(it, n) cross join lateral app.item_names(e.it ->> 't', app.try_uuid(e.it ->> 'id')) nm))
        order by lower(p.position), p.restaurant_id nulls first), '[]'::jsonb) from public.paths p where p.status = 'active' and (p.restaurant_id is null or p.restaurant_id = any (mine))),
    'options', (select coalesce(jsonb_agg(o order by o ->> 't', lower(o ->> 'title')), '[]'::jsonb) from (
        select jsonb_build_object('t', 'sop', 'id', id, 'title', title, 'title_sr', title_sr) o from public.sops where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'check', 'id', id, 'title', title, 'title_sr', title_sr) from public.checks where status = 'published' and (restaurant_ids is null or restaurant_ids && mine)
        union all select jsonb_build_object('t', 'skill', 'id', id, 'title', title, 'title_sr', title_sr) from public.skills where status = 'active' and (restaurant_ids is null or restaurant_ids && mine)) z));
end $$;

-- B4. passport and the team view ---------------------------------------------------------------------------------------------
create function public.passport(p_person uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people; pid uuid := coalesce(p_person, app.me()); boss boolean; lead_ boolean;
begin
  select * into p from public.people where id = pid;
  if me_ is null or p.id is null then raise exception 'Your access does not cover this person' using errcode = '42501'; end if;
  boss := app.manages(p.restaurant_id) or app.ac_group();
  lead_ := pid <> me_ and app.may_sign(pid, 'all') is not null;
  if not (pid = me_ or boss or lead_ or exists (select 1 from public.skills s where s.status = 'active' and app.may_sign(pid, s.dept) is not null)) then
    raise exception 'Your access does not cover this person' using errcode = '42501';
  end if;
  return jsonb_build_object('person_id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'mine', pid = me_,
    'restaurant', (select name from public.restaurants where id = p.restaurant_id),
    'sops', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'at', l.at, 'version', l.version,
                  'current', l.version >= s.required_version) order by lower(s.title)), '[]'::jsonb)
               from public.sops s join lateral (select r.at, r.version from public.sop_reads r where r.sop_id = s.id and r.person_id = pid order by r.version desc, r.at desc limit 1) l on true),
    'checks', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'title_sr', c.title_sr, 'at', l.at, 'score', l.score,
                  'current', l.version >= c.required_version) order by lower(c.title)), '[]'::jsonb)
               from public.checks c join lateral (select r.at, r.score, r.version from public.check_results r where r.check_id = c.id and r.person_id = pid and r.passed order by r.version desc, r.at desc limit 1) l on true),
    'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'state', app.skill_state(s.id, pid),
                  'at', l.at, 'by', (select full_name from public.people where id = l.by_id), 'again_on', l.again_on, 'note', case when pid = me_ or boss or l.by_id = me_ then l.note end,
                  'restaurant', (select name from public.restaurants where id = l.restaurant_id),
                  'confirm', case when pid = me_ and l.confirmed_at is null then l.id end) order by lower(s.title)), '[]'::jsonb)
               from public.skills s join lateral (select * from public.skill_checks c where c.skill_id = s.id and c.person_id = pid order by c.at desc limit 1) l on true),
    'paths', (select coalesce(jsonb_agg(jsonb_build_object('t', i.t, 'id', i.id, 'title', nm.title, 'title_sr', nm.title_sr, 'done', app.item_done(i.t, i.id, pid)) order by i.ord), '[]'::jsonb)
               from app.path_items(pid) i cross join lateral app.item_names(i.t, i.id) nm),
    'can_sign', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr) order by lower(s.title)), '[]'::jsonb)
               from public.skills s where s.status = 'active' and app.may_sign(pid, s.dept) is not null
                 and (s.restaurant_ids is null or app.may_sign(pid, s.dept) = any (s.restaurant_ids))),
    'stuck', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'title_sr', c.title_sr, 'can_reset', app.may_sign(pid, c.dept) is not null)), '[]'::jsonb)
               from public.checks c where c.status = 'published' and app.check_tries_left(c.id, pid) = 0 and not app.check_passed(c.id, pid)));
end $$;

create function public.team_training(p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); boss boolean; dep uuid;
begin
  boss := app.ac_group() or (app.manages(p_rid) and coalesce(app.task_level(me_, p_rid), 0) in (2, 3, 5));
  select l.dep into dep from app.lead_dept() l where l.rid = p_rid;
  if me_ is null or not (boss or dep is not null) then raise exception 'Managers and department leads see this' using errcode = '42501'; end if;
  return jsonb_build_object('boss', boss,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title,
          'done', x.done, 'total', x.total,
          'overdue', (select count(*) from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = p.id and k.due_on < app.task_today()),
          'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'state', y.st, 'again_on', l.again_on) order by lower(s.title)), '[]'::jsonb)
                       from public.skills s join lateral (select c.again_on from public.skill_checks c where c.skill_id = s.id and c.person_id = p.id order by c.at desc limit 1) l on true
                       cross join lateral (select app.skill_state(s.id, p.id) as st) y
                      where s.status = 'active' and (y.st in ('due', 'again', 'waiting', 'practise') or l.again_on <= app.task_today() + 30)))
        order by p.full_name, p.id), '[]'::jsonb)
      from public.people p
      cross join lateral (select count(*) filter (where app.item_done(i.t, i.id, p.id)) as done, count(*) as total from app.path_items(p.id) i) x
     where p.restaurant_id = p_rid and not p.is_system and (p.end_date is null or p.end_date >= app.task_today()) and (boss or p.department_id = dep)),
    'overrides', case when boss then (select coalesce(jsonb_agg(jsonb_build_object('at', o.at, 'day', o.work_date, 'name', p.full_name, 'skills', o.skills, 'reason', o.reason,
          'by', (select full_name from public.people where id = o.by_id)) order by o.at desc), '[]'::jsonb)
        from public.skill_overrides o join public.people p on p.id = o.person_id where o.restaurant_id = p_rid and o.at > now() - interval '60 days') else '[]'::jsonb end);
end $$;

-- B5. skills in cover ---------------------------------------------------------------------------------------------------------
-- the needed skills this person does not have for a shift of this position or department (null: nothing missing)
create function app.skill_missing(rid uuid, job text, dep uuid, pid uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select string_agg(s.title, ', ' order by lower(s.title)) from public.skills s
   where s.status = 'active' and exists (select 1 from public.skill_needs n where n.skill_id = s.id and n.restaurant_id = rid
            and (lower(n.job_title) = lower(btrim(job)) or n.department_id = dep))
     and app.skill_state(s.id, pid) <> 'verified'
$$;

create function app.skill_missing_json(rid uuid, job text, dep uuid, pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_agg(jsonb_build_object('title', s.title, 'title_sr', s.title_sr) order by lower(s.title)) from public.skills s
   where s.status = 'active' and exists (select 1 from public.skill_needs n where n.skill_id = s.id and n.restaurant_id = rid
            and (lower(n.job_title) = lower(btrim(job)) or n.department_id = dep))
     and app.skill_state(s.id, pid) <> 'verified'
$$;

drop function public.cover_candidates(uuid);
create function public.cover_candidates(oid uuid)
returns table(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text, phone text, missing jsonb)
language sql stable security definer set search_path = public, pg_temp as $$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o),
  c as (
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id as same,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1) as hrs,
         app.starter_block(p.id) as blk, p.phone, app.skill_missing_json(o.restaurant_id, o.job_title, o.department_id, p.id) as miss
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person and not p.off_rota
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date))
  select * from c order by c.miss is not null, c.same desc, c.blk nulls first, c.hrs, c.full_name
  limit 40
$$;
revoke all on function public.cover_candidates(uuid) from public, anon;
grant execute on function public.cover_candidates(uuid) to authenticated;

do $$ declare def text := pg_get_functiondef('public.cover_elsewhere(uuid)'::regprocedure); begin
  if position('asked boolean)' in def) = 0 or position('open_shift_id = o.id and b.person_id = p.id and b.answer is null)' in def) = 0 then
    raise exception 'patch: cover_elsewhere has changed';
  end if;
  def := replace(def, 'asked boolean)', 'asked boolean, missing jsonb)');
  def := replace(def, 'open_shift_id = o.id and b.person_id = p.id and b.answer is null)',
    'open_shift_id = o.id and b.person_id = p.id and b.answer is null),
         app.skill_missing_json(o.restaurant_id, o.job_title, o.department_id, p.id)');
  drop function public.cover_elsewhere(uuid);
  execute def;
end $$;
revoke all on function public.cover_elsewhere(uuid) from public, anon;
grant execute on function public.cover_elsewhere(uuid) to authenticated;

select pg_temp.patch('public.fill_open_shift(uuid,uuid)'::regprocedure,
  $a$  insert into public.shifts$a$,
  $b$  if app.skill_missing(o.restaurant_id, o.job_title, o.department_id, pid) is not null
     and not exists (select 1 from public.skill_overrides v where v.open_shift_id = oid and v.person_id = pid) then
    raise exception 'This person does not have the needed skill. Give a reason to give them the shift anyway' using errcode = '23514';
  end if;
  insert into public.shifts$b$);
select pg_temp.patch('public.ask_borrow(uuid,uuid,text)'::regprocedure,
  $a$  select * into p from public.people where id = pid;$a$,
  $b$  if app.skill_missing(o.restaurant_id, o.job_title, o.department_id, pid) is not null
     and not exists (select 1 from public.skill_overrides v where v.open_shift_id = oid and v.person_id = pid) then
    raise exception 'This person does not have the needed skill. Give a reason to give them the shift anyway' using errcode = '23514';
  end if;
  select * into p from public.people where id = pid;$b$);

create function app.skill_override(oid uuid, pid uuid, reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare o public.open_shifts; miss text; why text := btrim(coalesce(reason, ''));
begin
  select * into o from public.open_shifts where id = oid and filled_at is null for update;
  if o.id is null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if app.me() is null or not app.manages(o.restaurant_id) then raise exception 'Only a manager can give the shift without the skill' using errcode = '42501'; end if;
  miss := app.skill_missing(o.restaurant_id, o.job_title, o.department_id, pid);
  if miss is null then return; end if;
  if length(why) < 5 then raise exception 'Write the reason in a few words' using errcode = '22023'; end if;
  insert into public.skill_overrides (restaurant_id, open_shift_id, person_id, work_date, skills, reason, by_id)
  values (o.restaurant_id, oid, pid, o.work_date, miss, left(why, 300), app.me());
  perform app.notify(ra.person_id, 'skill_override', oid::text || ':' || pid, 'Cover without the needed skill', 'Open Academy, Team training to see it.',
            'Zamena bez potrebne veštine', 'Otvori Akademiju, Obuka tima.', '#/academy/team?r=' || o.restaurant_id)
     from public.role_assignments ra where ra.restaurant_id = o.restaurant_id and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id <> app.me();
end $$;

create function public.fill_open_shift_anyway(oid uuid, pid uuid, p_reason text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.skill_override(oid, pid, p_reason);
  return public.fill_open_shift(oid, pid);
end $$;

create function public.ask_borrow_anyway(oid uuid, pid uuid, p_note text, p_reason text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.skill_override(oid, pid, p_reason);
  return public.ask_borrow(oid, pid, p_note);
end $$;

-- B6. SOP review date and a lead's draft become tasks ------------------------------------------------------------------------
create function app.sop_review_tasks() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record; t public.tasks; n int := 0;
begin
  delete from public.tasks k where k.status <> 'done' and k.source_key like 'sopreview:%'
     and not exists (select 1 from public.sops s where s.status = 'published' and k.source_key = 'sopreview:' || s.id || ':' || s.review_on);
  for x in select s.*, p.restaurant_id as home from public.sops s join public.people p on p.id = s.owner_id
      where s.status = 'published' and s.review_on <= app.task_today() + 7 and (p.end_date is null or p.end_date >= app.task_today()) loop
    t := null;
    insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
    values (x.home, 'manual', 'sopreview:' || x.id || ':' || x.review_on, left('Review SOP: ' || x.title, 160),
            left('Pregledaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160), '#/academy/sop?id=' || x.id, x.owner_id, greatest(x.review_on, app.task_today()))
    on conflict (source_key) where source_key is not null do nothing returning * into t;
    if t.id is not null then
      perform app.task_log(t.id, 'created', x.owner_id);
      perform app.task_tell(x.owner_id, t, 'A procedure is due for review', 'Vreme je da se pregleda procedura');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- a draft saved by someone who cannot publish it goes to the GM
create function app.sop_draft_told() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.sops; t public.tasks; rid uuid; gm uuid; rids uuid[];
begin
  if tg_op = 'DELETE' then
    perform app.ac_close('sopdraft:' || old.sop_id, app.me());
    return null;
  end if;
  rids := app.ac_rids(new.content);
  if app.me() is null or app.sop_may_publish(rids) then return null; end if;
  rid := rids[1];
  gm := app.task_gm(rid, app.task_today(), array[app.me()]);
  if gm is null then return null; end if;
  select * into s from public.sops where id = new.sop_id;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'manual', 'sopdraft:' || new.sop_id, left('Review SOP draft: ' || (new.content ->> 'title'), 160),
          left('Pregledaj nacrt SOP-a: ' || coalesce(new.content ->> 'title_sr', new.content ->> 'title'), 160),
          '#/academy/sop?id=' || new.sop_id, gm, app.me(), app.task_today() + 3)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, stuck_reason = null,
    title = excluded.title, title_sr = excluded.title_sr, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is not null then
    perform app.task_log(t.id, 'created', gm);
    perform app.task_tell(gm, t, 'A procedure draft waits for you', 'Nacrt procedure čeka tebe');
  end if;
  return null;
end $$;
create trigger zz_sop_draft_told after insert or update or delete on public.sop_drafts for each row execute function app.sop_draft_told();

-- the SOP library of 182 joins in: a read can start a check; path tasks are not swept away by the audience rule
select pg_temp.patch('app.sop_make_tasks(uuid)'::regprocedure,
  $a$and k.source_key not like '%:re:%'$a$, $b$and k.source_key not like '%:re:%' and k.source_key not like '%:path'$b$);
select pg_temp.patch('public.confirm_sop_read(uuid,text,int)'::regprocedure,
  $a$  return now();$a$,
  $b$  perform app.checks_after_read(p_id, me_);
  perform app.path_sync(me_);
  return now();$b$);
select pg_temp.patch('public.publish_sop(uuid,boolean)'::regprocedure,
  $a$  return x.version;$a$,
  $b$  perform app.path_sync_all();
  perform app.sop_review_tasks();
  return x.version;$b$);
select pg_temp.patch('public.archive_sop(uuid)'::regprocedure,
  $a$  delete from public.sop_drafts where sop_id = p_id;$a$,
  $b$  delete from public.sop_drafts where sop_id = p_id;
  perform app.sop_review_tasks();
  perform app.path_sync_all();$b$);

-- lock screens: the lead's "three tries" and "check again" tasks carry a name, so the message does not
do $$ declare def text := pg_get_functiondef('app.task_tell(uuid,public.tasks,text,text)'::regprocedure); begin
  if position('t.kind = ''derived''' in def) = 0 then raise exception 'patch: task_tell has changed'; end if;
  execute replace(def, 't.kind = ''derived''', '(t.kind = ''derived'' or coalesce(t.source_key, '''') ~ ''^(tries|recheck):'')');
end $$;

-- photos in check questions use the SOP file store
create or replace function app.sees_sop_file(n text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select split_part(n, '/', 1) = app.me()::text
      or exists (select 1 from public.sops s where (s.pdf_path = n or s.steps @> jsonb_build_array(jsonb_build_object('photo', n))) and app.sop_visible(s.id))
      or exists (select 1 from public.sop_drafts d join public.sops s on s.id = d.sop_id
                  where n in (select app.sop_files(d.content)) and app.sop_may_draft(s.dept, s.restaurant_ids))
      or exists (select 1 from public.checks c where c.questions @> jsonb_build_array(jsonb_build_object('photo', n)) and app.check_visible(c.id))
      or exists (select 1 from public.checks c where n in (select app.check_files(c.draft)) and app.sop_may_draft(c.dept, c.restaurant_ids))
$$;

-- personal data export: receipts, check results and skills
create function app.academy_data_of(pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'procedures_read', (select coalesce(jsonb_agg(jsonb_build_object('title', s.title, 'version', r.version, 'at', r.at) order by r.at), '[]')
                          from public.sop_reads r join public.sops s on s.id = r.sop_id where r.person_id = pid),
    'check_results', (select coalesce(jsonb_agg(jsonb_build_object('title', c.title, 'version', r.version, 'score', r.score, 'passed', r.passed, 'at', r.at) order by r.at), '[]')
                          from public.check_results r join public.checks c on c.id = r.check_id where r.person_id = pid),
    'skills', (select coalesce(jsonb_agg(jsonb_build_object('skill', s.title, 'result', c.result, 'note', c.note, 'check_again_on', c.again_on, 'at', c.at,
                          'confirmed_at', c.confirmed_at, 'by', (select full_name from public.people where id = c.by_id)) order by c.at), '[]')
                          from public.skill_checks c join public.skills s on s.id = c.skill_id where c.person_id = pid),
    'shifts_given_without_a_skill', (select coalesce(jsonb_agg(jsonb_build_object('day', o.work_date, 'skills', o.skills, 'reason', o.reason, 'at', o.at) order by o.at), '[]')
                          from public.skill_overrides o where o.person_id = pid))
$$;
select pg_temp.patch('app.person_data_more(uuid)'::regprocedure,
  $a$'pin', (select$a$, $b$'academy', app.academy_data_of(pid),
    'pin', (select$b$);

-- every morning: new starters whose first day came, the next items, check-again and review dates
create function app.academy_nightly() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.path_sync_all();
  perform app.recheck_tasks();
  perform app.sop_review_tasks();
end $$;
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-academy';
    perform cron.schedule('belgrade-academy', '35 4 * * *', 'select app.academy_nightly()');
  end if;
end $cron$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('ac_group', 'ac_member', 'check_visible', 'check_passed', 'check_tries_left', 'skill_state', 'may_sign', 'path_items', 'item_done', 'item_prefix',
        'item_names', 'ac_task', 'ac_close', 'path_sync', 'path_sync_all', 'path_begin', 'academy_follow', 'check_files', 'check_clean', 'check_apply', 'ac_rids',
        'check_task_for', 'checks_after_read', 'skill_visible', 'recheck_tasks', 'path_may_edit', 'skill_missing', 'skill_missing_json', 'skill_override',
        'sop_review_tasks', 'sop_draft_told', 'academy_data_of', 'academy_nightly') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace
      and p.proname in ('save_check', 'publish_check', 'archive_check', 'check_list', 'check_get', 'check_edit', 'submit_check', 'reset_check_tries',
        'save_skill', 'archive_skill', 'skill_list', 'skill_get', 'set_skill_needs', 'sign_off_skill', 'skill_check_get', 'confirm_skill_check',
        'save_path', 'archive_path', 'start_path', 'path_list', 'passport', 'team_training', 'fill_open_shift_anyway', 'ask_borrow_anyway') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- an older app shows "Done" on training tasks and cannot open the new ones
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 103 $$;

commit;
