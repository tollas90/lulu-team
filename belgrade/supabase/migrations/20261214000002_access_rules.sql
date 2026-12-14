-- Belgrade group back office: who may see and change what (row level security)
--
--   staff         own restaurant: colleagues' names, published rota, own hours and requests
--   manager       their restaurant: rota, hours, requests, Close the day; asks for pay changes, sees no pay figures
--   gm            as manager, plus pay rates and approving pay changes for their restaurant
--   area_manager  as manager, for each restaurant they are assigned to
--   group_hr      every restaurant: people, pay, requests
--   owner         everything, plus group settings and the labour rules switch

-- Nobody signed out reaches any table.
revoke all on all tables in schema public from anon;

grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage on all sequences in schema public to authenticated;
grant execute on all functions in schema app to authenticated;

do $$
declare t text;
begin
  foreach t in array array['rule_packs', 'group_settings', 'public_holidays', 'restaurants', 'departments', 'people',
                           'role_assignments', 'rota_weeks', 'shifts', 'hours', 'requests', 'pay_rates',
                           'pay_changes', 'daily_closes', 'daily_summary', 'audit_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
  end loop;
end $$;

-- Reference data: everyone signed in reads; only the owner changes.
create policy read_all   on public.rule_packs      for select to authenticated using (true);
create policy owner_all  on public.rule_packs      for all    to authenticated using (app.is_owner()) with check (app.is_owner());
create policy read_all   on public.public_holidays for select to authenticated using (true);
create policy owner_all  on public.public_holidays for all    to authenticated using (app.is_owner()) with check (app.is_owner());
create policy read_all   on public.group_settings  for select to authenticated using (true);
create policy owner_upd  on public.group_settings  for update to authenticated using (app.is_owner()) with check (app.is_owner());

-- Restaurants
create policy members_read on public.restaurants for select to authenticated using (app.is_member(id));
create policy owner_write  on public.restaurants for all    to authenticated using (app.is_owner()) with check (app.is_owner());

-- Departments
create policy members_read  on public.departments for select to authenticated using (app.is_member(restaurant_id));
create policy manager_write on public.departments for all    to authenticated
  using (app.is_manager(restaurant_id)) with check (app.is_manager(restaurant_id));

-- People: colleagues see each other's names (rota, swaps); managers and HR change records.
create policy members_read on public.people for select to authenticated
  using (app.is_member(restaurant_id) or app.has_role(restaurant_id, array['group_hr']::public.app_role[]));
create policy manager_write on public.people for insert to authenticated
  with check (app.is_manager(restaurant_id) or app.is_hr(restaurant_id));
create policy manager_update on public.people for update to authenticated
  using (app.is_manager(restaurant_id) or app.is_hr(restaurant_id))
  with check (app.is_manager(restaurant_id) or app.is_hr(restaurant_id));
create policy hr_delete on public.people for delete to authenticated using (app.is_hr(restaurant_id));

-- Roles: see your own; HR-level gives roles below owner, only the owner makes owners.
create policy own_or_hr_read on public.role_assignments for select to authenticated
  using (person_id = app.me() or app.is_hr(restaurant_id) or app.is_owner());
create policy hr_write on public.role_assignments for all to authenticated
  using (app.is_owner() or (role <> 'owner' and restaurant_id is not null and app.is_hr(restaurant_id)))
  with check (app.is_owner() or (role <> 'owner' and restaurant_id is not null and app.is_hr(restaurant_id)));

-- Rota weeks and shifts: staff see published and locked weeks; managers see and edit drafts.
create policy members_read on public.rota_weeks for select to authenticated
  using (app.is_manager(restaurant_id) or (app.is_member(restaurant_id) and status <> 'draft'));
create policy manager_write on public.rota_weeks for all to authenticated
  using (app.is_manager(restaurant_id)) with check (app.is_manager(restaurant_id));

create policy members_read on public.shifts for select to authenticated
  using (app.is_manager(restaurant_id)
         or (app.is_member(restaurant_id) and exists (
               select 1 from public.rota_weeks w
               where w.restaurant_id = shifts.restaurant_id
                 and w.week_start = shifts.work_date - (extract(isodow from shifts.work_date)::int - 1)
                 and w.status <> 'draft')));
-- A locked week cannot be changed.
create policy manager_write on public.shifts for all to authenticated
  using (app.is_manager(restaurant_id) and not exists (
           select 1 from public.rota_weeks w
           where w.restaurant_id = shifts.restaurant_id
             and w.week_start = shifts.work_date - (extract(isodow from shifts.work_date)::int - 1)
             and w.status = 'locked'))
  with check (app.is_manager(restaurant_id) and not exists (
           select 1 from public.rota_weeks w
           where w.restaurant_id = shifts.restaurant_id
             and w.week_start = shifts.work_date - (extract(isodow from shifts.work_date)::int - 1)
             and w.status = 'locked'));

-- Hours: staff see their own; managers confirm their restaurant's.
create policy own_or_manager_read on public.hours for select to authenticated
  using (person_id = app.me() or app.is_manager(restaurant_id) or app.is_hr(restaurant_id));
create policy manager_write on public.hours for all to authenticated
  using (app.is_manager(restaurant_id)) with check (app.is_manager(restaurant_id));

-- Requests: staff file their own and see their own and those naming them in a swap;
-- managers decide, but never their own request (also enforced by a check on the table).
create policy own_or_manager_read on public.requests for select to authenticated
  using (person_id = app.me() or swap_person_id = app.me() or app.is_manager(restaurant_id) or app.is_hr(restaurant_id));
create policy own_insert on public.requests for insert to authenticated
  with check (person_id = app.me() and app.is_member(restaurant_id) and status = 'pending'
              and decided_by is null and swap_agreed_at is null);
create policy manager_decide on public.requests for update to authenticated
  using (app.is_manager(restaurant_id) and person_id <> app.me())
  with check (app.is_manager(restaurant_id) and person_id <> app.me()
              and (decided_by is null or decided_by = app.me()));

-- Pay rates: HR level only. Managers never see pay figures.
create policy hr_all on public.pay_rates for all to authenticated
  using (app.is_hr(restaurant_id)) with check (app.is_hr(restaurant_id));

-- Pay changes: managers ask and see what they asked for; HR level sees all and decides,
-- never on a request they made themselves (also enforced by a check on the table).
create policy own_or_hr_read on public.pay_changes for select to authenticated
  using (requested_by = app.me() or app.is_hr(restaurant_id));
create policy manager_request on public.pay_changes for insert to authenticated
  with check ((app.is_manager(restaurant_id) or app.is_hr(restaurant_id))
              and requested_by = app.me() and status = 'pending' and decided_by is null);
create policy hr_decide on public.pay_changes for update to authenticated
  using (app.is_hr(restaurant_id) and requested_by <> app.me())
  with check (app.is_hr(restaurant_id) and requested_by <> app.me() and decided_by = app.me());

-- Close the day: managers of the restaurant. Rows are corrected, never deleted, except by the owner.
create policy manager_read on public.daily_closes for select to authenticated
  using (app.is_manager(restaurant_id) or app.is_hr(restaurant_id));
create policy manager_insert on public.daily_closes for insert to authenticated
  with check (app.is_manager(restaurant_id) and closed_by = app.me());
create policy manager_update on public.daily_closes for update to authenticated
  using (app.is_manager(restaurant_id)) with check (app.is_manager(restaurant_id));
create policy owner_delete on public.daily_closes for delete to authenticated using (app.is_owner());

-- Mother board: GM of the restaurant, its area manager, group HR and the owner. Written only by the nightly job.
create policy board_read on public.daily_summary for select to authenticated
  using (app.has_role(restaurant_id, array['gm', 'area_manager', 'group_hr', 'owner']::public.app_role[]));

-- Audit log: owner and group HR read; nobody edits.
create policy audit_read on public.audit_log for select to authenticated
  using (app.has_role(null, array['owner', 'group_hr']::public.app_role[]));
revoke insert, update, delete on public.audit_log from authenticated;
revoke insert, update, delete on public.daily_summary from authenticated;
