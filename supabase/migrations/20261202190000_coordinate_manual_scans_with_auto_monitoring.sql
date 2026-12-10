-- Coordinate manual category scans with automatic movie/series monitoring.
create table if not exists public.content_scan_control (
  id boolean primary key default true check (id = true),
  scan_active boolean not null default false,
  lease_expires_at timestamptz,
  updated_at timestamptz not null default now()
);

insert into public.content_scan_control (id, scan_active)
values (true, false)
on conflict (id) do nothing;

alter table public.content_scan_control enable row level security;
grant select, insert, update on public.content_scan_control to authenticated;

drop policy if exists "Admins can manage content scan control" on public.content_scan_control;
create policy "Admins can manage content scan control"
  on public.content_scan_control
  for all to authenticated
  using (public.is_app_admin())
  with check (public.is_app_admin());

-- The app renews this lease during long scans. Expiry prevents a crashed
-- client from pausing automatic monitoring indefinitely.
