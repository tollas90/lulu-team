-- Review round 104: the colleague hears when a manager declines a swap; the 8:30 text knows a restaurant that was closed all day.
begin;
do $x$
declare c record; s text;
begin
  for c in select * from (values
    ('app.notify_request()', E'      ''#/leave'');\n  end if;\n  return null;',
     E'      ''#/leave'');\n' ||
     E'    -- the colleague who was asked hears it too, unless the no is their own\n' ||
     E'    if new.kind = ''swap'' and new.status = ''declined'' and new.swap_person_id is distinct from app.me() then\n' ||
     E'      select full_name into who from public.people where id = new.person_id;\n' ||
     E'      update public.notifications set read_at = now() where kind = ''swap'' and ref = new.id::text and person_id = new.swap_person_id and read_at is null;\n' ||
     E'      perform app.notify(new.swap_person_id, ''swap_off'', new.id::text, ''Swap declined'', format(''The swap with %s for %s was declined. Your shifts stay as they were.'', who, to_char(new.start_date, ''DD.MM.YYYY'')),\n' ||
     E'        ''Zamena je odbijena'', format(''Odbijena je zamena za %s (%s). Tvoje smene ostaju kakve su bile.'', to_char(new.start_date, ''DD.MM.YYYY''), who), ''#/leave'');\n' ||
     E'    end if;\n  end if;\n  return null;'),
    ('app.morning_brief_push(boolean)', 'n_rest int; n_closed int;', 'n_rest int; n_day int; n_closed int;'),
    ('app.morning_brief_push(boolean)', 'select count(*) into n_rest from public.restaurants r where not app.is_head_office(r.id) and (app.is_ceo() or app.owns(r.id))',
     E'-- n_day: closed all day yesterday, so nothing to close\n    select count(*) filter (where not z.off), count(*) filter (where z.off) into n_rest, n_day from public.restaurants r\n' ||
     E'      cross join lateral (select exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date = y and c.closed_all_day) as off) z where not app.is_head_office(r.id) and (app.is_ceo() or app.owns(r.id))'),
    ('app.morning_brief_push(boolean)', E'    if n_closed = 0 then\n',
     E'    if n_closed = 0 and n_rest = 0 and n_day > 0 then\n      b_en := ''Yesterday: closed all day. Tap to see what needs you.'';\n      b_sr := ''Juče: zatvoreno ceo dan. Dodirni da vidiš šta čeka na tebe.'';\n    elsif n_closed = 0 then\n')
  ) v(f, a, b) loop
    s := pg_get_functiondef(c.f::regprocedure);
    if (length(s) - length(replace(s, c.a, ''))) <> length(c.a) then raise exception '% changed: %', c.f, c.a; end if;
    execute replace(s, c.a, c.b);
  end loop;
end $x$;
commit;
