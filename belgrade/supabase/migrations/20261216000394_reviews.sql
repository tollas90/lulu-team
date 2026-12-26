-- 26 Dec 2026, Zsolt: "this should be provided on manager level rather then head office level, head office should see the outcome", "drop the 6 months and we should do a 1 year review",
-- "tracker for these and also employee should recieve a copy for this and notified that this will happen soon", "monthly form is to owners, admin, and group hr".
-- Managers fill in the forms. Head office reads them. Only a form about a manager is filled in by group HR or an owner, because nobody in the restaurant stands above a manager.
alter table public.form_entries add column if not exists by_hq boolean not null default false, add column if not exists told_at timestamptz,
  add column if not exists shared_at timestamptz, add column if not exists read_at timestamptz;

-- The questions: what the person must not read in a copy (the recommendation and the note for HR) is marked hr_only.
update public.form_templates set version = version + 1, updated_at = now(),
  fields = (select jsonb_agg(case when f ->> 'id' = 'decision' then f || '{"hr_only": true}' else f end order by o) from jsonb_array_elements(fields) with ordinality x(f, o))
    || '[{"id": "hr_note", "type": "text", "label": "Only for HR", "label_sr": "Samo za HR", "hr_only": true}]'::jsonb
 where key = 'starter_check' and not fields @> '[{"id": "hr_note"}]';
insert into public.form_templates (key, kind, title, title_sr, fields)
select 'year_review', 'hr', 'One-year review', 'Razgovor posle godinu dana', '[
  {"id": "well", "type": "text", "label": "What goes well?", "label_sr": "Šta ide dobro?", "required": true},
  {"id": "improve", "type": "text", "label": "What should they improve?", "label_sr": "Šta treba da unapredi?", "required": true},
  {"id": "goals", "type": "text", "label": "Goals for the next year", "label_sr": "Ciljevi za sledeću godinu", "required": true},
  {"id": "meets", "type": "choice", "label": "Meets expectations?", "label_sr": "Ispunjava očekivanja?", "options": ["Yes", "Partly", "No"], "required": true},
  {"id": "talked", "type": "choice", "label": "You talked it through together", "label_sr": "Razgovarali ste zajedno o ovome", "options": ["Yes"], "required": true},
  {"id": "hr_note", "type": "text", "label": "Only for HR", "label_sr": "Samo za HR", "hr_only": true}]'::jsonb
 where not exists (select 1 from public.form_templates where key = 'year_review');
-- forms not filled in yet get the new questions; what is already done stays as it was written, and is not shared
update public.form_entries e set fields = t.fields, template_version = t.version from public.form_templates t where t.id = e.template_id and t.key = 'starter_check' and e.status = 'open';

-- a restaurant manager of today (also an acting one), by the person
create or replace function app.is_manager_at(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('gm', 'manager') and ra.restaurant_id = rid and app.role_live(ra)) $$;
create or replace function app.fills_form(p_entry uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select case when e.by_hq then app.is_group_hr() or app.owns(e.restaurant_id) else app.is_manager_at(app.me(), e.restaurant_id) and app.can(e.restaurant_id, 'rota_edit', 2) end
    and e.person_id is distinct from app.me() from public.form_entries e where e.id = p_entry), false) $$;
-- a mistake: who filled it in corrects it for 7 days, until the person has read it
create or replace function app.fixes_form(p_entry uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select e.filled_by = app.me() and e.read_at is null and e.filled_at > now() - interval '7 days' from public.form_entries e where e.id = p_entry), false) and app.fills_form(p_entry) $$;
-- what the page may do with a form: fill it in, correct it, or only read it
create or replace function public.form_right(p_id uuid) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when e.kind <> 'hr' then null when e.status = 'open' and app.fills_form(e.id) then 'fill' when e.status = 'done' and app.fixes_form(e.id) then 'fix' end from public.form_entries e where e.id = p_id $$;
update public.form_entries e set by_hq = true where e.kind = 'hr' and e.status = 'open' and e.person_id is not null and app.is_manager_at(e.person_id, e.restaurant_id);

create or replace function app.make_hr_forms() returns integer language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date; n int := 0; k int; mo public.form_templates;
begin
  -- 30 days in, 14 days before probation ends (Art. 36 notice) and one year in: made a week or two ahead, so that the person hears about it in time
  insert into public.form_entries (template_id, template_version, fields, restaurant_id, person_id, stage, due_on, by_hq)
  select f.id, f.version, f.fields, d.restaurant_id, d.person_id, d.stage, d.due_on, app.is_manager_at(d.person_id, d.restaurant_id)
    from app.form_dates(t - 30, t + 14) d join public.form_templates f on f.key = d.key and f.active
   where d.due_on <= t + case when d.stage = 'year1' then 14 else 7 end and (d.stage <> 'year1' or d.due_on >= t)   -- nobody starts late on a review that did not exist yet
  on conflict do nothing;
  get diagnostics k = row_count; n := n + k;
  select * into mo from public.form_templates where key = 'hr_monthly' and active;
  if mo.id is not null then
    -- monthly feedback: one per restaurant, from the 25th, due on the last day of the month
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, stage, due_on)
    select mo.id, mo.version, mo.fields, r.id, to_char(t, 'YYYY-MM'), (date_trunc('month', t) + interval '1 month - 1 day')::date
    from public.restaurants r
    where r.active and r.kind = 'restaurant' and extract(day from t) >= 25
      and not exists (select 1 from public.form_entries x where x.template_id = mo.id and x.restaurant_id = r.id and x.stage = to_char(t, 'YYYY-MM'));
    get diagnostics k = row_count; n := n + k;
  end if;
  return n;
end $$;
-- who gets which form when (no agency, no back office for the day-30 check, nobody who has left)
create or replace function app.form_dates(d1 date, d2 date) returns table (key text, stage text, restaurant_id uuid, person_id uuid, due_on date) language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select x.key, x.stage, p.restaurant_id, p.id, x.due_on
    from public.people p join public.restaurants r on r.id = p.restaurant_id and r.kind = 'restaurant'
    cross join lateral (values ('starter_check', 'day30', case when not p.off_rota then p.start_date + 30 end),
                               ('starter_check', 'probation', case when p.probation_end >= (now() at time zone 'Europe/Belgrade')::date then p.probation_end - 14 end),
                               ('year_review', 'year1', (p.start_date + interval '1 year')::date)) x(key, stage, due_on)
   where x.due_on between d1 and d2 and (p.end_date is null or p.end_date >= greatest(x.due_on, (now() at time zone 'Europe/Belgrade')::date)) and not p.agency and not p.is_system $$;

-- Every morning: the forms are made, and the person hears a week before that their manager will talk with them.
create or replace function app.forms_daily() returns integer language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e record; n int := 0; t date := (now() at time zone 'Europe/Belgrade')::date; d text;
begin
  perform app.make_hr_forms();
  for e in select f.* from public.form_entries f where f.kind = 'hr' and f.status = 'open' and f.person_id is not null and f.told_at is null and f.due_on between t and t + 7 for update loop
    d := to_char(e.due_on, 'DD.MM.');
    perform app.notify(e.person_id, 'review_soon', e.id::text, 'A talk about your work is coming',
      case e.stage when 'year1' then 'You have been with us for a year. ' when 'day30' then 'Your first month is almost over. ' else '' end || format('Your manager will talk with you by %s. Think about what goes well and what you need.', d),
      'Uskoro razgovor o tvom radu',
      case e.stage when 'year1' then 'Godinu dana si sa nama. ' when 'day30' then 'Prvi mesec je pri kraju. ' else '' end || format('Menadžer će razgovarati sa tobom do %s Razmisli šta ide dobro i šta ti treba.', d), '#/myreviews');
    update public.form_entries set told_at = now() where id = e.id;
    n := n + 1;
  end loop;
  return n;
end $$;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then perform cron.schedule('belgrade-forms', '0 7 * * *', 'select app.forms_daily()'); end if;
end $$;

-- A form is finished: the person gets their copy; the monthly one goes to the owners of that restaurant, the admin and group HR.
create or replace function app.form_done(p_entry uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e public.form_entries; r text;
begin
  select * into e from public.form_entries where id = p_entry;
  if e.person_id is not null then
    if not e.fields @> '[{"id": "hr_note"}]' then return; end if;   -- an older form, written before the person got a copy
    update public.form_entries set shared_at = now() where id = p_entry;
    perform app.notify(e.person_id, 'review_copy', e.id::text, 'Your copy of the talk is here', 'Read what your manager wrote and confirm that you have read it.', 'Stigla je tvoja kopija razgovora', 'Pročitaj šta je menadžer napisao i potvrdi da si pročitao/la.', '#/myreviews');
    return;
  end if;
  select name into r from public.restaurants where id = e.restaurant_id;
  perform app.notify(x.pid, 'monthly_form', e.id::text, 'Monthly feedback from ' || r, 'The managers have filled in the monthly form. Open it to read it.', 'Mesečni izveštaj: ' || r, 'Menadžeri su popunili mesečni formular. Otvori ga da pročitaš.', '#/form?id=' || e.id)
    from (select app.hr_people() as pid
          union select ra.person_id from public.role_assignments ra where ra.role::text = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = e.restaurant_id) and app.role_live(ra)
          union select p.id from public.people p where p.app_admin) x;
end $$;

-- The tracker: every form of the last year and what comes in the next 60 days. Managers see their restaurant, head office all of theirs. Nobody sees the line about themselves.
create or replace function public.review_tracker(p_rid uuid default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.due_on desc, x.person), '[]') from (
    select e.id, e.restaurant_id, r.name as restaurant, p.full_name as person, p.job_title as job, f.key, f.title, f.title_sr, e.stage, e.due_on, e.status, e.by_hq, b.full_name as filled_by, e.filled_at, e.told_at, e.shared_at, e.read_at,
           e.answers ->> 'meets' as meets, case when e.person_id is null then left(e.answers ->> 'issues', 90) end as brief
      from public.form_entries e join public.form_templates f on f.id = e.template_id join public.restaurants r on r.id = e.restaurant_id left join public.people p on p.id = e.person_id left join public.people b on b.id = e.filled_by
     where e.kind = 'hr' and e.due_on >= t - 365 and (p_rid is null or e.restaurant_id = p_rid) and e.person_id is distinct from app.me() and app.can(e.restaurant_id, 'hr_records', 2)
    union all
    select null, d.restaurant_id, r.name, p.full_name, p.job_title, f.key, f.title, f.title_sr, d.stage, d.due_on, 'soon', app.is_manager_at(p.id, d.restaurant_id), null, null, null, null, null, null, null
      from app.form_dates(t, t + 60) d join public.form_templates f on f.key = d.key and f.active join public.restaurants r on r.id = d.restaurant_id join public.people p on p.id = d.person_id
     where (p_rid is null or d.restaurant_id = p_rid) and d.person_id is distinct from app.me() and app.can(d.restaurant_id, 'hr_records', 2)
       and not exists (select 1 from public.form_entries e where e.person_id = d.person_id and e.stage = d.stage and e.restaurant_id = d.restaurant_id)) x);
end $$;
-- The person's own: what comes, and their copies without the lines meant for HR.
create or replace function public.my_reviews() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'title', f.title, 'title_sr', f.title_sr, 'stage', e.stage, 'due_on', e.due_on, 'done', e.shared_at is not null, 'by', case when e.shared_at is not null then b.full_name end,
      'filled_at', case when e.shared_at is not null then e.filled_at end, 'read_at', e.read_at,
      'lines', case when e.shared_at is not null then (select coalesce(jsonb_agg(jsonb_build_object('label', q ->> 'label', 'label_sr', q ->> 'label_sr', 'type', q ->> 'type', 'answer', e.answers ->> (q ->> 'id')) order by o), '[]')
        from jsonb_array_elements(e.fields) with ordinality z(q, o) where not coalesce((q ->> 'hr_only')::boolean, false) and coalesce(e.answers ->> (q ->> 'id'), '') <> '') end) order by e.due_on desc), '[]')
    from public.form_entries e join public.form_templates f on f.id = e.template_id left join public.people b on b.id = e.filled_by
   where e.kind = 'hr' and e.person_id = app.me() and (e.shared_at is not null or (e.status = 'open' and e.told_at is not null)) $$;
create or replace function public.read_review(p_id uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  update public.form_entries set read_at = coalesce(read_at, now()) where id = p_id and kind = 'hr' and person_id = app.me() and shared_at is not null;
  if not found then raise exception 'This copy is not there' using errcode = 'P0002'; end if;
end $$;

-- Nobody reads the form about themselves on the managers' side: they get their copy.
alter policy form_entries_sel on public.form_entries using (
  (app.can(restaurant_id, 'hr_records', 2) and person_id is distinct from (select app.me())) or filled_by = (select app.me())
  or (status = 'open' and app.can(restaurant_id, 'rota_edit', 2) and person_id is distinct from (select app.me())));

do $$
declare x record; d text;
begin
  for x in select * from (values
    ('public.save_form(uuid, jsonb, boolean, integer)', 'else app.can(e.restaurant_id, ''rota_edit'', 2) or app.can(e.restaurant_id, ''hr_records'', 2) end', 'else app.fills_form(e.id) end'),
    ('public.save_form(uuid, jsonb, boolean, integer)', 'if e.status = ''done'' and not app.can(e.restaurant_id, ''hr_records'', 2) then', 'if e.status = ''done'' and not app.fixes_form(e.id) then'),
    ('public.save_form(uuid, jsonb, boolean, integer)', 'This form is already done. HR can correct it.', 'This form is already done. Who filled it in can correct it for 7 days, until the person has read it.'),
    ('public.save_form(uuid, jsonb, boolean, integer)', '-- Every Partly or No becomes a corrective action with a person and a deadline; one message per person.',
      'if finish and e.kind = ''hr'' and e.status = ''open'' then perform app.form_done(entry); end if;' || E'\n  ' || '-- Every Partly or No becomes a corrective action with a person and a deadline; one message per person.'),
    -- the talk before probation ends is the managers' task now; only a form about a manager is a task of group HR
    ('app.key_info(text)', 'if i.stage = ''probation'' then src := ''probation''; end if;', 'if exists (select 1 from public.form_entries b where b.id = id1 and b.by_hq) then src := ''probation''; end if;'),
    ('app.inbox_counts(uuid)', 'f.kind = ''hr'' and f.status = ''open'' and', 'f.kind = ''hr'' and f.status = ''open'' and not f.by_hq and')) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.b in d) = 0 then
      if position(x.a in d) = 0 then raise exception 'text not found in %: %', x.fn, x.a; end if;
      execute replace(d, x.a, x.b);
    end if;
  end loop;
end $$;

revoke all on function app.is_manager_at(uuid, uuid), app.fills_form(uuid), app.fixes_form(uuid), app.form_dates(date, date), app.forms_daily(), app.form_done(uuid) from public, anon, authenticated;
revoke all on function public.form_right(uuid), public.review_tracker(uuid), public.my_reviews(), public.read_review(uuid) from public, anon;
grant execute on function public.form_right(uuid), public.review_tracker(uuid), public.my_reviews(), public.read_review(uuid) to authenticated, service_role;
notify pgrst, 'reload schema';
