drop policy if exists "Admins manage TV channel overlays" on public.tv_channel_overlays;
create policy "Admins insert TV channel overlays" on public.tv_channel_overlays
  for insert to authenticated with check (public.is_app_admin());
create policy "Admins update TV channel overlays" on public.tv_channel_overlays
  for update to authenticated using (public.is_app_admin()) with check (public.is_app_admin());
create policy "Admins delete TV channel overlays" on public.tv_channel_overlays
  for delete to authenticated using (public.is_app_admin());
create index if not exists tv_channel_overlays_updated_by_idx
  on public.tv_channel_overlays(updated_by);