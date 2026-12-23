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
 select nullif(btrim(v),'') from filtered;
$function$;

CREATE OR REPLACE FUNCTION public.sham_xtream_channel_key(p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
 with n as (select regexp_replace(lower(translate(coalesce(public.sham_xtream_channel_display_name(p_title),''),'أإآىة','ااايه')),'[^[:alnum:]+]+','','g') key)
 select regexp_replace(regexp_replace(key,'^(bein)([0-9]+)$','beinsports\2'),'^(beinsports?|بينسبورتس?|بيانسبورتس?)([0-9]*)$','beinsports\2') from n;
$function$;

CREATE OR REPLACE FUNCTION public.sham_xtream_quality_label(p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
 with raw as (select lower(translate(normalize(regexp_replace(regexp_replace(coalesce(p_title,''),'ട[[:space:]]*[dDᴰ](?=$|[^[:alnum:]])','SD','g'),'([ᴴᴰᶠᵁˢ]+)',' \1 ','g'),NFKC),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹ᴴᴰᶠᵁˢ','01234567890123456789HDFUS')) v), n as (
 select regexp_replace(regexp_replace(v,'([0-9])(fullhd|ultrahd|fhd|uhd|hd|sd)','\1 \2','g'),'(fullhd|ultrahd|fhd|uhd|hd|sd)([0-9])','\1 \2','g') v from raw
 )
 select case
 when v ~ '(^|[^a-z0-9])8[[:space:]]*k([^a-z0-9]|$)' then '8K'
 when v ~ '(^|[^a-z0-9])(4[[:space:]]*k|uhd|ultra[^[:alnum:]]*hd)([^a-z0-9]|$)' then '4K'
 when v ~ '(^|[^a-z0-9])(fhd|full[^[:alnum:]]*hd)([^a-z0-9]|$)' or v ~ '[0-9]fhd([^a-z0-9]|$)' then 'FHD'
 when v ~ '(^|[^a-z0-9])hd([^a-z0-9]|$)' or v ~ '[0-9]hd([^a-z0-9]|$)' then 'HD'
 when v ~ '(^|[^a-z0-9])sd([^a-z0-9]|$)' or v ~ '[0-9]sd([^a-z0-9]|$)' then 'SD'
 when v ~ '(^|[^a-z0-9])4320p?([^a-z0-9]|$)' then '8K'
 when v ~ '(^|[^a-z0-9])2160p?([^a-z0-9]|$)' then '4K'
 when v ~ '(^|[^a-z0-9])1080p?([^a-z0-9]|$)' then 'FHD'
 when v ~ '(^|[^a-z0-9])720p?([^a-z0-9]|$)' then 'HD'
 when v ~ '(^|[^a-z0-9])(360|420|480|576)p?([^a-z0-9]|$)' then 'SD'
 when v ~ '(^|[^a-z0-9])fhd[0-9]{1,3}([^a-z0-9]|$)' then 'FHD'
 when v ~ '(^|[^a-z0-9])uhd[0-9]{1,3}([^a-z0-9]|$)' then '4K'
 when v ~ '(^|[^a-z0-9])hd[0-9]{1,3}([^a-z0-9]|$)' then 'HD'
 when v ~ '(^|[^a-z0-9])sd[0-9]{1,3}([^a-z0-9]|$)' then 'SD'
 else null end from n;
$function$;

do $assert$
begin
 if public.sham_xtream_channel_key('BEIN SPORTS 1ടD')<>'beinsports1' or
    public.sham_xtream_channel_display_name('BEIN SPORTS 1ടD')<>'BEIN SPORTS 1' or
    public.sham_xtream_quality_label('BEIN SPORTS 1ടD')<>'SD' or
    public.sham_xtream_channel_key('IQRAA AFRICA & EUROPE')<>public.sham_xtream_channel_key('IQRAA AFRICA  EUROPE') or
    public.sham_xtream_channel_key('BEIN SPORTS 1')=public.sham_xtream_channel_key('BEIN SPORTS 2') or
    public.sham_xtream_channel_key('IQRAA ARABIC')=public.sham_xtream_channel_key('IQRAA AFRICA & EUROPE') or
    public.sham_xtream_channel_key('BEIN SPORTS 1FHD')<>'beinsports1' then raise exception 'channel normalization assertions failed'; end if;
end $assert$;


-- Only the verified duplicate variants are repaired. Existing channels and URLs are retained.
do $repair$
declare
  d record; t uuid; targets uuid[]; sid uuid; old_position int; next_ex int;
  moved int; q text;
begin
  for d in
    select id,name from public.channels
    where name ~ '^BEIN SPORTS [1-9]ടD$' or name='IQRAA AFRICA & EUROPE'
    order by name,id
  loop
    -- Only source-created channels with exactly one Xtream server can be merged here.
    if not exists(select 1 from public.sham_xtream_catalog_refs where kind='channel' and local_id=d.id and source_owned) then continue; end if;
    select array_agg(c.id) into targets from public.channels c
    where c.id<>d.id and
      ((d.name~'^BEIN SPORTS [1-9]ടD$' and regexp_replace(c.name,' +',' ','g')=regexp_replace(d.name,'ടD$','')) or
       (d.name='IQRAA AFRICA & EUROPE' and c.name='IQRAA AFRICA  EUROPE'))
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
       or exists(select 1 from public.content_package_items a where a.content_type='channel' and a.content_id=d.id and not exists(select 1 from public.content_package_items b where b.package_id=a.package_id and b.content_type='channel' and b.content_id=t))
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
    delete from public.channels where id=d.id;
  end loop;
end $repair$;
