-- Step 5, Recognition (owner-decided 22 Dec: full scope, one points balance): XP and 8 levels, badges, loyalty, thanks,
-- team wall, team challenges, Lafayette Cup, points and rewards, career steps, My journey.
-- Fairness, built in: XP is only ever added (never negative); only learning, skills, thanks, team goals, loyalty and
-- manager shout-outs earn it, never hours, attendance, sales or upselling; leave and sickness take nothing away;
-- people see only their own progress; rankings are only for teams and restaurants and never show the bottom; nothing
-- promotes anyone by itself.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000184'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000184 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.xp_ledger') is not null then
    raise exception 'Migration 20261216000184 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- tables. No direct reading or writing: everything goes through the functions below. ------------------------------------------
create table public.recog_settings (
  id boolean primary key default true check (id),
  levels int[] not null default '{0,100,300,600,1000,1600,2500,4000}',
  points_per_xp numeric(4,2) not null default 1 check (points_per_xp between 0 and 10));
insert into public.recog_settings default values;

create table public.recog_budgets (
  restaurant_id uuid primary key references public.restaurants(id) on delete cascade,
  budget_rsd numeric(12,2) not null default 0 check (budget_rsd >= 0));

create table public.xp_ledger (
  id bigint generated always as identity primary key,
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid references public.restaurants(id) on delete set null,
  source text not null check (source in ('sop', 'check', 'skill', 'path', 'thanks', 'challenge', 'loyalty', 'shout')),
  ref text not null check (length(ref) <= 100),
  xp int not null check (xp > 0),
  at timestamptz not null default now(),
  unique (person_id, source, ref));
create index xp_ledger_rest on public.xp_ledger (restaurant_id, at);

-- one points balance: earned with XP, spent in the rewards shop, given back when a request is refused
create table public.points_ledger (
  id bigint generated always as identity primary key,
  person_id uuid not null references public.people(id) on delete cascade,
  kind text not null check (kind in ('earn', 'spend', 'refund')),
  amount int not null,
  xp_id bigint unique references public.xp_ledger(id) on delete cascade,
  request_id uuid,
  at timestamptz not null default now(),
  check (case when kind = 'spend' then amount < 0 else amount > 0 end));
create index points_ledger_person on public.points_ledger (person_id);
create unique index points_ledger_request on public.points_ledger (request_id, kind) where request_id is not null;

create table public.recog_badges (
  key text primary key,
  name text not null, name_sr text not null,
  descr text not null, descr_sr text not null,
  tier text not null check (tier in ('bronze', 'silver', 'gold', 'platinum')),
  emblem text not null,
  metric text not null,
  need int not null check (need > 0),
  sort int not null);
insert into public.recog_badges (key, name, name_sr, descr, descr_sr, tier, emblem, metric, need, sort) values
 ('first_sop', 'First SOP', 'Prvi SOP', 'Read your first procedure', 'Pročitana prva procedura', 'bronze', 'book', 'sop', 1, 1),
 ('path', 'Path complete', 'Završen put', 'Completed the path for your position', 'Završen put za tvoju poziciju', 'gold', 'flag', 'path', 1, 2),
 ('skills5', 'Five skills', 'Pet veština', '5 practical skills verified', '5 potvrđenih praktičnih veština', 'silver', 'hand', 'skill', 5, 3),
 ('mentor', 'Mentor', 'Mentor', 'Signed off 5 check-offs as a lead', '5 praktičnih provera koje je potvrdio kao vođa', 'gold', 'two', 'mentor', 5, 4),
 ('giver', 'Thank-you giver', 'Zna da kaže hvala', 'Gave 10 thanks', '10 upućenih zahvalnica', 'silver', 'heart', 'given', 10, 5),
 ('team', 'Team player', 'Timski igrač', 'Took part in 3 completed team challenges', 'Učešće u 3 završena timska izazova', 'silver', 'ring', 'challenge', 3, 6),
 ('allergen', 'Allergen champion', 'Šampion za alergene', 'Passed the allergen check and verified the allergen skill', 'Položena provera o alergenima i potvrđena veština', 'gold', 'leaf', 'allergen', 2, 7),
 ('loyal_m3', 'First three months', 'Prva tri meseca', '3 months with us', '3 meseca sa nama', 'bronze', 'star', 'm3', 1, 8),
 ('loyal_y1', 'One year', 'Godina dana', '1 year with us', '1 godina sa nama', 'bronze', 'star', 'y1', 1, 9),
 ('loyal_y3', 'Three years', 'Tri godine', '3 years with us', '3 godine sa nama', 'silver', 'star', 'y3', 1, 10),
 ('loyal_y5', 'Five years', 'Pet godina', '5 years with us', '5 godina sa nama', 'gold', 'star', 'y5', 1, 11),
 ('loyal_y10', 'Ten years', 'Deset godina', '10 years with us', '10 godina sa nama', 'platinum', 'star', 'y10', 1, 12);

create table public.person_badges (
  person_id uuid not null references public.people(id) on delete cascade,
  badge_key text not null references public.recog_badges(key) on delete cascade,
  quiet boolean not null default false,   -- given when recognition started: not announced on the wall
  at timestamptz not null default now(),
  primary key (person_id, badge_key));

create table public.level_events (
  person_id uuid not null references public.people(id) on delete cascade,
  level int not null check (level between 2 and 8),
  quiet boolean not null default false,
  at timestamptz not null default now(),
  primary key (person_id, level));

create table public.thanks (
  id uuid primary key default gen_random_uuid(),
  from_id uuid not null references public.people(id) on delete cascade,
  to_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid references public.restaurants(id) on delete set null,
  message text not null check (length(btrim(message)) between 2 and 200),
  tag text check (tag in ('hospitality', 'teamwork', 'care', 'excellence')),
  at timestamptz not null default now(),
  seen_at timestamptz,
  on_wall boolean not null default false,   -- only the receiver turns this on
  wall_at timestamptz,
  hidden_by uuid references public.people(id) on delete set null,
  hidden_at timestamptz,
  hidden_reason text check (length(hidden_reason) <= 300),
  check (from_id <> to_id));
create index thanks_to on public.thanks (to_id, at desc);
create index thanks_from on public.thanks (from_id, at desc);

create table public.shouts (
  id uuid primary key default gen_random_uuid(),
  person_id uuid not null references public.people(id) on delete cascade,
  by_id uuid references public.people(id) on delete set null,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  reason text not null check (length(btrim(reason)) between 5 and 300),
  at timestamptz not null default now());
create index shouts_by on public.shouts (by_id, at desc);

create table public.recog_prefs (
  person_id uuid primary key references public.people(id) on delete cascade,
  wall_off boolean not null default false);

create table public.challenges (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  department_id uuid references public.departments(id) on delete cascade,
  title text not null check (length(btrim(title)) between 3 and 120),
  goal text not null check (goal in ('check_all', 'sop_all', 'thanks', 'audit_clean')),
  ref uuid,
  target int check (target between 3 and 500),
  starts_on date not null,
  ends_on date not null,
  status text not null default 'active' check (status in ('active', 'won', 'ended', 'cancelled')),
  done_at timestamptz,
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  check (ends_on >= starts_on));

create table public.rewards (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(btrim(title)) between 2 and 100),
  title_sr text check (length(title_sr) <= 100),
  photo_path text check (length(photo_path) <= 200),
  cost_points int not null check (cost_points between 1 and 1000000),
  cost_rsd numeric(12,2) not null default 0 check (cost_rsd >= 0),
  stock int check (stock >= 0),             -- null: no limit
  restaurant_ids uuid[],                    -- null: every restaurant
  by_group boolean not null default false,  -- a group reward: group HR approves
  active boolean not null default true,
  created_at timestamptz not null default now(),
  check (restaurant_ids is null or cardinality(restaurant_ids) >= 1));

create table public.reward_requests (
  id uuid primary key default gen_random_uuid(),
  reward_id uuid not null references public.rewards(id) on delete restrict,
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  points int not null check (points > 0),
  cost_rsd numeric(12,2) not null,
  month date not null,
  status text not null default 'requested' check (status in ('requested', 'approved', 'handed', 'received', 'declined', 'cancelled')),
  note text check (length(note) <= 300),
  at timestamptz not null default now(),
  decided_by uuid references public.people(id) on delete set null,
  decided_at timestamptz,
  handed_by uuid references public.people(id) on delete set null,
  handed_at timestamptz,
  confirmed_at timestamptz);
create index reward_requests_rest on public.reward_requests (restaurant_id, month);
create index reward_requests_person on public.reward_requests (person_id, at desc);

create table public.career_steps (
  id uuid primary key default gen_random_uuid(),
  from_position text not null check (length(btrim(from_position)) between 1 and 60),
  to_position text not null check (length(btrim(to_position)) between 1 and 60),
  sort int not null default 0);
create unique index career_steps_once on public.career_steps (lower(btrim(from_position)), lower(btrim(to_position)));
insert into public.career_steps (from_position, to_position, sort) values
 ('Commis', 'Chef de partie', 1), ('Chef de partie', 'Sous chef', 2),
 ('Waiter', 'Head waiter', 3), ('Head waiter', 'Shift lead', 4), ('Shift lead', 'Assistant manager', 5);

create table public.career_interests (
  person_id uuid not null references public.people(id) on delete cascade,
  step_id uuid not null references public.career_steps(id) on delete cascade,
  at timestamptz not null default now(),
  primary key (person_id, step_id));

create table public.cup_results (
  quarter date primary key,   -- its first day
  data jsonb not null,
  at timestamptz not null default now());

do $$ declare t text; begin
  foreach t in array array['recog_settings', 'recog_budgets', 'xp_ledger', 'points_ledger', 'recog_badges', 'person_badges', 'level_events', 'thanks', 'shouts',
      'recog_prefs', 'challenges', 'rewards', 'reward_requests', 'career_steps', 'career_interests', 'cup_results'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- the ledgers are append-only: what was given is not changed (a transfer only moves it to the new record)
create function app.ledger_keep() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if (to_jsonb(new) - 'person_id' - 'restaurant_id' - 'xp_id') is distinct from (to_jsonb(old) - 'person_id' - 'restaurant_id' - 'xp_id') then
    raise exception 'The ledger is append-only' using errcode = '23514';
  end if;
  return new;
end $$;
create trigger xp_keep before update on public.xp_ledger for each row execute function app.ledger_keep();
create trigger points_keep before update on public.points_ledger for each row execute function app.ledger_keep();

-- helpers --------------------------------------------------------------------------------------------------------------------
create function app.rc_week(t timestamptz) returns date language sql immutable as
$$ select date_trunc('week', t at time zone 'Europe/Belgrade')::date $$;

create function app.rc_live(p public.people) returns boolean language sql stable as
$$ select not p.is_system and (p.end_date is null or p.end_date >= app.task_today()) $$;

-- on approved leave or sickness that day
create function app.rc_absent(pid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and d between q.start_date and q.end_date)
$$;

create function app.rc_level(xp int) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select greatest(1, (select count(*)::int from public.recog_settings s, unnest(s.levels) x where x <= xp))
$$;

create function app.rc_xp(pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(sum(xp), 0)::int from public.xp_ledger where person_id = pid $$;

create function app.rc_balance(pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(sum(amount), 0)::int from public.points_ledger where person_id = pid $$;

create function app.rc_quiet() returns boolean language sql stable as
$$ select coalesce(current_setting('app.recog_quiet', true), '') = '1' $$;

create function app.badge_give(pid uuid, k text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare b public.recog_badges;
begin
  insert into public.person_badges (person_id, badge_key, quiet) values (pid, k, app.rc_quiet()) on conflict do nothing;
  if not found or app.rc_quiet() then return; end if;
  select * into b from public.recog_badges where key = k;
  perform app.notify(pid, 'badge', k, 'A new badge for you', b.name, 'Nova značka za tebe', b.name_sr, '#/journey');
end $$;

create function app.badges_check(pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare b record; n int;
begin
  if not exists (select 1 from public.people p where p.id = pid and app.rc_live(p)) then return; end if;
  for b in select * from public.recog_badges x where not exists (select 1 from public.person_badges y where y.person_id = pid and y.badge_key = x.key) loop
    n := case
      when b.metric in ('sop', 'path', 'skill', 'challenge') then (select count(*) from public.xp_ledger where person_id = pid and source = b.metric)
      when b.metric in ('m3', 'y1', 'y3', 'y5', 'y10') then (select count(*) from public.xp_ledger where person_id = pid and source = 'loyalty' and ref = b.metric)
      when b.metric = 'mentor' then (select count(*) from public.skill_checks where by_id = pid and result = 'competent' and confirmed_at is not null)
      when b.metric = 'given' then (select count(*) from public.thanks where from_id = pid)
      when b.metric = 'allergen' then
          (exists (select 1 from public.xp_ledger l join public.checks c on c.id::text = l.ref where l.person_id = pid and l.source = 'check'
                    and (c.title || ' ' || coalesce(c.title_sr, '')) ~* '(allerg|alergen)'))::int
        + (exists (select 1 from public.xp_ledger l join public.skills k on k.id::text = l.ref where l.person_id = pid and l.source = 'skill'
                    and (k.title || ' ' || coalesce(k.title_sr, '')) ~* '(allerg|alergen)'))::int
      else 0 end;
    if n >= b.need then perform app.badge_give(pid, b.key); end if;
  end loop;
end $$;

-- the one way XP is given: once for each source and reference, and the same points with it
create function app.xp_give(pid uuid, src text, k text, amount int, at_ timestamptz default now()) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people; lid bigint; before int; lv int; rate numeric;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not app.rc_live(p) or coalesce(amount, 0) <= 0 then return false; end if;
  perform pg_advisory_xact_lock(hashtext('xp:' || pid));
  before := app.rc_level(app.rc_xp(pid));
  insert into public.xp_ledger (person_id, restaurant_id, source, ref, xp, at) values (pid, p.restaurant_id, src, k, amount, coalesce(at_, now()))
  on conflict (person_id, source, ref) do nothing returning id into lid;
  if lid is null then return false; end if;
  select points_per_xp into rate from public.recog_settings;
  if round(amount * rate) > 0 then
    insert into public.points_ledger (person_id, kind, amount, xp_id) values (pid, 'earn', round(amount * rate), lid);
  end if;
  for lv in before + 1 .. app.rc_level(app.rc_xp(pid)) loop
    insert into public.level_events (person_id, level, quiet) values (pid, lv, app.rc_quiet()) on conflict do nothing;
  end loop;
  perform app.badges_check(pid);
  return true;
end $$;

-- a path is completed when every item of the position's path is done
create function app.path_xp(pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people;
begin
  select * into p from public.people where id = pid;
  if p.job_title is null or not exists (select 1 from app.path_items(pid))
     or exists (select 1 from app.path_items(pid) i where not app.item_done(i.t, i.id, pid)) then return; end if;
  perform app.xp_give(pid, 'path', left(lower(btrim(p.job_title)), 60), 150);
end $$;

-- team challenges ------------------------------------------------------------------------------------------------------------
create function app.challenge_team(c public.challenges) returns setof uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id from public.people p where p.restaurant_id = c.restaurant_id and app.rc_live(p)
     and (p.start_date is null or p.start_date <= app.task_today()) and (c.department_id is null or p.department_id = c.department_id)
$$;

-- done, of how many, and who took part. Whoever is on leave or sick and has not done it does not hold the team back.
create function app.challenge_state(c public.challenges, out done int, out total int, out failed boolean, out took uuid[])
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  failed := false;
  if c.goal in ('check_all', 'sop_all') then
    select coalesce(array_agg(t.id) filter (where t.ok), '{}'), count(*) filter (where t.ok), count(*) filter (where t.ok or not app.rc_absent(t.id, app.task_today()))
      into took, done, total
      from (select x as id, case when c.goal = 'check_all' then app.check_passed(c.ref, x) else app.sop_state(c.ref, x) = 'read' end as ok
              from app.challenge_team(c) x) t;
  elsif c.goal = 'thanks' then
    select coalesce(array_agg(distinct h.from_id), '{}'), count(*) into took, done from public.thanks h
     where h.from_id in (select app.challenge_team(c)) and (h.at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on;
    total := c.target; done := least(done, total);
  else   -- no failed critical audit item, with at least one audit, judged when the time is over
    failed := exists (select 1 from public.form_entries e where e.restaurant_id = c.restaurant_id and e.kind = 'audit' and e.status = 'done'
        and e.voided_at is null and e.crit_fail and (e.filled_at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on);
    total := c.ends_on - c.starts_on + 1;
    done := least(total, greatest(0, app.task_today() - c.starts_on));
    select coalesce(array_agg(x), '{}') into took from app.challenge_team(c) x;
  end if;
end $$;

create function app.challenge_eval(cid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.challenges; s record; t date := app.task_today(); won boolean := false; pid uuid;
begin
  select * into c from public.challenges where id = cid for update;
  if c.id is null or c.status <> 'active' or t < c.starts_on then return; end if;
  s := app.challenge_state(c);
  if c.goal = 'audit_clean' then
    won := t > c.ends_on and not s.failed and exists (select 1 from public.form_entries e where e.restaurant_id = c.restaurant_id and e.kind = 'audit'
        and e.status = 'done' and e.voided_at is null and (e.filled_at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on);
  else
    won := t <= c.ends_on and s.total > 0 and s.done >= s.total;
  end if;
  if won then
    update public.challenges set status = 'won', done_at = now() where id = cid;
    foreach pid in array s.took loop
      perform app.xp_give(pid, 'challenge', cid::text, 30);
      perform app.notify(pid, 'challenge', cid::text, 'Your team did it', c.title, 'Tvoj tim je uspeo', c.title, '#/journey');
    end loop;
  elsif t > c.ends_on then
    update public.challenges set status = 'ended' where id = cid;
  end if;
end $$;

create function app.challenges_eval(rid uuid default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record;
begin
  for r in select id from public.challenges where status = 'active' and (rid is null or restaurant_id = rid) order by id loop
    perform app.challenge_eval(r.id);
  end loop;
end $$;

-- XP from the Academy (182, 183): first read of a procedure, first pass of a check, first time a skill is verified -------------
create function app.recog_on_read() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.xp_give(new.person_id, 'sop', new.sop_id::text, 10);
  perform app.path_xp(new.person_id);
  perform app.challenges_eval((select restaurant_id from public.people where id = new.person_id));
  return null;
end $$;
create trigger zz_recog_read after insert on public.sop_reads for each row execute function app.recog_on_read();

create function app.recog_on_check() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not new.passed then return null; end if;
  perform app.xp_give(new.person_id, 'check', new.check_id::text, 20);
  perform app.path_xp(new.person_id);
  perform app.challenges_eval((select restaurant_id from public.people where id = new.person_id));
  return null;
end $$;
create trigger zz_recog_check after insert on public.check_results for each row execute function app.recog_on_check();

create function app.recog_on_skill() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.result <> 'competent' or new.confirmed_at is null or old.confirmed_at is not null then return null; end if;
  perform app.xp_give(new.person_id, 'skill', new.skill_id::text, 50);
  perform app.path_xp(new.person_id);
  if new.by_id is not null then perform app.badges_check(new.by_id); end if;
  return null;
end $$;
create trigger zz_recog_skill after update of confirmed_at on public.skill_checks for each row execute function app.recog_on_skill();

-- a transfer or a rehire makes a new record: the journey goes with the person
create function app.recog_follow() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.previous_id is null or (tg_op = 'UPDATE' and new.previous_id is not distinct from old.previous_id) then return null; end if;
  update public.xp_ledger set person_id = new.id where person_id = new.previous_id;
  update public.points_ledger set person_id = new.id where person_id = new.previous_id;
  update public.person_badges set person_id = new.id where person_id = new.previous_id;
  update public.level_events set person_id = new.id where person_id = new.previous_id;
  update public.thanks set to_id = new.id where to_id = new.previous_id;
  update public.thanks set from_id = new.id where from_id = new.previous_id;
  update public.shouts set person_id = new.id where person_id = new.previous_id;
  update public.recog_prefs set person_id = new.id where person_id = new.previous_id;
  update public.reward_requests set person_id = new.id where person_id = new.previous_id;
  update public.career_interests set person_id = new.id where person_id = new.previous_id;
  return null;
end $$;
create trigger zz_recog_follow after insert or update of previous_id on public.people for each row execute function app.recog_follow();

-- loyalty --------------------------------------------------------------------------------------------------------------------
create function app.loyalty_dates(pid uuid default null) returns table (person_id uuid, restaurant_id uuid, k text, day date, xp int)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.restaurant_id, m.k, (coalesce(p.service_from, p.start_date) + m.i)::date, m.xp
    from public.people p cross join (values ('m3', interval '3 months', 50), ('y1', interval '1 year', 100), ('y3', interval '3 years', 200),
         ('y5', interval '5 years', 300), ('y10', interval '10 years', 500)) m(k, i, xp)
   where (pid is null or p.id = pid) and app.rc_live(p) and coalesce(p.service_from, p.start_date) is not null
     and (p.start_date is null or p.start_date <= app.task_today())
$$;

create function app.loyalty_award() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record; n int := 0;
begin
  for x in select d.* from app.loyalty_dates() d where d.day <= app.task_today()
      and not exists (select 1 from public.xp_ledger l where l.person_id = d.person_id and l.source = 'loyalty' and l.ref = d.k) order by d.person_id, d.day loop
    if app.xp_give(x.person_id, 'loyalty', x.k, x.xp, case when app.rc_quiet() then x.day::timestamptz else now() end) then n := n + 1; end if;
  end loop;
  return n;
end $$;

-- say thanks -----------------------------------------------------------------------------------------------------------------
-- the same restaurant, or a shift together in the last 30 days
create function app.may_thank(me_ uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select me_ <> pid and exists (select 1 from public.people a, public.people b where a.id = me_ and b.id = pid and app.rc_live(a) and app.rc_live(b)
     and (app.works_at(me_, b.restaurant_id) or app.works_at(pid, a.restaurant_id)
       or exists (select 1 from public.shifts x join public.shifts y on y.restaurant_id = x.restaurant_id and y.work_date = x.work_date and y.kind = 'work'
                   where x.person_id = me_ and y.person_id = pid and x.kind = 'work' and x.work_date between app.task_today() - 30 and app.task_today())))
$$;

create function public.thanks_options() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); mine uuid;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  select restaurant_id into mine from public.people where id = me_;
  return jsonb_build_object(
    'left', greatest(0, 3 - (select count(*) from public.thanks where from_id = me_ and app.rc_week(at) = app.rc_week(now())))::int,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'restaurant', r.name,
          'later', exists (select 1 from public.thanks h where h.from_id = p.id and h.to_id = me_ and h.at > now() - interval '7 days'))
          order by p.restaurant_id is distinct from mine, p.full_name, p.id), '[]'::jsonb)
        from public.people p join public.restaurants r on r.id = p.restaurant_id
       where app.may_thank(me_, p.id)));
end $$;

create function public.give_thanks(p_to uuid, p_message text, p_tag text default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); msg text := btrim(coalesce(p_message, '')); tid uuid; rid uuid;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if p_to = me_ then raise exception 'Thank a colleague, not yourself' using errcode = '22023'; end if;
  if not app.may_thank(me_, p_to) then raise exception 'You can thank someone from your restaurant, or who worked with you in the last 30 days' using errcode = '42501'; end if;
  if length(msg) < 2 or length(msg) > 200 then raise exception 'Write a few words, up to 200 characters' using errcode = '22023'; end if;
  if p_tag is not null and p_tag not in ('hospitality', 'teamwork', 'care', 'excellence') then raise exception 'Choose a value from the list' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('thanks:' || me_));
  if (select count(*) from public.thanks where from_id = me_ and app.rc_week(at) = app.rc_week(now())) >= 3 then
    raise exception 'You have given 3 thanks this week. New ones from Monday' using errcode = '22023';
  end if;
  if exists (select 1 from public.thanks where from_id = p_to and to_id = me_ and at > now() - interval '7 days') then
    raise exception 'They thanked you this week. You can thank them back after 7 days' using errcode = '22023';
  end if;
  select restaurant_id into rid from public.people where id = p_to;
  insert into public.thanks (from_id, to_id, restaurant_id, message, tag) values (me_, p_to, rid, msg, p_tag) returning id into tid;
  if (select count(*) from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and app.rc_week(h.at) = app.rc_week(now())) < 3 then
    perform app.xp_give(p_to, 'thanks', tid::text, 15);
  end if;
  perform app.badges_check(me_);
  perform app.challenges_eval((select restaurant_id from public.people where id = me_));
  -- nothing personal on a lock screen
  perform app.notify(p_to, 'thanks', tid::text, 'Someone thanked you', 'Open My journey to read it.', 'Stigla ti je zahvalnica', 'Otvori Moj put da je pročitaš.', '#/journey');
  return tid;
end $$;

create function public.set_thanks_wall(p_id uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.thanks set on_wall = coalesce(p_on, false), wall_at = case when p_on then now() end where id = p_id and to_id = app.me();
  if not found then raise exception 'Only the person who was thanked chooses this' using errcode = '42501'; end if;
end $$;

create function public.set_wall_pref(p_off boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  insert into public.recog_prefs (person_id, wall_off) values (app.me(), coalesce(p_off, false))
  on conflict (person_id) do update set wall_off = excluded.wall_off;
end $$;

create function public.hide_wall_post(p_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare h public.thanks; why text := btrim(coalesce(p_reason, ''));
begin
  select * into h from public.thanks where id = p_id for update;
  if h.id is null or app.me() is null or not (app.ac_group() or app.manages(h.restaurant_id)) then
    raise exception 'Only a manager of this restaurant can hide a post' using errcode = '42501';
  end if;
  if length(why) < 3 then raise exception 'Write the reason in a few words' using errcode = '22023'; end if;
  update public.thanks set hidden_by = app.me(), hidden_at = now(), hidden_reason = left(why, 300) where id = p_id;
end $$;

-- shout-out: a manager's thank-you with a reason, 2 per manager per week at each restaurant ------------------------------------
create function public.shout_options(p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or not (app.manages(p_rid) or app.is_gm(p_rid)) then raise exception 'Only a manager gives a shout-out' using errcode = '42501'; end if;
  return jsonb_build_object(
    'left', greatest(0, 2 - (select count(*) from public.shouts where by_id = app.me() and restaurant_id = p_rid and app.rc_week(at) = app.rc_week(now())))::int,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title) order by p.full_name, p.id), '[]'::jsonb)
        from public.people p where p.restaurant_id = p_rid and app.rc_live(p) and p.id <> app.me()),
    'given', (select coalesce(jsonb_agg(jsonb_build_object('name', p.full_name, 'reason', s.reason, 'at', s.at, 'by', b.full_name) order by s.at desc), '[]'::jsonb)
        from (select * from public.shouts where restaurant_id = p_rid order by at desc limit 20) s join public.people p on p.id = s.person_id left join public.people b on b.id = s.by_id));
end $$;

create function public.shout_out(p_person uuid, p_reason text) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people; why text := btrim(coalesce(p_reason, '')); sid uuid;
begin
  select * into p from public.people where id = p_person;
  if me_ is null or p.id is null or not app.rc_live(p) or not (app.manages(p.restaurant_id) or app.is_gm(p.restaurant_id)) then
    raise exception 'Only a manager gives a shout-out' using errcode = '42501';
  end if;
  if p_person = me_ then raise exception 'Thank a colleague, not yourself' using errcode = '22023'; end if;
  if length(why) < 5 or length(why) > 300 then raise exception 'Say why, in 5 to 300 characters' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('shout:' || me_));
  if (select count(*) from public.shouts where by_id = me_ and restaurant_id = p.restaurant_id and app.rc_week(at) = app.rc_week(now())) >= 2 then
    raise exception 'You have given 2 shout-outs this week. New ones from Monday' using errcode = '22023';
  end if;
  insert into public.shouts (person_id, by_id, restaurant_id, reason) values (p_person, me_, p.restaurant_id, why) returning id into sid;
  perform app.xp_give(p_person, 'shout', sid::text, 25);
  perform app.notify(p_person, 'shout', sid::text, 'A shout-out for you', 'Open My journey to read it.', 'Pohvala za tebe', 'Otvori Moj put da je pročitaš.', '#/journey');
  return sid;
end $$;

-- team wall: what people chose to show, badges and levels (unless they opted out), challenge wins. No numbers about anyone.
create function public.team_wall(p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me();
begin
  if me_ is null or not (app.ac_group() or app.manages(p_rid) or app.is_member(p_rid) or app.works_at(me_, p_rid)) then
    raise exception 'Your access does not cover this restaurant' using errcode = '42501';
  end if;
  return jsonb_build_object('can_hide', app.ac_group() or app.manages(p_rid),
    'posts', (with who as (select p.id, p.full_name from public.people p left join public.recog_prefs f on f.person_id = p.id
            where p.restaurant_id = p_rid and app.rc_live(p) and not coalesce(f.wall_off, false)),
        x as (
          select 'thanks' as kind, h.wall_at as at, jsonb_build_object('id', h.id, 'name', w.full_name, 'from', f.full_name, 'message', h.message, 'tag', h.tag) as d
            from public.thanks h join who w on w.id = h.to_id join public.people f on f.id = h.from_id where h.on_wall and h.hidden_at is null
          union all select 'badge', b.at, jsonb_build_object('name', w.full_name, 'title', g.name, 'title_sr', g.name_sr, 'tier', g.tier, 'emblem', g.emblem)
            from public.person_badges b join who w on w.id = b.person_id join public.recog_badges g on g.key = b.badge_key where not b.quiet
          union all select 'level', l.at, jsonb_build_object('name', w.full_name, 'level', l.level)
            from public.level_events l join who w on w.id = l.person_id where not l.quiet
          union all select 'challenge', c.done_at, jsonb_build_object('title', c.title, 'team', (select name from public.departments where id = c.department_id))
            from public.challenges c where c.restaurant_id = p_rid and c.status = 'won')
      select coalesce(jsonb_agg(jsonb_build_object('kind', y.kind, 'at', y.at) || y.d order by y.at desc), '[]'::jsonb)
        from (select * from x where x.at > now() - interval '60 days' order by x.at desc limit 60) y));
end $$;

-- team challenges ------------------------------------------------------------------------------------------------------------
create function app.may_challenge(rid uuid) returns boolean language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(app.ac_group() or app.manages(rid) or app.is_gm(rid), false) $$;

create function public.challenge_list(p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); can_ boolean := app.may_challenge(p_rid); j jsonb;
begin
  if me_ is null or not (can_ or app.is_member(p_rid) or app.works_at(me_, p_rid)) then raise exception 'Your access does not cover this restaurant' using errcode = '42501'; end if;
  j := jsonb_build_object('can_create', can_,
    'challenges', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'goal', c.goal, 'starts_on', c.starts_on, 'ends_on', c.ends_on,
          'status', c.status, 'target', c.target, 'department', d.name,
          'item', coalesce((select title from public.checks where id = c.ref), (select title from public.sops where id = c.ref)),
          'item_sr', coalesce((select title_sr from public.checks where id = c.ref), (select title_sr from public.sops where id = c.ref)),
          'done', case when c.status = 'won' then s.total else s.done end, 'total', s.total, 'failed', s.failed)
          order by c.status <> 'active', c.ends_on desc, c.id), '[]'::jsonb)
        from (select * from public.challenges where restaurant_id = p_rid and status <> 'cancelled' order by status <> 'active', ends_on desc limit 30) c
        left join public.departments d on d.id = c.department_id cross join lateral app.challenge_state(c) s));
  if can_ then
    j := j || jsonb_build_object(
      'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by sort_order, name), '[]'::jsonb) from public.departments where restaurant_id = p_rid),
      'checks', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'title', title, 'title_sr', title_sr) order by lower(title)), '[]'::jsonb) from public.checks
                  where status = 'published' and (restaurant_ids is null or p_rid = any (restaurant_ids))),
      'sops', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'title', title, 'title_sr', title_sr) order by lower(title)), '[]'::jsonb) from public.sops
                  where status = 'published' and (restaurant_ids is null or p_rid = any (restaurant_ids))));
  end if;
  return j;
end $$;

create function public.create_challenge(c jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare rid uuid := app.try_uuid(c ->> 'restaurant_id'); dep uuid := app.try_uuid(c ->> 'department_id'); g text := c ->> 'goal';
  item uuid := app.try_uuid(c ->> 'ref'); ti text := btrim(coalesce(c ->> 'title', '')); a date; b date; tg int; x public.challenges; s record;
begin
  if app.me() is null or rid is null or not app.may_challenge(rid) then raise exception 'Only a manager or the GM sets a challenge' using errcode = '42501'; end if;
  if length(ti) < 3 or length(ti) > 120 then raise exception 'Give it a title' using errcode = '22023'; end if;
  if g is null or g not in ('check_all', 'sop_all', 'thanks', 'audit_clean') then raise exception 'Choose a goal' using errcode = '22023'; end if;
  if dep is not null and (g = 'audit_clean' or not exists (select 1 from public.departments where id = dep and restaurant_id = rid)) then
    raise exception 'An audit goal is for the whole restaurant' using errcode = '22023';
  end if;
  a := nullif(c ->> 'starts_on', '')::date; b := nullif(c ->> 'ends_on', '')::date;
  if a is null or b is null or a < app.task_today() or b < a or b > a + 100 then raise exception 'Choose the dates: from today, at most 100 days' using errcode = '22023'; end if;
  if g = 'check_all' and not exists (select 1 from public.checks where id = item and status = 'published' and (restaurant_ids is null or rid = any (restaurant_ids))) then
    raise exception 'Choose a check' using errcode = '22023';
  end if;
  if g = 'sop_all' and not exists (select 1 from public.sops where id = item and status = 'published' and (restaurant_ids is null or rid = any (restaurant_ids))) then
    raise exception 'Choose a procedure' using errcode = '22023';
  end if;
  if g = 'thanks' then
    tg := nullif(c ->> 'target', '')::int;
    if tg is null or tg < 3 or tg > 500 then raise exception 'How many thanks? From 3 to 500' using errcode = '22023'; end if;
  end if;
  if (select count(*) from public.challenges where restaurant_id = rid and status = 'active') >= 3 then
    raise exception 'Three challenges are running already. Let one finish first' using errcode = '22023';
  end if;
  insert into public.challenges (restaurant_id, department_id, title, goal, ref, target, starts_on, ends_on, created_by)
  values (rid, dep, ti, g, case when g in ('check_all', 'sop_all') then item end, tg, a, b, app.me()) returning * into x;
  if (select count(*) from app.challenge_team(x)) < 2 then raise exception 'A team challenge needs at least 2 people' using errcode = '22023'; end if;
  s := app.challenge_state(x);
  if g in ('check_all', 'sop_all') and s.done >= s.total then raise exception 'The team has done this already. Choose another goal' using errcode = '22023'; end if;
  return x.id;
end $$;

create function public.cancel_challenge(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.challenges;
begin
  select * into c from public.challenges where id = p_id and status = 'active' for update;
  if c.id is null or app.me() is null or not app.may_challenge(c.restaurant_id) then raise exception 'Only a manager or the GM removes a challenge' using errcode = '42501'; end if;
  update public.challenges set status = 'cancelled' where id = p_id;
end $$;

-- rewards --------------------------------------------------------------------------------------------------------------------
-- a restaurant with no GM other than the person asking: group HR decides
create function app.no_other_gm(rid uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select not exists (select 1 from public.role_assignments ra where ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id <> pid)
$$;
create function app.rc_month() returns date language sql stable as $$ select date_trunc('month', app.task_today())::date $$;

create function app.may_decide(rid uuid, by_group boolean) returns boolean
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(case when by_group then app.ac_group() else app.ac_group() or app.is_gm(rid) end, false) $$;

create function app.rr_json(q public.reward_requests) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', q.id, 'title', w.title, 'title_sr', w.title_sr, 'points', q.points, 'status', q.status, 'at', q.at, 'note', q.note,
    'name', (select full_name from public.people where id = q.person_id), 'restaurant', (select name from public.restaurants where id = q.restaurant_id),
    'mine', q.person_id = app.me(),
    'can_decide', q.status = 'requested' and q.person_id <> app.me() and app.may_decide(q.restaurant_id, w.by_group),
    'can_hand', q.status = 'approved' and q.person_id <> app.me() and (app.ac_group() or app.manages(q.restaurant_id)),
    'can_cancel', case when q.person_id = app.me() then q.status = 'requested' else q.status = 'approved' and app.may_decide(q.restaurant_id, w.by_group) end)
    from public.rewards w where w.id = q.reward_id
$$;

create function public.reward_list() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people;
begin
  select * into p from public.people where id = me_;
  if p.id is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  return jsonb_build_object('balance', app.rc_balance(me_), 'can_edit', app.ac_group(),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'title', w.title, 'title_sr', w.title_sr, 'photo', w.photo_path,
          'cost', w.cost_points, 'stock', w.stock) order by w.cost_points, lower(w.title), w.id), '[]'::jsonb)
        from public.rewards w where w.active and (w.restaurant_ids is null or p.restaurant_id = any (w.restaurant_ids))),
    'mine', (select coalesce(jsonb_agg(app.rr_json(q) order by q.at desc), '[]'::jsonb) from (select * from public.reward_requests where person_id = me_ order by at desc limit 20) q),
    'team', (select coalesce(jsonb_agg(app.rr_json(q) order by q.at), '[]'::jsonb) from public.reward_requests q
              where q.status in ('requested', 'approved', 'handed') and q.person_id <> me_ and (app.ac_group() or app.manages(q.restaurant_id) or app.is_gm(q.restaurant_id))));
end $$;

create function public.request_reward(p_reward uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people; w public.rewards; bud numeric; used numeric; qid uuid; who uuid;
begin
  select * into p from public.people where id = me_;
  if p.id is null or not app.rc_live(p) then raise exception 'Sign in first' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('budget:' || p.restaurant_id));
  perform pg_advisory_xact_lock(hashtext('xp:' || me_));
  select * into w from public.rewards where id = p_reward for update;
  if w.id is null or not w.active or (w.restaurant_ids is not null and not p.restaurant_id = any (w.restaurant_ids)) then
    raise exception 'This reward is not available' using errcode = '22023';
  end if;
  if w.stock = 0 then raise exception 'None left of this reward for now' using errcode = '22023'; end if;
  if app.rc_balance(me_) < w.cost_points then raise exception 'You do not have enough points yet' using errcode = '22023'; end if;
  if w.cost_rsd > 0 then
    select coalesce((select budget_rsd from public.recog_budgets where restaurant_id = p.restaurant_id), 0) into bud;
    select coalesce(sum(cost_rsd), 0) into used from public.reward_requests where restaurant_id = p.restaurant_id and month = app.rc_month() and status not in ('declined', 'cancelled');
    if used + w.cost_rsd > bud then raise exception 'This month''s rewards budget is used up. Try again next month' using errcode = '22023'; end if;
  end if;
  insert into public.reward_requests (reward_id, person_id, restaurant_id, points, cost_rsd, month)
  values (w.id, me_, p.restaurant_id, w.cost_points, w.cost_rsd, app.rc_month()) returning id into qid;
  insert into public.points_ledger (person_id, kind, amount, request_id) values (me_, 'spend', -w.cost_points, qid);
  update public.rewards set stock = stock - 1 where id = w.id and stock is not null;
  for who in select distinct ra.person_id from public.role_assignments ra
      where app.role_live(ra) and ra.person_id <> me_ and case when w.by_group or app.no_other_gm(p.restaurant_id, me_) then ra.role::text = 'group_hr' and ra.restaurant_id is null
        else ra.role::text = 'gm' and ra.restaurant_id = p.restaurant_id end loop
    perform app.notify(who, 'reward', qid::text, 'A reward waits for you', 'Open Rewards to decide.', 'Nagrada čeka tvoju odluku', 'Otvori Nagrade.', '#/rewards');
  end loop;
  return qid;
end $$;

-- refused or cancelled: the points come back, and the stock
create function app.reward_back(q public.reward_requests) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.points_ledger (person_id, kind, amount, request_id) values (q.person_id, 'refund', q.points, q.id);
  update public.rewards set stock = stock + 1 where id = q.reward_id and stock is not null;
end $$;

create function public.decide_reward(p_id uuid, p_ok boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; w public.rewards;
begin
  select * into q from public.reward_requests where id = p_id for update;
  select * into w from public.rewards where id = q.reward_id;
  if q.id is null or app.me() is null or not app.may_decide(q.restaurant_id, w.by_group) then
    raise exception 'The GM approves; group HR for group rewards' using errcode = '42501';
  end if;
  if q.person_id = app.me() then raise exception 'You cannot decide your own reward' using errcode = '42501'; end if;
  if q.status <> 'requested' then raise exception 'This was decided already' using errcode = '22023'; end if;
  update public.reward_requests set status = case when p_ok then 'approved' else 'declined' end, decided_by = app.me(), decided_at = now(),
    note = nullif(left(btrim(p_note), 300), '') where id = p_id;
  if not coalesce(p_ok, false) then perform app.reward_back(q); end if;
  perform app.notify(q.person_id, 'reward', q.id::text || ':' || coalesce(p_ok, false), 'Your reward request', case when p_ok then 'Approved.' else 'Not approved. Your points are back.' end,
    'Tvoj zahtev za nagradu', case when p_ok then 'Odobren.' else 'Nije odobren. Poeni su ti vraćeni.' end, '#/rewards');
end $$;

create function public.cancel_reward(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; w public.rewards;
begin
  select * into q from public.reward_requests where id = p_id for update;
  select * into w from public.rewards where id = q.reward_id;
  if q.id is null or app.me() is null or not (q.person_id = app.me() or app.may_decide(q.restaurant_id, w.by_group)) then
    raise exception 'Your access does not cover this request' using errcode = '42501';
  end if;
  if not (case when q.person_id = app.me() then q.status = 'requested' else q.status = 'approved' end) then
    raise exception 'This can no longer be cancelled' using errcode = '22023';
  end if;
  update public.reward_requests set status = 'cancelled', decided_by = app.me(), decided_at = now() where id = p_id;
  perform app.reward_back(q);
end $$;

create function public.hand_reward(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or app.me() is null or q.person_id = app.me() or not (app.ac_group() or app.manages(q.restaurant_id)) then
    raise exception 'A manager hands the reward over' using errcode = '42501';
  end if;
  if q.status <> 'approved' then raise exception 'It has to be approved first' using errcode = '22023'; end if;
  update public.reward_requests set status = 'handed', handed_by = app.me(), handed_at = now() where id = p_id;
  perform app.notify(q.person_id, 'reward', q.id::text || ':handed', 'Your reward', 'Confirm with your PIN that you received it.',
    'Tvoja nagrada', 'Potvrdi svojim PIN-om da je kod tebe.', '#/rewards');
end $$;

-- the person confirms with their own PIN. null: wrong PIN
create function public.confirm_reward(p_id uuid, p_pin text default null) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or app.me() is null or q.person_id <> app.me() then raise exception 'Only the person who asked confirms it' using errcode = '42501'; end if;
  if q.status = 'received' then return true; end if;
  if q.status <> 'handed' then raise exception 'It has not been handed over yet' using errcode = '22023'; end if;
  perform app.need_own_pin(q.handed_by);
  if not app.check_my_pin(p_pin) then return null; end if;
  update public.reward_requests set status = 'received', confirmed_at = now() where id = p_id;
  return true;
end $$;

create function public.reward_admin(p_month date default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m date := date_trunc('month', coalesce(p_month, app.task_today()))::date;
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after rewards' using errcode = '42501'; end if;
  return jsonb_build_object('month', m,
    'settings', (select jsonb_build_object('levels', levels, 'points_per_xp', points_per_xp) from public.recog_settings),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name,
          'budget', coalesce((select budget_rsd from public.recog_budgets b where b.restaurant_id = r.id), 0),
          'points', (select coalesce(sum(l.amount), 0) from public.points_ledger l join public.xp_ledger x on x.id = l.xp_id
                      where x.restaurant_id = r.id and date_trunc('month', l.at at time zone 'Europe/Belgrade') = m),
          'cost', (select coalesce(sum(q.cost_rsd), 0) from public.reward_requests q where q.restaurant_id = r.id and q.month = m and q.status not in ('declined', 'cancelled')),
          'count', (select count(*) from public.reward_requests q where q.restaurant_id = r.id and q.month = m and q.status not in ('declined', 'cancelled')))
          order by r.name), '[]'::jsonb) from public.restaurants r where r.active),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'title', w.title, 'title_sr', w.title_sr, 'photo', w.photo_path, 'cost', w.cost_points,
          'cost_rsd', w.cost_rsd, 'stock', w.stock, 'restaurant_ids', w.restaurant_ids, 'by_group', w.by_group, 'active', w.active) order by w.active desc, lower(w.title), w.id), '[]'::jsonb) from public.rewards w),
    'steps', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'from', from_position, 'to', to_position) order by sort, from_position), '[]'::jsonb) from public.career_steps));
end $$;

create function public.save_reward(r jsonb) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare rid_ uuid := app.try_uuid(r ->> 'id'); rids uuid[]; ti text := btrim(coalesce(r ->> 'title', '')); sr text := btrim(coalesce(r ->> 'title_sr', ''));
  ph text := nullif(r ->> 'photo', ''); cp int; cr numeric; st int;
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after rewards' using errcode = '42501'; end if;
  if length(ti) < 2 and length(sr) < 2 then raise exception 'Give it a title' using errcode = '22023'; end if;
  cp := nullif(r ->> 'cost', '')::int; cr := coalesce(nullif(r ->> 'cost_rsd', '')::numeric, 0); st := nullif(r ->> 'stock', '')::int;
  if cp is null or cp < 1 or cp > 1000000 then raise exception 'Give the cost in points' using errcode = '22023'; end if;
  if cr < 0 or st < 0 then raise exception 'Cost and stock cannot be below zero' using errcode = '22023'; end if;
  if jsonb_typeof(r -> 'restaurant_ids') = 'array' then
    select array_agg(distinct x.id) into rids from jsonb_array_elements_text(r -> 'restaurant_ids') v join public.restaurants x on x.id = app.try_uuid(v);
    if rids is null then raise exception 'Choose a restaurant' using errcode = '22023'; end if;
  end if;
  if ph is not null and ph is distinct from (select photo_path from public.rewards where id = rid_)
     and not (ph ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]+$' and split_part(ph, '/', 1) = app.me()::text and app.storage_has('sop-files', ph)) then
    raise exception 'A file did not arrive. Add it again' using errcode = '22023';
  end if;
  if rid_ is null then
    insert into public.rewards (title, cost_points) values (left(case when length(ti) >= 2 then ti else sr end, 100), cp) returning id into rid_;
  end if;
  update public.rewards set title = left(case when length(ti) >= 2 then ti else sr end, 100), title_sr = nullif(left(sr, 100), ''), photo_path = ph, cost_points = cp,
    cost_rsd = cr, stock = st, restaurant_ids = rids, by_group = coalesce((r ->> 'by_group')::boolean, false), active = coalesce((r ->> 'active')::boolean, true) where id = rid_;
  if not found then raise exception 'This reward is no longer there' using errcode = '22023'; end if;
  return rid_;
end $$;

create function public.save_recog_settings(s jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare lv int[]; rate numeric; x record;
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after rewards' using errcode = '42501'; end if;
  if s ? 'levels' then
    select array_agg(v::int order by n) into lv from jsonb_array_elements_text(s -> 'levels') with ordinality e(v, n);
    if cardinality(lv) is distinct from 8 or lv[1] <> 0 or exists (select 1 from generate_series(2, 8) i where lv[i] is null or lv[i] <= lv[i - 1]) then
      raise exception 'Give 8 level numbers, starting at 0 and going up' using errcode = '22023';
    end if;
    update public.recog_settings set levels = lv where id;
  end if;
  if s ? 'points_per_xp' then
    rate := (s ->> 'points_per_xp')::numeric;
    if rate is null or rate < 0 or rate > 10 then raise exception 'Points for each XP: from 0 to 10' using errcode = '22023'; end if;
    update public.recog_settings set points_per_xp = rate where id;
  end if;
  for x in select key, value from jsonb_each_text(coalesce(s -> 'budgets', '{}')) loop
    if coalesce(x.value::numeric, 0) < 0 then raise exception 'Cost and stock cannot be below zero' using errcode = '22023'; end if;
    insert into public.recog_budgets (restaurant_id, budget_rsd) select id, coalesce(x.value::numeric, 0) from public.restaurants where id = app.try_uuid(x.key)
    on conflict (restaurant_id) do update set budget_rsd = excluded.budget_rsd;
  end loop;
end $$;

-- career steps: suggestions only. "I'm interested" asks the GM for a talk ----------------------------------------------------
create function public.save_career_step(p_from text, p_to text, p_remove uuid default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after career steps' using errcode = '42501'; end if;
  if p_remove is not null then delete from public.career_steps where id = p_remove; return; end if;
  if length(btrim(coalesce(p_from, ''))) < 1 or length(btrim(coalesce(p_to, ''))) < 1 or lower(btrim(p_from)) = lower(btrim(p_to)) then
    raise exception 'Choose two different positions' using errcode = '22023';
  end if;
  insert into public.career_steps (from_position, to_position, sort) values (left(btrim(p_from), 60), left(btrim(p_to), 60), (select coalesce(max(sort), 0) + 1 from public.career_steps))
  on conflict do nothing;
end $$;

create function public.career_interest(p_step uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people; s public.career_steps; boss uuid; t public.tasks;
begin
  select * into p from public.people where id = me_;
  select * into s from public.career_steps where id = p_step;
  if p.id is null or s.id is null or lower(btrim(s.from_position)) is distinct from lower(btrim(p.job_title)) then
    raise exception 'This step is not for your position' using errcode = '22023';
  end if;
  insert into public.career_interests (person_id, step_id) values (me_, p_step) on conflict do nothing;
  if not found then return; end if;
  boss := coalesce(app.task_gm(p.restaurant_id, app.task_today(), array[me_]), app.task_hr(app.task_today(), array[me_]));
  if boss is null then return; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
  values (p.restaurant_id, 'manual', 'career:' || me_ || ':' || p_step, left('Career talk: ' || p.full_name || ' · ' || s.to_position, 160),
          left('Razgovor o napredovanju: ' || p.full_name || ' · ' || s.to_position, 160), '#/journey?id=' || me_, boss, app.task_today() + 14)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
  returning * into t;
  perform app.task_log(t.id, 'created', boss);
  perform app.task_tell(boss, t, 'Someone would like a career talk', 'Neko želi razgovor o napredovanju');
end $$;
-- no name on a lock screen
select pg_temp.patch('app.task_tell(uuid,public.tasks,text,text)'::regprocedure, '^(tries|recheck):', '^(tries|recheck|career):');

-- My journey: the person's own; their managers and HR see it on the person page (no points, no private thanks) ---------------
create function public.my_journey(p_person uuid default null) returns jsonb
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); pid uuid := coalesce(p_person, app.me()); p public.people; mine boolean; x int; lv int; lvls int[]; j jsonb;
begin
  select * into p from public.people where id = pid;
  mine := pid = me_;
  if me_ is null or p.id is null or not (mine or app.ac_group() or app.manages(p.restaurant_id)) then
    raise exception 'Your access does not cover this person' using errcode = '42501';
  end if;
  select levels into lvls from public.recog_settings;
  x := app.rc_xp(pid); lv := app.rc_level(x);
  j := jsonb_build_object('person_id', p.id, 'name', p.full_name, 'job_title', p.job_title, 'mine', mine,
    'xp', x, 'level', lv, 'from', lvls[lv], 'next', lvls[lv + 1],
    'badges', (select coalesce(jsonb_agg(jsonb_build_object('key', b.key, 'name', b.name, 'name_sr', b.name_sr, 'descr', b.descr, 'descr_sr', b.descr_sr,
          'tier', b.tier, 'emblem', b.emblem, 'at', pb.at) order by pb.at is null, b.sort), '[]'::jsonb)
        from public.recog_badges b left join public.person_badges pb on pb.badge_key = b.key and pb.person_id = pid),
    'thanks', (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'from', f.full_name, 'message', h.message, 'tag', h.tag, 'at', h.at, 'on_wall', h.on_wall, 'hidden', h.hidden_at is not null) order by h.at desc), '[]'::jsonb)
        from (select * from public.thanks where to_id = pid and (mine or (on_wall and hidden_at is null)) order by at desc limit 30) h join public.people f on f.id = h.from_id),
    'shouts', (select coalesce(jsonb_agg(jsonb_build_object('by', b.full_name, 'reason', s.reason, 'at', s.at) order by s.at desc), '[]'::jsonb)
        from (select * from public.shouts where person_id = pid order by at desc limit 20) s left join public.people b on b.id = s.by_id),
    'timeline', (select coalesce(jsonb_agg(jsonb_build_object('source', l.source, 'ref', case when l.source = 'loyalty' then l.ref end, 'xp', l.xp, 'at', l.at,
          'title', coalesce(s.title, c.title, k.title, ch.title), 'title_sr', coalesce(s.title_sr, c.title_sr, k.title_sr)) order by l.at desc, l.id desc), '[]'::jsonb)
        from (select * from public.xp_ledger where person_id = pid order by at desc, id desc limit 30) l
        left join public.sops s on l.source = 'sop' and s.id::text = l.ref
        left join public.checks c on l.source = 'check' and c.id::text = l.ref
        left join public.skills k on l.source = 'skill' and k.id::text = l.ref
        left join public.challenges ch on l.source = 'challenge' and ch.id::text = l.ref),
    'career', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'to', s.to_position, 'interested', i.person_id is not null,
          'items', (select coalesce(jsonb_agg(jsonb_build_object('t', e.it ->> 't', 'id', e.it ->> 'id', 'title', nm.title, 'title_sr', nm.title_sr,
                          'done', app.item_done(e.it ->> 't', app.try_uuid(e.it ->> 'id'), pid)) order by e.n), '[]'::jsonb)
                      from public.paths pa cross join lateral jsonb_array_elements(pa.items) with ordinality e(it, n)
                      cross join lateral app.item_names(e.it ->> 't', app.try_uuid(e.it ->> 'id')) nm
                     where pa.status = 'active' and lower(btrim(pa.position)) = lower(btrim(s.to_position)) and (pa.restaurant_id is null or pa.restaurant_id = p.restaurant_id))) order by s.sort), '[]'::jsonb)
        from public.career_steps s left join public.career_interests i on i.step_id = s.id and i.person_id = pid
       where lower(btrim(s.from_position)) = lower(btrim(p.job_title))));
  if mine then
    j := j || jsonb_build_object('points', app.rc_balance(me_), 'wall_off', coalesce((select wall_off from public.recog_prefs where person_id = me_), false));
    update public.thanks set seen_at = now() where to_id = me_ and seen_at is null;
  end if;
  return j;
end $$;

-- Today: at most one recognition card -----------------------------------------------------------------------------------------
create function public.recog_today() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); n int; x record;
begin
  if me_ is null then return null; end if;
  select count(*) into n from public.reward_requests q join public.rewards w on w.id = q.reward_id
   where q.status = 'requested' and q.person_id <> me_ and app.may_decide(q.restaurant_id, w.by_group)
     and (w.by_group or app.is_gm(q.restaurant_id) or app.no_other_gm(q.restaurant_id, q.person_id));
  if n > 0 then return jsonb_build_object('kind', 'approve', 'n', n); end if;
  if exists (select 1 from public.reward_requests where person_id = me_ and status = 'handed') then return jsonb_build_object('kind', 'received'); end if;
  select count(*) into n from public.thanks where to_id = me_ and seen_at is null and at > now() - interval '14 days';
  if n > 0 then return jsonb_build_object('kind', 'thanks', 'n', n); end if;
  select p.full_name as name, d.k, d.day, d.person_id into x from app.loyalty_dates() d join public.people p on p.id = d.person_id
   where d.day between app.task_today() - 2 and app.task_today() + 7 and d.person_id <> me_ and (app.manages(d.restaurant_id) or app.is_gm(d.restaurant_id))
   order by d.day < app.task_today(), d.day, p.full_name limit 1;
  if x.person_id is not null then return jsonb_build_object('kind', 'milestone', 'name', x.name, 'k', x.k, 'day', x.day, 'person_id', x.person_id); end if;
  return null;
end $$;

-- Lafayette Cup: restaurants each quarter. Index = the average of three parts, each 0 to 100: XP per active person (the best
-- restaurant is 100), audit score average, training completion. Someone away more than half the time so far is not counted.
create function app.cup_calc(q0 date) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with q as (select q0 as a, (q0 + interval '3 months')::date - 1 as b),
  span as (select a, b, least(b, app.task_today()) as upto from q),
  ppl as (
    select p.id, p.restaurant_id, p.department_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active and r.kind = 'restaurant', span
     where not p.is_system and (p.end_date is null or p.end_date >= span.upto) and (p.start_date is null or p.start_date <= span.upto)
       and 2 * (select coalesce(sum(least(x.end_date, span.upto) - greatest(x.start_date, span.a) + 1), 0) from public.requests x
                 where x.person_id = p.id and x.status = 'approved' and x.kind <> 'swap' and x.start_date <= span.upto and x.end_date >= span.a) <= span.upto - span.a + 1),
  xp as (select l.person_id, sum(l.xp) as xp from public.xp_ledger l, q where l.source <> 'loyalty' and (l.at at time zone 'Europe/Belgrade')::date between q.a and q.b group by l.person_id),
  items as (
    select p.restaurant_id, exists (select 1 from public.sop_reads sr where sr.sop_id = s.id and sr.person_id = a.person_id and sr.version >= s.required_version) as done
      from public.sops s cross join lateral app.sop_audience(s) a join ppl p on p.id = a.person_id where s.status = 'published'
    union all
    select p.restaurant_id, app.item_done(i.t, i.id, p.id) from ppl p cross join lateral app.path_items(p.id) i where i.t <> 'sop'),
  tr as (select restaurant_id, round(100.0 * count(*) filter (where done) / count(*), 1) as pct from items group by restaurant_id),
  au as (select e.restaurant_id, round(avg(case when e.crit_fail then 0 else e.score end), 1) as score from public.form_entries e, q
          where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and (not e.low_coverage or e.crit_fail)
            and (e.filled_at at time zone 'Europe/Belgrade')::date between q.a and q.b group by e.restaurant_id),
  per as (select p.restaurant_id, count(*) as people, round(avg(coalesce(xp.xp, 0)), 1) as xp_avg from ppl p left join xp on xp.person_id = p.id group by p.restaurant_id),
  part as (select per.restaurant_id, per.people, per.xp_avg, au.score as audit, tr.pct as training,
             case when max(per.xp_avg) over () > 0 then round(100.0 * per.xp_avg / max(per.xp_avg) over (), 1) else 0 end as xp_part
             from per left join au using (restaurant_id) left join tr using (restaurant_id)),
  res as (select part.*, r.name, round((xp_part + coalesce(audit, 0) + coalesce(training, 0)) / (1 + (audit is not null)::int + (training is not null)::int), 1) as idx
            from part join public.restaurants r on r.id = part.restaurant_id),
  dep as (select lower(btrim(d.name)) as k, min(d.name) as department, p.restaurant_id, avg(coalesce(xp.xp, 0)) as a
            from ppl p join public.departments d on d.id = p.department_id left join xp on xp.person_id = p.id
           group by lower(btrim(d.name)), p.restaurant_id having count(*) >= 3),
  lead as (select distinct on (k) k, department, restaurant_id from dep where a > 0 order by k, a desc, restaurant_id)
  select jsonb_build_object(
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', restaurant_id, 'name', name, 'idx', idx, 'xp_avg', xp_avg, 'xp_part', xp_part, 'audit', audit,
                      'training', training, 'people', people) order by idx desc, name), '[]'::jsonb) from res),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('department', l.department, 'restaurant', r.name) order by l.department), '[]'::jsonb)
                from lead l join public.restaurants r on r.id = l.restaurant_id))
$$;

create function app.cup_close() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q0 date := (date_trunc('quarter', app.task_today()) - interval '3 months')::date;
begin
  if not exists (select 1 from public.cup_results where quarter = q0) and exists (select 1 from public.xp_ledger where source <> 'loyalty'
        and (at at time zone 'Europe/Belgrade')::date between q0 and (q0 + interval '3 months')::date - 1) then
    insert into public.cup_results (quarter, data) values (q0, app.cup_calc(q0));
  end if;
end $$;

-- a podium only: up to 3 places and never the last one. Owners, group HR and GMs see the numbers and the formula.
create function public.cup(p_quarter date default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); q0 date := date_trunc('quarter', coalesce(p_quarter, app.task_today()))::date; d jsonb; closed boolean := true;
  nums boolean; places int; total int;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  nums := app.ac_group() or exists (select 1 from public.restaurants r where app.is_gm(r.id));
  select data into d from public.cup_results where quarter = q0;
  if d is null then closed := false; d := app.cup_calc(q0); end if;
  select count(*) into total from jsonb_array_elements(d -> 'rows');
  places := least(3, total - 1);
  return jsonb_build_object('quarter', q0, 'closed', closed, 'numbers', nums,
    'podium', (select coalesce(jsonb_agg(jsonb_build_object('place', n, 'name', x ->> 'name') || case when nums then jsonb_build_object('idx', x -> 'idx',
                    'xp_avg', x -> 'xp_avg', 'audit', x -> 'audit', 'training', x -> 'training') else '{}'::jsonb end order by n), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') with ordinality e(x, n) where n <= places and (x ->> 'idx')::numeric > 0),
    'mine', case when nums then (select coalesce(jsonb_agg(jsonb_build_object('name', x ->> 'name', 'idx', x -> 'idx', 'xp_avg', x -> 'xp_avg', 'audit', x -> 'audit', 'training', x -> 'training')), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') x where app.is_gm((x ->> 'restaurant_id')::uuid)) else '[]'::jsonb end,
    'teams', d -> 'teams');
end $$;

-- "kept while you work with us": 90 days after leaving (time for a transfer or rehire to take it along) the journey is removed.
-- Reward requests stay, for the cost records.
create function app.recog_forget() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare gone uuid[];
begin
  gone := array(select id from public.people where end_date < app.task_today() - 90);
  delete from public.points_ledger where person_id = any (gone);
  delete from public.xp_ledger where person_id = any (gone);
  delete from public.person_badges where person_id = any (gone);
  delete from public.level_events where person_id = any (gone);
  delete from public.thanks where to_id = any (gone);
  delete from public.shouts where person_id = any (gone);
  delete from public.recog_prefs where person_id = any (gone);
  delete from public.career_interests where person_id = any (gone);
  return cardinality(gone);
end $$;

-- every morning: loyalty milestones, challenges whose time is over, the last quarter's cup
create function app.recog_nightly() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform app.loyalty_award();
  perform app.challenges_eval();
  perform app.cup_close();
  perform app.recog_forget();
end $$;
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-recognition';
    perform cron.schedule('belgrade-recognition', '50 4 * * *', 'select app.recog_nightly()');
  end if;
end $cron$;

-- reward photos use the SOP file store
select pg_temp.patch('app.sees_sop_file(text)'::regprocedure, $a$select split_part(n, '/', 1) = app.me()::text$a$,
  $b$select split_part(n, '/', 1) = app.me()::text
      or (app.me() is not null and exists (select 1 from public.rewards w where w.photo_path = n))$b$);

-- personal data export
create function app.recog_data_of(pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'xp', (select coalesce(jsonb_agg(jsonb_build_object('for', source, 'xp', xp, 'at', at) order by at), '[]') from public.xp_ledger where person_id = pid),
    'points', (select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'amount', amount, 'at', at) order by at), '[]') from public.points_ledger where person_id = pid),
    'badges', (select coalesce(jsonb_agg(jsonb_build_object('badge', b.name, 'at', p.at) order by p.at), '[]') from public.person_badges p join public.recog_badges b on b.key = p.badge_key where p.person_id = pid),
    'thanks_received', (select coalesce(jsonb_agg(jsonb_build_object('message', message, 'value', tag, 'at', at, 'on_wall', on_wall, 'hidden_reason', hidden_reason) order by at), '[]') from public.thanks where to_id = pid),
    'thanks_given', (select coalesce(jsonb_agg(jsonb_build_object('message', message, 'value', tag, 'at', at) order by at), '[]') from public.thanks where from_id = pid),
    'shout_outs', (select coalesce(jsonb_agg(jsonb_build_object('reason', reason, 'at', at) order by at), '[]') from public.shouts where person_id = pid),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('reward', w.title, 'points', q.points, 'status', q.status, 'note', q.note, 'at', q.at) order by q.at), '[]')
                  from public.reward_requests q join public.rewards w on w.id = q.reward_id where q.person_id = pid),
    'career_interest', (select coalesce(jsonb_agg(jsonb_build_object('position', s.to_position, 'at', i.at)), '[]') from public.career_interests i join public.career_steps s on s.id = i.step_id where i.person_id = pid),
    'hidden_from_team_wall', (select wall_off from public.recog_prefs where person_id = pid))
$$;
select pg_temp.patch('app.person_data_more(uuid)'::regprocedure, $a$'pin', (select$a$, $b$'recognition', app.recog_data_of(pid),
    'pin', (select$b$);

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('ledger_keep', 'rc_week', 'rc_live', 'rc_absent', 'rc_level', 'rc_xp', 'rc_balance', 'rc_quiet', 'badge_give', 'badges_check', 'xp_give', 'path_xp',
        'challenge_team', 'challenge_state', 'challenge_eval', 'challenges_eval', 'recog_on_read', 'recog_on_check', 'recog_on_skill', 'recog_follow', 'loyalty_dates',
        'loyalty_award', 'may_thank', 'may_challenge', 'rc_month', 'may_decide', 'rr_json', 'reward_back', 'no_other_gm', 'recog_forget', 'cup_calc', 'cup_close', 'recog_nightly', 'recog_data_of') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace
      and p.proname in ('thanks_options', 'give_thanks', 'set_thanks_wall', 'set_wall_pref', 'hide_wall_post', 'shout_options', 'shout_out', 'team_wall', 'challenge_list',
        'create_challenge', 'cancel_challenge', 'reward_list', 'request_reward', 'decide_reward', 'cancel_reward', 'hand_reward', 'confirm_reward', 'reward_admin',
        'save_reward', 'save_recog_settings', 'save_career_step', 'career_interest', 'my_journey', 'recog_today', 'cup') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- once: what was already learned counts (adds only, nothing announced on the wall or on phones)
create function app.recog_backfill() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record;
begin
  perform set_config('app.recog_quiet', '1', true);
  for x in select person_id, sop_id, min(at) as at from public.sop_reads group by person_id, sop_id loop
    perform app.xp_give(x.person_id, 'sop', x.sop_id::text, 10, x.at);
  end loop;
  for x in select person_id, check_id, min(at) as at from public.check_results where passed group by person_id, check_id loop
    perform app.xp_give(x.person_id, 'check', x.check_id::text, 20, x.at);
  end loop;
  for x in select person_id, skill_id, min(confirmed_at) as at from public.skill_checks where result = 'competent' and confirmed_at is not null group by person_id, skill_id loop
    perform app.xp_give(x.person_id, 'skill', x.skill_id::text, 50, x.at);
  end loop;
  for x in select person_id from public.person_paths loop perform app.path_xp(x.person_id); end loop;
  perform app.loyalty_award();
  for x in select distinct by_id from public.skill_checks where by_id is not null and confirmed_at is not null loop perform app.badges_check(x.by_id); end loop;
  perform set_config('app.recog_quiet', '', true);
end $$;
revoke all on function app.recog_backfill() from public, anon, authenticated;
select app.recog_backfill();

commit;
