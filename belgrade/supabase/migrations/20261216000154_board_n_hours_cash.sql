-- Fresh board round 3, package N (21 Dec): hours and cash integrity.
-- N1 "Undo no-show" brings the row back as hand-made, unconfirmed, edited by whoever undid it, with the starter,
--    permit and loan checks run again.
-- N2 A restaurant closed all day (decision 1): no witness, no Z photo and no cash count; a GM gives the reason.
-- N3 Hours stay "from the clock" only inside the clock times: no silent 15 minutes before a late clock-in.
-- N4 Every editor is remembered (hours.editors); if any GM (or above) typed or changed the row, an owner or group HR confirms.
-- N5 hours_waiting_me(): hours an owner or group HR must confirm, for their Today.
-- N7 Owners are told when a restaurant's standard float or clock-in pin changes.
-- N8 z_gaps(rid, from, to): Z numbers repeated or skipped.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000154'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000154 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- N4 every editor ---------------------------------------------------------------------------------------------------
alter table public.hours add column if not exists editors uuid[] not null default '{}';
alter table public.hours disable trigger user;
update public.hours set editors = array[edited_by] where edited_by is not null and editors = '{}';
alter table public.hours enable trigger user;

create or replace function app.may_confirm_edits(eds uuid[]) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select not (app.me() = any(coalesce(eds, '{}')))
     and (app.is_owner() or app.is_group_hr()
          or not exists (select 1 from unnest(coalesce(eds, '{}')) e where app.person_rank(e) >= app.role_rank('gm')))
$$;

-- N1 + N3 + N4 in the hand-made guard
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'times_changed := tg_op = ''INSERT'' or row(',
  'times_changed := tg_op = ''INSERT'' or (coalesce(old.no_show, false) and not coalesce(new.no_show, false)) or row(');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'and new.start_at >= least(new.clock_in, coalesce(new.rota_start, new.clock_in)) - interval ''15 minutes''
               and new.end_at <= new.clock_out + interval ''15 minutes'';',
  'and new.start_at >= new.clock_in
               and new.end_at <= new.clock_out;');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'new.hand_made := true;
      new.edited_by := app.me();',
  'new.hand_made := true;
      new.edited_by := app.me();
      new.editors := (select coalesce(array_agg(distinct e), ''{}'') from unnest(coalesce(case when tg_op = ''UPDATE'' then old.editors end, ''{}'') || app.me()) e where e is not null);');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'new.source := old.source; new.hand_made := false; new.edited_by := old.edited_by;',
  'new.source := old.source; new.hand_made := false; new.edited_by := old.edited_by; new.editors := old.editors;');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'new.source := old.source; new.hand_made := old.hand_made; new.edited_by := old.edited_by;',
  'new.source := old.source; new.hand_made := old.hand_made; new.edited_by := old.edited_by; new.editors := old.editors;');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'if tg_op = ''UPDATE'' and old.confirmed_by is not null and times_changed and not app.may_confirm_edit(new.edited_by) then',
  'if tg_op = ''UPDATE'' and coalesce(old.no_show, false) and not coalesce(new.no_show, false) then
    new.confirmed_by := null; new.confirmed_at := null;
  elsif tg_op = ''UPDATE'' and old.confirmed_by is not null and times_changed and not app.may_confirm_edits(new.editors) then');
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'and not app.may_confirm_edit(new.edited_by) then',
  'and not app.may_confirm_edits(new.editors) then');
-- N1: undo runs the checks a new row gets
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  'if (tg_op = ''INSERT'' or new.work_date is distinct from old.work_date) and not app.works_on(',
  'if tg_op = ''UPDATE'' and coalesce(old.no_show, false) and not coalesce(new.no_show, false) then
    if exists (select 1 from public.people p where p.id = new.person_id and p.hr_pending) then
      raise exception ''% is waiting for group HR to confirm them as a new starter. Hours can be added once HR confirms'',
        (select full_name from public.people where id = new.person_id) using errcode = ''42501'';
    end if;
    if app.permit_block(new.person_id, new.work_date) is not null then
      raise exception ''%: %. Group HR can allow work while the permit is renewed'', (select full_name from public.people where id = new.person_id),
        app.permit_block(new.person_id, new.work_date) using errcode = ''23514'';
    end if;
  end if;
  if (tg_op = ''INSERT'' or new.work_date is distinct from old.work_date or (coalesce(old.no_show, false) and not coalesce(new.no_show, false))) and not app.works_on(');

select pg_temp.patch('public.confirm_hours_v2(jsonb)'::regprocedure,
  'declare r jsonb;', 'declare eds uuid[]; r jsonb;');
select pg_temp.patch('public.confirm_hours_v2(jsonb)'::regprocedure,
  'returning x.id, x.edited_by, x.person_id, x.confirmed_by into hid, ed, pid, conf;',
  'returning x.id, x.edited_by, x.person_id, x.confirmed_by, x.editors into hid, ed, pid, conf, eds;');
select pg_temp.patch('public.confirm_hours_v2(jsonb)'::regprocedure,
  'if app.may_confirm_edit(ed) then', 'if app.may_confirm_edits(eds) then');
select pg_temp.patch('public.confirm_hours_v2(jsonb)'::regprocedure,
  '''why'', case when ed = who then', '''why'', case when who = any(eds) then');

-- N5 hours waiting for an owner or group HR
create or replace function public.hours_waiting_me(lim integer default 50)
returns table (id uuid, restaurant_id uuid, restaurant text, person text, work_date date, start_at timestamp, end_at timestamp,
               hours numeric, edited_by text, total bigint)
language sql stable security definer set search_path = public, pg_temp as $$
  select h.id, h.restaurant_id, r.name, p.full_name, h.work_date, h.start_at, h.end_at,
         round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2), e.full_name, count(*) over ()
    from public.hours h
    join public.restaurants r on r.id = h.restaurant_id
    join public.people p on p.id = h.person_id
    left join public.people e on e.id = h.edited_by
   where (app.is_owner() or app.is_group_hr())
     and h.confirmed_by is null and not h.no_show and h.hand_made
     and exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm'))
     and not (app.me() = any(h.editors))
     and not app.week_locked(h.restaurant_id, h.work_date)
   order by h.work_date, r.name, p.full_name
   limit greatest(1, least(coalesce(lim, 50), 300))
$$;
revoke all on function public.hours_waiting_me(integer) from public, anon;
grant execute on function public.hours_waiting_me(integer) to authenticated;

-- N2 closed all day ------------------------------------------------------------------------------------------------
alter table public.daily_closes add column if not exists closed_all_day boolean not null default false;
alter table public.daily_closes add column if not exists closed_reason text;

select pg_temp.patch('app.guard_closes()'::regprocedure,
  'if coalesce(new.net_sales, 0) = 0 and (tg_op = ''INSERT'' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)',
  'if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = ''INSERT'' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)');
select pg_temp.patch('app.guard_closes()'::regprocedure,
  'if new.report_file is null
     and (tg_op',
  'if new.report_file is null and not new.closed_all_day
     and (tg_op');

create or replace function app.guard_closed_day() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not new.closed_all_day then return new; end if;
  if tg_op = 'UPDATE' and old.closed_all_day and row(new.closed_reason, new.net_sales, new.gross_sales, new.card_payments, new.cash_counted, new.cash_expected)
                                                is not distinct from row(old.closed_reason, old.net_sales, old.gross_sales, old.card_payments, old.cash_counted, old.cash_expected) then
    return new;
  end if;
  if coalesce(new.net_sales, 0) <> 0 or coalesce(new.gross_sales, 0) <> 0 or coalesce(new.card_payments, 0) <> 0
     or coalesce(new.other_payments, 0) <> 0 or coalesce(new.cash_tips, 0) <> 0 or coalesce(new.card_tips, 0) <> 0 or coalesce(new.paid_outs, 0) <> 0 then
    raise exception 'A day marked "closed all day" has no sales, payments, tips or paid-outs' using errcode = '23514';
  end if;
  if length(trim(coalesce(new.closed_reason, ''))) < 3 then
    raise exception 'Say why the restaurant was closed (holiday, private event, repairs)' using errcode = '23514';
  end if;
  if auth.uid() is not null and app.person_rank(app.me()) < app.role_rank('gm') and not app.is_owner() then
    raise exception 'Only the GM can mark a day as closed all day' using errcode = '42501';
  end if;
  if exists (select 1 from public.clock_entries c where c.restaurant_id = new.restaurant_id and c.work_date = new.business_date) then
    raise exception 'Someone clocked in that day, so the restaurant was not closed all day' using errcode = '23514';
  end if;
  new.float_amount := coalesce((select r.standard_float from public.restaurants r where r.id = new.restaurant_id), new.float_amount);
  new.cash_expected := 0; new.cash_counted := coalesce(new.float_amount, 0);
  return new;
end $$;
drop trigger if exists guard_closed_day on public.daily_closes;
create trigger guard_closed_day before insert or update on public.daily_closes for each row execute function app.guard_closed_day();

-- N7 float and clock pin changes are told ---------------------------------------------------------------------------
create or replace function app.notify_restaurant_controls() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare what_en text; what_sr text;
begin
  if new.standard_float is distinct from old.standard_float then
    what_en := format('the standard float from %s to %s RSD', coalesce(old.standard_float::text, 'none'), coalesce(new.standard_float::text, 'none (no float check)'));
    what_sr := format('standardni kusur sa %s na %s RSD', coalesce(old.standard_float::text, 'nema'), coalesce(new.standard_float::text, 'nema (bez provere)'));
  elsif row(new.latitude, new.longitude, new.clock_radius_m, new.clock_anywhere) is distinct from row(old.latitude, old.longitude, old.clock_radius_m, old.clock_anywhere) then
    what_en := 'where staff can clock in (pin, distance or "anywhere")';
    what_sr := 'gde zaposleni mogu da se prijave (lokacija, udaljenost ili „bilo gde")';
  else
    return new;
  end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'restaurant_control', new.id::text || ':' || extract(epoch from now())::bigint,
         'Cash or clock-in setting changed',
         format('%s changed %s at %s.', coalesce((select full_name from public.people where id = app.me()), 'Someone'), what_en, new.name),
         'Promenjeno podešavanje kase ili prijave',
         format('%s je promenio/la %s u %s.', coalesce((select full_name from public.people where id = app.me()), 'Neko'), what_sr, new.name),
         '#/cash?r=' || new.id
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text = 'owner' and (ra.valid_until is null or ra.valid_until >= current_date)
     and ra.person_id is distinct from app.me()
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists zz_notify_restaurant_controls on public.restaurants;
create trigger zz_notify_restaurant_controls after update on public.restaurants for each row execute function app.notify_restaurant_controls();

-- N8 Z numbers repeated or skipped
create or replace function public.z_gaps(rid uuid, p_from date, p_to date)
returns table (business_date date, z_number text, problem text)
language sql stable security definer set search_path = public, pg_temp as $$
  with z as (
    select c.business_date, c.z_number, nullif(regexp_replace(coalesce(c.z_number, ''), '\D', '', 'g'), '')::bigint n,
           lag(nullif(regexp_replace(coalesce(c.z_number, ''), '\D', '', 'g'), '')::bigint) over (order by c.business_date) prev
      from public.daily_closes c
     where c.restaurant_id = rid and c.business_date between p_from - 7 and p_to and not c.closed_all_day
       and (app.can(rid, 'end_of_day', 1) or app.can(rid, 'control_centre', 1) or app.is_owner()))
  select business_date, z_number,
         case when n is null then 'missing' when n = prev then 'repeat' when n < prev then 'back' else 'gap' end
    from z
   where business_date between p_from and p_to and (n is null or (prev is not null and n <> prev + 1))
   order by business_date
$$;
revoke all on function public.z_gaps(uuid, date, date) from public, anon;
grant execute on function public.z_gaps(uuid, date, date) to authenticated;

commit;
