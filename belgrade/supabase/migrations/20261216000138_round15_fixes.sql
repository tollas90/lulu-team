-- Round 15 fixes (panel of 300, 17 Dec).
-- A No request runs past the last day, also through "correct" (it used to skip the check). Only the last-day change
--   itself may leave an older request as it is; shortening one is always fine.
-- B Last day: the closed-month check also looks at the restaurants the person worked at from that day on (after a move).
-- C Putting back leave cut by an earlier last day checks the leave balance first; what does not fit stays cut and is
--   counted as "not put back". The person's notice no longer counts a request twice (back, then cut again).
-- D last_day_preview shows the result after the put-back: what comes back, what is cut again, what is cancelled.
-- E Head office: a payslip (pay month), a pay rate (from date) and a pay item for a restaurant month go in after a move;
--   an absence may not run into the head office period. The pay item rules accept the restaurant the person worked at
--   on that date.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000138'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000138 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- A ---------------------------------------------------------------------------------------------------------
create or replace function app.guard_requests_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare e date;
begin
  if new.kind = 'swap' or new.status not in ('approved', 'pending') or current_setting('app.leaving', true) = 'on' then return new; end if;
  select end_date into e from public.people where id = new.person_id;
  if e is null or new.end_date <= e then return new; end if;
  -- an older request that already ran past it may be shortened or left alone, never lengthened or brought back
  if tg_op = 'UPDATE' and old.status in ('approved', 'pending') and old.kind = new.kind and new.end_date <= old.end_date then return new; end if;
  raise exception 'Their last day is %. Leave and absences end by then', to_char(e, 'DD.MM.YYYY') using errcode = '23514';
end $$;

-- B ---------------------------------------------------------------------------------------------------------
create or replace function app.last_day_needs(pid uuid, o date, n date)
returns table (closed date, maternity boolean, sick_note boolean)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  with d as (select least(coalesce(o, n), coalesce(n, o)) as d0)
  select (select min(c.month) from public.payroll_closes c, d
           where d.d0 is not null and c.month >= date_trunc('month', d.d0)::date
             and c.restaurant_id in (select p.restaurant_id from public.people p where p.id = pid
                                     union select app.home_on(pid, d.d0)
                                     union select h.restaurant_id from public.person_homes h
                                            where h.person_id = pid and (h.valid_to is null or h.valid_to >= d.d0)
                                     union select r.restaurant_id from public.requests r where r.person_id = pid and r.end_date >= d.d0)),
         exists (select 1 from public.requests r, d where r.person_id = pid and r.kind = 'maternity' and d.d0 is not null
                   and ((r.status = 'approved' and r.end_date > d.d0)
                        or r.id in (select c.request_id from app.last_day_cuts c where c.person_id = pid))),
         exists (select 1 from public.requests r, d where r.person_id = pid and r.kind = 'sick' and coalesce(r.doctor_note, false) and d.d0 is not null
                   and ((r.status = 'approved' and r.end_date > d.d0)
                        or r.id in (select c.request_id from app.last_day_cuts c where c.person_id = pid)))
$$;
revoke all on function app.last_day_needs(uuid, date, date) from public, anon, authenticated;

-- C ---------------------------------------------------------------------------------------------------------
-- which cut requests can come back: unchanged since the cut and nothing else booked on those days
create or replace function app.last_day_restorable(pid uuid)
returns table (request_id uuid, kind text, start_date date, old_end date, old_status text, old_note text)
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select q.id, q.kind, q.start_date, c.old_end, c.old_status, c.old_note
    from app.last_day_cuts c join public.requests q on q.id = c.request_id
   where c.person_id = pid and q.end_date = c.new_end and q.status = c.new_status
     and not exists (select 1 from public.requests o where o.person_id = q.person_id and o.id <> q.id and o.kind <> 'swap'
                       and o.status in ('approved', 'pending')
                       and o.id not in (select c2.request_id from app.last_day_cuts c2 where c2.person_id = pid)
                       and o.start_date <= c.old_end
                       and o.end_date >= case when c.new_status = 'cancelled' then q.start_date else c.new_end + 1 end)
   order by q.start_date
$$;
revoke all on function app.last_day_restorable(uuid) from public, anon, authenticated;

create or replace function app.cut_leave_at_last_day() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare back int := 0; kept int := 0; cut int := 0; gone int := 0; sickmat int := 0; again int := 0; nm text;
        why text := nullif(current_setting('app.last_day_reason', true), ''); txt_en text; txt_sr text;
        x record; ids uuid[] := '{}';
begin
  if new.end_date is not distinct from old.end_date then return new; end if;
  perform set_config('app.correcting', 'on', true);
  perform set_config('app.leaving', 'on', true);
  -- 1 put back what an earlier last day cut: one by one, annual leave only if the balance allows (round 15)
  for x in select * from app.last_day_restorable(new.id) loop
    begin
      update public.requests set end_date = x.old_end, status = x.old_status, note = x.old_note where id = x.request_id;
      if x.kind = 'annual_leave' and x.old_status in ('approved', 'pending') and (new.end_date is null or x.start_date <= new.end_date) then
        perform app.check_annual_leave(x.request_id, new.id, x.start_date, least(x.old_end, coalesce(new.end_date, x.old_end)));
      end if;
      ids := ids || x.request_id;
    exception when others then
      null;  -- stays as it is: counted below as not put back
    end;
  end loop;
  back := coalesce(array_length(ids, 1), 0);
  select count(*) - back into kept from app.last_day_cuts where person_id = new.id;
  delete from app.last_day_cuts where person_id = new.id;
  -- 2 cut or cancel what runs past the new last day, and remember it
  if new.end_date is not null then
    select count(*) filter (where h.status = 'approved' and h.kind in ('sick', 'maternity')),
           count(*) filter (where h.action = 'cut'), count(*) filter (where h.action = 'cancel'),
           count(*) filter (where h.request_id = any (ids))
      into sickmat, cut, gone, again from app.last_day_hits(new.id, new.end_date) h;
    insert into app.last_day_cuts (person_id, request_id, old_end, old_status, old_note, new_end, new_status)
    select new.id, r.id, r.end_date, r.status, r.note,
           case when r.start_date > new.end_date then r.end_date else new.end_date end,
           case when r.start_date > new.end_date then 'cancelled' else r.status end
      from public.requests r join app.last_day_hits(new.id, new.end_date) h on h.request_id = r.id;
    update public.requests set end_date = new.end_date,
           note = left(concat_ws(' · ', nullif(note, ''), 'Ends with the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
     where id in (select request_id from app.last_day_cuts where person_id = new.id and new_status <> 'cancelled');
    update public.requests set status = 'cancelled',
           note = left(concat_ws(' · ', nullif(note, ''), 'Cancelled: after the last day ' || to_char(new.end_date, 'DD.MM.YYYY')), 500)
     where id in (select request_id from app.last_day_cuts where person_id = new.id and new_status = 'cancelled');
  end if;
  back := back - again;  -- put back and cut again at the new date: counted once, as cut
  perform set_config('app.leaving', 'off', true);
  perform set_config('app.correcting', 'off', true);
  insert into public.audit_log (actor, table_name, row_id, action, old_row, new_row)
  values (app.me(), 'people', new.id::text, 'LAST DAY', jsonb_build_object('end_date', old.end_date),
          jsonb_build_object('end_date', new.end_date, 'reason', why, 'cut', cut, 'cancelled', gone, 'put_back', back, 'not_put_back', kept));
  if cut + gone + back + kept = 0 then return new; end if;
  select full_name into nm from public.people where id = app.me();
  txt_en := case when new.end_date is null then 'Your last day was removed.' else 'Your last day is ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s leave or absence request(s) after it were shortened or cancelled.', cut + gone) else '' end
         || case when back > 0 then format(' %s earlier one(s) are back as they were.', back) else '' end
         || case when kept > 0 then format(' %s could not come back (other leave is booked on those days, or not enough leave is left): ask your manager.', kept) else '' end;
  txt_sr := case when new.end_date is null then 'Vaš poslednji dan je uklonjen.' else 'Vaš poslednji dan je ' || to_char(new.end_date, 'DD.MM.YYYY') || '.' end
         || case when cut + gone > 0 then format(' %s zahtev(a) za odsustvo posle njega je skraćeno ili otkazano.', cut + gone) else '' end
         || case when back > 0 then format(' %s ranijih je vraćeno kako je bilo.', back) else '' end
         || case when kept > 0 then format(' %s nije moglo da se vrati (u te dane je upisano drugo odsustvo, ili nema dovoljno dana odmora): pitajte menadžera.', kept) else '' end;
  if new.id <> app.me() then
    perform app.notify(new.id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from clock_timestamp())::bigint,
      'Your last day and your leave', txt_en, 'Vaš poslednji dan i odsustva', txt_sr, '#/me');
  end if;
  if sickmat > 0 or back > 0 or kept > 0 then
    insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
    select distinct ra.person_id, 'absence_corrected', new.id::text || ':last:' || coalesce(new.end_date::text, 'none') || ':' || extract(epoch from clock_timestamp())::bigint,
           'Last day changed during an absence',
           format('%s changed the last day of %s to %s. %s absence(s) cut or cancelled, %s put back, %s not put back (other leave booked or not enough leave left).%s', coalesce(nm, 'Someone'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'none'), cut + gone, back, kept, coalesce(' Reason: ' || why, '')),
           'Poslednji dan promenjen tokom odsustva',
           format('%s je promenio/la poslednji dan za %s na %s. Skraćeno ili otkazano: %s, vraćeno: %s, nije vraćeno: %s.%s', coalesce(nm, 'Neko'), new.full_name,
                  coalesce(to_char(new.end_date, 'DD.MM.YYYY'), 'nema'), cut + gone, back, kept, coalesce(' Razlog: ' || why, '')),
           '#/person?id=' || new.id
      from public.role_assignments ra
     where ra.restaurant_id is null and ra.role::text = 'group_hr'
       and (ra.valid_until is null or ra.valid_until >= current_date) and ra.person_id <> new.id
    on conflict do nothing;
  end if;
  return new;
end $$;

-- D ---------------------------------------------------------------------------------------------------------
-- the preview works on the state after the put-back: 'back' = comes back as it was, 'cut' / 'cancel' as before
create or replace function public.last_day_preview(pid uuid, d date)
returns table (kind text, start_date date, end_date date, status text, action text, needs_reason boolean, hr_only boolean)
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare p public.people;
begin
  select * into p from public.people where id = pid;
  if p.id is null or not (app.is_group_hr() or app.can(p.restaurant_id, 'hr_records', 2)) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return query
    with v as (
      select r.id, r.kind, r.start_date, coalesce(b.old_end, r.end_date) as end_date, coalesce(b.old_status, r.status) as status,
             coalesce(r.doctor_note, false) as dn, b.request_id is not null as restored
        from public.requests r left join app.last_day_restorable(pid) b on b.request_id = r.id
       where r.person_id = pid and r.kind <> 'swap')
    select v.kind, v.start_date, v.end_date, v.status,
           case when d is null or v.end_date <= d then 'back' when v.start_date > d then 'cancel' else 'cut' end,
           (d is not null and v.end_date > d and v.status = 'approved' and (v.kind = 'maternity' or (v.kind = 'sick' and v.dn))),
           (d is not null and v.end_date > d and v.status = 'approved' and v.kind = 'maternity')
      from v
     where v.status in ('approved', 'pending') and ((d is not null and v.end_date > d) or v.restored)
     order by v.start_date;
end $$;
revoke all on function public.last_day_preview(uuid, date) from public, anon;
grant execute on function public.last_day_preview(uuid, date) to authenticated;

-- E ---------------------------------------------------------------------------------------------------------
create or replace function app.guard_head_office() returns trigger
    language plpgsql security definer
    set search_path to 'public', 'pg_temp'
    as $$
declare
  j jsonb := to_jsonb(new);
  o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  rid uuid := nullif(j ->> 'restaurant_id', '')::uuid;
  pid uuid := nullif(j ->> 'person_id', '')::uuid;
  d date := coalesce(nullif(j ->> 'work_date', ''), nullif(j ->> 'start_date', ''), nullif(j ->> 'effective_date', ''),
                     nullif(j ->> 'effective_from', ''), nullif(j ->> 'pay_month', ''), nullif(j ->> 'week_start', ''))::date;
  e date := case when tg_table_name = 'requests' then nullif(j ->> 'end_date', '')::date end;
begin
  if tg_op = 'UPDATE' and (j ->> 'restaurant_id') is not distinct from (o ->> 'restaurant_id')
     and (j ->> 'person_id') is not distinct from (o ->> 'person_id')
     and (e is null or e <= nullif(o ->> 'end_date', '')::date) then
    return new;
  end if;
  -- a row dated before a move to head office belongs to where they worked that day; an absence may not run into it
  if (rid is not null and app.is_head_office(rid))
     or (pid is not null and case when d is not null then app.is_head_office(app.home_on(pid, d)) else app.at_head_office(pid) end)
     or (pid is not null and e is not null and (j ->> 'status') in ('approved', 'pending') and app.is_head_office(app.home_on(pid, e))) then
    raise exception 'Head office is not a restaurant: no clock-ins, rota, hours, pay, contracts, leave or HR files there' using errcode = '23514';
  end if;
  return new;
end $$;

alter policy manager_request on public.pay_changes with check (
  ((restaurant_id = any ((select app.can_ids('hours'::text, 2))::uuid[])) or (restaurant_id = any ((select app.can_ids('payroll'::text, 1))::uuid[])))
  and (app.works_at(person_id, restaurant_id) or app.home_on(person_id, effective_date) = restaurant_id)
  and requested_by = app.me() and status = 'pending' and decided_by is null);
alter policy hr_decide on public.pay_changes with check (
  app.is_group_hr() and (app.works_at(person_id, restaurant_id) or app.home_on(person_id, effective_date) = restaurant_id)
  and requested_by <> app.me() and person_id <> app.me() and decided_by = app.me());

create or replace function public.app_min_version() returns int language sql immutable as $$ select 53 $$;
grant execute on function public.app_min_version() to anon, authenticated;

commit;
