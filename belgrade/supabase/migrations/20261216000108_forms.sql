-- HR phase 3: one simple forms engine, and the two HR forms Tamara asked for.
-- * Starter check: day 30 after the start, and 14 days before probation ends (decision 9: only these two).
-- * Monthly HR feedback from each restaurant's managers.
-- Forms appear on Today as a to-do for the restaurant's managers. Only HR sets the questions.
-- The answers are seen by whoever filled them in, the GM, group HR and owners; never by the person they are about.
-- The same engine carries Bottega's scored audits in phase 4 (kind 'audit').
begin;


-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000108'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000108 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create table if not exists public.form_templates (
  id uuid primary key default gen_random_uuid(),
  key text not null unique check (key ~ '^[a-z0-9_]{2,40}$'),
  kind text not null check (kind in ('hr', 'audit')),
  title text not null check (length(title) between 2 and 120),
  title_sr text,
  restaurant_id uuid references public.restaurants(id) on delete cascade,   -- null = every restaurant
  version int not null default 1,
  fields jsonb not null check (jsonb_typeof(fields) = 'array'),
  active boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.form_templates enable row level security;
alter table public.form_templates force row level security;
create policy form_templates_sel on public.form_templates for select to authenticated using (true);
create policy form_templates_ins on public.form_templates for insert to authenticated with check (app.is_group_hr() or app.is_owner());
create policy form_templates_upd on public.form_templates for update to authenticated using (app.is_group_hr() or app.is_owner()) with check (app.is_group_hr() or app.is_owner());
revoke all on public.form_templates from anon;
grant select, insert, update on public.form_templates to authenticated;

create table if not exists public.form_entries (
  id uuid primary key default gen_random_uuid(),
  template_id uuid not null references public.form_templates(id),
  template_version int not null,
  fields jsonb not null,                 -- the questions as they were when the form was made
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  person_id uuid references public.people(id) on delete cascade,   -- who the form is about (starter checks)
  stage text not null default '',        -- 'day30', 'probation', or the month '2026-12' for monthly feedback
  due_on date not null,
  status text not null default 'open' check (status in ('open', 'done')),
  answers jsonb not null default '{}'::jsonb,
  score numeric,
  filled_by uuid references public.people(id),
  filled_at timestamptz,
  created_at timestamptz not null default now(),
  unique (template_id, restaurant_id, person_id, stage)
);
create unique index if not exists form_entries_once_no_person on public.form_entries (template_id, restaurant_id, stage) where person_id is null;
create index if not exists form_entries_open on public.form_entries (restaurant_id, due_on) where status = 'open';
alter table public.form_entries enable row level security;
alter table public.form_entries force row level security;
-- Open forms: the restaurant's managers (to fill them in). Done forms: who filled them in, the GM, group HR, owners.
create policy form_entries_sel on public.form_entries for select to authenticated using (
  app.can(restaurant_id, 'hr_records', 2)
  or filled_by = app.me()
  or (status = 'open' and app.can(restaurant_id, 'rota_edit', 2) and person_id is distinct from app.me()));
revoke all on public.form_entries from anon;
grant select on public.form_entries to authenticated;   -- written only through save_form()

drop trigger if exists audit on public.form_entries;
create trigger audit after insert or delete or update on public.form_entries for each row execute function app.audit();
drop trigger if exists audit on public.form_templates;
create trigger audit after insert or delete or update on public.form_templates for each row execute function app.audit();

-- Fill in or finish a form. Required questions must be answered to finish; only known question ids are kept.
create or replace function public.save_form(entry uuid, ans jsonb, finish boolean default true) returns jsonb
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare e record; f jsonb; clean jsonb := '{}'::jsonb; v jsonb; missing text[] := '{}';
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or not (app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2))
     or e.person_id is not distinct from app.me() then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for f in select * from jsonb_array_elements(e.fields) loop
    v := ans -> (f ->> 'id');
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if f ->> 'type' = 'choice' and not (f -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', f ->> 'label';
      end if;
      if f ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', f ->> 'label'; end if;
      clean := clean || jsonb_build_object(f ->> 'id', v);
    elsif coalesce((f ->> 'required')::boolean, false) then
      missing := missing || (f ->> 'label');
    end if;
  end loop;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing, '; ') using errcode = '22023';
  end if;
  update public.form_entries
     set answers = clean,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  return jsonb_build_object('status', case when finish then 'done' else e.status end);
end $$;
revoke all on function public.save_form(uuid, jsonb, boolean) from public, anon;
grant execute on function public.save_form(uuid, jsonb, boolean) to authenticated;

-- Make the forms that are due (daily, and when a page asks). Idempotent.
create or replace function app.make_hr_forms() returns int
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date; n int := 0; k int;
        st public.form_templates; mo public.form_templates;
begin
  select * into st from public.form_templates where key = 'starter_check' and active;
  select * into mo from public.form_templates where key = 'hr_monthly' and active;
  if st.id is not null then
    -- day 30: from the day it is due until 30 days later (no backlog of old starters)
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, person_id, stage, due_on)
    select st.id, st.version, st.fields, p.restaurant_id, p.id, 'day30', p.start_date + 30
    from public.people p join public.restaurants r on r.id = p.restaurant_id
    where p.start_date + 30 between t - 30 and t + 3 and (p.end_date is null or p.end_date >= t)
      and not p.agency and not p.is_system and not p.off_rota and r.kind = 'restaurant'
    on conflict do nothing;
    get diagnostics k = row_count; n := n + k;
    -- 14 days before probation ends (Art. 36 notice), while there is still time
    insert into public.form_entries (template_id, template_version, fields, restaurant_id, person_id, stage, due_on)
    select st.id, st.version, st.fields, p.restaurant_id, p.id, 'probation', p.probation_end - 14
    from public.people p join public.restaurants r on r.id = p.restaurant_id
    where p.probation_end - 14 between t - 14 and t + 3 and p.probation_end >= t and (p.end_date is null or p.end_date >= t)
      and not p.agency and not p.is_system and r.kind = 'restaurant'
    on conflict do nothing;
    get diagnostics k = row_count; n := n + k;
  end if;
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
revoke all on function app.make_hr_forms() from public;

-- Pages call this so a form shows the same day it becomes due (the nightly job does the same).
create or replace function public.forms_due() returns int
    language sql security definer
    set search_path to 'public', 'pg_temp'
    as $$ select case when auth.uid() is null then 0 else app.make_hr_forms() end $$;
revoke all on function public.forms_due() from public, anon;
grant execute on function public.forms_due() to authenticated;

-- The two HR forms, worded from Tamara's asks. Group HR can change the questions later; a form keeps the wording it was made with.
insert into public.form_templates (key, kind, title, title_sr, fields) values
('starter_check', 'hr', 'New starter check', 'Provera novog zaposlenog', $j$[
  {"id": "training", "type": "choice", "required": true, "label": "Training done and a buddy assigned?", "label_sr": "Obuka završena i dodeljen mentor?", "options": ["Yes", "Partly", "No"]},
  {"id": "buddy", "type": "text", "label": "Who is the buddy?", "label_sr": "Ko je mentor?"},
  {"id": "meets", "type": "choice", "required": true, "label": "Meets expectations?", "label_sr": "Ispunjava očekivanja?", "options": ["Yes", "Partly", "No"]},
  {"id": "improve", "type": "text", "required": true, "label": "What should they improve?", "label_sr": "Šta treba da unapredi?"},
  {"id": "decision", "type": "choice", "label": "Before probation ends: what do you recommend?", "label_sr": "Pre isteka probnog rada: šta predlažeš?", "options": ["Keep", "Let go before probation ends", "Talk to HR first"]}
]$j$::jsonb),
('hr_monthly', 'hr', 'Monthly HR feedback', 'Mesečni izveštaj za HR', $j$[
  {"id": "issues", "type": "text", "required": true, "label": "People issues this month", "label_sr": "Problemi sa zaposlenima ovog meseca"},
  {"id": "outstanding", "type": "text", "required": true, "label": "Outstanding service: who, and why", "label_sr": "Izuzetna usluga: ko i zašto"},
  {"id": "plans", "type": "text", "required": true, "label": "Improvement plans", "label_sr": "Planovi za unapređenje"},
  {"id": "leaving", "type": "text", "label": "Anyone likely to leave?", "label_sr": "Da li neko verovatno odlazi?"}
]$j$::jsonb)
on conflict (key) do nothing;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-forms';
  perform cron.schedule('belgrade-forms', '30 4 * * *', 'select app.make_hr_forms()');
exception when others then
  raise notice 'Forms job not scheduled here (%).', sqlerrm;
end $$;

select app.make_hr_forms();

commit;
