-- 335 (Zsolt, 24 Dec 2026, chef roles). The group's corporate chef: kitchen standards for every restaurant.
-- Procedures, checklists and audits of the kitchen and stewarding, and one view of all kitchens. No cash, pay, HR papers or leave.
begin;
alter table public.people add column group_chef boolean not null default false;
grant select (group_chef), update (group_chef) on public.people to authenticated;

-- Only with the strong sign-in (password and 2-step code), like every other group role.
create function app.is_group_chef() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.strong_session() and exists (select 1 from public.people p where p.user_id = auth.uid() and p.group_chef
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
$f$;
create function app.chef_audit(k text) returns boolean language sql immutable set search_path to 'public', 'pg_temp' as $f$
  select coalesce(app.audit_base_key(k) in ('audit_kitchen', 'audit_pastry'), false)
$f$;
create function app.chef_audit_entry(e uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.form_entries x join public.form_templates t on t.id = x.template_id where x.id = e and x.kind = 'audit' and app.chef_audit(t.key))
$f$;
create function app.guard_group_chef() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  -- the corporate chef belongs to head office, not to one restaurant
  if new.group_chef and not app.is_head_office(new.restaurant_id) then new.group_chef := false; end if;
  if auth.uid() is not null and new.group_chef is distinct from (case when tg_op = 'UPDATE' then old.group_chef else false end)
     and not ((app.is_group_hr() or app.is_owner()) and new.id is distinct from app.me()) then
    raise exception 'Group HR or an owner ticks who is corporate chef' using errcode = '42501';
  end if;
  return new;
end $f$;
create trigger guard_group_chef before insert or update on public.people for each row execute function app.guard_group_chef();

-- Who publishes a procedure or a check: as before, and the corporate chef for the kitchen and stewarding of any restaurant.
create function app.sop_may_publish_in(d text, rids uuid[]) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.sop_may_publish(rids) or coalesce(d in ('kitchen', 'stewarding') and app.is_group_chef(), false)
$f$;
revoke all on function app.is_group_chef(), app.chef_audit(text), app.chef_audit_entry(uuid), app.guard_group_chef(), app.sop_may_publish_in(text, uuid[]) from public, anon, authenticated;
grant execute on function app.is_group_chef() to authenticated;

CREATE OR REPLACE FUNCTION app.takes_part(pid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('owner', 'group_hr', 'ceo') and app.role_live(ra))
     and not exists (select 1 from public.people c where c.id = pid and c.group_chef)
$function$;
CREATE OR REPLACE FUNCTION app.sop_editor()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(app.is_group_hr() or app.is_owner() or app.is_group_chef()
    or exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and app.is_gm(ra.restaurant_id))
    or exists (select 1 from app.sop_depts() l join public.departments dp on dp.id = l.dep
                where dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')), false)
$function$;
CREATE OR REPLACE FUNCTION app.sop_may_draft(d text, rids uuid[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.sop_may_publish_in(d, rids) or coalesce(d in ('kitchen', 'bar') and cardinality(rids) = 1 and exists (
    select 1 from app.sop_depts() l join public.departments dp on dp.id = l.dep
     where l.rid = rids[1] and dp.name ~* app.dept_re(d)), false)
$function$;
CREATE OR REPLACE FUNCTION app.sop_boss_of()
 RETURNS uuid[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case when app.is_group_hr() or app.is_owner() or app.is_group_chef() then array(select id from public.restaurants)
              else array(select id from public.restaurants where app.manages(id)) end
$function$;
CREATE OR REPLACE FUNCTION public.sop_read_status(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.sops; boss uuid[];
begin
  select * into s from public.sops where id = p_id;
  if app.me() is not null then boss := app.sop_boss_of(); end if;
  if app.me() is null or s.id is null or not app.sop_visible(p_id) or cardinality(boss) = 0
     or (app.is_group_chef() and not app.sop_may_publish_in(s.dept, s.restaurant_ids)) then
    raise exception 'Only a manager sees who has read it' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'restaurant', r.name, 'state', app.sop_state(p_id, p.id),
            'at', l.at, 'version', l.version) order by r.name, app.sop_state(p_id, p.id) = 'read', p.full_name, p.id), '[]'::jsonb)
    from app.sop_audience(s) u join public.people p on p.id = u.person_id join public.restaurants r on r.id = u.restaurant_id
    left join lateral (select x.at, x.version from public.sop_reads x where x.sop_id = p_id and x.person_id = p.id order by x.version desc, x.at desc limit 1) l on true
   where s.status = 'published' and u.restaurant_id = any (boss));
end $function$;
CREATE OR REPLACE FUNCTION public.sop_editor_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare g boolean := app.is_group_hr() or app.is_owner(); l record; gm_of uuid[]; mine uuid[]; depts text[];
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write procedures' using errcode = '42501'; end if;
  select x.rid, x.dep into l from app.sop_depts() x join public.departments dp on dp.id = x.dep order by (dp.name ~* app.dept_re('kitchen') or dp.name ~* app.dept_re('bar')) desc limit 1;
  select coalesce(array_agg(r.id), '{}') into gm_of from public.restaurants r where r.active and app.is_gm(r.id);
  if not g and app.is_group_chef() then
    g := true; depts := '{kitchen,stewarding}'; mine := array(select id from public.restaurants where active);
  elsif g or cardinality(gm_of) > 0 then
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
end $function$;
CREATE OR REPLACE FUNCTION public.publish_sop(p_id uuid, p_reread boolean DEFAULT false)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops; c jsonb; rids uuid[]; again boolean;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
  select content into c from public.sop_drafts where sop_id = p_id;
  if c is not null and jsonb_typeof(c -> 'restaurant_ids') = 'array' then rids := array(select v::uuid from jsonb_array_elements_text(c -> 'restaurant_ids') v); end if;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) or (c is not null and not app.sop_may_publish_in(c ->> 'dept', rids)) then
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
  perform app.path_sync_all();
  perform app.sop_review_tasks();
  return x.version;
end $function$;
CREATE OR REPLACE FUNCTION public.archive_sop(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops;
begin
  select * into x from public.sops where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s procedures; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.sops set status = 'archived' where id = p_id;
  delete from public.sop_drafts where sop_id = p_id;
  perform app.sop_review_tasks();
  perform app.path_sync_all();
  delete from public.tasks where kind = 'training' and status <> 'done' and source_key like 'sop:' || p_id || ':%';
end $function$;
CREATE OR REPLACE FUNCTION app.sop_json(s sops, boss uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
    'can_edit', s.status <> 'archived' and app.sop_may_draft(s.dept, s.restaurant_ids), 'can_publish', app.sop_may_publish_in(s.dept, s.restaurant_ids),
    'has_draft', app.sop_may_draft(s.dept, s.restaurant_ids) and exists (select 1 from public.sop_drafts d where d.sop_id = s.id),
    'read_n', case when n.total > 0 then n.done end, 'read_of', nullif(n.total, 0),
    'text', case when s.status = 'published' then (select left(string_agg(concat_ws(' ', x ->> 'en', x ->> 'sr'), ' '), 4000) from jsonb_array_elements(s.steps) x) end)
  from me, t, n
$function$;
CREATE OR REPLACE FUNCTION app.sop_draft_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.sops; t public.tasks; rid uuid; gm uuid; rids uuid[];
begin
  if tg_op = 'DELETE' then
    perform app.ac_close('sopdraft:' || old.sop_id, app.me());
    return null;
  end if;
  rids := app.ac_rids(new.content);
  if app.me() is null or app.sop_may_publish_in(new.content ->> 'dept', rids) then return null; end if;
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
end $function$;
CREATE OR REPLACE FUNCTION public.sop_get(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.sops; j jsonb;
begin
  select * into s from public.sops where id = p_id and status <> 'archived';
  if s.id is null or not app.sop_visible(p_id) then return null; end if;
  j := app.sop_json(s, app.sop_boss_of()) - 'text' || jsonb_build_object('steps', s.steps, 'pdf_path', s.pdf_path, 'owner_id', s.owner_id,
    'owner', (select full_name from public.people where id = s.owner_id), 'published_at', s.published_at,
    'read_at', (select max(at) from public.sop_reads where sop_id = p_id and person_id = app.me()),
    'read_version', (select max(version) from public.sop_reads where sop_id = p_id and person_id = app.me()));
  if (j ->> 'can_edit')::boolean then
    j := j || jsonb_build_object('draft', (select d.content || jsonb_build_object('saved_by', p.full_name, 'stamp', md5(d.content::text),
          'can_publish', app.sop_may_publish_in(d.content ->> 'dept', case when jsonb_typeof(d.content -> 'restaurant_ids') = 'array'
             then array(select v::uuid from jsonb_array_elements_text(d.content -> 'restaurant_ids') v) end))
        from public.sop_drafts d left join public.people p on p.id = d.saved_by where d.sop_id = p_id));
  end if;
  return j;
end $function$;
CREATE OR REPLACE FUNCTION public.publish_check(p_id uuid, p_again boolean DEFAULT false)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks; d jsonb; again boolean; r record;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or x.status = 'archived' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  d := x.draft;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) or (d is not null and not app.sop_may_publish_in(d ->> 'dept', app.ac_rids(d))) then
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
end $function$;
CREATE OR REPLACE FUNCTION public.check_get(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
    'can_edit', app.sop_may_draft(c.dept, c.restaurant_ids), 'can_publish', app.sop_may_publish_in(c.dept, c.restaurant_ids), 'has_draft', c.draft is not null and app.sop_may_draft(c.dept, c.restaurant_ids))
    || case when app.sop_may_draft(c.dept, c.restaurant_ids) then jsonb_build_object('stamp', md5(c.draft::text)) else '{}'::jsonb end;
end $function$;
CREATE OR REPLACE FUNCTION public.check_edit(p_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c public.checks; j jsonb;
begin
  if app.me() is null or not app.sop_editor() then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  j := jsonb_build_object('sops', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr) order by lower(s.title)), '[]'::jsonb)
        from public.sops s where s.status <> 'archived' and app.sop_may_draft(s.dept, s.restaurant_ids)));
  if p_id is null then return j; end if;
  select * into c from public.checks where id = p_id and status <> 'archived';
  if c.id is null or not app.sop_may_draft(c.dept, c.restaurant_ids) then return null; end if;
  if not app.sop_may_publish_in(c.dept, c.restaurant_ids) and c.status = 'published' and app.check_visible(c.id) and not app.check_passed(c.id, app.me())
     and app.me() is distinct from c.created_by and app.me() is distinct from c.saved_by then return null; end if;
  return j || jsonb_build_object('status', c.status, 'version', c.version, 'can_publish', app.sop_may_publish_in(c.dept, c.restaurant_ids), 'check',
    coalesce(c.draft, to_jsonb(c)) || jsonb_build_object('id', c.id));
end $function$;
CREATE OR REPLACE FUNCTION public.archive_check(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks;
begin
  select * into x from public.checks where id = p_id for update;
  if x.id is null or app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A GM removes their own restaurant''s checks; group HR or an owner the rest' using errcode = '42501';
  end if;
  update public.checks set status = 'archived', draft = null where id = p_id;
  delete from public.tasks where status <> 'done' and (source_key like 'quiz:' || p_id || ':%' or source_key like 'tries:' || p_id || ':%');
  perform app.path_sync_all();
end $function$;
CREATE OR REPLACE FUNCTION app.check_draft_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.tasks; rids uuid[]; gm uuid;
begin
  if new.draft is null or new.status = 'archived' then
    if old.draft is not null then perform app.ac_close('checkdraft:' || new.id, app.me()); end if;
    return null;
  end if;
  if new.draft is not distinct from old.draft and new.saved_by is not distinct from old.saved_by then return null; end if;
  rids := app.ac_rids(new.draft);
  if app.me() is null or app.sop_may_publish_in(new.draft ->> 'dept', rids) then return null; end if;
  gm := app.task_gm(rids[1], app.task_today(), array[app.me()]);
  if gm is null then return null; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rids[1], 'manual', 'checkdraft:' || new.id, left('Review check draft: ' || coalesce(new.draft ->> 'title', new.title), 160),
          left('Pregledaj nacrt provere: ' || coalesce(nullif(new.draft ->> 'title_sr', ''), new.draft ->> 'title', new.title), 160),
          '#/academy/check?id=' || new.id, gm, app.me(), app.task_today() + 3)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, stuck_reason = null,
    title = excluded.title, title_sr = excluded.title_sr, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is not null then
    perform app.task_log(t.id, 'created', gm);
    perform app.task_tell(gm, t, 'A check draft waits for you', 'Nacrt provere čeka tebe');
  end if;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION public.give_check(p_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.checks; r record; n int := 0;
begin
  select * into x from public.checks where id = p_id;
  if x.id is null or x.status <> 'published' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  if app.me() is null or not app.sop_may_publish_in(x.dept, x.restaurant_ids) then
    raise exception 'A GM publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  for r in select u.person_id from app.sop_audience(jsonb_populate_record(null::public.sops, jsonb_build_object('dept', x.dept, 'restaurant_ids', x.restaurant_ids))) u loop
    if app.check_task_for(x, r.person_id) then n := n + 1; end if;
  end loop;
  return n;
end $function$;

-- Kitchen checklists of any restaurant
CREATE OR REPLACE FUNCTION public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text; it jsonb; mn numeric; mx numeric;
begin
  if p_rid is null or not coalesce(app.can(p_rid, 'hr_records', 2) or (p_which like 'kitchen%' and app.is_group_chef()), false) then raise exception 'Only the GM or an owner changes the checklist' using errcode = '42501'; end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    it := jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
    if x ->> 'type' = 'number' then
      mn := nullif(btrim(coalesce(x ->> 'min', '')), '')::numeric; mx := nullif(btrim(coalesce(x ->> 'max', '')), '')::numeric;
      if mn > mx then raise exception 'The lowest value is above the highest for: %', en; end if;
      it := it || jsonb_strip_nulls(jsonb_build_object('type', 'number', 'unit', left(btrim(coalesce(x ->> 'unit', '')), 10), 'min', mn, 'max', mx,
              'optional', case when (x ->> 'optional')::boolean then true end));
    end if;
    if it ->> 'type' = 'yesno' then
      -- an app that does not send the box keeps what the item had
      if x ? 'alert' then
        if coalesce((x ->> 'alert')::boolean, false) then it := it || '{"alert":true}'::jsonb; else it := it || '{"alert":false}'::jsonb; end if;
      else
        it := it || jsonb_build_object('alert', coalesce((select (o ->> 'alert')::boolean from public.form_templates t, jsonb_array_elements(t.fields) o
                  where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and o ->> 'id' = iid), app.safety_item(iid)));
      end if;
    end if;
    if p_which = 'kitchen_opening' and iid = 'k05' and it ->> 'type' = 'number' then it := it || '{"optional": true}'::jsonb; end if;
    out_ := out_ || it;
  end loop;
  if p_which = 'kitchen_opening' and not exists (select 1 from jsonb_array_elements(out_) o where o ->> 'id' = 'k05' and o ->> 'type' = 'number') then
    raise exception 'The delivery temperature line stays: the delivery log needs it. You can change its wording and limits';
  end if;
  perform app.checklist_diff(p_rid, p_which, out_);
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $function$;
CREATE OR REPLACE FUNCTION public.checklist_history(p_rid uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; bd date := app.business_day(); days jsonb; lists jsonb;
begin
  if p_rid is null or not (app.can_inspect(p_rid) or app.lead_kitchen(p_rid) or app.is_group_chef()) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'since', greatest(t.since, (select o.opening_date from public.restaurants o where o.id = p_rid)), 'fields', t.fields)
           order by array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key))), '[]'::jsonb) into lists
    from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active and (app.can_inspect(p_rid) or t.key like 'k%');
  select coalesce(jsonb_agg(jsonb_build_object('day', d::date,
           'closed', exists (select 1 from public.daily_closes c where c.restaurant_id = p_rid and c.business_date = d::date and c.closed_all_day),
           'lists', coalesce((select jsonb_object_agg(app.check_which(t.key), jsonb_build_object('done', e.status = 'done', 'by', p.full_name, 'at', e.filled_at,
                       'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'fields', e.fields, 'answers', e.answers,
                       'original', case when e.corrected_at is not null then e.original_answers end))
                     from public.form_entries e join public.form_templates t on t.id = e.template_id
                     left join public.people p on p.id = coalesce(e.filled_by, e.started_by) left join public.people c on c.id = e.corrected_by
                    where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%')), '{}'::jsonb))
         order by d desc), '[]'::jsonb) into days
    from generate_series(m0, least(m1, bd), interval '1 day') d
   where d::date >= greatest((select o.opening_date from public.restaurants o where o.id = p_rid), coalesce((select min(t.since) from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active), m0))
      or exists (select 1 from public.form_entries e join public.form_templates t on t.id = e.template_id
                  where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text and (app.can_inspect(p_rid) or t.key like 'k%'))
      or exists (select 1 from public.deliveries x where x.restaurant_id = p_rid and x.business_date = d::date);
  return jsonb_build_object('restaurant', (select name from public.restaurants where id = p_rid), 'today', bd, 'lists', lists, 'days', days,
    'changes', (select coalesce(jsonb_agg(jsonb_build_object('which', c.which, 'label', c.label, 'label_sr', c.label_sr, 'old', c.old_text, 'new', c.new_text, 'by', c.changed_by_name, 'at', c.changed_at) order by c.changed_at), '[]'::jsonb)
                  from public.checklist_changes c where c.restaurant_id = p_rid and app.can_inspect(p_rid)
                   and (c.changed_at at time zone 'Europe/Belgrade')::date between m0 and m1));
end $function$;

-- Kitchen and pastry audits: templates, independent audits, results
CREATE OR REPLACE FUNCTION public.save_audit_template(p_key text, p_title text, p_title_sr text, p_rid uuid, p_items jsonb, p_active boolean DEFAULT true)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; live int := 0;
        en text; sr text; sec text; sec_en text; pts int; crit boolean; k text := p_key;
begin
  if not coalesce(app.is_group_hr() or app.is_owner() or (app.is_group_chef() and app.chef_audit(p_key)), false) then raise exception 'Only an owner or group HR changes audit templates' using errcode = '42501'; end if;
  if coalesce(k, '') <> '' then
    select * into t from public.form_templates where key = k and kind = 'audit';
    if t.id is null then raise exception 'This audit template does not exist'; end if;
  end if;
  if length(coalesce(trim(p_title), '')) < 2 or length(coalesce(trim(p_title_sr), '')) < 2 or length(p_title) > 120 or length(p_title_sr) > 120 then
    raise exception 'Give the audit a name in English and Serbian';
  end if;
  if jsonb_typeof(coalesce(p_items, 'null'::jsonb)) <> 'array' or jsonb_array_length(p_items) not between 1 and 150 then raise exception 'A template has 1 to 150 items'; end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    sec := btrim(coalesce(x ->> 'section', '')); sec_en := btrim(coalesce(x ->> 'section_en', ''));
    if length(en) not between 2 and 200 or length(sr) not between 2 and 200 then raise exception 'Each item needs its text in English and Serbian'; end if;
    if length(sec) not between 2 and 80 or length(sec_en) not between 2 and 80 then raise exception 'Each item needs its section in English and Serbian'; end if;
    pts := coalesce((x ->> 'points')::int, 10);
    if pts not between 1 and 100 then raise exception 'Points are 1 to 100'; end if;
    crit := coalesce((x ->> 'critical')::boolean, false);
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9_]{2,20}$' or iid = any(used) or iid in ('notes', 'faults') then iid := 'x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8); end if;
    used := used || iid;
    if not coalesce((x ->> 'retired')::boolean, false) then live := live + 1; end if;
    out_ := out_ || jsonb_strip_nulls(jsonb_build_object('id', iid, 'type', 'check', 'section', sec, 'section_en', sec_en, 'label', en, 'label_sr', sr,
              'points', pts, 'critical', crit, 'photo_required', coalesce((x ->> 'photo_required')::boolean, crit),
              'severity', case when x ->> 'severity' in ('major', 'minor') and not crit then x ->> 'severity' end,
              'retired', case when coalesce((x ->> 'retired')::boolean, false) then true end,
              'only', (select f ->> 'only' from jsonb_array_elements(t.fields) f where f ->> 'id' = iid)));
  end loop;
  if live = 0 then raise exception 'Keep at least one item'; end if;
  if t.id is null then
    k := 'audit_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
    insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields, active)
    values (k, 'audit', trim(p_title), trim(p_title_sr), p_rid,
            out_ || '[{"id": "notes", "type": "text", "label": "Other remarks", "label_sr": "Ostale napomene"}]'::jsonb, p_active);
  else
    update public.form_templates set title = trim(p_title), title_sr = trim(p_title_sr), restaurant_id = p_rid, active = p_active,
           version = version + 1, updated_at = now(),
           fields = out_ || coalesce((select jsonb_agg(f) from jsonb_array_elements(t.fields) f where f ->> 'type' <> 'check'), '[]'::jsonb)
     where id = t.id;
  end if;
  return k;
end $function$;
CREATE OR REPLACE FUNCTION public.copy_audit_template(p_template uuid, p_rid uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; k text; nid uuid;
begin
  if not coalesce(app.strong_session() and (app.is_owner() or app.is_group_hr() or (app.is_group_chef() and app.chef_audit((select x.key from public.form_templates x where x.id = p_template)))), false) then raise exception 'Only an owner or group HR copies audit templates' using errcode = '42501'; end if;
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
end $function$;
CREATE OR REPLACE FUNCTION app.may_audit_outside(rid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select (app.owns(rid) or app.is_auditor() or app.is_group_chef()) and app.audit_independent(app.me(), rid) and not app.is_head_office(rid)
     and exists (select 1 from public.restaurants r where r.id = rid and r.active)
$function$;
CREATE OR REPLACE FUNCTION public.start_audit(tkey text, rid uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.form_templates; eid uuid; ind boolean;
begin
  if not (coalesce(app.can(rid, 'rota_edit', 2), false) or (coalesce(app.may_audit_outside(rid), false) and (app.owns(rid) or app.is_auditor() or app.chef_audit(tkey)))
          or exists (select 1 from app.lead_dept() l where l.rid = start_audit.rid and app.audit_base_key(tkey) = any (app.lead_keys()))) then
    raise exception 'Only the restaurant''s managers do audits' using errcode = '42501';
  end if;
  select * into t from public.form_templates where key = tkey and kind = 'audit' and active and (restaurant_id is null or restaurant_id = rid);
  if t.id is null or app.is_head_office(rid) then raise exception 'This audit is not set up for this restaurant'; end if;
  ind := app.audit_independent(app.me(), rid);
  -- two people tapping at once get the same open form
  perform pg_advisory_xact_lock(hashtext('audit:' || t.id::text || rid::text));
  select id into eid from public.form_entries where template_id = t.id and restaurant_id = rid and status = 'open'
     and coalesce(independent, false) = ind and (not ind or started_by = app.me()) order by created_at desc limit 1;
  if eid is not null then return eid; end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by, independent)
  values (t.id, t.version, (select jsonb_agg(f order by o) from jsonb_array_elements(t.fields) with ordinality x(f, o) where not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', rid::text) = rid::text),
          rid, to_char(clock_timestamp() at time zone 'Europe/Belgrade', 'YYYY-MM-DD HH24:MI:SS.US'),
          (now() at time zone 'Europe/Belgrade')::date, 'audit', app.me(), ind)
  returning id into eid;
  return eid;
end $function$;
CREATE OR REPLACE FUNCTION public.audit_places()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(x order by x ->> 'name'), '[]'::jsonb) from (
    select jsonb_build_object('id', r.id, 'name', r.name,
             'self', coalesce(app.can(r.id, 'rota_edit', 2), false) and not app.audit_independent(app.me(), r.id),
             'independent', (coalesce(app.can(r.id, 'rota_edit', 2), false) and app.audit_independent(app.me(), r.id)) or app.may_audit_outside(r.id),
             'manages', app.audit_manages(r.id))
           || case when app.is_group_chef() and not (app.can(r.id, 'rota_edit', 2) or app.can(r.id, 'control_centre', 1) or app.owns(r.id) or app.is_auditor())
                then '{"keys": ["audit_kitchen", "audit_pastry"]}'::jsonb else '{}'::jsonb end as x
      from public.restaurants r
     where app.me() is not null and app.strong_session() and r.active and not app.is_head_office(r.id)
       and (app.can(r.id, 'rota_edit', 2) or app.can(r.id, 'control_centre', 1) or app.may_audit_outside(r.id))
    union all
    select jsonb_build_object('id', r.id, 'name', r.name, 'self', true, 'independent', false, 'manages', false, 'lead', true, 'keys', to_jsonb(app.lead_keys()))
      from app.lead_dept() l join public.restaurants r on r.id = l.rid
     where r.active and app.lead_keys() is not null and not coalesce(app.can(r.id, 'rota_edit', 2), false)) y
$function$;
CREATE OR REPLACE FUNCTION app.may_see_file(bkt text, p text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a text[] := string_to_array(p, '/'); r uuid := app.try_uuid(a[1]); x uuid := app.try_uuid(a[2]);
begin
  if app.me() is null or r is null or x is null then return false; end if;
  if bkt = 'sick-notes' then return x = app.me() or app.is_hr_role(); end if;
  if bkt = 'issue-photos' then return x = app.me() or exists (select 1 from public.ops_issues o where o.photo = p and o.kind = 'maintenance' and not o.injury and o.status = 'open' and app.holds_issue(o.id))
      or ((app.manages(r) or app.is_group_hr())
      and (not exists (select 1 from public.ops_issues o where o.photo = p and o.kind = 'incident') or app.reads_incident(r, x))); end if;
  if bkt = 'audit-photos' then
    return app.can(r, 'rota_edit', 2) or app.can(r, 'control_centre', 1) or app.is_auditor() or app.lead_audit_entry(x) or (app.is_group_chef() and app.chef_audit_entry(x))
           or exists (select 1 from public.audit_fixes f where f.entry_id = x and f.assignee = app.me());
  end if;
  return false;
end $function$;
CREATE OR REPLACE FUNCTION public.audit_scores(d_from date, d_to date)
 RETURNS TABLE(restaurant_id uuid, key text, title text, audits integer, avg_score numeric, last_score numeric, last_at timestamp with time zone, self_check boolean, last_failed boolean, last_low boolean, crit_fails integer, rank_audits integer, rank_score numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select e.restaurant_id, t.key, t.title, count(*)::int, round(avg(e.score), 1),
         (array_agg(e.score order by e.filled_at desc))[1], max(e.filled_at), not coalesce(e.independent, false),
         (array_agg(e.crit_fail order by e.filled_at desc))[1], (array_agg(e.low_coverage order by e.filled_at desc))[1],
         count(*) filter (where e.crit_fail)::int, count(*) filter (where not e.low_coverage or e.crit_fail)::int,
         round(avg(case when e.crit_fail then 0 else e.score end) filter (where not e.low_coverage or e.crit_fail), 1)
    from public.form_entries e join public.form_templates t on t.id = e.template_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
     and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor() or (app.is_group_chef() and app.chef_audit(t.key)))
   group by e.restaurant_id, t.key, t.title, not coalesce(e.independent, false)
$function$;
CREATE OR REPLACE FUNCTION public.audit_trend(p_months integer DEFAULT 6)
 RETURNS TABLE(restaurant_id uuid, restaurant text, key text, title text, title_sr text, month date, independent boolean, audits integer, avg_score numeric, crit_fails integer, low integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select e.restaurant_id, r.name, t.key, t.title, t.title_sr, date_trunc('month', e.filled_at at time zone 'Europe/Belgrade')::date,
         coalesce(e.independent, false), count(*)::int, round(avg(e.score), 1), count(*) filter (where e.crit_fail)::int,
         count(*) filter (where e.low_coverage)::int
    from public.form_entries e join public.form_templates t on t.id = e.template_id join public.restaurants r on r.id = e.restaurant_id
   where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
     and e.filled_at >= date_trunc('month', now()) - make_interval(months => least(greatest(p_months, 1), 24) - 1)
     and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1) or app.is_auditor() or (app.is_group_chef() and app.chef_audit(t.key)))
   group by 1, 2, 3, 4, 5, 6, 7
   order by 2, 4, 6, 7
$function$;
CREATE OR REPLACE FUNCTION public.checklist_days(p_rid uuid, p_days integer DEFAULT 14)
 RETURNS TABLE(day date, which text, done boolean, at timestamp with time zone, by_name text, noes integer, items integer, out_of_range integer, readings jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select d::date, w.which, coalesce(e.status = 'done', false), e.filled_at, p.full_name,
         (select count(*)::int from jsonb_array_elements(e.fields) f where e.answers ->> (f ->> 'id') = 'no'),
         jsonb_array_length(coalesce(e.fields, t.fields)), r.bad, r.list
    from generate_series(app.business_day() - least(greatest(p_days, 1), 60), app.business_day() - 1, interval '1 day') d
    cross join (values ('opening', 1), ('kitchen_opening', 2), ('closing', 3), ('kitchen_closing', 4)) w(which, o)
    join public.form_templates t on t.key = app.check_key(w.which, p_rid) and t.restaurant_id = p_rid and t.active and d::date >= t.since and d::date >= coalesce((select o.opening_date from public.restaurants o where o.id = p_rid), d::date)
    left join public.form_entries e on e.template_id = t.id and e.restaurant_id = p_rid and e.person_id is null and e.stage = d::date::text
    left join public.people p on p.id = e.filled_by
    cross join lateral (
      select count(*) filter (where x.bad)::int as bad,
             jsonb_agg(jsonb_build_object('label', x.f ->> 'label', 'label_sr', x.f ->> 'label_sr', 'v', x.v, 'unit', x.f ->> 'unit', 'bad', x.bad)) as list
        from (select f, e.answers ->> (f ->> 'id') as v,
                     coalesce((e.answers ->> (f ->> 'id'))::numeric < (f ->> 'min')::numeric, false)
                       or coalesce((e.answers ->> (f ->> 'id'))::numeric > (f ->> 'max')::numeric, false) as bad
                from jsonb_array_elements(e.fields) f where f ->> 'type' = 'number' and e.answers ? (f ->> 'id')) x) r
   where (not app.is_group_chef() or w.which like 'kitchen%') and app.strong_session() and (coalesce(app.can(p_rid, 'rota_edit', 2), false) or coalesce(app.can(p_rid, 'control_centre', 1), false)
                                   or coalesce(app.may_audit_outside(p_rid), false))
   order by 1 desc, w.o
$function$;
create policy form_entries_sel_chef on public.form_entries for select to authenticated
  using (kind = 'audit' and (select app.is_group_chef()) and template_id in (select t.id from public.form_templates t where t.kind = 'audit' and t.key ~ '^audit_(kitchen|pastry)(_[0-9a-f]{8})?$'));
create policy audit_fixes_sel_chef on public.audit_fixes for select to authenticated
  using ((select app.is_group_chef()) and entry_id in (select e.id from public.form_entries e where e.kind = 'audit'));

-- A new phone: the corporate chef has a password and a 2-step code like a manager
CREATE OR REPLACE FUNCTION public.start_phone_reset(pid uuid, why text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record; who text; o uuid; r text := left(btrim(coalesce(why, '')), 200); k text := pid::text || ':' || extract(epoch from now())::bigint;
begin
  select * into p from public.people where id = pid;
  if p is null or not coalesce(app.is_owner() or app.is_group_hr() or app.owns(p.restaurant_id), false) or not app.may_reset_login(pid) then return false; end if;
  if p.end_date < (now() at time zone 'Europe/Belgrade')::date or p.user_id is null then return false; end if;
  if not p.group_chef and not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)) then return false; end if;
  if length(r) < 5 then raise exception 'Write the reason, for example: new phone' using errcode = '22023'; end if;
  who := (select full_name from public.people where id = app.me());
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER 2-STEP RESET', jsonb_build_object('restaurant_id', p.restaurant_id, 'reason', r));
  for o in select x from app.owner_ids(p.restaurant_id) x where x <> pid loop
    perform app.notify(o, 'login_reset', k, '2-step code taken off', format('%s took the old 2-step code off %s''s sign-in. Reason: %s', who, p.full_name, r),
      'Kod u 2 koraka uklonjen', format('%s uklanja stari kod u 2 koraka sa prijave: %s. Razlog: %s', who, p.full_name, r), '#/person?id=' || pid);
  end loop;
  perform app.notify(pid, 'login_reset', k, 'Your 2-step code was taken off', format('%s took it off (%s). You set up a new code at your next sign-in. If you did not ask for this, tell an owner now.', who, r),
    'Vaš kod u 2 koraka je uklonjen', format('Uklanja ga %s (%s). Novi kod podešavate pri sledećoj prijavi. Ako ovo niste tražili, odmah javite vlasniku.', who, r), '#/security');
  return true;
end $function$;

-- The kitchen checklists as they are set up now, with the opening and closing list of one restaurant
create function public.kitchen_lists(p_rid uuid) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'items', t.fields, 'can_edit', true) order by t.key desc), '[]'::jsonb)
    from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active and t.key like 'k%');
end $f$;

-- The same questions in every kitchen. Each kitchen keeps its own number lines: its named fridges and freezers and the delivery line.
create function public.kitchen_list_everywhere(p_rid uuid, p_which text) returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare src jsonb; r record; n int := 0;
begin
  if not app.is_group_chef() or p_which not in ('kitchen_opening', 'kitchen_closing') then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  select t.fields into src from public.form_templates t where t.kind = 'checklist' and t.restaurant_id = p_rid and t.key = app.check_key(p_which, p_rid) and t.active;
  if src is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  for r in select t.restaurant_id, t.fields from public.form_templates t join public.restaurants x on x.id = t.restaurant_id and x.active
            where t.kind = 'checklist' and t.active and t.restaurant_id <> p_rid and t.key = app.check_key(p_which, t.restaurant_id) order by x.name loop
    perform public.set_checklist_items(r.restaurant_id, p_which,
      coalesce((select jsonb_agg(f order by o) from jsonb_array_elements(r.fields) with ordinality a(f, o) where f ->> 'type' = 'number'), '[]'::jsonb)
      || coalesce((select jsonb_agg(f order by o) from jsonb_array_elements(src) with ordinality a(f, o) where f ->> 'type' <> 'number'), '[]'::jsonb));
    n := n + 1;
  end loop;
  return n;
end $f$;

-- All kitchens side by side. Counts and shares only: no names but the head chef, no cash, no pay.
create function public.group_chef_day() returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare d date := app.business_day(); r record; res jsonb := '[]'::jsonb; share numeric; deps uuid[];
begin
  if not app.is_group_chef() then raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  for r in select x.id, x.name from public.restaurants x where x.active and x.kind = 'restaurant' and coalesce(x.opening_date, d) <= d order by x.name loop
    deps := array(select y.id from public.departments y where y.restaurant_id = r.id and (y.name ~* app.dept_re('kitchen') or y.name ~* app.dept_re('stewarding')));
    perform set_config('app.chef_day', 'on', true);
    select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
      cross join lateral (select sum(z.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[r.id]) z where z.department_id = any (deps)) l
     where c.restaurant_id = r.id and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
    perform set_config('app.chef_day', 'off', true);
    res := res || jsonb_build_object('id', r.id, 'name', r.name, 'share', share,
      'head_chef', (select p.full_name from public.people p where p.restaurant_id = r.id and p.head_chef and (p.end_date is null or p.end_date >= d) order by p.id limit 1),
      'audits', (select coalesce(jsonb_agg(jsonb_build_object('title', a.title, 'title_sr', a.title_sr, 'id', a.id, 'score', a.score, 'crit', a.crit_fail, 'low', a.low_coverage, 'at', a.filled_at) order by a.base), '[]'::jsonb)
        from (select distinct on (app.audit_base_key(t.key)) app.audit_base_key(t.key) as base, t.title, t.title_sr, e.id, e.score, e.crit_fail, e.low_coverage, e.filled_at
                from public.form_templates t left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.status = 'done' and e.voided_at is null
               where t.kind = 'audit' and t.active and app.chef_audit(t.key) and (t.restaurant_id is null or t.restaurant_id = r.id)
               order by app.audit_base_key(t.key), e.filled_at desc nulls last) a),
      'fixes', (select jsonb_build_object('open', count(*), 'late', count(*) filter (where f.due_at < now()), 'critical', count(*) filter (where f.severity = 'critical'))
                  from public.audit_fixes f where f.restaurant_id = r.id and f.status in ('open', 'verify') and app.chef_audit_entry(f.entry_id)),
      'checks', (select jsonb_build_object('due', count(*), 'done', count(*) filter (where e.status = 'done'))
                   from generate_series(d - 7, d - 1, interval '1 day') g
                   join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active and t.key like 'k%' and g::date >= t.since
                   left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = g::date::text
                  where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = g::date and c.closed_all_day)),
      'reading', (select jsonb_build_object('of', count(*), 'done', count(*) filter (where app.sop_state(s.id, u.person_id) = 'read'))
                    from public.sops s cross join lateral app.sop_audience(s) u where s.status = 'published' and s.dept in ('kitchen', 'stewarding') and u.restaurant_id = r.id));
  end loop;
  return jsonb_build_object('day', d, 'kitchens', res,
    'drafts', (select count(*) from public.sop_drafts x join public.sops s on s.id = x.sop_id where s.dept in ('kitchen', 'stewarding') and s.status <> 'archived'));
end $f$;
revoke all on function public.kitchen_lists(uuid), public.kitchen_list_everywhere(uuid, text), public.group_chef_day() from public, anon;
grant execute on function public.kitchen_lists(uuid), public.kitchen_list_everywhere(uuid, text), public.group_chef_day() to authenticated;

-- The sous chef (Zsolt, 24 Dec 13:09): makes the kitchen and stewarding rota and finds cover. Days off, hours and sales stay with the head chef.
alter table public.people add column sous_chef boolean not null default false;
grant select (sous_chef), update (sous_chef) on public.people to authenticated;
create function app.plans_kitchen() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = app.me() and (p.head_chef or p.sous_chef))
$f$;
revoke all on function app.plans_kitchen() from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.lead_deps()
 RETURNS uuid[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(array_agg(d.id), '{}') from app.lead_dept() l join public.people me_ on me_.id = app.me()
    join public.departments d on d.restaurant_id = l.rid
     and (d.id = l.dep or ((me_.head_chef or me_.sous_chef) and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding'))))
$function$;
CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; the GM ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  -- a head chef leads a kitchen; who stops leading it is no head chef any more
  if new.head_chef and not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.head_chef := false; end if;
  if new.head_chef or not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.sous_chef := false; end if;
  if auth.uid() is not null and ((new.head_chef and not (tg_op = 'UPDATE' and old.head_chef)) or (new.sous_chef and not (tg_op = 'UPDATE' and old.sous_chef)))
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who is head chef or sous chef' using errcode = '42501';
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.dept_lead(rid uuid, dept text, d date, not_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id from public.people p join public.departments dp on dp.id = p.lead_department and dp.restaurant_id = rid
   where p.restaurant_id = rid and not (p.id = any (coalesce(not_ids, '{}'))) and not app.away(p.id, d)
     and dp.name ~* case dept when 'kitchen' then '(kitchen|kuhinj|pastry|poslastič)' when 'bar' then '(bar|šank)' else '(floor|sala|service|servis)' end
   order by p.head_chef desc, p.sous_chef, p.id limit 1
$function$;
CREATE OR REPLACE FUNCTION public.whoami()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'lead_department', (select d.name from public.departments d where d.id = p.lead_department and d.restaurant_id = p.restaurant_id),
    'head_chef', app.is_head_chef(), 'sous_chef', app.plans_kitchen() and not app.is_head_chef(), 'group_chef', app.is_group_chef(),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(), 'hr_role', app.is_hr_role(),
    'privacy_seen', p.privacy_seen_at is not null and coalesce(p.privacy_wording, 1) >= app.privacy_wording_now(),
    'agency', p.agency,
    'kitchen', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and d.name ~* 'kitchen|kuhinj|pastry|poslast'),
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'law_at', coalesce((select jsonb_object_agg(y.rid, y.o) from (select o.restaurant_id as rid, jsonb_object_agg(o.key, o.is_on) as o from public.law_overrides o
       where app.is_group_hr() or app.is_member(o.restaurant_id) group by 1) y), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme,
                                          'closed', coalesce(r.closed_on < (now() at time zone 'Europe/Belgrade')::date, false)) order by r.kind desc, r.name)
      from public.restaurants r where (r.active or (r.closed_on is not null and app.is_group_hr())) and (app.is_member(r.id) or (r.active and app.is_group_chef()))), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$function$;
CREATE OR REPLACE FUNCTION public.lead_cover(oid uuid, pid uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.open_shifts;
begin
  select * into o from public.open_shifts where id = oid for update;
  if o.id is null or not app.plans_kitchen() or o.restaurant_id <> (select l.rid from app.lead_dept() l) or not coalesce(o.department_id = any (app.lead_deps()), false) then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if o.filled_at is not null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not exists (select 1 from jsonb_array_elements(app.chef_free(o)) f where f ->> 'id' = pid::text) then
    raise exception 'They are not free for this shift any more. Refresh the page' using errcode = '23514';
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover');
  update public.open_shifts set filled_by = pid, filled_at = now() where id = oid;
end $function$;
CREATE OR REPLACE FUNCTION public.lead_copy_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare w0 date := week - (extract(isodow from week)::int - 1); s record; n int := 0; bad jsonb := '[]'::jsonb;
begin
  if not app.plans_kitchen() then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = (select l.rid from app.lead_dept() l) and w.week_start = w0 and w.status <> 'draft') then
    raise exception 'This week is already published: change single shifts' using errcode = '23514';
  end if;
  for s in select x.person_id, p.full_name, x.work_date + 7 as day, min(x.start_at)::time as t0, min(x.end_at)::time as t1, min(x.break_min) as brk
             from public.shifts x join public.people p on p.id = x.person_id
            where x.restaurant_id = (select l.rid from app.lead_dept() l) and p.restaurant_id = x.restaurant_id and p.department_id = any (app.lead_deps()) and x.kind = 'work'
              and x.work_date between w0 - 7 and w0 - 1 and x.work_date + 7 >= app.business_day() and app.person_rank(p.id) = 0
              and not exists (select 1 from public.shifts y where y.person_id = x.person_id and y.work_date = x.work_date + 7)
              and not exists (select 1 from public.requests q where q.person_id = x.person_id and q.status = 'approved' and q.kind <> 'swap' and x.work_date + 7 between q.start_date and q.end_date)
            group by 1, 2, 3 having count(*) = 1 order by 3, 2 loop
    begin
      perform public.lead_save_shift(s.person_id, s.day, s.t0, s.t1, s.brk);
      n := n + 1;
    exception when others then
      bad := bad || jsonb_build_object('name', s.full_name, 'day', s.day, 'why', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('copied', n, 'skipped', bad);
end $function$;
CREATE OR REPLACE FUNCTION public.chef_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; deps uuid[]; d date := app.business_day(); share numeric; res jsonb;
begin
  if not app.plans_kitchen() then raise exception 'Only the head chef sees this' using errcode = '42501'; end if;
  select l.rid into rid from app.lead_dept() l;
  deps := app.lead_deps();
  perform set_config('app.chef_day', 'on', true);
  -- only days that are closed, so the cost and the sales are of the same days
  select round(100 * sum(l.cost) / nullif(sum(c.sales_ex_vat), 0), 1) into share from public.daily_closes c
    cross join lateral (select sum(x.labour_cost) as cost from public.labour_by_department(c.business_date, c.business_date, array[rid]) x where x.department_id = any (deps)) l
   where c.restaurant_id = rid and c.business_date between d - 7 and d - 1 and not c.closed_all_day;
  perform set_config('app.chef_day', 'off', true);
  select jsonb_build_object('restaurant_id', rid, 'day', d, 'full', app.is_head_chef(), 'share', case when app.is_head_chef() then share end,
    'sales', (select coalesce(jsonb_agg(jsonb_build_object('day', c.business_date, 'sales', round(c.sales_ex_vat), 'covers', c.covers, 'closed', c.closed_all_day) order by c.business_date desc), '[]'::jsonb)
                from public.daily_closes c where c.restaurant_id = rid and c.business_date between d - 7 and d - 1 and app.is_head_chef()),
    'guests', coalesce((select o.covers from public.forecast_overrides o where o.restaurant_id = rid and o.day = d),
                (select round(avg(c.covers)) from public.daily_closes c where c.restaurant_id = rid and not c.closed_all_day and c.business_date in (d - 7, d - 14, d - 21, d - 28))),
    'team', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', s.job_title, 'phone', p.phone, 'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'),
                 'in', exists (select 1 from public.clock_entries c where c.person_id = p.id and c.restaurant_id = rid and c.work_date = d and c.out_at is null),
                 'late', s.start_at < (now() at time zone 'Europe/Belgrade') - interval '10 minutes' and s.end_at > (now() at time zone 'Europe/Belgrade')
                   and not exists (select 1 from public.clock_entries c where c.person_id = p.id and c.work_date = d and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > s.start_at))
                   and not exists (select 1 from public.hours h where h.person_id = p.id and h.work_date = d and h.no_show)
                   and not exists (select 1 from public.daily_closes z where z.restaurant_id = rid and z.business_date = d and z.closed_all_day)) order by s.start_at, p.full_name), '[]'::jsonb)
               from public.shifts s join public.people p on p.id = s.person_id where s.restaurant_id = rid and s.work_date = d and s.kind = 'work' and s.department_id = any (deps)),
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'person_id', q.person_id, 'name', p.full_name, 'kind', q.kind, 'start_date', q.start_date, 'end_date', q.end_date, 'note', q.note,
                   'swap_person_id', q.swap_person_id, 'swap_name', sp.full_name, 'swap_agreed_at', q.swap_agreed_at, 'created_at', q.created_at,
                   'also', (select count(distinct o.person_id) from public.requests o join public.people op on op.id = o.person_id where o.restaurant_id = rid and o.id <> q.id and o.status = 'approved' and o.kind <> 'swap'
                             and op.department_id = any (deps) and o.start_date <= q.end_date and o.end_date >= q.start_date)) order by q.start_date), '[]'::jsonb)
                   from public.requests q join public.people p on p.id = q.person_id left join public.people sp on sp.id = q.swap_person_id
                  where q.restaurant_id = rid and q.status = 'pending' and q.end_date >= d and app.chef_decides(q)),
    'open', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'day', o.work_date, 'start', to_char(o.start_at, 'HH24:MI'), 'end', to_char(o.end_at, 'HH24:MI'), 'job_title', o.job_title,
                 'free', app.chef_free(o)) order by o.start_at), '[]'::jsonb)
               from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.department_id = any (deps) and o.end_at > (now() at time zone 'Europe/Belgrade') and o.work_date <= d + 7)) into res;
  return res;
end $function$;
-- The test sous chefs get the tick
update public.people p set lead_department = p.department_id, sous_chef = true from public.departments d
 where d.id = p.department_id and p.job_title = 'Sous chef' and d.name ~* app.dept_re('kitchen') and (p.end_date is null or p.end_date >= current_date) and not p.head_chef and not p.is_system
   and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role::text <> 'staff' and app.role_live(ra));
commit;
