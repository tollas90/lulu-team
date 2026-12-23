-- Board round 33 fixes (23 Dec).
-- B Paid-outs over the limit are approved by someone who holds a live manager level or above for that restaurant (GM and
--   manager there; area managers, group HR, the CEO and owners everywhere), never the person closing. A waiter or shift lead
--   can no longer be named. Checked when a close is written or its paid-outs change; an old close stays editable otherwise.
--   close_approvers() offers the same people on the page, so where a restaurant has no manager the owners and group
--   managers are offered. An approver from above who is not on the restaurant's team is accepted for voids too.
-- D The clock-in refusal for a new starter nobody has confirmed says who can do it.
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000199'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000199 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- B -----------------------------------------------------------------------------------------------------------------
create or replace function app.may_approve_close(pid uuid, rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.people p join public.role_assignments ra on ra.person_id = p.id
                  where p.id = pid and not p.is_system
                    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                    and app.role_live(ra) and app.role_rank(ra.role) >= app.role_rank('manager')
                    and (ra.restaurant_id = rid or app.role_rank(ra.role) >= app.role_rank('area_manager')))
$$;
revoke all on function app.may_approve_close(uuid, uuid) from public, anon;
grant execute on function app.may_approve_close(uuid, uuid) to authenticated;

create or replace function public.close_approvers(rid uuid)
returns table (id uuid, full_name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.full_name from public.people p
  where app.can(rid, 'end_of_day', 2) and p.id is distinct from app.me() and app.may_approve_close(p.id, rid)
  order by p.full_name
$$;
revoke all on function public.close_approvers(uuid) from public, anon;
grant execute on function public.close_approvers(uuid) to authenticated;

do $$ begin
  perform pg_temp.patch('app.guard_closes()',
$a$    if not app.works_now(new.void_approver_id, new.restaurant_id) then$a$,
$b$    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then$b$);
  perform pg_temp.patch('app.guard_closes()',
$a$    if not app.works_now(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;$a$,
$b$    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;$b$);
  -- D ----------------------------------------------------------------------------------------------------------------
  perform pg_temp.patch('public.clock(uuid,text,numeric,numeric,numeric,text)',
    'group HR has not confirmed you as a new starter. Ask your manager',
    'group HR has not confirmed you as a new starter. Ask your manager to get group HR or an owner to press Done for you');
end $$;

commit;
