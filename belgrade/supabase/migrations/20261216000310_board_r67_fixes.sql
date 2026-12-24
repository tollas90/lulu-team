-- Five boards, round 67: nobody moves the first day of the contract terms on their own record. No existing row is changed.
begin;
CREATE OR REPLACE FUNCTION public.set_contract(pid uuid, p_contract text, p_contract_end date, p_week_hours numeric, p_work_days smallint[], p_from date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; closed date; since date := p_from; o record;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  -- nobody moves the days of their own terms either (round 67)
  if pid = app.me() and not app.is_owner() then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if p_from > (now() at time zone 'Europe/Belgrade')::date + 366 then raise exception 'Choose a start date within a year' using errcode = '22023'; end if;
  if p_work_days is not null and cardinality(p_work_days) = 0 then raise exception 'Tick at least one working day' using errcode = '22023'; end if;
  if p_contract in ('fixed_term', 'temporary') and p_contract_end is null then raise exception 'A fixed-term or temporary contract needs the date it ends' using errcode = '23514'; end if;
  -- the same terms with another first day: the days between the old and the new day change too
  select p.contract_type, p.week_hours, p.work_days into o from public.people p where p.id = pid;
  if o.contract_type is not distinct from p_contract and o.week_hours is not distinct from p_week_hours and o.work_days is not distinct from coalesce(p_work_days, o.work_days) then
    select least(p_from, max(t.valid_until) + 1) into since from public.contract_terms t where t.person_id = pid;
    since := coalesce(since, p_from);
  end if;
  rid := coalesce(app.home_on(pid, since), (select p.restaurant_id from public.people p where p.id = pid));
  select max(c.month) into closed from public.payroll_closes c where c.restaurant_id = rid and c.month >= date_trunc('month', since)::date;
  if closed is not null then
    raise exception 'Payroll for % is already closed. The change can start from %', to_char(closed, 'MM.YYYY'),
      to_char((closed + interval '1 month')::date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  perform set_config('app.terms_from', p_from::text, true);
  perform set_config('app.terms_moved', 'on', true);
  update public.people set contract_type = p_contract, contract_end = p_contract_end, week_hours = p_week_hours, work_days = coalesce(p_work_days, work_days),
         employment_type = case when p_contract in ('temporary', 'student', 'supplementary') then 'casual' else 'employee' end
   where id = pid;
  if not found then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  perform set_config('app.terms_from', '', true);
  perform set_config('app.terms_moved', '', true);
  return jsonb_build_object('person_id', pid, 'from', p_from);
end $function$;
commit;
