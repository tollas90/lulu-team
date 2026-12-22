-- Board round 20 (Tasks, Academy, Recognition, v104): the HIGH and MEDIUM findings, and the one-line LOWs.
-- H1 team challenges cannot be farmed. H2 rewards register (payroll). H3 money checks and the closer.
-- H4 a task due later stays with its owner. H5 a department lead sees pass / not yet only.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000185'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000185 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.challenge_uses') is not null then
    raise exception 'Migration 20261216000185 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- H1. challenges: one thanks or audit counts for one challenge ever, the same reading or check pays a person once ever,
-- at most 2 challenge awards a person a month, nothing from a challenge you set yourself.
create table public.challenge_uses (
  kind text not null check (kind in ('thanks', 'audit', 'item')),
  src text not null,
  challenge_id uuid not null references public.challenges(id) on delete cascade,
  at timestamptz not null default now(),
  primary key (kind, src));
alter table public.challenge_uses enable row level security;
revoke all on public.challenge_uses from public, anon, authenticated;
-- what already paid out stays used
insert into public.challenge_uses (kind, src, challenge_id)
  select distinct on (h.id) 'thanks', h.id::text, c.id from public.challenges c join public.thanks h on h.restaurant_id = c.restaurant_id
     and (h.at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on where c.goal = 'thanks' and c.status = 'won' order by h.id, c.done_at;
insert into public.challenge_uses (kind, src, challenge_id)
  select distinct on (l.person_id, c.ref) 'item', l.person_id || ':' || c.ref || ':' || coalesce(k.required_version, s.required_version, 0), c.id
    from public.xp_ledger l join public.challenges c on l.source = 'challenge' and l.ref = c.id::text and c.goal in ('check_all', 'sop_all')
    left join public.checks k on k.id = c.ref left join public.sops s on s.id = c.ref
   order by l.person_id, c.ref, l.at;

create or replace function app.challenge_state(c public.challenges, out done int, out total int, out failed boolean, out took uuid[])
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  failed := false;
  if c.goal in ('check_all', 'sop_all') then
    select coalesce(array_agg(t.id) filter (where t.ok), '{}'), count(*) filter (where t.ok), count(*) filter (where t.ok or not app.rc_absent(t.id, app.task_today()))
      into took, done, total
      from (select x as id, case when c.goal = 'check_all' then app.check_passed(c.ref, x) else app.sop_state(c.ref, x) = 'read' end as ok
              from app.challenge_team(c) x) t;
  elsif c.goal = 'thanks' then
    -- only thanks given after it started, one for each giver and receiver, none that another challenge used
    select coalesce(array_agg(distinct h.from_id), '{}'), count(distinct (h.from_id, h.to_id)) into took, done from public.thanks h
     where h.from_id in (select app.challenge_team(c)) and h.at >= c.created_at and (h.at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on
       and not exists (select 1 from public.challenge_uses u where u.kind = 'thanks' and u.src = h.id::text and u.challenge_id <> c.id);
    total := c.target; done := least(done, total);
  else   -- no failed critical audit item, with at least one audit, judged when the time is over
    failed := exists (select 1 from public.form_entries e where e.restaurant_id = c.restaurant_id and e.kind = 'audit' and e.status = 'done'
        and e.voided_at is null and e.crit_fail and (e.filled_at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on);
    total := c.ends_on - c.starts_on + 1;
    done := least(total, greatest(0, app.task_today() - c.starts_on));
    select coalesce(array_agg(x), '{}') into took from app.challenge_team(c) x;
  end if;
end $$;

create or replace function app.challenge_eval(cid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.challenges; s record; t date := app.task_today(); won boolean := false; pid uuid; ver int := 0; pay boolean;
begin
  select * into c from public.challenges where id = cid for update;
  if c.id is null or c.status <> 'active' or t < c.starts_on then return; end if;
  -- one restaurant at a time: two challenges must not use the same thanks
  perform pg_advisory_xact_lock(hashtext('challenge:' || c.restaurant_id));
  s := app.challenge_state(c);
  if c.goal = 'audit_clean' then
    won := t > c.ends_on and not s.failed and exists (select 1 from public.form_entries e where e.restaurant_id = c.restaurant_id and e.kind = 'audit'
        and e.status = 'done' and e.voided_at is null and (e.filled_at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on
        and not exists (select 1 from public.challenge_uses u where u.kind = 'audit' and u.src = e.id::text));
  else
    won := t <= c.ends_on and s.total > 0 and s.done >= s.total;
  end if;
  if won then
    update public.challenges set status = 'won', done_at = now() where id = cid;
    if c.goal = 'thanks' then
      insert into public.challenge_uses (kind, src, challenge_id) select 'thanks', h.id::text, cid from public.thanks h
       where h.from_id = any (s.took) and h.at >= c.created_at and (h.at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on on conflict do nothing;
    elsif c.goal = 'audit_clean' then
      insert into public.challenge_uses (kind, src, challenge_id) select 'audit', e.id::text, cid from public.form_entries e
       where e.restaurant_id = c.restaurant_id and e.kind = 'audit' and e.status = 'done' and (e.filled_at at time zone 'Europe/Belgrade')::date between c.starts_on and c.ends_on
      on conflict do nothing;
    else
      ver := coalesce((select required_version from public.checks where id = c.ref), (select required_version from public.sops where id = c.ref), 0);
    end if;
    foreach pid in array s.took loop
      pay := pid is distinct from c.created_by and (select count(*) from public.xp_ledger l where l.person_id = pid and l.source = 'challenge'
               and date_trunc('month', l.at at time zone 'Europe/Belgrade') = date_trunc('month', now() at time zone 'Europe/Belgrade')) < 2;
      if pay and c.goal in ('check_all', 'sop_all') then
        insert into public.challenge_uses (kind, src, challenge_id) values ('item', pid || ':' || c.ref || ':' || ver, cid) on conflict do nothing;
        pay := found;
      end if;
      if pay then perform app.xp_give(pid, 'challenge', cid::text, 30); end if;
      perform app.notify(pid, 'challenge', cid::text, 'Your team did it', c.title, 'Tvoj tim je uspeo', c.title, '#/journey');
    end loop;
  elsif t > c.ends_on then
    update public.challenges set status = 'ended' where id = cid;
  end if;
end $$;

-- =============================================================================================================================
-- H2 + M8. rewards: the register (benefit in kind for payroll), disputes, leavers, real cost, budgets by month.
alter table public.reward_requests add column title text, add column title_sr text,
  add column disputed_at timestamptz, add column dispute_note text check (length(dispute_note) <= 300),
  add column resolved_by uuid references public.people(id) on delete set null, add column resolved_at timestamptz;
alter table public.reward_requests drop constraint reward_requests_status_check;
alter table public.reward_requests add constraint reward_requests_status_check
  check (status in ('requested', 'approved', 'handed', 'received', 'disputed', 'declined', 'cancelled'));
update public.reward_requests q set title = w.title, title_sr = w.title_sr from public.rewards w where w.id = q.reward_id;
-- what was asked for keeps its name, also when the shop entry is changed later
create function app.rr_keep_title() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  select title, title_sr into new.title, new.title_sr from public.rewards where id = new.reward_id;
  return new;
end $$;
create trigger rr_title before insert on public.reward_requests for each row execute function app.rr_keep_title();

create table public.recog_budget_months (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  month date not null,
  budget_rsd numeric(12,2) check (budget_rsd >= 0),   -- null: no budget set from this month
  primary key (restaurant_id, month));
alter table public.recog_budget_months enable row level security;
revoke all on public.recog_budget_months from public, anon, authenticated;
insert into public.recog_budget_months (restaurant_id, month, budget_rsd) select restaurant_id, app.rc_month(), budget_rsd from public.recog_budgets;

create function app.rc_budget(rid uuid, m date) returns numeric language sql stable security definer set search_path = public, pg_temp as
$$ select budget_rsd from public.recog_budget_months where restaurant_id = rid and month <= m order by month desc limit 1 $$;
create function app.rc_used(rid uuid, m date) returns numeric language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(sum(cost_rsd), 0) from public.reward_requests where restaurant_id = rid and month = m and status not in ('declined', 'cancelled') $$;

create or replace function public.save_recog_settings(s jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare lv int[]; rate numeric; x record; rid uuid; v numeric;
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after rewards' using errcode = '42501'; end if;
  if s ? 'levels' then
    select array_agg(y::int order by n) into lv from jsonb_array_elements_text(s -> 'levels') with ordinality e(y, n);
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
    select id into rid from public.restaurants where id = app.try_uuid(x.key);
    continue when rid is null;
    v := nullif(btrim(coalesce(x.value, '')), '')::numeric;   -- empty: no budget set
    if v < 0 then raise exception 'Cost and stock cannot be below zero' using errcode = '22023'; end if;
    if v is null then
      delete from public.recog_budgets where restaurant_id = rid;
      continue when app.rc_budget(rid, app.rc_month()) is null;
    else
      insert into public.recog_budgets (restaurant_id, budget_rsd) values (rid, v) on conflict (restaurant_id) do update set budget_rsd = excluded.budget_rsd;
    end if;
    insert into public.recog_budget_months (restaurant_id, month, budget_rsd) values (rid, app.rc_month(), v)
    on conflict (restaurant_id, month) do update set budget_rsd = excluded.budget_rsd;
  end loop;
end $$;

select pg_temp.patch('public.save_reward(jsonb)'::regprocedure,
  $a$cr := coalesce(nullif(r ->> 'cost_rsd', '')::numeric, 0);$a$, $b$cr := nullif(btrim(coalesce(r ->> 'cost_rsd', '')), '')::numeric;$b$);
select pg_temp.patch('public.save_reward(jsonb)'::regprocedure,
  $a$  if cr < 0 or st < 0 then$a$,
  $b$  if cr is null then raise exception 'Give the real cost in RSD. Write 0 if it costs nothing' using errcode = '22023'; end if;
  if cr = 0 and not coalesce((r ->> 'free')::boolean, false) then raise exception 'Tick "Free" if this reward really costs nothing' using errcode = '22023'; end if;
  if cr < 0 or st < 0 then$b$);

create or replace function public.request_reward(p_reward uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); p public.people; w public.rewards; bud numeric; qid uuid; who uuid;
begin
  select * into p from public.people where id = me_;
  if p.id is null or not app.rc_live(p) then raise exception 'Sign in first' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('budget:' || p.restaurant_id));
  perform pg_advisory_xact_lock(hashtext('xp:' || me_));
  -- the same tap twice (a slow line) is one request
  select id into qid from public.reward_requests where person_id = me_ and reward_id = p_reward and status = 'requested' and at > clock_timestamp() - interval '20 seconds'
    and at < now();
  if qid is not null then return qid; end if;
  select * into w from public.rewards where id = p_reward for update;
  if w.id is null or not w.active or (w.restaurant_ids is not null and not p.restaurant_id = any (w.restaurant_ids)) then
    raise exception 'This reward is not available' using errcode = '22023';
  end if;
  if w.stock = 0 then raise exception 'None left of this reward for now' using errcode = '22023'; end if;
  if app.rc_balance(me_) < w.cost_points then raise exception 'You do not have enough points yet' using errcode = '22023'; end if;
  if w.cost_rsd > 0 then
    select budget_rsd into bud from public.recog_budgets where restaurant_id = p.restaurant_id;
    if bud is null then raise exception 'No rewards budget is set for your restaurant yet' using errcode = '22023'; end if;
    if app.rc_used(p.restaurant_id, app.rc_month()) + w.cost_rsd > bud then raise exception 'This month''s rewards budget is used up. Try again next month' using errcode = '22023'; end if;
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

select pg_temp.patch('public.decide_reward(uuid,boolean,text)'::regprocedure,
  $a$  if q.status <> 'requested' then$a$,
  $b$  if coalesce(p_ok, false) and not exists (select 1 from public.people x where x.id = q.person_id and app.rc_live(x)) then
    raise exception 'This person has left. The request is cancelled' using errcode = '22023';
  end if;
  if q.status <> 'requested' then$b$);
select pg_temp.patch('public.hand_reward(uuid)'::regprocedure,
  $a$  if q.status <> 'approved' then$a$,
  $b$  if not exists (select 1 from public.people x where x.id = q.person_id and app.rc_live(x)) then
    raise exception 'This person has left. The request is cancelled' using errcode = '22023';
  end if;
  if q.status <> 'approved' then$b$);

-- "I did not get it", within 7 days of the hand-over; the GM or group HR settles it
create function public.dispute_reward(p_id uuid, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or app.me() is null or q.person_id <> app.me() then raise exception 'Only the person who asked can say this' using errcode = '42501'; end if;
  if q.status <> 'handed' or q.resolved_at is not null or q.handed_at < now() - interval '7 days' then
    raise exception 'This can no longer be disputed. Talk to your GM' using errcode = '22023';
  end if;
  update public.reward_requests set status = 'disputed', disputed_at = now(), dispute_note = nullif(left(btrim(p_note), 300), '') where id = p_id;
end $$;

create function public.resolve_reward(p_id uuid, p_refund boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; w public.rewards;
begin
  select * into q from public.reward_requests where id = p_id for update;
  select * into w from public.rewards where id = q.reward_id;
  if q.id is null or app.me() is null or q.person_id = app.me() or not app.may_decide(q.restaurant_id, w.by_group) then
    raise exception 'The GM approves; group HR for group rewards' using errcode = '42501';
  end if;
  if q.status <> 'disputed' then raise exception 'This was decided already' using errcode = '22023'; end if;
  update public.reward_requests set status = case when p_refund then 'cancelled' else 'handed' end, resolved_by = app.me(), resolved_at = now(),
    note = coalesce(nullif(left(btrim(p_note), 300), ''), note) where id = p_id;
  if p_refund then perform app.reward_back(q); end if;
  perform app.notify(q.person_id, 'reward', q.id::text || ':resolved', 'Your reward', case when p_refund then 'Your points are back.' else 'Open Rewards to see the answer.' end,
    'Tvoja nagrada', case when p_refund then 'Poeni su ti vraćeni.' else 'Otvori Nagrade da vidiš odgovor.' end, '#/rewards');
end $$;

-- a leaver's requests that were not handed over are cancelled, points and stock back
create function app.reward_leavers(only_person uuid default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; n int := 0;
begin
  for q in select r.* from public.reward_requests r join public.people p on p.id = r.person_id
      where r.status in ('requested', 'approved') and p.end_date < app.task_today() and (only_person is null or p.id = only_person) for update of r loop
    update public.reward_requests set status = 'cancelled', decided_at = now(), note = 'Left the company' where id = q.id;
    perform app.reward_back(q);
    n := n + 1;
  end loop;
  return n;
end $$;
create function app.reward_left() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.end_date is not null and new.end_date < app.task_today() then perform app.reward_leavers(new.id); end if;
  return null;
end $$;
create trigger zz_reward_left after update of end_date on public.people for each row execute function app.reward_left();

create or replace function app.rr_json(q public.reward_requests) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', q.id, 'title', coalesce(q.title, w.title), 'title_sr', coalesce(q.title_sr, w.title_sr), 'points', q.points, 'status', q.status, 'at', q.at, 'note', q.note,
    'name', (select full_name from public.people where id = q.person_id), 'restaurant', (select name from public.restaurants where id = q.restaurant_id),
    'mine', q.person_id = app.me(),
    'can_decide', q.status = 'requested' and q.person_id <> app.me() and app.may_decide(q.restaurant_id, w.by_group),
    'can_hand', q.status = 'approved' and q.person_id <> app.me() and (app.ac_group() or app.manages(q.restaurant_id)),
    'can_cancel', case when q.person_id = app.me() then q.status = 'requested' else q.status = 'approved' and app.may_decide(q.restaurant_id, w.by_group) end,
    'can_dispute', q.person_id = app.me() and q.status = 'handed' and q.resolved_at is null and q.handed_at >= now() - interval '7 days',
    'can_resolve', q.status = 'disputed' and q.person_id <> app.me() and app.may_decide(q.restaurant_id, w.by_group),
    'dispute_note', q.dispute_note, 'handed_by', (select full_name from public.people where id = q.handed_by))
    -- the person deciding sees what it costs, what is left this month and what is in stock
    || case when q.person_id <> app.me() and app.may_decide(q.restaurant_id, w.by_group) then jsonb_build_object('cost_rsd', q.cost_rsd, 'stock', w.stock,
         'budget', (select budget_rsd from public.recog_budgets where restaurant_id = q.restaurant_id),
         'used', app.rc_used(q.restaurant_id, app.rc_month())) else '{}'::jsonb end
    from public.rewards w where w.id = q.reward_id
$$;
select pg_temp.patch('public.reward_list()'::regprocedure,
  $a$q.status in ('requested', 'approved', 'handed') and$a$, $b$q.status in ('requested', 'approved', 'handed', 'disputed') and$b$);

-- who got what: month of the hand-over. Group HR and owners all; a GM their own restaurant.
create function public.reward_register(p_month date default null, p_rid uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m date := date_trunc('month', coalesce(p_month, app.task_today()))::date;
begin
  if app.me() is null or not (app.ac_group() or (p_rid is not null and app.is_gm(p_rid))) then
    raise exception 'Group HR, owners and the GM see the rewards register' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('person_id', q.person_id, 'person', p.full_name, 'payroll_no', p.payroll_no, 'restaurant_id', q.restaurant_id, 'restaurant', r.name,
        'title', q.title, 'title_sr', q.title_sr, 'cost_rsd', q.cost_rsd, 'points', q.points, 'status', q.status,
        'given', (q.handed_at at time zone 'Europe/Belgrade')::date, 'received', (q.confirmed_at at time zone 'Europe/Belgrade')::date,
        'approved_by', (select full_name from public.people where id = q.decided_by), 'handed_by', (select full_name from public.people where id = q.handed_by))
      order by r.name, p.full_name, q.handed_at), '[]'::jsonb)
    from public.reward_requests q join public.people p on p.id = q.person_id join public.restaurants r on r.id = q.restaurant_id
   where q.status in ('handed', 'received', 'disputed') and (p_rid is null or q.restaurant_id = p_rid)
     and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date = m);
end $$;

create or replace function public.reward_admin(p_month date default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m date := date_trunc('month', coalesce(p_month, app.task_today()))::date;
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners look after rewards' using errcode = '42501'; end if;
  return jsonb_build_object('month', m,
    'settings', (select jsonb_build_object('levels', levels, 'points_per_xp', points_per_xp) from public.recog_settings),
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name,
          'budget', app.rc_budget(r.id, m),
          'budget_now', (select budget_rsd from public.recog_budgets b where b.restaurant_id = r.id),
          'points', (select coalesce(sum(l.amount), 0) from public.points_ledger l join public.xp_ledger x on x.id = l.xp_id
                      where x.restaurant_id = r.id and date_trunc('month', l.at at time zone 'Europe/Belgrade') = m),
          'unspent', (select coalesce(sum(l.amount), 0) from public.points_ledger l join public.people p on p.id = l.person_id where p.restaurant_id = r.id),
          'cost', app.rc_used(r.id, m),
          'count', (select count(*) from public.reward_requests q where q.restaurant_id = r.id and q.month = m and q.status not in ('declined', 'cancelled')))
          order by r.name), '[]'::jsonb) from public.restaurants r where r.active and r.kind = 'restaurant'),
    'given', public.reward_register(m),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'title', w.title, 'title_sr', w.title_sr, 'photo', w.photo_path, 'cost', w.cost_points,
          'cost_rsd', w.cost_rsd, 'stock', w.stock, 'restaurant_ids', w.restaurant_ids, 'by_group', w.by_group, 'active', w.active) order by w.active desc, lower(w.title), w.id), '[]'::jsonb) from public.rewards w),
    'steps', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'from', from_position, 'to', to_position) order by sort, from_position), '[]'::jsonb) from public.career_steps));
end $$;

-- "approve", "hand over" and "settle" are tasks of the person who has to do it, closed by doing it
create function app.reward_tasks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare w public.rewards; stage text; who uuid; t public.tasks; nm text;
begin
  stage := case new.status when 'requested' then 'approve' when 'approved' then 'hand' when 'disputed' then 'dispute' end;
  update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = app.me()
   where status <> 'done' and source_key like 'reward:' || new.id || ':%' and source_key is distinct from 'reward:' || new.id || ':' || stage;
  if stage is null then return null; end if;
  select * into w from public.rewards where id = new.reward_id;
  who := case when stage <> 'approve' and new.decided_by is distinct from new.person_id then new.decided_by end;
  if who is null and not (w.by_group or app.no_other_gm(new.restaurant_id, new.person_id)) then
    select ra.person_id into who from public.role_assignments ra where ra.restaurant_id = new.restaurant_id and ra.role::text = 'gm' and app.role_live(ra)
      and ra.person_id <> new.person_id order by ra.person_id limit 1;
  end if;
  who := coalesce(who, app.task_hr(app.task_today(), array[new.person_id]));
  if who is null then return null; end if;
  select full_name into nm from public.people where id = new.person_id;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
  values (new.restaurant_id, 'derived', 'reward:' || new.id || ':' || stage,
    left(case stage when 'approve' then 'Approve reward: ' when 'hand' then 'Hand over reward: ' else 'Reward not received: ' end || nm || ' · ' || new.title, 160),
    left(case stage when 'approve' then 'Odobri nagradu: ' when 'hand' then 'Predaj nagradu: ' else 'Nagrada nije stigla: ' end || nm || ' · ' || coalesce(nullif(new.title_sr, ''), new.title), 160),
    '#/rewards', who, app.task_today() + 3)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is not null then perform app.task_log(t.id, 'created', who); end if;
  return null;
end $$;
create trigger zz_reward_tasks after insert or update of status on public.reward_requests for each row execute function app.reward_tasks();

-- =============================================================================================================================
-- H3, H4. tasks: who holds, who may be given, money checks, missed, stuck, take over.
create function app.money_key(k text) returns boolean language sql immutable as $$ select coalesce(k ~ '^(slip|close|cash):', false) $$;

create function app.key_not_ids(k text) returns uuid[] language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce((select i.not_ids from app.key_info(k) i), '{}') $$;

-- a task moves to the lead only when it is due (or overdue) and the owner is away today; one due later stays.
-- Reading, reward decisions and career talks stay with their person.
create or replace function app.task_holder(t public.tasks) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select case
    when t.restaurant_id is null or t.kind = 'training' or coalesce(t.source_key, '') ~ '^(reward|career):' then t.owner_id
    when not app.away(t.owner_id, app.task_today()) then t.owner_id
    when not t.due_now and t.due_on > app.task_today()
         and not exists (select 1 from public.people p where p.id = t.owner_id and p.end_date < app.task_today()) then t.owner_id
    else coalesce(app.task_boss(t.restaurant_id, app.task_today(), array[t.owner_id] || app.key_not_ids(t.source_key)), t.owner_id) end
$$;

select pg_temp.patch('public.task_people(text,uuid)'::regprocedure,
  $a$and case when creating then app.may_task(rid, p.id) else g.ok end);$a$,
  $b$and case when creating then app.may_task(rid, p.id) else g.ok
            and not p.id = any (app.key_not_ids(coalesce(t.source_key, case when app.try_uuid(p_task) is null then p_task end))) end);$b$);

select pg_temp.patch('public.hand_over_task(text,uuid,text,boolean,text)'::regprocedure,
  $a$  if g.up and why is null then$a$,
  $b$  if p_to = any (app.key_not_ids(t.source_key)) then
    if t.source_key ~ '^(slip|close|cash):' then raise exception 'The person who closed that day cannot check it' using errcode = '42501'; end if;
    raise exception 'This person took part in it, so someone else has to do it' using errcode = '42501';
  end if;
  if g.up and why is null then$b$);
-- M10: a checker who was set stays
select pg_temp.patch('public.hand_over_task(text,uuid,text,boolean,text)'::regprocedure,
  $a$check_by = case when p_check and kind <> 'derived' then me_ when check_by = p_to then null else check_by end$a$,
  $b$check_by = case when check_by = p_to then null when check_by is not null then check_by when p_check and kind <> 'derived' then me_ end$b$);
select pg_temp.patch('public.hand_over_task(text,uuid,text,boolean,text)'::regprocedure,
  $a$  if t.restaurant_id is null then raise$a$,
  $b$  if t.source_key like 'reward:%' then raise exception 'This closes by itself once you decide' using errcode = '22023'; end if;
  if t.restaurant_id is null then raise$b$);

select pg_temp.patch('public.set_task_status(text,text,text,text)'::regprocedure,
  $a$if h is distinct from me_ and not (p_status = 'done' and t.created_by is not distinct from me_) then$a$,
  $b$if t.source_key like 'reward:%' then raise exception 'This closes by itself once you decide' using errcode = '22023'; end if;
  if h is distinct from me_ and not (p_status = 'done' and (t.created_by is not distinct from me_ or t.owner_id = me_)) then$b$);
select pg_temp.patch('public.set_task_status(text,text,text,text)'::regprocedure,
  $a$    perform app.task_log(t.id, 'stuck', null, why);$a$,
  $b$    perform app.task_log(t.id, 'stuck', null, why);
    perform app.stuck_tell(t);$b$);

create function app.tell_owners(t public.tasks, en text, sr text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid;
begin
  for who in select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'owner' and ra.restaurant_id is null and app.role_live(ra) loop
    perform app.task_tell(who, t, en, sr);
  end loop;
end $$;

-- stuck: one push to the person above the holder; money checks also reach the owners
create function app.stuck_tell(t public.tasks) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare h uuid := app.task_holder(t); up uuid;
begin
  if t.restaurant_id is null then return; end if;
  up := case when coalesce(app.task_level(h, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, app.task_today(), array[h])
             else app.task_boss(t.restaurant_id, app.task_today(), array[h]) end;
  if up is distinct from h then perform app.task_tell(up, t, 'A task is stuck', 'Zadatak je zapeo'); end if;
  if app.money_key(t.source_key) then perform app.tell_owners(t, 'A task is stuck', 'Zadatak je zapeo'); end if;
end $$;

-- the lead takes a team task or gives it to someone else
create function public.manage_task(p_task uuid, p_to uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; me_ uuid := app.me(); h uuid; lv int; so boolean := true; g record;
begin
  select * into t from public.tasks where id = p_task for update;
  if t.id is null or me_ is null or t.restaurant_id is null then raise exception 'Task not found' using errcode = '22023'; end if;
  lv := app.task_level(me_, t.restaurant_id);
  h := app.task_holder(t);
  if coalesce(lv, 0) not in (2, 3) or not app.manages(t.restaurant_id) or coalesce(app.task_level(h, t.restaurant_id), 0) > lv then
    raise exception 'Only a manager of the restaurant can do this' using errcode = '42501';
  end if;
  if t.status not in ('open', 'stuck') or t.kind = 'training' or coalesce(t.source_key, '') ~ '^(reward|career):' then
    raise exception 'This task cannot be handed over' using errcode = '22023';
  end if;
  if p_to = any (app.key_not_ids(t.source_key)) then
    if app.money_key(t.source_key) then raise exception 'The person who closed that day cannot check it' using errcode = '42501'; end if;
    raise exception 'This person took part in it, so someone else has to do it' using errcode = '42501';
  end if;
  if p_to is distinct from me_ then
    if t.source_key is not null then select i.staff_ok into so from app.key_info(t.source_key) i; end if;
    select * into g from app.task_may_give(t.restaurant_id, p_to, coalesce(so, false));
    if not g.ok then raise exception 'You cannot hand this to that person' using errcode = '42501'; end if;
  end if;
  update public.tasks set owner_id = p_to, status = 'open', stuck_reason = null, check_by = case when check_by = p_to then null else check_by end
   where id = t.id returning * into t;
  perform app.task_log(t.id, 'handed', p_to);
  if p_to <> me_ then perform app.task_tell(p_to, t, 'A task was handed to you', 'Predat ti je zadatak'); end if;
end $$;

-- L: nothing is pushed to someone on leave or sick
select pg_temp.patch('public.create_task(jsonb)'::regprocedure,
  $a$  perform app.task_tell(to_, r, 'New task for you', 'Novi zadatak za tebe');$a$,
  $b$  if not app.off_today(to_, app.task_today()) then perform app.task_tell(to_, r, 'New task for you', 'Novi zadatak za tebe'); end if;$b$);

alter table public.task_events drop constraint task_events_what_check;
alter table public.task_events add constraint task_events_what_check
  check (what in ('created', 'handed', 'away_moved', 'done', 'checked_ok', 'sent_back', 'stuck', 'unstuck', 'reminded', 'escalated', 'missed'));
alter table public.task_events add column told boolean not null default false;
update public.task_events set told = true where what = 'away_moved';

-- M17: when the next one is made, the one before closes as missed
select pg_temp.patch('app.make_recurring_tasks(boolean,date)'::regprocedure,
  $a$    if tid is not null then perform app.task_log(tid, 'created', who); made := made + 1; end if;$a$,
  $b$    if tid is not null then
      perform app.task_log(tid, 'created', who); made := made + 1;
      with gone as (update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = null
                     where template_id = x.id and due_on < day and status in ('open', 'stuck') returning id)
      insert into public.task_events (task_id, what) select id, 'missed' from gone;
    end if;$b$);
-- a paused database in the 05:00 hour does not lose the day
select pg_temp.patch('app.make_recurring_tasks(boolean,date)'::regprocedure,
  $a$extract(hour from now() at time zone 'Europe/Belgrade') <> 5 then$a$, $b$extract(hour from now() at time zone 'Europe/Belgrade') not between 5 and 10 then$b$);

create or replace function app.task_json(t public.tasks) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with h as (select app.task_holder(t) as id)
  select jsonb_build_object('id', t.id, 'key', t.source_key, 'kind', t.kind, 'restaurant_id', t.restaurant_id,
    'restaurant', (select name from public.restaurants where id = t.restaurant_id),
    'title', t.title, 'title_sr', t.title_sr, 'note', t.note, 'url', t.url,
    'owner_id', t.owner_id, 'holder_id', h.id, 'holder', (select full_name from public.people where id = h.id),
    'owner', (select full_name from public.people where id = t.owner_id), 'away', h.id is distinct from t.owner_id,
    'mine', coalesce(h.id = app.me(), false), 'owner_me', coalesce(t.owner_id = app.me(), false),
    'to_check', coalesce(t.check_by = app.me() and t.status = 'waiting_check', false),
    'checker', (select full_name from public.people where id = t.check_by), 'created_by', t.created_by,
    'due_now', t.due_now, 'due_on', t.due_on, 'due_time', to_char(t.due_time, 'HH24:MI'),
    'needs_photo', t.needs_photo, 'photo', t.photo_path, 'status', t.status, 'stuck_reason', t.stuck_reason,
    'missed', t.status = 'done' and exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'missed'),
    'done_on', (t.done_at at time zone 'Europe/Belgrade')::date,
    'events', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'what', e.what, 'note', e.note,
                 'by', (select full_name from public.people where id = e.by_id), 'to', (select full_name from public.people where id = e.to_person)) order by e.at, e.id), '[]'::jsonb)
                 from public.task_events e where e.task_id = t.id))
  from h
$$;

-- a task given to someone never drops out of their list, also while a lead holds it for the day
create or replace function public.my_tasks() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.task_json(t) order by t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and (
       (t.status in ('open', 'stuck') and (app.task_holder(t) = app.me() or (t.owner_id = app.me() and t.kind in ('manual', 'recurring'))) and app.task_live(t))
    or (t.status = 'waiting_check' and (t.check_by = app.me() or t.owner_id = app.me()))
    or (t.status = 'done' and t.done_by = app.me() and (t.done_at at time zone 'Europe/Belgrade')::date = (now() at time zone 'Europe/Belgrade')::date))
$$;

-- M13: a career wish is between the person, the GM and group HR
create function app.private_task(k text, owner uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(k like 'career:%', false) and owner is distinct from app.me() and not coalesce(app.is_group_hr() or app.is_owner(), false) $$;
revoke all on function app.private_task(text, uuid) from public, anon;
grant execute on function app.private_task(text, uuid) to authenticated;
drop policy tasks_sel on public.tasks;
create policy tasks_sel on public.tasks for select to authenticated
  using (app.sees_task(owner_id, check_by, created_by, restaurant_id) and not app.private_task(source_key, owner_id));

create or replace function public.team_tasks(rid uuid default null) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status <> 'stuck', t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and t.restaurant_id is not null and (team_tasks.rid is null or t.restaurant_id = team_tasks.rid)
     and app.task_level(app.me(), t.restaurant_id) in (2, 3) and app.manages(t.restaurant_id)
     and not app.private_task(t.source_key, t.owner_id)
     and (t.status <> 'done' and app.task_live(t) or (t.done_at at time zone 'Europe/Belgrade')::date = (now() at time zone 'Europe/Belgrade')::date
          or (t.done_at > now() - interval '7 days' and t.done_by is null and exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'missed')))
$$;

-- M19: whoever was handed a repair (lead or above) can record it as done
create function app.holds_issue(iid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.tasks t where t.source_key = 'issue:' || iid and t.status <> 'done' and app.task_holder(t) = app.me()
                   and coalesce(app.task_level(app.me(), t.restaurant_id), 0) >= 1)
$$;
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item)) then$a$,
  $b$app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item) or (not i.injury and app.holds_issue(i.id))) then$b$);
select pg_temp.patch('app.issue_json(public.ops_issues)'::regprocedure,
  $a$'can_close', app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item),$a$,
  $b$'can_close', app.sees_kitchen_reading(i.restaurant_id, i.status, i.injury, i.check_item) or (not i.injury and i.status = 'open' and app.holds_issue(i.id)),$b$);

-- =============================================================================================================================
-- M6, M16. reminders: only while at work, one message a person a run, one step-up a lead a day; training waits for leave.
create function app.near_shift(pid uuid, p_now timestamptz) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  with d as (select (p_now at time zone 'Europe/Belgrade')::date as day)
  select not app.off_today(pid, d.day) and case
    when exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and p_now between s.start_at - interval '1 hour' and s.end_at + interval '1 hour') then true
    when exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.work_date = d.day) then false
    else not app.away(pid, d.day) end
    from d
$$;

create or replace function app.task_overdue_push(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told_ timestamptz; sent int := 0;
  rem jsonb := '{}'; esc jsonb := '{}'; r record; n int;
begin
  -- records fixed since: the derived row is finished
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'derived' and t.status <> 'done' and not app.task_live(t);
  -- a day later closed all day: its recurring tasks fall away
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'recurring' and t.status in ('open', 'stuck')
    and exists (select 1 from public.daily_closes c where c.restaurant_id = t.restaurant_id and c.business_date = t.due_on and c.closed_all_day);
  -- training waits while its person is on leave or sick: 7 days again from their return
  update public.tasks t set due_on = greatest(t.due_on, app.task_today() + 7)
   where t.kind = 'training' and t.status <> 'done' and app.off_today(t.owner_id, app.task_today());
  -- away: note it once per task and day
  insert into public.task_events (task_id, what, to_person, note)
  select t.id, 'away_moved', app.task_holder(t), 'away' from public.tasks t
   where t.status in ('open', 'stuck') and app.task_holder(t) <> t.owner_id
     and not exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'away_moved' and e.to_person = app.task_holder(t)
                       and e.at > p_now - interval '20 hours');
  if extract(hour from local_) not between 8 and 21 then return 0; end if;
  -- moved: one message to whoever holds them now and one to the owner (not to someone on leave or sick), once per task
  for r in
    with fresh as (select e.id, e.task_id, e.to_person, t.owner_id from public.task_events e join public.tasks t on t.id = e.task_id
                    where e.what = 'away_moved' and not e.told and t.status in ('open', 'stuck') and app.task_holder(t) = e.to_person
                      and not exists (select 1 from public.task_events o where o.task_id = e.task_id and o.what = 'away_moved' and o.to_person = e.to_person and o.told))
    select 'new' as k, to_person as who, count(distinct task_id) as n from fresh group by to_person
    union all select 'old', owner_id, count(distinct task_id) from fresh where not app.off_today(owner_id, app.task_today()) group by owner_id loop
    perform app.notify(r.who, 'task', 'moved:' || r.k || ':' || to_char(local_, 'YYYYMMDDHH24'),
      case when r.k = 'new' then 'Tasks moved to you' else 'A colleague has your tasks today' end,
      case when r.k = 'new' then r.n || ' moved to you because the owner is away. Open Tasks.' else r.n || ' of yours moved to a colleague while you are away.' end,
      case when r.k = 'new' then 'Zadaci su prešli na tebe' else 'Kolega danas ima tvoje zadatke' end,
      case when r.k = 'new' then 'Broj zadataka: ' || r.n || '. Vlasnik nije tu. Otvori Zadatke.' else 'Broj tvojih zadataka kod kolege dok nisi tu: ' || r.n || '.' end, '#/tasks');
  end loop;
  update public.task_events set told = true where what = 'away_moved' and not told;

  for x in select * from public.tasks t where t.status in ('open', 'stuck') and coalesce(t.source_key, '') not like 'skill:%' and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + coalesce(t.due_time, time '23:59') < local_ end order by t.due_on, t.created_at loop
    h := app.task_holder(x);
    select min(e.at) into told_ from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h;   -- once per holder
    if told_ is null then
      continue when not app.near_shift(h, p_now);
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
      rem := rem || jsonb_build_object(h::text, coalesce(rem -> h::text, '[]') || to_jsonb(x.id));
      sent := sent + 1;
    elsif told_ <= p_now - (case when x.due_now then interval '2 hours' else interval '20 hours' end)
          and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'escalated') then
      lv := app.task_level(h, x.restaurant_id);
      up := case when x.restaurant_id is null or lv = 5 then null
                 when lv = 3 then null
                 when lv = 2 then nullif(app.task_gm(x.restaurant_id, local_::date, array[h]), h)
                 else app.task_boss(x.restaurant_id, local_::date, array[h]) end;
      continue when up is not null and not app.near_shift(up, p_now);
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'escalated', up);
      if up is not null then esc := esc || jsonb_build_object(up::text, coalesce(esc -> up::text, '[]') || to_jsonb(x.id)); end if;
      -- owners hear only of money and legal matters
      if app.money_key(x.source_key) then perform app.tell_owners(x, 'A task is still overdue', 'Zadatak i dalje kasni'); end if;
      sent := sent + 1;
    end if;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(rem) loop
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is overdue', 'Zadatak kasni');
    else
      perform app.notify(r.who, 'task', 'overdue:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are overdue', 'Open Tasks to see them.',
        'Zadaci kasne: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(esc) loop
    continue when exists (select 1 from public.notifications o where o.person_id = r.who and o.kind = 'task' and o.ref = 'esc:' || local_::date);
    n := jsonb_array_length(r.ids);
    perform app.notify(r.who, 'task', 'esc:' || local_::date, case when n = 1 then 'A task is still overdue' else n || ' tasks in your team are overdue' end,
      'Open Tasks, Team to see them.', case when n = 1 then 'Zadatak i dalje kasni' else 'Zadaci u tvom timu kasne: ' || n end, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
  end loop;
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  return sent;
end $$;

-- =============================================================================================================================
-- M15. at most 3 open pieces of training; one "new things to read" message a day.
create function app.training_open(pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select count(*)::int from public.tasks where kind = 'training' and status <> 'done' and owner_id = pid and source_key ~ '^(sop|quiz|skill):' and source_key not like '%:re:%'
$$;

create function app.training_tell(pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare ref_ text := 'day:' || app.task_today(); n int;
begin
  if app.off_today(pid, app.task_today()) then return; end if;
  if exists (select 1 from public.notifications where person_id = pid and kind = 'training' and ref = ref_ and (read_at is not null or push_state <> 'waiting')) then return; end if;
  select count(*) into n from public.tasks where kind = 'training' and status <> 'done' and owner_id = pid;
  if n = 0 then return; end if;
  perform app.notify(pid, 'training', ref_, 'New training for you', case when n = 1 then 'You have 1 thing to do. Open Tasks.' else 'You have ' || n || ' new things to read. Open Tasks.' end,
    'Nova obuka za tebe', case when n = 1 then 'Imaš 1 novu stvar. Otvori Zadatke.' else 'Nove stvari za čitanje: ' || n || '. Otvori Zadatke.' end, '#/tasks');
end $$;

drop function app.sop_make_tasks(uuid);
create function app.sop_make_tasks(sid uuid default null, only_person uuid default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare s public.sops; a record; t public.tasks; made int := 0; told uuid[] := '{}'; who uuid;
begin
  -- critical procedures first, then the oldest
  for s in select * from public.sops x where x.status = 'published' and (sid is null or x.id = sid)
      order by (x.steps @> '[{"critical": true}]') desc, x.published_at, x.title loop
    delete from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.source_key like 'sop:' || s.id || ':%'
       and k.source_key not like '%:re:%' and k.source_key not like '%:path'
       and not exists (select 1 from app.sop_audience(s) u where u.person_id = k.owner_id);
    for a in select u.* from app.sop_audience(s, only_person) u
        where not exists (select 1 from public.sop_reads r where r.sop_id = s.id and r.person_id = u.person_id and r.version >= s.required_version)
          and not exists (select 1 from public.tasks k where k.status <> 'done' and k.kind = 'training' and k.owner_id = u.person_id
                            and k.source_key like 'sop:' || s.id || ':%') loop
      continue when app.training_open(a.person_id) >= 3;   -- the next ones open as earlier ones are done
      insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
      values (a.restaurant_id, 'training', 'sop:' || s.id || ':' || a.person_id || ':' || s.required_version,
              left('Read SOP: ' || s.title, 160), left('Pročitaj SOP: ' || coalesce(nullif(s.title_sr, ''), s.title), 160),
              '#/academy/sop?id=' || s.id, a.person_id, s.published_by, app.task_today() + 7)
      on conflict (source_key) where source_key is not null do nothing returning * into t;
      if found then
        perform app.task_log(t.id, 'created', a.person_id);
        if not a.person_id = any (told) then told := told || a.person_id; end if;
        made := made + 1;
      end if;
    end loop;
  end loop;
  foreach who in array told loop perform app.training_tell(who); end loop;
  return made;
end $$;
revoke all on function app.sop_make_tasks(uuid, uuid) from public, anon, authenticated;

-- a confirmed reading makes room for the next one
select pg_temp.patch('public.confirm_sop_read(uuid,text,int)'::regprocedure,
  $a$  perform app.path_sync(me_);$a$, $b$  perform app.path_sync(me_);
  perform app.sop_make_tasks(null, me_);$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$  select count(*) into n from app.path_items(pid) q where not app.item_done(q.t, q.id, pid)
     and exists (select 1 from public.tasks x where x.kind = 'training' and x.status <> 'done' and x.owner_id = pid and x.source_key like app.item_prefix(q.t, q.id, pid) || '%');$a$,
  $b$  n := app.training_open(pid);$b$);
select pg_temp.patch('app.ac_task(uuid,uuid,text,text,text,text,uuid)'::regprocedure,
  $a$perform app.task_tell(pid, t, 'New training task', 'Novi zadatak za obuku');$a$,
  $b$if k like 'skillok:%' then
    if not app.off_today(pid, app.task_today()) then perform app.task_tell(pid, t, 'New training task', 'Novi zadatak za obuku'); end if;
  else perform app.training_tell(pid); end if;$b$);

-- M20. "get checked off" also asks someone to watch
create function app.watch_task(sid uuid, pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people; s public.skills; who uuid; t public.tasks;
begin
  select * into p from public.people where id = pid;
  select * into s from public.skills where id = sid and status = 'active';
  if p.id is null or s.id is null then return; end if;
  select x.id into who from public.people x join public.departments dp on dp.id = x.lead_department and dp.restaurant_id = p.restaurant_id
   where x.restaurant_id = p.restaurant_id and x.id <> pid and not app.away(x.id, app.task_today())
     and case when s.dept in ('all', 'management') then dp.id = p.department_id else dp.name ~* app.dept_re(s.dept) end order by x.id limit 1;
  who := coalesce(who, app.task_boss(p.restaurant_id, app.task_today(), array[pid]));
  if who is null or who = pid then return; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
  values (p.restaurant_id, 'manual', 'watch:' || sid || ':' || pid, left('Watch ' || p.full_name || ': ' || s.title, 160),
          left('Posmatraj (' || p.full_name || '): ' || coalesce(nullif(s.title_sr, ''), s.title), 160), '#/academy/signoff?skill=' || sid || '&person=' || pid, who, app.task_today() + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is null then return; end if;
  perform app.task_log(t.id, 'created', who);
  perform app.task_tell(who, t, 'Someone needs a practical check', 'Neko čeka praktičnu proveru');
end $$;
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$      n := n + 1; made := made + 1;$a$,
  $b$      n := n + 1; made := made + 1;
      if i.t = 'skill' then perform app.watch_task(i.id, pid); end if;$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$  return made;$a$,
  $b$  delete from public.tasks w where w.source_key like 'watch:%:' || pid and w.status <> 'done'
     and not exists (select 1 from public.tasks l where l.owner_id = pid and l.status <> 'done' and l.source_key like 'skill:' || split_part(w.source_key, ':', 2) || ':%');
  return made;$b$);
select pg_temp.patch('public.sign_off_skill(uuid,uuid,text,date,text)'::regprocedure,
  $a$  perform app.recheck_tasks();$a$,
  $b$  perform app.ac_close('watch:' || p_skill || ':' || p_person, me_);
  perform app.recheck_tasks();$b$);
select pg_temp.patch('public.archive_skill(uuid)'::regprocedure,
  $a$source_key like 'skill:' || p_id || ':%'$a$, $b$source_key like 'skill:' || p_id || ':%' or source_key like 'watch:' || p_id || ':%'$b$);
-- names stay off lock screens
select pg_temp.patch('app.task_tell(uuid,public.tasks,text,text)'::regprocedure, '^(tries|recheck|career):', '^(tries|recheck|career|watch):');

-- =============================================================================================================================
-- M7. what was tested is kept with the result
alter table public.check_results add column snapshot jsonb;
alter table public.skill_checks add column snapshot jsonb;
create function app.check_snap() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  select jsonb_build_object('title', title, 'title_sr', title_sr, 'version', version, 'pass_mark', pass_mark, 'questions', questions)
    into new.snapshot from public.checks where id = new.check_id;
  return new;
end $$;
create function app.skill_snap() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  select jsonb_build_object('title', title, 'title_sr', title_sr, 'points', points) into new.snapshot from public.skills where id = new.skill_id;
  return new;
end $$;
create trigger check_snap before insert on public.check_results for each row execute function app.check_snap();
create trigger skill_snap before insert on public.skill_checks for each row execute function app.skill_snap();
update public.check_results r set snapshot = jsonb_build_object('title', c.title, 'title_sr', c.title_sr, 'version', c.version, 'pass_mark', c.pass_mark, 'questions', c.questions) from public.checks c where c.id = r.check_id;
update public.skill_checks r set snapshot = jsonb_build_object('title', s.title, 'title_sr', s.title_sr, 'points', s.points) from public.skills s where s.id = r.skill_id;
select pg_temp.patch('public.skill_check_get(uuid)'::regprocedure, $a$'points', s.points,$a$, $b$'points', coalesce(c.snapshot -> 'points', s.points),$b$);

-- =============================================================================================================================
-- H5. a department lead sees their own people as done / not yet; never scores. For others only the skills they may sign.
create function app.leads_person(pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from app.lead_dept() l join public.people p on p.id = pid and (p.department_id = l.dep) where app.works_at(pid, l.rid))
$$;
create function app.lead_skill(d text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = l.dep where d in ('all', 'management') or dp.name ~* app.dept_re(d))
$$;
alter function public.passport(uuid) rename to passport_full;
alter function public.passport_full(uuid) set schema app;
revoke all on function app.passport_full(uuid) from public, anon, authenticated;
create function public.passport(p_person uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare j jsonb; pid uuid := coalesce(p_person, app.me()); p public.people; mine_dept boolean;
begin
  j := app.passport_full(p_person);   -- raises for someone with no access at all
  select * into p from public.people where id = pid;
  if pid = app.me() or app.manages(p.restaurant_id) or app.ac_group() then return j; end if;
  mine_dept := app.leads_person(pid);
  j := j || jsonb_build_object('limited', true,
    'skills', (select coalesce(jsonb_agg(x - 'note'), '[]') from jsonb_array_elements(j -> 'skills') x
                where mine_dept or exists (select 1 from public.skills s where s.id = (x ->> 'id')::uuid and app.lead_skill(s.dept))));
  if mine_dept then
    return j || jsonb_build_object('checks', (select coalesce(jsonb_agg(x - 'score'), '[]') from jsonb_array_elements(j -> 'checks') x));
  end if;
  return j || jsonb_build_object('checks', '[]'::jsonb, 'sops', '[]'::jsonb, 'paths', '[]'::jsonb, 'stuck', '[]'::jsonb);
end $$;
revoke all on function public.passport(uuid) from public, anon;
grant execute on function public.passport(uuid) to authenticated;

-- M21. needed skills: seen on the rota and in Team training
create function public.rota_skill_gaps(p_rid uuid, p_week date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or not (app.manages(p_rid) or app.can(p_rid, 'rota_edit', 1)) then raise exception 'Only a manager sees this' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('person_id', g.person_id, 'name', g.name, 'day', g.work_date, 'skills', g.miss) order by g.work_date, g.name), '[]'::jsonb)
    from (select s.person_id, p.full_name as name, s.work_date,
                 app.skill_missing(p_rid, coalesce(s.job_title, p.job_title), coalesce(s.department_id, p.department_id), p.id) as miss
            from public.shifts s join public.people p on p.id = s.person_id
           where s.restaurant_id = p_rid and s.kind = 'work' and s.work_date between p_week and p_week + 6) g
   where g.miss is not null);
end $$;

select pg_temp.patch('public.team_training(uuid)'::regprocedure,
  $a$from public.skills s join lateral (select c.again_on from public.skill_checks c where c.skill_id = s.id and c.person_id = p.id order by c.at desc limit 1) l on true$a$,
  $b$from public.skills s left join lateral (select c.again_on from public.skill_checks c where c.skill_id = s.id and c.person_id = p.id order by c.at desc limit 1) l on true$b$);
select pg_temp.patch('public.team_training(uuid)'::regprocedure,
  $a$(y.st in ('due', 'again', 'waiting', 'practise') or l.again_on <= app.task_today() + 30)$a$,
  $b$(y.st in ('due', 'again', 'waiting', 'practise') or l.again_on <= app.task_today() + 30
         or (y.st = 'none' and (exists (select 1 from public.skill_needs n where n.skill_id = s.id and n.restaurant_id = p_rid and (lower(n.job_title) = lower(btrim(p.job_title)) or n.department_id = p.department_id))
              or exists (select 1 from app.path_items(p.id) i where i.t = 'skill' and i.id = s.id))))$b$);
select pg_temp.patch('public.team_training(uuid)'::regprocedure,
  $a$k.owner_id = p.id and k.due_on < app.task_today()$a$, $b$k.owner_id = p.id and k.due_on < app.task_today() and k.source_key not like 'skill:%'$b$);

-- =============================================================================================================================
-- M9. thanks give XP only between people who worked a shift together in the last 14 days, once a week per pair.
create function app.worked_together(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.shifts x join public.shifts y on y.restaurant_id = x.restaurant_id and y.work_date = x.work_date and y.kind = 'work'
                  where x.person_id = a and y.person_id = b and x.kind = 'work' and x.work_date between app.task_today() - 14 and app.task_today())
    -- salaried people are not on the rota: their restaurant's shifts count
    or exists (select 1 from public.people o, public.shifts y where o.off_rota and ((o.id = a and y.person_id = b) or (o.id = b and y.person_id = a))
                  and y.restaurant_id = o.restaurant_id and y.kind = 'work' and y.work_date between app.task_today() - 14 and app.task_today())
    or exists (select 1 from public.people o, public.people q where o.id = a and q.id = b and o.off_rota and q.off_rota and o.restaurant_id = q.restaurant_id)
$$;
select pg_temp.patch('public.give_thanks(uuid,text,text)'::regprocedure,
  $a$  if (select count(*) from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and app.rc_week(h.at) = app.rc_week(now())) < 3 then$a$,
  $b$  perform pg_advisory_xact_lock(hashtext('xp:' || p_to));
  if (select count(*) from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and app.rc_week(h.at) = app.rc_week(now())) < 3
     and app.worked_together(me_, p_to)
     and not exists (select 1 from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and h.from_id = me_ and h.at > now() - interval '7 days') then$b$);
-- L: shout-out XP: at most 2 a week for one person, whoever gives them
select pg_temp.patch('public.shout_out(uuid,text)'::regprocedure,
  $a$  perform app.xp_give(p_person, 'shout', sid::text, 25);$a$,
  $b$  perform pg_advisory_xact_lock(hashtext('xp:' || p_person));
  if (select count(*) from public.xp_ledger l where l.person_id = p_person and l.source = 'shout' and app.rc_week(l.at) = app.rc_week(now())) < 2 then
    perform app.xp_give(p_person, 'shout', sid::text, 25);
  end if;$b$);

-- M23. milestones already past are added quietly (no messages, nothing on the wall)
create or replace function app.loyalty_award() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare x record; n int := 0; was boolean := app.rc_quiet(); quiet boolean;
begin
  for x in select d.* from app.loyalty_dates() d where d.day <= app.task_today()
      and not exists (select 1 from public.xp_ledger l where l.person_id = d.person_id and l.source = 'loyalty' and l.ref = d.k) order by d.person_id, d.day loop
    quiet := was or x.day < app.task_today() - 1;
    perform set_config('app.recog_quiet', case when quiet then '1' else '' end, true);
    if app.xp_give(x.person_id, 'loyalty', x.k, x.xp, case when quiet then x.day::timestamptz else now() end) then n := n + 1; end if;
  end loop;
  perform set_config('app.recog_quiet', case when was then '1' else '' end, true);
  return n;
end $$;

-- M24. a new challenge is seen: one Today card, the team wall, My journey
create table public.challenge_seen (
  challenge_id uuid not null references public.challenges(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  day date not null,
  primary key (challenge_id, person_id));
alter table public.challenge_seen enable row level security;
revoke all on public.challenge_seen from public, anon, authenticated;

create function app.my_challenges(pid uuid) returns setof public.challenges
language sql stable security definer set search_path = public, pg_temp as $$
  select c.* from public.challenges c where c.status = 'active' and c.ends_on >= app.task_today() and pid in (select app.challenge_team(c)) order by c.created_at desc
$$;
select pg_temp.patch('public.my_journey(uuid)'::regprocedure,
  $a$    update public.thanks set seen_at = now()$a$,
  $b$    j := j || jsonb_build_object('challenges', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'ends_on', c.ends_on, 'restaurant_id', c.restaurant_id,
          'goal', c.goal, 'done', s.done, 'total', s.total)), '[]'::jsonb) from app.my_challenges(me_) c cross join lateral app.challenge_state(c) s));
    update public.thanks set seen_at = now()$b$);
select pg_temp.patch('public.team_wall(uuid)'::regprocedure,
  $a$from public.challenges c where c.restaurant_id = p_rid and c.status = 'won')$a$,
  $b$from public.challenges c where c.restaurant_id = p_rid and c.status = 'won'
          union all select 'challenge_new', c.created_at, jsonb_build_object('title', c.title, 'team', (select name from public.departments where id = c.department_id), 'until', c.ends_on)
            from public.challenges c where c.restaurant_id = p_rid and c.status = 'active')$b$);

create or replace function public.recog_today() returns jsonb
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare me_ uuid := app.me(); n int; x record; c public.challenges;
begin
  if me_ is null then return null; end if;
  select count(*) into n from public.reward_requests q join public.rewards w on w.id = q.reward_id
   where q.status = 'requested' and q.person_id <> me_ and app.may_decide(q.restaurant_id, w.by_group)
     and (w.by_group or app.is_gm(q.restaurant_id) or app.no_other_gm(q.restaurant_id, q.person_id));
  if n > 0 then return jsonb_build_object('kind', 'approve', 'n', n); end if;
  if exists (select 1 from public.reward_requests where person_id = me_ and status = 'handed') then return jsonb_build_object('kind', 'received'); end if;
  select count(*) into n from public.thanks where to_id = me_ and seen_at is null and at > now() - interval '14 days';
  if n > 0 then return jsonb_build_object('kind', 'thanks', 'n', n); end if;
  -- a new challenge: on Today for the day it is first seen
  select y.* into c from app.my_challenges(me_) y where y.created_by is distinct from me_
     and not exists (select 1 from public.challenge_seen v where v.challenge_id = y.id and v.person_id = me_ and v.day < app.task_today()) limit 1;
  if c.id is not null then
    insert into public.challenge_seen (challenge_id, person_id, day) values (c.id, me_, app.task_today()) on conflict do nothing;
    return jsonb_build_object('kind', 'challenge', 'title', c.title, 'until', c.ends_on, 'restaurant_id', c.restaurant_id);
  end if;
  select p.full_name as name, d.k, d.day, d.person_id into x from app.loyalty_dates() d join public.people p on p.id = d.person_id
   where d.day between app.task_today() - 2 and app.task_today() + 7 and d.person_id <> me_ and (app.manages(d.restaurant_id) or app.is_gm(d.restaurant_id))
   order by d.day < app.task_today(), d.day, p.full_name limit 1;
  if x.person_id is not null then return jsonb_build_object('kind', 'milestone', 'name', x.name, 'k', x.k, 'day', x.day, 'person_id', x.person_id); end if;
  return null;
end $$;

-- M13. who sees a career wish
select pg_temp.patch('public.career_interest(uuid)'::regprocedure,
  $a$boss := coalesce(app.task_gm(p.restaurant_id, app.task_today(), array[me_]), app.task_hr(app.task_today(), array[me_]));$a$,
  $b$boss := coalesce((select ra.person_id from public.role_assignments ra where ra.restaurant_id = p.restaurant_id and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id <> me_
                     order by app.away(ra.person_id, app.task_today()), ra.person_id limit 1), app.task_hr(app.task_today(), array[me_]));$b$);
select pg_temp.patch('public.my_journey(uuid)'::regprocedure,
  $a$'interested', i.person_id is not null,$a$,
  $b$'interested', i.person_id is not null and (mine or app.ac_group() or app.is_gm(p.restaurant_id)),$b$);

-- =============================================================================================================================
-- M22. the cup: a restaurant is ranked with at least 5 active people, an audit and training; a missing part counts 0.
select pg_temp.patch('app.cup_calc(date)'::regprocedure,
  $a$round((xp_part + coalesce(audit, 0) + coalesce(training, 0)) / (1 + (audit is not null)::int + (training is not null)::int), 1) as idx$a$,
  $b$round((xp_part + coalesce(audit, 0) + coalesce(training, 0)) / 3, 1) as idx,
                 case when part.people < 5 then 'people' when audit is null then 'audit' when training is null then 'training' end as why$b$);
select pg_temp.patch('app.cup_calc(date)'::regprocedure,
  $a$'training', training, 'people', people) order by idx desc, name)$a$,
  $b$'training', training, 'people', people, 'why', why) order by (why is null) desc, idx desc, name)$b$);
create or replace function public.cup(p_quarter date default null) returns jsonb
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
                 from jsonb_array_elements(d -> 'rows') with ordinality e(x, n) where n <= places and x ->> 'why' is null and (x ->> 'idx')::numeric > 0),
    'unranked', (select coalesce(jsonb_agg(jsonb_build_object('name', x ->> 'name', 'why', x ->> 'why')), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') x where x ->> 'why' is not null and (nums or app.is_member((x ->> 'restaurant_id')::uuid))),
    'mine', case when nums then (select coalesce(jsonb_agg(jsonb_build_object('name', x ->> 'name', 'idx', x -> 'idx', 'xp_avg', x -> 'xp_avg', 'audit', x -> 'audit', 'training', x -> 'training', 'why', x ->> 'why')), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') x where app.ac_group() or app.is_gm((x ->> 'restaurant_id')::uuid)) else '[]'::jsonb end,
    'teams', d -> 'teams');
end $$;

-- =============================================================================================================================
-- M14. a new restaurant: what is still missing, and a copy of another restaurant's recurring tasks and needed skills.
create function public.restaurant_setup(p_rid uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid)) then raise exception 'The GM, group HR or an owner sets this up' using errcode = '42501'; end if;
  return jsonb_build_object(
    -- departments no published procedure reaches
    'no_sop', (select coalesce(jsonb_agg(d.name order by d.sort_order, d.name), '[]'::jsonb) from public.departments d where d.restaurant_id = p_rid
                 and not exists (select 1 from public.sops s where s.status = 'published' and (s.restaurant_ids is null or p_rid = any (s.restaurant_ids))
                                   and (s.dept = 'all' or d.name ~* app.dept_re(s.dept)))),
    -- procedures whose department this restaurant does not have
    'missing', (select coalesce(jsonb_agg(distinct s.dept), '[]'::jsonb) from public.sops s where s.status = 'published' and s.dept in ('kitchen', 'bar', 'floor', 'stewarding')
                  and cardinality(s.positions) = 0 and (s.restaurant_ids is null or p_rid = any (s.restaurant_ids))
                  and not exists (select 1 from public.departments d where d.restaurant_id = p_rid and d.name ~* app.dept_re(s.dept))),
    'recurring', (select count(*) from public.task_templates t where t.restaurant_id = p_rid and t.active),
    'needs', (select count(*) from public.skill_needs n where n.restaurant_id = p_rid),
    'from', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'recurring', y.t, 'needs', y.n) order by y.t desc, r.name), '[]'::jsonb)
               from public.restaurants r cross join lateral (select (select count(*) from public.task_templates t where t.restaurant_id = r.id and t.active) as t,
                                                                  (select count(*) from public.skill_needs n where n.restaurant_id = r.id) as n) y
              where r.id <> p_rid and r.active and r.kind = 'restaurant' and y.t + y.n > 0 and (app.ac_group() or app.is_gm(r.id) or app.is_gm(p_rid))));
end $$;

create function public.copy_restaurant_setup(p_from uuid, p_to uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int; m int;
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_to)) then raise exception 'The GM, group HR or an owner sets this up' using errcode = '42501'; end if;
  insert into public.task_templates (restaurant_id, title, title_sr, note, dept, rule, sched, weekdays, month_day, due_time, check_done, needs_photo, created_by)
  select p_to, t.title, t.title_sr, t.note, t.dept, case when t.rule = 'person' then 'mod' else t.rule end, t.sched, t.weekdays, t.month_day, t.due_time, t.check_done, t.needs_photo, app.me()
    from public.task_templates t where t.restaurant_id = p_from and t.active
     and not exists (select 1 from public.task_templates o where o.restaurant_id = p_to and o.active and lower(o.title) = lower(t.title));
  get diagnostics n = row_count;
  insert into public.skill_needs (skill_id, restaurant_id, job_title, department_id)
  select k.skill_id, p_to, k.job_title, d2.id from public.skill_needs k join public.skills s on s.id = k.skill_id and s.status = 'active' and (s.restaurant_ids is null or p_to = any (s.restaurant_ids))
    left join public.departments d on d.id = k.department_id
    left join public.departments d2 on d2.restaurant_id = p_to and lower(d2.name) = lower(d.name)
   where k.restaurant_id = p_from and (k.job_title is not null or d2.id is not null)
     and not exists (select 1 from public.skill_needs o where o.restaurant_id = p_to and o.skill_id = k.skill_id and o.job_title is not distinct from k.job_title and o.department_id is not distinct from d2.id);
  get diagnostics m = row_count;
  return n + m;
end $$;

-- =============================================================================================================================
-- M11. the personal data download: tasks and their history too
create function app.task_data_of(pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('title', t.title, 'note', t.note, 'status', t.status, 'created', t.created_at, 'due', t.due_on, 'done', t.done_at,
      'stuck_reason', t.stuck_reason, 'photo', t.photo_path, 'owned_by_them', t.owner_id = pid, 'given_by_them', coalesce(t.created_by = pid, false),
      'checked_by_them', coalesce(t.check_by = pid, false),
      'history', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'what', e.what, 'note', e.note, 'by_them', coalesce(e.by_id = pid, false), 'to_them', coalesce(e.to_person = pid, false)) order by e.at, e.id), '[]')
                    from public.task_events e where e.task_id = t.id)) order by t.created_at), '[]')
    from public.tasks t
   where pid in (t.owner_id, t.created_by, t.check_by, t.done_by) or t.source_key like '%' || pid || '%'
      or exists (select 1 from public.task_events e where e.task_id = t.id and pid in (e.by_id, e.to_person))
$$;
select pg_temp.patch('app.person_data_more(uuid)'::regprocedure, $a$'pin', (select$a$, $b$'tasks', app.task_data_of(pid),
    'pin', (select$b$);
select pg_temp.patch('app.recog_data_of(uuid)'::regprocedure,
  $a$jsonb_build_object('reason', reason, 'at', at) order by at), '[]') from public.shouts$a$,
  $b$jsonb_build_object('reason', reason, 'at', at, 'by', (select full_name from public.people where id = by_id)) order by at), '[]') from public.shouts$b$);
select pg_temp.patch('app.recog_data_of(uuid)'::regprocedure,
  $a$'note', q.note, 'at', q.at)$a$,
  $b$'note', q.note, 'at', q.at, 'decided', q.decided_at, 'handed', q.handed_at, 'received', q.confirmed_at, 'not_received', q.disputed_at, 'their_words', q.dispute_note)$b$);
select pg_temp.patch('app.academy_data_of(uuid)'::regprocedure,
  $a$'passed', r.passed, 'at', r.at)$a$, $b$'passed', r.passed, 'at', r.at, 'wrong', r.wrong, 'tested', r.snapshot)$b$);

-- M12. retention, same periods as for the rest of the record (143): after 10 years the name goes from tasks and assessments
-- are removed. Open tasks about someone who has left are removed at once.
create function app.forget_records(ids uuid[]) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p record; alias text;
begin
  for p in select id, full_name from public.people where id = any (ids) loop
    alias := 'Former employee ' || left(p.id::text, 8);
    update public.tasks set title = replace(title, p.full_name, alias), title_sr = replace(title_sr, p.full_name, alias),
      note = replace(note, p.full_name, alias), stuck_reason = replace(stuck_reason, p.full_name, alias)
     where position(p.full_name in concat_ws(' ', title, title_sr, note, stuck_reason)) > 0;
    update public.task_events set note = replace(note, p.full_name, alias) where position(p.full_name in note) > 0;
  end loop;
  update public.task_events e set note = null from public.tasks t where t.id = e.task_id and t.owner_id = any (ids) and e.note is not null;
  update public.tasks set note = null, stuck_reason = null where owner_id = any (ids);
  delete from public.check_results where person_id = any (ids);
  delete from public.skill_checks where person_id = any (ids);
  delete from public.skill_overrides where person_id = any (ids);
  update public.reward_requests set note = null, dispute_note = null where person_id = any (ids);
end $$;
select pg_temp.patch('app.clean_leavers()'::regprocedure,
  $a$    alter table public.people disable trigger guard_people_names;$a$,
  $b$    perform app.forget_records(ids2);
    alter table public.people disable trigger guard_people_names;$b$);
create function app.leaver_tasks() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  delete from public.tasks k using public.people p
   where p.end_date < app.task_today() and k.status <> 'done' and (k.source_key like 'career:' || p.id || ':%'
      or ((k.source_key like 'tries:%' or k.source_key like 'watch:%') and k.source_key like '%:' || p.id)
      or k.source_key in (select 'recheck:' || c.id from public.skill_checks c where c.person_id = p.id));
end $$;
select pg_temp.patch('app.academy_nightly()'::regprocedure, $a$  perform app.path_sync_all();$a$, $b$  perform app.leaver_tasks();
  perform app.path_sync_all();$b$);
select pg_temp.patch('app.recog_nightly()'::regprocedure, $a$  perform app.loyalty_award();$a$, $b$  perform app.reward_leavers();
  perform app.loyalty_award();$b$);

-- =============================================================================================================================
-- tasks already waiting on someone get their rows
update public.reward_requests set status = status where status in ('requested', 'approved');
do $$ declare r record; begin
  for r in select owner_id, app.try_uuid(split_part(source_key, ':', 2)) as sid from public.tasks where kind = 'training' and status <> 'done' and source_key like 'skill:%' loop
    perform app.watch_task(r.sid, r.owner_id);
  end loop;
end $$;

-- L: the morning jobs run after 08:00 Belgrade
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname in ('belgrade-tasks-make', 'belgrade-sop-tasks', 'belgrade-academy', 'belgrade-recognition');
    perform cron.schedule('belgrade-tasks-make', '0 3-8 * * *', 'select app.make_recurring_tasks()');
    perform cron.schedule('belgrade-sop-tasks', '20 7 * * *', 'select app.sop_make_tasks()');
    perform cron.schedule('belgrade-academy', '35 7 * * *', 'select app.academy_nightly()');
    perform cron.schedule('belgrade-recognition', '50 7 * * *', 'select app.recog_nightly()');
  end if;
end $cron$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('rr_keep_title', 'rc_budget', 'rc_used', 'reward_leavers', 'reward_left', 'reward_tasks', 'money_key', 'key_not_ids', 'tell_owners', 'stuck_tell',
        'holds_issue', 'near_shift', 'training_open', 'training_tell', 'watch_task', 'check_snap', 'skill_snap', 'leads_person', 'lead_skill', 'worked_together',
        'my_challenges', 'task_data_of', 'forget_records', 'leaver_tasks') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace
      and p.proname in ('dispute_reward', 'resolve_reward', 'reward_register', 'manage_task', 'rota_skill_gaps', 'restaurant_setup', 'copy_restaurant_setup') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
