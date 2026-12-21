-- Only allow the category RPC to reset the schedule for an administrator's own active source.
create schema if not exists sham_xtream_internal;
revoke all on schema sham_xtream_internal from public,anon,authenticated;
grant usage on schema sham_xtream_internal to authenticated,service_role;
create or replace function sham_xtream_internal.reset_category_schedule(p_account uuid,p_kind text,p_category text)
returns void language plpgsql security definer set search_path = '' as $$
begin
 if auth.uid() is null or not coalesce(public.is_app_admin(),false)
 or not exists(select 1 from public.sham_xtream_accounts a where a.id=p_account and a.owner_id=auth.uid() and a.active for update)
 or not exists(select 1 from public.sham_xtream_category_links l where l.account=p_account and l.kind=p_kind and l.remote_category=p_category)
 then raise exception 'not authorized' using errcode='42501'; end if;
 update public.sham_xtream_sync_jobs set lease=null,lease_until=null,cursor_id=0,next_run_at=now()+make_interval(hours=>interval_hours),status=case when enabled then 'scheduled' else 'disabled' end
 where account=p_account and kind=p_kind and remote_category=p_category;
end;$$;
revoke all on function sham_xtream_internal.reset_category_schedule(uuid,text,text) from public,anon,authenticated,service_role;
grant execute on function sham_xtream_internal.reset_category_schedule(uuid,text,text) to authenticated,service_role;
CREATE OR REPLACE FUNCTION public.sham_xtream_choose_category(p_account uuid, p_kind text, p_category text, p_name text, p_target uuid, p_selected text[])
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare result uuid; prior uuid;
begin
 if not coalesce(public.is_app_admin(),false) or not exists(select 1 from sham_xtream_accounts where id=p_account and owner_id=auth.uid() and active for update)
 or p_kind not in ('movie','series','channel') or nullif(btrim(p_category),'') is null or length(p_category)>128 or nullif(btrim(p_name),'') is null
 then raise exception 'invalid_xtream_category' using errcode='42501';end if;
 if p_selected is not null and (cardinality(p_selected)=0 or exists(select 1 from unnest(p_selected) as t(v) where v is null or v !~ '^[0-9]{1,16}$')) then raise exception 'invalid_xtream_selection' using errcode='22023';end if;
 if p_target is null then
   result:=public.sham_xtream_package_v2(p_account,p_kind,p_category,p_name);
 else
   if not exists(select 1 from content_packages where id=p_target and content_type=p_kind) then raise exception 'package_mismatch' using errcode='22023';end if;
   result:=p_target;
   insert into sham_xtream_category_links(account,kind,remote_category,package_id)
   values(p_account,p_kind,p_category,result)
   on conflict(account,kind,remote_category) do update set package_id=excluded.package_id;
 end if;
 update sham_xtream_category_links set selected_remote_keys=p_selected
 where account=p_account and kind=p_kind and remote_category=p_category;
 -- Cancel an in-flight lease before changing the allowed catalogue.
 perform sham_xtream_internal.reset_category_schedule(p_account,p_kind,p_category);
 return result;
end;$function$
;
revoke all on function public.sham_xtream_choose_category(uuid,text,text,text,uuid,text[]) from public,anon;
grant execute on function public.sham_xtream_choose_category(uuid,text,text,text,uuid,text[]) to authenticated,service_role;
