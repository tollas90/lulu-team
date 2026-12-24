-- 337 (the waiter's day, approved by Zsolt 24 Dec 2026): who to call when ill (the manager on duty, own restaurant only);
-- "I can take it" on open shifts of the own department (the manager still decides); no double dots in notices.
begin;
alter table public.open_shifts add column if not exists offered_by uuid[] not null default '{}';
comment on column public.open_shifts.offered_by is 'People who said they can take this shift. A manager decides.';
create or replace function app.day_en(d date) returns text language sql immutable as $function$ select to_char(d, 'Dy DD.MM') $function$;
CREATE OR REPLACE FUNCTION app.shift_note(pid uuid, d date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
    case when txt is null then format('Više nemaš smenu %s.', app.day_sr0(d))
         else format('Tvoja smena %s je sada %s.', app.day_sr(d), txt) end,
    case when away then '#/' else '#/team?w=' || (d - (extract(isodow from d)::int - 1))::text || '&d=' || d::text end);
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
          format(case when x.had then '%s: %s of your shifts in the week of %s changed. Look again.' else '%s: your shifts for the week of %3$s are on the rota.' end, rname, cardinality(x.ds), to_char(new.week_start, 'DD.MM')),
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
      'Rota published', format('%s: your shifts for the week of %s are on the rota.', rname, to_char(new.week_start, 'DD.MM')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rname, to_char(new.week_start, 'DD.MM.')),
      '#/team?w=' || new.week_start::text);
  end loop;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.tell_gm_publish()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n int;
begin
  if new.status <> 'published' or old.status = 'published' or jsonb_typeof(new.publish_warnings) is distinct from 'array' then return null; end if;
  n := jsonb_array_length(new.publish_warnings);
  if n = 0 then return null; end if;
  perform app.notify(ra.person_id, 'publish_warnings', new.id::text, 'Rota published with warnings',
      format('The week of %s was published with %s labour rule warnings.', to_char(new.week_start, 'DD.MM'), n),
      'Raspored objavljen sa upozorenjima', format('Nedelja od %s objavljena je sa upozorenjima: %s.', to_char(new.week_start, 'DD.MM.'), n),
      '#/rota?r=' || new.restaurant_id || '&w=' || new.week_start)
    from public.role_assignments ra where ra.restaurant_id = new.restaurant_id and ra.role::text = 'gm' and app.role_live(ra);
  return null;
end $function$;
CREATE OR REPLACE FUNCTION public.whoami()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'person_id', p.id,
    'full_name', p.full_name,
    'restaurant_id', p.restaurant_id,
    'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'lead_department', (select d.name from public.departments d where d.id = p.lead_department and d.restaurant_id = p.restaurant_id),
    'head_chef', app.is_head_chef(), 'sous_chef', app.plans_kitchen() and not app.is_head_chef(), 'group_chef', app.is_group_chef(),
    'strong', app.strong_session(),
    'is_owner', app.is_owner(),
    'is_ceo', app.is_ceo(),
    'is_group_hr', app.is_group_hr(), 'hr_role', app.is_hr_role(),
    'privacy_seen', p.privacy_seen_at is not null and coalesce(p.privacy_wording, 1) >= app.privacy_wording_now(),
    'agency', p.agency,
    'kitchen', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and d.name ~* 'kitchen|kuhinj|pastry|poslast'),
    'kitchen_lists', exists (select 1 from public.departments d where d.id in (p.department_id, p.lead_department) and (d.name ~* 'kitchen|kuhinj|pastry|poslast' or d.name ~* app.dept_re('stewarding'))),
    'head_office', app.is_head_office(p.restaurant_id),
    'law', coalesce((select jsonb_object_agg(key, is_on) from public.law_switches), '{}'::jsonb),
    'law_at', coalesce((select jsonb_object_agg(y.rid, y.o) from (select o.restaurant_id as rid, jsonb_object_agg(o.key, o.is_on) as o from public.law_overrides o
       where app.is_group_hr() or app.is_member(o.restaurant_id) group by 1) y), '{}'::jsonb),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object('role', ra.role, 'restaurant_id', ra.restaurant_id, 'until', ra.valid_until))
      from public.role_assignments ra where ra.person_id = p.id and app.role_live(ra)), '[]'::jsonb),
    'restaurants', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'code', r.code, 'slug', r.slug, 'kind', r.kind,
                                          'location', r.location, 'theme', r.theme,
                                          'closed', coalesce(r.closed_on < (now() at time zone 'Europe/Belgrade')::date, false)) order by r.kind desc, r.name)
      from public.restaurants r where (r.active or (r.closed_on is not null and app.is_group_hr())) and (app.is_member(r.id) or (r.active and app.is_group_chef()))), '[]'::jsonb))
  from public.people p where p.user_id = auth.uid()
$function$;
CREATE OR REPLACE FUNCTION app.chef_free(o open_shifts)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.full_name, 'job_title', x.job_title, 'phone', x.phone, 'hours', x.hrs, 'offered', x.offered) order by x.offered desc, x.same desc, x.hrs, x.full_name), '[]'::jsonb) from (
    select p.id, p.full_name, p.job_title, p.phone, p.department_id is not distinct from o.department_id as same, p.id = any (o.offered_by) as offered,
           round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s where s.person_id = p.id and s.kind = 'work'
              and s.work_date between date_trunc('week', o.work_date)::date and date_trunc('week', o.work_date)::date + 6), 0)::numeric, 1) as hrs
      from public.people p
     where p.restaurant_id = o.restaurant_id and p.department_id = any (app.lead_deps()) and p.id <> app.me() and p.id is distinct from o.from_person
       and not p.off_rota and not p.is_system and app.person_rank(p.id) = 0 and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
       and not exists (select 1 from public.shifts s where s.person_id = p.id and s.work_date = o.work_date)
       and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date)
       and app.starter_block(p.id) is null and app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null) is null
       and app.skill_missing(o.restaurant_id, o.job_title, o.department_id, p.id) is null
     order by offered desc, same desc, hrs, p.full_name limit 12) x
$function$;

-- The manager to call now: clocked in, else on shift now, else on shift later today, else the GM. Only for the restaurant I work in.
create function public.duty_manager() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  with me as (select p.id, coalesce((select s.restaurant_id from public.shifts s where s.person_id = p.id and s.kind = 'work' and s.work_date = app.business_day() order by s.start_at limit 1), p.restaurant_id) as rid
                from public.people p where p.user_id = auth.uid() and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)),
  t as (select now() at time zone 'Europe/Belgrade' as n)
  select jsonb_build_object('id', m.id, 'name', m.full_name, 'phone', m.phone, 'on', m.k < 3) from (
    select p.id, p.full_name, p.phone, case
        when exists (select 1 from public.clock_entries c where c.person_id = p.id and c.restaurant_id = me.rid and c.out_at is null and c.in_at > now() - interval '16 hours') then 1
        when exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.start_at <= t.n and s.end_at > t.n) then 2
        when exists (select 1 from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.work_date = app.business_day() and s.start_at > t.n) then 3
        when ra.role::text = 'gm' then 4 else 5 end as k,
      (select min(s.start_at) from public.shifts s where s.person_id = p.id and s.restaurant_id = me.rid and s.kind = 'work' and s.work_date = app.business_day()) as st, ra.role
    from me, t, public.role_assignments ra join public.people p on p.id = ra.person_id
   where ra.restaurant_id = me.rid and ra.role::text in ('gm', 'manager') and app.role_live(ra) and app.is_member(me.rid) and not app.is_head_office(me.rid)
     and p.id <> me.id and btrim(coalesce(p.phone, '')) <> '' and (p.end_date is null or p.end_date >= t.n::date)
     and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and t.n::date between q.start_date and q.end_date)
   order by 4, st nulls last, ra.role desc, p.full_name limit 1) m
$f$;

-- May this person say "I can take it"? Own department, week published, free with 11 hours of rest, nothing in the law or skills against it.
create function app.can_take(o public.open_shifts, pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.people p where p.id = pid
     and o.filled_at is null and o.start_at > (now() at time zone 'Europe/Belgrade') and p.id is distinct from o.from_person
     and app.works_at(p.id, o.restaurant_id) and not p.off_rota and not p.is_system
     and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
     and coalesce(o.department_id, (select f.department_id from public.people f where f.id = o.from_person)) = p.department_id
     and exists (select 1 from public.rota_weeks w where w.restaurant_id = o.restaurant_id and w.week_start = date_trunc('week', o.work_date)::date and w.status = 'published')
     and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                       and (s.work_date = o.work_date or (s.start_at < o.end_at + interval '11 hours' and s.end_at > o.start_at - interval '11 hours')))
     and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap' and o.work_date between q.start_date and q.end_date)
     and app.starter_block(p.id) is null
     and app.shift_legal_block(p.id, o.restaurant_id, o.work_date, o.start_at, o.end_at, o.break_min, null) is null
     and app.skill_missing(o.restaurant_id, o.job_title, o.department_id, p.id) is null)
$f$;

-- Open shifts I could take. Never says who is away or why.
create function public.shifts_to_take() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'restaurant_id', o.restaurant_id, 'restaurant', r.name, 'day', o.work_date,
           'start_at', o.start_at, 'end_at', o.end_at, 'job_title', o.job_title, 'offered', app.me() = any (o.offered_by)) order by o.start_at, o.id), '[]'::jsonb)
    from public.open_shifts o join public.restaurants r on r.id = o.restaurant_id
   where o.filled_at is null and o.work_date between app.business_day() and app.business_day() + 28 and app.is_member(o.restaurant_id) and app.can_take(o, app.me())
$f$;

create function public.offer_shift(oid uuid, yes boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare o public.open_shifts; pid uuid := app.me(); who text; w0 date;
begin
  select * into o from public.open_shifts where id = oid for update;
  if o.id is null or pid is null or not app.is_member(o.restaurant_id) then raise exception 'This shift is not open any more' using errcode = '23514'; end if;
  if not yes then
    update public.open_shifts set offered_by = array_remove(offered_by, pid) where id = oid;
    return;
  end if;
  if o.filled_at is not null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not app.can_take(o, pid) then raise exception 'You can''t take this shift: ask your manager' using errcode = '23514'; end if;
  if pid = any (o.offered_by) then return; end if;
  update public.open_shifts set offered_by = array_append(offered_by, pid) where id = oid;
  select full_name into who from public.people where id = pid;
  w0 := date_trunc('week', o.work_date)::date;
  -- one notice per person and shift, also if they change their mind and offer again
  perform app.notify(x.person_id, 'cover_offer', oid::text || ':' || pid::text, 'Someone can take an open shift',
      format('%s can take the shift on %s, %s–%s. You decide.', who, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
      'Neko može da preuzme otvorenu smenu',
      format('%s može da preuzme smenu %s, %s–%s. Ti odlučuješ.', who, app.day_sr0(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
      case when x.chef then '#/' else '#/rota?r=' || o.restaurant_id || '&w=' || w0 || '&cover=' || oid end)
    from (select y.person_id, bool_and(y.chef) as chef from (
            select ra.person_id, false as chef from public.role_assignments ra where ra.restaurant_id = o.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)
            union all select p.id, true from public.people p join public.departments d on d.id = o.department_id
              where p.restaurant_id = o.restaurant_id and p.lead_department is not null and (p.head_chef or p.sous_chef) and (d.name ~* app.dept_re('kitchen') or d.name ~* app.dept_re('stewarding'))) y group by 1) x
   where not exists (select 1 from public.notifications n where n.person_id = x.person_id and n.kind = 'cover_offer' and n.ref = oid::text || ':' || pid::text);
end $f$;

-- When the shift is given, the others who offered hear it too. The one who gets it hears it as a changed shift.
create function app.tell_offers() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  perform app.notify(x.pid, 'offer_done', new.id::text, 'The shift is covered',
      format('Someone else takes the shift on %s. Thank you for offering.', app.day_en(new.work_date)),
      'Smena je pokrivena', format('Neko drugi preuzima smenu %s. Hvala što si se javio/la.', app.day_sr0(new.work_date)), '#/')
    from unnest(new.offered_by) x(pid) where x.pid is distinct from new.filled_by;
  return null;
end $f$;
create trigger tell_offers after update of filled_at on public.open_shifts for each row
  when (old.filled_at is null and new.filled_at is not null and cardinality(new.offered_by) > 0) execute function app.tell_offers();

revoke all on function app.can_take(public.open_shifts, uuid), app.tell_offers() from public, anon, authenticated;
revoke all on function public.duty_manager(), public.shifts_to_take(), public.offer_shift(uuid, boolean) from public, anon;
grant execute on function public.duty_manager(), public.shifts_to_take(), public.offer_shift(uuid, boolean) to authenticated;
commit;
