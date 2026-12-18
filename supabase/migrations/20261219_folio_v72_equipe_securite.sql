-- ═══ Folio v7.2 — équipe complète, sous-traitants, contacts privés, durcissement ═══
-- 1. Fonctions de droits déplacées dans un schéma privé (plus appelables par l'API publique)
-- 2. Fiches d'équipe : classe, métier, entreprise, GSM, email, chantiers autorisés
-- 3. Rôle sous-traitant : ne voit et ne remplit que les chantiers cochés
-- 4. GSM, email, identifiant et chantiers : lisibles seulement par le responsable (via la fonction équipe)
-- 5. Contrôle des données des folios (photos, numéros, dates) : bloque l'injection de code
-- 6. Suppression ET restauration réservées au responsable
-- 7. Complément d'un folio signé : seuls les ajouts de texte sont permis (date et références figées)

create schema if not exists prive;
revoke all on schema prive from public;
grant usage on schema prive to authenticated, service_role;

-- ── Profils ──
alter table public.profils
  add column if not exists classe     text   not null default '',
  add column if not exists metier     text   not null default '',
  add column if not exists entreprise text   not null default '',
  add column if not exists gsm        text   not null default '',
  add column if not exists email      text   not null default '',
  add column if not exists chantiers  text[] not null default '{}';

alter table public.profils drop constraint if exists profils_role_check;
alter table public.profils add constraint profils_role_check check (role in ('chef','ouvrier','sous_traitant'));
alter table public.profils add constraint profils_st_chantiers check (role <> 'sous_traitant' or cardinality(chantiers) > 0);
alter table public.profils add constraint profils_longueurs check (
  length(nom) <= 60 and length(classe) <= 60 and length(metier) <= 60 and length(entreprise) <= 80
  and length(gsm) <= 30 and length(email) <= 120 and cardinality(chantiers) <= 50);

-- ── Fonctions de droits (schéma privé) ──
create or replace function prive.mon_role() returns text
language sql stable security definer set search_path = '' as $$
  select p.role from public.profils p where p.id = (select auth.uid()) and p.actif
$$;
create or replace function prive.est_membre() returns boolean
language sql stable security definer set search_path = '' as $$
  select prive.mon_role() is not null
$$;
create or replace function prive.est_chef() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(prive.mon_role() = 'chef', false)
$$;
-- Le responsable et les ouvriers EEG voient tous les chantiers ; un sous-traitant seulement les siens
create or replace function prive.tous_chantiers() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(prive.mon_role() in ('chef','ouvrier'), false)
$$;
create or replace function prive.mes_chantiers() returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce((select p.chantiers from public.profils p where p.id = (select auth.uid()) and p.actif), '{}'::text[])
$$;
revoke execute on all functions in schema prive from public, anon;
grant execute on all functions in schema prive to authenticated, service_role;

-- ── Déclencheurs ──
-- Révision, horodatage, auteur ; supprimer OU restaurer = responsable seulement
create or replace function public.folio_trace() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then new.rev := old.rev + 1; else new.rev := 1; end if;
  new.updated_at := clock_timestamp();
  new.updated_by := auth.uid();
  if auth.uid() is not null and not prive.est_chef() then
    if (tg_op = 'INSERT' and new.supprime) or (tg_op = 'UPDATE' and new.supprime is distinct from old.supprime) then
      raise exception 'SUPPRESSION_CHEF: seul le responsable des travaux peut supprimer ou restaurer' using errcode = 'P0001';
    end if;
  end if;
  return new;
end $$;

-- Folios : signé = figé pour tous ; seul le responsable signe ; données contrôlées
create or replace function public.folio_verrou() returns trigger
language plpgsql set search_path = '' as $$
declare v_signe boolean; v_ph jsonb; v_ouv jsonb;
begin
  if tg_op = 'UPDATE' and old.signe then
    raise exception 'FOLIO_SIGNE: le folio N°% est signé, il ne peut plus être modifié', old.folio_no using errcode = 'P0001';
  end if;

  -- Contrôle des champs affichés par l'app (anti-injection de code)
  if jsonb_typeof(new.data) <> 'object' then
    raise exception 'DONNEES_INVALIDES: folio mal formé' using errcode = 'P0001';
  end if;
  if coalesce(jsonb_typeof(new.data->'folio_no'),'null') not in ('null','number','string')
     or (jsonb_typeof(new.data->'folio_no') in ('number','string') and (new.data->>'folio_no') !~ '^\d{1,6}$') then
    raise exception 'DONNEES_INVALIDES: N° de folio invalide' using errcode = 'P0001';
  end if;
  if coalesce(jsonb_typeof(new.data->'journal_no'),'null') not in ('null','number','string')
     or (jsonb_typeof(new.data->'journal_no') in ('number','string') and (new.data->>'journal_no') !~ '^\d{1,4}$') then
    raise exception 'DONNEES_INVALIDES: N° de journal invalide' using errcode = 'P0001';
  end if;
  if coalesce(jsonb_typeof(new.data->'date'),'null') not in ('null','string')
     or coalesce(new.data->>'date','') !~ '^(\d{4}-\d{2}-\d{2})?$' then
    raise exception 'DONNEES_INVALIDES: date invalide' using errcode = 'P0001';
  end if;
  v_ph := new.data->'photos';
  if v_ph is not null and jsonb_typeof(v_ph) <> 'null' then
    if jsonb_typeof(v_ph) <> 'array' or exists (
         select 1 from jsonb_array_elements(v_ph) e
         where jsonb_typeof(e) <> 'string'
            or (e #>> '{}') !~ '^data:image/(jpeg|png|webp|gif);base64,[A-Za-z0-9+/]+={0,2}$') then
      raise exception 'DONNEES_INVALIDES: photo invalide' using errcode = 'P0001';
    end if;
  end if;
  v_ouv := new.data->'ouvriers';
  if v_ouv is not null and jsonb_typeof(v_ouv) <> 'null' then
    if jsonb_typeof(v_ouv) <> 'array' or exists (
         select 1 from jsonb_array_elements(v_ouv) o
         where jsonb_typeof(o) <> 'object'
            or coalesce(jsonb_typeof(o->'nombre'),'null') not in ('null','number','string')
            or (jsonb_typeof(o->'nombre') in ('number','string') and (o->>'nombre') !~ '^\d{0,5}(\.\d+)?$')) then
      raise exception 'DONNEES_INVALIDES: liste des ouvriers invalide' using errcode = 'P0001';
    end if;
  end if;

  v_signe := coalesce(new.data->>'statut','') in ('Signé','Validé','Archivé')
          or coalesce(new.data->>'signature_entrepreneur','') = 'Signé'
          or coalesce(new.data->>'signature_prepose','') = 'Signé';
  if v_signe and auth.uid() is not null and not prive.est_chef() then
    raise exception 'SIGNATURE_CHEF: seul le responsable des travaux peut signer un folio' using errcode = 'P0001';
  end if;
  new.signe := v_signe;
  new.projet_id := coalesce(nullif(new.data->>'projet_id',''), 'main');
  new.journal_no := coalesce(case when (new.data->>'journal_no') ~ '^\d+$' then (new.data->>'journal_no')::int end, 1);
  new.folio_no := case when (new.data->>'folio_no') ~ '^\d+$' then (new.data->>'folio_no')::int end;
  new.date_folio := case when (new.data->>'date') ~ '^\d{4}-\d{2}-\d{2}$' then (new.data->>'date')::date end;
  return new;
end $$;

-- Compléments : pour un folio signé, on peut AJOUTER du texte ; tout le reste est figé
create or replace function public.complement_verrou() returns trigger
language plpgsql set search_path = '' as $$
declare v_signe boolean; k text; v text;
begin
  if jsonb_typeof(new.data) <> 'object' then
    raise exception 'DONNEES_INVALIDES: complément mal formé' using errcode = 'P0001';
  end if;
  if coalesce(jsonb_typeof(new.data->'folio_no_ref'),'null') not in ('null','number','string')
     or (jsonb_typeof(new.data->'folio_no_ref') in ('number','string') and (new.data->>'folio_no_ref') !~ '^\d{1,6}$') then
    raise exception 'DONNEES_INVALIDES: N° de folio du complément invalide' using errcode = 'P0001';
  end if;
  new.projet_id := coalesce(nullif(new.data->>'projet_id',''), 'main');
  new.folio_no_ref := case when (new.data->>'folio_no_ref') ~ '^\d+$' then (new.data->>'folio_no_ref')::int end;
  if tg_op = 'UPDATE' then
    select exists(select 1 from public.folios f
                  where f.projet_id = old.projet_id and f.folio_no = old.folio_no_ref and f.signe and not f.supprime)
      into v_signe;
    if v_signe then
      if new.supprime then
        raise exception 'COMPLEMENT_SIGNE: le complément d''un folio signé ne peut pas être supprimé' using errcode = 'P0001';
      end if;
      if new.folio_no_ref is distinct from old.folio_no_ref or new.projet_id is distinct from old.projet_id then
        raise exception 'COMPLEMENT_SIGNE: le complément d''un folio signé ne peut pas changer de folio' using errcode = 'P0001';
      end if;
      for k, v in select key, value from jsonb_each_text(coalesce(old.data->'sections','{}'::jsonb)) loop
        if left(coalesce(new.data->'sections'->>k,''), length(v)) <> v then
          raise exception 'COMPLEMENT_SIGNE: folio signé — on peut ajouter du texte au complément, pas modifier l''existant (case %)', k using errcode = 'P0001';
        end if;
      end loop;
      for k in select jsonb_object_keys(old.data) loop
        if k not in ('sections','texte','case','updated_at') and (new.data->k) is distinct from (old.data->k) then
          raise exception 'COMPLEMENT_SIGNE: folio signé — « % » du complément ne peut plus changer', k using errcode = 'P0001';
        end if;
      end loop;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.folio_trace(), public.folio_verrou(), public.complement_verrou() from public, anon, authenticated;

-- ── Règles d'accès (RLS) ──
drop policy if exists "membres lisent l'équipe" on public.profils;
create policy "chacun se lit, le responsable lit l'équipe" on public.profils for select to authenticated
  using (id = (select auth.uid()) or (select prive.est_chef()));

drop policy if exists "membres lisent projets" on public.projets;
drop policy if exists "chef crée projets" on public.projets;
drop policy if exists "chef modifie projets" on public.projets;
create policy "membres lisent leurs chantiers" on public.projets for select to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[id] <@ (select prive.mes_chantiers())));
create policy "responsable crée chantiers" on public.projets for insert to authenticated
  with check ((select prive.est_chef()));
create policy "responsable modifie chantiers" on public.projets for update to authenticated
  using ((select prive.est_chef())) with check ((select prive.est_chef()));

drop policy if exists "membres lisent folios" on public.folios;
drop policy if exists "membres créent folios" on public.folios;
drop policy if exists "membres modifient folios" on public.folios;
create policy "membres lisent folios" on public.folios for select to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));
create policy "membres créent folios" on public.folios for insert to authenticated
  with check ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));
create policy "membres modifient folios" on public.folios for update to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())))
  with check ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));

drop policy if exists "membres lisent compléments" on public.complements;
drop policy if exists "membres créent compléments" on public.complements;
drop policy if exists "membres modifient compléments" on public.complements;
create policy "membres lisent compléments" on public.complements for select to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));
create policy "membres créent compléments" on public.complements for insert to authenticated
  with check ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));
create policy "membres modifient compléments" on public.complements for update to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())))
  with check ((select prive.est_membre()) and ((select prive.tous_chantiers()) or array[projet_id] <@ (select prive.mes_chantiers())));

-- Répertoires : partagés par EEG ; un sous-traitant lit le matériel, les matériaux et les métiers, sans les visiteurs, et n'écrit pas
drop policy if exists "membres lisent répertoires" on public.repertoires;
drop policy if exists "membres créent répertoires" on public.repertoires;
drop policy if exists "membres modifient répertoires" on public.repertoires;
create policy "membres lisent répertoires" on public.repertoires for select to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or store in ('repertoire_materiel','repertoire_materiaux','repertoire_ouvriers')));
create policy "équipe EEG crée répertoires" on public.repertoires for insert to authenticated
  with check ((select prive.tous_chantiers()));
create policy "équipe EEG modifie répertoires" on public.repertoires for update to authenticated
  using ((select prive.tous_chantiers())) with check ((select prive.tous_chantiers()));

-- ── Droits par colonne : GSM, email, identifiant, chantiers jamais lisibles par l'API ──
revoke select on public.profils from authenticated;
grant select (id, nom, role, actif, classe, metier, entreprise, created_at) on public.profils to authenticated;
grant select, insert, update, delete on public.profils to service_role;

-- ── Anciennes fonctions publiques (exposées en /rest/v1/rpc) : supprimées ──
drop function if exists public.est_chef();
drop function if exists public.est_membre();
drop function if exists public.mon_role();
