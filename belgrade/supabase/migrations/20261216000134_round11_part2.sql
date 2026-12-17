-- Round 11 fixes, part 2 (panel of 300: law/HR and UX groups, 17 Dec).
-- A Maternity (ZOR art. 94): requests.child_birth_date; the 3-month floor counts from the birth (until it is known:
--   start + 3 months + 45 days, the latest a birth can be). Only group HR records a maternity leave; every approved
--   maternity leave, recorded or changed, must reach the floor. set_child_birth_date(req, d) for group HR.
-- B On a sick or maternity day the break cannot be cut (two small edits added paid time).
-- C A sickness with a doctor's note is shortened or cancelled only with a real reason; group HR is told.
-- D "Checked" (worked during a sickness) is not blocked by a locked week or closed month: no dates change.
--   app.can_check_absence; worked_on_leave and take_day_out_of_leave use it for sickness.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000134'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000134 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
alter table public.requests add column if not exists child_birth_date date;
alter table public.requests drop constraint if exists requests_birth_maternity;
alter table public.requests add constraint requests_birth_maternity check (child_birth_date is null or kind = 'maternity');

create or replace function app.maternity_floor(p_start date, birth date) returns date
language sql immutable as $$
  -- the last day the leave may end on: the day before the child is 3 months old
  select case when birth is not null then (birth + interval '3 months')::date - 1
              else (p_start + interval '3 months' + interval '45 days')::date - 1 end
$$;

create or replace function app.guard_maternity() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare f date;
begin
  if new.kind <> 'maternity' or auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' and not app.is_group_hr() then
    raise exception 'Group HR records a maternity leave' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and new.child_birth_date is distinct from old.child_birth_date
     and coalesce(current_setting('app.birth_date', true), '') <> 'on' then
    raise exception 'Group HR sets the birth date' using errcode = '42501';
  end if;
  if new.status = 'approved'
     and (tg_op = 'INSERT' or new.end_date is distinct from old.end_date or new.child_birth_date is distinct from old.child_birth_date
          or new.status is distinct from old.status) then
    f := app.maternity_floor(new.start_date, new.child_birth_date);
    if new.end_date < f then
      raise exception 'Maternity leave lasts at least until the child is 3 months old: until % at the earliest. Add the birth date once the child is born',
        to_char(f, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_maternity on public.requests;
create trigger guard_maternity before insert or update on public.requests for each row execute function app.guard_maternity();

create or replace function public.set_child_birth_date(req uuid, d date) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests;
begin
  if not app.is_group_hr() then raise exception 'Group HR sets the birth date' using errcode = '42501'; end if;
  select * into q from public.requests where id = req for update;
  if q.id is null or q.kind <> 'maternity' or q.status <> 'approved' then
    raise exception 'Only an approved maternity leave has a birth date' using errcode = '22023';
  end if;
  if d is null or d > (now() at time zone 'Europe/Belgrade')::date or d < q.start_date - 14 or d > q.start_date + 60 then
    raise exception 'Choose the birth date: from % to %, not in the future', to_char(q.start_date - 14, 'DD.MM.YYYY'),
      to_char(least(q.start_date + 60, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  perform set_config('app.birth_date', 'on', true);
  perform set_config('app.correcting', 'on', true);
  update public.requests set child_birth_date = d where id = q.id;
  perform set_config('app.correcting', 'off', true);
  perform set_config('app.birth_date', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, 'BIRTH DATE', jsonb_build_object('child_birth_date', q.child_birth_date), jsonb_build_object('child_birth_date', d));
end $$;
revoke all on function public.set_child_birth_date(uuid, date) from public, anon;
grant execute on function public.set_child_birth_date(uuid, date) to authenticated;

-- B ---------------------------------------------------------------------------------------------------------
create or replace function app.hours_within(o public.hours, n public.hours) returns boolean
language sql immutable as $$
  -- a correction stays inside what was clocked or first recorded, pays no more than that, and never cuts the break
  select n.start_at >= least(o.start_at, coalesce(o.clock_in, o.start_at))
     and n.end_at <= greatest(o.end_at, coalesce(o.clock_out, o.end_at))
     and coalesce(n.break_min, 0) >= coalesce(o.break_min, 0)
     and (n.end_at - n.start_at) - make_interval(mins => coalesce(n.break_min, 0))
         <= greatest((o.end_at - o.start_at) - make_interval(mins => coalesce(o.break_min, 0)),
                     coalesce(o.clock_out - o.clock_in, interval '0') - make_interval(mins => coalesce(o.break_min, 0)))
$$;

-- C ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.correct_request(req uuid, p_start date, p_end date, p_cancel boolean, why text)
returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests; home uuid; a date; b date; shorter boolean; nm text;
begin
  select * into q from public.requests where id = req for update;
  if q.id is null then raise exception 'This request is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if q.status <> 'approved' or q.kind = 'swap' then
    raise exception 'Only an approved absence or leave can be corrected' using errcode = '23514';
  end if;
  if coalesce(trim(why), '') = '' then raise exception 'Say why it changes' using errcode = '23514'; end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  -- a sickness with a doctor's note is cut short only with a real reason (e.g. the date the doctor closed it); group HR is told
  shorter := q.kind = 'sick' and coalesce(q.doctor_note, false) and (p_cancel or p_end < q.end_date or p_start > q.start_date);
  if shorter and length(trim(why)) < 10 then
    raise exception 'A sickness with a doctor''s note is shortened only with the reason, e.g. the day the doctor closed the sick note' using errcode = '23514';
  end if;
  if not (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     or not app.outranks(q.person_id, q.restaurant_id) then
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not app.is_group_hr() then
    raise exception 'Group HR corrects a maternity leave' using errcode = '42501';
  end if;
  if q.kind = 'maternity' and not p_cancel and p_end < q.end_date and p_end < app.maternity_floor(p_start, q.child_birth_date) then
    raise exception 'Maternity leave lasts at least until the child is 3 months old. Check the birth date' using errcode = '23514';
  end if;
  if not p_cancel and (p_start is null or p_end is null or p_end < p_start) then
    raise exception 'The end date is before the start date' using errcode = '22023';
  end if;
  if not p_cancel and p_end - p_start > 366 then raise exception 'Choose up to a year' using errcode = '22023'; end if;
  a := least(q.start_date, coalesce(p_start, q.start_date)); b := greatest(q.end_date, coalesce(p_end, q.end_date));
  select restaurant_id into home from public.people where id = q.person_id;
  if not (current_setting('app.taking_out', true) = 'on' and app.is_group_hr())
     and exists (select 1 from public.payroll_closes c where c.restaurant_id in (home, q.restaurant_id)
               and c.month between date_trunc('month', a)::date and date_trunc('month', b)::date) then
    if current_setting('app.taking_out', true) = 'on' then
      raise exception 'Payroll for that month is already closed. Group HR takes the worked days out' using errcode = '23514';
    end if;
    raise exception 'Payroll for that month is already closed. Correct it in the next month with a pay item' using errcode = '23514';
  end if;
  if app.request_in_locked_week(q.restaurant_id, a, b) is not null and not app.is_group_hr() then
    raise exception 'The week of % is locked. HR can reopen it with a reason',
      to_char(app.request_in_locked_week(q.restaurant_id, a, b), 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if not p_cancel and exists (select 1 from public.requests x where x.person_id = q.person_id and x.id <> q.id
        and x.status in ('pending', 'approved') and x.kind <> 'swap'
        and not (q.kind in ('sick', 'maternity') and x.kind in ('annual_leave', 'day_off'))
        and x.start_date <= p_end and x.end_date >= p_start) then
    raise exception 'There is already a request or absence for some of these days' using errcode = '23505';
  end if;
  if not p_cancel and current_setting('app.taking_out', true) is distinct from 'on' and app.leave_worked_days(q.person_id, q.kind, p_start, p_end) is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', app.leave_worked_days(q.person_id, q.kind, p_start, p_end)
      using errcode = '23514';
  end if;
  perform set_config('app.correcting', 'on', true);
  if p_cancel then
    update public.requests set status = 'cancelled', note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: ' || trim(why)), 500) where id = q.id;
  else
    update public.requests set start_date = p_start, end_date = p_end,
           note = left(concat_ws(' · ', nullif(note, ''), 'Corrected: ' || trim(why)), 500) where id = q.id;
    if q.kind = 'annual_leave' then perform app.check_annual_leave(q.id, q.person_id, p_start, p_end); end if;
  end if;
  perform set_config('app.correcting', 'off', true);
  if q.kind in ('sick', 'maternity') then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (q.person_id, 'absence_corrected', q.id::text || ':' || extract(epoch from now())::bigint,
            case when q.kind = 'sick' then 'Your sick leave was changed' else 'Your maternity leave was changed' end,
            case when p_cancel then format('It was cancelled. Reason: %s. Tell HR if this is wrong.', trim(why))
                 else format('It now runs %s to %s. Reason: %s. Tell HR if this is wrong.', to_char(p_start, 'DD.MM.YYYY'), to_char(p_end, 'DD.MM.YYYY'), trim(why)) end,
            case when q.kind = 'sick' then 'Tvoje bolovanje je promenjeno' else 'Tvoje porodiljsko odsustvo je promenjeno' end,
            case when p_cancel then format('Otkazano je. Razlog: %s. Javi HR-u ako to nije tačno.', trim(why))
                 else format('Sada traje od %s do %s. Razlog: %s. Javi HR-u ako to nije tačno.', to_char(p_start, 'DD.MM.YYYY'), to_char(p_end, 'DD.MM.YYYY'), trim(why)) end,
            '#/leave')
    on conflict do nothing;
  end if;
  if shorter then
    select full_name into nm from public.people where id = app.me();
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', q.id::text || ':hr:' || extract(epoch from now())::bigint, 'A certified sickness was shortened',
           format('%s changed the sickness of %s (doctor''s note) to %s. Reason: %s', coalesce(nm, 'A manager'),
                  (select full_name from public.people where id = q.person_id),
                  case when p_cancel then 'cancelled' else to_char(p_start, 'DD.MM.YYYY') || ' – ' || to_char(p_end, 'DD.MM.YYYY') end, trim(why)),
           'Skraćeno bolovanje sa doznakom',
           format('%s je promenio/la bolovanje za %s (doznaka) na %s. Razlog: %s', coalesce(nm, 'Menadžer'),
                  (select full_name from public.people where id = q.person_id),
                  case when p_cancel then 'otkazano' else to_char(p_start, 'DD.MM.YYYY') || ' – ' || to_char(p_end, 'DD.MM.YYYY') end, trim(why)),
           '#/person?id=' || q.person_id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id not in (app.me(), q.person_id)
    on conflict do nothing;
  end if;
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, case when p_cancel then 'CANCEL' else 'CORRECT' end,
          jsonb_build_object('start_date', q.start_date, 'end_date', q.end_date, 'status', q.status),
          jsonb_build_object('start_date', coalesce(p_start, q.start_date), 'end_date', coalesce(p_end, q.end_date),
                             'status', case when p_cancel then 'cancelled' else 'approved' end, 'reason', trim(why)));
end $$;

-- D ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.can_check_absence(q public.requests) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  -- "Checked" on a sickness changes no dates, so a locked week or closed month does not stop the GM
  select q.kind = 'sick' and q.person_id is distinct from app.me()
     and (app.is_group_hr() or app.can(q.restaurant_id, 'hr_records', 2)
          or (app.can(q.restaurant_id, 'rota_edit', 2) and app.my_rank(q.restaurant_id) >= app.role_rank('gm')))
     and app.outranks(q.person_id, q.restaurant_id)
$$;
revoke all on function app.can_check_absence(public.requests) from public, anon;

CREATE OR REPLACE FUNCTION public.worked_on_leave(pid uuid)
returns table (req uuid, kind text, start_date date, end_date date, restaurant_id uuid, worked date[], can_fix boolean, can_end boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id, q.kind::text, q.start_date, q.end_date, q.restaurant_id,
         coalesce((select array_agg(g::date order by g) from generate_series(q.start_date, q.end_date, interval '1 day') g
                    where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)
                      and not g::date = any(q.checked_days)), '{}'),
         case when q.kind = 'sick' then app.can_check_absence(q) else app.can_fix_absence(q) end,
         q.kind in ('sick', 'maternity') and q.person_id is distinct from app.me() and q.end_date > q.start_date
           and (app.is_group_hr() or (q.kind = 'sick' and app.can(q.restaurant_id, 'hr_records', 2))
                or (q.kind = 'sick' and (app.can(q.restaurant_id, 'rota_edit', 2) or app.can(app.home_on(q.person_id, current_date), 'rota_edit', 2))))
           and (q.kind = 'sick' or app.is_group_hr())
  from public.requests q
  where q.person_id = pid and q.status = 'approved' and q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
    and q.end_date >= current_date - 92
    and (app.is_group_hr() or app.can(q.restaurant_id, 'rota_edit', 1) or app.can(q.restaurant_id, 'hr_records', 1)
         or app.can(app.home_on(pid, current_date), 'rota_edit', 1))
    and (exists (select 1 from generate_series(q.start_date, q.end_date, interval '1 day') g
                  where app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date)
                    and not g::date = any(q.checked_days))
         or (q.kind in ('sick', 'maternity') and q.end_date >= current_date and q.start_date <= current_date + 1))
  order by q.start_date
$$;

CREATE OR REPLACE FUNCTION public.take_day_out_of_leave(req uuid, d date) returns text
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests; nid uuid; w date[]; why text; x date; seg_a date; segs daterange[] := '{}'; i int;
begin
  select * into q from public.requests where id = req;
  if q.id is null or q.status <> 'approved' or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity', 'sick')
     or d not between q.start_date and q.end_date then
    raise exception 'That day is not in this leave' using errcode = '22023';
  end if;
  if q.person_id = app.me() then raise exception 'Someone else corrects your own absence' using errcode = '42501'; end if;
  if not (case when q.kind = 'sick' then app.can_check_absence(q) else app.can_fix_absence(q) end) then
    -- same rule as the card: maternity, a locked week or a closed month only group HR (round 11)
    if q.kind = 'maternity' then raise exception 'Group HR handles work during a maternity leave' using errcode = '42501'; end if;
    if app.is_group_hr() is not true and (app.request_in_locked_week(q.restaurant_id, q.start_date, q.end_date) is not null
        or exists (select 1 from public.payroll_closes c where c.restaurant_id in (q.restaurant_id, app.home_on(q.person_id, q.start_date))
                     and c.month between date_trunc('month', q.start_date)::date and date_trunc('month', q.end_date)::date)) then
      raise exception 'That leave is in a locked week or a closed payroll month: group HR corrects it' using errcode = '42501';
    end if;
    raise exception 'HR or the GM corrects a recorded absence' using errcode = '42501';
  end if;
  if not app.worked_on(q.person_id, d) then raise exception 'There are no worked hours on that day' using errcode = '23514'; end if;
  select array_agg(g::date order by g) into w from generate_series(q.start_date, q.end_date, interval '1 day') g
   where (q.kind not in ('sick', 'maternity') or g::date <= (now() at time zone 'Europe/Belgrade')::date or g::date = d)   -- "Checked" never marks a planned day
     and app.worked_on(q.person_id, g::date) and not (q.kind = 'sick' and g::date = q.start_date);
  if q.kind in ('sick', 'maternity') then
    -- one doctor's note stays one sickness: splitting it would restart the employer's 30 days. The worked days are
    -- paid as hours; the alert is cleared and the check is logged.
    delete from public.notifications where kind = 'worked_on_leave'
       and ref in (select q.person_id || ':' || x2 from unnest(w) x2);
    if w <@ q.checked_days then return 'kept'; end if;
    perform set_config('app.correcting', 'on', true);
    update public.requests set checked_days = (select array_agg(distinct x2 order by x2) from unnest(q.checked_days || w) x2) where id = q.id;
    perform set_config('app.correcting', 'off', true);
    insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
    values (app.me(), 'requests', q.id::text, 'WORKED IN SICKNESS CHECKED', null, jsonb_build_object('days', to_jsonb(w)));
    return 'kept';
  end if;
  why := 'Worked on ' || (select string_agg(to_char(x2, 'DD.MM.YYYY'), ', ') from unnest(w) x2);
  -- the leave rebuilt as the runs of days between the worked days
  seg_a := null;
  for x in select g::date from generate_series(q.start_date, q.end_date, interval '1 day') g loop
    if x = any(w) then
      if seg_a is not null then segs := segs || daterange(seg_a, x - 1, '[]'); seg_a := null; end if;
    elsif seg_a is null then seg_a := x;
    end if;
  end loop;
  if seg_a is not null then segs := segs || daterange(seg_a, q.end_date, '[]'); end if;
  perform set_config('app.taking_out', 'on', true);
  if cardinality(segs) = 0 then
    perform public.correct_request(req, null, null, true, why);
  else
    perform public.correct_request(req, lower(segs[1]), upper(segs[1]) - 1, false, why);
    for i in 2 .. cardinality(segs) loop
      perform set_config('app.correcting', 'on', true);
      insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, at_work, doctor_note, decided_by, decided_at)
      values (q.restaurant_id, q.person_id, q.kind, lower(segs[i]), upper(segs[i]) - 1, 'approved',
              left(concat_ws(' · ', nullif(q.note, ''), 'Rest after ' || why), 500), q.reason, q.at_work, q.doctor_note, app.me(), now())
      returning id into nid;
      perform set_config('app.correcting', 'off', true);
    end loop;
  end if;
  perform set_config('app.taking_out', 'off', true);
  delete from public.notifications where kind = 'worked_on_leave' and ref in (select q.person_id || ':' || x2 from unnest(w) x2);
  return 'split';
end $$;

revoke all on function public.take_day_out_of_leave(uuid, date) from public, anon;
grant execute on function public.take_day_out_of_leave(uuid, date) to authenticated;
revoke all on function public.correct_request(uuid, date, date, boolean, text) from public, anon;
grant execute on function public.correct_request(uuid, date, date, boolean, text) to authenticated;
grant execute on function public.worked_on_leave(uuid) to authenticated;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 49 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
