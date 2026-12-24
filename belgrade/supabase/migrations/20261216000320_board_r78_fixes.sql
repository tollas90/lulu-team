-- Round 78: public.give_check gives a published check that belongs to no procedure to the people of its restaurants and department.
begin;
-- a check with no procedure is given to the people of its restaurants and department when the publisher asks for it (round 78)
create function public.give_check(p_id uuid) returns integer language plpgsql security definer set search_path = public, pg_temp as $f$
declare x public.checks; r record; n int := 0;
begin
  select * into x from public.checks where id = p_id;
  if x.id is null or x.status <> 'published' then raise exception 'This check is no longer there' using errcode = '22023'; end if;
  if app.me() is null or not app.sop_may_publish(x.restaurant_ids) then
    raise exception 'A GM publishes for their own restaurant; group HR or an owner for all restaurants' using errcode = '42501';
  end if;
  for r in select u.person_id from app.sop_audience(jsonb_populate_record(null::public.sops, jsonb_build_object('dept', x.dept, 'restaurant_ids', x.restaurant_ids))) u loop
    if app.check_task_for(x, r.person_id) then n := n + 1; end if;
  end loop;
  return n;
end $f$;
revoke all on function public.give_check(uuid) from public, anon;
grant execute on function public.give_check(uuid) to authenticated;
commit;
