create or replace function public.sham_latest_catalogue(p_content_type text, p_limit integer default 10, p_anime_only boolean default false)
returns jsonb language sql stable security invoker set search_path='' as $$
with all_records as materialized (
  select s.id,to_jsonb(s) as record,greatest(s.created_at,s.last_episode_at,'1970-01-01'::timestamptz) as display_date
  from public.series s where p_content_type='series' and s.is_published is true
  union all
  select m.id,to_jsonb(m),greatest(m.created_at,'1970-01-01'::timestamptz)
  from public.movies m where p_content_type='movie' and m.is_published is true
), candidates as materialized (
  select r.id,r.display_date from all_records r
  where not coalesce(p_anime_only,false) or exists (
    select 1 from public.content_package_items l join public.content_packages p on p.id=l.package_id
    where l.content_id=r.id and l.content_type=p_content_type
    and (translate(lower(p.name),'أإآ','ااا') like '%انمي%' or lower(p.name) like '%anime%')
  )
), group_defs as materialized (
  select g.value as meta,g.ordinality as gid from public.app_settings a
  cross join lateral jsonb_array_elements(case when jsonb_typeof(a.setting_value->'groups')='array' then a.setting_value->'groups' else '[]'::jsonb end) with ordinality g(value,ordinality)
  where a.setting_key='similar_content_groups' and g.value->>'content_type'=p_content_type
), members as materialized (
  select g.gid,m.ordinality as pos,m.value as meta,r.id,c.display_date,
    case when (m.value->>'order') ~ '^[0-9]{1,9}$' then (m.value->>'order')::integer else m.ordinality::integer end as member_order
  from group_defs g
  cross join lateral jsonb_array_elements(case when jsonb_typeof(g.meta->'members')='array' then g.meta->'members' else '[]'::jsonb end) with ordinality m(value,ordinality)
  left join all_records r on r.id::text=m.value->>'id'
  left join candidates c on c.id=r.id
), valid_groups as materialized (
  select gid,max(display_date) display_date from members group by gid
  having count(*)>=2 and count(*)=count(distinct id) and max(display_date) is not null
), chosen_groups as materialized (
  select v.* from valid_groups v where not exists (
    select 1 from members m join members prev on prev.id=m.id and prev.gid<v.gid
    join valid_groups pv on pv.gid=prev.gid where m.gid=v.gid
  )
), cards as (
  select c.id as card_id,null::bigint as gid,c.display_date from candidates c
  where not exists (select 1 from members m join chosen_groups g on g.gid=m.gid where m.id=c.id)
  union all
  select pick.id,g.gid,g.display_date from chosen_groups g join group_defs d on d.gid=g.gid
  cross join lateral (select m.id from members m where m.gid=g.gid order by (m.id::text=coalesce(d.meta->>'primary_id','')) desc,m.member_order,m.pos limit 1) pick
), page as materialized (
  select * from cards order by display_date desc,card_id limit least(greatest(coalesce(p_limit,10),1),50)
), items as (
  select p.*,r.record||jsonb_build_object('_catalogue_updated_at',p.display_date,'_isSeries',p_content_type='series') ||
    case when p.gid is null then '{}'::jsonb else jsonb_build_object(
      'title',coalesce(nullif(d.meta->>'title',''),r.record->>'title'),
      'poster_url',coalesce(nullif(d.meta->>'poster_url',''),r.record->>'poster_url'),
      '_isSimilarGroup',true,'_similarGroupType',p_content_type,
      '_similarGroupMembers',(select jsonb_agg(ms.record||jsonb_build_object('_groupOrder',m.member_order,'_groupLabel',coalesce(nullif(m.meta->>'label',''),case when p_content_type='series' then 'الموسم ' else 'الجزء ' end||m.pos::text)) order by m.member_order,m.pos)
        from members m join all_records ms on ms.id=m.id where m.gid=p.gid)
    ) end as card
  from page p join all_records r on r.id=p.card_id left join group_defs d on d.gid=p.gid
)
select coalesce(jsonb_agg(card order by display_date desc,card_id),'[]'::jsonb) from items;
$$;
revoke all on function public.sham_latest_catalogue(text,integer,boolean) from public;
grant execute on function public.sham_latest_catalogue(text,integer,boolean) to anon,authenticated;
