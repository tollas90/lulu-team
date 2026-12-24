-- Round 79: a permanent contract keeps no end date; the two people in a swap see its times; a cash witness sees the count and the card difference, and a no reads as not confirmed.
begin;
-- a permanent contract has no end date (round 79)
create function app.permanent_has_no_end() returns trigger language plpgsql set search_path = public, pg_temp as $f$
begin
  if new.contract_type = 'indefinite' then new.contract_end := null; end if;
  return new;
end $f$;
revoke all on function app.permanent_has_no_end() from public, anon, authenticated;
create trigger aa_permanent_has_no_end before insert or update of contract_type, contract_end on public.people for each row execute function app.permanent_has_no_end();
CREATE OR REPLACE FUNCTION public.hr_alerts()
 RETURNS TABLE(person_id uuid, full_name text, restaurant_id uuid, what text, due date, days integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with t as (select (now() at time zone 'Europe/Belgrade')::date as d),
  p as (select p.* from public.people p, t
        where (app.can(p.restaurant_id, 'rota_edit', 2) or app.can(p.restaurant_id, 'hr_records', 1)) and (p.end_date is null or p.end_date >= t.d - 30)
          and not app.is_head_office(p.restaurant_id)),
  ck as (select c.person_id, c.item, c.expires_on from public.person_checks c
         where c.item in ('health_check', 'work_permit', 'hygiene_minimum') and c.expires_on is not null)
  select p.id, p.full_name, p.restaurant_id,
         case when x.what = 'Probation ends' and x.due - t.d <= 14 then 'Probation ends: decide now and give notice if needed'
              when x.keep and x.due < t.d then replace(x.what, 'expires', 'has expired')
              else x.what end,
         x.due, (x.due - t.d)::int
  from p cross join t
  cross join lateral (values
    ('Contract ends', case when p.contract_end >= t.d and p.contract_type is distinct from 'indefinite' then p.contract_end end, false, 30),
    ('Probation ends', p.probation_end, false, 30),
    ('Health certificate expires', case when app.law('health', p.restaurant_id) then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'health_check') end, true, 30),
    ('Work permit expires', (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'work_permit'), true, 60),
    ('Hygiene minimum expires', case when app.law('health', p.restaurant_id) then (select ck.expires_on from ck where ck.person_id = p.id and ck.item = 'hygiene_minimum') end, true, 30),
    ('No night work or overtime until', case when app.sees_family(p.id) then p.no_nights_until end, false, 30)
  ) x(what, due, keep, ahead)
  where x.due is not null and x.due <= t.d + x.ahead and (x.keep or x.due >= t.d - 3) and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Cannot work yet: ' || app.starter_block(p.id), p.start_date, (p.start_date - t.d)::int
  from p cross join t
  where (p.end_date is null or p.end_date >= t.d) and app.starter_block(p.id) is not null
  union all
  select p.id, p.full_name, p.restaurant_id, 'No health certificate', null, null
  from p cross join t
  where app.law('health', p.restaurant_id) and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'health_check' and c.done_on is not null)
    and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff')
  union all
  select p.id, p.full_name, p.restaurant_id, 'No hygiene minimum', null, null
  from p cross join t
  where app.law('health', p.restaurant_id) and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota and not p.agency and (p.department_id is not null or exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role = 'staff'))
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'hygiene_minimum' and (c.done_on is not null or c.expires_on is not null))
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract has ended: extend it or set the last day', p.contract_end, (p.contract_end - t.d)::int
  from p cross join t
  where p.contract_type <> 'indefinite' and p.contract_end < t.d and p.end_date is null and not coalesce(p.agency, false)
  union all
  select p.id, p.full_name, p.restaurant_id, 'No safety at work training', null, null
  from p cross join t
  where app.law('safety', p.restaurant_id) and (p.end_date is null or p.end_date >= t.d) and (p.start_date is null or p.start_date <= t.d + 14)
    and not p.off_rota and not p.agency
    and not exists (select 1 from public.person_checks c where c.person_id = p.id and c.item = 'safety_training' and c.done_on is not null)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Leaver list not finished', p.end_date + 30, (p.end_date + 30 - t.d)::int
  from p cross join t
  where p.end_date between t.d - 30 and t.d + 14 and not p.agency
    and (select count(*) from public.person_checks c where c.person_id = p.id
           and c.item in ('croso_deregistered', 'final_pay', 'unused_leave_paid') and c.done_on is not null) < 3
  union all
  select p.id, p.full_name, p.restaurant_id, 'Fixed-term contract over 24 months', (p.start_date + interval '24 months')::date,
         ((p.start_date + interval '24 months')::date - t.d)::int
  from p cross join t
  where app.law('fixed', p.restaurant_id) and p.contract_type = 'fixed_term' and p.start_date is not null and p.contract_end > p.start_date + interval '24 months'
    and (p.end_date is null or p.end_date >= t.d)
  union all
  select p.id, p.full_name, p.restaurant_id, 'Under 18: ' || case c.item when 'parental_consent' then 'parent''s consent missing' else 'medical fitness missing' end,
         null, null
  from p cross join t cross join (values ('parental_consent'), ('medical_fitness')) c(item)
  where p.date_of_birth > t.d - interval '18 years' and (p.end_date is null or p.end_date >= t.d)
    and not exists (select 1 from public.person_checks k where k.person_id = p.id and k.item = c.item and k.done_on is not null)
  order by 6 nulls first, 2
$function$;
-- the times a swap is about, for the two people in it: every shift of that day moves
create function public.swap_times(reqs uuid[]) returns table (id uuid, times text) language sql stable security definer set search_path = public, pg_temp as $f$
  select r.id, string_agg(to_char(s.start_at, 'HH24:MI') || '–' || to_char(s.end_at, 'HH24:MI'), ' + ' order by s.start_at)
    from public.requests r join public.shifts s on s.person_id = r.person_id and s.restaurant_id = r.restaurant_id and s.kind = 'work' and s.work_date between r.start_date and r.end_date
   where r.id = any (reqs) and r.kind = 'swap' and r.status = 'pending' and app.me() in (r.person_id, r.swap_person_id) and app.week_out(s.restaurant_id, s.work_date)
   group by r.id
$f$;
revoke all on function public.swap_times(uuid[]) from public, anon;
grant execute on function public.swap_times(uuid[]) to authenticated;
-- the witness sees what was counted and the card difference, and is asked again when the count changes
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
      or greatest(abs(coalesce(old.cash_diff, 0)) - abs(coalesce(new.cash_diff, 0)), abs(coalesce(old.card_diff, 0)) - abs(coalesce(new.card_diff, 0))) > (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g)) then
    perform app.notify(ra.person_id, 'close_lowered', new.id::text || ':' || extract(epoch from now())::bigint, case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Figures lowered after the close' else 'Figures changed after the close' end,
        format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'en'), new.edit_reason),
        case when new.net_sales < old.net_sales or new.cash_counted < old.cash_counted then 'Cifre smanjene posle zatvaranja' else 'Cifre promenjene posle zatvaranja' end, format('%s, %s: %s (%s)', rn, to_char(new.business_date, 'DD.MM.YYYY'), app.money_text(old, new, 'sr'), new.edit_reason),
        '#/end?r=' || new.restaurant_id || '&d=' || new.business_date)
      from public.role_assignments ra where (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text in ('owner', 'ceo') and app.role_live(ra);
  end if;
  return null;
end $function$;
-- "no" means the figures are not confirmed, not "it was not me"
CREATE OR REPLACE FUNCTION public.answer_close_signoff(sid uuid, yes boolean, pin text DEFAULT NULL::text, note_text text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s record; rn text;
begin
  select * into s from public.close_signoffs where id = sid for update;
  if s is null or s.person_id is distinct from app.me() then
    raise exception 'This confirmation is not for you' using errcode = '42501';
  end if;
  if s.answer is not null then raise exception 'You already answered this' using errcode = '23514'; end if;
  if not yes and coalesce(trim(note_text), '') = '' then
    raise exception 'Say what is wrong' using errcode = '23514';
  end if;
  if yes is null then raise exception 'Answer yes or no' using errcode = '23514'; end if;
  if yes then perform app.need_own_pin(s.named_by); end if;
  if not app.check_my_pin(pin) then return false; end if;
  update public.close_signoffs set answer = case when yes then 'yes' else 'no' end, answered_at = now(),
         note = nullif(trim(note_text), '') where id = sid;
  update public.notifications set read_at = coalesce(read_at, now()) where kind = 'close_signoff' and ref = sid::text;
  if not yes then
    select name into rn from public.restaurants where id = s.restaurant_id;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct p.id, 'close_signoff_no', sid::text,
           'A close was not confirmed',
           format('%s, %s: %s did not confirm it (%s). %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s nije potvrdio/la (%s). %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id) and app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
    union
    select s.named_by, 'close_signoff_no', sid::text, 'A close was not confirmed',
           format('%s, %s: %s did not confirm it (%s). %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s nije potvrdio/la (%s). %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    where s.named_by is not null
    on conflict do nothing;
  end if;
  return true;
end $function$;
commit;
