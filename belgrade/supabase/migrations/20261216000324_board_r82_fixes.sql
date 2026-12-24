-- Round 82: publishing or confirming applies to what was on the screen; requests of managers reach the owners while the GM is on leave; the second check of a fix is never for the person who did it.
begin;
CREATE OR REPLACE FUNCTION app.key_info(k text)
 RETURNS TABLE(src text, rid uuid, dept text, not_ids uuid[], who uuid, is_open boolean, title text, title_sr text, url text, staff_ok boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  a text[] := string_to_array(k, ':');
  t date := app.task_today();
  id1 uuid := app.try_uuid(a[2]);
  d date; i record; n text;
begin
  src := a[1]; not_ids := '{}'; staff_ok := false;
  if id1 is null then return; end if;
  if src in ('close', 'hours', 'slip', 'rota') then
    rid := id1; d := app.try_date(a[3]);
    if d is null then return; end if;
  end if;
  if src = 'close' then
    is_open := not exists (select 1 from public.daily_closes c where c.restaurant_id = rid and c.business_date = d);
    title := 'Close the day ' || to_char(d, 'DD.MM.'); title_sr := 'Zatvori dan ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d;
  elsif src = 'hours' then
    is_open := exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and h.work_date < t);
    select coalesce(array_agg(distinct x), '{}') into not_ids from public.hours h, unnest(array[h.edited_by] || h.editors) x
      where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6 and x is not null;
    if is_open and not exists (select 1 from public.hours h where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6
        and h.work_date < t and app.person_rank(h.person_id) < app.role_rank('gm')
        and not exists (select 1 from unnest(h.editors) x where app.person_rank(x) >= app.role_rank('gm'))) then
      dept := 'group';
      select not_ids || coalesce(array_agg(distinct h.person_id), '{}') into not_ids from public.hours h
       where h.restaurant_id = rid and h.confirmed_by is null and h.work_date between d and d + 6;
    end if;
    title := 'Confirm hours, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Potvrdi sate, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/weekhours?r=' || rid || '&w=' || d;
  elsif src = 'slip' then
    select c.slip_checked_at is null, array_remove(array[c.closed_by, c.witness_id], null) into is_open, not_ids
      from public.daily_closes c where c.restaurant_id = rid and c.business_date = d;
    is_open := coalesce(is_open, false); not_ids := coalesce(not_ids, '{}');
    title := 'Check the card slip ' || to_char(d, 'DD.MM.'); title_sr := 'Proveri slip sa terminala ' || to_char(d, 'DD.MM.');
    url := '#/end?r=' || rid || '&d=' || d || '&at=takings';
  elsif src = 'rota' then
    is_open := not exists (select 1 from public.rota_weeks w where w.restaurant_id = rid and w.week_start = d and w.status <> 'draft');
    title := 'Publish the rota, week of ' || to_char(d, 'DD.MM.'); title_sr := 'Objavi raspored, nedelja od ' || to_char(d, 'DD.MM.');
    url := '#/rota?r=' || rid || '&w=' || d;
  elsif src = 'cover' then
    rid := id1; staff_ok := false;
    is_open := exists (select 1 from public.open_shifts o where o.restaurant_id = rid and o.filled_at is null and o.work_date >= t);
    title := 'Shifts to cover'; title_sr := 'Smene koje treba pokriti'; url := '#/rota?r=' || rid || '&cover=1';
  elsif src = 'check' then
    rid := id1; d := app.try_date(a[4]); staff_ok := true;
    if a[3] not in ('opening', 'closing', 'kitchen_opening', 'kitchen_closing') or d is null then rid := null; return; end if;
    dept := case when a[3] like 'kitchen%' then 'kitchen' else 'floor' end;
    is_open := d = t and not exists (select 1 from public.form_entries e join public.form_templates f on f.id = e.template_id
      where e.restaurant_id = rid and f.kind = 'checklist' and app.check_which(f.key) = a[3] and e.stage = d::text and e.status = 'done');
    title := case a[3] when 'opening' then 'Opening checklist' when 'closing' then 'Closing checklist' when 'kitchen_opening' then 'Kitchen opening checklist' else 'Kitchen closing checklist' end;
    title_sr := case a[3] when 'opening' then 'Lista za otvaranje' when 'closing' then 'Lista za zatvaranje' when 'kitchen_opening' then 'Kuhinja: lista za otvaranje' else 'Kuhinja: lista za zatvaranje' end;
    url := '#/checklists?r=' || rid || '&k=' || a[3];
  elsif src = 'issue' then
    select o.restaurant_id as r, o.status, o.kind, o.injury, o.category, o.check_item, o.title as tt, o.title_sr as ts, o.done_by into i from public.ops_issues o where o.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; staff_ok := not i.injury;
    dept := case when i.category = 'food_safety' or coalesce(i.check_item ->> 'kitchen', '') = 'true' then 'kitchen' else 'floor' end;
    -- fixed and waiting for a second check: another manager looks, not the person who did it
    if i.done_by is not null then not_ids := array[i.done_by]; dept := null; staff_ok := false; end if;
    title := case when i.kind = 'maintenance' then left('Repair: ' || i.tt, 160) else 'Incident' end;
    title_sr := case when i.kind = 'maintenance' then left('Kvar: ' || coalesce(i.ts, i.tt), 160) else 'Incident' end;
    url := '#/issues?r=' || rid;
  elsif src = 'fix' then
    select f.restaurant_id as r, f.status, f.person_id as p, f.work_date into i from public.hour_fix_requests f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; not_ids := array[i.p];
    select full_name into n from public.people where id = i.p;
    title := 'Hours to fix: ' || n; title_sr := 'Ispravka sati: ' || n; url := '#/end?r=' || rid || '&d=' || i.work_date || '&at=hours';
  elsif src = 'request' then
    select q.restaurant_id as r, q.status, q.person_id as p, q.swap_person_id as s into i from public.requests q where q.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'pending'; not_ids := array_remove(array[i.p, i.s], null);
    -- a GM's own request is for an owner, not for a manager below them (round 57)
    if app.person_rank(i.p) >= app.role_rank('gm') then dept := 'group'; end if;
    select full_name into n from public.people where id = i.p;
    title := 'Day-off or leave request: ' || n; title_sr := 'Zahtev za slobodan dan ili odsustvo: ' || n; url := '#/tasks?f=requests';
  elsif src in ('form', 'audit') then
    select e.restaurant_id as r, e.status, e.person_id as p, e.stage, e.started_by into i from public.form_entries e where e.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status = 'open'; url := '#/form?id=' || id1;
    if src = 'audit' then who := i.started_by; title := 'Finish the audit'; title_sr := 'Završi kontrolu';
    else
      if i.stage = 'probation' then src := 'probation'; end if;
      not_ids := array_remove(array[i.p], null);
      select full_name into n from public.people where id = i.p;
      title := 'Staff form: ' || coalesce(n, ''); title_sr := 'Formular za zaposlenog: ' || coalesce(n, '');
    end if;
  elsif src = 'auditfix' then
    select f.restaurant_id as r, f.status, f.assignee, f.fixed_by into i from public.audit_fixes f where f.id = id1;
    if not found then return; end if;
    rid := i.r; is_open := i.status not in ('done', 'cancelled'); url := '#/audits?r=' || rid;
    if i.status = 'verify' then not_ids := array_remove(array[i.fixed_by], null); else who := i.assignee; end if;
    title := 'Corrective action'; title_sr := 'Korektivna mera';
  elsif src = 'auditfixes' then
    rid := id1; is_open := exists (select 1 from public.audit_fixes f where f.restaurant_id = rid and f.status = 'open');
    title := 'Open corrective actions'; title_sr := 'Otvorene korektivne mere'; url := '#/audits?r=' || rid;
  elsif src = 'auditdue' then
    rid := id1; title := 'Audit due'; title_sr := 'Kontrola je na redu'; url := '#/audits?r=' || rid;
  elsif src in ('alert', 'leavework') then
    select p.restaurant_id, p.full_name into rid, n from public.people p where p.id = id1;
    if rid is null then return; end if;
    not_ids := array[id1]; url := '#/person?id=' || id1;
    title := case when src = 'alert' then 'Papers to check: ' else 'Worked during leave: ' end || n;
    title_sr := case when src = 'alert' then 'Proveri papire: ' else 'Rad tokom odsustva: ' end || n;
  elsif src = 'late' then
    rid := id1; d := app.try_date(a[3]); staff_ok := true;
    if d is null or app.try_uuid(a[4]) is null then rid := null; return; end if;
    not_ids := array[app.try_uuid(a[4])];
    is_open := d = t and not exists (select 1 from public.clock_entries c where c.person_id = app.try_uuid(a[4]) and c.restaurant_id = rid and c.work_date = d
        and (c.out_at is null or (c.out_at at time zone 'Europe/Belgrade') > coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity')))
      and not exists (select 1 from public.hours h where h.person_id = app.try_uuid(a[4]) and h.restaurant_id = rid and h.work_date = d and h.no_show
        and h.start_at >= coalesce((select s.start_at from public.shifts s where s.person_id = app.try_uuid(a[4]) and s.restaurant_id = key_info.rid and s.work_date = d and s.kind = 'work' and s.start_at <= now() at time zone 'Europe/Belgrade' order by s.start_at desc limit 1), '-infinity'));
    select full_name into n from public.people where id = app.try_uuid(a[4]);
    title := 'Not clocked in: ' || coalesce(n, ''); title_sr := 'Nije prijavljen dolazak: ' || coalesce(n, ''); url := '#/';
  else
    return;
  end if;
  if rid is null or not exists (select 1 from public.restaurants r where r.id = rid) then rid := null; return; end if;
  return next;
end $function$;
CREATE OR REPLACE FUNCTION public.requests_for_me()
 RETURNS TABLE(id uuid, person text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select q.id, p.full_name from public.requests q join public.people p on p.id = q.person_id
   where q.status = 'pending' and q.kind <> 'swap' and app.me() is not null and (app.person_rank(q.person_id) >= app.role_rank('gm')
       -- a manager's own request while the restaurant has no GM at work: the people above the GM decide it
       or (app.person_rank(q.person_id) >= app.role_rank('manager') and not exists (select 1 from public.role_assignments g join public.people gp on gp.id = g.person_id
             where g.restaurant_id = q.restaurant_id and g.role = 'gm' and app.role_live(g) and g.person_id <> q.person_id
               and (gp.end_date is null or gp.end_date >= app.task_today()) and not app.off_today(g.person_id, app.task_today()))))
     and (app.owns(q.restaurant_id) or app.is_group_hr()) and app.outranks(q.person_id, q.restaurant_id)
   order by q.start_date limit 100
$function$;
CREATE OR REPLACE FUNCTION public.sop_get(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare s public.sops; j jsonb;
begin
  select * into s from public.sops where id = p_id and status <> 'archived';
  if s.id is null or not app.sop_visible(p_id) then return null; end if;
  j := app.sop_json(s, app.sop_boss_of()) - 'text' || jsonb_build_object('steps', s.steps, 'pdf_path', s.pdf_path, 'owner_id', s.owner_id,
    'owner', (select full_name from public.people where id = s.owner_id), 'published_at', s.published_at,
    'read_at', (select max(at) from public.sop_reads where sop_id = p_id and person_id = app.me()),
    'read_version', (select max(version) from public.sop_reads where sop_id = p_id and person_id = app.me()));
  if (j ->> 'can_edit')::boolean then
    j := j || jsonb_build_object('draft', (select d.content || jsonb_build_object('saved_by', p.full_name, 'stamp', md5(d.content::text),
          'can_publish', app.sop_may_publish(case when jsonb_typeof(d.content -> 'restaurant_ids') = 'array'
             then array(select v::uuid from jsonb_array_elements_text(d.content -> 'restaurant_ids') v) end))
        from public.sop_drafts d left join public.people p on p.id = d.saved_by where d.sop_id = p_id));
  end if;
  return j;
end $function$;
CREATE OR REPLACE FUNCTION public.check_get(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare c public.checks; me_ uuid := app.me();
begin
  select * into c from public.checks where id = p_id and status <> 'archived';
  if c.id is null or me_ is null or not app.check_visible(p_id) then return null; end if;
  return jsonb_build_object('id', c.id, 'title', c.title, 'title_sr', c.title_sr, 'dept', c.dept, 'status', c.status, 'version', c.version,
    'pass_mark', c.pass_mark, 'sop_id', c.sop_id, 'sop', (select jsonb_build_object('title', s.title, 'title_sr', s.title_sr) from public.sops s where s.id = c.sop_id),
    'restaurants', (select jsonb_agg(r.name order by r.name) from public.restaurants r where r.id = any (c.restaurant_ids)),
    'questions', (select coalesce(jsonb_agg((q - 'correct') || jsonb_build_object('options',
                    (select jsonb_agg(o order by random()) from jsonb_array_elements(q -> 'options') o)) order by n), '[]'::jsonb)
                    from jsonb_array_elements(c.questions) with ordinality e(q, n)),
    'tries_left', app.check_tries_left(p_id, me_), 'passed', app.check_passed(p_id, me_),
    'last', (select jsonb_build_object('score', r.score, 'passed', r.passed, 'at', r.at) from public.check_results r where r.check_id = p_id and r.person_id = me_ order by r.at desc, r.id desc limit 1),
    'can_edit', app.sop_may_draft(c.dept, c.restaurant_ids), 'can_publish', app.sop_may_publish(c.restaurant_ids), 'has_draft', c.draft is not null and app.sop_may_draft(c.dept, c.restaurant_ids))
    || case when app.sop_may_draft(c.dept, c.restaurant_ids) then jsonb_build_object('stamp', md5(c.draft::text)) else '{}'::jsonb end;
end $function$;
-- Publishing names the text that was read: a draft saved again meanwhile is read first.
create function public.publish_seen(p_what text, p_id uuid, p_again boolean, p_stamp text) returns integer
language plpgsql security definer set search_path = public, pg_temp as $f$
declare s text;
begin
  if p_what = 'sop' then
    perform 1 from public.sops where id = p_id for update;
    select md5(content::text) into s from public.sop_drafts where sop_id = p_id;
  elsif p_what = 'check' then
    select md5(draft::text) into s from public.checks where id = p_id for update;
  else raise exception 'Unknown' using errcode = '22023';
  end if;
  if s is distinct from p_stamp then
    raise exception 'The text changed after you opened this. Read it again before you publish' using errcode = '23514';
  end if;
  if p_what = 'sop' then return public.publish_sop(p_id, p_again); end if;
  return public.publish_check(p_id, p_again);
end $f$;
revoke all on function public.publish_seen(text, uuid, boolean, text) from public, anon;
grant execute on function public.publish_seen(text, uuid, boolean, text) to authenticated;
CREATE OR REPLACE FUNCTION public.confirm_hours_v2(rows jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare eds uuid[]; r jsonb; hid uuid; ed uuid; pid uuid; conf uuid; n int := 0; waiting jsonb := '[]'; who uuid := app.me(); nm text;
  no jsonb; changed boolean; done boolean;
begin
  if who is null then raise exception 'You are not on the staff list' using errcode = '42501'; end if;
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 300 then raise exception 'Confirm up to 300 rows at a time' using errcode = '22023'; end if;
  -- the page sends the figures it showed: hours changed by someone else meanwhile are looked at again
  if exists (select 1 from jsonb_array_elements(rows) e join public.hours h on h.id = (e ->> 'id')::uuid where e ? 'seen'
      and (h.start_at <> coalesce((e -> 'seen' ->> 's')::timestamp, h.start_at) or h.end_at <> coalesce((e -> 'seen' ->> 'e')::timestamp, h.end_at)
        or h.break_min <> coalesce((e -> 'seen' ->> 'b')::int, h.break_min) or h.no_show <> coalesce((e -> 'seen' ->> 'n')::boolean, h.no_show))) then
    raise exception 'Some hours changed after you opened this page. Look at them again' using errcode = '23514';
  end if;
  for r in select * from jsonb_array_elements(rows) loop
    no := public.hours_not_mine(array[(r ->> 'id')::uuid]) -> 0;
    if no is not null then
      select coalesce((r ->> 'start_at')::timestamp, h.start_at) <> h.start_at or coalesce((r ->> 'end_at')::timestamp, h.end_at) <> h.end_at
             or coalesce((r ->> 'break_min')::int, h.break_min) <> h.break_min, h.confirmed_by is not null
        into changed, done from public.hours h where h.id = (r ->> 'id')::uuid;
      -- nothing to save, or confirmed hours that only someone ranked above may change: left as they are
      if not coalesce(changed, false) or (done and no ->> 'why' <> 'self') then
        if changed or not done then waiting := waiting || (no || jsonb_build_object('saved', not changed)); end if;
        continue;
      end if;
    end if;
    update public.hours x set
      start_at = coalesce((r ->> 'start_at')::timestamp, x.start_at),
      end_at = coalesce((r ->> 'end_at')::timestamp, x.end_at),
      break_min = coalesce((r ->> 'break_min')::int, x.break_min)
    where x.id = (r ->> 'id')::uuid
    returning x.id, x.edited_by, x.person_id, x.confirmed_by, x.editors into hid, ed, pid, conf, eds;
    if hid is null then
      select p.full_name into nm from public.hours h2 join public.people p on p.id = h2.person_id where h2.id = (r ->> 'id')::uuid;
      raise exception '% hours could not be saved: the week may be locked. Ask HR.', coalesce(nm, 'These') using errcode = '42501';
    end if;
    if no is not null then
      waiting := waiting || (no || jsonb_build_object('saved', true));
    elsif app.may_confirm_edits(eds, (select h.restaurant_id from public.hours h where h.id = hid)) then
      if conf is null then
        update public.hours set confirmed_by = who, confirmed_at = now() where id = hid;
      end if;
      n := n + 1;
    else
      waiting := waiting || jsonb_build_object('id', hid, 'person', (select full_name from public.people where id = pid),
                                               'why', case when who = any(eds) then 'own' else 'gm' end, 'saved', true);
    end if;
    hid := null;
  end loop;
  return jsonb_build_object('confirmed', n, 'waiting', waiting);
end $function$;
CREATE OR REPLACE FUNCTION app.money_text(o daily_closes, n daily_closes, lang text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select string_agg(case lang when 'sr' then sr else en end || ' ' || coalesce(to_char(round(a), 'FM999,999,999,990'), '–') || ' → ' || coalesce(to_char(round(b), 'FM999,999,999,990'), '–') || ' RSD', ' · ' order by k)
  from (values (1, 'sales', 'promet', o.net_sales, n.net_sales), (2, 'cash', 'gotovina', o.cash_counted, n.cash_counted), (3, 'expected cash', 'očekivana gotovina', o.cash_expected, n.cash_expected),
    (4, 'cards', 'kartice', o.card_payments, n.card_payments), (5, 'terminal', 'terminal', o.card_terminal, n.card_terminal),
    (6, 'paid-outs', 'isplate iz kase', o.paid_outs, n.paid_outs), (7, 'voids and comps', 'storna i gratis', o.voids + o.comps, n.voids + n.comps),
    (8, 'float', 'depozit u kasi', o.float_amount, n.float_amount), (9, 'card tips', 'bakšiš na karticama', o.card_tips, n.card_tips), (10, 'card tips from the till', 'bakšiš isplaćen iz kase', o.tips_paid_cash, n.tips_paid_cash),
    (11, 'other payments', 'ostala plaćanja', o.other_payments, n.other_payments), (12, 'cash difference', 'razlika u gotovini', o.cash_diff, n.cash_diff), (13, 'card difference', 'razlika na karticama', o.card_diff, n.card_diff),
    (14, 'refunds', 'povraćaji', o.refunds, n.refunds), (15, 'discounts', 'popusti', o.discounts, n.discounts),
    -- VAT follows the sales; it is named only when it was changed by itself
    (16, 'VAT 20%', 'PDV 20%', case when o.net_sales = n.net_sales then o.vat_20 end, case when o.net_sales = n.net_sales then n.vat_20 end),
    (17, 'VAT 10%', 'PDV 10%', case when o.net_sales = n.net_sales then o.vat_10 end, case when o.net_sales = n.net_sales then n.vat_10 end)) v(k, en, sr, a, b)
  where a is distinct from b
$function$;
CREATE OR REPLACE FUNCTION app.guard_closes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare lim numeric; t jsonb; tot numeric := 0; diff numeric; tol numeric; skip text[] := array['notes', 'note_incidents', 'note_service', 'note_kitchen', 'note_staff', 'note_maintenance', 'diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'report_file', 'edited_by', 'edited_at', 'edit_reason', 'edit_approver_id', 'changed_after_close', 'original_cash_diff', 'original_sales', 'original_cash', 'original_card', 'original_terminal', 'original_card_diff', 'original_paid_outs', 'original_voids', 'first_figures', 'sales_ex_vat', 'cash_diff', 'card_diff', 'closed_at', 'pay_gap', 'pay_gap_reason', 'other_payments_note', 'terminal_file', 'slip_checked_by', 'slip_checked_at', 'slip_ok', 'slip_note', 'note_reason'];
  gap numeric; col text;
begin
  -- an empty float means the usual float
  if new.float_amount is null then
    select r.standard_float into new.float_amount from public.restaurants r where r.id = new.restaurant_id;
  end if;
  if new.terminals is not null and jsonb_typeof(new.terminals) = 'array' and jsonb_array_length(new.terminals) > 0 then
    for t in select * from jsonb_array_elements(new.terminals) loop
      if coalesce(trim(t ->> 'name'), '') = '' or (t ->> 'amount') is null or (t ->> 'amount')::numeric < 0 then
        raise exception 'Each card terminal needs a name and an amount of 0 or more' using errcode = '23514';
      end if;
      tot := tot + (t ->> 'amount')::numeric;
    end loop;
    new.card_terminal := tot;
  elsif new.terminals is not null and jsonb_typeof(new.terminals) <> 'array' then
    raise exception 'Card terminals must be a list' using errcode = '23514';
  end if;
  -- a cash difference above the tolerance needs a reason and a witness who is not the closer
  diff := (new.cash_counted - new.float_amount) - ((new.cash_expected - new.paid_outs) - new.tips_paid_cash);
  select coalesce(cash_tolerance, 300) into tol from public.group_settings limit 1;
  if abs(coalesce(diff, 0)) > coalesce(tol, 300)
     and (coalesce(trim(new.diff_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The cash is % RSD out. Above % RSD it needs a reason and a witness who is not the closer', round(diff), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  if auth.uid() is null then return new; end if;
  -- the card slip check is written only by check_close_slip, never by the closer's own save
  if current_setting('app.slip_check', true) is distinct from 'on'
     and ((tg_op = 'INSERT' and (new.slip_checked_by is not null or new.slip_checked_at is not null or new.slip_ok is not null or new.slip_note is not null))
          or (tg_op = 'UPDATE' and row(new.slip_checked_by, new.slip_checked_at, new.slip_ok, new.slip_note)
                                   is distinct from row(old.slip_checked_by, old.slip_checked_at, old.slip_ok, old.slip_note))) then
    raise exception 'The card slip is checked by a second person with "Slip checked"' using errcode = '42501';
  end if;
  if current_setting('app.slip_check', true) = 'on' then return new; end if;
  if tg_op = 'UPDATE' and (new.closed_by is distinct from old.closed_by or new.restaurant_id is distinct from old.restaurant_id
                           or new.business_date is distinct from old.business_date) then
    raise exception 'Who closed, where and which day cannot be changed' using errcode = '42501';
  end if;
  -- round 39: when it was closed and what it said first are the app's own record, never the sender's
  if tg_op = 'UPDATE' then
    new.closed_at := old.closed_at; new.changed_after_close := old.changed_after_close; new.original_cash_diff := old.original_cash_diff;
    new.original_sales := old.original_sales; new.original_cash := old.original_cash; new.original_card := old.original_card;
    new.original_terminal := old.original_terminal; new.original_card_diff := old.original_card_diff;
    new.original_paid_outs := old.original_paid_outs; new.original_voids := old.original_voids; new.first_figures := old.first_figures;
  end if;
  if app.week_locked(new.restaurant_id, new.business_date) then
    raise exception 'The week of % is locked. HR can reopen it with a reason', to_char(new.business_date, 'DD.MM.YYYY')
      using errcode = '42501';
  end if;
  -- the witness must work here when named; a witness who leaves later does not freeze the close
  if new.witness_id is not null and (tg_op = 'INSERT' or new.witness_id is distinct from old.witness_id)
     and not app.works_now(new.witness_id, new.restaurant_id) then
    raise exception 'The witness must work in this restaurant' using errcode = '23514';
  end if;
  -- fresh board A: the witness was at work that day (clocked in or hours), or is a manager
  if new.witness_id is not null and (tg_op = 'INSERT' or new.witness_id is distinct from old.witness_id)
     and app.person_rank(new.witness_id) < app.role_rank('manager')
     and not exists (select 1 from public.clock_entries c where c.person_id = new.witness_id and c.restaurant_id = new.restaurant_id and c.work_date = new.business_date)
     then
    raise exception 'The witness must have clocked in that day, or be a manager' using errcode = '23514';
  end if;
  select void_approval_limit into lim from public.group_settings limit 1;
  if new.voids + new.comps > coalesce(lim, 5000)
     and (tg_op = 'INSERT' or row(new.voids, new.comps, new.void_approver_id, new.void_reason)
                              is distinct from row(old.voids, old.comps, old.void_approver_id, old.void_reason)) then
    if new.void_approver_id is null or coalesce(trim(new.void_reason), '') = '' then
      raise exception 'Voids and comps over % RSD need the name of who approved them and a reason', lim using errcode = '23514';
    end if;
    if new.void_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Voids and comps over % RSD need a second person to approve them, not the closer', lim using errcode = '23514';
    end if;
    if not (app.works_now(new.void_approver_id, new.restaurant_id) or app.may_approve_close(new.void_approver_id, new.restaurant_id)) then
      raise exception 'The approver must work in this restaurant' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' then new.closed_at := now(); end if;
  -- photos are files this restaurant uploaded
  if new.report_file is not null and (tg_op = 'INSERT' or new.report_file is distinct from old.report_file)
     and (new.report_file not like new.restaurant_id::text || '/%'
          or not app.storage_has('z-reports', new.report_file)) then
    raise exception 'That Z report photo was not uploaded for this restaurant. Take the photo again' using errcode = '23514';
  end if;
  if new.terminal_file is not null and (tg_op = 'INSERT' or new.terminal_file is distinct from old.terminal_file)
     and (new.terminal_file not like new.restaurant_id::text || '/%'
          or not app.storage_has('z-reports', new.terminal_file)) then
    raise exception 'That card slip photo was not uploaded for this restaurant. Take the photo again' using errcode = '23514';
  end if;
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and coalesce(trim(new.float_reason), '') = ''
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount) then
    raise exception 'The float is not the usual % RSD. Give a reason', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  -- fresh board A: a float other than the usual one also needs a witness, like a cash difference
  if new.float_amount is distinct from (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
     and (select r.standard_float from public.restaurants r where r.id = new.restaurant_id) is not null
     and (tg_op = 'INSERT' or new.float_amount is distinct from old.float_amount)
     and (new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'The float is not the usual % RSD. It needs a witness who is not the closer', (select r.standard_float from public.restaurants r where r.id = new.restaurant_id)
      using errcode = '23514';
  end if;
  if new.paid_outs > (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1)
     and (tg_op = 'INSERT' or row(new.paid_outs, new.paid_out_approver_id) is distinct from row(old.paid_outs, old.paid_out_approver_id)) then
    if new.paid_out_approver_id is null or new.paid_out_approver_id = coalesce(new.closed_by, app.me()) then
      raise exception 'Paid-outs over % RSD need the name of a second person who approved them',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
    if new.paid_out_approver_id = app.me() or not app.may_approve_close(new.paid_out_approver_id, new.restaurant_id) then
      raise exception 'Paid-outs over % RSD must be approved by a manager, GM or owner for this restaurant, not the person closing',
        (select coalesce(paid_out_limit, 5000) from public.group_settings limit 1) using errcode = '23514';
    end if;
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(new.card_tips, 0) then
    raise exception 'Card tips paid from the till can''t be more than the card tips' using errcode = '23514';
  end if;
  -- round 5: a card difference above the tolerance needs a real reason and a witness; so do large tips paid from the till
  if abs(coalesce((new.card_terminal - new.card_payments) - new.card_tips, 0)) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.card_tips, new.card_diff_reason, new.witness_id)
                              is distinct from row(old.card_payments, old.card_terminal, old.card_tips, old.card_diff_reason, old.witness_id))
     and (length(trim(coalesce(new.card_diff_reason, ''))) < 10 or new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'The terminal is % RSD off the card sales plus tips. It needs a reason in a few words and a witness who is not the closer',
      round((new.card_terminal - new.card_payments) - new.card_tips) using errcode = '23514';
  end if;
  if coalesce(new.tips_paid_cash, 0) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.tips_paid_cash, new.witness_id) is distinct from row(old.tips_paid_cash, old.witness_id))
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'Card tips paid from the till above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
  end if;
  -- fresh board A: the Z photo is always needed (a typed Z number alone is not enough)
  if coalesce(new.net_sales, 0) = 0 and not new.closed_all_day and (tg_op = 'INSERT' or old.net_sales is distinct from new.net_sales or new.witness_id is distinct from old.witness_id)
     and (new.witness_id is null or new.witness_id = coalesce(new.closed_by, app.me())) then
    raise exception 'A day with no sales needs a witness who is not the closer' using errcode = '23514';
  end if;
  if new.report_file is null and not new.closed_all_day
     and (tg_op = 'INSERT' or old.report_file is not null) then
    raise exception 'Add a photo of the Z report' using errcode = '23514';
  end if;
  if coalesce(new.card_tips, 0) > coalesce(new.card_payments, 0)
     and (tg_op = 'INSERT' or row(new.card_tips, new.card_payments) is distinct from row(old.card_tips, old.card_payments)) then
    raise exception 'Card tips can''t be more than the card payments' using errcode = '23514';
  end if;
  -- panel round 1: payments that do not add up to the Z sales need a reason and a witness
  gap := new.net_sales - (new.cash_expected + new.card_payments + new.other_payments);
  if abs(gap) > coalesce(tol, 300)
     and (tg_op = 'INSERT' or row(new.net_sales, new.cash_expected, new.card_payments, new.other_payments, new.pay_gap_reason, new.witness_id)
                              is distinct from row(old.net_sales, old.cash_expected, old.card_payments, old.other_payments, old.pay_gap_reason, old.witness_id))
     and (coalesce(trim(new.pay_gap_reason), '') = '' or new.witness_id is null or new.witness_id = new.closed_by) then
    raise exception 'Payments and sales are % RSD apart. Above % RSD it needs a reason and a witness who is not the closer', round(abs(gap)), round(coalesce(tol, 300))
      using errcode = '23514';
  end if;
  -- other payments (transfer, voucher, invoice) say what they are; above the tolerance a witness confirms them
  if new.other_payments > 0
     and (tg_op = 'INSERT' or row(new.other_payments, new.other_payments_note, new.witness_id)
                              is distinct from row(old.other_payments, old.other_payments_note, old.witness_id)) then
    if coalesce(trim(new.other_payments_note), '') = '' then
      raise exception 'Say what the other payments are (transfer, voucher or invoice) and the reference' using errcode = '23514';
    end if;
    if new.other_payments > coalesce(tol, 300) and (new.witness_id is null or new.witness_id = new.closed_by) then
      raise exception 'Other payments above % RSD need a witness who is not the closer', round(coalesce(tol, 300)) using errcode = '23514';
    end if;
  end if;
  -- card payments are checked against the terminal batch
  if new.card_payments > 0 and new.terminal_file is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal, new.terminal_file) is distinct from row(old.card_payments, old.card_terminal, old.terminal_file)) then
    raise exception 'Add a photo of the card terminal''s end-of-day slip' using errcode = '23514';
  end if;
  if new.card_payments > 0 and new.card_terminal is null
     and (tg_op = 'INSERT' or row(new.card_payments, new.card_terminal) is distinct from row(old.card_payments, old.card_terminal)) then
    raise exception 'Enter the card terminal total: card payments are checked against it' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- a reason or witness, once given, cannot be taken away
    if (coalesce(trim(old.diff_reason), '') <> '' and coalesce(trim(new.diff_reason), '') = '')
       or (coalesce(trim(old.pay_gap_reason), '') <> '' and coalesce(trim(new.pay_gap_reason), '') = '')
       or (old.witness_id is not null and new.witness_id is null) then
      raise exception 'A cash reason or witness cannot be removed once saved' using errcode = '23514';
    end if;
    -- a photo added later is free; replacing one already saved counts as a change
    if old.report_file is not null then skip := array_remove(skip, 'report_file'); end if;
    if old.terminal_file is not null then skip := array_remove(skip, 'terminal_file'); end if;
    -- a reason added later is free; rewording one already saved counts as a change (round 39)
    foreach col in array array['diff_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'pay_gap_reason', 'other_payments_note'] loop
      if coalesce(trim(to_jsonb(old) ->> col), '') <> '' then skip := array_remove(skip, col); end if;
    end loop;
    -- any change to the figures after the first save needs a second manager and a reason
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      if coalesce(trim(new.edit_reason), '') = '' or new.edit_reason is not distinct from old.edit_reason then
        raise exception 'This day is already closed. Say why the figures change' using errcode = '23514';
      end if;
      if new.edit_approver_id is null or new.edit_approver_id = app.me()
         or not app.may_approve_close(new.edit_approver_id, new.restaurant_id) then
        raise exception 'A change after the close needs a second manager of this restaurant to approve it' using errcode = '23514';
      end if;
      new.changed_after_close := true;
      -- a day corrected before these two were kept has no first card figure: it stays empty rather than showing a later one
      if not coalesce(old.changed_after_close, false) then
        new.original_terminal := old.card_terminal; new.original_card_diff := old.card_diff;
        new.original_paid_outs := old.paid_outs; new.original_voids := old.voids + old.comps;
        new.first_figures := jsonb_build_object('float_amount', old.float_amount, 'cash_expected', old.cash_expected, 'tips_paid_cash', old.tips_paid_cash, 'card_tips', old.card_tips, 'other_payments', old.other_payments, 'refunds', old.refunds, 'discounts', old.discounts, 'vat_20', old.vat_20, 'vat_10', old.vat_10);
      end if;
      new.original_cash_diff := coalesce(old.original_cash_diff, old.cash_diff);
      new.original_sales := coalesce(old.original_sales, old.net_sales);
      new.original_cash := coalesce(old.original_cash, old.cash_counted);
      new.original_card := coalesce(old.original_card, old.card_payments);
      -- figures that changed are checked again by a second person
      if row(new.net_sales, new.cash_expected, new.cash_counted, new.card_payments, new.card_terminal, new.card_tips)
         is distinct from row(old.net_sales, old.cash_expected, old.cash_counted, old.card_payments, old.card_terminal, old.card_tips) then
        new.slip_checked_by := null; new.slip_checked_at := null; new.slip_ok := null; new.slip_note := null;
      end if;
    else
      new.edit_reason := old.edit_reason;
      new.edit_approver_id := old.edit_approver_id;
    end if;
    new.edited_by := app.me();
    new.edited_at := now();
  else
    new.edit_reason := null; new.edit_approver_id := null; new.changed_after_close := false; new.original_cash_diff := null;
    new.original_sales := null; new.original_cash := null; new.original_card := null;
    new.original_terminal := null; new.original_card_diff := null;
    new.original_paid_outs := null; new.original_voids := null; new.first_figures := null;
  end if;
  return new;
end $function$;
commit;
