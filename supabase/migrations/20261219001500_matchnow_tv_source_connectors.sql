-- Match Now live-TV connector registry.
-- This is metadata only: connectors remain disabled until their request/response
-- adapters have been verified. No existing channel or playback-server rows are changed.

create table if not exists public.tv_source_connectors (
  source_key text primary key,
  source_code text not null unique,
  display_name text not null,
  adapter_key text not null unique,
  is_enabled boolean not null default false,
  last_status text not null default 'not_configured'
    check (last_status in ('not_configured', 'ready', 'running', 'success', 'failed', 'disabled')),
  last_checked_at timestamptz,
  last_error text,
  last_channel_count integer not null default 0 check (last_channel_count >= 0),
  config jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint tv_source_connectors_allowed_source_check
    check (source_key in (
      'os-alostora', 'ys-yassin', 'ed-elahmad', 'gn-genral',
      'dr-drama-live', 'ay-aya', 'bs-albasha', 'fk-fallaka', 'ae-aymane'
    ))
);

insert into public.tv_source_connectors
  (source_key, source_code, display_name, adapter_key, is_enabled, last_status)
values
  ('os-alostora', 'OS', 'الأسطورة تيفي', 'os', false, 'not_configured'),
  ('ys-yassin', 'YS', 'ياسين تيفي', 'ys', false, 'not_configured'),
  ('ed-elahmad', 'ED', 'Elahmad', 'ed', false, 'not_configured'),
  ('gn-genral', 'GN', 'Genral TV', 'gn', false, 'not_configured'),
  ('dr-drama-live', 'DR', 'Drama Live', 'dr', false, 'not_configured'),
  ('ay-aya', 'AY', 'Aya TV', 'ay', false, 'not_configured'),
  ('bs-albasha', 'BS', 'الباشا TV', 'bs', false, 'not_configured'),
  ('fk-fallaka', 'FK', 'فلكة TV', 'fk', false, 'not_configured'),
  ('ae-aymane', 'AE', 'Aymane TV', 'ae', false, 'not_configured')
on conflict (source_key) do update set
  source_code = excluded.source_code,
  display_name = excluded.display_name,
  adapter_key = excluded.adapter_key,
  updated_at = now();

alter table public.tv_source_connectors enable row level security;

grant select, update on public.tv_source_connectors to authenticated;

drop policy if exists "Admins can read TV source connectors" on public.tv_source_connectors;
create policy "Admins can read TV source connectors"
  on public.tv_source_connectors for select to authenticated
  using (public.is_app_admin());

drop policy if exists "Admins can update TV source connectors" on public.tv_source_connectors;
create policy "Admins can update TV source connectors"
  on public.tv_source_connectors for update to authenticated
  using (public.is_app_admin())
  with check (public.is_app_admin());

comment on table public.tv_source_connectors is
  'Registry for the nine approved live-TV app sources. Disabled by default until each adapter is verified.';
comment on column public.tv_source_connectors.config is
  'Per-source adapter configuration; never store plaintext credentials or secrets here.';
