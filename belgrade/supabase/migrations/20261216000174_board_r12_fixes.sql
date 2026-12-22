-- Fresh board round 12 fixes.
-- M  Nothing is paid after an ended fixed-term contract (salary, holiday, leave, sickness); hours worked after it are paid as hours and named in the payroll warnings.
-- M  Paid religious holidays (slava, Catholic and Protestant Christmas and Easter, Bajram, Yom Kippur), outside the 5 personal days, one request per holiday, list kept by HR.
-- M  Takings entered for a day more than 7 days old by group HR are told to the owners.
-- M  A locked week reopened by group HR is told to the owners.
-- M  A later bad reading on an item with an open report is added to that report and alerts again, at most once an hour.
-- M  The department lead's rota knows about leave and days off, and refuses a shift on approved ones.
-- L  Group HR opens the photos of a day it closed late; owners and HR are told when someone else changes a contract end.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000174'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000174 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.religious_holidays') is not null then
    raise exception 'Migration 20261216000174 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. after an ended fixed-term contract ------------------------------------------------------------------------------------
-- holiday, leave and sickness pay: hourly and salaried alike
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure,
  $a$where pr.monthly_gross is null or not app.salary_ended(x.person_id, x.day)$a$,
  $b$where not app.salary_ended(x.person_id, x.day)$b$);
-- the file does not list leave or sick days after the end (maternity leave extends the contract by law, so it stays)
select pg_temp.patch('app.payroll_month_live(uuid,date)'::regprocedure,
  $a$and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0$a$,
  $b$and q.status = 'approved' and q.start_date <= m1 and q.end_date >= m0
      and (q.kind = 'maternity' or not app.salary_ended(q.person_id, dd::date))$b$);
-- hours worked after the end by a salaried person are paid as hours (no salary covers them)
select pg_temp.patch('app.payroll_month_live(uuid,date)'::regprocedure,
  $a$pr.monthly_gross as mg_d,$a$,
  $b$case when app.salary_ended(w.person_id, w.work_date) then null else pr.monthly_gross end as mg_d,$b$);
-- the same in labour cost and in the rota forecast
select pg_temp.patch('app.hour_rows(uuid[],date,date)'::regprocedure,
  $a$pr.hourly_rate, pr.monthly_gross, p.agency as ag,$a$,
  $b$pr.hourly_rate, case when p.end_date is null and p.contract_end < hd.work_date and app.salary_ended(p.id, hd.work_date) then null else pr.monthly_gross end as monthly_gross, p.agency as ag,$b$);
select pg_temp.patch('app.hour_rows(uuid[],date,date)'::regprocedure,
  $a$(r.hourly_rate is null and r.monthly_gross is null)$a$, $b$(r.rate_h is null)$b$);
select pg_temp.patch('public.rota_plan(uuid,date)'::regprocedure,
  $a$pr.hourly_rate, pr.monthly_gross,$a$,
  $b$pr.hourly_rate, case when p.end_date is null and p.contract_end < s.work_date and app.salary_ended(p.id, s.work_date) then null else pr.monthly_gross end as monthly_gross,$b$);
select pg_temp.patch('app.sick_spells_live(uuid,date)'::regprocedure,
  $a$and app.home_on(q.person_id, g::date) = rid)$a$,
  $b$and app.home_on(q.person_id, g::date) = rid and not app.salary_ended(q.person_id, g::date))$b$);
select pg_temp.patch('app.payroll_warnings(uuid,date)'::regprocedure,
  $a$jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end) order by p.full_name$a$,
  $b$jsonb_build_object('person_id', p.id, 'name', p.full_name, 'ended', p.contract_end,
      'hours_after', (select coalesce(sum(h.hours), 0) from public.hours_detail h where h.person_id = p.id and h.work_date between m0 and m1 and h.work_date > p.contract_end)) order by p.full_name$b$);

create or replace function app.contract_end_changed() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; a text; b text; who text; x uuid;
begin
  if auth.uid() is null or app.is_owner() or app.is_group_hr() then return null; end if;
  select name into rn from public.restaurants where id = new.restaurant_id;
  select full_name into who from public.people where id = app.me();
  a := coalesce(to_char(old.contract_end, 'DD.MM.YYYY'), '-'); b := coalesce(to_char(new.contract_end, 'DD.MM.YYYY'), '-');
  for x in select distinct ra.person_id from public.role_assignments ra
            where ra.restaurant_id is null and ra.role::text in ('owner', 'ceo', 'group_hr') and app.role_live(ra) loop
    perform app.notify(x, 'contract_changed', new.id::text || ':' || b, 'Contract end changed',
      format('%s: %s changed the contract end of %s from %s to %s.', rn, who, new.full_name, a, b),
      'Izmenjen istek ugovora', format('%s: %s je izmenio/la istek ugovora za %s sa %s na %s.', rn, who, new.full_name, a, b),
      '#/person?id=' || new.id);
  end loop;
  return null;
end $$;
revoke all on function app.contract_end_changed() from public, anon, authenticated;
create trigger zz_contract_end_changed after update of contract_end on public.people for each row
  when (old.contract_end is distinct from new.contract_end) execute function app.contract_end_changed();

-- 2. religious holidays ----------------------------------------------------------------------------------------------------
create table public.religious_holidays (
  id uuid primary key default gen_random_uuid(),
  year int not null check (year between 2025 and 2100),
  name_en text not null check (length(btrim(name_en)) between 2 and 80 and position(':' in name_en) = 0),
  name_sr text not null check (length(btrim(name_sr)) between 2 and 80 and position(':' in name_sr) = 0),
  first_day date, last_day date,  -- both empty: the person's own day (krsna slava), one day
  unique (year, name_en),
  check ((first_day is null) = (last_day is null)),
  check (first_day is null or (last_day >= first_day and last_day - first_day <= 6 and extract(year from first_day) = year))
);
alter table public.religious_holidays enable row level security;
create policy rh_read on public.religious_holidays for select to authenticated using (true);
create policy rh_add on public.religious_holidays for insert to authenticated with check (app.is_group_hr() or app.is_owner());
create policy rh_del on public.religious_holidays for delete to authenticated using (app.is_group_hr() or app.is_owner());
revoke all on public.religious_holidays from anon;
grant select, insert, delete on public.religious_holidays to authenticated;
-- Muslim and Jewish dates follow the moon: HR checks them each year
insert into public.religious_holidays (year, name_en, name_sr, first_day, last_day) values
  (2026, 'Krsna slava', 'Krsna slava', null, null),
  (2026, 'Catholic and Protestant Easter', 'Katolički i protestantski Uskrs', '2026-04-03', '2026-04-06'),
  (2026, 'Ramadan Bajram, first day', 'Ramazanski bajram, prvi dan', '2026-03-20', '2026-03-20'),
  (2026, 'Kurban Bajram, first day', 'Kurban-bajram, prvi dan', '2026-05-27', '2026-05-27'),
  (2026, 'Yom Kippur', 'Jom Kipur', '2026-09-21', '2026-09-21'),
  (2026, 'Catholic and Protestant Christmas', 'Katolički i protestantski Božić', '2026-12-25', '2026-12-25'),
  (2027, 'Krsna slava', 'Krsna slava', null, null),
  (2027, 'Catholic and Protestant Easter', 'Katolički i protestantski Uskrs', '2027-03-26', '2027-03-29'),
  (2027, 'Ramadan Bajram, first day', 'Ramazanski bajram, prvi dan', '2027-03-10', '2027-03-10'),
  (2027, 'Kurban Bajram, first day', 'Kurban-bajram, prvi dan', '2027-05-17', '2027-05-17'),
  (2027, 'Yom Kippur', 'Jom Kipur', '2027-10-11', '2027-10-11'),
  (2027, 'Catholic and Protestant Christmas', 'Katolički i protestantski Božić', '2027-12-25', '2027-12-25');

create or replace function app.guard_religious(r public.requests) returns text
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare h public.religious_holidays; nm text := btrim(regexp_replace(r.reason, '^[^:]*:?', ''));
begin
  select * into h from public.religious_holidays x
   where x.year = extract(year from r.start_date) and lower(nm) in (lower(x.name_en), lower(x.name_sr)) limit 1;
  if h.id is null then raise exception 'Choose the religious holiday from the list for that year' using errcode = '23514'; end if;
  if h.first_day is null then
    if r.end_date <> r.start_date then raise exception 'A slava is one day' using errcode = '23514'; end if;
  elsif r.start_date < h.first_day or r.end_date > h.last_day then
    raise exception 'That holiday is from % to %', to_char(h.first_day, 'DD.MM.YYYY'), to_char(h.last_day, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  if r.status in ('pending', 'approved') and exists (select 1 from public.requests q where q.person_id = r.person_id and q.id <> r.id
       and q.kind = 'paid_leave' and q.status in ('pending', 'approved') and q.reason = 'Religious holiday: ' || h.name_en
       and extract(year from q.start_date) = h.year) then
    raise exception 'This holiday is already asked for this year: one request per holiday' using errcode = '23505';
  end if;
  return 'Religious holiday: ' || h.name_en;
end $$;
revoke all on function app.guard_religious(public.requests) from public, anon, authenticated;
select pg_temp.patch('app.guard_requests()'::regprocedure,
  $a$  if new.kind = 'paid_leave' and app.law('paid5') then$a$,
  $b$  if new.kind = 'paid_leave' and new.reason ~* '^\s*(religious holiday|verski praznik)' then
    new.reason := app.guard_religious(new);
  elsif new.kind = 'paid_leave' and app.law('paid5') then$b$);
select pg_temp.patch('app.guard_requests()'::regprocedure,
  $a$dobrovoljno davanje)';$a$, $b$dobrovoljno davanje|religious holiday)';$b$);

-- 3. a day closed late: the owners are told ---------------------------------------------------------------------------------
create or replace function app.closed_day_told()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; who text; d text;
begin
  if new.closed_all_day and (tg_op = 'INSERT' or not old.closed_all_day) then perform app.notify_closed_day(new, 'set'); end if;
  if tg_op = 'INSERT' and not new.closed_all_day and auth.uid() is not null and new.business_date < app.business_day() - 7 and not app.is_owner() then
    select name into rn from public.restaurants where id = new.restaurant_id;
    who := coalesce((select full_name from public.people where id = app.me()), '?'); d := to_char(new.business_date, 'DD.MM.YYYY');
    perform app.tell_owners('late_close', new.id::text, 'A day was closed late',
      format('%s, %s: entered by %s. Sales %s RSD, cash counted %s RSD, cash difference %s RSD. Reason: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), coalesce(new.late_reason, '-')),
      'Dan je zatvoren naknadno',
      format('%s, %s: uneo/la %s. Promet %s RSD, prebrojano %s RSD, razlika u kešu %s RSD. Razlog: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), coalesce(new.late_reason, '-')),
      '#/end?r=' || new.restaurant_id || '&d=' || new.business_date);
  end if;
  return null;
end $$;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists z_reports_late_read on storage.objects';
    execute $p$create policy z_reports_late_read on storage.objects for select to authenticated
      using (bucket_id = 'z-reports' and app.try_uuid((storage.foldername(name))[1]) is not null and app.is_group_hr()
             and exists (select 1 from public.daily_closes d where d.restaurant_id = app.try_uuid((storage.foldername(name))[1])
                          and d.late_reason is not null and d.closed_by = app.me() and storage.filename(name) like d.business_date::text || '%'))$p$;
  end if;
end $$;

-- 4. a locked week reopened by group HR --------------------------------------------------------------------------------------
create or replace function app.week_reopen_told() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; who text; w text := to_char(new.week_start, 'DD.MM.YYYY');
begin
  if auth.uid() is null or app.is_owner() or not app.is_group_hr() then return null; end if;
  select name into rn from public.restaurants where id = new.restaurant_id;
  who := coalesce((select full_name from public.people where id = app.me()), '?');
  perform app.tell_owners('week_reopened', new.id::text || ':' || extract(epoch from clock_timestamp())::bigint, 'A locked week was reopened',
    format('%s: %s reopened the week of %s. Reason: %s', rn, who, w, new.reopen_reason),
    'Zaključana nedelja je ponovo otvorena', format('%s: %s je ponovo otvorio/la nedelju od %s. Razlog: %s', rn, who, w, new.reopen_reason),
    '#/rota?r=' || new.restaurant_id || '&w=' || new.week_start);
  return null;
end $$;
revoke all on function app.week_reopen_told() from public, anon, authenticated;
create trigger zz_week_reopen_told after update on public.rota_weeks for each row
  when (old.status = 'locked' and new.status <> 'locked') execute function app.week_reopen_told();

-- 5. a bad reading while a report for the item is open ------------------------------------------------------------------------
alter table public.ops_issues add column alerted_at timestamptz;
select pg_temp.patch('app.checklist_tell(uuid,uuid,jsonb,text)'::regprocedure,
  $a$  select name into rn from public.restaurants where id = rid;$a$,
  $b$  select name into rn from public.restaurants where id = rid;
  update public.ops_issues set alerted_at = now() where id = iid;$b$);

create or replace function app.checklist_alert(entry uuid, f jsonb, val text, note text, fresh boolean default false)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; key uuid := md5(entry::text || (f ->> 'id'))::uuid; iid uuid; u text := coalesce(f ->> 'unit', '');
  num boolean := f ->> 'type' = 'number'; t_en text; t_sr text; st text; n int := 0; w record; o public.ops_issues; again boolean := false;
begin
  select * into e from public.form_entries where id = entry;
  if exists (select 1 from public.form_templates t where t.id = e.template_id and t.key like 'k%') then f := f || '{"kitchen": true}'; end if;
  t_en := left(case when num then format('Out of range: %s %s %s', f ->> 'label', val, u) else format('Answered No: %s', f ->> 'label') end, 120);
  t_sr := left(case when num then format('Van granica: %s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                    else format('Odgovor Ne: %s', coalesce(f ->> 'label_sr', f ->> 'label')) end, 120);
  loop
    select status into st from public.ops_issues where client_key = key;
    exit when st is null or st = 'open' or n > 50 or not exists (select 1 from public.ops_issues where client_key = md5(key::text || 'next')::uuid);
    key := md5(key::text || 'next')::uuid; n := n + 1;
  end loop;
  -- the same item waiting for its second check (this list or an earlier day's) is not fixed after all
  if fresh then
    for w in select id from public.ops_issues
              where restaurant_id = e.restaurant_id and status = 'open' and done_by is not null and check_item ->> 'id' = f ->> 'id' for update
    loop
      update public.ops_issues set done_by = null, done_at = null, done_note = null, closed_reading = null,
             detail = left(concat_ws(E'\n', detail, 'Bad again after: ' || done_note), 2000) where id = w.id;
      delete from public.notifications where ref = w.id::text and kind = 'issue_check' and read_at is null;
      again := true;
    end loop;
  end if;
  -- one open report per item: a later bad reading is added to it, whichever day or list it came from
  select * into o from public.ops_issues where restaurant_id = e.restaurant_id and status = 'open' and check_item ->> 'id' = f ->> 'id'
   order by (client_key is not distinct from key) desc, created_at desc limit 1 for update;
  if o.id is not null then
    if not fresh then
      -- a note typed after the reading
      if nullif(note, '') is null or position(note in coalesce(o.detail, '')) > 0 then return; end if;
      update public.ops_issues set detail = case when client_key = key and coalesce(detail, '') !~ '(^|\n)\+ ' and detail not like '%Bad again after:%'
                                                 then note else left(concat_ws(E'\n', detail, note), 2000) end where id = o.id;
      return;
    end if;
    update public.ops_issues set title = t_en, title_sr = t_sr, check_item = f,
           detail = right(concat_ws(E'\n', detail, concat_ws(' · ', '+ ' || to_char(now() at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')
                      || case when num then ': ' || concat_ws(' ', val, nullif(u, '')) else '' end, nullif(note, ''))), 2000)
     where id = o.id;
    if again or o.alerted_at is null or o.alerted_at < now() - interval '1 hour' then
      -- the earlier message is replaced, so it is sent again
      delete from public.notifications where ref = o.id::text and kind = 'checklist_out' and read_at is null;
      perform app.checklist_tell(o.id, e.restaurant_id, f, val);
    end if;
    return;
  end if;
  if st = 'done' then
    -- closed: a new bad value entered after it is a new problem
    if not fresh then return; end if;
    key := md5(key::text || 'next')::uuid;
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key, check_item)
  values (e.restaurant_id, 'incident', t_en, t_sr, nullif(note, ''), app.me(), 'food_safety', true, key, f)
  on conflict do nothing returning id into iid;
  if iid is null then return; end if;
  perform app.checklist_tell(iid, e.restaurant_id, f, val);
end $$;
-- put right: also said on the open report of the item from another day or list, when the good value is new
select pg_temp.patch('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure,
  $a$where client_key in (md5(e.id::text || k)::uuid, md5(md5(e.id::text || k)::uuid::text || 'next')::uuid) and status = 'open';$a$,
  $b$where (client_key in (md5(e.id::text || k)::uuid, md5(md5(e.id::text || k)::uuid::text || 'next')::uuid)
              or ((clean ->> k) is distinct from (e.answers ->> k) and restaurant_id = e.restaurant_id and check_item ->> 'id' = k and done_by is null))
         and status = 'open';$b$);

-- 6. the department lead's rota and leave -------------------------------------------------------------------------------------
select pg_temp.patch('public.lead_week(date)'::regprocedure,
  $a$    'warnings', app.lead_warnings(l.rid, l.dep, w0),$a$,
  $b$    'warnings', app.lead_warnings(l.rid, l.dep, w0),
    -- dates and a plain kind only: sickness and maternity show as "away"
    'away', (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'from', q.start_date, 'to', q.end_date, 'pending', q.status = 'pending',
                      'what', case when q.kind = 'day_off' then 'day off' when q.kind in ('annual_leave', 'paid_leave', 'unpaid_leave') then 'leave' else 'away' end)
                      order by q.start_date), '[]'::jsonb)
               from public.requests q join public.people p on p.id = q.person_id
              where p.restaurant_id = l.rid and p.department_id = l.dep and q.kind <> 'swap' and q.status in ('pending', 'approved')
                and q.start_date <= w0 + 6 and q.end_date >= w0),$b$);
select pg_temp.patch('public.lead_save_shift(uuid,date,time without time zone,time without time zone,integer)'::regprocedure,
  $a$  s_at := p_day + p_start;$a$,
  $b$  if exists (select 1 from public.requests q where q.person_id = p_pid and q.status = 'approved' and q.kind <> 'swap'
               and p_day between q.start_date and q.end_date) then
    raise exception 'They have approved leave or a day off then: ask the manager' using errcode = '23514';
  end if;
  s_at := p_day + p_start;$b$);
commit;
