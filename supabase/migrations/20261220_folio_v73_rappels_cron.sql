-- ═══ Folio v7.3 — déclenchement des rappels email toutes les 15 min (jours ouvrables, 5 h–21 h heure belge) ═══
create extension if not exists pg_net;
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'folio-rappels';
select cron.schedule('folio-rappels', '*/15 4-20 * * 1-5', $job$
  select net.http_post(
    url := 'https://uodfktuflhpafdlqeukj.supabase.co/functions/v1/folio-equipe',
    headers := jsonb_build_object('Content-Type','application/json',
                                  'x-folio-cron', (select valeur from public.reglages_serveur where cle = 'cron_secret')),
    body := '{"action":"rappels_tick"}'::jsonb,
    timeout_milliseconds := 25000)
$job$);
