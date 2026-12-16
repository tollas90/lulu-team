-- Simplify step 3 (16 Dec): lighter underneath (simplify board decisions 13 and 14, database suggestions 1, 2 and 10).
-- 1. Lighter audit: the rota is recorded once a week is published (draft rota edits are not kept).
-- 2. The daily summary cache that nothing read is gone; report() always works the figures out live.
-- 3. Faster access rules: "for all" write policies split into insert / update / delete, so reads no longer run them,
--    and each "can this person reach this restaurant" check runs once per query instead of once per row.
-- 4. Salaried labour cost for one day = monthly salary / days in that month, everywhere (as payroll).

---------------------------------------------------------------------------------------------------------------
-- 1. Audit: draft rota changes are not logged.
---------------------------------------------------------------------------------------------------------------
do $$
declare src text;
begin
  select pg_get_functiondef('app.audit()'::regprocedure) into src;
  src := regexp_replace(src, E'begin\n', E'begin\n  -- the rota is a record once the week is published; draft edits are not kept (decision 13)\n'
    '  if tg_table_name = ''shifts'' then\n'
    '    j := case when tg_op = ''DELETE'' then to_jsonb(old) else to_jsonb(new) end;\n'
    '    if not exists (select 1 from public.rota_weeks w where w.restaurant_id = (j ->> ''restaurant_id'')::uuid\n'
    '         and w.week_start = (j ->> ''work_date'')::date - (extract(isodow from (j ->> ''work_date'')::date)::int - 1) and w.status <> ''draft'') then\n'
    '      return case when tg_op = ''DELETE'' then old else new end;\n'
    '    end if;\n'
    '  end if;\n');
  if position('decision 13' in src) = 0 then raise exception 'patch failed: audit'; end if;
  execute src;
end $$;

---------------------------------------------------------------------------------------------------------------
-- 2. No daily summary cache.
---------------------------------------------------------------------------------------------------------------
do $$
declare src text;
begin
  select pg_get_functiondef('public.report(date, date, uuid)'::regprocedure) into src;
  src := regexp_replace(src, E'  -- always worked out live[^\n]*\n  cut as .*?\n  lab as \\(\n.*?\n  \\)\n',
    E'  lab as (select * from app.labour(array(select id from r), d_from, d_to))\n', 's');
  if position('daily_summary' in src) > 0 or position('lab as (select * from app.labour' in src) = 0 then raise exception 'patch failed: report'; end if;
  execute src;
end $$;
drop trigger if exists summary_dirty on public.hours;
drop trigger if exists summary_dirty on public.requests;
drop trigger if exists summary_dirty on public.pay_rates;
do $$ begin perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-daily-summary';
exception when others then raise notice 'no cron here: %', sqlerrm; end $$;
drop function if exists app.build_recent_summaries();
drop function if exists app.build_daily_summary(date);
drop function if exists app.summary_dirty() cascade;
drop table if exists public.daily_summary;

---------------------------------------------------------------------------------------------------------------
-- 3. Faster access rules.
---------------------------------------------------------------------------------------------------------------
-- The restaurants where the signed-in person has at least this level in this area: worked out once per query.
create or replace function app.can_ids(p_area text, p_level int default 1) returns uuid[]
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(array_agg(r.id), '{}') from public.restaurants r where app.access(r.id, p_area) >= p_level
$$;
grant execute on function app.can_ids(text, int) to authenticated;

do $$
declare p record; q text; c text; nm text; roles text;
  -- app.can(restaurant_id, 'x'::text, n) -> restaurant_id = any (select app.can_ids('x', n))
  fix constant text := 'app\.can\(restaurant_id, (''[a-z_]+''::text), (\d+)\)';
  fix1 constant text := 'app\.can\(restaurant_id, (''[a-z_]+''::text)\)';
  rep constant text := '(restaurant_id = ANY ((SELECT app.can_ids(\1, \2))::uuid[]))';
  rep1 constant text := '(restaurant_id = ANY ((SELECT app.can_ids(\1, 1))::uuid[]))';
begin
  -- split every FOR ALL policy, so a read only runs the read policies
  for p in select * from pg_policies where schemaname = 'public' and cmd = 'ALL' loop
    roles := array_to_string(array(select quote_ident(x) from unnest(p.roles) x), ', ');
    q := p.qual; c := coalesce(p.with_check, p.qual);
    execute format('drop policy %I on public.%I', p.policyname, p.tablename);
    execute format('create policy %I on public.%I as %s for insert to %s with check (%s)', p.policyname || '_ins', p.tablename, p.permissive, roles, c);
    execute format('create policy %I on public.%I as %s for update to %s using (%s) with check (%s)', p.policyname || '_upd', p.tablename, p.permissive, roles, coalesce(q, 'true'), c);
    execute format('create policy %I on public.%I as %s for delete to %s using (%s)', p.policyname || '_del', p.tablename, p.permissive, roles, coalesce(q, 'true'));
  end loop;
  -- once-per-query restaurant checks in every policy
  for p in select * from pg_policies where schemaname = 'public'
            and (qual ~ 'app\.can\(restaurant_id' or with_check ~ 'app\.can\(restaurant_id') loop
    q := regexp_replace(regexp_replace(p.qual, fix, rep, 'g'), fix1, rep1, 'g');
    c := regexp_replace(regexp_replace(p.with_check, fix, rep, 'g'), fix1, rep1, 'g');
    if p.cmd = 'INSERT' then
      execute format('alter policy %I on public.%I with check (%s)', p.policyname, p.tablename, c);
    elsif p.with_check is null then
      execute format('alter policy %I on public.%I using (%s)', p.policyname, p.tablename, q);
    else
      execute format('alter policy %I on public.%I using (%s) with check (%s)', p.policyname, p.tablename, q, c);
    end if;
  end loop;
end $$;

---------------------------------------------------------------------------------------------------------------
-- 4. Salaried day cost on the rota: monthly / days in that month (was monthly x 12 / 365).
---------------------------------------------------------------------------------------------------------------
do $$
declare src text;
begin
  select pg_get_functiondef(p.oid) into src from pg_proc p where p.proname = 'rota_plan' and p.pronamespace = 'public'::regnamespace;
  src := replace(src, '* 12 / 365) as cost', '/ extract(day from (date_trunc(''month'', d.day) + interval ''1 month - 1 day''))) as cost');
  if position('12 / 365' in src) > 0 then raise exception 'patch failed: rota_plan'; end if;
  execute src;
end $$;
