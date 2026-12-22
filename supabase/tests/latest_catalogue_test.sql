-- CI only, run after series_package_page_test.sql.
alter table public.movies add column if not exists created_at timestamptz default now();
grant select on public.movies to anon;
\ir ../migrations/20261222071758_sham_latest_catalogue.sql
update public.series set last_episode_at='2040-01-01' where id=md5('page-series-1')::uuid;
update public.content_packages set name='انمي pagination fixture' where id=md5('page-fixture')::uuid;
insert into public.movies(id,title,is_published,created_at) values (md5('latest-movie-test')::uuid,'Latest fixture movie',true,'2040-01-01');
set role anon;
do $test$
declare s jsonb; a jsonb; m jsonb;
begin
 s:=public.sham_latest_catalogue('series',10,false);
 a:=public.sham_latest_catalogue('series',10,true);
 m:=public.sham_latest_catalogue('movie',10,false);
 if jsonb_array_length(s)<>10 or jsonb_array_length(a)<>10 then raise exception 'Latest series limit failed'; end if;
 if s->0->>'title'<>'Merged fixture' or a->0->>'title'<>'Merged fixture' then raise exception 'Latest group ordering failed'; end if;
 if jsonb_array_length(s->0->'_similarGroupMembers')<>3 then raise exception 'Merged seasons lost'; end if;
 if (select count(distinct e->>'id') from jsonb_array_elements(s) e)<>10 then raise exception 'Duplicate latest series'; end if;
 if m->0->>'id'<>md5('latest-movie-test')::uuid::text then raise exception 'Latest movie ordering failed'; end if;
end $test$;
reset role;
