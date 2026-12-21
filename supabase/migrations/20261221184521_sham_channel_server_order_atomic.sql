create or replace function public.sham_reorder_channel_servers(p_channel uuid,p_ids uuid[])
returns boolean language plpgsql security invoker set search_path = '' as $$
declare n integer; changed integer;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'admin_only' using errcode='42501';end if;
 if p_ids is null or cardinality(p_ids)=0 or array_position(p_ids,null) is not null
 or (select count(distinct x) from unnest(p_ids) x)<>cardinality(p_ids)
 then raise exception 'invalid_server_order' using errcode='22023';end if;
 perform 1 from public.channels where id=p_channel for update;
 if not found then raise exception 'channel_not_found' using errcode='22023';end if;
 perform 1 from public.playback_servers where channel_id=p_channel order by id for update;
 select count(*) into n from public.playback_servers where channel_id=p_channel;
 if n<>cardinality(p_ids) or exists(select 1 from public.playback_servers where channel_id=p_channel and not(id=any(p_ids)))
 then raise exception 'server_count_changed' using errcode='22023';end if;
 update public.playback_servers s set sort_order=u.pos::int
 from unnest(p_ids) with ordinality u(id,pos)
 where s.channel_id=p_channel and s.id=u.id;
 get diagnostics changed=row_count;
 if changed<>n then raise exception 'server_order_not_saved' using errcode='42501';end if;
 return true;
end;$$;
revoke all on function public.sham_reorder_channel_servers(uuid,uuid[]) from public,anon;
grant execute on function public.sham_reorder_channel_servers(uuid,uuid[]) to authenticated,service_role;