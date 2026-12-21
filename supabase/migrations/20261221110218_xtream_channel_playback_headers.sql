alter table public.sham_xtream_accounts
  add column if not exists channel_playback_headers jsonb
  check (channel_playback_headers is null or (
    jsonb_typeof(channel_playback_headers) = 'object'
    and octet_length(channel_playback_headers::text) <= 65536
    and jsonb_typeof(coalesce(channel_playback_headers->'request_headers', '{}'::jsonb)) = 'object'
  ));

-- Same source_id used by both manual and scheduled Xtream catalogue imports.
-- NULL means legacy/unconfigured; no changes to existing manual headers.
create or replace function public.sham_xtream_channel_headers_on_insert()
returns trigger language plpgsql security invoker set search_path = '' as $$
declare h jsonb;
begin
  if new.channel_id is null or new.source_id is null or new.source_id not like 'shamx:%' then
    return new;
  end if;
  select a.channel_playback_headers into h
    from public.sham_xtream_accounts a
    where 'shamx:' || a.id::text = new.source_id;
  if h is not null then
    new.user_agent := nullif(h->>'user_agent', '');
    new.referer := nullif(h->>'referer', '');
    new.origin := nullif(h->>'origin', '');
    new.cookie := nullif(h->>'cookie', '');
    new.request_headers := coalesce(h->'request_headers', '{}'::jsonb);
  end if;
  return new;
end $$;
revoke all on function public.sham_xtream_channel_headers_on_insert() from public, anon, authenticated;
create or replace trigger sham_xtream_channel_headers_on_insert
before insert on public.playback_servers
for each row execute function public.sham_xtream_channel_headers_on_insert();

create or replace function public.sham_xtream_channel_headers_on_save()
returns trigger language plpgsql security invoker set search_path = '' as $$
declare h jsonb := new.channel_playback_headers;
begin
  if old.channel_playback_headers is not distinct from h then return new; end if;
  update public.playback_servers
     set user_agent = nullif(h->>'user_agent',''),
         referer = nullif(h->>'referer',''),
         origin = nullif(h->>'origin',''),
         cookie = nullif(h->>'cookie',''),
         request_headers = coalesce(h->'request_headers','{}'::jsonb)
   where source_id = 'shamx:' || new.id::text and channel_id is not null;
  return new;
end $$;
revoke all on function public.sham_xtream_channel_headers_on_save() from public, anon, authenticated;
create or replace trigger sham_xtream_channel_headers_on_save
after update of channel_playback_headers on public.sham_xtream_accounts
for each row execute function public.sham_xtream_channel_headers_on_save();
