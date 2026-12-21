-- Fresh board round 3, seat 10 (Serbian): the Serbian the server writes itself.
-- S1 every Serbian notification: a full date ends with one dot (never "01.12.2026 " or "18.12.."), hours and
--    thousands in Serbian style. Done once, on insert, so the screen and the push say the same.
-- S2 ti, not vi; plural forms in the weekly lists and the last-day notice; payslip month as 12.2026.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000159'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000159 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

create or replace function app.sr_text(t text) returns text language sql immutable set search_path = pg_temp as $$
  select regexp_replace(regexp_replace(regexp_replace(regexp_replace(t,
    '(?<![0-9./-])([0-9]{2}\.[0-9]{2}\.[0-9]{4})(?![.0-9/-])', '\1.', 'g'),      -- missing final dot
    '([0-9]{1,2}\.[0-9]{2}\.([0-9]{4}\.)?)\.(?!\.)', '\1', 'g'),                  -- double dot
    '([0-9])\.([0-9]{1,2}) h\M', '\1,\2 h', 'g'),                                 -- 22.3 h
    '([0-9]),([0-9]{3}) RSD', '\1.\2 RSD', 'g')                                   -- 12,000 RSD
$$;
revoke all on function app.sr_text(text) from public, anon;
grant execute on function app.sr_text(text) to authenticated, service_role;

create or replace function app.notification_sr() returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  new.title_sr := app.sr_text(new.title_sr);
  new.body_sr := app.sr_text(new.body_sr);
  return new;
end $$;
revoke all on function app.notification_sr() from public, anon;
grant execute on function app.notification_sr() to authenticated;
drop trigger if exists notification_sr on public.notifications;
create trigger notification_sr before insert or update of title_sr, body_sr on public.notifications
  for each row execute function app.notification_sr();

create or replace function pg_temp.patch(fn regprocedure, a text, b text) returns void language plpgsql as $$
declare def text := pg_get_functiondef(fn);
begin
  if position(a in def) = 0 then raise exception 'patch: text not found in %: %', fn, left(a, 80); end if;
  execute replace(def, a, b);
end $$;

select pg_temp.patch('app.guard_hours()'::regprocedure,
  $a$Otvorite njegovu/njenu stranu: izuzmite radne dane iz odsustva, ili završite bolovanje$a$,
  $a$Otvori njegovu/njenu stranu: izuzmi radne dane iz odsustva ili završi bolovanje$a$);
select pg_temp.patch('app.api_alert(text,uuid,integer)'::regprocedure, $a$promenite pristup$a$, $a$promeni pristup$a$);
select pg_temp.patch('app.cut_leave_at_last_day()'::regprocedure,
  $a$format(' %s zahtev(a) za odsustvo posle njega je skraćeno ili otkazano.', cut + gone)$a$,
  $a$format(' %s %s ili %s.', cut + gone,
       app.sr_plural(cut + gone, 'zahtev za odsustvo posle njega je skraćen', 'zahteva za odsustvo posle njega su skraćena', 'zahteva za odsustvo posle njega je skraćeno'),
       app.sr_plural(cut + gone, 'otkazan', 'otkazana', 'otkazano'))$a$);
select pg_temp.patch('app.cut_leave_at_last_day()'::regprocedure, $a$: pitajte menadžera.$a$, $a$: pitaj menadžera.$a$);
select pg_temp.patch('app.weekly_cert_list()'::regprocedure,
  $a$format('%s isteklo, %s ističe u narednih 14 dana (sanitarni pregled, higijenski minimum, radne dozvole).', n_exp, n_soon),$a$,
  $a$format('%s %s, %s %s u narednih 14 dana (sanitarni pregled, higijenski minimum, radne dozvole).',
                n_exp, app.sr_plural(n_exp, 'uverenje je isteklo', 'uverenja su istekla', 'uverenja je isteklo'),
                n_soon, app.sr_plural(n_soon, 'ističe', 'ističu', 'ističe')),$a$);
select pg_temp.patch('app.hand_hours_weekly()'::regprocedure,
  $a$format('Prošle nedelje je %s %s (%s h) uneto ili promenjeno ručno, ne sa sata za prijavu. Proveri ko ih je uneo i ko potvrdio.',
                n, app.sr_plural(n, 'red', 'reda', 'redova'), hrs),$a$,
  $a$format('Prošle nedelje %s %s %s (%s h) ručno, ne sa sata za prijavu. Proveri ko ih je uneo i ko potvrdio.',
                app.sr_plural(n, 'je', 'su', 'je'), n,
                app.sr_plural(n, 'red unet ili promenjen', 'reda uneta ili promenjena', 'redova uneto ili promenjeno'), hrs),$a$);
select pg_temp.patch('public.add_payslip(uuid,date,text,text,integer)'::regprocedure,
  $a$'Tvoj platni listić za ' || to_char(m0, 'MM/YYYY') || ' je u Mojim dokumentima.'$a$,
  $a$'Tvoj platni listić za ' || to_char(m0, 'MM.YYYY.') || ' je u Mojim dokumentima.'$a$);
-- amounts with thousands separators (the Serbian text turns them into dots above)
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$round(new.cash_diff)::text$a$, $a$to_char(round(new.cash_diff), 'FM999,999,999,990')$a$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$round(new.pay_gap)::text$a$, $a$to_char(round(new.pay_gap), 'FM999,999,999,990')$a$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$round(new.other_payments)::text$a$, $a$to_char(round(new.other_payments), 'FM999,999,999,990')$a$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$round(new.voids + new.comps)::text$a$, $a$to_char(round(new.voids + new.comps), 'FM999,999,999,990')$a$);
select pg_temp.patch('app.close_signoff_ask()'::regprocedure, $a$round(new.paid_outs)::text$a$, $a$to_char(round(new.paid_outs), 'FM999,999,999,990')$a$);

commit;
