-- Fresh board round 3, package Q (21 Dec): privacy.
-- Q1 Rota publish warnings (they name colleagues who are sick or on maternity leave) are not readable from the table;
--    managers and HR read them through raspored().
-- Q2 Owners who are not group HR no longer read health rows (health certificate, hygiene minimum, medical fitness,
--    parental consent) nor change-log rows of sickness and health checks.
-- Q3 (decision 6) Giving group HR needs a reason; every owner and group HR is told at once.
-- Q4 The sickness-correction notice to group HR names no health detail.
-- Q5 Someone lent to a restaurant with clock-in photos confirms its photo notice once (photo_notices).
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000157'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000157 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;


-- Q1
do $$ declare cols text; begin
  select string_agg(quote_ident(column_name), ', ') into cols from information_schema.columns
   where table_schema = 'public' and table_name = 'rota_weeks' and column_name <> 'publish_warnings';
  execute 'revoke select on public.rota_weeks from authenticated, anon';
  execute format('grant select (%s) on public.rota_weeks to authenticated', cols);
end $$;

-- Q2
create or replace function app.health_item(item text) returns boolean language sql immutable as $$
  select item in ('health_check', 'sanitarna', 'hygiene_minimum', 'medical_fitness', 'parental_consent')
$$;
drop policy if exists read_checks on public.person_checks;
create policy read_checks on public.person_checks for select to authenticated
  using (person_id = app.me()
         or exists (select 1 from public.people p where p.id = person_checks.person_id and app.can(p.restaurant_id, 'hr_records', 1)
                    and (not app.health_item(person_checks.item) or app.is_hr_role() or not app.is_owner()
                         or exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and ra.restaurant_id = p.restaurant_id
                                      and ra.role::text in ('gm', 'manager') and (ra.valid_until is null or ra.valid_until >= current_date)))));
drop policy if exists audit_read on public.audit_log;
create policy audit_read on public.audit_log for select to authenticated
  using (app.has_role(null::uuid, array['owner'::app_role, 'group_hr'::app_role])
         and (app.is_hr_role()
              or not ((table_name = 'person_checks' and app.health_item(coalesce(new_row ->> 'item', old_row ->> 'item')))
                      or (table_name = 'requests' and coalesce(new_row ->> 'kind', old_row ->> 'kind') in ('sick', 'maternity')))));

-- Q3
alter table public.role_assignments add column if not exists reason text;
create or replace function app.notify_group_hr_grant() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare nm text; who text;
begin
  if new.role::text <> 'group_hr' or new.restaurant_id is not null then return new; end if;
  if auth.uid() is not null and length(trim(coalesce(new.reason, ''))) < 3 then
    raise exception 'Say why this person gets group HR. Every owner and group HR is told' using errcode = '23514';
  end if;
  select full_name into nm from public.people where id = new.person_id;
  who := coalesce((select full_name from public.people where id = app.me()), 'System');
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'group_hr_granted', new.id::text,
         'Group HR given',
         format('%s gave group HR to %s. Reason: %s. Group HR opens HR documents and health records.', who, nm, coalesce(new.reason, '–')),
         'Dodeljen HR grupe',
         format('%s je dodelio/la HR grupe osobi %s. Razlog: %s. HR grupe otvara HR dokumente i zdravstvene podatke.', who, nm, coalesce(new.reason, '–')),
         '#/person?id=' || new.person_id
    from public.role_assignments ra
   where ra.restaurant_id is null and ra.role::text in ('owner', 'group_hr') and (ra.valid_until is null or ra.valid_until >= current_date)
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists zz_notify_group_hr_grant on public.role_assignments;
create trigger zz_notify_group_hr_grant after insert on public.role_assignments for each row execute function app.notify_group_hr_grant();

-- Q4
select pg_temp.patch('public.set_sick_details(uuid,boolean,boolean,text)'::regprocedure,
  $a$format('%s changed a sickness from %s: doctor''s note %s, injury at work %s. Reason: %s', coalesce(nm, 'Someone'), to_char(q.start_date, 'DD.MM.YYYY'),
                case when p_note then 'yes' else 'no' end, case when p_at_work then 'yes' else 'no' end, why),$a$,
  $a$format('%s changed the details of an absence from %s. Open the person''s page to see them.', coalesce(nm, 'Someone'), to_char(q.start_date, 'DD.MM.YYYY')),$a$);
select pg_temp.patch('public.set_sick_details(uuid,boolean,boolean,text)'::regprocedure,
  $a$format('%s je promenio/la bolovanje od %s: doznaka %s, povreda na radu %s. Razlog: %s', coalesce(nm, 'Neko'), to_char(q.start_date, 'DD.MM.YYYY'),
                case when p_note then 'da' else 'ne' end, case when p_at_work then 'da' else 'ne' end, why),$a$,
  $a$format('%s je promenio/la podatke o odsustvu od %s. Otvori stranu zaposlenog da ih vidiš.', coalesce(nm, 'Neko'), to_char(q.start_date, 'DD.MM.YYYY')),$a$);
select pg_temp.patch('public.set_sick_details(uuid,boolean,boolean,text)'::regprocedure,
  $a$'Sickness details changed',$a$, $a$'Absence details changed',$a$);
select pg_temp.patch('public.set_sick_details(uuid,boolean,boolean,text)'::regprocedure,
  $a$'Promenjeni podaci o bolovanju',$a$, $a$'Promenjeni podaci o odsustvu',$a$);

-- Q5
create table if not exists public.photo_notices (
  person_id uuid not null references public.people(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  seen_at timestamptz not null default now(),
  primary key (person_id, restaurant_id));
alter table public.photo_notices enable row level security;
drop policy if exists photo_notices_read on public.photo_notices;
create policy photo_notices_read on public.photo_notices for select to authenticated using (person_id = app.me() or app.can(restaurant_id, 'hours', 2));

create or replace function public.photo_notice_needed(rid uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select r.clock_photo from public.restaurants r where r.id = rid), false)
     and app.home_on(app.me(), (now() at time zone 'Europe/Belgrade')::date) is distinct from rid
     and not exists (select 1 from public.photo_notices n where n.person_id = app.me() and n.restaurant_id = rid)
$$;
create or replace function public.confirm_photo_notice(rid uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into public.photo_notices (person_id, restaurant_id) select app.me(), rid where app.me() is not null on conflict do nothing
$$;
revoke all on function public.photo_notice_needed(uuid), public.confirm_photo_notice(uuid) from public, anon;
grant execute on function public.photo_notice_needed(uuid), public.confirm_photo_notice(uuid) to authenticated;
select pg_temp.patch('public.clock(uuid,text,numeric,numeric,numeric,text)'::regprocedure,
  'if r.clock_photo and photo is null then',
  'if r.clock_photo and app.home_on(pid, bd) is distinct from rid
       and not exists (select 1 from public.photo_notices n where n.person_id = pid and n.restaurant_id = rid) then
      raise exception ''Read the clock-in photo notice of this restaurant first'' using errcode = ''23514'';
    end if;
    if r.clock_photo and photo is null then');

commit;
