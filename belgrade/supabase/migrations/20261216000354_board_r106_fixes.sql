-- Review round 106: a new start says which department the person joins; a decided swap leaves no "Swap to approve" behind.
begin;
create function public.new_start(old_id uuid, new_rid uuid, new_start date, new_employer uuid, new_agency boolean, p_contract text, p_contract_end date, p_dep uuid)
 returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
declare nid uuid; was text;
begin
  -- round 60: a new start says which contract it is, and a fixed-term or seasonal one says when it ends
  if p_contract is null or p_contract not in ('indefinite', 'fixed_term', 'temporary', 'student', 'supplementary', 'part_time') then
    raise exception 'Choose the contract' using errcode = '23514';
  end if;
  if p_contract in ('fixed_term', 'temporary') and p_contract_end is null then
    raise exception 'A fixed-term or temporary contract needs the date it ends' using errcode = '23514';
  end if;
  if p_contract_end is not null and p_contract_end < new_start then
    raise exception 'The contract ends before the first day' using errcode = '23514';
  end if;
  select contract_type into was from public.people where id = old_id;
  if p_contract = 'part_time' and was is distinct from 'part_time' then
    raise exception 'Set part time on the new record, with its hours a week' using errcode = '23514';
  end if;
  -- round 106: with the department, so the rota, the lists and the messages of the team reach them from the first day
  nid := public.rehire_person(old_id, new_rid, new_start, new_employer, new_agency, p_dep);
  perform set_config('app.linking', 'on', true);
  update public.people set contract_type = p_contract, contract_end = case when p_contract = 'indefinite' then null else p_contract_end end,
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end,
         week_hours = case when was = 'part_time' and p_contract <> 'part_time' then null else week_hours end
   where id = nid;
  perform set_config('app.linking', 'off', true);
  return nid;
end $function$;
revoke all on function public.new_start(uuid, uuid, date, uuid, boolean, text, date, uuid) from public, anon;
grant execute on function public.new_start(uuid, uuid, date, uuid, boolean, text, date, uuid) to authenticated, service_role;
-- a page opened before this version still calls it without a department
create or replace function public.new_start(old_id uuid, new_rid uuid, new_start date, new_employer uuid, new_agency boolean, p_contract text, p_contract_end date)
 returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
begin
  return public.new_start(old_id, new_rid, new_start, new_employer, new_agency, p_contract, p_contract_end, null::uuid);
end $function$;
do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('app.notify_request()', E'    -- the colleague who was asked hears it too, unless the no is their own\n',
     E'    -- decided by one: the others have nothing to approve any more (round 106)\n' ||
     E'    if new.kind = ''swap'' then update public.notifications set read_at = now() where kind = ''swap_approve'' and ref = new.id::text and read_at is null; end if;\n' ||
     E'    -- the colleague who was asked hears it too, unless the no is their own\n')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
end $x$;
commit;
