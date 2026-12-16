-- Test switch for clock-in: when clock_anywhere is on for a restaurant, staff can clock in from anywhere.
-- Turn it off before the pilot: update public.restaurants set clock_anywhere = false;
-- Safe to run more than once.

alter table public.restaurants add column if not exists clock_anywhere boolean not null default false;

-- Clock in or out. pos: the phone's latitude, longitude and accuracy in metres.
create or replace function public.clock(rid uuid, act text, lat numeric, lng numeric, acc numeric) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  pid uuid := app.me(); r record; dist numeric; e record; local_in timestamp; local_out timestamp; hid uuid; bd date;
begin
  if pid is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  select * into r from public.restaurants where id = rid and active;
  if r is null or not app.is_member(rid) then raise exception 'You do not work at this restaurant' using errcode = '42501'; end if;
  if r.latitude is null and not r.clock_anywhere then
    raise exception 'Your manager needs to set the restaurant''s location before anyone can clock in' using errcode = 'P0001';
  end if;
  if not r.clock_anywhere and (lat is null or lng is null or lat not between -90 and 90 or lng not between -180 and 180) then
    raise exception 'Your phone did not share its location' using errcode = '22023';
  end if;
  dist := case when r.latitude is not null and lat is not null and lng is not null
               then app.distance_m(lat, lng, r.latitude, r.longitude) else 0 end;
  -- Test mode: the location check is skipped (the distance is still kept when it can be worked out).
  if r.clock_anywhere then null;
  -- A fix that is too rough to tell where you are is refused rather than guessed.
  elsif coalesce(acc, 9999) > 150 then
    return jsonb_build_object('status', 'weak_signal', 'accuracy_m', round(coalesce(acc, 0)));
  end if;
  -- Inside when the distance, allowing for up to 25 m of GPS error, is within the radius.
  if not r.clock_anywhere and dist - least(coalesce(acc, 0), 25) > r.clock_radius_m then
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
    values (rid, pid, bd, round(dist), round(coalesce(acc, 0)));
    return jsonb_build_object('status', 'in', 'at', now(), 'distance_m', round(dist));
  elsif act = 'out' then
    if e.id is null or e.in_at <= now() - interval '16 hours' then
      return jsonb_build_object('status', 'not_in');
    end if;
    if e.restaurant_id <> rid then
      raise exception 'You clocked in at another restaurant' using errcode = 'P0001';
    end if;
    update public.clock_entries set out_at = now(), out_distance_m = round(dist), out_accuracy_m = round(coalesce(acc, 0))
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


-- clock_status also tells the page when the location check is off.
create or replace function public.clock_status() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'open', (select jsonb_build_object('id', c.id, 'restaurant_id', c.restaurant_id, 'in_at', c.in_at, 'restaurant', r.name)
             from public.clock_entries c join public.restaurants r on r.id = c.restaurant_id
             where c.person_id = app.me() and c.out_at is null order by c.in_at desc limit 1),
    'today', coalesce((select jsonb_agg(jsonb_build_object('in_at', c.in_at, 'out_at', c.out_at) order by c.in_at)
             from public.clock_entries c where c.person_id = app.me() and c.in_at > now() - interval '20 hours'), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'located', r.latitude is not null,
                                                                 'radius', r.clock_radius_m, 'anywhere', r.clock_anywhere) order by r.name)
             from public.restaurants r where r.active and app.is_member(r.id)), '[]'::jsonb))
$$;
