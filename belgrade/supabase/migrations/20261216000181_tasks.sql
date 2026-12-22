-- Step 2, Tasks (owner-decided 22 Dec). One list; every task has one named owner.
-- Items the app works out from records (a close missing, hours to confirm...) keep closing themselves: they get a row
-- only when handed over or marked stuck. Until then the owner is worked out by app.task_owner.
-- T1 who owns what: app.task_owner, app.away, app.key_info (what a key like 'close:<restaurant>:<date>' means).
-- T2 tasks, task_events, task_templates; all writes go through functions.
-- T3 hand over, done, check, stuck; manual and recurring tasks; task photos.
-- T4 crons belgrade-tasks-make (05:00 Belgrade) and belgrade-tasks-overdue (hourly, one reminder and one step up).
-- T5 the 07:00 digest counts only a person's own tasks.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000181'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000181 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.tasks') is not null then
    raise exception 'Migration 20261216000181 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- T2. tables ---------------------------------------------------------------------------------------------------------------
create table public.task_templates (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  title text not null check (length(btrim(title)) between 2 and 120),
  title_sr text check (length(title_sr) <= 120),
  note text check (length(note) <= 500),
  dept text check (dept in ('kitchen', 'bar', 'floor')),
  rule text not null check (rule in ('person', 'mod', 'head_chef', 'bar_lead')),
  person_id uuid references public.people(id) on delete set null,
  sched text not null check (sched in ('daily', 'weekly', 'monthly')),
  weekdays smallint[] check (weekdays <@ '{1,2,3,4,5,6,7}'::smallint[]),
  month_day int check (month_day between 1 and 31),
  due_time time,
  check_done boolean not null default false,
  needs_photo boolean not null default false,
  active boolean not null default true,
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now());

create table public.tasks (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid references public.restaurants(id) on delete cascade,   -- null: a group task
  kind text not null check (kind in ('manual', 'recurring', 'training', 'derived')),
  source_key text check (length(source_key) <= 300),
  title text not null check (length(btrim(title)) between 2 and 160),
  title_sr text check (length(title_sr) <= 160),
  note text check (length(note) <= 1000),
  url text check (url ~ '^#/'),
  dept text,
  owner_id uuid not null references public.people(id) on delete cascade,
  created_by uuid references public.people(id) on delete set null,
  due_now boolean not null default false,
  due_on date,
  due_time time,
  check_by uuid references public.people(id) on delete set null,
  needs_photo boolean not null default false,
  photo_path text check (length(photo_path) <= 200),
  status text not null default 'open' check (status in ('open', 'waiting_check', 'done', 'stuck')),
  stuck_reason text check (length(stuck_reason) <= 300),
  done_at timestamptz,
  done_by uuid references public.people(id) on delete set null,
  template_id uuid references public.task_templates(id) on delete set null,
  created_at timestamptz not null default now());
create unique index tasks_source on public.tasks (source_key) where source_key is not null;
create unique index tasks_once on public.tasks (template_id, due_on) where template_id is not null;
create index tasks_owner on public.tasks (owner_id, status);
create index tasks_rest on public.tasks (restaurant_id, status);

create table public.task_events (
  id bigint generated always as identity primary key,
  task_id uuid not null references public.tasks(id) on delete cascade,
  at timestamptz not null default now(),
  by_id uuid references public.people(id) on delete set null,
  what text not null check (what in ('created', 'handed', 'away_moved', 'done', 'checked_ok', 'sent_back', 'stuck', 'unstuck', 'reminded', 'escalated')),
  to_person uuid references public.people(id) on delete set null,
  note text check (length(note) <= 500));
create index task_events_task on public.task_events (task_id, at);

-- T1. who ------------------------------------------------------------------------------------------------------------------
create function app.task_today() returns date language sql stable as
$$ select (now() at time zone 'Europe/Belgrade' - interval '5 hours')::date $$;

-- 5 group (owner, CEO, group HR), 3 GM, 2 manager, 1 department lead, 0 staff; null: does not work there
create function app.task_level(pid uuid, rid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when p.id is null or p.is_system or (p.end_date is not null and p.end_date < app.task_today()) then null
    when exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id is null
                   and ra.role::text in ('owner', 'ceo', 'group_hr') and app.role_live(ra)) then 5
    else coalesce(
      (select max(case ra.role::text when 'gm' then 3 when 'manager' then 2 end) from public.role_assignments ra
        where ra.person_id = pid and (ra.restaurant_id = rid or ra.restaurant_id is null) and app.role_live(ra)),
      case when p.restaurant_id = rid then case when p.lead_department is not null then 1 else 0 end
           when exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid and app.role_live(ra)) then 0 end)
    end
  from (select pid as id) x left join public.people p on p.id = x.id
$$;

-- not here today (approved leave or sickness, or a sick/leave day on the rota): cannot be handed anything
create function app.off_today(pid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and d between q.start_date and q.end_date)
      or exists (select 1 from public.shifts s where s.person_id = pid and s.work_date = d and s.kind in ('sick', 'annual_leave'))
$$;

-- away: left, on leave, sick, or not working that day. Someone never put on a rota that week (salaried) works their days.
create function app.away(pid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select
    case
      when (p.end_date is not null and p.end_date < d) or (p.start_date is not null and p.start_date > d) then true
      when app.off_today(p.id, d) then true
      when exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = d and s.kind = 'work') then false
      when exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = d) then true
      when not p.off_rota and exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
             and s.work_date between date_trunc('week', d)::date and date_trunc('week', d)::date + 6) then true
      else not (extract(isodow from d)::int = any (p.work_days))
    end from public.people p where p.id = pid), true)
$$;

-- manager on duty (on the rota that day), else the GM, else any manager, else group HR
create function app.task_boss(rid uuid, d date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  with m as (
    select p.id, ra.role::text as role,
           (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work') as starts
      from public.role_assignments ra join public.people p on p.id = ra.person_id
     where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra) and not p.is_system
       and (p.end_date is null or p.end_date >= d) and not (p.id = any (coalesce(not_ids, '{}'))))
  select coalesce(
    (select id from m where starts is not null and not app.away(id, d) order by role = 'gm', starts, id limit 1),
    (select id from m where role = 'gm' and not app.away(id, d) order by id limit 1),
    (select id from m where not app.away(id, d) order by id limit 1),
    (select id from m order by role <> 'gm', id limit 1))
$$;

create function app.task_gm(rid uuid, d date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(
    (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra) and not p.is_system
        and not (p.id = any (coalesce(not_ids, '{}'))) and not app.away(p.id, d) order by p.id limit 1),
    app.task_boss(rid, d, not_ids))
$$;

create function app.task_hr(d date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
   where ra.restaurant_id is null and ra.role::text = 'group_hr' and app.role_live(ra) and not p.is_system
     and (p.end_date is null or p.end_date >= d) and not (p.id = any (coalesce(not_ids, '{}')))
   order by app.away(p.id, d), p.id limit 1
$$;

create function app.dept_lead(rid uuid, dept text, d date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.people p join public.departments dp on dp.id = p.lead_department and dp.restaurant_id = rid
   where p.restaurant_id = rid and not (p.id = any (coalesce(not_ids, '{}'))) and not app.away(p.id, d)
     and dp.name ~* case dept when 'kitchen' then '(kitchen|kuhinj|pastry|poslastič)' when 'bar' then '(bar|šank)' else '(floor|sala|service|servis)' end
   order by p.id limit 1
$$;

-- the default owner of a task of this kind (the first part of its key)
create function app.task_owner(kind text, restaurant_id uuid, dept text, day date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when kind in ('alert', 'probation') then coalesce(app.task_hr(day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind in ('hours', 'slip', 'fix', 'rota', 'request', 'form', 'audit', 'auditfix', 'auditfixes', 'auditdue', 'leavework')
      then app.task_gm(restaurant_id, day, not_ids)
    when dept in ('kitchen', 'bar') then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_boss(restaurant_id, day, not_ids))
    else app.task_boss(restaurant_id, day, not_ids)
  end
$$;

create function app.try_date(t text) returns date language plpgsql immutable as $$
begin return t::date; exception when others then return null; end $$;

-- what a key means: where, whose by default, whether the record still waits, and a plain name for people who cannot
-- read the record itself (no free text anyone typed, except a repair's title, which staff see anyway).
create function app.key_info(k text)
returns table(src text, rid uuid, dept text, not_ids uuid[], who uuid, is_open boolean, title text, title_sr text, url text, staff_ok boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  a text[] := string_to_array(k, ':');
  t date := app.task_today();
  id1 uuid := app.try_uuid(a[2]);
  d date; i record; n text;
begin
  src := a[1]; not_ids := '{}'; staff_ok := false;
  if id1 is null then return; end if;
  if src in ('close', 'hours', 'slip', 'rota') then
    rid := id1; d := app.try_date(a[3]);
    if d is null then return; end if;
  end if;
  if src = 'close' then
    is_open := not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d);
    title := 'Close the day ' || to_char(d, 'DD.MM.'); title_sr := 'Zatvori dan ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d;
  elsif src = 'hours' then
    is_open := exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t);
    select coalesce(array_agg(distinct x), '{}') into not_ids from public.hours h, unnest(array[h.edited_by] || h.editors) x
      where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and x is not null;
    title := 'Confirm hours, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Potvrdi sate, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/weekhours?r=' || rid || '&w=' || d;
  elsif src = 'slip' then
    select c.slip_checked_at is null, array_remove(array[c.closed_by, c.witness_id], null) into is_open, not_ids
      from public.daily_closes c where c.restaurant_id = rid and c.business_date = d;
    is_open := coalesce(is_open, false); not_ids := coalesce(not_ids, '{}');
    title := 'Check the card slip ' || to_char(d, 'DD.MM.'); title_sr := 'Proveri slip sa terminala ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d || '&at=takings';
  elsif src = 'rota' then
    is_open := not exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d and w.status <> 'draft');
    title := 'Publish the rota, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Objavi raspored, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/rota?r=' || rid || '&w=' || d;
  elsif src = 'cover' then
    rid := id1; staff_ok := false;
    is_open := exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.work_date >= t);
    title := 'Shifts to cover'; title_sr := 'Smene koje treba pokriti'; url := '#/rota?r=' || rid || '&cover=1';
  elsif src = 'check' then
    rid := id1; d := app.try_date(a[4]); staff_ok := true;
    if a[3] not in ('opening', 'closing', 'kitchen_opening', 'kitchen_closing') or d is null then rid := null; return; end if;
    dept := case when a[3] like 'kitchen%' then 'kitchen' else 'floor' end;
    is_open := d = t and not exists (select 1 from public.form_entries e join public.form_templates f on f.id = e.template_id
      where e.restaurant_id = rid and f.kind = 'checklist' and app.check_which(f.key) = a[3] and e.stage = d::text and e.status = 'done');
    title := case a[3] when 'opening' then 'Opening checklist' when 'closing' then 'Closing checklist' when 'kitchen_opening' then 'Kitchen opening checklist' else 'Kitchen closing checklist' end;
    title_sr := case a[3] when 'opening' then 'Lista za otvaranje' when 'closing' then 'Lista za zatvaranje' when 'kitchen_opening' then 'Kuhinja: lista za otvaranje' else 'Kuhinja: lista za zatvaranje' end;
    url := '#/checklists?r=' || rid || '&k=' || a[3];
  elsif src = 'issue' then
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    dept := case when i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true' then 'kitchen' else 'floor' end;
    title := case when i.kind = 'maintenance' then left('Repair: ' || i.tt, 160) else 'Incident' end;
    title_sr := case when i.kind = 'maintenance' then left('Kvar: ' || coalesce(i.ts, i.tt), 160) else 'Incident' end;
    url := '#/issues?r=' || rid;
  elsif src = 'fix' then
    select f.restaurant_id as r, f.status, f.person_id as p, f.work_date into i from public.hour_fix_requests f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; not_ids := array[i.p];
    select full_name into n from public.people where id = i.p;
    title := 'Hours to fix: ' || n; title_sr := 'Ispravka sati: ' || n; url := '#/end?r=' || rid || '&d=' || i.work_date || '&at=hours';
  elsif src = 'request' then
    select q.restaurant_id as r, q.status, q.person_id as p, q.swap_person_id as s into i from public.requests q where q.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'pending'; not_ids := array_remove(array[i.p, i.s], null);
    select full_name into n from public.people where id = i.p;
    title := 'Day-off or leave request: ' || n; title_sr := 'Zahtev za slobodan dan ili odsustvo: ' || n; url := '#/tasks?f=requests';
  elsif src in ('form', 'audit') then
    select e.restaurant_id as r, e.status, e.person_id as p, e.stage, e.started_by into i from public.form_entries e where e.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; url := '#/form?id=' || id1;
    if src = 'audit' then who := i.started_by; title := 'Finish the audit'; title_sr := 'Završi kontrolu';
    else
      if i.stage = 'probation' then src := 'probation'; end if;
      not_ids := array_remove(array[i.p], null);
      select full_name into n from public.people where id = i.p;
      title := 'Staff form: ' || coalesce(n, ''); title_sr := 'Formular za zaposlenog: ' || coalesce(n, '');
    end if;
  elsif src = 'auditfix' then
    select f.restaurant_id as r, f.status, f.assignee, f.fixed_by into i from public.audit_fixes f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status <> 'done'; url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
  elsif src in ('alert', 'leavework') then
    select p.restaurant_id, p.full_name into rid, n from public.people p where p.id = id1;
    if rid is null then return; end if;
    not_ids := array[id1]; url := '#/person?id=' || id1;
    title := case when src = 'alert' then 'Papers to check: ' else 'Worked during leave: ' end || n;
    title_sr := case when src = 'alert' then 'Proveri papire: ' else 'Rad tokom odsustva: ' end || n;
  elsif src = 'late' then
    rid := id1; d := app.try_date(a[3]); staff_ok := true;
    if d is null or app.try_uuid(a[4]) is null then rid := null; return; end if;
    not_ids := array[app.try_uuid(a[4])];
    is_open := d = t and not exists (select 1 from public.clock_entries c where c.person_id = app.try_uuid(a[4]) and c.restaurant_id = rid and c.work_date = d)
      and not exists (select 1 from public.hours h where h.person_id = app.try_uuid(a[4]) and h.restaurant_id = rid and h.work_date = d and h.no_show);
    select full_name into n from public.people where id = app.try_uuid(a[4]);
    title := 'Not clocked in: ' || coalesce(n, ''); title_sr := 'Nije prijavljen dolazak: ' || coalesce(n, ''); url := '#/';
  else
    return;
  end if;
  if rid is null or not exists (select 1 from public.restaurants r where r.id = rid) then rid := null; return; end if;
  return next;
end $$;

-- who holds a row today: its owner, or their lead while they are away
create function app.task_holder(t public.tasks) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select case when t.restaurant_id is null or not app.away(t.owner_id, app.task_today()) then t.owner_id
              else coalesce(app.task_boss(t.restaurant_id, app.task_today(), array[t.owner_id]), t.owner_id) end
$$;

-- who has the item with this key now (a row handed over or stuck wins over the default)
create function app.key_holder(k text) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(
    (select app.task_holder(t) from public.tasks t where t.source_key = k and t.status <> 'done'),
    (select coalesce(case when i.who is not null and not app.away(i.who, app.task_today()) then i.who end,
                     app.task_owner(i.src, i.rid, i.dept, app.task_today(), i.not_ids)) from app.key_info(k) i))
$$;

-- still waiting? (false once the record itself is fixed; unknown kinds stay)
create function app.task_live(t public.tasks) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select t.source_key is null or coalesce((select i.is_open from app.key_info(t.source_key) i), true)
$$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('task_today', 'task_level', 'off_today', 'away', 'task_boss', 'task_gm', 'task_hr', 'dept_lead', 'task_owner', 'try_date', 'key_info', 'task_holder', 'key_holder', 'task_live') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- row rules ----------------------------------------------------------------------------------------------------------------
create function app.sees_task(owner uuid, checker uuid, creator uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.me() in (owner, checker, creator), false)
      or (rid is not null and app.manages(rid))
      or (rid is null and (app.is_owner() or app.is_group_hr()))
$$;
revoke all on function app.sees_task(uuid, uuid, uuid, uuid) from public, anon;
grant execute on function app.sees_task(uuid, uuid, uuid, uuid) to authenticated;

alter table public.tasks enable row level security;
alter table public.task_events enable row level security;
alter table public.task_templates enable row level security;
revoke all on public.tasks, public.task_events, public.task_templates from public, anon, authenticated;
grant select on public.tasks, public.task_events, public.task_templates to authenticated;
create policy tasks_sel on public.tasks for select to authenticated using (app.sees_task(owner_id, check_by, created_by, restaurant_id));
create policy task_events_sel on public.task_events for select to authenticated
  using (exists (select 1 from public.tasks t where t.id = task_id));
create policy task_templates_sel on public.task_templates for select to authenticated using (app.manages(restaurant_id));

-- T3. helpers ----------------------------------------------------------------------------------------------------------------
create function app.task_log(tid uuid, what text, to_ uuid default null, note text default null) returns void
language sql security definer set search_path = public, pg_temp as
$$ insert into public.task_events (task_id, by_id, what, to_person, note) values (tid, app.me(), what, to_, left(nullif(btrim(note), ''), 500)) $$;

-- lock screens: a typed title only for tasks people typed for each other, never a record's name
create function app.task_tell(pid uuid, t public.tasks, en text, sr text) returns void
language sql security definer set search_path = public, pg_temp as $$
  select app.notify(pid, 'task', t.id::text, en, case when t.kind = 'derived' then 'Open Tasks to see it.' else t.title end,
                    sr, case when t.kind = 'derived' then 'Otvori Zadatke da vidiš.' else coalesce(nullif(t.title_sr, ''), t.title) end, '#/tasks')
$$;

-- a task by id or key, as it stands for the person signed in; a key without a row gets one (lazy)
create function app.task_take(p_task text) returns public.tasks
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; i record; me_ uuid := app.me(); h uuid;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if app.try_uuid(p_task) is not null then
    select * into t from public.tasks where id = app.try_uuid(p_task) for update;
  else
    select * into t from public.tasks where source_key = p_task for update;
    if t.id is null or (t.status = 'done' and t.kind = 'derived') then
      select * into i from app.key_info(p_task);
      if i.rid is null or i.is_open is false then raise exception 'This task is already finished' using errcode = '22023'; end if;
      h := app.key_holder(p_task);
      if h is distinct from me_ then raise exception 'This task belongs to someone else' using errcode = '42501'; end if;
      if t.id is null then
        insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, dept, owner_id, due_on)
        values (i.rid, 'derived', p_task, i.title, i.title_sr, i.url, i.dept, me_, app.task_today()) returning * into t;
      else
        update public.tasks set status = 'open', owner_id = me_, check_by = null, stuck_reason = null, done_at = null, done_by = null,
          due_on = app.task_today() where id = t.id returning * into t;
      end if;
    end if;
  end if;
  if t.id is null then raise exception 'Task not found' using errcode = '22023'; end if;
  return t;
end $$;

-- may the person signed in give this (restaurant, staff_ok) to that person, and is it upwards
create function app.task_may_give(rid uuid, to_ uuid, staff_ok boolean, out ok boolean, out up boolean)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  me_ uuid := app.me(); d date := app.task_today();
  mine int := app.task_level(me_, rid); theirs int := app.task_level(to_, rid);
  me_row public.people; to_row public.people; boss uuid;
begin
  ok := false; up := false;
  if to_ is null or to_ = me_ or theirs is null or app.off_today(to_, d) then return; end if;
  if mine = 5 or app.is_group_hr() then ok := theirs = 3; return; end if;
  if mine is null or (not staff_ok and theirs not in (2, 3)) then return; end if;
  select * into me_row from public.people where id = me_;
  select * into to_row from public.people where id = to_;
  if mine >= 2 then ok := theirs <= mine; return; end if;
  boss := app.task_boss(rid, d, array[me_]);
  up := to_ = boss or theirs in (2, 3) or (to_row.lead_department is not null and to_row.lead_department = me_row.department_id);
  if mine = 1 then
    ok := up or theirs = 1 or (theirs = 0 and to_row.department_id = me_row.lead_department);
    up := up and theirs <> 1;
    return;
  end if;
  -- staff: only their department lead or the manager on duty
  ok := to_ = boss or (to_row.lead_department is not null and to_row.lead_department = me_row.department_id);
  up := true;
end $$;

-- who a person can give a task to (hand over: p_task; new task: p_rid)
create function public.task_people(p_task text default null, p_rid uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare rid uuid := p_rid; so boolean := true; t public.tasks; i record; d date := app.task_today(); me_ uuid := app.me(); creating boolean := p_task is null;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if not creating then
    select * into t from public.tasks x where x.id = app.try_uuid(p_task) or x.source_key = p_task;
    if t.id is not null then rid := t.restaurant_id; end if;
    if coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end) is not null then
      select * into i from app.key_info(coalesce(t.source_key, p_task));
      rid := coalesce(rid, i.rid); so := i.staff_ok;
    end if;
  end if;
  if rid is null or app.task_level(me_, rid) is null then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'photo', p.photo_path,
            'role', case app.task_level(p.id, rid) when 3 then 'GM' when 2 then 'Manager' when 1 then 'Department lead' else coalesce(p.job_title, 'Staff') end,
            'on_shift', exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date = d and s.kind = 'work'),
            'up', case when creating then false else g.up end)
          order by app.task_level(p.id, rid) desc, p.full_name), '[]'::jsonb)
    from public.people p
    cross join lateral app.task_may_give(rid, p.id, coalesce(so, true)) g
    where (p.restaurant_id = rid or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = rid and app.role_live(ra)))
      and not p.is_system and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d)
      and case when creating then app.may_task(rid, p.id) else g.ok end);
end $$;

-- who may create a task for whom: GM and managers for their level and below, a department lead for their own people
create function app.may_task(rid uuid, to_ uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.task_level(to_, rid) is not null and case
    when app.task_level(app.me(), rid) in (2, 3) then app.task_level(to_, rid) <= app.task_level(app.me(), rid)
    when app.task_level(app.me(), rid) = 1 then to_ = app.me() or exists (select 1 from public.people a, public.people b
      where a.id = app.me() and b.id = to_ and b.restaurant_id = rid and b.department_id = a.lead_department and app.task_level(to_, rid) = 0)
    else false end, false)
$$;

create function public.create_task(t jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  me_ uuid := app.me(); rid uuid := app.try_uuid(t ->> 'restaurant_id'); to_ uuid := app.try_uuid(t ->> 'owner_id');
  ti text := btrim(coalesce(t ->> 'title', '')); nw boolean := coalesce((t ->> 'due_now')::boolean, false); d date := app.try_date(t ->> 'due_on');
  r public.tasks;
begin
  if rid is null or to_ is null or not app.may_task(rid, to_) then raise exception 'You cannot give this person a task' using errcode = '42501'; end if;
  if length(ti) < 2 then raise exception 'Write what needs doing' using errcode = '22023'; end if;
  if not nw and (d is null or d < app.task_today()) then raise exception 'Choose Now or a date from today' using errcode = '22023'; end if;
  insert into public.tasks (restaurant_id, kind, title, title_sr, note, owner_id, created_by, due_now, due_on, due_time, check_by, needs_photo)
  values (rid, 'manual', left(ti, 160), nullif(left(btrim(t ->> 'title_sr'), 160), ''), nullif(left(btrim(t ->> 'note'), 1000), ''), to_, me_, nw,
          case when nw then app.task_today() else d end, case when nw then null else nullif(t ->> 'due_time', '')::time end,
          case when coalesce((t ->> 'check')::boolean, false) and to_ <> me_ then me_ end, coalesce((t ->> 'needs_photo')::boolean, false))
  returning * into r;
  perform app.task_log(r.id, 'created', to_);
  perform app.task_tell(to_, r, 'New task for you', 'Novi zadatak za tebe');
  return r.id;
end $$;

create function public.hand_over_task(p_task text, p_to uuid, p_note text default null, p_check boolean default false, p_reason text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; me_ uuid := app.me(); g record; so boolean := true; why text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  t := app.task_take(p_task);
  if app.task_holder(t) is distinct from me_ then raise exception 'This task belongs to someone else' using errcode = '42501'; end if;
  if t.status in ('done', 'waiting_check') then raise exception 'This task is already finished' using errcode = '22023'; end if;
  if t.restaurant_id is null then raise exception 'This task cannot be handed over' using errcode = '22023'; end if;
  if t.source_key is not null then select i.staff_ok into so from app.key_info(t.source_key) i; end if;
  select * into g from app.task_may_give(t.restaurant_id, p_to, coalesce(so, false));
  if not g.ok then raise exception 'You cannot hand this to that person' using errcode = '42501'; end if;
  if g.up and why is null then raise exception 'Say why you are passing this up' using errcode = '22023'; end if;
  update public.tasks set owner_id = p_to, status = 'open', stuck_reason = null,
    check_by = case when p_check and kind <> 'derived' then me_ when check_by = p_to then null else check_by end
   where id = t.id returning * into t;
  perform app.task_log(t.id, 'handed', p_to, concat_ws(' · ', why, nullif(btrim(coalesce(p_note, '')), '')));
  perform app.task_tell(p_to, t, 'A task was handed to you', 'Predat ti je zadatak');
  return t.id;
end $$;

create function public.set_task_status(p_task text, p_status text, p_reason text default null, p_photo text default null) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; me_ uuid := app.me(); h uuid; why text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if p_status not in ('done', 'stuck', 'open') then raise exception 'Unknown status' using errcode = '22023'; end if;
  t := app.task_take(p_task);
  h := app.task_holder(t);
  -- the person who gave a task may also finish it (to take it back)
  if h is distinct from me_ and not (p_status = 'done' and t.created_by is not distinct from me_) then raise exception 'This task belongs to someone else' using errcode = '42501'; end if;
  if t.status = 'done' or (t.status = 'waiting_check' and p_status <> 'done') then raise exception 'This task is already finished' using errcode = '22023'; end if;
  if p_status = 'done' then
    if t.kind = 'derived' then raise exception 'This closes by itself once the record is fixed' using errcode = '22023'; end if;
    if t.status = 'waiting_check' then return t.status; end if;
    if p_photo is not null and (t.restaurant_id is null or p_photo not like t.restaurant_id::text || '/' || me_::text || '/%' or not app.storage_has('task-photos', p_photo)) then
      raise exception 'The photo did not arrive. Try again' using errcode = '22023';
    end if;
    if t.needs_photo and p_photo is null and h = me_ then raise exception 'Add a photo first' using errcode = '22023'; end if;
    update public.tasks set status = case when check_by is not null and check_by <> me_ then 'waiting_check' else 'done' end,
      stuck_reason = null, photo_path = coalesce(p_photo, photo_path), done_at = now(), done_by = me_ where id = t.id returning * into t;
    perform app.task_log(t.id, 'done');
    if t.status = 'waiting_check' then perform app.task_tell(t.check_by, t, 'A task waits for your check', 'Zadatak čeka tvoju proveru'); end if;
  elsif p_status = 'stuck' then
    if why is null then raise exception 'Say what is in the way' using errcode = '22023'; end if;
    update public.tasks set status = 'stuck', stuck_reason = left(why, 300) where id = t.id returning * into t;
    perform app.task_log(t.id, 'stuck', null, why);
  else
    if t.status <> 'stuck' then return t.status; end if;
    update public.tasks set status = 'open', stuck_reason = null where id = t.id returning * into t;
    perform app.task_log(t.id, 'unstuck');
  end if;
  return t.status;
end $$;

create function public.check_task(p_id uuid, p_ok boolean, p_note text default null) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; why text := nullif(btrim(coalesce(p_note, '')), '');
begin
  select * into t from public.tasks where id = p_id for update;
  if t.id is null or app.me() is null or t.check_by is distinct from app.me() or t.status <> 'waiting_check' then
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
end $$;

-- the lists ------------------------------------------------------------------------------------------------------------------
create function app.task_json(t public.tasks) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with h as (select app.task_holder(t) as id)
  select jsonb_build_object('id', t.id, 'key', t.source_key, 'kind', t.kind, 'restaurant_id', t.restaurant_id,
    'restaurant', (select name from public.restaurants where id = t.restaurant_id),
    'title', t.title, 'title_sr', t.title_sr, 'note', t.note, 'url', t.url,
    'owner_id', t.owner_id, 'holder_id', h.id, 'holder', (select full_name from public.people where id = h.id),
    'owner', (select full_name from public.people where id = t.owner_id), 'away', h.id is distinct from t.owner_id,
    'mine', coalesce(h.id = app.me(), false), 'to_check', coalesce(t.check_by = app.me() and t.status = 'waiting_check', false),
    'checker', (select full_name from public.people where id = t.check_by), 'created_by', t.created_by,
    'due_now', t.due_now, 'due_on', t.due_on, 'due_time', to_char(t.due_time, 'HH24:MI'),
    'needs_photo', t.needs_photo, 'photo', t.photo_path, 'status', t.status, 'stuck_reason', t.stuck_reason,
    'done_on', (t.done_at at time zone 'Europe/Belgrade')::date,
    'events', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'what', e.what, 'note', e.note,
                 'by', (select full_name from public.people where id = e.by_id), 'to', (select full_name from public.people where id = e.to_person)) order by e.at, e.id), '[]'::jsonb)
                 from public.task_events e where e.task_id = t.id))
  from h
$$;

create function public.my_tasks() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.task_json(t) order by t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and (
       (t.status in ('open', 'stuck') and app.task_holder(t) = app.me() and app.task_live(t))
    or (t.status = 'waiting_check' and (t.check_by = app.me() or t.owner_id = app.me()))
    or (t.status = 'done' and t.done_by = app.me() and (t.done_at at time zone 'Europe/Belgrade')::date = (now() at time zone 'Europe/Belgrade')::date))
$$;

-- a manager's or GM's view of their restaurant (rid null: all of theirs)
create function public.team_tasks(rid uuid default null) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status <> 'stuck', t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and t.restaurant_id is not null and (team_tasks.rid is null or t.restaurant_id = team_tasks.rid)
     and app.task_level(app.me(), t.restaurant_id) in (2, 3) and app.manages(t.restaurant_id)
     and (t.status <> 'done' and app.task_live(t) or (t.done_at at time zone 'Europe/Belgrade')::date = (now() at time zone 'Europe/Belgrade')::date)
$$;

-- for the items a page worked out itself: who has each one
create function public.my_task_owners(keys text[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(k, jsonb_build_object('owner', h.id, 'name', (select full_name from public.people where id = h.id),
           'mine', coalesce(h.id = app.me(), false), 'task', case when t.id is not null and t.status <> 'done'
             and (h.id = app.me() or app.sees_task(t.owner_id, t.check_by, t.created_by, t.restaurant_id)) then app.task_json(t) end,
           'staff_ok', i.staff_ok)), '{}'::jsonb)
    from unnest(keys[1:600]) k
    cross join lateral app.key_info(k) i
    cross join lateral (select app.key_holder(k) as id) h
    left join public.tasks t on t.source_key = k
   where app.me() is not null and (app.task_level(app.me(), i.rid) is not null or app.is_group_hr())
$$;

-- recurring tasks --------------------------------------------------------------------------------------------------------------
create function public.save_task_template(t jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  tid uuid := app.try_uuid(t ->> 'id'); rid uuid := app.try_uuid(t ->> 'restaurant_id'); ru text := t ->> 'rule'; sc text := t ->> 'sched';
  pid uuid := app.try_uuid(t ->> 'person_id'); days smallint[]; md int := nullif(t ->> 'month_day', '')::int; ti text := btrim(coalesce(t ->> 'title', ''));
begin
  if tid is not null then select restaurant_id into rid from public.task_templates where id = tid; end if;
  if rid is null or coalesce(app.task_level(app.me(), rid), 0) not in (2, 3) then raise exception 'Only a manager or the GM sets recurring tasks' using errcode = '42501'; end if;
  if length(ti) < 2 then raise exception 'Write what needs doing' using errcode = '22023'; end if;
  if ru is null or ru not in ('person', 'mod', 'head_chef', 'bar_lead') then raise exception 'Choose who does it' using errcode = '22023'; end if;
  if ru = 'person' and (pid is null or not app.may_task(rid, pid)) then raise exception 'You cannot give this person a task' using errcode = '42501'; end if;
  select array_agg(distinct x::smallint order by x::smallint) into days from jsonb_array_elements_text(case when jsonb_typeof(t -> 'weekdays') = 'array' then t -> 'weekdays' else '[]' end) x;
  if sc is null or sc not in ('daily', 'weekly', 'monthly') or (sc = 'weekly' and days is null) or (sc = 'monthly' and md is null) then
    raise exception 'Choose when it repeats' using errcode = '22023';
  end if;
  if tid is null then
    insert into public.task_templates (restaurant_id, title, rule, sched, created_by) values (rid, left(ti, 120), ru, sc, app.me()) returning id into tid;
  end if;
  update public.task_templates set title = left(ti, 120), title_sr = nullif(left(btrim(t ->> 'title_sr'), 120), ''), note = nullif(left(btrim(t ->> 'note'), 500), ''),
    dept = nullif(t ->> 'dept', ''), rule = ru, person_id = case when ru = 'person' then pid end, sched = sc,
    weekdays = case when sc = 'weekly' then days end, month_day = case when sc = 'monthly' then md end,
    due_time = nullif(t ->> 'due_time', '')::time, check_done = coalesce((t ->> 'check_done')::boolean, false),
    needs_photo = coalesce((t ->> 'needs_photo')::boolean, false), active = true
   where id = tid;
  return tid;
end $$;

create function public.end_task_template(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.task_templates set active = false where id = p_id and coalesce(app.task_level(app.me(), restaurant_id), 0) in (2, 3);
  if not found then raise exception 'Only a manager or the GM sets recurring tasks' using errcode = '42501'; end if;
end $$;

-- the cron runs at 03:00 and 04:00 UTC; it makes the day's tasks only at 05:00 Belgrade (or when forced)
create function app.make_recurring_tasks(force boolean default false, d date default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  day date := coalesce(d, (now() at time zone 'Europe/Belgrade')::date); x public.task_templates; who uuid; chk uuid; tid uuid; made int := 0;
begin
  if not force and extract(hour from now() at time zone 'Europe/Belgrade') <> 5 then return 0; end if;
  for x in select tt.* from public.task_templates tt join public.restaurants r on r.id = tt.restaurant_id
      where tt.active and r.active and (r.closed_on is null or r.closed_on > day) and (r.opening_date is null or r.opening_date <= day)
        and not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = day and c.closed_all_day)
        and case tt.sched when 'daily' then true when 'weekly' then extract(isodow from day)::int = any (tt.weekdays)
            else extract(day from day)::int = least(tt.month_day, extract(day from (date_trunc('month', day) + interval '1 month - 1 day'))::int) end loop
    who := case when x.rule = 'person' and app.task_level(x.person_id, x.restaurant_id) is not null then x.person_id
                when x.rule = 'head_chef' then coalesce(app.dept_lead(x.restaurant_id, 'kitchen', day), app.task_boss(x.restaurant_id, day))
                when x.rule = 'bar_lead' then coalesce(app.dept_lead(x.restaurant_id, 'bar', day), app.task_boss(x.restaurant_id, day))
                else app.task_boss(x.restaurant_id, day) end;
    continue when who is null;
    chk := case when x.check_done then case when app.task_level(x.created_by, x.restaurant_id) >= 1 then x.created_by else app.task_gm(x.restaurant_id, day) end end;
    if chk = who then chk := nullif(app.task_gm(x.restaurant_id, day, array[who]), who); end if;
    tid := null;
    insert into public.tasks (restaurant_id, kind, title, title_sr, note, dept, owner_id, created_by, due_on, due_time, check_by, needs_photo, template_id)
    values (x.restaurant_id, 'recurring', x.title, x.title_sr, x.note, x.dept, who, x.created_by, day, x.due_time, chk, x.needs_photo, x.id)
    on conflict (template_id, due_on) where template_id is not null do nothing returning id into tid;
    if tid is not null then perform app.task_log(tid, 'created', who); made := made + 1; end if;
  end loop;
  return made;
end $$;
revoke all on function app.make_recurring_tasks(boolean, date) from public, anon, authenticated;

-- overdue: the holder is told once, the person above once (a day later; two hours for Now). Also tidies up.
create function app.task_overdue_push(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told timestamptz; sent int := 0;
begin
  -- records fixed since: the derived row is finished
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'derived' and t.status <> 'done' and not app.task_live(t);
  -- a day later closed all day: its recurring tasks fall away
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'recurring' and t.status in ('open', 'stuck')
    and exists (select 1 from public.daily_closes c where c.restaurant_id = t.restaurant_id and c.business_date = t.due_on and c.closed_all_day);
  -- away: note it once per task and day
  insert into public.task_events (task_id, what, to_person, note)
  select t.id, 'away_moved', app.task_holder(t), 'away' from public.tasks t
   where t.status in ('open', 'stuck') and app.task_holder(t) <> t.owner_id
     and not exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'away_moved' and e.to_person = app.task_holder(t)
                       and e.at > p_now - interval '20 hours');
  if extract(hour from local_) not between 8 and 21 then return 0; end if;
  for x in select * from public.tasks t where t.status in ('open', 'stuck') and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + coalesce(t.due_time, time '23:59') < local_ end loop
    h := app.task_holder(x);
    select min(e.at) into told from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h;   -- once per holder
    if told is null then
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
      perform app.task_tell(h, x, 'A task is overdue', 'Zadatak kasni');
      sent := sent + 1;
    elsif told <= p_now - (case when x.due_now then interval '2 hours' else interval '20 hours' end)
          and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'escalated') then
      lv := app.task_level(h, x.restaurant_id);
      up := case when x.restaurant_id is null or lv = 5 then null
                 when lv = 3 then null
                 when lv = 2 then nullif(app.task_gm(x.restaurant_id, local_::date, array[h]), h)
                 else app.task_boss(x.restaurant_id, local_::date, array[h]) end;
      -- owners hear only of money and legal matters
      if up is null and lv = 3 and (x.source_key like 'close:%' or x.source_key like 'slip:%') then
        insert into public.task_events (task_id, at, what) values (x.id, p_now, 'escalated');
        for up in select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'owner' and ra.restaurant_id is null and app.role_live(ra) loop
          perform app.task_tell(up, x, 'A task is still overdue', 'Zadatak i dalje kasni');
        end loop;
      else
        insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'escalated', up);
        if up is not null then perform app.task_tell(up, x, 'A task is still overdue', 'Zadatak i dalje kasni'); end if;
      end if;
      sent := sent + 1;
    end if;
  end loop;
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  return sent;
end $$;
revoke all on function app.task_overdue_push(timestamptz) from public, anon, authenticated;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('task_log', 'task_tell', 'task_take', 'task_may_give', 'may_task', 'task_json') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace
      and p.proname in ('task_people', 'create_task', 'hand_over_task', 'set_task_status', 'check_task', 'my_tasks', 'team_tasks', 'my_task_owners', 'save_task_template', 'end_task_template') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- task photos: own folder <restaurant>/<person>/, seen by the sender, that restaurant's managers and whoever checks it
create function app.sees_task_photo(n text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.tasks t where t.photo_path = n and app.me() in (t.owner_id, t.check_by, t.created_by))
$$;
revoke all on function app.sees_task_photo(text) from public, anon;
grant execute on function app.sees_task_photo(text) to authenticated;
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('task-photos', 'task-photos', false, 3145728, array['image/jpeg', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists task_photos_read on storage.objects';
    execute 'drop policy if exists task_photos_add on storage.objects';
    execute $p$create policy task_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'task-photos' and (app.try_uuid((storage.foldername(name))[2]) = app.me()
             or app.manages(app.try_uuid((storage.foldername(name))[1])) or app.sees_task_photo(name)))$p$;
    execute $p$create policy task_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'task-photos' and app.try_uuid((storage.foldername(name))[2]) = app.me()
                  and app.is_member(app.try_uuid((storage.foldername(name))[1])))$p$;
  end if;
end $$;

-- T5. the digest counts what is the person's own -----------------------------------------------------------------------------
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
     where h.restaurant_id = any(rids) and h.confirmed_by is null and h.person_id <> person and app.may_confirm_edits(h.editors) and h.work_date between bd - 14 and bd - 3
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
  select count(*) into x from public.tasks t2 where t2.status = 'waiting_check' and t2.check_by = person;
  d := d + x;

  perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(old_claims, ''), true);
  return query select a, d, w;
end $function$;
revoke all on function app.inbox_counts(uuid) from public, anon, authenticated;

select pg_temp.patch('app.inbox_digest_push(boolean)'::regprocedure, $a$'Your inbox',$a$, $b$'Your tasks',$b$);
select pg_temp.patch('app.inbox_digest_push(boolean)'::regprocedure, $a$'Tvoj inbox',$a$, $b$'Tvoji zadaci',$b$);
select pg_temp.patch('app.inbox_digest_push(boolean)'::regprocedure, $a$'#/inbox'$a$, $b$'#/tasks'$b$);

do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname in ('belgrade-tasks-make', 'belgrade-tasks-overdue');
    perform cron.schedule('belgrade-tasks-make', '0 3,4 * * *', 'select app.make_recurring_tasks()');
    perform cron.schedule('belgrade-tasks-overdue', '35 * * * *', 'select app.task_overdue_push()');
  end if;
end $cron$;

commit;
