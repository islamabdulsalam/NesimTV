-- Pending additive database change. Deploy before the updated APK and sham-stream.
-- Account/category mappings survive disabling a source and package renames.
create table if not exists public.sham_xtream_category_links (
  account uuid not null references public.sham_xtream_accounts(id) on delete cascade,
  kind text not null check (kind in ('movie','series','channel')),
  remote_category text not null,
  package_id uuid not null references public.content_packages(id) on delete cascade,
  primary key(account,kind,remote_category)
);
alter table public.sham_xtream_category_links enable row level security;
revoke all on public.sham_xtream_category_links from public,anon;
grant select,insert,update,delete on public.sham_xtream_category_links to authenticated;
drop policy if exists xtream_own_categories on public.sham_xtream_category_links;
create policy xtream_own_categories on public.sham_xtream_category_links
for all to authenticated using (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()))
with check (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()));

-- The upstream URL can contain a password/token. Only source owners/admins
-- and the playback proxy may read it; it never goes into the public catalogue.
alter table public.sham_xtream_items add column if not exists upstream_url text;

-- Non-secret references let admins avoid deleting a record that other accounts
-- still use, without broadening read access to account credentials or URLs.
create table if not exists public.sham_xtream_catalog_refs (
  account uuid not null references public.sham_xtream_accounts(id) on delete cascade,
  kind text not null check(kind in ('movie','series','channel','episode')),
  remote_key text not null,
  local_id uuid not null,
  source_owned boolean not null,
  primary key(account,kind,remote_key)
);
create index if not exists sham_xtream_catalog_refs_local on public.sham_xtream_catalog_refs(kind,local_id);
alter table public.sham_xtream_catalog_refs enable row level security;
revoke all on public.sham_xtream_catalog_refs from public,anon;
grant select,insert,update,delete on public.sham_xtream_catalog_refs to authenticated;
drop policy if exists xtream_refs_read on public.sham_xtream_catalog_refs;
create policy xtream_refs_read on public.sham_xtream_catalog_refs for select to authenticated using (public.is_app_admin());
drop policy if exists xtream_refs_write on public.sham_xtream_catalog_refs;
create policy xtream_refs_write on public.sham_xtream_catalog_refs for all to authenticated
using (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()))
with check (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()));
insert into public.sham_xtream_catalog_refs(account,kind,remote_key,local_id,source_owned)
select account,kind,remote_key,local_id,bool_or(managed) over(partition by kind,local_id)
from public.sham_xtream_items on conflict(account,kind,remote_key) do nothing;

create table if not exists public.sham_xtream_owned_seasons (
  account uuid not null references public.sham_xtream_accounts(id) on delete cascade,
  season_id uuid not null references public.seasons(id) on delete cascade,
  primary key(account,season_id)
);
alter table public.sham_xtream_owned_seasons enable row level security;
revoke all on public.sham_xtream_owned_seasons from public,anon;
grant select,insert,update,delete on public.sham_xtream_owned_seasons to authenticated;
drop policy if exists xtream_own_seasons on public.sham_xtream_owned_seasons;
create policy xtream_own_seasons on public.sham_xtream_owned_seasons for all to authenticated
using (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()))
with check (exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid() and public.is_app_admin()));

create or replace function public.sham_xtream_package_v2(a uuid,k text,cat text,category_name text)
returns uuid language plpgsql security invoker set search_path=public,pg_temp as $$
declare result uuid;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=a and owner_id=auth.uid() and active for update)
 or k not in ('movie','series','channel') or nullif(trim(cat),'') is null or length(cat)>128
 or nullif(trim(category_name),'') is null then raise exception 'invalid_xtream_category'; end if;
 select l.package_id into result from sham_xtream_category_links l join content_packages p on p.id=l.package_id
 where l.account=a and l.kind=k and l.remote_category=cat and p.content_type=k;
 if result is not null then return result; end if;
 -- Same section/name uses one existing package; never rename it on re-sync.
 select id into result from content_packages where content_type=k and name=trim(category_name);
 if result is null then
   insert into content_packages(name,content_type,sort_order)
   values(trim(category_name),k,(select coalesce(max(sort_order),0)+1 from content_packages where content_type=k))
   on conflict(content_type,name) do nothing returning id into result;
   if result is null then select id into result from content_packages where content_type=k and name=trim(category_name); end if;
 end if;
 insert into sham_xtream_category_links(account,kind,remote_category,package_id) values(a,k,cat,result)
 on conflict(account,kind,remote_category) do update set package_id=excluded.package_id;
 return result;
end $$;
revoke all on function public.sham_xtream_package_v2(uuid,text,text,text) from public,anon;
grant execute on function public.sham_xtream_package_v2(uuid,text,text,text) to authenticated;

-- Existing records are linked, not replaced. Only the Xtream-specific server is
-- refreshed. A stable remote key keeps repeated imports idempotent.
create or replace function public.sham_import_item_v2(a uuid,k text,remote text,title_text text,pkg uuid,
 parent_id uuid default null,sn int default null,en int default null,ext text default 'mp4',
 cover text default null,target_id uuid default null,target_season uuid default null,
 direct_url text default null,item_year int default null)
returns jsonb language plpgsql security invoker set search_path=public,pg_temp as $$
declare v_local uuid; sid uuid; season_owner uuid; created boolean:=false; owned boolean:=false;
 src text:='shamx:'||a; sk text:=src||':'||k||':'||remote; pos int; prior record;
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
   select greatest(coalesce(max(sort_order),0),count(*)::int)+1 into pos from playback_servers where
     (k='movie' and movie_id=v_local) or (k='channel' and channel_id=v_local) or (k='episode' and episode_id=v_local);
   insert into playback_servers(movie_id,channel_id,episode_id,source_id,source_key,server_name,sort_order,stream_url,is_active)
   values(case when k='movie' then v_local end,case when k='channel' then v_local end,case when k='episode' then v_local end,
     src,sk,'S'||pos,pos,'https://xtream.invalid/'||a||'/'||k||'/'||remote||'.'||ext,true)
   on conflict(source_key) do update set stream_url=excluded.stream_url,is_active=true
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
end $$;
revoke all on function public.sham_import_item_v2(uuid,text,text,text,uuid,uuid,int,int,text,text,uuid,uuid,text,int) from public,anon;
grant execute on function public.sham_import_item_v2(uuid,text,text,text,uuid,uuid,int,int,text,text,uuid,uuid,text,int) to authenticated;

-- Explicit disable/delete clears the source rather than creating drafts.
-- Independent records, other providers, existing packages and manual servers survive.
create or replace function public.sham_xtream_state_v2(p_id uuid,p_active boolean,p_remove boolean default false)
returns jsonb language plpgsql security invoker set search_path=public,pg_temp as $$
declare src text:='shamx:'||p_id; removed_servers int:=0; removed_items int:=0; n int; r record;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=p_id and owner_id=auth.uid() for update)
 then raise exception 'unauthorized'; end if;
 if p_active and not p_remove then
   update sham_xtream_accounts set active=true where id=p_id;
   return jsonb_build_object('removed_servers',0,'removed_items',0);
 end if;
 update sham_xtream_accounts set active=false where id=p_id;
 delete from playback_servers where source_id=src and source_key like src||':%';
 get diagnostics removed_servers=row_count;
 -- Include legacy imports so a source disabled by older builds can be cleaned.
 for r in select distinct i.kind,i.local_id
          from sham_xtream_items i left join sham_xtream_catalog_refs c using(account,kind,remote_key)
          where i.account=p_id and (i.managed or coalesce(c.source_owned,false))
          and i.kind<>'series'
 loop
   if exists(select 1 from sham_xtream_catalog_refs x where x.kind=r.kind and x.local_id=r.local_id and x.account<>p_id) then continue; end if;
   if r.kind='episode' then
     delete from episodes e where e.id=r.local_id and coalesce(trim(e.stream_url),'') in ('','https://xtream.invalid/managed')
       and not exists(select 1 from playback_servers p where p.episode_id=e.id);
   elsif r.kind='movie' then
     delete from movies m where m.id=r.local_id and coalesce(trim(m.stream_url),'') in ('','https://xtream.invalid/managed')
       and not exists(select 1 from playback_servers p where p.movie_id=m.id);
   elsif r.kind='channel' then
     delete from channels c where c.id=r.local_id and coalesce(trim(c.stream_url),'') in ('','https://xtream.invalid/managed')
       and not exists(select 1 from playback_servers p where p.channel_id=c.id);
   end if;
   get diagnostics n=row_count;
   if n>0 and r.kind in ('movie','channel') then delete from content_package_items where content_type=r.kind and content_id=r.local_id; end if;
   removed_items:=removed_items+n;
 end loop;
 delete from seasons s where exists(select 1 from sham_xtream_owned_seasons x where x.account=p_id and x.season_id=s.id)
   and not exists(select 1 from episodes e where e.season_id=s.id);
 for r in select distinct i.local_id from sham_xtream_items i left join sham_xtream_catalog_refs c using(account,kind,remote_key)
       where i.account=p_id and i.kind='series' and (i.managed or coalesce(c.source_owned,false))
 loop
   if exists(select 1 from sham_xtream_catalog_refs x where x.kind='series' and x.local_id=r.local_id and x.account<>p_id) then continue; end if;
   delete from series s where s.id=r.local_id and not exists(select 1 from seasons t join episodes e on e.season_id=t.id where t.series_id=s.id);
   get diagnostics n=row_count;
   if n>0 then delete from content_package_items where content_type='series' and content_id=r.local_id; end if;
   removed_items:=removed_items+n;
 end loop;
 delete from sham_xtream_owned_seasons where account=p_id;
 delete from sham_xtream_items where account=p_id;
 delete from sham_xtream_catalog_refs where account=p_id;
 if p_remove then delete from sham_xtream_accounts where id=p_id; end if;
 return jsonb_build_object('removed_servers',removed_servers,'removed_items',removed_items);
end $$;
revoke all on function public.sham_xtream_state_v2(uuid,boolean,boolean) from public,anon;
grant execute on function public.sham_xtream_state_v2(uuid,boolean,boolean) to authenticated;
