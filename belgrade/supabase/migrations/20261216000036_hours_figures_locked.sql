-- The stored night and holiday hours could be written directly by anyone allowed to edit hours
-- (the trigger only fired on some columns). Now every insert and update works them out again,
-- so a written value is always replaced by the real figure.
drop trigger if exists zz_hours_calc on public.hours;
create trigger zz_hours_calc before insert or update on public.hours
  for each row execute function app.hours_calc();
