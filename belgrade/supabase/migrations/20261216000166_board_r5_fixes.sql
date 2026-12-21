-- Fresh board round 5 fixes (21 Dec). Audits are not touched here.
-- F1 Checklists: corrections are shown and the first answers kept; value items (number, unit, limits); kitchen pair;
--    history with missed days; other restaurants' checklists are not readable.
-- F2 Hours: a change to confirmed hours is marked and re-opened; clocked/confirmed hours deleted only by HR/owner with a
--    reason; no no-show over a clock-in; Fill from the rota only for ended shifts of people who did not clock.
-- F3 No-show cover disappears when the person arrives; cover candidates carry a phone; inbox counts only what you may confirm.
-- F4 Money: card gaps and till tips need a witness; a change after the close shows old against new and tells owners;
--    the second-person check covers every day.
-- F5 Payroll: period lines with holiday/overtime/above-contract hours; pending raises and minimum wage warned at close;
--    a waiting rate can still be approved after the month is locked (correction); holidays inside sick leave counted as sick.
-- F6 Evidencija: week total and over-40 on the home sheet when the week ends elsewhere.
-- F7 08:30 push: the screens' own figures (without VAT, weekday-weighted budget).
-- F8 Incidents: category, urgency, photo, idempotent send, reporter told when closed, register by dates.
-- F9 Hygiene minimum missing is an HR alert; certificate register; own certificates and a 30-day reminder.
-- F10 Health check: scheduler never ran / last run failed / stuck or failed notifications.
-- F11 Kitchen lead: rota and clocked hours of one department, nothing else.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000166'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000166 is older than one already applied: running it again would undo later fixes';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'ops_issues' and column_name = 'category') then
    raise exception 'Migration 20261216000166 is already applied: nothing to do';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

create or replace function public.app_min_version() returns integer language sql stable as $$ select 84 $$;

-- F1 checklists -------------------------------------------------------------------------------------------------------
alter table public.form_entries add column if not exists corrected_by uuid references public.people(id) on delete set null;
alter table public.form_entries add column if not exists corrected_at timestamptz;
alter table public.form_entries add column if not exists original_answers jsonb;
alter table public.form_templates add column if not exists since date not null default (((now() at time zone 'Europe/Belgrade') - interval '6 hours')::date);
update public.form_templates t set since = coalesce((select min(e.due_on) from public.form_entries e
    where e.restaurant_id = t.restaurant_id and e.kind = 'checklist'), t.since) where t.kind = 'checklist';

drop policy if exists form_templates_sel on public.form_templates;
create policy form_templates_sel on public.form_templates for select to authenticated
  using (kind <> 'checklist' or app.manages(restaurant_id) or app.on_shift(restaurant_id) or app.can_inspect(restaurant_id));

create or replace function app.check_key(p_which text, rid uuid) returns text language sql immutable as $$
  select case p_which when 'opening' then 'open_' when 'closing' then 'close_' when 'kitchen_opening' then 'kopen_'
         when 'kitchen_closing' then 'kclose_' end || replace(rid::text, '-', '') $$;
create or replace function app.check_which(k text) returns text language sql immutable as $$
  select case when k like 'kopen\_%' then 'kitchen_opening' when k like 'kclose\_%' then 'kitchen_closing'
              when k like 'open\_%' then 'opening' else 'closing' end $$;

-- The kitchen pair, and the front-of-house lists without the kitchen's own items (only items still word for word as shipped).
create or replace function app.ensure_checklists(rid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if app.is_head_office(rid) then return; end if;
  insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields) values
  (app.check_key('opening', rid), 'checklist', 'Opening checklist', 'Lista za otvaranje', rid, $j$[
    {"id":"o01","type":"yesno","label":"Lights, music and air conditioning on","label_sr":"Uključi svetla, muziku i klimu"},
    {"id":"o04","type":"yesno","label":"Cash float counted","label_sr":"Kusur u kasi prebrojan"},
    {"id":"o05","type":"yesno","label":"Card terminals and till working","label_sr":"Terminali za kartice i kasa rade"},
    {"id":"o06","type":"yesno","label":"Floor, tables and terrace clean and set","label_sr":"Sala, stolovi i terasa čisti i postavljeni"},
    {"id":"o07","type":"yesno","label":"Toilets clean and stocked","label_sr":"Toaleti čisti i snabdeveni"},
    {"id":"o08","type":"yesno","label":"Bar and kitchen stocked for the day","label_sr":"Šank i kuhinja snabdeveni za ceo dan"},
    {"id":"o09","type":"yesno","label":"Staff in clean uniform","label_sr":"Osoblje u čistim uniformama"},
    {"id":"o10","type":"yesno","label":"Entrances and emergency exits clear","label_sr":"Ulazi i izlazi za slučaj opasnosti slobodni"},
    {"id":"o11","type":"yesno","label":"Allergen list is up to date and the floor knows it","label_sr":"Lista alergena je ažurna i sala je zna"}]$j$::jsonb),
  (app.check_key('closing', rid), 'checklist', 'Closing checklist', 'Lista za zatvaranje', rid, $j$[
    {"id":"c05","type":"yesno","label":"Bar and floor cleaned and sanitised","label_sr":"Šank i sala očišćeni i dezinfikovani"},
    {"id":"c11","type":"yesno","label":"Coffee machine and bar equipment off","label_sr":"Aparat za kafu i oprema na šanku isključeni"},
    {"id":"c06","type":"yesno","label":"Rubbish taken out","label_sr":"Smeće izneto"},
    {"id":"c07","type":"yesno","label":"Cash counted and put away safely","label_sr":"Pazar prebrojan i sigurno odložen"},
    {"id":"c08","type":"yesno","label":"Lights and music off","label_sr":"Svetla i muzika isključeni"},
    {"id":"c09","type":"yesno","label":"Windows and back doors locked","label_sr":"Prozori i zadnja vrata zaključani"},
    {"id":"c10","type":"yesno","label":"Front door locked and alarm on","label_sr":"Ulazna vrata zaključana i alarm uključen"}]$j$::jsonb),
  (app.check_key('kitchen_opening', rid), 'checklist', 'Kitchen opening checklist', 'Kuhinja: lista za otvaranje', rid, $j$[
    {"id":"k01","type":"number","unit":"°C","min":0,"max":5,"label":"Fridge temperature","label_sr":"Temperatura frižidera"},
    {"id":"k02","type":"number","unit":"°C","min":-30,"max":-18,"label":"Freezer temperature","label_sr":"Temperatura zamrzivača"},
    {"id":"k03","type":"yesno","label":"Gas and kitchen equipment on and working","label_sr":"Gas i kuhinjska oprema uključeni i rade"},
    {"id":"k04","type":"yesno","label":"Deliveries checked on arrival: temperature, dates, packaging","label_sr":"Isporuke proverene na prijemu: temperatura, rokovi, pakovanje"},
    {"id":"k05","type":"number","unit":"°C","min":-30,"max":5,"optional":true,"label":"Temperature of chilled goods received","label_sr":"Temperatura primljene hlađene robe"},
    {"id":"k06","type":"yesno","label":"Allergen list checked against today's menu","label_sr":"Lista alergena proverena prema današnjem meniju"},
    {"id":"k07","type":"yesno","label":"Work surfaces and boards cleaned and sanitised","label_sr":"Radne površine i daske očišćene i dezinfikovane"},
    {"id":"k08","type":"yesno","label":"No signs of pests","label_sr":"Nema tragova štetočina"}]$j$::jsonb),
  (app.check_key('kitchen_closing', rid), 'checklist', 'Kitchen closing checklist', 'Kuhinja: lista za zatvaranje', rid, $j$[
    {"id":"k11","type":"yesno","label":"Food covered, labelled with date and allergens, and put in the fridge","label_sr":"Hrana pokrivena, obeležena datumom i alergenima i odložena u frižider"},
    {"id":"k12","type":"number","unit":"°C","min":0,"max":5,"label":"Fridge temperature","label_sr":"Temperatura frižidera"},
    {"id":"k13","type":"number","unit":"°C","min":-30,"max":-18,"label":"Freezer temperature","label_sr":"Temperatura zamrzivača"},
    {"id":"k14","type":"yesno","label":"Gas off","label_sr":"Gas isključen"},
    {"id":"k15","type":"yesno","label":"Ovens and fryers off","label_sr":"Rerne i friteze isključene"},
    {"id":"k16","type":"yesno","label":"Kitchen cleaned and sanitised","label_sr":"Kuhinja očišćena i dezinfikovana"},
    {"id":"k17","type":"yesno","label":"Rubbish taken out","label_sr":"Smeće izneto"}]$j$::jsonb)
  on conflict (key) do nothing;
end $$;

do $$
declare r record; t record; keep jsonb; add jsonb;
begin
  for r in select id from public.restaurants where not app.is_head_office(id) loop
    for t in select * from public.form_templates where kind = 'checklist' and restaurant_id = r.id and (key like 'open\_%' or key like 'close\_%') loop
      select coalesce(jsonb_agg(f order by n), '[]'::jsonb) into keep from jsonb_array_elements(t.fields) with ordinality x(f, n)
       where not ((f ->> 'id', f ->> 'label') in (('o02', 'Fridge and freezer temperatures logged'), ('o03', 'Gas and kitchen equipment on and working'),
             ('c01', 'Food covered, dated and put in the fridge'), ('c02', 'Fridge and freezer temperatures logged'), ('c03', 'Gas off'),
             ('c04', 'Ovens, fryers and coffee machine off')));
      keep := (select coalesce(jsonb_agg(case when f ->> 'id' = 'c05' and f ->> 'label' = 'Kitchen and bar cleaned'
                 then f || '{"label":"Bar and floor cleaned and sanitised","label_sr":"Šank i sala očišćeni i dezinfikovani"}'::jsonb else f end order by n), '[]'::jsonb)
                 from jsonb_array_elements(keep) with ordinality x(f, n));
      add := case when t.key like 'open\_%' then '{"id":"o11","type":"yesno","label":"Allergen list is up to date and the floor knows it","label_sr":"Lista alergena je ažurna i sala je zna"}'::jsonb
             else '{"id":"c11","type":"yesno","label":"Coffee machine and bar equipment off","label_sr":"Aparat za kafu i oprema na šanku isključeni"}'::jsonb end;
      if jsonb_array_length(keep) < 30 and not exists (select 1 from jsonb_array_elements(keep) f where f ->> 'id' = add ->> 'id') then keep := keep || add; end if;
      update public.form_templates set fields = keep, version = version + 1, updated_at = now() where id = t.id and fields is distinct from keep;
    end loop;
    perform app.ensure_checklists(r.id);
  end loop;
end $$;

create or replace function public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text; it jsonb; mn numeric; mx numeric;
begin
  if p_rid is null or not coalesce(app.can(p_rid, 'hr_records', 2), false) then raise exception 'Only the GM or an owner changes the checklist' using errcode = '42501'; end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    it := jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
    if x ->> 'type' = 'number' then
      mn := nullif(btrim(coalesce(x ->> 'min', '')), '')::numeric; mx := nullif(btrim(coalesce(x ->> 'max', '')), '')::numeric;
      if mn > mx then raise exception 'The lowest value is above the highest for: %', en; end if;
      it := it || jsonb_strip_nulls(jsonb_build_object('type', 'number', 'unit', left(btrim(coalesce(x ->> 'unit', '')), 10), 'min', mn, 'max', mx,
              'optional', case when (x ->> 'optional')::boolean then true end));
    end if;
    out_ := out_ || it;
  end loop;
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $$;

create or replace function public.save_checklist(p_rid uuid, p_which text, p_ans jsonb, p_finish boolean default false) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; bd date := app.business_day(); clean jsonb; f jsonb; k text; v text; missing int := 0; nonote text; bad boolean; changed boolean;
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  if app.check_key(p_which, p_rid) is null or jsonb_typeof(coalesce(p_ans, '{}'::jsonb)) <> 'object' then raise exception 'Pick the opening or the closing checklist'; end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid and key = app.check_key(p_which, p_rid);
  if t.id is null then raise exception 'This checklist is not set up for this restaurant'; end if;
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on, kind, started_by)
  values (t.id, t.version, t.fields, p_rid, bd::text, bd, 'checklist', app.me())
  on conflict do nothing;
  select * into e from public.form_entries where template_id = t.id and restaurant_id = p_rid and person_id is null and stage = bd::text for update;
  if e.status = 'done' and not app.manages(p_rid) then raise exception 'This checklist is already finished. A manager can correct it' using errcode = '42501'; end if;
  clean := e.answers;
  for f in select * from jsonb_array_elements(e.fields) loop
    k := f ->> 'id';
    if coalesce(p_ans, '{}') ? k then
      v := btrim(coalesce(p_ans ->> k, ''));
      if v = '' then clean := clean - k;
      elsif f ->> 'type' = 'number' then
        v := replace(v, ',', '.');
        if v !~ '^-?[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'Type a number for: %', f ->> 'label' using errcode = '22023'; end if;
        clean := clean || jsonb_build_object(k, v);
      elsif v in ('yes', 'no') then clean := clean || jsonb_build_object(k, v);
      else raise exception 'Pick Yes or No for: %', f ->> 'label'; end if;
    end if;
    if coalesce(p_ans, '{}') ? (k || '_note') then
      v := left(btrim(coalesce(p_ans ->> (k || '_note'), '')), 200);
      if v = '' then clean := clean - (k || '_note'); else clean := clean || jsonb_build_object(k || '_note', v); end if;
    end if;
    bad := case when not clean ? k then false
                when f ->> 'type' = 'number' then coalesce((clean ->> k)::numeric < (f ->> 'min')::numeric, false) or coalesce((clean ->> k)::numeric > (f ->> 'max')::numeric, false)
                else clean ->> k = 'no' end;
    if not clean ? k then
      if not coalesce((f ->> 'optional')::boolean, false) then missing := missing + 1; end if;
    elsif bad and length(coalesce(clean ->> (k || '_note'), '')) < 2 then nonote := coalesce(nonote, f ->> 'label'); end if;
  end loop;
  if p_finish or e.status = 'done' then
    if missing > 0 then raise exception 'Answer every item first (% left)', missing using errcode = '23514'; end if;
    if nonote is not null then raise exception 'Add a short note for: %', nonote using errcode = '23514'; end if;
  end if;
  changed := e.status = 'done' and clean is distinct from e.answers;
  update public.form_entries set answers = clean,
    status = case when p_finish then 'done' else status end,
    filled_by = case when p_finish and e.status = 'open' then app.me() else filled_by end,
    filled_at = case when p_finish and e.status = 'open' then now() else filled_at end,
    original_answers = case when p_finish and e.status = 'open' then clean when changed then coalesce(original_answers, e.answers) else original_answers end,
    corrected_by = case when changed then app.me() else corrected_by end,
    corrected_at = case when changed then now() else corrected_at end
   where id = e.id;
  return jsonb_build_object('done', p_finish or e.status = 'done');
end $$;

create or replace function public.today_checklists() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
      'which', app.check_which(t.key),
      'fields', coalesce(e.fields, t.fields), 'items', t.fields, 'answers', coalesce(e.answers, '{}'::jsonb),
      'done', coalesce(e.status = 'done', false), 'by', p.full_name, 'at', e.filled_at,
      'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'original', case when e.corrected_at is not null then e.original_answers end,
      'can_edit', app.can(r.id, 'hr_records', 2))
      order by r.name, array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key))), '[]'::jsonb)
  from public.restaurants r
  join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active
  left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = app.business_day()::text
  left join public.people p on p.id = e.filled_by
  left join public.people c on c.id = e.corrected_by
  where auth.uid() is not null and app.me() is not null and r.active and not app.is_head_office(r.id)
    and (app.manages(r.id) or app.on_shift(r.id))
$$;

create or replace function public.checklist_history(p_rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; bd date := app.business_day(); days jsonb; lists jsonb;
begin
  if p_rid is null or not app.can_inspect(p_rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('which', app.check_which(t.key), 'since', t.since, 'fields', t.fields)
           order by array_position(array['opening', 'kitchen_opening', 'closing', 'kitchen_closing'], app.check_which(t.key))), '[]'::jsonb) into lists
    from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active;
  select coalesce(jsonb_agg(jsonb_build_object('day', d::date,
           'closed', exists (select 1 from public.daily_closes c where c.restaurant_id = p_rid and c.business_date = d::date and c.closed_all_day),
           'lists', coalesce((select jsonb_object_agg(app.check_which(t.key), jsonb_build_object('done', e.status = 'done', 'by', p.full_name, 'at', e.filled_at,
                       'corrected_by', c.full_name, 'corrected_at', e.corrected_at, 'fields', e.fields, 'answers', e.answers,
                       'original', case when e.corrected_at is not null then e.original_answers end))
                     from public.form_entries e join public.form_templates t on t.id = e.template_id
                     left join public.people p on p.id = e.filled_by left join public.people c on c.id = e.corrected_by
                    where e.restaurant_id = p_rid and e.kind = 'checklist' and e.person_id is null and e.stage = d::date::text), '{}'::jsonb))
         order by d desc), '[]'::jsonb) into days
    from generate_series(greatest(m0, coalesce((select min(t.since) from public.form_templates t where t.restaurant_id = p_rid and t.kind = 'checklist' and t.active), m0)),
                         least(m1, bd), interval '1 day') d;
  return jsonb_build_object('restaurant', (select name from public.restaurants where id = p_rid), 'today', bd, 'lists', lists, 'days', days);
end $$;
revoke all on function public.checklist_history(uuid, date) from public, anon;
grant execute on function public.checklist_history(uuid, date) to authenticated;

-- F2 hours -----------------------------------------------------------------------------------------------------------
-- R5: "covered by the clock" holds only for rows nobody has confirmed, not your own, no break taken away and no unapproved
-- early start. Anything else is a change by hand.
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  $a$and new.end_at <= new.clock_out;$a$,
  $b$and new.end_at <= new.clock_out
               and old.confirmed_by is null and new.person_id is distinct from app.me() and new.break_min >= old.break_min
               and (new.start_at >= coalesce(new.rota_start, old.start_at) or new.early_ok);$b$);
-- the person hears about a change to hours already confirmed
select pg_temp.patch('app.guard_hours_hand()'::regprocedure,
  $a$  -- I4: the home GM hears about hours booked at another restaurant$a$,
  $b$  if tg_op = 'UPDATE' and old.confirmed_by is not null and times_changed and new.hand_made then
    perform app.notify(new.person_id, 'hours_changed', new.id::text || ':p' || extract(epoch from now())::bigint,
      'Your confirmed hours changed', format('%s: now %s–%s. Open My hours and ask to fix if it is wrong.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
      'Tvoji potvrđeni sati su promenjeni', format('%s: sada %s–%s. Otvori Moji sati i zatraži ispravku ako nije tačno.', to_char(new.work_date, 'DD.MM.YYYY'), to_char(new.start_at, 'HH24:MI'), to_char(new.end_at, 'HH24:MI')),
      '#/myhours');
  end if;
  -- I4: the home GM hears about hours booked at another restaurant$b$);

create table if not exists public.hours_deletions (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  person_id uuid references public.people(id) on delete set null,
  work_date date not null, start_at timestamp, end_at timestamp, clock_in timestamp, clock_out timestamp,
  deleted_by uuid references public.people(id) on delete set null,
  reason text not null, deleted_at timestamptz not null default now());
alter table public.hours_deletions enable row level security;
create policy hours_deletions_read on public.hours_deletions for select to authenticated using (app.is_owner() or app.is_group_hr());
revoke all on public.hours_deletions from anon, authenticated;
grant select on public.hours_deletions to authenticated;

select pg_temp.patch('app.guard_hours_delete()'::regprocedure, $a$  return old;
end$a$, $b$  if old.clock_in is not null or old.confirmed_by is not null then
    if not coalesce(app.is_owner() or app.is_group_hr(), false) or length(btrim(coalesce(current_setting('app.delete_reason', true), ''))) < 3 then
      raise exception 'Clocked or confirmed hours are deleted only by group HR or an owner, with a reason' using errcode = '42501';
    end if;
    insert into public.hours_deletions (restaurant_id, person_id, work_date, start_at, end_at, clock_in, clock_out, deleted_by, reason)
    values (old.restaurant_id, old.person_id, old.work_date, old.start_at, old.end_at, old.clock_in, old.clock_out, app.me(), btrim(current_setting('app.delete_reason', true)));
    perform app.notify(ra.person_id, 'hours_changed', old.id::text || ':del', 'Hours deleted',
        format('%s: hours of %s were deleted. Reason: %s', to_char(old.work_date, 'DD.MM.YYYY'), (select full_name from public.people where id = old.person_id), btrim(current_setting('app.delete_reason', true))),
        'Sati obrisani', format('%s: obrisani su sati za %s. Razlog: %s', to_char(old.work_date, 'DD.MM.YYYY'), (select full_name from public.people where id = old.person_id), btrim(current_setting('app.delete_reason', true))),
        '#/end?r=' || old.restaurant_id || '&d=' || old.work_date || '&at=hours')
      from public.role_assignments ra where ra.restaurant_id = old.restaurant_id and ra.role::text = 'gm' and app.role_live(ra);
  end if;
  return old;
end$b$);

create or replace function public.delete_hours(hid uuid, why text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not coalesce(app.is_owner() or app.is_group_hr(), false) then raise exception 'Only group HR or an owner deletes hours' using errcode = '42501'; end if;
  if length(btrim(coalesce(why, ''))) < 3 then raise exception 'Say why' using errcode = '23514'; end if;
  perform set_config('app.delete_reason', left(btrim(why), 300), true);
  delete from public.hours where id = hid;
  perform set_config('app.delete_reason', '', true);
end $$;
revoke all on function public.delete_hours(uuid, text) from public, anon;
grant execute on function public.delete_hours(uuid, text) to authenticated;

-- a clocked day cannot come back as a no-show row either
drop trigger if exists guard_hours_noshow on public.hours;
create trigger guard_hours_noshow before insert or update on public.hours for each row execute function app.guard_no_show();

create or replace function public.hours_from_rota(rid uuid, d date) returns integer
language plpgsql set search_path = public, pg_temp as $$
declare n int;
begin
  if not app.can(rid, 'hours', 2) then raise exception 'Managers only'; end if;
  -- only shifts that are over, and only people who did not clock that day: the clock speaks for the others
  insert into public.hours (restaurant_id, person_id, work_date, start_at, end_at, break_min, source, rota_start)
  select s.restaurant_id, s.person_id, s.work_date, s.start_at, s.end_at, s.break_min, 'rota', s.start_at
  from public.shifts s
  where s.restaurant_id = rid and s.work_date = d and s.kind = 'work'
    and s.end_at <= (now() at time zone 'Europe/Belgrade')
    and not exists (select 1 from public.clock_entries c where c.person_id = s.person_id and c.work_date = d)
    and not exists (select 1 from public.hours h where h.person_id = s.person_id and h.work_date = d
                      and h.start_at < s.end_at and h.end_at > s.start_at)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- a clock-out that replaces rota-filled hours clears "typed by": the times are now the clock's
select pg_temp.patch('public.clock(uuid,text,numeric,numeric,numeric,text)'::regprocedure,
  $a$early_ok = false,
             confirmed_by = null$a$,
  $b$early_ok = false,
             hand_made = false, edited_by = null, editors = '{}',
             confirmed_by = null$b$);

-- F3 cover -----------------------------------------------------------------------------------------------------------
create or replace function app.no_show_gone() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare o public.open_shifts; h public.hours := old;
begin
  if not coalesce(h.no_show, false) or (tg_op = 'UPDATE' and coalesce(new.no_show, false)) then return null; end if;
  for o in select * from public.open_shifts where from_person = h.person_id and restaurant_id = h.restaurant_id and work_date = h.work_date and reason = 'no_show' loop
    if o.filled_by is null then delete from public.open_shifts where id = o.id;
    else
      perform app.notify(ra.person_id, 'no_show', o.id::text || ':back', 'They are here after all',
          format('%s is not a no-show: the cover for %s was already given to %s.', (select full_name from public.people where id = h.person_id), to_char(h.work_date, 'DD.MM.'), (select full_name from public.people where id = o.filled_by)),
          'Ipak je tu', format('%s nije nedolazak: zamena za %s je već dodeljena osobi %s.', (select full_name from public.people where id = h.person_id), to_char(h.work_date, 'DD.MM.'), (select full_name from public.people where id = o.filled_by)),
          '#/rota?r=' || h.restaurant_id)
        from public.role_assignments ra where ra.restaurant_id = h.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra);
    end if;
  end loop;
  return null;
end $$;
create trigger zz_no_show_gone after update or delete on public.hours for each row execute function app.no_show_gone();

drop function public.cover_candidates(uuid);
create function public.cover_candidates(oid uuid)
returns table(person_id uuid, full_name text, department text, job_title text, same_department boolean, week_hours numeric, blocked text, phone text)
language sql stable security definer set search_path = public, pg_temp as $$
  with o as (select * from public.open_shifts where id = oid and app.can(restaurant_id, 'rota_edit', 1)),
  wk as (select o.work_date - (extract(isodow from o.work_date)::int - 1) as w0 from o)
  select p.id, p.full_name, d.name, p.job_title, p.department_id is not distinct from o.department_id,
         round(coalesce((select sum(app.real_minutes(s.start_at, s.end_at) - s.break_min) / 60.0 from public.shifts s, wk
                         where s.person_id = p.id and s.kind = 'work' and s.work_date between wk.w0 and wk.w0 + 6), 0)::numeric, 1),
         app.starter_block(p.id), p.phone
  from o
  join public.people p on app.works_at(p.id, o.restaurant_id)
  left join public.departments d on d.id = p.department_id
  where p.id is distinct from o.from_person and not p.off_rota
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at and s.end_at > o.start_at)
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 5 desc, 7 nulls first, 6, 2
  limit 40
$$;
revoke all on function public.cover_candidates(uuid) from public, anon;
grant execute on function public.cover_candidates(uuid) to authenticated;

-- inbox: only the hours this person may confirm count
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$and h.confirmed_by is null and h.person_id <> person and h.work_date$a$,
  $b$and h.confirmed_by is null and h.person_id <> person and app.may_confirm_edits(h.editors) and h.work_date$b$);

-- F4 money -----------------------------------------------------------------------------------------------------------
alter table public.daily_closes add column if not exists original_sales numeric(14,2);
alter table public.daily_closes add column if not exists original_cash numeric(14,2);
alter table public.daily_closes add column if not exists original_card numeric(14,2);

select pg_temp.patch('app.guard_closes()'::regprocedure,
  $a$'original_cash_diff', 'sales_ex_vat'$a$, $b$'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'sales_ex_vat'$b$);
select pg_temp.patch('app.guard_closes()'::regprocedure,
  $a$  -- fresh board A: the Z photo is always needed$a$,
  $b$  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed$b$);
select pg_temp.patch('app.guard_closes()'::regprocedure,
  $a$      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);$a$,
  $b$      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;$b$);
select pg_temp.patch('app.guard_closes()'::regprocedure,
  $a$new.changed_after_close := false; new.original_cash_diff := null;$a$,
  $b$new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;$b$);

create or replace function app.money_text(o public.daily_closes, n public.daily_closes, lang text) returns text
language sql immutable set search_path = public, pg_temp as $$
  select concat_ws(' · ',
    case when n.net_sales is distinct from o.net_sales then (case lang when 'sr' then 'promet ' else 'sales ' end) || to_char(round(o.net_sales), 'FM999,999,999,990') || ' → ' || to_char(round(n.net_sales), 'FM999,999,999,990') || ' RSD' end,
    case when n.cash_counted is distinct from o.cash_counted then (case lang when 'sr' then 'gotovina ' else 'cash ' end) || to_char(round(o.cash_counted), 'FM999,999,999,990') || ' → ' || to_char(round(n.cash_counted), 'FM999,999,999,990') || ' RSD' end,
    case when n.card_payments is distinct from o.card_payments then (case lang when 'sr' then 'kartice ' else 'cards ' end) || to_char(round(o.card_payments), 'FM999,999,999,990') || ' → ' || to_char(round(n.card_payments), 'FM999,999,999,990') || ' RSD' end)
$$;
select pg_temp.patch('app.close_signoff_ask()'::regprocedure,
  $a$('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid, new.edit_reason)$a$,
  $b$('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid,
        concat_ws(' · ', new.edit_reason, case when tg_op = 'UPDATE' then nullif(app.money_text(old, new, 'en'), '') end))$b$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure,
  $a$  return null;
end$a$,
  $b$  if tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and (new.net_sales < old.net_sales or new.cash_counted < old.cash_counted) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, 'Figures lowered after the close',
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        'Cifre smanjene posle zatvaranja', format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where ra.restaurant_id is null and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end$b$);

drop function public.slips_to_check();
create function public.slips_to_check()
returns table(id uuid, restaurant_id uuid, restaurant text, business_date date, card_payments numeric, card_terminal numeric, terminal_file text, closed_by uuid, closer text, can_check boolean,
              net_sales numeric, cash_counted numeric, card_tips numeric, report_file text)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.id, c.restaurant_id, r.name, c.business_date, c.card_payments, c.card_terminal, c.terminal_file, c.closed_by, p.full_name,
         c.closed_by is distinct from app.me()
         and ((app.can(c.restaurant_id, 'end_of_day', 2) and app.my_rank(c.restaurant_id) >= app.role_rank('manager'))
              or app.is_owner()) and c.witness_id is distinct from app.me(),
         c.net_sales, c.cash_counted, c.card_tips, c.report_file
    from public.daily_closes c join public.restaurants r on r.id = c.restaurant_id
    left join public.people p on p.id = c.closed_by
   where not c.closed_all_day and (c.card_payments > 0 or c.net_sales > 0) and c.slip_checked_at is null and c.business_date >= date '2026-12-17'
     and c.business_date < (now() at time zone 'Europe/Belgrade')::date
     and (app.can(c.restaurant_id, 'end_of_day', 2) or app.can(c.restaurant_id, 'control_centre', 1) or app.is_owner())
   order by c.business_date, r.name
$$;
revoke all on function public.slips_to_check() from public, anon;
grant execute on function public.slips_to_check() to authenticated;
select pg_temp.patch('public.check_close_slip(uuid,boolean,text)'::regprocedure,
  $a$  perform set_config('app.slip_check', 'on', true);$a$,
  $b$  if coalesce(ok, false) and abs(coalesce(c.card_diff, 0)) > coalesce((select cash_tolerance from public.group_settings limit 1), 300) then
    raise exception 'The terminal total is not the card sales plus tips (% RSD off). Say what does not match instead', round(c.card_diff) using errcode = '23514';
  end if;
  perform set_config('app.slip_check', 'on', true);$b$);

-- F5 payroll ---------------------------------------------------------------------------------------------------------
-- holidays inside sick leave are sick days
select pg_temp.patch('app.payroll_month_live(uuid,date)'::regprocedure,
  $a$and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick'$a$,
  $b$and (q.kind = 'sick' or not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date))
      and (q.kind = 'sick'$b$);
select pg_temp.patch('app.absence_cost(uuid[],date,date)'::regprocedure,
  $a$and not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date)
      and (q.kind = 'sick'$a$,
  $b$and (q.kind = 'sick' or not exists (select 1 from public.public_holidays ph where ph.country = rr.country and ph.day = dd::date))
      and (q.kind = 'sick'$b$);

drop function public.payroll_rate_periods(uuid, date);
drop function app.payroll_rate_periods_live(uuid, date);
create function app.payroll_rate_periods_live(rid uuid, m0 date)
returns table(person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, week_hours numeric,
              holiday_hours numeric, overtime_hours numeric, above_contract_hours numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  with m as (select (m0 + interval '1 month - 1 day')::date as m1, coalesce((app.rules_at((m0 + interval '1 month - 1 day')::date) ->> 'week_hours')::numeric, 40) as fw),
  ppl as (select distinct x.person_id from app.payroll_month_live(rid, m0) x),
  cuts as (
    select ppl.person_id, m0 as d from ppl
    union select r.person_id, r.effective_from from public.pay_rates r, m where r.status = 'approved' and r.effective_from > m0 and r.effective_from <= m.m1 and r.person_id in (select ppl.person_id from ppl)
    union select t.person_id, t.valid_until + 1 from public.contract_terms t, m where t.valid_until >= m0 and t.valid_until < m.m1 and t.person_id in (select ppl.person_id from ppl)),
  seg as (select c.person_id, c.d as f, coalesce(lead(c.d) over (partition by c.person_id order by c.d) - 1, m.m1) as t from cuts c, m),
  w as (select hd.person_id, hd.work_date, hd.hours, hd.night_hours, hd.holiday_hours, hd.restaurant_id,
               sum(case when hd.confirmed_by is not null then hd.hours else 0 end)
                 over (partition by hd.person_id, date_trunc('week', hd.work_date) order by hd.work_date, hd.id) as wtd, hd.confirmed_by
          from public.hours_detail hd, m where hd.work_date between m0 - 6 and m.m1 and hd.person_id in (select ppl.person_id from ppl)),
  h as (select w.*, p.week_hours from w join public.people p on p.id = w.person_id, m
         where w.work_date between m0 and m.m1 and w.confirmed_by is not null and app.home_on(w.person_id, w.work_date) = rid),
  h2 as (select h.person_id, h.work_date, h.hours, h.night_hours, h.holiday_hours,
                greatest(0, least(h.hours, h.wtd - m.fw)) as ot,
                greatest(0, least(h.hours, h.wtd - coalesce(app.wh_on(h.person_id, h.work_date, h.week_hours), m.fw))) - greatest(0, least(h.hours, h.wtd - m.fw)) as above
           from h, m),
  v as (
    select s.person_id, s.f, s.t, r.hourly_rate as hr, r.monthly_gross as mg, app.wh_on(s.person_id, s.f, p.week_hours) as wh,
           x.hours, x.night, x.hol, x.ot, x.above
      from seg s join public.people p on p.id = s.person_id
      left join lateral app.rate_on(s.person_id, s.f) r on true
      cross join lateral (select coalesce(sum(h2.hours), 0) as hours, coalesce(sum(h2.night_hours), 0) as night, coalesce(sum(h2.holiday_hours), 0) as hol,
                                 coalesce(sum(h2.ot), 0) as ot, coalesce(sum(h2.above), 0) as above
                            from h2 where h2.person_id = s.person_id and h2.work_date between s.f and s.t) x),
  g as (select v.*, row_number() over (partition by v.person_id order by v.f) - row_number() over (partition by v.person_id, v.hr, v.mg, v.wh order by v.f) as grp
          from v where v.hr is not null or v.mg is not null or v.hours > 0),
  pp as (select g.person_id, min(g.f) f, max(g.t) t, g.hr, g.mg, g.wh, sum(g.hours) hours, sum(g.night) night, sum(g.hol) hol, sum(g.ot) ot, sum(g.above) above
           from g group by g.person_id, g.hr, g.mg, g.wh, g.grp)
  select pp.person_id, pp.f, pp.t, pp.hr, pp.mg, round(pp.hours, 2), round(pp.night, 2), pp.wh, round(pp.hol, 2), round(pp.ot, 2), round(pp.above, 2) from pp
   where pp.person_id in (select pp.person_id from pp group by pp.person_id having count(*) > 1)
   order by pp.person_id, pp.f
$$;
revoke all on function app.payroll_rate_periods_live(uuid, date) from public, anon, authenticated;
create function public.payroll_rate_periods(rid uuid, p_month date)
returns table(person_id uuid, period_from date, period_to date, hourly_rate numeric, monthly_gross numeric, hours numeric, night_hours numeric, week_hours numeric,
              holiday_hours numeric, overtime_hours numeric, above_contract_hours numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; snap jsonb;
begin
  if not (app.can(rid, 'payroll', 1) or app.is_owner() or app.is_group_hr()) then
    raise exception 'No access to payroll here' using errcode = '42501';
  end if;
  select s.periods_json into snap from public.payroll_snapshots s where s.restaurant_id = rid and s.month = m0;
  if snap is not null then
    return query select (e ->> 'person_id')::uuid, (e ->> 'period_from')::date, (e ->> 'period_to')::date, (e ->> 'hourly_rate')::numeric,
                        (e ->> 'monthly_gross')::numeric, (e ->> 'hours')::numeric, (e ->> 'night_hours')::numeric, (e ->> 'week_hours')::numeric,
                        (e ->> 'holiday_hours')::numeric, (e ->> 'overtime_hours')::numeric, (e ->> 'above_contract_hours')::numeric
                   from jsonb_array_elements(snap) e;
  else
    return query select * from app.payroll_rate_periods_live(rid, m0);
  end if;
end $$;
revoke all on function public.payroll_rate_periods(uuid, date) from public, anon;
grant execute on function public.payroll_rate_periods(uuid, date) to authenticated;

-- minimum wage: the hourly equivalent of a rate, against the minimum in force
create or replace function app.hourly_of(hourly numeric, gross numeric, wh numeric, j jsonb) returns numeric language sql immutable as $$
  select coalesce(hourly, gross / case when wh > 0 and wh < coalesce((j ->> 'week_hours')::numeric, 40) then wh * 4.333
                                       else coalesce((j ->> 'salaried_month_hours')::numeric, 173.33) end) $$;
create or replace function public.rate_below_min(pid uuid, p_from date, p_hourly numeric, p_gross numeric) returns numeric
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare p public.people; j jsonb := app.rules_at(p_from); mn numeric; r numeric;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not (app.is_group_hr() or app.is_owner() or app.can(p.restaurant_id, 'pay', 1)) then return null; end if;
  mn := (j ->> 'min_hourly_gross')::numeric;
  r := app.hourly_of(p_hourly, p_gross, app.wh_on(p.id, p_from, p.week_hours), j);
  return case when mn > 0 and r < mn - 0.005 then mn end;
end $$;
revoke all on function public.rate_below_min(uuid, date, numeric, numeric) from public, anon;
grant execute on function public.rate_below_min(uuid, date, numeric, numeric) to authenticated;

create or replace function app.payroll_warnings(rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; j jsonb; pend jsonb; low jsonb;
begin
  j := app.rules_at(m1);
  select coalesce(jsonb_agg(jsonb_build_object('person_id', p.id, 'name', p.full_name, 'from', r.effective_from, 'hourly_rate', r.hourly_rate, 'monthly_gross', r.monthly_gross) order by p.full_name), '[]'::jsonb) into pend
    from public.pay_rates r join public.people p on p.id = r.person_id
   where r.status = 'pending' and r.effective_from <= m1 and r.person_id in (select x.person_id from app.payroll_month_live(rid, m0) x);
  select coalesce(jsonb_agg(jsonb_build_object('person_id', y.person_id, 'name', y.full_name, 'rate', round(y.r, 2), 'min', (j ->> 'min_hourly_gross')::numeric) order by y.full_name), '[]'::jsonb) into low
    from (select x.person_id, x.full_name, app.hourly_of(x.hourly_rate, x.monthly_gross, app.wh_on(p.id, m1, p.week_hours), j) as r
            from app.payroll_month_live(rid, m0) x join public.people p on p.id = x.person_id) y
   where y.r < (j ->> 'min_hourly_gross')::numeric - 0.005;
  return jsonb_build_object('pending', pend, 'below_min', low);
end $$;
revoke all on function app.payroll_warnings(uuid, date) from public, anon, authenticated;
create or replace function public.payroll_close_warnings(rid uuid, p_month date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not (app.can(rid, 'payroll', 1) or app.is_owner() or app.is_group_hr()) then raise exception 'No access to payroll here' using errcode = '42501'; end if;
  return app.payroll_warnings(rid, p_month);
end $$;
revoke all on function public.payroll_close_warnings(uuid, date) from public, anon;
grant execute on function public.payroll_close_warnings(uuid, date) to authenticated;
select pg_temp.patch('public.close_payroll_month(uuid,date)'::regprocedure,
  $a$return jsonb_build_object('restaurant_id', rid, 'month', m0);$a$,
  $b$return jsonb_build_object('restaurant_id', rid, 'month', m0) || app.payroll_warnings(rid, m0);$b$);
-- a rate that was waiting when the week was locked can still be decided: it comes out as a correction next month
select pg_temp.patch('app.guard_pay_rates()'::regprocedure,
  $a$if last_locked is not null and ($a$,
  $b$if last_locked is not null and not (tg_op = 'UPDATE' and old.status = 'pending' and new.status in ('approved', 'rejected')
       and row(new.person_id, new.restaurant_id, new.effective_from, new.hourly_rate, new.monthly_gross)
           is not distinct from row(old.person_id, old.restaurant_id, old.effective_from, old.hourly_rate, old.monthly_gross)) and ($b$);

-- F6 evidencija: the week total and over-40 are on the last row of the week (wherever it was), and always also on the home
-- restaurant's own last row of that week, with the hours worked elsewhere beside them
do $$
declare def text := pg_get_functiondef('public.evidencija(uuid,date)'::regprocedure);
  function_parts text[][] := array[
    [$a$week_hours numeric)$a$, $b$week_hours numeric, week_elsewhere numeric)$b$],
    [$a$select h.id, h.person_id, h.work_date, h.start_at, h.end_at,$a$, $b$select h.id, h.person_id, h.work_date, h.start_at, h.end_at, h.restaurant_id as rid_,$b$],
    [$a$             order by a.person_id, date_trunc('week', a.work_date), a.work_date desc, a.start_at desc, a.id desc),$a$,
     $b$             order by a.person_id, date_trunc('week', a.work_date), a.work_date desc, a.start_at desc, a.id desc),
  hlast as (select distinct on (a.person_id, date_trunc('week', a.work_date)) a.id from allh a
             where a.rid_ = rid and app.home_on(a.person_id, a.work_date) = rid
             order by a.person_id, date_trunc('week', a.work_date), a.work_date desc, a.start_at desc, a.id desc),$b$],
    [$a$wsum as (select a.person_id, date_trunc('week', a.work_date)::date wk, sum(a.hrs) s from allh a group by 1, 2),$a$,
     $b$wsum as (select a.person_id, date_trunc('week', a.work_date)::date wk, sum(a.hrs) s, sum(a.hrs) filter (where a.rid_ <> rid) e from allh a group by 1, 2),$b$],
    [$a$case when hx.id in (select wlast.id from wlast) and ws.s > 40 then round(ws.s - 40, 2) end,$a$,
     $b$case when (hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast)) and ws.s > 40 then round(ws.s - 40, 2) end,$b$],
    [$a$         case when hx.id in (select wlast.id from wlast) then round(ws.s, 2) end
    from hx$a$,
     $b$         case when hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast) then round(ws.s, 2) end,
         case when hx.id in (select wlast.id from wlast) or hx.id in (select hlast.id from hlast) then round(ws.e, 2) end
    from hx$b$],
    [$a$null, null, null, null, null, null, null
    from public.requests q$a$, $b$null, null, null, null, null, null, null, null
    from public.requests q$b$],
    [$a$null, null, ph.name, null, null, null, null, null, null, null
    from public.public_holidays ph$a$, $b$null, null, ph.name, null, null, null, null, null, null, null, null
    from public.public_holidays ph$b$]];
  k int;
begin
  for k in 1 .. array_length(function_parts, 1) loop
    if position(function_parts[k][1] in def) = 0 then raise exception 'patch: evidencija text % not found', k; end if;
    def := replace(def, function_parts[k][1], function_parts[k][2]);
  end loop;
  drop function public.evidencija(uuid, date);
  execute def;
end $$;
revoke all on function public.evidencija(uuid, date) from public, anon;
grant execute on function public.evidencija(uuid, date) to authenticated;

-- F7 the owners' 08:30 message: the screens' own figures
create or replace function app.morning_brief_push(force boolean default false) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  today date := (now() at time zone 'Europe/Belgrade')::date;
  y date := today - 1;
  n_rest int; n_closed int; n_bud int; s_bud numeric; of_en text; of_sr text; sales numeric; budget numeric; x record; sent int := 0;
  t_en text; t_sr text; b_en text; b_sr text;
  old_sub text := current_setting('request.jwt.claim.sub', true); old_claims text := current_setting('request.jwt.claims', true);
begin
  if not force and extract(hour from now() at time zone 'Europe/Belgrade') <> 8 then return 0; end if;
  select count(*) into n_rest from public.restaurants r where not app.is_head_office(r.id)
    and exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date >= y - 28);
  t_en := 'Morning brief, ' || to_char(y, 'DD.MM.');
  t_sr := 'Jutarnji pregled, ' || to_char(y, 'DD.MM.');
  for x in select distinct p.id, p.user_id from public.role_assignments ra join public.people p on p.id = ra.person_id
      where ra.role::text in ('owner', 'ceo') and ra.restaurant_id is null and app.role_live(ra)
        and p.user_id is not null and (p.end_date is null or p.end_date >= today)
        and not exists (select 1 from public.notifications n where n.person_id = p.id and n.kind = 'morning_brief' and n.ref = y::text) loop
    perform set_config('request.jwt.claim.sub', x.user_id::text, true);
    perform set_config('request.jwt.claims', json_build_object('sub', x.user_id, 'aal', 'aal2')::text, true);
    select count(*) filter (where r.closed), coalesce(sum(r.net_sales) filter (where r.closed), 0),
           count(*) filter (where r.closed and r.budget_sales > 0), coalesce(sum(r.net_sales) filter (where r.closed and r.budget_sales > 0), 0),
           coalesce(sum(r.budget_sales) filter (where r.closed and r.budget_sales > 0), 0)
      into n_closed, sales, n_bud, s_bud, budget
      from public.report(y, y) r
     where not exists (select 1 from public.daily_closes c where c.restaurant_id = r.restaurant_id and c.business_date = y and c.closed_all_day);
    perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);
    perform set_config('request.jwt.claims', coalesce(old_claims, ''), true);
    of_en := case when n_bud < n_closed then format('%s of %s: ', n_bud, n_closed) else '' end;
    of_sr := case when n_bud < n_closed then format('%s od %s: ', n_bud, n_closed) else '' end;
    if n_closed = 0 then
      b_en := 'No restaurant closed yesterday yet. Tap to see what needs you.';
      b_sr := 'Juče još nijedan restoran nije zatvorio dan. Dodirni da vidiš šta čeka na tebe.';
    else
      b_en := 'Sales without VAT ' || to_char(round(sales), 'FM999G999G999') || ' RSD'
        || case when budget > 0 then ' (' || of_en || case when s_bud >= budget then '+' else '' end || round((s_bud / budget - 1) * 100) || '% vs budget)' else '' end
        || ', ' || n_closed || ' of ' || greatest(n_rest, n_closed) || ' closed. Tap for the traffic lights.';
      b_sr := 'Promet bez PDV-a ' || to_char(round(sales), 'FM999G999G999') || ' RSD'
        || case when budget > 0 then ' (' || of_sr || case when s_bud >= budget then '+' else '' end || round((s_bud / budget - 1) * 100) || '% u odnosu na budžet)' else '' end
        || ', zatvoreno ' || n_closed || ' od ' || greatest(n_rest, n_closed) || '. Dodirni za semafor.';
    end if;
    perform app.notify(x.id, 'morning_brief', y::text, t_en, b_en, t_sr, b_sr, '#/g/today');
    sent := sent + 1;
  end loop;
  return sent;
end $$;

-- F8 incidents and repairs ------------------------------------------------------------------------------------------
alter table public.ops_issues add column category text not null default 'other'
  check (category in ('food_safety', 'accident', 'security', 'equipment', 'other'));
alter table public.ops_issues add column urgent boolean not null default false;
alter table public.ops_issues add column photo text check (length(photo) <= 200);
alter table public.ops_issues add column client_key uuid;
update public.ops_issues set category = case when kind = 'maintenance' then 'equipment' when injury then 'accident' else 'other' end,
       urgent = (kind = 'incident');
create unique index if not exists ops_issues_key on public.ops_issues (created_by, client_key) where client_key is not null;

drop function public.report_issue(uuid, text, text, text, boolean);
create function public.report_issue(p_rid uuid, p_kind text, p_title text, p_detail text default null, p_injury boolean default false,
    p_category text default null, p_urgent boolean default null, p_photo text default null, p_key uuid default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare iid uuid; hurt boolean := coalesce(p_injury, false) and p_kind = 'incident'; ttl text := left(btrim(coalesce(p_title, '')), 120); rn text;
        urg boolean := coalesce(p_urgent, p_kind = 'incident') or (coalesce(p_injury, false) and p_kind = 'incident');
        cat text := coalesce(p_category, case when p_kind = 'maintenance' then 'equipment' when coalesce(p_injury, false) then 'accident' else 'other' end);
begin
  if app.me() is null or p_rid is null or app.is_head_office(p_rid) or not (app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid)) then
    raise exception 'You do not work at this restaurant' using errcode = '42501';
  end if;
  if p_kind not in ('incident', 'maintenance') then raise exception 'Pick incident or repair'; end if;
  if length(ttl) < 2 then raise exception 'Say what happened' using errcode = '23514'; end if;
  perform pg_advisory_xact_lock(hashtext('issue:' || app.me()::text));
  if p_key is not null then
    select id into iid from public.ops_issues where created_by = app.me() and client_key = p_key;
    if iid is not null then return iid; end if;
  end if;
  if (select count(*) from public.ops_issues where created_by = app.me() and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'That is a lot of reports in one hour. Tell your manager directly' using errcode = '23514';
  end if;
  if p_photo is not null and (p_photo not like p_rid::text || '/' || app.me()::text || '/%' or not app.storage_has('issue-photos', p_photo)) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, created_by, category, urgent, photo, client_key)
  values (p_rid, p_kind, ttl, nullif(left(btrim(coalesce(p_detail, '')), 2000), ''), hurt, app.me(), cat, urg, p_photo, p_key) returning id into iid;
  select name into rn from public.restaurants where id = p_rid;
  -- nothing typed goes to a lock screen
  perform app.notify(x.person_id, case when p_kind = 'incident' then 'incident' else 'repair' end, iid::text,
      case when hurt then 'Injury reported' when p_kind = 'incident' then 'New incident' when urg then 'Urgent: something is broken' else 'Something is broken' end, rn || ': open the app to see it',
      case when hurt then 'Prijavljena povreda' when p_kind = 'incident' then 'Novi incident' when urg then 'Hitno: nešto je pokvareno' else 'Nešto je pokvareno' end, rn || ': otvori aplikaciju da vidiš',
      '#/issues?r=' || p_rid)
    from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra) and ra.person_id <> app.me()
           and ((ra.role::text in ('gm', 'manager') and ra.restaurant_id = p_rid)
                or (hurt and ra.role::text in ('owner', 'group_hr'))
                or (urg and (cat = 'food_safety' or p_kind = 'maintenance') and ra.role::text = 'owner'))) x;
  return iid;
end $$;
revoke all on function public.report_issue(uuid, text, text, text, boolean, text, boolean, text, uuid) from public, anon;
grant execute on function public.report_issue(uuid, text, text, text, boolean, text, boolean, text, uuid) to authenticated;

create or replace function public.close_issue(p_id uuid, p_note text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues;
begin
  select * into i from public.ops_issues where id = p_id for update;
  if i.id is null or app.me() is null or not app.manages(i.restaurant_id) then raise exception 'Only a manager of the restaurant closes this' using errcode = '42501'; end if;
  if i.status = 'done' then return; end if;
  if length(btrim(coalesce(p_note, ''))) < 2 then raise exception 'Say what was done' using errcode = '23514'; end if;
  update public.ops_issues set status = 'done', closed_by = app.me(), closed_at = now(), closed_note = left(btrim(p_note), 500) where id = p_id;
  perform app.notify(i.created_by, 'issue_closed', p_id::text, 'Your report is closed', 'Open the app to see what was done.',
    'Tvoja prijava je zatvorena', 'Otvori aplikaciju da vidiš šta je urađeno.', '#/issues?r=' || i.restaurant_id);
end $$;

create or replace function app.issue_json(i public.ops_issues) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', (select name from public.restaurants where id = i.restaurant_id),
    'kind', i.kind, 'title', i.title, 'detail', case when f.full_ then i.detail end, 'injury', i.injury, 'status', i.status, 'created_at', i.created_at,
    'category', i.category, 'urgent', i.urgent, 'photo', case when f.full_ then i.photo end,
    'by', (select full_name from public.people where id = i.created_by), 'closed_at', i.closed_at,
    'closed_by', (select full_name from public.people where id = i.closed_by), 'closed_note', case when f.full_ then i.closed_note end)
  from (select coalesce(i.created_by = app.me() or app.manages(i.restaurant_id) or app.can(i.restaurant_id, 'control_centre', 1)
                        or app.is_hr_role() or app.gm_or_manager(i.restaurant_id), false) as full_) f
$$;

create or replace function public.issues_register(p_rid uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if p_rid is null or not app.can_inspect(p_rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(app.issue_json(i) order by i.created_at), '[]'::jsonb) from public.ops_issues i
           where i.restaurant_id = p_rid and (i.created_at at time zone 'Europe/Belgrade')::date between p_from and p_to
             and app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by, i.kind));
end $$;
revoke all on function public.issues_register(uuid, date, date) from public, anon;
grant execute on function public.issues_register(uuid, date, date) to authenticated;

do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('issue-photos', 'issue-photos', false, 3145728, array['image/jpeg', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists issue_photos_read on storage.objects';
    execute 'drop policy if exists issue_photos_add on storage.objects';
    execute $p$create policy issue_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'issue-photos' and (app.try_uuid((storage.foldername(name))[2]) = app.me()
             or app.manages(app.try_uuid((storage.foldername(name))[1])) or app.is_group_hr()))$p$;
    execute $p$create policy issue_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'issue-photos' and app.try_uuid((storage.foldername(name))[2]) = app.me()
                  and app.is_member(app.try_uuid((storage.foldername(name))[1])))$p$;
  end if;
end $$;

-- urgent things are "act now" in the inbox counts
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$into x, y, z from (select o.kind, o.injury, $a$, $b$into x, y, z from (select o.kind, o.injury or (o.urgent and o.kind = 'maintenance') as injury, $b$);

-- doctor's note: a photo or a PDF, nothing else
select pg_temp.patch('public.set_doctor_note_file(uuid,text)'::regprocedure,
  $a$  if r.doctor_note_file is distinct from path then$a$,
  $b$  if lower(path) !~ '\.(jpg|jpeg|png|webp|pdf)$' then raise exception 'A doctor''s note is a photo or a PDF' using errcode = '22023'; end if;
  if r.doctor_note_file is distinct from path then$b$);

-- F9 certificates --------------------------------------------------------------------------------------------------
select pg_temp.patch('public.hr_alerts()'::regprocedure,
  $a$  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null$a$,
  $b$  union all
  select p.id, p.full_name, p.restaurant_id, 'No hygiene minimum', null, null
  from p cross join t
  where app.law('health') and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota and not p.agency and (p.department_id is not null or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff'))
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum' and (c.done_on is not null or c.expires_on is not null))
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null$b$);

create or replace function public.cert_register(rid uuid)
returns table(person_id uuid, full_name text, job_title text, department text, health_done date, health_until date, hygiene_done date, hygiene_until date)
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d date := (now() at time zone 'Europe/Belgrade')::date;
begin
  if not app.can_inspect(rid) then raise exception 'Only a manager of this restaurant, group HR or an owner can open this' using errcode = '42501'; end if;
  return query
  select p.id, p.full_name, p.job_title, dp.name,
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'health_check'),
         (select max(c.done_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum'),
         (select max(c.expires_on) from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum')
    from public.people p left join public.departments dp on dp.id = p.department_id
   where p.restaurant_id = rid and not p.off_rota and not p.is_system
     and (p.end_date is null or p.end_date >= d) and (p.start_date is null or p.start_date <= d + 14)
   order by dp.sort_order, p.full_name;
end $$;
revoke all on function public.cert_register(uuid) from public, anon;
grant execute on function public.cert_register(uuid) to authenticated;

create or replace function public.my_certificates() returns table(item text, done_on date, expires_on date)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.item, max(c.done_on), max(c.expires_on) from public.person_checks c
   where c.person_id = app.me() and c.item in ('health_check', 'hygiene_minimum') group by c.item order by c.item
$$;
revoke all on function public.my_certificates() from public, anon;
grant execute on function public.my_certificates() to authenticated;

create or replace function app.cert_reminders() returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare d date := (now() at time zone 'Europe/Belgrade')::date; n int := 0;
begin
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select p.id, 'cert_reminder', x.item || ':' || x.until,
         'Your certificate runs out soon', format('Your %s runs out on %s. Tell your manager when you have the new one.', case x.item when 'health_check' then 'health certificate' else 'hygiene minimum' end, to_char(x.until, 'DD.MM.YYYY')),
         'Uverenje ti uskoro ističe', format('%s ističe %s. Javi menadžeru kada dobiješ novo.', case x.item when 'health_check' then 'Sanitarna knjižica ti' else 'Higijenski minimum ti' end, to_char(x.until, 'DD.MM.YYYY')),
         '#/me'
    from (select c.person_id, c.item, max(c.expires_on) as until from public.person_checks c
           where c.item in ('health_check', 'hygiene_minimum') and c.expires_on is not null group by 1, 2) x
    join public.people p on p.id = x.person_id
   where x.until between d and d + 30 and (p.end_date is null or p.end_date >= d)
     and not exists (select 1 from public.notifications o where o.person_id = p.id and o.kind = 'cert_reminder' and o.ref = x.item || ':' || x.until);
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function app.cert_reminders() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('belgrade-cert-reminders', '10 6 * * *', 'select app.cert_reminders()');
  end if;
end $$;

-- F10 health check -------------------------------------------------------------------------------------------------
select pg_temp.patch('app.health_check()'::regprocedure,
  $a$string_agg(j.jobname, ', ' order by j.jobname) filter (where
               exists (select 1 from cron.job_run_details d where d.jobid = j.jobid and d.status = 'failed' and d.start_time > now() - interval '26 hours')$a$,
  $b$string_agg(j.jobname, ', ' order by j.jobname) filter (where
               exists (select 1 from cron.job_run_details d where d.jobid = j.jobid and d.status = 'failed' and d.start_time > now() - interval '26 hours')
               or (select d.status from cron.job_run_details d where d.jobid = j.jobid order by d.start_time desc limit 1) = 'failed'
               -- never ran although the scheduler has been working for longer than this job's window
               or (not exists (select 1 from cron.job_run_details d where d.jobid = j.jobid)
                   and exists (select 1 from cron.job_run_details d where d.start_time < now() - w.win))$b$);
select pg_temp.patch('app.health_check()'::regprocedure,
  $a$    ok := n > 0 and bad is null;$a$,
  $b$    execute 'select case when exists (select 1 from cron.job_run_details) then $1 else coalesce($1, ''no job has ever run'') end' into bad using bad;
    ok := n > 0 and bad is null;$b$);
select pg_temp.patch('app.health_check()'::regprocedure,
  $a$  -- a restaurant is trading once$a$,
  $b$  "check" := 'push';
  select count(*) filter (where x.push_state in ('waiting', 'sending') and x.created_at < now() - interval '15 minutes' and x.created_at > now() - interval '1 day'),
         count(*) filter (where x.push_state = 'failed' and x.created_at > now() - interval '1 day')
    into n, max_mb
    from public.notifications x where exists (select 1 from public.push_subscriptions s where s.person_id = x.person_id);
  ok := n <= 5 and max_mb <= 10;
  detail_en := case when ok then 'Notifications are going out' else format('Notifications stuck: %s waiting over 15 minutes, %s failed in a day', n, max_mb) end;
  detail_sr := case when ok then 'Obaveštenja se šalju' else format('Obaveštenja kasne: %s čeka duže od 15 minuta, %s nije uspelo za dan', n, max_mb) end;
  return next;

  -- a restaurant is trading once$b$);

-- F11 kitchen lead -------------------------------------------------------------------------------------------------
alter table public.people add column if not exists lead_department uuid references public.departments(id) on delete set null;
grant update (lead_department) on public.people to authenticated;
create or replace function app.guard_lead_department() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.lead_department is not null and not exists (select 1 from public.departments d where d.id = new.lead_department and d.restaurant_id = new.restaurant_id) then
    new.lead_department := null;
  end if;
  if auth.uid() is not null and new.lead_department is distinct from (case when tg_op = 'UPDATE' then old.lead_department end)
     and new.lead_department is not null and not (app.is_group_hr() or app.is_owner() or app.my_rank(new.restaurant_id) >= app.role_rank('gm')) then
    raise exception 'The GM or HR ticks who leads a department' using errcode = '42501';
  end if;
  return new;
end $$;
create trigger guard_lead_department before insert or update on public.people for each row execute function app.guard_lead_department();

create or replace function app.lead_dept(out rid uuid, out dep uuid) returns record
language sql stable security definer set search_path = public, pg_temp as $$
  select p.restaurant_id, p.lead_department from public.people p
   where p.user_id = auth.uid() and p.lead_department is not null and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
$$;

create or replace function public.lead_week(week date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare l record; w0 date := week - (extract(isodow from week)::int - 1);
begin
  select * into l from app.lead_dept();
  if l.dep is null then raise exception 'Only a department lead sees this' using errcode = '42501'; end if;
  return jsonb_build_object('restaurant_id', l.rid, 'department', (select name from public.departments where id = l.dep), 'week', w0,
    'status', (select status from public.rota_weeks where restaurant_id = l.rid and week_start = w0),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title) order by p.full_name), '[]'::jsonb)
                 from public.people p where p.restaurant_id = l.rid and p.department_id = l.dep and not p.off_rota and not p.is_system
                  and (p.end_date is null or p.end_date >= w0)),
    'shifts', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'person_id', s.person_id, 'day', s.work_date, 'kind', s.kind,
                        'start', to_char(s.start_at, 'HH24:MI'), 'end', to_char(s.end_at, 'HH24:MI'), 'break_min', s.break_min) order by s.start_at), '[]'::jsonb)
                 from public.shifts s join public.people p on p.id = s.person_id
                where s.restaurant_id = l.rid and p.department_id = l.dep and s.work_date between w0 and w0 + 6),
    'hours', (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'person_id', h.person_id, 'name', p.full_name, 'day', h.work_date,
                       'start', to_char(h.start_at, 'HH24:MI'), 'end', to_char(h.end_at, 'HH24:MI'), 'break_min', h.break_min, 'clocked', h.clock_out is not null,
                       'confirmed', h.confirmed_by is not null,
                       'can', h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and h.person_id <> app.me()
                              and app.person_rank(h.person_id) = 0 and not app.week_locked(h.restaurant_id, h.work_date)) order by h.work_date, p.full_name), '[]'::jsonb)
                from public.hours h join public.people p on p.id = h.person_id
               where h.restaurant_id = l.rid and p.department_id = l.dep and h.work_date between w0 and w0 + 6));
end $$;

create or replace function public.lead_save_shift(p_pid uuid, p_day date, p_start time default null, p_end time default null, p_break integer default 0) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare l record; p public.people; s public.shifts; s_at timestamp; e_at timestamp;
begin
  select * into l from app.lead_dept();
  select * into p from public.people where id = p_pid;
  if l.dep is null or p.id is null or p.department_id is distinct from l.dep or p.restaurant_id <> l.rid or p.off_rota or app.person_rank(p.id) > 0 then
    raise exception 'You plan only the people of your own department' using errcode = '42501';
  end if;
  if p_day < (now() at time zone 'Europe/Belgrade')::date then raise exception 'Past days are not planned any more' using errcode = '23514'; end if;
  if exists (select 1 from public.rota_weeks w where w.restaurant_id = l.rid and w.week_start = p_day - (extract(isodow from p_day)::int - 1) and w.status = 'locked') then
    raise exception 'This week is locked' using errcode = '42501';
  end if;
  if (select count(*) from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid) > 1 then
    raise exception 'This day has a split shift: the manager changes it' using errcode = '23514';
  end if;
  select * into s from public.shifts x where x.person_id = p_pid and x.work_date = p_day and x.restaurant_id = l.rid;
  if s.id is not null and s.kind <> 'work' then raise exception 'This day is marked off or leave: the manager changes it' using errcode = '23514'; end if;
  if p_start is null or p_end is null then
    if s.id is not null then delete from public.shifts where id = s.id; end if;
    return;
  end if;
  s_at := p_day + p_start; e_at := p_day + p_end + case when p_end <= p_start then interval '1 day' else interval '0' end;
  if s.id is null then
    insert into public.shifts (restaurant_id, person_id, work_date, start_at, end_at, break_min, kind, department_id)
    values (l.rid, p_pid, p_day, s_at, e_at, greatest(coalesce(p_break, 0), 0), 'work', l.dep);
  else
    update public.shifts set start_at = s_at, end_at = e_at, break_min = greatest(coalesce(p_break, 0), 0) where id = s.id;
  end if;
end $$;

create or replace function public.lead_confirm_hours(ids uuid[]) returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare l record; n int := 0;
begin
  select * into l from app.lead_dept();
  if l.dep is null then raise exception 'Only a department lead confirms here' using errcode = '42501'; end if;
  perform set_config('app.lead_confirm', 'on', true);
  update public.hours h set confirmed_by = app.me(), confirmed_at = now()
    from public.people p
   where p.id = h.person_id and h.id = any (ids) and h.restaurant_id = l.rid and p.department_id = l.dep and h.person_id <> app.me()
     and h.confirmed_by is null and h.clock_out is not null and not h.hand_made and not h.no_show and app.person_rank(h.person_id) = 0
     and not app.week_locked(h.restaurant_id, h.work_date);
  get diagnostics n = row_count;
  perform set_config('app.lead_confirm', 'off', true);
  return n;
end $$;
revoke all on function public.lead_week(date) from public, anon;
grant execute on function public.lead_week(date) to authenticated;
revoke all on function public.lead_save_shift(uuid, date, time, time, integer) from public, anon;
grant execute on function public.lead_save_shift(uuid, date, time, time, integer) to authenticated;
revoke all on function public.lead_confirm_hours(uuid[]) from public, anon;
grant execute on function public.lead_confirm_hours(uuid[]) to authenticated;
select pg_temp.patch('app.guard_hours()'::regprocedure,
  $a$    if not app.outranks(new.person_id, new.restaurant_id) then
      raise exception 'Only someone ranked above this person can confirm their hours'$a$,
  $b$    if not app.outranks(new.person_id, new.restaurant_id) and coalesce(current_setting('app.lead_confirm', true), '') <> 'on' then
      raise exception 'Only someone ranked above this person can confirm their hours'$b$);
select pg_temp.patch('public.whoami()'::regprocedure,
  $a$'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),$a$,
  $b$'shift_lead', p.shift_lead and app.is_shift_lead(p.restaurant_id),
    'lead_department', (select d.name from public.departments d where d.id = p.lead_department and d.restaurant_id = p.restaurant_id),$b$);

commit;
