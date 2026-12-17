-- HR phase 1: the leave decision (Rešenje) in Tamara's wording, issued once and kept as issued.
-- When annual leave is approved, the facts of the letter are frozen in leave_letters (with a fingerprint).
-- A correction or cancellation voids that copy and, if still approved, issues a new version.
-- The person confirms receipt in the app with a tap and their PIN (managers: their 2-step session).
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000106'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000106 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1. Company details used on the letter: court city (as written after "u", e.g. "Beogradu").
alter table public.companies add column if not exists court_city text not null default 'Beogradu'
  check (length(trim(court_city)) between 2 and 60);

-- Miya's employer (Tamara's template): Urban Host doo. The placeholder row named after the restaurant becomes it.
update public.companies c
   set name = 'Urban Host doo', address = 'Višegradska 6', pib = '114014771', mb = '21957801',
       signatory_name = coalesce(c.signatory_name, 'Stevan Kuzmanović'), signatory_title = coalesce(c.signatory_title, 'Direktor')
 where c.pib is null and c.name = 'Miya, Galerija'
   and not exists (select 1 from public.companies x where x.pib = '114014771');

-- 2. Full yearly entitlement (before anything is used), as the letter states it ("pravo na N radnih dana").
create or replace function app.leave_entitlement(pid uuid, yr integer) returns numeric
language sql stable set search_path to 'public', 'pg_temp' as $$
  with p as (
    select p.*, coalesce(p.annual_leave_days, (app.rules(p.restaurant_id) ->> 'annual_leave_min_days')::numeric, 20) as full_days,
           greatest(coalesce(p.start_date, make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(p.end_date, make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t
    from public.people p where p.id = pid)
  select case
           when p.contract_type in ('temporary', 'student', 'supplementary') then 0
           when p.t < p.f then 0
           when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
           else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12)
         end
  from p
$$;
revoke all on function app.leave_entitlement(uuid, integer) from public;
grant execute on function app.leave_entitlement(uuid, integer) to authenticated;

-- 3. The issued letters.
create table if not exists public.leave_letters (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.requests(id) on delete cascade,
  version int not null default 1,
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id),
  company_id uuid references public.companies(id),
  number text not null,
  issued_at timestamptz not null default now(),
  data jsonb not null,
  fingerprint text not null,
  received_at timestamptz,
  received_how text check (received_how in ('app', 'paper')),
  voided_at timestamptz,
  void_reason text,
  unique (request_id, version)
);
create index if not exists leave_letters_person on public.leave_letters (person_id, issued_at desc);
create index if not exists leave_letters_company on public.leave_letters (company_id, issued_at desc);
create unique index if not exists leave_letters_one_live on public.leave_letters (request_id) where voided_at is null;
alter table public.leave_letters enable row level security;
drop policy if exists leave_letters_sel on public.leave_letters;
create policy leave_letters_sel on public.leave_letters for select to authenticated
  using (person_id = (select app.me()) or app.can(restaurant_id, 'hr_records', 1) or app.can(restaurant_id, 'rota_edit', 2));
revoke all on public.leave_letters from anon, authenticated;
grant select on public.leave_letters to authenticated;

-- 4. Build the frozen facts of a letter for an approved annual leave request.
create or replace function app.leave_letter_data(req uuid) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare
  q record; p record; co record; ap text; rname text; yr int; d int; per jsonb := '{}'; total int := 0;
  ent numeric; big_before boolean; part text; back date; carry numeric; used_before numeric; h1 int; from_prev int := 0;
begin
  select * into q from public.requests where id = req;
  if q is null or q.kind <> 'annual_leave' or q.status <> 'approved' then return null; end if;
  select * into p from public.people where id = q.person_id;
  select c.* into co from public.companies c
   where c.id = coalesce(p.employer_id, (select r.company_id from public.restaurants r where r.id = q.restaurant_id));
  select full_name into ap from public.people where id = q.decided_by;
  select name into rname from public.restaurants where id = q.restaurant_id;
  yr := extract(year from q.start_date)::int;
  for d in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    total := total + app.annual_leave_days(q.person_id, q.start_date, q.end_date, d);
    if app.annual_leave_days(q.person_id, q.start_date, q.end_date, d) > 0 then
      per := per || jsonb_build_object(d::text, app.annual_leave_days(q.person_id, q.start_date, q.end_date, d));
    end if;
  end loop;
  -- Days carried over from last year are used first, up to 30 June (Art. 73): label them with last year.
  carry := coalesce(app.carry_in(q.person_id, yr), 0);
  if carry > 0 and q.start_date <= make_date(yr, 6, 30) then
    select coalesce(sum(app.annual_leave_days(x.person_id, x.start_date, least(x.end_date, make_date(yr, 6, 30)), yr)), 0) into used_before
      from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
       and x.id <> q.id and x.start_date < q.start_date and x.start_date >= make_date(yr, 1, 1);
    h1 := app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, make_date(yr, 6, 30)), yr);
    from_prev := least(greatest(carry - used_before, 0), h1)::int;
  end if;
  ent := app.leave_entitlement(q.person_id, yr);
  -- "Prvi deo" = the first block of at least 10 working days in the year (Art. 73); later leave is "drugi deo".
  select exists (select 1 from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
                   and x.id <> q.id and x.start_date < q.start_date and extract(year from x.start_date) = yr
                   and app.annual_leave_days(x.person_id, x.start_date, x.end_date, yr) >= 10) into big_before;
  part := case when total >= ent and not big_before then 'whole'
               when big_before then 'second'
               when total >= 10 then 'first'
               else null end;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object(
    'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
    'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                 'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
    'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
    'start', q.start_date, 'end', q.end_date, 'back', back, 'days', total, 'per_year', per,
    'from_last_year', from_prev, 'year', yr, 'entitlement', ent, 'part', part, 'wording', 1);
end $$;
revoke all on function app.leave_letter_data(uuid) from public;

-- 5. Issue, void and re-issue as the request changes.
create or replace function app.leave_letter_sync() returns trigger
language plpgsql security definer set search_path to 'public', 'extensions', 'pg_temp' as $$
declare cur record; live boolean; dat jsonb; v int; cid uuid;
begin
  if new.kind <> 'annual_leave' then return null; end if;
  select * into cur from public.leave_letters where request_id = new.id and voided_at is null;
  live := found;
  if live and (new.status <> 'approved' or new.start_date::text <> cur.data ->> 'start'
                             or new.end_date::text <> cur.data ->> 'end') then
    update public.leave_letters set voided_at = now(),
           void_reason = case when new.status <> 'approved' then 'Leave ' || new.status else 'Dates corrected' end
     where id = cur.id;
    live := false;
  end if;
  if new.status = 'approved' and not live then
    dat := app.leave_letter_data(new.id);
    if dat is null then return null; end if;
    select coalesce(max(version), 0) + 1 into v from public.leave_letters where request_id = new.id;
    select coalesce(p.employer_id, r.company_id) into cid from public.people p join public.restaurants r on r.id = new.restaurant_id where p.id = new.person_id;
    insert into public.leave_letters (request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
    values (new.id, v, new.person_id, new.restaurant_id, cid,
            upper(left(new.id::text, 8)) || case when v > 1 then '/' || v else '' end,
            dat, encode(digest(dat::text, 'sha256'), 'hex'));
  end if;
  return null;
end $$;
drop trigger if exists zz_leave_letter on public.requests;
create trigger zz_leave_letter after insert or update of status, start_date, end_date on public.requests
  for each row execute function app.leave_letter_sync();

-- 6. Check the signed-in person's own PIN (same lock-out as sign-in). Managers have no PIN: their 2-step session counts.
create or replace function app.check_my_pin(upin text) returns boolean
language plpgsql security definer set search_path to 'public', 'extensions', 'pg_temp' as $$
declare sp record; tries int;
begin
  if app.me() is null then return false; end if;
  select * into sp from public.staff_pins where person_id = app.me() for update;
  if sp is null then return app.strong_session(); end if;
  if sp.locked_until > now() then raise exception 'Too many wrong PINs. Try again in 15 minutes.' using errcode = '42501'; end if;
  if upin is null or crypt(upin, sp.pin_hash) <> sp.pin_hash then
    tries := case when sp.locked_until is not null then 0 else sp.failed end;
    update public.staff_pins set failed = tries + 1,
           locked_until = case when tries + 1 >= 5 then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = sp.person_id;
    return false;
  end if;
  update public.staff_pins set failed = 0 where person_id = sp.person_id;
  return true;
end $$;
revoke all on function app.check_my_pin(text) from public;

-- 7. "Primio/la": the person confirms they received their letter.
create or replace function public.confirm_leave_letter(letter uuid, pin text default null) returns timestamptz
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare l record;
begin
  select * into l from public.leave_letters where id = letter for update;
  if l is null or l.person_id is distinct from app.me() then raise exception 'This letter is not yours.' using errcode = '42501'; end if;
  if l.voided_at is not null then raise exception 'This letter was replaced. Open the newest one.' using errcode = '22023'; end if;
  if l.received_at is not null then return l.received_at; end if;
  if not app.check_my_pin(pin) then raise exception 'Wrong PIN.' using errcode = '28P01'; end if;
  update public.leave_letters set received_at = now(), received_how = 'app' where id = letter;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'leave_letters', letter::text, 'RECEIVED', jsonb_build_object('person_id', l.person_id, 'restaurant_id', l.restaurant_id, 'fingerprint', l.fingerprint));
  return now();
end $$;
revoke all on function public.confirm_leave_letter(uuid, text) from public, anon;
grant execute on function public.confirm_leave_letter(uuid, text) to authenticated;

-- HR records a paper receipt (for staff without the app, or on request).
create or replace function public.leave_letter_paper(letter uuid) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare l record;
begin
  select * into l from public.leave_letters where id = letter for update;
  if l is null or not app.can(l.restaurant_id, 'hr_records', 2) then raise exception 'Only HR can record a paper receipt.' using errcode = '42501'; end if;
  if l.received_at is not null or l.voided_at is not null then return; end if;
  update public.leave_letters set received_at = now(), received_how = 'paper' where id = letter;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), 'leave_letters', letter::text, 'RECEIVED ON PAPER', jsonb_build_object('person_id', l.person_id, 'restaurant_id', l.restaurant_id));
end $$;
revoke all on function public.leave_letter_paper(uuid) from public, anon;
grant execute on function public.leave_letter_paper(uuid) to authenticated;

-- 8. Letters for leave that is already approved: issue them now, so every approved leave has its copy.
insert into public.leave_letters (request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
select q.id, 1, q.person_id, q.restaurant_id, coalesce(p.employer_id, r.company_id), upper(left(q.id::text, 8)),
       app.leave_letter_data(q.id), encode(digest(app.leave_letter_data(q.id)::text, 'sha256'), 'hex')
from public.requests q join public.people p on p.id = q.person_id join public.restaurants r on r.id = q.restaurant_id
where q.kind = 'annual_leave' and q.status = 'approved'
  and not exists (select 1 from public.leave_letters l where l.request_id = q.id);

commit;
