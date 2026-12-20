create or replace function public.sham_append_package()
returns trigger language plpgsql security invoker set search_path=public,pg_temp as $$
begin
 perform pg_advisory_xact_lock(hashtext('sham_package_order'),hashtext(new.content_type));
 select coalesce(max(sort_order),0)+1 into new.sort_order from public.content_packages where content_type=new.content_type;
 return new;
end $$;
create or replace function public.sham_package_order(kind text,ids uuid[])
returns boolean language plpgsql security invoker set search_path=public,pg_temp as $$
declare n int;
begin
 if not coalesce(public.is_app_admin(),false) then raise exception 'admin_only'; end if;
 if kind is null or kind not in ('channel','movie','series') then raise exception 'invalid_kind'; end if;
 perform pg_advisory_xact_lock(hashtext('sham_package_order'),hashtext(kind));
 perform 1 from public.content_packages where content_type=kind order by id for update;
 if ids is null or cardinality(ids)=0 or cardinality(ids)<>(select count(*) from public.content_packages where content_type=kind) then raise exception 'package_count_changed'; end if;
 update public.content_packages p set sort_order=x.pos from unnest(ids) with ordinality as x(id,pos) where p.id=x.id and p.content_type=kind;
 get diagnostics n=row_count;
 if n<>cardinality(ids) then raise exception 'invalid_package_order'; end if;
 return true;
end $$;
revoke all on function public.sham_package_order(text,uuid[]) from public,anon;
grant execute on function public.sham_package_order(text,uuid[]) to authenticated;