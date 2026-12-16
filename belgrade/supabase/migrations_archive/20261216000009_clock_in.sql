-- Clock in and out on staff phones, only within the restaurant's radius (default 50 m).
-- The phone sends its position; the database works out the distance and uses its own clock for the time.
-- Only the distance and the GPS accuracy are kept, never the coordinates (data minimisation).
-- On clock-out the time becomes that day's hours row (source 'clock'), still to be confirmed by a manager.
-- Safe to run more than once.

alter table public.restaurants add column if not exists latitude  numeric(9,6);
alter table public.restaurants add column if not exists longitude numeric(9,6);
alter table public.restaurants add column if not exists clock_radius_m int not null default 50 check (clock_radius_m between 20 and 500);

create table if not exists public.clock_entries (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id),
  person_id     uuid not null references public.people(id),
  work_date     date not null,                 -- business day the shift belongs to
  in_at         timestamptz not null default now(),
  in_distance_m int not null,
  in_accuracy_m int,
  out_at        timestamptz,
  out_distance_m int,
  out_accuracy_m int,
  hours_id      uuid references public.hours(id) on delete set null,
  check (out_at is null or out_at > in_at)
);
create index if not exists clock_entries_open on public.clock_entries (person_id) where out_at is null;
create index if not exists clock_entries_day on public.clock_entries (restaurant_id, work_date);

alter table public.clock_entries enable row level security;
alter table public.clock_entries force row level security;
revoke all on public.clock_entries from anon;
revoke insert, update, delete on public.clock_entries from authenticated;
grant select on public.clock_entries to authenticated;
drop policy if exists own_or_manager_read on public.clock_entries;
create policy own_or_manager_read on public.clock_entries for select to authenticated
  using (person_id = app.me() or app.is_manager(restaurant_id) or app.is_hr(restaurant_id));

do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'audit' and tgrelid = 'public.clock_entries'::regclass) then
    create trigger audit after insert or update or delete on public.clock_entries for each row execute function app.audit();
  end if;
end $$;

-- Great-circle distance in metres.
create or replace function app.distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric) returns numeric
language sql immutable as $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))
$$;

-- Where the signed-in person stands with the clock.
create or replace function public.clock_status() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '20 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m) order by r.name)
             from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
$$;

-- Clock in or out. pos: the phone's latitude, longitude and accuracy in metres.
create or replace function public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if r.latitude is null then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180 then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := app.distance_m(lat, lng, r.latitude, r.longitude);
  -- A fix that is too rough to tell where you are is refused rather than guessed.
  if coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  -- Inside when the distance, allowing for up to 25 m of GPS error, is within the radius.
  if dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
    return jsonb_build_object('status', 'too_far', 'distance_m', round(dist), 'radius_m', r.clock_radius_m);
  end if;

  select * into e from public.clock_entries where person_id = pid and out_at is null order by in_at desc limit 1 for update;

  if act = 'in' then
    if e.id is not null and e.in_at > now() - interval '16 hours' then
      return jsonb_build_object('status', 'already_in', 'in_at', e.in_at);
    end if;
    -- business day: a shift starting before 06:00 belongs to the day before
    local_in := now() at time zone r.timezone;
    bd := (local_in - interval '6 hours')::date;
    insert into public.clock_entries (restaurant_id, person_id, work_date, in_distance_m, in_accuracy_m)
    values (rid, pid, bd, round(dist), round(acc));
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(acc)
     where id = e.id;
    local_in := date_trunc('minute', e.in_at at time zone r.timezone);
    local_out := date_trunc('minute', now() at time zone r.timezone);
    if local_out <= local_in then local_out := local_in + interval '1 minute'; end if;
    -- the day's unconfirmed hours row (filled from the rota) takes the clocked times; otherwise a new row
    select id into hid from public.hours
     where person_id = pid and restaurant_id = rid and work_date = e.work_date and confirmed_by is null and not no_show
     order by (source = 'clock'), start_at limit 1;
    if hid is not null and not exists (select 1 from public.clock_entries where hours_id = hid) then
      update public.hours set start_at = local_in, end_at = local_out, source = 'clock' where id = hid;
    else
      insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source)
      values (rid, pid, e.work_date, local_in, local_out, 0, 'clock')
      on conflict (person_id, work_date, start_at) do update set end_at = excluded.end_at, source = 'clock'
      returning id into hid;
    end if;
    update public.clock_entries set hours_id = hid where id = e.id;
    return jsonb_build_object('status', 'out', 'at', now(),
                              'hours', round((extract(epoch from (local_out - local_in)) / 3600)::numeric, 2));
  end if;
  raise exception 'Unknown action' using errcode = '22023';
end $$;

-- The GM (or HR) stands in the restaurant and saves its location from their phone.
create or replace function public.set_restaurant_location(rid uuid, lat numeric, lng numeric, acc numeric, radius int default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_hr(rid) then raise exception 'Only the GM or HR can set the restaurant location' using errcode = '42501'; end if;
  if coalesce(acc, 9999) > 100 then
    raise exception 'The location is too rough (about % m). Step near a window or outside the entrance and try again', round(coalesce(acc, 0))
      using errcode = 'P0001';
  end if;
  update public.restaurants set latitude = round(lat, 6), longitude = round(lng, 6),
         clock_radius_m = coalesce(radius, clock_radius_m)
   where id = rid;
end $$;

revoke execute on function public.clock(uuid, text, numeric, numeric, numeric), public.clock_status(),
  public.set_restaurant_location(uuid, numeric, numeric, numeric, int) from public, anon;
grant execute on function public.clock(uuid, text, numeric, numeric, numeric), public.clock_status(),
  public.set_restaurant_location(uuid, numeric, numeric, numeric, int) to authenticated;
revoke execute on function app.distance_m(numeric, numeric, numeric, numeric) from public, anon;
