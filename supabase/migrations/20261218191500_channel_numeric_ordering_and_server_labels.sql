create or replace function public.set_channel_package_item_orders(
  p_package_id uuid,
  p_item_ids uuid[],
  p_sort_orders integer[]
)
returns boolean
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_expected integer;
  v_updated integer;
  v_total integer;
begin
  if not coalesce(public.is_app_admin(), false) then
    raise exception 'admin_only';
  end if;
  if p_package_id is null or p_item_ids is null or p_sort_orders is null then
    raise exception 'invalid_order_payload';
  end if;
  v_expected := cardinality(p_item_ids);
  if v_expected = 0 or cardinality(p_sort_orders) <> v_expected then
    raise exception 'order_arrays_must_have_same_nonzero_length';
  end if;
  if exists (select 1 from unnest(p_item_ids) x where x is null)
     or exists (select 1 from unnest(p_sort_orders) x where x is null or x < 1) then
    raise exception 'invalid_order_value';
  end if;
  if (select count(distinct x) from unnest(p_item_ids) x) <> v_expected
     or (select count(distinct x) from unnest(p_sort_orders) x) <> v_expected then
    raise exception 'duplicate_item_or_order';
  end if;

  perform 1 from public.content_packages
   where id = p_package_id and content_type = 'channel'
   for update;
  if not found then
    raise exception 'channel_package_not_found';
  end if;

  select count(*) into v_total
    from public.content_package_items
   where package_id = p_package_id and content_type = 'channel';
  if v_total <> v_expected then
    raise exception 'channel_package_item_count_changed';
  end if;

  select count(*) into v_updated
    from public.content_package_items cpi
    join unnest(p_item_ids, p_sort_orders) as x(item_id, order_value)
      on x.item_id = cpi.id
   where cpi.package_id = p_package_id and cpi.content_type = 'channel';
  if v_updated <> v_expected then
    raise exception 'item_not_in_selected_channel_package';
  end if;

  update public.content_package_items cpi
     set sort_order = x.order_value
    from unnest(p_item_ids, p_sort_orders) as x(item_id, order_value)
   where cpi.id = x.item_id
     and cpi.package_id = p_package_id
     and cpi.content_type = 'channel';
  get diagnostics v_updated = row_count;
  if v_updated <> v_expected then
    raise exception 'channel_order_update_incomplete';
  end if;
  return true;
end;
$$;

revoke all on function public.set_channel_package_item_orders(uuid, uuid[], integer[]) from public, anon;
grant execute on function public.set_channel_package_item_orders(uuid, uuid[], integer[]) to authenticated;

with ranked_channel_servers as (
  select id,
         row_number() over (
           partition by channel_id
           order by coalesce(sort_order, 0), id
         )::integer as new_order
    from public.playback_servers
   where channel_id is not null
)
update public.playback_servers ps
   set sort_order = ranked_channel_servers.new_order,
       server_name = case
         when ps.server_name is null
           or btrim(ps.server_name) = ''
           or lower(btrim(ps.server_name)) ~ '^(السيرفر|سيرفر)([[:space:]]*[0-9]*)$'
         then 'S' || ranked_channel_servers.new_order::text
         else ps.server_name
       end
  from ranked_channel_servers
 where ps.id = ranked_channel_servers.id;

with ranked_channel_package_items as (
  select id,
         row_number() over (
           partition by package_id
           order by coalesce(sort_order, 0), created_at nulls first, id
         )::integer as new_order
    from public.content_package_items
   where content_type = 'channel'
)
update public.content_package_items cpi
   set sort_order = ranked_channel_package_items.new_order
  from ranked_channel_package_items
 where cpi.id = ranked_channel_package_items.id;
