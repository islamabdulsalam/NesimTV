create or replace function public.shamflix_usage_metrics()
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_database_bytes bigint;
  v_storage_bytes bigint := 0;
  v_storage_files bigint := 0;
  v_table_counts jsonb := '{}'::jsonb;
  v_table_name text;
  v_table_count bigint;
begin
  select pg_catalog.pg_database_size(pg_catalog.current_database())
    into v_database_bytes;
  for v_table_name in
    select tablename from pg_catalog.pg_tables
    where schemaname = 'public'
    order by tablename
  loop
    execute pg_catalog.format('select count(*) from public.%I', v_table_name)
      into v_table_count;
    v_table_counts := v_table_counts ||
      pg_catalog.jsonb_build_object(v_table_name, v_table_count);
  end loop;
  if pg_catalog.to_regclass('storage.objects') is not null then
    execute $sql$
      select coalesce(sum(
        case
          when (metadata ->> 'size') ~ '^[0-9]+$'
            then (metadata ->> 'size')::bigint
          else 0
        end
      ), 0), count(*)
      from storage.objects
    $sql$
    into v_storage_bytes, v_storage_files;
  end if;
  return pg_catalog.jsonb_build_object(
    'database_bytes', v_database_bytes,
    'storage_bytes', v_storage_bytes,
    'storage_files', v_storage_files,
    'table_counts', v_table_counts
  );
end;
$function$;
revoke execute on function public.shamflix_usage_metrics() from public, anon, authenticated;
grant execute on function public.shamflix_usage_metrics() to service_role;