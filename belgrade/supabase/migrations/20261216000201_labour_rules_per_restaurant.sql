-- Labour rules per restaurant (Zsolt, 23 Dec 2026, decisions 6 and 7): every rule has a value for the group, and a restaurant
-- can differ from it. Any rule can be switched, with a reason when it goes off. Only group HR switches them.
begin;

create table public.law_overrides (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  key text not null references public.law_switches(key),
  is_on boolean not null,
  why text check (length(why) <= 300),
  changed_by uuid references public.people(id),
  changed_at timestamptz not null default now(),
  primary key (restaurant_id, key));
-- what counted from which month; is_on null = the restaurant follows the group again
create table public.law_override_history (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  key text not null, is_on boolean, valid_from date not null, set_at timestamptz not null default now(),
  primary key (restaurant_id, key, valid_from));
alter table public.law_overrides enable row level security;
alter table public.law_override_history enable row level security;
revoke all on public.law_overrides, public.law_override_history from public, anon, authenticated;
grant select on public.law_overrides, public.law_override_history to authenticated;
grant all on public.law_overrides, public.law_override_history to service_role;
create policy own_restaurant_reads on public.law_overrides for select to authenticated using (app.is_group_hr() or app.is_member(restaurant_id));
create policy own_restaurant_reads on public.law_override_history for select to authenticated using (app.is_group_hr() or app.is_member(restaurant_id));
create trigger audit after insert or delete or update on public.law_overrides for each row execute function app.audit();

create function app.track_law_override() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  insert into public.law_override_history (restaurant_id, key, is_on, valid_from)
  values (coalesce(new.restaurant_id, old.restaurant_id), coalesce(new.key, old.key), case when tg_op <> 'DELETE' then new.is_on end,
          date_trunc('month', now() at time zone 'Europe/Belgrade')::date)
  on conflict (restaurant_id, key, valid_from) do update set is_on = excluded.is_on, set_at = now();
  return null;
exception when foreign_key_violation then return null;   -- the restaurant itself is being deleted
end $$;
create trigger zz_law_history after insert or update or delete on public.law_overrides for each row execute function app.track_law_override();

-- The rule at one restaurant: its own value, else the group's. Without a restaurant: the group's.
create function app.law(k text, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select o.is_on from public.law_overrides o where o.restaurant_id = rid and o.key = k), app.law(k))
$$;
create function app.law_at(k text, d date, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select h.is_on from public.law_override_history h where h.restaurant_id = rid and h.key = k and h.valid_from <= d
                    order by h.valid_from desc limit 1), app.law_at(k, d))
$$;
revoke all on function app.law(text, uuid), app.law_at(text, date, uuid), app.track_law_override() from public, anon;
grant execute on function app.law(text, uuid), app.law_at(text, date, uuid) to authenticated, service_role;

create or replace function pg_temp.swap(fn text, was text, now_ text, times int default 1) returns void language plpgsql as $$
declare o oid; d text; n int;
begin
  select p.oid into strict o from pg_proc p join pg_namespace s on s.oid = p.pronamespace
   where s.nspname || '.' || p.proname = split_part(fn, '(', 1)
     and (position('(' in fn) = 0 or '(' || pg_get_function_identity_arguments(p.oid) || ')' = substr(fn, position('(' in fn)));
  d := pg_get_functiondef(o);
  n := (length(d) - length(replace(d, was, ''))) / length(was);
  if n <> times then raise exception '%: found % times, expected %: %', fn, n, times, was; end if;
  execute replace(d, was, now_);
end $$;
-- Give every check of a rule its restaurant
create or replace function pg_temp.at_rest(fn text, rid text, times int) returns void language plpgsql as $$
declare o oid; d text; n int;
begin
  select p.oid into strict o from pg_proc p join pg_namespace s on s.oid = p.pronamespace where s.nspname || '.' || p.proname = fn;
  d := pg_get_functiondef(o);
  select count(*) into n from regexp_matches(d, 'app\.law(_at)?\(', 'g');
  if n <> times then raise exception '%: % rule checks, expected %', fn, n, times; end if;
  d := regexp_replace(d, 'app\.law\((''[a-z0-9]+'')\)', 'app.law(\1, ' || rid || ')', 'g');
  d := regexp_replace(d, 'app\.law_at\((''[a-z0-9]+''), ((?:x\.)?(?:d|day)|(?:dd|g)::date)\)', 'app.law_at(\1, \2, ' || rid || ')', 'g');
  select count(*) into n from regexp_matches(d, 'app\.law(_at)?\([^()]*' || regexp_replace(rid, '([.()])', '\\\1', 'g'), 'g');
  if n <> times then raise exception '%: % of % rule checks changed', fn, n, times; end if;
  execute d;
end $$;
do $$ begin
  perform pg_temp.swap('app.auto_lock_weeks', $q$  if not app.law('lock') then return 0; end if;
$q$, '');
  perform pg_temp.swap('app.auto_lock_weeks', 'and app.lock_week(w.rid, w.wk) then', $q$and app.law('lock', w.rid) and app.lock_week(w.rid, w.wk) then$q$);
  perform pg_temp.at_rest('app.check_annual_leave', 'rid_req', 1);
  perform pg_temp.at_rest('app.check_deduction_limits', 'rid', 2);
  perform pg_temp.at_rest('app.clock_night_block', 'rid', 3);
  perform pg_temp.at_rest('app.contract_block', 'p.restaurant_id', 1);
  perform pg_temp.at_rest('app.guard_leave_days_min', 'new.restaurant_id', 1);
  perform pg_temp.at_rest('app.guard_pay_change_new', 'new.restaurant_id', 3);
  perform pg_temp.at_rest('app.guard_requests', 'new.restaurant_id', 2);
  perform pg_temp.at_rest('app.outranks', 'rid', 1);
  perform pg_temp.at_rest('app.rota_cert_warnings', 'rid', 1);
  perform pg_temp.at_rest('app.rota_warnings_base', 'rid', 5);
  perform pg_temp.at_rest('app.shift_legal_block', 'rid', 8);
  perform pg_temp.at_rest('app.starter_block', 'p.restaurant_id', 2);
  perform pg_temp.at_rest('public.close_clock_entry', 'e.restaurant_id', 1);
  perform pg_temp.at_rest('public.hr_alerts', 'p.restaurant_id', 6);
  perform pg_temp.at_rest('public.rota_warnings', 'rid', 10);
  perform pg_temp.at_rest('app.absence_cost', 'x.restaurant_id', 1);
  perform pg_temp.at_rest('app.payroll_month_live', 'rid', 1);
  perform pg_temp.at_rest('app.sick_spells_live', 'rid', 1);
  perform pg_temp.at_rest('app.salary_day_factor', 'app.home_on(pid, d)', 1);
  perform pg_temp.swap('public.whoami', $q$from public.law_switches), '{}'::jsonb),$q$, $q$from public.law_switches), '{}'::jsonb),
    'law_at', coalesce((select jsonb_object_agg(y.rid, y.o) from (select o.restaurant_id as rid, jsonb_object_agg(o.key, o.is_on) as o from public.law_overrides o
       where app.is_group_hr() or app.is_member(o.restaurant_id) group by 1) y), '{}'::jsonb),$q$);
end $$;

drop function public.set_law_switch(text, boolean, text);
-- p_rid null = the group's value (every restaurant without its own). The same value as the group's = follow the group again.
create function public.set_law_switch(k text, v boolean, reason text default null, p_rid uuid default null) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare why_ text := nullif(btrim(left(reason, 300)), ''); was boolean; who text; rn text;
begin
  if not app.is_hr_role() then raise exception 'Only group HR switches the labour rules' using errcode = '42501'; end if;
  if not exists (select 1 from public.law_switches where key = k) or v is null then raise exception 'Unknown rule' using errcode = '22023'; end if;
  if not v and length(coalesce(why_, '')) < 3 then raise exception 'Say why this rule is switched off' using errcode = '23514'; end if;
  if p_rid is null then
    was := app.law(k);
    update public.law_switches set is_on = v, changed_by = app.me(), changed_at = now(), why = why_ where key = k and is_on is distinct from v;
  else
    select name into rn from public.restaurants where id = p_rid and kind = 'restaurant';
    if rn is null then raise exception 'Unknown restaurant' using errcode = '22023'; end if;
    was := app.law(k, p_rid);
    if v = app.law(k) then delete from public.law_overrides where restaurant_id = p_rid and key = k;
    else
      insert into public.law_overrides (restaurant_id, key, is_on, why, changed_by) values (p_rid, k, v, why_, app.me())
      on conflict (restaurant_id, key) do update set is_on = excluded.is_on, why = excluded.why, changed_by = excluded.changed_by, changed_at = now()
        where law_overrides.is_on is distinct from excluded.is_on;
    end if;
  end if;
  if was and not v then   -- the owners hear about a rule that no longer protects them
    who := coalesce((select full_name from public.people where id = app.me()), 'HR');
    perform app.notify(o, 'law_off', coalesce(p_rid::text, 'group') || ':' || k || ':' || extract(epoch from clock_timestamp())::bigint, 'A labour rule was switched off',
      format('%s: %s. Reason: %s', coalesce(rn, 'All restaurants'), who, why_), 'Pravilo o radu je isključeno',
      format('%s: %s. Razlog: %s', coalesce(rn, 'Svi restorani'), who, why_), '#/settings?g=law' || coalesce('&lr=' || p_rid, ''))
      from (select distinct ra.person_id as o from public.role_assignments ra where ra.role::text = 'owner' and app.role_live(ra)
              and (ra.restaurant_id is null or p_rid is null or ra.restaurant_id = p_rid)) x where o is distinct from app.me();
  end if;
end $$;
revoke all on function public.set_law_switch(text, boolean, text, uuid) from public, anon;
grant execute on function public.set_law_switch(text, boolean, text, uuid) to authenticated, service_role;

commit;
