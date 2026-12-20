-- Executed against the disposable PostgreSQL fixture, after applying pending SQL.
set role authenticated;
set request.jwt.claim.sub='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
do $$
declare a uuid:='11111111-1111-4111-8111-111111111111'; b uuid:='22222222-2222-4222-8222-222222222222';
 owner uuid:=auth.uid(); pkg uuid; chpkg uuid; spkg uuid; same uuid; manual_movie uuid; native_channel uuid;
 manual_series uuid; native_season uuid; manual_ep uuid; new_ep uuid; new_movie uuid; cross_movie uuid;
 result jsonb; old_count int; native_server uuid;
begin
 insert into sham_xtream_accounts(id,owner_id,name,base_url,login,passcode,active)
 values(a,owner,'A','http://provider.example.com:8080','user','pass',true),
       (b,owner,'B','http://provider2.example.com:8080','user','pass',true);
 pkg:=sham_xtream_package_v2(a,'movie','12','Original movies');
 update content_packages set name='Renamed manually' where id=pkg;
 same:=sham_xtream_package_v2(a,'movie','12','Original movies');
 if same<>pkg or (select name from content_packages where id=pkg)<>'Renamed manually' then raise exception 'package rename lost'; end if;
 chpkg:=sham_xtream_package_v2(a,'channel','7','Live original');
 spkg:=sham_xtream_package_v2(a,'series','42','Series original');
 insert into movies(title,poster_url,release_year,stream_url,is_published) values('Manual movie','poster',2022,'https://independent.example.com/movie.mp4',true) returning id into manual_movie;
 insert into playback_servers(movie_id,server_name,sort_order,stream_url) values(manual_movie,'manual S1',1,'https://independent.example.com/movie.mp4') returning id into native_server;
 insert into channels(name,stream_url,is_published) values('Manual channel','https://independent.example.com/live.ts',true) returning id into native_channel;
 insert into series(title,is_published) values('Manual series',true) returning id into manual_series;
 insert into seasons(series_id,season_number,name) values(manual_series,3,'Season 3') returning id into native_season;
 insert into episodes(season_id,episode_number,title,stream_url,is_published) values(native_season,1,'Existing episode','https://independent.example.com/e1.mp4',true) returning id into manual_ep;
 result:=sham_import_item_v2(a,'movie','55','Manual movie',pkg,target_id=>manual_movie,ext=>'mkv',direct_url=>'http://provider.example.com:8080/movie/user/pass/55.mkv',item_year=>2022);
 if (result->>'id')::uuid<>manual_movie or (result->>'created')::boolean then raise exception 'duplicate movie'; end if;
 perform sham_import_item_v2(a,'movie','55','Manual movie',pkg,target_id=>manual_movie,ext=>'mkv',direct_url=>'http://provider.example.com:8080/movie/user/pass/55.mkv');
 if (select count(*) from movies where title='Manual movie')<>1 or (select count(*) from playback_servers where movie_id=manual_movie)<>2 then raise exception 'duplicate server or movie'; end if;
 if (select stream_url from playback_servers where id=native_server)<>'https://independent.example.com/movie.mp4' then raise exception 'native server overwritten'; end if;
 if (select server_name from playback_servers where source_key='shamx:'||a||':movie:55')<>'S2' then raise exception 'server not appended'; end if;
 if (select upstream_url from sham_xtream_items where account=a and remote_key='55')<>'http://provider.example.com:8080/movie/user/pass/55.mkv' then raise exception 'source URL rewritten'; end if;
 if exists(select 1 from playback_servers where stream_url like '%/user/pass/%') then raise exception 'credentials leaked'; end if;
 perform sham_import_item_v2(a,'channel','88','Manual channel',chpkg,target_id=>native_channel,ext=>'m3u8');
 -- A legacy source points to a deleted series. Reimport must remove the stale mapping then relink.
 insert into sham_xtream_items(account,kind,remote_key,local_id,managed) values(a,'series','99','00000000-0000-4000-8000-000000000099',true);
 insert into sham_xtream_catalog_refs(account,kind,remote_key,local_id,source_owned) values(a,'series','99','00000000-0000-4000-8000-000000000099',true);
 result:=sham_import_item_v2(a,'series','99','Manual series',spkg,target_id=>manual_series);
 if (result->>'id')::uuid<>manual_series or (result->>'source_owned')::boolean then raise exception 'stale reference not safely relinked'; end if;
 result:=sham_import_item_v2(a,'episode','101','Existing episode',spkg,parent_id=>manual_series,sn=>3,en=>1,target_season=>native_season);
 if (result->>'id')::uuid<>manual_ep then raise exception 'episode not linked'; end if;
 result:=sham_import_item_v2(a,'episode','102','New episode',spkg,parent_id=>manual_series,sn=>3,en=>2,target_season=>native_season);
 new_ep:=(result->>'id')::uuid;
 result:=sham_import_item_v2(a,'movie','56','Source only',pkg);
 new_movie:=(result->>'id')::uuid;
 result:=sham_import_item_v2(a,'movie','57','Shared movie',pkg);
 cross_movie:=(result->>'id')::uuid;
 same:=sham_xtream_package_v2(b,'movie','4','Other provider');
 perform sham_import_item_v2(b,'movie','58','Shared movie',same,target_id=>cross_movie);
 result:=sham_xtream_state_v2(a,false,false);
 if exists(select 1 from sham_xtream_items where account=a) or exists(select 1 from playback_servers where source_id='shamx:'||a) then raise exception 'stopped source remains'; end if;
 if exists(select 1 from movies where id=new_movie) or exists(select 1 from episodes where id=new_ep) then raise exception 'draft remained instead of deleting'; end if;
 if not exists(select 1 from movies where id=manual_movie and poster_url='poster' and is_published) or
    not exists(select 1 from channels where id=native_channel and is_published) or
    not exists(select 1 from series where id=manual_series and is_published) or
    not exists(select 1 from episodes where id=manual_ep and is_published) or
    not exists(select 1 from playback_servers where id=native_server) then raise exception 'manual data lost'; end if;
 if not exists(select 1 from movies where id=cross_movie and is_published) then raise exception 'other source data lost'; end if;
 if not exists(select 1 from content_packages where id=pkg and name='Renamed manually') then raise exception 'package deleted'; end if;
 if not exists(select 1 from content_package_items where package_id=pkg and content_id=manual_movie) then raise exception 'manual package link removed'; end if;
 perform sham_xtream_state_v2(a,true,false);
 if sham_xtream_package_v2(a,'movie','12','Original movies')<>pkg then raise exception 'package changed on restart'; end if;
 perform sham_xtream_state_v2(a,false,true);
 if exists(select 1 from sham_xtream_accounts where id=a) or not exists(select 1 from content_packages where id=pkg) then raise exception 'account cleanup wrong'; end if;
 perform sham_xtream_state_v2(b,false,false);
 if exists(select 1 from movies where id=cross_movie) then raise exception 'last source did not delete source-only content'; end if;
end $$;
reset role;
do $$ begin
 if not has_table_privilege('authenticated','sham_xtream_items','delete') or has_table_privilege('anon','sham_xtream_items','delete') then raise exception 'mapping grant incorrect'; end if;
 if has_table_privilege('anon','sham_xtream_items','select') or has_table_privilege('anon','sham_xtream_catalog_refs','select')
 then raise exception 'public credentials or reference metadata exposed'; end if;
 if has_function_privilege('anon','public.sham_import_item_v2(uuid,text,text,text,uuid,uuid,int,int,text,text,uuid,uuid,text,int)','execute')
 then raise exception 'anonymous import allowed'; end if;
end $$;
