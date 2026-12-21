create or replace function public.sham_xtream_channel_key(p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 with normalized as (
  select regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹ᴴᴰᶠᵁˢ','ااايه01234567890123456789HDFUS')),'[^a-z0-9ء-ي]+',' ','g') val
 ), tokens as (
  select token,ord from normalized cross join lateral regexp_split_to_table(btrim(val),' +') with ordinality as t(token,ord)
 ), combined as (
  select coalesce(string_agg(regexp_replace(regexp_replace(token,'^(fhd|uhd|hd|sd)([0-9]{1,3})$','\2'),'([0-9])(fhd|uhd|hd|sd)$','\1'),'' order by ord)
    filter(where token !~ '^(sd|hd|fhd|uhd|4k|8k|2k|360p?|420p?|480p?|576p?|720p?|1080p?|1440p?|2160p?|4320p?)$'),'') key from tokens
 ), fallback as (
  select coalesce(nullif(combined.key,''),replace(normalized.val,' ','')) key from combined cross join normalized
 )
 select regexp_replace(key,'^(beinsports?|بينسبورتس?|بيانسبورتس?)([0-9]*)$','beinsports\2') from fallback;
$$;
create or replace function public.sham_xtream_quality_label(p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 with n as (select lower(translate(coalesce(p_title,''),'ᴴᴰᶠᵁˢ','HDFUS')) v)
 select case
 when v ~ '(^|[^a-z0-9])8k([^a-z0-9]|$)' then '8K'
 when v ~ '(^|[^a-z0-9])(4k|uhd)([^a-z0-9]|$)' then '4K'
 when v ~ '(^|[^a-z0-9])(fhd|full[[:space:]]*hd)([^a-z0-9]|$)' or v ~ '[0-9]fhd([^a-z0-9]|$)' then 'FHD'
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
$$;
revoke all on function public.sham_xtream_channel_key(text),public.sham_xtream_quality_label(text) from public,anon;
grant execute on function public.sham_xtream_channel_key(text),public.sham_xtream_quality_label(text) to authenticated,service_role;