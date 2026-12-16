-- Web push keys are made by the send-push function itself on its first run and kept with the push token in
-- app.push_config (no client can read it). The private key never leaves the server and is never in the repository.
-- Pages read only the public key, through public.push_public_key().
alter table app.push_config add column if not exists vapid jsonb;
alter table app.push_config enable row level security;
revoke all on app.push_config from public, anon, authenticated;

create or replace function public.push_vapid() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select vapid from app.push_config limit 1
$$;
revoke execute on function public.push_vapid() from public, anon, authenticated;
grant execute on function public.push_vapid() to service_role;

-- Set once: a second call never replaces keys phones have already subscribed with.
create or replace function public.set_push_vapid(k jsonb) returns boolean
language sql security definer set search_path = public, pg_temp as $$
  with u as (update app.push_config set vapid = k where vapid is null returning 1) select exists (select 1 from u)
$$;
revoke execute on function public.set_push_vapid(jsonb) from public, anon, authenticated;
grant execute on function public.set_push_vapid(jsonb) to service_role;

create or replace function public.push_public_key() returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select vapid->>'publicRaw' from app.push_config limit 1
$$;
revoke execute on function public.push_public_key() from public, anon;
grant execute on function public.push_public_key() to authenticated;

-- The minute job also runs once while there are no keys yet, so the function makes them.
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'belgrade-push';
  perform cron.schedule('belgrade-push', '* * * * *', $j$
    select net.http_post(url := c.url, body := '{}'::jsonb,
                         headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-token', c.token))
    from app.push_config c
    where c.vapid is null
       or exists (select 1 from public.notifications n join public.push_subscriptions s on s.person_id = n.person_id
                  where n.push_state = 'waiting' and n.created_at > now() - interval '1 day')$j$);
exception when others then
  raise notice 'Push schedule not set here (%). On Supabase it needs pg_cron and pg_net.', sqlerrm;
end $$;
