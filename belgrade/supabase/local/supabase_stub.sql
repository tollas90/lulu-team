-- LOCAL TESTING ONLY. Never run this on the real Supabase project.
-- Recreates the small part of Supabase the migrations rely on, so they can be
-- tested on a plain Postgres: the auth schema, auth.uid(), and the two API roles.

create extension if not exists pgcrypto;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;

create schema if not exists auth;
create table if not exists auth.users (
  id uuid primary key default gen_random_uuid(),
  email text unique,
  email_confirmed_at timestamptz default now(),
  last_sign_in_at timestamptz
);

-- Supabase reads the signed-in user from the request's JWT. Tests set it with
--   set local request.jwt.claim.sub = '<user id>';
create or replace function auth.uid() returns uuid
language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;

grant usage on schema auth to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;

-- Supabase's auth.jwt() returns the request's JWT claims. Tests set them with
--   set local request.jwt.claims = '{"aal": "aal1"}';
-- When a test sets none, this stub (and only this stub) behaves as a session with the second step done.
create or replace function auth.jwt() returns jsonb
language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{"aal": "aal2"}')::jsonb
$$;
grant execute on function auth.jwt() to anon, authenticated, service_role;

-- Supabase gives the API roles default rights on everything created in the public schema; the migrations
-- then take rights away where needed. Do the same here, so a local build has the same rights as the live one.
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
