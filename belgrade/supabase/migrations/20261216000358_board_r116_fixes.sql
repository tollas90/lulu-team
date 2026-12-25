-- Round 116: an acting manager keeps the role to the end of the last working night (06:00), so that night can be closed;
-- a recurring task can be sent back after the next one was made: it keeps its own day and is not marked missed.
begin;
create or replace function app.role_live(ra public.role_assignments)
 returns boolean language sql stable
as $function$
  select (ra.valid_from is null or ra.valid_from <= (now() at time zone 'Europe/Belgrade')::date)
     and (ra.valid_until is null or ra.valid_until >= (now() at time zone 'Europe/Belgrade' - case when ra.role::text = 'manager' then interval '6 hours' else interval '0' end)::date)
     and (ra.days is null or (now() at time zone 'Europe/Belgrade')::date <@ ra.days
          or (ra.role::text = 'manager' and (now() at time zone 'Europe/Belgrade' - interval '6 hours')::date <@ ra.days))
$function$;
do $x$
declare s text := pg_get_functiondef('public.check_task(uuid,boolean,text)'::regprocedure);
        a text := 'due_on = greatest(due_on, app.task_today()) where id = p_id';
        m text := pg_get_functiondef('app.make_recurring_tasks(boolean,date)'::regprocedure);
        b text := 'where template_id = x.id and due_on < day and status in (''open'', ''stuck'') returning id';
begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) or (length(m) - length(replace(m, b, ''))) <> length(b) then raise exception 'task functions changed'; end if;
  execute replace(s, a, 'due_on = case when exists (select 1 from public.tasks n where n.template_id = t.template_id and n.id <> t.id and n.due_on = greatest(t.due_on, app.task_today()))
      then t.due_on else greatest(t.due_on, app.task_today()) end where id = p_id');
  execute replace(m, b, 'where template_id = x.id and due_on < day and status in (''open'', ''stuck'')
                       and not exists (select 1 from public.task_events e where e.task_id = tasks.id and e.what = ''sent_back'') returning id');
end $x$;
commit;
