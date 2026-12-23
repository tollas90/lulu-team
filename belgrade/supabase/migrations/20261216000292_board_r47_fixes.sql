-- Board round 47 (23 Dec), all about lending people between restaurants.
-- 1 When a loan is taken away, the shifts it covered at the other restaurant go to "Shift to cover" there and its managers are told.
--   The person could not clock in for them and nobody knew.
-- 2 The home GM can end any loan of their person, also one that began long ago or without a first day.
-- 3 Days can be added to a loan that is still running, and the group list shows each agreed stretch on its own line.
-- No existing row is changed by this migration itself.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000292'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000292 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 -------------------------------------------------------------------------------------------------------------
-- Runs when everything else of the change is done (deferred), so a transfer to another restaurant is judged by where the person ends up.
create or replace function app.loan_frees_shifts() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date; n int; nm text; rn text; first_day date;
begin
  if old.role <> 'staff' or old.restaurant_id is null then return null; end if;
  if not exists (select 1 from public.people p where p.id = old.person_id and p.restaurant_id <> old.restaurant_id) then return null; end if;
  with gone as (
    delete from public.shifts s
     where s.person_id = old.person_id and s.restaurant_id = old.restaurant_id and s.kind = 'work' and s.work_date >= t
       and not app.week_locked(s.restaurant_id, s.work_date) and not app.works_on(s.person_id, s.restaurant_id, s.work_date)
    returning s.*
  ), put as (
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    select g.restaurant_id, g.department_id, g.work_date, g.start_at, g.end_at, g.break_min, g.job_title, g.person_id, 'loan' from gone g
    returning work_date
  )
  select count(*), min(work_date) into n, first_day from put;
  if n > 0 then
    select full_name into nm from public.people where id = old.person_id;
    select name into rn from public.restaurants where id = old.restaurant_id;
    perform app.notify(x.person_id, 'borrow_answer', 'ended:' || old.id::text, 'Loan ended',
        format('%s is no longer lent to %s. Shifts to cover: %s, the first on %s.', nm, rn, n, app.day_en(first_day)), 'Pozajmica završena',
        format('%s više nije na pozajmici u restoranu %s. Smene za zamenu: %s, prva %s.', nm, rn, n, app.day_sr(first_day)),
        '#/rota?r=' || old.restaurant_id || '&w=' || (first_day - (extract(isodow from first_day)::int - 1)))
      from (select distinct ra.person_id from public.role_assignments ra
             where ra.restaurant_id = old.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)) x;
  end if;
  return null;
end $$;
revoke all on function app.loan_frees_shifts() from public, anon, authenticated;
create constraint trigger zz_loan_frees_shifts after update or delete on public.role_assignments
  deferrable initially deferred for each row execute function app.loan_frees_shifts();

-- a shift that went to cover because the loan ended does not come back with a cancelled leave or a later last day
CREATE OR REPLACE FUNCTION app.cover_back(pid uuid, d1 date, d2 date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.open_shifts; n int := 0;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and coalesce(x.reason, '') not in ('no_show', 'loan')
             and x.work_date between d1 and d2 and not app.week_locked(x.restaurant_id, x.work_date)
             and not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and x.work_date between q.start_date and q.end_date) order by x.start_at for update loop
    begin
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now(), from_person = null where id = o.id;
      n := n + 1;
    exception when others then null;  -- stays to cover
    end;
  end loop;
  perform set_config('app.quiet', 'off', true);
  return n;
end $function$;

-- 2 -------------------------------------------------------------------------------------------------------------
-- new dates that are already over only end a loan; only a loan that still runs is held to the 92 days
alter policy gm_lend_upd on public.role_assignments with check (app.can_lend(person_id, role, restaurant_id, valid_from, valid_until)
  or (valid_until < (now() at time zone 'Europe/Belgrade')::date and app.can_lend(person_id, role, restaurant_id, valid_until, valid_until)));

-- 3 -------------------------------------------------------------------------------------------------------------
create or replace function public.lend_more(p_id uuid, p_from date, p_until date) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare ra public.role_assignments; t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  select * into ra from public.role_assignments where id = p_id for update;
  if ra.id is null or ra.role <> 'staff' or not (app.can_lend(ra.person_id, ra.role, ra.restaurant_id, p_from, p_until) or app.can_grant(ra.person_id, ra.role, ra.restaurant_id)) then
    raise exception 'Only the GM of their restaurant or group HR can lend them' using errcode = '42501';
  end if;
  if p_from is null or p_until is null or p_until < p_from or p_from < t then raise exception 'Pick a first and a last day from today on' using errcode = '22023'; end if;
  if ra.valid_until is null then raise exception 'They already work there without an end date' using errcode = '23514'; end if;
  update public.role_assignments x
     set days = coalesce(x.days, datemultirange(daterange(x.valid_from, x.valid_until, '[]'))) + datemultirange(daterange(p_from, p_until, '[]')),
         valid_from = case when x.valid_from is null then null else least(x.valid_from, p_from) end, valid_until = greatest(x.valid_until, p_until)
   where x.id = p_id;
end $$;
revoke all on function public.lend_more(uuid, date, date) from public, anon;
grant execute on function public.lend_more(uuid, date, date) to authenticated;

CREATE OR REPLACE FUNCTION public.loans()
 RETURNS TABLE(id uuid, person_id uuid, full_name text, home text, role app_role, restaurant text, valid_from date, valid_until date)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select ra.id, p.id, p.full_name, home.name, ra.role, there.name, coalesce(lower(d.span), ra.valid_from), coalesce(upper(d.span) - 1, ra.valid_until)
  from public.role_assignments ra
  join public.people p on p.id = ra.person_id
  join public.restaurants home on home.id = p.restaurant_id
  join public.restaurants there on there.id = ra.restaurant_id
  left join lateral unnest(ra.days) as d(span) on true
  where ra.valid_until is not null and coalesce(upper(d.span) - 1, ra.valid_until) >= (now() at time zone 'Europe/Belgrade')::date - 31
    and (app.is_group_hr() or app.is_owner() or app.can(p.restaurant_id, 'hr_records', 2) or app.can(ra.restaurant_id, 'hr_records', 2))
  order by coalesce(upper(d.span) - 1, ra.valid_until) desc, p.full_name
$function$;

commit;
