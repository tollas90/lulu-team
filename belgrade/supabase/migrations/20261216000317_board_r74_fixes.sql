-- Five boards, round 74: a task waiting for a checker who left or is on leave goes to the GM; no amount column takes NaN or Infinity.
-- No existing row is changed.
begin;
-- a task waiting for a check: when the checker has left or is on leave, the GM (or whoever stands in) checks it, never who did it
create or replace function app.task_checker(t tasks) returns uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select case when t.check_by is null or t.restaurant_id is null then t.check_by
              when exists (select 1 from public.people p where p.id = t.check_by and (p.end_date is null or p.end_date >= app.task_today())) and not coalesce(app.off_today(t.check_by, app.task_today()), false) then t.check_by
              else coalesce(app.task_gm(t.restaurant_id, app.task_today(), array_remove(array[t.check_by, t.done_by, t.owner_id], null)), t.check_by) end
$function$;
CREATE OR REPLACE FUNCTION public.check_task(p_id uuid, p_ok boolean, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.tasks; why text := nullif(btrim(coalesce(p_note, '')), '');
begin
  select * into t from public.tasks where id = p_id for update;
  if t.id is null or app.me() is null or (t.check_by is distinct from app.me() and app.task_checker(t) is distinct from app.me()) or t.status <> 'waiting_check' then
    raise exception 'This task is not waiting for your check' using errcode = '42501';
  end if;
  if coalesce(p_ok, false) then
    update public.tasks set status = 'done' where id = p_id;
    perform app.task_log(p_id, 'checked_ok', null, why);
    return 'done';
  end if;
  if why is null then raise exception 'Say what still needs doing' using errcode = '22023'; end if;
  update public.tasks set status = 'open', done_at = null, done_by = null, due_on = greatest(due_on, app.task_today()) where id = p_id returning * into t;
  perform app.task_log(p_id, 'sent_back', t.owner_id, why);
  perform app.task_tell(t.owner_id, t, 'A task was sent back to you', 'Zadatak ti je vraćen');
  return 'open';
end $function$;
CREATE OR REPLACE FUNCTION public.my_tasks()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(app.task_json(t) order by t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and (
       (t.status in ('open', 'stuck') and (app.task_holder(t) = app.me() or (t.owner_id = app.me() and t.kind in ('manual', 'recurring'))) and app.task_live(t))
    or (t.status = 'waiting_check' and (t.check_by = app.me() or t.owner_id = app.me() or app.task_checker(t) = app.me()))
    or (t.status = 'done' and t.done_by = app.me() and (t.done_at at time zone 'Europe/Belgrade')::date = (now() at time zone 'Europe/Belgrade')::date))
$function$;
CREATE OR REPLACE FUNCTION app.task_json(t tasks)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with h as (select app.task_holder(t) as id)
  select jsonb_build_object('id', t.id, 'key', t.source_key, 'kind', t.kind, 'restaurant_id', t.restaurant_id,
    'restaurant', (select name from public.restaurants where id = t.restaurant_id),
    'title', t.title, 'title_sr', t.title_sr, 'note', t.note, 'url', t.url,
    'owner_id', t.owner_id, 'holder_id', h.id, 'holder', (select full_name from public.people where id = h.id),
    'owner', (select full_name from public.people where id = t.owner_id), 'away', h.id is distinct from t.owner_id,
    'mine', coalesce(h.id = app.me(), false), 'owner_me', coalesce(t.owner_id = app.me(), false),
    'to_check', t.status = 'waiting_check' and (coalesce(t.check_by = app.me(), false) or coalesce(app.task_checker(t) = app.me(), false)),
    'checker', (select full_name from public.people where id = case when t.status = 'waiting_check' then app.task_checker(t) else t.check_by end), 'created_by', t.created_by,
    'due_now', t.due_now, 'due_on', t.due_on, 'due_time', to_char(t.due_time, 'HH24:MI'),
    'needs_photo', t.needs_photo, 'photo', t.photo_path, 'status', t.status, 'stuck_reason', t.stuck_reason,
    'missed', t.status = 'done' and exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'missed'),
    'done_on', (t.done_at at time zone 'Europe/Belgrade')::date,
    'events', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'what', e.what, 'note', e.note,
                 'by', (select full_name from public.people where id = e.by_id), 'to', (select full_name from public.people where id = e.to_person)) order by e.at, e.id), '[]'::jsonb)
                 from public.task_events e where e.task_id = t.id))
  from h
$function$;
CREATE OR REPLACE FUNCTION app.sees_task_photo(n text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from public.tasks t where t.photo_path = n and app.me() in (t.owner_id, t.check_by, t.created_by, case when t.status = 'waiting_check' then app.task_checker(t) end))
$function$;
CREATE OR REPLACE FUNCTION app.inbox_counts(person uuid)
 RETURNS TABLE(act integer, today integer, week integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  t date := (now() at time zone 'Europe/Belgrade')::date;
  bd date := (now() at time zone 'Europe/Belgrade' - interval '5 hours')::date;  -- the business day, as in the app
  uid uuid; rids uuid[];
  old_sub text := current_setting('request.jwt.claim.sub', true);
  old_claims text := current_setting('request.jwt.claims', true);
  a int := 0; d int := 0; w int := 0; x int; y int; z int;
begin
  select p.user_id into uid from public.people p where p.id = person and (p.end_date is null or p.end_date >= t);
  if uid is null then return query select 0, 0, 0; return; end if;
  select array_agg(r.id) into rids from public.restaurants r
   where not app.is_head_office(r.id) and exists (select 1 from public.role_assignments ra
     where ra.person_id = person and ra.role::text in ('gm', 'manager') and app.role_live(ra)
       and (ra.restaurant_id is null or ra.restaurant_id = r.id));
  if rids is null then return query select 0, 0, 0; return; end if;
  -- managers sign in with a second step, so their rules are read as such
  perform set_config('request.jwt.claim.sub', uid::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', uid, 'aal', 'aal2')::text, true);

  -- missed closes: yesterday always, older days only once the restaurant had closed a day before them
  select count(*) into x from unnest(rids) r(id) cross join generate_series(1, 7) i
   where bd - i >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), bd - i) and not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = bd - i)
     and app.key_holder('close:' || r.id || ':' || (bd - i)) = person
     and (i = 1 or exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date between bd - 8 and bd - i - 1));
  a := a + x;
  select count(*) into x from public.hour_fix_requests f where f.restaurant_id = any(rids) and f.status = 'open' and f.person_id <> person and app.key_holder('fix:' || f.id) = person;
  a := a + x;
  select count(*) into x from public.audit_fixes f where f.status = 'open' and f.due_at < now()
     and (f.assignee = person or f.restaurant_id = any(rids)) and app.key_holder('auditfix:' || f.id) = person;
  a := a + x;

  select count(*) filter (where s.since < bd - 3), count(*) filter (where s.since >= bd - 3) into x, y from (
    select (q.created_at at time zone 'Europe/Belgrade')::date as since from public.requests q
     where q.restaurant_id = any(rids) and q.status = 'pending' and q.person_id <> person and app.key_holder('request:' || q.id) = person
    union all
    select (c.asked_at at time zone 'Europe/Belgrade')::date from public.close_signoffs c where c.person_id = person and c.answer is null
    union all
    select min(h.work_date) + 1 from public.hours h
     where h.restaurant_id = any(rids) and h.confirmed_by is null and h.person_id <> person and app.may_confirm_edits(h.editors, h.restaurant_id) and h.work_date between bd - 14 and bd - 3
     group by h.restaurant_id, date_trunc('week', h.work_date)
     having app.key_holder('hours:' || h.restaurant_id || ':' || date_trunc('week', min(h.work_date))::date) = person
    union all
    select k.business_date + 1 from public.slips_to_check() k where k.can_check and k.restaurant_id = any(rids) and app.key_holder('slip:' || k.restaurant_id || ':' || k.business_date) = person
  ) s;
  a := a + x; d := d + y;

  with al as (
    select h.due, h.what ~ '(has expired|decide now|Cannot work yet)' as serious,
           h.what ~ '^(Health certificate has expired|Work permit has expired|Cannot work yet)' and exists (select 1 from public.shifts s
             where s.person_id = h.person_id and s.work_date = bd and s.kind = 'work') as now_
      from public.hr_alerts() h where h.restaurant_id = any(rids) and app.key_holder('alert:' || h.person_id || ':' || h.what) = person
  )
  select count(*) filter (where now_ or (serious and due < bd - 3)),
         count(*) filter (where not now_ and serious and coalesce(due, bd) >= bd - 3),
         count(*) filter (where not serious)
    into x, y, z from al;
  a := a + x; d := d + y; w := w + z;

  select count(*) filter (where s.since < bd - 10), count(*) filter (where s.since is null or s.since >= bd - 10) into x, y from (
    select f.due_on as since from public.form_entries f
     where f.restaurant_id = any(rids) and f.kind = 'hr' and f.status = 'open' and f.due_on <= bd + 3 and f.person_id is distinct from person and app.key_holder('form:' || f.id) = person
    union all
    select (f.created_at at time zone 'Europe/Belgrade')::date from public.form_entries f
     where f.restaurant_id = any(rids) and f.kind = 'audit' and f.status = 'open' and app.can(f.restaurant_id, 'rota_edit', 2) and (not coalesce(f.independent, false) or f.started_by = person) and app.key_holder('audit:' || f.id) = person
    union all
    select (min(f.created_at) at time zone 'Europe/Belgrade')::date from public.audit_fixes f
     where f.restaurant_id = any(rids) and f.status = 'open' and app.can(f.restaurant_id, 'rota_edit', 2)
     group by f.restaurant_id
     having app.key_holder('auditfixes:' || f.restaurant_id) = person
  ) s;
  d := d + x; w := w + y;

  select count(*) filter (where i.injury or (i.kind = 'incident' and i.day < bd - 3)),
         count(*) filter (where (i.kind = 'incident' and not i.injury and i.day >= bd - 3) or (i.kind = 'maintenance' and i.day < bd - 10)),
         count(*) filter (where i.kind = 'maintenance' and i.day >= bd - 10)
    into x, y, z from (select o.kind, o.injury or (o.urgent and (o.kind = 'maintenance' or o.category = 'food_safety')) or o.details_due as injury, (o.created_at at time zone 'Europe/Belgrade')::date as day
                         from public.ops_issues o where o.restaurant_id = any(rids) and o.status = 'open' and app.key_holder('issue:' || o.id) = person) i;
  a := a + x; d := d + y; w := w + z;

  -- tasks given by people (made by hand or on repeat)
  select count(*) filter (where t2.due_now or t2.due_on < bd), count(*) filter (where not t2.due_now and t2.due_on = bd),
         count(*) filter (where not t2.due_now and t2.due_on > bd) into x, y, z
    from public.tasks t2 where t2.kind <> 'derived' and t2.status in ('open', 'stuck') and app.task_holder(t2) = person;
  a := a + x; d := d + y; w := w + z;
  select count(*) into x from public.tasks t2 where t2.status = 'waiting_check' and app.task_checker(t2) = person;
  d := d + x;

  perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(old_claims, ''), true);
  return query select a, d, w;
end $function$;
CREATE OR REPLACE FUNCTION public.set_task_status(p_task text, p_status text, p_reason text DEFAULT NULL::text, p_photo text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare t public.tasks; me_ uuid := app.me(); h uuid; why text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if p_status not in ('done', 'stuck', 'open') then raise exception 'Unknown status' using errcode = '22023'; end if;
  t := app.task_take(p_task);
  h := app.task_holder(t);
  -- the person who gave a task may also finish it (to take it back)
  if t.source_key like 'reward:%' then raise exception 'This closes by itself once you decide' using errcode = '22023'; end if;
  if h is distinct from me_ and not (p_status = 'done' and (t.created_by is not distinct from me_ or t.owner_id = me_)) then raise exception 'This task belongs to someone else' using errcode = '42501'; end if;
  if t.status = 'done' or (t.status = 'waiting_check' and p_status <> 'done') then raise exception 'This task is already finished' using errcode = '22023'; end if;
  if p_status = 'done' then
    if t.kind = 'training' then raise exception 'This closes by itself once you have read and confirmed' using errcode = '22023'; end if;
    if t.source_key like 'watch:%' then raise exception 'Sign it off: the task closes by itself then' using errcode = '22023'; end if;
    if t.kind = 'derived' then raise exception 'This closes by itself once the record is fixed' using errcode = '22023'; end if;
    if t.status = 'waiting_check' then return t.status; end if;
    if p_photo is not null and (t.restaurant_id is null or p_photo not like t.restaurant_id::text || '/' || me_::text || '/%' or not app.storage_has('task-photos', p_photo)) then
      raise exception 'The photo did not arrive. Try again' using errcode = '22023';
    end if;
    if t.needs_photo and p_photo is null and h = me_ then raise exception 'Add a photo first' using errcode = '22023'; end if;
    update public.tasks set status = case when check_by is not null and check_by <> me_ then 'waiting_check' else 'done' end,
      stuck_reason = null, photo_path = coalesce(p_photo, photo_path), done_at = now(), done_by = me_ where id = t.id returning * into t;
    perform app.task_log(t.id, 'done');
    if t.status = 'waiting_check' then perform app.task_tell(app.task_checker(t), t, 'A task waits for your check', 'Zadatak čeka tvoju proveru'); end if;
  elsif p_status = 'stuck' then
    if why is null then raise exception 'Say what is in the way' using errcode = '22023'; end if;
    update public.tasks set status = 'stuck', stuck_reason = left(why, 300) where id = t.id returning * into t;
    perform app.task_log(t.id, 'stuck', null, why);
    perform app.stuck_tell(t);
  else
    if t.status <> 'stuck' then return t.status; end if;
    update public.tasks set status = 'open', stuck_reason = null where id = t.id returning * into t;
    perform app.task_log(t.id, 'unstuck');
  end if;
  return t.status;
end $function$;
-- "NaN" and "Infinity" are numbers for Postgres: no amount column accepts them
do $n$ declare r record; begin
  for r in select c.table_name as relname, string_agg(format('%1$I is distinct from ''NaN''', c.column_name) || case when c.numeric_precision is null then format(' and %1$I is distinct from ''Infinity'' and %1$I is distinct from ''-Infinity''', c.column_name) else '' end, ' and ' order by c.ordinal_position) as ck
             from information_schema.columns c join information_schema.tables b on b.table_schema = c.table_schema and b.table_name = c.table_name and b.table_type = 'BASE TABLE'
            where c.table_schema = 'public' and c.data_type = 'numeric' and c.is_generated = 'NEVER'
              and not exists (select 1 from pg_constraint k where k.conname = c.table_name || '_real_numbers') group by c.table_name loop
    execute format('alter table public.%I add constraint %I check (%s)', r.relname, r.relname || '_real_numbers', r.ck);
  end loop;
end $n$;
commit;
