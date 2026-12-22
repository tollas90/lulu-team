-- Board round 22 (v106): the HIGH and MEDIUM findings, and the cheap LOWs.
-- HIGH 1: two failed step-up pushes must never stop the hourly run; every step of the run stands alone.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000187'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000187 is older than one already applied: running it again would undo later fixes';
  end if;
  if to_regclass('app.run_errors') is not null then
    raise exception 'Migration 20261216000187 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- =============================================================================================================================
-- HIGH 1. what one step of the run could not do is kept, and the owners' system check says so
create table app.run_errors (id bigint generated always as identity primary key, at timestamptz not null default now(), step text not null, message text);
alter table app.run_errors enable row level security;
revoke all on app.run_errors from public, anon, authenticated;
create function app.run_error(p_step text, p_message text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  raise warning 'hourly run, %: %', p_step, p_message;
  delete from app.run_errors where at < now() - interval '30 days';
  insert into app.run_errors (step, message) values (p_step, left(p_message, 300));
end $$;
select pg_temp.patch('app.health_check()'::regprocedure, $a$  "check" := 'db_size';$a$, $b$  "check" := 'task_run';
  select count(*)::int, string_agg(distinct split_part(x.step, ' ', 1), ', ') into n, bad from app.run_errors x where x.at > now() - interval '26 hours';
  ok := n = 0;
  detail_en := case when ok then 'The hourly task run finished every step' else 'The hourly task run skipped something: ' || bad end;
  detail_sr := case when ok then 'Satna obrada zadataka je uradila sve korake' else 'Satna obrada zadataka je nešto preskočila: ' || bad end;
  return next;

  "check" := 'db_size';$b$);

create or replace function app.task_overdue_push(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told_ timestamptz; sent int := 0;
  rem jsonb := '{}'; soon jsonb := '{}'; r record; n int; since timestamptz; due_ timestamp;
begin
  begin
  -- records fixed since: the derived row is finished
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'derived' and t.status <> 'done' and not app.task_live(t);
  exception when others then perform app.run_error('records fixed', sqlerrm);
  end;
  begin
  -- a day later closed all day: its recurring tasks fall away
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'recurring' and t.status in ('open', 'stuck')
    and exists (select 1 from public.daily_closes c where c.restaurant_id = t.restaurant_id and c.business_date = t.due_on and c.closed_all_day);
  exception when others then perform app.run_error('closed day', sqlerrm);
  end;
  begin
  -- training waits while its person is on leave or sick: 7 days again from their return
  update public.tasks t set due_on = greatest(t.due_on, app.task_today() + 7)
   where t.kind = 'training' and t.status <> 'done' and app.off_today(t.owner_id, app.task_today());
  exception when others then perform app.run_error('training wait', sqlerrm);
  end;
  begin
  -- away: note it once per task and day
  insert into public.task_events (task_id, what, to_person, note)
  select t.id, 'away_moved', app.task_holder(t), 'away' from public.tasks t
   where t.status in ('open', 'stuck') and app.task_holder(t) <> t.owner_id
     and not exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'away_moved' and e.to_person = app.task_holder(t)
                       and e.at > p_now - interval '20 hours');
  exception when others then perform app.run_error('away note', sqlerrm);
  end;
  -- today's recurring tasks: a reminder at the due time, or 2 hours before closing (the last shift's end) when they have none
  for x in select * from public.tasks t where t.kind = 'recurring' and t.status = 'open' and t.due_on = local_::date order by t.created_at loop
    begin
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
    exception when others then perform app.run_error('reminder ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(soon) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is due', 'Zadatak treba uraditi');
    else
      perform app.notify(r.who, 'task', 'due:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are due', 'Open Tasks to see them.',
        'Zadaci za danas: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('reminder push', sqlerrm);
    end;
  end loop;
  if extract(hour from local_) not between 8 and 21 then return sent; end if;
  begin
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

  exception when others then perform app.run_error('moved tasks', sqlerrm);
  end;
  begin perform app.reward_move(); exception when others then perform app.run_error('reward move', sqlerrm); end;
  begin sent := sent + app.slip_chase(p_now); exception when others then perform app.run_error('slip chase', sqlerrm); end;
  for r in select w.person_id from public.training_waiting w loop
    begin perform app.training_tell(r.person_id, p_now); exception when others then perform app.run_error('training push', sqlerrm); end;
  end loop;

  for x in select * from public.tasks t where t.status in ('open', 'stuck') and coalesce(t.source_key, '') not like 'skill:%' and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + coalesce(t.due_time, time '23:59') < local_ end order by t.due_on, t.created_at loop
    begin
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
    exception when others then perform app.run_error('overdue ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(rem) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is overdue', 'Zadatak kasni');
    else
      perform app.notify(r.who, 'task', 'overdue:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are overdue', 'Open Tasks to see them.',
        'Zadaci kasne: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('overdue push', sqlerrm);
    end;
  end loop;
  -- every step-up is sent: one digest a lead a run, counting all of today's; a push that failed goes again
  for r in select e.to_person as who from public.task_events e join public.tasks t on t.id = e.task_id
      where e.what = 'escalated' and not e.told and t.status in ('open', 'stuck') group by e.to_person loop
    begin
    continue when not app.near_shift(r.who, p_now);
    select count(distinct e.task_id) into n from public.task_events e join public.tasks t on t.id = e.task_id
     where e.what = 'escalated' and e.to_person = r.who and t.status in ('open', 'stuck') and (not e.told or (e.at at time zone 'Europe/Belgrade')::date = local_::date);
    perform app.notify(r.who, 'task', 'esc:' || local_::date, case when n = 1 then 'A task is still overdue' else n || ' tasks in your team are overdue' end,
      'Open Tasks, Team to see them.', case when n = 1 then 'Zadatak i dalje kasni' else 'Zadaci u tvom timu kasne: ' || n end, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where what = 'escalated' and to_person = r.who and not told;
    exception when others then perform app.run_error('step-up digest', sqlerrm);
    end;
  end loop;
  -- a failed step-up push goes again: only the newest failed one for a person and day (two would break the index)
  begin
    update public.notifications o set push_state = 'waiting'
     where o.id in (select distinct on (x2.person_id, x2.kind, x2.ref) x2.id from public.notifications x2
                     where x2.kind = 'task' and x2.ref like 'esc:%' and x2.push_state = 'failed' and x2.read_at is null and x2.created_at > p_now - interval '12 hours'
                     order by x2.person_id, x2.kind, x2.ref, x2.created_at desc, x2.id desc)
       and not exists (select 1 from public.notifications w where w.person_id = o.person_id and w.kind = o.kind and w.ref = o.ref and w.id <> o.id
                         and ((w.read_at is null and w.push_state = 'waiting') or w.created_at > o.created_at));
  exception when others then perform app.run_error('push retry', sqlerrm);
  end;
  -- missed yesterday: one line to the person above whoever missed it
  for r in
    with m as (select e.id, case when coalesce(app.task_level(t.owner_id, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, local_::date, array[t.owner_id])
                                 else app.task_boss(t.restaurant_id, local_::date, array[t.owner_id]) end as boss, t.owner_id
                 from public.task_events e join public.tasks t on t.id = e.task_id where e.what = 'missed' and not e.told)
    select m.boss as who, count(*) as n, array_agg(m.id) as ids from m where m.boss is not null and m.boss <> m.owner_id group by m.boss loop
    begin
    continue when not app.near_shift(r.who, p_now);
    perform app.notify(r.who, 'task', 'missed:' || local_::date, 'Tasks were missed: ' || r.n, 'Open Tasks, Team to see them.',
      'Propušteni zadaci: ' || r.n, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where id = any (r.ids);
    exception when others then perform app.run_error('missed line', sqlerrm);
    end;
  end loop;
  begin
  update public.task_events set told = true where what = 'missed' and not told and at < p_now - interval '3 days';
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  exception when others then perform app.run_error('clean up', sqlerrm);
  end;
  return sent;
end $$;

-- =============================================================================================================================
-- M4. card slips: when the closer and witness are the two managers, the task goes to another manager or GM, else group HR,
-- else an owner; the owners always hear. A check that a later change took back is chased again.
create table app.slip_reset (close_id uuid primary key references public.daily_closes(id) on delete cascade, at timestamptz not null default now());
alter table app.slip_reset enable row level security;
revoke all on app.slip_reset from public, anon, authenticated;
create function app.note_slip_reset() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if old.slip_checked_at is not null and new.slip_checked_at is null then
    insert into app.slip_reset (close_id) values (new.id) on conflict (close_id) do update set at = now();
  end if;
  return null;
end $$;
create trigger zz_slip_reset after update on public.daily_closes for each row execute function app.note_slip_reset();

create or replace function app.slip_chase(p_now timestamptz) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare c record; t public.tasks; i record; k text; who uuid; d date := (p_now at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for c in select x.restaurant_id, x.business_date, z.at as reset_at from public.daily_closes x
      join public.restaurants r on r.id = x.restaurant_id and r.active left join app.slip_reset z on z.close_id = x.id
      where not x.closed_all_day and (x.card_payments > 0 or x.net_sales > 0) and x.slip_checked_at is null
        and x.business_date >= date '2026-12-17' and x.business_date <= d - 2 and (x.business_date >= d - 15 or z.at >= p_now - interval '15 days')
      order by x.business_date loop
    begin
      k := 'slip:' || c.restaurant_id || ':' || c.business_date;
      select * into i from app.key_info(k);
      select * into t from public.tasks where source_key = k;
      if t.id is null or t.status = 'done' or t.owner_id = any (i.not_ids) then
        who := coalesce(app.task_gm(c.restaurant_id, d, i.not_ids), app.task_hr(d, i.not_ids),
                        (select o from app.owner_ids() o where not o = any (i.not_ids) order by app.away(o, d), o limit 1));
        continue when who is null;
        if t.id is null then
          insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, dept, owner_id, due_on)
          values (c.restaurant_id, 'derived', k, i.title, i.title_sr, i.url, i.dept, who, c.business_date + 1) returning * into t;
        else
          update public.tasks set status = 'open', done_at = null, done_by = null, owner_id = who where id = t.id returning * into t;
        end if;
        perform app.task_log(t.id, 'created', who);
      end if;
      continue when exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'owners_told' and e.at >= coalesce(c.reset_at, '-infinity'));
      insert into public.task_events (task_id, at, what, told) values (t.id, p_now, 'owners_told', true);
      perform app.tell_owners(t, 'A card slip is not checked', 'Slip sa terminala nije proveren');
      n := n + 1;
    exception when others then perform app.run_error('slip ' || c.restaurant_id, sqlerrm);
    end;
  end loop;
  return n;
end $$;

-- group HR, the fallback above, can do the check (the closer and witness are still refused)
select pg_temp.patch('public.check_close_slip(uuid,boolean,text)'::regprocedure, $a$     and not app.is_owner() then$a$, $b$     and not app.ac_group() then$b$);

-- =============================================================================================================================
-- M5. "I did not get it" stays open 30 days, and until that month's payroll is closed, whichever is later.
-- (A refund after the close goes into the next month as a correction line, as before.)
create or replace function app.can_dispute(q public.reward_requests) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(q.status = 'handed' and case when q.resolved_at is null then q.handed_at >= now() - interval '30 days'
                    or not exists (select 1 from public.payroll_closes c where c.restaurant_id = q.restaurant_id
                                     and c.month = date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date)
                  else q.dispute_count < 2 and q.resolved_at >= now() - interval '7 days' end, false)
$$;

-- M6. the words of a complaint, and the answer to it, are for the person, group HR and the owners
select pg_temp.patch('app.rr_json(public.reward_requests)'::regprocedure, $a$'at', q.at, 'note', q.note,$a$,
  $b$'at', q.at, 'note', case when q.dispute_count = 0 or q.person_id = app.me() or app.ac_group() then q.note end,$b$);
select pg_temp.patch('app.rr_json(public.reward_requests)'::regprocedure, $a$'dispute_note', q.dispute_note,$a$,
  $b$'dispute_note', case when q.person_id = app.me() or app.ac_group() then q.dispute_note end,$b$);

-- =============================================================================================================================
-- M3. agency and student-service workers are not your employees: not in the benefit-in-kind file, listed apart
select pg_temp.patch('app.reward_lines(uuid,date)'::regprocedure,
  $a$from fresh f join public.people p on p.id = f.person_id join public.restaurants r on r.id = rid)$a$,
  $b$from fresh f join public.people p on p.id = f.person_id join public.restaurants r on r.id = rid where not p.agency)$b$);
-- a šifra typed after the close still reaches the file; each line carries the company's PIB and the Serbian title
select pg_temp.patch('public.reward_payroll(uuid,date)'::regprocedure,
  $a$'restaurant', (select name from public.restaurants where id = p_rid),$a$,
  $b$'restaurant', (select name from public.restaurants where id = p_rid),
                  'payroll_no', coalesce(nullif(btrim(l.payroll_no), ''), (select p.payroll_no from public.people p where p.id = l.person_id)),
                  'pib', (select c.pib from public.companies c where c.id = l.employer_id),$b$);
select pg_temp.patch('public.reward_payroll(uuid,date)'::regprocedure,
  $a$'waiting', (select count(*) from public.reward_requests q where q.restaurant_id = p_rid and q.status = 'disputed'$a$,
  $b$'agency', (select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'person', p.full_name, 'title', q.title, 'title_sr', q.title_sr, 'amount', q.cost_rsd,
                  'given', (q.handed_at at time zone 'Europe/Belgrade')::date, 'restaurant', (select name from public.restaurants where id = p_rid)) order by p.full_name, q.handed_at), '[]'::jsonb)
                 from public.reward_requests q join public.people p on p.id = q.person_id and p.agency
                where q.restaurant_id = p_rid and q.status in ('handed', 'received') and date_trunc('month', q.handed_at at time zone 'Europe/Belgrade')::date = m),
    'waiting', (select count(*) from public.reward_requests q where q.restaurant_id = p_rid and q.status = 'disputed'
                  and not exists (select 1 from public.people a where a.id = q.person_id and a.agency)$b$);

-- =============================================================================================================================
-- M7. training register: who read, passed and was verified, which version and when; people who left stay in it
create function public.training_register(p_rid uuid, p_from date default null, p_to date default null) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if app.me() is null or p_rid is null or not (app.ac_group() or app.manages(p_rid) or app.is_gm(p_rid)) then
    raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501';
  end if;
  return (with x as (
      select 'read' as kind, r.person_id, s.title, s.title_sr, r.version, r.at, null::int as score, null::uuid as by_id
        from public.sop_reads r join public.sops s on s.id = r.sop_id
      union all
      select 'check', r.person_id, c.title, c.title_sr, r.version, r.at, r.score, null
        from public.check_results r join public.checks c on c.id = r.check_id where r.passed
      union all
      select 'skill', k.person_id, s.title, s.title_sr, null, k.at, null, k.by_id
        from public.skill_checks k join public.skills s on s.id = k.skill_id where k.result = 'competent' and k.confirmed_at is not null)
    select coalesce(jsonb_agg(jsonb_build_object('person', p.full_name, 'position', p.job_title, 'left', case when p.end_date < app.task_today() then p.end_date end,
             'kind', x.kind, 'title', x.title, 'title_sr', x.title_sr, 'version', x.version, 'date', (x.at at time zone 'Europe/Belgrade')::date, 'score', x.score,
             'by', (select full_name from public.people where id = x.by_id)) order by p.full_name, p.id, x.at, x.title), '[]'::jsonb)
      from x join public.people p on p.id = x.person_id
     where p.restaurant_id = p_rid and not p.is_system
       and (p_from is null or (x.at at time zone 'Europe/Belgrade')::date >= p_from)
       and (p_to is null or (x.at at time zone 'Europe/Belgrade')::date <= p_to));
end $$;
revoke all on function public.training_register(uuid, date, date) from public, anon;
grant execute on function public.training_register(uuid, date, date) to authenticated;

-- =============================================================================================================================
-- M8. a lead who plans shifts sees who lacks a needed skill, as the GM does; the GM is told of it too
select pg_temp.patch('public.lead_week(date)'::regprocedure, $a$'warnings', app.lead_warnings(l.rid, l.dep, w0),$a$,
  $b$'warnings', app.lead_warnings(l.rid, l.dep, w0),
    'missing', (select coalesce(jsonb_object_agg(p.id, m.miss), '{}'::jsonb) from public.people p
                  cross join lateral (select app.skill_missing(l.rid, p.job_title, l.dep, p.id) as miss) m
                 where p.restaurant_id = l.rid and p.department_id = l.dep and not p.off_rota and not p.is_system and m.miss is not null),
    'gaps', app.lead_gaps(l.rid, l.dep, w0),$b$);
create function app.lead_gaps(rid uuid, dep uuid, w0 date) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('person_id', g.person_id, 'name', g.name, 'day', g.work_date, 'skills', g.miss) order by g.work_date, g.name), '[]'::jsonb)
    from (select s.person_id, p.full_name as name, s.work_date,
                 app.skill_missing(rid, coalesce(s.job_title, p.job_title), coalesce(s.department_id, p.department_id), p.id) as miss
            from public.shifts s join public.people p on p.id = s.person_id
           where s.restaurant_id = rid and p.department_id = dep and s.kind = 'work' and s.work_date between w0 and w0 + 6) g
   where g.miss is not null
$$;
revoke all on function app.lead_gaps(uuid, uuid, date) from public, anon, authenticated;
select pg_temp.patch('app.lead_tell_gm(date)'::regprocedure, $a$  if n = 0 then return; end if;$a$,
  $b$  if jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0)) > 0 then
    perform app.notify(ra.person_id, 'lead_rota', l.rid::text || ':' || w0 || ':skills', 'A shift lacks a needed skill',
        format('%s changed the published rota of the week of %s: shifts lacking a skill: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0))),
        'U smeni fali veština', format('%s je promenio/la objavljen raspored za nedelju od %s: smene kojima fali veština: %s.', (select full_name from public.people where id = app.me()), to_char(w0, 'DD.MM.'), jsonb_array_length(app.lead_gaps(l.rid, l.dep, w0))),
        '#/rota?r=' || l.rid || '&w=' || w0)
      from public.role_assignments ra where ra.restaurant_id = l.rid and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  if n = 0 then return; end if;$b$);

-- M7. a list that was not finished shows who started it
select pg_temp.patch('public.checklist_history(uuid,date)'::regprocedure, $a$left join public.people p on p.id = e.filled_by $a$, $b$left join public.people p on p.id = coalesce(e.filled_by, e.started_by) $b$);

-- L: a lead who still has to pass a check does not open its answers (its writer and whoever publishes it do)
select pg_temp.patch('public.check_edit(uuid)'::regprocedure,
  $a$if c.id is null or not app.sop_may_draft(c.dept, c.restaurant_ids) then return null; end if;$a$,
  $b$if c.id is null or not app.sop_may_draft(c.dept, c.restaurant_ids) then return null; end if;
  if not app.sop_may_publish(c.restaurant_ids) and c.status = 'published' and app.check_visible(c.id) and not app.check_passed(c.id, app.me())
     and app.me() is distinct from c.created_by and app.me() is distinct from c.saved_by then return null; end if;$b$);

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'app'::regnamespace
      and p.proname in ('run_error', 'note_slip_reset', 'slip_chase', 'task_overdue_push', 'can_dispute', 'lead_gaps') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

commit;
