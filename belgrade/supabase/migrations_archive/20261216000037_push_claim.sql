-- A notice could be pushed twice when one run of the every-minute push job overlapped the next.
-- Each run now claims its notices first ('sending'), skipping any another run holds; a claim older than
-- 10 minutes (a run that crashed) can be claimed again.
alter table public.notifications drop constraint if exists notifications_push_state_check;
alter table public.notifications add constraint notifications_push_state_check
  check (push_state in ('waiting', 'sending', 'sent', 'none', 'failed'));

create or replace function public.claim_push_notices(max_n integer default 200)
returns table (id uuid, person_id uuid, title_en text, body_en text, title_sr text, body_sr text, url text)
language sql volatile security definer set search_path = public, pg_temp as $$
  update public.notifications n set push_state = 'sending', pushed_at = now()
  where n.id in (select x.id from public.notifications x
                 where x.created_at > now() - interval '1 day'
                   and (x.push_state = 'waiting' or (x.push_state = 'sending' and x.pushed_at < now() - interval '10 minutes'))
                 order by x.created_at limit max_n
                 for update skip locked)
  returning n.id, n.person_id, n.title_en, n.body_en, n.title_sr, n.body_sr, n.url
$$;
revoke all on function public.claim_push_notices(integer) from public, anon, authenticated;
grant execute on function public.claim_push_notices(integer) to service_role;
