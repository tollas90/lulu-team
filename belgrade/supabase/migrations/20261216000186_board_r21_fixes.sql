-- Board round 21 (Tasks, Academy, Recognition, v106): the HIGH and MEDIUM findings, and the one-line LOWs.
-- H1 the approver or hander never settles a dispute. H2 no answer keys in the data download.
-- H3 practical check-offs do not fill the reading slots; critical and "read again" procedures always open.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000186'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000186 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('public.reward_sent') is not null then
    raise exception 'Migration 20261216000186 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- H1. a dispute is settled by group HR or an owner who neither approved nor handed the reward; owners are told.
-- A refusal needs a reason, and the person may then say it once more.
alter table public.reward_requests add column dispute_count int not null default 0;
update public.reward_requests set dispute_count = 1 where disputed_at is not null;

create function app.may_resolve(q public.reward_requests) returns boolean
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(app.ac_group() and app.me() is distinct from q.person_id and app.me() is distinct from q.decided_by and app.me() is distinct from q.handed_by, false) $$;

create function app.can_dispute(q public.reward_requests) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(q.status = 'handed' and case when q.resolved_at is null then q.handed_at >= now() - interval '7 days'
                  else q.dispute_count < 2 and q.resolved_at >= now() - interval '7 days' end, false)
$$;

-- who settles it: group HR, else an owner, never the person, the approver or the hander
create function app.dispute_to(q public.reward_requests) returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app.task_hr(app.task_today(), array_remove(array[q.person_id, q.decided_by, q.handed_by], null)),
    (select p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.restaurant_id is null and ra.role::text = 'owner' and app.role_live(ra) and not p.is_system
        and not p.id = any (array_remove(array[q.person_id, q.decided_by, q.handed_by], null))
      order by app.away(p.id, app.task_today()), p.id limit 1))
$$;

create function app.owner_ids() returns setof uuid
language sql stable security definer set search_path = public, pg_temp as
$$ select distinct ra.person_id from public.role_assignments ra where ra.restaurant_id is null and ra.role::text = 'owner' and app.role_live(ra) $$;

create or replace function public.dispute_reward(p_id uuid, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; who uuid; rn text;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or app.me() is null or q.person_id <> app.me() then raise exception 'Only the person who asked can say this' using errcode = '42501'; end if;
  if not app.can_dispute(q) then raise exception 'This can no longer be disputed. Talk to your GM' using errcode = '22023'; end if;
  update public.reward_requests set status = 'disputed', disputed_at = now(), dispute_count = dispute_count + 1, resolved_at = null, resolved_by = null,
    dispute_note = nullif(left(btrim(p_note), 300), '') where id = p_id returning * into q;
  select name into rn from public.restaurants where id = q.restaurant_id;
  for who in select app.dispute_to(q) union select app.owner_ids() loop
    perform app.notify(who, 'reward', q.id::text || ':dispute' || q.dispute_count, 'A reward was not received', rn || ': open Rewards to see it.',
      'Nagrada nije stigla', rn || ': otvori Nagrade da vidiš.', '#/rewards');
  end loop;
end $$;

create or replace function public.resolve_reward(p_id uuid, p_refund boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare q public.reward_requests; who uuid; why text := nullif(left(btrim(p_note), 300), ''); rn text;
begin
  select * into q from public.reward_requests where id = p_id for update;
  if q.id is null or not app.may_resolve(q) then
    raise exception 'Group HR or an owner who did not approve or hand over this reward settles it' using errcode = '42501';
  end if;
  if q.status <> 'disputed' then raise exception 'This was decided already' using errcode = '22023'; end if;
  if not coalesce(p_refund, false) and why is null then raise exception 'Say why the points are not returned' using errcode = '22023'; end if;
  update public.reward_requests set status = case when p_refund then 'cancelled' else 'handed' end, resolved_by = app.me(), resolved_at = now(),
    note = coalesce(why, note) where id = p_id;
  if p_refund then perform app.reward_back(q); end if;
  perform app.notify(q.person_id, 'reward', q.id::text || ':resolved' || q.dispute_count, 'Your reward', case when p_refund then 'Your points are back.' else 'Open Rewards to see the answer.' end,
    'Tvoja nagrada', case when p_refund then 'Poeni su ti vraćeni.' else 'Otvori Nagrade da vidiš odgovor.' end, '#/rewards');
  if not coalesce(p_refund, false) then
    select name into rn from public.restaurants where id = q.restaurant_id;
    for who in select app.owner_ids() loop
      perform app.notify(who, 'reward', q.id::text || ':refused' || q.dispute_count, 'A reward complaint was refused', rn || ': open Rewards to see it.',
        'Prigovor na nagradu je odbijen', rn || ': otvori Nagrade da vidiš.', '#/rewards');
    end loop;
  end if;
end $$;

select pg_temp.patch('app.rr_json(public.reward_requests)'::regprocedure,
  $a$'can_dispute', q.person_id = app.me() and q.status = 'handed' and q.resolved_at is null and q.handed_at >= now() - interval '7 days',
    'can_resolve', q.status = 'disputed' and q.person_id <> app.me() and app.may_decide(q.restaurant_id, w.by_group),$a$,
  $b$'can_dispute', q.person_id = app.me() and app.can_dispute(q),
    'can_resolve', q.status = 'disputed' and app.may_resolve(q),$b$);

-- M16. the GM on leave or sick: reward requests go to group HR (handing over: to an acting manager)
create function app.gm_off(rid uuid, not_id uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select not exists (select 1 from public.role_assignments ra where ra.restaurant_id = rid and ra.role::text = 'gm' and app.role_live(ra)
                       and ra.person_id <> not_id and not app.off_today(ra.person_id, app.task_today()))
$$;
create function app.reward_who(q public.reward_requests, stage text) returns uuid
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare w public.rewards; who uuid; d date := app.task_today();
begin
  if stage = 'dispute' then return app.dispute_to(q); end if;
  select * into w from public.rewards where id = q.reward_id;
  if stage = 'hand' then
    if q.decided_by is distinct from q.person_id and not app.off_today(q.decided_by, d) then return q.decided_by; end if;
    who := app.task_boss(q.restaurant_id, d, array[q.person_id]);
    if who is not null and not app.off_today(who, d) then return who; end if;
  elsif not w.by_group then
    select ra.person_id into who from public.role_assignments ra where ra.restaurant_id = q.restaurant_id and ra.role::text = 'gm' and app.role_live(ra)
      and ra.person_id <> q.person_id and not app.off_today(ra.person_id, d) order by app.away(ra.person_id, d), ra.person_id limit 1;
    if who is not null then return who; end if;
  end if;
  return app.task_hr(d, array[q.person_id]);
end $$;

create or replace function app.reward_tasks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare stage text; who uuid; t public.tasks; nm text;
begin
  stage := case new.status when 'requested' then 'approve' when 'approved' then 'hand' when 'disputed' then 'dispute' end;
  update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = app.me()
   where status <> 'done' and source_key like 'reward:' || new.id || ':%' and source_key is distinct from 'reward:' || new.id || ':' || stage;
  if stage is null then return null; end if;
  who := app.reward_who(new, stage);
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

-- the person holding a reward task went on leave or is away on the due day: it moves, with a push
create function app.reward_move() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.tasks; q public.reward_requests; who uuid; n int := 0; d date := app.task_today();
begin
  for t in select * from public.tasks k where k.status in ('open', 'stuck') and k.source_key ~ '^reward:[^:]+:(approve|hand|dispute)$'
      and (app.off_today(k.owner_id, d) or (k.due_on <= d and app.away(k.owner_id, d))) loop
    select * into q from public.reward_requests where id = app.try_uuid(split_part(t.source_key, ':', 2));
    continue when q.id is null;
    who := app.reward_who(q, split_part(t.source_key, ':', 3));
    if who is not null and who <> t.owner_id and app.away(who, d) then who := null; end if;
    if who is null or who = t.owner_id then who := app.task_hr(d, array_remove(array[q.person_id, t.owner_id, case when q.status = 'disputed' then q.handed_by end,
                                                                             case when q.status = 'disputed' then q.decided_by end], null)); end if;
    continue when who is null or who = t.owner_id or app.off_today(who, d);
    update public.tasks set owner_id = who where id = t.id returning * into t;
    perform app.task_log(t.id, 'handed', who);
    perform app.notify(who, 'reward', q.id::text || ':moved', 'A reward waits for you', 'Open Rewards to decide.', 'Nagrada čeka tvoju odluku', 'Otvori Nagrade.', '#/rewards');
    n := n + 1;
  end loop;
  return n;
end $$;

select pg_temp.patch('public.request_reward(uuid)'::regprocedure,
  $a$case when w.by_group or app.no_other_gm(p.restaurant_id, me_) then$a$, $b$case when w.by_group or app.gm_off(p.restaurant_id, me_) then$b$);
select pg_temp.patch('public.request_reward(uuid)'::regprocedure,
  $a$else ra.role::text = 'gm' and ra.restaurant_id = p.restaurant_id end loop$a$,
  $b$else ra.role::text = 'gm' and ra.restaurant_id = p.restaurant_id and not app.off_today(ra.person_id, app.task_today()) end loop$b$);
select pg_temp.patch('public.recog_today()'::regprocedure,
  $a$app.no_other_gm(q.restaurant_id, q.person_id));$a$, $b$app.gm_off(q.restaurant_id, q.person_id));$b$);

-- =============================================================================================================================
-- M4. rewards in payroll: disputed ones wait; what went to payroll is kept at month close; a later refund is a correction line.
create table public.reward_sent (
  id bigint generated always as identity primary key,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  reported_in date not null,
  for_month date not null,
  request_id uuid not null,
  kind text not null check (kind in ('reward', 'correction')),
  person_id uuid not null,
  person text not null,
  payroll_no text,
  employer_id uuid,
  employer text,
  title text not null,
  title_sr text,
  amount numeric not null,
  given date not null,
  received date,
  unique (request_id, kind));
alter table public.reward_sent enable row level security;
revoke all on public.reward_sent from public, anon, authenticated;

-- the lines an open month would report
create function app.reward_lines(rid uuid, p_month date)
returns table (request_id uuid, kind text, for_month date, person_id uuid, person text, payroll_no text, employer_id uuid, employer text,
               title text, title_sr text, amount numeric, given date, received date)
language sql stable security definer set search_path = public, pg_temp as $$
  with m as (select date_trunc('month', p_month)::date as m0),
  q as (select r.*, (r.handed_at at time zone 'Europe/Belgrade')::date as gday from public.reward_requests r where r.restaurant_id = rid and r.handed_at is not null),
  fresh as (
    select q.id as request_id, 'reward'::text as kind, date_trunc('month', q.gday)::date as for_month, q.person_id, q.title, q.title_sr, q.cost_rsd as amount, q.gday as given,
           (q.confirmed_at at time zone 'Europe/Belgrade')::date as received
      from q, m
     where q.status in ('handed', 'received') and not exists (select 1 from public.reward_sent s where s.request_id = q.id and s.kind = 'reward')
       and (date_trunc('month', q.gday)::date = m.m0
            -- left out of an earlier month (it was disputed then): it goes with this one
            or (date_trunc('month', q.gday)::date < m.m0 and exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = date_trunc('month', q.gday)::date)))),
  person as (
    select f.*, p.full_name as person, p.payroll_no, coalesce(p.employer_id, r.company_id) as employer_id
      from fresh f join public.people p on p.id = f.person_id join public.restaurants r on r.id = rid)
  select x.request_id, x.kind, x.for_month, x.person_id, x.person, x.payroll_no, x.employer_id, (select c.name from public.companies c where c.id = x.employer_id),
         x.title, x.title_sr, x.amount, x.given, x.received from person x
  union all
  -- sent before, refunded since
  select s.request_id, 'correction', s.for_month, s.person_id, s.person, s.payroll_no, s.employer_id, s.employer, s.title, s.title_sr, -s.amount, s.given, s.received
    from public.reward_sent s join public.reward_requests q on q.id = s.request_id and q.status = 'cancelled', m
   where s.restaurant_id = rid and s.kind = 'reward' and s.reported_in < m.m0
     and not exists (select 1 from public.reward_sent z where z.request_id = s.request_id and z.kind = 'correction')
$$;

create function app.reward_freeze(rid uuid, p_month date) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into public.reward_sent (restaurant_id, reported_in, for_month, request_id, kind, person_id, person, payroll_no, employer_id, employer, title, title_sr, amount, given, received)
  select rid, date_trunc('month', p_month)::date, l.for_month, l.request_id, l.kind, l.person_id, l.person, l.payroll_no, l.employer_id, l.employer, l.title, l.title_sr, l.amount, l.given, l.received
    from app.reward_lines(rid, p_month) l
  on conflict (request_id, kind) do nothing
$$;
select pg_temp.patch('public.close_payroll_month(uuid,date)'::regprocedure,
  $a$  perform app.payroll_freeze(rid, m0);$a$, $b$  perform app.payroll_freeze(rid, m0);
  perform app.reward_freeze(rid, m0);$b$);
do $$ declare c record; begin
  for c in select restaurant_id, month from public.payroll_closes order by month loop perform app.reward_freeze(c.restaurant_id, c.month); end loop;
end $$;

create function public.reward_payroll(p_rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m date := date_trunc('month', p_month)::date; closed boolean;
begin
  if app.me() is null or not (app.ac_group() or app.is_gm(p_rid)) then raise exception 'Group HR, owners and the GM see the rewards register' using errcode = '42501'; end if;
  closed := exists (select 1 from public.payroll_closes c where c.restaurant_id = p_rid and c.month = m);
  return jsonb_build_object('closed', closed,
    'waiting', (select count(*) from public.reward_requests q where q.restaurant_id = p_rid and q.status = 'disputed'
                  and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date <= m),
    'lines', (select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object('restaurant', (select name from public.restaurants where id = p_rid),
                  -- the PIN receipt may arrive after the close
                  'received', (select (q.confirmed_at at time zone 'Europe/Belgrade')::date from public.reward_requests q where q.id = l.request_id))
                order by l.employer, l.person, l.given), '[]'::jsonb)
              from (select s.request_id, s.kind, s.for_month, s.person_id, s.person, s.payroll_no, s.employer_id, s.employer, s.title, s.title_sr, s.amount, s.given, s.received
                      from public.reward_sent s where closed and s.restaurant_id = p_rid and s.reported_in = m
                    union all select * from app.reward_lines(p_rid, m) where not closed) l));
end $$;
revoke all on function public.reward_payroll(uuid, date) from public, anon;
grant execute on function public.reward_payroll(uuid, date) to authenticated;

select pg_temp.patch('public.reward_register(date,uuid)'::regprocedure,
  $a$'payroll_no', p.payroll_no,$a$,
  $b$'payroll_no', p.payroll_no, 'employer_id', coalesce(p.employer_id, r.company_id), 'employer', (select name from public.companies c where c.id = coalesce(p.employer_id, r.company_id)),$b$);

-- =============================================================================================================================
-- H2. the download shows the person's score and which questions were wrong, never the answer key
create function app.no_key(s jsonb) returns jsonb
language sql immutable as $$
  select case when s is null or jsonb_typeof(s -> 'questions') is distinct from 'array' then s - 'questions'
    else jsonb_set(s, '{questions}', (select coalesce(jsonb_agg(q.v - 'correct' order by q.n), '[]'::jsonb) from jsonb_array_elements(s -> 'questions') with ordinality q(v, n))) end
$$;

select pg_temp.patch('app.academy_data_of(uuid)'::regprocedure, $a$'tested', r.snapshot)$a$, $b$'tested', app.no_key(r.snapshot))$b$);

-- M9. tasks that name the person in the title or note are in the download too. Words other people wrote about their own
-- day (a stuck reason, a history note) are not.
create or replace function app.task_data_of(pid uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  with me_ as (select full_name from public.people where id = pid),
  x as (
    select t.*, (pid in (t.owner_id, t.created_by, t.check_by, t.done_by) or coalesce(t.source_key, '') like '%' || pid || '%'
                 or exists (select 1 from public.task_events e where e.task_id = t.id and pid in (e.by_id, e.to_person))) as party
      from public.tasks t)
  select coalesce(jsonb_agg(case when x.party then jsonb_build_object('title', x.title, 'note', x.note, 'status', x.status, 'created', x.created_at, 'due', x.due_on, 'done', x.done_at,
      'stuck_reason', case when x.owner_id = pid then x.stuck_reason end, 'photo', case when pid in (x.owner_id, x.done_by) then x.photo_path end,
      'owned_by_them', x.owner_id = pid, 'given_by_them', coalesce(x.created_by = pid, false), 'checked_by_them', coalesce(x.check_by = pid, false),
      'history', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'what', e.what, 'note', case when e.by_id = pid or x.owner_id = pid then e.note end,
                            'by_them', coalesce(e.by_id = pid, false), 'to_them', coalesce(e.to_person = pid, false)) order by e.at, e.id), '[]')
                    from public.task_events e where e.task_id = x.id))
      else jsonb_build_object('title', x.title, 'note', x.note, 'created', x.created_at, 'names_them', true) end order by x.created_at), '[]')
    from x, me_
   where x.party or position(lower(me_.full_name) in lower(concat_ws(' ', x.title, x.title_sr, x.note))) > 0
$$;

-- =============================================================================================================================
-- H3. reading slots: only procedures and checks count. Check-offs have their own 3. A critical procedure and a "read again" always open.
create or replace function app.training_open(pid uuid) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select count(*)::int from public.tasks where kind = 'training' and status <> 'done' and owner_id = pid and source_key ~ '^(sop|quiz):' and source_key not like '%:re:%'
$$;
create function app.sop_urgent(sid uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.sops s where s.id = sid and (s.steps @> '[{"critical": true}]'
     or exists (select 1 from public.sop_reads r where r.sop_id = s.id and r.person_id = pid and r.version < s.required_version)))
$$;
select pg_temp.patch('app.sop_make_tasks(uuid,uuid)'::regprocedure,
  $a$continue when app.training_open(a.person_id) >= 3;$a$, $b$continue when app.training_open(a.person_id) >= 3 and not app.sop_urgent(s.id, a.person_id);$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$declare p public.people; i record; nm record; n int;$a$, $b$declare p public.people; i record; nm record; n int; m int;$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$  n := app.training_open(pid);$a$,
  $b$  n := app.training_open(pid);
  select count(*) into m from public.tasks where kind = 'training' and status <> 'done' and owner_id = pid and source_key like 'skill:%';$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$    exit when n >= 3;$a$,
  $b$    continue when case when i.t = 'skill' then m >= 3 else n >= 3 and not (i.t = 'sop' and app.sop_urgent(i.id, pid)) end;$b$);
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$      n := n + 1; made := made + 1;
      if i.t = 'skill' then perform app.watch_task(i.id, pid); end if;$a$,
  $b$      made := made + 1;
      if i.t = 'skill' then m := m + 1; else n := n + 1; end if;$b$);
-- M15. a watch task closed without a sign-off comes back; a new one waits while the lead has 5 new ones today
select pg_temp.patch('app.path_sync(uuid)'::regprocedure,
  $a$  return made;
end$a$,
  $b$  for i in select app.try_uuid(split_part(l.source_key, ':', 2)) as id from public.tasks l
      where l.kind = 'training' and l.status <> 'done' and l.owner_id = pid and l.source_key like 'skill:%' order by l.created_at, l.source_key loop
    perform app.watch_task(i.id, pid);
  end loop;
  return made;
end$b$);

-- M11. watch tasks: at most 5 new ones a lead a day, one push a day
create or replace function app.watch_task(sid uuid, pid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare p public.people; s public.skills; who uuid; t public.tasks; d date := app.task_today(); n int; ref_ text;
begin
  select * into p from public.people where id = pid;
  select * into s from public.skills where id = sid and status = 'active';
  if p.id is null or s.id is null or app.off_today(pid, d) then return; end if;
  if app.skill_state(sid, pid) in ('waiting', 'verified') then return; end if;
  if exists (select 1 from public.tasks k where k.source_key = 'watch:' || sid || ':' || pid and k.status <> 'done') then return; end if;
  select x.id into who from public.people x join public.departments dp on dp.id = x.lead_department and dp.restaurant_id = p.restaurant_id
   where x.restaurant_id = p.restaurant_id and x.id <> pid and not app.away(x.id, d)
     and case when s.dept in ('all', 'management') then dp.id = p.department_id else dp.name ~* app.dept_re(s.dept) end order by x.id limit 1;
  who := coalesce(who, app.task_boss(p.restaurant_id, d, array[pid]));
  if who is null or who = pid then return; end if;
  if (select count(*) from public.task_events e join public.tasks k on k.id = e.task_id
       where k.source_key like 'watch:%' and e.what = 'created' and e.to_person = who and (e.at at time zone 'Europe/Belgrade')::date = d) >= 5 then return; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
  values (p.restaurant_id, 'manual', 'watch:' || sid || ':' || pid, left('Watch ' || p.full_name || ': ' || s.title, 160),
          left('Posmatraj (' || p.full_name || '): ' || coalesce(nullif(s.title_sr, ''), s.title), 160), '#/academy/signoff?skill=' || sid || '&person=' || pid, who, d + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
    where public.tasks.status = 'done'
  returning * into t;
  if t.id is null then return; end if;
  perform app.task_log(t.id, 'created', who);
  ref_ := 'watch:' || d;
  if exists (select 1 from public.notifications where person_id = who and kind = 'task' and ref = ref_ and (read_at is not null or push_state <> 'waiting')) then return; end if;
  select count(*) into n from public.tasks k where k.source_key like 'watch:%' and k.status <> 'done' and k.owner_id = who;
  perform app.notify(who, 'task', ref_, 'Someone needs a practical check', 'Practical checks waiting: ' || n || '. Open Tasks.',
    'Neko čeka praktičnu proveru', 'Praktične provere koje čekaju: ' || n || '. Otvori Zadatke.', '#/tasks');
end $$;

select pg_temp.patch('public.set_task_status(text,text,text,text)'::regprocedure,
  $a$    if t.kind = 'derived' then$a$,
  $b$    if t.source_key like 'watch:%' then raise exception 'Sign it off: the task closes by itself then' using errcode = '22023'; end if;
    if t.kind = 'derived' then$b$);

-- M5. training is paid working time: the push waits for a working day near the shift
create table public.training_waiting (person_id uuid primary key references public.people(id) on delete cascade, since timestamptz not null default now());
alter table public.training_waiting enable row level security;
revoke all on public.training_waiting from public, anon, authenticated;

drop function app.training_tell(uuid);
create function app.training_tell(pid uuid, p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare ref_ text := 'day:' || app.task_today(); n int; r int; d date := (p_now at time zone 'Europe/Belgrade')::date;
begin
  select count(*), count(*) filter (where source_key !~ '^(skill|skillok):') into n, r
    from public.tasks where kind = 'training' and status <> 'done' and owner_id = pid;
  if n = 0 then delete from public.training_waiting where person_id = pid; return; end if;
  if not app.near_shift(pid, p_now) or (extract(hour from p_now at time zone 'Europe/Belgrade') not between 7 and 20
       and not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and p_now between s.start_at - interval '1 hour' and s.end_at)) then
    insert into public.training_waiting (person_id) values (pid) on conflict do nothing;
    return;
  end if;
  delete from public.training_waiting where person_id = pid;
  if exists (select 1 from public.notifications where person_id = pid and kind = 'training' and ref = ref_ and (read_at is not null or push_state <> 'waiting')) then return; end if;
  perform app.notify(pid, 'training', ref_, 'New training for you',
    case when r = 0 then 'Practical checks waiting: ' || n || '. Your lead watches you.' when n = 1 then 'You have 1 thing to do. Open Tasks.' else 'You have ' || r || ' new things to read. Open Tasks.' end
      || ' Do this during your shift (paid time).',
    'Nova obuka za tebe',
    case when r = 0 then 'Praktične provere koje čekaju: ' || n || '. Vođa će te posmatrati.' when n = 1 then 'Imaš 1 novu stvar. Otvori Zadatke.' else 'Nove stvari za čitanje: ' || r || '. Otvori Zadatke.' end
      || ' Uradi ovo u toku smene (plaćeno radno vreme).', '#/tasks');
end $$;

-- =============================================================================================================================
-- M6, H7, M8. the hourly run
alter table public.task_events drop constraint task_events_what_check;
alter table public.task_events add constraint task_events_what_check
  check (what in ('created', 'handed', 'away_moved', 'done', 'checked_ok', 'sent_back', 'stuck', 'unstuck', 'reminded', 'escalated', 'missed', 'owners_told'));
update public.task_events set told = true where what in ('escalated', 'missed');
-- a missed task keeps what was in the way
select pg_temp.patch('app.make_recurring_tasks(boolean,date)'::regprocedure,
  $a$set status = 'done', stuck_reason = null, done_at = now(), done_by = null$a$, $b$set status = 'done', done_at = now(), done_by = null$b$);

-- owners: one push naming the restaurant, leading to their own list
create or replace function app.tell_owners(t public.tasks, en text, sr text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid; rn text;
begin
  select name into rn from public.restaurants where id = t.restaurant_id;
  for who in select app.owner_ids() loop
    perform app.notify(who, 'task', t.id::text, en, concat_ws(': ', rn, case when t.kind = 'derived' then t.title end) || '. Open Tasks to see it.',
      sr, concat_ws(': ', rn, case when t.kind = 'derived' then coalesce(nullif(t.title_sr, ''), t.title) end) || '. Otvori Zadatke da vidiš.', '#/tasks?f=owners');
  end loop;
end $$;

-- M12. what an owner is told about, to open
create function public.owner_tasks() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status <> 'stuck', t.due_on, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.is_owner() and t.status in ('open', 'stuck') and app.task_live(t)
     and (app.money_key(t.source_key) or t.source_key ~ '^reward:[^:]+:dispute$')
     and (t.status = 'stuck' or t.source_key like 'reward:%'
          or exists (select 1 from public.task_events e where e.task_id = t.id and e.what in ('escalated', 'owners_told'))
          or t.due_on + coalesce(t.due_time, time '23:59') < (now() at time zone 'Europe/Belgrade'))
$$;
revoke all on function public.owner_tasks() from public, anon;
grant execute on function public.owner_tasks() to authenticated;

-- a card slip nobody touched: the task is made and the owners hear, the morning after it was due
create function app.slip_chase(p_now timestamptz) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; t public.tasks; i record; k text; who uuid; d date := (p_now at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for c in select x.restaurant_id, x.business_date from public.daily_closes x join public.restaurants r on r.id = x.restaurant_id and r.active
      where not x.closed_all_day and (x.card_payments > 0 or x.net_sales > 0) and x.slip_checked_at is null
        and x.business_date >= date '2026-12-17' and x.business_date between d - 15 and d - 2 order by x.business_date loop
    k := 'slip:' || c.restaurant_id || ':' || c.business_date;
    select * into t from public.tasks where source_key = k;
    if t.id is null then
      who := app.key_holder(k);
      continue when who is null;
      select * into i from app.key_info(k);
      insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, dept, owner_id, due_on)
      values (c.restaurant_id, 'derived', k, i.title, i.title_sr, i.url, i.dept, who, c.business_date + 1) returning * into t;
      perform app.task_log(t.id, 'created', who);
    end if;
    continue when t.status = 'done' or exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'owners_told');
    insert into public.task_events (task_id, at, what, told) values (t.id, p_now, 'owners_told', true);
    perform app.tell_owners(t, 'A card slip is not checked', 'Slip sa terminala nije proveren');
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function app.task_overdue_push(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told_ timestamptz; sent int := 0;
  rem jsonb := '{}'; soon jsonb := '{}'; r record; n int; since timestamptz; due_ timestamp;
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
  -- today's recurring tasks: a reminder at the due time, or 2 hours before closing (the last shift's end) when they have none
  for x in select * from public.tasks t where t.kind = 'recurring' and t.status = 'open' and t.due_on = local_::date order by t.created_at loop
    due_ := case when x.due_time is not null then x.due_on + x.due_time
      else coalesce((select max(s.end_at) at time zone 'Europe/Belgrade' from public.shifts s where s.restaurant_id = x.restaurant_id and s.work_date = x.due_on and s.kind = 'work'),
                    x.due_on + time '22:00') - interval '2 hours' end;
    continue when local_ < due_;
    h := app.task_holder(x);
    continue when exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h);
    continue when not app.near_shift(h, p_now) or (extract(hour from local_) not between 8 and 21
      and not exists (select 1 from public.shifts s where s.person_id = h and s.kind = 'work' and p_now between s.start_at - interval '1 hour' and s.end_at + interval '1 hour'));
    insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
    soon := soon || jsonb_build_object(h::text, coalesce(soon -> h::text, '[]') || to_jsonb(x.id));
    sent := sent + 1;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(soon) loop
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is due', 'Zadatak treba uraditi');
    else
      perform app.notify(r.who, 'task', 'due:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are due', 'Open Tasks to see them.',
        'Zadaci za danas: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
  end loop;
  if extract(hour from local_) not between 8 and 21 then return sent; end if;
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

  perform app.reward_move();
  sent := sent + app.slip_chase(p_now);
  for r in select w.person_id from public.training_waiting w loop perform app.training_tell(r.person_id, p_now); end loop;

  for x in select * from public.tasks t where t.status in ('open', 'stuck') and coalesce(t.source_key, '') not like 'skill:%' and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + coalesce(t.due_time, time '23:59') < local_ end order by t.due_on, t.created_at loop
    h := app.task_holder(x);
    -- a task sent back starts again
    since := coalesce((select max(e.at) from public.task_events e where e.task_id = x.id and e.what = 'sent_back'), '-infinity');
    select min(e.at) into told_ from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h and e.at >= since;   -- once per holder
    if told_ is null then
      continue when not app.near_shift(h, p_now);
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
      rem := rem || jsonb_build_object(h::text, coalesce(rem -> h::text, '[]') || to_jsonb(x.id));
      sent := sent + 1;
    elsif told_ <= p_now - (case when x.due_now then interval '2 hours' else interval '20 hours' end)
          and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'escalated' and e.at >= since) then
      lv := app.task_level(h, x.restaurant_id);
      up := case when x.restaurant_id is null or lv = 5 then null
                 when lv = 3 then null
                 when lv = 2 then nullif(app.task_gm(x.restaurant_id, local_::date, array[h]), h)
                 else app.task_boss(x.restaurant_id, local_::date, array[h]) end;
      continue when up is not null and not app.near_shift(up, p_now);
      insert into public.task_events (task_id, at, what, to_person, told) values (x.id, p_now, 'escalated', up, up is null);
      -- owners hear only of money and legal matters
      if app.money_key(x.source_key) and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'owners_told') then
        perform app.tell_owners(x, 'A task is still overdue', 'Zadatak i dalje kasni');
      end if;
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
  -- every step-up is sent: one digest a lead a run, counting all of today's; a push that failed goes again
  for r in select e.to_person as who from public.task_events e join public.tasks t on t.id = e.task_id
      where e.what = 'escalated' and not e.told and t.status in ('open', 'stuck') group by e.to_person loop
    continue when not app.near_shift(r.who, p_now);
    select count(distinct e.task_id) into n from public.task_events e join public.tasks t on t.id = e.task_id
     where e.what = 'escalated' and e.to_person = r.who and t.status in ('open', 'stuck') and (not e.told or (e.at at time zone 'Europe/Belgrade')::date = local_::date);
    perform app.notify(r.who, 'task', 'esc:' || local_::date, case when n = 1 then 'A task is still overdue' else n || ' tasks in your team are overdue' end,
      'Open Tasks, Team to see them.', case when n = 1 then 'Zadatak i dalje kasni' else 'Zadaci u tvom timu kasne: ' || n end, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where what = 'escalated' and to_person = r.who and not told;
  end loop;
  update public.notifications o set push_state = 'waiting' where o.kind = 'task' and o.ref like 'esc:%' and o.push_state = 'failed' and o.read_at is null
    and o.created_at > p_now - interval '12 hours'
    and not exists (select 1 from public.notifications w where w.person_id = o.person_id and w.kind = o.kind and w.ref = o.ref and w.read_at is null and w.push_state = 'waiting');
  -- missed yesterday: one line to the person above whoever missed it
  for r in
    with m as (select e.id, case when coalesce(app.task_level(t.owner_id, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, local_::date, array[t.owner_id])
                                 else app.task_boss(t.restaurant_id, local_::date, array[t.owner_id]) end as boss, t.owner_id
                 from public.task_events e join public.tasks t on t.id = e.task_id where e.what = 'missed' and not e.told)
    select m.boss as who, count(*) as n, array_agg(m.id) as ids from m where m.boss is not null and m.boss <> m.owner_id group by m.boss loop
    continue when not app.near_shift(r.who, p_now);
    perform app.notify(r.who, 'task', 'missed:' || local_::date, 'Tasks were missed: ' || r.n, 'Open Tasks, Team to see them.',
      'Propušteni zadaci: ' || r.n, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where id = any (r.ids);
  end loop;
  update public.task_events set told = true where what = 'missed' and not told and at < p_now - interval '3 days';
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  return sent;
end $$;

-- =============================================================================================================================
-- M13. the cup: audit 40, training 40, new learning 20, so catching up late does not beat having it all done
create function app.cup_index(xp_part numeric, audit numeric, training numeric) returns numeric
language sql immutable as $$ select round(0.2 * coalesce(xp_part, 0) + 0.4 * coalesce(audit, 0) + 0.4 * coalesce(training, 0), 1) $$;
select pg_temp.patch('app.cup_calc(date)'::regprocedure,
  $a$round((xp_part + coalesce(audit, 0) + coalesce(training, 0)) / 3, 1) as idx$a$, $b$app.cup_index(xp_part, audit, training) as idx$b$);
select pg_temp.patch('public.cup(date)'::regprocedure, $a$'xp_avg', x -> 'xp_avg', 'audit', x -> 'audit', 'training', x -> 'training') else$a$,
  $b$'xp_avg', x -> 'xp_avg', 'xp_part', x -> 'xp_part', 'audit', x -> 'audit', 'training', x -> 'training') else$b$);
select pg_temp.patch('public.cup(date)'::regprocedure, $a$'xp_avg', x -> 'xp_avg', 'audit', x -> 'audit', 'training', x -> 'training', 'why'$a$,
  $b$'xp_avg', x -> 'xp_avg', 'xp_part', x -> 'xp_part', 'audit', x -> 'audit', 'training', x -> 'training', 'why'$b$);

-- L: the hand-over list says who is off today
select pg_temp.patch('public.task_people(text,uuid)'::regprocedure,
  $a$'up', case when creating then false else g.up end)$a$,
  $b$'up', case when creating then false else g.up end, 'off', app.away(p.id, d))$b$);

-- retention: the name also leaves what went to payroll, on the same 10 years
select pg_temp.patch('app.forget_records(uuid[])'::regprocedure,
  $a$    update public.task_events set note = replace(note, p.full_name, alias) where position(p.full_name in note) > 0;$a$,
  $b$    update public.task_events set note = replace(note, p.full_name, alias) where position(p.full_name in note) > 0;
    update public.reward_sent set person = alias where person_id = p.id;$b$);

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('may_resolve', 'can_dispute', 'dispute_to', 'owner_ids', 'gm_off', 'reward_who', 'reward_move', 'reward_lines', 'reward_freeze', 'no_key',
        'sop_urgent', 'training_tell', 'slip_chase', 'cup_index', 'task_data_of', 'training_open', 'watch_task', 'tell_owners', 'task_overdue_push', 'reward_tasks') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- training that waited for a free slot opens now
select app.sop_make_tasks();
select app.path_sync_all();

commit;
