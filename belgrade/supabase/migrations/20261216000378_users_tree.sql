-- v246: the users tree of 25 Dec 2026 (Zsolt): head office = owner, group HR, corporate executive chef, admin; restaurant = manager, head chef,
-- sous chef, staff. Head chef and sous chef sign in like a manager and open the same. The corporate chef sees and changes every kitchen rota.
-- The admin is not an owner of a restaurant but for now sees everything: the owner level underneath, plus what only group HR opens.
-- Also the nine findings of review round 124.
alter table public.people add column app_admin boolean not null default false;
grant select (app_admin) on public.people to authenticated;
comment on column public.people.app_admin is 'Runs the app. For now sees all data (Zsolt, 25 Dec 2026). Only another admin gives or takes it';

create function app.is_admin() returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.strong_session() and app.is_owner() and exists (select 1 from public.people p where p.user_id = auth.uid() and p.app_admin)
$f$;
create function app.guard_app_admin() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if auth.uid() is not null and new.app_admin is distinct from (case when tg_op = 'UPDATE' then old.app_admin else false end)
     and not (app.is_admin() and new.id is distinct from app.me()) then
    raise exception 'Only another admin can change this' using errcode = '42501';
  end if;
  return new;
end $f$;
create trigger guard_app_admin before insert or update on public.people for each row execute function app.guard_app_admin();
-- who signs in with email, password and a 2-step code
create function app.email_login(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text <> 'staff' and app.role_live(ra))
      or exists (select 1 from public.people p where p.id = pid and (p.head_chef or p.sous_chef or p.group_chef))
$f$;
-- a chef's own clocked hours and days off, and those of the head chef, are for a manager; the head chef answers for the sous chefs
create function app.chef_may_judge(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce((select t.id <> m.id and not t.head_chef and (m.head_chef or not t.sous_chef) from public.people t, public.people m where t.id = pid and m.id = app.me()), false)
$f$;
revoke all on function app.is_admin(), app.guard_app_admin(), app.email_login(uuid), app.chef_may_judge(uuid) from public;

CREATE OR REPLACE FUNCTION app.is_hr_role()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
    where p.user_id = auth.uid() and ra.restaurant_id is null and ra.role::text = 'group_hr'
      and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and app.role_live(ra)) and app.strong_session() or app.is_admin()
$function$;

CREATE OR REPLACE FUNCTION app.chat_me()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p public.people;
begin
  select * into p from public.people where user_id = auth.uid();
  if p.id is null or p.is_system or p.end_date < (now() at time zone 'Europe/Belgrade')::date then raise exception 'You do not have access to messages' using errcode = '42501'; end if;
  if not app.strong_session() and app.email_login(p.id) then
    raise exception 'Sign in with your password and code first' using errcode = '42501'; end if;
  return p.id;
end $function$;

CREATE OR REPLACE FUNCTION app.check_my_pin(upin text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare sp record; tries int;
begin
  if app.me() is null then return false; end if;
  select * into sp from public.staff_pins where person_id = app.me() for update;
  if sp is null or (app.strong_session() and app.email_login(app.me()))
    then return app.strong_session(); end if;
  if sp.locked_until > now() then
    raise exception 'Too many wrong PINs. Try again in % minutes', greatest(1, ceil(extract(epoch from sp.locked_until - now()) / 60))::int using errcode = '42501';
  end if;
  if upin is null or crypt(upin, sp.pin_hash) <> sp.pin_hash then
    tries := case when sp.locked_until is not null then 0 else sp.failed end;
    update public.staff_pins set failed = tries + 1,
           locked_until = case when tries + 1 >= 5 then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = sp.person_id;
    return false;
  end if;
  update public.staff_pins set failed = 0 where person_id = sp.person_id;
  return true;
end $function$;

CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  -- people still working first; a leaver can sign in for 90 days after the last day (own documents and payslips)
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then
    select count(*) into n from public.people
     where restaurant_id = rid and end_date >= (now() at time zone 'Europe/Belgrade')::date - 90
       and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
       and app.norm_name(full_name) = app.norm_name(uname);
  end if;
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date - 90)
     and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname)
   order by (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) desc, end_date desc nulls first limit 1;
  if app.email_login(p.id) then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  if sp.must_change and sp.set_at < now() - interval '7 days' then
    return jsonb_build_object('status', 'expired');          -- a PIN set by someone else works for 7 days
  end if;
  if sp.must_change then
    if new_pin is null then
      update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
      return jsonb_build_object('status', 'choose_pin');
    end if;
    if new_pin !~ '^[0-9]{6}$' or new_pin = upin or new_pin ~ '^(\d)\1+$' or '0123456789012' like '%' || new_pin || '%'
       or '9876543210987' like '%' || new_pin || '%' or new_pin ~ '^(\d\d)\1\1$' or new_pin ~ '^(\d\d\d)\1$' then
      return jsonb_build_object('status', 'bad_new_pin');
    end if;
    update public.staff_pins set pin_hash = crypt(new_pin, gen_salt('bf', 8)), must_change = false where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid, 'pin_set_by', sp.set_by, 'pin_set_at', sp.set_at));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'left_on', case when p.end_date < (now() at time zone 'Europe/Belgrade')::date then p.end_date end,
                            'email', (select email from auth.users where id = p.user_id));
end $function$;

CREATE OR REPLACE FUNCTION public.set_pin(pid uuid, pin text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare rid uuid; uid uuid;
begin
  select restaurant_id, user_id into rid, uid from public.people where id = pid;
  if rid is null then raise exception 'No such person'; end if;
  if not (app.can(rid, 'rota_edit', 2) or app.can(rid, 'hr_records', 1)) then raise exception 'Only a manager can set a PIN'; end if;
  if app.email_login(pid) then
    raise exception 'Managers sign in with email, password and a second step, not a PIN';
  end if;
  if uid is not null and not exists (select 1 from auth.users where id = uid and email like 'staff-%@pin.lafayette.rs')
     and not exists (select 1 from public.staff_pins sp where sp.person_id = pid) then
    -- a manager who is back on the floor: HR gives a PIN, and their next sign-in is the PIN one again (round 62)
    if not app.can(rid, 'hr_records', 2) then
      raise exception 'Only HR can give a PIN to someone who was a manager' using errcode = '42501';
    end if;
    perform set_config('app.linking', 'on', true);
    update public.people set user_id = null where id = pid;
    perform set_config('app.linking', 'off', true);
  end if;
  if pin !~ '^[0-9]{6}$' then raise exception 'A PIN is 6 digits'; end if;
  if pin ~ '^(\d)\1+$' or '0123456789012' like '%' || pin || '%' or '9876543210987' like '%' || pin || '%'
     or pin ~ '^(\d\d)\1\1$' or pin ~ '^(\d\d\d)\1$' then
    raise exception 'That PIN is too easy to guess';
  end if;
  if uid is not null and not app.can(rid, 'hr_records', 2) then
    raise exception 'Only HR can reset the PIN of someone who already signs in' using errcode = '42501';
  end if;
  insert into public.staff_pins (person_id, pin_hash, must_change, failed, locked_until, set_at, set_by, is_reset)
  values (pid, crypt(pin, gen_salt('bf', 8)), true, 0, null, now(), app.me(), uid is not null)
  on conflict (person_id) do update
    set pin_hash = excluded.pin_hash, must_change = true, failed = 0, locked_until = null, lock_count = 0, set_at = now(), set_by = excluded.set_by, is_reset = excluded.is_reset;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'staff_pins', pid::text, case when uid is null then 'SET PIN' else 'RESET PIN' end,
          jsonb_build_object('person_id', pid, 'signed_in_before', uid is not null));
  -- a reset signs the person out everywhere, and the old phone gets no more notifications
  if uid is not null then delete from public.push_subscriptions where person_id = pid; end if;
  if uid is not null and to_regclass('auth.sessions') is not null then
    execute 'delete from auth.sessions where user_id = $1' using uid;
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.restaurant_setup()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case when app.strong_session() and (app.is_owner() or app.is_group_hr()) then (
    select coalesce(jsonb_object_agg(r.id, jsonb_build_object(
      'company', coalesce(c.pib is not null and c.mb is not null and coalesce(c.signatory_name, '') <> '', false),
      'team', t.n, 'no_pay', t.no_pay, 'no_contract', t.no_contract, 'no_pin', t.no_pin, 'no_dob', t.no_dob,
      'rota', exists (select 1 from public.rota_weeks w where w.restaurant_id = r.id and w.status in ('published', 'locked')),
      'closed', exists (select 1 from public.daily_closes d where d.restaurant_id = r.id))), '{}'::jsonb)
    from public.restaurants r left join public.companies c on c.id = r.company_id
    cross join lateral (
      select count(*)::int as n,
             count(*) filter (where not exists (select 1 from public.pay_rates x where x.person_id = p.id and x.status = 'approved'))::int as no_pay,
             count(*) filter (where (select count(*) from public.person_checks k where k.person_id = p.id and k.item in ('contract_signed', 'croso_registered') and k.done_on is not null) < 2)::int as no_contract,
             count(*) filter (where not exists (select 1 from public.staff_pins s where s.person_id = p.id)
                                and not app.email_login(p.id))::int as no_pin,
             count(*) filter (where p.date_of_birth is null and not coalesce(p.agency, false))::int as no_dob
        from public.people p where p.restaurant_id = r.id and not p.off_rota and not p.is_system and p.end_date is null) t
    where r.kind = 'restaurant') end
$function$;

CREATE OR REPLACE FUNCTION public.start_phone_reset(pid uuid, why text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record; who text; o uuid; r text := left(btrim(coalesce(why, '')), 200); k text := pid::text || ':' || extract(epoch from now())::bigint;
begin
  select * into p from public.people where id = pid;
  if p is null or not coalesce(app.is_owner() or app.is_group_hr() or app.owns(p.restaurant_id), false) or not app.may_reset_login(pid) then return false; end if;
  if p.end_date < (now() at time zone 'Europe/Belgrade')::date or p.user_id is null then return false; end if;
  if not app.email_login(pid) then return false; end if;
  if length(r) < 5 then raise exception 'Write the reason, for example: new phone' using errcode = '22023'; end if;
  who := (select full_name from public.people where id = app.me());
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER 2-STEP RESET', jsonb_build_object('restaurant_id', p.restaurant_id, 'reason', r));
  for o in select x from app.owner_ids(p.restaurant_id) x where x <> pid loop
    perform app.notify(o, 'login_reset', k, '2-step code taken off', format('%s took the old 2-step code off %s''s sign-in. Reason: %s', who, p.full_name, r),
      'Kod u 2 koraka uklonjen', format('%s uklanja stari kod u 2 koraka sa prijave: %s. Razlog: %s', who, p.full_name, r), '#/person?id=' || pid);
  end loop;
  perform app.notify(pid, 'login_reset', k, 'Your 2-step code was taken off', format('%s took it off (%s). You set up a new code at your next sign-in. If you did not ask for this, tell an owner now.', who, r),
    'Vaš kod u 2 koraka je uklonjen', format('Uklanja ga %s (%s). Novi kod podešavate pri sledećoj prijavi. Ako ovo niste tražili, odmah javite vlasniku.', who, r), '#/security');
  update public.dm_devices set gone_at = now() where person_id = pid and gone_at is null;
  return true;
end $function$;

-- the PIN of somebody who becomes a chef stops at once, as it does for a new manager
create function app.chef_unlink_pin() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  perform set_config('app.linking', 'on', true);
  update public.people set user_id = null where id = new.id and user_id in (select id from auth.users where email like '%@pin.lafayette.rs');
  perform set_config('app.linking', 'off', true);
  delete from public.staff_pins where person_id = new.id;
  return null;
end $f$;
revoke all on function app.chef_unlink_pin() from public;
create trigger zz_chef_unlink_pin after update of head_chef, sous_chef, group_chef on public.people for each row
  when ((new.head_chef or new.sous_chef or new.group_chef) and not (old.head_chef or old.sous_chef or old.group_chef)) execute function app.chef_unlink_pin();

CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; a manager ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  -- a head chef leads a kitchen; who stops leading it is no head chef any more
  if new.head_chef and not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.head_chef := false; end if;
  if new.head_chef or not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.sous_chef := false; end if;
  if auth.uid() is not null and ((new.head_chef and not (tg_op = 'UPDATE' and old.head_chef)) or (new.sous_chef and not (tg_op = 'UPDATE' and old.sous_chef)))
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who is head chef or sous chef' using errcode = '42501';
  end if;
  if auth.uid() is not null and (new.head_chef or new.sous_chef) and not (tg_op = 'UPDATE' and (old.head_chef or old.sous_chef)) and coalesce(btrim(new.email), '') = '' then
    raise exception 'Add an email first: managers sign in with email.' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;

-- the corporate chef works on one restaurant's kitchen at a time: kitchen_rota() says which
CREATE OR REPLACE FUNCTION app.lead_dept(OUT rid uuid, OUT dep uuid) RETURNS record LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $f$
  select y.rid, y.dep from (
    select p.restaurant_id as rid, p.lead_department as dep, 2 as o from public.people p
     where p.user_id = auth.uid() and p.lead_department is not null and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    union all
    select r.id, (select d.id from public.departments d where d.restaurant_id = r.id and d.name ~* app.dept_re('kitchen') order by d.sort_order, d.id limit 1), 1
      from public.restaurants r where r.id = nullif(current_setting('app.kitchen_rid', true), '')::uuid and r.kind = 'restaurant' and r.active and app.is_group_chef()) y
   where y.dep is not null order by y.o limit 1
$f$;

CREATE OR REPLACE FUNCTION app.plans_kitchen()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = (select app.me()) and (p.head_chef or p.sous_chef or p.group_chef)) and app.strong_session()
$function$;

CREATE OR REPLACE FUNCTION app.is_head_chef()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = (select app.me()) and (p.head_chef or p.sous_chef)) and app.strong_session()
$function$;

CREATE OR REPLACE FUNCTION app.lead_deps()
 RETURNS uuid[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(array_agg(d.id), '{}') from app.lead_dept() l join public.people me_ on me_.id = (select app.me())
    join public.departments d on d.restaurant_id = l.rid
     and (d.id = l.dep or ((me_.head_chef or me_.sous_chef or me_.group_chef) and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding'))))
$function$;

CREATE OR REPLACE FUNCTION app.lead_may_confirm(h hours)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select not h.lead_stretched and app.chef_may_judge(h.person_id) and coalesce(app.real_minutes(h.start_at, h.end_at) - h.break_min <= 720
    and app.real_minutes(h.start_at, h.end_at) - h.break_min <= 30 + (select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)
          from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work'), false)
$function$;

CREATE OR REPLACE FUNCTION app.chef_decides(r requests)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.is_head_chef() and r.kind in ('day_off', 'annual_leave', 'swap') and app.chef_may_judge(r.person_id) and (r.swap_person_id is null or app.chef_may_judge(r.swap_person_id)) and r.swap_person_id is distinct from app.me()
     and r.restaurant_id = (select l.rid from app.lead_dept() l) and app.person_rank(r.person_id) = 0
     and exists (select 1 from public.people p where p.id = r.person_id and p.department_id = any (app.lead_deps()))
     and (r.swap_person_id is null or exists (select 1 from public.people p where p.id = r.swap_person_id and p.department_id = any (app.lead_deps())))
$function$;

CREATE OR REPLACE FUNCTION app.chat_in(r chat_rooms, pid uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p public.people; rid uuid := r.restaurant_id;
begin
  select * into p from public.people where id = pid;
  if p.id is null or p.is_system or p.end_date < (now() at time zone 'Europe/Belgrade')::date then return false; end if;
  if rid is not null and exists (select 1 from public.restaurants x where x.id = rid and x.closed_on < (now() at time zone 'Europe/Belgrade')::date) then return false; end if;
  return coalesce(case r.kind
    when 'news' then app.works_at(pid, rid) or app.chat_top_at(pid, rid)
    when 'shift' then app.chat_works_today(pid, rid) or app.chat_lead(pid, rid)
    when 'menu' then app.works_at(pid, rid) or p.group_chef
    when 'kitchen' then (app.works_at(pid, rid) and app.chat_side(pid) = 'kitchen') or app.chat_lead(pid, rid) or p.group_chef
    when 'service' then (app.works_at(pid, rid) and app.chat_side(pid) = 'service') or app.chat_lead(pid, rid)
    when 'managers' then app.chat_lead(pid, rid) or ((p.head_chef or p.sous_chef) and p.restaurant_id = rid)
    when 'team' then app.works_at(pid, rid) and not exists (select 1 from public.chat_state s where s.room_id = r.id and s.person_id = pid and s.left_at is not null)
    when 'leaders' then app.chat_lead(pid, null) or p.head_chef or p.sous_chef or p.group_chef or app.chat_top(pid)
    when 'office' then app.chat_top(pid)
    when 'ask' then r.person_id = pid or app.chat_hr(pid)
    when 'group' then exists (select 1 from public.chat_members m where m.room_id = r.id and m.person_id = pid)
  end, false);
end $function$;

CREATE OR REPLACE FUNCTION public.dm_people()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'place', r.name, 'office', r.kind = 'head_office' or app.chat_top(p.id) or p.group_chef, 'ready', exists (select 1 from app.dm_live(p.id)),
      'role', case when p.app_admin then 'Admin' when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate executive chef' when app.chat_lead(p.id, null) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from public.people p join public.restaurants r on r.id = p.restaurant_id where app.dm_may(me_, p.id));
end $function$;

CREATE OR REPLACE FUNCTION public.chat_pick()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.chat_me();
begin
  if not app.chat_boss(me_) then raise exception 'You cannot make groups' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'place', r.name, 'side', case when app.chat_boss(p.id) then 'leaders' else coalesce(app.chat_side(p.id), 'service') end,
      'role', case when p.app_admin then 'Admin' when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate executive chef' when app.chat_lead(p.id, null) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id <> me_ and app.chat_may_add(me_, p.id));
end $function$;

CREATE OR REPLACE FUNCTION public.chat_members_of(p_room uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r public.chat_rooms := app.chat_room(p_room); me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'me', p.id = me_, 'photo', p.photo_path,
      'role', case when p.app_admin then 'Admin' when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate executive chef' when app.chat_lead(p.id, r.restaurant_id) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from app.chat_people(r) t(pid) join public.people p on p.id = t.pid);
end $function$;

CREATE OR REPLACE FUNCTION public.whoami()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'lead_department', (select d.name from public.departments d where d.id = p.lead_department and d.restaurant_id = p.restaurant_id),
    'head_chef', app.is_head_chef(), 'sous_chef', app.is_head_chef() and p.sous_chef, 'admin', app.is_admin(), 'by_email', app.email_login(p.id), 'group_chef', app.is_group_chef(),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(), 'hr_role', app.is_hr_role(),
    'privacy_seen', p.privacy_seen_at is not null and coalesce(p.privacy_wording, 1) >= app.privacy_wording_now(),
    'agency', p.agency,
    'kitchen', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and d.name ~* 'kitchen|kuhinj|pastry|poslast'),
    'kitchen_lists', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and (d.name ~* 'kitchen|kuhinj|pastry|poslast' or d.name ~* app.dept_re('stewarding'))),
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'law_at', coalesce((select jsonb_object_agg(y.rid, y.o) from (select o.restaurant_id as rid, jsonb_object_agg(o.key, o.is_on) as o from public.law_overrides o
       where app.is_group_hr() or app.is_member(o.restaurant_id) group by 1) y), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme,
                                          'closed', coalesce(r.closed_on < (now() at time zone 'Europe/Belgrade')::date, false)) order by r.kind desc, r.name)
      from public.restaurants r where (r.active or (r.closed_on is not null and app.is_group_hr())) and (app.is_member(r.id) or (r.active and app.is_group_chef()))), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$function$;

CREATE OR REPLACE FUNCTION public.lead_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; w0 date := week - (extract(isodow from week)::int - 1);
begin
  select * into l from app.lead_dept();
  if l.dep is null then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  return jsonb_build_object('restaurant_id', l.rid, 'department', (select name from public.departments where id = l.dep), 'week', w0,
    'status', (select case when w.status = 'draft' and w.kitchen_published_at is not null and app.plans_kitchen() then 'published' else w.status end
                 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0),
    'kitchen_only', coalesce((select w.status = 'draft' and w.kitchen_published_at is not null from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0), false),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'dept', (select d.name from public.departments d where d.id = p.department_id), 'manager', app.person_rank(p.id) > 0) order by p.full_name), '[]'::jsonb)
                 from public.people p where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system
                  and (p.end_date is null or p.end_date >= w0)),
    'warnings', app.lead_warnings(l.rid, l.dep, w0),
    'missing', (select coalesce(jsonb_object_agg(p.id, m.miss), '{}'::jsonb) from public.people p
                  cross join lateral (select app.skill_missing(l.rid, p.job_title, p.department_id, p.id) as miss) m
                 where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and not p.off_rota and not p.is_system and m.miss is not null),
    'gaps', app.lead_gaps(l.rid, l.dep, w0),
    -- dates and a plain kind only: sickness and maternity show as "away"
    'away', (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'from', q.start_date, 'to', q.end_date, 'pending', q.status = 'pending',
                      'what', case when q.kind = 'day_off' then 'day off' when q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave') then 'leave' else 'away' end)
                      order by q.start_date), '[]'::jsonb)
               from public.requests q join public.people p on p.id = q.person_id
              where p.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and q.kind <> 'swap' and q.status in ('pending', 'approved')
                and q.start_date <= w0 + 6 and q.end_date >= w0),
    'week_hours', (select coalesce(jsonb_object_agg(y.person_id, y.h), '{}'::jsonb) from (
        select s.person_id, round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60, 1) as h
          from public.shifts s join public.people p on p.id = s.person_id
         where p.department_id = any (app.lead_deps()) and p.restaurant_id = l.rid and s.kind = 'work' and s.work_date between w0 and w0 + 6 group by s.person_id) y),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'person_id', s.person_id, 'day', s.work_date, 'kind', s.kind,
                        'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'), 'break_min', s.break_min) order by s.start_at), '[]'::jsonb)
                 from public.shifts s join public.people p on p.id = s.person_id
                where s.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and s.work_date between w0 and w0 + 6),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person_id', h.person_id, 'name', p.full_name, 'day', h.work_date,
                       'start', to_char(h.start_at, 'HH24:MI'), 'end', to_char(h.end_at, 'HH24:MI'), 'break_min', h.break_min, 'clocked', h.clock_out is not null,
                       'late', case when h.clock_in > h.rota_start + interval '5 minutes' then app.real_minutes(h.rota_start, h.clock_in) end,
                       'early', case when h.clock_out < (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start) - interval '10 minutes'
                                    then app.real_minutes(h.clock_out, (select max(s.end_at) from public.shifts s where s.person_id = h.person_id and s.restaurant_id = h.restaurant_id and s.work_date = h.work_date and s.kind = 'work' and s.start_at = h.rota_start)) end,
                       'confirmed', h.confirmed_by is not null,
                       'can', app.is_head_chef() and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and h.person_id <> app.me()
                              and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date) and app.lead_may_confirm(h)) order by h.work_date, p.full_name), '[]'::jsonb)
                from public.hours h join public.people p on p.id = h.person_id
               where h.restaurant_id = l.rid and p.department_id = any (app.lead_deps()) and h.work_date between w0 and w0 + 6 and not app.is_group_chef()));
end $function$;

create function public.kitchen_rota(p_rid uuid, p_do text, p jsonb) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare res jsonb := '{}'; w0 date; who text; rn text; c record;
begin
  if not app.is_group_chef() or not exists (select 1 from public.restaurants r where r.id = p_rid and r.kind = 'restaurant' and r.active) then
    raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  perform set_config('app.kitchen_rid', p_rid::text, true);
  if (select l.rid from app.lead_dept() l) is distinct from p_rid then raise exception 'This restaurant has no kitchen department' using errcode = '22023'; end if;
  w0 := coalesce(p ->> 'week', p ->> 'p_day')::date; w0 := w0 - (extract(isodow from w0)::int - 1);
  case p_do
    when 'lead_week' then res := public.lead_week(w0);
    when 'lead_save_shift' then
      perform public.lead_save_shift((p ->> 'p_pid')::uuid, (p ->> 'p_day')::date, (p ->> 'p_start')::time, (p ->> 'p_end')::time, coalesce((p ->> 'p_break')::int, 0));
    when 'lead_copy_week' then res := public.lead_copy_week(w0);
    when 'lead_publish_week' then res := public.lead_publish_week(w0);
    else raise exception 'Unknown' using errcode = '22023';
  end case;
  -- the chefs and managers of that kitchen hear of a published rota that head office changed, once a day for each week
  if p_do in ('lead_save_shift', 'lead_publish_week') and exists (select 1 from public.rota_weeks w where w.restaurant_id = p_rid and w.week_start = w0 and (w.status = 'published' or w.kitchen_published_at is not null)) then
    select full_name into who from public.people where id = app.me(); select name into rn from public.restaurants where id = p_rid;
    for c in select x.id from public.people x where x.restaurant_id = p_rid and (x.head_chef or x.sous_chef) and (x.end_date is null or x.end_date >= app.business_day())
             union select ra.person_id from public.role_assignments ra where p_do = 'lead_save_shift' and ra.restaurant_id = p_rid and ra.role::text = 'gm' and app.role_live(ra) loop
      perform app.notify(c.id, 'kitchen_rota', p_rid::text || ':' || w0 || ':' || p_do || ':' || app.business_day(),
        case when p_do = 'lead_publish_week' then 'The kitchen rota is published' else 'The kitchen rota was changed' end,
        format('%s, week of %s, by %s (corporate executive chef).', rn, to_char(w0, 'DD.MM.'), who),
        case when p_do = 'lead_publish_week' then 'Raspored kuhinje je objavljen' else 'Raspored kuhinje je izmenjen' end,
        format('%s, nedelja od %s, %s (korporativni izvršni šef kuhinje).', rn, to_char(w0, 'DD.MM.'), who),
        case when exists (select 1 from public.people y where y.id = c.id and (y.head_chef or y.sous_chef)) then '#/lead?w=' || w0 else '#/rota?r=' || p_rid || '&w=' || w0 end);
    end loop;
  end if;
  perform set_config('app.kitchen_rid', '', true);
  return res;
end $f$;
revoke all on function public.kitchen_rota(uuid, text, jsonb) from public, anon;
grant execute on function public.kitchen_rota(uuid, text, jsonb) to authenticated;

-- who opens and changes a contract: group HR and the owners. Managers see only the dates it ends.
create function app.sees_contract(rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as
$f$ select app.is_group_hr() or app.is_owner() or app.owns(rid) $f$;
revoke all on function app.sees_contract(uuid) from public, anon;
grant execute on function app.sees_contract(uuid) to authenticated;
drop policy contract_terms_read on public.contract_terms;
create policy contract_terms_read on public.contract_terms for select using (app.sees_contract((select p.restaurant_id from public.people p where p.id = contract_terms.person_id)));

CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can add an email address' using errcode = '42501';
    end if;
    new.user_id := null;
    -- a manager adds the person; group HR puts the contract in
    if not app.sees_contract(new.restaurant_id) then
      new.contract_type := 'indefinite'; new.contract_end := null; new.probation_end := null; new.employment_type := 'employee'; new.week_hours := null; new.annual_leave_days := null;
    end if;
    return new;
  end if;
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if old.id = app.me() and not app.is_owner()
     and row(new.restaurant_id, new.department_id, new.full_name, new.employment_type, new.start_date, new.end_date,
             new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth, new.no_nights_until, new.job_title)
         is distinct from
         row(old.restaurant_id, old.department_id, old.full_name, old.employment_type, old.start_date, old.end_date,
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title)
     or (old.id = app.me() and not app.is_owner() and (new.work_days is distinct from old.work_days or new.week_hours is distinct from old.week_hours)) then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.end_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.no_nights_until, new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.end_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.no_nights_until, old.employment_type, old.work_days) then
    raise exception 'Start date, last day, leave days, contract, date of birth and working days are changed by HR' using errcode = '42501';
  end if;
  if not app.sees_contract(old.restaurant_id)
     and row(new.contract_type, new.contract_end, new.probation_end, new.employment_type, new.week_hours, new.work_days, new.annual_leave_days, new.employer_id)
         is distinct from
         row(old.contract_type, old.contract_end, old.probation_end, old.employment_type, old.week_hours, old.work_days, old.annual_leave_days, old.employer_id) then
    raise exception 'The contract, its hours, working days and leave days are changed by group HR' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me()
       and not exists (select 1 from auth.users u where u.id = old.user_id and u.email like 'staff-%@pin.lafayette.rs') then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.audit_repeats(p_rid uuid)
 RETURNS TABLE(fix_id uuid, times integer, before jsonb, may text[])
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with f as (select x.*, app.audit_base_key(t.key) as base from public.audit_fixes x join public.form_entries e on e.id = x.entry_id join public.form_templates t on t.id = e.template_id
              where x.restaurant_id = p_rid and x.status <> 'cancelled' and x.created_at > now() - interval '180 days'),
  o as (select f.*, (select count(*)::int from f g where g.base = f.base and g.item_id = f.item_id and g.created_at <= f.created_at) as times,
               (select jsonb_agg(l order by l ->> 'at') from f g, jsonb_array_elements(g.lasting) l where g.base = f.base and g.item_id = f.item_id and g.created_at < f.created_at) as before
          from f where f.status in ('open', 'verify'))
  select o.id, o.times, o.before,
         array_remove(array[
           case when case when app.chef_audit(o.base) and app.group_chef_id() is not null then app.ac_group() or app.is_group_chef() else app.can(p_rid, 'hr_records', 2) end then 'checklist' end,
           case when app.task_level(app.me(), p_rid) in (2, 3) or (app.is_head_chef() and app.runs_kitchen_fix(o.entry_id, p_rid)) then 'weekly' end,
           case when app.manages(p_rid) or app.is_group_hr() or app.is_owner() or app.runs_kitchen_fix(o.entry_id, p_rid) then 'reread' end,
           case when app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid) then 'repair' end], null)
    from o where o.times >= 3 and app.me() is not null and app.strong_session()
     and (app.audit_manages(p_rid) or app.is_group_hr() or app.runs_kitchen_fix(o.entry_id, p_rid))
$function$;

CREATE OR REPLACE FUNCTION public.save_task_template(t jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  tid uuid := app.try_uuid(t ->> 'id'); rid uuid := app.try_uuid(t ->> 'restaurant_id'); ru text := t ->> 'rule'; sc text := t ->> 'sched';
  pid uuid := app.try_uuid(t ->> 'person_id'); days smallint[]; md int := nullif(t ->> 'month_day', '')::int; ti text := btrim(coalesce(t ->> 'title', ''));
begin
  if tid is not null then select restaurant_id into rid from public.task_templates where id = tid; end if;
  if rid is null or (coalesce(app.task_level(app.me(), rid), 0) not in (2, 3)
     -- a head chef sets one from a corrective action of the kitchen (audit_lasting)
     and not (tid is null and ru = 'head_chef' and current_setting('app.lasting', true) = 'on' and app.is_head_chef() and rid = (select l.rid from app.lead_dept() l))) then raise exception 'Only a manager sets recurring tasks' using errcode = '42501'; end if;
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
end $function$;

CREATE OR REPLACE FUNCTION public.audit_lasting(p_fix uuid, p_kind text, p_where text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare a public.audit_fixes; k text; items jsonb; sr text; what text;
begin
  select * into a from public.audit_fixes where id = p_fix for update;
  select t.key into k from public.form_entries e join public.form_templates t on t.id = e.template_id where e.id = a.entry_id;
  if a.id is null or a.status in ('done', 'cancelled') or p_kind is null
     or not exists (select 1 from public.audit_repeats(a.restaurant_id) r where r.fix_id = p_fix and p_kind = any (r.may)) then
    raise exception 'You cannot change this fix' using errcode = '42501';
  end if;
  sr := coalesce(nullif(a.label_sr, ''), a.label);
  if p_kind = 'checklist' then
    if (p_where like 'kitchen%') is distinct from app.chef_audit(k) then raise exception 'Choose a checklist' using errcode = '22023'; end if;
    select fields into items from public.form_templates where kind = 'checklist' and restaurant_id = a.restaurant_id and key = app.check_key(p_where, a.restaurant_id);
    if items is null then raise exception 'This checklist is not set up for this restaurant' using errcode = '22023'; end if;
    if exists (select 1 from jsonb_array_elements(items) i where i ->> 'label' = left(a.label, 200)) then raise exception 'This line is on the checklist already' using errcode = '22023'; end if;
    perform public.set_checklist_items(a.restaurant_id, p_where, items || jsonb_build_object('type', 'yesno', 'label', left(a.label, 200), 'label_sr', left(sr, 200)));
    what := p_where;
  elsif p_kind = 'weekly' then
    if p_where !~ '^[1-7]$' then raise exception 'Choose when it repeats' using errcode = '22023'; end if;
    perform set_config('app.lasting', 'on', true);
    perform public.save_task_template(jsonb_build_object('restaurant_id', a.restaurant_id, 'title', left('Check: ' || a.label, 120), 'title_sr', left('Proveri: ' || sr, 120),
      'rule', case when app.chef_audit(k) then 'head_chef' when app.audit_base_key(k) = 'audit_bar' then 'bar_lead' else 'mod' end,
      'dept', case when app.chef_audit(k) then 'kitchen' when app.audit_base_key(k) = 'audit_bar' then 'bar' else 'floor' end,
      'sched', 'weekly', 'weekdays', jsonb_build_array(p_where::int), 'needs_photo', true));
    perform set_config('app.lasting', 'off', true);
    what := p_where;
  end if;
  update public.audit_fixes set lasting = coalesce(lasting, '[]'::jsonb) || jsonb_build_object('kind', p_kind, 'what', what, 'at', now(), 'by', (select full_name from public.people where id = app.me())) where id = p_fix;
end $function$;

CREATE OR REPLACE FUNCTION public.ask_sop_reread(p_sop uuid, p_person uuid, p_fix uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops; rid uuid; t public.tasks;
begin
  select restaurant_id into rid from public.audit_fixes where id = p_fix;
  if rid is null or app.me() is null or not (app.manages(rid) or app.is_group_hr() or app.is_owner() or app.runs_kitchen_fix((select f.entry_id from public.audit_fixes f where f.id = p_fix), rid)
      -- the person who did the audit, also when they came from another restaurant
      or exists (select 1 from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where f.id = p_fix and e.filled_by = app.me())) then
    raise exception 'Only a manager can ask for this' using errcode = '42501';
  end if;
  select * into x from public.sops where id = p_sop;
  if x.id is null or x.status <> 'published' or (x.restaurant_ids is not null and not rid = any (x.restaurant_ids)) then
    raise exception 'Choose a procedure of this restaurant' using errcode = '22023';
  end if;
  if app.task_level(p_person, rid) is null or not app.takes_part(p_person) then raise exception 'Choose someone who works here' using errcode = '22023'; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'training', 'sop:' || p_sop || ':' || p_person || ':re:' || p_fix, left('Read SOP: ' || x.title, 160),
          left('Pročitaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160), '#/academy/sop?id=' || p_sop, p_person, app.me(), app.task_today() + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null,
    created_by = excluded.created_by, due_on = excluded.due_on
  returning * into t;
  perform app.task_log(t.id, 'created', p_person);
  perform app.task_tell(p_person, t, 'Please read this again', 'Molimo te da ovo ponovo pročitaš');
  return t.id;
end $function$;

CREATE OR REPLACE FUNCTION app.cup_calc(q0 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with q as (select q0 as a, (q0 + interval '3 months')::date - 1 as b),
  span as (select a, b, least(b, app.task_today()) as upto from q),
  ppl as (
    select p.id, p.restaurant_id, p.department_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active and r.kind = 'restaurant', span
     where not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= span.upto) and (p.start_date is null or p.start_date <= span.upto)
       and 2 * (select coalesce(sum(least(x.end_date, span.upto) - greatest(x.start_date, span.a) + 1), 0) from public.requests x
                 where x.person_id = p.id and x.status = 'approved' and x.kind <> 'swap' and x.start_date <= span.upto and x.end_date >= span.a) <= span.upto - span.a + 1),
  xp as (select l.person_id, sum(l.xp) as xp from public.xp_ledger l, q where l.source <> 'loyalty' and (l.at at time zone 'Europe/Belgrade')::date between q.a and q.b group by l.person_id),
  items as (
    select p.restaurant_id, exists (select 1 from public.sop_reads sr where sr.sop_id = s.id and sr.person_id = a.person_id and sr.version >= s.required_version) as done
      from public.sops s cross join lateral app.sop_audience(s) a join ppl p on p.id = a.person_id where s.status = 'published'
    union all
    select p.restaurant_id, app.item_done(i.t, i.id, p.id) from ppl p cross join lateral app.path_items(p.id) i where i.t <> 'sop'),
  tr as (select restaurant_id, round(100.0 * count(*) filter (where done) / count(*), 1) as pct from items group by restaurant_id),
  au as (select e.restaurant_id, round(avg(case when e.crit_fail then 0 else e.score end), 1) as score from public.form_entries e, q
          where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and e.independent and not e.is_short and (not e.low_coverage or e.crit_fail)
            and (e.filled_at at time zone 'Europe/Belgrade')::date between q.a and q.b group by e.restaurant_id),
  per as (select p.restaurant_id, count(*) as people, round(avg(coalesce(xp.xp, 0)), 1) as xp_avg from ppl p left join xp on xp.person_id = p.id group by p.restaurant_id),
  part as (select per.restaurant_id, per.people, per.xp_avg, au.score as audit, tr.pct as training,
             case when max(per.xp_avg) over () > 0 then round(100.0 * per.xp_avg / max(per.xp_avg) over (), 1) else 0 end as xp_part
             from per left join au using (restaurant_id) left join tr using (restaurant_id)),
  res as (select part.*, r.name, app.cup_index(xp_part, audit, training) as idx,
                 case when part.people < 5 then 'people' when audit is null then 'audit' when training is null then 'training' end as why
            from part join public.restaurants r on r.id = part.restaurant_id),
  dep as (select lower(btrim(d.name)) as k, min(d.name) as department, p.restaurant_id, avg(coalesce(xp.xp, 0)) as a
            from ppl p join public.departments d on d.id = p.department_id left join xp on xp.person_id = p.id
           group by lower(btrim(d.name)), p.restaurant_id having count(*) >= 3),
  lead as (select distinct on (k) k, department, restaurant_id from dep where a > 0 order by k, a desc, restaurant_id)
  select jsonb_build_object(
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', restaurant_id, 'name', name, 'idx', idx, 'xp_avg', xp_avg, 'xp_part', xp_part, 'audit', audit,
                      'training', training, 'people', people, 'why', why) order by (why is null) desc, idx desc, name), '[]'::jsonb) from res),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('department', l.department, 'restaurant', r.name) order by l.department), '[]'::jsonb)
                from lead l join public.restaurants r on r.id = l.restaurant_id))
$function$;

CREATE OR REPLACE FUNCTION app.my_data_of(pid uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'exported_at', now(),
    'private_messages', (select coalesce(jsonb_agg(jsonb_build_object('at', dm.created_at, 'with', op.full_name, 'from_me', dm.by_id = pid, 'files', (select cardinality(k.paths) from public.chat_files k where k.message_id = dm.id)) order by dm.created_at), '[]')
                 from public.dm_messages dm join public.dm_pairs dp on dp.id = dm.pair_id join public.people op on op.id = case when dp.a_id = pid then dp.b_id else dp.a_id end where pid in (dp.a_id, dp.b_id)),
    'messages', (select coalesce(jsonb_agg(jsonb_build_object('at', cm.created_at, 'group', app.chat_name(cr, false), 'text', cm.body, 'files', (select jsonb_agg(x.f) from public.chat_files k, jsonb_array_elements(k.files) x(f) where k.message_id = cm.id)) order by cm.created_at), '[]')
                 from public.chat_messages cm join public.chat_rooms cr on cr.id = cm.room_id where (cm.by_id = pid or (cr.kind = 'ask' and cr.person_id = pid)) and cm.kind = 'msg' and cm.deleted_at is null),
    'person', (select to_jsonb(p) - 'user_id' from public.people p where p.id = pid),
    'access', (select coalesce(jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant', r.name)), '[]') from public.role_assignments ra
               left join public.restaurants r on r.id = ra.restaurant_id where ra.person_id = pid),
    'pay_rates', (select coalesce(jsonb_agg(to_jsonb(x) - 'set_by' order by x.effective_from), '[]') from public.pay_rates x where x.person_id = pid),
    'pay_items', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'amount', c.amount, 'date', c.effective_date, 'status', c.status, 'note', c.note) order by c.effective_date), '[]')
                  from public.pay_changes c where c.person_id = pid),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('day', s.work_date, 'kind', s.kind, 'start', s.start_at, 'end', s.end_at, 'break_min', s.break_min) order by s.work_date), '[]')
               from public.shifts s where s.person_id = pid),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('day', h.work_date, 'start', h.start_at, 'end', h.end_at, 'break_min', h.break_min, 'confirmed', h.confirmed_by is not null) order by h.work_date), '[]')
              from public.hours h where h.person_id = pid),
    'clock', (select coalesce(jsonb_agg(jsonb_build_object('day', c.work_date, 'in', c.in_at, 'out', c.out_at, 'distance_m', c.in_distance_m) order by c.in_at), '[]')
              from public.clock_entries c where c.person_id = pid),
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('kind', q.kind, 'from', q.start_date, 'to', q.end_date, 'status', q.status, 'note', coalesce(q.note, (select n.note from public.request_notes n where n.request_id = q.id)), 'reason', coalesce((select 'Religious holiday: ' || f.holiday from public.request_faith f where f.request_id = q.id), q.reason)) order by q.start_date), '[]')
                 from public.requests q where q.person_id = pid),
    'checks', (select coalesce(jsonb_agg(jsonb_build_object('item', c.item, 'done_on', c.done_on, 'expires_on', c.expires_on)), '[]')
               from public.person_checks c where c.person_id = pid))
  where pid is not null
$function$;

CREATE OR REPLACE FUNCTION app.person_data_more(pid uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'app', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'contract_terms', (select coalesce(jsonb_agg(to_jsonb(x) - 'changed_by' order by x.changed_at), '[]') from public.contract_terms x where x.person_id = pid),
    'leave_balances', (select coalesce(jsonb_agg(to_jsonb(x) - 'set_by'), '[]') from public.leave_balances x where x.person_id = pid),
    'work_places', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.person_homes x where x.person_id = pid),
    'corrective_actions', (select coalesce(jsonb_agg(jsonb_build_object('at', f.created_at, 'what', f.label, 'due', f.due_at, 'status', f.status, 'note', f.fix_note, 'assigned_to_them', f.assignee = pid,
                             'done_by_them', coalesce(f.fixed_by = pid, false), 'checked_by_them', coalesce(f.verified_by = pid, false), 'photo', f.fix_photo) order by f.created_at), '[]')
                           from public.audit_fixes f where pid in (f.assignee, f.fixed_by, f.verified_by)),
    'audits_and_checklists_done', (select coalesce(jsonb_agg(jsonb_build_object('at', e.created_at, 'kind', e.kind, 'title', t.title, 'status', e.status, 'score', e.score) order by e.created_at), '[]')
                  from public.form_entries e join public.form_templates t on t.id = e.template_id
                 where e.kind <> 'hr' and e.person_id is null and pid in (e.filled_by, e.started_by, e.corrected_by)),
    'may_audit', (select coalesce(jsonb_agg(to_jsonb(x) - 'granted_by'), '[]') from public.audit_auditors x where x.person_id = pid),
    'incidents', (select coalesce(jsonb_agg(case when i.created_by = pid then
                             jsonb_build_object('at', i.created_at, 'kind', i.kind, 'title', i.title, 'detail', i.detail, 'injury', i.injury, 'photo', i.photo,
                               'reported_by_them', true, 'closed_by_them', coalesce(i.closed_by = pid, false),
                               'closing_note', case when i.closed_by = pid then i.closed_note end)
                           else jsonb_strip_nulls(jsonb_build_object('at', i.created_at, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
                               'category', i.category,
                               'named_in_it', coalesce(i.title ilike '%' || p.full_name || '%' or i.detail ilike '%' || p.full_name || '%' or i.closed_note ilike '%' || p.full_name || '%', false),
                               'closed_by_them', coalesce(i.closed_by = pid, false), 'closing_note', case when i.closed_by = pid then i.closed_note end)) end
                           order by i.created_at), '[]')
                  from public.ops_issues i, public.people p where p.id = pid and (i.created_by = pid or i.closed_by = pid
                       or (length(p.full_name) >= 5 and (i.title ilike '%' || p.full_name || '%' or i.detail ilike '%' || p.full_name || '%' or i.closed_note ilike '%' || p.full_name || '%')))),
    'closes', (select coalesce(jsonb_agg(jsonb_build_object('day', c.business_date, 'closed_by_them', c.closed_by = pid, 'witness', coalesce(c.witness_id = pid, false),
                             'approved_voids', coalesce(c.void_approver_id = pid, false), 'approved_paid_outs', coalesce(c.paid_out_approver_id = pid, false)) order by c.business_date), '[]')
                  from public.daily_closes c where pid in (c.closed_by, c.witness_id, c.void_approver_id, c.paid_out_approver_id, c.edit_approver_id, c.edited_by, c.slip_checked_by)),
    'close_confirmations', (select coalesce(jsonb_agg(to_jsonb(x) order by x.asked_at), '[]') from public.close_signoffs x where x.person_id = pid),
    'hours_fix_requests', (select coalesce(jsonb_agg(to_jsonb(x) order by x.work_date), '[]') from public.hour_fix_requests x where x.person_id = pid),
    'extra_hours', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.extra_hours x where x.person_id = pid),
    'hours_removed', (select coalesce(jsonb_agg(to_jsonb(x) - 'deleted_by'), '[]') from public.hours_deletions x where x.person_id = pid),
    'payroll_corrections', (select coalesce(jsonb_agg(to_jsonb(x) - 'done_by'), '[]') from public.payroll_fix_log x where x.person_id = pid),
    'payroll_adjustments', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.payroll_adjustments_sent x where x.person_id = pid),
    'open_shifts', (select coalesce(jsonb_agg(jsonb_build_object('day', o.work_date, 'given_up', coalesce(o.from_person = pid, false), 'taken', coalesce(o.filled_by = pid, false), 'reason', case when o.from_person = pid then o.reason end)), '[]')
                  from public.open_shifts o where pid in (o.from_person, o.filled_by)),
    'cover_asks', (select coalesce(jsonb_agg(to_jsonb(x) - 'asked_by' - 'answered_by'), '[]') from public.borrow_asks x where x.person_id = pid),
    'rota_groups', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.rota_group_members x where x.person_id = pid),
    'calendar_notes_written', (select coalesce(jsonb_agg(jsonb_build_object('day', n.day, 'title', n.title, 'detail', n.detail)), '[]') from public.rota_notes n where n.created_by = pid),
    'surveys_answered', (select coalesce(jsonb_agg(x.survey_id), '[]') from public.survey_done x where x.person_id = pid),
    'clock_photo_notice', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.photo_notices x where x.person_id = pid),
    'phone_notifications', (select coalesce(jsonb_agg(to_jsonb(x) - 'p256dh' - 'auth' - 'endpoint'), '[]') from public.push_subscriptions x where x.person_id = pid),
    'academy', app.academy_data_of(pid),
    'recognition', app.recog_data_of(pid),
    'tasks', app.task_data_of(pid),
    'pin', (select jsonb_build_object('set_at', s.set_at) from public.staff_pins s where s.person_id = pid),
    'files_opened_by_them', (select coalesce(jsonb_agg(jsonb_build_object('at', o.opened_at, 'kind', o.bucket)), '[]') from public.photo_opens o where o.reader_id = pid),
    'files', (select coalesce(jsonb_agg(f), '[]') from (
                select jsonb_build_object('kind', 'clock photo', 'path', c.in_photo) as f from public.clock_entries c where c.person_id = pid and c.in_photo is not null
                union all select jsonb_build_object('kind', 'doctor note', 'path', q.doctor_note_file) from public.requests q where q.person_id = pid and q.doctor_note_file is not null
                union all select jsonb_build_object('kind', 'document', 'path', d.file_path) from public.hr_documents d where d.person_id = pid and d.removed_at is null
                union all select jsonb_build_object('kind', 'message file', 'path', u) from public.chat_files k, unnest(k.paths) u where k.by_id = pid and not k.private
                union all select jsonb_build_object('kind', 'incident photo', 'path', i.photo) from public.ops_issues i where i.created_by = pid and i.photo is not null) y))
$function$;

CREATE OR REPLACE FUNCTION app.budget_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid := coalesce(new.restaurant_id, old.restaurant_id); m date := coalesce(new.month, old.month); rn text; a text; b text; x text; y text;
begin
  if auth.uid() is null or app.owns(rid) then return null; end if;
  if tg_op = 'UPDATE' and row(new.sales_budget, new.labour_target_pct) is not distinct from row(old.sales_budget, old.labour_target_pct) then return null; end if;
  select name into rn from public.restaurants where id = rid;
  if rn is null then return null; end if;
  a := coalesce(round(old.sales_budget)::text, '-'); b := coalesce(round(new.sales_budget)::text, '-');
  x := coalesce(old.labour_target_pct::text || '%', '-'); y := coalesce(new.labour_target_pct::text || '%', '-');
  perform app.tell_owners('budget_changed', format('%s:%s:%s:%s', rid, m, b, y), 'Budget changed',
    format('%s, %s: sales budget %s to %s RSD, labour target %s to %s.', rn, to_char(m, 'MM.YYYY'), a, b, x, y),
    'Budžet je izmenjen',
    format('%s, %s: budžet prodaje sa %s na %s RSD, cilj za trošak rada sa %s na %s.', rn, to_char(m, 'MM.YYYY.'), a, b, x, y),
    '#/budget?r=' || rid);
  return null;
end $function$;

update public.notifications set url = replace(url, '#/people?r=', '#/budget?r=') where kind = 'budget_changed' and url like '#/people?r=%';
-- five questions said the opposite in Serbian: "Da" must mean good in both languages
do $f$
declare a text[]; begin
  foreach a slice 1 in array array[
    ['Zaostale kašičice u namirnicama', 'Nema zaostalih kašičica u namirnicama'],
    ['Držanje transportnih ambalaža na radnoj površini', 'Transportna ambalaža se ne drži na radnoj površini'],
    ['Roba na podu', 'Nema robe na podu'], ['Goods on the floor', 'No goods on the floor']] loop
    update public.form_templates set fields = replace(fields::text, to_jsonb(a[1])::text, to_jsonb(a[2])::text)::jsonb where kind = 'audit' and strpos(fields::text, to_jsonb(a[1])::text) > 0;
    update public.form_entries set fields = replace(fields::text, to_jsonb(a[1])::text, to_jsonb(a[2])::text)::jsonb where kind = 'audit' and status = 'open' and strpos(fields::text, to_jsonb(a[1])::text) > 0;
  end loop;
end $f$;

-- the chefs of today: their PIN sign-in is taken off as for a new manager; they need an email and a temporary password
do $f$ begin
  perform set_config('app.linking', 'on', true);
  update public.people set user_id = null where (head_chef or sous_chef or group_chef) and user_id in (select id from auth.users where email like '%@pin.lafayette.rs');
  perform set_config('app.linking', 'off', true);
end $f$;
