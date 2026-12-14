-- Keep series ordered by the newest of its creation date and latest episode addition.
alter table public.series
  add column if not exists last_episode_at timestamptz;

-- Backfill the latest known episode timestamp for existing series.
update public.series s
set last_episode_at = latest.created_at
from (
  select se.series_id, max(e.created_at) as created_at
  from public.seasons se
  join public.episodes e on e.season_id = se.id
  group by se.series_id
) latest
where latest.series_id = s.id
  and (s.last_episode_at is null or latest.created_at > s.last_episode_at);

create or replace function public.bump_series_last_episode_at()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.series s
  set last_episode_at = greatest(
    coalesce(s.last_episode_at, 'epoch'::timestamptz),
    coalesce(new.created_at, now())
  )
  from public.seasons se
  where se.id = new.season_id
    and s.id = se.series_id;
  return new;
end;
$$;

drop trigger if exists episodes_bump_series_last_episode_at on public.episodes;
create trigger episodes_bump_series_last_episode_at
after insert on public.episodes
for each row execute function public.bump_series_last_episode_at();

create index if not exists idx_series_last_episode_at
  on public.series (last_episode_at desc);
