-- Izi, the assistant of head office in Messages. The database decides who may ask and holds the shared monthly limit.
-- Neither the questions nor the answers are kept here: only when, who and what it cost.
alter table public.ai_runs drop constraint ai_runs_kind_check;
alter table public.ai_runs add constraint ai_runs_kind_check check (kind in ('sop_questions', 'assistant'));

-- Opens a request of one kind, or says why not. The monthly limit is shared by everything Claude does; the number a day is per kind.
create function app.ai_open(p_kind text, p_sop uuid, p_day integer) returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.me(); lim numeric; used numeric; rid_ uuid;
begin
  -- one at a time, so that two requests at once cannot both pass the limit
  perform pg_advisory_xact_lock(hashtext('ai_runs'));
  select ai_monthly_usd into lim from public.group_settings;
  if lim = 0 then raise exception 'The help of Claude is switched off' using errcode = '22023'; end if;
  -- a request still running, or one that never reported back, counts as half a dollar
  select coalesce(sum(coalesce(cost_usd, 0.5)), 0) into used from public.ai_runs
   where at >= date_trunc('month', now() at time zone 'Europe/Belgrade') at time zone 'Europe/Belgrade';
  if used + 0.5 > lim then raise exception 'Claude has reached the limit for this month. It works again on the 1st' using errcode = '22023'; end if;
  if (select count(*) from public.ai_runs where person_id = me_ and kind = p_kind and at > now() - interval '1 day') >= p_day then
    raise exception 'That is enough for one day. Try again tomorrow' using errcode = '22023';
  end if;
  insert into public.ai_runs (person_id, kind, sop_id) values (me_, p_kind, p_sop) returning id into rid_;
  return rid_;
end $f$;
revoke all on function app.ai_open(text, uuid, integer) from public, anon, authenticated;

create or replace function public.ai_sop_start(p_sop uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.me(); s public.sops; st jsonb; t text; nm text;
begin
  if me_ is null or not app.sop_editor() then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  select * into s from public.sops where id = p_sop and status <> 'archived';
  if s.id is null then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
  if not app.sop_may_draft(s.dept, s.restaurant_ids) then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  -- the words of the steps only: no photos, no writer, and the full names the app knows are taken out
  select coalesce(jsonb_agg(jsonb_build_object('n', n, 'en', left(coalesce(x ->> 'en', ''), 2000), 'sr', left(coalesce(x ->> 'sr', ''), 2000),
           'critical', coalesce((x ->> 'critical')::boolean, false)) order by n), '[]'::jsonb)
    into st from jsonb_array_elements(coalesce(s.steps, '[]'::jsonb)) with ordinality e(x, n) where n <= 60;
  t := st::text;
  for nm in select full_name from public.people where length(full_name) >= 5 and position(' ' in btrim(full_name)) > 0 loop
    if position(nm in t) > 0 then t := replace(t, nm, '[name]'); end if;
  end loop;
  if s.pdf_path is null and (select coalesce(sum(greatest(length(x ->> 'en'), length(x ->> 'sr'))), 0) from jsonb_array_elements(t::jsonb) x) < 60 then
    raise exception 'The procedure is too short to ask about. Add its steps first' using errcode = '22023';
  end if;
  return jsonb_build_object('run', app.ai_open('sop_questions', s.id, 80), 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept, 'steps', t::jsonb, 'pdf_path', s.pdf_path);
end $f$;

-- Head office only: owners, group HR, the corporate chef and everyone else who works at head office, signed in with their second step.
create function public.ai_ask_start() returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.me();
begin
  if me_ is null or not (app.is_owner() or app.is_group_hr() or app.is_group_chef() or (app.at_head_office(me_) and app.strong_session()))
     or exists (select 1 from public.people where id = me_ and end_date < (now() at time zone 'Europe/Belgrade')::date) then
    raise exception 'Izi is only for head office' using errcode = '42501';
  end if;
  return jsonb_build_object('run', app.ai_open('assistant', null, 150), 'today', (now() at time zone 'Europe/Belgrade')::date,
    'role', case when app.is_owner() then 'owner' when app.is_group_hr() then 'group HR' when app.is_group_chef() then 'corporate chef' else 'head office' end,
    'restaurants', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]'::jsonb) from public.restaurants
                     where active and kind <> 'head_office' and (app.is_member(id) or app.is_group_chef())));
end $f$;
revoke all on function public.ai_ask_start() from public, anon;
grant execute on function public.ai_ask_start() to authenticated;
