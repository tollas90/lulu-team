-- Round 16 fixes (panel of 300, 17 Dec).
-- A Pay rates: a dated rate for the restaurant months before a move to head office goes in (works_at or home_on on
--   the rate's from-date), as 138 already did for pay items.
-- B Survey privacy: owners, the CEO and group HR (who read results) are not asked and do not count toward the
--   5-person minimum; written answers and comments are shown only where 3 or more people wrote; the invitation says
--   plainly that written answers are shown word for word; own questions need a Serbian text too.
-- C last_day_preview tries the put-back for real (rolled back) so it says exactly what comes back and what stays cut.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000140'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000140 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
drop policy if exists pay_write_ins on public.pay_rates;
create policy pay_write_ins on public.pay_rates for insert to authenticated with check (
  ((restaurant_id = any ((select app.can_ids('pay'::text, 2))::uuid[])) or app.is_group_hr())
  and (app.works_at(person_id, restaurant_id) or app.home_on(person_id, effective_from) = restaurant_id));
drop policy if exists pay_write_upd on public.pay_rates;
create policy pay_write_upd on public.pay_rates for update to authenticated
  using ((restaurant_id = any ((select app.can_ids('pay'::text, 2))::uuid[])) or app.is_group_hr())
  with check (((restaurant_id = any ((select app.can_ids('pay'::text, 2))::uuid[])) or app.is_group_hr())
  and (app.works_at(person_id, restaurant_id) or app.home_on(person_id, effective_from) = restaurant_id));

-- B ---------------------------------------------------------------------------------------------------------
-- the people who read results never answer: they would know their own answer and could take it out
create or replace function app.survey_people(s public.surveys) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.people p
  where p.user_id is not null and not p.is_system
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and (p.start_date is null or p.start_date <= (now() at time zone 'Europe/Belgrade')::date)
    and not app.is_head_office(p.restaurant_id)
    and (s.restaurant_id is null or p.restaurant_id = s.restaurant_id)
    and (s.department_id is null or p.department_id = s.department_id)
    and not exists (select 1 from public.role_assignments ra
                     where ra.person_id = p.id and ra.restaurant_id is null
                       and ra.role::text in ('owner', 'ceo', 'group_hr') and app.role_live(ra))
$$;
revoke all on function app.survey_people(public.surveys) from public, anon, authenticated;

-- written answers: shown only where 3 or more people wrote, so a single writer cannot be followed across questions
create or replace function app.survey_min3(l jsonb) returns jsonb language sql immutable as $$
  select case when jsonb_typeof(l) = 'array' and jsonb_array_length(l) >= 3 then l else '[]'::jsonb end
$$;
revoke all on function app.survey_min3(jsonb) from public, anon, authenticated;

create or replace function app.survey_texts(qs jsonb, ids uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(k, l), '{}') from (
    select q->>'k' k, jsonb_agg(app.survey_ans_of(a) ->> (q->>'k') order by md5(a.id::text || (q->>'k'))) l
      from jsonb_array_elements(qs) q, public.survey_answers a
     where q->>'type' = 'text' and a.id = any (ids) and nullif(app.survey_ans_of(a) ->> (q->>'k'), '') is not null
     group by q
    having count(*) >= 3) s
$$;
revoke all on function app.survey_texts(jsonb, uuid[]) from public, anon, authenticated;

create or replace function app.survey_build(p jsonb) returns jsonb
language plpgsql immutable as $$
declare out jsonb := '[]'; e jsonb; b jsonb; n int := 0; t text; en text; sr text; seen text[] := '{}';
begin
  if p is null or jsonb_typeof(p) <> 'array' or jsonb_array_length(p) = 0 then
    raise exception 'Pick at least one question' using errcode = '22023';
  end if;
  if jsonb_array_length(p) > 20 then raise exception 'Keep it to 20 questions or fewer' using errcode = '22023'; end if;
  for e in select * from jsonb_array_elements(p) loop
    if e ? 'k' then
      select x into b from jsonb_array_elements(app.survey_bank()) x where x->>'k' = e->>'k';
      if b is null then raise exception 'That question is not in the list' using errcode = '22023'; end if;
      if (b->>'k') = any (seen) then continue; end if;
      seen := seen || (b->>'k');
      out := out || jsonb_build_object('k', b->>'k', 'type', b->>'type', 'en', b->>'en', 'sr', b->>'sr');
    else
      n := n + 1;
      t := coalesce(e->>'type', 'scale'); en := trim(coalesce(e->>'en', '')); sr := nullif(trim(coalesce(e->>'sr', '')), '');
      if t not in ('scale', 'text') then raise exception 'A question is answered 1 to 5 or in words' using errcode = '22023'; end if;
      if length(en) < 5 or length(en) > 200 or length(coalesce(sr, '')) < 5 or length(sr) > 200 then
        raise exception 'Write each of your questions in English and in Serbian, 5 to 200 characters each' using errcode = '22023';
      end if;
      out := out || jsonb_build_object('k', 'c' || n, 'type', t, 'en', en, 'sr', sr, 'own', true);
    end if;
  end loop;
  if (select count(*) from jsonb_array_elements(out) x where x->>'type' = 'text') > 5 then
    raise exception 'Up to 5 questions answered in words' using errcode = '22023';
  end if;
  if not exists (select 1 from jsonb_array_elements(out) x where x->>'type' <> 'text') then
    raise exception 'Pick at least one question answered with a number' using errcode = '22023';
  end if;
  return out;
end $$;
revoke all on function app.survey_build(jsonb) from public, anon, authenticated;

create or replace function public.create_survey(p_title text, rid uuid, did uuid, p_closes date, p_questions jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; n int; pid uuid; d date := (now() at time zone 'Europe/Belgrade')::date; qs jsonb; nq int; mins int;
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can send a staff survey' using errcode = '42501'; end if;
  if p_title is null or length(trim(p_title)) < 3 or length(trim(p_title)) > 80 then raise exception 'Give the survey a short name (3 to 80 characters)'; end if;
  if p_closes is null or p_closes < d or p_closes > d + 60 then raise exception 'The closing date must be between today and 60 days from now'; end if;
  if rid is not null and app.is_head_office(rid) then raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there'; end if;
  if did is not null and not exists (select 1 from public.departments where id = did and restaurant_id = rid) then
    raise exception 'Pick the restaurant of that department';
  end if;
  qs := app.survey_build(coalesce(p_questions, (select jsonb_agg(jsonb_build_object('k', x->>'k')) from jsonb_array_elements(app.survey_bank()) x where (x->>'on')::boolean)));
  nq := jsonb_array_length(qs); mins := greatest(1, ceil(nq / 4.0)::int);
  s.restaurant_id := rid; s.department_id := did;
  select count(*) into n from app.survey_people(s);
  if n < 5 then raise exception 'Fewer than 5 people would get this survey, so the answers could not stay anonymous. Choose a bigger group'; end if;
  insert into public.surveys (title, restaurant_id, department_id, closes_on, created_by, invited, questions)
  values (trim(p_title), rid, did, p_closes, app.me(), n, qs) returning * into s;
  for pid in select * from app.survey_people(s) loop
    perform app.notify(pid, 'survey', s.id::text, 'A short anonymous survey',
      format('%s: %s questions, about %s minute(s). Your name is not saved with your answers; after it closes, owners and HR see averages for groups of 5 or more, and written answers word for word (without names) only where 3 or more people wrote. Do not write names or anything that shows who you are.', s.title, nq, mins),
      'Kratka anonimna anketa',
      format('%s: %s pitanja, oko %s min. Tvoje ime se ne čuva uz odgovore; posle zatvaranja vlasnici i HR vide proseke za grupe od 5 ili više ljudi, a pisane odgovore doslovno (bez imena) samo kada je pisalo 3 ili više ljudi. Ne pišite imena niti išta po čemu se vidi ko ste.', s.title, nq, mins),
      '#/survey?id=' || s.id);
  end loop;
  return s.id;
end $$;

create or replace function app.survey_results_core(sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.surveys; qs jsonb; total int; rs text[]; ds text[]; groups jsonb := '[]'; r record; g record; ids uuid[]; rest uuid[];
begin
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  qs := app.survey_qs(s);
  select count(*) into total from public.survey_answers where survey_id = sid;
  if app.survey_open(s) then
    return jsonb_build_object('open', true, 'answered', total, 'invited', s.invited, 'questions', qs, 'groups', '[]'::jsonb);
  end if;
  if total < 5 then
    return jsonb_build_object('open', false, 'answered', total, 'invited', s.invited, 'too_few', true, 'questions', qs, 'groups', '[]'::jsonb);
  end if;
  select array_agg(id) into ids from public.survey_answers where survey_id = sid;
  groups := groups || jsonb_build_object('level', 'all', 'n', total, 'scores', app.survey_scores(qs, ids));
  select app.survey_show(array_agg(k), array_agg(n), total) into rs
    from (select restaurant_id::text k, count(*)::int n from public.survey_answers where survey_id = sid group by 1) x;
  for r in select a.restaurant_id, max(rt.name) rname, count(*)::int n, array_agg(a.id) ids,
                  coalesce(jsonb_agg(a.comment order by md5(a.id::text)) filter (where a.comment is not null), '[]') cm
             from public.survey_answers a join public.restaurants rt on rt.id = a.restaurant_id
            where a.survey_id = sid and a.restaurant_id::text = any (coalesce(rs, '{}')) group by a.restaurant_id order by 2 loop
    groups := groups || jsonb_build_object('level', 'restaurant', 'restaurant_id', r.restaurant_id, 'name', r.rname, 'n', r.n,
      'scores', app.survey_scores(qs, r.ids), 'texts', app.survey_texts(qs, r.ids), 'comments', app.survey_min3(r.cm));
    select app.survey_show(array_agg(k), array_agg(n), r.n) into ds
      from (select coalesce(department_id::text, '-') k, count(*)::int n from public.survey_answers
            where survey_id = sid and restaurant_id = r.restaurant_id group by 1) x;
    if coalesce(array_length(ds, 1), 0) > 1 or (coalesce(array_length(ds, 1), 0) = 1 and
        r.n <> (select count(*) from public.survey_answers where survey_id = sid and restaurant_id = r.restaurant_id and coalesce(department_id::text, '-') = ds[1])) then
      for g in select a.department_id, max(dp.name) dname, max(dp.sort_order) so, count(*)::int n, array_agg(a.id) ids
                 from public.survey_answers a left join public.departments dp on dp.id = a.department_id
                where a.survey_id = sid and a.restaurant_id = r.restaurant_id and coalesce(a.department_id::text, '-') = any (ds)
                group by a.department_id order by 3, 2 loop
        groups := groups || jsonb_build_object('level', 'department', 'restaurant_id', r.restaurant_id, 'name', coalesce(g.dname, '-'), 'n', g.n,
          'scores', app.survey_scores(qs, g.ids));
      end loop;
    end if;
  end loop;
  select array_agg(id) into rest from public.survey_answers where survey_id = sid and not (restaurant_id::text = any (coalesce(rs, '{}')));
  if coalesce(array_length(rest, 1), 0) >= 5 then
    groups := groups || jsonb_build_object('level', 'restaurant', 'name', 'Other restaurants', 'n', array_length(rest, 1),
      'scores', app.survey_scores(qs, rest), 'texts', app.survey_texts(qs, rest),
      'comments', app.survey_min3(coalesce((select jsonb_agg(comment order by md5(id::text)) from public.survey_answers where id = any (rest) and comment is not null), '[]')));
  end if;
  return jsonb_build_object('open', false, 'answered', total, 'invited', s.invited, 'questions', qs, 'groups', groups);
end $$;
revoke all on function app.survey_results_core(uuid) from public, anon, authenticated;

-- C ---------------------------------------------------------------------------------------------------------
-- The preview makes the real change inside a block that is always rolled back, so it shows exactly what will
-- happen: what comes back, what stays cut (no leave left, or other leave booked), what is cut or cancelled.
-- If the change itself would be refused (group HR only, closed month), it falls back to the plain list.
drop function if exists public.last_day_preview(uuid, date);
create function public.last_day_preview(pid uuid, d date)
returns table (kind text, start_date date, end_date date, status text, action text, needs_reason boolean, hr_only boolean)
language plpgsql volatile security definer set search_path to 'public', 'pg_temp' as $$
declare p public.people; ran boolean := false; aft jsonb; cuts jsonb;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  begin
    perform set_config('app.last_day_reason', coalesce(nullif(current_setting('app.last_day_reason', true), ''), 'preview'), true);
    update public.people set end_date = d where id = pid;
    select coalesce(jsonb_object_agg(r.id::text, jsonb_build_object('e', r.end_date, 's', r.status)), '{}') into aft
      from public.requests r where r.person_id = pid and r.kind <> 'swap';
    select coalesce(jsonb_agg(to_jsonb(c)), '[]') into cuts from app.last_day_cuts c where c.person_id = pid;
    ran := true;
    raise exception 'dry run' using errcode = 'P0001';
  exception when others then
    null;  -- every change above is undone; aft, cuts and ran keep their values
  end;
  if p.end_date is not distinct from d then ran := false; end if;
  if not ran then
    return query
      with v as (
        select r.id, r.kind, r.start_date, coalesce(b.old_end, r.end_date) as end_date, coalesce(b.old_status, r.status) as status,
               coalesce(r.doctor_note, false) as dn, b.request_id is not null as restored
          from public.requests r left join app.last_day_restorable(pid) b on b.request_id = r.id
         where r.person_id = pid and r.kind <> 'swap')
      select v.kind, v.start_date, v.end_date, v.status,
             case when d is null or v.end_date <= d then 'back' when v.start_date > d then 'cancel' else 'cut' end,
             (d is not null and v.end_date > d and v.status = 'approved' and (v.kind = 'maternity' or (v.kind = 'sick' and v.dn))),
             (d is not null and v.end_date > d and v.status = 'approved' and v.kind = 'maternity')
        from v
       where v.status in ('approved', 'pending') and ((d is not null and v.end_date > d) or v.restored)
       order by v.start_date;
    return;
  end if;
  return query
    with c as (select (x->>'request_id')::uuid id, (x->>'old_end')::date old_end, x->>'old_status' old_status, x->>'new_status' new_status
                 from jsonb_array_elements(cuts) x),
    b as (select * from app.last_day_restorable(pid))
    -- cut or cancelled by the new last day (dates as they are just before the cut)
    select r.kind, r.start_date, c.old_end, c.old_status, case when c.new_status = 'cancelled' then 'cancel' else 'cut' end,
           (c.old_status = 'approved' and (r.kind = 'maternity' or (r.kind = 'sick' and coalesce(r.doctor_note, false)))),
           (c.old_status = 'approved' and r.kind = 'maternity')
      from c join public.requests r on r.id = c.id
    union all
    -- cut by the old last day: back as it was, or stays as it is
    select r.kind, r.start_date, b.old_end, b.old_status,
           case when (aft -> r.id::text ->> 'e')::date = b.old_end and aft -> r.id::text ->> 's' = b.old_status then 'back' else 'stays' end,
           false, false
      from b join public.requests r on r.id = b.request_id
     where not exists (select 1 from c where c.id = b.request_id)
    order by 2;
end $$;
revoke all on function public.last_day_preview(uuid, date) from public, anon;
grant execute on function public.last_day_preview(uuid, date) to authenticated;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 55 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
