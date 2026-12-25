-- Messages: the sound is always on, nobody can turn a conversation off (Zsolt, 25 Dec 2026).


-- people who had turned a sound off hear their messages again
update public.chat_state set muted = false where muted;
update public.dm_state set muted = false where muted;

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
  if not app.chat_ring_again(o, r.id::text, null, null) then
    who := (select full_name from public.people where id = me_);
    perform app.notify(o, 'chat', r.id::text, 'Private message', 'From ' || who, 'Privatna poruka', 'Šalje ' || who, '#/messages?d=' || r.id);
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.chat_mute(p_room uuid, p_on boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r public.chat_rooms := app.chat_room(p_room);
begin
  insert into public.chat_state as s (room_id, person_id, last_read_at, muted) values (r.id, app.chat_me(), app.chat_since(r, app.chat_me()), false)   -- the sound is always on (Zsolt, 25 Dec 2026)
    on conflict (room_id, person_id) do update set muted = excluded.muted;
end $function$;

CREATE OR REPLACE FUNCTION public.dm_set(p_pair uuid, p_muted boolean, p_blocked boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.chat_me(); r public.dm_pairs := app.dm_pair(p_pair);
begin
  insert into public.dm_state as s (pair_id, person_id, muted, blocked) values (r.id, me_, false, coalesce(p_blocked, false))
    on conflict (pair_id, person_id) do update set muted = excluded.muted, blocked = excluded.blocked;
end $function$;

CREATE OR REPLACE FUNCTION public.chat_leave(p_room uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r public.chat_rooms := app.chat_room(p_room); me_ uuid := app.chat_me();
begin
  if r.kind = 'team' then
    insert into public.chat_state as s (room_id, person_id, last_read_at, left_at) values (r.id, me_, now(), now()) on conflict (room_id, person_id) do update set left_at = now();
  elsif r.kind = 'group' then
    insert into public.chat_messages (room_id, by_id, kind) values (r.id, me_, 'left');
    delete from public.chat_members where room_id = r.id and person_id = me_;
  else raise exception 'This group follows your work, so you cannot leave it.' using errcode = '22023'; end if;
end $function$;
