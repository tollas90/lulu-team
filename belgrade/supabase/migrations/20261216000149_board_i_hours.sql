-- Fresh board round 2, package I (18 Dec): hours nobody can pad. Owner decision 1 (18 Dec): hours typed or changed by
-- hand are marked; nobody confirms their own; the GM's own edits need an owner or group HR; owners get a weekly list.
-- I1 hours.hand_made + edited_by, worked out by the server (the client's "source" is ignored). Hand-made = not backed
--    by the clock: typed, filled from the rota, told after a forgotten clock-out, closed afterwards by someone else, or
--    moved outside the clocked times. Small edits inside the clocked times stay clock hours.
-- I2 who may confirm: never the person who typed or changed the hours; when that was a GM (or anyone ranked GM or
--    above), only an owner or group HR. confirm_hours_v2 saves the edit and confirms what it may, naming the rest.
-- I3 a change to confirmed hours tells the GM, and the owners when a GM made it. Monday 07:00 owners get the week's
--    hand-made hours (hand_hours()).
-- I4 hours only on a day the person works at that restaurant (a one-day loan is one day); the home GM is told.
-- I5 a borrowed person can clock out after midnight; a forgotten clock-out replaces hours filled from the rota.
-- I6 a no-show opens a shift to cover.
-- I7 cash: the witness clocked in that day (an hours row is not enough) or is a manager; the witness never checks the
--    slip; a Z photo is always needed and a day with no sales needs a witness who is not the closer.
-- I8 notification links open the End of day page (#/end?r=&d=), not a missing page.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000149'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000149 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- patch helper: replace text inside a function, and fail loudly if the text is not there
create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- I1 / I2 / I4 ---------------------------------------------------------------------------------------------------
alter table public.hours add column if not exists hand_made boolean not null default false;
alter table public.hours add column if not exists edited_by uuid references public.people(id);
-- backfill without the row checks (they are for people editing hours, not for marking old rows)
alter table public.hours disable trigger user;
update public.hours set hand_made = true
 where not no_show and (source <> 'clock' or clock_in is null) and not hand_made;
alter table public.hours enable trigger user;

create or replace function app.works_on(pid uuid, rid uuid, d date) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select app.home_on(pid, d) = rid
      or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.restaurant_id = rid
                   and (ra.valid_from is null or ra.valid_from <= d) and (ra.valid_until is null or ra.valid_until >= d))
$$;

-- may I confirm hours that this person typed or changed?
create or replace function app.may_confirm_edit(ed uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select ed is null
      or (ed is distinct from app.me()
          and (app.is_owner() or app.is_group_hr() or app.person_rank(ed) < app.role_rank('gm')))
$$;

create or replace function app.guard_hours_hand() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare times_changed boolean; covered boolean; who text; home uuid;
begin
  if auth.uid() is null or coalesce(new.no_show, false) then return new; end if;
  if current_setting('app.clocking', true) = 'on' or current_setting('app.clock_close', true) = 'on' then return new; end if;
  times_changed := tg_op = 'INSERT' or row(new.start_at, new.end_at, new.break_min) is distinct from row(old.start_at, old.end_at, old.break_min);
  if tg_op = 'UPDATE' and current_setting('app.recalc', true) = 'on' and not times_changed then return new; end if;
  -- I4: only on a day the person works here
  if (tg_op = 'INSERT' or new.work_date is distinct from old.work_date) and not app.works_on(new.person_id, new.restaurant_id, new.work_date) then
    raise exception '% does not work at this restaurant on % (a loan covers only its own day)',
      (select full_name from public.people where id = new.person_id), to_char(new.work_date, 'DD.MM.YYYY') using errcode = '42501';
  end if;
  if times_changed then
    covered := tg_op = 'UPDATE' and not old.hand_made and new.clock_in is not null and new.clock_out is not null
               and new.start_at >= least(new.clock_in, coalesce(new.rota_start, new.clock_in)) - interval '15 minutes'
               and new.end_at <= new.clock_out + interval '15 minutes';
    if not covered then
      new.hand_made := true;
      new.edited_by := app.me();
      new.source := case when exists (select 1 from public.shifts s where s.person_id = new.person_id and s.restaurant_id = new.restaurant_id
                                         and s.work_date = new.work_date and s.kind = 'work'
                                         and s.start_at = new.start_at and s.end_at = new.end_at) then 'rota' else 'changed' end;
    else
      new.source := old.source; new.hand_made := false; new.edited_by := old.edited_by;
    end if;
  else
    -- the client cannot relabel hours
    new.source := old.source; new.hand_made := old.hand_made; new.edited_by := old.edited_by;
  end if;
  -- I2: who may confirm
  if tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and not app.may_confirm_edit(new.edited_by) then
    -- changing confirmed hours: they go back to "to confirm", for someone else
    new.confirmed_by := null; new.confirmed_at := null;
  elsif new.confirmed_by is not null and (tg_op = 'INSERT' or old.confirmed_by is null
                                          or new.confirmed_by is distinct from old.confirmed_by)
     and not app.may_confirm_edit(new.edited_by) then
    raise exception '%', case when new.edited_by = app.me()
                              then 'Someone else must confirm hours you typed or changed'
                              else 'Hours a GM typed or changed are confirmed by an owner or group HR' end
      using errcode = '42501';
  end if;
  -- I3: a change to confirmed hours is told
  if tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and new.hand_made then
    who := coalesce((select full_name from public.people where id = app.me()), 'Someone');
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'hours_changed', new.id::text || ':' || extract(epoch from now())::bigint,
           'Confirmed hours changed',
           format('%s changed the confirmed hours of %s on %s to %s–%s.', who, (select full_name from public.people where id = new.person_id),
                  to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
           'Potvrđeni sati promenjeni',
           format('%s je promenio/la potvrđene sate za %s, %s, na %s–%s.', who, (select full_name from public.people where id = new.person_id),
                  to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
           '#/end?r=' || new.restaurant_id || '&d=' || new.work_date || '&at=hours'
      from public.role_assignments ra
     where ((ra.restaurant_id = new.restaurant_id and ra.role = 'gm')
            or (ra.restaurant_id is null and ra.role::text = 'owner' and app.person_rank(app.me()) >= app.role_rank('gm')))
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
    on conflict do nothing;
  end if;
  -- I4: the home GM hears about hours booked at another restaurant
  if tg_op = 'INSERT' then
    home := app.home_on(new.person_id, new.work_date);
    if home is distinct from new.restaurant_id then
      insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
      select distinct ra.person_id, 'borrowed_hours', new.id::text, 'Hours at another restaurant',
             format('%s has hours at %s on %s (%s–%s).', (select full_name from public.people where id = new.person_id),
                    (select name from public.restaurants where id = new.restaurant_id), to_char(new.work_date, 'DD.MM.YYYY'),
                    to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
             'Sati u drugom restoranu',
             format('%s ima sate u restoranu %s, %s (%s–%s).', (select full_name from public.people where id = new.person_id),
                    (select name from public.restaurants where id = new.restaurant_id), to_char(new.work_date, 'DD.MM.YYYY'),
                    to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
             '#/person?id=' || new.person_id
        from public.role_assignments ra
       where ra.restaurant_id = home and ra.role = 'gm'
         and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id is distinct from app.me()
      on conflict do nothing;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_hours_hand on public.hours;
create trigger guard_hours_hand before insert or update on public.hours for each row execute function app.guard_hours_hand();

-- confirm_hours_v2: save each edit, confirm what this person may confirm, name the rest
create or replace function public.confirm_hours_v2(rows jsonb) returns jsonb
language plpgsql set search_path = public, pg_temp as $$
declare r jsonb; hid uuid; ed uuid; pid uuid; conf uuid; n int := 0; waiting jsonb := '[]'; who uuid := app.me(); nm text;
begin
  if who is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 300 then raise exception 'Confirm up to 300 rows at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    update public.hours x set
      start_at = coalesce((r ->> 'start_at')::timestamp, x.start_at),
      end_at = coalesce((r ->> 'end_at')::timestamp, x.end_at),
      break_min = coalesce((r ->> 'break_min')::int, x.break_min)
    where x.id = (r ->> 'id')::uuid
    returning x.id, x.edited_by, x.person_id, x.confirmed_by into hid, ed, pid, conf;
    if hid is null then
      select p.full_name into nm from public.hours h2 join public.people p on p.id = h2.person_id where h2.id = (r ->> 'id')::uuid;
      raise exception '% hours could not be saved: the week may be locked. Ask HR.', coalesce(nm, 'These') using errcode = '42501';
    end if;
    if app.may_confirm_edit(ed) then
      if conf is null then
        update public.hours set confirmed_by = who, confirmed_at = now() where id = hid;
      end if;
      n := n + 1;
    else
      waiting := waiting || jsonb_build_object('id', hid, 'person', (select full_name from public.people where id = pid),
                                               'why', case when ed = who then 'own' else 'gm' end);
    end if;
    hid := null;
  end loop;
  return jsonb_build_object('confirmed', n, 'waiting', waiting);
end $$;
revoke all on function public.confirm_hours_v2(jsonb) from public, anon;
grant execute on function public.confirm_hours_v2(jsonb) to authenticated;

-- the old app (before v67) keeps working
create or replace function public.confirm_hours(rows jsonb) returns integer
language sql set search_path = public, pg_temp as $$
  select (public.confirm_hours_v2(rows) ->> 'confirmed')::int
$$;

-- names on End of day: borrowed people and whoever typed or closed something (they are not colleagues of this restaurant)
create or replace function public.day_names(rid uuid, d date) returns table (id uuid, full_name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select p.id, p.full_name from public.people p
   where (app.can(rid, 'hours', 1) or app.can(rid, 'end_of_day', 1))
     and p.id in (select h.person_id from public.hours h where h.restaurant_id = rid and h.work_date = d
                  union select h.edited_by from public.hours h where h.restaurant_id = rid and h.work_date = d
                  union select s.person_id from public.shifts s where s.restaurant_id = rid and s.work_date = d
                  union select c.person_id from public.clock_entries c where c.restaurant_id = rid and c.work_date = d
                  union select c.closed_by from public.clock_entries c where c.restaurant_id = rid and c.work_date = d)
$$;
revoke all on function public.day_names(uuid, date) from public, anon;
grant execute on function public.day_names(uuid, date) to authenticated;

-- I3 weekly list for owners ---------------------------------------------------------------------------------------
create or replace function public.hand_hours(p_from date, p_to date)
returns table (id uuid, restaurant_id uuid, restaurant text, person_id uuid, person text, work_date date, start_at timestamp, end_at timestamp,
               hours numeric, source text, clocked boolean, edited_by text, confirmed_by text, note text)
language sql stable security definer set search_path = public, pg_temp as $$
  select h.id, h.restaurant_id, r.name, h.person_id, p.full_name, h.work_date, h.start_at, h.end_at,
         round(((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 2),
         h.source, h.clock_in is not null, e.full_name, c.full_name, h.note
    from public.hours h
    join public.restaurants r on r.id = h.restaurant_id
    join public.people p on p.id = h.person_id
    left join public.people e on e.id = h.edited_by
    left join public.people c on c.id = h.confirmed_by
   where h.hand_made and not h.no_show and h.work_date between p_from and p_to
     and (app.is_owner() or app.is_group_hr() or app.can(h.restaurant_id, 'control_centre', 1))
   order by r.name, h.work_date, p.full_name
$$;
revoke all on function public.hand_hours(date, date) from public, anon;
grant execute on function public.hand_hours(date, date) to authenticated;

create or replace function app.hand_hours_weekly() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare m date := ((now() at time zone 'Europe/Belgrade')::date - extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 6);
        n int; hrs numeric;
begin
  select count(*), coalesce(round(sum((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 1), 0) into n, hrs
    from public.hours h where h.hand_made and not h.no_show and h.work_date between m and m + 6;
  if n = 0 then return; end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'hand_hours', m::text, 'Hand-typed hours last week',
         format('%s rows (%s h) last week were typed or changed by hand, not from the clock. Check who typed and who confirmed them.', n, hrs),
         'Ručno uneti sati prošle nedelje',
         format('Prošle nedelje je %s %s (%s h) uneto ili promenjeno ručno, ne sa sata za prijavu. Proveri ko ih je uneo i ko potvrdio.',
                n, app.sr_plural(n, 'red', 'reda', 'redova'), hrs),
         '#/handhours?from=' || m
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text = 'owner' and (ra.valid_until is null or ra.valid_until >= current_date)
  on conflict do nothing;
end $$;
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-hand-hours';
    perform cron.schedule('belgrade-hand-hours', '0 6 * * 1', 'select app.hand_hours_weekly()');
  end if;
end $cron$;

-- I5 clock-out after midnight for a borrowed person; forgotten clock-out over rota-filled hours ----------------------
select pg_temp.patch('public.clock(uuid,text,numeric,numeric,numeric,text)'::regprocedure,
  'if r is null or not app.is_member(rid) then',
  'if r is null or (not app.is_member(rid) and not (act = ''out'' and exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.out_at is null))) then');

-- the clock rows written afterwards are hand-made, edited by whoever wrote them
select pg_temp.patch('public.forgot_clock_out(uuid,timestamp without time zone)'::regprocedure,
  'perform set_config(''app.clock_close'', ''on'', true);
  insert into public.hours',
  'perform set_config(''app.clock_close'', ''on'', true);
  -- hours filled from the rota (no clock) for this shift: the told time replaces them
  delete from public.hours x where x.person_id = e.person_id and x.work_date = e.work_date and x.clock_in is null and not x.no_show
     and x.confirmed_by is null and x.start_at < pay_out and x.end_at > pay_in;
  insert into public.hours');
select pg_temp.patch('public.forgot_clock_out(uuid,timestamp without time zone)'::regprocedure,
  'returning id into hid;
  perform set_config(''app.clock_close'', ''off'', true);',
  'returning id into hid;
  update public.hours set hand_made = true, edited_by = e.person_id where id = hid;
  perform set_config(''app.clock_close'', ''off'', true);');
select pg_temp.patch('public.close_clock_entry(uuid,timestamp without time zone)'::regprocedure,
  'returning id into hid;
  perform set_config(''app.clock_close'', ''off'', true);',
  'returning id into hid;
  update public.hours set hand_made = true, edited_by = app.me() where id = hid;
  perform set_config(''app.clock_close'', ''off'', true);
  -- a shift lead or another manager closing someone''s clock-in: the GM hears about it
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, ''clocked_out_by'', e.id::text, ''Clocked out by someone else'',
         format(''%s clocked %s out at %s (clocked in %s). Check the hours.'', coalesce((select full_name from public.people where id = app.me()), ''Someone''),
                (select full_name from public.people where id = e.person_id), to_char(local_out, ''HH24:MI''), to_char(local_in, ''HH24:MI'')),
         ''Odjavio/la ga je neko drugi'',
         format(''%s je odjavio/la osobu %s u %s (prijava u %s). Proveri sate.'', coalesce((select full_name from public.people where id = app.me()), ''Neko''),
                (select full_name from public.people where id = e.person_id), to_char(local_out, ''HH24:MI''), to_char(local_in, ''HH24:MI'')),
         ''#/end?r='' || e.restaurant_id || ''&d='' || e.work_date || ''&at=hours''
    from public.role_assignments ra
   where ra.restaurant_id = e.restaurant_id and ra.role = ''gm''
     and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> app.me()
  on conflict do nothing;');

-- I6 a no-show opens a shift to cover ------------------------------------------------------------------------------
select pg_temp.patch('public.mark_no_show(uuid,uuid,date,text)'::regprocedure,
  '  return hid;
end',
  '  if not exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.work_date = day and o.from_person = pid
                   and o.start_at = sh.start_at and o.filled_by is null) then
    insert into public.open_shifts (restaurant_id, department_id, work_date, start_at, end_at, break_min, job_title, from_person, reason)
    values (rid, sh.department_id, day, sh.start_at, sh.end_at, coalesce(sh.break_min, 0), sh.job_title, pid, ''no_show'');
  end if;
  return hid;
end');

-- I7 cash -------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.guard_closes()'::regprocedure,
  '     and not exists (select 1 from public.hours h where h.person_id = new.witness_id and h.restaurant_id = new.restaurant_id and h.work_date = new.business_date and not coalesce(h.no_show, false)) then
    raise exception ''The witness must have worked that day, or be a manager'' using errcode = ''23514'';',
  '     then
    raise exception ''The witness must have clocked in that day, or be a manager'' using errcode = ''23514'';');
select pg_temp.patch('app.guard_closes()'::regprocedure,
  'if new.report_file is null and coalesce(new.net_sales, 0) > 0
     and (tg_op = ''INSERT'' or old.report_file is not null) then',
  'if coalesce(new.net_sales, 0) = 0 and (tg_op = ''INSERT'' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception ''A day with no sales needs a witness who is not the closer'' using errcode = ''23514'';
  end if;
  if new.report_file is null
     and (tg_op = ''INSERT'' or old.report_file is not null) then');
select pg_temp.patch('public.check_close_slip(uuid,boolean,text)'::regprocedure,
  '     and c.witness_id is distinct from app.me() and not app.is_owner() then
    raise exception ''A manager of this restaurant or the witness checks the slip'' using errcode = ''42501'';',
  '     and not app.is_owner() then
    raise exception ''A manager of this restaurant checks the slip'' using errcode = ''42501'';
  end if;
  if c.witness_id = app.me() then
    raise exception ''The witness of this close does not check its slip'' using errcode = ''42501'';');
select pg_temp.patch('public.slips_to_check()'::regprocedure,
  'or c.witness_id = app.me() or app.is_owner())',
  'or app.is_owner()) and c.witness_id is distinct from app.me()');

-- I9 self-audits (owner decision 6): an audit filled in by someone who works at that restaurant is a self-check.
-- Scores come back split, so Ranking can use outside audits only and Today can label self-checks.
drop function if exists public.audit_scores(date, date);
create function public.audit_scores(d_from date, d_to date)
returns table (restaurant_id uuid, key text, title text, audits integer, avg_score numeric, last_score numeric, last_at timestamptz, self_check boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select x.restaurant_id, x.key, x.title, count(*)::int, round(avg(x.score), 1),
         (array_agg(x.score order by x.filled_at desc))[1], max(x.filled_at), x.self_check
  from (select e.restaurant_id, t.key, t.title, e.score, e.filled_at,
               coalesce(app.works_on(e.filled_by, e.restaurant_id, (e.filled_at at time zone 'Europe/Belgrade')::date), true) as self_check
          from public.form_entries e join public.form_templates t on t.id = e.template_id
         where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null
           and (e.filled_at at time zone 'Europe/Belgrade')::date between d_from and d_to
           and (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'control_centre', 1))) x
  group by x.restaurant_id, x.key, x.title, x.self_check
$$;
revoke all on function public.audit_scores(date, date) from public, anon;
grant execute on function public.audit_scores(date, date) to authenticated;

-- I8 links ------------------------------------------------------------------------------------------------------
select pg_temp.patch('app.guard_hours()'::regprocedure, '''#/endofday?d='' || new.work_date', '''#/end?r='' || new.restaurant_id || ''&d='' || new.work_date || ''&at=hours''');
select pg_temp.patch('public.forgot_clock_out(uuid,timestamp without time zone)'::regprocedure, '''#/endofday?d='' || e.work_date', '''#/end?r='' || e.restaurant_id || ''&d='' || e.work_date || ''&at=hours''');
select pg_temp.patch('public.check_close_slip(uuid,boolean,text)'::regprocedure, '''#/endofday?r=''', '''#/end?r=''');
update public.notifications set url = replace(url, '#/endofday?', '#/end?') where url like '#/endofday?%';

commit;
