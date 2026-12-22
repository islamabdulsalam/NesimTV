create or replace function public.sham_admin_series_search(p_query text default '', p_offset integer default 0, p_limit integer default 100)
returns setof public.series language sql stable security invoker set search_path='' as $$
  with q as (select public.sham_normalize_admin_search(left(coalesce(p_query,''),250)) as term)
  select m.* from public.series m cross join q
  where public.is_app_admin() and (q.term='' or strpos(public.sham_normalize_admin_search(m.title),q.term)>0
    or strpos(public.sham_normalize_admin_search(m.category),q.term)>0
    or strpos(coalesce(m.tmdb_id::text,''),q.term)>0 or strpos(coalesce(m.release_year::text,''),q.term)>0)
  order by m.created_at desc nulls last,m.id
  offset greatest(coalesce(p_offset,0),0)
  limit least(greatest(coalesce(p_limit,100),1),101)
$$;
create or replace function public.sham_admin_channel_search(p_query text default '', p_offset integer default 0, p_limit integer default 100)
returns setof public.channels language sql stable security invoker set search_path='' as $$
  with q as (select public.sham_normalize_admin_search(left(coalesce(p_query,''),250)) as term)
  select m.* from public.channels m cross join q
  where public.is_app_admin() and (q.term='' or strpos(public.sham_normalize_admin_search(m.name),q.term)>0
    or strpos(public.sham_normalize_admin_search(m.name_en),q.term)>0
    or strpos(public.sham_normalize_admin_search(m.category),q.term)>0
    or strpos(lower(coalesce(m.stream_url,'')),lower(btrim(coalesce(p_query,''))))>0)
  order by m.created_at desc nulls last,m.id
  offset greatest(coalesce(p_offset,0),0)
  limit least(greatest(coalesce(p_limit,100),1),101)
$$;
revoke execute on function public.sham_admin_series_search(text,integer,integer) from public,anon;
revoke execute on function public.sham_admin_channel_search(text,integer,integer) from public,anon;
grant execute on function public.sham_admin_series_search(text,integer,integer) to authenticated,service_role;
grant execute on function public.sham_admin_channel_search(text,integer,integer) to authenticated,service_role;
