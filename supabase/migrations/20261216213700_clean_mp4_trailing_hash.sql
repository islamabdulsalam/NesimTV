-- Normalize the malformed trailing fragment on legacy MP4 playback links.
-- This changes only the URL text; it does not delete or replace any server row.
update public.playback_servers
set stream_url = regexp_replace(stream_url, '\\.mp4#$', '.mp4', 'i')
where stream_url ~* '\\.mp4#$';

do $$
begin
  if to_regclass('public.movies') is not null
     and exists (select 1 from information_schema.columns where table_schema='public' and table_name='movies' and column_name='stream_url') then
    execute $q$update public.movies set stream_url = regexp_replace(stream_url, '\\.mp4#$', '.mp4', 'i') where stream_url ~* '\\.mp4#$'$q$;
  end if;
  if to_regclass('public.episodes') is not null
     and exists (select 1 from information_schema.columns where table_schema='public' and table_name='episodes' and column_name='stream_url') then
    execute $q$update public.episodes set stream_url = regexp_replace(stream_url, '\\.mp4#$', '.mp4', 'i') where stream_url ~* '\\.mp4#$'$q$;
  end if;
  if to_regclass('public.channels') is not null
     and exists (select 1 from information_schema.columns where table_schema='public' and table_name='channels' and column_name='stream_url') then
    execute $q$update public.channels set stream_url = regexp_replace(stream_url, '\\.mp4#$', '.mp4', 'i') where stream_url ~* '\\.mp4#$'$q$;
  end if;
end $$;
