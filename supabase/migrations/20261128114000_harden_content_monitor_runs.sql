-- Harden the already-applied background monitoring run metadata.
alter table public.tv_channel_sources add column if not exists last_content_hash text;
-- The trigger only edits NEW row fields and does not need elevated privileges.
alter function public.finish_content_monitor_run_when_complete() security invoker;

create index if not exists content_monitor_runs_triggered_by_idx
  on public.content_monitor_runs (triggered_by)
  where triggered_by is not null;

-- Prevent simultaneous manual scans from creating competing run records.
create unique index if not exists content_monitor_runs_single_active_idx
  on public.content_monitor_runs (status)
  where status = 'running';
