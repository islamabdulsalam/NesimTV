create or replace function public.replace_channel_server_url_text(
  p_find text,
  p_replace text,
  p_apply boolean default false
)
returns integer
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_count integer := 0;
  v_replace text := coalesce(p_replace, '');
begin
  if not coalesce(public.is_app_admin(), false) then
    raise exception 'admin_only';
  end if;
  if p_find is null or length(p_find) = 0 then
    raise exception 'search_text_required';
  end if;

  if p_apply then
    update public.playback_servers
       set stream_url = replace(stream_url, p_find, v_replace)
     where channel_id is not null
       and stream_url is not null
       and strpos(stream_url, p_find) > 0;
    get diagnostics v_count = row_count;
  else
    select count(*)::integer into v_count
      from public.playback_servers
     where channel_id is not null
       and stream_url is not null
       and strpos(stream_url, p_find) > 0;
  end if;
  return v_count;
end;
$$;

revoke all on function public.replace_channel_server_url_text(text, text, boolean) from public, anon;
grant execute on function public.replace_channel_server_url_text(text, text, boolean) to authenticated;
