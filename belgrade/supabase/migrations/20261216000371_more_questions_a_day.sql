-- Another question in the place of one they did not like is a request of its own: 20 a day was too few. The monthly limit stays.
create or replace function public.ai_sop_start(p_sop uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.me(); s public.sops; rid_ uuid; lim numeric; used numeric; st jsonb; t text; nm text;
begin
  if me_ is null or not app.sop_editor() then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  select * into s from public.sops where id = p_sop and status <> 'archived';
  if s.id is null then raise exception 'This procedure is no longer there' using errcode = '22023'; end if;
  if not app.sop_may_draft(s.dept, s.restaurant_ids) then raise exception 'You cannot write checks' using errcode = '42501'; end if;
  -- one at a time, so that two requests at once cannot both pass the limit
  perform pg_advisory_xact_lock(hashtext('ai_runs'));
  select ai_monthly_usd into lim from public.group_settings;
  if lim = 0 then raise exception 'The help of Claude is switched off' using errcode = '22023'; end if;
  -- a request still running, or one that never reported back, counts as half a dollar
  select coalesce(sum(coalesce(cost_usd, 0.5)), 0) into used from public.ai_runs
   where at >= date_trunc('month', now() at time zone 'Europe/Belgrade') at time zone 'Europe/Belgrade';
  if used + 0.5 > lim then raise exception 'Claude has reached the limit for this month. It works again on the 1st' using errcode = '22023'; end if;
  if (select count(*) from public.ai_runs where person_id = me_ and at > now() - interval '1 day') >= 80 then
    raise exception 'That is enough for one day. Try again tomorrow' using errcode = '22023';
  end if;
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
  insert into public.ai_runs (person_id, kind, sop_id) values (me_, 'sop_questions', s.id) returning id into rid_;
  return jsonb_build_object('run', rid_, 'title', s.title, 'title_sr', s.title_sr, 'dept', s.dept, 'steps', t::jsonb, 'pdf_path', s.pdf_path);
end $f$;
