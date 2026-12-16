-- One-time: make the live migration history match the repo's migration files (live schema verified identical 15 Dec 2026).
-- After this, 'supabase db push' applies only files newer than the newest repo file.
begin;
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text);
delete from supabase_migrations.schema_migrations;
insert into supabase_migrations.schema_migrations (version, name) values
  ('20261214000001', 'core'),
  ('20261214000002', 'access_rules'),
  ('20261214000003', 'labour_rules'),
  ('20261214000004', 'staff_privacy'),
  ('20261214000005', 'sign_in'),
  ('20261215000006', 'logins_and_reports'),
  ('20261216000007', 'board_review_fixes'),
  ('20261216000008', 'labour_cost_and_breaks'),
  ('20261216000009', 'clock_in'),
  ('20261216000010', 'rota_notes_and_plan'),
  ('20261216000011', 'clock_test_mode'),
  ('20261216000012', 'close_detail'),
  ('20261216000013', 'bug_hunt_fixes'),
  ('20261216000014', 'open_items'),
  ('20261216000015', 'review_360'),
  ('20261216000016', 'money'),
  ('20261216000017', 'people_and_law'),
  ('20261216000018', 'bug_hunt_2'),
  ('20261216000019', 'my_details'),
  ('20261216000020', 'bug_hunt_3'),
  ('20261216000021', 'hotfix_grants'),
  ('20261216000022', 'bug_hunt_4'),
  ('20261216000023', 'group_doors'),
  ('20261216000024', 'access_presets'),
  ('20261216000025', 'access_everywhere'),
  ('20261216000026', 'rota_structure'),
  ('20261216000027', 'review_fixes'),
  ('20261216000028', 'supervisor_level'),
  ('20261216000029', 'group_decisions'),
  ('20261216000030', 'costs_payroll_notifications'),
  ('20261216000031', 'push_keys'),
  ('20261216000032', 'back_office_off_rota'),
  ('20261216000033', 'ux_never_stuck'),
  ('20261216000034', 'report_speed'),
  ('20261216000035', 'leave_left_many'),
  ('20261216000036', 'hours_figures_locked'),
  ('20261216000037', 'push_claim'),
  ('20261216000038', 'payroll_trust'),
  ('20261216000039', 'legal_limits'),
  ('20261216000040', 'fewer_steps'),
  ('20261216000041', 'lighter_underneath');
commit;
