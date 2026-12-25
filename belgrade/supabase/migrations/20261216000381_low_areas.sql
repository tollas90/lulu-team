-- v248: the low-scoring areas of round 125. No new rights.

-- the chefs hear about a swap in their kitchen, not only the managers
CREATE OR REPLACE FUNCTION public.agree_swap(req uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record; who text; mate text;
begin
  update public.requests set swap_agreed_at = now()
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending' and swap_agreed_at is null
  returning * into r;
  if r is null then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
  select full_name into who from public.people where id = r.person_id;
  select full_name into mate from public.people where id = r.swap_person_id;
  -- the managers decide (decision 8); the person who asked hears that the colleague said yes
  perform app.notify(r.person_id, 'swap_agreed', r.id::text, 'Swap: colleague agreed',
    format('%s agreed to take your shift on %s. It is approved next.', mate, app.day_en(r.start_date)),
    'Zamena: kolega je pristao',
    format('%s je pristao/la da preuzme tvoju smenu %s. Sledeće je odobrenje.', mate, app.day_sr0(r.start_date)), '#/leave');
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'swap_approve', r.id::text, 'Swap to approve',
         format('%s gives their shift on %s to %s. Approve it to change the rota.', who, app.day_en(r.start_date), mate),
         'Zamena za odobrenje',
         format('%s daje smenu %s osobi %s. Odobri da bi se raspored promenio.', who, app.day_sr(r.start_date), mate),
         '#/requests'
    from public.role_assignments ra
   where ra.restaurant_id = r.restaurant_id and ra.role in ('gm', 'manager') and app.role_live(ra)
     and ra.person_id not in (r.person_id, r.swap_person_id)
  on conflict do nothing;
  -- a swap inside the kitchen: its chefs decide it too
  perform app.notify(c.id, 'swap_approve', r.id::text, 'Swap to approve',
      format('%s gives their shift on %s to %s. Approve it to change the rota.', who, app.day_en(r.start_date), mate),
      'Zamena za odobrenje', format('%s daje smenu %s osobi %s. Odobri da bi se raspored promenio.', who, app.day_sr(r.start_date), mate), '#/lead')
    from public.people c
   where c.restaurant_id = r.restaurant_id and (c.head_chef or c.sous_chef) and c.id not in (r.person_id, r.swap_person_id)
     and (c.end_date is null or c.end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and (select bool_and(d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding')) from public.people p join public.departments d on d.id = p.department_id where p.id in (r.person_id, r.swap_person_id))
     and not exists (select 1 from public.people p where p.id in (r.person_id, r.swap_person_id) and (p.head_chef or (p.sous_chef and not c.head_chef)));
end $function$;

-- approved by a manager or by a chef: the notice says only what counts
CREATE OR REPLACE FUNCTION app.notify_swap_done()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare who text;
begin
  if new.kind = 'swap' and new.status = 'approved' and old.status is distinct from 'approved' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap_done', new.id::text, 'Shift is yours',
      format('The swap is approved: you work %s''s shift on %s.', who, app.day_en(new.start_date)),
      'Smena je tvoja',
      format('Zamena je odobrena: radiš smenu osobe %s %s.', who, app.day_sr0(new.start_date)), '#/');
  end if;
  return null;
end $function$;

-- a chef who may not decide this one reads who does
CREATE OR REPLACE FUNCTION public.lead_decide(req uuid, yes boolean, why text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r public.requests;
begin
  select * into r from public.requests where id = req for update;
  if r.id is null or not coalesce(app.chef_decides(r), false) then raise exception '%', case when app.is_head_chef() then 'This request is decided by a manager or the head chef' else 'The head chef decides days off, annual leave and swaps of the kitchen' end using errcode = '42501'; end if;
  if r.status <> 'pending' then raise exception 'This request was already decided or cancelled. Refresh to see it.' using errcode = '23505'; end if;
  if yes and r.kind = 'swap' and r.swap_agreed_at is null then raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514'; end if;
  if yes and r.start_date < app.business_day() then raise exception 'The day has passed' using errcode = '23514'; end if;
  if not yes and length(btrim(coalesce(why, ''))) < 2 then raise exception 'Say why: the person sees it' using errcode = '23514'; end if;
  perform set_config('app.lead_decide', 'on', true);
  update public.requests set status = case when yes then 'approved' else 'declined' end, decline_reason = case when yes then null else left(btrim(why), 200) end where id = req;
  perform set_config('app.lead_decide', 'off', true);
  return case when yes then 'approved' else 'declined' end;
end $function$;

-- two restaurants in one day: call the manager of the shift that is on or comes next
CREATE OR REPLACE FUNCTION public.duty_manager()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with me as (select p.id, coalesce((select s.restaurant_id from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date = app.business_day() order by s.end_at <= now() at time zone 'Europe/Belgrade', s.start_at limit 1), p.restaurant_id) as rid
                from public.people p where p.user_id = auth.uid() and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)),
  t as (select now() at time zone 'Europe/Belgrade' as n)
  select jsonb_build_object('id', m.id, 'name', m.full_name, 'phone', m.phone, 'on', m.k < 3) from (
    select p.id, p.full_name, p.phone, case
        when exists (select 1 from public.clock_entries c where c.person_id = p.id and c.restaurant_id = me.rid and c.out_at is null and c.in_at > now() - interval '16 hours') then 1
        when exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.start_at <= t.n and s.end_at > t.n) then 2
        when exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.work_date = app.business_day() and s.start_at > t.n) then 3
        when ra.role::text = 'gm' then 4 else 5 end as k,
      (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.work_date = app.business_day()) as st, ra.role
    from me, t, public.role_assignments ra join public.people p on p.id = ra.person_id
   where ra.restaurant_id = me.rid and ra.role::text in ('gm', 'manager') and app.role_live(ra) and app.is_member(me.rid) and not app.is_head_office(me.rid)
     and p.id <> me.id and btrim(coalesce(p.phone, '')) <> '' and (p.end_date is null or p.end_date >= t.n::date)
     and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and t.n::date between q.start_date and q.end_date)
   order by 4, st nulls last, ra.role desc, p.full_name limit 1) m
$function$;

-- a new start is not a loan to the same restaurant
CREATE OR REPLACE FUNCTION public.loans()
 RETURNS TABLE(id uuid, person_id uuid, full_name text, home text, role app_role, restaurant text, valid_from date, valid_until date)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select ra.id, p.id, p.full_name, home.name, ra.role, there.name, coalesce(lower(d.span), ra.valid_from), coalesce(upper(d.span) - 1, ra.valid_until)
  from public.role_assignments ra
  join public.people p on p.id = ra.person_id
  join public.restaurants home on home.id = p.restaurant_id
  join public.restaurants there on there.id = ra.restaurant_id
  left join lateral unnest(ra.days) as d(span) on true
  where ra.valid_until is not null and (ra.role <> 'staff' or ra.restaurant_id <> p.restaurant_id) and coalesce(upper(d.span) - 1, ra.valid_until) >= (now() at time zone 'Europe/Belgrade')::date - 31
    and (app.is_group_hr() or app.is_owner() or app.can(p.restaurant_id, 'hr_records', 2) or app.can(ra.restaurant_id, 'hr_records', 2))
  order by coalesce(upper(d.span) - 1, ra.valid_until) desc, p.full_name
$function$;

-- head office has no payroll here
CREATE OR REPLACE FUNCTION public.setup_report()
 RETURNS TABLE(key text, ref_id uuid, name text, done boolean, n integer, missing text[], by_name text, at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
declare today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.is_group_hr() then raise exception 'Only owners, the CEO and group HR can see this' using errcode = '42501'; end if;
  return query
    select 'company'::text, c.id, c.name, cardinality(m.miss) = 0, cardinality(m.miss), m.miss, null::text, null::timestamptz
      from public.companies c
      cross join lateral (select array_remove(array[
             case when coalesce(trim(c.pib), '') = '' then 'pib' end, case when coalesce(trim(c.mb), '') = '' then 'mb' end,
             case when coalesce(trim(c.signatory_name), '') = '' then 'signatory' end, case when coalesce(trim(c.court_city), '') = '' then 'court' end], null) as miss) m
     order by c.name;
  return query select 'min_wage'::text, null::uuid, null::text, (public.min_wage_now() ->> 'amount') is not null, null::int, null::text[], null::text, null::timestamptz;
  return query
    select k.k, null::uuid, null::text, k.v, null::int, null::text[], p.full_name, (g.setup_flags -> k.k ->> 'at')::timestamptz
      from public.group_settings g
      cross join lateral (values (1, 'critical_items_confirmed', g.critical_items_confirmed), (2, 'privacy_text_checked', g.privacy_text_checked),
                                 (3, 'pro_plan_confirmed', g.pro_plan_confirmed), (4, 'staging_confirmed', g.staging_confirmed), (5, 'storage_job_confirmed', g.storage_job_confirmed)) k(o, k, v)
      left join public.people p on k.v and p.id = (g.setup_flags -> k.k ->> 'by')::uuid
     order by k.o;
  return query
    select 'sifra'::text, r.id, r.name, x.miss = 0, x.miss, null::text[], null::text, null::timestamptz
      from public.restaurants r
      cross join lateral (select count(*)::int as total, count(*) filter (where coalesce(trim(q.payroll_no), '') = '')::int as miss
                            from public.people q where q.restaurant_id = r.id and not q.agency and not q.is_system
                             and (q.end_date is null or q.end_date >= today)) x
     where r.active and r.kind <> 'head_office' and x.total > 0
     order by r.name;
  return query
    select k.k, r.id, r.name, k.v, null::int, null::text[], null::text, null::timestamptz
      from public.restaurants r
      cross join lateral (values (1, 'float', r.standard_float is not null),
                                 (2, 'location', r.clock_anywhere or (r.latitude is not null and r.longitude is not null))) k(o, k, v)
     where r.active and r.kind <> 'head_office'
     order by k.o, r.name;
end $function$;

-- the contract history answers at once for somebody who may not read it (999 people: 0.6 s before)
alter policy contract_terms_read on public.contract_terms using (exists (select 1 from public.people p where p.id = contract_terms.person_id and p.restaurant_id in (select r.id from public.restaurants r where app.sees_contract(r.id))));
