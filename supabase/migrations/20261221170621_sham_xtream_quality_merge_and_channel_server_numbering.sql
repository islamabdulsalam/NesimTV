-- Strip standalone quality labels without stripping channel numbers or MAX/NEWS variants.
create or replace function public.sham_xtream_channel_key(p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 with normalized as (
  select regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),'[^a-z0-9ء-ي]+',' ','g') val
 ), tokens as (
  select token, ord from normalized cross join lateral regexp_split_to_table(btrim(val),' +') with ordinality as t(token,ord)
 ), combined as (
  select coalesce(string_agg(regexp_replace(token,'([0-9])(fhd|uhd|hd|sd)$','\1'),'' order by ord) filter(where token !~ '^(sd|hd|fhd|uhd|4k|8k|2k|480p|576p|720p|1080p|1440p|2160p|4320p)$'),'') key from tokens
 ), fallback as (
  select coalesce(nullif(combined.key,''),replace(normalized.val,' ','')) key from combined cross join normalized
 )
 select regexp_replace(key,'^(beinsports?|بينسبورتس?|بيانسبورتس?)([0-9]*)$','beinsports\2') from fallback;
$$;
create or replace function public.sham_xtream_package_key(p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 select regexp_replace(lower(translate(btrim(coalesce(p_title,'')),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),'[[:space:]]+','','g');
$$;

CREATE OR REPLACE FUNCTION public.sham_xtream_package_v2(a uuid, k text, cat text, category_name text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare result uuid; matches uuid[]; package_key text:=public.sham_xtream_package_key(category_name);
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=a and owner_id=auth.uid() and active for update)
 or k not in ('movie','series','channel') or nullif(trim(cat),'') is null or length(cat)>128
 or nullif(trim(category_name),'') is null then raise exception 'invalid_xtream_category'; end if;
 select l.package_id into result from sham_xtream_category_links l join content_packages p on p.id=l.package_id
 where l.account=a and l.kind=k and l.remote_category=cat and p.content_type=k;
 if result is not null then return result; end if;
 -- Exact match wins; otherwise match normalized case/spacing without renaming.
 perform pg_advisory_xact_lock(hashtextextended('sham_xtream_package:'||k||':'||package_key,0));
 select id into result from content_packages where content_type=k and name=trim(category_name);
 if result is null then
   select array_agg(id) into matches from content_packages where content_type=k and public.sham_xtream_package_key(name)=package_key;
   if cardinality(matches)>1 then raise exception 'ambiguous_xtream_package' using errcode='22023';end if;
   result:=matches[1];
 end if;
 if result is null then
   insert into content_packages(name,content_type,sort_order)
   values(trim(category_name),k,(select coalesce(max(sort_order),0)+1 from content_packages where content_type=k))
   on conflict(content_type,name) do nothing returning id into result;
   if result is null then select id into result from content_packages where content_type=k and name=trim(category_name); end if;
 end if;
 insert into sham_xtream_category_links(account,kind,remote_category,package_id) values(a,k,cat,result)
 on conflict(account,kind,remote_category) do update set package_id=excluded.package_id;
 return result;
end $function$
;
CREATE OR REPLACE FUNCTION public.sham_import_item_v2(a uuid, k text, remote text, title_text text, pkg uuid, parent_id uuid DEFAULT NULL::uuid, sn integer DEFAULT NULL::integer, en integer DEFAULT NULL::integer, ext text DEFAULT 'mp4'::text, cover text DEFAULT NULL::text, target_id uuid DEFAULT NULL::uuid, target_season uuid DEFAULT NULL::uuid, direct_url text DEFAULT NULL::text, item_year integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_local uuid; sid uuid; season_owner uuid; created boolean:=false; owned boolean:=false;
 src text:='shamx:'||a; sk text:=src||':'||k||':'||remote; pos int; prior record; play_url text; ex_no int; channel_key text; matches uuid[]; manual_matches uuid[];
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
   if k='channel' then
     channel_key:=public.sham_xtream_channel_key(title_text);
     if channel_key<>'' then
       perform pg_advisory_xact_lock(hashtextextended('sham_xtream_channel:'||channel_key,0));
       if target_id is null then
         select array_agg(c.id),array_agg(c.id) filter(where not exists(select 1 from sham_xtream_catalog_refs r where r.kind='channel' and r.local_id=c.id and r.source_owned))
         into matches,manual_matches from channels c where public.sham_xtream_channel_key(c.name)=channel_key;
         if cardinality(manual_matches)>0 then matches:=manual_matches;end if;
         if cardinality(matches)>1 then raise exception 'ambiguous_xtream_channel' using errcode='22023';end if;
         target_id:=matches[1];
       end if;
     end if;
   end if;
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
   if k='channel' then
     -- Lock the channel for consecutive EX names across different accounts.
     perform 1 from channels where id=v_local for update;
     select coalesce(max(substring(upper(btrim(server_name)) from '^EX[[:space:]]*([0-9]{1,8})$')::int),0)+1 into ex_no
       from playback_servers where channel_id=v_local;
   end if;
   select greatest(coalesce(max(sort_order),0),count(*)::int)+1 into pos from playback_servers where
     (k='movie' and movie_id=v_local) or (k='channel' and channel_id=v_local) or (k='episode' and episode_id=v_local);
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url,is_active)
   values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
     src,sk,case when k='channel' then 'EX'||ex_no else 'S'||pos end,pos,play_url,true)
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
end $function$
;
CREATE OR REPLACE FUNCTION public.sham_xtream_sync_title(p_kind text, p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
 select regexp_replace(
 case when p_kind='channel' then public.sham_xtream_channel_key(p_title)
 when p_kind='series' then regexp_replace(regexp_replace(regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),
 '(الموسم|موسم|season|sezon|الجزء|جزء|part)[[:space:]_.:#-]*(الاولى?|الثاني[ةه]?|الثالث[ةه]?|الرابع[ةه]?|الخامس[ةه]?|السادس[ةه]?|السابع[ةه]?|الثامن[ةه]?|التاسع[ةه]?|العاشر[ةه]?|[0-9]{1,3})','','gi'),
 '\ms[[:space:]_.#-]*[0-9]{1,3}\M','','gi'),'\m[0-9]{1,3}[[:space:].]*(season|sezon)\M','','gi')
 when p_kind='movie' then regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),'[[:space:]]*\((19|20)[0-9]{2}\)[[:space:]]*$','')
 else lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')) end,'[^a-z0-9ء-ي]+','','g');
$function$
;
revoke all on function public.sham_xtream_channel_key(text),public.sham_xtream_package_key(text) from public,anon;
grant execute on function public.sham_xtream_channel_key(text),public.sham_xtream_package_key(text) to authenticated,service_role;

-- Repack channel server order and only reserved/default names; preserve custom names.
create or replace function public.sham_repack_channel_servers(p_channel uuid)
returns void language plpgsql set search_path=public,pg_temp as $$
begin
 if not coalesce(public.is_app_admin(),false) and current_user not in ('postgres','service_role') then
   raise exception 'not authorized' using errcode='42501';
 end if;
 with classified as (
  select id,sort_order,server_name,
   case when btrim(coalesce(server_name,'')) ~* '^(EX[[:space:]]*[0-9]+)$' then 'EX'
        when btrim(coalesce(server_name,'')) ~* '^(S[[:space:]]*[0-9]+|server[[:space:]]*[0-9]*|السيرفر[[:space:]]*[0-9]*|سيرفر[[:space:]]*[0-9]*)?$'
         then case when source_id like 'shamx:%' then 'EX' else 'S' end
        else null end grp
  from playback_servers where channel_id=p_channel
 ), ranked as (
  select id, row_number() over(order by sort_order nulls last,id)::int pos,
    case when grp is not null then grp||row_number() over(partition by grp order by sort_order nulls last,id) else server_name end label
  from classified
 )
 update playback_servers ps set sort_order=r.pos, server_name=r.label from ranked r
 where ps.id=r.id and (ps.sort_order is distinct from r.pos or ps.server_name is distinct from r.label);
end;$$;
revoke all on function public.sham_repack_channel_servers(uuid) from public,anon;
grant execute on function public.sham_repack_channel_servers(uuid) to authenticated,service_role;
create or replace function public.sham_repack_channel_servers_after_delete()
returns trigger language plpgsql set search_path=public,pg_temp as $$
declare c uuid;
begin
 for c in select distinct channel_id from removed_servers where channel_id is not null order by channel_id loop
  if exists(select 1 from channels where id=c) then
   perform public.sham_repack_channel_servers(c);
  end if;
 end loop;
 return null;
end;$$;
revoke all on function public.sham_repack_channel_servers_after_delete() from public,anon,authenticated;
drop trigger if exists sham_repack_channel_servers_on_delete on public.playback_servers;
create trigger sham_repack_channel_servers_on_delete after delete on public.playback_servers
 referencing old table as removed_servers for each statement execute function public.sham_repack_channel_servers_after_delete();
-- Repair existing gaps too, without changing relative order or custom labels.
do $$declare c uuid;begin
 for c in select distinct channel_id from public.playback_servers where channel_id is not null loop
  perform public.sham_repack_channel_servers(c);
 end loop;
end;$$;
