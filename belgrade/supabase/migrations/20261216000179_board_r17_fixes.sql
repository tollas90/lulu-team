-- Fresh board round 17 fixes.
-- M  The only secret a manager cannot know is group HR's code. A person who signs in with a PIN cannot confirm a close,
--    receipt a leave decision or agree extra hours until they have entered that code since their PIN was last set by
--    someone else (first PIN or reset). Choosing a new PIN oneself does not count. The "PIN set by someone else" owner
--    notices are gone: the refusal replaces them. Group HR makes codes for a whole restaurant at once (14 days), and the
--    close screen can say who cannot confirm yet.
-- M  Labour figures at many restaurants: the home restaurant is looked up only for people who can belong to the ones asked.
-- M  Kitchen leads are told of a No on their lists, bar and floor leads of theirs; one alert per checklist per hour.
-- (Rota drafts, month-by-month loading and Serbian texts: web app.)
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000179'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000179 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('app.pin_locked(uuid)') is not null then
    raise exception 'Migration 20261216000179 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. group HR's code is the witness's own secret ----------------------------------------------------------------------------
-- people.docs_locked is set by every PIN someone else gives and cleared only by the person entering group HR's code.
-- Managers sign in with email and a second step, not a PIN (public.pin_login), so this is not about them.
create function app.pin_locked(pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people p where p.id = pid and p.docs_locked
                   and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff'))
$$;
revoke all on function app.pin_locked(uuid) from public, anon, authenticated;

create or replace function app.need_own_pin() returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.pin_locked(app.me()) then
    raise exception 'Ask group HR for your code, enter it under My account, then confirm' using errcode = '42501';
  end if;
end $$;

select pg_temp.patch('public.answer_close_signoff(uuid,boolean,text,text)'::regprocedure,
  $a$
  if yes then perform app.tell_pin_witness(sid); end if;$a$, '');
select pg_temp.patch('public.answer_extra_hours(uuid,boolean,text,numeric)'::regprocedure,
  $a$  if yes then perform app.need_own_pin(); end if;$a$,
  $b$  if yes is null then raise exception 'Answer yes or no' using errcode = '23514'; end if;
  if yes then perform app.need_own_pin(); end if;$b$);
drop trigger pin_witness on public.close_signoffs;
drop trigger pin_witness on public.staff_pins;
drop function app.pin_witness_named();
drop function app.pin_witness_reset();
drop function app.tell_pin_witness(uuid);
update public.notifications set read_at = now() where kind = 'pin_witness' and read_at is null;

-- who of these cannot confirm yet (the close screen marks them)
create function public.close_locked_people(rid uuid, pids uuid[]) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select x from unnest(pids) x where app.can(rid, 'end_of_day', 1) and app.pin_locked(x)
$$;
revoke all on function public.close_locked_people(uuid, uuid[]) from public, anon;
grant execute on function public.close_locked_people(uuid, uuid[]) to authenticated;

-- codes for everyone locked at a restaurant, to print and hand over in person after checking ID
create function public.hr_make_codes(rid uuid) returns table (person_id uuid, full_name text, code text)
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
#variable_conflict use_column
declare p record; c text;
begin
  if not app.docs_hr() then raise exception 'Only group HR unlocks documents' using errcode = '42501'; end if;
  for p in select x.id, x.full_name from public.people x
            where x.restaurant_id = rid and x.docs_locked and not x.is_system and x.id is distinct from app.me()
              and (x.end_date is null or x.end_date >= (now() at time zone 'Europe/Belgrade')::date)
            order by x.full_name, x.id
  loop
    c := lpad((floor(random() * 1000000))::int::text, 6, '0');
    insert into app.doc_codes (person_id, code_hash, valid_until, tries, made_by)
    values (p.id, crypt(c, gen_salt('bf', 8)), now() + interval '14 days', 0, app.me())
    on conflict (person_id) do update set code_hash = excluded.code_hash, valid_until = excluded.valid_until, tries = 0,
                                          made_by = excluded.made_by, made_at = now();
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (app.me(), 'people', p.id::text, 'DOCUMENTS UNLOCK CODE MADE', null);
    person_id := p.id; full_name := p.full_name; code := c;
    return next;
  end loop;
end $$;
revoke all on function public.hr_make_codes(uuid) from public, anon;
grant execute on function public.hr_make_codes(uuid) to authenticated;

-- 2. labour figures: ask for a home restaurant only for people who can have one of these -----------------------------------
-- everyone app.home_on can put at one of these restaurants in the period (a superset: it is only a first filter)
create function app.homed_in(rids uuid[], d_from date, d_to date) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select h.person_id from public.person_homes h
   where h.restaurant_id = any (rids) and h.valid_from <= d_to and (h.valid_to is null or h.valid_to >= d_from)
  union
  select p.id from public.people p where p.restaurant_id = any (rids)
$$;
revoke all on function app.homed_in(uuid[], date, date) from public, anon, authenticated;

select pg_temp.patch('app.hour_rows(uuid[],date,date)'::regprocedure,
  $a$select h3.person_id from public.hours h3
                           where app.home_on(h3.person_id, h3.work_date) = any (rids)$a$,
  $b$select h3.person_id from app.homed_in(rids, d_from - 6, d_to) hm(pid) join public.hours h3 on h3.person_id = hm.pid
                           where app.home_on(h3.person_id, h3.work_date) = any (rids)$b$);
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure,
  $a$join public.people p on app.home_on(p.id, ph.day) = rr.id$a$,
  $b$join public.people p on p.id in (select app.homed_in(rids, d_from, d_to)) and app.home_on(p.id, ph.day) = rr.id$b$);
-- the planner expects one absence and works the 12-month averages out again for every one of them: once is enough
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure, $a$
  av as (
    select$a$, $b$
  av as materialized (
    select$b$);
select pg_temp.patch('public.labour_by_department(date,date)'::regprocedure,
  $a$join public.people p on app.home_on(p.id, dd.day) = any (ids)$a$,
  $b$join public.people p on p.id in (select app.homed_in(ids, d_from, d_to)) and app.home_on(p.id, dd.day) = any (ids)$b$);

-- 3. department leads and the checklists ------------------------------------------------------------------------------------
create function app.lead_foh(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select l.rid = lead_foh.rid and d.name ~* '(^|\s)(bar|šank|floor|sala|service|servis)'
                     from app.lead_dept() l join public.departments d on d.id = l.dep), false)
$$;
revoke all on function app.lead_foh(uuid) from public, anon, authenticated;

-- a lead reads the open checklist reports of their own side (no injuries, no other reports)
create or replace function app.sees_kitchen_reading(rid uuid, st text, hurt boolean, ci jsonb) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(st = 'open' and not hurt and ci is not null
                  and case when ci ->> 'kitchen' = 'true' then app.lead_kitchen(rid) else app.lead_foh(rid) end, false)
$$;

-- the alert remembers its checklist
select pg_temp.patch('app.checklist_alert(uuid,jsonb,text,text,boolean)'::regprocedure,
  $a$  t_en := left($a$,
  $b$  f := f || jsonb_build_object('list', e.template_id);
  t_en := left($b$);

create or replace function app.checklist_tell(iid uuid, rid uuid, f jsonb, val text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; u text := coalesce(f ->> 'unit', ''); num boolean := f ->> 'type' = 'number';
  kit boolean := coalesce(f ->> 'kitchen' = 'true', false); x record; prev uuid; line_en text; line_sr text;
begin
  select name into rn from public.restaurants where id = rid;
  update public.ops_issues set alerted_at = now() where id = iid;
  line_en := case when num then format('%s %s %s', f ->> 'label', val, u) else format('No: "%s"', f ->> 'label') end;
  line_sr := case when num then format('%s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                  else format('Ne: „%s“', coalesce(f ->> 'label_sr', f ->> 'label')) end;
  for x in
    select ra.person_id as pid from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
    union select p.id from public.people p
     where p.restaurant_id = rid and p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    union select p.id from public.people p join public.departments d on d.id = p.lead_department
     where p.restaurant_id = rid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and case when kit then d.name ~* 'kitchen|kuhinj' and d.name !~* 'pastry|poslast'
                else d.name ~* '(^|\s)(bar|šank|floor|sala|service|servis)' end
  loop
    -- one alert per checklist per hour: a later item is added to the message already sent
    select n.id into prev from public.notifications n join public.ops_issues i on i.id::text = n.ref
     where n.person_id = x.pid and n.kind = 'checklist_out' and n.created_at > now() - interval '1 hour'
       and i.id <> iid and i.restaurant_id = rid and i.check_item ->> 'list' = f ->> 'list'
     order by n.created_at desc limit 1;
    if prev is not null then
      update public.notifications set body_en = left(body_en || ' Also: ' || line_en, 600),
             body_sr = left(body_sr || ' Takođe: ' || line_sr, 600), read_at = null where id = prev;
    else
      perform app.notify(x.pid, 'checklist_out', iid::text, case when num then 'Reading out of range' else 'Checklist problem' end,
          case when num then format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u) else format('%s: answered No to "%s". Act now.', rn, f ->> 'label') end,
          case when num then 'Vrednost van granica' else 'Problem na listi' end,
          case when num then format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u)
               else format('%s: odgovor Ne na „%s“. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label')) end, '#/issues?r=' || rid);
    end if;
  end loop;
end $$;

commit;
