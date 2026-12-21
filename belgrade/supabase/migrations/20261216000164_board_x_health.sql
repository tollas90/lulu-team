-- Package X, first part (21 Dec): system health checks and the owners' "Settings only you can fill" list.
-- X1 app.health_check(): scheduled jobs, database size, old unread notifications, daily closes, database version.
--    public.health_report() shows it to owners, the CEO and group HR.
-- X2 cron belgrade-health (06:15 UTC): one notification per owner a day when a check is not ok.
-- X3 setup_report(): what is still missing before go-live; set_setup_flag() lets an owner tick the manual items.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000164'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000164 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.group_settings add column if not exists critical_items_confirmed boolean not null default false;
alter table public.group_settings add column if not exists privacy_text_checked boolean not null default false;
alter table public.group_settings add column if not exists pro_plan_confirmed boolean not null default false;
alter table public.group_settings add column if not exists staging_confirmed boolean not null default false;
-- who ticked each manual item and when: {"key": {"by": person id, "at": time}}
alter table public.group_settings add column if not exists setup_flags jsonb not null default '{}'::jsonb;

-- X1 ok: true = fine, false = problem, null = information only or not available here
create or replace function app.health_check()
returns table ("check" text, ok boolean, detail_en text, detail_sr text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare bad text; n int; used numeric; max_mb integer; v text; waiting text;
begin
  -- scheduled jobs: a failed run in the last 26 hours, or no good run inside the job's own window
  "check" := 'jobs';
  if to_regclass('cron.job') is null or to_regclass('cron.job_run_details') is null then
    ok := null; detail_en := 'scheduler not available'; detail_sr := 'raspored poslova nije dostupan';
  else
    execute $q$
      select count(*)::int, string_agg(j.jobname, ', ' order by j.jobname) filter (where
               exists (select 1 from cron.job_run_details d where d.jobid = j.jobid and d.status = 'failed' and d.start_time > now() - interval '26 hours')
               or (exists (select 1 from cron.job_run_details d where d.jobid = j.jobid and d.start_time < now() - w.win)
                   and not exists (select 1 from cron.job_run_details d where d.jobid = j.jobid and d.status = 'succeeded' and d.start_time >= now() - w.win)))
        from cron.job j
        cross join lateral (select case when split_part(j.schedule, ' ', 3) <> '*' then interval '32 days'
                                        when split_part(j.schedule, ' ', 5) <> '*' then interval '8 days'
                                        else interval '26 hours' end as win) w
       where j.jobname like 'belgrade-%' $q$ into n, bad;
    ok := n > 0 and bad is null;
    detail_en := case when n = 0 then 'No scheduled jobs found' when bad is null then format('All %s scheduled jobs are running', n) else 'Failed or missed: ' || bad end;
    detail_sr := case when n = 0 then 'Nema zakazanih poslova' when bad is null then format('Svi zakazani poslovi rade (%s)', n) else 'Greška ili preskočeno: ' || bad end;
  end if;
  return next;

  "check" := 'db_size';
  used := pg_database_size(current_database()) / 1048576.0;
  select g.db_limit_mb into max_mb from public.group_settings g limit 1;
  ok := coalesce(used < 0.8 * nullif(max_mb, 0), true);
  detail_en := format('%s MB of %s MB used', round(used), max_mb);
  detail_sr := format('Zauzeto %s MB od %s MB', round(used), max_mb);
  return next;

  "check" := 'notifications';
  select count(*)::int into n from public.notifications x where x.read_at is null and x.created_at < now() - interval '30 days';
  ok := null;
  detail_en := format('Notifications not read for over 30 days: %s', n);
  detail_sr := format('Obaveštenja nepročitana duže od 30 dana: %s', n);
  return next;

  -- a restaurant is trading once it has closed a day; before that there is nothing to miss
  "check" := 'closes';
  select string_agg(r.name, ', ' order by r.name) filter (where c.last < now() - interval '3 days'),
         string_agg(r.name, ', ' order by r.name) filter (where c.last is null)
    into bad, waiting
    from public.restaurants r
    left join lateral (select max(d.closed_at) as last from public.daily_closes d where d.restaurant_id = r.id) c on true
   where r.active and r.kind <> 'head_office';
  ok := bad is null;
  detail_en := coalesce('No end-of-day close for over 3 days: ' || bad, 'End-of-day closes are up to date')
               || coalesce('. No close yet: ' || waiting, '');
  detail_sr := coalesce('Nema zaključenja dana duže od 3 dana: ' || bad, 'Zaključenja dana su ažurna')
               || coalesce('. Još nema zaključenja: ' || waiting, '');
  return next;

  "check" := 'migrations';
  v := null;
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select max(version) from supabase_migrations.schema_migrations' into v;
  end if;
  ok := null;
  detail_en := coalesce('Database version ' || v, 'Database version not available');
  detail_sr := coalesce('Verzija baze ' || v, 'Verzija baze nije dostupna');
  return next;
end $$;
revoke all on function app.health_check() from public, anon, authenticated;

create or replace function public.health_report()
returns table ("check" text, ok boolean, detail_en text, detail_sr text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not app.is_group_hr() then raise exception 'Only owners, the CEO and group HR can see this' using errcode = '42501'; end if;
  return query select * from app.health_check();
end $$;
revoke all on function public.health_report() from public, anon;
grant execute on function public.health_report() to authenticated;

-- X2
create or replace function app.health_alert() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int; b_en text; b_sr text; today text := ((now() at time zone 'Europe/Belgrade')::date)::text; sent int;
begin
  select count(*)::int, string_agg(h.detail_en, '. '), string_agg(h.detail_sr, '. ') into n, b_en, b_sr
    from app.health_check() h where h.ok is false;
  if n = 0 then return 0; end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select p.id, 'health', today,
         format('System check: %s %s', n, case when n = 1 then 'problem' else 'problems' end), b_en,
         format('Provera sistema: %s %s', n, case when n % 10 = 1 and n % 100 <> 11 then 'problem' else 'problema' end), b_sr, '#/health'
    from public.people p
   where (p.end_date is null or p.end_date >= today::date)
     and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role::text = 'owner' and ra.restaurant_id is null)
     and not exists (select 1 from public.notifications x where x.person_id = p.id and x.kind = 'health' and x.ref = today);
  get diagnostics sent = row_count;
  return sent;
end $$;
revoke all on function app.health_alert() from public, anon, authenticated;

-- X3 one row per thing to fill; the app writes the words
create or replace function public.setup_report()
returns table (key text, ref_id uuid, name text, done boolean, n integer, missing text[], by_name text, at timestamptz)
language plpgsql stable security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.is_group_hr() then raise exception 'Only owners, the CEO and group HR can see this' using errcode = '42501'; end if;
  return query
    select 'company'::text, c.id, c.name, cardinality(m.miss) = 0, cardinality(m.miss), m.miss, null::text, null::timestamptz
      from public.companies c
      cross join lateral (select array_remove(array[
             case when coalesce(trim(c.pib), '') = '' then 'pib' end, case when coalesce(trim(c.mb), '') = '' then 'mb' end,
             case when coalesce(trim(c.signatory_name), '') = '' then 'signatory' end, case when coalesce(trim(c.court_city), '') = '' then 'court' end], null) as miss) m
     order by c.name;
  return query select 'min_wage'::text, null::uuid, null::text, (public.min_wage_now() ->> 'amount') is not null, null::int, null::text[], null::text, null::timestamptz;
  return query
    select k.k, null::uuid, null::text, k.v, null::int, null::text[], p.full_name, (g.setup_flags -> k.k ->> 'at')::timestamptz
      from public.group_settings g
      cross join lateral (values (1, 'critical_items_confirmed', g.critical_items_confirmed), (2, 'privacy_text_checked', g.privacy_text_checked),
                                 (3, 'pro_plan_confirmed', g.pro_plan_confirmed), (4, 'staging_confirmed', g.staging_confirmed)) k(o, k, v)
      left join public.people p on k.v and p.id = (g.setup_flags -> k.k ->> 'by')::uuid
     order by k.o;
  return query
    select 'sifra'::text, r.id, r.name, x.miss = 0, x.miss, null::text[], null::text, null::timestamptz
      from public.restaurants r
      cross join lateral (select count(*)::int as total, count(*) filter (where coalesce(trim(q.payroll_no), '') = '')::int as miss
                            from public.people q where q.restaurant_id = r.id and not q.agency and not q.is_system
                             and (q.end_date is null or q.end_date >= today)) x
     where r.active and x.total > 0
     order by r.name;
  return query
    select k.k, r.id, r.name, k.v, null::int, null::text[], null::text, null::timestamptz
      from public.restaurants r
      cross join lateral (values (1, 'float', r.standard_float is not null),
                                 (2, 'location', r.clock_anywhere or (r.latitude is not null and r.longitude is not null))) k(o, k, v)
     where r.active and r.kind <> 'head_office'
     order by k.o, r.name;
end $$;
revoke all on function public.setup_report() from public, anon;
grant execute on function public.setup_report() to authenticated;

create or replace function public.set_setup_flag(key text, done boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_owner() then raise exception 'Only an owner can mark this' using errcode = '42501'; end if;
  if set_setup_flag.key is null or set_setup_flag.done is null
     or set_setup_flag.key not in ('critical_items_confirmed', 'privacy_text_checked', 'pro_plan_confirmed', 'staging_confirmed') then
    raise exception 'Unknown item' using errcode = '22023';
  end if;
  execute format('update public.group_settings set %I = $1, setup_flags = case when $1 then setup_flags || jsonb_build_object($2, jsonb_build_object(''by'', $3, ''at'', now())) else setup_flags - $2 end where id', set_setup_flag.key)
    using set_setup_flag.done, set_setup_flag.key, app.me();
end $$;
revoke all on function public.set_setup_flag(text, boolean) from public, anon;
grant execute on function public.set_setup_flag(text, boolean) to authenticated;

do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-health';
    perform cron.schedule('belgrade-health', '15 6 * * *', 'select app.health_alert()');
  end if;
end $cron$;

commit;
