create or replace function public.sham_admin_save_device_verified_servers(
  p_type text, p_content_id uuid, p_source_page text, p_servers jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  saved_source text; entry jsonb; url text; ref text; uid uuid;
  kept uuid[]:='{}'; urls text[]:='{}'; n integer:=0;
begin
  if public.is_app_admin() is not true then raise exception 'admin_only' using errcode='42501'; end if;
  if p_type='movie' then
    select source_page_url into saved_source from public.movies where id=p_content_id and is_published is true for update;
  elsif p_type='episode' then
    select source_page_url into saved_source from public.episodes where id=p_content_id and is_published is true for update;
  else raise exception 'invalid_content_type'; end if;
  if saved_source is null or saved_source<>p_source_page or saved_source !~* '^https?://' then raise exception 'source_changed'; end if;
  if jsonb_typeof(p_servers) is distinct from 'array' or jsonb_array_length(p_servers) not between 1 and 3 then raise exception 'invalid_servers'; end if;
  for entry in select value from jsonb_array_elements(p_servers) loop
    url:=btrim(entry->>'stream_url'); ref:=btrim(coalesce(entry->>'referer',saved_source));
    if url is null or url !~* '^https?://[^/[:space:]]+/' or url ~* '^https?://https?[:/]' or url ~ '[[:cntrl:]]' or length(url)>4096
      or ref !~* '^https?://' or ref ~ '[[:cntrl:]]' or length(ref)>4096 then raise exception 'invalid_url'; end if;
    if url=any(urls) then continue; end if;
    n:=n+1;
    select p.id into uid from public.playback_servers p
      where (case when p_type='movie' then p.movie_id else p.episode_id end)=p_content_id
      and p.source_page_url=saved_source and p.stream_url=url
      and nullif(btrim(p.source_id),'') is null and nullif(btrim(p.source_key),'') is null
      and nullif(btrim(p.drm_key),'') is null and nullif(btrim(p.license_url),'') is null
      order by p.is_active desc,p.id limit 1;
    if uid is null then
      insert into public.playback_servers(movie_id,episode_id,source_page_url,stream_url,server_name,sort_order,is_active,user_agent,referer)
      values(case when p_type='movie' then p_content_id end,case when p_type='episode' then p_content_id end,saved_source,url,'S'||n,n,true,'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',ref)
      returning id into uid;
    else
      update public.playback_servers set is_active=true,server_name='S'||n,sort_order=n,referer=ref,
        user_agent='Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36'
        where id=uid;
    end if;
    if uid is null then raise exception 'save_failed'; end if;
    kept:=array_append(kept,uid); urls:=array_append(urls,url);
  end loop;
  if n=0 or (select count(*) from public.playback_servers where id=any(kept) and is_active is true)<>n then raise exception 'save_failed'; end if;
  if p_type='movie' then update public.movies set stream_url=urls[1],source_page_checked_at=now(),source_page_last_error=null where id=p_content_id;
  else update public.episodes set stream_url=urls[1],source_page_checked_at=now(),source_page_last_error=null where id=p_content_id; end if;
  delete from public.playback_servers p where (case when p_type='movie' then p.movie_id else p.episode_id end)=p_content_id
    and p.source_page_url=saved_source and not(p.id=any(kept))
    and nullif(btrim(p.source_id),'') is null and nullif(btrim(p.source_key),'') is null
    and nullif(btrim(p.drm_key),'') is null and nullif(btrim(p.license_url),'') is null;
  return coalesce((select jsonb_agg(to_jsonb(p) order by p.sort_order) from public.playback_servers p where p.id=any(kept)),'[]'::jsonb);
end;
$$;
revoke execute on function public.sham_admin_save_device_verified_servers(text,uuid,text,jsonb) from public,anon;
grant execute on function public.sham_admin_save_device_verified_servers(text,uuid,text,jsonb) to authenticated,service_role;
