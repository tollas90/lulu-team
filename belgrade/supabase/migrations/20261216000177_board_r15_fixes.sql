-- Fresh board round 15 fixes.
-- M  Health check: a job that runs only in some months (holiday reminder, December) is judged only in those months.
-- M  The scheduler's run history is cleared daily: rows older than 14 days, the last run of each job is kept.
-- M  After "New start" the earlier record is cleaned like any leaver, and "Download my data" includes it.
-- M  Privacy notice (wording 6): says what a clocked-in shift lead sees. An app older than 95 is asked to update.
-- M  A missing or skipped Z number stays until an owner explains it.
-- M  The certificate register lists people who also work, or have shifts, at the restaurant.
-- M  Leave not used because of maternity or child-care leave is carried in full and can be used all next year.
-- M  A person whose PIN was reset by someone else cannot confirm a close until group HR's code is entered;
--    owners are told when a PIN set by someone else is used to name a witness or approver within 24 hours.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000177'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000177 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.z_explained') is not null then
    raise exception 'Migration 20261216000177 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. seasonal jobs --------------------------------------------------------------------------------------------------------
-- (now and 26 hours ago, so the first morning of the month, before the job's time, is not "missed")
select pg_temp.patch('app.health_check()'::regprocedure,
  $a$where j.jobname like 'belgrade-%' $q$$a$,
  $b$where j.jobname like 'belgrade-%'
         and (split_part(j.schedule, ' ', 4) = '*'
              or (extract(month from now())::int::text = any (string_to_array(split_part(j.schedule, ' ', 4), ','))
                  and extract(month from now() - interval '26 hours')::int::text = any (string_to_array(split_part(j.schedule, ' ', 4), ',')))) $q$$b$);

-- 2. the scheduler's history ----------------------------------------------------------------------------------------------
create or replace function app.trim_cron_history() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n integer := 0;
begin
  if to_regclass('cron.job_run_details') is null then return 0; end if;
  -- the last run of each job stays: the health check reads it for monthly jobs
  execute $q$delete from cron.job_run_details d
              where d.start_time < now() - interval '14 days'
                and d.runid not in (select max(x.runid) from cron.job_run_details x group by x.jobid)$q$;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function app.trim_cron_history() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-cron-history', '50 3 * * *', 'select app.trim_cron_history()');
  end if;
end $$;

-- 3. the record before a New start is a leaver's record --------------------------------------------------------------------
select pg_temp.patch('app.clean_leavers()'::regprocedure,
  $a$and not exists (select 1 from public.people n where n.previous_id = p.id)$a$, '');
select pg_temp.patch('public.leavers_due()'::regprocedure,
  $a$and not exists (select 1 from public.people n where n.previous_id = p.id)$a$, '');
-- the photo moved to the new record with the person: it stays while another record uses it
select pg_temp.patch('app.clean_leavers()'::regprocedure,
  $a$perform app.queue_delete('profile-photos', p.photo_path) from public.people p where p.id = any (ids1);$a$,
  $b$perform app.queue_delete('profile-photos', p.photo_path) from public.people p where p.id = any (ids1)
       and not exists (select 1 from public.people k where k.photo_path = p.photo_path and k.id <> all (ids1));$b$);
select pg_temp.patch('app.clean_leavers()'::regprocedure,
  $a$       where (o.bucket_id = 'profile-photos' and split_part(o.name, '/', 1) in (select unnest(ids1)::text))$a$,
  $b$       where (o.bucket_id = 'profile-photos' and split_part(o.name, '/', 1) in (select unnest(ids1)::text)
              and not exists (select 1 from public.people k where k.photo_path = o.name and k.id <> all (ids1)))$b$);

create or replace function app.earlier_records(pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with recursive chain(id, n) as (
    select previous_id, 1 from public.people where id = pid and previous_id is not null
    union all
    select p.previous_id, c.n + 1 from chain c join public.people p on p.id = c.id where p.previous_id is not null and c.n < 20)
  select coalesce(jsonb_agg(app.my_data_of(c.id) || app.my_data_more_of(c.id) || app.person_data_more(c.id) order by c.n), '[]'::jsonb) from chain c
$$;
revoke all on function app.earlier_records(uuid) from public, anon, authenticated;
create or replace function public.my_data_more() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.me() is not null then app.my_data_more_of(app.me()) || app.person_data_more(app.me())
              || jsonb_build_object('earlier_records', app.earlier_records(app.me())) end $$;
select pg_temp.patch('public.person_export(uuid)'::regprocedure,
  $a$|| app.person_data_more(p_person);$a$,
  $b$|| app.person_data_more(p_person) || jsonb_build_object('earlier_records', app.earlier_records(p_person));$b$);

-- 4. privacy wording -----------------------------------------------------------------------------------------------------
create or replace function app.privacy_wording_now() returns integer language sql immutable as $$ select 6 $$;
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 95 $$;

-- 5. Z numbers: open until an owner explains -------------------------------------------------------------------------------
create table public.z_explained (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  business_date date not null,
  z_number text,
  reason text not null check (length(btrim(reason)) between 3 and 500),
  explained_by uuid references public.people(id) on delete set null,
  explained_at timestamptz not null default now(),
  unique (restaurant_id, business_date));
alter table public.z_explained enable row level security;
revoke all on public.z_explained from anon, authenticated;
grant select on public.z_explained to authenticated;
create policy read_z_explained on public.z_explained for select to authenticated
  using (app.is_owner() or app.can(restaurant_id, 'end_of_day', 1) or app.can(restaurant_id, 'control_centre', 1));
create trigger audit after insert or update or delete on public.z_explained for each row execute function app.audit();

create or replace function public.explain_z(rid uuid, p_date date, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare z text;
begin
  if not app.is_owner() then raise exception 'Only an owner marks a Z number explained' using errcode = '42501'; end if;
  if length(btrim(coalesce(p_reason, ''))) < 3 then raise exception 'Say why the Z number is missing or skipped' using errcode = '23514'; end if;
  select z_number into z from public.daily_closes where restaurant_id = rid and business_date = p_date;
  if not found then raise exception 'No close for that day' using errcode = 'P0002'; end if;
  insert into public.z_explained (restaurant_id, business_date, z_number, reason, explained_by)
  values (rid, p_date, z, left(btrim(p_reason), 500), app.me())
  on conflict (restaurant_id, business_date) do update
    set z_number = excluded.z_number, reason = excluded.reason, explained_by = excluded.explained_by, explained_at = now();
end $$;
revoke all on function public.explain_z(uuid, date, text) from public, anon;
grant execute on function public.explain_z(uuid, date, text) to authenticated;

-- an explanation holds for the number it was written about
select pg_temp.patch('public.z_gaps(uuid,date,date)'::regprocedure,
  $a$   order by business_date$a$,
  $b$     and not exists (select 1 from public.z_explained e where e.restaurant_id = rid and e.business_date = s.business_date
                       and e.z_number is not distinct from s.z_number)
   order by business_date$b$);

-- 6. certificate register --------------------------------------------------------------------------------------------------
drop function public.cert_register(uuid);
create function public.cert_register(rid uuid)
returns table (person_id uuid, full_name text, job_title text, department text, health_done date, health_until date,
               hygiene_done date, hygiene_until date, home_name text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not (app.can_inspect(rid) or exists (select 1 from app.lead_dept() l where l.rid = cert_register.rid)) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select p.id, p.full_name, p.job_title, dp.name,
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check'),
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum'),
         case when p.restaurant_id <> cert_register.rid then r.name end
    from public.people p left join public.departments dp on dp.id = p.department_id
    join public.restaurants r on r.id = p.restaurant_id
   where not p.off_rota and not p.is_system
     and (p.restaurant_id = cert_register.rid
          or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.restaurant_id = cert_register.rid
                       and ra.role::text = 'staff' and app.role_live(ra))
          or exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = cert_register.rid
                       and s.kind = 'work' and s.work_date between d - 14 and d + 14))
     and (app.can_inspect(rid) or dp.name = (select x.name from app.lead_dept() l join public.departments x on x.id = l.dep where l.rid = cert_register.rid limit 1))
     and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d + 14)
   order by dp.sort_order, p.full_name;
end $$;
revoke all on function public.cert_register(uuid) from public, anon;
grant execute on function public.cert_register(uuid) to authenticated;

-- 7. leave not used because of maternity (ZoR art. 73) ---------------------------------------------------------------------
-- the last day carried days of year yr can be used: 30 June, or 31 December after maternity or child-care leave
create or replace function app.carry_until(pid uuid, yr integer) returns date
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null and pid is distinct from app.me() and not exists (select 1 from public.people p
       where p.id = pid and (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1))) then
    return make_date(yr, 6, 30);
  end if;
  if exists (select 1 from public.requests q where q.person_id = pid and q.kind = 'maternity' and q.status = 'approved'
               and q.start_date <= make_date(yr - 1, 12, 31) and q.end_date >= make_date(yr - 1, 1, 1)) then
    return make_date(yr, 12, 31);
  end if;
  return make_date(yr, 6, 30);
end $$;
revoke all on function app.carry_until(uuid, integer) from public, anon;
grant execute on function app.carry_until(uuid, integer) to authenticated;

select pg_temp.patch('app.carry_in(uuid,integer)'::regprocedure,
  $a$q.start_date, least(q.end_date, make_date(yr - 1, 6, 30)), yr - 1)), 0) into used_h1$a$,
  $b$q.start_date, least(q.end_date, app.carry_until(pid, yr - 1)), yr - 1)), 0) into used_h1$b$);
select pg_temp.patch('app.carry_in(uuid,integer)'::regprocedure,
  $a$     and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date$a$,
  $b$     and q.start_date <= app.carry_until(pid, yr - 1) and q.end_date$b$);
-- maternity in the year before: all of that year's unused days, and the older days too when it fell before 30 June
select pg_temp.patch('app.carry_in(uuid,integer)'::regprocedure,
  $a$  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));$a$,
  $b$  if app.carry_until(pid, yr) = make_date(yr, 12, 31) then
    return greatest(0, base + case when exists (select 1 from public.requests q where q.person_id = pid and q.kind = 'maternity'
             and q.status = 'approved' and q.start_date <= make_date(yr - 1, 6, 30) and q.end_date >= make_date(yr - 1, 1, 1))
           then c_prev else least(c_prev, used_h1) end);
  end if;
  return greatest(0, least(base + least(c_prev, used_h1), full_days - 10));$b$);

select pg_temp.patch('public.leave_left(uuid,integer)'::regprocedure, 'make_date(yr, 6, 30)', 'app.carry_until(pid, yr)');
select pg_temp.patch('app.check_annual_leave(uuid,uuid,date,date)'::regprocedure, 'make_date(yr, 6, 30)', 'app.carry_until(pid, yr)');
select pg_temp.patch('app.leave_letter_data_core(uuid)'::regprocedure, 'make_date(yr, 6, 30)', 'app.carry_until(q.person_id, yr)');
select pg_temp.patch('public.leave_left_many(uuid[],integer)'::regprocedure,
  $a$as country$a$, $b$as country,
           app.carry_until(q.id, yr) as until$b$);
select pg_temp.patch('public.leave_left_many(uuid[],integer)'::regprocedure, 'd.day <= make_date(yr, 6, 30)', 'd.day <= p.until');
select pg_temp.patch('public.leave_left_many(uuid[],integer)'::regprocedure,
  $a$::date <= make_date(yr, 6, 30) then c.carry$a$, $b$::date <= p.until then c.carry$b$);

-- 8. a PIN reset by someone else -------------------------------------------------------------------------------------------
alter table public.staff_pins add column is_reset boolean not null default false;
update public.staff_pins s set is_reset = true
 where (select a.action from public.audit_log a where a.table_name = 'staff_pins' and a.row_id = s.person_id::text
          and a.action in ('SET PIN', 'RESET PIN') order by a.at desc limit 1) = 'RESET PIN';
select pg_temp.patch('public.set_pin(uuid,text)'::regprocedure,
  $a$set_at, set_by)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me())$a$,
  $b$set_at, set_by, is_reset)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me(), uid is not null)$b$);
select pg_temp.patch('public.set_pin(uuid,text)'::regprocedure,
  $a$set_by = excluded.set_by;$a$, $b$set_by = excluded.set_by, is_reset = excluded.is_reset;$b$);
select pg_temp.patch('public.rehire_person(uuid,uuid,date,uuid,boolean,uuid)'::regprocedure,
  $a$lock_count, must_change)$a$, $b$lock_count, must_change, is_reset)$b$);
select pg_temp.patch('public.rehire_person(uuid,uuid,date,uuid,boolean,uuid)'::regprocedure,
  $a$else sp.set_by end, 0, sp.must_change$a$, $b$else sp.set_by end, 0, sp.must_change, sp.is_reset$b$);

-- choosing a new PIN proves nothing (whoever reset it can choose too): group HR's code, given in person, does
select pg_temp.patch('public.answer_close_signoff(uuid,boolean,text,text)'::regprocedure,
  $a$  if not app.check_my_pin(pin) then return false; end if;$a$,
  $b$  if yes and exists (select 1 from public.people p join public.staff_pins sp on sp.person_id = p.id
                      where p.id = app.me() and p.docs_locked and sp.is_reset and sp.set_by is distinct from p.id) then
    raise exception 'Your PIN was reset by someone else. Ask group HR for a code, enter it under My account, then confirm' using errcode = '42501';
  end if;
  if not app.check_my_pin(pin) then return false; end if;$b$);

create or replace function app.tell_pin_witness(sid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare s record;
begin
  select c.id, c.business_date, c.restaurant_id, p.full_name, b.full_name as setter, sp.set_at, r.name as rname into s
    from public.close_signoffs c join public.people p on p.id = c.person_id
    join public.staff_pins sp on sp.person_id = c.person_id and sp.set_by is distinct from c.person_id
    left join public.people b on b.id = sp.set_by
    join public.restaurants r on r.id = c.restaurant_id
   where c.id = sid;
  if not found then return; end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'pin_witness', s.id::text || ':' || extract(epoch from s.set_at)::bigint,
         'PIN set by someone else before a close confirmation',
         format('%s, %s: %s is named on the close and their PIN was set by %s on %s.', s.rname, to_char(s.business_date, 'DD.MM.YYYY'),
                s.full_name, coalesce(s.setter, 'a manager'), to_char(s.set_at at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
         'PIN postavio neko drugi pre potvrde zatvaranja',
         format('%s, %s: %s se potvrđuje uz zatvaranje dana, a PIN: %s, %s.', s.rname, to_char(s.business_date, 'DD.MM.YYYY.'),
                s.full_name, coalesce(s.setter, 'menadžer'), to_char(s.set_at at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
         '#/cc/cash?r=' || s.restaurant_id
    from public.role_assignments ra
   where ra.role::text = 'owner' and app.role_live(ra)
     and not exists (select 1 from public.notifications n where n.person_id = ra.person_id and n.kind = 'pin_witness'
                       and n.ref = s.id::text || ':' || extract(epoch from s.set_at)::bigint);
end $$;
revoke all on function app.tell_pin_witness(uuid) from public, anon, authenticated;

-- named within 24 hours of the PIN being set
create or replace function app.pin_witness_named() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.staff_pins sp where sp.person_id = new.person_id and sp.set_by is distinct from new.person_id
               and sp.set_at > now() - interval '24 hours') then
    perform app.tell_pin_witness(new.id);
  end if;
  return null;
end $$;
revoke all on function app.pin_witness_named() from public, anon, authenticated;
create trigger pin_witness after insert on public.close_signoffs for each row execute function app.pin_witness_named();
-- or the PIN set within 24 hours of being named
create or replace function app.pin_witness_reset() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if coalesce(current_setting('app.linking', true), '') <> 'on' and new.set_by is distinct from new.person_id
     and (tg_op = 'INSERT' or new.set_at is distinct from old.set_at) then
    perform app.tell_pin_witness(c.id) from public.close_signoffs c where c.person_id = new.person_id and c.asked_at > now() - interval '24 hours';
  end if;
  return null;
end $$;
revoke all on function app.pin_witness_reset() from public, anon, authenticated;
create trigger pin_witness after insert or update on public.staff_pins for each row execute function app.pin_witness_reset();

commit;
