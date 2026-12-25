-- Zsolt's ten choices (25 Dec 2026): messages always ring, owners and HR give tasks, fridge alarms to managers and the kitchen, access ends at once on dismissal.

-- Messages ring at any hour (Zsolt, 25 Dec 2026): an unread notice of the same conversation goes to the phone again
create or replace function app.chat_ring_again(pid uuid, p_ref text, b_en text, b_sr text) returns boolean
language plpgsql security definer set search_path to 'public', 'pg_temp' as $fn$
declare nid uuid;
begin
  select n.id into nid from public.notifications n where n.person_id = pid and n.kind = 'chat' and n.ref = p_ref and n.read_at is null
   order by n.push_state = 'waiting' desc, n.created_at desc limit 1;
  if nid is null then return false; end if;
  update public.notifications n set push_state = 'waiting', created_at = now(), body_en = coalesce(b_en, n.body_en), body_sr = coalesce(b_sr, n.body_sr) where n.id = nid;
  return true;
end $fn$;
revoke all on function app.chat_ring_again(uuid, text, text, text) from public;

-- Dismissal with immediate effect: the sign-in is taken off the record at once and comes back the day after the last day
-- (own payslips and documents for 90 days, as for everyone who leaves).
alter table public.people add column if not exists access_ended_at timestamptz, add column if not exists ended_login uuid;
grant select (access_ended_at) on public.people to authenticated;
create or replace function app.shut_out(ended timestamptz, last_day date, login uuid) returns boolean
language sql stable as $fn$ select ended is not null and (login is not null or coalesce(last_day >= (now() at time zone 'Europe/Belgrade')::date, true)) $fn$;

create or replace function public.end_access_now(pid uuid) returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $fn$
declare p public.people;
begin
  if not app.is_group_hr() then raise exception 'Only group HR or an owner ends access at once' using errcode = '42501'; end if;
  select * into p from public.people where id = pid for update;
  if p.id is null or p.id = app.me() then raise exception 'You cannot end your own access' using errcode = '42501'; end if;
  if not app.is_owner() and app.person_rank(p.id) >= app.my_rank(p.restaurant_id) then
    raise exception 'You cannot change the record of someone at your level or above' using errcode = '42501'; end if;
  if p.end_date is distinct from (now() at time zone 'Europe/Belgrade')::date then raise exception 'Set today as the last day first' using errcode = '22023'; end if;
  if p.access_ended_at is not null then return; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set access_ended_at = now(), ended_login = user_id, user_id = null where id = p.id;
  perform set_config('app.linking', 'off', true);
end $fn$;
revoke all on function public.end_access_now(uuid) from public, anon;
grant execute on function public.end_access_now(uuid) to authenticated;

-- the last day moved: a mistake is undone, the sign-in is back
create or replace function app.access_back() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $fn$
begin
  new.user_id := coalesce(new.user_id, old.ended_login); new.ended_login := null; new.access_ended_at := null;
  return new;
end $fn$;
create or replace trigger zzz_access_back before update of end_date on public.people for each row
  when (old.access_ended_at is not null and new.end_date is distinct from old.end_date) execute function app.access_back();

create or replace function app.give_back_logins() returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $fn$
begin
  perform set_config('app.linking', 'on', true);
  update public.people p set user_id = p.ended_login, ended_login = null
   where p.ended_login is not null and p.user_id is null and p.end_date < (now() at time zone 'Europe/Belgrade')::date
     and not exists (select 1 from public.people o where o.user_id = p.ended_login);
  perform set_config('app.linking', 'off', true);
end $fn$;
revoke all on function app.give_back_logins() from public;

CREATE OR REPLACE FUNCTION app.chat_tell(m chat_messages, r chat_rooms)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x record; who text := (select full_name from public.people where id = m.by_id); direct boolean;
begin
  for x in select t.pid, coalesce(s.muted, false) as muted from app.chat_people(r) t(pid) left join public.chat_state s on s.room_id = r.id and s.person_id = t.pid where t.pid is distinct from m.by_id loop
    direct := x.pid = any (m.mentions) or exists (select 1 from public.chat_messages o where o.id = m.reply_to and o.by_id = x.pid);
    continue when not app.chat_sees(m, r, x.pid);
    if not m.urgent then
      continue when x.muted and not direct;
      continue when not direct and app.chat_ring_again(x.pid, r.id::text, 'New message from ' || coalesce(who, '?'), 'Nova poruka, šalje ' || coalesce(who, '?'));
    end if;
    perform app.notify(x.pid, 'chat', case when m.urgent or direct then m.id::text else r.id::text end,
      case when m.urgent then 'Urgent: ' else '' end || app.chat_name(r, false), case when direct then 'For you, from ' else 'New message from ' end || coalesce(who, '?'),
      case when m.urgent then 'Hitno: ' else '' end || app.chat_name(r, true), case when direct then 'Za tebe, šalje ' else 'Nova poruka, šalje ' end || coalesce(who, '?'), '#/messages?c=' || r.id);
  end loop;
end $function$;

CREATE OR REPLACE FUNCTION public.dm_send(p_id uuid, p_pair uuid, p_device uuid, p_eph text, p_iv text, p_cipher text, p_sig text, p_keys jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.chat_me(); r public.dm_pairs := app.dm_pair(p_pair); o uuid := case when r.a_id = me_ then r.b_id else r.a_id end; want text[]; got text[]; who text;
begin
  if exists (select 1 from public.dm_messages where id = p_id and by_id = me_) then return; end if;   -- the same message sent again after a lost connection
  if not app.dm_here(o) then raise exception 'This person no longer works here' using errcode = '22023'; end if;
  if exists (select 1 from public.dm_state where pair_id = r.id and person_id = me_ and blocked) then raise exception 'You blocked this person. Unblock them first.' using errcode = '22023'; end if;
  if exists (select 1 from public.dm_state where pair_id = r.id and person_id = o and blocked) then raise exception 'This person does not take private messages from you' using errcode = '22023'; end if;
  if (select count(*) from public.dm_messages where by_id = me_ and created_at > now() - interval '1 minute') >= 30 then raise exception 'Too many messages at once. Wait a minute.' using errcode = '54000'; end if;
  if p_cipher is null or p_eph is null or p_iv is null or p_sig is null or p_keys is null or jsonb_typeof(p_keys) <> 'object' or length(p_cipher) > 16000 or length(p_eph) > 200 or length(p_iv) > 40 or length(p_sig) > 200 or length(p_keys::text) > 4000 then
    raise exception 'This message is too long' using errcode = '22023'; end if;
  if not exists (select 1 from app.dm_live(me_) d where d.id = p_device) then raise exception 'Private messages are off on this phone' using errcode = '42501'; end if;
  if not exists (select 1 from app.dm_live(o)) then raise exception 'This person has not opened Messages on a phone yet' using errcode = '22023'; end if;
  -- locked for exactly the phones both have now: the page asks again and locks again when one came or went
  select array_agg(x.id::text order by x.id::text) into want from (select id from app.dm_live(me_) union select id from app.dm_live(o)) x;
  select array_agg(k order by k) into got from jsonb_object_keys(p_keys) k;
  if got is distinct from want then raise exception 'dm_phones_changed' using errcode = '22023'; end if;
  insert into public.dm_messages (id, pair_id, by_id, device_id, eph, iv, cipher, sig, keys) values (p_id, r.id, me_, p_device, p_eph, p_iv, p_cipher, p_sig, p_keys);
  insert into public.dm_state as s (pair_id, person_id, last_read_at) values (r.id, me_, clock_timestamp()) on conflict (pair_id, person_id) do update set last_read_at = excluded.last_read_at;
  -- every message rings, at any hour, and never a word of what was written
  if not exists (select 1 from public.dm_state where pair_id = r.id and person_id = o and muted)
     and not app.chat_ring_again(o, r.id::text, null, null) then
    who := (select full_name from public.people where id = me_);
    perform app.notify(o, 'chat', r.id::text, 'Private message', 'From ' || who, 'Privatna poruka', 'Šalje ' || who, '#/messages?d=' || r.id);
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.claim_push_notices(max_n integer DEFAULT 200)
 RETURNS TABLE(id uuid, person_id uuid, title_en text, body_en text, title_sr text, body_sr text, url text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- a chat message already read in the app does not ring any more
  update public.notifications set push_state = 'none' where push_state = 'waiting' and kind = 'chat' and read_at is not null;
  update public.notifications n set push_state = 'sending', pushed_at = now()
  where n.id in (select x.id from public.notifications x
                 where x.created_at > now() - interval '1 day'
                   and (x.push_state = 'waiting' or (x.push_state = 'sending' and x.pushed_at < now() - interval '10 minutes'))
                 order by x.created_at limit max_n
                 for update skip locked)
  returning n.id, n.person_id, n.title_en, n.body_en, n.title_sr, n.body_sr, n.url
$function$;

CREATE OR REPLACE FUNCTION app.may_task(rid uuid, to_ uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(app.task_level(to_, rid) is not null and case
    -- owners and group HR: anyone at that restaurant (Zsolt, 25 Dec 2026)
    when app.task_level(app.me(), rid) = 5 then app.task_level(to_, rid) <= 3 and (app.owns(rid) or app.is_group_hr())
    when app.task_level(app.me(), rid) in (2, 3) then app.task_level(to_, rid) <= app.task_level(app.me(), rid)
    when app.task_level(app.me(), rid) = 1 then to_ = app.me() or exists (select 1 from public.people a, public.people b
      where a.id = app.me() and b.id = to_ and b.restaurant_id = rid and b.department_id = any (app.lead_deps()) and app.task_level(to_, rid) = 0)
    else false end, false)
$function$;

CREATE OR REPLACE FUNCTION app.checklist_tell(iid uuid, rid uuid, f jsonb, val text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; u text := coalesce(f ->> 'unit', ''); num boolean := f ->> 'type' = 'number';
  kit boolean := coalesce(f ->> 'kitchen' = 'true', false); x record; prev uuid; line_en text; line_sr text;
begin
  select name into rn from public.restaurants where id = rid;
  update public.ops_issues set alerted_at = now() where id = iid;
  line_en := case when num then format('%s %s %s', f ->> 'label', val, u) else format('No: "%s"', f ->> 'label') end;
  line_sr := case when num then format('%s %s %s', coalesce(f ->> 'label_sr', f ->> 'label'), replace(val, '.', ','), u)
                  else format('Ne: „%s“', coalesce(f ->> 'label_sr', f ->> 'label')) end;
  for x in
    select ra.person_id as pid from public.role_assignments ra
     where ra.restaurant_id = rid and ra.role::text in ('gm', 'manager') and app.role_live(ra)
    union select p.id from public.people p
     where p.restaurant_id = rid and p.shift_lead and (not num or app.chat_side(p.id) = 'kitchen') and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    union select p.id from public.people p join public.departments d on d.id = p.lead_department
     where p.restaurant_id = rid and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and case when num and not kit then false   -- a fridge alarm: managers and the kitchen only (Zsolt, 25 Dec 2026)
                when kit then d.name ~* 'kitchen|kuhinj' and d.name !~* 'pastry|poslast'
                else d.name ~* '(^|\s)(bar|šank|floor|sala|service|servis)' end
  loop
    -- one alert per checklist per hour: a later item is added to the message already sent
    select n.id into prev from public.notifications n join public.ops_issues i on i.id::text = n.ref
     where n.person_id = x.pid and n.kind = 'checklist_out' and n.created_at > now() - interval '1 hour'
       and i.id <> iid and i.restaurant_id = rid and i.check_item ->> 'list' = f ->> 'list'
     order by n.created_at desc limit 1;
    if prev is not null then
      update public.notifications set body_en = left(rtrim(body_en, '.') || '. Also: ' || line_en, 600),
             body_sr = left(rtrim(body_sr, '.') || '. Takođe: ' || line_sr, 600), read_at = null where id = prev;
    else
      perform app.notify(x.pid, 'checklist_out', iid::text, case when num then 'Reading out of range' else 'Checklist problem' end,
          case when num then format('%s: %s %s %s. Act now.', rn, f ->> 'label', val, u) else format('%s: answered No to "%s". Act now.', rn, f ->> 'label') end,
          case when num then 'Vrednost van granica' else 'Problem na listi' end,
          case when num then format('%s: %s %s %s. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label'), val, u)
               else format('%s: odgovor Ne na „%s“. Reaguj odmah.', rn, coalesce(f ->> 'label_sr', f ->> 'label')) end, '#/issues?r=' || rid);
    end if;
  end loop;
end $function$;

CREATE OR REPLACE FUNCTION app.notify(pid uuid, p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if pid is null or pid is not distinct from app.me() then return; end if;
  if not exists (select 1 from public.people where id = pid and not app.shut_out(access_ended_at, end_date, ended_login) and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)) then
    return;
  end if;
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  values (pid, p_kind, coalesce(p_ref, ''), t_en, b_en, t_sr, b_sr, coalesce(p_url, '#/'))
  on conflict (person_id, kind, ref) where read_at is null and push_state = 'waiting'
  do update set title_en = excluded.title_en, body_en = excluded.body_en, title_sr = excluded.title_sr,
                body_sr = excluded.body_sr, url = excluded.url, created_at = now();
end $function$;

CREATE OR REPLACE FUNCTION public.link_me()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare em text;
begin
  select email into em from auth.users where id = auth.uid() and email_confirmed_at is not null;
  if em is null then return; end if;
  perform set_config('app.linking', 'on', true);
  update public.people set user_id = auth.uid()
   where user_id is null and not app.shut_out(access_ended_at, end_date, ended_login) and lower(trim(email)) = lower(trim(em))
     and not exists (select 1 from public.people where user_id = auth.uid());
  perform set_config('app.linking', 'off', true);
end $function$;

CREATE OR REPLACE FUNCTION app.link_new_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if new.email_confirmed_at is null then return new; end if;
  if exists (select 1 from public.people where user_id = new.id) then return new; end if;
  perform set_config('app.linking', 'on', true);
  update public.people
     set user_id = new.id
   where user_id is null and not app.shut_out(access_ended_at, end_date, ended_login)
     and email is not null
     and lower(trim(email)) = lower(trim(new.email));
  perform set_config('app.linking', 'off', true);
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.pin_login(rcode text, uname text, upin text, new_pin text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare
  rid uuid; n int; p record; sp record; tries int;
begin
  select id into rid from public.restaurants where code = rcode and active;
  if rid is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_restaurant'); end if;
  -- people still working first; a leaver can sign in for 90 days after the last day (own documents and payslips)
  select count(*) into n from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date)
     and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname);
  if n = 0 then
    select count(*) into n from public.people
     where restaurant_id = rid and end_date >= (now() at time zone 'Europe/Belgrade')::date - 90
       and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
       and app.norm_name(full_name) = app.norm_name(uname);
  end if;
  if n = 0 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'wrong'); end if;
  if n > 1 then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'ambiguous'); end if;
  select * into p from public.people
   where restaurant_id = rid and (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date - 90)
     and not app.shut_out(access_ended_at, end_date, ended_login) and not exists (select 1 from public.people nx where nx.previous_id = people.id)
     and app.norm_name(full_name) = app.norm_name(uname)
   order by (end_date is null or end_date >= (now() at time zone 'Europe/Belgrade')::date) desc, end_date desc nulls first limit 1;
  if exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role <> 'staff' and app.role_live(ra)) then
    perform crypt(upin, gen_salt('bf', 8));
    return jsonb_build_object('status', 'use_manager_login');
  end if;
  select * into sp from public.staff_pins where person_id = p.id for update;
  if sp is null then perform crypt(upin, gen_salt('bf', 8)); return jsonb_build_object('status', 'no_pin'); end if;
  if sp.locked_until > now() then perform crypt(upin, sp.pin_hash); return jsonb_build_object('status', 'locked'); end if;
  tries := case when sp.locked_until is not null then 0 else sp.failed end;
  if crypt(upin, sp.pin_hash) <> sp.pin_hash then
    update public.staff_pins
       set failed = tries + 1,
           locked_until = case when tries + 1 >= 5
                               then now() + least(interval '30 minutes', interval '15 minutes' * power(2, sp.lock_count)) end,
           lock_count = lock_count + case when tries + 1 >= 5 then 1 else 0 end
     where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (null, 'staff_pins', p.id::text, case when tries + 1 >= 5 then 'PIN LOCKED' else 'PIN WRONG' end,
            jsonb_build_object('restaurant_id', rid, 'failed', tries + 1));
    return jsonb_build_object('status', case when tries + 1 >= 5 then 'locked' else 'wrong' end);
  end if;
  if sp.must_change and sp.set_at < now() - interval '7 days' then
    return jsonb_build_object('status', 'expired');          -- a PIN set by someone else works for 7 days
  end if;
  if sp.must_change then
    if new_pin is null then
      update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
      return jsonb_build_object('status', 'choose_pin');
    end if;
    if new_pin !~ '^[0-9]{6}$' or new_pin = upin or new_pin ~ '^(\d)\1+$' or '0123456789012' like '%' || new_pin || '%'
       or '9876543210987' like '%' || new_pin || '%' or new_pin ~ '^(\d\d)\1\1$' or new_pin ~ '^(\d\d\d)\1$' then
      return jsonb_build_object('status', 'bad_new_pin');
    end if;
    update public.staff_pins set pin_hash = crypt(new_pin, gen_salt('bf', 8)), must_change = false where person_id = p.id;
    insert into public.audit_log (actor, table_name, row_id, action, new_row)
    values (p.id, 'staff_pins', p.id::text, 'OWN PIN CHOSEN', jsonb_build_object('restaurant_id', rid, 'pin_set_by', sp.set_by, 'pin_set_at', sp.set_at));
  end if;
  update public.staff_pins set failed = 0, locked_until = null, lock_count = 0 where person_id = p.id;
  insert into public.audit_log (actor, table_name, row_id, action, new_row)
  values (p.id, 'staff_pins', p.id::text, 'PIN SIGN-IN', jsonb_build_object('restaurant_id', rid));
  return jsonb_build_object('status', 'ok', 'person_id', p.id, 'full_name', p.full_name, 'user_id', p.user_id,
                            'left_on', case when p.end_date < (now() at time zone 'Europe/Belgrade')::date then p.end_date end,
                            'email', (select email from auth.users where id = p.user_id));
end $function$;

CREATE OR REPLACE FUNCTION app.task_overdue_push(p_now timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  local_ timestamp := p_now at time zone 'Europe/Belgrade'; x public.tasks; h uuid; up uuid; lv int; told_ timestamptz; sent int := 0;
  rem jsonb := '{}'; soon jsonb := '{}'; r record; n int; since timestamptz; due_ timestamp;
begin
  begin
  perform app.give_back_logins();
  exception when others then perform app.run_error('sign-ins given back', sqlerrm);
  end;
  begin
  -- records fixed since: the derived row is finished
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'derived' and t.status <> 'done' and not app.task_live(t);
  exception when others then perform app.run_error('records fixed', sqlerrm);
  end;
  begin
  -- a day later closed all day: its recurring tasks fall away
  update public.tasks t set status = 'done', done_at = p_now where t.kind = 'recurring' and t.status in ('open', 'stuck')
    and exists (select 1 from public.daily_closes c where c.restaurant_id = t.restaurant_id and c.business_date = t.due_on and c.closed_all_day);
  exception when others then perform app.run_error('closed day', sqlerrm);
  end;
  begin
  -- training waits while its person is on leave or sick: 7 days again from their return
  update public.tasks t set due_on = greatest(t.due_on, app.task_today() + 7)
   where t.kind = 'training' and t.status <> 'done' and app.off_today(t.owner_id, app.task_today());
  exception when others then perform app.run_error('training wait', sqlerrm);
  end;
  begin
  -- away: note it once per task and day
  insert into public.task_events (task_id, what, to_person, note)
  select t.id, 'away_moved', app.task_holder(t), 'away' from public.tasks t
   where t.status in ('open', 'stuck') and app.task_holder(t) <> t.owner_id
     and not exists (select 1 from public.task_events e where e.task_id = t.id and e.what = 'away_moved' and e.to_person = app.task_holder(t)
                       and e.at > p_now - interval '20 hours');
  exception when others then perform app.run_error('away note', sqlerrm);
  end;
  -- today's recurring tasks: a reminder at the due time, or 2 hours before closing (the last shift's end) when they have none
  for x in select * from public.tasks t where t.kind = 'recurring' and t.status = 'open' and t.due_on + case when t.due_time < time '06:00' then 1 else 0 end = local_::date order by t.created_at loop
    begin
    due_ := case when x.due_time is not null then x.due_on + case when x.due_time < time '06:00' then 1 else 0 end + x.due_time
      else coalesce((select max(s.end_at) at time zone 'Europe/Belgrade' from public.shifts s where s.restaurant_id = x.restaurant_id and s.work_date = x.due_on and s.kind = 'work'),
                    x.due_on + time '22:00') - interval '2 hours' end;
    continue when local_ < due_;
    h := app.task_holder(x);
    continue when exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h);
    continue when not app.near_shift(h, p_now) or (extract(hour from local_) not between 8 and 21
      and not exists (select 1 from public.shifts s where s.person_id = h and s.kind = 'work' and p_now between s.start_at - interval '1 hour' and s.end_at + interval '1 hour'));
    insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
    soon := soon || jsonb_build_object(h::text, coalesce(soon -> h::text, '[]') || to_jsonb(x.id));
    sent := sent + 1;
    exception when others then perform app.run_error('reminder ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(soon) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is due', 'Zadatak treba uraditi');
    else
      perform app.notify(r.who, 'task', 'due:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are due', 'Open Tasks to see them.',
        'Zadaci za danas: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('reminder push', sqlerrm);
    end;
  end loop;
  if extract(hour from local_) not between 8 and 21 then return sent; end if;
  begin
  -- moved: one message to whoever holds them now and one to the owner (not to someone on leave or sick), once per task
  for r in
    with fresh as (select e.id, e.task_id, e.to_person, t.owner_id from public.task_events e join public.tasks t on t.id = e.task_id
                    where e.what = 'away_moved' and not e.told and t.status in ('open', 'stuck') and app.task_holder(t) = e.to_person
                      and not exists (select 1 from public.task_events o where o.task_id = e.task_id and o.what = 'away_moved' and o.to_person = e.to_person and o.told))
    select 'new' as k, to_person as who, count(distinct task_id) as n from fresh group by to_person
    union all select 'old', owner_id, count(distinct task_id) from fresh where not app.off_today(owner_id, app.task_today()) group by owner_id loop
    perform app.notify(r.who, 'task', 'moved:' || r.k || ':' || to_char(local_, 'YYYYMMDDHH24'),
      case when r.k = 'new' then 'Tasks moved to you' else 'A colleague has your tasks today' end,
      case when r.k = 'new' then r.n || ' moved to you because the owner is away. Open Tasks.' else r.n || ' of yours moved to a colleague while you are away.' end,
      case when r.k = 'new' then 'Zadaci su prešli na tebe' else 'Kolega danas ima tvoje zadatke' end,
      case when r.k = 'new' then 'Broj zadataka: ' || r.n || '. Vlasnik nije tu. Otvori Zadatke.' else 'Broj tvojih zadataka kod kolege dok nisi tu: ' || r.n || '.' end, '#/tasks');
  end loop;
  update public.task_events set told = true where what = 'away_moved' and not told;

  exception when others then perform app.run_error('moved tasks', sqlerrm);
  end;
  begin perform app.reward_move(); exception when others then perform app.run_error('reward move', sqlerrm); end;
  begin sent := sent + app.slip_chase(p_now); exception when others then perform app.run_error('slip chase', sqlerrm); end;
  for r in select w.person_id from public.training_waiting w loop
    begin perform app.training_tell(r.person_id, p_now); exception when others then perform app.run_error('training push', sqlerrm); end;
  end loop;

  for x in select * from public.tasks t where t.status in ('open', 'stuck') and coalesce(t.source_key, '') not like 'skill:%' and
      case when t.due_now then t.created_at < p_now - interval '2 hours' else t.due_on + case when t.due_time < time '06:00' then 1 else 0 end + coalesce(t.due_time, time '23:59') < local_ end order by t.due_on, t.created_at loop
    begin
    h := app.task_holder(x);
    -- a task sent back starts again
    since := coalesce((select max(e.at) from public.task_events e where e.task_id = x.id and e.what = 'sent_back'), '-infinity');
    select min(e.at) into told_ from public.task_events e where e.task_id = x.id and e.what = 'reminded' and e.to_person = h and e.at >= since;   -- once per holder
    if told_ is null then
      continue when not app.near_shift(h, p_now);
      insert into public.task_events (task_id, at, what, to_person) values (x.id, p_now, 'reminded', h);
      rem := rem || jsonb_build_object(h::text, coalesce(rem -> h::text, '[]') || to_jsonb(x.id));
      sent := sent + 1;
    elsif told_ <= p_now - (case when x.due_now then interval '2 hours' else interval '20 hours' end)
          and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'escalated' and e.at >= since) then
      lv := app.task_level(h, x.restaurant_id);
      up := case when x.restaurant_id is null or lv = 5 then null
                 when lv = 3 then null
                 when lv = 2 then nullif(app.task_gm(x.restaurant_id, local_::date, array[h]), h)
                 else app.task_boss(x.restaurant_id, local_::date, array[h]) end;
      continue when up is not null and not app.near_shift(up, p_now);
      insert into public.task_events (task_id, at, what, to_person, told) values (x.id, p_now, 'escalated', up, up is null);
      -- owners hear only of money and legal matters
      if app.money_key(x.source_key) and not exists (select 1 from public.task_events e where e.task_id = x.id and e.what = 'owners_told') then
        perform app.tell_owners(x, 'A task is still overdue', 'Zadatak i dalje kasni');
      end if;
      sent := sent + 1;
    end if;
    exception when others then perform app.run_error('overdue ' || coalesce(x.restaurant_id::text, ''), sqlerrm);
    end;
  end loop;
  for r in select key::uuid as who, value as ids from jsonb_each(rem) loop
    begin
    n := jsonb_array_length(r.ids);
    if n = 1 then
      select * into x from public.tasks where id = (r.ids ->> 0)::uuid;
      perform app.task_tell(r.who, x, 'A task is overdue', 'Zadatak kasni');
    else
      perform app.notify(r.who, 'task', 'overdue:' || to_char(local_, 'YYYYMMDDHH24'), n || ' tasks are overdue', 'Open Tasks to see them.',
        'Zadaci kasne: ' || n, 'Otvori Zadatke da ih vidiš.', '#/tasks');
    end if;
    exception when others then perform app.run_error('overdue push', sqlerrm);
    end;
  end loop;
  -- every step-up is sent: one digest a lead a run, counting all of today's; a push that failed goes again
  for r in select e.to_person as who from public.task_events e join public.tasks t on t.id = e.task_id
      where e.what = 'escalated' and not e.told and t.status in ('open', 'stuck') group by e.to_person loop
    begin
    continue when not app.near_shift(r.who, p_now);
    select count(distinct e.task_id) into n from public.task_events e join public.tasks t on t.id = e.task_id
     where e.what = 'escalated' and e.to_person = r.who and t.status in ('open', 'stuck') and (not e.told or (e.at at time zone 'Europe/Belgrade')::date = local_::date);
    perform app.notify(r.who, 'task', 'esc:' || local_::date, case when n = 1 then 'A task is still overdue' else n || ' tasks in your team are overdue' end,
      'Open Tasks, Team to see them.', case when n = 1 then 'Zadatak i dalje kasni' else 'Zadaci u tvom timu kasne: ' || n end, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where what = 'escalated' and to_person = r.who and not told;
    exception when others then perform app.run_error('step-up digest', sqlerrm);
    end;
  end loop;
  -- a failed step-up push goes again: only the newest failed one for a person and day (two would break the index)
  begin
    update public.notifications o set push_state = 'waiting'
     where o.id in (select distinct on (x2.person_id, x2.kind, x2.ref) x2.id from public.notifications x2
                     where x2.kind = 'task' and x2.ref like 'esc:%' and x2.push_state = 'failed' and x2.read_at is null and x2.created_at > p_now - interval '12 hours'
                     order by x2.person_id, x2.kind, x2.ref, x2.created_at desc, x2.id desc)
       and not exists (select 1 from public.notifications w where w.person_id = o.person_id and w.kind = o.kind and w.ref = o.ref and w.id <> o.id
                         and ((w.read_at is null and w.push_state = 'waiting') or w.created_at > o.created_at));
  exception when others then perform app.run_error('push retry', sqlerrm);
  end;
  -- missed yesterday: one line to the person above whoever missed it
  for r in
    with m as (select e.id, case when coalesce(app.task_level(t.owner_id, t.restaurant_id), 0) >= 2 then app.task_gm(t.restaurant_id, local_::date, array[t.owner_id])
                                 else app.task_boss(t.restaurant_id, local_::date, array[t.owner_id]) end as boss, t.owner_id
                 from public.task_events e join public.tasks t on t.id = e.task_id where e.what = 'missed' and not e.told)
    select m.boss as who, count(*) as n, array_agg(m.id) as ids from m where m.boss is not null and m.boss <> m.owner_id group by m.boss loop
    begin
    continue when not app.near_shift(r.who, p_now);
    perform app.notify(r.who, 'task', 'missed:' || local_::date, 'Tasks were missed: ' || r.n, 'Open Tasks, Team to see them.',
      'Propušteni zadaci: ' || r.n, 'Otvori Zadatke, Tim da ih vidiš.', '#/tasks?f=team');
    update public.task_events set told = true where id = any (r.ids);
    exception when others then perform app.run_error('missed line', sqlerrm);
    end;
  end loop;
  begin
  update public.task_events set told = true where what = 'missed' and not told and at < p_now - interval '3 days';
  -- task photos are kept 90 days
  perform app.queue_delete('task-photos', t.photo_path) from public.tasks t where t.photo_path is not null and t.done_at < p_now - interval '90 days';
  update public.tasks set photo_path = null where photo_path is not null and done_at < p_now - interval '90 days';
  exception when others then perform app.run_error('clean up', sqlerrm);
  end;
  return sent;
end $function$;

CREATE OR REPLACE FUNCTION app.notify_request()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare who text; k_en text; k_sr text;
begin
  if auth.uid() is null then return null; end if;
  k_en := case new.kind when 'annual_leave' then 'annual leave' when 'day_off' then 'day off' when 'swap' then 'swap'
                        when 'sick' then 'sick leave' when 'paid_leave' then 'paid leave' when 'unpaid_leave' then 'unpaid leave'
                        when 'maternity' then 'maternity leave' else new.kind end;
  k_sr := case new.kind when 'annual_leave' then 'godišnji odmor' when 'day_off' then 'slobodan dan' when 'swap' then 'zamena'
                        when 'sick' then 'bolovanje' when 'paid_leave' then 'plaćeno odsustvo' when 'unpaid_leave' then 'neplaćeno odsustvo'
                        when 'maternity' then 'porodiljsko' else new.kind end;
  if tg_op = 'INSERT' and new.kind = 'swap' and new.status = 'pending' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap', new.id::text,
      'Swap asked', format('%s asks you to take their shift on %s.', who, app.day_en(new.start_date)),
      'Zahtev za zamenu', format('%s te moli da preuzmeš smenu %s.', who, app.day_sr0(new.start_date)), '#/');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') and new.kind in ('sick', 'maternity') then
    -- fresh board C: health details stay in the app, the push only says something was decided
    perform app.notify(new.person_id, 'request', new.id::text,
      'Request decided', 'A request of yours was decided. Open the app to see it.',
      'Zahtev rešen', 'Tvoj zahtev je rešen. Otvori aplikaciju da vidiš.', '#/leave');
  elsif tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform app.notify(new.person_id, 'request', new.id::text,
      case when new.status = 'approved' then 'Request approved' else 'Request declined' end,
      format('Your %s %s %s was %s%s.', k_en, case when new.kind = 'swap' or new.end_date = new.start_date then 'on' else 'from' end, app.day_en(new.start_date), new.status,
             case when new.status = 'declined' then '. Open the app to see why' else '' end),
      case when new.status = 'approved' then 'Zahtev odobren' else 'Zahtev odbijen' end,
      format('Tvoj zahtev (%s) od %s je %s%s.', k_sr, app.day_sr(new.start_date),
             case when new.status = 'approved' then 'odobren' else 'odbijen' end,
             case when new.status = 'declined' then '. Otvori aplikaciju da vidiš zašto' else '' end),
      '#/leave');
    -- decided by one: the others have nothing to approve any more (round 106)
    if new.kind = 'swap' then update public.notifications set read_at = now() where kind = 'swap_approve' and ref = new.id::text and read_at is null; end if;
    -- the colleague who was asked hears it too, unless the no is their own
    if new.kind = 'swap' and new.status = 'declined' and new.swap_person_id is distinct from app.me() then
      select full_name into who from public.people where id = new.person_id;
      update public.notifications set read_at = now() where kind = 'swap' and ref = new.id::text and person_id = new.swap_person_id and read_at is null;
      perform app.notify(new.swap_person_id, 'swap_off', new.id::text, 'Swap declined', format('The swap with %s for %s was declined. Your shifts stay as they were.', who, to_char(new.start_date, 'DD.MM.YYYY')),
        'Zamena je odbijena', format('Odbijena je zamena za %s (%s). Tvoje smene ostaju kakve su bile.', to_char(new.start_date, 'DD.MM.YYYY'), who), '#/leave');
    end if;
  end if;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION public.save_form(entry uuid, ans jsonb, finish boolean DEFAULT true, base_rev integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare e record; fld jsonb; clean jsonb := '{}'::jsonb; v jsonb; x text; k text; missing text[] := '{}'; crit_na text[] := '{}';
        nophoto text[] := '{}'; noreason text[] := '{}'; res record; a record;
begin
  select * into e from public.form_entries where id = entry for update;
  if e is null or e.person_id is not distinct from app.me()
     or not coalesce(case when e.kind = 'audit' then app.may_fill_audit(e.id)
                          else app.can(e.restaurant_id, 'rota_edit', 2) or app.can(e.restaurant_id, 'hr_records', 2) end, false) then
    raise exception 'You cannot fill in this form' using errcode = '42501';
  end if;
  if e.kind = 'checklist' then raise exception 'Checklists are filled in on the checklist page' using errcode = '42501'; end if;
  if e.status = 'done' and e.kind = 'audit' then
    if finish and e.filled_by = app.me() and jsonb_strip_nulls(coalesce(ans, '{}'::jsonb)) @> e.answers then
      return jsonb_build_object('status', 'done', 'score', e.score, 'crit_fail', e.crit_fail, 'low_coverage', e.low_coverage, 'rev', e.rev);
    end if;
    raise exception 'This audit is already saved. Open it from Done audits' using errcode = '42501';
  end if;
  if e.status = 'done' and not app.can(e.restaurant_id, 'hr_records', 2) then
    raise exception 'This form is already done. HR can correct it.' using errcode = '42501';
  end if;
  if e.kind = 'audit' and base_rev is not null and base_rev <> e.rev then
    raise exception 'Someone else saved this audit since you opened it. Load it again: what you changed here is kept' using errcode = '40001';
  end if;
  if jsonb_typeof(coalesce(ans, '{}'::jsonb)) <> 'object' then raise exception 'Answers must be a list of question and answer'; end if;
  for fld in select * from jsonb_array_elements(e.fields) loop
    k := fld ->> 'id';
    v := ans -> k;
    if v is not null and v <> 'null'::jsonb and coalesce(v #>> '{}', '') <> '' then
      if fld ->> 'type' = 'choice' and not (fld -> 'options') ? (v #>> '{}') then
        raise exception 'Pick one of the answers for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'check' and (v #>> '{}') not in ('yes', 'partly', 'no', 'na') then
        raise exception 'Pick Yes, Partly, No or Not applicable for: %', fld ->> 'label';
      end if;
      if fld ->> 'type' = 'text' and length(v #>> '{}') > 2000 then raise exception 'Too long: %', fld ->> 'label'; end if;
      clean := clean || jsonb_build_object(k, v);
    elsif coalesce((fld ->> 'required')::boolean, false) or fld ->> 'type' = 'check' then
      missing := missing || (fld ->> 'label');
    end if;
    if fld ->> 'type' = 'check' then
      x := ans ->> (k || '_note');
      if coalesce(x, '') <> '' then
        if length(x) > 500 then raise exception 'Note too long: %', fld ->> 'label'; end if;
        clean := clean || jsonb_build_object(k || '_note', x);
      end if;
      x := ans ->> (k || '_photo');
      if coalesce(x, '') <> '' then
        if x !~ ('^' || e.restaurant_id || '/' || e.id || '/[a-z0-9_]+-[0-9]+\.jpg$') or not app.storage_has('audit-photos', x) then
          raise exception 'That photo does not belong to this audit';
        end if;
        clean := clean || jsonb_build_object(k || '_photo', x);
      end if;
      x := ans ->> (k || '_who');
      if coalesce(x, '') <> '' then
        if app.try_uuid(x) is null or not app.audit_assignable(app.try_uuid(x), e.restaurant_id) then raise exception 'Pick someone who works at this restaurant'; end if;
        clean := clean || jsonb_build_object(k || '_who', x);
      end if;
      if coalesce((fld ->> 'critical')::boolean, false) and clean ->> k in ('na', 'partly')
         and length(coalesce(trim(clean ->> (k || '_note')), '')) < 5 then
        crit_na := crit_na || (fld ->> 'label');
      elsif clean ->> k = 'na' and length(coalesce(trim(clean ->> (k || '_note')), '')) < 3 then
        noreason := noreason || (fld ->> 'label');
      end if;
      if clean ->> k in ('no', 'partly') and coalesce((fld ->> 'photo_required')::boolean, false) and not clean ? (k || '_photo') then
        nophoto := nophoto || (fld ->> 'label');
      end if;
    end if;
  end loop;
  if finish and e.kind = 'audit' and exists (select 1 from jsonb_array_elements(e.fields) f
                                              where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') then
    raise exception 'A critical item cannot be Not applicable. Answer Yes, Partly or No: %',
      (select string_agg(f ->> 'label', '; ') from jsonb_array_elements(e.fields) f
        where coalesce((f ->> 'critical')::boolean, false) and clean ->> (f ->> 'id') = 'na') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(crit_na, 1) > 0 then
    raise exception 'A critical item marked Partly or Not applicable needs a note saying why: %', array_to_string(crit_na[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit'
     and (select count(*) filter (where clean ->> (f ->> 'id') = 'na') * 2 > count(*) from jsonb_array_elements(e.fields) f where f ->> 'type' = 'check') then
    raise exception 'More than half of the items are marked Not applicable. Answer the items that you checked' using errcode = '23514';
  end if;
  if finish and array_length(missing, 1) > 0 then
    raise exception 'Please answer: %', array_to_string(missing[1:5], '; ')
      || case when array_length(missing, 1) > 5 then format(' and %s more', array_length(missing, 1) - 5) else '' end using errcode = '22023';
  end if;
  if finish and e.kind = 'audit' and array_length(noreason, 1) > 0 then
    raise exception 'Say why it is not applicable: %', array_to_string(noreason[1:5], '; ') using errcode = '23514';
  end if;
  if finish and e.kind = 'audit' and array_length(nophoto, 1) > 0 then
    raise exception 'A photo is needed for: %', array_to_string(nophoto[1:5], '; ') using errcode = '23514';
  end if;
  select * into res from app.audit_result(e.fields, clean);
  update public.form_entries
     set answers = clean, sections = res.sections, score = res.score, rev = rev + 1,
         crit_fail = coalesce(res.crit_fail, false), low_coverage = coalesce(res.low_coverage, false),
         independent = case when e.kind = 'audit' and finish then coalesce(e.independent, false) and app.audit_independent(app.me(), e.restaurant_id) else independent end,
         status = case when finish then 'done' else status end,
         filled_by = case when finish and e.status = 'open' then app.me() else coalesce(filled_by, app.me()) end,
         filled_at = case when finish and e.status = 'open' then now() else filled_at end
   where id = entry;
  -- Every Partly or No becomes a corrective action with a person and a deadline; one message per person.
  if finish and e.kind = 'audit' then
    perform app.audit_make_actions(entry);
    for a in select f.assignee, count(*) as n, (array_agg(f.label order by f.due_at))[1] as label, (array_agg(coalesce(f.label_sr, f.label) order by f.due_at))[1] as label_sr,
                    min(f.due_at) as due, (array_agg(f.id order by f.due_at))[1] as id
               from public.audit_fixes f where f.entry_id = entry group by f.assignee loop
      perform app.notify(a.assignee, 'audit_action', a.id::text,
        'Corrective action for you', format('%s%s. Deadline %s.', a.label, case when a.n > 1 then format(' and %s more', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')),
        'Korektivna mera za tebe', format('%s%s. Rok %s.', a.label_sr, case when a.n > 1 then format(' i još %s', a.n - 1) else '' end, to_char(a.due at time zone 'Europe/Belgrade', 'DD.MM. HH24:MI')), app.action_url(a.assignee, e.restaurant_id));
    end loop;
    if res.crit_fail then
      perform app.tell_owners('audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kontrola nije prošla: kritičan propust',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id);
      -- that restaurant's managers hear it too, not only the owners
      perform app.notify(ra.person_id, 'audit_critical', entry::text, 'Critical audit failure',
        format('%s: %s. Open Audits.', (select name from public.restaurants where id = e.restaurant_id), (select title from public.form_templates where id = e.template_id)),
        'Kontrola nije prošla: kritičan propust',
        format('%s: %s. Otvori Kontrole.', (select name from public.restaurants where id = e.restaurant_id), (select coalesce(title_sr, title) from public.form_templates where id = e.template_id)),
        '#/audits?r=' || e.restaurant_id)
        from (select distinct g.person_id from public.role_assignments g where g.restaurant_id = e.restaurant_id and g.role::text in ('gm', 'manager') and app.role_live(g)) ra;
    end if;
  end if;
  return jsonb_build_object('status', case when finish then 'done' else e.status end, 'score', res.score,
                            'crit_fail', coalesce(res.crit_fail, false), 'low_coverage', coalesce(res.low_coverage, false), 'rev', e.rev + 1);
end $function$;
