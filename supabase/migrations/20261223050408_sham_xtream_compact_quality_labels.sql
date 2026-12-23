CREATE OR REPLACE FUNCTION public.sham_xtream_quality_label(p_title text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
 with raw as (select lower(translate(normalize(regexp_replace(coalesce(p_title,''),'([ᴴᴰᶠᵁˢ]+)',' \1 ','g'),NFKC),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹ᴴᴰᶠᵁˢ','01234567890123456789HDFUS')) v), n as (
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