-- Avisering till superanvändaren när någon begär tillgång (dec 2026).
-- Kräver access-requests.sql, shopping.sql och notify-cooking.sql. Kör hela filen i Supabase SQL Editor, går att köra flera gånger.

-- 1. Vem som helst (även utloggad) kan skicka en förfrågan
create or replace function public.recipe_request_access(p_email text, p_name text, p_message text)
returns text language plpgsql security definer set search_path = public as $$
declare e text := lower(trim(p_email)); v_new boolean;
begin
  if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(e) > 200 then raise exception 'Ogiltig e-postadress'; end if;
  if exists (select 1 from recipe_users where email = e) then return 'har_tillgang'; end if;
  if (select count(*) from recipe_access_requests where created_at > now() - interval '1 hour') >= 20 then
    raise exception 'För många förfrågningar just nu, försök senare';
  end if;
  v_new := not exists (select 1 from recipe_access_requests where lower(email) = e);
  insert into recipe_access_requests (email, name, message)
  values (e, left(nullif(trim(p_name), ''), 80), left(nullif(trim(p_message), ''), 500))
  on conflict ((lower(email))) do update set name = excluded.name, message = excluded.message, created_at = now();
  -- Avisering till superanvändarna, bara första gången. Får aldrig stoppa själva förfrågan.
  if v_new then
    begin
      insert into recipe_notify_queue (actor, kind, extra, to_email)
      select e, 'access', left(nullif(trim(p_name), ''), 40), lower(u.email) from recipe_users u where u.role = 'admin';
    exception when others then null;
    end;
  end if;
  return 'skickad';
end $$;

-- 2. Utskicket: samma som i notify-cooking.sql + access
create or replace function public.recipe_notify_due(p_secret text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare items jsonb;
begin
  if p_secret is null or p_secret is distinct from (select value from recipe_settings where key = 'cron_secret') then
    raise exception 'Nekad';
  end if;
  with q as (
    select * from recipe_notify_queue where sent_at is null order by at limit 50 for update skip locked
  ), marked as (
    update recipe_notify_queue n set sent_at = now() from q where n.id = q.id returning n.id
  ), ev as (
    select q.*, r.data as rd, b.data as bd,
           coalesce(nullif(u.name, ''), initcap(split_part(q.actor, '@', 1))) as actor_name,
           lower(coalesce(r.data ->> 'addedBy', (select email from recipe_users where role = 'admin' order by created_at limit 1))) as owner,
           lower(coalesce(b.data ->> 'addedBy', (select email from recipe_users where role = 'admin' order by created_at limit 1))) as base_owner
    from q
    left join recipes r on r.id = q.recipe_id
    left join recipes b on b.id = r.data ->> 'variantOf'
    left join recipe_users u on lower(u.email) = q.actor
  ), rcpt as (
    select ev.*, lower(ru.email) as rcpt from ev join recipe_users ru on true
    where (ev.kind in ('test', 'list', 'access') and lower(ru.email) = ev.to_email)
       or (ev.kind in ('added', 'cooked', 'cooking') and lower(ru.email) <> ev.actor)
       or (ev.kind = 'liked' and lower(ru.email) = ev.owner and ev.owner <> ev.actor)
       or (ev.kind = 'variant' and lower(ru.email) = ev.base_owner and ev.base_owner <> ev.actor)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'tag', 'ev-' || rc.id || '-' || rc.rcpt,
      'sub', s.sub,
      'url', case when rc.kind = 'list' then '/#lista' when rc.recipe_id is null then '/' else '/#r=' || rc.recipe_id end,
      'title', case rc.kind
          when 'added' then 'Nytt recept: ' || coalesce(rc.rd ->> 'title', 'recept')
          when 'cooked' then rc.actor_name || ' lagade ' || coalesce(rc.rd ->> 'title', 'ett recept')
          when 'cooking' then rc.actor_name || ' har börjat laga ' || coalesce(rc.rd ->> 'title', 'ett recept')
          when 'liked' then rc.actor_name || ' gillar ditt recept'
          when 'variant' then rc.actor_name || ' gjorde en variant av ditt recept'
          when 'access' then coalesce(nullif(rc.extra, ''), rc.actor) || ' vill ha tillgång till receptboken'
          when 'list' then rc.actor_name || ' delade en inköpslista med dig'
          else 'Aviseringar fungerar' end,
      'body', case rc.kind
          when 'added' then rc.actor_name || ' lade till ett recept i receptboken'
          when 'cooked' then coalesce(nullif(rc.extra, '') || ' ', '') || 'Tryck för att se receptet'
          when 'cooking' then coalesce('Klar ca ' || nullif(rc.extra, '') || ' · ', '') || 'Tryck för att se receptet'
          when 'liked' then coalesce(rc.rd ->> 'title', '') || ' blev favorit'
          when 'variant' then coalesce(rc.bd ->> 'title', rc.rd ->> 'title', '')
          when 'access' then rc.actor || ' – godkänn under Konto → Användare'
          when 'list' then coalesce(rc.extra, 'Inköpslista') || ' – tryck för att öppna'
          else 'Så här ser det ut när något händer i köket.' end)), '[]'::jsonb)
  into items
  from rcpt rc
  join recipe_push_subs s on lower(s.email) = rc.rcpt
  left join recipe_notify_prefs p on p.email = rc.rcpt
  where rc.kind in ('test', 'list', 'access')
     -- "Någon börjar laga" är av tills man slår på den
     or (rc.kind = 'cooking' and p.prefs ->> 'cooking' = 'true')
     or (rc.kind <> 'cooking' and coalesce(p.prefs ->> rc.kind, 'true') <> 'false');
  return jsonb_build_object('items', items);
end $$;
grant execute on function public.recipe_notify_due(text) to anon, authenticated;

select 'klart' as access_notify;
