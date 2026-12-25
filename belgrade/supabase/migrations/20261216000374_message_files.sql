-- Photos and files in Messages, and profile photos beside the names (Zsolt, 25 Dec 2026).
-- Group files lie in the private bucket chat-files: whoever sees the message sees its files, nobody else.
-- Files of private messages lie in dm-files, locked on the sender's phone: the server never holds the key, nor the name of the file.
create table public.chat_files (
  message_id uuid primary key,   -- a message of a group or a private one; written just before the message itself
  by_id uuid not null references public.people(id) on delete cascade,
  private boolean not null,
  files jsonb not null,
  paths text[] not null,
  created_at timestamptz not null default now()
);
create index chat_files_paths on public.chat_files using gin (paths);
create index chat_files_by on public.chat_files (by_id, created_at desc);
alter table public.chat_files enable row level security;
alter table public.chat_files force row level security;
revoke all on public.chat_files from public, anon, authenticated;

-- The files of a message that is about to be sent: they arrived, they are this person's own, and of a kind that may be sent.
create function public.chat_attach(p_msgs uuid[], p_files jsonb, p_private boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); x jsonb; l jsonb := '[]'; ps text[] := '{}'; p text; m uuid; ok text[] := array['image/jpeg', 'application/pdf', 'text/plain', 'text/csv',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'application/vnd.openxmlformats-officedocument.presentationml.presentation'];
begin
  if p_private is null or coalesce(cardinality(p_msgs), 0) not between 1 and 50 or jsonb_typeof(p_files) is distinct from 'array' or jsonb_array_length(p_files) not between 1 and 6 then
    raise exception 'Up to 6 photos or files in one message' using errcode = '22023'; end if;
  if (select count(*) from public.chat_files where by_id = me_ and created_at > now() - interval '1 hour') >= 100 then raise exception 'Too many messages at once. Wait a minute.' using errcode = '54000'; end if;
  for x in select value from jsonb_array_elements(p_files) loop
    p := x ->> 'p';
    if p is null or p !~ ('^' || me_::text || '/[0-9a-f-]{36}(\.[a-z0-9]{1,5})?$') or not app.storage_has(case when p_private then 'dm-files' else 'chat-files' end, p) then
      raise exception 'A file did not arrive. Add it again' using errcode = '22023'; end if;
    if p_private then l := l || jsonb_build_object('p', p);
    else
      if not coalesce(x ->> 'm' = any (ok), false) then raise exception 'This kind of file cannot be sent' using errcode = '22023'; end if;
      l := l || jsonb_build_object('p', p, 'm', x ->> 'm', 'n', left(coalesce(x ->> 'n', ''), 120), 's', least(greatest(coalesce((x ->> 's')::numeric, 0), 0), 1e9)::int,
        'w', least(greatest(coalesce((x ->> 'w')::numeric, 0), 0), 10000)::int, 'h', least(greatest(coalesce((x ->> 'h')::numeric, 0), 0), 10000)::int);
    end if;
    ps := ps || p;
  end loop;
  foreach m in array p_msgs loop
    continue when exists (select 1 from public.chat_messages where id = m) or exists (select 1 from public.dm_messages where id = m);   -- already sent: nothing is added to it later
    insert into public.chat_files as c (message_id, by_id, private, files, paths) values (m, me_, p_private, l, ps)
      on conflict (message_id) do update set files = excluded.files, paths = excluded.paths, private = excluded.private where c.by_id = me_;
  end loop;
end $f$;
revoke all on function public.chat_attach(uuid[], jsonb, boolean) from public, anon;
grant execute on function public.chat_attach(uuid[], jsonb, boolean) to authenticated;

-- Who may open a file: whoever sees its message now. A message taken back takes its files with it.
create function app.sees_chat_file(p_path text, p_private boolean) returns boolean language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid;
begin
  begin me_ := app.chat_me(); exception when others then return false; end;
  if split_part(p_path, '/', 1) = me_::text then return true; end if;
  if p_private then
    return exists (select 1 from public.chat_files f join public.dm_messages m on m.id = f.message_id and m.by_id = f.by_id and m.gone_at is null join public.dm_pairs d on d.id = m.pair_id
      where f.private and f.paths @> array[p_path] and me_ in (d.a_id, d.b_id));
  end if;
  return exists (select 1 from public.chat_files f join public.chat_messages m on m.id = f.message_id and m.by_id = f.by_id and m.deleted_at is null join public.chat_rooms r on r.id = m.room_id
    where not f.private and f.paths @> array[p_path] and app.chat_in(r, me_) and app.chat_sees(m, r, me_));
end $f$;
-- The sender clears away a file only when no message holds it any more.
create function app.may_drop_chat_file(p_path text) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(split_part(p_path, '/', 1) = app.me()::text, false) and not exists (select 1 from public.chat_files f where f.paths @> array[p_path]
    and (exists (select 1 from public.chat_messages m where m.id = f.message_id) or exists (select 1 from public.dm_messages m where m.id = f.message_id)))
$f$;
-- A profile photo is seen by the people who share a group or a private conversation with that person.
create function app.sees_face(p_person uuid) returns boolean language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid;
begin
  if p_person is null then return false; end if;
  begin me_ := app.chat_me(); exception when others then return false; end;
  return me_ = p_person or exists (select 1 from public.dm_pairs d where (d.a_id = me_ and d.b_id = p_person) or (d.b_id = me_ and d.a_id = p_person))
    or exists (select 1 from public.chat_rooms r where app.chat_in(r, p_person) and app.chat_in(r, me_));
end $f$;
revoke all on function app.sees_chat_file(text, boolean), app.may_drop_chat_file(text), app.sees_face(uuid) from public, anon;
grant execute on function app.sees_chat_file(text, boolean), app.may_drop_chat_file(text), app.sees_face(uuid) to authenticated;
-- The photos for the page, by name. Two people with one name: no photo, so that nobody gets the face of somebody else.
create function public.chat_faces() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_object_agg(p.full_name, p.photo_path), '{}') from public.people p
    where p.photo_path is not null and not p.is_system and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
      and not exists (select 1 from public.people o where o.full_name = p.full_name and o.id <> p.id) and app.sees_face(p.id));
end $f$;
revoke all on function public.chat_faces() from public, anon;
grant execute on function public.chat_faces() to authenticated;

CREATE OR REPLACE FUNCTION app.chat_put(p_id uuid, r chat_rooms, me_ uuid, p_body text, p_reply uuid, p_audience text, p_ask boolean, p_urgent boolean, p_mentions uuid[])
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m public.chat_messages; b text := btrim(coalesce(p_body, ''), E' \n\r\t'); o public.chat_messages; men uuid[];
begin
  if exists (select 1 from public.chat_messages where id = p_id) then return p_id; end if;   -- the same message sent again after a lost connection
  if b = '' and not exists (select 1 from public.chat_files where message_id = p_id and by_id = me_ and not private) then raise exception 'Write a message first' using errcode = '22023'; end if;
  if length(b) > 2000 then raise exception 'This message is too long' using errcode = '22023'; end if;
  if (select count(*) from public.chat_messages where by_id = me_ and created_at > now() - interval '1 minute') >= 30 then raise exception 'Too many messages at once. Wait a minute.' using errcode = '54000'; end if;
  if p_reply is not null then
    select * into o from public.chat_messages where id = p_reply and room_id = r.id;
    if o.id is null or o.deleted_at is not null or not app.chat_sees(o, r, me_) then raise exception 'That message is no longer there' using errcode = '22023'; end if;
  end if;
  select coalesce(array_agg(distinct u.x), '{}') into men from (select unnest(p_mentions) x limit 60) u where app.chat_in(r, u.x);
  if o.by_id is not null and o.by_id <> me_ and not o.by_id = any (men) and app.chat_in(r, o.by_id) then men := men || o.by_id; end if;   -- an answer is for the person who is answered
  insert into public.chat_messages (id, room_id, by_id, body, reply_to, audience, ask_read, urgent, mentions)
  values (coalesce(p_id, gen_random_uuid()), r.id, me_, b, coalesce(o.reply_to, o.id), p_audience, coalesce(p_ask, false), coalesce(p_urgent, false) and app.chat_boss(me_), men) returning * into m;
  if p_audience is not null then
    insert into public.chat_receipts (message_id, person_id)
      select m.id, p.id from public.people p where p.id <> me_ and not p.is_system and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date) and app.works_at(p.id, r.restaurant_id)
        and case p_audience when 'shift' then app.chat_works_today(p.id, r.restaurant_id) when 'all' then true else app.chat_side(p.id) = p_audience end;
  end if;
  insert into public.chat_state as s (room_id, person_id, last_read_at) values (r.id, me_, m.created_at) on conflict (room_id, person_id) do update set last_read_at = greatest(s.last_read_at, excluded.last_read_at);
  perform app.chat_tell(m, r);
  return m.id;
end $function$;
CREATE OR REPLACE FUNCTION public.chat_delete(p_msg uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare m public.chat_messages := app.chat_message(p_msg); me_ uuid := app.chat_me(); r public.chat_rooms := app.chat_room(m.room_id);
begin
  if m.kind <> 'msg' or not (m.by_id is not distinct from me_ or (r.restaurant_id is not null and app.chat_lead(me_, r.restaurant_id))) then raise exception 'You can only take back your own message' using errcode = '42501'; end if;
  update public.chat_messages set body = '', deleted_at = now(), deleted_by = me_, pinned_at = null where id = m.id;
  delete from public.chat_files where message_id = m.id;
end $function$;
CREATE OR REPLACE FUNCTION public.dm_gone(p_msg uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.chat_me();
begin
  update public.dm_messages set eph = null, iv = null, cipher = null, sig = null, keys = null, gone_at = now() where id = p_msg and by_id = me_ and gone_at is null;
  if not found then raise exception 'You can only take back your own message' using errcode = '42501'; end if;
  delete from public.chat_files where message_id = p_msg;
end $function$;
CREATE OR REPLACE FUNCTION app.chat_nightly()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  delete from public.chat_messages m where m.created_at < now() - interval '12 months'
    and not exists (select 1 from public.chat_messages c where c.reply_to = m.id and c.created_at >= now() - interval '12 months');
  delete from public.chat_rooms r where r.kind = 'group' and r.ends_on < current_date - 365;
  delete from public.dm_messages where created_at < now() - interval '12 months';
  delete from public.chat_files f where f.created_at < now() - interval '1 day' and not exists (select 1 from public.chat_messages m where m.id = f.message_id) and not exists (select 1 from public.dm_messages m where m.id = f.message_id);
end $function$;
CREATE OR REPLACE FUNCTION app.chat_msg_json(m chat_messages, r chat_rooms, me_ uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object('id', m.id, 'kind', m.kind, 'by', m.by_id, 'name', p.full_name, 'about', a.full_name, 'text', case when m.deleted_at is null then m.body end, 'gone', m.deleted_at is not null,
    'files', (select f.files from public.chat_files f where f.message_id = m.id and f.by_id = m.by_id and not f.private and m.deleted_at is null),
    'at', m.created_at, 'reply_to', m.reply_to, 'audience', m.audience, 'urgent', m.urgent, 'mentions', m.mentions, 'task', m.task_id is not null, 'pinned', m.pinned_at is not null,
    'likes', (select count(*) from public.chat_likes k where k.message_id = m.id), 'liked', exists (select 1 from public.chat_likes k where k.message_id = m.id and k.person_id = me_),
    'ask_read', m.ask_read, 'my_read', (select c.read_at is not null from public.chat_receipts c where c.message_id = m.id and c.person_id = me_),
    'reads', case when m.audience is not null and (m.by_id = me_ or app.chat_lead(me_, r.restaurant_id) or app.chat_top_at(me_, r.restaurant_id)) then
      (select jsonb_build_object('n', count(*) filter (where c.read_at is not null), 'of', count(*)) from public.chat_receipts c where c.message_id = m.id) end)
  from (select 1) o left join public.people p on p.id = m.by_id left join public.people a on a.id = m.about_id
$function$;

do $s$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
      ('chat-files', 'chat-files', false, 10485760, array['image/jpeg', 'application/pdf', 'text/plain', 'text/csv', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'application/vnd.openxmlformats-officedocument.presentationml.presentation']),
      ('dm-files', 'dm-files', false, 10486784, array['application/octet-stream']);
    execute $p$create policy chat_files_read on storage.objects for select to authenticated using (bucket_id = 'chat-files' and app.sees_chat_file(name, false))$p$;
    execute $p$create policy dm_files_read on storage.objects for select to authenticated using (bucket_id = 'dm-files' and app.sees_chat_file(name, true))$p$;
    execute $p$create policy chat_files_add on storage.objects for insert to authenticated with check (bucket_id in ('chat-files', 'dm-files') and split_part(name, '/', 1) = app.me()::text)$p$;
    execute $p$create policy chat_files_clear on storage.objects for delete to authenticated using (bucket_id in ('chat-files', 'dm-files') and app.may_drop_chat_file(name))$p$;
    execute $p$create policy profile_photos_chat on storage.objects for select to authenticated using (bucket_id = 'profile-photos' and app.sees_face(app.try_uuid(split_part(name, '/', 1))))$p$;
  end if;
end $s$;
