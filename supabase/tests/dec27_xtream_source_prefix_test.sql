-- Only run in the disposable test database.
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
$function$
;
CREATE OR REPLACE FUNCTION public.sham_xtream_channel_key(p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
with n as (select regexp_replace(lower(translate(coalesce(public.sham_xtream_channel_display_name(regexp_replace(coalesce(p_title,''),'\m(SOURCE[[:space:]]*[0-9]+|[0-9]+[[:space:]]*FPS|LQ|240P)\M','','gi')),''),'أإآىة','ااايه')),'[^[:alnum:]+]+','','g') key),
b as (select regexp_replace(regexp_replace(key,'^(bein)([0-9]+)$','beinsports\2'),'^(beinsports?|بينسبورتس?|بيانسبورتس?)([0-9]*)$','beinsports\2') key from n)
select case key when 'alkassone' then 'alkass1' when 'alkasstwo' then 'alkass2' when 'alkassthree' then 'alkass3' when 'alkassfour' then 'alkass4' when 'alkassfive' then 'alkass5' when 'alkasssix' then 'alkass6' when 'alkassseven' then 'alkass7' when 'alkasseight' then 'alkass8' else regexp_replace(regexp_replace(regexp_replace(key,'^(dubai|ksa)sports?([0-9]+)$','\1sports\2'),'^alwan(sports?)?([0-9]+)$','alwansport\2'),'^starzplay(sports?)?([0-9]+)$','starzplay\2') end from b;
$function$
;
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
$function$
;
set request.jwt.claim.sub='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
insert into sham_xtream_accounts(id,owner_id,name,base_url,login,passcode,active) values
 ('11111111-1111-4111-8111-111111111111',auth.uid(),'oskar','https://provider.example.org','u','p',true),
 ('22222222-2222-4222-8222-222222222222',auth.uid(),'oskar2','https://provider2.example.org','u','p',true);
insert into content_packages(id,name,content_type) values ('33333333-3333-4333-8333-333333333333','Test channel catalogue','channel');
insert into channels(id,name,stream_url,is_published) values ('44444444-4444-4444-8444-444444444444','AL MANAR','https://example.org/live',true);
insert into playback_servers(channel_id,source_id,source_key,server_name,sort_order,stream_url) values
 ('44444444-4444-4444-8444-444444444444','shamx:11111111-1111-4111-8111-111111111111','old1','EX1HD',1,'https://example.org/a'),
 ('44444444-4444-4444-8444-444444444444','shamx:22222222-2222-4222-8222-222222222222','old2','EX2FHD',2,'https://example.org/b'),
 ('44444444-4444-4444-8444-444444444444','shamx:11111111-1111-4111-8111-111111111111','manual','CUSTOM',3,'https://example.org/c');
\i supabase/pending/xtream_dec27_source_prefix.sql
set role authenticated;
do $$
declare a uuid:='11111111-1111-4111-8111-111111111111'; b uuid:='22222222-2222-4222-8222-222222222222'; p uuid:='33333333-3333-4333-8333-333333333333'; c uuid:='44444444-4444-4444-8444-444444444444'; r jsonb;
begin
 if (select server_prefix from sham_xtream_accounts where id=a) <> 'EO' or (select server_prefix from sham_xtream_accounts where id=b) <> 'EO2' then raise exception 'prefix backfill failed'; end if;
 if (select server_name from playback_servers where source_key='old1')<>'EOHD' or (select server_name from playback_servers where source_key='old2')<>'EO2FHD' then raise exception 'existing labels not updated'; end if;
 if public.sham_xtream_channel_key('ALMANA HD Q')<>public.sham_xtream_channel_key('AL MANAR 7/24') then raise exception 'channel alias mismatch'; end if;
 r:=sham_import_item_v2(a,'channel','123','ALMANA HD Q',p,direct_url=>'https://example.org/live123.m3u8');
 if (r->>'id')::uuid<>c or (select server_name from playback_servers where source_key='shamx:'||a||':channel:123')<>'EOHD2' then raise exception 'generated label or channel match incorrect'; end if;
 perform sham_import_item_v2(b,'channel','456','AL MANAR FHD 7/24',p,direct_url=>'https://example.org/live456.m3u8');
 if (select server_name from playback_servers where source_key='shamx:'||b||':channel:456')<>'EO2FHD2' then raise exception 'second prefix incorrect'; end if;
 update sham_xtream_accounts set server_prefix='OS' where id=a;
 if (select server_name from playback_servers where source_key='old1')<>'OSHD' or (select server_name from playback_servers where source_key='manual')<>'CUSTOM' then raise exception 'prefix change failed or manual label overwritten'; end if;
 if (select stream_url from playback_servers where source_key='old1')<>'https://example.org/a' or (select stream_url from playback_servers where source_key='shamx:'||a||':channel:123')<>'https://example.org/live123.m3u8' then raise exception 'playback link changed'; end if;
end $$;
reset role;
