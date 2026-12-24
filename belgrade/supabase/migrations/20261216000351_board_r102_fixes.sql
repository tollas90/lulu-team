-- Review round 102: reopening a locked week keeps the day it was first published, and sick pay looks at the first publishing.
begin;
do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('app.guard_rota_weeks()', 'if new.status = ''published'' and (tg_op = ''INSERT'' or old.status <> ''published'') then',
     'if new.status = ''published'' and (tg_op = ''INSERT'' or old.status = ''draft'' or old.published_at is null) then'),
    ('app.leave_frees_shifts()', 'and least(w.published_at, w.kitchen_published_at) <= a.at)',
     'and (least(w.published_at, w.kitchen_published_at) <= a.at' || E'\n' ||
     '                                  or exists (select 1 from public.audit_log v where v.table_name = ''rota_weeks'' and v.row_id = w.id::text and v.at <= a.at and v.new_row ->> ''status'' = ''published'')))'),
    ('app.leave_frees_shifts()', 'b.action = ''INSERT'' and b.at >= a.at - interval ''1 day'' and b.new_row ->> ''person_id'' = new.person_id::text',
     'b.action in (''INSERT'', ''UPDATE'') and b.at >= a.at - interval ''1 day'' and b.new_row ->> ''person_id'' = new.person_id::text and b.old_row ->> ''person_id'' is distinct from new.person_id::text')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
  s := pg_get_functiondef('app.notify_group_hr_grant()'::regprocedure);
  if strpos(s, 'Dodeljen HR grupe') = 0 or strpos(s, 'dodelio/la HR grupe osobi') = 0 then raise exception 'notify_group_hr_grant changed'; end if;
  execute replace(replace(s, 'Dodeljen HR grupe', 'Dodeljen nivo HR grupe'), 'dodelio/la HR grupe osobi', 'dodelio/la nivo HR grupe osobi');
end $x$;
commit;
