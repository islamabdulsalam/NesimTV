insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('tv-channel-overlays','tv-channel-overlays',true,5242880,array['image/png','image/jpeg','image/webp']) on conflict(id) do nothing;
drop policy if exists "Channel overlay image uploads by admins" on storage.objects;
create policy "Channel overlay image uploads by admins" on storage.objects for insert to authenticated with check (
bucket_id='tv-channel-overlays' and public.is_app_admin() and name ~ '^[a-f0-9-]{36}/[0-9]+[.](jpg|jpeg|png|webp)$' and exists(select 1 from public.channels c where c.id::text=split_part(storage.objects.name,'/',1)));
drop policy if exists "Channel overlay image metadata for admins" on storage.objects;
create policy "Channel overlay image metadata for admins" on storage.objects for select to authenticated using(bucket_id='tv-channel-overlays' and public.is_app_admin());