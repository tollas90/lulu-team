-- Fresh board round 13 fixes.
-- M  Sending someone to another restaurant works when they already have "Also works at" or cover access there.
-- M  Z checks: a Z or slip photo of another day is refused; a trading day without a Z number is flagged, and the
--    sequence is compared with the last number typed, so leaving it empty no longer switches the alarm off.
-- L  The name of a religious holiday is kept apart: the person, whoever decides it and group HR read it; owners see "religious holiday".
-- L  Adding or removing a religious holiday is logged; in December group HR is reminded to add next year's.
-- L  A locked week reopened by group HR or an owner is not locked again by the night job.
-- (The decision cards showing the reason and the wording of the religious-holiday decision letter are in the app.)
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000175'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000175 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.request_faith') is not null then
    raise exception 'Migration 20261216000175 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. transfer to a restaurant where the person already has staff access --------------------------------------------------
select pg_temp.patch('public.transfer_person(uuid,uuid,uuid,date,uuid)'::regprocedure,
  $a$  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;$a$,
  $b$  -- "Also works at" and cover rows there give way to the home access (one row per restaurant)
  if exists (select 1 from public.role_assignments where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id) then
    delete from public.role_assignments where person_id = pid and role = 'staff' and restaurant_id = new_rid and new_rid <> p.restaurant_id;
    update public.role_assignments set restaurant_id = new_rid, valid_from = null, valid_until = null
     where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  else
    update public.role_assignments set valid_from = null, valid_until = null
     where person_id = pid and role = 'staff' and restaurant_id = new_rid;
  end if;$b$);

-- 2. Z photos and Z numbers ----------------------------------------------------------------------------------------------
-- the calendar day a file was uploaded (null where it cannot be known)
create or replace function app.upload_day(b text, n text) returns date
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date;
begin
  if to_regclass('storage.objects') is null or not exists (select 1 from information_schema.columns
       where table_schema = 'storage' and table_name = 'objects' and column_name = 'created_at') then return null; end if;
  execute 'select (created_at at time zone ''Europe/Belgrade'')::date from storage.objects where bucket_id = $1 and name = $2' into d using b, n;
  return d;
end $$;
revoke all on function app.upload_day(text, text) from public, anon, authenticated;

create or replace function app.guard_close_photos() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare f text; other date;
begin
  if auth.uid() is null or new.closed_all_day then return new; end if;
  foreach f in array array[
      case when tg_op = 'INSERT' or new.report_file is distinct from old.report_file then new.report_file end,
      case when tg_op = 'INSERT' or new.terminal_file is distinct from old.terminal_file then new.terminal_file end] loop
    continue when f is null;
    select c.business_date into other from public.daily_closes c
     where c.restaurant_id = new.restaurant_id and c.business_date <> new.business_date and (c.report_file = f or c.terminal_file = f) limit 1;
    if other is not null then
      raise exception 'That photo is already saved on another day. Take a new photo for this day' using errcode = '23514';
    end if;
    if app.upload_day('z-reports', f) < new.business_date then
      raise exception 'That photo is older than the day you are closing. Take a new photo for this day' using errcode = '23514';
    end if;
  end loop;
  return new;
end $$;
revoke all on function app.guard_close_photos() from public, anon, authenticated;
create trigger guard_close_photos before insert or update on public.daily_closes for each row execute function app.guard_close_photos();

create or replace function public.z_gaps(rid uuid, p_from date, p_to date)
returns table (business_date date, z_number text, problem text)
language sql stable security definer set search_path = public, pg_temp as $$
  with z as (
    select c.business_date, c.z_number, nullif(regexp_replace(coalesce(c.z_number, ''), '\D', '', 'g'), '')::numeric n,
           coalesce(c.net_sales, 0) > 0 or coalesce(c.card_payments, 0) > 0 as traded
      from public.daily_closes c
     where c.restaurant_id = rid and c.business_date between p_from - 62 and p_to and not c.closed_all_day
       and (app.can(rid, 'end_of_day', 1) or app.can(rid, 'control_centre', 1) or app.is_owner())),
  s as (
    -- compared with the last day that has a number, however many empty ones lie between
    select z.*, (select y.n from z y where y.business_date < z.business_date and y.n is not null order by y.business_date desc limit 1) prev from z)
  select business_date, z_number,
         case when n is null then 'missing' when n = prev then 'repeat' when n < prev then 'back' else 'gap' end
    from s
   where business_date between p_from and p_to and ((n is null and traded) or (n is not null and prev is not null and n <> prev + 1))
   order by business_date
$$;
revoke all on function public.z_gaps(uuid, date, date) from public, anon;
grant execute on function public.z_gaps(uuid, date, date) to authenticated;

-- 3. the name of a religious holiday -------------------------------------------------------------------------------------
create table public.request_faith (
  request_id uuid primary key references public.requests(id) on delete cascade deferrable initially deferred,
  holiday text not null,
  holiday_sr text not null
);
-- who reads it: the person, group HR, and whoever decides it (an owner only when nobody below an owner can: the request of a GM or higher)
create or replace function app.sees_faith(req uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.requests q where q.id = req and (q.person_id = app.me() or app.is_hr_role()
      or (app.can(q.restaurant_id, 'rota_edit', 2) and app.outranks(q.person_id, q.restaurant_id)
          and (not app.is_owner() or app.person_rank(q.person_id) >= app.role_rank('gm')))))
$$;
revoke all on function app.sees_faith(uuid) from public, anon;
grant execute on function app.sees_faith(uuid) to authenticated;
alter table public.request_faith enable row level security;
create policy request_faith_read on public.request_faith for select to authenticated using (app.sees_faith(request_id));
revoke all on public.request_faith from anon, authenticated;
grant select on public.request_faith to authenticated;

-- what is there already: the name moves out of the request, the log and the decision letters
insert into public.request_faith (request_id, holiday, holiday_sr)
select q.id, coalesce(h.name_en, x.nm), coalesce(h.name_sr, x.nm)
  from public.requests q
  cross join lateral (select btrim(regexp_replace(q.reason, '^[^:]*:', '')) nm) x
  left join public.religious_holidays h on h.year = extract(year from q.start_date) and h.name_en = x.nm
 where q.kind = 'paid_leave' and q.reason like 'Religious holiday: %';
alter table public.requests disable trigger user;
update public.requests set reason = 'Religious holiday' where reason like 'Religious holiday: %';
alter table public.requests enable trigger user;
update public.audit_log set old_row = jsonb_set(old_row, '{reason}', '"Religious holiday"')
 where table_name = 'requests' and old_row ->> 'reason' like 'Religious holiday: %';
update public.audit_log set new_row = jsonb_set(new_row, '{reason}', '"Religious holiday"')
 where table_name = 'requests' and new_row ->> 'reason' like 'Religious holiday: %';
set local search_path = public, extensions;
alter table public.leave_letters disable trigger user;
update public.leave_letters set data = jsonb_set(data, '{reason}', '"Religious holiday"'),
       fingerprint = encode(digest(jsonb_set(data, '{reason}', '"Religious holiday"')::text, 'sha256'), 'hex')
 where data ->> 'reason' like 'Religious holiday: %';
alter table public.leave_letters enable trigger user;
reset search_path;
set constraints all immediate;
set constraints all deferred;

create or replace function app.split_faith() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare nm text := btrim(regexp_replace(new.reason, '^[^:]*:', '')); h public.religious_holidays;
begin
  select * into h from public.religious_holidays x
   where x.year = extract(year from new.start_date) and lower(nm) in (lower(x.name_en), lower(x.name_sr)) limit 1;
  insert into public.request_faith (request_id, holiday, holiday_sr) values (new.id, coalesce(h.name_en, nm), coalesce(h.name_sr, nm))
  on conflict (request_id) do update set holiday = excluded.holiday, holiday_sr = excluded.holiday_sr;
  new.reason := 'Religious holiday';
  return new;
end $$;
revoke all on function app.split_faith() from public, anon, authenticated;
-- named to run after guard_requests, which checks the holiday and its dates
create trigger zz_faith_split before insert on public.requests for each row
  when (new.kind = 'paid_leave' and new.reason ~* '^\s*(religious holiday|verski praznik)\s*:') execute function app.split_faith();
select pg_temp.patch('app.guard_religious(public.requests)'::regprocedure,
  $a$q.reason = 'Religious holiday: ' || h.name_en$a$,
  $b$exists (select 1 from public.request_faith f where f.request_id = q.id and f.holiday = h.name_en)$b$);
-- a person's own data download keeps the name; a leaver's is removed with the other notes
do $$ declare fn regprocedure; begin
  select p.oid::regprocedure into fn from pg_proc p where p.proname = 'my_data_of';
  perform pg_temp.patch(fn, $a$'reason', q.reason)$a$,
    $b$'reason', coalesce((select 'Religious holiday: ' || f.holiday from public.request_faith f where f.request_id = q.id), q.reason))$b$);
  select p.oid::regprocedure into fn from pg_proc p where p.proname = 'clean_leavers' and p.pronamespace = 'app'::regnamespace;
  perform pg_temp.patch(fn, $a$delete from public.request_notes n using public.requests q where q.id = n.request_id and q.person_id = any (ids2);$a$,
    $b$delete from public.request_notes n using public.requests q where q.id = n.request_id and q.person_id = any (ids2);
    delete from public.request_faith n using public.requests q where q.id = n.request_id and q.person_id = any (ids2);$b$);
end $$;

-- 4. the list of religious holidays: logged, and next year's asked for in December --------------------------------------
create trigger audit after insert or update or delete on public.religious_holidays for each row execute function app.audit();

create or replace function app.holiday_reminder(today date default (now() at time zone 'Europe/Belgrade')::date) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare y int := extract(year from today)::int + 1; x uuid;
begin
  if extract(month from today) <> 12
     or exists (select 1 from public.religious_holidays h where h.year = y and h.first_day is not null) then return; end if;
  for x in select distinct ra.person_id from public.role_assignments ra
            where ra.restaurant_id is null and ra.role::text = 'group_hr' and app.role_live(ra) loop
    continue when exists (select 1 from public.notifications n where n.person_id = x and n.kind = 'holidays_next_year' and n.ref = y::text);
    perform app.notify(x, 'holidays_next_year', y::text, 'Add next year''s religious holidays',
      format('There are no religious holiday dates for %s yet. Add them in Settings, so staff can ask for them.', y),
      'Dodaj verske praznike za sledeću godinu',
      format('Još nema datuma verskih praznika za %s. godinu. Dodaj ih u Podešavanjima, da zaposleni mogu da ih traže.', y), '#/hr/settings');
  end loop;
end $$;
revoke all on function app.holiday_reminder(date) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-holiday-reminder', '20 6 * 12 *', 'select app.holiday_reminder()');
  end if;
end $$;

-- 5. a week someone reopened after it locked stays open until a person locks it -------------------------------------------
select pg_temp.patch('app.auto_lock_weeks()'::regprocedure,
  $a$       and app.lock_week(w.rid, w.wk) then$a$,
  $b$       and not exists (select 1 from public.rota_weeks x join public.role_assignments ra on ra.person_id = x.reopened_by
                        where x.restaurant_id = w.rid and x.week_start = w.wk and x.reopened_at is not null
                          and ra.restaurant_id is null and ra.role::text in ('group_hr', 'owner'))
       and app.lock_week(w.rid, w.wk) then$b$);
commit;
