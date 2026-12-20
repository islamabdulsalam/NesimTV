-- Separate audio is optional; existing single-link servers remain unchanged.
alter table public.playback_servers add column if not exists audio_url text;
alter table public.playback_servers add constraint sham_playback_audio_http
 check (audio_url is null or (length(audio_url)<=8192 and audio_url ~* '^https?://[^/?#[:space:]@]+([/?#][^[:space:]]*)?$'));

-- Remove channels created by this Xtream source when the last package is
-- deleted. Never delete manually-created or shared channels or manual links.
create or replace function public.sham_delete_xtream_package_channels()
returns trigger language plpgsql security invoker set search_path=public,pg_temp as $$
declare r record;
begin
 if old.content_type<>'channel' or not coalesce(public.is_app_admin(),false) then return old; end if;
 for r in
   select distinct c.id, x.account from public.content_package_items l
   join public.channels c on c.id=l.content_id
   join public.sham_xtream_catalog_refs x on x.kind='channel' and x.local_id=c.id and x.source_owned
   join public.sham_xtream_category_links t on t.package_id=old.id and t.kind='channel' and t.account=x.account
   join public.sham_xtream_accounts a on a.id=x.account and a.owner_id=auth.uid()
   where l.package_id=old.id and l.content_type='channel'
   and coalesce(trim(c.stream_url),'') in ('','https://xtream.invalid/managed')
 loop
   perform 1 from public.channels where id=r.id for update;
   if exists(select 1 from public.content_package_items where content_type='channel' and content_id=r.id and package_id<>old.id)
      or exists(select 1 from public.sham_xtream_catalog_refs where kind='channel' and local_id=r.id and account<>r.account)
      or exists(select 1 from public.playback_servers p where p.channel_id=r.id and
       not exists(select 1 from public.sham_xtream_catalog_refs x where x.account=r.account and x.kind='channel' and x.local_id=r.id and p.source_id='shamx:'||x.account and p.source_key='shamx:'||x.account||':'||x.kind||':'||x.remote_key))
   then continue; end if;
   delete from public.sham_xtream_items where account=r.account and kind='channel' and local_id=r.id;
   delete from public.sham_xtream_catalog_refs where account=r.account and kind='channel' and local_id=r.id;
   delete from public.channels where id=r.id;
 end loop;
 return old;
end $$;
revoke all on function public.sham_delete_xtream_package_channels() from public,anon;
drop trigger if exists sham_delete_xtream_package_channels on public.content_packages;
create trigger sham_delete_xtream_package_channels before delete on public.content_packages
for each row execute function public.sham_delete_xtream_package_channels();
