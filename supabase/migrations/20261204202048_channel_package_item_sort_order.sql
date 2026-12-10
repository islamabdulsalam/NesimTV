alter table public.content_package_items
  add column if not exists sort_order integer not null default 0;

with ranked as (
  select id,
         row_number() over (
           partition by package_id, content_type
           order by created_at asc, id asc
         ) - 1 as position
  from public.content_package_items
  where content_type = 'channel'
)
update public.content_package_items as item
set sort_order = ranked.position
from ranked
where item.id = ranked.id;

create index if not exists content_package_items_channel_package_order_idx
  on public.content_package_items (package_id, sort_order, id)
  where content_type = 'channel';

create or replace function public.append_channel_package_item_order()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.content_type = 'channel' and coalesce(new.sort_order, 0) = 0 then
    select coalesce(max(sort_order) + 1, 0)
      into new.sort_order
    from public.content_package_items
    where package_id = new.package_id
      and content_type = 'channel';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_append_channel_package_item_order
  on public.content_package_items;

create trigger trg_append_channel_package_item_order
before insert on public.content_package_items
for each row execute function public.append_channel_package_item_order();
