-- Board 3, ranked improvements: the change history on a person's record (group HR and owners), and the daily budget spread by weekday.
begin;

-- run-once guard: an old migration run again would undo later fixes
do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000105'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000105 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create index if not exists audit_log_person on public.audit_log ((coalesce(new_row ->> 'person_id', old_row ->> 'person_id')), at desc);
create index if not exists audit_log_row on public.audit_log (table_name, row_id, at desc);

create or replace function public.person_history(pid uuid, lim integer default 100)
returns table (at timestamptz, table_name text, action text, actor_name text, old_row jsonb, new_row jsonb)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select a.at, a.table_name, a.action, p.full_name,
         a.old_row - array['id', 'person_id', 'restaurant_id', 'pin_hash', 'user_id', 'photo_path'],
         a.new_row - array['id', 'person_id', 'restaurant_id', 'pin_hash', 'user_id', 'photo_path']
  from public.audit_log a
  left join public.people p on p.id = a.actor
  where (app.is_group_hr() or app.is_owner())
    and ((a.table_name = 'people' and a.row_id = pid::text)
         or coalesce(a.new_row ->> 'person_id', a.old_row ->> 'person_id') = pid::text)
    and a.table_name not in ('staff_pins', 'push_subscriptions', 'notifications', 'shifts', 'clock_entries')
  order by a.at desc
  limit least(greatest(coalesce(lim, 100), 1), 500)
$$;
revoke all on function public.person_history(uuid, integer) from public, anon;
grant execute on function public.person_history(uuid, integer) to authenticated;

-- ---------------------------------------------------------------- weekday weights for the daily budget
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid) RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET jit TO 'off'
    SET work_mem TO '64MB'
    AS $$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, app.can(id, 'labour', 2) as pay
    from public.restaurants where active and kind <> 'head_office' and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to)),
  -- board 3: the monthly budget is spread by weekday, from each restaurant's last 12 weeks of sales (1 = an average day)
  wt as (
    select c.restaurant_id, extract(isodow from c.business_date)::int as dow,
           avg(c.sales_ex_vat) / nullif(avg(avg(c.sales_ex_vat)) over (partition by c.restaurant_id), 0) as w
    from public.daily_closes c join r on r.id = c.restaurant_id
    where c.business_date >= current_date - 84 and c.business_date < current_date and c.sales_ex_vat > 0
    group by c.restaurant_id, extract(isodow from c.business_date)
  ),
  mw as (
    select r.id as restaurant_id, m.month, sum(coalesce(wt.w, 1)) as tot
    from r
    cross join (select distinct date_trunc('month', d)::date as month from generate_series(d_from, d_to, interval '1 day') d) m
    cross join generate_series(m.month, (m.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
    left join wt on wt.restaurant_id = r.id and wt.dow = extract(isodow from g.d)::int
    group by r.id, m.month
  )
  select r.id, r.name, lab.work_date, c.id is not null,
         c.sales_ex_vat, c.covers,
         case when c.covers > 0 then round(c.sales_ex_vat / c.covers, 0) end,
         c.voids + c.comps, c.discounts, c.cash_diff, c.diff_reason,
         nullif(lab.hours, 0), lab.night_hours,
         case when r.pay and (lab.hours > 0 or lab.cost > 0) then round(lab.cost, 0) end,
         case when r.pay and c.sales_ex_vat > 0 and lab.cost > 0 then round(100 * lab.cost / c.sales_ex_vat, 1) end,
         case when lab.hours > 0 and c.sales_ex_vat is not null then round(c.sales_ex_vat / lab.hours, 0) end,
         lab.unconfirmed_hours,
         case when r.pay then lab.missing_rates end,
         coalesce(b.labour_target_pct, (select labour_target_pct from public.group_settings limit 1)),
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, c.note_incidents,
         c.net_sales,
         round(b.sales_budget * coalesce(wd.w, 1) / nullif(mw.tot, 0), 0),
         ly.sales_ex_vat,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  left join wt wd on wd.restaurant_id = r.id and wd.dow = extract(isodow from lab.work_date)::int
  left join mw on mw.restaurant_id = r.id and mw.month = date_trunc('month', lab.work_date)::date
  order by r.name, lab.work_date;
end $$;

commit;
