create table if not exists public.tv_channel_overlay_drafts (
  channel_id uuid primary key references public.channels(id) on delete cascade,
  config jsonb not null default '{"version":1,"items":[]}'::jsonb,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  constraint tv_channel_overlay_drafts_config_is_object check (jsonb_typeof(config) = 'object')
);

alter table public.tv_channel_overlay_drafts enable row level security;
revoke all on public.tv_channel_overlay_drafts from anon;
grant select, insert, update, delete on public.tv_channel_overlay_drafts to authenticated;

drop policy if exists "Admins manage TV channel overlay drafts" on public.tv_channel_overlay_drafts;
create policy "Admins manage TV channel overlay drafts"
  on public.tv_channel_overlay_drafts
  for all to authenticated
  using (public.is_app_admin())
  with check (public.is_app_admin());

create or replace function public.publish_tv_channel_overlay(p_channel_id uuid)
returns void
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_config jsonb;
begin
  if not public.is_app_admin() then
    raise insufficient_privilege using message = 'Only app admins can publish channel overlays';
  end if;

  select config into v_config
  from public.tv_channel_overlay_drafts
  where channel_id = p_channel_id;

  if not found then
    raise exception 'No saved draft exists for this channel';
  end if;

  insert into public.tv_channel_overlays (channel_id, config, updated_by, updated_at)
  values (p_channel_id, v_config, auth.uid(), now())
  on conflict (channel_id) do update
    set config = excluded.config,
        updated_by = excluded.updated_by,
        updated_at = excluded.updated_at;

  delete from public.tv_channel_overlay_drafts
  where channel_id = p_channel_id;
end;
$$;

revoke all on function public.publish_tv_channel_overlay(uuid) from public, anon;
grant execute on function public.publish_tv_channel_overlay(uuid) to authenticated;
