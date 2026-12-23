-- Only transfer equivalent automatically managed packages; never delete a channel or server.
do $merge$
declare r record; src uuid; dst uuid; world uuid; leftover int;
begin
 for r in select * from (values
  ('قنوات تلقائية — beIN SPORTS','BEIN SPORTS'),
  ('قنوات تلقائية — MBC','MBC'),
  ('قنوات تلقائية — أطفال','اطفال'),
  ('قنوات تلقائية — إخبارية','NEWS'),
  ('قنوات تلقائية — دينية','ISLAMIC'),
  ('قنوات تلقائية — وثائقية','DOCUMENTARY'),
  ('قنوات تلقائية — الأردن','Jordan'),
  ('قنوات تلقائية — الإمارات','Al Emirates'),
  ('قنوات تلقائية — البحرين','Al Bahrain'),
  ('قنوات تلقائية — السعودية','Saudi Arabia'),
  ('قنوات تلقائية — العراق','IRAQ'),
  ('قنوات تلقائية — الكويت','AL KUWAIT'),
  ('قنوات تلقائية — سوريا','SYRIA'),
  ('قنوات تلقائية — عُمان','OMAN'),
  ('قنوات تلقائية — فلسطين','Palestine'),
  ('قنوات تلقائية — قطر','Qatar'),
  ('قنوات تلقائية — لبنان','LEBANON'),
  ('قنوات تلقائية — مصر','Egypt'),
  ('قنوات تلقائية — تركيا','قنوات تركية'),
  ('قنوات تلقائية — رياضية','قنوات رياضية عالمية')
 ) v(source_name,target_name)
 loop
  select id into src from public.content_packages where content_type='channel' and tv_source_managed and name=r.source_name;
  select id into dst from public.content_packages where content_type='channel' and name=r.target_name;
  if src is null or dst is null or src=dst then continue; end if;
  if exists(select 1 from public.sham_xtream_category_links where package_id=src) then continue; end if;
  insert into public.content_package_items(package_id,content_type,content_id,sort_order)
   select dst,'channel',i.content_id,0 from public.content_package_items i
   where i.package_id=src and i.content_type='channel'
     and not exists(select 1 from public.content_package_items j where j.package_id=dst and j.content_type='channel' and j.content_id=i.content_id)
   order by i.sort_order,i.id
   on conflict(package_id,content_type,content_id) do nothing;
  delete from public.content_package_items i where i.package_id=src and i.content_type='channel'
    and exists(select 1 from public.content_package_items j where j.package_id=dst and j.content_type='channel' and j.content_id=i.content_id);
  delete from public.content_packages p where p.id=src and p.tv_source_managed and not exists(select 1 from public.content_package_items i where i.package_id=p.id);
 end loop;

 -- The old generic fallback mixed global sports with Arabic channels. Split it without losing any memberships.
 select id into src from public.content_packages where content_type='channel' and tv_source_managed and name='قنوات تلقائية — قنوات عربية متنوعة';
 select id into dst from public.content_packages where content_type='channel' and name='ARABIC CHANNELS';
 select id into world from public.content_packages where content_type='channel' and name='قنوات رياضية عالمية';
 if src is not null and dst is not null and world is not null and not exists(select 1 from public.sham_xtream_category_links where package_id=src) then
  insert into public.content_package_items(package_id,content_type,content_id,sort_order)
   select case when c.category in ('رياضية','beIN SPORTS') then world else dst end,'channel',i.content_id,0
   from public.content_package_items i join public.channels c on c.id=i.content_id
   where i.package_id=src and i.content_type='channel'
     and not exists(select 1 from public.content_package_items j where j.package_id=case when c.category in ('رياضية','beIN SPORTS') then world else dst end and j.content_type='channel' and j.content_id=i.content_id)
   order by i.sort_order,i.id on conflict(package_id,content_type,content_id) do nothing;
  delete from public.content_package_items i using public.channels c where i.package_id=src and i.content_type='channel' and i.content_id=c.id
   and exists(select 1 from public.content_package_items j where j.package_id=case when c.category in ('رياضية','beIN SPORTS') then world else dst end and j.content_type='channel' and j.content_id=i.content_id);
  delete from public.content_packages p where p.id=src and p.tv_source_managed and not exists(select 1 from public.content_package_items i where i.package_id=p.id);
 end if;
end $merge$;