
alter table public.sham_xtream_category_links add column if not exists selected_remote_keys text[];
-- A null selection means the whole category; a non-null array is an explicit allowlist.
create or replace function public.sham_xtream_choose_category(
 p_account uuid,p_kind text,p_category text,p_name text,p_target uuid,p_selected text[]
) returns uuid language plpgsql set search_path=public,pg_temp as $$
declare result uuid; prior uuid;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=p_account and owner_id=auth.uid() and active for update)
 or p_kind not in ('movie','series','channel') or nullif(btrim(p_category),'') is null or length(p_category)>128 or nullif(btrim(p_name),'') is null
 then raise exception 'invalid_xtream_category' using errcode='42501';end if;
 if p_selected is not null and (cardinality(p_selected)=0 or exists(select 1 from unnest(p_selected) as t(v) where v is null or v !~ '^[0-9]{1,16}$')) then raise exception 'invalid_xtream_selection' using errcode='22023';end if;
 if p_target is null then
   result:=public.sham_xtream_package_v2(p_account,p_kind,p_category,p_name);
 else
   if not exists(select 1 from content_packages where id=p_target and content_type=p_kind) then raise exception 'package_mismatch' using errcode='22023';end if;
   result:=p_target;
   insert into sham_xtream_category_links(account,kind,remote_category,package_id)
   values(p_account,p_kind,p_category,result)
   on conflict(account,kind,remote_category) do update set package_id=excluded.package_id;
 end if;
 update sham_xtream_category_links set selected_remote_keys=p_selected
 where account=p_account and kind=p_kind and remote_category=p_category;
 -- Cancel an in-flight lease before changing the allowed catalogue.
 update sham_xtream_sync_jobs set lease=null,lease_until=null,cursor_id=0,next_run_at=now()+make_interval(hours=>interval_hours),status=case when enabled then 'scheduled' else 'disabled' end
 where account=p_account and kind=p_kind and remote_category=p_category;
 return result;
end;$$;
revoke all on function public.sham_xtream_choose_category(uuid,text,text,text,uuid,text[]) from public,anon;
grant execute on function public.sham_xtream_choose_category(uuid,text,text,text,uuid,text[]) to authenticated,service_role;
create or replace function public.sham_xtream_quality_label(p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 select case
 when lower(coalesce(p_title,'')) ~ '(^|[^a-z0-9])(8k|4320p)([^a-z0-9]|$)' then '8K'
 when lower(coalesce(p_title,'')) ~ '(^|[^a-z0-9])(4k|uhd|2160p)([^a-z0-9]|$)' then '4K'
 when lower(coalesce(p_title,'')) ~ '(^|[^a-z0-9])(fhd|full[[:space:]]*hd|1080p)([^a-z0-9]|$)' or lower(coalesce(p_title,'')) ~ '[0-9]fhd$' then 'FHD'
 when lower(coalesce(p_title,'')) ~ '(^|[^a-z0-9])(hd|720p)([^a-z0-9]|$)' or lower(coalesce(p_title,'')) ~ '[0-9]hd$' then 'HD'
 when lower(coalesce(p_title,'')) ~ '(^|[^a-z0-9])(sd|480p|576p)([^a-z0-9]|$)' then 'SD'
 else null end;
$$;
revoke all on function public.sham_xtream_quality_label(text) from public,anon;
grant execute on function public.sham_xtream_quality_label(text) to authenticated,service_role;

CREATE OR REPLACE FUNCTION public.sham_import_item_v2(a uuid, k text, remote text, title_text text, pkg uuid, parent_id uuid DEFAULT NULL::uuid, sn integer DEFAULT NULL::integer, en integer DEFAULT NULL::integer, ext text DEFAULT 'mp4'::text, cover text DEFAULT NULL::text, target_id uuid DEFAULT NULL::uuid, target_season uuid DEFAULT NULL::uuid, direct_url text DEFAULT NULL::text, item_year integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_local uuid; sid uuid; season_owner uuid; created boolean:=false; owned boolean:=false;
 src text:='shamx:'||a; sk text:=src||':'||k||':'||remote; pos int; prior record; play_url text; ex_no int; channel_key text; matches uuid[]; manual_matches uuid[]; quality_label text;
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
     quality_label:=public.sham_xtream_quality_label(title_text);
     select coalesce(max(substring(upper(btrim(server_name)) from '^EX[[:space:]]*([0-9]{1,8})([[:space:]]+(SD|HD|FHD|4K|8K))?$')::int),0)+1 into ex_no
       from playback_servers where channel_id=v_local;
   end if;
   select greatest(coalesce(max(sort_order),0),count(*)::int)+1 into pos from playback_servers where
     (k='movie' and movie_id=v_local) or (k='channel' and channel_id=v_local) or (k='episode' and episode_id=v_local);
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url,is_active)
   values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
     src,sk,case when k='channel' then 'EX'||ex_no||coalesce(' '||quality_label,'') else 'S'||pos end,pos,play_url,true)
   on conflict(source_key) do update set stream_url=excluded.stream_url,is_active=true,
    server_name=case when k='channel' and quality_label is not null and upper(btrim(playback_servers.server_name)) ~ '^EX[[:space:]]*[0-9]+([[:space:]]+(SD|HD|FHD|4K|8K))?$' 
      then 'EX'||substring(upper(btrim(playback_servers.server_name)) from '^EX[[:space:]]*([0-9]+)')||' '||quality_label else playback_servers.server_name end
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
CREATE OR REPLACE FUNCTION public.sham_repack_channel_servers(p_channel uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
 if not coalesce(public.is_app_admin(),false) and current_user not in ('postgres','service_role') then
   raise exception 'not authorized' using errcode='42501';
 end if;
 with classified as (
  select id,sort_order,server_name,
   case when btrim(coalesce(server_name,'')) ~* '^EX[[:space:]]*[0-9]+([[:space:]]+(SD|HD|FHD|4K|8K))?$' then 'EX'
        when btrim(coalesce(server_name,'')) ~* '^(S[[:space:]]*[0-9]+|server[[:space:]]*[0-9]*|السيرفر[[:space:]]*[0-9]*|سيرفر[[:space:]]*[0-9]*)?$'
         then case when source_id like 'shamx:%' then 'EX' else 'S' end
        else null end grp
  from playback_servers where channel_id=p_channel
 ), ranked as (
  select id, row_number() over(order by sort_order nulls last,id)::int pos,
    case when grp is not null then grp||row_number() over(partition by grp order by sort_order nulls last,id)||
      case when grp='EX' then coalesce(' '||substring(upper(btrim(server_name)) from '[[:space:]]+(SD|HD|FHD|4K|8K)$'),'') else '' end
      else server_name end label
  from classified
 )
 update playback_servers ps set sort_order=r.pos, server_name=r.label from ranked r
 where ps.id=r.id and (ps.sort_order is distinct from r.pos or ps.server_name is distinct from r.label);
end;$function$
;
CREATE OR REPLACE FUNCTION public.sham_xtream_worker_claim(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare j sham_xtream_sync_jobs%rowtype; a sham_xtream_accounts%rowtype; p uuid; selected text[]; newlease uuid:=gen_random_uuid();
begin
 if not exists(select 1 from sham_xtream_private.worker_key where hash=extensions.digest(coalesce(p_token,''),'sha256')) then raise exception 'not authorized' using errcode='42501';end if;
 select x.* into j from sham_xtream_sync_jobs x join sham_xtream_accounts ac on ac.id=x.account and ac.active
 where x.enabled and x.next_run_at<=now() and (x.lease_until is null or x.lease_until<now())
 and not exists(select 1 from sham_xtream_sync_jobs y where y.account=x.account and y.lease_until>now())
 order by x.next_run_at,x.account,x.kind,x.remote_category limit 1 for update of x skip locked;
 if not found then return null;end if;
 select * into a from sham_xtream_accounts where id=j.account and active;
 select package_id,selected_remote_keys into p,selected from sham_xtream_category_links where account=j.account and kind=j.kind and remote_category=j.remote_category;
 if a.id is null or p is null then return null;end if;
 update sham_xtream_sync_jobs set lease=newlease,lease_until=now()+interval '4 minutes',status='running',
 last_started_at=case when cursor_id=0 then now() else last_started_at end,
 created_count=case when cursor_id=0 then 0 else created_count end,linked_count=case when cursor_id=0 then 0 else linked_count end,
 saved_count=case when cursor_id=0 then 0 else saved_count end,unchanged_count=case when cursor_id=0 then 0 else unchanged_count end,
 failed_count=case when cursor_id=0 then 0 else failed_count end,review_count=case when cursor_id=0 then 0 else review_count end
 where account=j.account and kind=j.kind and remote_category=j.remote_category;
 return jsonb_build_object('account',j.account,'kind',j.kind,'category',j.remote_category,'package',p,'lease',newlease,'cursor',j.cursor_id,
 'base_url',a.base_url,'login',a.login,'passcode',a.passcode,'selected_remote_keys',selected);
end;$function$
;
CREATE OR REPLACE FUNCTION public.sham_xtream_worker_item(p_lease uuid, p_item jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare ctx jsonb:=public.sham_xtream_worker_context(p_lease); a uuid:=(ctx->>'account')::uuid; p uuid:=(ctx->>'package')::uuid;k text:=ctx->>'kind';
 remote text:=p_item->>'remote'; title text:=p_item->>'title'; yr int:=(p_item->>'year')::int;
 target uuid; ids uuid[]; manual_ids uuid[]; key text:=public.sham_xtream_sync_title(k,title);
begin
 if key='' or remote is null or remote !~ '^[0-9]{1,16}$' then raise exception 'invalid item';end if;
 if exists(select 1 from sham_xtream_sync_jobs j join sham_xtream_category_links l using(account,kind,remote_category)
 where j.lease=p_lease and l.selected_remote_keys is not null and not (remote=any(l.selected_remote_keys))) then return jsonb_build_object('skipped',true);end if;
 select local_id into target from sham_xtream_items where account=a and kind=k and remote_key=remote;
 if target is null then
 with candidates as (
 select id,release_year from movies where k='movie' and public.sham_xtream_sync_title(k,movies.title)=key
 union all select id,release_year from series where k='series' and public.sham_xtream_sync_title(k,series.title)=key
 union all select id,null::int from channels where k='channel' and public.sham_xtream_sync_title(k,channels.name)=key
 ), filtered as (
 select * from candidates where k<>'movie' or yr is null or release_year=yr or (release_year is null and not exists(select 1 from candidates where release_year=yr))
 )
 select array_agg(id),array_agg(id) filter(where not exists(select 1 from sham_xtream_catalog_refs r where r.kind=k and r.local_id=filtered.id and r.source_owned)) into ids,manual_ids from filtered;
 if cardinality(manual_ids)>0 then ids:=manual_ids;end if;
 if cardinality(ids)>1 then return jsonb_build_object('review',true);end if;
 target:=ids[1];
 end if;
 return public.sham_import_item_v2(a,k,remote,title,p,ext=>p_item->>'ext',cover=>p_item->>'cover',target_id=>target,direct_url=>p_item->>'direct_url',item_year=>yr);
end;$function$
;
CREATE OR REPLACE FUNCTION public.sham_xtream_worker_episodes(p_lease uuid, p_remote text, p_season integer, p_episodes jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare ctx jsonb:=public.sham_xtream_worker_context(p_lease); a uuid:=(ctx->>'account')::uuid;p uuid:=(ctx->>'package')::uuid;parent uuid; ids uuid[]; base_key text; target uuid;
begin
 if ctx->>'kind'<>'series' then raise exception 'invalid kind';end if;
 if exists(select 1 from sham_xtream_sync_jobs j join sham_xtream_category_links l using(account,kind,remote_category)
 where j.lease=p_lease and l.selected_remote_keys is not null and not(p_remote=any(l.selected_remote_keys))) then return jsonb_build_object('review',jsonb_array_length(p_episodes));end if;
 select local_id into parent from sham_xtream_items where account=a and kind='series' and remote_key=p_remote;
 if parent is null then raise exception 'missing parent';end if;
 select public.sham_xtream_sync_title('series',title) into base_key from series where id=parent;
 -- Do not guess which season belongs to a family of multiple similar local series.
 select array_agg(s.id) into ids from seasons s join series t on t.id=s.series_id where public.sham_xtream_sync_title('series',t.title)=base_key and coalesce(s.display_season_number,s.season_number)=p_season;
 if cardinality(ids)>1 or (cardinality(ids)=1 and not exists(select 1 from seasons where id=ids[1] and series_id=parent)) then return jsonb_build_object('review',jsonb_array_length(p_episodes));end if;
 target:=ids[1];
 return public.sham_xtream_batch_episodes(a,p,parent,p_season,target,p_episodes);
end;$function$
;
