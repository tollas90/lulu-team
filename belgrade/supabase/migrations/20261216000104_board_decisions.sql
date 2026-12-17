-- Board 3, Zsolt's decisions (16 Dec 2026), database part:
--  D5  a GM adds a starter with 5 fields; the person is "waiting for HR" until group HR completes them
--  D6  five access levels only (Team, Manager, GM, Group HR, Owner); the editable presets and extras are gone
--  D8  the change log keeps HR, pay and closes for 5 years, the rota and clock for 12 months
--  D9  a move inside a company is dated (today or earlier); a move to another company is a leave and a new start
--  D10 one named signatory per company; every new pay rate needs a second person to approve it
--  D13 restaurant colours must stay readable (contrast check)
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000104'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000104 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- ---------------------------------------------------------------- D6 five levels
CREATE OR REPLACE FUNCTION app.access(rid uuid, p_area text) RETURNS smallint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(greatest(
    (select max(app.access_default(ra.role::text, p_area))
       from public.role_assignments ra
       join public.people p on p.id = ra.person_id
      where p.user_id = auth.uid()
        and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
        and app.role_live(ra)
        and (ra.restaurant_id is null or ra.restaurant_id = rid)
        -- PIN sign-ins (no second step) only ever get the Team basics, whatever the Team preset says
        and ((ra.role = 'staff' and p_area in ('own', 'rota_view')) or app.strong_session())),
    -- a shift lead gets no extra reading rights: today's names, times and clock come from public.lead_today (board 3, decision 2)
    null::smallint
  ), 0)::smallint
$$;
drop function if exists public.grant_extra_access(uuid, uuid, text, smallint, date, text);
drop function if exists public.remove_extra_access(uuid);
drop function if exists public.reset_access_presets();
drop function if exists public.set_access_preset(text, text, smallint);
drop table if exists public.access_extras;
drop table if exists public.access_presets;

-- only the five levels can be given (supervisor, area manager and CEO are no longer used)
alter table public.role_assignments drop constraint if exists role_five_levels;
alter table public.role_assignments add constraint role_five_levels
  check (role::text in ('staff', 'manager', 'gm', 'group_hr', 'owner'));

-- who sees what, straight from the code (read only, for Group set-up)
create or replace function public.access_matrix() returns table (role text, area text, level smallint)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select r, a, app.access_default(r, a)
  from unnest(array['staff', 'manager', 'gm', 'group_hr', 'owner']) with ordinality r(r, i),
       unnest(array['own', 'rota_view', 'rota_edit', 'hours', 'end_of_day', 'sales', 'labour', 'pay', 'hr_records',
                    'payroll', 'control_centre', 'group', 'access']) with ordinality a(a, j)
  where auth.uid() is not null
  order by i, j
$$;
revoke all on function public.access_matrix() from public, anon;
grant execute on function public.access_matrix() to authenticated;

-- ---------------------------------------------------------------- D5 starters waiting for HR
alter table public.people add column if not exists hr_pending boolean not null default false;
grant insert (hr_pending), update (hr_pending) on public.people to authenticated;

create or replace function app.guard_people_hr_pending() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then
    -- whoever is not group HR adds a starter "waiting for HR"
    new.hr_pending := not (app.is_group_hr() or app.is_owner());
  elsif new.hr_pending is distinct from old.hr_pending and not (app.is_group_hr() or app.is_owner()) then
    raise exception 'Group HR completes a new starter' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_people_hr_pending on public.people;
create trigger guard_people_hr_pending before insert or update of hr_pending on public.people
  for each row execute function app.guard_people_hr_pending();

-- a starter the GM adds gets team access at once (so they can have a PIN and go on the rota)
create or replace function app.starter_team_access() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if new.hr_pending then
    insert into public.role_assignments (person_id, role, restaurant_id) values (new.id, 'staff', new.restaurant_id)
    on conflict do nothing;
  end if;
  return null;
end $$;
drop trigger if exists starter_team_access on public.people;
create trigger starter_team_access after insert on public.people
  for each row execute function app.starter_team_access();

-- ---------------------------------------------------------------- D9 moves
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
  if (select company_id from public.restaurants where id = new_rid) is distinct from p.employer_id
     or coalesce(new_employer, p.employer_id) is distinct from p.employer_id then
    raise exception 'A move to another company is a leave and a new start: put a last day here, then add them as a new starter at the new company' using errcode = '23514';
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set restaurant_id = new_rid, department_id = new_dep, shift_lead = false,
         employer_id = coalesce(new_employer, (select company_id from public.restaurants where id = new_rid), employer_id)
   where id = pid;
  perform set_config('app.linking', 'off', true);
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

-- ---------------------------------------------------------------- D10 signatory and second approver
alter table public.companies add column if not exists signatory_name text check (signatory_name is null or length(trim(signatory_name)) between 2 and 120);
alter table public.companies add column if not exists signatory_title text check (signatory_title is null or length(trim(signatory_title)) between 2 and 80);
CREATE OR REPLACE FUNCTION app.guard_pay_rates() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare last_locked date;
begin
  if auth.uid() is null then return coalesce(new, old); end if;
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
  if last_locked is not null and (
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
    return new;
  end if;
  -- UPDATE: only the decision on a waiting rate
  if row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
     is distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross) then
    if old.status <> 'pending' then
      raise exception 'Add a new rate from a later date instead of changing this one' using errcode = '42501';
    end if;
    new.status := 'pending';
    new.set_by := app.me(); new.set_at := now();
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
end $$;

-- ---------------------------------------------------------------- D11 the photo is the proof of the Z report
CREATE OR REPLACE FUNCTION app.guard_closes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at'];
begin
  -- an empty float means the usual float
  if new.float_amount is null then
    select r.standard_float into new.float_amount from public.restaurants r where r.id = new.restaurant_id;
  end if;
  if new.terminals is not null and jsonb_typeof(new.terminals) = 'array' and jsonb_array_length(new.terminals) > 0 then
    for t in select * from jsonb_array_elements(new.terminals) loop
      if coalesce(trim(t ->> 'name'), '') = '' or (t ->> 'amount') is null or (t ->> 'amount')::numeric < 0 then
        raise exception 'Each card terminal needs a name and an amount of 0 or more' using errcode = '23514';
      end if;
      tot := tot + (t ->> 'amount')::numeric;
    end loop;
    new.card_terminal := tot;
  elsif new.terminals is not null and jsonb_typeof(new.terminals) <> 'array' then
    raise exception 'Card terminals must be a list' using errcode = '23514';
  end if;
  -- a cash difference above the tolerance needs a reason and a witness who is not the closer
  diff := (new.cash_counted - new.float_amount) - ((new.cash_expected - new.paid_outs) - new.tips_paid_cash);
  select coalesce(cash_tolerance, 300) into tol from public.group_settings limit 1;
  if abs(coalesce(diff, 0)) > coalesce(tol, 300)
     and (coalesce(trim(new.diff_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The cash is % RSD out. Above % RSD it needs a reason and a witness who is not the closer', round(diff), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  if app.week_locked(new.restaurant_id, new.business_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.business_date, 'DD.MM.YYYY')
      using errcode = '42501';
  end if;
  if new.witness_id is not null and not app.works_at(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if not app.works_at(new.void_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and coalesce(trim(new.float_reason), '') = ''
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount) then
    raise exception 'The float is not the usual % RSD. Give a reason', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if not app.works_at(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  if coalesce(trim(new.z_number), '') = '' and new.report_file is null
     and (tg_op = 'INSERT' or coalesce(trim(old.z_number), '') <> '' or old.report_file is not null) then
    raise exception 'Add a photo of the Z report' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- a reason or witness, once given, cannot be taken away
    if (coalesce(trim(old.diff_reason), '') <> '' and coalesce(trim(new.diff_reason), '') = '')
       or (old.witness_id is not null and new.witness_id is null) then
      raise exception 'A cash reason or witness cannot be removed once saved' using errcode = '23514';
    end if;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or app.person_rank(new.edit_approver_id) < app.role_rank('manager')
         or not (app.works_at(new.edit_approver_id, new.restaurant_id) or app.person_rank(new.edit_approver_id) >= app.role_rank('area_manager')) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------- D13 readable colours
create or replace function app.lum(hex text) returns numeric language sql immutable as $$
  select 0.2126 * c[1] + 0.7152 * c[2] + 0.0722 * c[3]
  from (select array_agg(case when v <= 0.03928 then v / 12.92 else power((v + 0.055) / 1.055, 2.4) end order by i) c
        from (select i, ('x' || substr(hex, 2 * i, 2))::bit(8)::int / 255.0 as v from generate_series(1, 3) i) x) y
$$;
create or replace function app.contrast(a text, b text) returns numeric language sql immutable as $$
  select (greatest(app.lum(a), app.lum(b)) + 0.05) / (least(app.lum(a), app.lum(b)) + 0.05)
$$;
create or replace function app.theme_ok(t jsonb) returns boolean language sql immutable as $_$
  select jsonb_typeof(t) = 'object'
     and not exists (select 1 from jsonb_object_keys(t) k where k not in ('logo', 'header', 'text', 'accent', 'tone'))
     and coalesce(t->>'logo', '/logos/x.png') ~ '^/logos/[a-z0-9-]+\.(png|svg)$'
     and coalesce(t->>'header', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'text', '#ffffff') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'accent', '#000000') ~ '^#[0-9a-fA-F]{6}$'
     and coalesce(t->>'tone', 'dark') in ('dark', 'light')
     -- readability guard (board 3, decision 13): header text and accent at least 3:1 (WCAG large text and controls)
     and app.contrast(coalesce(t->>'header', '#000000'), coalesce(t->>'text', '#ffffff')) >= 3
     and app.contrast(coalesce(t->>'accent', '#000000'), '#ffffff') >= 3
$_$;

-- ---------------------------------------------------------------- D8 how long the change log is kept
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-audit-trim';
    perform cron.schedule('belgrade-audit-trim', '15 3 1 * *', $j$delete from public.audit_log
      where at < now() - interval '5 years'
         or (at < now() - interval '12 months'
             and table_name in ('shifts', 'clock_entries', 'rota_weeks', 'rota_groups', 'rota_group_members', 'shift_presets', 'notifications'))$j$);
  end if;
end $$;

commit;
