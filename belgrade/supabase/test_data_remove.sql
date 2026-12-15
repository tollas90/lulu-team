-- Removes the TEST DATA added by test_data.sql and test_data_miya.sql (everyone with an @test.bottega.invalid email,
-- their shifts, hours, requests and pay, plus Bottega's test rota weeks, Close the day records
-- and mother board rows). Run in the Supabase SQL Editor before the real pilot starts.
begin;
delete from public.clock_entries where person_id in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.rota_notes    where created_by in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.daily_summary where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL');
delete from public.daily_closes  where closed_by in (select id from public.people where email like '%@test.bottega.invalid');
update public.rota_weeks set published_by = null where published_by in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.rota_weeks where restaurant_id = (select id from public.restaurants where code = 'BOTTEGA-GAL')
  and not exists (select 1 from public.shifts s join public.people p on p.id = s.person_id
                  where s.restaurant_id = rota_weeks.restaurant_id and p.email not like '%@test.bottega.invalid'
                    and s.work_date between rota_weeks.week_start and rota_weeks.week_start + 6);
delete from public.pay_changes where requested_by in (select id from public.people where email like '%@test.bottega.invalid')
                                 or person_id   in (select id from public.people where email like '%@test.bottega.invalid');
update public.requests set decided_by = null where decided_by in (select id from public.people where email like '%@test.bottega.invalid');
update public.hours set confirmed_by = null, week_approved_by = null
  where confirmed_by in (select id from public.people where email like '%@test.bottega.invalid')
     or week_approved_by in (select id from public.people where email like '%@test.bottega.invalid');
delete from public.people where email like '%@test.bottega.invalid';
-- Miya (test_data_miya.sql, @test.miya.invalid)
delete from public.clock_entries where person_id in (select id from public.people where email like '%@test.miya.invalid');
delete from public.rota_notes    where created_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.daily_summary where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.daily_closes  where closed_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.restaurant_budgets where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
delete from public.forecast_overrides where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL');
update public.rota_weeks set published_by = null where published_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.rota_weeks where restaurant_id = (select id from public.restaurants where code = 'MIYA-GAL')
  and not exists (select 1 from public.shifts s join public.people p on p.id = s.person_id
                  where s.restaurant_id = rota_weeks.restaurant_id and p.email not like '%@test.miya.invalid'
                    and s.work_date between rota_weeks.week_start and rota_weeks.week_start + 6);
delete from public.pay_changes where requested_by in (select id from public.people where email like '%@test.miya.invalid')
                                 or person_id   in (select id from public.people where email like '%@test.miya.invalid');
update public.requests set decided_by = null where decided_by in (select id from public.people where email like '%@test.miya.invalid');
update public.hours set confirmed_by = null, week_approved_by = null
  where confirmed_by in (select id from public.people where email like '%@test.miya.invalid')
     or week_approved_by in (select id from public.people where email like '%@test.miya.invalid');
delete from public.people where email like '%@test.miya.invalid';
commit;
select count(*) as people_left from public.people;
