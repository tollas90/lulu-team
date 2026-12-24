-- 333 (Zsolt, 24 Dec 2026). "Owners, group hr shouldn't be part of the academy and rewards, they should be able to see but not participating".
-- They still write procedures and checks, sign off a colleague's skill, set up and decide rewards, and see every result.
begin;
-- Owners and Group HR look at the Academy and the rewards, but take no part in them.
create function app.takes_part(pid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select not exists (select 1 from public.role_assignments ra where ra.person_id = pid and ra.role::text in ('owner', 'group_hr', 'ceo') and app.role_live(ra))
$f$;
revoke all on function app.takes_part(uuid) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION app.rc_live(p people)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$ select not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= app.task_today()) $function$;
CREATE OR REPLACE FUNCTION app.sop_audience(s sops, only_person uuid DEFAULT NULL::uuid)
 RETURNS TABLE(person_id uuid, restaurant_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select p.id, p.restaurant_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active
   where not p.is_system and app.takes_part(p.id)
     and (only_person is null or p.id = only_person)
     and (p.end_date is null or p.end_date >= app.task_today())
     and (p.start_date is null or p.start_date <= app.task_today())
     and case when s.restaurant_ids is null then r.kind <> 'head_office' else r.id = any (s.restaurant_ids) end
     and case
       when cardinality(s.positions) > 0 then exists (select 1 from unnest(s.positions) x where lower(btrim(x)) = lower(btrim(p.job_title)))
       when s.dept = 'all' then true
       else exists (select 1 from public.departments dp where dp.id in (p.department_id, p.lead_department) and dp.name ~* app.dept_re(s.dept))
         or (s.dept = 'management' and exists (select 1 from public.role_assignments ra where ra.person_id = p.id
               and (ra.restaurant_id = p.restaurant_id or ra.restaurant_id is null) and ra.role::text in ('gm', 'manager') and app.role_live(ra)))
     end
$function$;
CREATE OR REPLACE FUNCTION app.path_items(pid uuid)
 RETURNS TABLE(t text, id uuid, ord bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select * from public.people where people.id = pid and app.takes_part(pid)),
  x as (select e.it ->> 't' as t, app.try_uuid(e.it ->> 'id') as iid, (pa.restaurant_id is not null)::int * 1000 + e.n as ord
          from public.paths pa join p on lower(btrim(pa.position)) = lower(btrim(p.job_title)) and (pa.restaurant_id is null or pa.restaurant_id = p.restaurant_id)
          cross join lateral jsonb_array_elements(pa.items) with ordinality e(it, n) where pa.status = 'active'),
  y as (select distinct on (x.t, x.iid) x.* from x order by x.t, x.iid, x.ord)
  select y.t, y.iid, y.ord from y, p where case y.t
      when 'sop' then exists (select 1 from public.sops s where s.id = y.iid and s.status = 'published' and (s.restaurant_ids is null or p.restaurant_id = any (s.restaurant_ids)))
      when 'check' then exists (select 1 from public.checks c where c.id = y.iid and c.status = 'published' and (c.restaurant_ids is null or p.restaurant_id = any (c.restaurant_ids)))
      when 'skill' then exists (select 1 from public.skills k where k.id = y.iid and k.status = 'active' and (k.restaurant_ids is null or p.restaurant_id = any (k.restaurant_ids)))
      else false end
   order by y.ord
$function$;
CREATE OR REPLACE FUNCTION app.check_task_for(c checks, pid uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare p public.people;
begin
  select * into p from public.people where id = pid;
  if p.id is null or p.is_system or not app.takes_part(pid) or (p.end_date is not null and p.end_date < app.task_today())
     or (c.restaurant_ids is not null and not p.restaurant_id = any (c.restaurant_ids)) or app.check_passed(c.id, pid)
     or exists (select 1 from public.tasks k where k.status <> 'done' and k.kind = 'training' and k.owner_id = pid and k.source_key like app.item_prefix('check', c.id, pid) || '%') then
    return false;
  end if;
  return app.ac_task(pid, p.restaurant_id, app.item_prefix('check', c.id, pid) || ':' || c.required_version,
    'Take the check: ' || c.title, 'Uradi proveru: ' || coalesce(nullif(c.title_sr, ''), c.title), '#/academy/check?id=' || c.id, c.published_by);
end $function$;
CREATE OR REPLACE FUNCTION app.may_sign(pid uuid, d text)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select r.id from public.people p join public.restaurants r on r.active and app.works_at(p.id, r.id)
   where p.id = pid and app.me() is not null and p.id <> app.me() and not p.is_system and app.takes_part(p.id)
     and (p.end_date is null or p.end_date >= app.task_today())
     and ((app.task_level(app.me(), r.id) in (2, 3) and app.manages(r.id))
       or exists (select 1 from app.lead_dept() l join public.departments dp on dp.id = l.dep
                   where l.rid = r.id and case when d in ('all', 'management') then p.department_id = l.dep else dp.name ~* app.dept_re(d) end))
   order by r.id = p.restaurant_id desc, r.name limit 1
$function$;
CREATE OR REPLACE FUNCTION app.cup_calc(q0 date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with q as (select q0 as a, (q0 + interval '3 months')::date - 1 as b),
  span as (select a, b, least(b, app.task_today()) as upto from q),
  ppl as (
    select p.id, p.restaurant_id, p.department_id from public.people p join public.restaurants r on r.id = p.restaurant_id and r.active and r.kind = 'restaurant', span
     where not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= span.upto) and (p.start_date is null or p.start_date <= span.upto)
       and 2 * (select coalesce(sum(least(x.end_date, span.upto) - greatest(x.start_date, span.a) + 1), 0) from public.requests x
                 where x.person_id = p.id and x.status = 'approved' and x.kind <> 'swap' and x.start_date <= span.upto and x.end_date >= span.a) <= span.upto - span.a + 1),
  xp as (select l.person_id, sum(l.xp) as xp from public.xp_ledger l, q where l.source <> 'loyalty' and (l.at at time zone 'Europe/Belgrade')::date between q.a and q.b group by l.person_id),
  items as (
    select p.restaurant_id, exists (select 1 from public.sop_reads sr where sr.sop_id = s.id and sr.person_id = a.person_id and sr.version >= s.required_version) as done
      from public.sops s cross join lateral app.sop_audience(s) a join ppl p on p.id = a.person_id where s.status = 'published'
    union all
    select p.restaurant_id, app.item_done(i.t, i.id, p.id) from ppl p cross join lateral app.path_items(p.id) i where i.t <> 'sop'),
  tr as (select restaurant_id, round(100.0 * count(*) filter (where done) / count(*), 1) as pct from items group by restaurant_id),
  au as (select e.restaurant_id, round(avg(case when e.crit_fail then 0 else e.score end), 1) as score from public.form_entries e, q
          where e.kind = 'audit' and e.status = 'done' and e.score is not null and e.voided_at is null and (not e.low_coverage or e.crit_fail)
            and (e.filled_at at time zone 'Europe/Belgrade')::date between q.a and q.b group by e.restaurant_id),
  per as (select p.restaurant_id, count(*) as people, round(avg(coalesce(xp.xp, 0)), 1) as xp_avg from ppl p left join xp on xp.person_id = p.id group by p.restaurant_id),
  part as (select per.restaurant_id, per.people, per.xp_avg, au.score as audit, tr.pct as training,
             case when max(per.xp_avg) over () > 0 then round(100.0 * per.xp_avg / max(per.xp_avg) over (), 1) else 0 end as xp_part
             from per left join au using (restaurant_id) left join tr using (restaurant_id)),
  res as (select part.*, r.name, app.cup_index(xp_part, audit, training) as idx,
                 case when part.people < 5 then 'people' when audit is null then 'audit' when training is null then 'training' end as why
            from part join public.restaurants r on r.id = part.restaurant_id),
  dep as (select lower(btrim(d.name)) as k, min(d.name) as department, p.restaurant_id, avg(coalesce(xp.xp, 0)) as a
            from ppl p join public.departments d on d.id = p.department_id left join xp on xp.person_id = p.id
           group by lower(btrim(d.name)), p.restaurant_id having count(*) >= 3),
  lead as (select distinct on (k) k, department, restaurant_id from dep where a > 0 order by k, a desc, restaurant_id)
  select jsonb_build_object(
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('restaurant_id', restaurant_id, 'name', name, 'idx', idx, 'xp_avg', xp_avg, 'xp_part', xp_part, 'audit', audit,
                      'training', training, 'people', people, 'why', why) order by (why is null) desc, idx desc, name), '[]'::jsonb) from res),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('department', l.department, 'restaurant', r.name) order by l.department), '[]'::jsonb)
                from lead l join public.restaurants r on r.id = l.restaurant_id))
$function$;
CREATE OR REPLACE FUNCTION app.academy_nightly()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  perform app.leaver_tasks();
  -- someone who became an owner or group HR has no training tasks any more
  update public.tasks set status = 'done', stuck_reason = null, done_at = now() where kind = 'training' and status <> 'done' and owner_id is not null and not app.takes_part(owner_id);
  perform app.path_sync_all();
  perform app.recheck_tasks();
  perform app.sop_review_tasks();
end $function$;
CREATE OR REPLACE FUNCTION public.team_training(p_rid uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); boss boolean; dep uuid;
begin
  boss := app.ac_group() or (app.manages(p_rid) and coalesce(app.task_level(me_, p_rid), 0) in (2, 3, 5));
  select l.dep into dep from app.lead_dept() l where l.rid = p_rid;
  if me_ is null or not (boss or dep is not null) then raise exception 'Managers and department leads see this' using errcode = '42501'; end if;
  return jsonb_build_object('boss', boss,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title,
          'done', x.done, 'total', x.total,
          'overdue', (select count(*) from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = p.id and k.due_on < app.task_today() and k.source_key not like 'skill:%'),
          'skills', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'title_sr', s.title_sr, 'state', y.st, 'again_on', l.again_on) order by lower(s.title)), '[]'::jsonb)
                       from public.skills s left join lateral (select c.again_on from public.skill_checks c where c.skill_id = s.id and c.person_id = p.id order by c.at desc limit 1) l on true
                       cross join lateral (select app.skill_state(s.id, p.id) as st) y
                      where s.status = 'active' and (y.st in ('due', 'again', 'waiting', 'practise') or l.again_on <= app.task_today() + 30
         or (y.st = 'none' and (exists (select 1 from public.skill_needs n where n.skill_id = s.id and n.restaurant_id = p_rid and (lower(n.job_title) = lower(btrim(p.job_title)) or n.department_id = p.department_id))
              or exists (select 1 from app.path_items(p.id) i where i.t = 'skill' and i.id = s.id))))))
        order by p.full_name, p.id), '[]'::jsonb)
      from public.people p
      cross join lateral (select count(*) filter (where app.item_done(i.t, i.id, p.id)) as done, count(*) as total from app.path_items(p.id) i) x
     where p.restaurant_id = p_rid and not p.is_system and app.takes_part(p.id) and (p.end_date is null or p.end_date >= app.task_today()) and (boss or p.department_id = dep)),
    'overrides', case when boss then (select coalesce(jsonb_agg(jsonb_build_object('at', o.at, 'day', o.work_date, 'name', p.full_name, 'skills', o.skills, 'reason', o.reason,
          'by', (select full_name from public.people where id = o.by_id)) order by o.at desc), '[]'::jsonb)
        from public.skill_overrides o join public.people p on p.id = o.person_id where o.restaurant_id = p_rid and o.at > now() - interval '60 days') else '[]'::jsonb end);
end $function$;
CREATE OR REPLACE FUNCTION public.confirm_sop_read(p_id uuid, p_pin text DEFAULT NULL::text, p_version integer DEFAULT NULL::integer)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); x public.sops; had timestamptz; t record;
begin
  select * into x from public.sops where id = p_id for share;
  if me_ is null or x.id is null or x.status <> 'published' or not app.sop_visible(p_id) then
    raise exception 'This procedure is no longer there' using errcode = '42501';
  end if;
  if not app.takes_part(me_) then raise exception 'Owners and Group HR look at this, they do not take part' using errcode = '42501'; end if;
  if p_version is distinct from x.version and p_version is not null then
    raise exception 'It changed while you were reading. Open it again' using errcode = '22023';
  end if;
  select max(at) into had from public.sop_reads where sop_id = p_id and person_id = me_ and version >= x.required_version;
  if had is not null and not exists (select 1 from public.tasks k where k.kind = 'training' and k.status <> 'done' and k.owner_id = me_
                                       and k.source_key like 'sop:' || p_id || ':%') then
    return had;
  end if;
  perform app.need_own_pin(x.published_by);
  if not app.check_my_pin(p_pin) then return null; end if;
  insert into public.sop_reads (sop_id, person_id, version) values (p_id, me_, x.version);
  for t in update public.tasks set status = 'done', stuck_reason = null, done_at = now(), done_by = me_
            where kind = 'training' and status <> 'done' and owner_id = me_ and source_key like 'sop:' || p_id || ':%' returning id loop
    perform app.task_log(t.id, 'done');
  end loop;
  perform app.checks_after_read(p_id, me_);
  perform app.path_sync(me_);
  perform app.sop_make_tasks(null, me_);
  return now();
end $function$;
CREATE OR REPLACE FUNCTION public.submit_check(p_id uuid, p_answers jsonb, p_version integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  me_ uuid := app.me(); c public.checks; q jsonb; n int := 0; good int := 0; wrong jsonb := '[]'; crit boolean := false;
  score int; ok boolean; left_ int; p public.people; boss uuid; t public.tasks;
begin
  select * into c from public.checks where id = p_id for share;
  if me_ is null or c.id is null or c.status <> 'published' or not app.check_visible(p_id) then
    raise exception 'This check is no longer there' using errcode = '42501';
  end if;
  if not app.takes_part(me_) then raise exception 'Owners and Group HR look at this, they do not take part' using errcode = '42501'; end if;
  if p_version is not null and p_version <> c.version then raise exception 'It changed while you were answering. Open it again' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext(me_::text || p_id::text));
  if app.check_passed(p_id, me_) then raise exception 'You have already passed this check' using errcode = '22023'; end if;
  if app.check_tries_left(p_id, me_) = 0 then raise exception 'No tries left. Your lead will talk it through with you' using errcode = '22023'; end if;
  for q in select * from jsonb_array_elements(c.questions) loop
    n := n + 1;
    if coalesce(p_answers ->> (q ->> 'id'), '') = '' then raise exception 'Answer every question' using errcode = '22023'; end if;
    if p_answers ->> (q ->> 'id') = q ->> 'correct' then good := good + 1;
    else wrong := wrong || to_jsonb(q ->> 'id'); crit := crit or coalesce((q ->> 'critical')::boolean, false);
    end if;
  end loop;
  score := round(100.0 * good / greatest(n, 1));
  ok := score >= c.pass_mark and not crit;
  insert into public.check_results (check_id, person_id, version, score, passed, wrong) values (p_id, me_, c.version, score, ok, wrong);
  left_ := app.check_tries_left(p_id, me_);
  if ok then
    perform app.ac_close(app.item_prefix('check', p_id, me_), me_);
    perform app.ac_close('tries:' || p_id || ':' || me_, me_);
    perform app.path_sync(me_);
  elsif left_ = 0 then
    select * into p from public.people where id = me_;
    select x.id into boss from public.people x where x.restaurant_id = p.restaurant_id and x.lead_department = p.department_id and x.id <> me_
       and not app.away(x.id, app.task_today()) order by x.id limit 1;
    boss := coalesce(boss, app.task_boss(p.restaurant_id, app.task_today(), array[me_]), app.task_hr(app.task_today(), array[me_]));
    if boss is not null then
      insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
      values (p.restaurant_id, 'manual', 'tries:' || p_id || ':' || me_, left('Three tries, not passed: ' || p.full_name || ' · ' || c.title, 160),
              left('Tri pokušaja bez prolaza: ' || p.full_name || ' · ' || coalesce(nullif(c.title_sr, ''), c.title), 160),
              '#/academy/passport?id=' || me_, boss, app.task_today() + 7)
      on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
      returning * into t;
      perform app.task_log(t.id, 'created', boss);
      -- no name on a lock screen
      perform app.notify(boss, 'task', t.id::text, 'Training needs you', 'Open Tasks to see it.', 'Obuka: treba tvoja pomoć', 'Otvori Zadatke da vidiš.', '#/tasks');
    end if;
  end if;
  return jsonb_build_object('passed', ok, 'score', score, 'pass_mark', c.pass_mark, 'wrong', wrong, 'critical_wrong', crit, 'tries_left', left_);
end $function$;
CREATE OR REPLACE FUNCTION public.ask_sop_reread(p_sop uuid, p_person uuid, p_fix uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare x public.sops; rid uuid; t public.tasks;
begin
  select restaurant_id into rid from public.audit_fixes where id = p_fix;
  if rid is null or app.me() is null or not (app.manages(rid) or app.is_group_hr() or app.is_owner()
      -- the person who did the audit, also when they came from another restaurant
      or exists (select 1 from public.audit_fixes f join public.form_entries e on e.id = f.entry_id where f.id = p_fix and e.filled_by = app.me())) then
    raise exception 'Only a manager can ask for this' using errcode = '42501';
  end if;
  select * into x from public.sops where id = p_sop;
  if x.id is null or x.status <> 'published' or (x.restaurant_ids is not null and not rid = any (x.restaurant_ids)) then
    raise exception 'Choose a procedure of this restaurant' using errcode = '22023';
  end if;
  if app.task_level(p_person, rid) is null or not app.takes_part(p_person) then raise exception 'Choose someone who works here' using errcode = '22023'; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, created_by, due_on)
  values (rid, 'training', 'sop:' || p_sop || ':' || p_person || ':re:' || p_fix, left('Read SOP: ' || x.title, 160),
          left('Pročitaj SOP: ' || coalesce(nullif(x.title_sr, ''), x.title), 160), '#/academy/sop?id=' || p_sop, p_person, app.me(), app.task_today() + 7)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null,
    created_by = excluded.created_by, due_on = excluded.due_on
  returning * into t;
  perform app.task_log(t.id, 'created', p_person);
  perform app.task_tell(p_person, t, 'Please read this again', 'Molimo te da ovo ponovo pročitaš');
  return t.id;
end $function$;
CREATE OR REPLACE FUNCTION public.give_thanks(p_to uuid, p_message text, p_tag text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); msg text := btrim(coalesce(p_message, '')); tid uuid; rid uuid;
begin
  if me_ is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if not app.takes_part(me_) then raise exception 'Owners and Group HR look at this, they do not take part' using errcode = '42501'; end if;
  if p_to = me_ then raise exception 'Thank a colleague, not yourself' using errcode = '22023'; end if;
  if not app.may_thank(me_, p_to) then raise exception 'You can thank someone from your restaurant, or who worked with you in the last 30 days' using errcode = '42501'; end if;
  if length(msg) < 2 or length(msg) > 200 then raise exception 'Write a few words, up to 200 characters' using errcode = '22023'; end if;
  if p_tag is not null and p_tag not in ('hospitality', 'teamwork', 'care', 'excellence') then raise exception 'Choose a value from the list' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('thanks:' || me_));
  if (select count(*) from public.thanks where from_id = me_ and app.rc_week(at) = app.rc_week(now())) >= 3 then
    raise exception 'You have given 3 thanks this week. New ones from Monday' using errcode = '22023';
  end if;
  if exists (select 1 from public.thanks where from_id = p_to and to_id = me_ and at > now() - interval '7 days') then
    raise exception 'They thanked you this week. You can thank them back after 7 days' using errcode = '22023';
  end if;
  select restaurant_id into rid from public.people where id = p_to;
  insert into public.thanks (from_id, to_id, restaurant_id, message, tag) values (me_, p_to, rid, msg, p_tag) returning id into tid;
  perform pg_advisory_xact_lock(hashtext('xp:' || p_to));
  if (select count(*) from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and app.rc_week(h.at) = app.rc_week(now())) < 3
     and app.worked_together(me_, p_to)
     and not exists (select 1 from public.xp_ledger l join public.thanks h on h.id::text = l.ref where l.person_id = p_to and l.source = 'thanks' and h.from_id = me_ and h.at > now() - interval '7 days') then
    perform app.xp_give(p_to, 'thanks', tid::text, 15);
  end if;
  perform app.badges_check(me_);
  perform app.challenges_eval((select restaurant_id from public.people where id = me_));
  -- nothing personal on a lock screen
  perform app.notify(p_to, 'thanks', tid::text, 'Someone thanked you', 'Open My journey to read it.', 'Stigla ti je zahvalnica', 'Otvori Moj put da je pročitaš.', '#/journey');
  return tid;
end $function$;
CREATE OR REPLACE FUNCTION public.shout_out(p_person uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); p public.people; why text := btrim(coalesce(p_reason, '')); sid uuid;
begin
  select * into p from public.people where id = p_person;
  if me_ is not null and not app.takes_part(me_) then raise exception 'Owners and Group HR look at this, they do not take part' using errcode = '42501'; end if;
  if me_ is null or p.id is null or not app.rc_live(p) or not (app.manages(p.restaurant_id) or app.is_gm(p.restaurant_id)) then
    raise exception 'Only a manager gives a shout-out' using errcode = '42501';
  end if;
  if p_person = me_ then raise exception 'Thank a colleague, not yourself' using errcode = '22023'; end if;
  if length(why) < 5 or length(why) > 300 then raise exception 'Say why, in 5 to 300 characters' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('shout:' || me_));
  if (select count(*) from public.shouts where by_id = me_ and restaurant_id = p.restaurant_id and app.rc_week(at) = app.rc_week(now())) >= 2 then
    raise exception 'You have given 2 shout-outs this week. New ones from Monday' using errcode = '22023';
  end if;
  insert into public.shouts (person_id, by_id, restaurant_id, reason) values (p_person, me_, p.restaurant_id, why) returning id into sid;
  perform pg_advisory_xact_lock(hashtext('xp:' || p_person));
  if (select count(*) from public.xp_ledger l where l.person_id = p_person and l.source = 'shout' and app.rc_week(l.at) = app.rc_week(now())) < 2 then
    perform app.xp_give(p_person, 'shout', sid::text, 25);
  end if;
  perform app.notify(p_person, 'shout', sid::text, 'A shout-out for you', 'Open My journey to read it.', 'Pohvala za tebe', 'Otvori Moj put da je pročitaš.', '#/journey');
  return sid;
end $function$;
CREATE OR REPLACE FUNCTION public.shout_options(p_rid uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if app.me() is null or not app.takes_part(app.me()) or not (app.manages(p_rid) or app.is_gm(p_rid)) then raise exception 'Only a manager gives a shout-out' using errcode = '42501'; end if;
  return jsonb_build_object(
    'left', greatest(0, 2 - (select count(*) from public.shouts where by_id = app.me() and restaurant_id = p_rid and app.rc_week(at) = app.rc_week(now())))::int,
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'job_title', p.job_title) order by p.full_name, p.id), '[]'::jsonb)
        from public.people p where p.restaurant_id = p_rid and app.rc_live(p) and p.id <> app.me()),
    'given', (select coalesce(jsonb_agg(jsonb_build_object('name', p.full_name, 'reason', s.reason, 'at', s.at, 'by', b.full_name) order by s.at desc), '[]'::jsonb)
        from (select * from public.shouts where restaurant_id = p_rid order by at desc limit 20) s join public.people p on p.id = s.person_id left join public.people b on b.id = s.by_id));
end $function$;
CREATE OR REPLACE FUNCTION public.request_reward(p_reward uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); p public.people; w public.rewards; bud numeric; qid uuid; who uuid;
begin
  select * into p from public.people where id = me_;
  if p.id is not null and not app.takes_part(me_) then raise exception 'Owners and Group HR look at this, they do not take part' using errcode = '42501'; end if;
  if p.id is null or not app.rc_live(p) then raise exception 'Sign in first' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('budget:' || p.restaurant_id));
  perform pg_advisory_xact_lock(hashtext('xp:' || me_));
  -- the same tap twice (a slow line) is one request
  select id into qid from public.reward_requests where person_id = me_ and reward_id = p_reward and status = 'requested' and at > clock_timestamp() - interval '20 seconds'
    and at < now();
  if qid is not null then return qid; end if;
  select * into w from public.rewards where id = p_reward for update;
  if w.id is null or not w.active or (w.restaurant_ids is not null and not p.restaurant_id = any (w.restaurant_ids)) then
    raise exception 'This reward is not available' using errcode = '22023';
  end if;
  if w.stock = 0 then raise exception 'None left of this reward for now' using errcode = '22023'; end if;
  if app.rc_balance(me_) < w.cost_points then raise exception 'You do not have enough points yet' using errcode = '22023'; end if;
  if w.cost_rsd > 0 then
    select budget_rsd into bud from public.recog_budgets where restaurant_id = p.restaurant_id;
    if bud is null then raise exception 'No rewards budget is set for your restaurant yet' using errcode = '22023'; end if;
    if app.rc_used(p.restaurant_id, app.rc_month()) + w.cost_rsd > bud then raise exception 'This month''s rewards budget is used up. Try again next month' using errcode = '22023'; end if;
  end if;
  insert into public.reward_requests (reward_id, person_id, restaurant_id, points, cost_rsd, month)
  values (w.id, me_, p.restaurant_id, w.cost_points, w.cost_rsd, app.rc_month()) returning id into qid;
  insert into public.points_ledger (person_id, kind, amount, request_id) values (me_, 'spend', -w.cost_points, qid);
  update public.rewards set stock = stock - 1 where id = w.id and stock is not null;
  for who in select distinct ra.person_id from public.role_assignments ra
      where app.role_live(ra) and ra.person_id <> me_ and case when w.by_group or app.gm_off(p.restaurant_id, me_) then ra.role::text = 'group_hr' and ra.restaurant_id is null
        else ra.role::text = 'gm' and ra.restaurant_id = p.restaurant_id and not app.off_today(ra.person_id, app.task_today()) end loop
    perform app.notify(who, 'reward', qid::text, 'A reward waits for you', 'Open Rewards to decide.', 'Nagrada čeka tvoju odluku', 'Otvori Nagrade.', '#/rewards');
  end loop;
  return qid;
end $function$;
CREATE OR REPLACE FUNCTION public.career_interest(p_step uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare me_ uuid := app.me(); p public.people; s public.career_steps; boss uuid; t public.tasks;
begin
  select * into p from public.people where id = me_;
  select * into s from public.career_steps where id = p_step;
  if p.id is null or not app.takes_part(me_) or s.id is null or lower(btrim(s.from_position)) is distinct from lower(btrim(p.job_title)) then
    raise exception 'This step is not for your position' using errcode = '22023';
  end if;
  insert into public.career_interests (person_id, step_id) values (me_, p_step) on conflict do nothing;
  if not found then return; end if;
  boss := coalesce((select ra.person_id from public.role_assignments ra where ra.restaurant_id = p.restaurant_id and ra.role::text = 'gm' and app.role_live(ra) and ra.person_id <> me_
                     order by app.away(ra.person_id, app.task_today()), ra.person_id limit 1), app.task_hr(app.task_today(), array[me_]));
  if boss is null then return; end if;
  insert into public.tasks (restaurant_id, kind, source_key, title, title_sr, url, owner_id, due_on)
  values (p.restaurant_id, 'manual', 'career:' || me_ || ':' || p_step, left('Career talk: ' || p.full_name || ' · ' || s.to_position, 160),
          left('Razgovor o napredovanju: ' || p.full_name || ' · ' || s.to_position, 160), '#/journey?id=' || me_, boss, app.task_today() + 14)
  on conflict (source_key) where source_key is not null do update set status = 'open', done_at = null, done_by = null, owner_id = excluded.owner_id, due_on = excluded.due_on
  returning * into t;
  perform app.task_log(t.id, 'created', boss);
  perform app.task_tell(boss, t, 'Someone would like a career talk', 'Neko želi razgovor o napredovanju');
end $function$;
update public.tasks set status = 'done', stuck_reason = null, done_at = now() where kind = 'training' and status <> 'done' and owner_id is not null and not app.takes_part(owner_id);
commit;
