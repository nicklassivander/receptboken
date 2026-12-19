-- Säkerhetsfixar (dec 2026). Kör hela filen i Supabase SQL Editor. Den går att köra flera gånger.
-- Kräver att setup.sql, ownership.sql, ai_cache.sql, timers.sql och shopping.sql redan är körda.

-- 1. patch_recipe: samma regler som förut (ägaren ändrar allt, andra bara sina personliga fält),
--    men nu kontrolleras också typerna, så att ingen kan lägga in HTML/skript i t.ex. timesCooked.
create or replace function public.patch_recipe(p_id text, p_patch jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  if not public.recipe_role_at_least('contributor') then raise exception 'Ingen behörighet'; end if;
  if jsonb_typeof(p_patch) is distinct from 'object' then raise exception 'Ogiltig ändring'; end if;
  select data into d from recipes where id = p_id;
  if d is null then return; end if;
  if not public.recipe_is_owner(d) and exists (
    select 1 from jsonb_object_keys(p_patch) k
    where k not in ('favBy', 'cookLog', 'history', 'timesCooked', 'lastCooked', 'rating')
  ) then
    raise exception 'Bara den som lagt till receptet kan ändra det';
  end if;
  if (p_patch ? 'timesCooked' and jsonb_typeof(p_patch->'timesCooked') not in ('number', 'null'))
     or (jsonb_typeof(p_patch->'timesCooked') = 'number' and ((p_patch->>'timesCooked')::numeric < 0 or (p_patch->>'timesCooked')::numeric > 100000))
     or (p_patch ? 'rating' and jsonb_typeof(p_patch->'rating') not in ('number', 'null'))
     or (jsonb_typeof(p_patch->'rating') = 'number' and ((p_patch->>'rating')::numeric < 0 or (p_patch->>'rating')::numeric > 5))
     or (p_patch ? 'lastCooked' and jsonb_typeof(p_patch->'lastCooked') not in ('string', 'null'))
     or (jsonb_typeof(p_patch->'lastCooked') = 'string' and length(p_patch->>'lastCooked') > 40)
     or (p_patch ? 'favBy' and jsonb_typeof(p_patch->'favBy') not in ('array', 'null'))
     or (p_patch ? 'cookLog' and jsonb_typeof(p_patch->'cookLog') not in ('array', 'null'))
     or (p_patch ? 'history' and jsonb_typeof(p_patch->'history') not in ('array', 'null'))
  then
    raise exception 'Ogiltigt värde';
  end if;
  update recipes set data = data || p_patch, updated_at = now() where id = p_id;
end $$;
revoke all on function public.patch_recipe(text, jsonb) from public, anon;
grant execute on function public.patch_recipe(text, jsonb) to authenticated;

-- 2. Sparade AI-svar: appen får bara skriva sina egna sorters nycklar.
--    Veckans drink (weekdrink:*) skrivs bara av cron-funktionen (security definer går förbi RLS).
drop policy if exists ai_cache_ins on public.recipe_ai_cache;
create policy ai_cache_ins on public.recipe_ai_cache for insert to authenticated
  with check (public.recipe_role_at_least('contributor') and (key like 'web:%' or key like 'page:%' or key like 'drinkimg:%'));
drop policy if exists ai_cache_upd on public.recipe_ai_cache;
create policy ai_cache_upd on public.recipe_ai_cache for update to authenticated
  using (public.recipe_role_at_least('contributor') and (key like 'web:%' or key like 'page:%' or key like 'drinkimg:%'))
  with check (public.recipe_role_at_least('contributor') and (key like 'web:%' or key like 'page:%' or key like 'drinkimg:%'));
drop policy if exists ai_cache_sel on public.recipe_ai_cache;
create policy ai_cache_sel on public.recipe_ai_cache for select to authenticated
  using (public.recipe_role_at_least('viewer'));

-- 3. Bildlagringen: bara bilder, högst 10 MB. Skriva över/radera: den som laddade upp, eller editor/superanvändare.
update storage.buckets
  set allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/gif'],
      file_size_limit = 10485760
  where id = 'recipe-photos';
drop policy if exists recipe_photos_update on storage.objects;
create policy recipe_photos_update on storage.objects for update to authenticated
  using (bucket_id = 'recipe-photos' and public.recipe_role_at_least('contributor')
         and (owner = auth.uid() or public.recipe_role_at_least('editor')));
drop policy if exists recipe_photos_delete on storage.objects;
create policy recipe_photos_delete on storage.objects for delete to authenticated
  using (bucket_id = 'recipe-photos'
         and ((public.recipe_role_at_least('contributor') and owner = auth.uid()) or public.recipe_role_at_least('editor')));

-- 4. Inköpslistor: en medlem kan inte göra sig själv till ägare av någon annans lista.
create or replace function public.recipe_lists_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if lower(new.owner) is distinct from lower(old.owner) and auth.jwt() is not null then
    raise exception 'Ägaren av en lista kan inte ändras';
  end if;
  return new;
end $$;
drop trigger if exists recipe_lists_guard on public.recipe_lists;
create trigger recipe_lists_guard before update on public.recipe_lists
  for each row execute function public.recipe_lists_guard();

-- 5. Timrar: man kan bara ändra sina egna (tidigare kunde ett känt timer-id skriva över någon annans).
create or replace function public.recipe_timer_set(p_id text, p_fire_at timestamptz, p_title text, p_body text, p_url text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.recipe_my_role() is null then raise exception 'Ingen behörighet'; end if;
  if p_fire_at > now() + interval '2 days' then raise exception 'För lång timer'; end if;
  insert into recipe_timers (id, email, fire_at, title, body, url)
  values (left(p_id, 80), lower(auth.jwt() ->> 'email'), p_fire_at, left(p_title, 120), left(p_body, 300),
          case when p_url like '/%' and p_url not like '//%' then left(p_url, 300) else '/' end)
  on conflict (id) do update set fire_at = excluded.fire_at, title = excluded.title, body = excluded.body, url = excluded.url
    where recipe_timers.email = excluded.email;
end $$;
revoke all on function public.recipe_timer_set(text, timestamptz, text, text, text) from public, anon;
grant execute on function public.recipe_timer_set(text, timestamptz, text, text, text) to authenticated;

-- 6. Dagsgräns för Pappa/Matilda (api/ai.js anropar recipe_ai_tick före varje AI-anrop).
--    Alla: 150 anrop och 30 webbsökningar/sidhämtningar per dygn. Superanvändaren: 500 och 100.
create table if not exists public.recipe_ai_usage (
  email text not null,
  day date not null,
  n int not null default 0,
  web int not null default 0,
  primary key (email, day)
);
alter table public.recipe_ai_usage enable row level security;
-- (inga policies: nås bara via funktionerna nedan)

create or replace function public.recipe_ai_tick(p_web boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_day date := (now() at time zone 'Europe/Stockholm')::date;
  v_admin boolean := public.recipe_my_role() = 'admin';
  v_max int := case when v_admin then 500 else 150 end;
  v_max_web int := case when v_admin then 100 else 30 end;
  u recipe_ai_usage;
begin
  if public.recipe_my_role() is null then return jsonb_build_object('ok', false, 'why', 'role'); end if;
  insert into recipe_ai_usage (email, day) values (v_me, v_day) on conflict do nothing;
  select * into u from recipe_ai_usage where email = v_me and day = v_day for update;
  if u.n >= v_max or (p_web and u.web >= v_max_web) then
    return jsonb_build_object('ok', false, 'why', case when u.n >= v_max then 'day' else 'web' end, 'n', u.n, 'web', u.web);
  end if;
  update recipe_ai_usage set n = n + 1, web = web + case when p_web then 1 else 0 end where email = v_me and day = v_day;
  if random() < 0.02 then delete from recipe_ai_usage where day < v_day - 90; end if;
  return jsonb_build_object('ok', true, 'n', u.n + 1);
end $$;
revoke all on function public.recipe_ai_tick(boolean) from public, anon;
grant execute on function public.recipe_ai_tick(boolean) to authenticated;

-- Superanvändaren: se förbrukningen senaste 30 dagarna
create or replace function public.recipe_admin_ai_usage()
returns table (email text, day date, n int, web int)
language plpgsql stable security definer set search_path = public as $$
begin
  if public.recipe_my_role() is distinct from 'admin' then raise exception 'Endast superanvändare'; end if;
  return query select u.email, u.day, u.n, u.web from recipe_ai_usage u where u.day > current_date - 30 order by u.day desc, u.n desc;
end $$;
revoke all on function public.recipe_admin_ai_usage() from public, anon;
grant execute on function public.recipe_admin_ai_usage() to authenticated;

select 'klart' as sakerhet;
