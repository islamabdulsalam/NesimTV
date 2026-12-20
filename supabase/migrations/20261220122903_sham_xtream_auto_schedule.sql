create table public.sham_xtream_sync_jobs (
 account uuid not null, kind text not null, remote_category text not null,
 interval_hours int not null check(interval_hours in (1,6,12,24)),
 enabled boolean not null default false,
 next_run_at timestamptz not null default now(), lease uuid, lease_until timestamptz,
 cursor_id bigint not null default 0, last_started_at timestamptz, last_finished_at timestamptz,
 status text not null default 'idle', created_count int not null default 0, linked_count int not null default 0,
 saved_count int not null default 0, unchanged_count int not null default 0, failed_count int not null default 0, review_count int not null default 0,
 primary key(account,kind,remote_category),
 foreign key(account,kind,remote_category) references public.sham_xtream_category_links(account,kind,remote_category) on delete cascade
);
alter table public.sham_xtream_sync_jobs enable row level security;
revoke all on public.sham_xtream_sync_jobs from public,anon,authenticated;
grant select on public.sham_xtream_sync_jobs to authenticated;
grant all on public.sham_xtream_sync_jobs to service_role;
create policy xtream_sync_jobs_owner_read on public.sham_xtream_sync_jobs for select to authenticated using (
 public.is_app_admin() and exists(select 1 from public.sham_xtream_accounts a where a.id=account and a.owner_id=auth.uid())
);
create or replace function public.sham_xtream_schedule_set(p_account uuid,p_hours int,p_enabled boolean,p_categories jsonb)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare c jsonb;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=p_account and owner_id=auth.uid() and active for update) then raise exception 'not authorized' using errcode='42501';end if;
 if p_hours is null or p_hours not in(1,6,12,24) or p_enabled is null or jsonb_typeof(p_categories) is distinct from 'array' then raise exception 'invalid schedule' using errcode='22023';end if;
 if p_enabled and jsonb_array_length(p_categories)=0 then raise exception 'select a category' using errcode='22023';end if;
 for c in select value from jsonb_array_elements(p_categories) loop
 if not exists(select 1 from sham_xtream_category_links l where l.account=p_account and l.kind=c->>'kind' and l.remote_category=c->>'remote_category') then raise exception 'invalid category' using errcode='22023';end if;
 end loop;
 update sham_xtream_sync_jobs set enabled=false,lease=null,lease_until=null,cursor_id=0,status='disabled' where account=p_account;
 for c in select value from jsonb_array_elements(p_categories) loop
 insert into sham_xtream_sync_jobs(account,kind,remote_category,interval_hours,enabled,next_run_at,status)
 values(p_account,c->>'kind',c->>'remote_category',p_hours,p_enabled,now()+make_interval(hours=>p_hours),case when p_enabled then 'scheduled' else 'disabled' end)
 on conflict(account,kind,remote_category) do update set interval_hours=excluded.interval_hours,enabled=excluded.enabled,next_run_at=excluded.next_run_at,status=excluded.status;
 end loop;
end;$$;
revoke all on function public.sham_xtream_schedule_set(uuid,int,boolean,jsonb) from public,anon;
grant execute on function public.sham_xtream_schedule_set(uuid,int,boolean,jsonb) to authenticated;
create schema if not exists sham_xtream_private;
revoke all on schema sham_xtream_private from public,anon,authenticated;
grant usage on schema sham_xtream_private to service_role;
create table sham_xtream_private.worker_key(hash bytea not null);
revoke all on sham_xtream_private.worker_key from public,anon,authenticated;
grant select on sham_xtream_private.worker_key to service_role;
do $$ declare tok text:=encode(extensions.gen_random_bytes(32),'hex');begin
 perform vault.create_secret(tok,'sham_xtream_worker_secret_v1');
 insert into sham_xtream_private.worker_key values(extensions.digest(tok,'sha256'));
end $$;
create or replace function public.sham_xtream_worker_claim(p_token text)
returns jsonb language plpgsql set search_path=public,pg_temp as $$
declare j sham_xtream_sync_jobs%rowtype; a sham_xtream_accounts%rowtype; p uuid; newlease uuid:=gen_random_uuid();
begin
 if not exists(select 1 from sham_xtream_private.worker_key where hash=extensions.digest(coalesce(p_token,''),'sha256')) then raise exception 'not authorized' using errcode='42501';end if;
 select x.* into j from sham_xtream_sync_jobs x join sham_xtream_accounts ac on ac.id=x.account and ac.active
 where x.enabled and x.next_run_at<=now() and (x.lease_until is null or x.lease_until<now())
 and not exists(select 1 from sham_xtream_sync_jobs y where y.account=x.account and y.lease_until>now())
 order by x.next_run_at,x.account,x.kind,x.remote_category limit 1 for update of x skip locked;
 if not found then return null;end if;
 select * into a from sham_xtream_accounts where id=j.account and active;
 select package_id into p from sham_xtream_category_links where account=j.account and kind=j.kind and remote_category=j.remote_category;
 if a.id is null or p is null then return null;end if;
 update sham_xtream_sync_jobs set lease=newlease,lease_until=now()+interval '4 minutes',status='running',
 last_started_at=case when cursor_id=0 then now() else last_started_at end,
 created_count=case when cursor_id=0 then 0 else created_count end,linked_count=case when cursor_id=0 then 0 else linked_count end,
 saved_count=case when cursor_id=0 then 0 else saved_count end,unchanged_count=case when cursor_id=0 then 0 else unchanged_count end,
 failed_count=case when cursor_id=0 then 0 else failed_count end,review_count=case when cursor_id=0 then 0 else review_count end
 where account=j.account and kind=j.kind and remote_category=j.remote_category;
 return jsonb_build_object('account',j.account,'kind',j.kind,'category',j.remote_category,'package',p,'lease',newlease,'cursor',j.cursor_id,
 'base_url',a.base_url,'login',a.login,'passcode',a.passcode);
end;$$;
create or replace function public.sham_xtream_worker_context(p_lease uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare j sham_xtream_sync_jobs%rowtype; a sham_xtream_accounts%rowtype; p uuid; meta jsonb;
begin
 select * into j from sham_xtream_sync_jobs where lease=p_lease and enabled and lease_until>now() for update;
 if not found then raise exception 'expired lease' using errcode='42501';end if;
 select * into a from sham_xtream_accounts where id=j.account and active for update;
 if not found then raise exception 'inactive source' using errcode='42501';end if;
 select package_id into p from sham_xtream_category_links where account=j.account and kind=j.kind and remote_category=j.remote_category;
 select raw_app_meta_data into meta from auth.users where id=a.owner_id;
 if not found or p is null then raise exception 'unknown source' using errcode='42501';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.owner_id,'role','authenticated','app_metadata',meta)::text,true);
 perform set_config('request.jwt.claim.sub',a.owner_id::text,true);
 if not coalesce(public.is_app_admin(),false) then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('account',a.id,'kind',j.kind,'package',p);
end;$$;
-- Conservative title matching; ambiguous local matches are referred for manual review.
create or replace function public.sham_xtream_sync_title(p_kind text,p_title text)
returns text language sql immutable set search_path=public,pg_temp as $$
 select regexp_replace(
 case when p_kind='series' then regexp_replace(regexp_replace(regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),
 '(الموسم|موسم|season|sezon|الجزء|جزء|part)[[:space:]_.:#-]*(الاولى?|الثاني[ةه]?|الثالث[ةه]?|الرابع[ةه]?|الخامس[ةه]?|السادس[ةه]?|السابع[ةه]?|الثامن[ةه]?|التاسع[ةه]?|العاشر[ةه]?|[0-9]{1,3})','','gi'),
 '\ms[[:space:]_.#-]*[0-9]{1,3}\M','','gi'),'\m[0-9]{1,3}[[:space:].]*(season|sezon)\M','','gi')
 when p_kind='movie' then regexp_replace(lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')),'[[:space:]]*\((19|20)[0-9]{2}\)[[:space:]]*$','')
 else lower(translate(coalesce(p_title,''),'أإآىة٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','ااايه01234567890123456789')) end,'[^a-z0-9ء-ي]+','','g');
$$;
create or replace function public.sham_xtream_worker_item(p_lease uuid,p_item jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare ctx jsonb:=public.sham_xtream_worker_context(p_lease); a uuid:=(ctx->>'account')::uuid; p uuid:=(ctx->>'package')::uuid;k text:=ctx->>'kind';
 remote text:=p_item->>'remote'; title text:=p_item->>'title'; yr int:=(p_item->>'year')::int;
 target uuid; ids uuid[]; manual_ids uuid[]; key text:=public.sham_xtream_sync_title(k,title);
begin
 if key='' or remote is null or remote !~ '^[0-9]{1,16}$' then raise exception 'invalid item';end if;
 select local_id into target from sham_xtream_items where account=a and kind=k and remote_key=remote;
 if target is null then
 with candidates as (
 select id,release_year from movies where k='movie' and public.sham_xtream_sync_title(k,movies.title)=key
 union all select id,release_year from series where k='series' and public.sham_xtream_sync_title(k,series.title)=key
 union all select id,null::int from channels where k='channel' and public.sham_xtream_sync_title(k,channels.name)=key
 ), filtered as (
 select * from candidates where k<>'movie' or yr is null or release_year=yr or (release_year is null and not exists(select 1 from candidates where release_year=yr))
 )
 select array_agg(id),array_agg(id) filter(where not exists(select 1 from sham_xtream_catalog_refs r where r.kind=k and r.local_id=filtered.id and r.source_owned)) into ids,manual_ids from filtered;
 if cardinality(manual_ids)>0 then ids:=manual_ids;end if;
 if cardinality(ids)>1 then return jsonb_build_object('review',true);end if;
 target:=ids[1];
 end if;
 return public.sham_import_item_v2(a,k,remote,title,p,ext=>p_item->>'ext',cover=>p_item->>'cover',target_id=>target,direct_url=>p_item->>'direct_url',item_year=>yr);
end;$$;
create or replace function public.sham_xtream_worker_episodes(p_lease uuid,p_remote text,p_season int,p_episodes jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare ctx jsonb:=public.sham_xtream_worker_context(p_lease); a uuid:=(ctx->>'account')::uuid;p uuid:=(ctx->>'package')::uuid;parent uuid; ids uuid[]; base_key text; target uuid;
begin
 if ctx->>'kind'<>'series' then raise exception 'invalid kind';end if;
 select local_id into parent from sham_xtream_items where account=a and kind='series' and remote_key=p_remote;
 if parent is null then raise exception 'missing parent';end if;
 select public.sham_xtream_sync_title('series',title) into base_key from series where id=parent;
 -- Do not guess which season belongs to a family of multiple similar local series.
 select array_agg(s.id) into ids from seasons s join series t on t.id=s.series_id where public.sham_xtream_sync_title('series',t.title)=base_key and coalesce(s.display_season_number,s.season_number)=p_season;
 if cardinality(ids)>1 or (cardinality(ids)=1 and not exists(select 1 from seasons where id=ids[1] and series_id=parent)) then return jsonb_build_object('review',jsonb_array_length(p_episodes));end if;
 target:=ids[1];
 return public.sham_xtream_batch_episodes(a,p,parent,p_season,target,p_episodes);
end;$$;
create or replace function public.sham_xtream_worker_finish(p_lease uuid,p_cursor bigint,p_done boolean,p_error boolean,p_counts jsonb)
returns void language plpgsql set search_path=public,pg_temp as $$
begin
 update sham_xtream_sync_jobs set cursor_id=case when p_done then 0 else greatest(cursor_id,p_cursor) end,
 lease=null,lease_until=null,next_run_at=case when p_error then now()+interval '10 minutes' when p_done then now()+make_interval(hours=>interval_hours) else now() end,
 last_finished_at=case when p_done then now() else last_finished_at end,
 status=case when p_error then 'retry' when not p_done then 'pending' when failed_count+coalesce((p_counts->>'failed')::int,0)>0 then 'partial' else 'complete' end,
 created_count=created_count+coalesce((p_counts->>'created')::int,0), linked_count=linked_count+coalesce((p_counts->>'linked')::int,0),
 saved_count=saved_count+coalesce((p_counts->>'saved')::int,0), unchanged_count=unchanged_count+coalesce((p_counts->>'unchanged')::int,0),
 failed_count=failed_count+coalesce((p_counts->>'failed')::int,0), review_count=review_count+coalesce((p_counts->>'review')::int,0)
 where lease=p_lease and enabled and lease_until>now();
end;$$;
revoke all on function public.sham_xtream_worker_claim(text),public.sham_xtream_worker_context(uuid),public.sham_xtream_worker_item(uuid,jsonb),public.sham_xtream_worker_episodes(uuid,text,int,jsonb),public.sham_xtream_worker_finish(uuid,bigint,boolean,boolean,jsonb) from public,anon,authenticated;
grant execute on function public.sham_xtream_worker_claim(text),public.sham_xtream_worker_item(uuid,jsonb),public.sham_xtream_worker_episodes(uuid,text,int,jsonb),public.sham_xtream_worker_finish(uuid,bigint,boolean,boolean,jsonb) to service_role;
