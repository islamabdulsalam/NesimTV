create or replace function public.sham_create_live_channel(p_name text,p_package uuid,p_servers jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare c public.channels%rowtype; first_url text; order_value int;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'admin_only' using errcode='42501';end if;
 if nullif(btrim(p_name),'') is null or jsonb_typeof(p_servers) is distinct from 'array' or jsonb_array_length(p_servers)<1 then raise exception 'invalid_channel' using errcode='22023';end if;
 if exists(select 1 from jsonb_to_recordset(p_servers) as s(stream_url text,audio_url text,sort_order integer,request_headers jsonb) where stream_url is null or stream_url !~* '^https?://[^[:space:]]+$' or sort_order is null or sort_order<1 or (audio_url is not null and audio_url !~* '^https?://[^[:space:]]+$') or (request_headers is not null and jsonb_typeof(request_headers)<>'object')) or
 (select count(distinct sort_order) from jsonb_to_recordset(p_servers) as s(sort_order int))<>jsonb_array_length(p_servers) then raise exception 'invalid_servers' using errcode='22023';end if;
 perform 1 from public.content_packages where id=p_package and content_type='channel' for update;
 if not found then raise exception 'package_mismatch' using errcode='22023';end if;
 select stream_url into first_url from jsonb_to_recordset(p_servers) as s(stream_url text,sort_order int) order by sort_order limit 1;
 insert into public.channels(name,stream_url,is_live,is_published) values(btrim(p_name),first_url,true,true) returning * into c;
 select coalesce(max(sort_order),0)+1 into order_value from public.content_package_items where package_id=p_package and content_type='channel';
 insert into public.content_package_items(package_id,content_type,content_id,sort_order) values(p_package,'channel',c.id,order_value);
 insert into public.playback_servers(channel_id,server_name,stream_url,audio_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers)
 select c.id,case when nullif(btrim(s.server_name),'') is null or lower(btrim(s.server_name)) in ('سيرفر','السيرفر','server') then 'S'||s.sort_order else btrim(s.server_name) end,s.stream_url,s.audio_url,s.sort_order,coalesce(s.is_active,true),coalesce(s.user_agent,''),coalesce(s.referer,''),coalesce(s.origin,''),coalesce(s.cookie,''),coalesce(s.drm_key,''),coalesce(s.license_url,''),coalesce(s.request_headers,'{}'::jsonb)
 from jsonb_to_recordset(p_servers) as s(server_name text,stream_url text,audio_url text,sort_order int,is_active bool,user_agent text,referer text,origin text,cookie text,drm_key text,license_url text,request_headers jsonb);
 return to_jsonb(c);
end;$$;
revoke all on function public.sham_create_live_channel(text,uuid,jsonb) from public,anon;
grant execute on function public.sham_create_live_channel(text,uuid,jsonb) to authenticated,service_role;