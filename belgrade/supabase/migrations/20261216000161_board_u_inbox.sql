-- Package U (21 Dec): one inbox in three tiers (Act now, Today, This week), a daily digest and the owners' 8:30 message.
-- The inbox page itself is built in the browser from the data it already reads; nothing new is stored.
-- U1 app.inbox_counts(person): how many open things a person has in each tier, for the digest. Approximate on purpose.
-- U2 app.inbox_digest_push(): at 07:00 Belgrade, one notification to each GM and manager who has open things.
-- U3 app.morning_brief_push(): at 08:30 Belgrade, how yesterday went, to owners and the CEO only (was postponed as 132).
-- All three run from the scheduler only: nobody signed in or signed out can call them.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000161'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000161 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- U1. Counts, for the restaurants where the person is GM or manager:
--   Act now   : days of the last 7 not closed; open "fix my hours" asks; an expired health certificate, work permit or
--               "cannot work yet" of someone on today's rota.
--   Today     : closes to confirm as witness or approver; waiting requests for days off; hours unconfirmed for more than
--               2 days (one per restaurant and week); card slips to check.
--   This week : other people warnings; starter checks and monthly feedback due within 3 days; audits left open;
--               restaurants with audit fixes open.
-- As in the app, a Today thing older than 3 days counts as Act now, a This week thing older than 10 days as Today.
-- Not counted (the app may list a few more): rota not published, freed shifts, checklists not done for a week, late staff.
-- The person's own access rules are used: their user id is set for the length of the call and then put back.
create or replace function app.inbox_counts(person uuid) returns table(act int, today int, week int)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  t date := (now() at time zone 'Europe/Belgrade')::date;
  bd date := (now() at time zone 'Europe/Belgrade' - interval '5 hours')::date;  -- the business day, as in the app
  uid uuid; rids uuid[];
  old_sub text := current_setting('request.jwt.claim.sub', true);
  old_claims text := current_setting('request.jwt.claims', true);
  a int := 0; d int := 0; w int := 0; x int; y int; z int;
begin
  select p.user_id into uid from public.people p where p.id = person and (p.end_date is null or p.end_date >= t);
  if uid is null then return query select 0, 0, 0; return; end if;
  select array_agg(r.id) into rids from public.restaurants r
   where not app.is_head_office(r.id) and exists (select 1 from public.role_assignments ra
     where ra.person_id = person and ra.role::text in ('gm', 'manager') and app.role_live(ra)
       and (ra.restaurant_id is null or ra.restaurant_id = r.id));
  if rids is null then return query select 0, 0, 0; return; end if;
  -- managers sign in with a second step, so their rules are read as such
  perform set_config('request.jwt.claim.sub', uid::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', uid, 'aal', 'aal2')::text, true);

  -- missed closes: yesterday always, older days only once the restaurant had closed a day before them
  select count(*) into x from unnest(rids) r(id) cross join generate_series(1, 7) i
   where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = bd - i)
     and (i = 1 or exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date between bd - 8 and bd - i - 1));
  a := a + x;
  select count(*) into x from public.hour_fix_requests f where f.restaurant_id = any(rids) and f.status = 'open' and f.person_id <> person;
  a := a + x;

  select count(*) filter (where s.since < bd - 3), count(*) filter (where s.since >= bd - 3) into x, y from (
    select (q.created_at at time zone 'Europe/Belgrade')::date as since from public.requests q
     where q.restaurant_id = any(rids) and q.status = 'pending' and q.person_id <> person
    union all
    select (c.asked_at at time zone 'Europe/Belgrade')::date from public.close_signoffs c where c.person_id = person and c.answer is null
    union all
    select min(h.work_date) + 1 from public.hours h
     where h.restaurant_id = any(rids) and h.confirmed_by is null and h.person_id <> person and h.work_date between bd - 14 and bd - 3
     group by h.restaurant_id, date_trunc('week', h.work_date)
    union all
    select k.business_date + 1 from public.slips_to_check() k where k.can_check and k.restaurant_id = any(rids)
  ) s;
  a := a + x; d := d + y;

  with al as (
    select h.due, h.what ~ '(has expired|decide now|Cannot work yet)' as serious,
           h.what ~ '^(Health certificate has expired|Work permit has expired|Cannot work yet)' and exists (select 1 from public.shifts s
             where s.person_id = h.person_id and s.work_date = bd and s.kind = 'work') as now_
      from public.hr_alerts() h where h.restaurant_id = any(rids)
  )
  select count(*) filter (where now_ or (serious and due < bd - 3)),
         count(*) filter (where not now_ and serious and coalesce(due, bd) >= bd - 3),
         count(*) filter (where not serious)
    into x, y, z from al;
  a := a + x; d := d + y; w := w + z;

  select count(*) filter (where s.since < bd - 10), count(*) filter (where s.since is null or s.since >= bd - 10) into x, y from (
    select f.due_on as since from public.form_entries f
     where f.restaurant_id = any(rids) and f.kind = 'hr' and f.status = 'open' and f.due_on <= bd + 3 and f.person_id is distinct from person
    union all
    select (f.created_at at time zone 'Europe/Belgrade')::date from public.form_entries f
     where f.restaurant_id = any(rids) and f.kind = 'audit' and f.status = 'open' and app.can(f.restaurant_id, 'audits', 1)
    union all
    select (min(f.created_at) at time zone 'Europe/Belgrade')::date from public.audit_fixes f
     where f.restaurant_id = any(rids) and f.status = 'open' and app.can(f.restaurant_id, 'audits', 1)
     group by f.restaurant_id
  ) s;
  d := d + x; w := w + y;

  perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(old_claims, ''), true);
  return query select a, d, w;
end $$;
revoke all on function app.inbox_counts(uuid) from public, anon, authenticated;

-- U2. The cron runs at 05:00 and 06:00 UTC; the function sends only when it is 7 o'clock in Belgrade. Once a day each.
create or replace function app.inbox_digest_push(force boolean default false) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare today date := (now() at time zone 'Europe/Belgrade')::date; pid uuid; c record; sent int := 0;
begin
  if not force and extract(hour from now() at time zone 'Europe/Belgrade') <> 7 then return 0; end if;
  for pid in select distinct p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.role::text in ('gm', 'manager') and app.role_live(ra) and p.user_id is not null
        and (p.end_date is null or p.end_date >= today)
        and not exists (select 1 from public.notifications n where n.person_id = p.id and n.kind = 'inbox_digest' and n.ref = today::text) loop
    select * into c from app.inbox_counts(pid);
    continue when c.act + c.today + c.week = 0;
    perform app.notify(pid, 'inbox_digest', today::text,
      'Your inbox', format('%s to act on now, %s for today, %s this week', c.act, c.today, c.week),
      'Tvoj inbox', format('%s za odmah, %s za danas, %s ove nedelje', c.act, c.today, c.week), '#/inbox');
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke all on function app.inbox_digest_push(boolean) from public, anon, authenticated;

-- U3. The cron runs at 06:30 and 07:30 UTC; the function sends only when it is 8 o'clock in Belgrade (winter and summer).
-- Sales are compared with the budget of the same restaurants: only those that closed yesterday.
create or replace function app.morning_brief_push(force boolean default false) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  today date := (now() at time zone 'Europe/Belgrade')::date;
  y date := today - 1;
  n_rest int; n_closed int; sales numeric; budget numeric; pid uuid; sent int := 0;
  t_en text; t_sr text; b_en text; b_sr text;
begin
  if not force and extract(hour from now() at time zone 'Europe/Belgrade') <> 8 then return 0; end if;
  select count(*) into n_rest from public.restaurants r where not app.is_head_office(r.id)
    and exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date >= y - 28);
  select count(*), coalesce(sum(c.net_sales), 0) into n_closed, sales from public.daily_closes c
    where c.business_date = y and not app.is_head_office(c.restaurant_id);
  select coalesce(sum(b.sales_budget / app.month_days(y)), 0) into budget from public.restaurant_budgets b
    where b.month = date_trunc('month', y)::date and not app.is_head_office(b.restaurant_id)
      and exists (select 1 from public.daily_closes c where c.restaurant_id = b.restaurant_id and c.business_date = y and not c.closed_all_day);
  t_en := 'Morning brief, ' || to_char(y, 'DD.MM.');
  t_sr := 'Jutarnji pregled, ' || to_char(y, 'DD.MM.');
  if n_closed = 0 then
    b_en := 'No restaurant closed yesterday yet. Tap to see what needs you.';
    b_sr := 'Juče još nijedan restoran nije zatvorio dan. Dodirni da vidiš šta čeka na tebe.';
  else
    b_en := 'Sales ' || to_char(round(sales), 'FM999G999G999') || ' RSD'
      || case when budget > 0 then ' (' || case when sales >= budget then '+' else '' end || round((sales / budget - 1) * 100) || '% vs budget)' else '' end
      || ', ' || n_closed || ' of ' || greatest(n_rest, n_closed) || ' closed. Tap for the traffic lights.';
    b_sr := 'Promet ' || to_char(round(sales), 'FM999G999G999') || ' RSD'
      || case when budget > 0 then ' (' || case when sales >= budget then '+' else '' end || round((sales / budget - 1) * 100) || '% u odnosu na budžet)' else '' end
      || ', zatvoreno ' || n_closed || ' od ' || greatest(n_rest, n_closed) || '. Dodirni za semafor.';
  end if;
  for pid in select distinct p.id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.role::text in ('owner', 'ceo') and ra.restaurant_id is null and app.role_live(ra)
        and p.user_id is not null and (p.end_date is null or p.end_date >= today)
        and not exists (select 1 from public.notifications n where n.person_id = p.id and n.kind = 'morning_brief' and n.ref = y::text) loop
    perform app.notify(pid, 'morning_brief', y::text, t_en, b_en, t_sr, b_sr, '#/g/today');
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke all on function app.morning_brief_push(boolean) from public, anon, authenticated;

do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname in ('belgrade-inbox-digest', 'belgrade-morning-brief');
    perform cron.schedule('belgrade-inbox-digest', '0 5,6 * * *', 'select app.inbox_digest_push()');
    perform cron.schedule('belgrade-morning-brief', '30 6,7 * * *', 'select app.morning_brief_push()');
  end if;
end $cron$;

commit;
