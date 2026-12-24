-- Review round 103, Messages: a late answer to an old message is shown, an answer to an answer is for that person, a group closed long ago leaves no number.
begin;
do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('app.chat_put(uuid,public.chat_rooms,uuid,text,uuid,text,boolean,boolean,uuid[])', 'from (select unnest(p_mentions) x limit 60) u where app.chat_in(r, u.x);',
     'from (select unnest(p_mentions) x limit 60) u where app.chat_in(r, u.x);' || E'\n' ||
     '  if o.by_id is not null and o.by_id <> me_ and not o.by_id = any (men) and app.chat_in(r, o.by_id) then men := men || o.by_id; end if;   -- an answer is for the person who is answered'),
    ('public.chat_count()', 'where exists (select 1 from public.chat_messages m where m.room_id = r.id', 'where (r.ends_on is null or r.ends_on >= current_date - 30) and exists (select 1 from public.chat_messages m where m.room_id = r.id'),
    ('public.chat_open(uuid,timestamptz)', 'res jsonb; oldest timestamptz;', 'res jsonb; oldest timestamptz; late jsonb := ''[]'';'),
    ('public.chat_open(uuid,timestamptz)', '  return jsonb_build_object(''id'', r.id,',
     '  -- older messages answered since the first one on this page: they come back with their answers' || E'\n' ||
     '  if p_before is null and oldest is not null then' || E'\n' ||
     '    select coalesce(jsonb_agg(app.chat_msg_json(m, r, me_) order by m.created_at), ''[]'') into late from (select x.* from public.chat_messages x' || E'\n' ||
     '      where x.room_id = r.id and x.reply_to is null and x.created_at < oldest and app.chat_sees(x, r, me_)' || E'\n' ||
     '        and x.id in (select z.reply_to from public.chat_messages z where z.room_id = r.id and z.reply_to is not null and z.created_at > oldest) order by x.created_at desc limit 20) m;' || E'\n' ||
     '  end if;' || E'\n' || '  return jsonb_build_object(''late'', late, ''id'', r.id,'),
    ('public.chat_open(uuid,timestamptz)', 'from jsonb_array_elements(res) j))', 'from jsonb_array_elements(res || late) j))')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
end $x$;
commit;
