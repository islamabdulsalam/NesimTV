create or replace function public.sham_normalize_admin_search(value text)
returns text language sql immutable security invoker set search_path='' as $$
  select btrim(regexp_replace(
    translate(regexp_replace(lower(coalesce(value,'')), '[ً-ٰٟـؐ-ؚۖ-ۭ​‌‍‎‏]', '', 'g'),
      'أإآٱىةکی', 'اااايهكي'),
    '[[:space:][:punct:]،؛؟«»]+', ' ', 'g'));
$$;

create or replace function public.sham_admin_movie_search(p_query text default '', p_offset integer default 0, p_limit integer default 100)
returns setof public.movies language sql stable security invoker set search_path='' as $$
  with q as (select public.sham_normalize_admin_search(left(coalesce(p_query,''),250)) as term)
  select m.* from public.movies m cross join q
  where public.is_app_admin() and (
    q.term='' or strpos(public.sham_normalize_admin_search(m.title),q.term)>0
    or strpos(public.sham_normalize_admin_search(m.category),q.term)>0
    or strpos(coalesce(m.tmdb_id::text,''),q.term)>0
    or strpos(coalesce(m.release_year::text,''),q.term)>0
  )
  order by m.created_at desc nulls last,m.id
  offset greatest(coalesce(p_offset,0),0)
  limit least(greatest(coalesce(p_limit,100),1),101)
$$;
revoke execute on function public.sham_admin_movie_search(text,integer,integer) from public, anon;
grant execute on function public.sham_admin_movie_search(text,integer,integer) to authenticated,service_role;
revoke execute on function public.sham_normalize_admin_search(text) from public, anon;
grant execute on function public.sham_normalize_admin_search(text) to authenticated, service_role;
