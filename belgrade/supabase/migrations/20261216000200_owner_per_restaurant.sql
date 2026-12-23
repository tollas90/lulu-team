-- Owners per restaurant (Zsolt, 23 Dec 2026, decision 5): an owner can own the whole group (restaurant_id null, as today)
-- or one or more restaurants. An owner of a restaurant sees and decides only there. Group settings stay with group owners.
begin;

-- Owner of this restaurant: a group owner, or the owner of exactly this one. With null: group owners only.
create or replace function app.owns(rid uuid) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (
    select 1 from public.role_assignments ra join public.people p on p.id = ra.person_id
     where p.user_id = auth.uid()
       and (p.end_date is null or p.end_date >= (now() at time zone 'Europe/Belgrade')::date)
       and ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = rid)
       and app.role_live(ra) and app.strong_session())
$$;
-- Who to tell about a restaurant: group owners and its own owners. With null: group owners only.
create or replace function app.owner_ids(rid uuid) returns setof uuid
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select distinct ra.person_id from public.role_assignments ra
   where ra.role::text = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = rid) and app.role_live(ra)
$$;
-- An owner of any kind (group or one restaurant)
create or replace function app.is_any_owner() returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select app.is_owner() or exists (select 1 from public.role_assignments ra where ra.person_id = app.me() and ra.role::text = 'owner' and app.owns(ra.restaurant_id))
$$;
-- Who may confirm hours that these people typed or changed, at this restaurant
create or replace function app.may_confirm_edits(eds uuid[], rid uuid) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select app.may_confirm_edits(eds) or (not (app.me() = any(coalesce(eds, '{}'))) and app.owns(rid))
$$;
revoke all on function app.owns(uuid), app.owner_ids(uuid), app.is_any_owner(), app.may_confirm_edits(uuid[], uuid) from public, anon;
grant execute on function app.owns(uuid), app.is_any_owner(), app.may_confirm_edits(uuid[], uuid) to authenticated, service_role;
grant execute on function app.owner_ids(uuid) to service_role;

-- Change one exact piece of a function; stops the whole migration if the text is not there the expected number of times.
create or replace function pg_temp.swap(fn text, was text, now_ text, times int default 1) returns void language plpgsql as $$
declare o oid; d text; n int;
begin
  select p.oid into strict o from pg_proc p join pg_namespace s on s.oid = p.pronamespace
   where s.nspname || '.' || p.proname = split_part(fn, '(', 1)
     and (position('(' in fn) = 0 or '(' || pg_get_function_identity_arguments(p.oid) || ')' = substr(fn, position('(' in fn)));
  d := pg_get_functiondef(o);
  n := (length(d) - length(replace(d, was, ''))) / length(was);
  if n <> times then raise exception '%: found % times, expected %: %', fn, n, times, was; end if;
  execute replace(d, was, now_);
end $$;

do $$
declare o text := 'app.is_owner()'; g text;
begin
  -- 1. decisions at one restaurant
  perform pg_temp.swap('app.audit_manages', o, 'app.owns(rid)');
  perform pg_temp.swap('app.budget_told', o, 'app.owns(rid)');
  perform pg_temp.swap('app.guard_budget', o, 'app.owns(coalesce(new.restaurant_id, old.restaurant_id))');
  perform pg_temp.swap('app.closed_day_told', o, 'app.owns(new.restaurant_id)');
  perform pg_temp.swap('app.contract_end_changed', o, 'app.owns(new.restaurant_id)');
  perform pg_temp.swap('app.guard_close_date', o, 'app.owns(new.restaurant_id)', 2);
  perform pg_temp.swap('app.guard_closed_day', o, 'app.owns(new.restaurant_id)');
  perform pg_temp.swap('app.guard_hours_delete', o, 'app.owns(old.restaurant_id)');
  perform pg_temp.swap('app.guard_no_show', o, 'app.owns(new.restaurant_id)');
  perform pg_temp.swap('app.guard_off_rota', o, 'app.owns(old.restaurant_id)');
  perform pg_temp.swap('app.issue_json', o, 'app.owns(i.restaurant_id)', 2);
  perform pg_temp.swap('app.issue_strictest', o, 'app.owns(old.restaurant_id)');
  perform pg_temp.swap('app.may_audit_outside', o, 'app.owns(rid)');
  perform pg_temp.swap('app.week_reopen_told', o, 'app.owns(new.restaurant_id)');
  perform pg_temp.swap('public.delete_hours', o, 'app.owns((select h.restaurant_id from public.hours h where h.id = hid))');
  perform pg_temp.swap('public.explain_z', o, 'app.owns(rid)');
  perform pg_temp.swap('public.incident_details', o, 'app.owns(i.restaurant_id)');
  perform pg_temp.swap('public.set_audit_action', o, 'app.owns(a.restaurant_id)', 2);
  perform pg_temp.swap('public.undo_closed_day', o, 'app.owns(c.restaurant_id)', 2);
  perform pg_temp.swap('public.verify_audit_action', o, 'app.owns(a.restaurant_id)');
  perform pg_temp.swap('public.verify_issue', o, 'app.owns(i.restaurant_id)');
  perform pg_temp.swap('public.void_audit', o, 'app.owns(e.restaurant_id)', 2);

  -- 2. the same limits on incidents, health and religion as a group owner
  perform pg_temp.swap('app.may_close_notes', o, 'app.owns(rid)');
  perform pg_temp.swap('app.reads_incident', o, 'app.owns(rid)');
  perform pg_temp.swap('app.sees_faith', o, 'app.owns(q.restaurant_id)');
  perform pg_temp.swap('app.sees_incident_flag', o, 'app.owns(rid)');
  perform pg_temp.swap('public.issues_list', 'app.has_role(null::uuid,', 'app.has_role(i.restaurant_id,');

  -- 3. lists: only the restaurants they own
  perform pg_temp.swap('public.owner_tasks', o, 'app.owns(t.restaurant_id)');
  perform pg_temp.swap('public.owner_incidents', o, 'app.is_any_owner()');
  perform pg_temp.swap('public.owner_incidents', $q$where i.kind = 'incident' and i.status = 'open'$q$, $q$where i.kind = 'incident' and i.status = 'open' and (app.is_ceo() or app.owns(i.restaurant_id))$q$);
  perform pg_temp.swap('public.hours_waiting_me', o, 'app.owns(h.restaurant_id)');
  perform pg_temp.swap('public.my_audit_actions', o, 'app.owns(f.restaurant_id)');
  perform pg_temp.swap('public.audit_attention', 'ok where ok.y and r.active', 'ok where (ok.y or app.owns(r.id)) and r.active');

  -- 4. hours changed by a GM: an owner of that restaurant confirms them
  perform pg_temp.swap('app.guard_hours_hand', 'app.may_confirm_edits(new.editors)', 'app.may_confirm_edits(new.editors, new.restaurant_id)', 2);
  perform pg_temp.swap('app.inbox_counts', 'app.may_confirm_edits(h.editors)', 'app.may_confirm_edits(h.editors, h.restaurant_id)');
  perform pg_temp.swap('public.hours_not_mine', 'app.may_confirm_edits(h.editors)', 'app.may_confirm_edits(h.editors, h.restaurant_id)');
  perform pg_temp.swap('public.confirm_hours_v2', 'app.may_confirm_edits(eds)', 'app.may_confirm_edits(eds, (select h.restaurant_id from public.hours h where h.id = hid))');

  -- 5. independent audits: an owner acts as an outsider only where they hold no other job
  perform pg_temp.swap('app.audit_independent', 'o.restaurant_id is null)', '(o.restaurant_id is null or o.restaurant_id = rid) and app.role_live(o))');
  perform pg_temp.swap('app.audit_independent', 'x.restaurant_id = rid and', $q$x.restaurant_id = rid and x.role::text <> 'owner' and$q$);
  perform pg_temp.swap('app.audit_verifiers', 'r.restaurant_id is null and', '(r.restaurant_id is null or r.restaurant_id = a.restaurant_id) and');

  -- 6. messages: group owners and that restaurant's owners, nobody else's
  g := 'ra.restaurant_id is null and';
  perform pg_temp.swap('app.tell_owners(p_kind text, p_ref text, t_en text, b_en text, t_sr text, b_sr text, p_url text)', g,
    $q$(ra.restaurant_id is null or ra.restaurant_id = (substring(p_url from '[?&]r=([0-9a-f-]{36})'))::uuid) and$q$);
  perform pg_temp.swap('app.tell_owners(t tasks, en text, sr text)', 'app.owner_ids()', 'app.owner_ids(t.restaurant_id)');
  perform pg_temp.swap('app.slip_chase', 'app.owner_ids()', 'app.owner_ids(c.restaurant_id)');
  perform pg_temp.swap('public.dispute_reward', 'app.owner_ids()', 'app.owner_ids(q.restaurant_id)');
  perform pg_temp.swap('public.resolve_reward', 'app.owner_ids()', 'app.owner_ids(q.restaurant_id)');
  perform pg_temp.swap('app.dispute_to', g, '(ra.restaurant_id is null or ra.restaurant_id = q.restaurant_id) and');
  perform pg_temp.swap('app.task_owner', g, '(ra.restaurant_id is null or ra.restaurant_id = task_owner.restaurant_id) and');
  perform pg_temp.swap('app.close_signoff_ask', g, '(ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and');
  perform pg_temp.swap('app.contract_end_changed', g, '(ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and');
  perform pg_temp.swap('app.notify_closed_day', g, '(ra.restaurant_id is null or ra.restaurant_id = c.restaurant_id) and');
  perform pg_temp.swap('app.notify_restaurant_controls', g, '(ra.restaurant_id is null or ra.restaurant_id = new.id) and');
  perform pg_temp.swap('public.check_close_slip', g, '(ra.restaurant_id is null or ra.restaurant_id = c.restaurant_id) and');
  perform pg_temp.swap('app.guard_hours_hand', $q$(ra.restaurant_id is null and ra.role::text = 'owner'$q$, $q$((ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and ra.role::text = 'owner'$q$);
  perform pg_temp.swap('app.escalate_signoffs', $q$(ra.role = 'owner' or (ra.role = 'area_manager' and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id)))$q$,
    $q$(ra.role in ('owner', 'area_manager') and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id))$q$);
  perform pg_temp.swap('public.answer_close_signoff', $q$where ra.role = 'owner' and$q$, $q$where ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = s.restaurant_id) and$q$);
  perform pg_temp.swap('public.close_issue', $q$(ra.role::text = 'owner' and not i.injury)$q$, $q$(ra.role::text = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = i.restaurant_id) and not i.injury)$q$);
  perform pg_temp.swap('app.issue_tell', $q$where app.role_live(ra)$q$, $q$where app.role_live(ra) and (ra.restaurant_id is null or ra.restaurant_id = i.restaurant_id)$q$);
  perform pg_temp.swap('app.checklist_diff', $q$where app.role_live(ra) and$q$, $q$where app.role_live(ra) and (ra.restaurant_id is null or ra.restaurant_id = rid) and$q$);
  perform pg_temp.swap('app.tell_acting_manager', $q$where ra.role = 'owner' and$q$, $q$where ra.role = 'owner' and (ra.restaurant_id is null or ra.restaurant_id = new.restaurant_id) and$q$);

  -- 7. an owner of a restaurant is above its team in tasks, and is not asked to answer the staff survey
  perform pg_temp.swap('app.task_level', 'ra.person_id = pid and ra.restaurant_id is null', 'ra.person_id = pid and (ra.restaurant_id is null or ra.restaurant_id = rid)');
  perform pg_temp.swap('app.survey_people', 'ra.person_id = p.id and ra.restaurant_id is null', $q$ra.person_id = p.id and (ra.restaurant_id is null or ra.role::text = 'owner')$q$);

  -- staff surveys: an owner of a restaurant reads the results of its own surveys; sending stays with the group
  perform pg_temp.swap('public.survey_list', 'if not app.is_group_hr() then', 'if not (app.is_group_hr() or app.is_any_owner()) then');
  perform pg_temp.swap('public.survey_list', 'from public.surveys s order by', 'from public.surveys s where app.is_group_hr() or app.owns(s.restaurant_id) order by');
  perform pg_temp.swap('public.survey_results', 'if not app.is_group_hr() then', 'if not (app.is_group_hr() or app.owns((select x.restaurant_id from public.surveys x where x.id = sid))) then');

  -- what a GM may set up or read for their restaurant (paths, procedures, rewards register), its owner may too
  perform pg_temp.swap('app.is_gm', $q$ra.role::text = 'gm'$q$, $q$ra.role::text in ('gm', 'owner')$q$);

  -- 8. the last GROUP owner stays: somebody must be able to open restaurants and give access
  perform pg_temp.swap('app.guard_owner_role', $q$if old.role <> 'owner' then return coalesce(new, old); end if;$q$,
    $q$if old.role <> 'owner' then return coalesce(new, old); end if;
  if old.restaurant_id is null and (tg_op = 'DELETE' or new.role <> 'owner' or new.restaurant_id is not null or new.person_id <> old.person_id)
     and not exists (select 1 from public.role_assignments ra where ra.role = 'owner' and ra.restaurant_id is null and ra.id <> old.id and app.role_live(ra)) then
    raise exception 'This is the last owner of the whole group. Make someone else group owner first' using errcode = '42501';
  end if;$q$);

  -- 9. the morning brief counts only the restaurants that person owns
  perform pg_temp.swap('app.morning_brief_push', $q$ra.role::text in ('owner', 'ceo') and ra.restaurant_id is null and$q$, $q$ra.role::text in ('owner', 'ceo') and$q$);
  perform pg_temp.swap('app.morning_brief_push', $q$    select count(*) filter (where r.closed), coalesce$q$,
    $q$    select count(*) into n_rest from public.restaurants r where not app.is_head_office(r.id) and (app.is_ceo() or app.owns(r.id))
       and exists (select 1 from public.daily_closes c where c.restaurant_id = r.id and c.business_date >= y - 28);
    select count(*) filter (where r.closed), coalesce$q$);
end $$;

create or replace function app.hand_hours_weekly() returns void
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare m date := ((now() at time zone 'Europe/Belgrade')::date - extract(isodow from (now() at time zone 'Europe/Belgrade')::date)::int - 6);
begin
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select x.person_id, 'hand_hours', m::text, 'Hand-typed hours last week',
         format('%s rows (%s h) last week were typed or changed by hand, not from the clock. Check who typed and who confirmed them.', x.n, x.hrs),
         'Ručno uneti sati prošle nedelje',
         format('Prošle nedelje %s %s %s (%s h) ručno, ne sa sata za prijavu. Proveri ko ih je uneo i ko potvrdio.',
                app.sr_plural(x.n, 'je', 'su', 'je'), x.n,
                app.sr_plural(x.n, 'red unet ili promenjen', 'reda uneta ili promenjena', 'redova uneto ili promenjeno'), x.hrs),
         '#/handhours?from=' || m
    from (select o.person_id, count(*)::int n, coalesce(round(sum((extract(epoch from (h.end_at - h.start_at)) / 60 - h.break_min) / 60)::numeric, 1), 0) hrs
            from (select distinct ra.person_id from public.role_assignments ra where ra.role::text = 'owner' and app.role_live(ra)) o
            join public.hours h on h.hand_made and not h.no_show and h.work_date between m and m + 6
             and exists (select 1 from public.role_assignments ra where ra.person_id = o.person_id and ra.role::text = 'owner' and app.role_live(ra)
                          and (ra.restaurant_id is null or ra.restaurant_id = h.restaurant_id))
           group by o.person_id) x
  on conflict do nothing;
end $$;

create or replace function app.weekly_cert_list() returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare t date := (now() at time zone 'Europe/Belgrade')::date; k int;
begin
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select x.id, 'cert_week', to_char(t, 'IYYY-IW'),
         'Certificates to renew',
         format('%s expired, %s expiring in the next 14 days (health, hygiene minimum, work permits).', x.n_exp, x.n_soon),
         'Uverenja za obnovu',
         format('%s %s, %s %s u narednih 14 dana (sanitarni pregled, higijenski minimum, radne dozvole).',
                x.n_exp, app.sr_plural(x.n_exp, 'uverenje je isteklo', 'uverenja su istekla', 'uverenja je isteklo'),
                x.n_soon, app.sr_plural(x.n_soon, 'ističe', 'ističu', 'ističe')),
         '#/hr/checks?r=all&w=30'
    from (select w.id, (count(*) filter (where c.expires_on < t))::int n_exp, (count(*) filter (where c.expires_on >= t))::int n_soon
            from public.people w
            join public.person_checks c on c.item in ('health_check', 'hygiene_minimum', 'work_permit') and c.expires_on <= t + 14
            join public.people p on p.id = c.person_id and (p.end_date is null or p.end_date >= t) and not p.is_system
           where (w.end_date is null or w.end_date >= t)
             and exists (select 1 from public.role_assignments ra where ra.person_id = w.id and ra.role::text in ('owner', 'group_hr') and app.role_live(ra)
                          and (ra.restaurant_id is null or ra.restaurant_id = p.restaurant_id))
           group by w.id) x
   where not exists (select 1 from public.notifications n where n.person_id = x.id and n.kind = 'cert_week' and n.ref = to_char(t, 'IYYY-IW'));
  get diagnostics k = row_count;
  return k;
end $$;

drop policy owner_delete on public.daily_closes;
create policy owner_delete on public.daily_closes for delete using (app.owns(restaurant_id) and not app.week_locked(restaurant_id, business_date));
drop policy hours_deletions_read on public.hours_deletions;
create policy hours_deletions_read on public.hours_deletions for select using (app.owns(restaurant_id) or app.is_group_hr());

commit;
