-- Removes the TEST DATA added by test_data.sql and test_data_miya.sql: everyone with an @test.bottega.invalid
-- or @test.miya.invalid email, and everything that points at them. Run once, before the real pilot starts
-- (Supabase SQL Editor or psql). It finds every link to people itself, so new tables are covered:
--   a link that may be empty (approved_by, confirmed_by...) is emptied where the rules allow; a row that belongs to a test person
--   (their shifts, hours, requests, pay...) is deleted, together with anything that points at that row.
-- All in one transaction: if anything fails, nothing changes. Budgets and forecasts are kept.
begin;
create temp table test_people on commit drop as
  select id from public.people where email like '%@test.bottega.invalid' or email like '%@test.miya.invalid';

create or replace function pg_temp.purge(tbl regclass, col text, ids uuid[], depth int default 0) returns void
language plpgsql as $$
declare fk record; child uuid[];
begin
  if depth > 6 or ids is null or cardinality(ids) = 0 then return; end if;
  -- everything that points at the rows about to go (single-column links to this table's id)
  for fk in
    select c.conrelid::regclass as rtbl, a.attname as rcol, a.attnotnull as notnull, c.confdeltype as ondel
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    join pg_attribute ra on ra.attrelid = c.confrelid and ra.attnum = c.confkey[1]
    where c.contype = 'f' and c.confrelid = tbl and cardinality(c.conkey) = 1 and ra.attname = 'id'
  loop
    if fk.ondel in ('c', 'n', 'd') then continue;                       -- the database handles it
    else
      if not fk.notnull then
        begin   -- empty the link; if a rule needs it (a swap needs the colleague), the row goes instead
          execute format('update %s set %I = null where %I = any ($1)', fk.rtbl, fk.rcol, fk.rcol) using ids;
          continue;
        exception when check_violation or not_null_violation or raise_exception then null;
        end;
      end if;
      if exists (select 1 from pg_attribute where attrelid = fk.rtbl and attname = 'id' and not attisdropped) then
        execute format('select array_agg(id) from %s where %I = any ($1)', fk.rtbl, fk.rcol) into child using ids;
        perform pg_temp.purge(fk.rtbl, 'id', child, depth + 1);
      else
        execute format('delete from %s where %I = any ($1)', fk.rtbl, fk.rcol) using ids;
      end if;
    end if;
  end loop;
  execute format('delete from %s where %I = any ($1)', tbl, col) using ids;
end $$;

-- stored summaries and test rota weeks of the two restaurants
delete from public.daily_summary where restaurant_id in (select id from public.restaurants where code in ('BOTTEGA-GAL', 'MIYA-GAL'));
select pg_temp.purge('public.people', 'id', (select array_agg(id) from test_people));
delete from public.rota_weeks w where w.restaurant_id in (select id from public.restaurants where code in ('BOTTEGA-GAL', 'MIYA-GAL'))
  and not exists (select 1 from public.shifts s where s.restaurant_id = w.restaurant_id and s.work_date between w.week_start and w.week_start + 6);
commit;
select count(*) as people_left from public.people;
