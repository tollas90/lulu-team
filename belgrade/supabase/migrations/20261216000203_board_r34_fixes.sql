-- Board round 34 fixes (23 Dec).
-- A Someone who owns or manages ONE restaurant can no longer be named as approver at another: only a group-wide role covers
--   every restaurant. The second person for a change after the close follows the same rule as paid-outs and voids.
-- B An owner of one restaurant does not read its health papers either (group owners already could not), and the certificate
--   lists for the labour inspection leave those columns empty for an owner who is not also the manager, the GM or group HR.
-- C An owner of one restaurant can clear their own new starter.
-- D A page still open on an older version reloads (the hours button of department leads is gone since 202).
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000203'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000203 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- A -----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.may_approve_close(uuid,uuid)',
  'or app.role_rank(ra.role) >= app.role_rank(''area_manager'')',
  'or (ra.restaurant_id is null and app.role_rank(ra.role) >= app.role_rank(''area_manager''))');
select pg_temp.patch('app.guard_closes()',
  'or app.person_rank(new.edit_approver_id) < app.role_rank(''manager'')
         or not (app.works_now(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank(''area_manager''))',
  'or not app.may_approve_close(new.edit_approver_id, new.restaurant_id)');

-- B -----------------------------------------------------------------------------------------------------------------
create or replace function app.sees_health(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.is_hr_role() or app.gm_or_manager(rid) or not (app.has_role(null, '{owner,ceo}') or app.owns(rid))
$$;
revoke all on function app.sees_health(uuid) from public, anon;
grant execute on function app.sees_health(uuid) to authenticated;

alter policy read_checks on public.person_checks using (person_id = app.me() or exists (select 1 from public.people p
  where p.id = person_checks.person_id and app.can(p.restaurant_id, 'hr_records', 1)
    and (not app.health_item(person_checks.item) or app.sees_health(p.restaurant_id))));

select pg_temp.patch('public.cert_register(uuid)', 'c.item = ''health_check'')', 'c.item = ''health_check'' and app.sees_health(cert_register.rid))');
select pg_temp.patch('public.cert_register(uuid)', 'c.item = ''hygiene_minimum'')', 'c.item = ''hygiene_minimum'' and app.sees_health(cert_register.rid))');
select pg_temp.patch('public.inspection_today(uuid)', 'c.item = ''health_check'')', 'c.item = ''health_check'' and app.sees_health(inspection_today.rid))');
select pg_temp.patch('public.inspection_today(uuid)', 'c.item = ''parental_consent''', 'c.item = ''parental_consent'' and app.sees_health(inspection_today.rid)');
select pg_temp.patch('public.inspection_today(uuid)', 'c.item = ''medical_fitness''', 'c.item = ''medical_fitness'' and app.sees_health(inspection_today.rid)');

-- C -----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.guard_people_hr_pending()', 'app.is_owner()', 'app.owns(new.restaurant_id)');

-- D -----------------------------------------------------------------------------------------------------------------
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 124 $$;

commit;
