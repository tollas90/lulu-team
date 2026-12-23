-- Board round 31 (v117).
-- H  Hours only an owner can confirm (the GM's own, or typed by a GM) are no longer given to group HR, who has
--    read-only access to hours: her list leaves them out and the "Confirm hours" task goes to an owner (else the CEO).
-- M  "Undo no-show" cannot turn a day covered by sickness or time off back into a paid worked day.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000196'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000196 is older than one already applied: running it again would undo later fixes';
  end if;
  if (select prosrc from pg_proc where oid = 'public.hours_waiting_me(integer)'::regprocedure) like '%app.can(h.restaurant_id%' then
    raise exception 'Migration 20261216000196 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Only rows the caller can actually confirm (confirm_hours_v2 writes with the caller's own rights).
select pg_temp.patch('public.hours_waiting_me(integer)'::regprocedure,
  $a$where (app.is_owner() or app.is_group_hr())$a$,
  $b$where (app.is_owner() or app.is_group_hr())
     and app.can(h.restaurant_id, 'hours', 2) and app.outranks(h.person_id, h.restaurant_id)$b$);

-- dept 'group' on an hours week = nobody in the restaurant may confirm what is left: an owner, else the CEO.
create or replace function app.task_owner(kind text, restaurant_id uuid, dept text, day date, not_ids uuid[] default '{}') returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when kind = 'hours' and dept = 'group' then
      (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
        where ra.restaurant_id is null and ra.role::text in ('owner', 'ceo') and app.role_live(ra) and not p.is_system
          and (p.end_date is null or p.end_date >= day) and not (p.id = any (coalesce(not_ids, '{}')))
        order by app.away(p.id, day), ra.role::text <> 'owner', p.id limit 1)
    when kind in ('alert', 'probation') then coalesce(app.task_hr(day, not_ids), app.task_gm(restaurant_id, day, not_ids))
    when kind in ('hours', 'slip', 'fix', 'rota', 'request', 'form', 'audit', 'auditfix', 'auditfixes', 'auditdue', 'leavework')
      then app.task_gm(restaurant_id, day, not_ids)
    when dept in ('kitchen', 'bar') then coalesce(app.dept_lead(restaurant_id, dept, day, not_ids), app.task_boss(restaurant_id, day, not_ids))
    else app.task_boss(restaurant_id, day, not_ids)
  end
$$;

-- An owner who is away does not pass such a week to the restaurant's managers, who cannot confirm it.
select pg_temp.patch('app.task_holder(public.tasks)'::regprocedure,
  $a$when not app.away(t.owner_id, app.task_today()) then t.owner_id$a$,
  $b$when not app.away(t.owner_id, app.task_today()) then t.owner_id
    when t.source_key like 'hours:%' and t.dept = 'group'
      then coalesce(app.task_owner('hours', t.restaurant_id, 'group', app.task_today(), array[t.owner_id]), t.owner_id)$b$);

-- "Confirm hours" tasks already sitting with someone who has no right to confirm hours there move to whoever has.
update public.tasks t set dept = i.dept,
       owner_id = coalesce(app.task_owner('hours', i.rid, i.dept, app.task_today(), i.not_ids), t.owner_id)
  from public.tasks x cross join lateral app.key_info(x.source_key) i
 where x.id = t.id and t.source_key like 'hours:%' and t.status <> 'done' and i.is_open
   and exists (select 1 from public.role_assignments ra where ra.person_id = t.owner_id and ra.restaurant_id is null and ra.role::text = 'group_hr' and app.role_live(ra))
   and not exists (select 1 from public.role_assignments ra where ra.person_id = t.owner_id and app.role_live(ra)
                    and (ra.restaurant_id is null or ra.restaurant_id = t.restaurant_id) and app.access_default(ra.role::text, 'hours') >= 2);

-- The guard's message named group HR, who cannot confirm these.
do $$ declare def text := pg_get_functiondef('app.guard_hours_hand()'::regprocedure); begin
  execute replace(def, 'are confirmed by an owner or group HR', 'are confirmed by an owner');
end $$;

-- =============================================================================================================================
-- A no-show on a day of approved sickness or time off stays a no-show. (Someone who clocked in and went home sick on the
-- first day did work, so that one can still be undone.)
select pg_temp.patch('app.guard_hours()'::regprocedure,
  $a$  if auth.uid() is null then return new; end if;$a$,
  $b$  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and coalesce(old.no_show, false) and not coalesce(new.no_show, false)
     and current_setting('app.clocking', true) is distinct from 'on' and current_setting('app.clock_close', true) is distinct from 'on'
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
                   and new.work_date between rq.start_date and rq.end_date
                   and not (rq.kind = 'sick' and new.work_date = rq.start_date and new.clock_in is not null)) then
    raise exception '% is covered by sickness or time off, so the no-show stays. Remove the sickness or time off first',
      to_char(new.work_date, 'DD.MM.YYYY') using errcode = '23514';
  end if;$b$);

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 117 $$;

commit;
