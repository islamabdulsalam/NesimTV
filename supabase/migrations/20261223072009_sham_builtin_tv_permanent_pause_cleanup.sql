alter table public.content_packages add column if not exists tv_source_managed boolean not null default false;

-- Existing dedicated Turkish package was created by the built-in importer.
update public.content_packages p set tv_source_managed=true
where p.content_type='channel' and p.name='قنوات تركية'
and not exists(select 1 from public.content_package_items i where i.package_id=p.id);

create or replace function public.sham_cleanup_paused_builtin_tv_sources()
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  global_enabled boolean;
  affected uuid[]; fallback_channels uuid[];
  deleted_servers integer:=0; deleted_channels integer:=0; deleted_packages integer:=0;
begin
  if current_user not in ('postgres','service_role') and not coalesce(public.is_app_admin(),false) then
    raise exception 'admin_only' using errcode='42501';
  end if;
  select built_in_import_enabled into global_enabled from public.tv_source_global_settings where id='global';
  global_enabled:=coalesce(global_enabled,true);
  with removed as (
    delete from public.playback_servers ps
    where ps.channel_id is not null and ps.source_id is not null
      and (exists(select 1 from public.tv_channel_sources s where s.is_builtin and s.source_key=ps.source_id
        and (not s.is_active or not global_enabled))
        or (ps.source_id like 'builtin:%' and not exists(select 1 from public.tv_channel_sources s where s.source_key=ps.source_id)))
    returning ps.channel_id,ps.stream_url
  )
  select coalesce(array_agg(distinct r.channel_id),'{}'::uuid[]),
         coalesce(array_agg(distinct r.channel_id) filter(where c.stream_url=r.stream_url),'{}'::uuid[]),
         count(*)::int
    into affected,fallback_channels,deleted_servers
  from removed r join public.channels c on c.id=r.channel_id;

  -- If a channel was created by the importer but has another server, retain it.
  -- Change only the imported channel's cached URL when it actually pointed at a deleted server.
  update public.channels c set stream_url=(
    select p.stream_url from public.playback_servers p where p.channel_id=c.id
    order by p.is_active desc,p.sort_order nulls last,p.id limit 1
  ), updated_at=now()
  where c.id=any(fallback_channels) and c.external_source_key is not null
    and exists(select 1 from public.playback_servers p where p.channel_id=c.id);

  delete from public.channels c
  where c.id=any(affected) and c.external_source_key is not null
    and not exists(select 1 from public.playback_servers p where p.channel_id=c.id);
  get diagnostics deleted_channels=row_count;

  -- The channel deletion trigger clears package memberships. Never delete a
  -- pre-existing manual package, even if its name matches a built-in source.
  delete from public.content_packages p
  where p.content_type='channel' and p.tv_source_managed
    and not exists(select 1 from public.content_package_items i where i.package_id=p.id);
  get diagnostics deleted_packages=row_count;
  return jsonb_build_object('deleted_servers',deleted_servers,'deleted_channels',deleted_channels,'deleted_packages',deleted_packages);
end $$;
revoke all on function public.sham_cleanup_paused_builtin_tv_sources() from public,anon;
grant execute on function public.sham_cleanup_paused_builtin_tv_sources() to authenticated,service_role;

create or replace function public.sham_cleanup_builtin_tv_on_source_change()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='DELETE' then
    if old.is_builtin then perform public.sham_cleanup_paused_builtin_tv_sources(); end if;
    return old;
  end if;
  if old.is_builtin and (not new.is_active or new.source_key is distinct from old.source_key) then
    perform public.sham_cleanup_paused_builtin_tv_sources();
  end if;
  return new;
end $$;
revoke all on function public.sham_cleanup_builtin_tv_on_source_change() from public,anon;
grant execute on function public.sham_cleanup_builtin_tv_on_source_change() to authenticated,service_role;
drop trigger if exists sham_cleanup_builtin_tv_on_source_change on public.tv_channel_sources;
create trigger sham_cleanup_builtin_tv_on_source_change
after update of is_active,source_key or delete on public.tv_channel_sources
for each row execute function public.sham_cleanup_builtin_tv_on_source_change();

create or replace function public.sham_cleanup_builtin_tv_on_global_change()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if new.id='global' and not new.built_in_import_enabled then
    perform public.sham_cleanup_paused_builtin_tv_sources();
  end if;
  return new;
end $$;
revoke all on function public.sham_cleanup_builtin_tv_on_global_change() from public,anon;
grant execute on function public.sham_cleanup_builtin_tv_on_global_change() to authenticated,service_role;
drop trigger if exists sham_cleanup_builtin_tv_on_global_change on public.tv_source_global_settings;
create trigger sham_cleanup_builtin_tv_on_global_change
after insert or update of built_in_import_enabled on public.tv_source_global_settings
for each row execute function public.sham_cleanup_builtin_tv_on_global_change();

-- A sync might have begun before the owner paused the source. Do not let
-- that in-flight request write links from a now-disabled built-in source.
create or replace function public.sham_guard_paused_builtin_tv_server()
returns trigger language plpgsql security invoker set search_path='' as $$
declare enabled boolean; source_enabled boolean;
begin
  if new.channel_id is null or new.source_id is null or new.source_id not like 'builtin:%' then return new; end if;
  select s.is_active into source_enabled from public.tv_channel_sources s where s.source_key=new.source_id and s.is_builtin for share;
  if not coalesce(source_enabled,false) then return null; end if;
  select built_in_import_enabled into enabled from public.tv_source_global_settings where id='global' for share;
  if not coalesce(enabled,true) then return null; end if;
  return new;
end $$;
revoke all on function public.sham_guard_paused_builtin_tv_server() from public,anon;
grant execute on function public.sham_guard_paused_builtin_tv_server() to authenticated,service_role;
drop trigger if exists sham_guard_paused_builtin_tv_server on public.playback_servers;
create trigger sham_guard_paused_builtin_tv_server before insert or update of source_id,channel_id,is_active
on public.playback_servers for each row execute function public.sham_guard_paused_builtin_tv_server();