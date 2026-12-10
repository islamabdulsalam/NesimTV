-- Background monitoring runs and per-source status.
alter table public.movie_source_monitors
  add column if not exists last_status text not null default 'pending',
  add column if not exists last_run_id uuid not null default '00000000-0000-0000-0000-000000000000',
  add column if not exists last_started_at timestamptz,
  add column if not exists last_finished_at timestamptz;

alter table public.series_source_monitors
  add column if not exists last_status text not null default 'pending',
  add column if not exists last_run_id uuid not null default '00000000-0000-0000-0000-000000000000',
  add column if not exists last_started_at timestamptz,
  add column if not exists last_finished_at timestamptz;

alter table public.series_section_monitors
  add column if not exists last_status text not null default 'pending',
  add column if not exists last_run_id uuid not null default '00000000-0000-0000-0000-000000000000',
  add column if not exists last_started_at timestamptz,
  add column if not exists last_finished_at timestamptz;

alter table public.tv_channel_sources
  add column if not exists last_status text not null default 'pending',
  add column if not exists last_content_hash text,
  add column if not exists last_run_id uuid not null default '00000000-0000-0000-0000-000000000000',
  add column if not exists last_started_at timestamptz,
  add column if not exists last_finished_at timestamptz;

create index if not exists movie_source_monitors_last_run_idx
  on public.movie_source_monitors (is_active, last_run_id, last_checked_at);
create index if not exists series_source_monitors_last_run_idx
  on public.series_source_monitors (is_active, last_run_id, last_checked_at);
create index if not exists series_section_monitors_last_run_idx
  on public.series_section_monitors (is_active, last_run_id, last_checked_at);
create index if not exists tv_channel_sources_active_idx
  on public.tv_channel_sources (is_active, last_checked_at);

-- Existing active sources should follow the requested 15-minute default.
update public.movie_source_monitors set check_interval_minutes = 15 where is_active = true;
update public.series_source_monitors set check_interval_minutes = 15 where is_active = true;
update public.series_section_monitors set check_interval_minutes = 15 where is_active = true;

create table if not exists public.content_monitor_runs (
  id uuid primary key default gen_random_uuid(),
  triggered_by uuid references auth.users(id) on delete set null,
  status text not null default 'running'
    check (status in ('running','completed','partial','failed')),
  movies_done boolean not null default false,
  series_done boolean not null default false,
  channels_done boolean not null default false,
  movies_error text,
  series_error text,
  channels_error text,
  summary jsonb not null default '{}'::jsonb,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists content_monitor_runs_created_idx
  on public.content_monitor_runs (created_at desc);
create index if not exists content_monitor_runs_triggered_by_idx
  on public.content_monitor_runs (triggered_by) where triggered_by is not null;
create unique index if not exists content_monitor_runs_single_active_idx
  on public.content_monitor_runs (status) where status = 'running';

alter table public.content_monitor_runs enable row level security;
grant select on public.content_monitor_runs to authenticated;
drop policy if exists "Admins can view content monitor runs" on public.content_monitor_runs;
create policy "Admins can view content monitor runs"
  on public.content_monitor_runs
  for select to authenticated
  using (public.is_app_admin());

-- Run bounded batches every two minutes; each source still respects its own 15-minute interval.
do $do$
declare
  scheduled_job record;
begin
  for scheduled_job in
    select jobid, jobname
    from cron.job
    where jobname in (
      'shamflix-series-auto-monitor',
      'shamflix-movie-auto-monitor',
      'shamflix-tv-channels-sync'
    )
  loop
    if scheduled_job.jobname = 'shamflix-tv-channels-sync' then
      perform cron.alter_job(scheduled_job.jobid, schedule := '*/15 * * * *');
    else
      perform cron.alter_job(scheduled_job.jobid, schedule := '*/2 * * * *');
    end if;
  end loop;
end $do$;

create or replace function public.finish_content_monitor_run_when_complete()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if new.movies_done and new.series_done and new.channels_done then
    new.status := case
      when new.movies_error is not null or new.series_error is not null or new.channels_error is not null
        then 'partial'
      else 'completed'
    end;
    new.finished_at := coalesce(new.finished_at, now());
  end if;
  return new;
end;
$$;

drop trigger if exists content_monitor_run_terminal_state on public.content_monitor_runs;
create trigger content_monitor_run_terminal_state
before update on public.content_monitor_runs
for each row execute function public.finish_content_monitor_run_when_complete();
