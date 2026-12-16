-- 16 Dec 2026 (Zsolt): sickness is not planned ahead, so staff do not ask for it in the app: they call their
-- manager, and the manager records it (manager_record policy, approved straight away). Staff requests stay pending only.
drop policy if exists own_insert on public.requests;
create policy own_insert on public.requests for insert to authenticated
  with check (person_id = app.me() and app.is_member(restaurant_id) and decided_by is null and swap_agreed_at is null
              and status = 'pending' and kind <> 'sick');
