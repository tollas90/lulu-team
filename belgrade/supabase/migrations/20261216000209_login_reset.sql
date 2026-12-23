-- Board rounds 38 and 39 (23 Dec). A login reset looked only at the person's home restaurant: an owner of one restaurant could reset someone who
-- manages another one too, or who has a group-wide role. Kept apart from 206 to 208 so it can go live on its own.
-- No existing row is changed or deleted by this migration.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000209'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000209 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION public.start_login_reset(pid uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record;
begin
  select * into p from public.people where id = pid;
  if p is null or app.me() is null or pid = app.me() or not app.strong_session() then return false; end if;
  if not (app.can(p.restaurant_id, 'hr_records', 2) and (app.is_owner() or app.person_rank(pid) < app.my_rank(p.restaurant_id))) then
    return false;
  end if;
  if exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role <> 'staff' and app.role_live(ra)
              and case when ra.restaurant_id is null then not (app.is_owner() or app.is_group_hr()) else not app.can(ra.restaurant_id, 'hr_records', 2) end) then return false; end if;
  if not app.standing_manager(pid, null) then
    update public.people set docs_locked = true, docs_ok_at = null where id = pid;
    delete from app.doc_codes where person_id = pid;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'MANAGER LOGIN RESET', jsonb_build_object('restaurant_id', p.restaurant_id));
  return true;
end $function$;

commit;
