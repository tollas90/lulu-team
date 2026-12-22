-- Fresh board round 10 fixes.
-- M  A food-safety report cannot be relabelled away (or made less urgent) by the restaurant; closing uses the strictest it ever was.
-- M  A new bad reading while a fix waits for its second check reopens it and alerts again.
-- M  Owners see the category, urgency and fix note of what they confirm, and are not asked to add details.
-- M  A mis-tapped safety "No" put right by the same person within 10 minutes withdraws the alert.
-- M  An ended fixed-term contract keeps alerting, blocks the rota and clock-in, and the GM and group HR are told.
-- M  The corrections file carries the sickness dates and reasons.
-- L  No close for a future day; a day more than 7 days old is closed by group HR or an owner.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000172'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000172 is older than one already applied: running it again would undo later fixes';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'public.ops_issues'::regclass and attname = 'ever_food' and not attisdropped) then
    raise exception 'Migration 20261216000172 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- 1. food safety cannot be relabelled away ---------------------------------------------------------------------------------
alter table public.ops_issues add column ever_food boolean not null default false;
alter table public.ops_issues add column ever_urgent boolean not null default false;
alter table public.ops_issues disable trigger user;
update public.ops_issues set ever_food = category = 'food_safety' or check_item is not null, ever_urgent = urgent
 where category = 'food_safety' or check_item is not null or urgent;
alter table public.ops_issues enable trigger user;

create or replace function app.issue_strictest() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    new.ever_food := new.category = 'food_safety' or new.check_item is not null;
    new.ever_urgent := new.urgent;
    return new;
  end if;
  if auth.uid() is not null and ((old.category = 'food_safety' and new.category <> 'food_safety') or (old.urgent and not new.urgent))
     and not (app.is_hr_role() or app.is_owner()) then
    raise exception 'Only group HR or an owner can move a report out of food safety or make it less urgent' using errcode = '42501';
  end if;
  new.ever_food := old.ever_food or old.category = 'food_safety' or new.category = 'food_safety' or new.check_item is not null;
  new.ever_urgent := old.ever_urgent or old.urgent or new.urgent;
  return new;
end $$;
revoke all on function app.issue_strictest() from public, anon, authenticated;
create trigger issue_strictest before insert or update on public.ops_issues for each row execute function app.issue_strictest();

-- group HR and owners may correct the kind of a report (the change log keeps who and what)
select pg_temp.patch('public.incident_details(uuid,boolean,text)'::regprocedure,
  $a$not coalesce(app.may_close_notes(i.restaurant_id), false) then$a$,
  $b$not coalesce(app.may_close_notes(i.restaurant_id) or app.is_hr_role() or (app.is_owner() and not i.details_due), false) then$b$);
-- a later note that says someone was hurt leaves a food-safety report where it is
select pg_temp.patch('app.issue_from_close(uuid,date,text,text)'::regprocedure,
  $a$category = case when hurt and not injury then 'accident' else category end$a$,
  $b$category = case when hurt and not injury and category <> 'food_safety' then 'accident' else category end$b$);
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$food := i.category = 'food_safety';$a$, $b$food := i.category = 'food_safety' or i.ever_food;$b$);
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$if food and i.urgent then$a$, $b$if food and (i.urgent or i.ever_urgent) then$b$);
-- an owner is not asked to confirm what the privacy rule keeps from them (someone was hurt)
select pg_temp.patch('public.close_issue(uuid,text,text)'::regprocedure,
  $a$or ra.role::text in ('owner', 'group_hr'))) x;$a$,
  $b$or ra.role::text = 'group_hr' or (ra.role::text = 'owner' and not i.injury))) x;$b$);
-- once confirmed or sent back, nobody else is left with an unread request to check it
select pg_temp.patch('public.verify_issue(uuid,boolean,text)'::regprocedure,
  $a$  if coalesce(p_ok, false) then$a$,
  $b$  update public.notifications set read_at = now() where ref = p_id::text and kind = 'issue_check' and read_at is null;
  if coalesce(p_ok, false) then$b$);

-- 3. owners: what was fixed, not health text; no details form ---------------------------------------------------------------
create or replace function app.issue_json(i public.ops_issues) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind,
    'title', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title else 'Incident: ' || app.cat_word(i.category, false) end,
    'title_sr', case when f.full_ or i.title_sr is not null or i.kind <> 'incident' then i.title_sr else 'Incident: ' || app.cat_word(i.category, true) end,
    'detail', case when f.full_ then i.detail end, 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'category', i.category, 'urgent', i.urgent, 'photo', case when f.full_ then i.photo end,
    'by', case when f.full_ or i.kind <> 'incident' then (select full_name from public.people where id = i.created_by) end, 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ or f.fix_ then i.closed_note end,
    'details_due', i.details_due, 'can_details', coalesce(app.may_close_notes(i.restaurant_id), false),
    'needs_reading', coalesce(i.check_item ->> 'type' = 'number', false), 'unit', i.check_item ->> 'unit',
    'min', i.check_item -> 'min', 'max', i.check_item -> 'max', 'closed_reading', i.closed_reading,
    'done_by', (select full_name from public.people where id = i.done_by), 'done_note', case when f.full_ or f.fix_ then i.done_note end,
    'done_mine', i.done_by is not null and i.done_by = app.me(),
    'can_verify', i.status = 'open' and i.done_by is not null and i.done_by <> app.me() and (app.manages(i.restaurant_id) or app.is_hr_role() or app.is_owner())
                  and (f.full_ or f.fix_ or i.kind <> 'incident'),
    'verified_by', (select full_name from public.people where id = i.verified_by))
  from (select case when i.kind = 'incident' then app.reads_incident(i.restaurant_id, i.created_by)
                    else coalesce(i.created_by = app.me() or app.manages(i.restaurant_id) or app.can(i.restaurant_id, 'control_centre', 1)
                        or app.is_hr_role() or app.gm_or_manager(i.restaurant_id), false) end as full_,
               coalesce(i.ever_food and not i.injury and (app.is_owner() or app.is_ceo()), false) as fix_) f
$$;
revoke all on function app.issue_json(public.ops_issues) from public, anon, authenticated;

-- 2. a new bad value while a fix waits reopens it ---------------------------------------------------------------------------
create or replace function app.checklist_tell(iid uuid, rid uuid, f jsonb, val text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare rn text; u text := coalesce(f ->> 'unit', ''); num boolean := f ->> 'type' = 'number';
begin
  select name into rn from public.restaurants where id = rid;
  perform app.notify(x.pid, 'checklist_out', iid::text, case when num then 'Reading out of range' else 'Checklist problem' end,
      case when num then format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u) else format('%s: answered No to "%s". Act now.', rn, f ->> 'label') end,
      case when num then 'Vrednost van granica' else 'Problem na listi' end,
      case when num then format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u)
           else format('%s: odgovor Ne na „%s“. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label')) end, '#/issues?r=' || rid)
    from (select ra.person_id as pid from public.role_assignments ra
           where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
          union select p.id from public.people p where p.restaurant_id = rid and p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;
end $$;
revoke all on function app.checklist_tell(uuid, uuid, jsonb, text) from public, anon, authenticated;

create or replace function app.checklist_alert(entry uuid, f jsonb, val text, note text, fresh boolean default false) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e public.form_entries; key uuid := md5(entry::text || (f ->> 'id'))::uuid; iid uuid; u text := coalesce(f ->> 'unit', '');
  num boolean := f ->> 'type' = 'number'; t_en text; t_sr text; st text; n int := 0; w record; o public.ops_issues;
begin
  select * into e from public.form_entries where id = entry;
  t_en := left(case when num then format('Out of range: %s %s %s', f ->> 'label', val, u) else format('Answered No: %s', f ->> 'label') end, 120);
  t_sr := left(case when num then format('Van granica: %s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                    else format('Odgovor Ne: %s', coalesce(f ->> 'label_sr', f ->> 'label')) end, 120);
  loop
    select status into st from public.ops_issues where client_key = key;
    exit when st is null or st = 'open' or n > 50 or not exists (select 1 from public.ops_issues where client_key = md5(key::text || 'next')::uuid);
    key := md5(key::text || 'next')::uuid; n := n + 1;
  end loop;
  -- the same item waiting for its second check (this list or an earlier day's) is not fixed after all
  if fresh then
    for w in select id from public.ops_issues
              where restaurant_id = e.restaurant_id and status = 'open' and done_by is not null and check_item ->> 'id' = f ->> 'id' for update
    loop
      update public.ops_issues set done_by = null, done_at = null, done_note = null, closed_reading = null,
             detail = left(concat_ws(E'\n', detail, 'Bad again after: ' || done_note), 2000) where id = w.id;
      delete from public.notifications where ref = w.id::text and kind = 'issue_check' and read_at is null;
      perform app.checklist_tell(w.id, e.restaurant_id, f, val);
    end loop;
  end if;
  -- a later save corrects the open issue instead of a second one (a note typed after the reading, a mistyped value)
  select * into o from public.ops_issues where client_key = key and status = 'open';
  if o.id is not null then
    update public.ops_issues set title = t_en, title_sr = t_sr, check_item = f,
           detail = case when nullif(note, '') is null or position(note in coalesce(detail, '')) > 0 then detail
                         when fresh then left(concat_ws(E'\n', detail, note), 2000) else note end
     where id = o.id;
    return;
  end if;
  if st = 'done' then
    -- closed: a new bad value entered after it is a new problem
    if not fresh then return; end if;
    key := md5(key::text || 'next')::uuid;
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, title_sr, detail, created_by, category, urgent, client_key, check_item)
  values (e.restaurant_id, 'incident', t_en, t_sr, nullif(note, ''), app.me(), 'food_safety', true, key, f)
  on conflict do nothing returning id into iid;
  if iid is null then return; end if;
  perform app.checklist_tell(iid, e.restaurant_id, f, val);
end $$;
revoke all on function app.checklist_alert(uuid, jsonb, text, text, boolean) from public, anon, authenticated;

-- 4. a mis-tapped "No" ------------------------------------------------------------------------------------------------------
create or replace function app.withdraw_mistap(entry uuid, item text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues; told boolean; rn text;
begin
  select * into i from public.ops_issues
   where client_key in (md5(entry::text || item)::uuid, md5(md5(entry::text || item)::uuid::text || 'next')::uuid) and status = 'open'
     and done_by is null and created_by = app.me() and created_at > now() - interval '10 minutes' and check_item ->> 'type' is distinct from 'number'
   for update;
  if i.id is null then return; end if;
  update public.ops_issues set status = 'done', closed_by = app.me(), closed_at = now(), closed_note = 'Withdrawn: mis-tap' where id = i.id;
  select exists (select 1 from public.notifications where ref = i.id::text and kind = 'checklist_out' and push_state <> 'waiting') into told;
  delete from public.notifications where ref = i.id::text and kind = 'checklist_out' and read_at is null;
  if told then
    select name into rn from public.restaurants where id = i.restaurant_id;
    perform app.notify(x.pid, 'checklist_out', i.id::text || ':withdrawn', 'Alert withdrawn', rn || ': "No" was tapped by mistake.',
        'Upozorenje povučeno', rn || ': „Ne“ je dodirnuto greškom.', '#/issues?r=' || i.restaurant_id)
      from (select ra.person_id as pid from public.role_assignments ra
             where ra.restaurant_id = i.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)
            union select p.id from public.people p where p.restaurant_id = i.restaurant_id and p.shift_lead and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)) x;
  end if;
end $$;
revoke all on function app.withdraw_mistap(uuid, text) from public, anon, authenticated;
select pg_temp.patch('public.save_checklist(uuid,text,jsonb,boolean)'::regprocedure,
  $a$    else
      update public.ops_issues set title = left(format('%s, now %s'$a$,
  $b$    else
      if f ->> 'type' is distinct from 'number' and e.answers ->> k = 'no' then perform app.withdraw_mistap(e.id, k); end if;
      update public.ops_issues set title = left(format('%s, now %s'$b$);

-- 5. ended fixed-term contracts ---------------------------------------------------------------------------------------------
create or replace function app.contract_block(pid uuid, d date) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case when app.law('fixed') and not coalesce(p.agency, false) and p.contract_type <> 'indefinite' and p.contract_end is not null and d > p.contract_end
              then format('The fixed-term contract ended on %s and is not extended (Labour Law, art. 37)', to_char(p.contract_end, 'DD.MM.YYYY')) end
    from public.people p where p.id = pid
$$;
revoke all on function app.contract_block(uuid, date) from public, anon;
grant execute on function app.contract_block(uuid, date) to authenticated;
select pg_temp.patch('app.shift_legal_block(uuid,uuid,date,timestamp without time zone,timestamp without time zone,integer,uuid)'::regprocedure,
  $a$    when not app.rules_on(rid)$a$,
  $b$    when app.contract_block(pid, d) is not null then app.contract_block(pid, d)
    when not app.rules_on(rid)$b$);
select pg_temp.patch('public.clock(uuid,text,numeric,numeric,numeric,text)'::regprocedure,
  $a$    why := app.clock_night_block(pid, rid);$a$,
  $b$    why := app.contract_block(pid, app.business_day());
    if why is not null then
      raise exception 'You cannot clock in yet: %. Ask HR', why using errcode = '42501';
    end if;
    why := app.clock_night_block(pid, rid);$b$);
select pg_temp.patch('public.hr_alerts()'::regprocedure,
  $a$('Contract ends', p.contract_end, false, 30),$a$,
  $b$('Contract ends', case when p.contract_end >= t.d or p.contract_type = 'indefinite' then p.contract_end end, false, 30),$b$);
select pg_temp.patch('public.hr_alerts()'::regprocedure,
  $a$  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null$a$,
  $b$  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract has ended: extend it or set the last day', p.contract_end, (p.contract_end - t.d)::int
  from p cross join t
  where p.contract_type <> 'indefinite' and p.contract_end < t.d and p.end_date is null and not coalesce(p.agency, false)
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null$b$);
create or replace function public.hr_alerts_serious() returns table(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from public.hr_alerts() a where a.what ~ '(has expired|decide now|Cannot work yet|contract has ended)'
$$;
revoke all on function public.hr_alerts_serious() from public, anon;
grant execute on function public.hr_alerts_serious() to authenticated;
-- the day after: the GM and group HR are told once (a missed night is caught up for a week)
create or replace function app.contract_end_tell() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare w record; today date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  for w in select p.id, p.full_name, p.restaurant_id, p.contract_end, r.name as rn from public.people p join public.restaurants r on r.id = p.restaurant_id
            where p.contract_type <> 'indefinite' and p.end_date is null and not coalesce(p.agency, false)
              and p.contract_end between today - 7 and today - 1
              and not exists (select 1 from public.notifications x where x.kind = 'contract_ended' and x.ref = p.id::text || ':' || p.contract_end::text)
  loop
    perform app.notify(x.person_id, 'contract_ended', w.id::text || ':' || w.contract_end::text,
        'Fixed-term contract has ended', format('%s, %s: ended on %s. Extend it or set the last day.', w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        'Ugovor na određeno je istekao', format('%s, %s: istekao %s. Produži ga ili upiši poslednji dan.', w.full_name, w.rn, to_char(w.contract_end, 'DD.MM.YYYY')),
        '#/person?id=' || w.id)
      from (select distinct ra.person_id from public.role_assignments ra
             where app.role_live(ra) and ((ra.role::text = 'gm' and ra.restaurant_id = w.restaurant_id) or ra.role::text = 'group_hr')) x;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function app.contract_end_tell() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-contract-end', '5 6 * * *', 'select app.contract_end_tell()');
  end if;
end $$;

-- 6. sickness dates and reasons for corrected months -------------------------------------------------------------------------
alter table public.payroll_adjustments_sent add column spells_json jsonb;
create or replace function app.adj_spells_calc(rid uuid, m0 date)
returns table(person_id uuid, for_month date, d_from date, d_to date, at_work boolean, fund boolean, request_id uuid, removed boolean)
language sql stable security definer set search_path = public, pg_temp set jit = off as $$
  with months as materialized (
    select s.month, s.spells_json from public.payroll_snapshots s
     where s.restaurant_id = rid and s.month < m0 and s.month >= (m0 - interval '6 months')::date and s.spells_json is not null),
  live as (
    select m.month, l.person_id, l.request_id, g::date as day, l.at_work, l.fund
      from months m cross join lateral app.sick_spells_live(rid, m.month) l cross join lateral generate_series(l.d_from, l.d_to, interval '1 day') g),
  ev as (  -- what was sent: the closed file, then every correction file since
    select m.month, y.person_id, y.request_id, g::date as day, y.at_work, y.fund, false as removed, m.month as sent_in
      from months m cross join lateral jsonb_to_recordset(m.spells_json) y(person_id uuid, request_id uuid, d_from date, d_to date, at_work boolean, fund boolean)
      cross join lateral generate_series(y.d_from, y.d_to, interval '1 day') g
    union all
    select x.for_month, y.person_id, y.request_id, g::date, y.at_work, y.fund, y.removed, x.reported_in
      from public.payroll_adjustments_sent x join months m on m.month = x.for_month
      cross join lateral jsonb_to_recordset(x.spells_json) y(person_id uuid, request_id uuid, d_from date, d_to date, at_work boolean, fund boolean, removed boolean)
      cross join lateral generate_series(y.d_from, y.d_to, interval '1 day') g
     where x.restaurant_id = rid and x.reported_in < m0),
  base as (
    select * from (select distinct on (e.month, e.person_id, e.day, e.at_work, e.fund) e.* from ev e
                    order by e.month, e.person_id, e.day, e.at_work, e.fund, e.sent_in desc) z where not z.removed),
  diff as (
    select l.month, l.person_id, l.request_id, l.day, l.at_work, l.fund, false as removed from live l
     where not exists (select 1 from base b where (b.month, b.person_id, b.day, b.at_work, b.fund) = (l.month, l.person_id, l.day, l.at_work, l.fund))
    union all
    select b.month, b.person_id, b.request_id, b.day, b.at_work, b.fund, true from base b
     where not exists (select 1 from live l where (b.month, b.person_id, b.day, b.at_work, b.fund) = (l.month, l.person_id, l.day, l.at_work, l.fund))),
  g as (select d.*, d.day - (row_number() over (partition by d.month, d.person_id, d.request_id, d.at_work, d.fund, d.removed order by d.day))::int as isle from diff d)
  select g.person_id, g.month, min(g.day), max(g.day), g.at_work, g.fund, g.request_id, g.removed
    from g group by g.person_id, g.month, g.request_id, g.at_work, g.fund, g.removed, g.isle
$$;
revoke all on function app.adj_spells_calc(uuid, date) from public, anon, authenticated;
select pg_temp.patch('public.close_payroll_month(uuid,date)'::regprocedure,
  $a$  insert into public.payroll_closes (restaurant_id, month, closed_by)$a$,
  $b$  update public.payroll_adjustments_sent x set spells_json = (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from app.adj_spells_calc(rid, m0) s
           where s.person_id = x.person_id and s.for_month = x.for_month)
   where x.restaurant_id = rid and x.reported_in = m0;
  insert into public.payroll_closes (restaurant_id, month, closed_by)$b$);
create or replace function public.payroll_adj_spells(rid uuid, p_month date)
returns table(person_id uuid, for_month date, d_from date, d_to date, code text, pct numeric, removed boolean)
language plpgsql stable security definer set search_path = public, pg_temp set jit = off as $$
declare m0 date := date_trunc('month', p_month)::date; shut boolean;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_group_hr()) then raise exception 'Only the GM or HR can export payroll' using errcode = '42501'; end if;
  shut := exists (select 1 from public.payroll_closes c where c.restaurant_id = rid and c.month = m0);
  return query
  with s as (
    select * from app.adj_spells_calc(rid, m0) where not shut
    union all
    select x.person_id, x.for_month, y.d_from, y.d_to, y.at_work, y.fund, y.request_id, y.removed
      from public.payroll_adjustments_sent x
      cross join lateral jsonb_to_recordset(x.spells_json) y(d_from date, d_to date, at_work boolean, fund boolean, request_id uuid, removed boolean)
     where shut and x.restaurant_id = rid and x.reported_in = m0)
  select s.person_id, s.for_month, s.d_from, s.d_to,
         case when s.at_work then 'work_injury' when s.fund then 'fund'
              when t.code is null then 'illness' when app.is_hr_role() then t.code else 'restricted' end,
         case when s.fund then 0 when s.at_work then 100 else coalesce((app.rules_at(s.d_from) ->> 'sick_pay_pct')::numeric, 65) end,
         s.removed
    from s left join public.sick_types t on t.request_id = s.request_id
   order by 1, 2, 3;
end $$;
revoke all on function public.payroll_adj_spells(uuid, date) from public, anon;
grant execute on function public.payroll_adj_spells(uuid, date) to authenticated;

-- 9. no close for a day that has not begun; a week late needs group HR or an owner -------------------------------------------
create or replace function app.guard_close_date() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return new; end if;
  -- the insert half of an upsert on a day already closed is not a new close
  if exists (select 1 from public.daily_closes d where d.restaurant_id = new.restaurant_id and d.business_date = new.business_date) then return new; end if;
  if new.business_date > app.business_day() then
    raise exception 'A day that has not happened yet cannot be closed' using errcode = '23514';
  end if;
  if new.business_date < app.business_day() - 7 and not (app.is_group_hr() or app.is_owner()) then
    raise exception 'That day is more than 7 days ago. Ask group HR to close it' using errcode = '42501';
  end if;
  return new;
end $$;
revoke all on function app.guard_close_date() from public, anon, authenticated;
create trigger guard_old_close before insert on public.daily_closes for each row execute function app.guard_close_date();

revoke truncate on public.photo_notices, public.payroll_fix_log from public, anon, authenticated;
commit;
