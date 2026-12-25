-- Round 120: (1) leave days for contracts of 4 days a week add up over the year, as they already did for 1 to 3 days, and the balance counts the same way;
-- (2) owners are told when a day closed two or more days late has a difference, and when a correction creates or enlarges one.

CREATE OR REPLACE FUNCTION app.annual_leave_days(pid uuid, a date, b date, yr integer)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select p.*, coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]) as wd from public.people p where p.id = pid),
  lim as (select greatest(a, make_date(yr, 1, 1)) as f, least(b, make_date(yr, 12, 31)) as t),
  span as (
    select d as day, true as mine from lim cross join app.leave_slots(pid, a, lim.t) d where d >= lim.f
    union all
    -- rounds 87 and 120: for 1 to 4 working days a week the fractions add up over the year, so their other leave before these days counts too
    select d, false from lim cross join p join public.requests q on q.person_id = pid and q.kind = 'annual_leave' and q.status in ('pending', 'approved')
        and q.start_date < lim.f and q.end_date >= make_date(yr, 1, 1)
      cross join lateral app.leave_slots(pid, q.start_date, least(q.end_date, lim.f - 1)) d
     where lim.f <= lim.t and d >= make_date(yr, 1, 1) and (cardinality(p.wd) <= 4 or exists (select 1 from public.contract_terms t where t.person_id = pid and cardinality(t.work_days) <= 4))
  ),
  d as (
    select s.day, s.mine, date_trunc('week', s.day)::date as wk, cardinality(coalesce(app.wd_on(pid, s.day, p.wd), p.wd)) as nwd
    from p cross join span s
    where not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                      where r.id = p.restaurant_id and ph.day = s.day)
      and not exists (select 1 from public.requests s2 where s2.person_id = pid and s2.kind in ('sick', 'maternity') and s2.status = 'approved'
                        and s.day between s2.start_date and s2.end_date)
  )
  select (coalesce((select sum(least(5, round(n * 5.0 / greatest(1, w.nwd)))) from (select wk, count(*) as n, max(nwd) as nwd from d where mine and nwd > 4 group by wk) w), 0)
        + coalesce((select round(round(sum(5.0 / nwd), 2)) - coalesce(round(round(sum(5.0 / nwd) filter (where not mine), 2)), 0) from d where nwd between 1 and 4), 0))::int
$function$;

CREATE OR REPLACE FUNCTION public.leave_left_many(pids uuid[], yr integer DEFAULT (EXTRACT(year FROM (now() AT TIME ZONE 'Europe/Belgrade'::text)))::integer)
 RETURNS TABLE(person_id uuid, days_left numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET jit TO 'off'
AS $function$
  with ids as materialized (select distinct x.pid from unnest(pids[1:500]) x(pid)),
  sees as materialized (select app.can_ids('rota_edit', 2) || app.can_ids('hr_records', 1) as rids, app.me() as me),
  p as materialized (
    select q.id, q.restaurant_id, q.contract_type::text as contract_type, app.employed_from(q.id, q.start_date) as start_date, coalesce(q.work_days, '{1,2,3,4,5}'::smallint[]) as wd,
           coalesce(q.annual_leave_days, (app.rules(q.restaurant_id) ->> 'annual_leave_min_days')::numeric) as full_days,
           greatest(coalesce(app.employed_from(q.id, q.start_date), make_date(yr, 1, 1)), make_date(yr, 1, 1)) as f,
           least(coalesce(app.employed_until(q.id, q.end_date, q.contract_type), make_date(yr, 12, 31)), make_date(yr, 12, 31)) as t,
           (select r.country from public.restaurants r where r.id = q.restaurant_id) as country,
           app.carry_until(q.id, yr) as until
      from ids join public.people q on q.id = ids.pid cross join sees
     where auth.uid() is null or q.id = sees.me or q.restaurant_id = any (sees.rids)),
  d as (
    select q.id as req, p.id as pid, g as day, date_trunc('week', g)::date as wk,
           coalesce((select t.work_days from public.contract_terms t where t.person_id = p.id and t.valid_until >= g order by t.valid_until limit 1), p.wd) as wdays
      from p join public.requests q on q.person_id = p.id and q.kind = 'annual_leave' and q.status = 'approved'
                                   and q.start_date <= make_date(yr, 12, 31) and q.end_date >= make_date(yr, 1, 1)
      cross join lateral app.leave_slots(q.person_id, q.start_date, least(q.end_date, make_date(yr, 12, 31))) g
     where g >= make_date(yr, 1, 1)),
  w as (
    select d.req, d.pid, d.wk, cardinality(d.wdays) as nwd, count(*) as n, count(*) filter (where d.day <= p.until) as n1
      from d join p on p.id = d.pid
     where not exists (select 1 from public.public_holidays ph where ph.country = p.country and ph.day = d.day)
       and not exists (select 1 from public.requests s where s.person_id = d.pid and s.kind in ('sick', 'maternity') and s.status = 'approved' and d.day between s.start_date and s.end_date)
     group by d.req, d.pid, d.wk, cardinality(d.wdays)),
  used as (
    -- the same count as app.annual_leave_days: 5 days a week or more in whole days, fewer add up over the year (round 120)
    select w.pid, coalesce(sum(least(5, round(w.n * 5.0 / w.nwd))) filter (where w.nwd > 4), 0) + coalesce(round(round(sum(w.n * 5.0 / w.nwd) filter (where w.nwd between 1 and 4), 2)), 0) as all_,
           coalesce(sum(least(5, round(w.n1 * 5.0 / w.nwd))) filter (where w.nwd > 4), 0) + coalesce(round(round(sum(w.n1 * 5.0 / w.nwd) filter (where w.nwd between 1 and 4), 2)), 0) as h1
      from w group by w.pid),
  c as (
    select p.id, coalesce(b.carry_days, case when yr <= 2027 or p.start_date >= make_date(yr, 1, 1) or coalesce(app.employed_until(p.id, null, p.contract_type) < make_date(yr, 1, 1), false) then 0
                                             else app.carry_in(p.id, yr) end) as carry
      from p left join public.leave_balances b on b.person_id = p.id and b.year = yr)
  select ids.pid,
         case when p.id is null then null else
           (case when p.t < p.f then 0
                 when p.f = make_date(yr, 1, 1) and p.t = make_date(yr, 12, 31) then p.full_days
                 else ceil(p.full_days * least(12, (extract(year from age(p.t + 1, p.f)) * 12 + extract(month from age(p.t + 1, p.f))))::numeric / 12) end
            - coalesce(u.all_, 0))
           + case when (now() at time zone 'Europe/Belgrade')::date <= p.until then c.carry else least(c.carry, coalesce(u.h1, 0)) end
         end
    from ids left join p on p.id = ids.pid left join used u on u.pid = ids.pid left join c on c.id = ids.pid
$function$;

CREATE OR REPLACE FUNCTION app.close_signoff_ask()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who uuid := coalesce(app.me(), new.closed_by); x record; sid uuid; lbl_en text; lbl_sr text; det_sr text; again boolean;
begin
  select name into rn from public.restaurants where id = new.restaurant_id;
  for x in
    select * from (values
      ('witness', new.witness_id, case when tg_op = 'UPDATE' then old.witness_id end,
        concat_ws(' · ', 'counted ' || to_char(round(new.cash_counted), 'FM999,999,999,990') || ' RSD', case when abs(new.cash_diff) > 0 then 'cash ' || case when new.cash_diff > 0 then '+' else '' end || to_char(round(new.cash_diff), 'FM999,999,999,990') || ' RSD' end,
                         case when abs(new.card_diff) > 0 then 'cards ' || case when new.card_diff > 0 then '+' else '' end || to_char(round(new.card_diff), 'FM999,999,999,990') || ' RSD' end,
                         case when coalesce(trim(new.pay_gap_reason), '') <> '' then 'payments vs sales ' || to_char(round(new.pay_gap), 'FM999,999,999,990') || ' RSD' end,
                         case when new.other_payments > 0 then 'other payments ' || to_char(round(new.other_payments), 'FM999,999,999,990') || ' RSD' end)),
      ('void', new.void_approver_id, case when tg_op = 'UPDATE' then old.void_approver_id end, 'voids and comps ' || to_char(round(new.voids + new.comps), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.voids + new.comps <> old.voids + old.comps then ' (before: ' || to_char(round(old.voids + old.comps), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('paid_out', new.paid_out_approver_id, case when tg_op = 'UPDATE' then old.paid_out_approver_id end, 'paid-outs ' || to_char(round(new.paid_outs), 'FM999,999,999,990') || ' RSD' || case when tg_op = 'UPDATE' and new.paid_outs <> old.paid_outs then ' (before: ' || to_char(round(old.paid_outs), 'FM999,999,999,990') || ' RSD)' else '' end),
      ('edit', case when tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and new.edit_approver_id is not null then new.edit_approver_id end, null::uuid,
        concat_ws(' · ', new.edit_reason, case when tg_op = 'UPDATE' then nullif(app.money_text(old, new, 'en'), '') end))
    ) v(role, pid, old_pid, detail)
  loop
    -- the same approver, another amount: they are asked again about the new one; a "not me" stays as it is (round 72)
    again := tg_op = 'UPDATE' and case x.role when 'paid_out' then new.paid_outs <> old.paid_outs when 'void' then new.voids + new.comps <> old.voids + old.comps
      when 'witness' then new.cash_counted is distinct from old.cash_counted or coalesce(new.card_diff, 0) <> coalesce(old.card_diff, 0) else false end;
    continue when x.pid is null or (x.pid is not distinct from x.old_pid and not again) or x.pid = who;
    insert into public.close_signoffs (close_id, restaurant_id, business_date, role, person_id, named_by, detail)
    values (new.id, new.restaurant_id, new.business_date, x.role, x.pid, who, x.detail)
    on conflict (close_id, role, person_id) where role <> 'edit' do update set detail = excluded.detail, named_by = excluded.named_by, asked_at = now(),
      answer = null, answered_at = null, note = null, escalated_at = null
      where again and public.close_signoffs.answer is distinct from 'no'
    returning id into sid;
    continue when sid is null;
    update public.notifications set read_at = now() where person_id = x.pid and kind = 'close_signoff' and ref = sid::text and read_at is null;
    lbl_en := case x.role when 'witness' then 'witness to the cash count' when 'void' then 'approver of voids and comps'
                          when 'paid_out' then 'approver of paid-outs' else 'approver of a change to the figures' end;
    lbl_sr := case x.role when 'witness' then 'svedok brojanja kase' when 'void' then 'odobrio/la storna i gratis'
                          when 'paid_out' then 'odobrio/la isplate iz kase' else 'odobrio/la izmenu cifara' end;
    det_sr := replace(replace(replace(replace(replace(coalesce(x.detail, ''), 'payments vs sales', 'plaćanja prema prometu'), 'other payments', 'ostala plaćanja'),
                      'voids and comps', 'storna i gratis'), 'paid-outs', 'isplate iz kase'), 'cash ', 'kasa ');
    det_sr := replace(replace(det_sr, 'counted ', 'izbrojano '), 'cards ', 'kartice ');
    det_sr := replace(det_sr, '(before:', '(pre:');
    if x.role = 'edit' then det_sr := concat_ws(' · ', new.edit_reason, nullif(app.money_text(old, new, 'sr'), '')); end if;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    values (x.pid, 'close_signoff', sid::text,
            'Confirm the close',
            format('%s, %s: %s named you as %s (%s). Confirm it was you.', rn, to_char(new.business_date, 'DD.MM.YYYY'),
                   coalesce((select full_name from public.people where id = who), 'A manager'), lbl_en, coalesce(x.detail, '')),
            'Potvrdi zatvaranje dana',
            format('%s, %s: %s te je naveo/la kao: %s (%s). Potvrdi da si to bio/la ti.', rn, to_char(new.business_date, 'DD.MM.YYYY.'),
                   coalesce((select full_name from public.people where id = who), 'Menadžer'), lbl_sr, det_sr),
            '#/signoff?id=' || sid);
    sid := null;
  end loop;
  if tg_op = 'UPDATE' and new.edit_reason is distinct from old.edit_reason and (new.net_sales < old.net_sales or new.cash_counted < old.cash_counted or new.paid_outs > old.paid_outs or new.voids + new.comps > old.voids + old.comps
      or greatest(abs(abs(coalesce(old.cash_diff, 0)) - abs(coalesce(new.cash_diff, 0))), abs(abs(coalesce(old.card_diff, 0)) - abs(coalesce(new.card_diff, 0))), abs(coalesce(new.pay_gap, 0)) - abs(coalesce(old.pay_gap, 0))) > (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g)) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Figures lowered after the close' else 'Figures changed after the close' end,
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Cifre smanjene posle zatvaranja' else 'Cifre promenjene posle zatvaranja' end, format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION app.closed_day_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who text; d text; tol numeric := (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g); why text;
begin
  if new.closed_all_day and (tg_op = 'INSERT' or not old.closed_all_day) then perform app.notify_closed_day(new, 'set'); end if;
  if tg_op = 'INSERT' and not new.closed_all_day and auth.uid() is not null and new.business_date < app.business_day() - 1
     -- round 120: Today shows yesterday only, so a difference on an older day is told (without one, only after a week)
     and (new.business_date < app.business_day() - 7 or greatest(abs(coalesce(new.cash_diff, 0)), abs(coalesce(new.card_diff, 0)), abs(coalesce(new.pay_gap, 0))) > tol) and not app.owns(new.restaurant_id) then
    select name into rn from public.restaurants where id = new.restaurant_id;
    who := coalesce((select full_name from public.people where id = app.me()), '?'); d := to_char(new.business_date, 'DD.MM.YYYY');
    why := coalesce(nullif(concat_ws('; ', nullif(trim(new.late_reason), ''), nullif(trim(new.diff_reason), ''), nullif(trim(new.card_diff_reason), ''), nullif(trim(new.pay_gap_reason), '')), ''), '-');
    perform app.tell_owners('late_close', new.id::text, 'A day was closed late',
      format('%s, %s: entered by %s. Sales %s RSD, cash counted %s RSD, cash difference %s RSD, cards %s RSD, payments vs sales %s RSD. Reason: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), round(coalesce(new.card_diff, 0)), round(coalesce(new.pay_gap, 0)), why),
      'Dan je zatvoren naknadno',
      format('%s, %s: uneo/la %s. Promet %s RSD, prebrojano %s RSD, razlika u kešu %s RSD, kartice %s RSD, plaćanja prema prometu %s RSD. Razlog: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), round(coalesce(new.card_diff, 0)), round(coalesce(new.pay_gap, 0)), why),
      '#/end?r=' || new.restaurant_id || '&d=' || new.business_date);
  end if;
  return null;
end $function$;
