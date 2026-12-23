-- A manager with a new phone (Zsolt, 24 Dec 2026): an owner or group HR takes off the old 2-step code, with a reason.
-- The rank rule is the one for a temporary password; the owners and the person are told every time. No existing row is changed.
begin;
create or replace function app.may_reset_login(pid uuid) returns boolean language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $function$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not coalesce(app.can(p.restaurant_id, 'hr_records', 2) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id)), false) then
    return false;
  end if;
  return not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)
              and case when ra.restaurant_id is null then not (app.is_owner() or app.is_group_hr()) else not app.can(ra.restaurant_id, 'hr_records', 2) end);
end $function$;
revoke execute on function app.may_reset_login(uuid) from public, anon;

create or replace function public.start_login_reset(pid uuid) returns boolean language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  if not app.may_reset_login(pid) then return false; end if;
  if not app.standing_manager(pid, null) then
    update public.people set docs_locked = true, docs_ok_at = null where id = pid;
    delete from app.doc_codes where person_id = pid;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', (select restaurant_id from public.people where id = pid)));
  return true;
end $function$;

create or replace function public.start_phone_reset(pid uuid, why text) returns boolean language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare p record; who text; o uuid; r text := left(btrim(coalesce(why, '')), 200); k text := pid::text || ':' || extract(epoch from now())::bigint;
begin
  select * into p from public.people where id = pid;
  if p is null or not coalesce(app.is_owner() or app.is_group_hr() or app.owns(p.restaurant_id), false) or not app.may_reset_login(pid) then return false; end if;
  if p.end_date < (now() at time zone 'Europe/Belgrade')::date or p.user_id is null then return false; end if;
  if not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)) then return false; end if;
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
  return true;
end $function$;
revoke execute on function public.start_phone_reset(uuid, text) from public, anon;
grant execute on function public.start_phone_reset(uuid, text) to authenticated;
commit;
