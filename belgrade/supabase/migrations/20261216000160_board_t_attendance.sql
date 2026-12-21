-- Package T (21 Dec): attendance and My hours.
-- T1 A person asks their manager to fix the hours of one day (hour_fix_requests): one open ask per day, not older than
--    35 days, not in a locked week or a closed payroll month. Written only through ask_hours_fix / answer_hours_fix.
-- T2 The GM and managers of the restaurant are told; the person is told the answer.
-- Reading their own hours needs nothing new: the hours and clock_entries policies already let a person read their rows.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000160'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000160 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create table if not exists public.hour_fix_requests (
  id              uuid primary key default gen_random_uuid(),
  restaurant_id   uuid not null references public.restaurants(id) on delete cascade,
  person_id       uuid not null references public.people(id) on delete cascade,
  work_date       date not null,
  hours_id        uuid references public.hours(id) on delete set null,
  suggested_start time,
  suggested_end   time,
  note            text not null check (btrim(note) <> '' and length(note) <= 500),
  status          text not null default 'open' check (status in ('open', 'done', 'declined')),
  answer          text,
  answered_by     uuid references public.people(id),
  answered_at     timestamptz,
  created_at      timestamptz not null default now()
);
create unique index if not exists hour_fix_one_open on public.hour_fix_requests (person_id, work_date) where status = 'open';
create index if not exists hour_fix_restaurant_day on public.hour_fix_requests (restaurant_id, work_date);

alter table public.hour_fix_requests enable row level security;
alter table public.hour_fix_requests force row level security;
drop policy if exists own_or_manager_read on public.hour_fix_requests;
create policy own_or_manager_read on public.hour_fix_requests for select to authenticated
  using (person_id = app.me() or restaurant_id = any ((select app.can_ids('hours', 1))::uuid[]));
revoke all on public.hour_fix_requests from anon, authenticated;
grant select on public.hour_fix_requests to authenticated;
drop trigger if exists audit on public.hour_fix_requests;
create trigger audit after insert or update or delete on public.hour_fix_requests for each row execute function app.audit();

create or replace function public.ask_hours_fix(p_date date, p_note text, p_start time default null, p_end time default null, p_rid uuid default null)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid := app.me(); rid uuid; hid uuid; fid uuid; nm text; d date := p_date;
  today date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception 'Say what is wrong' using errcode = '23514'; end if;
  if d is null or d > today then raise exception 'Pick a day that has already happened' using errcode = '23514'; end if;
  if d < today - 35 then raise exception 'That day is more than 35 days ago. Talk to your manager' using errcode = '23514'; end if;
  -- the restaurant: where the hours or the clock-in of that day are, else the one asked for (only your own)
  select h.id, h.restaurant_id into hid, rid from public.hours h
   where h.person_id = pid and h.work_date = d and (p_rid is null or h.restaurant_id = p_rid) order by h.start_at limit 1;
  if rid is null then
    select c.restaurant_id into rid from public.clock_entries c
     where c.person_id = pid and c.work_date = d and (p_rid is null or c.restaurant_id = p_rid) order by c.in_at limit 1;
  end if;
  if rid is null then
    rid := coalesce(p_rid, (select restaurant_id from public.people where id = pid));
    if rid is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  end if;
  if app.week_locked(rid, d) then raise exception 'That week is locked. Talk to your manager' using errcode = '23514'; end if;
  if exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = date_trunc('month', d)::date) then
    raise exception 'Payroll for that month is already closed. Talk to your manager' using errcode = '23514';
  end if;
  perform pg_advisory_xact_lock(hashtext('hours_fix:' || pid::text));
  if exists (select 1 from public.hour_fix_requests f where f.person_id = pid and f.work_date = d and f.status = 'open') then
    raise exception 'You already asked about this day. Wait for the answer' using errcode = '23505';
  end if;
  insert into public.hour_fix_requests (restaurant_id, person_id, work_date, hours_id, suggested_start, suggested_end, note)
  values (rid, pid, d, hid, p_start, p_end, left(btrim(p_note), 500)) returning id into fid;
  select full_name into nm from public.people where id = pid;
  perform app.notify(x.person_id, 'hours_fix', fid::text,
            'Hours to check', format('%s asks you to fix the hours of %s: %s', nm, to_char(d, 'DD.MM.YYYY'), left(btrim(p_note), 200)),
            'Proveri sate', format('%s traži da popraviš sate za %s: %s', nm, to_char(d, 'DD.MM.YYYY'), left(btrim(p_note), 200)),
            '#/end?r=' || rid || '&d=' || d || '&at=hours')
     from (select distinct ra.person_id from public.role_assignments ra
            where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager')
              and (ra.valid_until is null or ra.valid_until >= current_date)) x;
  return fid;
end $$;

create or replace function public.answer_hours_fix(id uuid, ok boolean, answer text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare f public.hour_fix_requests; why text := nullif(btrim(coalesce(answer_hours_fix.answer, '')), ''); day text;
begin
  select * into f from public.hour_fix_requests r where r.id = answer_hours_fix.id for update;
  if f.id is null or app.me() is null or not app.can(f.restaurant_id, 'hours', 2) then
    raise exception 'Only a manager of this restaurant can answer this' using errcode = '42501';
  end if;
  if f.person_id = app.me() then raise exception 'Someone else must answer your own request' using errcode = '42501'; end if;
  if f.status <> 'open' then raise exception 'This request was already answered. Refresh to see it' using errcode = '23514'; end if;
  if ok is null then raise exception 'Choose Done or Decline' using errcode = '23514'; end if;
  if not ok and why is null then raise exception 'Say why you decline' using errcode = '23514'; end if;
  update public.hour_fix_requests r
     set status = case when ok then 'done' else 'declined' end, answer = left(why, 500), answered_by = app.me(), answered_at = now()
   where r.id = f.id;
  day := to_char(f.work_date, 'DD.MM.YYYY');
  perform app.notify(f.person_id, 'hours_fix_answer', f.id::text,
    case when ok then 'Your hours were checked' else 'Your hours request was declined' end,
    case when ok then format('Your manager marked your request for %s as done.', day) || coalesce(' ' || why, '')
         else format('Your request for %s was declined: %s', day, why) end,
    case when ok then 'Tvoji sati su provereni' else 'Tvoj zahtev za sate je odbijen' end,
    case when ok then format('Menadžer je označio tvoj zahtev za %s kao rešen.', day) || coalesce(' ' || why, '')
         else format('Tvoj zahtev za %s je odbijen: %s', day, why) end,
    '#/myhours');
end $$;

revoke all on function public.ask_hours_fix(date, text, time, time, uuid) from public, anon;
grant execute on function public.ask_hours_fix(date, text, time, time, uuid) to authenticated;
revoke all on function public.answer_hours_fix(uuid, boolean, text) from public, anon;
grant execute on function public.answer_hours_fix(uuid, boolean, text) to authenticated;

commit;
