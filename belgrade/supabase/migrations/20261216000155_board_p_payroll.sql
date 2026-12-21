-- Fresh board round 3, package P (21 Dec): payroll file.
-- P1 (decision 2) close_payroll_month refuses while anyone on the month has no šifra; group HR adds a šifra to a
--    closed month with add_closed_payroll_no (logged in payroll_fix_log).
-- P2 (decision 3) payroll_rate_periods(rid, month): one line per rate period; frozen at close (periods_json).
-- P3 Allowances carry a type (meal, transport, other) so the file has one column per kind.
-- Decision 7: doctor's note photo (bucket sick-notes, requests.doctor_note_file, set_doctor_note_file);
--    sick_notes_missing(rid, month) for the payroll page and file.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000155'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000155 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;


-- P1 -----------------------------------------------------------------------------------------------------------------
select pg_temp.patch('public.close_payroll_month(uuid,date)'::regprocedure,
  'open_weeks int;', 'open_weeks int; missing text;');
select pg_temp.patch('public.close_payroll_month(uuid,date)'::regprocedure,
  '  -- the corrections this month''s file carries are frozen with it',
  '  -- fresh board P1 (decision 2): every person in the file has a šifra before the month closes
  select string_agg(distinct x.full_name, '', '' order by x.full_name) into missing
    from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id
   where nullif(trim(p.payroll_no), '''') is null and not coalesce(p.agency, false);
  if missing is not null then
    raise exception ''Payroll numbers (šifra) are missing for: %. Group HR adds them on each person''''s page, then close the month'', missing
      using errcode = ''23514'';
  end if;
  -- the corrections this month''s file carries are frozen with it');

create table if not exists public.payroll_fix_log (
  id bigint generated always as identity primary key,
  restaurant_id uuid not null references public.restaurants(id),
  month date not null,
  person_id uuid references public.people(id),
  what text not null,
  old_value text,
  new_value text,
  reason text,
  done_by uuid references public.people(id),
  done_at timestamptz not null default now());
alter table public.payroll_fix_log enable row level security;
drop policy if exists payroll_fix_log_read on public.payroll_fix_log;
create policy payroll_fix_log_read on public.payroll_fix_log for select to authenticated
  using (app.is_owner() or app.is_group_hr() or app.can(restaurant_id, 'payroll', 1));
revoke insert, update, delete on public.payroll_fix_log from authenticated, anon;

create or replace function public.add_closed_payroll_no(rid uuid, p_month date, pid uuid, no text, why text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; old text; cur text;
begin
  if not app.docs_hr() then raise exception 'Only group HR sets payroll numbers' using errcode = '42501'; end if;
  if nullif(trim(no), '') is null then raise exception 'Type the payroll number (šifra)' using errcode = '22023'; end if;
  if not exists (select 1 from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0) then
    raise exception 'This month is not closed. Set the šifra on the person''s page' using errcode = '23514';
  end if;
  select e ->> 'payroll_no' into old from public.payroll_snapshots s cross join lateral jsonb_array_elements(s.people_json) e
   where s.restaurant_id = rid and s.month = m0 and (e ->> 'id')::uuid = pid;
  if not found then raise exception 'This person is not in that month''s payroll' using errcode = '22023'; end if;
  select payroll_no into cur from public.people where id = pid;
  if nullif(trim(cur), '') is null then perform public.set_payroll_no(pid, no);
  elsif trim(cur) <> trim(no) then
    raise exception 'This person already has šifra %. Use that one', cur using errcode = '23514';
  end if;
  update public.payroll_snapshots s set people_json = (
    select jsonb_agg(case when (e ->> 'id')::uuid = pid then e || jsonb_build_object('payroll_no', trim(no)) else e end)
      from jsonb_array_elements(s.people_json) e)
   where s.restaurant_id = rid and s.month = m0;
  insert into public.payroll_fix_log (restaurant_id, month, person_id, what, old_value, new_value, reason, done_by)
  values (rid, m0, pid, 'payroll_no', old, trim(no), nullif(trim(why), ''), app.me());
end $$;
revoke all on function public.add_closed_payroll_no(uuid, date, uuid, text, text) from public, anon;
grant execute on function public.add_closed_payroll_no(uuid, date, uuid, text, text) to authenticated;

-- P2 -----------------------------------------------------------------------------------------------------------------
create or replace function app.payroll_rate_periods_live(rid uuid, m0 date)
returns table (person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with d as (
    select h.person_id, h.work_date, sum(h.hours) hours, sum(h.night_hours) night,
           (select r.hourly_rate from app.rate_on(h.person_id, h.work_date) r) hr,
           (select r.monthly_gross from app.rate_on(h.person_id, h.work_date) r) mg
      from app.hour_rows(array[rid], m0, (m0 + interval '1 month - 1 day')::date) h
     where h.home = rid
     group by h.person_id, h.work_date),
  g as (select d.*, row_number() over (partition by person_id order by work_date)
                  - row_number() over (partition by person_id, hr, mg order by work_date) grp from d),
  p as (select person_id, min(work_date) f, max(work_date) t, hr, mg, sum(hours) hours, sum(night) night from g group by person_id, hr, mg, grp)
  select p.person_id, p.f, p.t, p.hr, p.mg, round(p.hours, 2), round(p.night, 2) from p
   where p.person_id in (select person_id from p group by person_id having count(*) > 1)
   order by p.person_id, p.f
$$;

alter table public.payroll_snapshots add column if not exists periods_json jsonb;

create or replace function public.payroll_rate_periods(rid uuid, p_month date)
returns table (person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_owner() or app.is_group_hr()) then
    raise exception 'No access to payroll here' using errcode = '42501';
  end if;
  select s.periods_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  if snap is not null then
    return query select (e ->> 'person_id')::uuid, (e ->> 'period_from')::date, (e ->> 'period_to')::date, (e ->> 'hourly_rate')::numeric,
                        (e ->> 'monthly_gross')::numeric, (e ->> 'hours')::numeric, (e ->> 'night_hours')::numeric
                   from jsonb_array_elements(snap) e;
  else
    return query select * from app.payroll_rate_periods_live(rid, m0);
  end if;
end $$;
revoke all on function public.payroll_rate_periods(uuid, date) from public, anon;
grant execute on function public.payroll_rate_periods(uuid, date) to authenticated;

select pg_temp.patch('app.payroll_freeze(uuid,date)'::regprocedure,
  'update public.payroll_snapshots s set extras_json = ex,',
  'update public.payroll_snapshots s set periods_json = (select coalesce(jsonb_agg(to_jsonb(pp)), ''[]''::jsonb) from app.payroll_rate_periods_live(rid, m0) pp),
    extras_json = ex,');
select pg_temp.patch('app.payroll_freeze(uuid,date)'::regprocedure,
  '''amount'', c.amount,', '''amount'', c.amount, ''allowance_type'', c.allowance_type,');

-- P3 -----------------------------------------------------------------------------------------------------------------
alter table public.pay_changes add column if not exists allowance_type text;
do $$ begin
  alter table public.pay_changes add constraint pay_changes_allowance_type check (allowance_type is null or (kind = 'allowance' and allowance_type in ('meal', 'transport', 'other')));
exception when duplicate_object then null; end $$;

-- Decision 7: doctor's note photo -----------------------------------------------------------------------------------
alter table public.requests add column if not exists doctor_note_file text;
do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('sick-notes', 'sick-notes', false, 3145728, array['image/jpeg', 'image/webp', 'application/pdf'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists sick_notes_read on storage.objects';
    execute 'drop policy if exists sick_notes_add on storage.objects';
    execute $p$create policy sick_notes_read on storage.objects for select to authenticated
      using (bucket_id = 'sick-notes' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.is_hr_role()
                  or app.can(app.try_uuid((storage.foldername(name))[1]), 'hr_records'::text, 2)))$p$;
    execute $p$create policy sick_notes_add on storage.objects for insert to authenticated
      with check (bucket_id = 'sick-notes' and app.try_uuid((storage.foldername(name))[1]) is not null
                  and (app.try_uuid((storage.foldername(name))[2]) = app.me() or app.is_hr_role()
                       or app.can(app.try_uuid((storage.foldername(name))[1]), 'hours'::text, 2)))$p$;
  end if;
end $$;

create or replace function public.set_doctor_note_file(req uuid, path text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.requests;
begin
  select * into r from public.requests where id = req;
  if r.id is null or r.kind <> 'sick' then raise exception 'This is not a sickness' using errcode = '22023'; end if;
  if not (r.person_id = app.me() or app.is_hr_role() or app.can(r.restaurant_id, 'hours', 2)) then
    raise exception 'Only the person, their manager or group HR adds the doctor''s note' using errcode = '42501';
  end if;
  if path not like r.restaurant_id::text || '/' || r.person_id::text || '/%' or not app.storage_has('sick-notes', path) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  update public.requests set doctor_note_file = path, doctor_note = true where id = req;
end $$;
revoke all on function public.set_doctor_note_file(uuid, text) from public, anon;
grant execute on function public.set_doctor_note_file(uuid, text) to authenticated;

create or replace function public.sick_notes_missing(rid uuid, p_month date)
returns table (person_id uuid, spells integer)
language sql stable security definer set search_path = public, pg_temp as $$
  select q.person_id, count(*)::int from public.requests q
   where (app.can(rid, 'payroll', 1) or app.is_owner() or app.is_group_hr())
     and q.restaurant_id = rid and q.kind = 'sick' and q.status = 'approved' and not coalesce(q.doctor_note, false)
     and q.start_date <= (date_trunc('month', p_month) + interval '1 month - 1 day')::date and q.end_date >= date_trunc('month', p_month)::date
   group by q.person_id
$$;
revoke all on function public.sick_notes_missing(uuid, date) from public, anon;
grant execute on function public.sick_notes_missing(uuid, date) to authenticated;

commit;
