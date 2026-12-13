revoke execute on function public.refresh_content_rating_stats(text, text) from public, anon, authenticated;
grant execute on function public.refresh_content_rating_stats(text, text) to service_role;