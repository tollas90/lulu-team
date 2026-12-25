-- v247: review round 125 on the users tree and access levels, nine findings

-- 1. the first step alone (password without the code) opens no kitchen
CREATE OR REPLACE FUNCTION app.lead_dept(OUT rid uuid, OUT dep uuid) RETURNS record LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $f$
  select y.rid, y.dep from (
    select p.restaurant_id as rid, p.lead_department as dep, 2 as o from public.people p
     where p.user_id = auth.uid() and p.lead_department is not null and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and (app.strong_session() or not app.email_login(p.id))
    union all
    select r.id, (select d.id from public.departments d where d.restaurant_id = r.id and d.name ~* app.dept_re('kitchen') order by d.sort_order, d.id limit 1), 1
      from public.restaurants r where r.id = nullif(current_setting('app.kitchen_rid', true), '')::uuid and r.kind = 'restaurant' and r.active and app.is_group_chef()) y
   where y.dep is not null order by y.o limit 1
$f$;

CREATE OR REPLACE FUNCTION app.is_head_chef()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from app.lead_dept() l join public.people p on l.rid is not null and p.id = (select app.me()) and (p.head_chef or p.sous_chef)) and app.strong_session()
$function$;

-- 2. two chefs with the same day open: the later save is refused when the shift is no longer the one on their screen
create function app.lead_seen(p jsonb) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if p ->> 'was' is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('lead:' || (p ->> 'p_pid') || (p ->> 'p_day'), 0));
  if p ->> 'was' <> coalesce((select string_agg(to_char(s.start_at, 'HH24:MI') || '-' || to_char(s.end_at, 'HH24:MI') || '/' || coalesce(s.break_min, 0), ',' order by s.start_at)
       from public.shifts s where s.person_id = (p ->> 'p_pid')::uuid and s.work_date = (p ->> 'p_day')::date and s.restaurant_id = (select l.rid from app.lead_dept() l)), '') then
    raise exception 'Someone else changed this shift while you had it open. Refresh the page to see it.' using errcode = '22023';
  end if;
end $f$;
create function public.lead_save_seen(p jsonb) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  perform app.lead_seen(p);
  perform public.lead_save_shift((p ->> 'p_pid')::uuid, (p ->> 'p_day')::date, (p ->> 'p_start')::time, (p ->> 'p_end')::time, coalesce((p ->> 'p_break')::int, 0));
end $f$;
revoke all on function app.lead_seen(jsonb), public.lead_save_seen(jsonb) from public, anon;
grant execute on function public.lead_save_seen(jsonb) to authenticated;

CREATE OR REPLACE FUNCTION public.kitchen_rota(p_rid uuid, p_do text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare res jsonb := '{}'; w0 date; who text; rn text; c record; what text; had text;
begin
  if not app.is_group_chef() or not exists (select 1 from public.restaurants r where r.id = p_rid and r.kind = 'restaurant' and r.active) then
    raise exception 'Only the corporate chef opens this' using errcode = '42501'; end if;
  perform set_config('app.kitchen_rid', p_rid::text, true);
  if (select l.rid from app.lead_dept() l) is distinct from p_rid then raise exception 'This restaurant has no kitchen department' using errcode = '22023'; end if;
  w0 := coalesce(p ->> 'week', p ->> 'p_day')::date; w0 := w0 - (extract(isodow from w0)::int - 1);
  case p_do
    when 'lead_week' then res := public.lead_week(w0);
    when 'lead_save_shift' then
      perform app.lead_seen(p);
      perform public.lead_save_shift((p ->> 'p_pid')::uuid, (p ->> 'p_day')::date, (p ->> 'p_start')::time, (p ->> 'p_end')::time, coalesce((p ->> 'p_break')::int, 0));
    when 'lead_copy_week' then res := public.lead_copy_week(w0);
    when 'lead_publish_week' then res := public.lead_publish_week(w0);
    else raise exception 'Unknown' using errcode = '22023';
  end case;
  -- the chefs and managers of that kitchen hear of a published rota that head office changed, once a day for each week
  if p_do in ('lead_save_shift', 'lead_publish_week') and exists (select 1 from public.rota_weeks w where w.restaurant_id = p_rid and w.week_start = w0 and (w.status = 'published' or w.kitchen_published_at is not null)) then
    select full_name into who from public.people where id = app.me(); select name into rn from public.restaurants where id = p_rid;
    select ': ' || full_name || ' ' || to_char((p ->> 'p_day')::date, 'DD.MM.') into what from public.people where p_do = 'lead_save_shift' and id = (p ->> 'p_pid')::uuid;
    for c in select x.id from public.people x where x.restaurant_id = p_rid and (x.head_chef or x.sous_chef) and (x.end_date is null or x.end_date >= app.business_day())
             union select ra.person_id from public.role_assignments ra where p_do = 'lead_save_shift' and ra.restaurant_id = p_rid and ra.role::text = 'gm' and app.role_live(ra) loop
      -- several changes before the message goes out: every name and day stays in it
      select ', ' || split_part(n.body_en, '(corporate executive chef): ', 2) into had from public.notifications n where what is not null and n.person_id = c.id and n.kind = 'kitchen_rota' and n.read_at is null and n.push_state = 'waiting'
         and n.ref = p_rid::text || ':' || w0 || ':' || p_do || ':' || app.business_day() and strpos(n.body_en, substr(what, 3)) = 0 and length(n.body_en) < 300;
      perform app.notify(c.id, 'kitchen_rota', p_rid::text || ':' || w0 || ':' || p_do || ':' || app.business_day(),
        case when p_do = 'lead_publish_week' then 'The kitchen rota is published' else 'The kitchen rota was changed' end,
        format('%s, week of %s, by %s (corporate executive chef)%s', rn, to_char(w0, 'DD.MM.'), who, coalesce(what || coalesce(had, ''), '.')),
        case when p_do = 'lead_publish_week' then 'Raspored kuhinje je objavljen' else 'Raspored kuhinje je izmenjen' end,
        format('%s, nedelja od %s, %s (korporativni izvršni šef kuhinje)%s', rn, to_char(w0, 'DD.MM.'), who, coalesce(what || coalesce(had, ''), '.')),
        case when exists (select 1 from public.people y where y.id = c.id and (y.head_chef or y.sous_chef)) then '#/lead?w=' || w0 else '#/rota?r=' || p_rid || '&w=' || w0 end);
    end loop;
  end if;
  perform set_config('app.kitchen_rid', '', true);
  return res;
end $function$;

-- 3. a chef is no shift lead: the kitchen only

CREATE OR REPLACE FUNCTION app.guard_lead_department()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- round 60: whoever moves to another department no longer leads the old one; a manager ticks it again if they lead the new one
  if tg_op = 'UPDATE' and new.department_id is distinct from old.department_id and new.lead_department is not distinct from old.lead_department
     and new.lead_department is distinct from new.department_id then
    new.lead_department := null;
  end if;
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  -- a head chef leads a kitchen; who stops leading it is no head chef any more
  if new.head_chef and not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.head_chef := false; end if;
  if new.head_chef or not exists (select 1 from public.departments d where d.id = new.lead_department and d.name ~* app.dept_re('kitchen')) then new.sous_chef := false; end if;
  if new.head_chef or new.sous_chef or new.group_chef then new.shift_lead := false; end if;
  if auth.uid() is not null and ((new.head_chef and not (tg_op = 'UPDATE' and old.head_chef)) or (new.sous_chef and not (tg_op = 'UPDATE' and old.sous_chef)))
     and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who is head chef or sous chef' using errcode = '42501';
  end if;
  if auth.uid() is not null and (new.head_chef or new.sous_chef) and not (tg_op = 'UPDATE' and (old.head_chef or old.sous_chef)) and coalesce(btrim(new.email), '') = '' then
    raise exception 'Add an email first: managers sign in with email.' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'A manager or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $function$;

update public.people set shift_lead = false where shift_lead and (head_chef or sous_chef or group_chef);

-- 4. Admin is handed on by an admin only, on the screen too; nobody else takes away what it stands on
grant update (app_admin) on public.people to authenticated;

CREATE OR REPLACE FUNCTION app.guard_app_admin()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is not null and new.app_admin is distinct from (case when tg_op = 'UPDATE' then old.app_admin else false end)
     and not (app.is_admin() and new.id is distinct from app.me()) then
    raise exception 'Only another admin can change this' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.app_admin and auth.uid() is not null and (new.end_date is distinct from old.end_date or new.access_ended_at is distinct from old.access_ended_at)
     and not (app.is_admin() and new.id is distinct from app.me()) then
    raise exception 'Only another admin can end the access of an admin' using errcode = '42501';
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION app.guard_owner_role()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if old.role <> 'owner' then return coalesce(new, old); end if;
  if auth.uid() is not null and old.restaurant_id is null and not app.is_admin() and exists (select 1 from public.people p where p.id = old.person_id and p.app_admin)
     and (tg_op = 'DELETE' or new.role <> 'owner' or new.restaurant_id is not null or new.person_id <> old.person_id or new.valid_from is distinct from old.valid_from or new.valid_until is distinct from old.valid_until) then
    raise exception 'Only another admin can change this' using errcode = '42501';
  end if;
  if old.restaurant_id is null and (tg_op = 'DELETE' or new.role <> 'owner' or new.restaurant_id is not null or new.person_id <> old.person_id)
     and not exists (select 1 from public.role_assignments ra where ra.role = 'owner' and ra.restaurant_id is null and ra.id <> old.id and app.role_live(ra)) then
    raise exception 'This is the last owner of the whole group. Make someone else group owner first' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and new.role = 'owner' and new.person_id = old.person_id then return new; end if;
  if not exists (select 1 from public.role_assignments where role = 'owner' and id <> old.id) then
    raise exception 'This is the last owner. Make someone else owner first' using errcode = '42501';
  end if;
  if auth.uid() is not null and old.person_id = app.me() then
    raise exception 'You cannot remove your own owner level. Another owner can' using errcode = '42501';
  end if;
  return coalesce(new, old);
end $function$;

-- 5. managers hear before a contract or a probation ends, and are not told to do what only group HR does
CREATE OR REPLACE FUNCTION app.contract_end_tell() RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $f$
declare w record; today date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for w in select p.id, p.full_name, p.restaurant_id, p.contract_end, r.name as rn from public.people p join public.restaurants r on r.id = p.restaurant_id
            where p.contract_type <> 'indefinite' and p.end_date is null and not coalesce(p.agency, false)
              and p.contract_end between today - 7 and today - 1
              and not exists (select 1 from public.notifications x where x.kind = 'contract_ended' and x.ref = p.id::text || ':' || p.contract_end::text)
  loop
    perform app.notify(x.person_id, 'contract_ended', w.id::text || ':' || w.contract_end::text,
        'Fixed-term contract has ended', format(case when x.hr then '%s, %s: ended on %s. Extend it or set the last day.' else '%s, %s: ended on %s. Ask group HR to extend it or set the last day.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        'Ugovor na određeno je istekao', format(case when x.hr then '%s, %s: istekao %s. Produži ga ili upiši poslednji dan.' else '%s, %s: istekao %s. Zatraži od HR-a grupe da ga produži ili upiše poslednji dan.' end, w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select ra.person_id, bool_or(ra.role::text = 'group_hr') as hr from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id) or ra.role::text = 'group_hr') group by 1) x;
    n := n + 1;
  end loop;
  -- the managers know whether the person should stay: 30 days before a contract, 14 days before a probation ends
  for w in select p.id, p.full_name, p.restaurant_id, r.name as rn, e.kind, e.due, e.t_en, e.t_sr from public.people p join public.restaurants r on r.id = p.restaurant_id
             cross join lateral (values
               ('contract_ending', case when p.contract_type <> 'indefinite' then p.contract_end end, 30, 'A contract ends soon', 'Ugovor uskoro ističe'),
               ('probation_ending', p.probation_end, 14, 'Probation ends soon', 'Probni rad se uskoro završava')) e(kind, due, ahead, t_en, t_sr)
            where r.kind = 'restaurant' and p.end_date is null and not coalesce(p.agency, false) and app.person_rank(p.id) = 0 and e.due between today and today + e.ahead
              and not exists (select 1 from public.notifications x where x.kind = e.kind and x.ref = p.id::text || ':' || e.due::text)
  loop
    perform app.notify(ra.person_id, w.kind, w.id::text || ':' || w.due::text,
        w.t_en, format('%s, %s: on %s. Tell group HR in time if they stay.', w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        w.t_sr, format('%s, %s: %s. Javi HR-u grupe na vreme da li ostaje.', w.full_name, w.rn, to_char(w.due, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from public.role_assignments ra where app.role_live(ra) and ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id;
    n := n + 1;
  end loop;
  return n;
end $f$;

-- 6. the contract itself (type, hours, days, leave days, employer) is read through this function only, by group HR and the owners.
-- The columns are closed for direct reading in 380, once the app that uses this is live.
create function public.contract_fields(ids uuid[] default null, rids uuid[] default null) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(jsonb_object_agg(p.id, jsonb_build_object('contract_type', p.contract_type, 'annual_leave_days', p.annual_leave_days, 'employer_id', p.employer_id, 'week_hours', p.week_hours, 'work_days', p.work_days)), '{}')
    from public.people p
   where (p.id = any (ids) or p.restaurant_id = any (rids)) and p.restaurant_id in (select r.id from public.restaurants r where app.sees_contract(r.id))
$f$;
revoke all on function public.contract_fields(uuid[], uuid[]) from public, anon;
grant execute on function public.contract_fields(uuid[], uuid[]) to authenticated;
create function app.my_company(cid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as
$f$ select exists (select 1 from public.people p where p.employer_id = cid and p.user_id = auth.uid()) $f$;
revoke all on function app.my_company(uuid) from public, anon;
grant execute on function app.my_company(uuid) to authenticated;
alter policy companies_read on public.companies using (app.is_group_hr() or exists (select 1 from public.restaurants r where r.company_id = companies.id and app.can(r.id, 'hr_records', 1)) or app.my_company(id));
alter function app.leave_entitlement(uuid, int) security definer;
alter function app.leave_base(uuid, int) security definer;

CREATE OR REPLACE FUNCTION public.leave_left(pid uuid, yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with c as (select app.carry_in(pid, yr) as carry),
  early as (select coalesce(sum(app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, app.carry_until(pid, yr)), yr)), 0) as used
            from public.requests q where q.person_id = pid and q.kind = 'annual_leave' and q.status = 'approved'
              and q.start_date <= app.carry_until(pid, yr) and q.end_date >= make_date(yr, 1, 1))
  -- only for somebody the reader may see
  select (select app.leave_base(p.id, yr) from public.people p where p.id = pid)
       + (select case when least((now() at time zone 'Europe/Belgrade')::date, (select p.end_date from public.people p where p.id = pid and extract(year from p.end_date) = yr)) <= app.carry_until(pid, yr) then c.carry
                      else least(c.carry, (select used from early)) end from c)
$function$;

CREATE OR REPLACE FUNCTION public.set_contract(pid uuid, p_contract text, p_contract_end date, p_week_hours numeric, p_work_days smallint[], p_from date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; closed date; since date := p_from; o record;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  -- nobody moves the days of their own terms either (round 67)
  if pid = app.me() and not app.is_owner() then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not coalesce(app.sees_contract((select p.restaurant_id from public.people p where p.id = pid)), false) then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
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

CREATE OR REPLACE FUNCTION public.set_contract_terms(pid uuid, p_week_hours numeric, p_work_days smallint[], p_from date, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rid uuid; closed date;
begin
  if p_from is null then raise exception 'Give the date the change starts' using errcode = '22023'; end if;
  if not coalesce(app.sees_contract((select p.restaurant_id from public.people p where p.id = pid)), false) then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  if p_from > (now() at time zone 'Europe/Belgrade')::date + 366 then raise exception 'Choose a start date within a year' using errcode = '22023'; end if;
  if p_work_days is not null and cardinality(p_work_days) = 0 then raise exception 'Tick at least one working day' using errcode = '22023'; end if;
  rid := coalesce(app.home_on(pid, p_from), (select p.restaurant_id from public.people p where p.id = pid));
  select max(c.month) into closed from public.payroll_closes c where c.restaurant_id = rid and c.month >= date_trunc('month', p_from)::date;
  if closed is not null then
    raise exception 'Payroll for % is already closed. The change can start from %', to_char(closed, 'MM.YYYY'),
      to_char((closed + interval '1 month')::date, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  perform set_config('app.terms_from', p_from::text, true);
  perform set_config('app.terms_reason', coalesce(p_reason, ''), true);
  update public.people set week_hours = p_week_hours, work_days = coalesce(p_work_days, work_days) where id = pid;
  if not found then raise exception 'Person not found or not yours to change' using errcode = '42501'; end if;
  perform set_config('app.terms_from', '', true);
  perform set_config('app.terms_reason', '', true);
  return jsonb_build_object('person_id', pid, 'from', p_from);
end $function$;

-- small: a move between restaurants does not touch access that ended before it

CREATE OR REPLACE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p record;
begin
  p_from := coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date);
  select * into p from public.people where id = pid for update;
  if p is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  if pid = app.me() then raise exception 'You cannot transfer yourself' using errcode = '42501'; end if;
  if not (app.is_group_hr() or (app.can(p.restaurant_id, 'hr_records', 2) and app.can(new_rid, 'hr_records', 2))) then
    raise exception 'HR of both restaurants, or group HR, makes a transfer' using errcode = '42501';
  end if;
  if not app.outranks(pid, p.restaurant_id) then
    raise exception 'You cannot transfer someone at your level or above' using errcode = '42501';
  end if;
  if coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) > (now() at time zone 'Europe/Belgrade')::date then
    raise exception 'Move people on the day itself or a day already past. Put a reminder for a later date' using errcode = '23514';
  end if;
  if new_dep is not null and not exists (select 1 from public.departments where id = new_dep and restaurant_id = new_rid) then
    raise exception 'That department is not in the new restaurant' using errcode = '23514';
  end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id in (p.restaurant_id, new_rid)
               and c.month >= date_trunc('month', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date))::date) then
    raise exception 'Payroll is already closed for that month. Choose a date in a month that is still open' using errcode = '23514';
  end if;
  -- head office (round 12): same employer, and only once every payroll month with their restaurant hours is closed,
  -- because head office has no contract hours and the open month would be priced again without them
  -- head office (round 13): from the 1st of a month, once the month before is closed, and with nothing left at the
  -- restaurant from that day (hours, absences, pay items): salary, sick pay and leave of the open month stay whole
  if app.is_head_office(new_rid) then
    if extract(day from coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date)) <> 1 then
      raise exception 'Move someone to head office from the 1st of a month: their restaurant pay then ends with a whole month' using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.person_id = pid
                 and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id
                                   and c.month = date_trunc('month', h.work_date)::date)
                 and h.work_date < p_from) then
      raise exception 'They have hours in a payroll month that is not closed yet (%). Move them to head office once that month is closed',
        (select to_char(min(h.work_date), 'DD.MM.YYYY') from public.hours h where h.person_id = pid and h.work_date < p_from
          and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id and c.month = date_trunc('month', h.work_date)::date))
        using errcode = '23514';
    end if;
    if not exists (select 1 from public.payroll_closes c where c.restaurant_id = p.restaurant_id
                     and c.month = (date_trunc('month', p_from) - interval '1 month')::date) then
      raise exception 'Close the % payroll first: their restaurant pay for it must go out before they move to head office',
        to_char(p_from - 1, 'MM.YYYY') using errcode = '23514';
    end if;
    if exists (select 1 from public.hours h where h.person_id = pid and h.work_date >= p_from) then
      raise exception 'They have hours from %. Head office has no hours: remove them or move them later', to_char(p_from, 'DD.MM.YYYY') using errcode = '23514';
    end if;
    if exists (select 1 from public.requests r where r.person_id = pid and r.kind <> 'swap' and r.status in ('approved', 'pending') and r.end_date >= p_from) then
      raise exception 'They have leave or an absence until %. Move them to head office after it ends, so the payroll file keeps it',
        (select to_char(max(r.end_date), 'DD.MM.YYYY') from public.requests r where r.person_id = pid and r.kind <> 'swap'
           and r.status in ('approved', 'pending') and r.end_date >= p_from) using errcode = '23514';
    end if;
    if exists (select 1 from public.pay_changes c where c.person_id = pid and c.status in ('approved', 'pending') and c.effective_date >= p_from) then
      raise exception 'They have a bonus, deduction or loan from %. Settle it at the restaurant first', to_char(p_from, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  elsif (select company_id from public.restaurants where id = new_rid) is distinct from p.employer_id
     or coalesce(new_employer, p.employer_id) is distinct from p.employer_id then
    raise exception 'A move to another company is a leave and a new start: put a last day here, then from the next day use New start on this page. Do not add them as a new starter' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  perform set_config('app.move_date', coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date)::text, true);
  update public.people set restaurant_id = new_rid, department_id = new_dep, shift_lead = false,
         employer_id = case when app.is_head_office(new_rid) then employer_id
                            else coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id) end
   where id = pid;
  perform set_config('app.linking', 'off', true);
  perform set_config('app.move_date', '', true);
  -- access in the old restaurant ends the day before; team access moves with the person
  -- "Also works at" and cover rows there give way to the home access (one row per restaurant)
  if exists (select 1 from public.role_assignments where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id) then
    delete from public.role_assignments where person_id = pid and role = 'staff' and restaurant_id = new_rid and new_rid <> p.restaurant_id;
    update public.role_assignments set restaurant_id = new_rid, valid_from = null, valid_until = null
     where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  else
    update public.role_assignments set valid_from = null, valid_until = null
     where person_id = pid and role = 'staff' and restaurant_id = new_rid;
  end if;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id and (valid_until is null or valid_until >= p_from);
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $function$;
