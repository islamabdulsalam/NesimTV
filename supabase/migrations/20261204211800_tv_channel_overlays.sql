create table if not exists public.tv_channel_overlays (
  channel_id uuid primary key references public.channels(id) on delete cascade,
  config jsonb not null default '{"version":1,"items":[]}'::jsonb,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  constraint tv_channel_overlays_config_is_object check (jsonb_typeof(config) = 'object')
);
alter table public.tv_channel_overlays enable row level security;
grant select on public.tv_channel_overlays to anon, authenticated;
grant insert, update, delete on public.tv_channel_overlays to authenticated;

drop policy if exists "Anyone can read TV channel overlays" on public.tv_channel_overlays;
create policy "Anyone can read TV channel overlays" on public.tv_channel_overlays
  for select to anon, authenticated using (true);

drop policy if exists "Admins manage TV channel overlays" on public.tv_channel_overlays;
create policy "Admins manage TV channel overlays" on public.tv_channel_overlays
  for all to authenticated using (public.is_app_admin()) with check (public.is_app_admin());

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('tv-channel-overlays','tv-channel-overlays',true,5242880,array['image/png','image/jpeg','image/webp'])
on conflict (id) do update set public=excluded.public,file_size_limit=excluded.file_size_limit,allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists "Public can view TV channel overlay images" on storage.objects;
create policy "Public can view TV channel overlay images" on storage.objects
  for select to anon, authenticated using (bucket_id='tv-channel-overlays');

drop policy if exists "Admins upload TV channel overlay images" on storage.objects;
create policy "Admins upload TV channel overlay images" on storage.objects
  for insert to authenticated with check (bucket_id='tv-channel-overlays' and public.is_app_admin());

drop policy if exists "Admins update TV channel overlay images" on storage.objects;
create policy "Admins update TV channel overlay images" on storage.objects
  for update to authenticated using (bucket_id='tv-channel-overlays' and public.is_app_admin())
  with check (bucket_id='tv-channel-overlays' and public.is_app_admin());

drop policy if exists "Admins delete TV channel overlay images" on storage.objects;
create policy "Admins delete TV channel overlay images" on storage.objects
  for delete to authenticated using (bucket_id='tv-channel-overlays' and public.is_app_admin());
