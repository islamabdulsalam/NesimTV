create or replace function public.sham_repair_malformed_movie_server_url()
returns trigger language plpgsql security invoker set search_path='' as $$
declare fixed text;
begin
  if new.movie_id is null or nullif(btrim(new.source_page_url::text),'') is null
    or nullif(btrim(new.source_id::text),'') is not null or nullif(btrim(new.source_key::text),'') is not null
    or nullif(btrim(new.drm_key::text),'') is not null or nullif(btrim(new.license_url::text),'') is not null then
    return new;
  end if;
  if new.stream_url ~* '^https?://https?//' then
    fixed:=regexp_replace(new.stream_url,'^https?://(https?)//','\1://','i');
  elsif new.stream_url ~* '^https?://https?://' then
    fixed:=regexp_replace(new.stream_url,'^https?://','','i');
  else
    return new;
  end if;
  if TG_OP='INSERT' and exists(select 1 from public.playback_servers p where p.movie_id=new.movie_id
    and p.source_page_url=new.source_page_url and p.stream_url=fixed and p.is_active is true) then
    return null;
  end if;
  new.stream_url:=fixed;
  return new;
end;
$$;
drop trigger if exists sham_repair_malformed_movie_server_url on public.playback_servers;
create trigger sham_repair_malformed_movie_server_url before insert or update of stream_url on public.playback_servers
for each row execute function public.sham_repair_malformed_movie_server_url();
