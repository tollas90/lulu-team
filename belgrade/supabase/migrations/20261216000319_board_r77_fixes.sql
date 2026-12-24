-- Round 77: a week published again after Back to draft tells each person which of their shifts changed or went; nobody is told the week is new again.
begin;
-- the week as staff last saw it, kept while it is back to draft (round 77)
create table app.rota_before (week_id uuid primary key, shifts jsonb, kept_at timestamptz not null default now());
alter table app.rota_before enable row level security;
revoke all on app.rota_before from public, anon, authenticated;
-- "Your shift on ... is now ...", for one person and day
create function app.shift_note(pid uuid, d date) returns void language plpgsql security definer set search_path = public, pg_temp as $f$
declare txt text; away boolean;
begin
  select string_agg(to_char(x.start_at, 'HH24:MI') || '–' || to_char(x.end_at, 'HH24:MI')
           || case when x.restaurant_id is distinct from p.restaurant_id then ' (' || r.name || ')' else '' end, ', ' order by x.start_at),
         bool_or(x.restaurant_id is distinct from p.restaurant_id) into txt, away
    from public.shifts x join public.people p on p.id = x.person_id join public.restaurants r on r.id = x.restaurant_id where x.person_id = pid and x.kind = 'work' and x.work_date = d;
  perform app.notify(pid, 'shift', d::text,
    'Shift changed: ' || app.day_en(d),
    case when txt is null then format('You no longer have a shift on %s.', app.day_en(d))
         else format('Your shift on %s is now %s.', app.day_en(d), txt) end,
    'Promena smene: ' || app.day_sr(d),
    case when txt is null then format('Više nemaš smenu %s.', app.day_sr(d))
         else format('Tvoja smena %s je sada %s.', app.day_sr(d), txt) end,
    case when away then '#/' else '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text end);
end $f$;
revoke all on function app.shift_note(uuid, date) from public, anon, authenticated;
create function app.week_work(rid uuid, wk date) returns jsonb language sql stable security definer set search_path = public, pg_temp as $f$
  select coalesce(jsonb_object_agg(k, v), '{}') from (
    select s.person_id || '|' || s.work_date as k, string_agg(to_char(s.start_at, 'HH24:MI') || '-' || to_char(s.end_at, 'HH24:MI'), ',' order by s.start_at) as v
      from public.shifts s where s.restaurant_id = rid and s.kind = 'work' and s.person_id is not null and s.work_date between wk and wk + 6 group by 1) z
$f$;
revoke all on function app.week_work(uuid, date) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.notify_shift()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pid uuid; d date;
begin
  if auth.uid() is null or current_setting('app.quiet', true) = 'on' then return null; end if;
  foreach pid in array array_remove(array[case when tg_op <> 'INSERT' then old.person_id end,
                                          case when tg_op <> 'DELETE' then new.person_id end], null) loop
    d := case when tg_op = 'DELETE' then old.work_date else new.work_date end;
    if d < (now() at time zone 'Europe/Belgrade')::date then continue; end if;
    if not exists (select 1 from public.rota_weeks w
                    where w.restaurant_id = case when tg_op = 'DELETE' then old.restaurant_id else new.restaurant_id end
                      and w.week_start = d - (extract(isodow from d)::int - 1) and w.status <> 'draft') then
      continue;
    end if;
    perform app.shift_note(pid, d);
  end loop;
  return null;
end $function$;
CREATE OR REPLACE FUNCTION app.notify_rota()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pid uuid; rname text; was jsonb; now_ jsonb; x record; d date;
begin
  if tg_op = 'UPDATE' and old.status = 'published' and new.status = 'draft' then
    insert into app.rota_before (week_id, shifts) values (new.id, app.week_work(new.restaurant_id, new.week_start))
      on conflict (week_id) do update set shifts = excluded.shifts, kept_at = now();
    return new;
  end if;
  if auth.uid() is null or new.status <> 'published' or (tg_op = 'UPDATE' and old.status <> 'draft') then return new; end if;
  -- published again after a correction: say what changed, also to someone left with no shift
  select b.shifts into was from app.rota_before b where b.week_id = new.id;
  if was is not null then
    update app.rota_before set shifts = null where week_id = new.id;
    now_ := app.week_work(new.restaurant_id, new.week_start);
    select name into rname from public.restaurants where id = new.restaurant_id;
    for x in select split_part(z.k, '|', 1)::uuid as pid, array_agg(split_part(z.k, '|', 2)::date order by z.k) as ds,
                    bool_or(position(split_part(z.k, '|', 1) in was::text) > 0) as had
               from (select jsonb_object_keys(was || now_) as k) z
              where was ->> z.k is distinct from now_ ->> z.k and split_part(z.k, '|', 2)::date >= (now() at time zone 'Europe/Belgrade')::date
              group by split_part(z.k, '|', 1) loop
      if x.had and cardinality(x.ds) <= 3 then
        foreach d in array x.ds loop perform app.shift_note(x.pid, d); end loop;
      else
        perform app.notify(x.pid, 'rota', new.restaurant_id::text || new.week_start::text,
          case when x.had then 'Rota changed' else 'Rota published' end,
          format(case when x.had then '%s: %s of your shifts in the week of %s changed. Look again.' else '%s: your shifts for the week of %3$s are on the rota.' end, rname, cardinality(x.ds), to_char(new.week_start, 'DD.MM.')),
          case when x.had then 'Raspored je promenjen' else 'Raspored je objavljen' end,
          format(case when x.had then '%s: promena u tvojim smenama za nedelju od %3$s (dana: %2$s). Pogledaj ponovo.' else '%s: tvoje smene za nedelju od %3$s su u rasporedu.' end, rname, cardinality(x.ds), to_char(new.week_start, 'DD.MM.')),
          '#/team?w=' || new.week_start::text);
      end if;
    end loop;
    return new;
  end if;
  select name into rname from public.restaurants where id = new.restaurant_id;
  for pid in select distinct s.person_id from public.shifts s
              where s.restaurant_id = new.restaurant_id and s.kind = 'work' and s.work_date between new.week_start and new.week_start + 6 loop
    perform app.notify(pid, 'rota', new.restaurant_id::text || new.week_start::text,
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM.')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/team?w=' || new.week_start::text);
  end loop;
  return new;
end $function$;
commit;
