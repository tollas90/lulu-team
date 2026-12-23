-- Board round 36 fixes (23 Dec).
-- A A leave over New Year: the decision states both years, the days taken from each and each year's entitlement. Days in the
--   new year that use up days carried over count for the old year. A leave that only starts on free days of the old year
--   belongs to the new one. Letters already issued keep their text.
-- B A department lead sees a manager of the department in the week, marked as planned by the GM.
-- C The company of a restaurant with people, closes or payroll cannot change by any way in, not only by the button (204).
-- No existing row is changed or deleted.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000205'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000205 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- A -----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.leave_letter_data_core(uuid)', 'h1 int; from_prev int := 0;', 'h1 int; from_prev int := 0; d_old int; d_new int; fp2 int; split jsonb := ''{}'';');
select pg_temp.patch('app.leave_letter_data_core(uuid)', '  -- Days carried over from last year are used first',
$p$  if not per ? yr::text and per ? (yr + 1)::text then yr := yr + 1; end if;   -- only free days before New Year
  -- Days carried over from last year are used first$p$);
select pg_temp.patch('app.leave_letter_data_core(uuid)', '  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval ''1 day'') g
   where extract(isodow',
$p$  if per ? yr::text and per ? (yr + 1)::text then
    d_new := (per ->> (yr + 1)::text)::int;
    fp2 := least(greatest(coalesce(app.carry_in(q.person_id, yr + 1), 0), 0), d_new)::int;   -- January uses last year's days first (Art. 73)
    d_old := (per ->> yr::text)::int + fp2; d_new := d_new - fp2;
    if d_new > 0 then
      part := null;
      split := jsonb_build_object('two_years', jsonb_build_object('days', d_old, 'next_days', d_new, 'next_entitlement', app.leave_entitlement(q.person_id, yr + 1)));
    end if;
  end if;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow$p$);
select pg_temp.patch('app.leave_letter_data_core(uuid)', '''part'', part, ''wording'', 1);', '''part'', part, ''wording'', 1) || split;');

-- B -----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.lead_week(date)', '''job_title'', p.job_title) order by p.full_name)', '''job_title'', p.job_title, ''manager'', app.person_rank(p.id) > 0) order by p.full_name)');

-- C -----------------------------------------------------------------------------------------------------------------
create or replace function app.guard_restaurant_company() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null and new.company_id is distinct from old.company_id
     and (exists (select 1 from public.people where restaurant_id = new.id and not is_system)
       or exists (select 1 from public.hours where restaurant_id = new.id)
       or exists (select 1 from public.daily_closes where restaurant_id = new.id)
       or exists (select 1 from public.payroll_closes where restaurant_id = new.id)) then
    raise exception 'The company cannot change: this restaurant already has people, closes or payroll' using errcode = '23514';
  end if;
  return new;
end $$;
revoke all on function app.guard_restaurant_company() from public, anon, authenticated;
drop trigger if exists guard_restaurant_company on public.restaurants;
create trigger guard_restaurant_company before update of company_id on public.restaurants for each row execute function app.guard_restaurant_company();

commit;
