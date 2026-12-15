-- My details: everyone can add a small profile photo and keep their own phone number and email up to date.
-- Staff sign in with name + PIN, so their email is contact only and they may change it.
-- Managers sign in with their email, so only HR changes a manager's email (as before).

alter table public.people add column if not exists photo_path text
  check (photo_path is null or (length(photo_path) between 10 and 200 and photo_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]+$'));

-- 1 Phone and email --------------------------------------------------------------------------------
create or replace function public.update_my_details(p_phone text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  pid uuid := app.me();
  old_email text;
  ph text := nullif(regexp_replace(trim(coalesce(p_phone, '')), '\s+', ' ', 'g'), '');
  em text := nullif(lower(trim(coalesce(p_email, ''))), '');
begin
  if pid is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if ph is not null and (ph !~ '^\+?[0-9 ()/-]{6,24}$' or length(regexp_replace(ph, '\D', '', 'g')) < 6) then
    raise exception 'That phone number does not look right. Use digits, for example +381 64 123 4567' using errcode = '22023';
  end if;
  if em is not null and (length(em) > 120 or em !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$') then
    raise exception 'That email address does not look right' using errcode = '22023';
  end if;
  select email into old_email from public.people where id = pid;
  if em is distinct from lower(old_email) then
    if app.person_rank(pid) > 0 then
      raise exception 'You sign in with your email, so HR changes it for you' using errcode = '42501';
    end if;
    if em like '%@pin.lafayette.rs' or em like '%.invalid' then
      raise exception 'That email address cannot be used' using errcode = '22023';
    end if;
    if em is not null and exists (select 1 from public.people where lower(email) = em and id <> pid) then
      raise exception 'Someone else already uses that email address' using errcode = '23505';
    end if;
  end if;
  perform set_config('app.linking', 'on', true);
  update public.people set phone = ph, email = case when em is distinct from lower(old_email) then em else email end where id = pid;
  perform set_config('app.linking', 'off', true);
  return jsonb_build_object('phone', ph, 'email', (select email from public.people where id = pid));
end $$;
revoke all on function public.update_my_details(text, text) from public, anon;
grant execute on function public.update_my_details(text, text) to authenticated;

-- 2 Photo -----------------------------------------------------------------------------------------
-- Private bucket, one folder per person. You add and remove your own; your managers and HR can see it.
create or replace function public.set_my_photo(p_path text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare pid uuid := app.me(); old text;
begin
  if pid is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if p_path is not null and p_path !~ ('^' || pid::text || '/[A-Za-z0-9._-]+$') then
    raise exception 'That photo is not yours' using errcode = '42501';
  end if;
  if p_path is not null and to_regclass('storage.objects') is not null
     and not exists (select 1 from storage.objects where bucket_id = 'profile-photos' and name = p_path) then
    raise exception 'Upload the photo first' using errcode = '22023';
  end if;
  select photo_path into old from public.people where id = pid;
  perform set_config('app.linking', 'on', true);
  update public.people set photo_path = p_path where id = pid;
  perform set_config('app.linking', 'off', true);
  return old;   -- the page removes the old file
end $$;
revoke all on function public.set_my_photo(text) from public, anon;
grant execute on function public.set_my_photo(text) to authenticated;

do $$ begin
  if to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('profile-photos', 'profile-photos', false, 524288, array['image/jpeg', 'image/webp'])
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                                   allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists profile_photos_read on storage.objects';
    execute 'drop policy if exists profile_photos_add on storage.objects';
    execute 'drop policy if exists profile_photos_remove on storage.objects';
    execute $p$create policy profile_photos_read on storage.objects for select to authenticated
      using (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) is not null
             and (app.try_uuid((storage.foldername(name))[1]) = app.me()
                  or exists (select 1 from public.people p where p.id = app.try_uuid((storage.foldername(name))[1])
                             and (app.is_manager(p.restaurant_id) or app.is_hr(p.restaurant_id)))))$p$;
    execute $p$create policy profile_photos_add on storage.objects for insert to authenticated
      with check (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) = app.me())$p$;
    execute $p$create policy profile_photos_remove on storage.objects for delete to authenticated
      using (bucket_id = 'profile-photos' and app.try_uuid((storage.foldername(name))[1]) = app.me())$p$;
  end if;
end $$;
