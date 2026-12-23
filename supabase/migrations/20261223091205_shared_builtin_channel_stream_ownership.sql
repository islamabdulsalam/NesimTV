alter table public.playback_servers add column if not exists builtin_source_refs jsonb not null default '{}'::jsonb;

create or replace function public.sham_dedupe_builtin_tv_insert()
returns trigger language plpgsql set search_path = '' as $fn$
declare matched public.playback_servers%rowtype;
begin
  if new.channel_id is null or new.source_id is null or new.source_id not like 'builtin:%'
     or current_user not in ('postgres','service_role') then return new; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(new.channel_id::text || '|' || new.stream_url, 0));
  -- Existing keys are updated by the normal importer upsert.
  if exists(select 1 from public.playback_servers where source_key=new.source_key) then return new; end if;
  select p.* into matched from public.playback_servers p
  where p.channel_id=new.channel_id and p.stream_url=new.stream_url
    and coalesce(p.audio_url,'')=coalesce(new.audio_url,'')
    and coalesce(p.drm_key,'')=coalesce(new.drm_key,'')
    and coalesce(p.license_url,'')=coalesce(new.license_url,'')
    and (p.is_active or (p.source_id like 'builtin:%' and p.source_failures=999))
  order by (p.source_id is null) desc, (p.source_id not like 'builtin:%') desc nulls last,
    p.is_active desc, p.sort_order, p.id limit 1 for update;
  if not found then return new; end if;
  if matched.source_id like 'builtin:%' and matched.source_id<>new.source_id then
    update public.playback_servers
    set builtin_source_refs=builtin_source_refs || jsonb_build_object(new.source_id,
      jsonb_build_object('key',new.source_key,'name',new.server_name,'quality',new.source_quality,
        'position',new.source_position,'seen',new.source_seen_at,
        'referer',new.referer,'origin',new.origin,'user_agent',new.user_agent,'page',new.source_page_url))
    where id=matched.id;
  end if;
  -- Identical existing manual or shared playback links take priority.
  return null;
end $fn$;
revoke execute on function public.sham_dedupe_builtin_tv_insert() from public;
drop trigger if exists zz_sham_dedupe_builtin_tv_insert on public.playback_servers;
create trigger zz_sham_dedupe_builtin_tv_insert before insert on public.playback_servers
for each row execute function public.sham_dedupe_builtin_tv_insert();

CREATE OR REPLACE FUNCTION public.sham_cleanup_paused_builtin_tv_sources()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
  -- Move ownership of a shared URL before deleting links from a paused source.
  -- A blocked URL stays blocked; only its ownership changes.
  with candidates as (
    select p.id, v.key as next_id, v.value as next_ref
    from public.playback_servers p
    cross join lateral (
      select j.key,j.value from jsonb_each(p.builtin_source_refs) j
      join public.tv_channel_sources s on s.source_key=j.key and s.is_builtin and s.is_active
      where j.value->>'key' is not null
        and not exists(select 1 from public.playback_servers q where q.source_key=j.value->>'key')
      order by s.created_at,s.id limit 1
    ) v
    where p.channel_id is not null and p.source_id like 'builtin:%' and global_enabled
      and not exists(select 1 from public.tv_channel_sources s where s.source_key=p.source_id and s.is_builtin and s.is_active)
  )
  update public.playback_servers p set source_id=c.next_id,source_key=c.next_ref->>'key',
      server_name=coalesce(c.next_ref->>'name',p.server_name),
      source_quality=c.next_ref->>'quality',
      referer=c.next_ref->>'referer',origin=c.next_ref->>'origin',user_agent=c.next_ref->>'user_agent',
      source_page_url=c.next_ref->>'page',
      source_position=coalesce((c.next_ref->>'position')::int,p.source_position),
      source_seen_at=coalesce((c.next_ref->>'seen')::timestamptz,p.source_seen_at),
      builtin_source_refs=p.builtin_source_refs-c.next_id
  from candidates c where p.id=c.id;

  update public.playback_servers p set builtin_source_refs=coalesce((
    select jsonb_object_agg(j.key,j.value) from jsonb_each(p.builtin_source_refs) j
    join public.tv_channel_sources s on s.source_key=j.key and s.is_builtin and s.is_active
    where global_enabled
  ),'{}'::jsonb)
  where p.channel_id is not null and p.builtin_source_refs<>'{}'::jsonb;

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
end $function$
;
