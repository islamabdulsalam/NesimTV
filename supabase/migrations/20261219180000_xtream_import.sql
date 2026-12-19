-- Only a new, source-owned record is created. Never match independent content by title.
create or replace function public.sham_import_item(a uuid, k text, remote text, title_text text,
  pkg uuid, parent_id uuid default null, sn int default null, en int default null,
  ext text default 'mp4', cover text default null)
returns uuid language plpgsql security invoker set search_path=public,pg_temp as $$
declare v_local uuid; sid uuid; src text:='shamx:'||a; sk text:=src||':'||k||':'||remote;
begin
 if not exists(select 1 from sham_xtream_accounts where id=a and owner_id=auth.uid() and active and public.is_app_admin() for update)
   or k not in ('movie','channel','series','episode') or remote !~ '^[0-9]{1,16}$'
   or ext !~ '^[a-z0-9]{2,5}$' or nullif(trim(title_text),'') is null
   then raise exception 'Invalid source or item'; end if;
 if not exists(select 1 from content_packages where id=pkg and content_type=case when k='episode' then 'series' else k end)
   then raise exception 'Package mismatch'; end if;
 select local_id into v_local from sham_xtream_items where account=a and kind=k and remote_key=remote and managed;
 if exists(select 1 from sham_xtream_items where account=a and kind=k and remote_key=remote and not managed)
 then raise exception 'Unmanaged source'; end if;
 if k='episode' then
   if sn is null or en is null or sn<0 or en<1 or not exists(select 1 from sham_xtream_items where account=a and kind='series' and local_id=parent_id and managed)
     then raise exception 'Unknown season or series'; end if;
   select id into sid from seasons where series_id=parent_id and season_number=sn;
   if sid is null then insert into seasons(series_id,season_number,name) values(parent_id,sn,'الموسم '||sn) returning id into sid; end if;
   if v_local is null then
     insert into episodes(season_id,episode_number,title,is_published,source_monitor_enabled) values(sid,en,title_text,true,false) returning id into v_local;
   elsif not exists(select 1 from episodes where id=v_local and season_id=sid and episode_number=en) then raise exception 'Episode identity changed';
   end if;
   update series set is_published=true where id=parent_id;
 elsif v_local is null then
   if k='movie' then insert into movies(title,poster_url,is_published,source_monitor_enabled) values(title_text,cover,true,false) returning id into v_local;
   elsif k='channel' then insert into channels(name,logo_url,stream_url,is_published) values(title_text,cover,'https://xtream.invalid/managed',true) returning id into v_local;
   else insert into series(title,poster_url,is_published,source_monitor_enabled) values(title_text,cover,false,false) returning id into v_local; end if;
 end if;
 insert into sham_xtream_items(account,kind,remote_key,local_id,managed) values(a,k,remote,v_local,true) on conflict(account,kind,remote_key) do nothing;
 if k<>'episode' then
   insert into content_package_items(package_id,content_type,content_id) values(pkg,k,v_local) on conflict(package_id,content_type,content_id) do nothing;
 end if;
 if k<>'series' then
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url)
     values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
       src,sk,'S1',1,'https://xtream.invalid/'||a||'/'||k||'/'||remote||'.'||ext)
     on conflict(source_key) do update set stream_url=excluded.stream_url,is_active=true
       where playback_servers.source_id=excluded.source_id;
 end if;
 return v_local;
end $$;
revoke all on function public.sham_import_item(uuid,text,text,text,uuid,uuid,int,int,text,text) from public,anon;
grant execute on function public.sham_import_item(uuid,text,text,text,uuid,uuid,int,int,text,text) to authenticated;
