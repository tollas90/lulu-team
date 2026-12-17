-- Copy protection, step 3 (Zsolt, 17 Dec): limits and an alert on unusual use of the data service.
-- A guard.api_check runs before every data-service call that can change something (POST, PATCH, DELETE: every
--   function call and every save). It counts calls per signed-in person, or per internet address when nobody is
--   signed in, per minute. Above 300 a minute for a signed-in person (120 per address without a sign-in) the
--   call is refused with "Too many requests" until the minute is over. A person using the app never comes near this:
--   a page makes a handful of calls.
-- B The first time someone reaches the limit on a day, every owner gets a notification naming them.
-- C Plain reads (GET) cannot be counted: Supabase runs them read-only. What they can see is still decided by the
--   access rules, row by row.
-- D If it ever gets in the way, one line turns it off:
--     alter role authenticator reset pgrst.db_pre_request; notify pgrst, 'reload config';
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000132'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000132 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
-- Counts by minute. Unlogged: fast, and losing them in a restart does no harm.
create unlogged table if not exists app.api_use (
  who text not null,
  minute timestamptz not null,
  n int not null default 0,
  primary key (who, minute)
);
alter table app.api_use enable row level security;
alter table app.api_use force row level security;
revoke all on app.api_use from public, anon, authenticated;

-- Its own small schema, so the data service can run the check for people who are not signed in
-- without opening anything else in app.
create schema if not exists guard;
revoke all on schema guard from public;
grant usage on schema guard to anon, authenticated, service_role;

create or replace function app.api_limit(signed_in boolean) returns int language sql immutable as $$
  select case when signed_in then 300 else 120 end $$;

create or replace function guard.api_check() returns void
  language plpgsql security definer set search_path = public, pg_temp as $$
declare
  m text := upper(coalesce(current_setting('request.method', true), ''));
  claims jsonb;
  uid uuid;
  ip text;
  key text;
  lim int;
  cur int := 0;
  now_n int := 0;
  bucket timestamptz := date_trunc('minute', now());
begin
  if m in ('', 'GET', 'HEAD', 'OPTIONS') then return; end if;
  begin
    claims := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
    if coalesce(claims->>'role', '') = 'service_role' then return; end if;
    uid := auth.uid();
    ip := trim(split_part(coalesce(nullif(current_setting('request.headers', true), '')::jsonb->>'x-forwarded-for', ''), ',', 1));
    key := coalesce(uid::text, 'ip:' || nullif(ip, ''), 'anon');
    lim := app.api_limit(uid is not null);
    select n into cur from app.api_use where who = key and minute = bucket;
    cur := coalesce(cur, 0);
  exception when others then
    return;   -- a fault in counting never blocks anyone
  end;
  if cur >= lim then
    raise sqlstate 'PGRST' using
      message = json_build_object('code', 'too_many', 'message', 'Too many requests. Wait a minute, then try again.')::text,
      detail = json_build_object('status', 429, 'headers', json_build_object('Retry-After', '60'))::text;
  end if;
  begin
    insert into app.api_use (who, minute, n) values (key, bucket, 1)
      on conflict (who, minute) do update set n = app.api_use.n + 1
      returning n into now_n;
    -- The call that reaches the limit is let through and raises the alert: a refused call would undo it.
    if now_n = lim then perform app.api_alert(key, uid, lim); end if;
  exception when others then
    return;
  end;
end $$;
revoke all on function guard.api_check() from public;
grant execute on function guard.api_check() to anon, authenticated, service_role;

-- B ---------------------------------------------------------------------------------------------------------
create or replace function app.api_alert(key text, uid uuid, lim int) returns void
  language plpgsql security definer set search_path = public, pg_temp as $$
declare
  who_en text; who_sr text; pid uuid;
  d text := ((now() at time zone 'Europe/Belgrade')::date)::text;
begin
  select p.full_name into who_en from public.people p where uid is not null and p.user_id = uid limit 1;
  who_en := coalesce(who_en, case when uid is null then 'someone who is not signed in (' || replace(key, 'ip:', 'address ') || ')' else 'a signed-in account with no person record' end);
  who_sr := case when uid is null then 'neko ko nije prijavljen (' || replace(key, 'ip:', 'adresa ') || ')' else who_en end;
  for pid in select distinct p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.role::text = 'owner' and ra.restaurant_id is null and app.role_live(ra)
        and p.user_id is not null and (p.end_date is null or p.end_date >= current_date) loop
    perform app.notify(pid, 'unusual_use', key || ':' || d,
      'Unusual use of the app',
      who_en || ' made ' || lim || ' requests in one minute. More were held back until the minute was over. If this is not expected, change their access.',
      'Neuobičajeno korišćenje aplikacije',
      who_sr || ' je poslao ' || lim || ' zahteva u jednom minutu. Ostali su zadržani do isteka minuta. Ako ovo nije očekivano, promenite pristup.',
      '#/');
  end loop;
end $$;
revoke all on function app.api_alert(text, uuid, int) from public, anon, authenticated;

-- Old counts go every hour.
create or replace function app.trim_api_use() returns void language sql security definer set search_path = public, pg_temp as $$
  delete from app.api_use where minute < now() - interval '2 hours' $$;
revoke all on function app.trim_api_use() from public, anon, authenticated;
do $c$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-api-use';
    perform cron.schedule('belgrade-api-use', '7 * * * *', 'select app.trim_api_use()');
  end if;
end $c$;

-- Switch it on for the data service.
do $r$ begin
  if exists (select 1 from pg_roles where rolname = 'authenticator') then
    execute 'alter role authenticator set pgrst.db_pre_request = ''guard.api_check''';
    perform pg_notify('pgrst', 'reload config');
  end if;
end $r$;

commit;
