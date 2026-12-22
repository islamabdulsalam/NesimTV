alter table public.playback_servers add column if not exists source_quality text;
update public.playback_servers
set source_quality = coalesce(nullif(btrim(split_part(server_name,' • ',2)),''),'غير محددة')
where channel_id is not null and source_id in ('builtin:hacks-tools:ara','builtin:hacks-tools:tur') and source_quality is null;