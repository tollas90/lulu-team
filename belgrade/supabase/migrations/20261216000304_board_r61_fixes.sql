-- Five boards, round 61: deduction limits from full months only; second-job hours; own working days are HR's; notices about a close open that day.
-- No existing row is changed.
begin;
CREATE OR REPLACE FUNCTION app.guard_people()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.email is not null and not (app.can(new.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can add an email address' using errcode = '42501';
    end if;
    new.user_id := null;
    return new;
  end if;
  if old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and not app.is_owner()
     and app.person_rank(old.id) >= app.my_rank(old.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501';
  end if;
  if old.id = app.me() and not app.is_owner()
     and row(new.restaurant_id, new.department_id, new.full_name, new.employment_type, new.start_date, new.end_date,
             new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth, new.no_nights_until, new.job_title)
         is distinct from
         row(old.restaurant_id, old.department_id, old.full_name, old.employment_type, old.start_date, old.end_date,
             old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth, old.no_nights_until, old.job_title)
     or (old.id = app.me() and not app.is_owner() and new.work_days is distinct from old.work_days) then
    raise exception 'You can change only your contact details on your own record. HR changes the rest' using errcode = '42501';
  end if;
  if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) and old.id <> coalesce(app.me(), '00000000-0000-0000-0000-000000000000'::uuid)
     and row(new.start_date, new.end_date, new.annual_leave_days, new.contract_type, new.contract_end, new.probation_end, new.date_of_birth,
             new.no_nights_until, new.employment_type, new.work_days)
         is distinct from
         row(old.start_date, old.end_date, old.annual_leave_days, old.contract_type, old.contract_end, old.probation_end, old.date_of_birth,
             old.no_nights_until, old.employment_type, old.work_days) then
    raise exception 'Start date, last day, leave days, contract, date of birth and working days are changed by HR' using errcode = '42501';
  end if;
  if new.email is distinct from old.email then
    if not (app.can(old.restaurant_id, 'hr_records', 2) or app.is_owner()) then
      raise exception 'Only HR can change an email address' using errcode = '42501';
    end if;
    if old.user_id is not null and old.id <> app.me() then
      raise exception 'This person already signs in. Their email cannot be changed here' using errcode = '42501';
    end if;
  end if;
  new.user_id := old.user_id;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION app.notify_closed_day(c daily_closes, what text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who text := coalesce((select full_name from public.people where id = app.me()), 'System'); d text := to_char(c.business_date, 'DD.MM.YYYY');
begin
  select name into rn from public.restaurants where id = c.restaurant_id;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'closed_day', c.id::text || ':' || what || ':' || extract(epoch from clock_timestamp())::bigint,
         case when what = 'undo' then 'Closed all day undone' else 'Closed all day' end,
         format(case when what = 'undo' then '%s: %s removed "closed all day" for %s.' else '%s: %s marked %s as closed all day.' end, rn, who, d),
         case when what = 'undo' then 'Poništeno "zatvoreno ceo dan"' else 'Zatvoreno ceo dan' end,
         format(case when what = 'undo' then '%s: %s je poništio/la "zatvoreno ceo dan" za %s.' else '%s: %s je označio/la da je %s bilo zatvoreno ceo dan.' end, rn, who, d),
         '#/end?r=' || c.restaurant_id || '&d=' || c.business_date
    from public.role_assignments ra
   where (ra.restaurant_id is null or ra.restaurant_id = c.restaurant_id) and ra.role::text = 'owner' and app.role_live(ra) and ra.person_id is distinct from app.me()
  on conflict do nothing;
end $function$;
CREATE OR REPLACE FUNCTION app.escalate_signoffs()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s record; rn text;
begin
  for s in select * from public.close_signoffs where answer is null and escalated_at is null and asked_at < now() - interval '48 hours' loop
    select name into rn from public.restaurants where id = s.restaurant_id;
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct p.id, 'close_signoff_late', s.id::text, 'A close is still not confirmed',
           format('%s, %s: %s has not confirmed being the %s after 2 days.', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en')),
           'Zatvaranje dana još nije potvrđeno',
           format('%s, %s: %s posle 2 dana nije potvrdio/la da je %s.', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr')),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
      and (ra.role in ('owner', 'area_manager') and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id));
    update public.close_signoffs set escalated_at = now() where id = s.id;
  end loop;
end $function$;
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
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    from public.people p join public.role_assignments ra on ra.person_id = p.id
    where ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id) and app.role_live(ra) and (p.end_date is null or p.end_date >= current_date)
    union
    select s.named_by, 'close_signoff_no', sid::text, 'A close was not confirmed',
           format('%s, %s: %s says they were not the %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'en'), trim(note_text)),
           'Zatvaranje dana nije potvrđeno',
           format('%s, %s: %s kaže da nije bio/la %s. %s', rn, to_char(s.business_date, 'DD.MM.YYYY'),
                  (select full_name from public.people where id = s.person_id), app.signoff_role(s.role, 'sr'), trim(note_text)),
           '#/end?r=' || s.restaurant_id || '&d=' || s.business_date
    where s.named_by is not null
    on conflict do nothing;
  end if;
  return true;
end $function$;
CREATE OR REPLACE FUNCTION app.check_deduction_limits(p_person uuid, rid uuid, p_kind text, p_amount numeric, p_inst numeric, p_eff date, p_excl uuid, p_numbers boolean)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare pay numeric; hr numeric; mg numeric; avg3 numeric; per_month numeric; months int; worst numeric; m0 date := date_trunc('month', p_eff)::date;
begin
  if p_kind not in ('advance', 'loan', 'deduction') then return; end if;
  select x.monthly_gross, x.hourly_rate into mg, hr from app.rate_on(p_person, p_eff) x;
  -- hourly staff: their average pay of the last 3 full months (confirmed hours x rate). Only months they worked in, and not the
  -- month their hours start in the app (round 61: one month was divided by three). Else a month by their contract.
  if mg is null and hr is not null then
    select sum(h.hours) * hr / nullif(count(distinct date_trunc('month', h.work_date)), 0) into avg3 from public.hours_detail h
     where h.person_id = p_person and h.confirmed_by is not null
       and h.work_date >= (date_trunc('month', p_eff) - interval '3 months')::date and h.work_date < date_trunc('month', p_eff)::date
       and date_trunc('month', h.work_date) > (select min(f.work_date) from public.hours_detail f where f.person_id = p_person and f.confirmed_by is not null) - 7;
  end if;
  pay := coalesce(mg, nullif(avg3, 0), hr * coalesce((app.rules(rid) ->> 'salaried_month_hours')::numeric, 173.33)
    * coalesce((select least(week_hours, 40) / 40 from public.people where id = p_person), 1));
  if pay is null then raise exception 'Set a pay rate first: deductions are checked against monthly pay' using errcode = '23514'; end if;
  per_month := least(p_amount, coalesce(p_inst, p_amount));
  months := greatest(1, ceil(p_amount / per_month)::int);
  if p_kind = 'deduction' and app.law('disc20', rid) and (per_month > pay * 0.2 or months > 3) then
    if p_numbers then
      raise exception 'A disciplinary deduction is at most 20%% of base pay (% RSD a month) for up to 3 months', round(pay * 0.2) using errcode = '23514';
    end if;
    raise exception 'A disciplinary deduction is at most 20%% of base pay for up to 3 months' using errcode = '23514';
  end if;
  select max(per_month + coalesce((
           select sum(least(c.amount, coalesce(c.monthly_installment, c.amount))) from public.pay_changes c
            where c.person_id = p_person and c.id is distinct from p_excl and c.status in ('pending', 'approved')
              and c.kind in ('advance', 'loan', 'deduction', 'fine')
              and date_trunc('month', c.effective_date) <= m
              and date_trunc('month', c.effective_date) + (ceil(c.amount / coalesce(c.monthly_installment, c.amount)) * interval '1 month') > m), 0))
    into worst
    from generate_series(m0, m0 + ((months - 1) * interval '1 month'), interval '1 month') m;
  -- a third of net pay; net is about 70% of gross after the employee's contributions and tax
  if worst > pay * 0.7 / 3 and app.law('third', rid) then
    if p_numbers then
      raise exception 'Deductions would be % RSD a month; the limit is a third of net pay, about % RSD. Spread it over more months',
        round(worst), round(pay * 0.7 / 3) using errcode = '23514';
    end if;
    raise exception 'The deductions are over the limit of a third of net pay. Spread them over more months' using errcode = '23514';
  end if;
end $function$;
create or replace function app.guard_part_time_hours() returns trigger language plpgsql set search_path to 'public', 'pg_temp' as $function$
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' then return new; end if;
  if new.contract_type in ('part_time', 'supplementary') and coalesce(new.week_hours, 40) >= 40
     and (tg_op = 'INSERT' or old.contract_type is distinct from new.contract_type or old.week_hours is distinct from new.week_hours) then
    if new.contract_type = 'supplementary' then
      raise exception 'A second job needs its hours a week: at most a third of full time, about 13 (Art. 202)' using errcode = '23514';
    end if;
    raise exception 'A part-time contract needs its hours a week, under 40' using errcode = '23514';
  end if;
  return new;
end $function$;
commit;
