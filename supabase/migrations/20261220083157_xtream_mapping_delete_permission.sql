-- The previous importer did not need DELETE on its mapping table. v2
-- removes stale mappings before relinking and removes mappings on disable.
-- Only authenticated administrators owning the source may modify its rows.
alter table public.sham_xtream_items enable row level security;
drop policy if exists own_xitems on public.sham_xtream_items;
create policy own_xitems on public.sham_xtream_items
  for all to authenticated
  using (exists (
    select 1 from public.sham_xtream_accounts a
    where a.id = sham_xtream_items.account
      and a.owner_id = auth.uid()
      and public.is_app_admin()
  ))
  with check (exists (
    select 1 from public.sham_xtream_accounts a
    where a.id = sham_xtream_items.account
      and a.owner_id = auth.uid()
      and public.is_app_admin()
  ));
grant delete on public.sham_xtream_items to authenticated;
-- New mapping tables need row-level CRUD only. TRUNCATE bypasses RLS.
revoke truncate, references, trigger on public.sham_xtream_category_links,
  public.sham_xtream_catalog_refs, public.sham_xtream_owned_seasons
  from public, anon, authenticated;
