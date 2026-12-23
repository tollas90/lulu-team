-- Board round 24 (v110): the MEDIUM findings that need the server.
-- M  Labour Law, art. 91: a parent of a child under 3, or a single parent of a child under 7, works nights AND overtime
--    (over 8 h a day or 40 h a week) only with written consent. The consent date added in 188 now covers both.
-- M  ZZPL art. 5: the child's birth date, "single parent" and the consent date are no longer readable through the table;
--    group HR, the GM and owners read them through parent_details(), everyone reads their own in "my data".
-- M  A day closed all day is left out of budget, last-year and forecast comparisons, as the 8:30 push already does.
-- Also: thanks, audits and watch tasks between 00:00 and 05:00 count on the business day, like everything around them.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000189'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000189 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regprocedure('public.parent_details(uuid)') is not null then
    raise exception 'Migration 20261216000189 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- Overtime for the same parents. The week's overtime falls on its last working day, so a consent signed by then covers it.
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$    when p.week_hours is not null and p.week_hours < $a$,
  $b$    when app.law('protnight') and (
           (app.night_consent_missing(pid, d)
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.work_date = d and x.kind = 'work' and x.id is distinct from skip), 0) > 480)
        or (app.night_consent_missing(pid, greatest(d, (select max(x.work_date) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6)))
            and (app.real_minutes(s, e) - coalesce(brk, 0))
                + coalesce((select sum(app.real_minutes(x.start_at, x.end_at) - x.break_min) from public.shifts x
                            where x.person_id = pid and x.kind = 'work' and x.id is distinct from skip
                              and x.work_date between d - (extract(isodow from d)::int - 1) and d - (extract(isodow from d)::int - 1) + 6), 0)
                > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) * 60))
      then 'Parent of a young child: overtime (over 8 h a day or 40 h a week) needs their written consent. Group HR or the GM records it on their page'
    when p.week_hours is not null and p.week_hours < $b$);

select pg_temp.patch('public.rota_warnings(uuid,date)'::regprocedure,
  $a$   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor$a$,
  $b$   select person_id, min(full_name), work_date, format('Parent of a young child: %s h on one day; over 8 h needs their written consent', round(sum(h), 1))
     from s where app.law('protnight') group by person_id, work_date having sum(h) > 8 and app.night_consent_missing(person_id, work_date)
   union all
   select person_id, min(full_name), null::date, format('Parent of a young child: %s h this week; over %s h needs their written consent',
            round(sum(h), 1), round(coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40)))
     from s where app.law('protnight') group by person_id
     having sum(h) > coalesce((app.rules(rid) ->> 'week_hours')::numeric, 40) and app.night_consent_missing(person_id, max(work_date))
   union all
   select person_id, full_name, work_date, 'Under 18: no work between 22:00 and 06:00' from minor$b$);

-- =============================================================================================================================
-- Who reads the family fields. A column revoke does nothing while the table grant stands, so the table grant goes and every
-- other column is granted by name. NOTE for later migrations: a new people column needs its own "grant select (col)".
do $$ declare cols text; begin
  select string_agg(quote_ident(attname), ', ' order by attnum) into cols from pg_attribute
   where attrelid = 'public.people'::regclass and attnum > 0 and not attisdropped
     and attname not in ('child_born', 'single_parent', 'night_consent_at');
  execute 'revoke select on public.people from authenticated, anon';
  execute format('grant select (%s) on public.people to authenticated', cols);
end $$;

-- two invoker functions read the whole row: name the columns they use
select pg_temp.patch('app.leave_base(uuid,integer)'::regprocedure, $a$select p.*, $a$,
  $b$select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, $b$);
select pg_temp.patch('app.leave_entitlement(uuid,integer)'::regprocedure, $a$select p.*, $a$,
  $b$select p.id, p.restaurant_id, p.contract_type, p.annual_leave_days, p.start_date, p.end_date, $b$);

create function public.parent_details(pid uuid) returns table(child_born date, single_parent boolean, night_consent_at date)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.child_born, p.single_parent, p.night_consent_at from public.people p
   where p.id = pid and (p.id = app.me() or app.can(p.restaurant_id, 'hr_records', 2) or app.is_owner())
$$;
revoke all on function public.parent_details(uuid) from public, anon;
grant execute on function public.parent_details(uuid) to authenticated;

-- =============================================================================================================================
-- A day closed all day: report() says so, and gives no budget and no last-year figure to compare it with.
do $$ declare def text := pg_get_functiondef('public.report(date,date,uuid)'::regprocedure); a text; b text; i int := 0;
  pairs text[] := array[
    ['other_payments_note text)', 'other_payments_note text, closed_all_day boolean, closed_reason text)'],
    ['round(b.sales_budget * ', 'case when c.closed_all_day then null else 1 end * round(b.sales_budget * '],
    ['ly.sales_ex_vat,', 'case when c.closed_all_day or ly.closed_all_day then null else ly.sales_ex_vat end,'],
    ['nullif(c.other_payments, 0), c.other_payments_note', 'nullif(c.other_payments, 0), c.other_payments_note, coalesce(c.closed_all_day, false), c.closed_reason']];
begin
  for i in 1 .. array_length(pairs, 1) loop
    if position(pairs[i][1] in def) = 0 then raise exception 'report(): text not found: %', pairs[i][1]; end if;
    def := replace(def, pairs[i][1], pairs[i][2]);
  end loop;
  drop function public.report(date, date, uuid);
  execute def;
end $$;
revoke all on function public.report(date, date, uuid) from public, anon;
grant execute on function public.report(date, date, uuid) to authenticated;

-- the rota's forecast: closed-all-day days are no sample; a weekday that is only ever closed forecasts 0
select pg_temp.patch('public.rota_plan(uuid,date)'::regprocedure,
  $a$round(avg(c.sales_ex_vat), 0) as sales, round(avg(c.covers), 0) as covers$a$,
  $b$coalesce(round(avg(c.sales_ex_vat) filter (where not c.closed_all_day), 0), 0) as sales,
           coalesce(round(avg(c.covers) filter (where not c.closed_all_day), 0), 0) as covers$b$);

-- =============================================================================================================================
-- After midnight is still the business day (05:00): challenges and the watch-task daily limit counted the calendar date.
select pg_temp.patch('app.challenge_eval(uuid)'::regprocedure, $a$(h.at at time zone 'Europe/Belgrade')::date between$a$,
  $b$(h.at at time zone 'Europe/Belgrade' - interval '5 hours')::date between$b$);
select pg_temp.patch('app.challenge_eval(uuid)'::regprocedure, $a$(e.filled_at at time zone 'Europe/Belgrade')::date between$a$,
  $b$(e.filled_at at time zone 'Europe/Belgrade' - interval '5 hours')::date between$b$);
select pg_temp.patch('app.challenge_state(public.challenges)'::regprocedure, $a$(h.at at time zone 'Europe/Belgrade')::date between$a$,
  $b$(h.at at time zone 'Europe/Belgrade' - interval '5 hours')::date between$b$);
select pg_temp.patch('app.challenge_state(public.challenges)'::regprocedure, $a$(e.filled_at at time zone 'Europe/Belgrade')::date between$a$,
  $b$(e.filled_at at time zone 'Europe/Belgrade' - interval '5 hours')::date between$b$);
select pg_temp.patch('app.watch_task(uuid,uuid)'::regprocedure, $a$(e.at at time zone 'Europe/Belgrade')::date = d$a$,
  $b$(e.at at time zone 'Europe/Belgrade' - interval '5 hours')::date = d$b$);

-- v109 reads every people column by name '*', which the column grants above refuse
create or replace function public.app_min_version() returns integer language sql immutable as $$ select 110 $$;

commit;
