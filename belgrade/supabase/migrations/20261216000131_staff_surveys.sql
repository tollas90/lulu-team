-- Anonymous staff surveys (Zsolt, 17 Dec). Owners or group HR send a short survey to one restaurant, one
-- department or everyone, with a closing date. Staff answer from Today or My account.
-- A surveys, survey_answers (no person, no time: only restaurant and department), survey_done (who answered,
--   no link to the answer). Nothing is readable or writable directly: only through the functions below.
-- B create_survey: owners and group HR only; refused when fewer than 5 people would get it. Everyone it goes to
--   gets a notification.
-- C my_surveys / answer_survey: one answer per person, while open; head office and leavers are left out.
-- D survey_list / survey_results: owners and group HR only. Results show once the survey has closed, and only for
--   groups of 5 or more answers; a smaller group is merged so that no group of 1 to 4 can be worked out by
--   subtraction. Comments show per restaurant only, in a mixed order.
-- E close_survey: end it early.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000131'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000131 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
create table if not exists public.surveys (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(trim(title)) between 3 and 80),
  restaurant_id uuid references public.restaurants(id),
  department_id uuid references public.departments(id),
  closes_on date not null,
  created_by uuid references public.people(id),
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  invited int not null default 0
);
create table if not exists public.survey_answers (
  id uuid primary key default gen_random_uuid(),
  survey_id uuid not null references public.surveys(id) on delete cascade,
  restaurant_id uuid not null,
  department_id uuid,
  s_manager smallint not null check (s_manager between 1 and 5),
  s_team smallint not null check (s_team between 1 and 5),
  s_workload smallint not null check (s_workload between 1 and 5),
  s_training smallint not null check (s_training between 1 and 5),
  s_recommend smallint not null check (s_recommend between 1 and 5),
  comment text check (comment is null or length(comment) <= 600)
);
create table if not exists public.survey_done (
  survey_id uuid not null references public.surveys(id) on delete cascade,
  person_id uuid not null references public.people(id),
  primary key (survey_id, person_id)
);
alter table public.surveys enable row level security;
alter table public.survey_answers enable row level security;
alter table public.survey_done enable row level security;
alter table public.surveys force row level security;
alter table public.survey_answers force row level security;
alter table public.survey_done force row level security;
revoke all on public.surveys, public.survey_answers, public.survey_done from anon, authenticated;

-- Who a survey goes to: working now, not head office, not a system row, has a login.
create or replace function app.survey_people(s public.surveys) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.people p
  where p.user_id is not null and not p.is_system
    and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and (p.start_date is null or p.start_date <= (now() at time zone 'Europe/Belgrade')::date)
    and not app.is_head_office(p.restaurant_id)
    and (s.restaurant_id is null or p.restaurant_id = s.restaurant_id)
    and (s.department_id is null or p.department_id = s.department_id)
$$;
revoke all on function app.survey_people(public.surveys) from public, anon, authenticated;

create or replace function app.survey_open(s public.surveys) returns boolean language sql stable as $$
  select s.closed_at is null and s.closes_on >= (now() at time zone 'Europe/Belgrade')::date
$$;

-- B ---------------------------------------------------------------------------------------------------------
create or replace function public.create_survey(p_title text, rid uuid, did uuid, p_closes date) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; n int; pid uuid; d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can send a staff survey' using errcode = '42501'; end if;
  if p_title is null or length(trim(p_title)) < 3 or length(trim(p_title)) > 80 then raise exception 'Give the survey a short name (3 to 80 characters)'; end if;
  if p_closes is null or p_closes < d or p_closes > d + 60 then raise exception 'The closing date must be between today and 60 days from now'; end if;
  if rid is not null and app.is_head_office(rid) then raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there'; end if;
  if did is not null and not exists (select 1 from public.departments where id = did and restaurant_id = rid) then
    raise exception 'Pick the restaurant of that department';
  end if;
  s.restaurant_id := rid; s.department_id := did;
  select count(*) into n from app.survey_people(s);
  if n < 5 then raise exception 'Fewer than 5 people would get this survey, so the answers could not stay anonymous. Choose a bigger group'; end if;
  insert into public.surveys (title, restaurant_id, department_id, closes_on, created_by, invited)
  values (trim(p_title), rid, did, p_closes, app.me(), n) returning * into s;
  for pid in select * from app.survey_people(s) loop
    perform app.notify(pid, 'survey', s.id::text, 'A short anonymous survey', s.title || ': 5 questions, about 2 minutes. Nobody sees who answered what.',
      'Kratka anonimna anketa', s.title || ': 5 pitanja, oko 2 minuta. Niko ne vidi ko je šta odgovorio.', '#/survey?id=' || s.id);
  end loop;
  return s.id;
end $$;

-- C ---------------------------------------------------------------------------------------------------------
create or replace function public.my_surveys() returns table (id uuid, title text, closes_on date)
language sql stable security definer set search_path = public, pg_temp as $$
  select s.id, s.title, s.closes_on from public.surveys s
  where app.survey_open(s) and app.me() in (select * from app.survey_people(s))
    and not exists (select 1 from public.survey_done d where d.survey_id = s.id and d.person_id = app.me())
  order by s.closes_on, s.id
$$;

create or replace function public.answer_survey(sid uuid, a jsonb, p_comment text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.surveys; p public.people; c text := nullif(trim(coalesce(p_comment, '')), '');
begin
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  if not app.survey_open(s) then raise exception 'This survey has closed'; end if;
  select * into p from public.people where id = app.me();
  if p.id is null or p.id not in (select * from app.survey_people(s)) then raise exception 'This survey was not sent to you'; end if;
  if c is not null and length(c) > 600 then raise exception 'Keep the comment under 600 characters'; end if;
  begin
    insert into public.survey_done (survey_id, person_id) values (sid, p.id);
  exception when unique_violation then raise exception 'You have already answered this survey';
  end;
  insert into public.survey_answers (survey_id, restaurant_id, department_id, s_manager, s_team, s_workload, s_training, s_recommend, comment)
  values (sid, p.restaurant_id, p.department_id, (a->>'manager')::smallint, (a->>'team')::smallint, (a->>'workload')::smallint,
          (a->>'training')::smallint, (a->>'recommend')::smallint, c);
  update public.notifications set read_at = now() where person_id = p.id and kind = 'survey' and ref = sid::text and read_at is null;
exception when not_null_violation or check_violation or invalid_text_representation then
  raise exception 'Answer all five questions with 1 to 5';
end $$;

-- D ---------------------------------------------------------------------------------------------------------
-- Given group sizes, which groups can be shown: 5 or more each, and what is left over (total minus shown) is
-- either nothing or 5 or more, so no small group can be worked out by subtraction.
create or replace function app.survey_show(ks text[], ns int[], total int) returns text[]
language plpgsql immutable as $$
declare shown text[] := '{}'; sn int[] := '{}'; i int; rem int; lo int;
begin
  if total < 5 then return '{}'; end if;
  for i in 1 .. coalesce(array_length(ks, 1), 0) loop
    if ns[i] >= 5 then shown := shown || ks[i]; sn := sn || ns[i]; end if;
  end loop;
  loop
    rem := total - coalesce((select sum(x) from unnest(sn) x), 0);
    exit when rem = 0 or rem >= 5 or coalesce(array_length(shown, 1), 0) = 0;
    lo := (select o from unnest(sn) with ordinality u(x, o) order by x, o limit 1);
    shown := shown[1:lo-1] || shown[lo+1:]; sn := sn[1:lo-1] || sn[lo+1:];
  end loop;
  return shown;
end $$;

create or replace function public.survey_list() returns table (id uuid, title text, restaurant_id uuid, department_id uuid,
  closes_on date, closed boolean, invited int, answered int, created_at timestamptz)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can see staff surveys' using errcode = '42501'; end if;
  return query select s.id, s.title, s.restaurant_id, s.department_id, s.closes_on, not app.survey_open(s), s.invited,
    (select count(*)::int from public.survey_done d where d.survey_id = s.id), s.created_at
  from public.surveys s order by s.created_at desc limit 100;
end $$;

create or replace function public.survey_results(sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s public.surveys; total int; rs text[]; ds text[]; groups jsonb := '[]'; r record; rest_n int; sub_total int;
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can see staff surveys' using errcode = '42501'; end if;
  select * into s from public.surveys where id = sid;
  if not found then raise exception 'This survey is not there any more'; end if;
  select count(*) into total from public.survey_answers where survey_id = sid;
  if app.survey_open(s) then
    return jsonb_build_object('open', true, 'answered', total, 'invited', s.invited, 'groups', '[]'::jsonb);
  end if;
  if total < 5 then
    return jsonb_build_object('open', false, 'answered', total, 'invited', s.invited, 'too_few', true, 'groups', '[]'::jsonb);
  end if;
  -- everyone
  groups := groups || (select jsonb_build_object('level', 'all', 'n', count(*), 'manager', round(avg(s_manager), 1), 'team', round(avg(s_team), 1),
      'workload', round(avg(s_workload), 1), 'training', round(avg(s_training), 1), 'recommend', round(avg(s_recommend), 1))
    from public.survey_answers where survey_id = sid);
  -- restaurants
  select app.survey_show(array_agg(k), array_agg(n), total) into rs
    from (select restaurant_id::text k, count(*)::int n from public.survey_answers where survey_id = sid group by 1) x;
  for r in select a.restaurant_id, max(rt.name) rname, count(*) n, round(avg(s_manager), 1) m, round(avg(s_team), 1) t, round(avg(s_workload), 1) w,
      round(avg(s_training), 1) tr, round(avg(s_recommend), 1) rc,
      coalesce(jsonb_agg(a.comment order by md5(a.id::text)) filter (where a.comment is not null), '[]') cm
    from public.survey_answers a join public.restaurants rt on rt.id = a.restaurant_id
    where a.survey_id = sid and a.restaurant_id::text = any (rs) group by a.restaurant_id order by 2 loop
    groups := groups || jsonb_build_object('level', 'restaurant', 'restaurant_id', r.restaurant_id, 'name', r.rname, 'n', r.n, 'manager', r.m, 'team', r.t,
      'workload', r.w, 'training', r.tr, 'recommend', r.rc, 'comments', r.cm);
    -- departments inside this restaurant
    sub_total := r.n;
    select app.survey_show(array_agg(k), array_agg(n), sub_total) into ds
      from (select coalesce(department_id::text, '-') k, count(*)::int n from public.survey_answers
            where survey_id = sid and restaurant_id = r.restaurant_id group by 1) x;
    if coalesce(array_length(ds, 1), 0) > 1 or (coalesce(array_length(ds, 1), 0) = 1 and
        (select count(*) from public.survey_answers where survey_id = sid and restaurant_id = r.restaurant_id) <>
        (select count(*) from public.survey_answers where survey_id = sid and restaurant_id = r.restaurant_id and coalesce(department_id::text, '-') = ds[1])) then
      groups := groups || coalesce((select jsonb_agg(jsonb_build_object('level', 'department', 'restaurant_id', r.restaurant_id,
          'name', coalesce(dp.name, '-'), 'n', g.n, 'manager', g.m, 'team', g.t, 'workload', g.w, 'training', g.tr, 'recommend', g.rc) order by dp.sort_order, dp.name)
        from (select department_id, count(*) n, round(avg(s_manager), 1) m, round(avg(s_team), 1) t, round(avg(s_workload), 1) w,
                round(avg(s_training), 1) tr, round(avg(s_recommend), 1) rc
              from public.survey_answers where survey_id = sid and restaurant_id = r.restaurant_id
                and coalesce(department_id::text, '-') = any (ds) group by department_id) g
        left join public.departments dp on dp.id = g.department_id), '[]');
    end if;
  end loop;
  -- the rest of the restaurants, together (always 0 or 5+ by survey_show)
  select count(*) into rest_n from public.survey_answers where survey_id = sid and not (restaurant_id::text = any (coalesce(rs, '{}')));
  if rest_n >= 5 then
    groups := groups || (select jsonb_build_object('level', 'restaurant', 'name', 'Other restaurants', 'n', count(*), 'manager', round(avg(s_manager), 1),
        'team', round(avg(s_team), 1), 'workload', round(avg(s_workload), 1), 'training', round(avg(s_training), 1), 'recommend', round(avg(s_recommend), 1),
        'comments', coalesce(jsonb_agg(comment order by md5(id::text)) filter (where comment is not null), '[]'))
      from public.survey_answers where survey_id = sid and not (restaurant_id::text = any (coalesce(rs, '{}'))));
  end if;
  return jsonb_build_object('open', false, 'answered', total, 'invited', s.invited, 'groups', groups);
end $$;

-- E ---------------------------------------------------------------------------------------------------------
create or replace function public.close_survey(sid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not app.is_group_hr() then raise exception 'Only owners and group HR can see staff surveys' using errcode = '42501'; end if;
  update public.surveys set closed_at = now() where id = sid and closed_at is null;
  update public.notifications set read_at = now() where kind = 'survey' and ref = sid::text and read_at is null;
end $$;

revoke all on function public.create_survey(text, uuid, uuid, date), public.my_surveys(), public.answer_survey(uuid, jsonb, text),
  public.survey_list(), public.survey_results(uuid), public.close_survey(uuid) from public, anon;
grant execute on function public.create_survey(text, uuid, uuid, date), public.my_surveys(), public.answer_survey(uuid, jsonb, text),
  public.survey_list(), public.survey_results(uuid), public.close_survey(uuid) to authenticated;

create or replace function public.app_min_version() returns int language sql immutable as $$ select 46 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
