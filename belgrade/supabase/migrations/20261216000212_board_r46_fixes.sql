-- Board round 46 (23 Dec).
-- 1 A loan keeps the days that were agreed: two one-day answers lend two days and not the weeks between them, and a loan used again keeps its
--   earlier days. Membership, hours and new shifts follow those days. A shift the borrowing restaurant plans itself no longer proves a loan.
-- 2 The home GM can always end or renew a loan of their person, however long it was.
-- 3 The "limits changed" message is Serbian in Serbian.
-- No existing row is changed by this migration.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000212'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000212 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 -------------------------------------------------------------------------------------------------------------
-- empty = every day from valid_from to valid_until, as before; filled once a loan is used again, made longer or ended early
alter table public.role_assignments add column if not exists days datemultirange;

create or replace function app.loan_days() returns trigger
language plpgsql set search_path = public, pg_temp as $$
declare was datemultirange; today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if tg_op = 'INSERT' then
    if current_user = 'authenticated' then new.days := null; end if;
    return new;
  end if;
  -- the app's own functions may give the days; a request sent straight from the app never does
  if new.days is distinct from old.days and current_user <> 'authenticated' then return new; end if;
  new.days := old.days;
  if new.valid_from is not distinct from old.valid_from and new.valid_until is not distinct from old.valid_until then return new; end if;
  if new.valid_from is null and new.valid_until is null then new.days := null; return new; end if;
  was := coalesce(old.days, datemultirange(daterange(old.valid_from, old.valid_until, '[]')));
  if new.valid_until < coalesce(old.valid_until, 'infinity'::date) and coalesce(old.valid_until, 'infinity'::date) >= today then
    new.days := was * datemultirange(daterange(null, new.valid_until, '[]'));           -- ended early
  else
    new.days := was * datemultirange(daterange(null, today, '[)')) + datemultirange(daterange(new.valid_from, new.valid_until, '[]'));
  end if;
  return new;
end $$;
create or replace trigger ab_loan_days before insert or update on public.role_assignments for each row execute function app.loan_days();

CREATE OR REPLACE FUNCTION app.role_live(ra role_assignments)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$
  select (ra.valid_from is null or ra.valid_from <= (now() at time zone 'Europe/Belgrade')::date)
     and (ra.valid_until is null or ra.valid_until >= (now() at time zone 'Europe/Belgrade')::date)
     and (ra.days is null or (now() at time zone 'Europe/Belgrade')::date <@ ra.days)
$function$;

CREATE OR REPLACE FUNCTION app.works_on(pid uuid, rid uuid, d date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select app.home_on(pid, d) = rid
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid
                   and (ra.valid_from is null or ra.valid_from <= d) and (ra.valid_until is null or ra.valid_until >= d) and ra.days is null)
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid and d <@ ra.days)
      -- the clock lets in only who works there that day, so it speaks for a day of a loan taken away since
      or exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.work_date = d)
$function$;

CREATE OR REPLACE FUNCTION app.may_write_first()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare may boolean; here boolean;
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'UPDATE' and new.person_id = old.person_id and new.restaurant_id = old.restaurant_id
     and (tg_table_name <> 'shifts' or to_jsonb(new) ->> 'work_date' = to_jsonb(old) ->> 'work_date') then return new; end if;
  if tg_table_name = 'requests' then
    if new.person_id = app.me() then return new; end if;
    may := new.restaurant_id = any (app.can_ids('rota_edit', 2));
  elsif tg_table_name = 'shifts' then may := app.rota_edit_ok(new.restaurant_id, new.department_id);
  elsif tg_table_name = 'hours' then may := new.restaurant_id = any (app.can_ids('hours', 2));
  elsif tg_table_name = 'pay_rates' then may := new.restaurant_id = any (app.can_ids('pay', 2)) or app.is_group_hr();
  else may := new.restaurant_id = any (app.can_ids('hours', 2)) or new.restaurant_id = any (app.can_ids('payroll', 1));
  end if;
  if may is not true then raise exception 'new row violates row-level security policy for table "%"', tg_table_name using errcode = '42501'; end if;
  if tg_table_name = 'shifts' then
    -- on a day they work here: at home, or lent for that day
    if app.works_on(new.person_id, new.restaurant_id, new.work_date)
       or exists (select 1 from public.people p where p.id = new.person_id and p.restaurant_id = new.restaurant_id) then return new; end if;
    raise exception 'This person does not work at this restaurant on that day. Their own GM can lend them for it.' using errcode = '42501';
  elsif tg_table_name = 'hours' then here := app.works_on(new.person_id, new.restaurant_id, new.work_date) or app.works_at(new.person_id, new.restaurant_id);
  else here := app.works_at(new.person_id, new.restaurant_id);
  end if;
  -- a pay item follows the home restaurant on its date
  if not coalesce(here, false) and tg_table_name = 'pay_changes' then
    here := app.home_on(new.person_id, new.effective_date) = new.restaurant_id;
  elsif not coalesce(here, false) and tg_table_name = 'pay_rates' then
    here := app.home_on(new.person_id, new.effective_from) = new.restaurant_id;
  end if;
  if here is not true then raise exception 'This person does not work at this restaurant.' using errcode = '42501'; end if;
  return new;
end $function$;
create or replace trigger aa_may_write_first before insert or update of person_id, restaurant_id, work_date on public.shifts for each row execute function app.may_write_first();

CREATE OR REPLACE FUNCTION public.answer_borrow(aid uuid, yes boolean, why text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare b record; o record; p record; here text; sid uuid;
begin
  select * into b from public.borrow_asks where id = aid for update;
  if b is null or b.answer is not null then raise exception 'This ask has already been answered' using errcode = '23505'; end if;
  if app.my_rank(b.from_restaurant) < app.role_rank('gm') or b.person_id = app.me() then
    raise exception 'Only the GM of their restaurant can answer' using errcode = '42501';
  end if;
  select * into o from public.open_shifts where id = b.open_shift_id for update;
  select * into p from public.people where id = b.person_id;
  select name into here from public.restaurants where id = b.to_restaurant;
  if not yes then
    update public.borrow_asks set answer = 'no', answer_note = nullif(trim(coalesce(why, '')), ''), answered_by = app.me(), answered_at = now() where id = aid;
    perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: no',
      format('%s cannot come to %s on %s%s', p.full_name, here, app.day_en(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')),
      'Ispomoć: ne',
      format('%s ne može da dođe u %s %s%s', p.full_name, here, app.day_sr(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')), '#/');
    return 'no';
  end if;
  if o.filled_at is not null then
    update public.borrow_asks set answer = 'gone', answered_by = app.me(), answered_at = now() where id = aid;
    return 'gone';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = b.person_id and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
    raise exception '% already has a shift at that time', p.full_name using errcode = '23505';
  end if;
  -- lent for that day only, the same way a GM lends a person on their page (app.can_lend)
  if not app.works_on(b.person_id, b.to_restaurant, o.work_date) then
    -- one loan row per person and restaurant, with the days agreed: this day is added, the days between are not
    update public.role_assignments ra
       set days = coalesce(ra.days, datemultirange(daterange(ra.valid_from, ra.valid_until, '[]'))) + datemultirange(daterange(o.work_date, o.work_date, '[]')),
           valid_from = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_from is null then null else least(ra.valid_from, o.work_date) end,
           valid_until = case when ra.valid_until < app.business_day() then o.work_date when ra.valid_until is null then null else greatest(ra.valid_until, o.work_date) end
     where ra.person_id = b.person_id and ra.role = 'staff' and ra.restaurant_id = b.to_restaurant and ra.edits_rota_department is null;
    if not found then
      insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
      values (b.person_id, 'staff', b.to_restaurant, o.work_date, o.work_date);
    end if;
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, b.person_id, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = b.person_id, filled_at = now() where id = o.id;
  update public.borrow_asks set answer = 'yes', answered_by = app.me(), answered_at = now() where id = aid;
  update public.borrow_asks set answer = 'gone', answered_at = now() where open_shift_id = o.id and answer is null;
  perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: yes',
    format('%s comes to %s on %s, %s-%s. The shift is on your rota.', p.full_name, here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Ispomoć: da',
    format('%s dolazi u %s %s, %s-%s. Smena je u tvom rasporedu.', p.full_name, here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/rota');
  perform app.notify(b.person_id, 'shift', 'borrow:' || aid::text, 'Extra shift at ' || here,
    format('You work at %s on %s, %s-%s.', here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Dodatna smena: ' || here,
    format('Radiš u restoranu %s %s, %s-%s.', here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/');
  return 'yes';
end $function$;

CREATE OR REPLACE FUNCTION public.rota_guests(rid uuid, week date)
 RETURNS TABLE(id uuid, full_name text, department_id uuid, end_date date, job_title text, home text, valid_until date)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, p.full_name,
         (select s.department_id from public.shifts s where s.person_id = p.id and s.restaurant_id = rid
            and s.work_date between week and week + 6 and s.department_id is not null order by s.work_date limit 1),
         least(p.end_date, x.until), p.job_title, h.name, x.until
  from public.people p
  join public.restaurants h on h.id = p.restaurant_id
  cross join lateral (
    (select ra.valid_until as until from public.role_assignments ra
      where ra.person_id = p.id and ra.restaurant_id = rid and ra.role = 'staff'
        and coalesce(ra.valid_from, week) <= week + 6 and (ra.valid_until is null or ra.valid_until >= week)
        and (ra.days is null or ra.days && daterange(week, week + 6, '[]')) limit 1)
    union all
    -- lent that week, the loan was used again for a later day since: the week still shows them
    (select max(s.work_date) from public.shifts s where s.person_id = p.id and s.restaurant_id = rid and s.work_date between week and week + 6
      having max(s.work_date) is not null)
    limit 1) x
  where p.restaurant_id <> rid and not p.off_rota
    and (p.end_date is null or p.end_date >= week)
    and app.can(rid, 'rota_view', 2)
$function$;

-- 2 -------------------------------------------------------------------------------------------------------------
-- the 92 days are a limit on what a GM gives, not on what they may end; only the new dates are checked for length
alter policy gm_lend_upd on public.role_assignments using (app.can_lend(person_id, role, restaurant_id, valid_until, valid_until));
alter policy gm_lend_del on public.role_assignments using (app.can_lend(person_id, role, restaurant_id, valid_until, valid_until));

-- 3 -------------------------------------------------------------------------------------------------------------
create or replace function app.limit_text_sr(f jsonb) returns text
language sql immutable set search_path = public, pg_temp as $$
  select case app.limit_text(f) when 'removed' then 'uklonjeno' when 'alert on No' then 'javlja se na „Ne“' when 'no alert' then 'bez javljanja' else app.limit_text(f) end
$$;
revoke all on function app.limit_text_sr(jsonb) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION app.checklist_diff(rid uuid, p_which text, new_ jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c record; who text; rn text; lines text := ''; lines_sr text := '';
begin
  select full_name into who from public.people where id = app.me();
  select name into rn from public.restaurants where id = rid;
  for c in
    select o as was, n.f as now_ from public.form_templates t cross join lateral jsonb_array_elements(t.fields) o
      left join lateral (select f from jsonb_array_elements(new_) f where f ->> 'id' = o ->> 'id') n on true
     where t.kind = 'checklist' and t.restaurant_id = rid and t.key = app.check_key(p_which, rid)
       and (o ->> 'type' = 'number' or coalesce((o ->> 'alert')::boolean, false))
       and app.limit_text(o) is distinct from app.limit_text(n.f)
  loop
    insert into public.checklist_changes (restaurant_id, which, label, label_sr, old_text, new_text, changed_by, changed_by_name)
    values (rid, p_which, c.was ->> 'label', c.was ->> 'label_sr', app.limit_text(c.was), app.limit_text(c.now_), app.me(), who);
    lines := lines || format('%s: %s → %s. ', c.was ->> 'label', app.limit_text(c.was), app.limit_text(c.now_));
    lines_sr := lines_sr || format('%s: %s → %s. ', coalesce(nullif(c.was ->> 'label_sr', ''), c.was ->> 'label'), app.limit_text_sr(c.was), app.limit_text_sr(c.now_));
  end loop;
  if lines = '' then return; end if;
  perform app.notify(x.person_id, 'limits_changed', rid::text || ':' || extract(epoch from clock_timestamp())::bigint,
      'Food-safety limits changed', left(rn || ': ' || lines, 300), 'Promenjene granice na listi', left(rn || ': ' || lines_sr, 300), '#/checkhistory?r=' || rid)
    from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra) and (ra.restaurant_id is null or ra.restaurant_id = rid) and ra.role::text in ('owner', 'group_hr')) x;
end $function$;

commit;
