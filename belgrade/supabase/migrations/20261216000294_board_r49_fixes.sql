-- Board round 49 (23 Dec).
-- 1 A shift given back (leave cancelled, last day moved, lent again) is never lost: it stays "to cover" when the person already works
--   elsewhere at that time. Who gets shifts back in a published week is told, and so are the borrowing managers.
-- 2 A day someone simply did not come can be recorded as unpaid without a leave decision that says they asked for it. A decision on an
--   absence the employer entered no longer says the person asked on that date.
-- No existing row is changed by this migration itself.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000294'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000294 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- 1 -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.cover_back(pid uuid, d1 date, d2 date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare o public.open_shifts; n int := 0; told int := 0; first_at timestamp; rn text;
begin
  perform set_config('app.quiet', 'on', true);
  for o in select * from public.open_shifts x where x.from_person = pid and x.filled_at is null and x.reason is distinct from 'no_show' and app.works_on(pid, x.restaurant_id, x.work_date)
             and x.work_date between d1 and d2 and not app.week_locked(x.restaurant_id, x.work_date)
             and not exists (select 1 from public.requests q where q.person_id = pid and q.status = 'approved' and q.kind <> 'swap' and x.work_date between q.start_date and q.end_date) order by x.start_at for update loop
    begin
      -- already on that very shift here: nothing to add. Busy with another one: it still needs cover
      if not exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.restaurant_id = o.restaurant_id and s.start_at <= o.start_at and s.end_at >= o.end_at) then
        if exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then continue; end if;
        insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title)
        values (o.restaurant_id, pid, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title);
      end if;
      update public.open_shifts set filled_by = pid, filled_at = now(), from_person = null where id = o.id;
      n := n + 1;
      if o.start_at > now() at time zone 'Europe/Belgrade' and exists (select 1 from public.rota_weeks w where w.restaurant_id = o.restaurant_id
           and w.week_start = o.work_date - (extract(isodow from o.work_date)::int - 1) and w.status <> 'draft') then
        told := told + 1;
        if first_at is null then first_at := o.start_at; select name into rn from public.restaurants where id = o.restaurant_id; end if;
      end if;
    exception when others then null;  -- stays to cover
    end;
  end loop;
  perform set_config('app.quiet', 'off', true);
  if told > 0 then
    perform app.notify(pid, 'shift', 'back:' || first_at::date::text, 'You are on the rota again',
      format('%s, %s, %s.', trim(trailing '.' from app.day_en(first_at::date)), to_char(first_at, 'HH24:MI'), rn) || case when told > 1 then format(' More shifts given back: %s.', told - 1) else '' end,
      'Ponovo si u rasporedu',
      format('%s, %s, %s.', trim(trailing '.' from app.day_sr0(first_at::date)), to_char(first_at, 'HH24:MI'), rn) || case when told > 1 then format(' Još vraćenih smena: %s.', told - 1) else '' end,
      '#/team?w=' || (first_at::date - (extract(isodow from first_at)::int - 1))::text || '&d=' || first_at::date::text);
  end if;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION app.loan_gives_back()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare d1 date; d2 date; n int; nm text; rn text;
begin
  if new.role <> 'staff' or new.restaurant_id is null then return null; end if;
  select min(o.work_date), max(o.work_date) into d1, d2 from public.open_shifts o
   where o.from_person = new.person_id and o.restaurant_id = new.restaurant_id and o.reason in ('loan', 'moved') and o.filled_at is null
     and o.start_at > now() at time zone 'Europe/Belgrade' and app.works_on(new.person_id, new.restaurant_id, o.work_date);
  if d1 is null then return null; end if;
  n := app.cover_back(new.person_id, d1, d2);
  if n > 0 then
    select full_name into nm from public.people where id = new.person_id;
    select name into rn from public.restaurants where id = new.restaurant_id;
    perform app.notify(x.person_id, 'borrow_answer', 'ended:' || new.id::text, 'Back on the rota',
        format('%s works at %s again. Shifts given back: %s, from %s', nm, rn, n, app.day_en(d1)),
        'Ponovo u rasporedu', format('%s ponovo radi u restoranu %s. Vraćene smene: %s, od %s', nm, rn, n, app.day_sr(d1)),
        '#/rota?r=' || new.restaurant_id || '&w=' || (d1 - (extract(isodow from d1)::int - 1)))
      from (select distinct ra.person_id from public.role_assignments ra
             where ra.restaurant_id = new.restaurant_id and ra.role::text in ('gm', 'manager') and app.role_live(ra)) x;
  end if;
  return null;
end $function$;

-- 2 -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.leave_letter_data_core(req uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  q record; p record; co record; ap text; rname text; yr int; d int; per jsonb := '{}'; total int := 0;
  ent numeric; big_before boolean; part text; back date; carry numeric; used_before numeric; h1 int; from_prev int := 0; d_old int; d_new int; fp2 int; split jsonb := '{}';
begin
  select * into q from public.requests where id = req;
  if q is null or q.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') or q.status <> 'approved' then return null; end if;
  -- they did not come and asked for nothing: unpaid, but no decision that grants leave
  if q.kind = 'unpaid_leave' and q.reason = 'Did not come to work' and coalesce(q.decided_at, q.created_at) = q.created_at then return null; end if;
  select * into p from public.people where id = q.person_id;
  select c.* into co from public.companies c
   where c.id = coalesce(p.employer_id, (select r.company_id from public.restaurants r where r.id = q.restaurant_id));
  select full_name into ap from public.people where id = q.decided_by;
  select name into rname from public.restaurants where id = q.restaurant_id;
  -- fresh board B: paid leave (Art. 77) and unpaid leave (Art. 78) get the same written decision
  if q.kind in ('paid_leave', 'unpaid_leave') then
    select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
     where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
       and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                       where r.id = q.restaurant_id and ph.day = g::date);
    return jsonb_build_object(
      'kind', q.kind, 'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
      'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                   'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
      'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
      'asked_on', case when q.decided_at > q.created_at then (q.created_at at time zone 'Europe/Belgrade')::date end,   -- empty: the employer entered it
      'start', q.start_date, 'end', q.end_date, 'back', back,
      'days', case when q.kind = 'paid_leave' then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.start_date)::int)
                   + case when extract(year from q.end_date) > extract(year from q.start_date) then app.annual_leave_days(q.person_id, q.start_date, q.end_date, extract(year from q.end_date)::int) else 0 end
                   else (q.end_date - q.start_date + 1) end,
      'reason', nullif(trim(coalesce(q.reason, '')), ''), 'year', extract(year from q.start_date)::int, 'wording', 1);
  end if;
  yr := extract(year from q.start_date)::int;
  for d in select generate_series(extract(year from q.start_date)::int, extract(year from q.end_date)::int) loop
    total := total + app.annual_leave_days(q.person_id, q.start_date, q.end_date, d);
    if app.annual_leave_days(q.person_id, q.start_date, q.end_date, d) > 0 then
      per := per || jsonb_build_object(d::text, app.annual_leave_days(q.person_id, q.start_date, q.end_date, d));
    end if;
  end loop;
  if not per ? yr::text and per ? (yr + 1)::text then yr := yr + 1; end if;   -- only free days before New Year
  -- Days carried over from last year are used first, up to 30 June (Art. 73): label them with last year.
  carry := coalesce(app.carry_in(q.person_id, yr), 0);
  if carry > 0 and q.start_date <= app.carry_until(q.person_id, yr) then
    select coalesce(sum(app.annual_leave_days(x.person_id, x.start_date, least(x.end_date, app.carry_until(q.person_id, yr)), yr)), 0) into used_before
      from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
       and x.id <> q.id and x.start_date < q.start_date and x.start_date >= make_date(yr, 1, 1);
    h1 := app.annual_leave_days(q.person_id, q.start_date, least(q.end_date, app.carry_until(q.person_id, yr)), yr);
    from_prev := least(greatest(carry - used_before, 0), h1)::int;
  end if;
  ent := app.leave_entitlement(q.person_id, yr);
  -- "Prvi deo" = the first block of at least 10 working days in the year (Art. 73); later leave is "drugi deo".
  select exists (select 1 from public.requests x where x.person_id = q.person_id and x.kind = 'annual_leave' and x.status = 'approved'
                   and x.id <> q.id and x.start_date < q.start_date and extract(year from x.start_date) = yr
                   and app.annual_leave_days(x.person_id, x.start_date, x.end_date, yr) >= 10) into big_before;
  part := case when total >= ent and not big_before then 'whole'
               when big_before then 'second'
               when total >= 10 then 'first'
               else null end;
  if per ? yr::text and per ? (yr + 1)::text then
    d_new := (per ->> (yr + 1)::text)::int;
    fp2 := least(greatest(coalesce(app.carry_in(q.person_id, yr + 1), 0), 0), d_new)::int;   -- January uses last year's days first (Art. 73)
    d_old := (per ->> yr::text)::int + fp2; d_new := d_new - fp2;
    if d_new > 0 then
      part := null;
      split := jsonb_build_object('two_years', jsonb_build_object('days', d_old, 'next_days', d_new, 'next_entitlement', app.leave_entitlement(q.person_id, yr + 1)));
    end if;
  end if;
  select min(g::date) into back from generate_series(q.end_date + 1, q.end_date + 21, interval '1 day') g
   where extract(isodow from g)::smallint = any (coalesce(p.work_days, '{1,2,3,4,5}'::smallint[]))
     and not exists (select 1 from public.public_holidays ph join public.restaurants r on r.country = ph.country
                     where r.id = q.restaurant_id and ph.day = g::date);
  return jsonb_build_object(
    'person', p.full_name, 'job_title', p.job_title, 'restaurant', rname,
    'company', case when co.id is null then null else jsonb_build_object('name', co.name, 'address', co.address, 'pib', co.pib, 'mb', co.mb,
                 'signatory_name', co.signatory_name, 'signatory_title', co.signatory_title, 'court_city', co.court_city) end,
    'approved_by', ap, 'approved_on', (coalesce(q.decided_at, now()) at time zone 'Europe/Belgrade')::date,
    'start', q.start_date, 'end', q.end_date, 'back', back, 'days', total, 'per_year', per,
    'from_last_year', from_prev, 'year', yr, 'entitlement', ent, 'part', part, 'wording', 1) || split;
end $function$;

CREATE OR REPLACE FUNCTION app.leave_letter_sync()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare cur record; live boolean; dat jsonb; v int; cid uuid;
begin
  if new.kind not in ('annual_leave', 'paid_leave', 'unpaid_leave') then return null; end if;
  select * into cur from public.leave_letters where request_id = new.id and voided_at is null;
  live := found;
  if live and (new.status <> 'approved' or new.start_date::text <> cur.data ->> 'start'
                             or new.end_date::text <> cur.data ->> 'end') then
    update public.leave_letters set voided_at = now(),
           void_reason = case when new.status <> 'approved' then 'Leave ' || new.status else 'Dates corrected' end
     where id = cur.id;
    live := false;
  end if;
  if new.status = 'approved' and not live then
    dat := app.leave_letter_data(new.id);
    if dat is null then
      if tg_op = 'INSERT' and new.reason = 'Did not come to work' then
        perform app.notify(new.person_id, 'leave_letter', new.id::text || ':absent', 'Absence without pay recorded',
          format('Did not come to work, from %s to %s. If this is wrong, tell your manager or HR.', to_char(new.start_date, 'DD.MM.YYYY'), to_char(new.end_date, 'DD.MM.YYYY')),
          'Upisan je izostanak bez plate',
          format('Nedolazak na posao, od %s do %s. Ako nije tačno, javi menadžeru ili HR-u.', to_char(new.start_date, 'DD.MM.YYYY.'), to_char(new.end_date, 'DD.MM.YYYY.')), '#/leave');
      end if;
      return null;
    end if;
    select coalesce(max(version), 0) + 1 into v from public.leave_letters where request_id = new.id;
    select coalesce(p.employer_id, r.company_id) into cid from public.people p join public.restaurants r on r.id = new.restaurant_id where p.id = new.person_id;
    insert into public.leave_letters (request_id, version, person_id, restaurant_id, company_id, number, data, fingerprint)
    values (new.id, v, new.person_id, new.restaurant_id, cid,
            upper(left(new.id::text, 8)) || case when v > 1 then '/' || v else '' end,
            dat, encode(digest(dat::text, 'sha256'), 'hex'));
    -- entered already approved: no approval notice goes out, so say the decision is ready
    if tg_op = 'INSERT' then
      perform app.notify(new.person_id, 'leave_letter', new.id::text || ':letter:' || v, 'Your leave decision is ready',
        'Open it and confirm you received it.', 'Rešenje o odsustvu je spremno', 'Otvori ga i potvrdi prijem.', '#/letter?id=' || new.id);
    end if;
  end if;
  return null;
end $function$;

commit;
