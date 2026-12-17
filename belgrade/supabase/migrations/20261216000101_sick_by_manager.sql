-- 16 Dec 2026 (Zsolt): sickness is not planned ahead, so staff do not ask for it in the app: they call their
-- manager, and the manager records it (manager_record policy, approved straight away). Staff requests stay pending only.
-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000101'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000101 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

drop policy if exists own_insert on public.requests;
create policy own_insert on public.requests for insert to authenticated
  with check (person_id = app.me() and app.is_member(restaurant_id) and decided_by is null and swap_agreed_at is null
              and status = 'pending' and kind <> 'sick');
