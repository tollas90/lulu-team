-- Fresh board round 14 fixes.
-- M  The name of a religious holiday is written only when the request is really new: an insert that is skipped or
--    repeated (same id) can no longer change the name on an approved or someone else's leave, so the
--    one-per-holiday-a-year check holds.
-- M  Taking a worked day out of a religious holiday of several days works: the remaining days keep the holiday.
-- M  Moving someone to another company: the refusal names the path that works (New start on their page).
-- L  One day without a Z number no longer makes the next, correctly numbered day show as skipped.
-- L  The weekly hand-entered hours job is not callable by signed-in users.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000176'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000176 is older than one already applied: running it again would undo later fixes';
  end if;
  if position('a skipped insert' in pg_get_functiondef('app.split_faith()'::regprocedure)) > 0 then
    raise exception 'Migration 20261216000176 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. the holiday name is written once, for a new request ------------------------------------------------------------------
create or replace function app.split_faith() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare nm text := btrim(regexp_replace(new.reason, '^[^:]*:', '')); h public.religious_holidays;
begin
  -- BEFORE INSERT also runs for a skipped insert (on conflict): an id that exists is never written to
  if not exists (select 1 from public.requests r where r.id = new.id) then
    select * into h from public.religious_holidays x
     where x.year = extract(year from new.start_date) and lower(nm) in (lower(x.name_en), lower(x.name_sr)) limit 1;
    insert into public.request_faith (request_id, holiday, holiday_sr) values (new.id, coalesce(h.name_en, nm), coalesce(h.name_sr, nm))
    on conflict (request_id) do nothing;
  end if;
  new.reason := 'Religious holiday';
  return new;
end $$;
revoke all on function app.split_faith() from public, anon, authenticated;

-- 2. worked days come out of a religious holiday ---------------------------------------------------------------------------
-- the parts that are kept were already checked when the leave was asked for (only take_day_out_of_leave sets this)
select pg_temp.patch('app.guard_requests()'::regprocedure,
  $a$    new.reason := app.guard_religious(new);$a$,
  $b$    if current_setting('app.taking_out', true) is distinct from 'on' then
      new.reason := app.guard_religious(new);
    end if;$b$);
select pg_temp.patch('public.take_day_out_of_leave(uuid,date)'::regprocedure,
  $a$      returning id into nid;$a$,
  $b$      returning id into nid;
      insert into public.request_faith (request_id, holiday, holiday_sr)
      select nid, f.holiday, f.holiday_sr from public.request_faith f where f.request_id = q.id;$b$);

-- 3. another company: the path that works ----------------------------------------------------------------------------------
select pg_temp.patch('public.transfer_person(uuid,uuid,uuid,date,uuid)'::regprocedure,
  $a$put a last day here, then add them as a new starter at the new company'$a$,
  $b$put a last day here, then from the next day use New start on this page. Do not add them as a new starter'$b$);

-- 4. Z numbers: an empty trading day between two numbers may have used one --------------------------------------------------
create or replace function public.z_gaps(rid uuid, p_from date, p_to date)
returns table (business_date date, z_number text, problem text)
language sql stable security definer set search_path = public, pg_temp as $$
  with z as (
    select c.business_date, c.z_number, nullif(regexp_replace(coalesce(c.z_number, ''), '\D', '', 'g'), '')::numeric n,
           coalesce(c.net_sales, 0) > 0 or coalesce(c.card_payments, 0) > 0 as traded
      from public.daily_closes c
     where c.restaurant_id = rid and c.business_date between p_from - 62 and p_to and not c.closed_all_day
       and (app.can(rid, 'end_of_day', 1) or app.can(rid, 'control_centre', 1) or app.is_owner())),
  s as (
    -- compared with the last day that has a number; empty = trading days without one in between
    select z.*, l.n prev,
           (select count(*) from z e where e.business_date > l.business_date and e.business_date < z.business_date and e.n is null and e.traded) empty
      from z left join lateral (select y.business_date, y.n from z y where y.business_date < z.business_date and y.n is not null
                                 order by y.business_date desc limit 1) l on true)
  select business_date, z_number,
         case when n is null then 'missing' when n = prev then 'repeat' when n < prev then 'back' else 'gap' end
    from s
   where business_date between p_from and p_to
     and ((n is null and traded) or (n is not null and prev is not null and (n <= prev or n > prev + 1 + empty)))
   order by business_date
$$;
revoke all on function public.z_gaps(uuid, date, date) from public, anon;
grant execute on function public.z_gaps(uuid, date, date) to authenticated;

revoke all on function app.hand_hours_weekly() from public, anon, authenticated;
commit;
