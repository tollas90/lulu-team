-- 343 (24 Dec 2026), board round 95: the kitchen rota published after a take-back tells who lost or changed shifts.

begin;
set local check_function_bodies = off;
CREATE OR REPLACE FUNCTION public.lead_publish_week(week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare l record; w0 date := week - (extract(isodow from week)::int - 1); rn text; who text; bad record; pid uuid; n int := 0; h numeric; warn int; ids uuid[]; was jsonb; now_ jsonb; chg record; d date;
begin
  if not app.plans_kitchen() then raise exception 'Only the head chef or the sous chef publishes the kitchen rota' using errcode = '42501'; end if;
  select * into l from app.lead_dept();
  if w0 + 6 < app.business_day() then raise exception 'This week is over' using errcode = '23514'; end if;
  insert into public.rota_weeks (restaurant_id, week_start) values (l.rid, w0) on conflict (restaurant_id, week_start) do nothing;
  perform 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = w0 and w.status = 'draft' and w.kitchen_published_at is null for update;
  if not found then raise exception 'This week is already published: change single shifts' using errcode = '23514'; end if;
  select array_agg(s.id) into ids from public.shifts s join public.people p on p.id = s.person_id
   where s.restaurant_id = l.rid and s.kind = 'work' and s.work_date between w0 and w0 + 6 and app.kitchen_dep(coalesce(s.department_id, p.department_id));
  if ids is null then raise exception 'Plan the shifts first: nobody is on the kitchen rota yet' using errcode = '23514'; end if;
  select x.*, p.full_name into bad from (
    select s.person_id, s.work_date, app.shift_legal_block(s.person_id, s.restaurant_id, s.work_date, s.start_at, s.end_at, s.break_min, s.id) as why from public.shifts s where s.id = any (ids)) x
    join public.people p on p.id = x.person_id where x.why is not null limit 1;
  if bad.person_id is not null then
    raise exception 'This week cannot be published: % on %: %. Change that shift first', bad.full_name, to_char(bad.work_date, 'DD.MM.'),
      case when bad.why ~* '(protected period|sick leave|pregnan|small child|maternity)' then 'Not allowed for this person: ask the manager' else bad.why end using errcode = '23514';
  end if;
  update public.rota_weeks set kitchen_published_at = now(), kitchen_published_by = app.me() where restaurant_id = l.rid and week_start = w0;
  select name into rn from public.restaurants where id = l.rid;
  select full_name into who from public.people where id = app.me();
  select b.shifts into was from app.rota_before b join public.rota_weeks w on w.id = b.week_id where w.restaurant_id = l.rid and w.week_start = w0;
  if was is not null then
    now_ := app.week_work(l.rid, w0);
    for chg in select split_part(z.k, '|', 1)::uuid as pid, array_agg(split_part(z.k, '|', 2)::date order by z.k) as ds
               from (select jsonb_object_keys(was || now_) as k) z
              where was ->> z.k is distinct from now_ ->> z.k and split_part(z.k, '|', 2)::date >= (now() at time zone 'Europe/Belgrade')::date
                and position(split_part(z.k, '|', 1) in was::text) > 0
                and app.kitchen_dep((select p.department_id from public.people p where p.id = split_part(z.k, '|', 1)::uuid))
              group by split_part(z.k, '|', 1) loop
      if cardinality(chg.ds) <= 3 then
        foreach d in array chg.ds loop perform app.shift_note(chg.pid, d); end loop;
      else
        perform app.notify(chg.pid, 'rota', l.rid::text || w0::text, 'Rota changed',
          format('%s: %s of your shifts in the week of %s changed. Look again.', rn, cardinality(chg.ds), to_char(w0, 'DD.MM')), 'Raspored je promenjen',
          format('%s: promena u tvojim smenama za nedelju od %3$s (dana: %2$s). Pogledaj ponovo.', rn, cardinality(chg.ds), to_char(w0, 'DD.MM.')), '#/team?w=' || w0::text);
      end if;
    end loop;
  end if;
  for pid in select distinct s.person_id from public.shifts s where s.id = any (ids) loop
    n := n + 1;
    continue when was is not null and position(pid::text in was::text) > 0;   -- told above what changed
    perform app.notify(pid, 'rota', l.rid::text || w0::text, 'Rota published', format('%s: your shifts for the week of %s are on the rota.', rn, to_char(w0, 'DD.MM')),
      'Raspored je objavljen', format('%s: tvoje smene za nedelju od %s su u rasporedu.', rn, to_char(w0, 'DD.MM.')), '#/team?w=' || w0::text);
  end loop;
  select round(sum(app.real_minutes(s.start_at, s.end_at) - s.break_min)::numeric / 60) into h from public.shifts s where s.id = any (ids);
  warn := jsonb_array_length(app.lead_warnings(l.rid, l.dep, w0));
  perform app.notify(ra.person_id, 'kitchen_rota', l.rid::text || ':' || w0, 'The kitchen rota is published',
      format('%s, week of %s, by %s: %s people, %s hours.', rn, to_char(w0, 'DD.MM.'), who, n, h) || case when warn > 0 then format(' Labour rule warnings: %s.', warn) else '' end,
      'Raspored kuhinje je objavljen',
      format('%s, nedelja od %s, %s. Ljudi: %s, sati: %s.', rn, to_char(w0, 'DD.MM.'), who, n, h) || case when warn > 0 then format(' Upozorenja o radnim pravilima: %s.', warn) else '' end,
      '#/rota?r=' || l.rid || '&w=' || w0)
    from (select distinct a.person_id from public.role_assignments a where a.restaurant_id = l.rid and a.role::text = 'gm' and app.role_live(a)) ra;
  return jsonb_build_object('people', n, 'warnings', warn);
end $function$;
commit;
