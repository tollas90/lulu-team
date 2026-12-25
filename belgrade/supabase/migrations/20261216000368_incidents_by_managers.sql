-- The team reports repairs only; incidents are written down by managers, the head chef, group HR and owners.

create or replace function app.may_report_incident(rid uuid) returns boolean language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select app.manages(rid) or app.is_group_hr() or app.owns(rid) or (app.is_head_chef() and app.is_member(rid)) $f$;
revoke all on function app.may_report_incident(uuid) from public, anon;

CREATE OR REPLACE FUNCTION public.report_issue(p_rid uuid, p_kind text, p_title text, p_detail text DEFAULT NULL::text, p_injury boolean DEFAULT false, p_category text DEFAULT NULL::text, p_urgent boolean DEFAULT NULL::boolean, p_photo text DEFAULT NULL::text, p_key uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare iid uuid; hurt boolean := coalesce(p_injury, false) and p_kind = 'incident'; ttl text := left(btrim(coalesce(p_title, '')), 120); rn text;
        urg boolean := coalesce(p_urgent, p_kind = 'incident') or (coalesce(p_injury, false) and p_kind = 'incident');
        cat text := coalesce(p_category, case when p_kind = 'maintenance' then 'equipment' when coalesce(p_injury, false) then 'accident' else 'other' end);
begin
  if app.me() is null or p_rid is null or app.is_head_office(p_rid) or not (app.manages(p_rid) or app.is_member(p_rid) or app.on_shift(p_rid)) then
    raise exception 'You do not work at this restaurant' using errcode = '42501';
  end if;
  if p_kind not in ('incident', 'maintenance') then raise exception 'Pick incident or repair'; end if;
  -- round 56: an accident is never a repair, whatever was ticked above it
  if p_kind = 'maintenance' and p_category = 'accident' then p_kind := 'incident'; hurt := true; urg := true; end if;
  -- Zsolt, 25 Dec: the team reports what is broken; an incident is written down by a manager
  if p_kind = 'incident' and not app.may_report_incident(p_rid) then
    raise exception 'Only a manager writes down an incident. Tell the manager on duty right away' using errcode = '42501';
  end if;
  if length(ttl) < 2 then raise exception 'Say what happened' using errcode = '23514'; end if;
  perform pg_advisory_xact_lock(hashtext('issue:' || app.me()::text));
  if p_key is not null then
    select id into iid from public.ops_issues where created_by = app.me() and client_key = p_key;
    if iid is not null then return iid; end if;
  end if;
  if (select count(*) from public.ops_issues where created_by = app.me() and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'That is a lot of reports in one hour. Tell your manager directly' using errcode = '23514';
  end if;
  if p_photo is not null and (p_photo not like p_rid::text || '/' || app.me()::text || '/%' or not app.storage_has('issue-photos', p_photo)) then
    raise exception 'The photo was not uploaded. Take it again' using errcode = '23514';
  end if;
  insert into public.ops_issues (restaurant_id, kind, title, detail, injury, created_by, category, urgent, photo, client_key)
  values (p_rid, p_kind, ttl, nullif(left(btrim(coalesce(p_detail, '')), 2000), ''), hurt, app.me(), cat, urg, p_photo, p_key) returning id into iid;
  perform app.issue_tell(iid);
  return iid;
end $function$;
