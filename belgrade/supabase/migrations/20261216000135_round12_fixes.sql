-- Round 12 fixes (panel of 300, 17 Dec).
-- A guard_requests_decide freezes at_work and child_birth_date; a doctor's note can only be ticked, never taken away
--   (a manager could make a sickness "injury at work" at 100% pay, or untick the note to skip the 134 rule).
-- B Maternity: hr_record_absence takes the birth date; set_child_birth_date lengthens the leave to the new minimum
--   and returns the end date; guard_maternity steps aside when a last day cuts the leave (C).
-- C A last day (people.end_date): during maternity only group HR may set it (ZOR art. 187: fixed-term expiry only);
--   any approved absence running past it is cut to it, later ones are cancelled, and group HR is told.
-- D Staff surveys: answers wait in app.survey_inbox (no link to the person) and move into survey_answers in random
--   order once the survey has closed (close_survey, or hourly), so nobody can match answers to the "done" list.
-- E transfer_person can move someone to head office (same employer) once their open payroll months are closed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000135'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000135 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.guard_requests_decide() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or current_setting('app.correcting', true) = 'on' then return new; end if;
  -- the colleague agreeing to a swap (public.agree_swap) only sets swap_agreed_at
  if old.kind = 'swap' and old.swap_agreed_at is null and new.swap_agreed_at is not null and old.swap_person_id = app.me()
     and row(new.status, new.decided_by) is not distinct from row(old.status, old.decided_by) then
    old.swap_agreed_at := new.swap_agreed_at;
  end if;
  if row(new.restaurant_id, new.person_id, new.kind, new.start_date, new.end_date, new.swap_person_id, new.swap_agreed_at,
         new.note, new.created_at, new.reason, new.checked_days, new.at_work, new.child_birth_date)
     is distinct from row(old.restaurant_id, old.person_id, old.kind, old.start_date, old.end_date, old.swap_person_id,
         old.swap_agreed_at, old.note, old.created_at, old.reason, old.checked_days, old.at_work, old.child_birth_date) then
    raise exception 'Only the decision on a request can be changed' using errcode = '42501';
  end if;
  -- a doctor's note is only ever ticked; taking it away goes through a correction by HR or the GM (round 12)
  if coalesce(old.doctor_note, false) and not coalesce(new.doctor_note, false) then
    raise exception 'A doctor''s note once recorded stays. HR or the GM corrects the sickness with a reason' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined')
     and not app.outranks(new.person_id, new.restaurant_id) and not app.hr_late()
     and not (current_setting('app.auto_decide', true) = 'on' and new.kind = 'swap' and new.status = 'approved') then
    raise exception 'Only someone ranked above this person can decide their request' using errcode = '42501';
  end if;
  if new.status = 'approved' and old.status <> 'approved' then
    if app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date) is not null then
      raise exception 'They worked on %. Decline this request and ask for new dates that leave out the days worked', app.leave_worked_days(new.person_id, new.kind, new.start_date, new.end_date)
        using errcode = '23514';
    end if;
    if new.kind = 'annual_leave' then
      perform app.check_annual_leave(new.id, new.person_id, new.start_date, new.end_date);
    end if;
    if new.kind <> 'swap' and app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date) is not null and not app.hr_late() then
      raise exception 'The week of % is locked. Group HR approves it late, with a note (HR, Leave and absence)',
        to_char(app.request_in_locked_week(new.restaurant_id, new.start_date, new.end_date), 'DD.MM.YYYY') using errcode = '42501';
    end if;
  end if;
  if new.status is distinct from old.status and new.status in ('approved', 'declined') then
    new.decided_by := case when current_setting('app.auto_decide', true) = 'on' then null else app.me() end;
    new.decided_at := now();
  elsif new.status is distinct from old.status then          -- cancelled: no decider
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
  else                                                          -- no new decision: the old one stays as it was
    new.decided_by := old.decided_by;
    new.decided_at := old.decided_at;
    new.decline_reason := old.decline_reason;
  end if;
  return new;
end $$;

-- B ---------------------------------------------------------------------------------------------------------
drop function if exists public.hr_record_absence(uuid, text, date, date, text, text);
CREATE OR REPLACE FUNCTION public.hr_record_absence(pid uuid, p_kind text, d_from date, d_to date, note_text text, reason_text text default null, p_birth date default null)
returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid; nid uuid; worked text;
begin
  if not (app.is_group_hr() or app.is_owner()) then raise exception 'Only group HR records this' using errcode = '42501'; end if;
  if p_kind not in ('sick', 'annual_leave', 'paid_leave', 'unpaid_leave', 'maternity') then
    raise exception 'Choose sickness or a kind of leave' using errcode = '22023';
  end if;
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if coalesce(trim(note_text), '') = '' then
    raise exception 'Add a note, e.g. the sick note number or why it is recorded late' using errcode = '23514';
  end if;
  if d_from < (date_trunc('month', now() at time zone 'Europe/Belgrade') - interval '6 months')::date then
    raise exception 'Older than 6 months: the payroll provider corrects this by hand' using errcode = '22023';
  end if;
  -- sickness may cover a day they went home sick (that day's hours are paid as work); leave may not cover days worked
  worked := app.leave_worked_days(pid, p_kind, d_from, d_to);
  if worked is not null then
    raise exception 'They worked on %. Change the leave dates so they leave out the days worked', worked using errcode = '23514';
  end if;
  rid := app.home_on(pid, d_from);
  if rid is null then raise exception 'Person not found' using errcode = 'P0002'; end if;
  perform set_config('app.hr_late', 'on', true);
  if p_birth is not null and (p_kind <> 'maternity' or p_birth > (now() at time zone 'Europe/Belgrade')::date or p_birth < d_from - 14 or p_birth > d_from + 60) then
    raise exception 'Choose the birth date: from % to %, not in the future', to_char(d_from - 14, 'DD.MM.YYYY'),
      to_char(least(d_from + 60, (now() at time zone 'Europe/Belgrade')::date), 'DD.MM.YYYY') using errcode = '22023';
  end if;
  insert into public.requests (restaurant_id, person_id, kind, start_date, end_date, status, note, reason, child_birth_date)
  values (rid, pid, p_kind, d_from, d_to, 'approved', trim(note_text), nullif(trim(coalesce(reason_text, '')), ''), p_birth)
  returning id into nid;
  perform set_config('app.hr_late', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'requests', nid::text, 'RECORDED LATE BY HR', jsonb_build_object('kind', p_kind, 'from', d_from, 'to', d_to, 'note', note_text));
  return nid;
end $$;
revoke all on function public.hr_record_absence(uuid, text, date, date, text, text, date) from public, anon;
grant execute on function public.hr_record_absence(uuid, text, date, date, text, text, date) to authenticated;

create or replace function app.guard_maternity() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare f date;
begin
  if new.kind <> 'maternity' or auth.uid() is null or coalesce(current_setting('app.leaving', true), '') = 'on' then return new; end if;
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
      raise exception 'Maternity leave lasts at least until the child is 3 months old: until % at the earliest. Record it until then, or enter the child''s birth date',
        to_char(f, 'DD.MM.YYYY') using errcode = '23514';
    end if;
  end if;
  return new;
end $$;

drop function if exists public.set_child_birth_date(uuid, date);
create or replace function public.set_child_birth_date(req uuid, d date) returns date
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare q public.requests; f date; new_end date;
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
  -- a later birth moves the 3-month minimum: the leave is lengthened to it in the same step (round 12)
  f := app.maternity_floor(q.start_date, d);
  new_end := greatest(q.end_date, f);
  perform set_config('app.birth_date', 'on', true);
  perform set_config('app.correcting', 'on', true);
  update public.requests set child_birth_date = d, end_date = new_end where id = q.id;
  perform set_config('app.correcting', 'off', true);
  perform set_config('app.birth_date', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'requests', q.id::text, 'BIRTH DATE', jsonb_build_object('child_birth_date', q.child_birth_date), jsonb_build_object('child_birth_date', d, 'end_date', new_end));
  return new_end;
end $$;
revoke all on function public.set_child_birth_date(uuid, date) from public, anon;
grant execute on function public.set_child_birth_date(uuid, date) to authenticated;

-- C ---------------------------------------------------------------------------------------------------------
create or replace function app.guard_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare m date;
begin
  if auth.uid() is null or new.end_date is null or new.end_date is not distinct from old.end_date then return new; end if;
  select max(r.end_date) into m from public.requests r
   where r.person_id = new.id and r.kind = 'maternity' and r.status = 'approved' and r.end_date > new.end_date;
  if m is not null and not app.is_group_hr() then
    raise exception 'Maternity leave runs to %. Only group HR sets a last day during it, and only when a fixed-term contract runs out (ZOR art. 187)',
      to_char(m, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_last_day on public.people;
create trigger guard_last_day before update of end_date on public.people for each row execute function app.guard_last_day();

create or replace function app.cut_leave_at_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare n int := 0; nm text;
begin
  if new.end_date is null or new.end_date is not distinct from old.end_date then return new; end if;
  perform set_config('app.correcting', 'on', true);
  perform set_config('app.leaving', 'on', true);
  select count(*) into n from public.requests r where r.person_id = new.id and r.status = 'approved'
     and r.kind in ('sick', 'maternity') and r.end_date > new.end_date;
  update public.requests set end_date = new.end_date,
         note = left(concat_ws(' · ', nullif(note, ''), 'Ends with the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
   where person_id = new.id and status = 'approved' and kind <> 'swap' and start_date <= new.end_date and end_date > new.end_date;
  update public.requests set status = 'cancelled',
         note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: after the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
   where person_id = new.id and status in ('approved', 'pending') and kind <> 'swap' and start_date > new.end_date;
  perform set_config('app.leaving', 'off', true);
  perform set_config('app.correcting', 'off', true);
  if n > 0 then
    select full_name into nm from public.people where id = app.me();
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', new.id::text || ':last:' || new.end_date, 'Last day set during an absence',
           format('%s set %s as the last day of %s, during a sickness or maternity leave. The absence now ends that day.', coalesce(nm, 'Someone'),
                  to_char(new.end_date, 'DD.MM.YYYY'), new.full_name),
           'Poslednji dan tokom odsustva',
           format('%s je upisao/la %s kao poslednji dan za %s, tokom bolovanja ili porodiljskog odsustva. Odsustvo se sada završava tog dana.', coalesce(nm, 'Neko'),
                  to_char(new.end_date, 'DD.MM.YYYY'), new.full_name),
           '#/person?id=' || new.id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> new.id
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists zz_cut_leave_at_last_day on public.people;
create trigger zz_cut_leave_at_last_day after update of end_date on public.people for each row execute function app.cut_leave_at_last_day();

-- D ---------------------------------------------------------------------------------------------------------
create table if not exists app.survey_inbox (
  survey_id uuid not null references public.surveys(id) on delete cascade,
  restaurant_id uuid not null,
  department_id uuid,
  s_manager smallint not null check (s_manager between 1 and 5),
  s_team smallint not null check (s_team between 1 and 5),
  s_workload smallint not null check (s_workload between 1 and 5),
  s_training smallint not null check (s_training between 1 and 5),
  s_recommend smallint not null check (s_recommend between 1 and 5),
  comment text check (comment is null or length(comment) <= 600)
);
alter table app.survey_inbox enable row level security;
alter table app.survey_inbox force row level security;
revoke all on app.survey_inbox from public, anon, authenticated;

create or replace function app.survey_flush() returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  -- answers of closed surveys move in one statement, in random order: no link to who answered or when
  with m as (delete from app.survey_inbox i using public.surveys s where s.id = i.survey_id and not app.survey_open(s) returning i.*)
  insert into public.survey_answers (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment)
  select survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment from m order by random();
end $$;
revoke all on function app.survey_flush() from public, anon, authenticated;

create or replace function public.answer_survey(sid uuid, a jsonb, p_comment text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; p public.people; c text := nullif(trim(coalesce(p_comment, '')), '');
begin
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  if not app.survey_open(s) then raise exception 'This survey has closed'; end if;
  select * into p from public.people where id = app.me();
  if p.id is null or p.id not in (select * from app.survey_people(s)) then raise exception 'This survey was not sent to you'; end if;
  if c is not null and length(c) > 600 then raise exception 'Keep the comment under 600 characters'; end if;
  begin
    insert into public.survey_done (survey_id, person_id) values (sid, p.id);
  exception when unique_violation then raise exception 'You have already answered this survey';
  end;
  insert into app.survey_inbox (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment)
  values (sid, p.restaurant_id, p.department_id, (a->>'manager')::smallint, (a->>'team')::smallint, (a->>'workload')::smallint,
          (a->>'training')::smallint, (a->>'recommend')::smallint, c);
  update public.notifications set read_at = now() where person_id = p.id and kind = 'survey' and ref = sid::text and read_at is null;
exception when not_null_violation or check_violation or invalid_text_representation then
  raise exception 'Answer all five questions with 1 to 5';
end $$;

create or replace function public.close_survey(sid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can see staff surveys' using errcode = '42501'; end if;
  update public.surveys set closed_at = now() where id = sid and closed_at is null;
  update public.notifications set read_at = now() where kind = 'survey' and ref = sid::text and read_at is null;
  perform app.survey_flush();
end $$;
revoke all on function public.answer_survey(uuid, jsonb, text), public.close_survey(uuid) from public, anon;
grant execute on function public.answer_survey(uuid, jsonb, text), public.close_survey(uuid) to authenticated;

-- answers already given: rewritten once in random order, so their order and transaction no longer match survey_done
with x as (delete from public.survey_answers returning *)
insert into public.survey_answers select * from x order by random();

do $c$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-survey-flush';
    perform cron.schedule('belgrade-survey-flush', '3 * * * *', 'select app.survey_flush()');
  end if;
end $c$;

-- E ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.transfer_person(pid uuid, new_rid uuid, new_dep uuid, p_from date, new_employer uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare p record;
begin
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
  if app.is_head_office(new_rid) then
    if exists (select 1 from public.hours h where h.person_id = pid
                 and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id
                                   and c.month = date_trunc('month', h.work_date)::date)) then
      raise exception 'They have hours in a payroll month that is not closed yet (%). Move them to head office once that month is closed',
        (select to_char(min(h.work_date), 'DD.MM.YYYY') from public.hours h where h.person_id = pid
          and not exists (select 1 from public.payroll_closes c where c.restaurant_id = h.restaurant_id and c.month = date_trunc('month', h.work_date)::date))
        using errcode = '23514';
    end if;
  elsif (select company_id from public.restaurants where id = new_rid) is distinct from p.employer_id
     or coalesce(new_employer, p.employer_id) is distinct from p.employer_id then
    raise exception 'A move to another company is a leave and a new start: put a last day here, then add them as a new starter at the new company' using errcode = '23514';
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
  update public.role_assignments set restaurant_id = new_rid
   where person_id = pid and role = 'staff' and restaurant_id = p.restaurant_id;
  update public.role_assignments set valid_until = coalesce(p_from, (now() at time zone 'Europe/Belgrade')::date) - 1
   where person_id = pid and role <> 'staff' and restaurant_id = p.restaurant_id;
  delete from public.rota_group_members where person_id = pid;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'people', pid::text, 'TRANSFER',
          jsonb_build_object('from', p.restaurant_id, 'to', new_rid, 'from_date', p_from, 'employer', new_employer));
end $$;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 50 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
