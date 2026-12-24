-- Review round 100: a shift taken off because someone reported sick for later days still counts for sick pay,
-- and a cancelled swap tells the colleague who had agreed.
begin;

-- Planned days are found from the day before the sickness starts, or the day before it was recorded if that is earlier.
do $x$
declare s text := pg_get_functiondef('app.leave_frees_shifts()'::regprocedure); a text := 'a.at >= (new.start_date - 1)::timestamp'; begin
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'leave_frees_shifts changed'; end if;
  execute replace(s, a, 'a.at >= least(new.start_date - 1, (new.created_at at time zone ''Europe/Belgrade'')::date - 1)::timestamp');
end $x$;

create or replace function public.cancel_request(req uuid) returns void language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare r public.requests; who text; d text;
begin
  update public.requests set status = 'cancelled'
  where id = req and person_id = app.me() and status = 'pending' returning * into r;
  if not found then raise exception 'Only your own pending request can be cancelled'; end if;
  if r.kind = 'swap' then
    update public.notifications set read_at = now() where kind = 'swap_approve' and ref = r.id::text and read_at is null;
    if r.swap_agreed_at is not null then
      who := (select full_name from public.people where id = r.person_id); d := to_char(r.start_date, 'DD.MM.YYYY');
      perform app.notify(r.swap_person_id, 'swap_off', r.id::text, 'Swap cancelled', who || ' cancelled the swap for ' || d || '. Your shifts stay as they were.',
        'Zamena je otkazana', 'Otkazana je zamena za ' || d || ' (' || who || '). Tvoje smene ostaju kakve su bile.', '#/leave');
    end if;
  end if;
end $f$;
commit;
