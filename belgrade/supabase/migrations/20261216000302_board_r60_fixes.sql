-- Five boards, round 60: a manager who has left no longer reads the restaurant; a lead who moves stops leading; a turned-down rate
-- can be asked again; a new start says its contract and end date. No existing row is changed.
begin;
create or replace function app.gm_or_manager(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  -- round 60: not after their last day (app.me() stays valid 90 days for their own papers)
  select exists (select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
                  where p.id = app.me() and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
                    and ra.role::text in ('gm', 'manager', 'area_manager')
                    and (ra.restaurant_id = rid or ra.restaurant_id is null) and app.role_live(ra))
$$;
create or replace function app.is_gm(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  -- round 60: not after their last day
  select coalesce(app.strong_session() and exists (select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
    where p.id = app.me() and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and ra.restaurant_id = rid and ra.role::text in ('gm', 'owner') and app.role_live(ra)), false)
$$;
CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; the GM ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.guard_pay_rates()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op <> 'DELETE' and new.hourly_rate > 5000 and (tg_op = 'INSERT' or new.hourly_rate is distinct from old.hourly_rate) then
    raise exception 'An hourly rate over 5,000 RSD is not accepted: for a monthly salary choose a monthly amount' using errcode = '23514';
  end if;
  if not app.is_owner() then
    if coalesce(new.person_id, old.person_id) = app.me() then
      raise exception 'You cannot set your own pay. HR or the owner does it' using errcode = '42501';
    end if;
    if app.person_rank(coalesce(new.person_id, old.person_id)) >= app.my_rank(coalesce(new.restaurant_id, old.restaurant_id)) then
      raise exception 'You cannot set pay for someone at your level or above' using errcode = '42501';
    end if;
  end if;
  select max(w.week_start) + 6 into last_locked from public.rota_weeks w
   where w.restaurant_id = coalesce(new.restaurant_id, old.restaurant_id) and w.status = 'locked';
  if last_locked is not null and not (tg_op = 'UPDATE' and old.status = 'pending' and new.status in ('approved', 'rejected')
       and row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
           is not distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross)) and (
       (tg_op <> 'INSERT' and old.effective_from <= last_locked and old.status = 'approved')
    or (tg_op <> 'DELETE' and new.effective_from <= last_locked)) then
    raise exception 'Pay up to % is locked with its week. Date the new rate from % or later, or ask HR to reopen the week',
      to_char(last_locked, 'DD.MM.YYYY'), to_char(last_locked + 1, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    if old.status = 'approved' and not app.is_group_hr() then
      raise exception 'An approved rate is removed by group HR' using errcode = '42501';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    new.set_by := app.me();
    new.set_at := now();
    -- every new rate waits for a second person (group HR or owner) to approve it
    new.status := 'pending'; new.approved_by := null; new.approved_at := null;
    if not (app.is_group_hr() or app.is_owner()) then new.import_id := null; end if;
    return new;
  end if;
  -- round 60: a rate that was turned down can be asked again for the same day, with a new figure
  if old.status = 'rejected' and new.status = 'rejected' then
    new.status := 'pending'; new.set_by := app.me(); new.set_at := now(); new.approved_by := null; new.approved_at := null; new.import_id := null;
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  new.import_id := old.import_id;
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    new.status := 'pending';
    new.set_by := app.me(); new.set_at := now();
    new.import_id := null;
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' or new.status not in ('approved', 'rejected') then
      raise exception 'Only a waiting rate can be approved or turned down' using errcode = '42501';
    end if;
    if not app.is_group_hr() then
      raise exception 'Group HR approves pay rates' using errcode = '42501';
    end if;
    if old.set_by = app.me() then
      raise exception 'Someone else must approve a rate you asked for' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can approve their pay' using errcode = '42501';
    end if;
    new.approved_by := app.me(); new.approved_at := now();
  else
    new.approved_by := old.approved_by; new.approved_at := old.approved_at;
  end if;
  return new;
end $function$;
create or replace function public.new_start(old_id uuid, new_rid uuid, new_start date, new_employer uuid, new_agency boolean, p_contract text, p_contract_end date)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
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
  nid := public.rehire_person(old_id, new_rid, new_start, new_employer, new_agency);
  perform set_config('app.linking', 'on', true);
  update public.people set contract_type = p_contract, contract_end = case when p_contract = 'indefinite' then null else p_contract_end end,
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end,
         week_hours = case when was = 'part_time' and p_contract <> 'part_time' then null else week_hours end
   where id = nid;
  perform set_config('app.linking', 'off', true);
  return nid;
end $$;
revoke all on function public.new_start(uuid, uuid, date, uuid, boolean, text, date) from public, anon;
grant execute on function public.new_start(uuid, uuid, date, uuid, boolean, text, date) to authenticated, service_role;
commit;
