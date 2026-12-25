-- The Lafayette Cup has a prize line for the quarter: group HR and owners write it, everyone sees it.

create table public.cup_prizes (
  quarter date primary key check (quarter = date_trunc('quarter', quarter)::date),
  prize text not null default '' check (length(prize) <= 120),
  prize_sr text not null default '' check (length(prize_sr) <= 120)
);
alter table public.cup_prizes enable row level security;
revoke all on table public.cup_prizes from public, anon, authenticated;
create trigger audit after insert or update on public.cup_prizes for each row execute function app.audit();
create function public.set_cup_prize(p_prize text, p_prize_sr text) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare en text := btrim(coalesce(p_prize, '')); sr text := btrim(coalesce(p_prize_sr, ''));
begin
  if app.me() is null or not app.ac_group() then raise exception 'Group HR and owners set the prize' using errcode = '42501'; end if;
  if length(en) > 120 or length(sr) > 120 then raise exception 'Keep the prize short: 120 characters at most' using errcode = '22023'; end if;
  -- one language is enough; the other shows the same words
  insert into public.cup_prizes (quarter, prize, prize_sr)
    values (date_trunc('quarter', app.task_today())::date, coalesce(nullif(en, ''), sr), coalesce(nullif(sr, ''), en))
    on conflict (quarter) do update set prize = excluded.prize, prize_sr = excluded.prize_sr;
end $f$;
revoke all on function public.set_cup_prize(text, text) from public, anon;
grant execute on function public.set_cup_prize(text, text) to authenticated;

CREATE OR REPLACE FUNCTION public.cup(p_quarter date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); q0 date := date_trunc('quarter', coalesce(p_quarter, app.task_today()))::date; d jsonb; closed boolean := true;
  nums boolean; places int; total int;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  nums := app.ac_group() or exists (select 1 from public.restaurants r where app.is_gm(r.id));
  select data into d from public.cup_results where quarter = q0;
  if d is null then closed := false; d := app.cup_calc(q0); end if;
  select count(*) into total from jsonb_array_elements(d -> 'rows');
  places := least(3, total - 1);
  return jsonb_build_object('quarter', q0, 'closed', closed, 'numbers', nums,
    'prize', (select jsonb_build_object('en', z.prize, 'sr', z.prize_sr) from public.cup_prizes z where z.quarter = q0 and z.prize <> ''),
    'can_prize', app.ac_group() and q0 = date_trunc('quarter', app.task_today())::date,
    'podium', (select coalesce(jsonb_agg(jsonb_build_object('place', n, 'name', x ->> 'name') || case when nums then jsonb_build_object('idx', x -> 'idx',
                    'xp_avg', x -> 'xp_avg', 'xp_part', x -> 'xp_part', 'audit', x -> 'audit', 'training', x -> 'training') else '{}'::jsonb end order by n), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') with ordinality e(x, n) where n <= places and x ->> 'why' is null and (x ->> 'idx')::numeric > 0),
    'unranked', (select coalesce(jsonb_agg(jsonb_build_object('name', x ->> 'name', 'why', x ->> 'why')), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') x where x ->> 'why' is not null and (nums or app.is_member((x ->> 'restaurant_id')::uuid))),
    'mine', case when nums then (select coalesce(jsonb_agg(jsonb_build_object('name', x ->> 'name', 'idx', x -> 'idx', 'xp_avg', x -> 'xp_avg', 'xp_part', x -> 'xp_part', 'audit', x -> 'audit', 'training', x -> 'training', 'why', x ->> 'why')), '[]'::jsonb)
                 from jsonb_array_elements(d -> 'rows') x where app.ac_group() or app.is_gm((x ->> 'restaurant_id')::uuid)) else '[]'::jsonb end,
    'teams', d -> 'teams');
end $function$;
