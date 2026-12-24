-- 347 (24 Dec 2026): Messages, part 2: private messages between two people, locked on the sender's phone and opened on the other's
-- (Zsolt: "direct messaging should be secure like a whatsapp message"). This database holds only locked text: it knows who wrote to
-- whom and when, never what. The locks are made and opened in web/dmlock.js; the private keys never leave the phone.
-- Nobody reads these tables directly: row security is on with no policies, and the functions below are the only door.
begin;

create table public.dm_devices (
  id uuid primary key,
  person_id uuid not null references public.people(id) on delete cascade,
  box_key text not null check (length(box_key) between 80 and 200),
  sign_key text not null check (length(sign_key) between 80 and 200),
  label text not null default '' check (length(label) <= 40),
  created_at timestamptz not null default now(),
  seen_at timestamptz not null default now(),
  gone_at timestamptz
);
create index dm_devices_person on public.dm_devices (person_id);
create table public.dm_pairs (
  id uuid primary key default gen_random_uuid(),
  a_id uuid not null references public.people(id) on delete cascade,
  b_id uuid not null references public.people(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (a_id < b_id),
  unique (a_id, b_id)
);
create index dm_pairs_b on public.dm_pairs (b_id);
create table public.dm_state (
  pair_id uuid not null references public.dm_pairs(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  last_read_at timestamptz,
  muted boolean not null default false,
  blocked boolean not null default false,
  primary key (pair_id, person_id)
);
create table public.dm_messages (
  id uuid primary key,
  pair_id uuid not null references public.dm_pairs(id) on delete cascade,
  by_id uuid not null references public.people(id) on delete cascade,
  device_id uuid not null references public.dm_devices(id) on delete cascade,
  eph text, iv text, cipher text, sig text,
  keys jsonb,
  created_at timestamptz not null default clock_timestamp(),
  gone_at timestamptz
);
create index dm_messages_pair on public.dm_messages (pair_id, created_at desc);
create index dm_messages_by on public.dm_messages (by_id, created_at desc);

do $x$ declare t text; begin
  foreach t in array array['dm_devices', 'dm_pairs', 'dm_state', 'dm_messages'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
  end loop;
end $x$;

-- Whom may I write to first: the people I work with, group HR, and the people I may put in a group. Anyone may answer.
create function app.dm_may(me_ uuid, other uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select me_ <> other and exists (select 1 from public.people o where o.id = other and not o.is_system and (o.end_date is null or o.end_date >= (now() at time zone 'Europe/Belgrade')::date))
    and (app.chat_hr(other) or app.chat_may_add(me_, other)
         or exists (select 1 from public.restaurants r where r.kind = 'restaurant' and app.works_at(me_, r.id) and app.works_at(other, r.id)))
$f$;
create function app.dm_pair(p_pair uuid) returns public.dm_pairs language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.dm_pairs; me_ uuid := app.chat_me();
begin
  select * into r from public.dm_pairs where id = p_pair and me_ in (a_id, b_id);
  if r.id is null then raise exception 'You are not in this conversation' using errcode = '42501'; end if;
  return r;
end $f$;
create function app.dm_here(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.people p where p.id = pid and not p.is_system and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date))
$f$;
-- A phone not opened for 60 days gets no new messages.
create function app.dm_live(pid uuid) returns setof public.dm_devices language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select * from public.dm_devices d where d.person_id = pid and d.gone_at is null and d.seen_at > now() - interval '60 days'
$f$;
create function app.dm_unread(p_pair uuid, me_ uuid) returns integer language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select count(*)::int from (select 1 from public.dm_messages m where m.pair_id = p_pair and m.by_id <> me_ and m.gone_at is null
    and m.created_at > coalesce((select s.last_read_at from public.dm_state s where s.pair_id = p_pair and s.person_id = me_), '-infinity') limit 100) x
$f$;

-- This phone: its public keys. Four phones or computers at most; the one not used for longest makes room.
create function public.dm_device(p_id uuid, p_box text, p_sign text, p_label text) returns boolean language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); d public.dm_devices;
begin
  select * into d from public.dm_devices where id = p_id;
  if d.id is not null then
    if d.person_id <> me_ or d.box_key <> p_box or d.sign_key <> p_sign then raise exception 'This phone belongs to someone else' using errcode = '42501'; end if;
    if d.gone_at is not null then return false; end if;
    update public.dm_devices set seen_at = now() where id = p_id and seen_at < now() - interval '1 hour';
    return true;
  end if;
  if (select count(*) from public.dm_devices where person_id = me_ and created_at > now() - interval '1 day') >= 10 then raise exception 'Too many new phones today. Try again tomorrow.' using errcode = '54000'; end if;
  insert into public.dm_devices (id, person_id, box_key, sign_key, label) values (p_id, me_, p_box, p_sign, left(coalesce(p_label, ''), 40));
  update public.dm_devices set gone_at = now() where person_id = me_ and gone_at is null
    and id not in (select x.id from public.dm_devices x where x.person_id = me_ and x.gone_at is null order by x.id = p_id desc, x.seen_at desc limit 4);
  return true;
end $f$;
create function public.dm_my_devices() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'label', d.label, 'at', d.created_at, 'seen', d.seen_at) order by d.seen_at desc), '[]') from app.dm_live(me_) d);
end $f$;
create function public.dm_device_off(p_id uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin update public.dm_devices set gone_at = now() where id = p_id and person_id = me_ and gone_at is null; end $f$;

create function public.dm_list() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'who', p.full_name, 'at', l.at, 'unread', case when coalesce(s.blocked, false) then 0 else app.dm_unread(r.id, me_) end,
      'muted', coalesce(s.muted, false), 'blocked', coalesce(s.blocked, false)) order by l.at desc), '[]')
    from public.dm_pairs r join public.people p on p.id = case when r.a_id = me_ then r.b_id else r.a_id end
    left join public.dm_state s on s.pair_id = r.id and s.person_id = me_
    join lateral (select max(m.created_at) at from public.dm_messages m where m.pair_id = r.id) l on l.at is not null
    where me_ in (r.a_id, r.b_id));
end $f$;
create function public.dm_people() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'place', r.name, 'ready', exists (select 1 from app.dm_live(p.id)),
      'role', case when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate chef' when app.chat_lead(p.id, null) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from public.people p join public.restaurants r on r.id = p.restaurant_id where app.dm_may(me_, p.id));
end $f$;
create function public.dm_start(p_person uuid) returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); x uuid;
begin
  select id into x from public.dm_pairs where a_id = least(me_, p_person) and b_id = greatest(me_, p_person);
  if x is not null then return x; end if;
  if not coalesce(app.dm_may(me_, p_person), false) then raise exception 'You cannot write to this person' using errcode = '42501'; end if;
  insert into public.dm_pairs (a_id, b_id) values (least(me_, p_person), greatest(me_, p_person)) on conflict (a_id, b_id) do nothing;
  select id into x from public.dm_pairs where a_id = least(me_, p_person) and b_id = greatest(me_, p_person);
  return x;
end $f$;
-- The locked messages, newest 40, each with the wrapped keys for my own phones only, and the public keys of both people.
create function public.dm_open(p_pair uuid, p_before timestamptz default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.dm_pairs := app.dm_pair(p_pair); o uuid := case when r.a_id = me_ then r.b_id else r.a_id end; res jsonb; oldest timestamptz; s public.dm_state;
begin
  select * into s from public.dm_state where pair_id = r.id and person_id = me_;
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'by', m.by_id, 'device', m.device_id, 'at', m.created_at, 'gone', m.gone_at is not null, 'eph', m.eph, 'iv', m.iv, 'cipher', m.cipher, 'sig', m.sig,
        'keys', (select jsonb_object_agg(k.key, k.value) from jsonb_each(m.keys) k join public.dm_devices d on d.id::text = k.key and d.person_id = me_)) order by m.created_at), '[]'), min(m.created_at) into res, oldest
    from (select * from public.dm_messages x where x.pair_id = r.id and (p_before is null or x.created_at < p_before) order by x.created_at desc limit 40) m;
  return jsonb_build_object('id', r.id, 'kind', 'dm', 'me', me_, 'other', o, 'who', (select full_name from public.people where id = o), 'hr', app.chat_hr(o), 'here', app.dm_here(o),
    'muted', coalesce(s.muted, false), 'blocked', coalesce(s.blocked, false), 'since', s.last_read_at, 'messages', res,
    'devices', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'person', d.person_id, 'box', d.box_key, 'sign', d.sign_key, 'at', d.created_at, 'live', d.gone_at is null and d.seen_at > now() - interval '60 days') order by d.created_at), '[]')
                from public.dm_devices d where d.person_id in (me_, o)),
    'more', exists (select 1 from public.dm_messages x where x.pair_id = r.id and x.created_at < oldest));
end $f$;
create function public.dm_send(p_id uuid, p_pair uuid, p_device uuid, p_eph text, p_iv text, p_cipher text, p_sig text, p_keys jsonb) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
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
  -- a sound only while at work, once until read, and never a word of what was written
  if app.chat_awake(o) and not exists (select 1 from public.dm_state where pair_id = r.id and person_id = o and muted)
     and not exists (select 1 from public.notifications n where n.person_id = o and n.kind = 'chat' and n.ref = r.id::text and n.read_at is null) then
    who := (select full_name from public.people where id = me_);
    perform app.notify(o, 'chat', r.id::text, 'Private message', 'From ' || who, 'Privatna poruka', 'Šalje ' || who, '#/messages?d=' || r.id);
  end if;
end $f$;
create function public.dm_read(p_pair uuid, p_at timestamptz) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.dm_pairs := app.dm_pair(p_pair); t timestamptz := least(coalesce(p_at, now()), clock_timestamp());
begin
  insert into public.dm_state as s (pair_id, person_id, last_read_at) values (r.id, me_, t) on conflict (pair_id, person_id) do update set last_read_at = greatest(s.last_read_at, excluded.last_read_at);
  update public.notifications n set read_at = now() where n.person_id = me_ and n.kind = 'chat' and n.read_at is null and n.url = '#/messages?d=' || r.id;
end $f$;
create function public.dm_gone(p_msg uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  update public.dm_messages set eph = null, iv = null, cipher = null, sig = null, keys = null, gone_at = now() where id = p_msg and by_id = me_ and gone_at is null;
  if not found then raise exception 'You can only take back your own message' using errcode = '42501'; end if;
end $f$;
create function public.dm_set(p_pair uuid, p_muted boolean, p_blocked boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.dm_pairs := app.dm_pair(p_pair);
begin
  insert into public.dm_state as s (pair_id, person_id, muted, blocked) values (r.id, me_, coalesce(p_muted, false), coalesce(p_blocked, false))
    on conflict (pair_id, person_id) do update set muted = excluded.muted, blocked = excluded.blocked;
end $f$;

-- The number beside Messages counts both.
create or replace function public.chat_count() returns integer language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(sum(app.chat_unread(r, me.id)), 0)::int
    + (select coalesce(sum(app.dm_unread(d.id, x.id)), 0)::int from (select app.chat_me() id) x join public.dm_pairs d on x.id in (d.a_id, d.b_id)
       where not exists (select 1 from public.dm_state z where z.pair_id = d.id and z.person_id = x.id and (z.muted or z.blocked)))
  from (select app.chat_me() id) me, public.chat_rooms r
  left join lateral (select 1 as muted from public.chat_state s where s.room_id = r.id and s.person_id = (select app.chat_me()) and s.muted) z on true
  where exists (select 1 from public.chat_messages m where m.room_id = r.id and m.created_at > app.chat_since(r, me.id)) and z.muted is null and app.chat_in(r, me.id)
$f$;
create or replace function app.chat_nightly() returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  delete from public.chat_messages where created_at < now() - interval '12 months';
  delete from public.chat_rooms r where r.kind = 'group' and r.ends_on < current_date - 365;
  delete from public.dm_messages where created_at < now() - interval '12 months';
end $f$;

-- A PIN or a manager's sign-in reset by someone else, or a phone reported lost: the old phones get no new private messages.
create function app.dm_phones_off() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if current_setting('app.linking', true) = 'on' then return new; end if;
  if new.set_by is not null and new.set_by <> new.person_id and (tg_op = 'INSERT' or new.set_at is distinct from old.set_at) then
    update public.dm_devices set gone_at = now() where person_id = new.person_id and gone_at is null;
  end if;
  return new;
end $f$;
create trigger zz_dm_phones_off after insert or update on public.staff_pins for each row execute function app.dm_phones_off();
do $x$ declare f regprocedure; s text; a text := '  return true;' || E'\nend'; begin
  foreach f in array array['public.start_login_reset(uuid)', 'public.start_phone_reset(uuid,text)']::regprocedure[] loop
    s := pg_get_functiondef(f);
    if strpos(s, a) = 0 then raise exception '% changed', f; end if;
    execute replace(s, a, '  update public.dm_devices set gone_at = now() where person_id = pid and gone_at is null;' || E'\n' || a);
  end loop;
end $x$;

-- My data: to whom and when. What was written can only be read on the phones of the two people.
do $x$ declare s text := pg_get_functiondef('app.my_data_of(uuid)'::regprocedure); a text := '''exported_at'', now(),'; begin
  if strpos(s, a) = 0 then raise exception 'my_data_of changed'; end if;
  execute replace(s, a, a || E'\n    ''private_messages'', (select coalesce(jsonb_agg(jsonb_build_object(''at'', dm.created_at, ''with'', op.full_name, ''from_me'', dm.by_id = pid) order by dm.created_at), ''[]'')
                 from public.dm_messages dm join public.dm_pairs dp on dp.id = dm.pair_id join public.people op on op.id = case when dp.a_id = pid then dp.b_id else dp.a_id end where pid in (dp.a_id, dp.b_id)),');
end $x$;

do $x$ declare f record; begin
  for f in select p.oid::regprocedure::text n, ns.nspname s from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace where p.proname like 'dm\_%' and ns.nspname in ('app', 'public') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.n);
    if f.s = 'public' then execute format('grant execute on function %s to authenticated', f.n); end if;
  end loop;
end $x$;
commit;
