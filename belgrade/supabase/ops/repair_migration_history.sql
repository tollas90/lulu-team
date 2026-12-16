-- One-time (16 Dec 2026, simplify board decision 12): the 41 old migration files were squashed into
-- migrations/20261216000100_baseline.sql. The live database already has everything in it, so the live
-- history is set to "baseline applied" without running it. After this, 'supabase db push' applies only
-- files newer than the baseline. (The old 41-row history is in migrations_archive/ if it is ever needed.)
begin;
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text);
delete from supabase_migrations.schema_migrations where version < '20261216000100';
insert into supabase_migrations.schema_migrations (version, name) values ('20261216000100', 'baseline')
on conflict (version) do nothing;
commit;
