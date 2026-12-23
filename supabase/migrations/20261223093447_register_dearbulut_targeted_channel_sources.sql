insert into public.tv_channel_sources(name,playlist_url,source_key,is_builtin,is_active) values
('Nexus — قنوات عربية','https://dearbulut.github.io/iptv/playlists/language/ara.m3u','builtin:dearbulut:ara',true,false),
('Nexus — قنوات تركية','https://dearbulut.github.io/iptv/playlists/language/tur.m3u','builtin:dearbulut:tur',true,false),
('Nexus — قنوات رياضية عالمية','https://dearbulut.github.io/iptv/playlists/category/sports.m3u','builtin:dearbulut:sports',true,false)
on conflict do nothing;