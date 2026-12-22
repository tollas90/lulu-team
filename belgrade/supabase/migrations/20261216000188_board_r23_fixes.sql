-- Board round 23 (v108): the MEDIUM findings that need the server.
-- M6  Labour Law, art. 87: nobody under 18 works over 35 h a week (hard stop: the shift cannot be saved or published).
--     Art. 91: a parent of a child under 3, or a single parent of a child under 7, works nights only with written consent,
--     recorded with its date by group HR or the GM.
-- M7  The fallback slip checker (group HR) can open the slip and Z photos they are asked to compare.
-- LOW The 4 May 2027 holiday loses its "to confirm".
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000188'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000188 is older than one already applied: running it again would undo later fixes';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'public.people'::regclass and attname = 'night_consent_at' and not attisdropped) then
    raise exception 'Migration 20261216000188 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- M6. what the law needs to know about a parent. Written only through set_night_consent (no column grant).
alter table public.people add column child_born date;                               -- youngest child, if no maternity leave shows it
alter table public.people add column single_parent boolean not null default false;
alter table public.people add column night_consent_at date;                         -- date of the signed written consent

-- true when this person may not work nights on day d without (a further) written consent
create function app.night_consent_missing(pid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  with me_ as (select p.id, p.previous_id, p.child_born, p.single_parent, p.night_consent_at from public.people p where p.id = pid),
  kids as (
    select q.child_birth_date as born, false as single from public.requests q, me_
     where q.person_id in (me_.id, me_.previous_id) and q.kind = 'maternity' and q.status = 'approved' and q.child_birth_date is not null
    union all
    select x.child_born, x.single_parent from public.people x, me_ where x.id in (me_.id, me_.previous_id) and x.child_born is not null
  ),
  young as (
    select max(k.born) as born from kids k, me_
     where k.born <= d and (d < (k.born + interval '3 years')::date or ((k.single or me_.single_parent) and d < (k.born + interval '7 years')::date))
  )
  -- a consent counts from the day it was signed, and only for a child already born then
  select coalesce((select y.born is not null and not coalesce(m.night_consent_at >= y.born and m.night_consent_at <= d, false) from young y, me_ m), false)
$$;
revoke all on function app.night_consent_missing(uuid, date) from public, anon, authenticated;

create function public.set_night_consent(pid uuid, p_child_born date, p_single boolean, p_consent date) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people; today_ date := (now() at time zone 'Europe/Belgrade')::date; born date;
begin
  select * into p from public.people where id = pid for update;
  if p.id is null or not (app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner()) then
    raise exception 'Only group HR or the GM records this' using errcode = '42501';
  end if;
  if pid = app.me() and not app.is_owner() then
    raise exception 'Someone else records this on your own record' using errcode = '42501';
  end if;
  if p_child_born > today_ or p_child_born < today_ - 18 * 366 then
    raise exception 'Check the child''s date of birth' using errcode = '23514';
  end if;
  if p_consent > today_ then
    raise exception 'The consent is dated the day it was signed, not later than today' using errcode = '23514';
  end if;
  born := greatest(p_child_born, (select max(q.child_birth_date) from public.requests q
                                    where q.person_id in (p.id, p.previous_id) and q.kind = 'maternity' and q.status = 'approved'));
  if p_consent is not null and born is null then
    raise exception 'Give the child''s date of birth first' using errcode = '23514';
  end if;
  if p_consent < born then
    raise exception 'A consent signed before the child was born does not count' using errcode = '23514';
  end if;
  update public.people set child_born = p_child_born, single_parent = coalesce(p_single, false), night_consent_at = p_consent where id = pid;
end $$;
revoke all on function public.set_night_consent(uuid, date, boolean, date) from public, anon;
grant execute on function public.set_night_consent(uuid, date, boolean, date) to authenticated;

-- the hard stops: the rota (save and publish go through shift_legal_block) and clock-in at night
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$    when p.week_hours is not null and p.week_hours < $a$,
  $b$    when p.date_of_birth is not null and age(d, p.date_of_birth) < interval '18 years' and app.law('u18day')
         and ((app.real_minutes(s, e) - coalesce(brk, 0))
              + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                          where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                            and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)) > 35 * 60
      then 'Under 18: no more than 35 h in a week'
    when app.night_minutes(s, e, '22:00', '06:00') > 0 and app.law('protnight') and app.night_consent_missing(pid, d)
      then 'Parent of a young child: night work (22:00 to 06:00) needs their written consent. Group HR or the GM records it on their page'
    when p.week_hours is not null and p.week_hours < $b$);
select pg_temp.patch('app.clock_night_block(uuid,uuid)'::regprocedure,
  $a$then 'no work between 22:00 and 06:00 in a protected period' end end$a$,
  $b$then 'no work between 22:00 and 06:00 in a protected period'
                     when app.law('protnight') and app.night_consent_missing(p.id, (now() at time zone r.timezone)::date)
                       then 'night work needs your written consent first (parent of a young child)' end end$b$);
-- and the rota says so before anyone tries to publish (a birth date can arrive after the shifts were planned)
select pg_temp.patch('public.rota_warnings(uuid,date)'::regprocedure,
  $a$select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until, p.week_hours,$a$,
  $b$select sh.person_id, p.full_name, sh.work_date, p.date_of_birth, p.no_nights_until, p.week_hours, sh.restaurant_id,$b$);
select pg_temp.patch('public.rota_warnings(uuid,date)'::regprocedure,
  $a$   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor$a$,
  $b$   select person_id, full_name, work_date, 'Parent of a young child: night work needs their written consent' from s
     where night_m > 0 and restaurant_id = rid and app.law('protnight') and app.night_consent_missing(person_id, work_date)
   union all
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor$b$);

-- a removed leaver keeps none of it
select pg_temp.patch('app.clean_leavers()'::regprocedure, $a$no_nights_until = null, $a$,
  $b$no_nights_until = null, child_born = null, single_parent = false, night_consent_at = null, $b$);

-- =============================================================================================================================
-- M7. who checks a slip is exactly who check_close_slip accepts, and they can open its photos
select pg_temp.patch('public.slips_to_check()'::regprocedure, $a$              or app.is_owner()) and c.witness_id is distinct from app.me(),$a$,
  $b$              or app.ac_group()) and c.witness_id is distinct from app.me(),$b$);
select pg_temp.patch('public.slips_to_check()'::regprocedure, $a$or app.can(c.restaurant_id, 'control_centre', 1) or app.is_owner())$a$,
  $b$or app.can(c.restaurant_id, 'control_centre', 1) or app.ac_group())$b$);

create function app.may_read_slip(path text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.daily_closes c
    where path in (c.terminal_file, c.report_file) and c.restaurant_id = app.try_uuid(split_part(path, '/', 1))
      and (c.slip_checked_at is null or c.slip_checked_by = app.me())
      and c.closed_by is distinct from app.me() and c.witness_id is distinct from app.me()
      and ((app.can(c.restaurant_id, 'end_of_day', 2) and app.my_rank(c.restaurant_id) >= app.role_rank('manager')) or app.ac_group()))
$$;
revoke all on function app.may_read_slip(text) from public, anon;
grant execute on function app.may_read_slip(text) to authenticated;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists z_reports_check_read on storage.objects';
    execute $p$create policy z_reports_check_read on storage.objects for select to authenticated
      using (bucket_id = 'z-reports' and app.may_read_slip(name))$p$;
  end if;
end $$;

-- =============================================================================================================================
update public.public_holidays set name = 'Labour Day moved from Sunday' where day = date '2027-05-04' and name = 'Labour Day moved from Sunday (to confirm)';

commit;
