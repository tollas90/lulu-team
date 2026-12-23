-- Board round 25 (v111).
-- M  ZZPL art. 5: a warning or refusal that tells someone is the parent of a young child is shown only to those who may
--    see family details (the person, group HR, the GM, owners: the same people as parent_details()). Everyone else (shift
--    managers, department leads, colleagues) is told only that a document from HR is needed. The choice is made where the
--    sentence is written, by who is asking, not by matching its words afterwards.
-- L  The child's birth date on a maternity leave is no longer readable through the table: request_birth_dates().
-- L  A day marked closed all day cannot be edited into a trading day: undo it, then close it as any day.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000190'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000190 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('app.sees_family(uuid)') is not null then
    raise exception 'Migration 20261216000190 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Who may be told why. app.family_neutral = 'on' forces the neutral sentence (used for what is kept and shown later).
create function app.sees_family(pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(current_setting('app.family_neutral', true), '') <> 'on'
     and exists (select 1 from public.people p
                  where p.id = pid and (p.id = app.me() or app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner()))
$$;
revoke all on function app.sees_family(uuid) from public, anon, authenticated;

-- the refusal when a shift is saved, or a week published
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$then 'Parent of a young child: night work (22:00 to 06:00) needs their written consent. Group HR or the GM records it on their page'$a$,
  $b$then case when app.sees_family(pid) then 'Parent of a young child: night work (22:00 to 06:00) needs their written consent. Group HR or the GM records it on their page'
                else 'Needs a document from HR before this shift' end$b$);
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$then 'Parent of a young child: overtime (over 8 h a day or 40 h a week) needs their written consent. Group HR or the GM records it on their page'$a$,
  $b$then case when app.sees_family(pid) then 'Parent of a young child: overtime (over 8 h a day or 40 h a week) needs their written consent. Group HR or the GM records it on their page'
                else 'Needs a document from HR before this shift' end$b$);

-- the week's warnings: the three family sentences are one block; without the right to see it, one neutral line per person and day
do $$ declare def text := pg_get_functiondef('public.rota_warnings(uuid,date)'::regprocedure);
  first text := $a$select person_id, full_name, work_date, 'Parent of a young child: night work needs their written consent' from s$a$;
  last text := $a$having sum(h) > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.night_consent_missing(person_id, max(work_date))$a$;
begin
  if position(first in def) = 0 or position(last in def) = 0 then raise exception 'patch: rota_warnings'; end if;
  def := replace(def, first, $b$select distinct f.person_id, f.full_name, f.work_date,
          case when app.sees_family(f.person_id) then f.warning else 'Needs a document from HR before this shift' end
     from (select person_id, full_name, work_date, 'Parent of a young child: night work needs their written consent' as warning from s$b$);
  execute replace(def, last, last || ') f');
end $$;

-- what is kept with a published week is read later by managers who inspect it: always the neutral sentence
select pg_temp.patch('app.keep_publish_warnings()'::regprocedure,
  $a$    begin
      select coalesce$a$,
  $b$    begin
      perform set_config('app.family_neutral', 'on', true);
      select coalesce$b$);
select pg_temp.patch('app.keep_publish_warnings()'::regprocedure,
  $a$    exception when others then new.publish_warnings := null;
    end;$a$,
  $b$    exception when others then new.publish_warnings := null;
    end;
    perform set_config('app.family_neutral', 'off', true);$b$);
update public.rota_weeks w set publish_warnings = (
    select jsonb_agg(case when e ->> 'warning' like 'Parent of a young child%'
                          then jsonb_set(e, '{warning}', '"Needs a document from HR before this shift"') else e end)
      from jsonb_array_elements(w.publish_warnings) e)
 where jsonb_typeof(w.publish_warnings) = 'array' and w.publish_warnings::text like '%Parent of a young child%';

-- =============================================================================================================================
-- The child's birth date: requests already has column grants (165), so revoking the column is enough.
revoke select (child_birth_date) on public.requests from authenticated, anon;
create function public.request_birth_dates(ids uuid[]) returns table(id uuid, child_birth_date date)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.id, q.child_birth_date from public.requests q
   where q.id = any (ids) and q.child_birth_date is not null
     and (q.person_id = app.me() or app.can(q.restaurant_id, 'hr_records', 2) or app.is_owner())
$$;
revoke all on function public.request_birth_dates(uuid[]) from public, anon;
grant execute on function public.request_birth_dates(uuid[]) to authenticated;

-- =============================================================================================================================
-- Closed all day -> trading day: only by undoing it, so the new close passes every rule (Z photo, witness, cash count).
select pg_temp.patch('app.guard_closed_day()'::regprocedure,
  $a$  if not new.closed_all_day then return new; end if;$a$,
  $b$  if tg_op = 'UPDATE' and old.closed_all_day and not new.closed_all_day and auth.uid() is not null then
    raise exception 'This day is marked closed all day. Undo that first, then close the day as usual' using errcode = '23514';
  end if;
  if not new.closed_all_day then return new; end if;$b$);

-- v110 asks for requests.child_birth_date by name, which is now refused
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 111 $$;

commit;
