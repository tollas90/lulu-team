-- Review round 99: an owner of one restaurant has the announcements of that restaurant only, announcements take no replies,
-- group HR cannot answer someone who left, the corporate chef reads the deliveries of the kitchens.
begin;

-- Group HR, a group owner, or the owner of exactly this restaurant.
create function app.chat_top_at(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select exists (select 1 from public.role_assignments ra where ra.person_id = pid and app.role_live(ra)
    and (ra.role::text = 'group_hr' or (ra.role::text in ('owner', 'ceo') and (ra.restaurant_id is null or ra.restaurant_id = rid))))
$f$;
revoke all on function app.chat_top_at(uuid, uuid) from public, anon, authenticated;

do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('app.chat_in(public.chat_rooms,uuid)', 'when ''news'' then app.works_at(pid, rid) or app.chat_top(pid)', 'when ''news'' then app.works_at(pid, rid) or app.chat_top_at(pid, rid)'),
    ('app.chat_may_write(public.chat_rooms,uuid)', 'app.chat_lead(pid, r.restaurant_id) or app.chat_top(pid)', 'app.chat_lead(pid, r.restaurant_id) or app.chat_top_at(pid, r.restaurant_id)'),
    ('app.chat_may_write(public.chat_rooms,uuid)', '    else true end', '    when ''ask'' then app.dm_here(r.person_id)' || E'\n' || '    else true end'),
    ('app.chat_sees(public.chat_messages,public.chat_rooms,uuid)', 'app.chat_top(pid)', 'app.chat_top_at(pid, r.restaurant_id)'),
    ('app.chat_msg_json(public.chat_messages,public.chat_rooms,uuid)', 'app.chat_top(me_)', 'app.chat_top_at(me_, r.restaurant_id)'),
    ('app.chat_may_add(uuid,uuid)', '(app.chat_top(pid) or app.chat_boss(other)', '(app.chat_top_at(pid, null) or app.chat_boss(other)'),
    ('app.chat_may_add(uuid,uuid)', 'ra.role::text in (''gm'', ''manager'')', 'ra.role::text in (''gm'', ''manager'', ''owner'', ''ceo'')'),
    ('public.chat_list()', 'app.chat_lead(me_, x.id) or app.chat_top(me_)', 'app.chat_lead(me_, x.id) or app.chat_top_at(me_, x.id)'),
    ('public.chat_receipts_of(uuid)', 'app.chat_top(me_)', 'app.chat_top_at(me_, r.restaurant_id)'),
    ('public.chat_send(uuid,uuid,text,uuid,boolean,uuid[],boolean)', 'if r.kind = ''news'' and p_reply is null then', 'if r.kind = ''news'' then'),
    ('public.delivery_list(uuid,date,date)', 'or app.lead_kitchen(p_rid)', 'or app.lead_kitchen(p_rid) or app.is_group_chef()'),
    ('app.my_data_of(uuid)', 'where cm.by_id = pid and cm.kind', 'where (cm.by_id = pid or (cr.kind = ''ask'' and cr.person_id = pid)) and cm.kind')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
end $x$;
commit;
