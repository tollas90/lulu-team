-- Round 118: in the month a restaurant opens, Reports spreads the budget over the open days only, as Today and the forecast do.
CREATE OR REPLACE FUNCTION public.report(d_from date, d_to date, only_rid uuid DEFAULT NULL::uuid)
 RETURNS TABLE(restaurant_id uuid, restaurant text, business_date date, closed boolean, net_sales numeric, covers integer, avg_spend numeric, voids_comps numeric, discounts numeric, cash_diff numeric, diff_reason text, hours numeric, night_hours numeric, labour_cost numeric, labour_pct numeric, sales_per_hour numeric, unconfirmed_hours numeric, missing_rates integer, labour_target numeric, card_diff numeric, card_diff_reason text, tips numeric, incidents text, sales_incl_vat numeric, budget_sales numeric, ly_sales numeric, z_photo boolean, paid_outs numeric, tips_paid_cash numeric, changed_after_close boolean, original_cash_diff numeric, pay_gap numeric, pay_gap_reason text, signoffs_waiting integer, signoffs_refused integer, other_payments numeric, other_payments_note text, closed_all_day boolean, closed_reason text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
 SET work_mem TO '64MB'
AS $function$
begin
  if d_to < d_from then raise exception 'The end date is before the start date' using errcode = '22023'; end if;
  if d_to - d_from > 400 then raise exception 'Choose up to 400 days at a time' using errcode = '22023'; end if;
  return query
  with r as (
    select id, name, opening_date, app.can(id, 'labour', 2) as pay
    from public.restaurants where (active or (closed_on is not null and app.is_group_hr())) and kind <> 'head_office' and (only_rid is null or id = only_rid) and app.can(id, 'sales', 1)
  ),
  lab as (select * from app.labour(array(select id from r), d_from, d_to)),
  -- the monthly budget is spread by weekday, from the 12 weeks of sales before that month (1 = an average day);
  -- a weekday with no sales then counts 0, a restaurant with no history spreads evenly. Past months stay as they were.
  ms as (select distinct date_trunc('month', d)::date as month from generate_series(d_from, d_to, interval '1 day') d),
  wt0 as (
    select c.restaurant_id, ms.month, extract(isodow from c.business_date)::int as dow, avg(c.sales_ex_vat) as a, count(*) as n
    from ms join public.daily_closes c on c.business_date >= ms.month - 84 and c.business_date < ms.month and c.sales_ex_vat > 0
    join r on r.id = c.restaurant_id
    group by c.restaurant_id, ms.month, extract(isodow from c.business_date)
  ),
  wt as (select wt0.*, wt0.a / nullif(avg(wt0.a) over (partition by wt0.restaurant_id, wt0.month), 0) as w from wt0),
  -- weekday weights only once there is enough history: 4 weeks of closes and every trading weekday seen 3 times
  -- (fresh board E: a few closes before go-live gave whole weekdays a budget of 0). Otherwise spread evenly.
  hasw as (select wt0.restaurant_id, wt0.month from wt0 group by 1, 2 having sum(wt0.n) >= 28 and min(wt0.n) >= 3),
  -- in the month a restaurant opens, the budget is for the days from the opening day, as in the forecast
  mw as (
    select r.id as restaurant_id, ms.month, sum(case when hw.month is null then 1 else coalesce(wt.w, 0) end) filter (where g.d >= coalesce(r.opening_date, g.d)) as tot, hw.month is not null as has_hist
    from r cross join ms
    cross join generate_series(ms.month, (ms.month + interval '1 month - 1 day')::date, interval '1 day') g(d)
    left join hasw hw on hw.restaurant_id = r.id and hw.month = ms.month
    left join wt on wt.restaurant_id = r.id and wt.month = ms.month and wt.dow = extract(isodow from g.d)::int
    group by r.id, ms.month, hw.month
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
         c.card_diff, c.card_diff_reason, c.cash_tips + c.card_tips, (select n.note_incidents from public.close_notes n where n.restaurant_id = r.id and n.business_date = lab.work_date and app.may_close_notes(r.id)),
         c.net_sales,
         case when c.closed_all_day or lab.work_date < r.opening_date then null else 1 end * round(b.sales_budget * case when mw.has_hist then coalesce(wd.w, 0) else 1 end / nullif(mw.tot, 0), 0),
         case when c.closed_all_day or ly.closed_all_day then null else ly.sales_ex_vat end,
         c.report_file is not null,
         c.paid_outs, c.tips_paid_cash,
         coalesce(c.changed_after_close, false), c.original_cash_diff,
         case when abs(c.pay_gap) > coalesce((select cash_tolerance from public.group_settings limit 1), 300) then c.pay_gap end,
         c.pay_gap_reason,
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer is null),
         (select count(*)::int from public.close_signoffs s where s.close_id = c.id and s.answer = 'no'),
         nullif(c.other_payments, 0), c.other_payments_note, coalesce(c.closed_all_day, false), c.closed_reason
  from r join lab on lab.restaurant_id = r.id
  left join public.daily_closes c on c.restaurant_id = r.id and c.business_date = lab.work_date
  left join public.daily_closes ly on ly.restaurant_id = r.id and ly.business_date = lab.work_date - 364
  left join public.restaurant_budgets b on b.restaurant_id = r.id and b.month = date_trunc('month', lab.work_date)::date
  left join wt wd on wd.restaurant_id = r.id and wd.month = date_trunc('month', lab.work_date)::date and wd.dow = extract(isodow from lab.work_date)::int
  left join mw on mw.restaurant_id = r.id and mw.month = date_trunc('month', lab.work_date)::date
  where lab.work_date >= coalesce((select o.opening_date from public.restaurants o where o.id = r.id), lab.work_date)
     or c.id is not null or lab.hours > 0
  order by r.name, lab.work_date;
end $function$;
