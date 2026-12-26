-- 26 Dec 2026, Zsolt: "head chefs are responsible for their team". The talks with the kitchen and stewarding are the head chef's (the sous chef may do the same, as everywhere),
-- the managers read them. The talk with a head chef, like the one with a manager, is for group HR or an owner. A kitchen without a head chef stays with the managers.
create or replace function app.is_chef_at(pid uuid, rid uuid, p_head boolean default false) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.people p where p.id = pid and p.restaurant_id = rid and (p.head_chef or (p.sous_chef and not p_head)) and app.rc_live(p) and app.kitchen_dep(p.department_id)) $$;
create or replace function app.hq_talks(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select app.is_manager_at(pid, rid) or app.is_chef_at(pid, rid, true) $$;
create or replace function app.chef_talks(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select pid is not null and not app.hq_talks(pid, rid) and app.kitchen_dep((select department_id from public.people where id = pid))
    and exists (select 1 from public.people c where c.restaurant_id = rid and c.head_chef and app.is_chef_at(c.id, rid, true)) $$;
-- may I, as a chef, open the form about this person: my own kitchen, never about myself, and only the head chef about a sous chef
create or replace function app.chef_opens(pid uuid, rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce(app.strong_session() and pid is distinct from app.me() and app.is_chef_at(app.me(), rid, app.is_chef_at(pid, rid)) and app.chef_talks(pid, rid), false) $$;
create or replace function app.fills_form(p_entry uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select coalesce((select case when e.by_hq then app.is_group_hr() or app.owns(e.restaurant_id) when app.chef_talks(e.person_id, e.restaurant_id) then app.chef_opens(e.person_id, e.restaurant_id)
      else app.is_manager_at(app.me(), e.restaurant_id) and app.can(e.restaurant_id, 'rota_edit', 2) end
    and e.person_id is distinct from app.me() from public.form_entries e where e.id = p_entry), false) $$;
-- who a form belongs to: head office, the head chef or the managers
create or replace function public.form_side(p_id uuid) returns text language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select case when e.by_hq then 'hq' when app.chef_talks(e.person_id, e.restaurant_id) then 'chef' else 'mgr' end from public.form_entries e
   where e.id = p_id and e.kind = 'hr' and (app.can(e.restaurant_id, 'hr_records', 2) or app.chef_opens(e.person_id, e.restaurant_id)) $$;
create policy form_entries_sel_talks on public.form_entries for select to authenticated using (kind = 'hr' and person_id is not null and app.chef_opens(person_id, restaurant_id));
update public.form_entries e set by_hq = true where e.kind = 'hr' and e.status = 'open' and e.person_id is not null and not e.by_hq and app.hq_talks(e.person_id, e.restaurant_id);

create or replace function public.review_tracker(p_rid uuid default null) returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date;
begin
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.due_on desc, x.person), '[]') from (
    select e.id, e.restaurant_id, r.name as restaurant, p.full_name as person, p.job_title as job, f.key, f.title, f.title_sr, e.stage, e.due_on, e.status, e.by_hq, b.full_name as filled_by, e.filled_at, e.told_at, e.shared_at, e.read_at,
           e.answers ->> 'meets' as meets, case when e.person_id is null then left(e.answers ->> 'issues', 90) end as brief,
           case when e.by_hq then 'hq' when app.chef_talks(e.person_id, e.restaurant_id) then 'chef' else 'mgr' end as side, e.status = 'open' and app.fills_form(e.id) as mine
      from public.form_entries e join public.form_templates f on f.id = e.template_id join public.restaurants r on r.id = e.restaurant_id left join public.people p on p.id = e.person_id left join public.people b on b.id = e.filled_by
     where e.kind = 'hr' and e.due_on >= t - 365 and (p_rid is null or e.restaurant_id = p_rid) and e.person_id is distinct from app.me() and (app.can(e.restaurant_id, 'hr_records', 2) or app.chef_opens(e.person_id, e.restaurant_id))
    union all
    select null, d.restaurant_id, r.name, p.full_name, p.job_title, f.key, f.title, f.title_sr, d.stage, d.due_on, 'soon', app.hq_talks(p.id, d.restaurant_id), null, null, null, null, null, null, null,
           case when app.hq_talks(p.id, d.restaurant_id) then 'hq' when app.chef_talks(p.id, d.restaurant_id) then 'chef' else 'mgr' end, false
      from app.form_dates(t, t + 60) d join public.form_templates f on f.key = d.key and f.active join public.restaurants r on r.id = d.restaurant_id join public.people p on p.id = d.person_id
     where (p_rid is null or d.restaurant_id = p_rid) and d.person_id is distinct from app.me() and (app.can(d.restaurant_id, 'hr_records', 2) or app.chef_opens(d.person_id, d.restaurant_id))
       and not exists (select 1 from public.form_entries e where e.person_id = d.person_id and e.stage = d.stage and e.restaurant_id = d.restaurant_id)) x);
end $$;

do $$
declare x record; d text;
begin
  for x in select * from (values
    ('app.make_hr_forms()', 'd.due_on, app.is_manager_at(d.person_id, d.restaurant_id)', 'd.due_on, app.hq_talks(d.person_id, d.restaurant_id)'),
    ('app.key_info(text)', 'not_ids := array_remove(array[i.p], null);' || E'\n      select full_name into n', 'not_ids := array_remove(array[i.p], null); if app.chef_talks(i.p, rid) then dept := ''kitchen''; end if;' || E'\n      select full_name into n'),
    ('app.task_owner(text, uuid, text, date, uuid[])', 'when kind = ''auditdue'' and dept = ''kitchen''', 'when kind in (''auditdue'', ''form'') and dept = ''kitchen'''),
    ('app.forms_daily()', 'format(''Your manager will talk', 'format(case when app.chef_talks(e.person_id, e.restaurant_id) then ''Your head chef'' when e.by_hq then ''Group HR or an owner'' else ''Your manager'' end || '' will talk'),
    ('app.forms_daily()', 'format(''Menadžer će', 'format(case when app.chef_talks(e.person_id, e.restaurant_id) then ''Šef kuhinje'' when e.by_hq then ''HR grupe ili vlasnik'' else ''Menadžer'' end || '' će'),
    ('app.form_done(uuid)', '''Read what your manager wrote and confirm', '''Read what was written and confirm'),
    ('app.form_done(uuid)', '''Pročitaj šta je menadžer napisao i potvrdi', '''Pročitaj šta je napisano i potvrdi'),
    ('public.my_reviews()', '''stage'', e.stage,', '''stage'', e.stage, ''side'', case when e.by_hq then ''hq'' when app.chef_talks(e.person_id, e.restaurant_id) then ''chef'' else ''mgr'' end,')) v(fn, a, b) loop
    d := pg_get_functiondef(x.fn::regprocedure);
    if position(x.b in d) = 0 then
      if position(x.a in d) = 0 then raise exception 'text not found in %: %', x.fn, x.a; end if;
      execute replace(d, x.a, x.b);
    end if;
  end loop;
end $$;

revoke all on function app.is_chef_at(uuid, uuid, boolean), app.hq_talks(uuid, uuid), app.chef_talks(uuid, uuid), app.chef_opens(uuid, uuid) from public, anon, authenticated;
grant execute on function app.chef_opens(uuid, uuid) to authenticated;   -- the read rule above calls it
revoke all on function public.form_side(uuid) from public, anon;
grant execute on function public.form_side(uuid) to authenticated, service_role;
notify pgrst, 'reload schema';
