-- Keep explicitly supplied playback URLs untouched. Fallback constructs
-- only from the original account endpoint and remote stream identity.
create or replace function public.sham_xtream_path_component(input text)
returns text language plpgsql immutable strict security invoker set search_path=public,pg_temp as $$
declare b bytea:=convert_to(input,'UTF8'); n int; result text:=''; i int;
begin
 for i in 0..length(b)-1 loop
   n:=get_byte(b,i);
   if n between 48 and 57 or n between 65 and 90 or n between 97 and 122 or n in (45,46,95,126) then result:=result||chr(n);
   else result:=result||'%'||upper(lpad(to_hex(n),2,'0')); end if;
 end loop;
 return result;
end $$;
create or replace function public.sham_xtream_direct_url(base_url text,login text,passcode text,kind text,remote text,ext text,supplied_url text)
returns text language plpgsql immutable security invoker set search_path=public,pg_temp as $$
declare route text; result text;
begin
 if supplied_url is not null then
   if length(supplied_url)<=8192 and supplied_url ~* '^https?://[^/?#[:space:]@]+([/?#][^[:space:]]*)?$' then return supplied_url; end if;
   return null;
 end if;
 if base_url is null or base_url !~* '^https?://[^/?#[:space:]@]+(/[^?#[:space:]]*)?$' or nullif(login,'') is null or nullif(passcode,'') is null or remote is null or remote !~ '^[0-9]{1,16}$' or ext is null or ext !~ '^[a-z0-9]{2,5}$' then return null; end if;
 route:=case kind when 'channel' then 'live' when 'movie' then 'movie' when 'episode' then 'series' end;
 if route is null then return null; end if;
 result:=rtrim(base_url,'/')||'/'||route||'/'||public.sham_xtream_path_component(login)||'/'||public.sham_xtream_path_component(passcode)||'/'||remote||'.'||ext;
 if length(result)>8192 then return null; end if;
 return result;
end $$;
revoke all on function public.sham_xtream_path_component(text),public.sham_xtream_direct_url(text,text,text,text,text,text,text) from public,anon;
grant execute on function public.sham_xtream_path_component(text),public.sham_xtream_direct_url(text,text,text,text,text,text,text) to authenticated;
do $$ begin
 if public.sham_xtream_direct_url('http://example.org:8080','a','b','channel','123','ts','http://example.org:8080/live/a/b/123.ts?token=ABC%20XYZ') is distinct from 'http://example.org:8080/live/a/b/123.ts?token=ABC%20XYZ' then raise exception 'direct URL changed'; end if;
 if public.sham_xtream_direct_url('http://example.org:8080/','u/x','p?#','episode','12','mkv',null) is distinct from 'http://example.org:8080/series/u%2Fx/p%3F%23/12.mkv' then raise exception 'invalid fallback URL'; end if;
end $$;
create or replace function public.sham_import_item_v2(a uuid,k text,remote text,title_text text,pkg uuid,
 parent_id uuid default null,sn int default null,en int default null,ext text default 'mp4',
 cover text default null,target_id uuid default null,target_season uuid default null,
 direct_url text default null,item_year int default null)
returns jsonb language plpgsql security invoker set search_path=public,pg_temp as $$
declare v_local uuid; sid uuid; season_owner uuid; created boolean:=false; owned boolean:=false;
 src text:='shamx:'||a; sk text:=src||':'||k||':'||remote; pos int; prior record; play_url text;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=a and owner_id=auth.uid() and active for update)
 or k not in ('movie','channel','series','episode') or remote !~ '^[0-9]{1,16}$'
 or ext !~ '^[a-z0-9]{2,5}$' or nullif(trim(title_text),'') is null
 or (direct_url is not null and (length(direct_url)>8192 or direct_url !~* '^https?://[^[:space:]]+$'))
 then raise exception 'invalid_xtream_item'; end if;
 if not exists(select 1 from content_packages where id=pkg and content_type=case when k='episode' then 'series' else k end)
 then raise exception 'package_mismatch'; end if;
 select i.local_id,i.managed into prior from sham_xtream_items i where i.account=a and i.kind=k and i.remote_key=remote;
 v_local:=prior.local_id;
 -- A local record could have been manually deleted after the old import.
 if v_local is not null and not (
  (k='movie' and exists(select 1 from movies where id=v_local)) or
  (k='channel' and exists(select 1 from channels where id=v_local)) or
  (k='series' and exists(select 1 from series where id=v_local)) or
  (k='episode' and exists(select 1 from episodes where id=v_local))) then
   delete from sham_xtream_items where account=a and kind=k and remote_key=remote;
   delete from sham_xtream_catalog_refs where account=a and kind=k and remote_key=remote;
   v_local:=null;
 end if;
 if k='episode' then
   if sn is null or sn<0 or en is null or en<1 or not exists(
       select 1 from sham_xtream_items where account=a and kind='series' and local_id=parent_id)
   then raise exception 'unknown_series_or_episode'; end if;
   if target_season is not null then
     select id,series_id into sid,season_owner from seasons where id=target_season;
     if sid is null then raise exception 'unknown_season'; end if;
   else
     season_owner:=parent_id;
     select id into sid from seasons where series_id=parent_id and season_number=sn;
     if sid is null then
       insert into seasons(series_id,season_number,name) values(parent_id,sn,'الموسم '||sn)
       on conflict(series_id,season_number) do nothing returning id into sid;
       if sid is not null then insert into sham_xtream_owned_seasons values(a,sid) on conflict do nothing;
       else select id into sid from seasons where series_id=parent_id and season_number=sn; end if;
     end if;
   end if;
   if v_local is null then
     select id into v_local from episodes where season_id=sid and episode_number=en;
     if v_local is null then
       insert into episodes(season_id,episode_number,title,is_published,source_monitor_enabled)
       values(sid,en,title_text,true,false) on conflict(season_id,episode_number) do nothing returning id into v_local;
       created:=v_local is not null;
       if v_local is null then select id into v_local from episodes where season_id=sid and episode_number=en; end if;
     end if;
   elsif not exists(select 1 from episodes where id=v_local and season_id=sid and episode_number=en)
   then raise exception 'episode_identity_changed'; end if;
 elsif v_local is null then
   if target_id is not null then
     if not ((k='movie' and exists(select 1 from movies where id=target_id)) or
       (k='channel' and exists(select 1 from channels where id=target_id)) or
       (k='series' and exists(select 1 from series where id=target_id))) then raise exception 'missing_target'; end if;
     v_local:=target_id;
   else
     created:=true;
     if k='movie' then insert into movies(title,poster_url,release_year,is_published,source_monitor_enabled) values(title_text,cover,item_year,true,false) returning id into v_local;
     elsif k='channel' then insert into channels(name,logo_url,stream_url,is_published) values(title_text,cover,'https://xtream.invalid/managed',true) returning id into v_local;
     else insert into series(title,poster_url,release_year,is_published,source_monitor_enabled) values(title_text,cover,item_year,false,false) returning id into v_local; end if;
   end if;
 end if;
 if v_local is null then raise exception 'missing_local_record'; end if;
 owned:=created or exists(select 1 from sham_xtream_catalog_refs where kind=k and local_id=v_local and source_owned)
   or exists(select 1 from sham_xtream_items where account=a and kind=k and local_id=v_local and managed);
 insert into sham_xtream_items(account,kind,remote_key,local_id,managed,upstream_url) values(a,k,remote,v_local,owned,direct_url)
 on conflict(account,kind,remote_key) do update set upstream_url=excluded.upstream_url;
 insert into sham_xtream_catalog_refs(account,kind,remote_key,local_id,source_owned) values(a,k,remote,v_local,owned)
 on conflict(account,kind,remote_key) do update set local_id=excluded.local_id,source_owned=excluded.source_owned;
 if k<>'episode' then
   insert into content_package_items(package_id,content_type,content_id) values(pkg,k,v_local) on conflict(package_id,content_type,content_id) do nothing;
 else
   -- Only publish Xtream-created series; a manual series keeps its visibility.
   update series set is_published=true where id=season_owner and exists(select 1 from sham_xtream_catalog_refs where kind='series' and local_id=season_owner and source_owned);
 end if;
 if k<>'series' then
   select public.sham_xtream_direct_url(ac.base_url,ac.login,ac.passcode,k,remote,ext,direct_url) into play_url from public.sham_xtream_accounts ac where ac.id=a and ac.owner_id=auth.uid() and ac.active;
   if play_url is null then raise exception 'invalid_xtream_playback_url'; end if;
   select greatest(coalesce(max(sort_order),0),count(*)::int)+1 into pos from playback_servers where
     (k='movie' and movie_id=v_local) or (k='channel' and channel_id=v_local) or (k='episode' and episode_id=v_local);
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url,is_active)
   values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
     src,sk,'S'||pos,pos,play_url,true)
   on conflict(source_key) do update set stream_url=excluded.stream_url,is_active=true
    where playback_servers.source_id=excluded.source_id and
      playback_servers.movie_id is not distinct from excluded.movie_id and
      playback_servers.channel_id is not distinct from excluded.channel_id and
      playback_servers.episode_id is not distinct from excluded.episode_id;
   if not found then raise exception 'server_target_changed'; end if;
   -- Reimporting an old disabled source restores only its own items, never a manual draft.
   if owned then
     if k='movie' then update movies set is_published=true where id=v_local;
     elsif k='channel' then update channels set is_published=true where id=v_local;
     else update episodes set is_published=true where id=v_local; end if;
   end if;
 end if;
 return jsonb_build_object('id',v_local,'created',created,'source_owned',owned);
end $$;
revoke all on function public.sham_import_item_v2(uuid,text,text,text,uuid,uuid,int,int,text,text,uuid,uuid,text,int) from public,anon;
grant execute on function public.sham_import_item_v2(uuid,text,text,text,uuid,uuid,int,int,text,text,uuid,uuid,text,int) to authenticated;
-- Touch only exact Xtream placeholders with matching references and local IDs.
with candidates as (
 select p.id,public.sham_xtream_direct_url(a.base_url,a.login,a.passcode,i.kind,i.remote_key,
 substring(p.stream_url from '\.([a-z0-9]{2,5})$'),i.upstream_url) as new_url
 from public.sham_xtream_items i join public.sham_xtream_accounts a on a.id=i.account
 join public.playback_servers p on p.source_id='shamx:'||i.account and p.source_key='shamx:'||i.account||':'||i.kind||':'||i.remote_key
 where a.active and p.stream_url='https://xtream.invalid/'||i.account||'/'||i.kind||'/'||i.remote_key||'.'||substring(p.stream_url from '\.([a-z0-9]{2,5})$')
 and ((i.kind='channel' and p.channel_id=i.local_id) or (i.kind='movie' and p.movie_id=i.local_id) or (i.kind='episode' and p.episode_id=i.local_id))
)
update public.playback_servers p set stream_url=c.new_url from candidates c where p.id=c.id and c.new_url is not null;