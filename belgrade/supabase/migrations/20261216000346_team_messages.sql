-- 346 (24 Dec 2026): Messages, part 1 (Zsolt: "lets build it then we modify on the go"). Groups that fill themselves from people, roles and
-- the rota, groups made by hand, announcements with a read count, and Ask HR. Private messages between two people come later, locked.
-- Nobody reads these tables directly: row security is on with no policies, and the functions below are the only door.
begin;

create table public.chat_rooms (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('news', 'shift', 'menu', 'kitchen', 'service', 'managers', 'team', 'leaders', 'office', 'ask', 'group')),
  restaurant_id uuid references public.restaurants(id) on delete cascade,
  person_id uuid references public.people(id) on delete cascade,
  name text check (name is null or length(btrim(name)) between 2 and 40),
  ends_on date,
  created_by uuid references public.people(id) on delete set null,
  created_at timestamptz not null default now(),
  check ((kind = 'ask') = (person_id is not null)),
  check ((kind = 'group') = (name is not null)),
  check ((kind in ('news', 'shift', 'menu', 'kitchen', 'service', 'managers', 'team')) = (restaurant_id is not null))
);
create unique index chat_rooms_auto on public.chat_rooms (kind, coalesce(restaurant_id, '00000000-0000-0000-0000-000000000000')) where kind not in ('ask', 'group');
create unique index chat_rooms_ask on public.chat_rooms (person_id) where kind = 'ask';

create table public.chat_members (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.chat_rooms(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  added_by uuid references public.people(id) on delete set null,
  added_at timestamptz not null default now(),
  unique (room_id, person_id)
);
create index chat_members_person on public.chat_members (person_id);

create table public.chat_state (
  room_id uuid not null references public.chat_rooms(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  last_read_at timestamptz,
  muted boolean not null default false,
  left_at timestamptz,
  primary key (room_id, person_id)
);

create table public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.chat_rooms(id) on delete cascade,
  by_id uuid references public.people(id) on delete set null,
  kind text not null default 'msg' check (kind in ('msg', 'made', 'added', 'removed', 'left')),
  about_id uuid references public.people(id) on delete set null,
  body text not null default '' check (length(body) <= 2000),
  reply_to uuid references public.chat_messages(id) on delete cascade,
  audience text check (audience in ('all', 'shift', 'kitchen', 'service')),
  ask_read boolean not null default false,
  urgent boolean not null default false,
  mentions uuid[] not null default '{}',
  task_id uuid references public.tasks(id) on delete set null,
  created_at timestamptz not null default clock_timestamp(),
  pinned_at timestamptz,
  deleted_at timestamptz,
  deleted_by uuid references public.people(id) on delete set null
);
create index chat_messages_room on public.chat_messages (room_id, created_at desc);
create index chat_messages_reply on public.chat_messages (reply_to) where reply_to is not null;
create index chat_messages_by on public.chat_messages (by_id, created_at desc);

-- who an announcement was for, and who has read it
create table public.chat_receipts (
  message_id uuid not null references public.chat_messages(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  read_at timestamptz,
  primary key (message_id, person_id)
);
create table public.chat_likes (
  message_id uuid not null references public.chat_messages(id) on delete cascade,
  person_id uuid not null references public.people(id) on delete cascade,
  at timestamptz not null default now(),
  primary key (message_id, person_id)
);

do $x$ declare t text; begin
  foreach t in array array['chat_rooms', 'chat_members', 'chat_state', 'chat_messages', 'chat_receipts', 'chat_likes'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
  end loop;
end $x$;

-- The change log shows who made a group and who was added or taken out, never what was written, and never that someone asked HR.
create trigger audit_i after insert on public.chat_rooms for each row when (new.kind = 'group') execute function app.audit();
create trigger audit_u after update on public.chat_rooms for each row when (new.kind = 'group') execute function app.audit();
create trigger audit after insert or delete on public.chat_members for each row execute function app.audit();

-- ------------------------------------------------------------------ who is who
-- The signed-in person, for messages: working here today, and with the strong sign-in when their role asks for one.
create function app.chat_me() returns uuid language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare p public.people;
begin
  select * into p from public.people where user_id = auth.uid();
  if p.id is null or p.is_system or p.end_date < (now() at time zone 'Europe/Belgrade')::date then raise exception 'You do not have access to messages' using errcode = '42501'; end if;
  if not app.strong_session() and exists (select 1 from public.role_assignments ra where ra.person_id = p.id and ra.role::text <> 'staff' and app.role_live(ra)) then
    raise exception 'Sign in with your password and code first' using errcode = '42501'; end if;
  return p.id;
end $f$;
create function app.chat_lead(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('gm', 'manager') and (rid is null or ra.restaurant_id = rid) and app.role_live(ra))
$f$;
create function app.chat_top(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('owner', 'ceo', 'group_hr') and app.role_live(ra))
$f$;
create function app.chat_hr(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text = 'group_hr' and app.role_live(ra))
$f$;
create function app.chat_side(pid uuid) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select case when d.section = 'BOH' then 'kitchen' when d.name <> 'Management' then 'service' end
  from public.people p join public.departments d on d.id = p.department_id where p.id = pid
$f$;
-- The working day starts at 06:00, like the rest of the app.
create function app.chat_day() returns date language sql stable set search_path to 'public', 'pg_temp' as $f$ select ((now() at time zone 'Europe/Belgrade') - interval '6 hours')::date $f$;
create function app.chat_day_start() returns timestamptz language sql stable set search_path to 'public', 'pg_temp' as $f$ select (app.chat_day() + time '06:00') at time zone 'Europe/Belgrade' $f$;
create function app.chat_works_today(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.shifts s where s.person_id = pid and s.restaurant_id = rid and s.work_date = app.chat_day() and s.kind = 'work'
                   and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id))
      or exists (select 1 from public.clock_entries c where c.person_id = pid and c.restaurant_id = rid and c.work_date = app.chat_day())
$f$;
-- A sound only while someone is at work. People without shifts (head office): 08:00 to 20:00.
create function app.chat_awake(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.clock_entries c where c.person_id = pid and c.out_at is null and c.in_at > now() - interval '18 hours')
      or exists (select 1 from public.shifts s where s.person_id = pid and s.kind = 'work' and s.work_date between app.chat_day() - 1 and app.chat_day() + 1
                   and (now() at time zone 'Europe/Belgrade') between s.start_at - interval '30 minutes' and s.end_at
                   and app.shift_out(s.restaurant_id, s.work_date, s.department_id, s.person_id))
      or (exists (select 1 from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id = pid and (p.off_rota or r.kind = 'head_office'))
          and extract(hour from now() at time zone 'Europe/Belgrade') between 8 and 19)
$f$;

-- The one rule for who is in a room; everything else asks here.
create function app.chat_in(r public.chat_rooms, pid uuid) returns boolean language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare p public.people; rid uuid := r.restaurant_id;
begin
  select * into p from public.people where id = pid;
  if p.id is null or p.is_system or p.end_date < (now() at time zone 'Europe/Belgrade')::date then return false; end if;
  if rid is not null and exists (select 1 from public.restaurants x where x.id = rid and x.closed_on < (now() at time zone 'Europe/Belgrade')::date) then return false; end if;
  return coalesce(case r.kind
    when 'news' then app.works_at(pid, rid) or app.chat_top(pid)
    when 'shift' then app.chat_works_today(pid, rid) or app.chat_lead(pid, rid)
    when 'menu' then app.works_at(pid, rid) or p.group_chef
    when 'kitchen' then (app.works_at(pid, rid) and app.chat_side(pid) = 'kitchen') or app.chat_lead(pid, rid) or p.group_chef
    when 'service' then (app.works_at(pid, rid) and app.chat_side(pid) = 'service') or app.chat_lead(pid, rid)
    when 'managers' then app.chat_lead(pid, rid) or (p.head_chef and p.restaurant_id = rid)
    when 'team' then app.works_at(pid, rid) and not exists (select 1 from public.chat_state s where s.room_id = r.id and s.person_id = pid and s.left_at is not null)
    when 'leaders' then app.chat_lead(pid, null) or p.head_chef or p.group_chef or app.chat_top(pid)
    when 'office' then app.chat_top(pid)
    when 'ask' then r.person_id = pid or app.chat_hr(pid)
    when 'group' then exists (select 1 from public.chat_members m where m.room_id = r.id and m.person_id = pid)
  end, false);
end $f$;
create function app.chat_people(r public.chat_rooms) returns setof uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select p.id from public.people p where not p.is_system and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date) and app.chat_in(r, p.id)
$f$;
create function app.chat_open_group(r public.chat_rooms) returns boolean language sql stable set search_path to 'public', 'pg_temp' as $f$
  select r.ends_on is null or r.ends_on >= (now() at time zone 'Europe/Belgrade')::date
$f$;
create function app.chat_may_write(r public.chat_rooms, pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.chat_in(r, pid) and app.chat_open_group(r) and case r.kind
    when 'news' then app.chat_lead(pid, r.restaurant_id) or app.chat_top(pid)
    when 'menu' then app.chat_lead(pid, r.restaurant_id) or exists (select 1 from public.people p where p.id = pid and (p.group_chef or ((p.head_chef or p.sous_chef) and p.restaurant_id = r.restaurant_id)))
    else true end
$f$;
-- Managers, chefs, group HR and owners make groups and may mark a message urgent.
create function app.chat_boss(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.chat_lead(pid, null) or app.chat_top(pid) or exists (select 1 from public.people p where p.id = pid and (p.head_chef or p.sous_chef or p.group_chef))
$f$;
-- Whom may I add: the people of my restaurants and every leader; group HR, owners and the corporate chef: everyone.
create function app.chat_may_add(pid uuid, other uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.chat_boss(pid) and exists (select 1 from public.people o where o.id = other and not o.is_system and (o.end_date is null or o.end_date >= (now() at time zone 'Europe/Belgrade')::date)
    and (app.chat_top(pid) or app.chat_boss(other) or exists (select 1 from public.people p where p.id = pid and (p.group_chef or ((p.head_chef or p.sous_chef) and app.works_at(other, p.restaurant_id))))
         or exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('gm', 'manager') and app.role_live(ra) and app.works_at(other, ra.restaurant_id))))
$f$;
-- One announcement can be for part of the team: the others never see it.
create function app.chat_sees(m public.chat_messages, r public.chat_rooms, pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select (r.kind <> 'shift' or m.created_at >= app.chat_day_start())
     and (m.audience is null or m.audience = 'all' or m.by_id = pid or app.chat_lead(pid, r.restaurant_id) or app.chat_top(pid)
          or exists (select 1 from public.chat_receipts c where c.message_id = m.id and c.person_id = pid))
$f$;
create function app.chat_room(p_room uuid) returns public.chat_rooms language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.chat_rooms;
begin
  select * into r from public.chat_rooms where id = p_room;
  if r.id is null or not app.chat_in(r, app.chat_me()) then raise exception 'You are not in this group' using errcode = '42501'; end if;
  return r;
end $f$;
create function app.chat_since(r public.chat_rooms, pid uuid) returns timestamptz language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce((select s.last_read_at from public.chat_state s where s.room_id = r.id and s.person_id = pid),
                  (select m.added_at from public.chat_members m where m.room_id = r.id and m.person_id = pid),
                  greatest(r.created_at, (select p.created_at from public.people p where p.id = pid)))
$f$;
create function app.chat_unread(r public.chat_rooms, pid uuid) returns integer language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select count(*)::int from (select 1 from public.chat_messages m where m.room_id = r.id and m.created_at > app.chat_since(r, pid) and m.kind = 'msg'
    and m.by_id is distinct from pid and m.deleted_at is null and app.chat_sees(m, r, pid) limit 100) x
$f$;
create function app.chat_name(r public.chat_rooms, sr boolean) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select case r.kind when 'news' then case when sr then 'Obaveštenja' else 'Announcements' end when 'shift' then case when sr then 'Današnja smena' else 'Today''s shift' end
    when 'menu' then case when sr then 'Meni danas' else 'Menu today' end when 'kitchen' then case when sr then 'Kuhinja' else 'Kitchen' end
    when 'service' then case when sr then 'Sala i bar' else 'Service' end when 'managers' then case when sr then 'Menadžeri' else 'Managers' end
    when 'team' then case when sr then 'Ekipa' else 'Team room' end when 'leaders' then case when sr then 'Vođe restorana' else 'Restaurant leaders' end
    when 'office' then case when sr then 'Uprava' else 'Head office' end when 'ask' then case when sr then 'Pitaj HR' else 'Ask HR' end else r.name end
$f$;

-- Tell the people in the room. Quiet by design: only while at work, once until they read the room; urgent always.
create function app.chat_tell(m public.chat_messages, r public.chat_rooms) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare x record; who text := (select full_name from public.people where id = m.by_id); direct boolean;
begin
  for x in select t.pid, coalesce(s.muted, false) as muted from app.chat_people(r) t(pid) left join public.chat_state s on s.room_id = r.id and s.person_id = t.pid where t.pid is distinct from m.by_id loop
    direct := x.pid = any (m.mentions) or exists (select 1 from public.chat_messages o where o.id = m.reply_to and o.by_id = x.pid);
    continue when not app.chat_sees(m, r, x.pid);
    if not m.urgent then
      continue when (x.muted or r.kind = 'team') and not direct;
      continue when not app.chat_awake(x.pid);
      continue when not direct and exists (select 1 from public.notifications n where n.person_id = x.pid and n.kind = 'chat' and n.ref = r.id::text and n.read_at is null);
    end if;
    perform app.notify(x.pid, 'chat', case when m.urgent or direct then m.id::text else r.id::text end,
      case when m.urgent then 'Urgent: ' else '' end || app.chat_name(r, false), case when direct then 'For you, from ' else 'New message from ' end || coalesce(who, '?'),
      case when m.urgent then 'Hitno: ' else '' end || app.chat_name(r, true), case when direct then 'Za tebe, šalje ' else 'Nova poruka, šalje ' end || coalesce(who, '?'), '#/messages?c=' || r.id);
  end loop;
end $f$;

-- ------------------------------------------------------------------ what the page calls
create function public.chat_list() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  return jsonb_build_object('may_group', app.chat_boss(me_), 'may_news', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name) order by x.name), '[]')
      from public.restaurants x where x.kind = 'restaurant' and x.active and (x.closed_on is null or x.closed_on >= current_date) and (app.chat_lead(me_, x.id) or app.chat_top(me_))),
    'ask', not app.chat_hr(me_), 'team_left', exists (select 1 from public.chat_state s join public.chat_rooms r on r.id = s.room_id where s.person_id = me_ and r.kind = 'team' and s.left_at is not null and app.works_at(me_, r.restaurant_id)), 'rooms', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'rid', r.restaurant_id, 'place', x.name, 'name', r.name,
        'who', case when r.kind = 'ask' and r.person_id <> me_ then (select full_name from public.people where id = r.person_id) end,
        'mine', r.person_id = me_, 'ends_on', r.ends_on, 'closed', not app.chat_open_group(r), 'write', app.chat_may_write(r, me_), 'muted', coalesce(s.muted, false),
        'unread', app.chat_unread(r, me_), 'last', l.j) order by r.created_at, r.id), '[]')
      from public.chat_rooms r left join public.restaurants x on x.id = r.restaurant_id left join public.chat_state s on s.room_id = r.id and s.person_id = me_
      left join lateral (select jsonb_build_object('at', m.created_at, 'by', p.full_name, 'text', case when m.deleted_at is null then left(m.body, 90) end) j
        from public.chat_messages m left join public.people p on p.id = m.by_id where m.room_id = r.id and m.kind = 'msg' and app.chat_sees(m, r, me_) order by m.created_at desc limit 1) l on true
      where app.chat_in(r, me_) and (r.ends_on is null or r.ends_on >= current_date - 30) and (r.kind <> 'ask' or r.person_id = me_ or l.j is not null)));
end $f$;
-- For the number beside Messages: cheap enough to ask every half minute.
create function public.chat_count() returns integer language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select coalesce(sum(app.chat_unread(r, me.id)), 0)::int from (select app.chat_me() id) me, public.chat_rooms r
  left join lateral (select 1 as muted from public.chat_state s where s.room_id = r.id and s.person_id = (select app.chat_me()) and s.muted) z on true
  where exists (select 1 from public.chat_messages m where m.room_id = r.id and m.created_at > app.chat_since(r, me.id)) and z.muted is null and app.chat_in(r, me.id)
$f$;

create function app.chat_msg_json(m public.chat_messages, r public.chat_rooms, me_ uuid) returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select jsonb_build_object('id', m.id, 'kind', m.kind, 'by', m.by_id, 'name', p.full_name, 'about', a.full_name, 'text', case when m.deleted_at is null then m.body end, 'gone', m.deleted_at is not null,
    'at', m.created_at, 'reply_to', m.reply_to, 'audience', m.audience, 'urgent', m.urgent, 'mentions', m.mentions, 'task', m.task_id is not null, 'pinned', m.pinned_at is not null,
    'likes', (select count(*) from public.chat_likes k where k.message_id = m.id), 'liked', exists (select 1 from public.chat_likes k where k.message_id = m.id and k.person_id = me_),
    'ask_read', m.ask_read, 'my_read', (select c.read_at is not null from public.chat_receipts c where c.message_id = m.id and c.person_id = me_),
    'reads', case when m.audience is not null and (m.by_id = me_ or app.chat_lead(me_, r.restaurant_id) or app.chat_top(me_)) then
      (select jsonb_build_object('n', count(*) filter (where c.read_at is not null), 'of', count(*)) from public.chat_receipts c where c.message_id = m.id) end)
  from (select 1) o left join public.people p on p.id = m.by_id left join public.people a on a.id = m.about_id
$f$;
-- A page of 40: the newest, or those before a moment. Replies travel with the message they answer.
create function public.chat_open(p_room uuid, p_before timestamptz default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.chat_rooms := app.chat_room(p_room); res jsonb; oldest timestamptz;
begin
  select coalesce(jsonb_agg(app.chat_msg_json(m, r, me_) order by m.created_at), '[]'), min(m.created_at) into res, oldest
    from (select * from public.chat_messages x where x.room_id = r.id and x.reply_to is null and (p_before is null or x.created_at < p_before) and app.chat_sees(x, r, me_) order by x.created_at desc limit 40) m;
  return jsonb_build_object('id', r.id, 'kind', r.kind, 'name', r.name, 'rid', r.restaurant_id, 'place', (select name from public.restaurants where id = r.restaurant_id),
    'who', case when r.kind = 'ask' and r.person_id <> me_ then (select full_name from public.people where id = r.person_id) end, 'mine', r.person_id = me_, 'ends_on', r.ends_on,
    'closed', not app.chat_open_group(r), 'write', app.chat_may_write(r, me_), 'boss', app.chat_boss(me_), 'mod', r.restaurant_id is not null and app.chat_lead(me_, r.restaurant_id),
    'manage', r.kind = 'group' and (app.chat_boss(me_) or r.created_by = me_), 'muted', coalesce((select s.muted from public.chat_state s where s.room_id = r.id and s.person_id = me_), false),
    'since', app.chat_since(r, me_), 'people', (select count(*) from app.chat_people(r)), 'messages', res,
    'replies', (select coalesce(jsonb_agg(app.chat_msg_json(m, r, me_) order by m.created_at), '[]') from public.chat_messages m where m.room_id = r.id and m.reply_to in (select (j ->> 'id')::uuid from jsonb_array_elements(res) j)),
    'pins', (select coalesce(jsonb_agg(app.chat_msg_json(m, r, me_) order by m.pinned_at desc), '[]') from public.chat_messages m where m.room_id = r.id and m.pinned_at is not null and m.deleted_at is null and app.chat_sees(m, r, me_)),
    'more', exists (select 1 from public.chat_messages x where x.room_id = r.id and x.reply_to is null and x.created_at < oldest and app.chat_sees(x, r, me_)));
end $f$;
-- Read up to here. Quiet announcements count as read when seen; the others wait for "I've read it".
create function public.chat_read(p_room uuid, p_at timestamptz) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.chat_rooms := app.chat_room(p_room); t timestamptz := least(coalesce(p_at, now()), clock_timestamp());
begin
  insert into public.chat_state as s (room_id, person_id, last_read_at) values (r.id, me_, t)
    on conflict (room_id, person_id) do update set last_read_at = greatest(s.last_read_at, excluded.last_read_at);
  if r.kind = 'news' then
    update public.chat_receipts c set read_at = now() from public.chat_messages m where c.message_id = m.id and m.room_id = r.id and c.person_id = me_ and c.read_at is null and not m.ask_read and m.created_at <= t;
  end if;
  update public.notifications n set read_at = now() where n.person_id = me_ and n.kind = 'chat' and n.read_at is null and n.url = '#/messages?c=' || r.id;
end $f$;

create function app.chat_put(p_id uuid, r public.chat_rooms, me_ uuid, p_body text, p_reply uuid, p_audience text, p_ask boolean, p_urgent boolean, p_mentions uuid[]) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages; b text := btrim(coalesce(p_body, ''), E' \n\r\t'); o public.chat_messages; men uuid[];
begin
  if exists (select 1 from public.chat_messages where id = p_id) then return p_id; end if;   -- the same message sent again after a lost connection
  if b = '' then raise exception 'Write a message first' using errcode = '22023'; end if;
  if length(b) > 2000 then raise exception 'This message is too long' using errcode = '22023'; end if;
  if (select count(*) from public.chat_messages where by_id = me_ and created_at > now() - interval '1 minute') >= 30 then raise exception 'Too many messages at once. Wait a minute.' using errcode = '54000'; end if;
  if p_reply is not null then
    select * into o from public.chat_messages where id = p_reply and room_id = r.id;
    if o.id is null or o.deleted_at is not null or not app.chat_sees(o, r, me_) then raise exception 'That message is no longer there' using errcode = '22023'; end if;
  end if;
  select coalesce(array_agg(distinct u.x), '{}') into men from (select unnest(p_mentions) x limit 60) u where app.chat_in(r, u.x);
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
end $f$;
create function public.chat_send(p_id uuid, p_room uuid, p_body text, p_reply uuid default null, p_urgent boolean default false, p_mentions uuid[] default '{}', p_shift boolean default false) returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.chat_rooms := app.chat_room(p_room); men uuid[] := coalesce(p_mentions, '{}');
begin
  if r.kind = 'news' and p_reply is null then raise exception 'Use Message to staff for this' using errcode = '22023'; end if;
  if not app.chat_may_write(r, me_) then raise exception 'You can read here, but not write' using errcode = '42501'; end if;
  if p_shift and r.restaurant_id is not null then
    men := men || array(select t.pid from app.chat_people(r) t(pid) where app.chat_works_today(t.pid, r.restaurant_id));
  end if;
  return app.chat_put(p_id, r, me_, p_body, p_reply, null, false, p_urgent, men);
end $f$;
-- Message to staff: one per restaurant, so each manager sees who of their own team has read it.
create function public.chat_announce(p_ids uuid[], p_rests uuid[], p_audience text, p_body text, p_ask boolean default false, p_urgent boolean default false) returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.chat_rooms; n int := 0; i int; mid uuid; total int := 0;
begin
  if coalesce(cardinality(p_rests), 0) = 0 or cardinality(p_rests) > 50 or cardinality(p_ids) is distinct from cardinality(p_rests) then raise exception 'Pick a restaurant' using errcode = '22023'; end if;
  if p_audience is null or p_audience not in ('all', 'shift', 'kitchen', 'service') then raise exception 'Pick who it is for' using errcode = '22023'; end if;
  for i in 1 .. cardinality(p_rests) loop
    select * into r from public.chat_rooms where kind = 'news' and restaurant_id = p_rests[i];
    if r.id is null or not app.chat_may_write(r, me_) then raise exception 'You cannot write to this restaurant' using errcode = '42501'; end if;
    mid := app.chat_put(p_ids[i], r, me_, p_body, null, p_audience, p_ask, p_urgent, '{}');
    select count(*) into n from public.chat_receipts where message_id = mid; total := total + n;
  end loop;
  if total = 0 then raise exception 'Nobody is on shift there now' using errcode = '22023'; end if;
  return total;
end $f$;
create function app.chat_message(p_id uuid) returns public.chat_messages language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages; r public.chat_rooms;
begin
  select * into m from public.chat_messages where id = p_id;
  if m.id is not null then select * into r from public.chat_rooms where id = m.room_id; end if;
  if m.id is null or m.deleted_at is not null or not app.chat_in(r, app.chat_me()) or not app.chat_sees(m, r, app.chat_me()) then raise exception 'That message is no longer there' using errcode = '22023'; end if;
  return m;
end $f$;
create function public.chat_ack(p_msg uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg);
begin update public.chat_receipts set read_at = coalesce(read_at, now()) where message_id = m.id and person_id = app.chat_me(); end $f$;
create function public.chat_receipts_of(p_msg uuid) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg); me_ uuid := app.chat_me(); r public.chat_rooms;
begin
  select * into r from public.chat_rooms where id = m.room_id;
  if not (m.by_id = me_ or app.chat_lead(me_, r.restaurant_id) or app.chat_top(me_)) then raise exception 'You cannot see this list' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('name', p.full_name, 'at', c.read_at) order by c.read_at is not null, p.full_name), '[]') from public.chat_receipts c join public.people p on p.id = c.person_id where c.message_id = m.id);
end $f$;
create function public.chat_like(p_msg uuid, p_on boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg);
begin
  if p_on then insert into public.chat_likes (message_id, person_id) values (m.id, app.chat_me()) on conflict do nothing;
  else delete from public.chat_likes where message_id = m.id and person_id = app.chat_me(); end if;
end $f$;
create function public.chat_pin(p_msg uuid, p_on boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg); r public.chat_rooms := app.chat_room(m.room_id);
begin
  if not app.chat_boss(app.chat_me()) or not app.chat_may_write(r, app.chat_me()) then raise exception 'You cannot pin here' using errcode = '42501'; end if;
  if p_on and m.pinned_at is null and (select count(*) from public.chat_messages where room_id = r.id and pinned_at is not null and deleted_at is null) >= 3 then raise exception 'Three messages are pinned already. Take one off first.' using errcode = '22023'; end if;
  update public.chat_messages set pinned_at = case when p_on then now() end where id = m.id;
end $f$;
-- Take a message back: your own, or as a manager anyone's in your restaurant's groups. The words are gone for everyone.
create function public.chat_delete(p_msg uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg); me_ uuid := app.chat_me(); r public.chat_rooms := app.chat_room(m.room_id);
begin
  if m.kind <> 'msg' or not (m.by_id is not distinct from me_ or (r.restaurant_id is not null and app.chat_lead(me_, r.restaurant_id))) then raise exception 'You can only take back your own message' using errcode = '42501'; end if;
  update public.chat_messages set body = '', deleted_at = now(), deleted_by = me_, pinned_at = null where id = m.id;
end $f$;
create function public.chat_task(p_msg uuid, p_task uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare m public.chat_messages := app.chat_message(p_msg);
begin
  if not exists (select 1 from public.tasks t where t.id = p_task and t.created_by = app.chat_me()) then raise exception 'You cannot see this task' using errcode = '42501'; end if;
  update public.chat_messages set task_id = p_task where id = m.id;
end $f$;
create function public.chat_mute(p_room uuid, p_on boolean) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.chat_rooms := app.chat_room(p_room);
begin
  insert into public.chat_state as s (room_id, person_id, last_read_at, muted) values (r.id, app.chat_me(), app.chat_since(r, app.chat_me()), p_on) on conflict (room_id, person_id) do update set muted = excluded.muted;
end $f$;
-- Team room: anyone may leave and come back. A group made by hand: leaving is seen by the others. The rest follow your work.
create function public.chat_leave(p_room uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.chat_rooms := app.chat_room(p_room); me_ uuid := app.chat_me();
begin
  if r.kind = 'team' then
    insert into public.chat_state as s (room_id, person_id, last_read_at, left_at) values (r.id, me_, now(), now()) on conflict (room_id, person_id) do update set left_at = now();
  elsif r.kind = 'group' then
    insert into public.chat_messages (room_id, by_id, kind) values (r.id, me_, 'left');
    delete from public.chat_members where room_id = r.id and person_id = me_;
  else raise exception 'This group follows your work, so you cannot leave it. You can turn its sound off.' using errcode = '22023'; end if;
end $f$;
create function public.chat_back() returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin update public.chat_state s set left_at = null, last_read_at = now() from public.chat_rooms r where r.id = s.room_id and r.kind = 'team' and s.person_id = app.chat_me(); end $f$;
create function public.chat_ask() returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); x uuid;
begin
  if app.chat_hr(me_) then raise exception 'You are group HR yourself' using errcode = '22023'; end if;
  insert into public.chat_rooms (kind, person_id, created_by) values ('ask', me_, me_) on conflict (person_id) where kind = 'ask' do nothing;
  select id into x from public.chat_rooms where kind = 'ask' and person_id = me_;
  return x;
end $f$;
create function public.chat_members_of(p_room uuid) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.chat_rooms := app.chat_room(p_room); me_ uuid := app.chat_me();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'me', p.id = me_, 'photo', p.photo_path,
      'role', case when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate chef' when app.chat_lead(p.id, r.restaurant_id) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from app.chat_people(r) t(pid) join public.people p on p.id = t.pid);
end $f$;
create function public.chat_pick() returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me();
begin
  if not app.chat_boss(me_) then raise exception 'You cannot make groups' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'place', r.name, 'side', case when app.chat_boss(p.id) then 'leaders' else coalesce(app.chat_side(p.id), 'service') end,
      'role', case when app.chat_hr(p.id) then 'Group HR' when app.chat_top(p.id) then 'Owner' when p.group_chef then 'Corporate chef' when app.chat_lead(p.id, null) then 'Manager'
                   when p.head_chef then 'Head chef' when p.sous_chef then 'Sous chef' else coalesce(p.job_title, 'Staff') end) order by p.full_name), '[]')
    from public.people p join public.restaurants r on r.id = p.restaurant_id where p.id <> me_ and app.chat_may_add(me_, p.id));
end $f$;
-- Make a group, or change its name, its last day and its people. Everyone in it sees who came and who went.
create function public.chat_group_save(p_room uuid, p_name text, p_ends date, p_people uuid[]) returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); r public.chat_rooms; n text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')); x uuid; want uuid[];
begin
  if length(n) not between 2 and 40 then raise exception 'Give the group a name, 2 to 40 letters' using errcode = '22023'; end if;
  if p_ends < (now() at time zone 'Europe/Belgrade')::date then raise exception 'The last day cannot be in the past' using errcode = '22023'; end if;
  select coalesce(array_agg(distinct u), '{}') into want from unnest(coalesce(p_people, '{}')) u where u is not null and u <> me_;
  if cardinality(want) > 200 then raise exception 'Too many people for one group' using errcode = '22023'; end if;
  if p_room is null then
    if not app.chat_boss(me_) then raise exception 'You cannot make groups' using errcode = '42501'; end if;
    if cardinality(want) = 0 then raise exception 'Add at least one person' using errcode = '22023'; end if;
    insert into public.chat_rooms (kind, name, ends_on, created_by) values ('group', n, p_ends, me_) returning * into r;
    insert into public.chat_members (room_id, person_id, added_by) values (r.id, me_, me_);
    insert into public.chat_messages (room_id, by_id, kind) values (r.id, me_, 'made');
  else
    r := app.chat_room(p_room);
    if r.kind <> 'group' or not (app.chat_boss(me_) or r.created_by = me_) then raise exception 'You cannot change this group' using errcode = '42501'; end if;
    update public.chat_rooms set name = n, ends_on = p_ends where id = r.id and (name, ends_on) is distinct from (n, p_ends);
    for x in select m.person_id from public.chat_members m where m.room_id = r.id and m.person_id <> me_ and not m.person_id = any (want) loop
      delete from public.chat_members where room_id = r.id and person_id = x;
      insert into public.chat_messages (room_id, by_id, kind, about_id) values (r.id, me_, 'removed', x);
    end loop;
  end if;
  foreach x in array want loop
    continue when exists (select 1 from public.chat_members where room_id = r.id and person_id = x);
    if not app.chat_may_add(me_, x) then raise exception 'You cannot add this person' using errcode = '42501'; end if;
    insert into public.chat_members (room_id, person_id, added_by) values (r.id, x, me_);
    if p_room is not null then insert into public.chat_messages (room_id, by_id, kind, about_id) values (r.id, me_, 'added', x); end if;
    if app.chat_awake(x) then perform app.notify(x, 'chat', r.id::text, n, 'You are in a new group', n, 'Dodat/a si u novu grupu', '#/messages?c=' || r.id); end if;
  end loop;
  return r.id;
end $f$;
create function public.chat_find(p_text text) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare me_ uuid := app.chat_me(); w text := app.chat_plain(btrim(coalesce(p_text, '')));
begin
  if length(w) < 2 then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(x.j order by x.at desc), '[]') from (select jsonb_build_object('room', r.id, 'kind', r.kind, 'rname', r.name, 'place', (select name from public.restaurants where id = r.restaurant_id),
      'id', coalesce(m.reply_to, m.id), 'name', p.full_name, 'text', m.body, 'at', m.created_at) j, m.created_at at
    from (select * from public.chat_rooms c where app.chat_in(c, me_)) r join public.chat_messages m on m.room_id = r.id left join public.people p on p.id = m.by_id
    where m.deleted_at is null and m.kind = 'msg' and strpos(app.chat_plain(m.body || ' ' || coalesce(p.full_name, '')), w) > 0 and app.chat_sees(m, r, me_) order by m.created_at desc limit 40) x);
end $f$;
create function app.chat_plain(t text) returns text language sql immutable set search_path to 'public', 'pg_temp' as $f$
  select replace(translate(lower(coalesce(t, '')), 'čćžš', 'cczs'), 'đ', 'dj')
$f$;

-- Kept 12 months, then gone.
create function app.chat_nightly() returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  delete from public.chat_messages where created_at < now() - interval '12 months';
  delete from public.chat_rooms r where r.kind = 'group' and r.ends_on < current_date - 365;
end $f$;

-- Every restaurant gets its groups by itself.
create function app.chat_rooms_for() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
begin
  if new.kind = 'restaurant' then
    insert into public.chat_rooms (kind, restaurant_id) select k, new.id from unnest(array['news', 'shift', 'menu', 'kitchen', 'service', 'managers', 'team']) k on conflict do nothing;
  end if;
  return new;
end $f$;
create trigger zz_chat_rooms after insert or update of kind on public.restaurants for each row execute function app.chat_rooms_for();
insert into public.chat_rooms (kind, restaurant_id) select k, r.id from public.restaurants r cross join unnest(array['news', 'shift', 'menu', 'kitchen', 'service', 'managers', 'team']) k where r.kind = 'restaurant';
insert into public.chat_rooms (kind) values ('leaders'), ('office');

-- My data: a copy of what I wrote.
do $x$ declare s text := pg_get_functiondef('app.my_data_of(uuid)'::regprocedure); a text := '''exported_at'', now(),'; begin
  if strpos(s, a) = 0 then raise exception 'my_data_of changed'; end if;
  execute replace(s, a, a || E'\n    ''messages'', (select coalesce(jsonb_agg(jsonb_build_object(''at'', cm.created_at, ''group'', app.chat_name(cr, false), ''text'', cm.body) order by cm.created_at), ''[]'')
                 from public.chat_messages cm join public.chat_rooms cr on cr.id = cm.room_id where cm.by_id = pid and cm.kind = ''msg'' and cm.deleted_at is null),');
end $x$;

do $x$ declare f record; begin
  for f in select p.oid::regprocedure::text n, ns.nspname s from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace where p.proname like 'chat\_%' and ns.nspname in ('app', 'public') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.n);
    if f.s = 'public' then execute format('grant execute on function %s to authenticated', f.n); end if;
  end loop;
end $x$;
do $cron$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then perform cron.schedule('belgrade-chat', '40 3 * * *', 'select app.chat_nightly()'); end if;
end $cron$;
commit;
