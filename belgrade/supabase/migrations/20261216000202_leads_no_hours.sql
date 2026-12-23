-- Department leads plan the rota only (Zsolt, 23 Dec 2026): the GM or manager confirms all hours, also the clocked ones.
-- The function stays for the record; nobody signed in can call it any more.
begin;
revoke all on function public.lead_confirm_hours(uuid[]) from public, anon, authenticated;
commit;
