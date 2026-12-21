begin;
do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid; u uuid;
  first_id uuid := gen_random_uuid(); second_id uuid := gen_random_uuid(); third_id uuid := gen_random_uuid(); manual_id uuid := gen_random_uuid();
  original text := 'https://example.invalid/live/1.ts';
begin
  select id into u from auth.users limit 1;
  select id into c from public.channels limit 1;
  if u is null or c is null then raise exception 'Missing fixture owner or channel'; end if;
  insert into public.sham_xtream_accounts(id,owner_id,name,base_url,login,passcode,channel_playback_headers)
    values (a,u,'test-a','https://example.invalid',a::text,'test',null),
           (b,u,'test-b','https://example.invalid',b::text,'test','{"user_agent":"B"}');
  insert into public.playback_servers(id,channel_id,server_name,stream_url,source_id,user_agent)
    values (first_id,c,'test',original,'shamx:'||a,'legacy'),
           (second_id,c,'test',original,'shamx:'||b,null),
           (manual_id,c,'test',original,null,'manual');
  update public.sham_xtream_accounts set channel_playback_headers =
    '{"user_agent":"A","referer":"https://example.invalid/","origin":"https://example.invalid","cookie":"sample=1","request_headers":{"x-test":"value"}}' where id=a;
  if not exists(select 1 from public.playback_servers where id=first_id and stream_url=original and user_agent='A' and referer='https://example.invalid/' and origin='https://example.invalid' and cookie='sample=1' and request_headers->>'x-test'='value') then raise exception 'Existing channel update failed'; end if;
  if not exists(select 1 from public.playback_servers where id=second_id and user_agent='B') then raise exception 'Second source isolation failed'; end if;
  if not exists(select 1 from public.playback_servers where id=manual_id and user_agent='manual') then raise exception 'Manual channel isolation failed'; end if;
  insert into public.playback_servers(id,channel_id,server_name,stream_url,source_id) values(third_id,c,'test',original,'shamx:'||a);
  if not exists(select 1 from public.playback_servers where id=third_id and user_agent='A' and stream_url=original and request_headers->>'x-test'='value') then raise exception 'New channel inheritance failed'; end if;
  update public.sham_xtream_accounts set channel_playback_headers='{}' where id=a;
  if (select count(*) from public.playback_servers where id in(first_id,third_id) and user_agent is null and cookie is null and request_headers='{}' and stream_url=original)<>2 then raise exception 'Clearing source headers failed'; end if;
end $$;
select 'PASS: existing/new channels, original URLs, source isolation and clearing' as result;
rollback;