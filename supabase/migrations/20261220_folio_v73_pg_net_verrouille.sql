-- ═══ Folio v7.3 — pg_net rangé hors du schéma public (signalé par le contrôle de sécurité Supabase) ═══
-- Les droits d'usage accordés par Supabase à anon/authenticated restent, mais le schéma net n'est pas exposé par l'API.
drop extension if exists pg_net;
create schema if not exists extensions;
create extension pg_net with schema extensions;
revoke usage on schema net from public, anon, authenticated;
revoke execute on all functions in schema net from public, anon, authenticated;
revoke all on all tables in schema net from public, anon, authenticated;
