-- 26 Dec 2026, Zsolt: "once we agree with someone can we send out a form to fill out ... so hr can migrate data", "hr should add or hire all employees so its in a closed loop",
-- "buddy should be notified and rewarded by xp for beeing buddy". Group HR enters the new person and sends a private link; the person fills in the details and photographs the
-- papers on their own phone; group HR checks and accepts. The page has no account: the edge function welcome-pack calls welcome_in with the link's secret and the code.
create table if not exists public.welcome_packs (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null unique default gen_random_uuid(),   -- the id the person gets when accepted, so the papers are filed under it from the start
  restaurant_id uuid not null references public.restaurants(id), department_id uuid references public.departments(id) on delete set null,
  job_title text not null check (length(job_title) between 1 and 60), full_name text not null check (length(full_name) between 3 and 80), phone text check (length(phone) <= 30),
  first_day date not null, arrive time not null default '09:30', abroad boolean not null default false,
  buddy_id uuid references public.people(id) on delete set null,
  pay_amount numeric(12,2) check (pay_amount > 0), pay_kind text not null default 'h' check (pay_kind in ('h', 'm')),
  status text not null default 'sent' check (status in ('sent', 'filled', 'accepted', 'closed')),
  answers jsonb not null default '{}', docs jsonb not null default '{}', redo text[] not null default '{}',
  created_by uuid references public.people(id) on delete set null, created_at timestamptz not null default now(), sent_at timestamptz not null default now(),
  opened_at timestamptz, filled_at timestamptz, accepted_at timestamptz, accepted_by uuid references public.people(id) on delete set null, closed_at timestamptz,
  buddy_xp_at timestamptz);
create index if not exists welcome_packs_rest on public.welcome_packs (restaurant_id, status);
alter table public.welcome_packs enable row level security;   -- no policy on purpose: read and written only through the functions below
revoke all on public.welcome_packs from anon, authenticated;
create table if not exists app.welcome_keys (
  pack_id uuid primary key references public.welcome_packs(id) on delete cascade, token_hash text not null unique, code_hash text not null,
  tries int not null default 0, all_tries int not null default 0, locked_until timestamptz, expires_at timestamptz not null);
revoke all on app.welcome_keys from public;

-- What HR needs for the contract, the registration and the salary. Group HR only; the change log keeps which fields changed, never the values.
create table if not exists public.person_private (
  person_id uuid primary key references public.people(id) on delete cascade,
  id_number text check (length(id_number) <= 30), address text check (length(address) <= 160), emergency_name text check (length(emergency_name) <= 80), emergency_phone text check (length(emergency_phone) <= 30),
  bank_account text check (length(bank_account) <= 40), shirt text check (length(shirt) <= 10), shoe text check (length(shoe) <= 10), updated_at timestamptz not null default now(), updated_by uuid);
alter table public.person_private enable row level security;
revoke all on public.person_private from anon, authenticated;
grant select on public.person_private to authenticated;
create policy person_private_hr on public.person_private for select to authenticated using ((select app.docs_hr()));

create or replace function app.audit_names_only() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare j jsonb := to_jsonb(case when tg_op = 'DELETE' then old else new end); ch text[]; n text;
begin
  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch from jsonb_object_keys(to_jsonb(new)) k where to_jsonb(new) -> k is distinct from to_jsonb(old) -> k and k not in ('updated_at', 'updated_by', 'opened_at');
    if ch is null then return new; end if;
  end if;
  n := coalesce(j ->> 'full_name', (select full_name from public.people where id = (j ->> 'person_id')::uuid));
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (app.me(), tg_table_name, coalesce(j ->> 'id', j ->> 'person_id'), tg_op, jsonb_strip_nulls(jsonb_build_object('restaurant_id', j ->> 'restaurant_id', 'person_id', case when tg_table_name = 'person_private' then j ->> 'person_id' end,
    'full_name', n, 'status', j ->> 'status', 'changed', array_to_string(ch, ', '))));
  return coalesce(new, old);
end $$;
create trigger audit after insert or update or delete on public.welcome_packs for each row execute function app.audit_names_only();
create trigger audit after insert or update or delete on public.person_private for each row execute function app.audit_names_only();

-- Which papers, and how far the person is.
create or replace function app.welcome_slots(p_abroad boolean) returns text[] language sql immutable set search_path to 'public', 'pg_temp' as $$
  select case when p_abroad then array['passport', 'permit', 'health', 'diploma'] else array['id_front', 'id_back', 'health', 'diploma'] end $$;
create or replace function app.welcome_fields() returns text[] language sql immutable set search_path to 'public', 'pg_temp' as $$
  select array['full_name', 'date_of_birth', 'id_number', 'address', 'emergency_name', 'emergency_phone', 'bank_account', 'shirt', 'shoe'] $$;
-- what is still missing: a diploma is only for those who have one
create or replace function app.welcome_missing(w public.welcome_packs) returns text[] language sql stable set search_path to 'public', 'pg_temp' as $$
  select coalesce(array_agg(k), '{}') from (
    select k from unnest(app.welcome_fields()) k where coalesce(btrim(w.answers ->> k), '') = '' or k = any (w.redo)
    union all select s from unnest(app.welcome_slots(w.abroad)) s where s = any (w.redo) or (s <> 'diploma' and w.docs -> s is null)) x $$;
create or replace function app.welcome_total(w public.welcome_packs) returns int language sql stable set search_path to 'public', 'pg_temp' as $$
  select cardinality(app.welcome_fields()) + cardinality(app.welcome_slots(w.abroad)) - 1 + ('diploma' = any (w.redo))::int $$;
create or replace function app.hr_people() returns setof uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'group_hr' and ra.restaurant_id is null and app.role_live(ra) $$;
create or replace function app.welcome_key(p uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare t text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''); c text := lpad((('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 7))::bit(28)::int % 10000)::text, 4, '0');
begin
  insert into app.welcome_keys (pack_id, token_hash, code_hash, expires_at)
  values (p, encode(sha256(convert_to(t, 'UTF8')), 'hex'), encode(sha256(convert_to(t || c, 'UTF8')), 'hex'), now() + interval '14 days')
  on conflict (pack_id) do update set token_hash = excluded.token_hash, code_hash = excluded.code_hash, expires_at = excluded.expires_at, tries = 0, all_tries = 0, locked_until = null;
  update public.welcome_packs set sent_at = now() where id = p;
  return jsonb_build_object('id', p, 'token', t, 'code', c);
end $$;
create or replace function app.welcome_hr() returns void language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
begin if not coalesce(app.docs_hr(), false) then raise exception 'Only group HR adds people' using errcode = '42501'; end if; end $$;
create or replace function app.buddy_ok(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.people p where p.id = pid and p.restaurant_id = rid and app.rc_live(p) and not p.hr_pending and coalesce(p.start_date, '-infinity') <= app.business_day()) $$;
create or replace function app.tell_buddy(w public.welcome_packs) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if w.buddy_id is null or w.status <> 'accepted' then return; end if;
  perform app.notify(w.buddy_id, 'buddy', w.id::text, 'You are a buddy', format('%s starts on %s. Show them around in the first week. You earn 100 XP for it.', w.full_name, to_char(w.first_day, 'DD.MM.')),
    'Ti si mentor', format('%s počinje %s. Budi uz novu osobu prve nedelje. Za to dobijaš 100 XP.', w.full_name, to_char(w.first_day, 'DD.MM.')), '#/buddy');
end $$;

-- A new person, or a change before or after accepting (the first day, the time, the buddy).
create or replace function public.save_welcome(p jsonb) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare i uuid := app.try_uuid(p ->> 'id'); w public.welcome_packs; b uuid := app.try_uuid(p ->> 'buddy_id'); rid uuid := app.try_uuid(p ->> 'restaurant_id'); old_b uuid; d date := app.try_date(p ->> 'first_day');
  n text := regexp_replace(btrim(coalesce(p ->> 'full_name', '')), '\s+', ' ', 'g'); dep uuid := app.try_uuid(p ->> 'department_id');
begin
  perform app.welcome_hr();
  if i is not null then
    select * into w from public.welcome_packs where id = i for update;
    if w.id is null or w.status = 'closed' then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
    if w.status = 'accepted' then raise exception 'Already accepted. Change it on the person''s page' using errcode = '22023'; end if;
    rid := w.restaurant_id;
  end if;
  if not exists (select 1 from public.restaurants where id = rid and active and kind = 'restaurant') then raise exception 'Choose the restaurant' using errcode = '22023'; end if;
  if length(n) not between 3 and 80 then raise exception 'Write the full name' using errcode = '22023'; end if;
  if length(btrim(coalesce(p ->> 'job_title', ''))) not between 1 and 60 then raise exception 'Choose the position' using errcode = '22023'; end if;
  if d is null or d < app.business_day() - 31 or d > app.business_day() + 366 then raise exception 'Check the first day' using errcode = '22023'; end if;
  if dep is not null and not exists (select 1 from public.departments where id = dep and (restaurant_id = rid or restaurant_id is null)) then raise exception 'That department is not in this restaurant' using errcode = '22023'; end if;
  if b is not null and b is distinct from w.buddy_id and not app.buddy_ok(b, rid) then raise exception 'Choose a buddy from this restaurant''s team' using errcode = '22023'; end if;
  if i is null then
    insert into public.welcome_packs (restaurant_id, department_id, job_title, full_name, phone, first_day, arrive, abroad, buddy_id, pay_amount, pay_kind, created_by)
    values (rid, dep, btrim(p ->> 'job_title'), n, nullif(left(btrim(p ->> 'phone'), 30), ''), d, coalesce(nullif(p ->> 'arrive', '')::time, '09:30'), coalesce((p ->> 'abroad')::boolean, false), b,
      nullif(p ->> 'pay_amount', '')::numeric, coalesce(nullif(p ->> 'pay_kind', ''), 'h'), app.me()) returning * into w;
    return app.welcome_key(w.id);
  end if;
  update public.welcome_packs set department_id = dep, job_title = btrim(p ->> 'job_title'), full_name = n, phone = nullif(left(btrim(p ->> 'phone'), 30), ''), first_day = d,
    arrive = coalesce(nullif(p ->> 'arrive', '')::time, arrive), abroad = coalesce((p ->> 'abroad')::boolean, abroad), buddy_id = b, pay_amount = nullif(p ->> 'pay_amount', '')::numeric,
    pay_kind = coalesce(nullif(p ->> 'pay_kind', ''), pay_kind) where id = i;
  return jsonb_build_object('id', i);
end $$;
-- a new link: the old one stops at once
create or replace function public.welcome_link(p_id uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  perform app.welcome_hr();
  if not exists (select 1 from public.welcome_packs where id = p_id and status in ('sent', 'filled')) then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
  return app.welcome_key(p_id);
end $$;

-- Everyone on their way. Group HR sees all restaurants; a manager or chef sees their own, without any answer except the uniform sizes.
create or replace function public.welcome_list(p_rid uuid default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare hr boolean := coalesce(app.docs_hr(), false);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'person_id', case when w.status = 'accepted' then w.person_id end, 'full_name', w.full_name, 'job_title', w.job_title, 'restaurant_id', w.restaurant_id, 'restaurant', r.name,
      'first_day', w.first_day, 'arrive', to_char(w.arrive, 'HH24:MI'), 'status', w.status, 'opened', w.opened_at is not null, 'total', app.welcome_total(w), 'done', app.welcome_total(w) - cardinality(app.welcome_missing(w)),
      'buddy', b.full_name, 'buddy_id', w.buddy_id, 'late', w.status = 'sent' and (w.sent_at < now() - interval '2 days' or w.first_day <= app.business_day() + 5),
      'shirt', case when w.status = 'accepted' then x.shirt end, 'shoe', case when w.status = 'accepted' then x.shoe end) order by w.first_day, w.full_name), '[]')
    from public.welcome_packs w join public.restaurants r on r.id = w.restaurant_id left join public.people b on b.id = w.buddy_id left join public.person_private x on x.person_id = w.person_id and w.status = 'accepted'
   where (p_rid is null or w.restaurant_id = p_rid) and (w.status in ('sent', 'filled') or (w.status = 'accepted' and w.first_day >= app.business_day() - 7)) and (hr or app.manages(w.restaurant_id)));
end $$;
create or replace function public.welcome_pack(p_id uuid) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  perform app.welcome_hr();
  select * into w from public.welcome_packs where id = p_id;
  if w.id is null then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
  return to_jsonb(w) - 'docs' || jsonb_build_object('arrive', to_char(w.arrive, 'HH24:MI'), 'missing', app.welcome_missing(w), 'total', app.welcome_total(w), 'slots', app.welcome_slots(w.abroad),
    'docs', (select coalesce(jsonb_object_agg(k, v - 'path'), '{}') from jsonb_each(w.docs) e(k, v)), 'restaurant', (select name from public.restaurants where id = w.restaurant_id),
    'buddy', (select full_name from public.people where id = w.buddy_id), 'expires_at', (select expires_at from app.welcome_keys where pack_id = w.id),
    'before', (select p.id from public.people p where p.end_date is not null and p.date_of_birth = app.try_date(w.answers ->> 'date_of_birth') and app.norm_name(p.full_name) = app.norm_name(coalesce(w.answers ->> 'full_name', w.full_name)) and p.id <> w.person_id order by p.end_date desc limit 1));
end $$;
-- a photo sent by the person: two minutes to open it, and it is noted who did
create or replace function public.welcome_file(p_id uuid, p_slot text) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs; f jsonb;
begin
  perform app.welcome_hr();
  select * into w from public.welcome_packs where id = p_id; f := w.docs -> p_slot;
  if f is null then raise exception 'This document is not there' using errcode = 'P0002'; end if;
  insert into public.doc_reads (file_path, person_id, reader_id, reader_uid, as_hr, until) values (f ->> 'path', null, app.me(), auth.uid(), true, now() + interval '2 minutes');
  return jsonb_build_object('file_path', f ->> 'path', 'mime', f ->> 'mime');
end $$;
-- "Ask again": a blurred photo or a wrong number goes back to the person
create or replace function public.welcome_again(p_id uuid, p_key text, p_on boolean default true) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  perform app.welcome_hr();
  select * into w from public.welcome_packs where id = p_id for update;
  if w.id is null or w.status not in ('sent', 'filled') then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
  if not p_key = any (app.welcome_fields() || app.welcome_slots(w.abroad)) then raise exception 'Choose what to ask for' using errcode = '22023'; end if;
  update public.welcome_packs set redo = case when p_on then array_append(array_remove(redo, p_key), p_key) else array_remove(redo, p_key) end, status = case when p_on then 'sent' else status end where id = p_id;
end $$;
-- They will not start: the link stops, everything they sent goes 30 days after the first day (app.welcome_daily).
create or replace function public.welcome_close(p_id uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  perform app.welcome_hr();
  update public.welcome_packs set status = 'closed', closed_at = now() where id = p_id and status in ('sent', 'filled');
  if not found then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
  delete from app.welcome_keys where pack_id = p_id;
end $$;
create or replace function public.welcome_buddy(p_id uuid, p_buddy uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs;
begin
  select * into w from public.welcome_packs where id = p_id for update;
  if w.id is null or w.status = 'closed' or not coalesce(app.docs_hr() or app.manages(w.restaurant_id), false) then raise exception 'Only a manager or group HR chooses the buddy' using errcode = '42501'; end if;
  if w.buddy_xp_at is not null then raise exception 'The first week is over' using errcode = '22023'; end if;
  if p_buddy is not null and (p_buddy = w.person_id or not app.buddy_ok(p_buddy, w.restaurant_id)) then raise exception 'Choose a buddy from this restaurant''s team' using errcode = '22023'; end if;
  if p_buddy is distinct from w.buddy_id then
    update public.welcome_packs set buddy_id = p_buddy where id = p_id returning * into w;
    perform app.tell_buddy(w);
  end if;
end $$;

-- Accept: the person is on the list, with details, papers, pay and the two dates HR read from the papers. The answers leave the pack.
create or replace function public.welcome_accept(p_id uuid, p_dates jsonb default '{}') returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs; a jsonb; s text; f jsonb; k text; n text; dob date; vu date;
begin
  perform app.welcome_hr();
  select * into w from public.welcome_packs where id = p_id for update;
  if w.id is null or w.status not in ('sent', 'filled') then raise exception 'This welcome pack is closed' using errcode = 'P0002'; end if;
  a := w.answers; n := coalesce(nullif(btrim(a ->> 'full_name'), ''), w.full_name); dob := app.try_date(a ->> 'date_of_birth');
  if dob is null then raise exception 'The date of birth is missing (the under-18 rules need it)' using errcode = '22023'; end if;
  insert into public.people (id, restaurant_id, department_id, full_name, phone, job_title, start_date, date_of_birth)
  values (w.person_id, w.restaurant_id, w.department_id, n, w.phone, w.job_title, w.first_day, dob);
  insert into public.role_assignments (person_id, role, restaurant_id) values (w.person_id, 'staff', w.restaurant_id) on conflict do nothing;
  insert into public.person_private (person_id, id_number, address, emergency_name, emergency_phone, bank_account, shirt, shoe, updated_by)
  values (w.person_id, a ->> 'id_number', a ->> 'address', a ->> 'emergency_name', a ->> 'emergency_phone', a ->> 'bank_account', a ->> 'shirt', a ->> 'shoe', app.me());
  if w.pay_amount is not null then
    insert into public.pay_rates (restaurant_id, person_id, effective_from, hourly_rate, monthly_gross)
    values (w.restaurant_id, w.person_id, w.first_day, case when w.pay_kind = 'h' then w.pay_amount end, case when w.pay_kind = 'm' then w.pay_amount end);
  end if;
  for s, f in select * from jsonb_each(w.docs) loop
    k := case s when 'id_front' then 'id_card' when 'id_back' then 'id_card' when 'passport' then 'id_card' when 'permit' then 'permit' when 'health' then 'health' else 'certificate' end;
    vu := case when s in ('health', 'permit') then app.try_date(p_dates ->> s) end;
    insert into public.hr_documents (person_id, kind, title, file_path, mime, size_bytes, valid_until, uploaded_by)
    values (w.person_id, k, case s when 'id_front' then 'Lična karta, prednja strana' when 'id_back' then 'Lična karta, zadnja strana' when 'passport' then 'Pasoš' when 'permit' then 'Dozvola za boravak i rad'
      when 'health' then 'Sanitarna knjižica' else 'Diploma' end, f ->> 'path', f ->> 'mime', (f ->> 'size')::int, vu, app.me());
    if vu is not null then
      insert into public.person_checks (person_id, item, expires_on, set_by) values (w.person_id, case s when 'health' then 'health_check' else 'work_permit' end, vu, app.me())
      on conflict (person_id, item) do update set expires_on = excluded.expires_on, set_by = excluded.set_by, set_at = now();
    end if;
  end loop;
  update public.welcome_packs set status = 'accepted', accepted_at = now(), accepted_by = app.me(), full_name = n, answers = '{}', docs = '{}', redo = '{}', pay_amount = null where id = p_id returning * into w;
  update app.welcome_keys set expires_at = greatest(w.first_day, app.business_day()) + interval '2 days' where pack_id = p_id;   -- the link now only shows the first day
  perform app.tell_buddy(w);
  perform app.notify(x.person_id, 'welcome_new', w.id::text, 'New person on the team', format('%s, %s, starts on %s.', w.full_name, w.job_title, to_char(w.first_day, 'DD.MM.')),
      'Nova osoba u timu', format('%s, %s, počinje %s.', w.full_name, w.job_title, to_char(w.first_day, 'DD.MM.')), '#/staff')
    from (select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id and app.role_live(ra)
          union select p.id from public.people p join public.departments d on d.id = w.department_id where p.restaurant_id = w.restaurant_id and p.head_chef and d.section = 'boh') x;
  return w.person_id;
end $$;

-- HR's own view and change of these details, for everyone on the list
create or replace function public.save_person_private(pid uuid, p jsonb) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  perform app.welcome_hr();
  if not exists (select 1 from public.people where id = pid) then raise exception 'This person is not on the list' using errcode = 'P0002'; end if;
  insert into public.person_private as x (person_id, id_number, address, emergency_name, emergency_phone, bank_account, shirt, shoe, updated_by)
  values (pid, nullif(btrim(p ->> 'id_number'), ''), nullif(btrim(p ->> 'address'), ''), nullif(btrim(p ->> 'emergency_name'), ''), nullif(btrim(p ->> 'emergency_phone'), ''), nullif(btrim(p ->> 'bank_account'), ''), nullif(btrim(p ->> 'shirt'), ''), nullif(btrim(p ->> 'shoe'), ''), app.me())
  on conflict (person_id) do update set id_number = excluded.id_number, address = excluded.address, emergency_name = excluded.emergency_name, emergency_phone = excluded.emergency_phone,
    bank_account = excluded.bank_account, shirt = excluded.shirt, shoe = excluded.shoe, updated_by = excluded.updated_by, updated_at = now();
end $$;

-- The person's side. Only the edge function calls it (service role). Every call carries the link's secret and the code.
create or replace function public.welcome_in(p_token text, p_code text, p_what text, p_data jsonb default '{}') returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare k app.welcome_keys; w public.welcome_packs; h text; v text; r public.restaurants; s text; old_path text; path text; dob date; isnew boolean;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{64}$' then return '{"status":"gone"}'; end if;
  select * into k from app.welcome_keys where token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex') for update;
  if k.pack_id is null or k.expires_at < now() or k.all_tries >= 15 then return '{"status":"gone"}'; end if;
  if k.locked_until > now() then return '{"status":"locked"}'; end if;
  if k.code_hash <> encode(sha256(convert_to(p_token || coalesce(p_code, ''), 'UTF8')), 'hex') then
    update app.welcome_keys set tries = case when tries >= 4 then 0 else tries + 1 end, all_tries = all_tries + 1, locked_until = case when tries >= 4 then now() + interval '15 minutes' end where pack_id = k.pack_id;
    return jsonb_build_object('status', case when k.tries >= 4 then 'locked' else 'wrong' end);
  end if;
  if k.tries > 0 then update app.welcome_keys set tries = 0 where pack_id = k.pack_id; end if;
  select * into w from public.welcome_packs where id = k.pack_id for update;
  if w.status = 'closed' then return '{"status":"gone"}'; end if;
  if w.opened_at is null then update public.welcome_packs set opened_at = now() where id = w.id; end if;

  if p_what = 'save' and w.status = 'sent' then
    foreach h in array app.welcome_fields() loop
      continue when jsonb_typeof(p_data -> h) is distinct from 'string';
      v := left(regexp_replace(btrim(p_data ->> h), '[[:cntrl:]]+', ' ', 'g'), case h when 'address' then 160 when 'full_name' then 80 when 'emergency_name' then 80 when 'bank_account' then 40 when 'shirt' then 10 when 'shoe' then 10 else 30 end);
      if h = 'date_of_birth' and v <> '' then
        dob := app.try_date(v);
        if dob is null or dob < '1930-01-01' or dob > current_date - interval '15 years' then return '{"status":"bad","key":"date_of_birth"}'; end if;
        v := dob::text;
      end if;
      if h = 'full_name' and length(v) < 3 then v := w.full_name; end if;
      if v is distinct from w.answers ->> h then w.redo := array_remove(w.redo, h); end if;
      w.answers := w.answers || jsonb_build_object(h, v);
    end loop;
    update public.welcome_packs set answers = w.answers, redo = w.redo where id = w.id;
  elsif p_what = 'file' and w.status in ('sent', 'filled') then
    s := p_data ->> 'slot'; path := p_data ->> 'path';
    if not coalesce(s = any (app.welcome_slots(w.abroad)), false) or coalesce(p_data ->> 'mime', '') not in ('image/jpeg', 'image/png', 'application/pdf')
       or path !~ ('^' || w.person_id || '/[a-z_]+-[0-9]+\.(pdf|jpg|png)$') or not (p_data ->> 'size')::int between 1 and 10485760 then return '{"status":"bad"}'; end if;
    old_path := w.docs -> s ->> 'path';
    if old_path is distinct from path then perform app.queue_delete('hr-docs', old_path); end if;
    update public.welcome_packs set docs = docs || jsonb_build_object(s, jsonb_build_object('path', path, 'mime', p_data ->> 'mime', 'size', (p_data ->> 'size')::int, 'at', now())), redo = array_remove(redo, s) where id = w.id returning * into w;
    if w.status = 'filled' then
      perform app.notify(x, 'welcome_filled', w.id::text, 'A new paper arrived', w.full_name || ' sent another photo.', 'Stigao je novi papir', w.full_name || ': stigla je nova slika.', '#/hr/new?id=' || w.id) from app.hr_people() x;
    end if;
  elsif p_what = 'send' and w.status = 'sent' then
    if exists (select 1 from unnest(array['full_name', 'date_of_birth', 'id_number', 'address']) f where coalesce(w.answers ->> f, '') = '') then return '{"status":"bad"}'; end if;
    update public.welcome_packs set status = 'filled', filled_at = now() where id = w.id returning * into w;
    perform app.notify(x, 'welcome_filled', w.id::text, 'Welcome pack is filled in', w.full_name || ': check the details and papers.', 'Paket dobrodošlice je popunjen', w.full_name || ': proveri podatke i papire.', '#/hr/new?id=' || w.id) from app.hr_people() x;
  end if;

  select * into w from public.welcome_packs where id = w.id;
  select * into r from public.restaurants where id = w.restaurant_id;
  return jsonb_build_object('status', w.status, 'name', w.full_name, 'job', w.job_title, 'restaurant', r.name, 'code', r.code, 'first_day', w.first_day, 'arrive', to_char(w.arrive, 'HH24:MI'), 'abroad', w.abroad,
    'buddy', split_part((select full_name from public.people where id = w.buddy_id), ' ', 1))
    || case when w.status in ('sent', 'filled') then jsonb_build_object('person_id', w.person_id, 'answers', case when w.status = 'sent' then w.answers else '{}' end, 'slots', app.welcome_slots(w.abroad),
         'docs', (select coalesce(jsonb_agg(x), '[]') from jsonb_object_keys(w.docs) x), 'redo', w.redo, 'missing', app.welcome_missing(w)) else '{}' end;
end $$;

-- The buddy's page, and the XP after the first week: at least three days worked on the same day, in the first two weeks. No form for anybody.
create or replace function app.buddy_days(w public.welcome_packs) returns int language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select count(distinct a.work_date)::int from public.hours a join public.hours b on b.work_date = a.work_date and b.restaurant_id = a.restaurant_id and b.person_id = w.person_id
   where a.person_id = w.buddy_id and a.work_date between w.first_day and w.first_day + 13 $$;
create or replace function public.my_buddies() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'full_name', w.full_name, 'job_title', w.job_title, 'restaurant', r.name, 'first_day', w.first_day, 'arrive', to_char(w.arrive, 'HH24:MI'), 'days', app.buddy_days(w), 'xp', w.buddy_xp_at is not null,
      'shifts', (select coalesce(jsonb_agg(distinct s.work_date), '[]') from public.shifts s join public.shifts m on m.work_date = s.work_date and m.person_id = w.buddy_id and m.kind = 'work'
                  where s.person_id = w.person_id and s.kind = 'work' and s.work_date between w.first_day and w.first_day + 13 and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id))) order by w.first_day), '[]')
    from public.welcome_packs w join public.restaurants r on r.id = w.restaurant_id
   where w.buddy_id = app.me() and w.status = 'accepted' and w.first_day >= app.business_day() - 21 $$;
create or replace function app.buddy_award() returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs; n int := 0;
begin
  for w in select * from public.welcome_packs where status = 'accepted' and buddy_id is not null and buddy_xp_at is null and first_day between app.business_day() - 21 and app.business_day() - 7 for update loop
    continue when app.buddy_days(w) < 3;
    update public.welcome_packs set buddy_xp_at = now() where id = w.id;
    if app.xp_give(w.buddy_id, 'buddy', w.id::text, 100) then
      n := n + 1;
      perform app.notify(w.buddy_id, 'buddy', w.id::text || ':xp', 'Thank you for being a buddy', format('%s has finished the first week. You earned 100 XP.', w.full_name), 'Hvala što si mentor', format('%s: prva nedelja je gotova. Dobijaš 100 XP.', w.full_name), '#/journey');
    end if;
  end loop;
  return n;
end $$;
-- Every morning: HR hears who has not filled it in; what was sent by people who never started goes 30 days after the first day.
create or replace function app.welcome_daily() returns int language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare w public.welcome_packs; n int := 0; today date := app.business_day();
begin
  for w in select * from public.welcome_packs where status = 'sent' and first_day >= today loop
    if w.first_day <= today + 5 then
      perform app.notify(x, 'welcome_wait', w.id::text || ':5', 'Welcome pack is not finished', format('%s starts on %s and details or papers are missing.', w.full_name, to_char(w.first_day, 'DD.MM.')),
        'Paket dobrodošlice nije završen', format('%s počinje %s, a podaci ili papiri nedostaju.', w.full_name, to_char(w.first_day, 'DD.MM.')), '#/hr/new?id=' || w.id)
        from app.hr_people() x where not exists (select 1 from public.notifications o where o.person_id = x and o.kind = 'welcome_wait' and o.ref = w.id::text || ':5');
    elsif w.sent_at < now() - interval '2 days' then
      perform app.notify(x, 'welcome_wait', w.id::text || ':2', 'Welcome pack is waiting', w.full_name || ' has not finished it yet. Send a reminder.', 'Paket dobrodošlice čeka', w.full_name || ' još nije završio/la. Pošalji podsetnik.', '#/hr/new?id=' || w.id)
        from app.hr_people() x where not exists (select 1 from public.notifications o where o.person_id = x and o.kind = 'welcome_wait' and o.ref = w.id::text || ':2');
    end if;
  end loop;
  for w in select * from public.welcome_packs where (status <> 'accepted' and greatest(first_day, closed_at::date) < today - 30) or (status = 'accepted' and first_day < today - 60) loop
    perform app.queue_delete('hr-docs', v ->> 'path') from jsonb_each(w.docs) e(k, v);
    delete from public.notifications where ref like w.id::text || '%';
    delete from public.welcome_packs where id = w.id;
    n := n + 1;
  end loop;
  return n;
end $$;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then perform cron.schedule('belgrade-welcome', '15 6 * * *', 'select app.welcome_daily()'); end if;
end $$;

-- Only group HR (and the admin) adds people: managers and owners no longer do.
create or replace function app.guard_people_hr_pending() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then
    if not coalesce(app.docs_hr(), false) then raise exception 'Only group HR adds people' using errcode = '42501'; end if;
    new.hr_pending := false;
  elsif new.hr_pending is distinct from old.hr_pending and not (app.is_group_hr() or app.owns(new.restaurant_id)) then
    raise exception 'Group HR completes a new starter' using errcode = '42501';
  end if;
  return new;
end $$;
-- A new start of someone who worked here before keeps the details.
create or replace function app.private_follows() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  insert into public.person_private select (jsonb_populate_record(x, jsonb_build_object('person_id', new.id))).* from public.person_private x where x.person_id = new.previous_id on conflict do nothing;
  return null;
end $$;
create trigger zz_private_follows after insert on public.people for each row when (new.previous_id is not null) execute function app.private_follows();

alter table public.xp_ledger drop constraint if exists xp_ledger_source_check;
alter table public.xp_ledger add constraint xp_ledger_source_check check (source in ('sop', 'check', 'skill', 'path', 'thanks', 'challenge', 'loyalty', 'shout', 'buddy'));

-- small additions inside existing functions
do $$
declare x record; d text;
begin
  for x in select * from (values
    ('app.recog_nightly()', 'perform app.loyalty_award();', 'perform app.loyalty_award();' || E'\n  perform app.buddy_award();'),
    ('app.clean_leavers()', 'delete from public.staff_pins where person_id = any (ids1);', 'delete from public.staff_pins where person_id = any (ids1);' || E'\n    delete from public.person_private where person_id = any (ids1);'),
    ('app.person_data_more(uuid)', '''leave_balances'', (select', '''personal_details'', (select to_jsonb(x) - ''updated_by'' from public.person_private x where x.person_id = pid),' || E'\n    ''leave_balances'', (select')) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.b in d) = 0 then
      if position(x.a in d) = 0 then raise exception 'text not found in %', x.fn; end if;
      execute replace(d, x.a, x.b);
    end if;
  end loop;
end $$;

revoke all on function app.audit_names_only(), app.welcome_slots(boolean), app.welcome_fields(), app.welcome_missing(public.welcome_packs), app.welcome_total(public.welcome_packs), app.hr_people(), app.welcome_key(uuid), app.welcome_hr(),
  app.buddy_ok(uuid, uuid), app.tell_buddy(public.welcome_packs), app.buddy_days(public.welcome_packs), app.buddy_award(), app.welcome_daily(), app.private_follows() from public, anon, authenticated;
revoke all on function public.save_welcome(jsonb), public.welcome_link(uuid), public.welcome_list(uuid), public.welcome_pack(uuid), public.welcome_file(uuid, text), public.welcome_again(uuid, text, boolean), public.welcome_close(uuid),
  public.welcome_buddy(uuid, uuid), public.welcome_accept(uuid, jsonb), public.save_person_private(uuid, jsonb), public.my_buddies(), public.welcome_in(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.save_welcome(jsonb), public.welcome_link(uuid), public.welcome_list(uuid), public.welcome_pack(uuid), public.welcome_file(uuid, text), public.welcome_again(uuid, text, boolean), public.welcome_close(uuid),
  public.welcome_buddy(uuid, uuid), public.welcome_accept(uuid, jsonb), public.save_person_private(uuid, jsonb), public.my_buddies() to authenticated, service_role;
grant execute on function public.welcome_in(text, text, text, jsonb) to service_role;
notify pgrst, 'reload schema';
