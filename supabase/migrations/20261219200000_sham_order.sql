create or replace function public.append_channel_package_item_order()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
 if new.content_type='channel' then
  perform 1 from content_packages where id=new.package_id for update;
  if coalesce(new.sort_order,0)<1 or exists(select 1 from content_package_items where package_id=new.package_id and sort_order=new.sort_order) then
    select coalesce(max(sort_order),0)+1 into new.sort_order from content_package_items where package_id=new.package_id;
  end if;
 end if;
 return new;
end $$;

create or replace function public.reorder_channel_package_items(p_package_id uuid,p_item_ids uuid[])
returns boolean language sql security invoker set search_path=public,pg_temp as $$
 select public.set_channel_package_item_orders(p_package_id,p_item_ids,array(select generate_series(1,cardinality(p_item_ids))));
$$;

create or replace function public.sham_package_order(kind text,ids uuid[])
returns boolean language plpgsql security invoker set search_path=public,pg_temp as $$
declare n int;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'admin_only';end if;
 perform 1 from content_packages where content_type=kind order by id for update;
 if ids is null or cardinality(ids)=0 or cardinality(ids)<>(select count(*) from content_packages where content_type=kind)
 then raise exception 'package_count_changed'; end if;
 update content_packages p set sort_order=x.pos from unnest(ids) with ordinality as x(id,pos)
   where p.id=x.id and p.content_type=kind;
 get diagnostics n=row_count;
 if n<>cardinality(ids) then raise exception 'invalid_package_order';end if;
 return true;
end $$;

create or replace function public.sham_create_channel(packages uuid[],item jsonb)
returns uuid language plpgsql security invoker set search_path=public,pg_temp as $$
declare cid uuid;pid uuid;server jsonb;pos int;used int[]:='{}';label text;link text;
begin
 if not coalesce(public.is_app_admin(),false) or coalesce(cardinality(packages),0)<1 or nullif(trim(item->>'name'),'') is null
 then raise exception 'invalid_channel';end if;
 insert into channels(name,logo_url,category,is_live,is_published,stream_url) values(trim(item->>'name'),item->>'logo_url',item->>'category',coalesce((item->>'is_live')::boolean,true),true,'') returning id into cid;
 for pid in select distinct unnest(packages) order by 1 loop
   insert into content_package_items(package_id,content_id,content_type,sort_order) values(pid,cid,'channel',0);
 end loop;
 for server in select value from jsonb_array_elements(item->'_channel_servers') loop
   pos:=coalesce((server->>'sort_order')::int,cardinality(used)+1);
   link:=regexp_replace(trim(server->>'stream_url'),'[.]mp4#$','.mp4','i');
   if pos<1 or pos=any(used) or link is null or link !~* '^https?://[^/@[:space:]]+(/|$)' then raise exception 'invalid_server';end if;
   used:=array_append(used,pos);
   label:=trim(coalesce(server->>'server_name',''));
   if label ~* '^(|السيرفر|سيرفر|server|s[0-9]+)$' then label:='S'||pos;end if;
   insert into playback_servers(channel_id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers)
    values(cid,label,link,pos,coalesce((server->>'is_active')::boolean,true),server->>'user_agent',server->>'referer',server->>'origin',server->>'cookie',server->>'drm_key',server->>'license_url',coalesce(server->'request_headers','{}'::jsonb));
 end loop;
 return cid;
end $$;
revoke all on function public.sham_create_channel(uuid[],jsonb),public.sham_package_order(text,uuid[]) from public,anon;
grant execute on function public.sham_create_channel(uuid[],jsonb),public.sham_package_order(text,uuid[]) to authenticated;
with numbered as (select id,row_number() over(partition by content_type order by sort_order,created_at,id) n from content_packages)
update content_packages p set sort_order=x.n from numbered x where x.id=p.id and p.sort_order is distinct from x.n;
with numbered as (select id,row_number() over(partition by package_id order by sort_order,id) n from content_package_items where content_type='channel')
update content_package_items p set sort_order=x.n from numbered x where x.id=p.id and p.sort_order is distinct from x.n;
-- Preserve duplicate source records when both copies point to the very same episode page.
alter table public.seasons add column if not exists display_season_number integer;
update public.seasons old set display_season_number=fullseason.season_number
from public.series s join public.seasons fullseason on fullseason.series_id=s.id
where old.series_id=s.id and (s.title,old.season_number,fullseason.season_number) in
 (('Family Guy الموسم الثامن عشر',8,18),('Family Guy الموسم العشرون',1,20))
 and old.display_season_number is null
 and (select count(*) from public.episodes where season_id=old.id)=1
 and exists(select 1 from public.episodes e join public.playback_servers p on p.episode_id=e.id
   join public.episodes real_ep on real_ep.season_id=fullseason.id and real_ep.episode_number=e.episode_number
   where e.season_id=old.id and p.source_page_url=real_ep.source_page_url and p.source_page_url like 'https://akwam.ss/episode/%');
