-- Round 76: a start date cannot be moved past hours or approved days off already recorded; a closed payroll it changes is for group HR.
begin;
-- a start date moved past worked days took a closed month's pay back in silence (round 76)
create function app.guard_start_date() returns trigger language plpgsql security definer set search_path = public, pg_temp as $f$
declare h record; c date;
begin
  if auth.uid() is null or current_setting('app.linking', true) = 'on' or new.start_date is null
     or new.start_date <= coalesce(old.start_date, '-infinity'::date) then return new; end if;
  select sum(z.hours) as n, min(z.work_date) as since into h from public.hours_detail z where z.person_id = new.id and z.work_date < new.start_date and z.hours > 0;
  if h.n > 0 then
    raise exception '% h are recorded before this day, from %. Choose an earlier start date, or correct the hours first', round(h.n, 2), to_char(h.since, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  select min(r.start_date) into c from public.requests r where r.person_id = new.id and r.status = 'approved' and r.start_date < new.start_date;
  if c is not null then
    raise exception 'Approved days off are recorded before this day, from %. Choose an earlier start date, or cancel them first', to_char(c, 'DD.MM.YYYY') using errcode = '23514';
  end if;
  select min(p.month) into c from public.payroll_closes p where p.month >= date_trunc('month', coalesce(old.start_date, new.start_date))::date and p.month < new.start_date
     and p.restaurant_id in (select old.restaurant_id union select x.restaurant_id from public.person_homes x where x.person_id = new.id);
  if c is not null and not app.is_group_hr() then
    raise exception 'Payroll for % is closed and this start date changes it. Group HR changes it', to_char(c, 'MM.YYYY') using errcode = '42501';
  end if;
  return new;
end $f$;
revoke all on function app.guard_start_date() from public, anon, authenticated;
create trigger guard_start_date before update of start_date on public.people for each row execute function app.guard_start_date();
commit;
