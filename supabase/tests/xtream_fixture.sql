-- Isolated test database only; never run on the production project.
create role anon;
create role authenticated;
create schema auth;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
create function public.is_app_admin() returns boolean language sql stable as $$ select auth.uid() is not null $$;
grant usage on schema auth,public to authenticated,anon;
grant execute on function auth.uid(),public.is_app_admin() to authenticated,anon;

create table public.content_packages(id uuid primary key default gen_random_uuid(),name text not null,
 content_type text not null,sort_order int not null default 0,unique(content_type,name));
create table public.content_package_items(id uuid primary key default gen_random_uuid(),
 package_id uuid not null references content_packages(id) on delete cascade,content_type text not null,
 content_id uuid not null,sort_order int default 0,unique(package_id,content_type,content_id));
create table public.movies(id uuid primary key default gen_random_uuid(),title text not null,poster_url text,
 release_year int,stream_url text,is_published boolean default false,source_monitor_enabled boolean default false);
create table public.channels(id uuid primary key default gen_random_uuid(),name text not null,logo_url text,
 stream_url text,is_published boolean default false);
create table public.series(id uuid primary key default gen_random_uuid(),title text not null,poster_url text,
 release_year int,is_published boolean default false,source_monitor_enabled boolean default false);
create table public.seasons(id uuid primary key default gen_random_uuid(),series_id uuid not null references series(id) on delete cascade,
 season_number int not null,name text,display_season_number int,unique(series_id,season_number));
create table public.episodes(id uuid primary key default gen_random_uuid(),season_id uuid not null references seasons(id) on delete cascade,
 episode_number int not null,title text not null,stream_url text,is_published boolean default false,
 source_monitor_enabled boolean default false,unique(season_id,episode_number));
create table public.playback_servers(id uuid primary key default gen_random_uuid(),movie_id uuid references movies(id) on delete cascade,
 channel_id uuid references channels(id) on delete cascade,episode_id uuid references episodes(id) on delete cascade,
 source_id text,source_key text unique,server_name text not null,sort_order int not null,stream_url text not null,
 is_active boolean not null default true,check(num_nonnulls(movie_id,channel_id,episode_id)=1));
create table public.sham_xtream_accounts(id uuid primary key,owner_id uuid not null,name text not null,base_url text,login text,passcode text,active boolean default true);
create table public.sham_xtream_items(account uuid not null references sham_xtream_accounts(id) on delete cascade,
 kind text not null,remote_key text not null,local_id uuid not null,managed boolean not null,primary key(account,kind,remote_key));

grant select,insert,update,delete on all tables in schema public to authenticated;
-- Model the production legacy grant, missing DELETE until the follow-up migration.
revoke delete on public.sham_xtream_items from authenticated;
alter table sham_xtream_accounts enable row level security;
create policy xtream_admin_own on sham_xtream_accounts for all to authenticated
using(owner_id=auth.uid() and is_app_admin()) with check(owner_id=auth.uid() and is_app_admin());
alter table sham_xtream_items enable row level security;
create policy own_xitems on sham_xtream_items for all to authenticated
using(exists(select 1 from sham_xtream_accounts a where a.id=account))
with check(exists(select 1 from sham_xtream_accounts a where a.id=account));
