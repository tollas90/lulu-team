-- Staff see only their own personal record. Colleagues appear to them by name and department only,
-- for the published rota and for naming a colleague in a swap. Contact details, dates, contract and
-- leave of other people stay visible to managers and HR only.

drop policy members_read on public.people;
create policy own_or_manager_read on public.people for select to authenticated
  using (user_id = auth.uid()
         or app.is_manager(restaurant_id)
         or app.is_hr(restaurant_id));

-- Names for the rota: id, name and department of everyone in the restaurants you belong to.
create or replace view public.colleagues as
select p.id, p.restaurant_id, p.full_name, p.department_id
from public.people p
where app.is_member(p.restaurant_id)
  and (p.end_date is null or p.end_date >= current_date);

revoke all on public.colleagues from anon;
grant select on public.colleagues to authenticated;
