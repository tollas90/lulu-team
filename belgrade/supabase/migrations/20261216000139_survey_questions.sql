-- Staff surveys, part 2 (Zsolt 17 Dec): a bank of standard hospitality engagement questions (EN + SR) to pick from,
-- plus the sender's own questions. Questions are frozen on the survey; answers are kept as {question: value}.
-- Types: scale (1 to 5, agree), nps (0 to 10, shown as eNPS = % 9-10 minus % 0-6), text (optional, like comments).
-- Older surveys keep their 5 fixed questions. Anonymity rules are unchanged (5 or more per shown group, after closing).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000139'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000139 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

alter table public.surveys add column if not exists questions jsonb;
alter table public.survey_answers add column if not exists ans jsonb;
alter table app.survey_inbox add column if not exists ans jsonb;
do $c$ declare c text; begin
  foreach c in array array['s_manager', 's_team', 's_workload', 's_training', 's_recommend'] loop
    execute format('alter table public.survey_answers alter column %I drop not null', c);
    execute format('alter table app.survey_inbox alter column %I drop not null', c);
  end loop;
end $c$;

-- the bank: theme, key, type, English, Serbian, picked by default
create or replace function app.survey_bank() returns jsonb language sql immutable as $$
  select '[
    {"theme":"Engagement","k":"proud","type":"scale","en":"I am proud to work here.","sr":"Ponosan/na sam što radim ovde.","on":true},
    {"theme":"Engagement","k":"stay","type":"scale","en":"I see myself still working here in a year.","sr":"Vidim sebe da i dalje radim ovde za godinu dana."},
    {"theme":"Engagement","k":"enps","type":"nps","en":"How likely are you to recommend this place to a friend as somewhere to work?","sr":"Koliko je verovatno da bi ovo mesto preporučio/la prijatelju kao posao?","on":true},
    {"theme":"Manager","k":"manager","type":"scale","en":"My manager supports me and treats me fairly.","sr":"Moj menadžer me podržava i fer se odnosi prema meni.","on":true},
    {"theme":"Manager","k":"feedback","type":"scale","en":"My manager tells me how I am doing and how to improve.","sr":"Moj menadžer mi kaže kako radim i kako da budem bolji/a."},
    {"theme":"Manager","k":"speakup","type":"scale","en":"I can raise a problem without worrying about what happens to me.","sr":"Mogu da ukažem na problem bez brige šta će mi se desiti.","on":true},
    {"theme":"Team","k":"team","type":"scale","en":"I enjoy working with my team.","sr":"Volim da radim sa svojim timom.","on":true},
    {"theme":"Team","k":"helpout","type":"scale","en":"Colleagues help each other when service gets busy.","sr":"Kolege pomažu jedni drugima kad je gužva."},
    {"theme":"The job","k":"clarity","type":"scale","en":"I know what is expected of me on every shift.","sr":"Znam šta se od mene očekuje u svakoj smeni.","on":true},
    {"theme":"The job","k":"tools","type":"scale","en":"I have the equipment and products I need to do my job well.","sr":"Imam opremu i namirnice koje su mi potrebne da dobro radim."},
    {"theme":"Hours and workload","k":"workload","type":"scale","en":"My workload and hours are manageable.","sr":"Obim posla i radno vreme su mi podnošljivi.","on":true},
    {"theme":"Hours and workload","k":"rota","type":"scale","en":"I get my rota in good time and it is fair.","sr":"Raspored dobijam na vreme i pravedan je."},
    {"theme":"Hours and workload","k":"breaks","type":"scale","en":"I get my breaks.","sr":"Dobijam svoje pauze."},
    {"theme":"Training and growth","k":"training","type":"scale","en":"I get the training I need to do my job well.","sr":"Dobijam obuku koja mi treba da dobro radim posao.","on":true},
    {"theme":"Training and growth","k":"grow","type":"scale","en":"I can learn and move up here.","sr":"Ovde mogu da učim i napredujem."},
    {"theme":"Recognition and pay","k":"recognition","type":"scale","en":"When I do good work, someone notices.","sr":"Kad dobro uradim posao, neko to primeti.","on":true},
    {"theme":"Recognition and pay","k":"paycorrect","type":"scale","en":"My pay is correct and on time.","sr":"Plata mi je tačna i stiže na vreme."},
    {"theme":"Recognition and pay","k":"payfair","type":"scale","en":"My pay is fair for the work I do.","sr":"Plata mi je pravedna za posao koji radim."},
    {"theme":"Wellbeing and respect","k":"safe","type":"scale","en":"I feel safe at work.","sr":"Osećam se bezbedno na poslu."},
    {"theme":"Wellbeing and respect","k":"respect","type":"scale","en":"Everyone here is treated with respect, whoever they are.","sr":"Ovde se prema svima odnosi s poštovanjem, ko god da su."},
    {"theme":"Wellbeing and respect","k":"informed","type":"scale","en":"I know what is going on in the restaurant.","sr":"Znam šta se dešava u restoranu."},
    {"theme":"Open questions","k":"better","type":"text","en":"What one thing would make your work better?","sr":"Koja jedna stvar bi ti poboljšala posao?","on":true},
    {"theme":"Open questions","k":"keep","type":"text","en":"What should we keep doing?","sr":"Šta treba da nastavimo da radimo?"}
  ]'::jsonb
$$;

-- the 5 questions of surveys sent before the bank
create or replace function app.survey_legacy() returns jsonb language sql immutable as $$
  select '[
    {"k":"manager","type":"scale","en":"My manager supports me and treats me fairly","sr":"Moj menadžer me podržava i fer se odnosi prema meni"},
    {"k":"team","type":"scale","en":"I enjoy working with my team","sr":"Volim da radim sa svojim timom"},
    {"k":"workload","type":"scale","en":"My workload and hours are manageable","sr":"Obim posla i radno vreme su mi podnošljivi"},
    {"k":"training","type":"scale","en":"I get the training I need to do my job well","sr":"Dobijam obuku koja mi treba da dobro radim posao"},
    {"k":"recommend","type":"scale","en":"I would recommend working here to a friend","sr":"Preporučio/la bih prijatelju da radi ovde"}
  ]'::jsonb
$$;

create or replace function app.survey_qs(s public.surveys) returns jsonb language sql immutable as $$
  select coalesce(s.questions, app.survey_legacy())
$$;

create or replace function app.survey_ans_of(a public.survey_answers) returns jsonb language sql immutable as $$
  select coalesce(a.ans, jsonb_build_object('manager', a.s_manager, 'team', a.s_team, 'workload', a.s_workload,
                                            'training', a.s_training, 'recommend', a.s_recommend))
$$;
revoke all on function app.survey_bank(), app.survey_legacy(), app.survey_qs(public.surveys), app.survey_ans_of(public.survey_answers) from public, anon;

create or replace function public.survey_bank() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can send a staff survey' using errcode = '42501'; end if;
  return app.survey_bank();
end $$;

-- turns the sender's pick into frozen questions: {"k": bank key} or {"en", "sr", "type"} for their own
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
      if length(en) < 5 or length(en) > 200 or length(coalesce(sr, '')) > 200 then
        raise exception 'Write each of your questions in 5 to 200 characters' using errcode = '22023';
      end if;
      out := out || jsonb_build_object('k', 'c' || n, 'type', t, 'en', en, 'sr', coalesce(sr, en), 'own', true);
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
      format('%s: %s questions, about %s minute(s). Your name is not saved with your answers; owners and HR see only totals of 5 or more people, after it closes.', s.title, nq, mins),
      'Kratka anonimna anketa',
      format('%s: %s pitanja, oko %s min. Tvoje ime se ne čuva uz odgovore; vlasnici i HR vide samo zbirne rezultate za 5 ili više ljudi, posle zatvaranja.', s.title, nq, mins),
      '#/survey?id=' || s.id);
  end loop;
  return s.id;
end $$;

-- the old 4-argument form sends the default questions
create or replace function public.create_survey(p_title text, rid uuid, did uuid, p_closes date) returns uuid
language sql security definer set search_path = public, pg_temp as $$
  select public.create_survey(p_title, rid, did, p_closes, null::jsonb)
$$;

drop function if exists public.my_surveys();
create function public.my_surveys() returns table (id uuid, title text, closes_on date, n_questions int)
language sql stable security definer set search_path = public, pg_temp as $$
  select s.id, s.title, s.closes_on, jsonb_array_length(app.survey_qs(s)) from public.surveys s
  where app.survey_open(s) and app.me() in (select * from app.survey_people(s))
    and not exists (select 1 from public.survey_done d where d.survey_id = s.id and d.person_id = app.me())
  order by s.closes_on, s.id
$$;

-- the questions, for whoever it was sent to (while open) or owners and group HR
create or replace function public.survey_form(sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.surveys;
begin
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  if not (app.is_group_hr() or (app.survey_open(s) and app.me() in (select * from app.survey_people(s)))) then
    raise exception 'This survey was not sent to you' using errcode = '42501';
  end if;
  return app.survey_qs(s);
end $$;

create or replace function public.answer_survey(sid uuid, a jsonb, p_comment text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; p public.people; c text := nullif(trim(coalesce(p_comment, '')), ''); q jsonb; v jsonb; clean jsonb := '{}'; t text;
begin
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  if not app.survey_open(s) then raise exception 'This survey has closed'; end if;
  select * into p from public.people where id = app.me();
  if p.id is null or p.id not in (select * from app.survey_people(s)) then raise exception 'This survey was not sent to you'; end if;
  if c is not null and length(c) > 600 then raise exception 'Keep the comment under 600 characters'; end if;
  for q in select * from jsonb_array_elements(app.survey_qs(s)) loop
    v := coalesce(a, '{}') -> (q->>'k');
    if q->>'type' = 'text' then
      t := nullif(trim(coalesce(v #>> '{}', '')), '');
      if t is not null then
        if length(t) > 600 then raise exception 'Keep the comment under 600 characters'; end if;
        clean := clean || jsonb_build_object(q->>'k', t);
      end if;
    else
      if v is null or jsonb_typeof(v) <> 'number' or (v #>> '{}')::numeric <> round((v #>> '{}')::numeric)
         or (v #>> '{}')::int < (case when q->>'type' = 'nps' then 0 else 1 end)
         or (v #>> '{}')::int > (case when q->>'type' = 'nps' then 10 else 5 end) then
        raise exception 'Answer every question that has numbers' using errcode = '23514';
      end if;
      clean := clean || jsonb_build_object(q->>'k', (v #>> '{}')::int);
    end if;
  end loop;
  begin
    insert into public.survey_done (survey_id, person_id) values (sid, p.id);
  exception when unique_violation then raise exception 'You have already answered this survey';
  end;
  insert into app.survey_inbox (survey_id, restaurant_id, department_id, ans, comment)
  values (sid, p.restaurant_id, p.department_id, clean, c);
  update public.notifications set read_at = now() where person_id = p.id and kind = 'survey' and ref = sid::text and read_at is null;
end $$;

create or replace function app.survey_flush() returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  -- answers of closed surveys move in one statement, in random order: no link to who answered or when
  with m as (delete from app.survey_inbox i using public.surveys s where s.id = i.survey_id and not app.survey_open(s) returning i.*)
  insert into public.survey_answers (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, ans, comment)
  select survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, ans, comment from m order by random();
end $$;
revoke all on function app.survey_flush() from public, anon, authenticated;

-- scores of a set of answers: scale = average 1-5, nps = eNPS (-100 to 100)
create or replace function app.survey_scores(qs jsonb, ids uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(k, sc), '{}') from (
    select q->>'k' k,
           case when q->>'type' = 'nps'
                then round(100.0 * (count(v) filter (where v >= 9) - count(v) filter (where v <= 6)) / nullif(count(v), 0))
                else round(avg(v), 1) end sc
      from jsonb_array_elements(qs) q
      left join lateral (select (app.survey_ans_of(a) ->> (q->>'k'))::numeric v from public.survey_answers a where a.id = any (ids)) x on true
     where q->>'type' in ('scale', 'nps')
     group by q) s
$$;
-- written answers of a set: per question, shuffled (comments included under "comment")
create or replace function app.survey_texts(qs jsonb, ids uuid[]) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(k, l), '{}') from (
    select q->>'k' k, jsonb_agg(app.survey_ans_of(a) ->> (q->>'k') order by md5(a.id::text || (q->>'k'))) l
      from jsonb_array_elements(qs) q, public.survey_answers a
     where q->>'type' = 'text' and a.id = any (ids) and nullif(app.survey_ans_of(a) ->> (q->>'k'), '') is not null
     group by q) s
$$;
revoke all on function app.survey_scores(jsonb, uuid[]), app.survey_texts(jsonb, uuid[]) from public, anon, authenticated;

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
      'scores', app.survey_scores(qs, r.ids), 'texts', app.survey_texts(qs, r.ids), 'comments', r.cm);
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
      'comments', coalesce((select jsonb_agg(comment order by md5(id::text)) from public.survey_answers where id = any (rest) and comment is not null), '[]'));
  end if;
  return jsonb_build_object('open', false, 'answered', total, 'invited', s.invited, 'questions', qs, 'groups', groups);
end $$;
revoke all on function app.survey_results_core(uuid) from public, anon, authenticated;

revoke all on function public.create_survey(text, uuid, uuid, date, jsonb), public.create_survey(text, uuid, uuid, date), public.my_surveys(),
  public.survey_form(uuid), public.survey_bank(), public.answer_survey(uuid, jsonb, text) from public, anon;
grant execute on function public.create_survey(text, uuid, uuid, date, jsonb), public.create_survey(text, uuid, uuid, date), public.my_surveys(),
  public.survey_form(uuid), public.survey_bank(), public.answer_survey(uuid, jsonb, text) to authenticated;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 54 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
