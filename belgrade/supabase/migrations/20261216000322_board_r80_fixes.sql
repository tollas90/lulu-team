-- Round 80: agency workers get no leave decision from us; a summons is outside the 5 paid days; a swap whose day has passed is not approved; a delivery line can be removed; a close confirmation answers the figures on the screen.
begin;
CREATE OR REPLACE FUNCTION app.guard_requests()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare yr int; want int; pend int; left_now numeric; used int; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then new.created_at := now(); end if;
  -- an agency or student-service worker is not our employee: their agency gives leave, here only the rota changes
  if (new.kind in ('annual_leave', 'paid_leave', 'maternity') or (new.kind = 'unpaid_leave' and new.reason is distinct from 'Did not come to work'))
     and exists (select 1 from public.people p where p.id = new.person_id and p.agency) then
    raise exception 'The agency gives its workers their leave. Here they ask for a day off, so the rota is right' using errcode = '23514';
  end if;
  if new.kind <> 'swap' and exists (
       select 1 from public.requests q
        where q.person_id = new.person_id and q.id <> new.id and q.status in ('pending', 'approved')
          and q.kind <> 'swap'
          and not (new.kind in ('sick', 'maternity') and q.kind in ('annual_leave', 'day_off'))
          and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if new.person_id = app.me() and new.start_date < today - (case when new.kind = 'sick' then 7 else 0 end) then
    raise exception 'These days have already passed' using errcode = '22023';
  end if;
  if new.kind = 'sick' and new.person_id <> app.me() and new.start_date < today - 7
     and not (app.is_group_hr() or app.can(new.restaurant_id, 'hr_records', 2)) then
    raise exception 'A manager records sickness up to 7 days back. Older days go through HR' using errcode = '22023';
  end if;
  if new.kind <> 'swap' and exists (select 1 from public.payroll_closes c join public.people p on p.id = new.person_id
                                     where c.restaurant_id = p.restaurant_id and c.month between date_trunc('month', new.start_date)::date
                                                                                        and date_trunc('month', new.end_date)::date)
     and new.status = 'approved' and not (app.is_group_hr() or app.hr_late()) then
    raise exception 'Payroll for that month is already closed. Group HR records it, and it goes into the next file as a correction' using errcode = '23514';
  end if;
  -- annual leave is asked for at least 15 days ahead (a manager recording it for someone may do it sooner)
  if new.kind = 'annual_leave' and new.person_id = app.me() and new.status = 'pending' and app.law('al15', new.restaurant_id)
     and new.start_date < today + 15 then
    raise exception 'Ask for annual leave at least 15 days ahead. For sooner days, talk to your manager' using errcode = '22023';
  end if;
  if new.kind = 'paid_leave' and new.reason ~* '^\s*(religious holiday|verski praznik)' then
    if current_setting('app.taking_out', true) is distinct from 'on' then
      new.reason := app.guard_religious(new);
    end if;
  elsif new.kind = 'paid_leave' and new.reason ~* '^\s*(called to court|poziv suda)' then
    null;   -- a summons by a court or state body is paid (Art. 114) and not one of the 5 days
  elsif new.kind = 'paid_leave' and app.law('paid5', new.restaurant_id) then
    if coalesce(trim(new.reason), '') = '' then
      raise exception 'Paid leave needs a reason, e.g. wedding, birth or a death in the family' using errcode = '23514';
    end if;
    if new.reason ~* '^\s*(death|smrt|preminu)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int)
         + app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.end_date)::int)
           * (extract(year from new.end_date) > extract(year from new.start_date))::int > 5 then
        raise exception 'Leave for a death in the family is up to 5 working days' using errcode = '22023';
      end if;
    elsif new.reason ~* '^\s*(blood donation|davanje krvi|dobrovoljno davanje)' then
      if app.leave_days(new.person_id, new.start_date, new.end_date, extract(year from new.start_date)::int) > 2 then
        raise exception 'Leave for a blood donation is up to 2 working days each time' using errcode = '22023';
      end if;
    else
      for yr in select generate_series(extract(year from new.start_date)::int, extract(year from new.end_date)::int) loop
        select coalesce(sum(app.leave_days(q.person_id, q.start_date, q.end_date, yr)), 0) into used
          from public.requests q
         where q.person_id = new.person_id and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.id <> new.id
           and coalesce(q.reason, '') !~* '^\s*(death|smrt|preminu|blood donation|davanje krvi|dobrovoljno davanje|religious holiday|called to court|poziv suda)';
        if used + app.leave_days(new.person_id, new.start_date, new.end_date, yr) > 5 then
          raise exception 'Paid leave is up to 5 working days a year' using errcode = '22023';
        end if;
      end loop;
    end if;
  end if;
  if new.status = 'approved' and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
      using errcode = '23514';
  end if;
  if new.status = 'approved' then          -- recorded directly by a manager
    new.decided_by := app.me();
    new.decided_at := now();
  end if;
  if new.kind = 'annual_leave' then
    perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
  end if;
  if new.status = 'approved' and new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null
     and not (app.hr_late() and (coalesce(trim(new.note), '') <> '' or exists (select 1 from public.request_notes rn where rn.request_id = new.id)))
     and not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr()) then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.leave_letter_data(req uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case when d is null or p.agency then null else d || jsonb_build_object('gender', p.gender) end
    from (select app.leave_letter_data_core(req) as d) x
    left join public.requests q on q.id = req
    left join public.people p on p.id = q.person_id
$function$;
update public.leave_letters l set voided_at = now(), void_reason = 'The agency gives its workers their leave'
  from public.people p where p.id = l.person_id and p.agency and l.voided_at is null;
CREATE OR REPLACE FUNCTION app.apply_swap()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare moved int; before text[]; after_w text;
begin
  if new.kind <> 'swap' or new.status <> 'approved' or old.status = 'approved' then return new; end if;
  if new.start_date < app.business_day() or app.busy_on(new.person_id, new.start_date)
     or app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null then
    raise exception 'That day has passed or was already worked. Decline the swap, and correct the hours by hand if someone else worked' using errcode = '23514';
  end if;
  if new.swap_agreed_at is null then
    raise exception 'The colleague has not agreed to this swap yet' using errcode = '23514';
  end if;
  if auth.uid() is not null and new.swap_person_id = app.me() and current_setting('app.auto_decide', true) is distinct from 'on' then
    raise exception 'The person who agrees to a swap cannot approve it' using errcode = '42501';
  end if;
  if not app.works_at(new.swap_person_id, new.restaurant_id) then
    raise exception 'The colleague must work in this restaurant, and cannot approve their own swap' using errcode = '23514';
  end if;
  if exists (select 1 from public.people c where c.id = new.swap_person_id and c.end_date is not null and c.end_date < new.end_date) then
    raise exception 'The colleague has left by then' using errcode = '23514';
  end if;
  if exists (select 1 from public.requests q where q.person_id = new.swap_person_id and q.status = 'approved' and q.kind <> 'swap'
               and q.start_date <= new.end_date and q.end_date >= new.start_date) then
    raise exception 'The colleague is off on that day' using errcode = '23514';
  end if;
  select coalesce(array_agg(w.warning || coalesce(w.work_date::text, '')), '{}') into before
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id;
  if exists (select 1 from public.shifts s where s.person_id = new.swap_person_id and s.kind = 'work'
               and s.work_date between new.start_date and new.end_date) then
    raise exception 'The colleague already has a shift that day. Change the rota by hand' using errcode = '23505';
  end if;
  update public.shifts s set person_id = new.swap_person_id
   where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id and s.kind = 'work'
     and s.work_date between new.start_date and new.end_date;
  get diagnostics moved = row_count;
  if moved = 0 then raise exception 'There is no shift to swap on that day' using errcode = '23514'; end if;
  select w.warning into after_w
    from app.rota_warnings_base(new.restaurant_id, new.start_date - (extract(isodow from new.start_date)::int - 1)) w
   where w.person_id = new.swap_person_id and not (w.warning || coalesce(w.work_date::text, '') = any (before)) limit 1;
  if after_w is not null then
    raise exception 'This swap breaks a labour rule for the colleague: %', after_w using errcode = '23514';
  end if;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION public.fix_delivery(p_id uuid, p_reason text, p_remove boolean DEFAULT false, p_supplier text DEFAULT NULL::text, p_time text DEFAULT NULL::text, p_temp text DEFAULT NULL::text, p_note text DEFAULT NULL::text, p_refused boolean DEFAULT false, p_kind text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d public.deliveries; n public.deliveries; c record; why text := left(btrim(coalesce(p_reason, '')), 200); old jsonb;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not app.may_fix_delivery(d) then
    raise exception 'Only who entered it (the same day) or the GM corrects a delivery' using errcode = '42501';
  end if;
  if length(why) < 2 then raise exception 'Say why' using errcode = '23514'; end if;
  old := jsonb_build_object('supplier', d.supplier, 'at_time', to_char(d.at_time, 'HH24:MI'), 'kind', d.kind, 'temp', d.temp, 'note', d.note, 'refused', d.refused);
  if coalesce(p_remove, false) then
    update public.deliveries set removed_at = now() where id = p_id returning * into n;
  else
    select * into c from app.delivery_check(d.restaurant_id, coalesce(p_kind, d.kind), p_supplier, p_time, p_temp, p_note, p_refused);
    -- nothing changed (a repeat send): nothing to keep
    if row(c.sup, c.at_t, coalesce(p_kind, d.kind), c.val, nullif(c.why, ''), coalesce(p_refused, false))
       is not distinct from row(d.supplier, d.at_time, d.kind, d.temp, d.note, d.refused) then return; end if;
    update public.deliveries set supplier = c.sup, at_time = c.at_t, kind = coalesce(p_kind, d.kind), temp = c.val, note = nullif(c.why, ''), refused = coalesce(p_refused, false),
           min_temp = (c.f ->> 'min')::numeric, max_temp = (c.f ->> 'max')::numeric
     where id = p_id returning * into n;
  end if;
  update public.deliveries set changes = changes || jsonb_build_object('at', now(), 'by', (select full_name from public.people where id = app.me()),
    'reason', why, 'removed', coalesce(p_remove, false), 'old', old) where id = p_id;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'deliveries', p_id::text, case when coalesce(p_remove, false) then 'REMOVE' else 'CORRECT' end, to_jsonb(d), to_jsonb(n) || jsonb_build_object('reason', why));
  -- a corrected reading that is out of range is reported like a new one
  if not coalesce(p_remove, false) then
    if c.bad and row(n.temp, n.kind) is distinct from row(d.temp, d.kind) and d.business_date = app.business_day() then
      perform app.delivery_alert(d.restaurant_id, c.tpl, c.f, c.sup, c.val, c.why, n.refused);
    end if;
  end if;
  if n.refused and not d.refused and n.removed_at is null then perform app.delivery_refused(p_id); end if;
end $function$;
-- The answer belongs to the figures on the person's screen: a corrected close is read again first.
create function public.answer_close_seen(sid uuid, yes boolean, seen text, pin text default null, note_text text default null)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $f$
declare d text;
begin
  select coalesce(detail, '') into d from public.close_signoffs where id = sid and person_id = app.me() for update;
  if d is distinct from coalesce(seen, '') and d is not null then
    raise exception 'The figures changed after you opened this. Read them again' using errcode = '23514';
  end if;
  return public.answer_close_signoff(sid, yes, pin, note_text);
end $f$;
revoke all on function public.answer_close_seen(uuid, boolean, text, text, text) from public, anon;
grant execute on function public.answer_close_seen(uuid, boolean, text, text, text) to authenticated;
commit;
