-- Board round 30 (v116).
-- M  Hours the GM or an owner typed are no longer on a manager's list: hours_not_mine() now applies the same rule as
--    confirm_hours_v2 (rank of whose hours they are, and who typed them), so screen and save agree.
-- M  The GM's own hours that need a check go to an owner or group HR (their Today, and the "Confirm hours" task).
-- M  No-show and then sickness is one shift to cover, not two.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000195'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000195 is older than one already applied: running it again would undo later fixes';
  end if;
  if (select prosrc from pg_proc where oid = 'public.hours_not_mine(uuid[])'::regprocedure) like '%may_confirm_edits%' then
    raise exception 'Migration 20261216000195 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Hours the caller cannot confirm: their own, someone of the same or a higher rank, or (while unconfirmed) typed or
-- changed by the caller or, for a manager, by the GM or an owner. The screens and confirm_hours_v2 both ask here.
create or replace function public.hours_not_mine(ids uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person', p.full_name,
           'why', case when h.person_id = app.me() then 'self'
                       when not app.outranks(h.person_id, h.restaurant_id)
                         then case when app.person_rank(h.person_id) >= app.role_rank('gm') then 'rank_owner' else 'rank_gm' end
                       when app.me() = any(h.editors) then 'own' else 'gm' end)
           order by p.full_name, h.work_date), '[]'::jsonb)
    from public.hours h join public.people p on p.id = h.person_id
   where h.id = any(ids) and app.me() is not null and app.manages(h.restaurant_id)
     and (not app.outranks(h.person_id, h.restaurant_id) or (h.confirmed_by is null and not app.may_confirm_edits(h.editors)))
$$;

-- =============================================================================================================================
-- Owners and group HR: besides what a GM or an owner typed, the unconfirmed hours of a GM (only they can confirm them).
select pg_temp.patch('public.hours_waiting_me(integer)'::regprocedure,
  $a$and h.confirmed_by is null and not h.no_show and h.hand_made
     and exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm'))$a$,
  $b$and h.confirmed_by is null and not h.no_show
     and ((h.hand_made and exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm')))
          or (app.person_rank(h.person_id) >= app.role_rank('gm') and h.work_date < app.task_today() and app.outranks(h.person_id, h.restaurant_id)))$b$);

-- The "Confirm hours" task of a week where nobody in the restaurant may confirm what is left goes to group HR (else an owner).
select pg_temp.patch('app.key_info(text)'::regprocedure,
  $a$title := 'Confirm hours, week of '$a$,
  $b$if is_open and not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6
        and h.work_date < t and app.person_rank(h.person_id) < app.role_rank('gm')
        and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm'))) then
      dept := 'group';
      select not_ids || coalesce(array_agg(distinct h.person_id), '{}') into not_ids from public.hours h
       where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6;
    end if;
    title := 'Confirm hours, week of '$b$);

select pg_temp.patch('app.task_owner(text,uuid,text,date,uuid[])'::regprocedure,
  $a$when kind in ('alert', 'probation')$a$,
  $b$when kind = 'hours' and dept = 'group' then coalesce(app.task_hr(day, not_ids),
      (select ra.person_id from public.role_assignments ra where ra.restaurant_id is null and ra.role::text = 'owner' and app.role_live(ra)
          and not (ra.person_id = any (coalesce(not_ids, '{}'))) order by ra.person_id limit 1))
    when kind in ('alert', 'probation')$b$);

-- =============================================================================================================================
-- Sickness or leave after a no-show: the shift to cover is already there (with a cover or not), no second one.
select pg_temp.patch('app.leave_frees_shifts()'::regprocedure,
  $a$perform set_config('app.quiet', 'on', true);$a$,
  $b$perform set_config('app.quiet', 'on', true);
  update public.open_shifts set reason = case new.kind when 'sick' then 'sick' when 'day_off' then 'day off' else 'leave' end
   where from_person = new.person_id and reason = 'no_show' and filled_at is null and work_date between new.start_date and new.end_date;$b$);
select pg_temp.patch('app.leave_frees_shifts()'::regprocedure,
  $a$where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1;$a$,
  $b$where g.work_date >= (now() at time zone 'Europe/Belgrade')::date - 1
    and not exists (select 1 from public.open_shifts o where o.restaurant_id = g.restaurant_id and o.from_person = g.person_id
                     and o.work_date = g.work_date and o.start_at = g.start_at);$b$);
-- pairs already made: the unfilled second one goes
delete from public.open_shifts a using public.open_shifts b
 where a.filled_at is null and a.reason <> 'no_show' and b.reason = 'no_show' and a.id <> b.id
   and a.restaurant_id = b.restaurant_id and a.from_person = b.from_person and a.work_date = b.work_date and a.start_at = b.start_at;

create or replace function public.app_min_version() returns integer language sql immutable as $$ select 116 $$;

commit;
