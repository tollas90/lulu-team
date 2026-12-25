-- Round 113: a new position or department reaches the rota. Coming shifts that carry the old one follow,
-- and "Copy last week" does not bring the old one back. A position set on purpose for one shift stays.
begin;
create function app.position_follows()
 returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
declare was text := current_setting('app.quiet', true);
begin
  if new.restaurant_id is distinct from old.restaurant_id then return null; end if;
  perform set_config('app.quiet', 'on', true);   -- the times stay, so nobody is told "shift changed"
  update public.shifts s
     set job_title = case when s.job_title is not distinct from old.job_title then new.job_title else s.job_title end,
         department_id = case when s.department_id is not distinct from old.department_id then new.department_id else s.department_id end
   where s.person_id = new.id and s.restaurant_id = new.restaurant_id and s.kind = 'work'
     and s.work_date > (now() at time zone 'Europe/Belgrade')::date
     and ((new.job_title is distinct from old.job_title and s.job_title is not distinct from old.job_title)
       or (new.department_id is distinct from old.department_id and s.department_id is not distinct from old.department_id));
  perform set_config('app.quiet', coalesce(was, ''), true);
  return null;
end $function$;
revoke all on function app.position_follows() from public, anon, authenticated;
create trigger zz_position_follows after update of job_title, department_id on public.people for each row
  when (old.job_title is distinct from new.job_title or old.department_id is distinct from new.department_id) execute function app.position_follows();

-- What a shift copied from the week before should carry: the value today, if the old one was changed on the person since then.
create function app.copied_now(pid uuid, rid uuid, col text, val text, d date)
 returns text language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select case when col in ('job_title', 'department_id') and val is not null and exists (
      select 1 from public.audit_log a where a.table_name = 'people' and a.row_id = pid::text and a.action = 'UPDATE'
         and a.at >= ((d - 7)::timestamp at time zone 'Europe/Belgrade') and a.old_row ->> col = val and a.new_row ? col)
    then coalesce((select to_jsonb(p) ->> col from public.people p where p.id = pid and p.restaurant_id = rid), val) else val end
$function$;
revoke all on function app.copied_now(uuid, uuid, text, text, date) from public, anon;
grant execute on function app.copied_now(uuid, uuid, text, text, date) to authenticated;
do $x$
declare s text := pg_get_functiondef('public.copy_shifts(jsonb)'::regprocedure);
        a text := 'for r in select * from jsonb_array_elements(rows) loop';
begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'copy_shifts changed'; end if;
  execute replace(s, a, a || '
    r := r || jsonb_build_object(''job_title'', app.copied_now((r ->> ''person_id'')::uuid, (r ->> ''restaurant_id'')::uuid, ''job_title'', r ->> ''job_title'', (r ->> ''work_date'')::date),
                                 ''department_id'', app.copied_now((r ->> ''person_id'')::uuid, (r ->> ''restaurant_id'')::uuid, ''department_id'', nullif(r ->> ''department_id'', ''''), (r ->> ''work_date'')::date));');
end $x$;
commit;
