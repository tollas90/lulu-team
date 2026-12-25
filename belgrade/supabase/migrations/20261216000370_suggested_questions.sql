-- Claude suggests test questions from a procedure. The database decides who may ask, holds the monthly limit and keeps the cost.
-- The questions themselves are not stored here: they are saved with the check, by the person who read them.
create table public.ai_runs (
  id uuid primary key default gen_random_uuid(),
  at timestamptz not null default now(),
  person_id uuid references public.people(id) on delete set null,
  kind text not null check (kind in ('sop_questions')),
  sop_id uuid references public.sops(id) on delete set null,
  status text not null default 'running' check (status in ('running', 'done', 'failed')),
  in_tokens integer not null default 0 check (in_tokens >= 0),
  out_tokens integer not null default 0 check (out_tokens >= 0),
  cost_usd numeric(8,4) check (cost_usd >= 0)
);
create index ai_runs_at on public.ai_runs (at);
alter table public.ai_runs enable row level security;
revoke all on table public.ai_runs from public, anon, authenticated;

-- 0 switches the help of Claude off
alter table public.group_settings add column ai_monthly_usd numeric(6,2) not null default 50 check (ai_monthly_usd >= 0 and ai_monthly_usd <= 500);

create function public.ai_sop_start(p_sop uuid) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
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
  if (select count(*) from public.ai_runs where person_id = me_ and at > now() - interval '1 day') >= 20 then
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
revoke all on function public.ai_sop_start(uuid) from public, anon;
grant execute on function public.ai_sop_start(uuid) to authenticated;

create function public.ai_run_done(p_run uuid, p_in integer, p_out integer, p_cost numeric, p_ok boolean) returns void language sql security definer set search_path to 'public', 'pg_temp' as $f$
  update public.ai_runs set status = case when p_ok then 'done' else 'failed' end, in_tokens = p_in, out_tokens = p_out, cost_usd = p_cost where id = p_run and status = 'running' $f$;
revoke all on function public.ai_run_done(uuid, integer, integer, numeric, boolean) from public, anon, authenticated;
grant execute on function public.ai_run_done(uuid, integer, integer, numeric, boolean) to service_role;
