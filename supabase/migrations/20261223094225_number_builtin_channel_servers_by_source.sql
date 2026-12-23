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
   case
        when source_id='builtin:hacks-tools:ara' then 'AR'
        when source_id='builtin:hacks-tools:tur' then 'TR'
        when source_id='builtin:hacks-tools:sports' then 'SP'
        when source_id='builtin:dearbulut:ara' then 'N'
        when source_id='builtin:dearbulut:tur' then 'N'
        when source_id='builtin:dearbulut:sports' then 'N'
        when source_id='builtin:free-tv' then 'F'
        when source_id='builtin:famelack' then 'FA'
        when source_id='builtin:freecasthub' then 'FC'
        when source_id='builtin:iptv-org' then 'I'
        when source_id='builtin:tvatlas-upstream' then 'T'
        when btrim(coalesce(server_name,'')) ~* '^EX[[:space:]]*[0-9]+([[:space:]]+(SD|HD|FHD|4K|8K))?$' then 'EX'
        when btrim(coalesce(server_name,'')) ~* '^(S[[:space:]]*[0-9]+|server[[:space:]]*[0-9]*|السيرفر[[:space:]]*[0-9]*|سيرفر[[:space:]]*[0-9]*)?$'
         then case when source_id like 'shamx:%' then 'EX' else 'S' end
        else null end grp
  from playback_servers where channel_id=p_channel
 ), ranked as (
  select id, row_number() over(order by sort_order nulls last,id)::int pos,
    case when grp is not null then grp||row_number() over(partition by grp order by case when grp in ('AR','TR','SP','N','F','FA','FC','I','T') then case when is_active is true then 0 else 1 end else 0 end,sort_order nulls last,id)||
      case when grp='EX' then coalesce(' '||substring(upper(btrim(server_name)) from '[[:space:]]+(SD|HD|FHD|4K|8K)$'),'') else '' end
      else server_name end label
  from classified
 )
 update playback_servers ps set sort_order=r.pos, server_name=r.label from ranked r
 where ps.id=r.id and (ps.sort_order is distinct from r.pos or ps.server_name is distinct from r.label);
end;$function$;

CREATE OR REPLACE FUNCTION public.sham_cleanup_paused_builtin_tv_sources()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  global_enabled boolean;
  affected uuid[]; fallback_channels uuid[]; transferred_channels uuid[]; transferred_channel uuid;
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
  ), transferred as (
  update public.playback_servers p set source_id=c.next_id,source_key=c.next_ref->>'key',
      server_name=coalesce(c.next_ref->>'name',p.server_name),
      source_quality=c.next_ref->>'quality',
      referer=c.next_ref->>'referer',origin=c.next_ref->>'origin',user_agent=c.next_ref->>'user_agent',
      source_page_url=c.next_ref->>'page',
      source_position=coalesce((c.next_ref->>'position')::int,p.source_position),
      source_seen_at=coalesce((c.next_ref->>'seen')::timestamptz,p.source_seen_at),
      builtin_source_refs=p.builtin_source_refs-c.next_id
  from candidates c where p.id=c.id
  returning p.channel_id
  ) select coalesce(array_agg(distinct channel_id),'{}'::uuid[]) into transferred_channels from transferred;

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

  -- Renumber ownership transfers even if no other server was deleted.
  foreach transferred_channel in array transferred_channels loop
    if exists(select 1 from public.channels c where c.id=transferred_channel) then
      perform public.sham_repack_channel_servers(transferred_channel);
    end if;
  end loop;

  -- The channel deletion trigger clears package memberships. Never delete a
  -- pre-existing manual package, even if its name matches a built-in source.
  delete from public.content_packages p
  where p.content_type='channel' and p.tv_source_managed
    and not exists(select 1 from public.content_package_items i where i.package_id=p.id);
  get diagnostics deleted_packages=row_count;
  return jsonb_build_object('deleted_servers',deleted_servers,'deleted_channels',deleted_channels,'deleted_packages',deleted_packages);
end $function$;
