-- Panel of 300, round 6 fixes.
-- A the clock always finishes a started shift, also when it writes a new hours row (clock-out and a manager's clock-out) on a
--   day that became leave or sickness; the restaurant's managers are told. Someone clocked in counts as working that day, so
--   leave cannot be approved over it.
-- B extra hours: a withdrawn ask is recorded as withdrawn (who, when), not as the worker saying no; group HR may withdraw too;
--   a cover restaurant asks only for someone on its rota that week; when the home restaurant takes over an ask the cover
--   restaurant is told and the old alerts go; the worker is told which restaurant asks.
-- C a rule change keeps the minimum wage in force this month (a dated rate is not overwritten by an older one).
-- D audits: a critical item answered Partly fails the audit like a No; an audit with more than half its items N/A is refused;
--   chemical and disinfectant items become critical in new audits.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000125'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000125 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A the clock always finishes a started shift
CREATE OR REPLACE FUNCTION app.guard_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  -- the stored hour figures are being worked out again (holiday or rule change): nothing else changes
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on'
     and to_jsonb(new) - '{calc_hours,calc_night,calc_holiday}'::text[] = to_jsonb(old) - '{calc_hours,calc_night,calc_holiday}'::text[] then
    return new;
  end if;
  if exists (select 1 from public.hours h
              where h.person_id = new.person_id and h.id <> new.id and not coalesce(h.no_show, false)
                and not coalesce(new.no_show, false)
                and h.start_at < new.end_at and h.end_at > new.start_at) then
    raise exception 'These hours overlap other hours for the same person' using errcode = '23P01';
  end if;
  if auth.uid() is null then return new; end if;
  if app.week_locked(new.restaurant_id, new.work_date)
     or (tg_op = 'UPDATE' and app.week_locked(old.restaurant_id, old.work_date)) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  -- no hours on a day of approved leave, nor on a sick day after the first (the day they went home sick)
  if not coalesce(new.no_show, false)
     and (current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on')
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and new.work_date between rq.start_date and rq.end_date
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity')
                        or (rq.kind = 'sick' and new.work_date > rq.start_date))) then
    -- the clock finishes a shift that was started: the hours are kept and the managers shorten the absence
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'worked_on_leave', new.person_id || ':' || new.work_date, 'Worked on a day of leave',
           format('%s worked on %s, a day of approved leave or sickness. Shorten the absence so the day is not paid twice.',
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           'Rad na dan odsustva',
           format('%s je radio/la %s, na dan odobrenog odsustva ili bolovanja. Skratite odsustvo da dan ne bude plaćen dva puta.',
                  (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY')),
           '#/person?id=' || new.person_id
      from public.role_assignments ra
     where ra.restaurant_id = new.restaurant_id and ra.role in ('manager', 'gm') and (ra.valid_until is null or ra.valid_until >= current_date)
    on conflict do nothing;
  elsif not coalesce(new.no_show, false)
     and (tg_op = 'INSERT' or row(new.start_at, new.end_at, new.break_min, new.no_show) is distinct from row(old.start_at, old.end_at, old.break_min, old.no_show))
     and exists (select 1 from public.requests rq where rq.person_id = new.person_id and rq.status = 'approved'
                   and new.work_date between rq.start_date and rq.end_date
                   and (rq.kind in ('annual_leave', 'paid_leave', 'unpaid_leave', 'maternity')
                        or (rq.kind = 'sick' and new.work_date > rq.start_date))) then
    raise exception '% is on approved leave or sickness for this person. Shorten or cancel the absence first', to_char(new.work_date, 'DD.MM.YYYY')
      using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' and row(new.person_id, new.restaurant_id, new.work_date)
                          is distinct from row(old.person_id, old.restaurant_id, old.work_date) then
    raise exception 'Hours cannot be moved to another person, restaurant or day. Add a new row instead' using errcode = '42501';
  end if;
  -- clock times are written only by the clock itself
  if tg_op = 'UPDATE' and row(new.clock_in, new.clock_out, new.rota_start) is distinct from row(old.clock_in, old.clock_out, old.rota_start)
     and current_setting('app.clocking', true) is distinct from 'on' then
    raise exception 'Clock times cannot be changed' using errcode = '42501';
  end if;
  -- an early start is paid only when a manager ranked above the person approves it
  if new.early_ok and (tg_op = 'INSERT' or not old.early_ok) and current_setting('app.clocking', true) is distinct from 'on'
     and not app.outranks(new.person_id, new.restaurant_id) then
    raise exception 'Only someone ranked above this person can approve an early start' using errcode = '42501';
  end if;
  -- Your own confirmed hours changed by you (clocking out late): back to "to check", never self-confirmed.
  if tg_op = 'UPDATE' and new.person_id = app.me() and old.confirmed_by is not null
     and new.confirmed_by is not distinct from old.confirmed_by
     and row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min) then
    new.confirmed_by := null; new.confirmed_at := null;
    new.week_approved_by := null; new.week_approved_at := null;
    return new;
  end if;
  if new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null or new.confirmed_by <> old.confirmed_by
                                        or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min)) then
    if new.person_id = app.me() then
      raise exception 'Someone else must confirm your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours' using errcode = '42501';
    end if;
    new.confirmed_by := app.me();
    new.confirmed_at := now();
  end if;
  if new.week_approved_by is not null and (tg_op = 'INSERT' or new.week_approved_by is distinct from old.week_approved_by) then
    if new.person_id = app.me() then
      raise exception 'Someone else must approve your own hours' using errcode = '42501';
    end if;
    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can sign off their week' using errcode = '42501';
    end if;
    new.week_approved_by := app.me();
    new.week_approved_at := now();
  end if;
  return new;
end $$;
CREATE OR REPLACE FUNCTION public.close_clock_entry(entry uuid, out_local timestamp without time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  e record; r record; sh record; hid uuid; local_in timestamp; local_out timestamp; pay_in timestamp; pay_out timestamp; brk int;
begin
  select * into e from public.clock_entries where id = entry for update;
  if e.id is null then raise exception 'This clock-in is no longer there. Refresh the page' using errcode = 'P0002'; end if;
  if not (app.can(e.restaurant_id, 'hours', 2) or app.is_shift_lead(e.restaurant_id)) then
    raise exception 'Only a manager of this restaurant can clock someone out' using errcode = '42501';
  end if;
  if e.person_id = app.me() then
    raise exception 'Another manager closes your own clock-in' using errcode = '42501';
  end if;
  if e.out_at is not null then raise exception 'This person is already clocked out' using errcode = 'P0001'; end if;
  select * into r from public.restaurants where id = e.restaurant_id;
  local_in := date_trunc('minute', e.in_at at time zone r.timezone);
  local_out := date_trunc('minute', out_local);
  if local_out is null or local_out <= local_in then
    raise exception 'The clock-out time must be after the clock-in at %', to_char(local_in, 'HH24:MI') using errcode = '22023';
  end if;
  if local_out > local_in + interval '16 hours' and app.law('max16') then
    raise exception 'A shift can be at most 16 hours. Check the time' using errcode = '22023';
  end if;
  if local_out > (now() at time zone r.timezone) then
    raise exception 'The clock-out time cannot be in the future' using errcode = '22023';
  end if;
  update public.clock_entries set out_at = local_out at time zone r.timezone where id = e.id;
  select s.* into sh from public.shifts s
   where s.person_id = e.person_id and s.restaurant_id = e.restaurant_id and s.kind = 'work' and s.work_date = e.work_date
     and s.start_at between local_in - interval '4 hours' and local_in + interval '4 hours'
   order by abs(extract(epoch from (s.start_at - local_in))) limit 1;
  pay_in := case when sh.id is not null and local_in <= sh.start_at then sh.start_at else app.q15(local_in) end;
  pay_out := app.q15(local_out);
  if pay_out <= pay_in then pay_out := pay_in + interval '15 minutes'; end if;
  brk := coalesce(sh.break_min, 0);
  if brk * interval '1 minute' >= pay_out - pay_in then brk := 0; end if;
  perform set_config('app.clock_close', 'on', true);
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, clock_in, clock_out, rota_start, note)
  values (e.restaurant_id, e.person_id, e.work_date, pay_in, pay_out, brk, 'changed', local_in, local_out, sh.start_at,
          'Clocked out by a manager')
  on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'changed',
         clock_in = excluded.clock_in, clock_out = excluded.clock_out, confirmed_by = null, confirmed_at = null
  returning id into hid;
  perform set_config('app.clock_close', 'off', true);
  update public.clock_entries set hours_id = hid where id = e.id;
  return jsonb_build_object('status', 'out', 'hours_id', hid,
                            'hours', round(((extract(epoch from (pay_out - pay_in)) / 60 - brk) / 60)::numeric, 2));
end $$;
create or replace function app.worked_on(pid uuid, d date) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.hours h where h.person_id = pid and h.work_date = d and not h.no_show and coalesce(h.calc_hours, 0) > 0)
      or exists (select 1 from public.clock_entries c where c.person_id = pid and c.work_date = d and c.out_at is null)
$$;
revoke all on function app.worked_on(uuid, date) from public, anon;

-- B extra hours
alter table public.extra_hours add column if not exists withdrawn_at timestamptz;
alter table public.extra_hours add column if not exists withdrawn_by uuid references public.people(id);
CREATE OR REPLACE FUNCTION public.ask_extra_hours(pid uuid, week date, hrs numeric, at_rid uuid default null) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare rid uuid := app.home_on(pid, week); wk date := week - (extract(isodow from week)::int - 1); nid uuid; nm text; p record;
        fw numeric := coalesce((app.rules_at(week) ->> 'week_hours')::numeric, 40); x record; agreed numeric; asker uuid;
        mon date := (now() at time zone 'Europe/Belgrade')::date - (extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 1);
begin
  -- the asking restaurant: the home restaurant, or the restaurant where the shift is
  asker := case when at_rid is not null and at_rid <> rid then at_rid else rid end;
  if not app.can(asker, 'rota_edit', 2) then
    raise exception 'Only a manager of their restaurant, or of the restaurant where the shift is, asks for this' using errcode = '42501';
  end if;
  if asker <> rid and not exists (select 1 from public.shifts s where s.person_id = pid and s.restaurant_id = asker and s.kind = 'work'
                                     and s.work_date between week - (extract(isodow from week)::int - 1) and week - (extract(isodow from week)::int - 1) + 6) then
    raise exception 'Put them on your rota that week first. Only the restaurant where they work asks for extra hours' using errcode = '23514';
  end if;
  select * into p from public.people where id = pid;
  if p is null or p.agency or p.week_hours is null or p.week_hours <= 0 or p.week_hours >= fw then
    raise exception 'Extra hours are only for staff on a part-time contract' using errcode = '23514';
  end if;
  if p.end_date is not null and p.end_date < wk then raise exception 'This person has left' using errcode = '23514'; end if;
  if wk < mon then raise exception 'That week is over. Agree extra hours before they are worked' using errcode = '23514'; end if;
  select coalesce(sum(hours), 0) into agreed from public.extra_hours where person_id = pid and week_start = wk and agreed_at is not null;
  if hrs is null or hrs <= 0 or p.week_hours + agreed + hrs > fw then
    raise exception 'Ask for at most % extra hours: the contract plus all extra hours that week cannot go over full time',
      greatest(0, round(fw - p.week_hours - agreed, 1)) using errcode = '22023';
  end if;
  select * into x from public.extra_hours where person_id = pid and week_start = wk and declined_at is null and agreed_at is null for update;
  -- the home restaurant comes first: its ask replaces a cover restaurant's waiting ask
  if x.id is not null and x.restaurant_id is distinct from asker and asker <> rid then
    raise exception 'Another restaurant is already waiting for their answer for that week' using errcode = '23514';
  end if;
  if x.id is not null then
    update public.extra_hours set hours = hrs, asked_by = app.me(), restaurant_id = asker where id = x.id returning id into nid;
    delete from public.notifications where kind in ('extra_hours', 'extra_hours_cover') and ref = nid::text and read_at is null;
    if x.restaurant_id is distinct from asker then
      -- the cover restaurant's ask was replaced by the home restaurant's: tell whoever asked
      insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
      select x.asked_by, 'extra_hours_replaced', nid::text, 'Extra hours ask replaced',
             format('%s replaced your ask to %s for the week of %s. Their home restaurant asks for %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             'Zahtev za dodatne sate zamenjen',
             format('%s je zamenio vaš zahtev za %s za nedelju od %s. Matični restoran traži %s h.', (select name from public.restaurants where id = asker), p.full_name, to_char(wk, 'DD.MM.'), hrs),
             '#/rota?r=' || x.restaurant_id || '&w=' || wk
       where x.asked_by is not null and x.asked_by <> app.me()
      on conflict do nothing;
      insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
      values (app.me(), 'extra_hours', nid::text, 'EXTRA HOURS REPLACED', jsonb_build_object('restaurant', x.restaurant_id, 'hours', x.hours),
              jsonb_build_object('restaurant', asker, 'hours', hrs));
    end if;
  else
    insert into public.extra_hours (person_id, restaurant_id, week_start, hours, asked_by)
    values (pid, asker, wk, hrs, app.me()) returning id into nid;
  end if;
  select full_name into nm from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, 'extra_hours', nid::text, 'Extra hours?',
          format('%s (%s) asks if you can work %s h more than your contract in the week of %s (paid +26%%).', coalesce(nm, 'Your manager'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          'Dodatni sati?',
          format('%s (%s) pita da li možeš da radiš %s h više od ugovora u nedelji od %s (plaćeno +26%%).', coalesce(nm, 'Menadžer'), (select name from public.restaurants where id = asker), hrs, to_char(wk, 'DD.MM.')),
          '#/extra?id=' || nid)
  on conflict do nothing;
  -- a cover restaurant's ask is shown to the home restaurant's managers too
  if asker <> rid then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'extra_hours_cover', nid::text, 'Extra hours asked by another restaurant',
           format('%s asked %s for %s h more in the week of %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           'Dodatni sati iz drugog restorana',
           format('%s je tražio od %s %s h više u nedelji od %s.', (select name from public.restaurants where id = asker), p.full_name, hrs, to_char(wk, 'DD.MM.')),
           '#/rota?r=' || rid || '&w=' || wk
      from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role in ('manager', 'gm') and (ra.valid_until is null or ra.valid_until >= current_date)
       and ra.person_id <> app.me()
    on conflict do nothing;
  end if;
  return nid;
end $$;
CREATE OR REPLACE FUNCTION public.withdraw_extra_hours(xid uuid) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare x record;
begin
  select * into x from public.extra_hours where id = xid for update;
  if x is null or x.agreed_at is not null or x.declined_at is not null then
    raise exception 'This ask is no longer waiting' using errcode = 'P0002';
  end if;
  if not (app.can(x.restaurant_id, 'rota_edit', 2) or app.can(app.home_on(x.person_id, x.week_start), 'rota_edit', 2) or app.is_group_hr()) then
    raise exception 'Only a manager of their restaurant, or of the restaurant that asked, withdraws this' using errcode = '42501';
  end if;
  -- closed like a "no" so a new ask can follow, but recorded as withdrawn by the restaurant
  update public.extra_hours set declined_at = now(), withdrawn_at = now(), withdrawn_by = app.me() where id = xid;
  delete from public.notifications where kind in ('extra_hours', 'extra_hours_cover') and ref = xid::text and read_at is null;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'extra_hours', xid::text, 'EXTRA HOURS WITHDRAWN', jsonb_build_object('person', x.person_id, 'week', x.week_start));
end $$;

-- C
CREATE OR REPLACE FUNCTION app.rule_pack_version() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare d date := case when tg_op = 'INSERT' then date '2000-01-01' else date_trunc('month', (now() at time zone 'Europe/Belgrade'))::date end;
        r jsonb := new.rules; cur jsonb;
begin
  -- the minimum wage in force this month stays, unless this change sets the minimum wage itself
  if tg_op = 'UPDATE' and (new.rules -> 'min_hourly_gross') is not distinct from (old.rules -> 'min_hourly_gross')
     and new.code = (select rule_pack from public.group_settings limit 1) then
    cur := app.rules_at(d) -> 'min_hourly_gross';
    if cur is not null and cur <> 'null'::jsonb then r := r || jsonb_build_object('min_hourly_gross', cur); end if;
  end if;
  insert into public.rule_pack_versions (code, effective_from, rules) values (new.code, d, r)
  on conflict (code, effective_from) do update set rules = excluded.rules, set_at = now();
  -- later dated versions take the change too, each keeping its own minimum wage
  update public.rule_pack_versions v
     set rules = new.rules - 'min_hourly_gross'
                 || case when v.rules ? 'min_hourly_gross' then jsonb_build_object('min_hourly_gross', v.rules -> 'min_hourly_gross') else '{}'::jsonb end,
         set_at = now()
   where v.code = new.code and v.effective_from > d;
  return null;
end $$;

-- D
CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; missing text[] := '{}'; crit_na text[] := '{}';
        secs jsonb; sc numeric;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and e.kind = 'audit' then
    raise exception 'A finished audit cannot be changed. Start a new one' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (fld ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(fld ->> 'id', v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (fld ->> 'id' || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_note', x);
      end if;
      x := ans ->> (fld ->> 'id' || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') then raise exception 'That photo does not belong to this audit'; end if;
        clean := clean || jsonb_build_object(fld ->> 'id' || '_photo', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> (fld ->> 'id') in ('na', 'partly')
         and length(coalesce(trim(clean ->> (fld ->> 'id' || '_note')), '')) < 5 then
        crit_na := crit_na || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Partly or Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit'
     and (select count(*) filter (where clean ->> (f ->> 'id') = 'na') * 2 > count(*) from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    raise exception 'More than half of the items are marked Not applicable. Answer the items that you checked' using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  -- Score: per section, Yes = full points, Partly = half, No = 0, Not applicable left out; a critical No or Partly fails the whole audit (score 0).
  if exists (select 1 from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    with items as (
      select f ->> 'section' as sec, ord, (f ->> 'points')::numeric as pts, coalesce((f ->> 'critical')::boolean, false) as crit, clean ->> (f ->> 'id') as a
      from jsonb_array_elements(e.fields) with ordinality t(f, ord) where f ->> 'type' = 'check'),
    s as (
      select sec, min(ord) as o, sum(pts) filter (where a is distinct from 'na') as mx, bool_or(crit and a in ('no', 'partly')) as crit_no,
             case when bool_or(crit and a in ('no', 'partly')) then 0
                  else sum(case a when 'yes' then pts when 'partly' then pts / 2 else 0 end) end as earned
      from items group by sec)
    select jsonb_agg(jsonb_build_object('name', sec, 'earned', earned, 'max', mx) order by o),
           case when bool_or(s.crit_no) then 0 else round(100 * sum(earned) / nullif(sum(mx), 0), 1) end
      into secs, sc from s;
  end if;
  update public.form_entries
     set answers = clean, sections = secs, score = sc,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a fix on Today; a corrected answer closes or reopens it.
  if finish and e.kind = 'audit' then
    delete from public.audit_fixes a where a.entry_id = entry and a.status = 'open'
      and coalesce(clean ->> a.item_id, '') not in ('partly', 'no');
    insert into public.audit_fixes (entry_id, restaurant_id, item_id, section, label, answer, note, photo)
    select entry, e.restaurant_id, f ->> 'id', f ->> 'section', f ->> 'label', clean ->> (f ->> 'id'),
           clean ->> (f ->> 'id' || '_note'), clean ->> (f ->> 'id' || '_photo')
    from jsonb_array_elements(e.fields) f
    where f ->> 'type' = 'check' and clean ->> (f ->> 'id') in ('partly', 'no')
    on conflict (entry_id, item_id) do update set answer = excluded.answer, note = excluded.note, photo = excluded.photo
      where audit_fixes.status = 'open';
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', sc);
end $$;
update public.form_templates t
   set fields = (select jsonb_agg(case when f ->> 'id' in ('k61', 'k62', 'b24', 'b25', 'p08') then f || '{"critical": true}'::jsonb else f end order by o)
                   from jsonb_array_elements(t.fields) with ordinality x(f, o))
 where t.kind = 'audit' and t.key in ('audit_kitchen', 'audit_bar', 'audit_pastry');

create or replace function public.app_min_version() returns int language sql immutable as $$ select 39 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
