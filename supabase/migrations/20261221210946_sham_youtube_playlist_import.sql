create or replace function public.sham_import_youtube_playlist(p_playlist text,p_title text,p_thumbnail text,p_kind text,p_package text,p_items jsonb)
returns jsonb
language plpgsql security invoker set search_path=public,pg_temp
as $$
declare pkg uuid; sid uuid; season uuid; item jsonb; vid text; name_ text; thumb text; url_ text; source_ text; cid uuid; pos integer; n integer; count_new integer:=0; count_existing integer:=0; playlist_url text; pack_name text;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'admin required' using errcode='42501'; end if;
 if p_playlist is null or p_playlist !~ '^[A-Za-z0-9_-]{1,150}$' or p_kind not in ('series','channel') or p_kind is null or nullif(btrim(p_title),'') is null or jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) not between 1 and 50 then raise exception 'invalid import'; end if;
 pack_name:=left(coalesce(nullif(btrim(p_package),''),btrim(p_title)),300);
 playlist_url:='https://www.youtube.com/playlist?list='||p_playlist;
 perform pg_advisory_xact_lock(hashtextextended('sham-youtube:'||p_kind||':'||p_playlist,0));
 insert into content_packages(name,content_type,sort_order) values(pack_name,p_kind,(select coalesce(max(sort_order),0)+1 from content_packages where content_type=p_kind)) on conflict(content_type,name) do nothing;
 select id into pkg from content_packages where content_type=p_kind and name=pack_name;
 if p_kind='series' then
   select id into sid from series where source_page_url=playlist_url;
   if sid is null then
     insert into series(title,poster_url,source_page_url,source_monitor_enabled,is_published,category) values(left(btrim(p_title),300),case when p_thumbnail ~ '^https://i[.]ytimg[.]com/' then left(p_thumbnail,2048) end,playlist_url,false,true,pack_name) returning id into sid;
   end if;
   insert into content_package_items(package_id,content_type,content_id,sort_order) values(pkg,'series',sid,(select coalesce(max(sort_order),0)+1 from content_package_items where package_id=pkg)) on conflict(package_id,content_type,content_id) do nothing;
   insert into seasons(series_id,season_number,name) values(sid,1,'الموسم 1') on conflict(series_id,season_number) do nothing;
   select id into season from seasons where series_id=sid and season_number=1;
 end if;
 for item in select value from jsonb_array_elements(p_items) order by (value->>'position')::int loop
   vid:=item->>'video_id'; name_:=left(btrim(item->>'title'),300); pos:=(item->>'position')::int;
   if vid is null or vid !~ '^[A-Za-z0-9_-]{11}$' or name_ is null or name_='' or pos is null or pos<0 or pos>1000000 then raise exception 'invalid video'; end if;
   thumb:=case when item->>'thumbnail' ~ '^https://i[.]ytimg[.]com/' then left(item->>'thumbnail',2048) end;
   url_:='https://www.youtube.com/watch?v='||vid;
   cid:=null;
   if p_kind='series' then
     source_:='youtube:episode:'||p_playlist||':'||vid;
     select episode_id into cid from playback_servers where source_key=source_;
     if cid is null then
       select id into cid from episodes where season_id=season and stream_url=url_ limit 1;
     end if;
     if cid is null then
       n:=pos+1;
       if exists(select 1 from episodes where season_id=season and episode_number=n) then select coalesce(max(episode_number),0)+1 into n from episodes where season_id=season; end if;
       insert into episodes(season_id,episode_number,title,poster_url,stream_url,source_monitor_enabled,is_published) values(season,n,name_,thumb,url_,false,true) returning id into cid;
       count_new:=count_new+1;
     else count_existing:=count_existing+1; end if;
     insert into playback_servers(episode_id,server_name,stream_url,sort_order,source_key,source_id,source_checked_at) values(cid,'S1',url_,1,source_,'youtube:'||p_playlist,now()) on conflict(source_key) do nothing;
   else
     source_:='youtube:video:'||vid;
     insert into channels(name,logo_url,stream_url,category,external_source_key,is_live,is_published) values(name_,thumb,url_,pack_name,source_,true,true) on conflict(external_source_key) do nothing returning id into cid;
     if cid is null then select id into cid from channels where external_source_key=source_; count_existing:=count_existing+1; else count_new:=count_new+1; end if;
     insert into content_package_items(package_id,content_type,content_id,sort_order) values(pkg,'channel',cid,(select coalesce(max(sort_order),0)+1 from content_package_items where package_id=pkg)) on conflict(package_id,content_type,content_id) do nothing;
     insert into playback_servers(channel_id,server_name,stream_url,sort_order,source_key,source_id,source_checked_at) values(cid,'S1',url_,1,source_,'youtube:'||p_playlist,now()) on conflict(source_key) do nothing;
   end if;
 end loop;
 return jsonb_build_object('created',count_new,'existing',count_existing,'package_id',pkg,'series_id',sid);
end; $$;
revoke all on function public.sham_import_youtube_playlist(text,text,text,text,text,jsonb) from public,anon;
grant execute on function public.sham_import_youtube_playlist(text,text,text,text,text,jsonb) to authenticated;