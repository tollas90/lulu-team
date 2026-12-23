-- Board round 43 (23 Dec). Saving a person's page or adding a person was refused for everybody: the form sends "gender" (for the
-- wording of Serbian letters) and nobody had the right to write it. No existing row is changed.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000209'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000209 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

grant insert (gender), update (gender) on public.people to authenticated;

commit;
