-- Head office is not a restaurant (Zsolt, 17 Dec): owners, group managers and project managers are recorded there,
-- but nobody there clocks in, is on a rota, has hours, pay, a contract, leave or HR files.
-- A app.is_head_office(rid), app.at_head_office(pid).
-- B one guard on every table of work, pay and HR files: nothing is written for head office or for a head office person.
-- C a person whose home is head office keeps name, position, contact, start and last day; contract hours, leave days,
--   probation, contract end, payroll number and the starter flag are cleared. Moving someone there with shifts still
--   to come, or while clocked in, is refused.
-- D Today's people warnings leave head office people out.
-- E owners and group roles still recorded at a restaurant (with no hours, shifts, clock-ins or pay) move to head office.
-- F whoami says when your home is head office, so the app hides clock-in, leave and documents.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000130'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000130 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A
create or replace function app.is_head_office(rid uuid) returns boolean
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$ select coalesce((select r.kind = 'head_office' from public.restaurants r where r.id = rid), false) $$;
create or replace function app.at_head_office(pid uuid) returns boolean
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$ select coalesce((select r.kind = 'head_office' from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id = pid), false) $$;
revoke all on function app.is_head_office(uuid) from public;
revoke all on function app.at_head_office(uuid) from public;
grant execute on function app.is_head_office(uuid) to authenticated;
grant execute on function app.at_head_office(uuid) to authenticated;

-- B
create or replace function app.guard_head_office() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare
  j jsonb := to_jsonb(new);
  o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  rid uuid := nullif(j ->> 'restaurant_id', '')::uuid;
  pid uuid := nullif(j ->> 'person_id', '')::uuid;
begin
  if tg_op = 'UPDATE' and (j ->> 'restaurant_id') is not distinct from (o ->> 'restaurant_id')
     and (j ->> 'person_id') is not distinct from (o ->> 'person_id') then
    return new;
  end if;
  if (rid is not null and app.is_head_office(rid)) or (pid is not null and app.at_head_office(pid)) then
    raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there' using errcode = '23514';
  end if;
  return new;
end $$;

do $t$ declare t text; begin
  foreach t in array array['clock_entries', 'hours', 'shifts', 'open_shifts', 'pay_rates', 'pay_changes', 'requests', 'hr_documents',
                           'person_checks', 'leave_balances', 'leave_letters', 'extra_hours', 'daily_closes', 'rota_weeks'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists guard_head_office on public.%I', t);
      execute format('create trigger guard_head_office before insert or update on public.%I for each row execute function app.guard_head_office()', t);
    end if;
  end loop;
end $t$;

-- C
create or replace function app.head_office_people() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
begin
  if not app.is_head_office(new.restaurant_id) then return new; end if;
  if tg_op = 'UPDATE' and new.restaurant_id is distinct from old.restaurant_id then
    if exists (select 1 from public.shifts s where s.person_id = new.id and s.work_date >= (now() at time zone 'Europe/Belgrade')::date) then
      raise exception 'This person still has shifts to come. Remove them from the rota first, then move them to head office' using errcode = '23514';
    end if;
    if exists (select 1 from public.clock_entries c where c.person_id = new.id and c.out_at is null) then
      raise exception 'This person is clocked in. Clock them out first, then move them to head office' using errcode = '23514';
    end if;
  end if;
  new.off_rota := true;
  new.week_hours := null;
  new.annual_leave_days := null;
  new.probation_end := null;
  new.contract_end := null;
  new.no_nights_until := null;
  new.payroll_no := null;
  new.hr_pending := false;
  new.agency := false;
  new.shift_lead := false;
  return new;
end $$;
drop trigger if exists zz_head_office_people on public.people;
create trigger zz_head_office_people before insert or update on public.people for each row execute function app.head_office_people();

-- D
CREATE OR REPLACE FUNCTION public.hr_alerts() returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30)
          and not app.is_head_office(p.restaurant_id)),
  ck as (select c.person_id, c.item, c.expires_on from public.person_checks c
         where c.item in ('health_check', 'work_permit', 'hygiene_minimum') and c.expires_on is not null)
  select p.id, p.full_name, p.restaurant_id,
         case when x.what = 'Probation ends' and x.due - t.d <= 14 then 'Probation ends: decide now and give notice if needed'
              when x.keep and x.due < t.d then replace(x.what, 'expires', 'has expired')
              else x.what end,
         x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', p.contract_end, false, 30),
    ('Probation ends', p.probation_end, false, 30),
    ('Health certificate expires', case when app.law('health') then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'health_check') end, true, 30),
    ('Work permit expires', (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'work_permit'), true, 60),
    ('Hygiene minimum expires', case when app.law('health') then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'hygiene_minimum') end, true, 30),
    ('No night work or overtime until', p.no_nights_until, false, 30)
  ) x(what, due, keep, ahead)
  where x.due is not null and x.due <= t.d + x.ahead and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Cannot work yet: ' || app.starter_block(p.id), p.start_date, (p.start_date - t.d)::int
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and app.starter_block(p.id) is not null
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where app.law('health') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null
  from p cross join t
  where app.law('safety') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota and not p.agency
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'safety_training' and c.done_on is not null)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14 and not p.agency
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract over 24 months', (p.start_date + interval '24 months')::date,
         ((p.start_date + interval '24 months')::date - t.d)::int
  from p cross join t
  where app.law('fixed') and p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$$;

-- F
CREATE OR REPLACE FUNCTION public.whoami() returns jsonb
    language sql stable security definer
    set search_path to 'public', 'pg_temp'
    as $$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(),
    'privacy_seen', p.privacy_seen_at is not null,
    'agency', p.agency,
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme) order by r.kind desc, r.name)
      from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$$;

-- E
do $m$ declare ho uuid; n int; begin
  select id into ho from public.restaurants where kind = 'head_office' and active order by created_at limit 1;
  if ho is null then return; end if;
  create temp table ho_move on commit drop as
    select p.id, p.restaurant_id as old_rid from public.people p
    where p.restaurant_id <> ho and not p.is_system and p.end_date is null
      and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role in ('owner', 'ceo', 'area_manager', 'group_hr') and app.role_live(ra))
      and not exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role in ('manager', 'gm') and app.role_live(ra))
      and not exists (select 1 from public.hours x where x.person_id = p.id)
      and not exists (select 1 from public.shifts x where x.person_id = p.id)
      and not exists (select 1 from public.clock_entries x where x.person_id = p.id)
      and not exists (select 1 from public.pay_rates x where x.person_id = p.id)
      and not exists (select 1 from public.hr_documents x where x.person_id = p.id);
  update public.people p set restaurant_id = ho from ho_move m where m.id = p.id;
  get diagnostics n = row_count;
  update public.role_assignments ra set restaurant_id = ho from ho_move m
    where ra.person_id = m.id and ra.role = 'staff' and ra.restaurant_id = m.old_rid
      and not exists (select 1 from public.role_assignments r2 where r2.person_id = m.id and r2.role = 'staff' and r2.restaurant_id = ho);
  raise notice 'Moved % people to head office', n;
end $m$;

commit;
