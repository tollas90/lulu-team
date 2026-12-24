-- Round 88. A department lead sees the tasks they gave to others until a week after they are done.
begin;
create or replace function public.tasks_i_gave() returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select coalesce(jsonb_agg(app.task_json(t) order by t.status = 'done', t.due_now desc, t.due_on, t.due_time, t.created_at), '[]'::jsonb)
    from public.tasks t
   where app.me() is not null and t.created_by = app.me() and t.kind = 'manual' and t.owner_id <> app.me()
     and (t.status in ('open', 'stuck') and app.task_holder(t) is distinct from app.me()
       or t.status = 'waiting_check' and t.check_by is distinct from app.me() and app.task_checker(t) is distinct from app.me()
       or t.status = 'done' and t.done_at > now() - interval '7 days')
     and app.task_level(app.me(), t.restaurant_id) is not null
$function$;
revoke all on function public.tasks_i_gave() from public, anon;
grant execute on function public.tasks_i_gave() to authenticated;
commit;
