set local lock_timeout = '5s';
set local statement_timeout = '35s';
-- Store a short optional name on the existing account, not a new progress table.
alter table public.sham_xtream_accounts add column if not exists server_prefix text;
alter table public.sham_xtream_accounts add constraint sham_xtream_server_prefix_format check (
  server_prefix is null or (server_prefix ~ '^[A-Z][A-Z0-9]{0,4}$'
   and server_prefix not in ('S','EX','SD','HD','FHD','UHD'))
);
create unique index if not exists sham_xtream_server_prefix_unique
  on public.sham_xtream_accounts(server_prefix) where server_prefix is not null;

CREATE OR REPLACE FUNCTION public.sham_xtream_channel_display_name(p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
 with raw as (
  select upper(translate(normalize(regexp_replace(regexp_replace(coalesce(p_title,''),'ട[[:space:]]*[dDᴰ](?=$|[^[:alnum:]])','SD','g'),'([ᴴᴰᶠᵁˢ]+)',' \1 ','g'), NFKC),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹ᴴᴰᶠᵁˢ','01234567890123456789HDFUS')) v
 ), normalized as (
  select btrim(regexp_replace(regexp_replace(regexp_replace(v,'^[[:space:]]*\|([[:alnum:]]+)\|[[:space:]]*\1([[:space:]]|$)','\1\2','i'),'[ً-ٰٟـ​‌‍‎‏﻿]','','g'),'[^[:alnum:]+&]+',' ','g')) v from raw
 ), quality_words as (
  select regexp_replace(regexp_replace(regexp_replace(v,'\mFULL[[:space:]]+HD\M','FHD','g'),'\mULTRA[[:space:]]+HD\M','UHD','g'),'\m(2|4|8)[[:space:]]+K\M','\1K','g') v from normalized
 ), tokens as (
  select regexp_replace(regexp_replace(token,'^(FULLHD|ULTRAHD|FHD|UHD|HD|SD)([0-9]{1,4}P?)$','\2'),'([0-9])(FULLHD|ULTRAHD|FHD|UHD|HD|SD)$','\1') token,ord
  from quality_words cross join lateral regexp_split_to_table(v,' +') with ordinality as t(token,ord)
 ), filtered as (
  select coalesce(string_agg(token,' ' order by ord) filter(where token !~ '^(SD|HD|FHD|UHD|FULLHD|ULTRAHD|2K|4K|8K|360P?|420P?|480P?|576P?|720P?|1080P?|1440P?|2160P?|4320P?|H264|H265|HEVC|AVC|X264|X265|HDR|HDR10)$'),'') v from tokens
 ), suffixed as (
  select btrim(regexp_replace(v,'([[:space:]]+(NOT[[:space:]]+)?(24[[:space:]]+7|7[[:space:]]+24|24H|24HR|Q|VIP|LQ))+$','','g')) v from filtered
 )
 select nullif(case btrim(v)
  when 'ALMANA' then 'AL MANAR'
  when 'ALMANAR' then 'AL MANAR'
  when 'AL MANA' then 'AL MANAR'
  when 'AL MANAR NOT 24 7' then 'AL MANAR'
  when 'BAHRAIN QURAN NOT 24 7' then 'BAHRAIN QURAN'
  when 'IQRAA ARABIC NOT 24 7' then 'IQRAA ARABIC'
  when 'SPACETOON ARABIC' then 'SPACETOON'
  when 'MBC BOLLYWOOD GEO BLOCKED' then 'MBC BOLLYWOOD'
  when 'BAB ELHARA' then 'BAB ALHARA'
  when 'SHAHID MASRAH MASR' then 'MASRAH MASR'
  when 'SHAHID ACTION MOVIES' then 'SHAHID ACTION'
  when 'SHAHID THRILLER MOVIES' then 'SHAHID THRILLER'
  else btrim(v) end,'') from suffixed;
$function$;
CREATE OR REPLACE FUNCTION public.sham_import_item_v2(a uuid, k text, remote text, title_text text, pkg uuid, parent_id uuid DEFAULT NULL::uuid, sn integer DEFAULT NULL::integer, en integer DEFAULT NULL::integer, ext text DEFAULT 'mp4'::text, cover text DEFAULT NULL::text, target_id uuid DEFAULT NULL::uuid, target_season uuid DEFAULT NULL::uuid, direct_url text DEFAULT NULL::text, item_year integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_local uuid; sid uuid; season_owner uuid; created boolean:=false; owned boolean:=false;
 src text:='shamx:'||a; sk text:=src||':'||k||':'||remote; pos int; prior record; play_url text; ex_no int; channel_key text; matches uuid[]; manual_matches uuid[]; quality_label text; display_name text; source_prefix text; old_label text; server_label text;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=a and owner_id=auth.uid() and active for update)
 or k not in ('movie','channel','series','episode') or remote !~ '^[0-9]{1,16}$'
 or ext !~ '^[a-z0-9]{2,5}$' or nullif(trim(title_text),'') is null
 or (direct_url is not null and (length(direct_url)>8192 or direct_url !~* '^https?://[^[:space:]]+$'))
 then raise exception 'invalid_xtream_item'; end if;
 if k='channel' then
   display_name:=public.sham_xtream_channel_display_name(title_text);
   if display_name is null then raise exception 'invalid_xtream_channel_name' using errcode='22023'; end if;
 end if;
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
     elsif k='channel' then insert into channels(name,logo_url,stream_url,is_published) values(display_name,cover,'https://xtream.invalid/managed',true) returning id into v_local;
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
   if k <> 'channel' or not exists (select 1 from content_package_items pi where pi.content_type='channel' and pi.content_id=v_local and pi.package_id<>pkg) then
insert into content_package_items(package_id,content_type,content_id) values(pkg,k,v_local) on conflict(package_id,content_type,content_id) do nothing;
end if;
 else
   -- Only publish Xtream-created series; a manual series keeps its visibility.
   update series set is_published=true where id=season_owner and exists(select 1 from sham_xtream_catalog_refs where kind='series' and local_id=season_owner and source_owned);
 end if;
 if k<>'series' then
   select public.sham_xtream_direct_url(ac.base_url,ac.login,ac.passcode,k,remote,ext,direct_url), ac.server_prefix into play_url,source_prefix from public.sham_xtream_accounts ac where ac.id=a and ac.owner_id=auth.uid() and ac.active;
   if play_url is null then raise exception 'invalid_xtream_playback_url'; end if;
   if k='channel' then
     -- Lock the channel for consecutive EX names across different accounts.
     perform 1 from channels where id=v_local for update;
     quality_label:=public.sham_xtream_quality_label(title_text);
     select max(server_name) filter(where source_key=sk),
       coalesce(max(substring(upper(btrim(server_name)) from '^EX[[:space:]]*([0-9]{1,8})([[:space:]]*(SD|HD|FHD|4K|8K))?$')::int),0)+1
       into old_label,ex_no from playback_servers where channel_id=v_local;
     if quality_label is null and old_label is not null then
       quality_label:=substring(upper(btrim(old_label)) from '(FHD|HD|SD|4K|8K)[0-9]*$');
     end if;
     if source_prefix is not null then
       ex_no:=1;
       server_label:=source_prefix||coalesce(quality_label,'1');
       while exists(select 1 from playback_servers where channel_id=v_local
          and server_name=server_label and source_key is distinct from sk) loop
         ex_no:=ex_no+1;
         server_label:=source_prefix||coalesce(quality_label,'')||ex_no;
       end loop;
     else
       if old_label ~* '^EX[[:space:]]*[0-9]+([[:space:]]*(SD|HD|FHD|4K|8K))?$' then
         ex_no:=substring(upper(btrim(old_label)) from '^EX[[:space:]]*([0-9]+)')::int;
       end if;
       server_label:='EX'||ex_no||coalesce(quality_label,'');
     end if;
   end if;
   select greatest(coalesce(max(sort_order),0),count(*)::int)+1 into pos from playback_servers where
     (k='movie' and movie_id=v_local) or (k='channel' and channel_id=v_local) or (k='episode' and episode_id=v_local);
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url,is_active)
   values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
     src,sk,case when k='channel' then server_label else 'S'||pos end,pos,play_url,true)
   on conflict(source_key) do update set stream_url=excluded.stream_url,is_active=true,
    server_name=case when k='channel' and (
      upper(btrim(playback_servers.server_name)) ~ '^EX[[:space:]]*[0-9]+([[:space:]]*(SD|HD|FHD|4K|8K))?$'
      or (source_prefix is not null and upper(btrim(playback_servers.server_name)) ~ ('^'||source_prefix||'((FHD|HD|SD|4K|8K)[0-9]*|[0-9]+)$')))
      then server_label else playback_servers.server_name end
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
end $function$;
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
  select id,sort_order,server_name,is_active,
   case
        when source_id='builtin:hacks-tools:ara' then 'AR'
        when source_id='builtin:hacks-tools:tur' then 'TR'
        when source_id='builtin:hacks-tools:sports' then 'SP'
        when source_id='builtin:dearbulut:ara' then 'N'
        when source_id='builtin:dearbulut:tur' then 'N'
        when source_id='builtin:dearbulut:sports' then 'N'
        when source_id='builtin:free-tv' then 'F'
        when source_id='builtin:famelack' then 'FA'
        when source_id='builtin:freecasthub' then 'FC'
        when source_id='builtin:iptv-org' then 'I'
        when source_id='builtin:tvatlas-upstream' then 'T'
        when btrim(coalesce(server_name,'')) ~* '^EX[[:space:]]*[0-9]+([[:space:]]*(SD|HD|FHD|4K|8K))?$' then 'EX'
        when btrim(coalesce(server_name,'')) ~* '^(S[[:space:]]*[0-9]+|server[[:space:]]*[0-9]*|السيرفر[[:space:]]*[0-9]*|سيرفر[[:space:]]*[0-9]*)?$'
         then case when source_id like 'shamx:%' then 'EX' else 'S' end
        else null end grp
  from playback_servers where channel_id=p_channel
 ), ranked as (
  select id, row_number() over(order by sort_order nulls last,id)::int pos,
    case when grp is not null then grp||row_number() over(partition by grp order by case when grp in ('AR','TR','SP','N','F','FA','FC','I','T') then case when is_active is true then 0 else 1 end else 0 end,sort_order nulls last,id)||
      case when grp='EX' then coalesce(substring(upper(btrim(server_name)) from '[[:space:]]*(SD|HD|FHD|4K|8K)$'),'') else '' end
      else server_name end label
  from classified
 )
 update playback_servers ps set sort_order=r.pos, server_name=r.label from ranked r
 where ps.id=r.id and (ps.sort_order is distinct from r.pos or ps.server_name is distinct from r.label);
end;$function$;

-- Account edits rename only automatically generated channel-server labels.
-- Preserve manually renamed servers, playback links, order and all VOD.
create or replace function public.sham_xtream_refresh_prefix()
returns trigger language plpgsql security invoker set search_path to '' as $fn$
begin
  if old.server_prefix is not distinct from new.server_prefix then return new; end if;
  with candidates as (
    select id,channel_id,sort_order,
      substring(upper(btrim(server_name)) from '(FHD|HD|SD|4K|8K)[0-9]*$') as quality
    from public.playback_servers
    where channel_id is not null and source_id='shamx:'||new.id::text
      and (upper(btrim(server_name)) ~ '^EX[[:space:]]*[0-9]+([[:space:]]*(SD|HD|FHD|4K|8K))?$'
       or (old.server_prefix is not null and upper(btrim(server_name)) ~ ('^'||old.server_prefix||'((FHD|HD|SD|4K|8K)[0-9]*|[0-9]+)$')))
  ), ranked as (
    select *,row_number() over(partition by channel_id,quality order by sort_order nulls last,id) as n
    from candidates
  ), labels as (
    select id,case when new.server_prefix is null
      then 'EX'||coalesce(sort_order,n::int)||coalesce(quality,'')
      when quality is null then new.server_prefix||n
      else new.server_prefix||quality||case when n>1 then n::text else '' end
      end label from ranked
  )
  update public.playback_servers s set server_name=l.label
  from labels l where s.id=l.id and s.server_name is distinct from l.label;
  return new;
end
$fn$;
revoke execute on function public.sham_xtream_refresh_prefix() from public, anon, authenticated;
drop trigger if exists sham_xtream_refresh_prefix on public.sham_xtream_accounts;
create trigger sham_xtream_refresh_prefix after update of server_prefix
  on public.sham_xtream_accounts for each row execute function public.sham_xtream_refresh_prefix();

-- Apply the exact two labels proposed by the owner, leaving other accounts alone.
update public.sham_xtream_accounts set server_prefix=case lower(trim(name))
  when 'oskar' then 'EO' when 'oskar2' then 'EO2' end
where lower(trim(name)) in ('oskar','oskar2') and server_prefix is null;
