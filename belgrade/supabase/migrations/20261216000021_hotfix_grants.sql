-- Hotfix after bug hunt 4 (15 Dec 2026): two permissions migration 20 left out.
-- 1 The new "usual working days" column could not be saved: HR could not save a person, nobody could add one.
grant insert (work_days), update (work_days) on public.people to authenticated;
-- 2 leave_left reads app.leave_base with the caller's rights (row security still applies), so signed-in users
--   need to run it: without this the staff Days off page and the managers' request list failed.
grant execute on function app.leave_base(uuid, integer) to authenticated;
