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
   case when source_id='builtin:hacks-tools:ara' then 'AR'
        when source_id='builtin:hacks-tools:tur' then 'TR'
        when source_id='builtin:hacks-tools:sports' then 'SP'
        when btrim(coalesce(server_name,'')) ~* '^EX[[:space:]]*[0-9]+([[:space:]]+(SD|HD|FHD|4K|8K))?$' then 'EX'
        when btrim(coalesce(server_name,'')) ~* '^(S[[:space:]]*[0-9]+|server[[:space:]]*[0-9]*|السيرفر[[:space:]]*[0-9]*|سيرفر[[:space:]]*[0-9]*)?$'
         then case when source_id like 'shamx:%' then 'EX' else 'S' end
        else null end grp
  from playback_servers where channel_id=p_channel
 ), ranked as (
  select id, row_number() over(order by sort_order nulls last,id)::int pos,
    case when grp is not null then grp||case when grp in ('AR','TR','SP') then ' ' else '' end||row_number() over(partition by grp order by case when grp in ('AR','TR','SP') then case when is_active is true then 0 else 1 end else 0 end,sort_order nulls last,id)||
      case when grp='EX' then coalesce(' '||substring(upper(btrim(server_name)) from '[[:space:]]+(SD|HD|FHD|4K|8K)$'),'') else '' end
      else server_name end label
  from classified
 )
 update playback_servers ps set sort_order=r.pos, server_name=r.label from ranked r
 where ps.id=r.id and (ps.sort_order is distinct from r.pos or ps.server_name is distinct from r.label);
end;$function$
;

insert into public.tv_channel_sources(name,playlist_url,source_key,is_builtin,is_active)
values ('قنوات رياضية عالمية','https://live.hacks.tools/iptv/categories/sports.m3u','builtin:hacks-tools:sports',true,false)
on conflict do nothing;
