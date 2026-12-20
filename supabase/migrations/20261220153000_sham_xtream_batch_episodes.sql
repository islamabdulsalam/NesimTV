-- Batch episode imports without imposing a total episode limit.
create or replace function public.sham_xtream_batch_episodes(
 p_account uuid, p_package uuid, p_parent uuid, p_season integer,
 p_target_season uuid, p_episodes jsonb
) returns jsonb language plpgsql set search_path = public, pg_temp as $$
declare
 row_item jsonb; saved integer:=0; unchanged integer:=0; failed integer:=0;
 local_season uuid; item_remote text; item_en integer; item_ext text; item_url text;
 expected_url text; account_row record; error_codes jsonb:='{}'::jsonb; err text;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'not authorized' using errcode='42501'; end if;
 select * into account_row from sham_xtream_accounts where id=p_account and owner_id=auth.uid() and active for update;
 if not found then raise exception 'not authorized' using errcode='42501'; end if;
 if jsonb_typeof(p_episodes) is distinct from 'array' or jsonb_array_length(p_episodes)>100 then
 raise exception 'invalid episode batch' using errcode='22023'; end if;
 if not exists(select 1 from content_packages where id=p_package and content_type='series')
 or not exists(select 1 from sham_xtream_items where account=p_account and kind='series' and local_id=p_parent)
 or p_season is null or p_season<0 then raise exception 'invalid series or package' using errcode='22023'; end if;
 if p_target_season is not null then
 select id into local_season from seasons where id=p_target_season;
 if local_season is null then raise exception 'unknown season' using errcode='22023'; end if;
 else select id into local_season from seasons where series_id=p_parent and season_number=p_season; end if;
 for row_item in select value from jsonb_array_elements(p_episodes) loop
 begin
 item_remote:=row_item->>'remote'; item_en:=(row_item->>'en')::integer; item_ext:=row_item->>'ext';item_url:=row_item->>'direct_url';
 if item_remote is null or item_remote !~ '^[0-9]{1,16}$' or item_en is null or item_en<1 or item_ext is null or item_ext !~ '^[a-z0-9]{2,5}$' then raise exception 'invalid episode' using errcode='22023'; end if;
 expected_url:=public.sham_xtream_direct_url(account_row.base_url,account_row.login,account_row.passcode,'episode',item_remote,item_ext,item_url);
 if expected_url is null then raise exception 'invalid episode url' using errcode='22023'; end if;
 if local_season is not null and exists(
 select 1 from sham_xtream_items i join episodes e on e.id=i.local_id
 join sham_xtream_catalog_refs r on r.account=i.account and r.kind=i.kind and r.remote_key=i.remote_key and r.local_id=i.local_id
 join playback_servers ps on ps.source_key='shamx:'||p_account||':episode:'||item_remote and ps.source_id='shamx:'||p_account and ps.episode_id=e.id
 join seasons ss on ss.id=e.season_id join series sr on sr.id=ss.series_id
 where i.account=p_account and i.kind='episode' and i.remote_key=item_remote and e.season_id=local_season and e.episode_number=item_en
 and i.upstream_url is not distinct from item_url and ps.stream_url=expected_url and ps.is_active
 and (not r.source_owned or e.is_published)
 and (sr.is_published or not exists(select 1 from sham_xtream_catalog_refs where kind='series' and local_id=sr.id and source_owned))
 ) then unchanged:=unchanged+1;
 else
 perform public.sham_import_item_v2(a=>p_account,k=>'episode',remote=>item_remote,title_text=>'الحلقة '||item_en,pkg=>p_package,parent_id=>p_parent,sn=>p_season,en=>item_en,ext=>item_ext,target_season=>p_target_season,direct_url=>item_url);
 if local_season is null then select id into local_season from seasons where series_id=p_parent and season_number=p_season;end if;
 saved:=saved+1;
 end if;
 exception when others then
 failed:=failed+1;err:=sqlstate;error_codes:=jsonb_set(error_codes,array[err],to_jsonb(coalesce((error_codes->>err)::integer,0)+1),true);
 end;
 end loop;
 return jsonb_build_object('saved',saved,'unchanged',unchanged,'failed',failed,'error_codes',error_codes);
end; $$;
revoke all on function public.sham_xtream_batch_episodes(uuid,uuid,uuid,integer,uuid,jsonb) from public, anon;
grant execute on function public.sham_xtream_batch_episodes(uuid,uuid,uuid,integer,uuid,jsonb) to authenticated,service_role;
