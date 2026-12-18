-- Fresh board round 2, package L (18 Dec): staff and Serbian.
-- L1 a paid or unpaid leave decision states only the reason chosen from the list, never the staff member's private
--    note to the manager.
-- L2 leave recorded already approved (a GM or HR enters it) tells the person that the decision is ready to open and
--    confirm, with a link to it.
-- L3 Serbian notification texts: no double full stop after a weekday and date.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000152'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000152 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

-- L1
select pg_temp.patch('app.leave_letter_data_core(uuid)', $a$'reason', nullif(trim(coalesce(q.reason, q.note, '')), '')$a$,
  $a$'reason', nullif(trim(coalesce(q.reason, '')), '')$a$);

-- L2
select pg_temp.patch('app.leave_letter_sync()',
  $a$            dat, encode(digest(dat::text, 'sha256'), 'hex'));
  end if;$a$,
  $a$            dat, encode(digest(dat::text, 'sha256'), 'hex'));
    -- entered already approved: no approval notice goes out, so say the decision is ready
    if tg_op = 'INSERT' then
      perform app.notify(new.person_id, 'leave_letter', new.id::text || ':letter:' || v, 'Your leave decision is ready',
        'Open it and confirm you received it.', 'Rešenje o odsustvu je spremno', 'Otvori ga i potvrdi prijem.', '#/letter?id=' || new.id);
    end if;
  end if;$a$);

-- L3
create or replace function app.day_sr0(d date) returns text language sql immutable as $$
  select (array['pon', 'uto', 'sre', 'čet', 'pet', 'sub', 'ned'])[extract(isodow from d)::int] || ' ' || to_char(d, 'DD.MM')
$$;
select pg_temp.patch('app.notify_request()', $a$smenu %s.', who, app.day_sr(new.start_date))$a$, $a$smenu %s.', who, app.day_sr0(new.start_date))$a$);
select pg_temp.patch('public.agree_swap(uuid)', $a$tvoju smenu %s. Sledeće je odobrava menadžer.', mate, app.day_sr(r.start_date))$a$,
  $a$tvoju smenu %s. Sledeće je odobrava menadžer.', mate, app.day_sr0(r.start_date))$a$);
select pg_temp.patch('app.notify_swap_done()', $a$osobe %s %s.', who, app.day_sr(new.start_date))$a$, $a$osobe %s %s.', who, app.day_sr0(new.start_date))$a$);

commit;
