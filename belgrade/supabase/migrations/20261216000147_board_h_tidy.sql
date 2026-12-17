-- Fresh board, package H (17 Dec): Serbian and security tidy-up.
-- H1 signed-out visitors (anon) get no rights on any table or sequence: they only call the sign-in functions,
--    which run as their owner. Tables made later do not hand anon rights either.
-- H2 pgcrypto functions (crypt, digest, pgp_*...) are not callable by signed-out visitors.
-- H3 messages from the database speak to staff with "ti", like the app (Tvoj poslednji dan, Tvoje bolovanje...),
--    and app.sr_plural gives 1 pitanje / 3 pitanja / 5 pitanja.
-- H4 people.gender (m/f, set by HR) so the leave decision says Zaposleni or Zaposlena instead of Zaposleni/a;
--    letters made from now on carry it.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000147'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000147 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- H1 ------------------------------------------------------------------------------------------------------------
revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;
alter default privileges in schema public revoke all on tables from anon;
alter default privileges in schema public revoke all on sequences from anon;

-- H2 ------------------------------------------------------------------------------------------------------------
do $h2$ declare f record; r text; begin
  for f in select p.oid::regprocedure as sig from pg_depend d
             join pg_extension e on e.oid = d.refobjid and e.extname = 'pgcrypto'
             join pg_proc p on p.oid = d.objid where d.deptype = 'e' loop
    -- every role that works today keeps it; only the public grant (and so anon) goes
    foreach r in array array['authenticated', 'service_role', 'postgres', 'supabase_admin', 'supabase_auth_admin',
                             'supabase_storage_admin', 'supabase_realtime_admin', 'dashboard_user', 'authenticator'] loop
      if exists (select 1 from pg_roles where rolname = r) then
        execute format('grant execute on function %s to %I', f.sig, r);
      end if;
    end loop;
    execute format('revoke execute on function %s from public', f.sig);
    execute format('revoke execute on function %s from anon', f.sig);
  end loop;
end $h2$;

-- H3 ------------------------------------------------------------------------------------------------------------
create or replace function app.sr_plural(n numeric, one text, few text, many text) returns text
language sql immutable set search_path = pg_temp as $$
  select case when n is null or n <> trunc(n) then many
              when abs(n)::bigint % 10 = 1 and abs(n)::bigint % 100 <> 11 then one
              when abs(n)::bigint % 10 between 2 and 4 and abs(n)::bigint % 100 not between 12 and 14 then few
              else many end
$$;

do $h3$ declare fn regprocedure; def text; was text;
  pairs text[][] := array[
    array['zamenio vaš zahtev', 'zamenio tvoj zahtev'],
    array['Vaše bolovanje', 'Tvoje bolovanje'],
    array['Vaš poslednji dan', 'Tvoj poslednji dan'],
    array['%s: %s pitanja, oko %s min. Tvoje', '%s: %s, oko %s min. Tvoje'],
    array['Ne pišite imena niti išta po čemu se vidi ko ste.'', s.title, nq, mins',
          'Ne piši imena niti išta po čemu se vidi ko si.'', s.title, nq || '' '' || app.sr_plural(nq, ''pitanje'', ''pitanja'', ''pitanja''), mins']];
  i int;
begin
  for fn in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname in ('public', 'app') and p.prokind = 'f'
               and p.prosrc ~ '(zamenio vaš zahtev|Vaše bolovanje|Vaš poslednji dan|Ne pišite imena)' loop
    def := pg_get_functiondef(fn); was := def;
    for i in 1 .. array_length(pairs, 1) loop
      def := replace(def, pairs[i][1], pairs[i][2]);
    end loop;
    if def <> was then execute def; end if;
  end loop;
end $h3$;

-- H4 ------------------------------------------------------------------------------------------------------------
alter table public.people add column if not exists gender text check (gender in ('m', 'f'));
comment on column public.people.gender is 'm or f, set by HR, only for the Serbian wording of letters (Zaposleni / Zaposlena)';

do $h4$ begin
  if to_regprocedure('app.leave_letter_data_core(uuid)') is null then
    alter function app.leave_letter_data(uuid) rename to leave_letter_data_core;
  end if;
end $h4$;
revoke all on function app.leave_letter_data_core(uuid) from public, anon;

create or replace function app.leave_letter_data(req uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select case when d is null then null else d || jsonb_build_object('gender', p.gender) end
    from (select app.leave_letter_data_core(req) as d) x
    left join public.requests q on q.id = req
    left join public.people p on p.id = q.person_id
$$;
revoke all on function app.leave_letter_data(uuid) from public, anon;

commit;
