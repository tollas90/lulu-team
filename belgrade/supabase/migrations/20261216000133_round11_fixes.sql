-- Round 11 fixes (panel of 300, security group, 17 Dec).
-- A requests.checked_days can no longer be filled in when a request is made (staff own_insert, manager_record):
--   a BEFORE INSERT trigger empties it unless take_day_out_of_leave itself is writing (app.correcting).
-- B take_day_out_of_leave uses the same rule as the card (app.can_fix_absence) on every path, "Checked" included:
--   maternity, a locked week or a closed payroll month only group HR. Only days that have passed (and the day asked) count.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000133'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000133 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
create or replace function app.requests_no_checked_days() returns trigger
language plpgsql set search_path to 'public', 'pg_temp' as $$
begin
  if coalesce(current_setting('app.correcting', true), '') <> 'on' then new.checked_days := '{}'; end if;
  return new;
end $$;
drop trigger if exists guard_requests_checked on public.requests;
create trigger guard_requests_checked before insert on public.requests for each row execute function app.requests_no_checked_days();

-- B ---------------------------------------------------------------------------------------------------------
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
  if not app.can_fix_absence(q) then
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

commit;
