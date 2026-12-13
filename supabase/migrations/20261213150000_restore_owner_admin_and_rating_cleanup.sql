-- Restore the primary owner in the live admin predicate and allow admin cleanup
-- of rating aggregates when a movie is permanently deleted.

create or replace function public.is_app_admin()
returns boolean
language sql
stable
set search_path = public
as $$
  select
    auth.uid() = 'dda16adb-3b6e-4244-a028-83df88b7801d'::uuid
    or coalesce(
      (auth.jwt() -> 'app_metadata' ->> 'role') in ('admin', 'manager'),
      false
    );
$$;

grant execute on function public.is_app_admin() to authenticated;

drop policy if exists "Admins and managers delete rating summaries" on public.content_rating_stats;
create policy "Admins and managers delete rating summaries"
  on public.content_rating_stats
  for delete
  to authenticated
  using (public.is_app_admin());
