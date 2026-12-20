-- Disposable database only. Test source-exclusive vs shared and manual channels.
set role authenticated;
set request.jwt.claim.sub='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
do $$
declare a uuid:='33333333-3333-4333-8333-333333333333'; pkg uuid; other uuid; sole uuid; shared uuid; manual uuid; ord integer; old_max integer;
begin
 insert into sham_xtream_accounts(id,owner_id,name,base_url,login,passcode,active) values(a,auth.uid(),'Test source','https://example.org','demo','demo',true);
 select coalesce(max(sort_order),0) into old_max from content_packages where content_type='channel';
 pkg:=sham_xtream_package_v2(a,'channel','11','A test source package');
 if (select sort_order from content_packages where id=pkg)<>old_max+1 then raise exception 'append failed'; end if;
 insert into content_packages(name,content_type,sort_order) values('Another test package','channel',1) returning id,sort_order into other,ord;
 if ord<>old_max+2 then raise exception 'manual append failed'; end if;
 sole:=(sham_import_item_v2(a,'channel','451','Source only',pkg)->>'id')::uuid;
 shared:=(sham_import_item_v2(a,'channel','452','Shared',pkg)->>'id')::uuid;
 insert into content_package_items(package_id,content_type,content_id) values(other,'channel',shared);
 insert into channels(name,stream_url,is_published) values('Manual','https://example.org/1.ts',true) returning id into manual;
 perform sham_import_item_v2(a,'channel','453','Manual',pkg,target_id=>manual);
 update playback_servers set audio_url='https://example.org/audio.m3u8' where channel_id=sole;
 delete from content_packages where id=pkg;
 if exists(select 1 from channels where id=sole) or exists(select 1 from playback_servers where channel_id=sole) or exists(select 1 from sham_xtream_items where local_id=sole) then raise exception 'source only not removed'; end if;
 if not exists(select 1 from channels where id=shared) or not exists(select 1 from channels where id=manual) then raise exception 'shared or manual channel deleted'; end if;
end $$;
reset role;
