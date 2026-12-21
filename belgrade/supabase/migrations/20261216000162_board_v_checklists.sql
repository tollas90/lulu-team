-- Package V (21 Dec): opening and closing checklists, an incidents and maintenance log.
-- V1 Checklists are the third kind of the forms engine: two templates per restaurant, one entry per restaurant, day and kind.
--    Filled in by whoever is on shift there (today's rota or clocked in) or by its managers; the GM and owners edit the items.
--    Written only through save_checklist(); save_form() refuses them.
-- V2 ops_issues: incidents and maintenance. Anyone at the restaurant reports; managers close with a note.
--    Staff see their restaurant's open ones, except injuries, which only the reporter and management see. No photos yet.
-- V3 app.inbox_counts also counts open incidents and old maintenance (checklists are not in the 07:00 digest: they are
--    never done by then).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000162'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000162 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

alter table public.form_templates drop constraint if exists form_templates_kind_check;
alter table public.form_templates add constraint form_templates_kind_check check (kind in ('hr', 'audit', 'checklist'));
alter table public.form_entries drop constraint if exists form_entries_kind_check;
alter table public.form_entries add constraint form_entries_kind_check check (kind in ('hr', 'audit', 'checklist'));

-- The business day in Belgrade (a closing after midnight still belongs to the evening), as in the app.
create or replace function app.business_day() returns date language sql stable set search_path = public, pg_temp as
$$ select (now() at time zone 'Europe/Belgrade' - interval '6 hours')::date $$;

create or replace function app.manages(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as
$$ select coalesce(app.can(rid, 'rota_edit', 2) or app.can(rid, 'end_of_day', 2), false) $$;

-- On today's rota there, or clocked in there now.
create or replace function app.on_shift(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.shifts s where s.person_id = app.me() and s.restaurant_id = rid and s.kind = 'work' and s.work_date = app.business_day())
      or exists (select 1 from public.clock_entries c where c.person_id = app.me() and c.restaurant_id = rid
                   and (c.work_date = app.business_day() or (c.out_at is null and c.in_at > now() - interval '20 hours')))
$$;

create or replace function app.ensure_checklists(rid uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $f$
begin
  if app.is_head_office(rid) then return; end if;
  insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields) values
  ('open_' || replace(rid::text, '-', ''), 'checklist', 'Opening checklist', 'Lista za otvaranje', rid, $j$[{"id": "o01", "type": "yesno", "label": "Lights, music and air conditioning on", "label_sr": "Uključi svetla, muziku i klimu"}, {"id": "o02", "type": "yesno", "label": "Fridge and freezer temperatures logged", "label_sr": "Upiši temperature frižidera i zamrzivača"}, {"id": "o03", "type": "yesno", "label": "Gas and kitchen equipment on and working", "label_sr": "Gas i kuhinjska oprema uključeni i rade"}, {"id": "o04", "type": "yesno", "label": "Cash float counted", "label_sr": "Kusur u kasi prebrojan"}, {"id": "o05", "type": "yesno", "label": "Card terminals and till working", "label_sr": "Terminali za kartice i kasa rade"}, {"id": "o06", "type": "yesno", "label": "Floor, tables and terrace clean and set", "label_sr": "Sala, stolovi i terasa čisti i postavljeni"}, {"id": "o07", "type": "yesno", "label": "Toilets clean and stocked", "label_sr": "Toaleti čisti i snabdeveni"}, {"id": "o08", "type": "yesno", "label": "Bar and kitchen stocked for the day", "label_sr": "Šank i kuhinja snabdeveni za ceo dan"}, {"id": "o09", "type": "yesno", "label": "Staff in clean uniform", "label_sr": "Osoblje u čistim uniformama"}, {"id": "o10", "type": "yesno", "label": "Entrances and emergency exits clear", "label_sr": "Ulazi i izlazi za slučaj opasnosti slobodni"}]$j$::jsonb),
  ('close_' || replace(rid::text, '-', ''), 'checklist', 'Closing checklist', 'Lista za zatvaranje', rid, $j$[{"id": "c01", "type": "yesno", "label": "Food covered, dated and put in the fridge", "label_sr": "Hrana pokrivena, datirana i odložena u frižider"}, {"id": "c02", "type": "yesno", "label": "Fridge and freezer temperatures logged", "label_sr": "Upiši temperature frižidera i zamrzivača"}, {"id": "c03", "type": "yesno", "label": "Gas off", "label_sr": "Gas isključen"}, {"id": "c04", "type": "yesno", "label": "Ovens, fryers and coffee machine off", "label_sr": "Rerne, friteze i aparat za kafu isključeni"}, {"id": "c05", "type": "yesno", "label": "Kitchen and bar cleaned", "label_sr": "Kuhinja i šank očišćeni"}, {"id": "c06", "type": "yesno", "label": "Rubbish taken out", "label_sr": "Smeće izneto"}, {"id": "c07", "type": "yesno", "label": "Cash counted and put away safely", "label_sr": "Pazar prebrojan i sigurno odložen"}, {"id": "c08", "type": "yesno", "label": "Lights and music off", "label_sr": "Svetla i muzika isključeni"}, {"id": "c09", "type": "yesno", "label": "Windows and back doors locked", "label_sr": "Prozori i zadnja vrata zaključani"}, {"id": "c10", "type": "yesno", "label": "Front door locked and alarm on", "label_sr": "Ulazna vrata zaključana i alarm uključen"}]$j$::jsonb)
  on conflict (key) do nothing;
end $f$;
revoke all on function app.ensure_checklists(uuid) from public, anon, authenticated;

create or replace function app.new_restaurant_checklists() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin perform app.ensure_checklists(new.id); return null; end $$;
drop trigger if exists checklists on public.restaurants;
create trigger checklists after insert on public.restaurants for each row execute function app.new_restaurant_checklists();
select app.ensure_checklists(id) from public.restaurants;

-- Today's two checklists of every restaurant the caller can fill in.
create or replace function public.today_checklists() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', r.id, 'restaurant', r.name,
      'which', case when t.key like 'open%' then 'opening' else 'closing' end,
      'fields', coalesce(e.fields, t.fields), 'items', t.fields, 'answers', coalesce(e.answers, '{}'::jsonb),
      'done', coalesce(e.status = 'done', false), 'by', p.full_name, 'at', e.filled_at,
      'can_edit', app.can(r.id, 'hr_records', 2)) order by r.name, t.key desc), '[]'::jsonb)
  from public.restaurants r
  join public.form_templates t on t.restaurant_id = r.id and t.kind = 'checklist' and t.active
  left join public.form_entries e on e.template_id = t.id and e.restaurant_id = r.id and e.person_id is null and e.stage = app.business_day()::text
  left join public.people p on p.id = e.filled_by
  where auth.uid() is not null and app.me() is not null and r.active and not app.is_head_office(r.id)
    and (app.manages(r.id) or app.on_shift(r.id))
$$;
revoke all on function public.today_checklists() from public, anon;
grant execute on function public.today_checklists() to authenticated;

-- Tick items (only the changed ones are sent, so two phones do not undo each other) and finish.
create or replace function public.save_checklist(p_rid uuid, p_which text, p_ans jsonb, p_finish boolean default false) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare t public.form_templates; e public.form_entries; bd date := app.business_day(); clean jsonb; f jsonb; k text; v text; missing int := 0; nonote text;
begin
  if app.me() is null or p_rid is null or not (app.manages(p_rid) or app.on_shift(p_rid)) then
    raise exception 'Only someone on shift at this restaurant, or its manager, fills in this checklist' using errcode = '42501';
  end if;
  if p_which not in ('opening', 'closing') or jsonb_typeof(coalesce(p_ans, '{}'::jsonb)) <> 'object' then raise exception 'Pick the opening or the closing checklist'; end if;
  select * into t from public.form_templates where kind = 'checklist' and active and restaurant_id = p_rid
     and key = case p_which when 'opening' then 'open_' else 'close_' end || replace(p_rid::text, '-', '');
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
      v := p_ans ->> k;
      if coalesce(v, '') = '' then clean := clean - k;
      elsif v in ('yes', 'no') then clean := clean || jsonb_build_object(k, v);
      else raise exception 'Pick Yes or No for: %', f ->> 'label'; end if;
    end if;
    if coalesce(p_ans, '{}') ? (k || '_note') then
      v := left(btrim(coalesce(p_ans ->> (k || '_note'), '')), 200);
      if v = '' then clean := clean - (k || '_note'); else clean := clean || jsonb_build_object(k || '_note', v); end if;
    end if;
    if not clean ? k then missing := missing + 1;
    elsif clean ->> k = 'no' and length(coalesce(clean ->> (k || '_note'), '')) < 2 then nonote := coalesce(nonote, f ->> 'label'); end if;
  end loop;
  if p_finish or e.status = 'done' then
    if missing > 0 then raise exception 'Answer every item first (% left)', missing using errcode = '23514'; end if;
    if nonote is not null then raise exception 'Add a short note for: %', nonote using errcode = '23514'; end if;
  end if;
  update public.form_entries set answers = clean,
    status = case when p_finish then 'done' else status end,
    filled_by = case when p_finish and e.status = 'open' then app.me() else filled_by end,
    filled_at = case when p_finish and e.status = 'open' then now() else filled_at end
   where id = e.id;
  return jsonb_build_object('done', p_finish or e.status = 'done');
end $$;
revoke all on function public.save_checklist(uuid, text, jsonb, boolean) from public, anon;
grant execute on function public.save_checklist(uuid, text, jsonb, boolean) to authenticated;

-- The GM, group HR or an owner changes the items. A checklist already started today keeps its wording.
create or replace function public.set_checklist_items(p_rid uuid, p_which text, p_items jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare x jsonb; out_ jsonb := '[]'::jsonb; iid text; used text[] := '{}'; en text; sr text;
begin
  if p_rid is null or not coalesce(app.can(p_rid, 'hr_records', 2), false) then raise exception 'Only the GM or an owner changes the checklist' using errcode = '42501'; end if;
  if p_which not in ('opening', 'closing') or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'A checklist has 1 to 30 items';
  end if;
  for x in select * from jsonb_array_elements(p_items) loop
    en := btrim(coalesce(x ->> 'label', '')); sr := btrim(coalesce(x ->> 'label_sr', ''));
    if en = '' then en := sr; end if;
    if length(en) not between 2 and 200 or length(sr) > 200 then raise exception 'Each item needs 2 to 200 letters'; end if;
    iid := x ->> 'id';
    if iid is null or iid !~ '^[a-z0-9]{2,20}$' or iid = any(used) then iid := 'i' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10); end if;
    used := used || iid;
    out_ := out_ || jsonb_build_object('id', iid, 'type', 'yesno', 'label', en, 'label_sr', coalesce(nullif(sr, ''), en));
  end loop;
  update public.form_templates set fields = out_, version = version + 1, updated_at = now()
   where kind = 'checklist' and restaurant_id = p_rid and key = case p_which when 'opening' then 'open_' else 'close_' end || replace(p_rid::text, '-', '');
  if not found then raise exception 'This checklist is not set up for this restaurant'; end if;
end $$;
revoke all on function public.set_checklist_items(uuid, text, jsonb) from public, anon;
grant execute on function public.set_checklist_items(uuid, text, jsonb) to authenticated;

select pg_temp.patch('public.save_form(uuid,jsonb,boolean)'::regprocedure,
  $a$  if e.status = 'done' and e.kind = 'audit' then$a$,
  $a$  if e.kind = 'checklist' then raise exception 'Checklists are filled in on the checklist page' using errcode = '42501'; end if;
  if e.status = 'done' and e.kind = 'audit' then$a$);

-- V2
create table if not exists public.ops_issues (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  kind text not null check (kind in ('incident', 'maintenance')),
  title text not null check (length(title) between 2 and 120),
  detail text check (length(detail) <= 2000),
  injury boolean not null default false check (not injury or kind = 'incident'),
  status text not null default 'open' check (status in ('open', 'done')),
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  closed_by uuid references public.people(id) on delete set null,
  closed_at timestamptz,
  closed_note text check (length(closed_note) <= 500)
);
create index if not exists ops_issues_open on public.ops_issues (restaurant_id) where status = 'open';

create or replace function app.sees_issue(rid uuid, st text, hurt boolean, by_ uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select auth.uid() is not null and coalesce(app.manages(rid) or app.can(rid, 'control_centre', 1) or by_ = app.me()
    or (st = 'open' and not hurt and (app.is_member(rid) or app.on_shift(rid))), false)
$$;
revoke all on function app.sees_issue(uuid, text, boolean, uuid) from public, anon;
grant execute on function app.sees_issue(uuid, text, boolean, uuid) to authenticated;

alter table public.ops_issues enable row level security;
alter table public.ops_issues force row level security;
drop policy if exists ops_issues_sel on public.ops_issues;
create policy ops_issues_sel on public.ops_issues for select to authenticated using (app.sees_issue(restaurant_id, status, injury, created_by));
revoke all on public.ops_issues from anon, authenticated;
grant select on public.ops_issues to authenticated;   -- written only through report_issue() and close_issue()
drop trigger if exists audit on public.ops_issues;
create trigger audit after insert or delete or update on public.ops_issues for each row execute function app.audit();

-- Where the caller can report, and what they can see: open ones, plus those closed in the last 60 days.
create or replace function public.issues_list() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'places', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'manager', app.manages(r.id)) order by r.name), '[]'::jsonb)
       from public.restaurants r where app.me() is not null and r.active and not app.is_head_office(r.id)
        and (app.manages(r.id) or app.is_member(r.id) or app.on_shift(r.id))),
    'issues', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'restaurant_id', i.restaurant_id, 'restaurant', r.name, 'kind', i.kind,
         'title', i.title, 'detail', i.detail, 'injury', i.injury, 'status', i.status, 'created_at', i.created_at, 'by', a.full_name,
         'closed_at', i.closed_at, 'closed_by', b.full_name, 'closed_note', i.closed_note) order by i.created_at desc), '[]'::jsonb)
       from public.ops_issues i join public.restaurants r on r.id = i.restaurant_id
       left join public.people a on a.id = i.created_by left join public.people b on b.id = i.closed_by
      where (i.status = 'open' or i.closed_at > now() - interval '60 days') and app.sees_issue(i.restaurant_id, i.status, i.injury, i.created_by)))
$$;
revoke all on function public.issues_list() from public, anon;
grant execute on function public.issues_list() to authenticated;

create or replace function public.report_issue(p_rid uuid, p_kind text, p_title text, p_detail text default null, p_injury boolean default false) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare iid uuid; hurt boolean := coalesce(p_injury, false) and p_kind = 'incident'; ttl text := left(btrim(coalesce(p_title, '')), 120); rn text;
begin
  if app.me() is null or p_rid is null or app.is_head_office(p_rid) or not (app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid)) then
    raise exception 'You do not work at this restaurant' using errcode = '42501';
  end if;
  if p_kind not in ('incident', 'maintenance') then raise exception 'Pick incident or repair'; end if;
  if length(ttl) < 2 then raise exception 'Say what happened' using errcode = '23514'; end if;
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, created_by)
  values (p_rid, p_kind, ttl, nullif(left(btrim(coalesce(p_detail, '')), 2000), ''), hurt, app.me()) returning id into iid;
  if p_kind = 'incident' then
    select name into rn from public.restaurants where id = p_rid;
    -- an injury is health data: the message on the lock screen says no more than that
    perform app.notify(x.person_id, 'incident', iid::text,
        case when hurt then 'Injury reported' else 'New incident' end, rn || ': ' || case when hurt then 'open the app to see it' else ttl end,
        case when hurt then 'Prijavljena povreda' else 'Novi incident' end, rn || ': ' || case when hurt then 'otvori aplikaciju da vidiš' else ttl end,
        '#/issues')
      from (select distinct ra.person_id from public.role_assignments ra where app.role_live(ra)
             and ((ra.role::text in ('gm', 'manager') and ra.restaurant_id = p_rid) or (hurt and ra.role::text = 'owner'))) x;
  end if;
  return iid;
end $$;
revoke all on function public.report_issue(uuid, text, text, text, boolean) from public, anon;
grant execute on function public.report_issue(uuid, text, text, text, boolean) to authenticated;

create or replace function public.close_issue(p_id uuid, p_note text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare i public.ops_issues;
begin
  select * into i from public.ops_issues where id = p_id for update;
  if i.id is null or app.me() is null or not app.manages(i.restaurant_id) then raise exception 'Only a manager of the restaurant closes this' using errcode = '42501'; end if;
  if i.status = 'done' then return; end if;
  if length(btrim(coalesce(p_note, ''))) < 2 then raise exception 'Say what was done' using errcode = '23514'; end if;
  update public.ops_issues set status = 'done', closed_by = app.me(), closed_at = now(), closed_note = left(btrim(p_note), 500) where id = p_id;
end $$;
revoke all on function public.close_issue(uuid, text) from public, anon;
grant execute on function public.close_issue(uuid, text) to authenticated;

-- V3. Incidents with an injury: act now. Others: today, act now after 3 days. Maintenance open over 3 days: this week.
select pg_temp.patch('app.inbox_counts(uuid)'::regprocedure,
  $a$  perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);$a$,
  $a$  select count(*) filter (where i.injury or (i.kind = 'incident' and i.day < bd - 3)),
         count(*) filter (where (i.kind = 'incident' and not i.injury and i.day >= bd - 3) or (i.kind = 'maintenance' and i.day < bd - 10)),
         count(*) filter (where i.kind = 'maintenance' and i.day < bd - 3 and i.day >= bd - 10)
    into x, y, z from (select o.kind, o.injury, (o.created_at at time zone 'Europe/Belgrade')::date as day
                         from public.ops_issues o where o.restaurant_id = any(rids) and o.status = 'open') i;
  a := a + x; d := d + y; w := w + z;

  perform set_config('request.jwt.claim.sub', coalesce(old_sub, ''), true);$a$);

commit;
