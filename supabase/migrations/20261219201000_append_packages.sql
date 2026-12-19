create or replace function public.sham_append_package() returns trigger
language plpgsql security invoker set search_path=public,pg_temp as $$
begin
 perform pg_advisory_xact_lock(hashtext('sham_package_order'),hashtext(new.content_type));
 if coalesce(new.sort_order,0)<1 or exists(select 1 from content_packages where content_type=new.content_type and sort_order=new.sort_order) then
   select coalesce(max(sort_order),0)+1 into new.sort_order from content_packages where content_type=new.content_type;
 end if;
 return new;
end $$;
create or replace trigger sham_append_package before insert on public.content_packages for each row execute function public.sham_append_package();