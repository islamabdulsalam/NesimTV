create or replace function public.sham_series_package_page(p_package_id uuid, p_offset integer default 0, p_limit integer default 50)
returns jsonb
language sql stable security invoker
set search_path = ''
as $$
with package_series as materialized (
  select s.id, greatest(s.created_at, s.last_episode_at, '1970-01-01'::timestamptz) as display_date
  from public.series s
  where s.is_published is true and exists (
    select 1 from public.content_package_items l
    where l.package_id=p_package_id and l.content_type='series' and l.content_id=s.id
  )
), group_defs as (
  select g.value as meta, g.ordinality as gid
  from public.app_settings a
  cross join lateral jsonb_array_elements(case when jsonb_typeof(a.setting_value->'groups')='array' then a.setting_value->'groups' else '[]'::jsonb end)
    with ordinality g(value,ordinality)
  where a.setting_key='similar_content_groups' and g.value->>'content_type'='series'
), members as materialized (
  select g.gid, m.ordinality as pos, m.value as meta, s.id, p.display_date,
    case when (m.value->>'order') ~ '^[0-9]{1,9}$' then (m.value->>'order')::integer else 0 end as member_order
  from group_defs g
  cross join lateral jsonb_array_elements(case when jsonb_typeof(g.meta->'members')='array' then g.meta->'members' else '[]'::jsonb end)
    with ordinality m(value,ordinality)
  left join public.series s on s.id::text=m.value->>'id' and s.is_published is true
  left join package_series p on p.id=s.id
), valid_groups as materialized (
  select gid, max(display_date) as display_date
  from members
  group by gid
  having count(*)>=2 and count(*)=count(distinct id) and max(display_date) is not null
), chosen_groups as materialized (
  -- Reject ambiguous overlapping groups rather than hiding any unrepresented series.
  select v.* from valid_groups v
  where not exists (
    select 1 from members m join members prev on prev.id=m.id and prev.gid<v.gid
    join valid_groups pv on pv.gid=prev.gid
    where m.gid=v.gid
  )
), cards as (
  select p.id as card_id, null::bigint as gid, p.display_date
  from package_series p
  where not exists (select 1 from members m join chosen_groups g on g.gid=m.gid where m.id=p.id)
  union all
  select pick.id, g.gid, g.display_date
  from chosen_groups g
  join group_defs d on d.gid=g.gid
  cross join lateral (
    select m.id from members m where m.gid=g.gid
    order by (m.id::text=coalesce(d.meta->>'primary_id','')) desc, m.member_order, m.pos limit 1
  ) pick
), page as materialized (
  select * from cards order by display_date desc, card_id
  offset greatest(coalesce(p_offset,0),0) limit least(greatest(coalesce(p_limit,50),1),100)+1
), page_cards as (
  select p.*, to_jsonb(s) ||
    case when p.gid is null then '{}'::jsonb else
      jsonb_build_object(
        'title',coalesce(nullif(d.meta->>'title',''),s.title),
        'poster_url',coalesce(nullif(d.meta->>'poster_url',''),s.poster_url),
        '_isSimilarGroup',true,'_similarGroupType','series','_isSeries',true,
        '_similarGroupMembers',(select jsonb_agg(to_jsonb(ms)||jsonb_build_object(
            '_groupOrder', m.member_order,
            '_groupLabel',coalesce(nullif(m.meta->>'label',''),'الموسم '||m.pos::text)
          ) order by m.member_order,m.pos)
          from members m join public.series ms on ms.id=m.id where m.gid=p.gid)
      )
    end as card
  from page p join public.series s on s.id=p.card_id
  left join group_defs d on d.gid=p.gid
  order by p.display_date desc,p.card_id
  limit least(greatest(coalesce(p_limit,50),1),100)
)
select jsonb_build_object(
  'items',coalesce((select jsonb_agg(card order by display_date desc,card_id) from page_cards),'[]'::jsonb),
  'has_more',(select count(*) from page)>least(greatest(coalesce(p_limit,50),1),100)
);
$$;
revoke all on function public.sham_series_package_page(uuid,integer,integer) from public;
grant execute on function public.sham_series_package_page(uuid,integer,integer) to anon,authenticated;
