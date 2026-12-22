-- Fresh board round 16 fixes.
-- M  A PIN the person did not choose (set by someone else, or a reset not yet released by group HR's code) cannot
--    confirm a close, receipt a leave decision or agree extra hours. Owners are told whenever a PIN set by someone
--    else is used as witness or approver, whatever its age.
-- M  A New start keeps the person's own certificates and permit, so the certificate register shows them.
-- L  A close confirmation needs a yes or a no.
-- (Agency staff and the code box: web app.)
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000178'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000178 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('app.need_own_pin()') is not null then
    raise exception 'Migration 20261216000178 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. a PIN the person did not choose ---------------------------------------------------------------------------------------
-- A first PIN counts as the person's own once they signed in and chose one (must_change false).
-- A reset needs group HR's code too (docs_locked): choosing a new PIN proves nothing.
create function app.need_own_pin() returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s record;
begin
  select sp.must_change, sp.is_reset and p.docs_locked as reset into s
    from public.people p join public.staff_pins sp on sp.person_id = p.id
   where p.id = app.me() and sp.set_by is distinct from p.id;
  if s.reset then
    raise exception 'Your PIN was reset by someone else. Ask group HR for a code, enter it under My account, then confirm' using errcode = '42501';
  end if;
  if s.must_change then
    raise exception 'Your PIN was set by someone else. Sign out, sign in again and choose your own PIN first' using errcode = '42501';
  end if;
end $$;
revoke all on function app.need_own_pin() from public, anon, authenticated;

select pg_temp.patch('public.answer_close_signoff(uuid,boolean,text,text)'::regprocedure,
  $a$  if yes and exists (select 1 from public.people p join public.staff_pins sp on sp.person_id = p.id
                      where p.id = app.me() and p.docs_locked and sp.is_reset and sp.set_by is distinct from p.id) then
    raise exception 'Your PIN was reset by someone else. Ask group HR for a code, enter it under My account, then confirm' using errcode = '42501';
  end if;$a$,
  $b$  if yes is null then raise exception 'Answer yes or no' using errcode = '23514'; end if;
  if yes then perform app.need_own_pin(); end if;$b$);
select pg_temp.patch('public.answer_close_signoff(uuid,boolean,text,text)'::regprocedure,
  $a$  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'close_signoff' and ref = sid::text;$a$,
  $b$  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'close_signoff' and ref = sid::text;
  if yes then perform app.tell_pin_witness(sid); end if;$b$);
select pg_temp.patch('public.confirm_leave_letter(uuid,text)'::regprocedure,
  $a$  if not app.check_my_pin(pin) then return null; end if;$a$,
  $b$  perform app.need_own_pin();
  if not app.check_my_pin(pin) then return null; end if;$b$);
select pg_temp.patch('public.answer_extra_hours(uuid,boolean,text,numeric)'::regprocedure,
  $a$  if yes and not app.check_my_pin(pin) then return false; end if;$a$,
  $b$  if yes then perform app.need_own_pin(); end if;
  if yes and not app.check_my_pin(pin) then return false; end if;$b$);

-- owners: "set by someone else" means not yet released by group HR's code (or not yet chosen), at any age
select pg_temp.patch('app.tell_pin_witness(uuid)'::regprocedure,
  $a$where c.id = sid;$a$, $b$where c.id = sid and (p.docs_locked or sp.must_change);$b$);
select pg_temp.patch('app.pin_witness_named()'::regprocedure,
  $a$
               and sp.set_at > now() - interval '24 hours') then$a$, $b$) then$b$);
select pg_temp.patch('app.pin_witness_reset()'::regprocedure,
  $a$c.asked_at > now() - interval '24 hours';$a$, $b$(c.answer is null or c.asked_at > now() - interval '24 hours');$b$);

-- 2. a New start keeps the person's own certificates -----------------------------------------------------------------------
-- (safety training belongs to the employer: it follows only when the employer is the same)
select pg_temp.patch('public.rehire_person(uuid,uuid,date,uuid,boolean,uuid)'::regprocedure,
  $a$update app.doc_codes set person_id = nid where person_id = old_id;$a$,
  $b$update app.doc_codes set person_id = nid where person_id = old_id;
  insert into public.person_checks (person_id, item, done_on, expires_on, note, set_by)
  select nid, c.item, c.done_on, c.expires_on, c.note, c.set_by from public.person_checks c
   where c.person_id = old_id and (c.item in ('health_check', 'hygiene_minimum', 'work_permit', 'medical_fitness')
                                   or (c.item = 'safety_training' and emp is not distinct from o.employer_id))
  on conflict do nothing;$b$);
-- earlier New starts (current people only; repeated for a chain of them)
do $$ declare n integer; begin
  loop
    insert into public.person_checks (person_id, item, done_on, expires_on, note, set_by)
    select p.id, c.item, c.done_on, c.expires_on, c.note, c.set_by
      from public.people p join public.people o on o.id = p.previous_id join public.person_checks c on c.person_id = o.id
     where (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and (c.item in ('health_check', 'hygiene_minimum', 'work_permit', 'medical_fitness')
            or (c.item = 'safety_training' and p.employer_id is not distinct from o.employer_id))
    on conflict do nothing;
    get diagnostics n = row_count;
    exit when n = 0;
  end loop;
end $$;

commit;
