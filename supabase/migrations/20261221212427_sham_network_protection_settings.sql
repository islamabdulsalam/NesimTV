insert into public.app_settings(setting_key,setting_value) values('network_protection','{"block_monitor_apps":false,"block_vpn":false,"blocked_packages":["com.guoshi.httpcanary","com.guoshi.httpcanary.premium","com.reqable.android","com.emanuelef.remote_capture","tech.httptoolkit.android.v1","app.greyshirts.sslcapture","jp.co.taosoftware.android.packetcapture","jp.co.taosoftware.android.packetcapturepro","com.minhui.networkcapture"]}'::jsonb) on conflict(setting_key) do nothing;
create table if not exists public.user_network_exceptions (
 user_id uuid primary key references auth.users(id) on delete cascade,
 allow_vpn boolean not null default false,
 allow_monitor_apps boolean not null default false,
 updated_at timestamptz not null default now()
);
alter table public.user_network_exceptions enable row level security;
revoke all on public.user_network_exceptions from public,anon,authenticated;
grant select,insert,update,delete on public.user_network_exceptions to authenticated;
create policy "Users see their own exception; admins see all" on public.user_network_exceptions for select to authenticated using ((select auth.uid())=user_id or (select public.is_app_admin()));
create policy "Admin creates exception" on public.user_network_exceptions for insert to authenticated with check((select public.is_app_admin()));
create policy "Admin updates exception" on public.user_network_exceptions for update to authenticated using((select public.is_app_admin())) with check((select public.is_app_admin()));
create policy "Admin removes exception" on public.user_network_exceptions for delete to authenticated using((select public.is_app_admin()));