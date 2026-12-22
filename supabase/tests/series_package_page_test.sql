-- Isolated CI fixture only.
alter table public.series add column if not exists created_at timestamptz default now(),
  add column if not exists last_episode_at timestamptz;
create table if not exists public.app_settings(setting_key text primary key,setting_value jsonb);
grant select on public.series,public.content_packages,public.content_package_items,public.app_settings to anon;
insert into public.content_packages(id,name,content_type) values (md5('page-fixture')::uuid,'Pagination fixture','series');
insert into public.series(id,title,is_published,created_at,last_episode_at)
select md5('page-series-'||n)::uuid,'Series '||n,true,'2026-01-01'::timestamptz+n*interval '1 day',case when n=1 then '2026-12-01'::timestamptz end from generate_series(1,111) n;
insert into public.content_package_items(package_id,content_type,content_id)
select md5('page-fixture')::uuid,'series',md5('page-series-'||n)::uuid from generate_series(1,110) n;
insert into public.app_settings values ('similar_content_groups',jsonb_build_object('groups',jsonb_build_array(jsonb_build_object(
'content_type','series','primary_id',md5('page-series-111'),'title','Merged fixture',
'members',jsonb_build_array(
 jsonb_build_object('id',md5('page-series-1')::uuid,'order',1,'label','Season 1'),
 jsonb_build_object('id',md5('page-series-2')::uuid,'order',2,'label','Season 2'),
 jsonb_build_object('id',md5('page-series-111')::uuid,'order',3,'label','Season 3')
)))));
-- Match the exact ID format of the production setting.
update public.app_settings set setting_value=jsonb_set(setting_value,'{groups,0,primary_id}',to_jsonb(md5('page-series-111')::uuid));
\ir ../migrations/20261222050325_sham_series_package_page.sql
set role anon;
do $test$
declare a jsonb; b jsonb; c jsonb; first_card jsonb;
begin
 a:=public.sham_series_package_page(md5('page-fixture')::uuid,0,50);
 b:=public.sham_series_package_page(md5('page-fixture')::uuid,50,50);
 c:=public.sham_series_package_page(md5('page-fixture')::uuid,100,50);
 if jsonb_array_length(a->'items')<>50 or jsonb_array_length(b->'items')<>50 or jsonb_array_length(c->'items')<>9 then raise exception 'Invalid page sizes'; end if;
 if a->>'has_more'<>'true' or b->>'has_more'<>'true' or c->>'has_more'<>'false' then raise exception 'Invalid next page flag'; end if;
 if (select count(distinct x->>'id') from jsonb_array_elements((a->'items')||(b->'items')||(c->'items')) x)<>109 then raise exception 'Duplicate page items'; end if;
 first_card:=a->'items'->0;
 if first_card->>'title'<>'Merged fixture' or first_card->>'id'<>md5('page-series-111')::uuid::text or jsonb_array_length(first_card->'_similarGroupMembers')<>3 then raise exception 'Group or latest episode ordering lost'; end if;
 if first_card->'_similarGroupMembers'->0->>'_groupLabel'<>'Season 1' then raise exception 'Season ordering lost'; end if;
end $test$;
reset role;
