-- Step 3, Academy 1: the SOP library (owner-decided 22 Dec).
-- A1 sops (what staff read), sop_drafts (what editors are working on), sop_versions (what was published), sop_reads (receipts).
-- A2 who edits: group HR and owners everything; a GM the SOPs of their own restaurant; a kitchen or bar lead drafts their
--    department's SOPs for their restaurant. A lead never publishes. All writes go through functions.
-- A3 publishing makes one 'training' task per person the SOP applies to (step 2 tasks); reading ends with a tap and the
--    person's own PIN, which writes the receipt and closes the task. A nightly job covers new starters and moves.
-- A4 an audit finding can ask a named person to read an SOP again.
-- A5 private bucket sop-files: photos and PDFs.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000182'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000182 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.sops') is not null then
    raise exception 'Migration 20261216000182 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- A1. tables ---------------------------------------------------------------------------------------------------------------
create table public.sops (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) <= 160),
  title_sr text check (length(title_sr) <= 160),
  dept text not null check (dept in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all')),
  restaurant_ids uuid[],                              -- null: all restaurants (a group SOP)
  positions text[] not null default '{}',             -- job titles; empty: everyone in the department
  steps jsonb not null default '[]',                  -- [{en, sr, photo, critical}]
  pdf_path text,
  owner_id uuid references public.people(id) on delete set null,
  review_on date,
  status text not null default 'draft' check (status in ('draft', 'published', 'archived')),
  version int not null default 0,                     -- the version staff see
  required_version int not null default 0,            -- a receipt for this version or a later one counts
  published_at timestamptz,
  published_by uuid references public.people(id) on delete set null,
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  check (restaurant_ids is null or cardinality(restaurant_ids) >= 1));

create table public.sop_drafts (
  sop_id uuid primary key references public.sops(id) on delete cascade,
  content jsonb not null,
  saved_by uuid references public.people(id) on delete set null,
  saved_at timestamptz not null default now());

create table public.sop_versions (
  sop_id uuid not null references public.sops(id) on delete cascade,
  version int not null,
  content jsonb not null,
  reread boolean not null,
  published_by uuid references public.people(id) on delete set null,
  published_at timestamptz not null default now(),
  primary key (sop_id, version));

create table public.sop_reads (
  id bigint generated always as identity primary key,
  sop_id uuid not null references public.sops(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  version int not null,
  at timestamptz not null default now());
create index sop_reads_sop on public.sop_reads (sop_id, person_id, version);
create index sop_reads_person on public.sop_reads (person_id);

-- A2. who -------------------------------------------------------------------------------------------------------------------
create function app.dept_re(d text) returns text language sql immutable as $$
  select case d when 'kitchen' then '(kitchen|kuhinj|pastry|poslasti)' when 'bar' then '(^|\s)(bar|šank)'
                when 'floor' then '(floor|sala|service|servis)' when 'stewarding' then '(steward|sudoper|pranj|dishw)'
                when 'management' then '(manag|menad|uprav)' end
$$;

create function app.is_gm(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.strong_session() and exists (select 1 from public.role_assignments ra
    where ra.person_id = app.me() and ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra)), false)
$$;

-- may publish, archive: group HR and owners; a GM when every restaurant of the SOP is theirs
create function app.sop_may_publish(rids uuid[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.is_group_hr() or app.is_owner()
    or (cardinality(rids) >= 1 and (select bool_and(app.is_gm(r)) from unnest(rids) r)), false)
$$;

-- may write a draft: the above, and a kitchen or bar lead for their own department at their own restaurant
create function app.sop_may_draft(d text, rids uuid[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.sop_may_publish(rids) or coalesce(d in ('kitchen', 'bar') and cardinality(rids) = 1 and exists (
    select 1 from app.lead_dept() l join public.departments dp on dp.id = l.dep
     where l.rid = rids[1] and dp.name ~* app.dept_re(d)), false)
$$;

create function app.sop_editor() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.is_group_hr() or app.is_owner()
    or exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and app.is_gm(ra.restaurant_id))
    or exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = l.dep
                where dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')), false)
$$;

-- read: published and for a restaurant the person works at; editors also see what they may draft
create function app.sop_visible(sid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select app.me() is not null and (app.is_group_hr() or app.is_owner()
      or (s.status <> 'archived' and app.sop_may_draft(s.dept, s.restaurant_ids))
      or (s.status = 'published' and (s.restaurant_ids is null or exists (select 1 from unnest(s.restaurant_ids) r where app.is_member(r)))))
    from public.sops s where s.id = sid), false)
$$;

-- who must read it: home restaurant, then positions when chosen, otherwise the department
create function app.sop_audience(s public.sops, only_person uuid default null) returns table (person_id uuid, restaurant_id uuid)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.restaurant_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active
   where not p.is_system
     and (only_person is null or p.id = only_person)
     and (p.end_date is null or p.end_date >= app.task_today())
     and (p.start_date is null or p.start_date <= app.task_today())
     and case when s.restaurant_ids is null then r.kind <> 'head_office' else r.id = any (s.restaurant_ids) end
     and case
       when cardinality(s.positions) > 0 then exists (select 1 from unnest(s.positions) x where lower(btrim(x)) = lower(btrim(p.job_title)))
       when s.dept = 'all' then true
       else exists (select 1 from public.departments dp where dp.id in (p.department_id, p.lead_department) and dp.name ~* app.dept_re(s.dept))
         or (s.dept = 'management' and exists (select 1 from public.role_assignments ra where ra.person_id = p.id
               and (ra.restaurant_id = p.restaurant_id or ra.restaurant_id is null) and ra.role::text in ('gm', 'manager') and app.role_live(ra)))
     end
$$;

create function app.sop_state(sid uuid, pid uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case when max(r.version) >= s.required_version then 'read' when max(r.version) is not null then 'old' else 'no' end
    from public.sops s left join public.sop_reads r on r.sop_id = s.id and r.person_id = pid
   where s.id = sid group by s.required_version
$$;

-- whose readers the person signed in may see (worked out once per list: app.manages is not cheap)
create function app.sop_boss_of() returns uuid[]
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.is_group_hr() or app.is_owner() then array(select id from public.restaurants)
              else array(select id from public.restaurants where app.manages(id)) end
$$;

-- row rules: writes only through the functions below
alter table public.sops enable row level security;
alter table public.sop_drafts enable row level security;
alter table public.sop_versions enable row level security;
alter table public.sop_reads enable row level security;
revoke all on public.sops, public.sop_drafts, public.sop_versions, public.sop_reads from public, anon, authenticated;
grant select on public.sops, public.sop_drafts, public.sop_versions, public.sop_reads to authenticated;
create policy sops_sel on public.sops for select to authenticated using (app.sop_visible(id));
create policy sop_drafts_sel on public.sop_drafts for select to authenticated
  using (exists (select 1 from public.sops s where s.id = sop_id and app.sop_may_draft(s.dept, s.restaurant_ids)));
create policy sop_versions_sel on public.sop_versions for select to authenticated
  using (exists (select 1 from public.sops s where s.id = sop_id and app.sop_may_draft(s.dept, s.restaurant_ids)));
create policy sop_reads_sel on public.sop_reads for select to authenticated
  using (person_id = app.me() or app.is_group_hr() or app.is_owner()
         or exists (select 1 from public.people p where p.id = person_id and app.manages(p.restaurant_id)));

-- A3. tasks -----------------------------------------------------------------------------------------------------------------
-- reading cannot be done by someone else: the task stays with its owner when they are away, and is never handed or ticked
select pg_temp.patch('app.task_holder(public.tasks)'::regprocedure,
  $a$when t.restaurant_id is null or$a$, $b$when t.restaurant_id is null or t.kind = 'training' or$b$);
select pg_temp.patch('public.set_task_status(text,text,text,text)'::regprocedure,
  $a$    if t.kind = 'derived' then raise$a$,
  $b$    if t.kind = 'training' then raise exception 'This closes by itself once you have read and confirmed' using errcode = '22023'; end if;
    if t.kind = 'derived' then raise$b$);
select pg_temp.patch('public.hand_over_task(text,uuid,text,boolean,text)'::regprocedure,
  $a$  if t.restaurant_id is null then raise$a$,
  $b$  if t.kind = 'training' then raise exception 'Reading cannot be handed to someone else' using errcode = '22023'; end if;
  if t.restaurant_id is null then raise$b$);

-- one open task per person for the version that needs reading; tasks of people it no longer applies to fall away
create function app.sop_make_tasks(sid uuid default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.sops; a record; t public.tasks; made int := 0;
begin
  for s in select * from public.sops x where x.status = 'published' and (sid is null or x.id = sid) loop
    delete from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.source_key like 'sop:' || s.id || ':%'
       and k.source_key not like '%:re:%'
       and not exists (select 1 from app.sop_audience(s) u where u.person_id = k.owner_id);
    for a in select u.* from app.sop_audience(s) u
        where not exists (select 1 from public.sop_reads r where r.sop_id = s.id and r.person_id = u.person_id and r.version >= s.required_version)
          and not exists (select 1 from public.tasks k where k.status <> 'done' and k.kind = 'training' and k.owner_id = u.person_id
                            and k.source_key like 'sop:' || s.id || ':%') loop
      insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
      values (a.restaurant_id, 'training', 'sop:' || s.id || ':' || a.person_id || ':' || s.required_version,
              left('Read SOP: ' || s.title, 160), left('Pročitaj SOP: ' || coalesce(nullif(s.title_sr, ''), s.title), 160),
              '#/academy/sop?id=' || s.id, a.person_id, s.published_by, app.task_today() + 7)
      on conflict (source_key) where source_key is not null do nothing returning * into t;
      if found then
        perform app.task_log(t.id, 'created', a.person_id);
        perform app.task_tell(a.person_id, t, 'Something new to read', 'Imaš nešto novo za čitanje');
        made := made + 1;
      end if;
    end loop;
  end loop;
  return made;
end $$;

-- files ---------------------------------------------------------------------------------------------------------------------
create function app.sop_files(c jsonb) returns setof text language sql immutable as $$
  select c ->> 'pdf_path' where coalesce(c ->> 'pdf_path', '') <> ''
  union all select x ->> 'photo' from jsonb_array_elements(case when jsonb_typeof(c -> 'steps') = 'array' then c -> 'steps' else '[]' end) x
   where coalesce(x ->> 'photo', '') <> ''
$$;

create function app.sees_sop_file(n text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select split_part(n, '/', 1) = app.me()::text
      or exists (select 1 from public.sops s where (s.pdf_path = n or s.steps @> jsonb_build_array(jsonb_build_object('photo', n))) and app.sop_visible(s.id))
      or exists (select 1 from public.sop_drafts d join public.sops s on s.id = d.sop_id
                  where n in (select app.sop_files(d.content)) and app.sop_may_draft(s.dept, s.restaurant_ids))
$$;

-- the content of an SOP as typed, cleaned and checked (files: ones this SOP has already, or ones the sender uploaded)
create function app.sop_clean(c jsonb, sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  ti text := btrim(coalesce(c ->> 'title', '')); sr text := btrim(coalesce(c ->> 'title_sr', '')); d text := c ->> 'dept';
  rids uuid[]; pos text[]; st jsonb := '[]'; x jsonb; en text; rs text; ph text; pdf text := nullif(c ->> 'pdf_path', '');
  own uuid := app.try_uuid(c ->> 'owner_id'); rev date := app.try_date(c ->> 'review_on'); known text[]; f text;
begin
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if d is null or d not in ('kitchen', 'bar', 'floor', 'stewarding', 'management', 'all') then raise exception 'Choose a department' using errcode = '22023'; end if;
  if jsonb_typeof(c -> 'restaurant_ids') = 'array' then
    select array_agg(distinct r.id) into rids from jsonb_array_elements_text(c -> 'restaurant_ids') v join public.restaurants r on r.id = app.try_uuid(v);
    if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
  end if;
  select coalesce(array_agg(distinct left(btrim(v), 60)), '{}') into pos
    from jsonb_array_elements_text(case when jsonb_typeof(c -> 'positions') = 'array' then c -> 'positions' else '[]' end) v where btrim(v) <> '';
  for x in select * from jsonb_array_elements(case when jsonb_typeof(c -> 'steps') = 'array' then c -> 'steps' else '[]' end) loop
    en := left(btrim(coalesce(x ->> 'en', '')), 1000); rs := left(btrim(coalesce(x ->> 'sr', '')), 1000); ph := nullif(x ->> 'photo', '');
    continue when en = '' and rs = '' and ph is null;
    if en = '' and rs = '' then raise exception 'Every step needs a few words' using errcode = '22023'; end if;
    st := st || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('en', en, 'sr', rs, 'photo', ph, 'critical', coalesce((x ->> 'critical')::boolean, false))));
  end loop;
  if jsonb_array_length(st) > 60 then raise exception 'At most 60 steps: split it into two SOPs' using errcode = '22023'; end if;
  select coalesce(array_agg(z), '{}') into known from (
    select app.sop_files(to_jsonb(s)) as z from public.sops s where s.id = sid
    union all select app.sop_files(dr.content) from public.sop_drafts dr where dr.sop_id = sid) k;
  for f in select app.sop_files(jsonb_build_object('steps', st, 'pdf_path', pdf)) loop
    if not (f = any (known)) and not (f ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]+$' and split_part(f, '/', 1) = app.me()::text and app.storage_has('sop-files', f)) then
      raise exception 'A file did not arrive. Add it again' using errcode = '22023';
    end if;
  end loop;
  if own is null or not exists (select 1 from public.people where id = own and not is_system) then own := app.me(); end if;
  return jsonb_build_object('title', left(case when length(ti) >= 2 then ti else sr end, 160), 'title_sr', nullif(left(sr, 160), ''), 'dept', d,
    'restaurant_ids', to_jsonb(rids), 'positions', to_jsonb(pos), 'steps', st, 'pdf_path', pdf, 'owner_id', own, 'review_on', rev);
end $$;

-- copy cleaned content onto the SOP row
create function app.sop_apply(sid uuid, c jsonb) returns void
language sql security definer set search_path = public, pg_temp as $$
  update public.sops set title = c ->> 'title', title_sr = c ->> 'title_sr', dept = c ->> 'dept',
    restaurant_ids = case when jsonb_typeof(c -> 'restaurant_ids') = 'array' then array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v) end,
    positions = array(select jsonb_array_elements_text(c -> 'positions')), steps = c -> 'steps', pdf_path = c ->> 'pdf_path',
    owner_id = app.try_uuid(c ->> 'owner_id'), review_on = app.try_date(c ->> 'review_on')
   where id = sid
$$;

create function public.save_sop(s jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); sid uuid := app.try_uuid(s ->> 'id'); x public.sops; c jsonb; rids uuid[];
begin
  if me_ is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  if sid is not null then
    select * into x from public.sops where id = sid for update;
    if x.id is null or x.status = 'archived' then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
    if not app.sop_may_draft(x.dept, x.restaurant_ids) then raise exception 'You cannot change this procedure' using errcode = '42501'; end if;
  end if;
  c := app.sop_clean(s, sid);
  if jsonb_typeof(c -> 'restaurant_ids') = 'array' then rids := array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v); end if;
  if not app.sop_may_draft(c ->> 'dept', rids) then
    raise exception 'Choose your own restaurant and department. Only group HR writes for all restaurants' using errcode = '42501';
  end if;
  if sid is null then
    insert into public.sops (title, dept, created_by) values (c ->> 'title', c ->> 'dept', me_) returning id into sid;
    perform app.sop_apply(sid, c);
  elsif x.status = 'draft' then
    perform app.sop_apply(sid, c);
  end if;
  insert into public.sop_drafts (sop_id, content, saved_by) values (sid, c, me_)
  on conflict (sop_id) do update set content = excluded.content, saved_by = excluded.saved_by, saved_at = now();
  return sid;
end $$;

create function public.publish_sop(p_id uuid, p_reread boolean default false) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.sops; c jsonb; rids uuid[]; again boolean;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
  select content into c from public.sop_drafts where sop_id = p_id;
  if c is not null and jsonb_typeof(c -> 'restaurant_ids') = 'array' then rids := array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v); end if;
  if app.me() is null or not app.sop_may_publish(x.restaurant_ids) or (c is not null and not app.sop_may_publish(rids)) then
    raise exception 'A GM publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  if c is null and x.version > 0 and not coalesce(p_reread, false) then raise exception 'There is nothing new to publish' using errcode = '22023'; end if;
  if c is not null then perform app.sop_apply(p_id, c); end if;
  select * into x from public.sops where id = p_id;
  if jsonb_array_length(x.steps) = 0 and x.pdf_path is null then raise exception 'Add at least one step or a PDF' using errcode = '22023'; end if;
  again := x.version = 0 or coalesce(p_reread, false);
  update public.sops set status = 'published', version = x.version + 1, required_version = case when again then x.version + 1 else required_version end,
    published_at = now(), published_by = app.me() where id = p_id returning * into x;
  insert into public.sop_versions (sop_id, version, content, reread, published_by)
  values (p_id, x.version, to_jsonb(x), again, app.me());
  delete from public.sop_drafts where sop_id = p_id;
  if again then
    delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
  else
    update public.tasks set title = left('Read SOP: ' || x.title, 160), title_sr = left('Pročitaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160)
     where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
  end if;
  perform app.sop_make_tasks(p_id);
  return x.version;
end $$;

create function public.archive_sop(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.sops;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish(x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s procedures; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.sops set status = 'archived' where id = p_id;
  delete from public.sop_drafts where sop_id = p_id;
  delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
end $$;

-- the receipt: a tap and the person's own PIN (managers: their 2-step session). null: wrong PIN
create function public.confirm_sop_read(p_id uuid, p_pin text default null, p_version int default null) returns timestamptz
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); x public.sops; had timestamptz; t record;
begin
  select * into x from public.sops where id = p_id for share;
  if me_ is null or x.id is null or x.status <> 'published' or not app.sop_visible(p_id) then
    raise exception 'This procedure is no longer there' using errcode = '42501';
  end if;
  if p_version is distinct from x.version and p_version is not null then
    raise exception 'It changed while you were reading. Open it again' using errcode = '22023';
  end if;
  select max(at) into had from public.sop_reads where sop_id = p_id and person_id = me_ and version >= x.required_version;
  if had is not null and not exists (select 1 from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = me_
                                       and k.source_key like 'sop:' || p_id || ':%') then
    return had;
  end if;
  perform app.need_own_pin(x.published_by);
  if not app.check_my_pin(p_pin) then return null; end if;
  insert into public.sop_reads (sop_id, person_id, version) values (p_id, me_, x.version);
  for t in update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = me_
            where kind = 'training' and status <> 'done' and owner_id = me_ and source_key like 'sop:' || p_id || ':%' returning id loop
    perform app.task_log(t.id, 'done');
  end loop;
  return now();
end $$;

-- A4. an audit finding asks someone to read it again
create function public.ask_sop_reread(p_sop uuid, p_person uuid, p_fix uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare x public.sops; rid uuid; t public.tasks;
begin
  select restaurant_id into rid from public.audit_fixes where id = p_fix;
  if rid is null or app.me() is null or not (app.manages(rid) or app.is_group_hr() or app.is_owner()
      -- the person who did the audit, also when they came from another restaurant
      or exists (select 1 from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where f.id = p_fix and e.filled_by = app.me())) then
    raise exception 'Only a manager can ask for this' using errcode = '42501';
  end if;
  select * into x from public.sops where id = p_sop;
  if x.id is null or x.status <> 'published' or (x.restaurant_ids is not null and not rid = any (x.restaurant_ids)) then
    raise exception 'Choose a procedure of this restaurant' using errcode = '22023';
  end if;
  if app.task_level(p_person, rid) is null then raise exception 'Choose someone who works here' using errcode = '22023'; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'training', 'sop:' || p_sop || ':' || p_person || ':re:' || p_fix, left('Read SOP: ' || x.title, 160),
          left('Pročitaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160), '#/academy/sop?id=' || p_sop, p_person, app.me(), app.task_today() + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null,
    created_by = excluded.created_by, due_on = excluded.due_on
  returning * into t;
  perform app.task_log(t.id, 'created', p_person);
  perform app.task_tell(p_person, t, 'Please read this again', 'Molimo te da ovo ponovo pročitaš');
  return t.id;
end $$;

-- reading -------------------------------------------------------------------------------------------------------------------
create function app.sop_json(s public.sops, boss uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with me as (select app.me() as id),
  t as (select min(k.due_on) as due from public.tasks k, me where k.kind = 'training' and k.status <> 'done' and k.owner_id = me.id
          and k.source_key like 'sop:' || s.id || ':%'),
  -- "read by 12 of 15": the people of the restaurants I manage (group HR and owners: everyone)
  n as (select count(*) as total, count(*) filter (where exists (select 1 from public.sop_reads r
                   where r.sop_id = s.id and r.person_id = u.person_id and r.version >= s.required_version)) as done
          from app.sop_audience(s) u where s.status = 'published' and u.restaurant_id = any (boss))
  select jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept, 'status', s.status, 'version', s.version,
    'restaurant_ids', s.restaurant_ids, 'positions', s.positions, 'review_on', s.review_on,
    'restaurants', (select jsonb_agg(r.name order by r.name) from public.restaurants r where r.id = any (s.restaurant_ids)),
    'must', s.status = 'published' and (t.due is not null or exists (select 1 from me, app.sop_audience(s, me.id))),
    'state', app.sop_state(s.id, me.id), 'due', t.due,
    'can_edit', s.status <> 'archived' and app.sop_may_draft(s.dept, s.restaurant_ids), 'can_publish', app.sop_may_publish(s.restaurant_ids),
    'has_draft', app.sop_may_draft(s.dept, s.restaurant_ids) and exists (select 1 from public.sop_drafts d where d.sop_id = s.id),
    'read_n', case when n.total > 0 then n.done end, 'read_of', nullif(n.total, 0),
    'text', case when s.status = 'published' then (select left(string_agg(concat_ws(' ', x ->> 'en', x ->> 'sr'), ' '), 4000) from jsonb_array_elements(s.steps) x) end)
  from me, t, n
$$;

create function public.sop_list() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare boss uuid[];
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  boss := app.sop_boss_of();
  return jsonb_build_object('can_create', app.sop_editor(),
    'sops', (select coalesce(jsonb_agg(app.sop_json(s, boss) order by lower(s.title), s.id), '[]'::jsonb) from public.sops s
              where s.status <> 'archived' and app.sop_visible(s.id)));
end $$;

create function public.sop_get(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.sops; j jsonb;
begin
  select * into s from public.sops where id = p_id and status <> 'archived';
  if s.id is null or not app.sop_visible(p_id) then return null; end if;
  j := app.sop_json(s, app.sop_boss_of()) - 'text' || jsonb_build_object('steps', s.steps, 'pdf_path', s.pdf_path, 'owner_id', s.owner_id,
    'owner', (select full_name from public.people where id = s.owner_id), 'published_at', s.published_at,
    'read_at', (select max(at) from public.sop_reads where sop_id = p_id and person_id = app.me()),
    'read_version', (select max(version) from public.sop_reads where sop_id = p_id and person_id = app.me()));
  if (j ->> 'can_edit')::boolean then
    j := j || jsonb_build_object('draft', (select d.content || jsonb_build_object('saved_by', p.full_name,
          'can_publish', app.sop_may_publish(case when jsonb_typeof(d.content -> 'restaurant_ids') = 'array'
             then array(select v::uuid from jsonb_array_elements_text(d.content -> 'restaurant_ids') v) end))
        from public.sop_drafts d left join public.people p on p.id = d.saved_by where d.sop_id = p_id));
  end if;
  return j;
end $$;

create function public.sop_read_status(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.sops; boss uuid[];
begin
  select * into s from public.sops where id = p_id;
  if app.me() is not null then boss := app.sop_boss_of(); end if;
  if app.me() is null or s.id is null or not app.sop_visible(p_id) or cardinality(boss) = 0 then
    raise exception 'Only a manager sees who has read it' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'restaurant', r.name, 'state', app.sop_state(p_id, p.id),
            'at', l.at, 'version', l.version) order by r.name, app.sop_state(p_id, p.id) = 'read', p.full_name, p.id), '[]'::jsonb)
    from app.sop_audience(s) u join public.people p on p.id = u.person_id join public.restaurants r on r.id = u.restaurant_id
    left join lateral (select x.at, x.version from public.sop_reads x where x.sop_id = p_id and x.person_id = p.id order by x.version desc, x.at desc limit 1) l on true
   where s.status = 'published' and u.restaurant_id = any (boss));
end $$;

-- the Checks part of a person's page
create function public.person_sops(p_person uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare p public.people;
begin
  select * into p from public.people where id = p_person;
  if app.me() is null or p.id is null or not (p.id = app.me() or app.manages(p.restaurant_id) or app.is_group_hr() or app.is_owner()) then
    raise exception 'Your access does not cover this person' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'version', s.version,
            'state', app.sop_state(s.id, p_person), 'at', l.at, 'read_version', l.version) order by app.sop_state(s.id, p_person) = 'read', lower(s.title), s.id), '[]'::jsonb)
    from public.sops s
    left join lateral (select x.at, x.version from public.sop_reads x where x.sop_id = s.id and x.person_id = p_person order by x.version desc, x.at desc limit 1) l on true
   where s.status = 'published' and (l.at is not null or exists (select 1 from app.sop_audience(s, p_person))));
end $$;

-- what the editor can choose
create function public.sop_editor_options() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare g boolean := app.is_group_hr() or app.is_owner(); l record; gm_of uuid[]; mine uuid[]; depts text[];
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  select * into l from app.lead_dept();
  select coalesce(array_agg(r.id), '{}') into gm_of from public.restaurants r where r.active and app.is_gm(r.id);
  if g or cardinality(gm_of) > 0 then
    depts := '{kitchen,bar,floor,stewarding,management,all}';
    mine := case when g then array(select id from public.restaurants where active) else gm_of end;
  else
    select coalesce(array_agg(d), '{}') into depts from unnest('{kitchen,bar}'::text[]) d
      where exists (select 1 from public.departments dp where dp.id = l.dep and dp.name ~* app.dept_re(d));
    mine := array[l.rid];
  end if;
  return jsonb_build_object('group', g, 'depts', to_jsonb(depts),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.name), '[]'::jsonb)
                      from public.restaurants r where r.id = any (mine)),
    'positions', (select coalesce(jsonb_agg(n order by n), '[]'::jsonb) from (
        select distinct on (lower(n)) n from (
          select btrim(name) as n from public.positions where restaurant_id = any (mine)
          union select btrim(job_title) from public.people where restaurant_id = any (mine) and job_title is not null
                  and (end_date is null or end_date >= app.task_today())) z
        where n <> '' order by lower(n), n) y),
    'owners', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name) order by p.full_name, p.id), '[]'::jsonb) from public.people p
                where not p.is_system and (p.end_date is null or p.end_date >= app.task_today())
                  and (p.id = app.me() or (p.restaurant_id = any (mine) and p.lead_department is not null)
                       or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)
                                   and (ra.role::text = 'group_hr' or (ra.role::text = 'gm' and ra.restaurant_id = any (mine)))))));
end $$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('dept_re', 'is_gm', 'sop_audience', 'sop_boss_of', 'sop_state', 'sop_make_tasks', 'sop_files', 'sop_clean', 'sop_apply', 'sop_json') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  -- used by the row and file rules, so the signed-in role must be able to run them
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('sop_may_publish', 'sop_may_draft', 'sop_editor', 'sop_visible', 'sees_sop_file') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace
      and p.proname in ('save_sop', 'publish_sop', 'archive_sop', 'confirm_sop_read', 'ask_sop_reread', 'sop_list', 'sop_get', 'sop_read_status', 'person_sops', 'sop_editor_options') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- A5. photos and PDFs: own upload folder <person>/; read by whoever can see the SOP that uses the file --------------------
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('sop-files', 'sop-files', false, 5242880, array['application/pdf', 'image/jpeg', 'image/png', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists sop_files_read on storage.objects';
    execute 'drop policy if exists sop_files_add on storage.objects';
    execute $p$create policy sop_files_read on storage.objects for select to authenticated
      using (bucket_id = 'sop-files' and app.sees_sop_file(name))$p$;
    execute $p$create policy sop_files_add on storage.objects for insert to authenticated
      with check (bucket_id = 'sop-files' and split_part(name, '/', 1) = app.me()::text and app.sop_editor())$p$;
  end if;
end $$;

-- new starters, moves and position changes: every morning
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-sop-tasks';
    perform cron.schedule('belgrade-sop-tasks', '20 4 * * *', 'select app.sop_make_tasks()');
  end if;
end $cron$;

commit;
