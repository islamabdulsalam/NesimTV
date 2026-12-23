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
 )
 select nullif(case btrim(v)
  when 'AL MANAR NOT 24 7' then 'AL MANAR'
  when 'BAHRAIN QURAN NOT 24 7' then 'BAHRAIN QURAN'
  when 'IQRAA ARABIC NOT 24 7' then 'IQRAA ARABIC'
  when 'SPACETOON ARABIC' then 'SPACETOON'
  when 'MBC BOLLYWOOD GEO BLOCKED' then 'MBC BOLLYWOOD'
  when 'BAB ELHARA' then 'BAB ALHARA'
  when 'SHAHID MASRAH MASR' then 'MASRAH MASR'
  when 'SHAHID ACTION MOVIES' then 'SHAHID ACTION'
  when 'SHAHID THRILLER MOVIES' then 'SHAHID THRILLER'
  else btrim(v) end,'') from filtered;
$function$;

do $assert$ begin
if public.sham_xtream_channel_key('AL MANAR') is distinct from public.sham_xtream_channel_key('AL MANAR NOT 24 7') or public.sham_xtream_channel_display_name('AL MANAR NOT 24 7') is distinct from 'AL MANAR' then raise exception 'alias mismatch: AL MANAR NOT 24 7'; end if;
if public.sham_xtream_channel_key('BAHRAIN QURAN') is distinct from public.sham_xtream_channel_key('BAHRAIN QURAN NOT 24 7') or public.sham_xtream_channel_display_name('BAHRAIN QURAN NOT 24 7') is distinct from 'BAHRAIN QURAN' then raise exception 'alias mismatch: BAHRAIN QURAN NOT 24 7'; end if;
if public.sham_xtream_channel_key('IQRAA ARABIC') is distinct from public.sham_xtream_channel_key('IQRAA ARABIC NOT 24 7') or public.sham_xtream_channel_display_name('IQRAA ARABIC NOT 24 7') is distinct from 'IQRAA ARABIC' then raise exception 'alias mismatch: IQRAA ARABIC NOT 24 7'; end if;
if public.sham_xtream_channel_key('SPACETOON') is distinct from public.sham_xtream_channel_key('SPACETOON ARABIC') or public.sham_xtream_channel_display_name('SPACETOON ARABIC') is distinct from 'SPACETOON' then raise exception 'alias mismatch: SPACETOON ARABIC'; end if;
if public.sham_xtream_channel_key('MBC BOLLYWOOD') is distinct from public.sham_xtream_channel_key('MBC BOLLYWOOD GEO BLOCKED') or public.sham_xtream_channel_display_name('MBC BOLLYWOOD GEO BLOCKED') is distinct from 'MBC BOLLYWOOD' then raise exception 'alias mismatch: MBC BOLLYWOOD GEO BLOCKED'; end if;
if public.sham_xtream_channel_key('BAB ALHARA') is distinct from public.sham_xtream_channel_key('BAB ELHARA') or public.sham_xtream_channel_display_name('BAB ELHARA') is distinct from 'BAB ALHARA' then raise exception 'alias mismatch: BAB ELHARA'; end if;
if public.sham_xtream_channel_key('MASRAH MASR') is distinct from public.sham_xtream_channel_key('SHAHID MASRAH MASR') or public.sham_xtream_channel_display_name('SHAHID MASRAH MASR') is distinct from 'MASRAH MASR' then raise exception 'alias mismatch: SHAHID MASRAH MASR'; end if;
if public.sham_xtream_channel_key('SHAHID ACTION') is distinct from public.sham_xtream_channel_key('SHAHID ACTION MOVIES') or public.sham_xtream_channel_display_name('SHAHID ACTION MOVIES') is distinct from 'SHAHID ACTION' then raise exception 'alias mismatch: SHAHID ACTION MOVIES'; end if;
if public.sham_xtream_channel_key('SHAHID THRILLER') is distinct from public.sham_xtream_channel_key('SHAHID THRILLER MOVIES') or public.sham_xtream_channel_display_name('SHAHID THRILLER MOVIES') is distinct from 'SHAHID THRILLER' then raise exception 'alias mismatch: SHAHID THRILLER MOVIES'; end if;
if public.sham_xtream_channel_key('FR BEIN SPORTS 1')=public.sham_xtream_channel_key('BEIN SPORTS 1') then raise exception 'language variant conflict'; end if;
end $assert$;


-- Only owner-confirmed aliases are repaired. Existing channels and URLs are retained.
do $repair$
declare
  d record; t uuid; targets uuid[]; sid uuid; old_position int; next_ex int;
  moved int; q text;
begin
  for d in
    select c.id,c.name,p.orig from public.channels c join (values
      ('AL MANAR','AL MANAR NOT 24 7'),
      ('BAHRAIN QURAN','BAHRAIN QURAN NOT 24 7'),
      ('IQRAA ARABIC','IQRAA ARABIC NOT 24 7'),
      ('SPACETOON','SPACETOON ARABIC'),
      ('MBC BOLLYWOOD','MBC BOLLYWOOD GEO BLOCKED'),
      ('BAB ALHARA','BAB ELHARA'),
      ('MASRAH MASR','SHAHID MASRAH MASR'),
      ('SHAHID ACTION','SHAHID ACTION MOVIES'),
      ('SHAHID THRILLER','SHAHID THRILLER MOVIES')
    ) p(orig,dupe) on c.name=p.dupe order by c.name,c.id
  loop
    -- Only source-created channels with exactly one Xtream server can be merged here.
    if not exists(select 1 from public.sham_xtream_catalog_refs where kind='channel' and local_id=d.id and source_owned) then continue; end if;
    select array_agg(c.id) into targets from public.channels c
    where c.id<>d.id and
      c.name=d.orig
      and not exists(select 1 from public.sham_xtream_catalog_refs r where r.kind='channel' and r.local_id=c.id and r.source_owned);
    if coalesce(cardinality(targets),0)<>1 then raise exception 'ambiguous repair target for %',d.name; end if;
    t:=targets[1];
    perform 1 from public.channels where id in (d.id,t) order by id for update;
    if (select count(*) from public.playback_servers where channel_id=d.id)<>1
       or not exists(select 1 from public.playback_servers where channel_id=d.id and source_id like 'shamx:%')
       or exists(select 1 from public.tv_channel_overlays where channel_id=d.id)
       or exists(select 1 from public.tv_channel_overlay_drafts where channel_id=d.id)
       or exists(select 1 from public.channel_categories where channel_id=d.id)
       or exists(select 1 from public.blocked_content_titles where content_type='channel' and content_id::text=d.id::text)
       or exists(select 1 from public.content_rating_stats where content_type='channel' and content_id::text=d.id::text)
       or exists(select 1 from public.playback_servers a join public.playback_servers b on a.stream_url=b.stream_url where a.channel_id=d.id and b.channel_id=t)
    then raise exception 'repair requires manual review for %',d.name; end if;
    select id into strict sid from public.playback_servers where channel_id=d.id for update;
    select greatest(coalesce(max(sort_order),0),count(*)::int)+1,
      coalesce(max(substring(upper(btrim(server_name)) from '^EX[[:space:]]*([0-9]{1,8})([[:space:]]+(SD|HD|FHD|4K|8K))?$')::int),0)+1
      into old_position,next_ex from public.playback_servers where channel_id=t;
    q:=public.sham_xtream_quality_label(d.name);
    update public.playback_servers set channel_id=t,sort_order=old_position,
      server_name='EX'||next_ex||coalesce(' '||q,'') where id=sid and channel_id=d.id;
    get diagnostics moved=row_count;
    if moved<>1 then raise exception 'server move failed for %',d.name; end if;
    update public.sham_xtream_items set local_id=t,managed=false where kind='channel' and local_id=d.id;
    update public.sham_xtream_catalog_refs set local_id=t,source_owned=false where kind='channel' and local_id=d.id;
    if exists(select 1 from public.playback_servers where channel_id=d.id) then raise exception 'server still attached to %',d.name; end if;
    -- Reuse the original channel in any additional package, preserving membership order.
    update public.content_package_items a set content_id=t where a.content_type='channel' and a.content_id=d.id
      and not exists(select 1 from public.content_package_items b where b.package_id=a.package_id and b.content_type='channel' and b.content_id=t);
    delete from public.channels where id=d.id;
  end loop;
end $repair$;
