-- Review round 101: a PIN reset also ends the notifications of the old phone; training stays in the register of the
-- restaurant where it was done; a shift taken off a published rota before a sickness counts for sick pay; a recent
-- reply is kept with the old message it answers.
begin;

do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('public.set_pin(uuid,text)', '  -- a reset signs the person out everywhere' || E'\n',
     '  -- a reset signs the person out everywhere, and the old phone gets no more notifications' || E'\n' ||
     '  if uid is not null then delete from public.push_subscriptions where person_id = pid; end if;' || E'\n'),
    ('app.chat_nightly()', 'delete from public.chat_messages where created_at < now() - interval ''12 months'';',
     'delete from public.chat_messages m where m.created_at < now() - interval ''12 months''' || E'\n' ||
     '    and not exists (select 1 from public.chat_messages c where c.reply_to = m.id and c.created_at >= now() - interval ''12 months'');'),
    -- The two weeks before the sickness was recorded count too, when the shift came off a published rota and the person got no other day that week instead.
    ('app.leave_frees_shifts()', 'a.at >= least(new.start_date - 1, (new.created_at at time zone ''Europe/Belgrade'')::date - 1)::timestamp at time zone ''Europe/Belgrade''',
     '(a.at >= least(new.start_date - 1, (new.created_at at time zone ''Europe/Belgrade'')::date - 1)::timestamp at time zone ''Europe/Belgrade''' || E'\n' ||
     '           or (a.at >= new.created_at - interval ''14 days''' || E'\n' ||
     '               and exists (select 1 from public.rota_weeks w where w.restaurant_id = (a.old_row ->> ''restaurant_id'')::uuid and w.week_start = date_trunc(''week'', (a.old_row ->> ''work_date'')::date)::date' || E'\n' ||
     '                             and least(w.published_at, w.kitchen_published_at) <= a.at)' || E'\n' ||
     '               and not exists (select 1 from public.audit_log b where b.table_name = ''shifts'' and b.action = ''INSERT'' and b.at >= a.at - interval ''1 day'' and b.new_row ->> ''person_id'' = new.person_id::text' || E'\n' ||
     '                             and date_trunc(''week'', (b.new_row ->> ''work_date'')::date) = date_trunc(''week'', (a.old_row ->> ''work_date'')::date))))')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
end $x$;

-- The record a person had on a day: after a move to another restaurant the earlier record is the one before.
create function app.record_on(pid uuid, d date) returns uuid language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  with recursive r as (
    select p.id, p.previous_id, p.start_date, 1 as n from public.people p where p.id = pid
    union all
    select o.id, o.previous_id, o.start_date, r.n + 1 from r join public.people o on o.id = r.previous_id where d < r.start_date and r.n < 20)
  select id from r order by n desc limit 1
$f$;
revoke all on function app.record_on(uuid, date) from public, anon, authenticated;
do $x$
declare s text := pg_get_functiondef('public.training_register(uuid,date,date)'::regprocedure); a text := 'from x join public.people p on p.id = x.person_id'; begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'training_register changed'; end if;
  -- someone who moved is in both: where they work now, and where they did the training
  execute replace(s, a, 'from x cross join lateral (select x.person_id as id union select app.record_on(x.person_id, (x.at at time zone ''Europe/Belgrade'')::date)) k join public.people p on p.id = k.id');
end $x$;
commit;
