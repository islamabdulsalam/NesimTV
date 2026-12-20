-- Disposable PostgreSQL fixture. All values are fictitious.
set role authenticated;
set request.jwt.claim.sub='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
do $$ declare a uuid:=gen_random_uuid(); pkg uuid; first_id uuid; second_id uuid;
begin
 insert into public.sham_xtream_accounts(id,owner_id,name,base_url,login,passcode,active) values(a,auth.uid(),'Direct test','http://provider.example.org:8080','demo','demo',true);
 pkg:=public.sham_xtream_package_v2(a,'channel','716','Direct test');
 first_id:=(public.sham_import_item_v2(a,'channel','199','Test direct',pkg,ext=>'ts',direct_url=>'http://cdn.example.org:8888/live/stream.ts?token=a%2Fb')->>'id')::uuid;
 second_id:=(public.sham_import_item_v2(a,'channel','200','Test fallback',pkg,ext=>'ts')->>'id')::uuid;
 if (select stream_url from public.playback_servers where channel_id=first_id) is distinct from 'http://cdn.example.org:8888/live/stream.ts?token=a%2Fb' then raise exception 'direct URL changed'; end if;
 if (select stream_url from public.playback_servers where channel_id=second_id) is distinct from 'http://provider.example.org:8080/live/demo/demo/200.ts' then raise exception 'fallback URL changed'; end if;
 delete from public.content_packages where id=pkg;
 if exists(select 1 from public.channels where id in (first_id,second_id)) then raise exception 'cleanup failed'; end if;
end $$;
reset role;
