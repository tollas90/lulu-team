-- Fresh board round 18 fixes.
-- M  A code from group HR dies when someone else sets or resets that person's PIN or sign-in.
-- M  Acting managers: the "signs in with email, no code needed" exemption covers only a standing (no end date) manager
--    level given by someone other than the person closing or asking. A temporary sign-in issued by someone else locks like
--    a PIN set by someone else. A temporary level no longer deletes the PIN, and PIN sign-in works again when it ends.
--    Owners are told who made whom acting manager, until when.
-- M  A kitchen, bar or floor lead reads the note on their own lists' problems and records what was done; a critical
--    food-safety fix still needs a manager to confirm it.
-- L  Payslips in the app cannot be agreed to by whoever set the PIN.
-- (HR code slips, lead rota drafts, daily figures export, owner Today, Serbian: web app.)
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000180'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000180 is older than one already applied: running it again would undo later fixes';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'role_assignments' and column_name = 'granted_by') then
    raise exception 'Migration 20261216000180 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. a new PIN from someone else voids the codes not used yet ----------------------------------------------------------------
select pg_temp.patch('app.lock_docs_on_pin_set()'::regprocedure,
  $a$    update public.people set docs_locked = true, docs_ok_at = null where id = new.person_id;$a$,
  $b$    update public.people set docs_locked = true, docs_ok_at = null where id = new.person_id;
    delete from app.doc_codes where person_id = new.person_id;$b$);

-- 2. acting managers -------------------------------------------------------------------------------------------------------
-- who gave each level (the database fills it in; whatever the page sends is overwritten)
alter table public.role_assignments add column granted_by uuid;
update public.role_assignments ra set granted_by = (
  select a.actor from public.audit_log a
   where a.table_name = 'role_assignments' and a.row_id = ra.id::text and a.action in ('INSERT', 'UPDATE')
   order by a.at desc, a.id desc limit 1);

create function app.stamp_granted_by() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    new.granted_by := app.me();
  elsif (new.person_id, new.role, new.restaurant_id, new.valid_from, new.valid_until)
        is distinct from (old.person_id, old.role, old.restaurant_id, old.valid_from, old.valid_until) then
    new.granted_by := app.me();
  else
    new.granted_by := old.granted_by;
  end if;
  return new;
end $$;
revoke all on function app.stamp_granted_by() from public, anon, authenticated;
create trigger stamp_granted_by before insert or update on public.role_assignments for each row execute function app.stamp_granted_by();

-- a manager level with no end date, given today or earlier
create function app.standing_manager(pid uuid, asker uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.role_assignments ra
                  where ra.person_id = pid and ra.role <> 'staff' and ra.valid_until is null and app.role_live(ra)
                    and (asker is null or ra.granted_by is distinct from asker))
$$;
revoke all on function app.standing_manager(uuid, uuid) from public, anon, authenticated;

-- asker: the person who closed, asked for the extra hours or approved the leave
drop function app.pin_locked(uuid);
create function app.pin_locked(pid uuid, asker uuid default null) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people p where p.id = pid and p.docs_locked) and not app.standing_manager(pid, asker)
$$;
revoke all on function app.pin_locked(uuid, uuid) from public, anon, authenticated;

drop function app.need_own_pin();
create function app.need_own_pin(asker uuid default null) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.pin_locked(app.me(), asker) then
    raise exception 'Ask group HR for your code, enter it under My account, then confirm' using errcode = '42501';
  end if;
end $$;
revoke all on function app.need_own_pin(uuid) from public, anon, authenticated;

select pg_temp.patch('public.answer_close_signoff(uuid,boolean,text,text)'::regprocedure,
  $a$perform app.need_own_pin();$a$, $b$perform app.need_own_pin(s.named_by);$b$);
select pg_temp.patch('public.answer_extra_hours(uuid,boolean,text,numeric)'::regprocedure,
  $a$perform app.need_own_pin();$a$, $b$perform app.need_own_pin(x.asked_by);$b$);
select pg_temp.patch('public.confirm_leave_letter(uuid,text)'::regprocedure,
  $a$perform app.need_own_pin();$a$, $b$perform app.need_own_pin((select q.decided_by from public.requests q where q.id = l.request_id));$b$);
select pg_temp.patch('public.consent_payslips(text)'::regprocedure,
  $a$  if not app.check_my_pin(pin) then return false; end if;$a$,
  $b$  perform app.need_own_pin();
  if not app.check_my_pin(pin) then return false; end if;$b$);
select pg_temp.patch('public.close_locked_people(uuid,uuid[])'::regprocedure,
  $a$app.pin_locked(x)$a$, $b$app.pin_locked(x, app.me())$b$);

-- a temporary password made by someone else is as good as a PIN made by someone else
select pg_temp.patch('public.start_login_reset(uuid)'::regprocedure,
  $a$  insert into public.audit_log (actor, table_name, row_id, action, new_row)$a$,
  $b$  if not app.standing_manager(pid, null) then
    update public.people set docs_locked = true, docs_ok_at = null where id = pid;
    delete from app.doc_codes where person_id = pid;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)$b$);

-- only a standing level takes the PIN away; a temporary one leaves it for the day the cover ends
select pg_temp.patch('app.unlink_pin_account()'::regprocedure,
  $a$if new.role <> 'staff' then$a$, $b$if new.role <> 'staff' and new.valid_until is null then$b$);
select pg_temp.patch('public.pin_login(text,text,text,text)'::regprocedure,
  $a$if exists (select 1 from public.role_assignments where person_id = p.id and role <> 'staff') then$a$,
  $b$if exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff' and app.role_live(ra)) then$b$);
select pg_temp.patch('public.set_pin(uuid,text)'::regprocedure,
  $a$if exists (select 1 from public.role_assignments where person_id = pid and role <> 'staff') then$a$,
  $b$if exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)) then$b$);
-- someone whose sign-in got an email for the cover and who still has the PIN is a PIN person again
select pg_temp.patch('public.set_pin(uuid,text)'::regprocedure,
  $a$if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs') then$a$,
  $b$if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs')
     and not exists (select 1 from public.staff_pins sp where sp.person_id = pid) then$b$);

create function app.tell_acting_manager() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare nm text; who text; rn text; till text;
begin
  if new.role::text not in ('manager', 'gm', 'area_manager') or new.valid_until is null or auth.uid() is null
     or new.valid_until < (now() at time zone 'Europe/Belgrade')::date then return new; end if;
  if tg_op = 'UPDATE' and (new.person_id, new.role, new.restaurant_id, new.valid_until)
     is not distinct from (old.person_id, old.role, old.restaurant_id, old.valid_until) then return new; end if;
  select full_name into nm from public.people where id = new.person_id;
  who := coalesce((select full_name from public.people where id = app.me()), 'System');
  select name into rn from public.restaurants where id = new.restaurant_id;
  till := to_char(new.valid_until, 'DD.MM.YYYY');
  perform app.notify(x.person_id, 'acting_manager', new.id::text || ':' || new.valid_until,
      'Acting manager named', format('%s made %s acting manager at %s until %s.', who, nm, rn, till),
      'Postavljen zamenik menadžera', format('%s: %s je zamenik menadžera u restoranu %s do %s', who, nm, rn, till),
      '#/person?id=' || new.person_id)
    from (select distinct ra.person_id from public.role_assignments ra where ra.role = 'owner' and app.role_live(ra)) x;
  return new;
end $$;
revoke all on function app.tell_acting_manager() from public, anon, authenticated;
create trigger zz_tell_acting_manager after insert or update on public.role_assignments for each row execute function app.tell_acting_manager();

-- a manager signing in with email and the second step needs no PIN, also when one is still kept for after the cover
select pg_temp.patch('app.check_my_pin(text)'::regprocedure,
  $a$if sp is null then return app.strong_session(); end if;$a$,
  $b$if sp is null or (app.strong_session() and exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and ra.role <> 'staff' and app.role_live(ra)))
    then return app.strong_session(); end if;$b$);
-- two items in one alert read as two sentences
select pg_temp.patch('app.checklist_tell(uuid,uuid,jsonb,text)'::regprocedure,
  $a$body_en || ' Also: '$a$, $b$rtrim(body_en, '.') || '. Also: '$b$);
select pg_temp.patch('app.checklist_tell(uuid,uuid,jsonb,text)'::regprocedure,
  $a$body_sr || ' Takođe: '$a$, $b$rtrim(body_sr, '.') || '. Takođe: '$b$);

-- 3. the lead reads the note and records what was done ----------------------------------------------------------------------
select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure,
  $a$'detail', case when f.full_ then i.detail end,$a$,
  $b$'detail', case when f.full_ or app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item) then i.detail end,
    'can_close', app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item),$b$);
select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure,
  $a$'done_note', case when f.full_ or f.fix_ then i.done_note end,$a$,
  $b$'done_note', case when f.full_ or f.fix_ or app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item) then i.done_note end,$b$);
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$app.me() is null or not app.manages(i.restaurant_id) then$a$,
  $b$app.me() is null
     or not (app.manages(i.restaurant_id) or app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item)) then$b$);

commit;
