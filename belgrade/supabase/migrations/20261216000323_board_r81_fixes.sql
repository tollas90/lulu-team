-- Round 81: after a new start the person still reads the hours of their earlier record.
begin;
-- Read only, for the person themselves: hours and clock-ins of the records they had before a new start, newest first.
create function public.my_earlier_hours(p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $f$
  with recursive chain(id, n) as (
    select previous_id, 1 from public.people where id = app.me() and previous_id is not null
    union all
    select p.previous_id, c.n + 1 from chain c join public.people p on p.id = c.id where p.previous_id is not null and c.n < 20)
  select jsonb_build_object(
    'hours', coalesce((select jsonb_agg(jsonb_build_object('id', h.id, 'restaurant_id', h.restaurant_id, 'restaurant', r.name, 'work_date', h.work_date, 'start_at', h.start_at, 'end_at', h.end_at,
               'break_min', h.break_min, 'no_show', h.no_show, 'confirmed_by', h.confirmed_by, 'hand_made', h.hand_made, 'edited_by', h.edited_by, 'editors', h.editors,
               'clock_in', h.clock_in, 'clock_out', h.clock_out) order by h.work_date, h.start_at)
             from chain c join public.hours h on h.person_id = c.id join public.restaurants r on r.id = h.restaurant_id where h.work_date between p_from and p_to), '[]'::jsonb),
    'clocks', coalesce((select jsonb_agg(jsonb_build_object('restaurant_id', k.restaurant_id, 'restaurant', r.name, 'work_date', k.work_date, 'in_at', k.in_at, 'out_at', k.out_at, 'hours_id', k.hours_id) order by k.in_at)
             from chain c join public.clock_entries k on k.person_id = c.id join public.restaurants r on r.id = k.restaurant_id where k.work_date between p_from and p_to), '[]'::jsonb))
$f$;
revoke all on function public.my_earlier_hours(date, date) from public, anon;
grant execute on function public.my_earlier_hours(date, date) to authenticated;
-- a hand-made request cannot ask for days without an end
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
  if new.end_date > new.start_date + 730 then raise exception 'These dates are too far apart' using errcode = '22023'; end if;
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
commit;
