insert into public.tv_channel_sources(name,playlist_url,source_key,is_builtin,is_active)
values
 ('Free-TV','https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8','builtin:free-tv',true,false),
 ('IPTV-org','https://iptv-org.github.io/api/streams.json','builtin:iptv-org',true,false),
 ('Famelack','https://raw.githubusercontent.com/famelack/famelack-data/main/tv/categories/all.json','builtin:famelack',true,false),
 ('FreeCastHub','https://raw.githubusercontent.com/freecasthub/public-iptv/main/news.m3u','builtin:freecasthub',true,false),
 ('TVAtlas (المصادر الأصلية)','https://tvatlas.app/','builtin:tvatlas-upstream',true,false)
on conflict do nothing;