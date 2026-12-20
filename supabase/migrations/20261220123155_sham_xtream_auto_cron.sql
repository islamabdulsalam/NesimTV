select cron.schedule('sham-tv-xtream-auto-sync','* * * * *',$cron$
 select net.http_post(
 url:='https://mrnyghxziwapcdxvkxes.supabase.co/functions/v1/sham-xtream-auto-sync',
 headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||(select decrypted_secret from vault.decrypted_secrets where name='sham_xtream_worker_secret_v1')),
 body:='{}'::jsonb,timeout_milliseconds:=120000
 ) where exists(select 1 from public.sham_xtream_sync_jobs j join public.sham_xtream_accounts a on a.id=j.account and a.active
 where j.enabled and j.next_run_at<=now() and (j.lease_until is null or j.lease_until<now()));
$cron$);
