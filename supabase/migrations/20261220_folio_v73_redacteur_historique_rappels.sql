-- ═══ Folio v7.3 — un rédacteur par jour, visa, folios signés modifiables par le responsable avec historique,
--                 rappels email, listes (répertoires) par chantier ═══

-- ── Folios : rédacteur et visa (colonnes gérées uniquement par le serveur) ──
alter table public.folios
  add column if not exists redacteur_id uuid,
  add column if not exists visa_par     uuid,
  add column if not exists visa_at      timestamptz;
create index if not exists folios_projet_jour on public.folios (projet_id, date_folio) where not supprime;


-- ── Aides privées ──
create or replace function prive.nom_de(p uuid) returns text
language sql stable security definer set search_path = '' as $$
  select p2.nom from public.profils p2 where p2.id = p
$$;

-- Rédacteur désigné pour un chantier et un jour : remplaçant du jour, sinon chef d'équipe du chantier
create or replace function prive.redacteur_autorise(p_projet text, p_jour date) returns uuid
language sql stable security definer set search_path = '' as $$
  select pf.id from public.projets pr
    join public.profils pf on pf.actif and pf.id::text = coalesce(
         nullif(pr.data->'remplacements'->(to_char(p_jour,'YYYY-MM-DD'))->>'id',''),
         nullif(pr.data->'chef_equipe'->>'id',''))
   where pr.id = p_projet and not pr.supprime
     and (pf.role in ('chef','ouvrier') or array[p_projet] <@ pf.chantiers)
$$;

-- Clés de contenu d'un folio (hors statut, signatures et métadonnées)
create or replace function prive.contenu_folio(d jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(d,'{}'::jsonb) - 'statut' - 'signature_entrepreneur' - 'signature_prepose'
         - 'updated_at' - 'created_at' - 'auteur' - '_visa' - '_redacteur'
$$;

revoke execute on all functions in schema prive from public, anon;
grant execute on all functions in schema prive to authenticated, service_role;

-- ── Verrou des folios v7.3 ──
create or replace function public.folio_verrou() returns trigger
language plpgsql set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_chef boolean;
  v_aut uuid;
  v_ph jsonb; v_ouv jsonb;
  v_st text; v_st_old text;
begin
  v_chef := v_uid is null or prive.est_chef();       -- sans jeton = serveur / administration

  -- Champs gérés par le serveur : jamais repris du client (seule l'administration, sans jeton, peut les poser)
  if v_uid is not null then
    if tg_op = 'UPDATE' then
      new.redacteur_id := old.redacteur_id; new.visa_par := old.visa_par; new.visa_at := old.visa_at;
    else
      new.redacteur_id := null; new.visa_par := null; new.visa_at := null;
    end if;
  end if;

  -- Contrôle des données affichées par l'app (anti-injection de code)
  if jsonb_typeof(new.data) <> 'object' then
    raise exception 'DONNEES_INVALIDES: folio mal formé' using errcode = 'P0001';
  end if;
  new.data := new.data - '_visa' - '_redacteur';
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

  new.projet_id := coalesce(nullif(new.data->>'projet_id',''), 'main');
  new.journal_no := coalesce(case when (new.data->>'journal_no') ~ '^\d+$' then (new.data->>'journal_no')::int end, 1);
  new.folio_no := case when (new.data->>'folio_no') ~ '^\d+$' then (new.data->>'folio_no')::int end;
  new.date_folio := case when (new.data->>'date') ~ '^\d{4}-\d{2}-\d{2}$' then (new.data->>'date')::date end;
  v_st := coalesce(new.data->>'statut','');
  v_st_old := case when tg_op = 'UPDATE' then coalesce(old.data->>'statut','') else '' end;
  v_aut := prive.redacteur_autorise(new.projet_id, new.date_folio);

  if not v_chef then
    -- Signé = réservé au responsable
    if tg_op = 'UPDATE' and old.signe then
      raise exception 'FOLIO_SIGNE: le folio N°% est signé, seul le responsable des travaux peut le modifier', old.folio_no using errcode = 'P0001';
    end if;
    if v_st in ('Signé','Validé','Archivé')
       or coalesce(new.data->>'signature_entrepreneur','') is distinct from (case when tg_op = 'UPDATE' then coalesce(old.data->>'signature_entrepreneur','') else '' end)
       or coalesce(new.data->>'signature_prepose','')      is distinct from (case when tg_op = 'UPDATE' then coalesce(old.data->>'signature_prepose','') else '' end) then
      raise exception 'SIGNATURE_CHEF: seul le responsable des travaux peut signer un folio' using errcode = 'P0001';
    end if;
    -- Une seule personne par jour : le rédacteur désigné (ou le premier qui l'a commencé)
    if tg_op = 'INSERT' then
      if v_aut is not null and v_aut <> v_uid then
        raise exception 'REDACTEUR: le journal du % est rempli par %', to_char(new.date_folio,'DD/MM'), prive.nom_de(v_aut) using errcode = 'P0001';
      end if;
      if v_aut is null and exists (select 1 from public.folios f where f.projet_id = new.projet_id and f.date_folio = new.date_folio
                                      and not f.supprime and f.redacteur_id is distinct from v_uid) then
        raise exception 'REDACTEUR: le journal du % est déjà commencé par quelqu''un d''autre', to_char(new.date_folio,'DD/MM') using errcode = 'P0001';
      end if;
      new.redacteur_id := v_uid;
    else
      if old.visa_at is not null then
        raise exception 'VISA: saisie déjà signée par % — seul le responsable des travaux peut la rouvrir', prive.nom_de(old.visa_par) using errcode = 'P0001';
      end if;
      if old.redacteur_id is not null and old.redacteur_id <> v_uid then
        raise exception 'REDACTEUR: ce folio est rempli par %', prive.nom_de(old.redacteur_id) using errcode = 'P0001';
      end if;
      if old.redacteur_id is null and v_aut is not null and v_aut <> v_uid then
        raise exception 'REDACTEUR: le journal du % est rempli par %', to_char(new.date_folio,'DD/MM'), prive.nom_de(v_aut) using errcode = 'P0001';
      end if;
      if (new.projet_id, new.date_folio) is distinct from (old.projet_id, old.date_folio) and v_aut is not null and v_aut <> v_uid then
        raise exception 'REDACTEUR: le journal du % est rempli par %', to_char(new.date_folio,'DD/MM'), prive.nom_de(v_aut) using errcode = 'P0001';
      end if;
      new.redacteur_id := v_uid;
    end if;
  else
    if tg_op = 'INSERT' then
      new.redacteur_id := coalesce(new.redacteur_id, v_aut, v_uid);
    elsif (new.projet_id, new.date_folio) is distinct from (old.projet_id, old.date_folio) then
      new.redacteur_id := coalesce(v_aut, old.redacteur_id);
    end if;
    -- Le responsable modifie le contenu d'un folio signé par le préposé : cette signature ne vaut plus
    if tg_op = 'UPDATE' and coalesce(old.data->>'signature_prepose','') = 'Signé'
       and coalesce(new.data->>'signature_prepose','') = 'Signé'
       and prive.contenu_folio(new.data) is distinct from prive.contenu_folio(old.data) then
      new.data := jsonb_set(new.data, '{signature_prepose}', '""');
      if v_st = 'Validé' then new.data := jsonb_set(new.data, '{statut}', '"Signé"'); v_st := 'Signé'; end if;
    end if;
  end if;

  -- Visa du rédacteur : passage à « À signer »
  if v_st = 'À signer' and v_st_old <> 'À signer' and new.visa_at is null and v_uid is not null then
    new.visa_par := v_uid; new.visa_at := clock_timestamp();
  end if;
  -- Réouverture par le responsable : retour en brouillon
  if v_chef and v_st = 'brouillon' and new.visa_at is not null then
    new.visa_par := null; new.visa_at := null;
  end if;

  new.signe := v_st in ('Signé','Validé','Archivé')
            or coalesce(new.data->>'signature_entrepreneur','') = 'Signé'
            or coalesce(new.data->>'signature_prepose','') = 'Signé';

  -- Copie lisible par l'app (non modifiable par le client)
  new.data := new.data || jsonb_build_object(
    '_redacteur', case when new.redacteur_id is null then null
                       else jsonb_build_object('id', new.redacteur_id, 'nom', prive.nom_de(new.redacteur_id)) end,
    '_visa',      case when new.visa_at is null then null
                       else jsonb_build_object('id', new.visa_par, 'nom', prive.nom_de(new.visa_par), 'at', new.visa_at) end);
  return new;
end $$;

-- Folios existants (après le nouveau verrou) : le rédacteur est celui qui les a créés (Rams)
update public.folios set redacteur_id = coalesce(updated_by, (select id from public.profils where role = 'chef' limit 1))
 where redacteur_id is null;

-- ── Historique (qui a rempli, modifié, signé — avec avant / après) ──
create table if not exists public.historique (
  id        bigint generated always as identity primary key,
  cible     text not null check (cible in ('folio','complement')),
  cible_id  text not null,
  projet_id text,
  folio_no  int,
  jour      date,
  action    text not null,
  par       uuid,
  par_nom   text,
  a         timestamptz not null default clock_timestamp(),
  details   jsonb not null default '{}'::jsonb
);
create index if not exists historique_cible on public.historique (cible, cible_id, a desc);
create index if not exists historique_projet on public.historique (projet_id, a desc);
alter table public.historique enable row level security;
revoke all on public.historique from public, anon, authenticated;
grant select on public.historique to authenticated;
grant select, insert on public.historique to service_role;
drop policy if exists "responsable lit l'historique" on public.historique;
create policy "responsable lit l'historique" on public.historique for select to authenticated
  using ((select prive.est_chef()));

create or replace function prive.abrege(k text, v jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case
    when v is null or jsonb_typeof(v) = 'null' then null
    when k = 'photos' then to_jsonb(coalesce(jsonb_array_length(case when jsonb_typeof(v)='array' then v end),0)::text || ' photo(s)')
    when jsonb_typeof(v) = 'string' and length(v #>> '{}') > 400 then to_jsonb(left(v #>> '{}', 400) || '…')
    when jsonb_typeof(v) in ('array','object') and length(v::text) > 400 then to_jsonb(left(v::text, 400) || '…')
    else v end
$$;
create or replace function prive.difference(a jsonb, b jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k, jsonb_build_array(prive.abrege(k, a->k), prive.abrege(k, b->k))), '{}'::jsonb)
  from (select jsonb_object_keys(coalesce(a,'{}'::jsonb)) k union select jsonb_object_keys(coalesce(b,'{}'::jsonb))) ks
  where k not in ('updated_at','_visa','_redacteur') and (a->k) is distinct from (b->k)
$$;

create or replace function prive.journaliser() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_action text; v_det jsonb; v_cible text; v_no int; v_jour date;
begin
  if tg_table_name = 'folios' then
    v_cible := 'folio'; v_no := new.folio_no; v_jour := new.date_folio;
    if tg_op = 'INSERT' then v_action := 'création'; v_det := prive.difference('{}'::jsonb, new.data);
    else
      v_det := prive.difference(old.data, new.data);
      v_action := case
        when new.supprime and not old.supprime then 'suppression'
        when old.supprime and not new.supprime then 'restauration'
        when new.visa_at is not null and old.visa_at is null then 'saisie signée par le rédacteur'
        when old.visa_at is not null and new.visa_at is null then 'réouverture'
        when coalesce(new.data->>'signature_entrepreneur','') <> coalesce(old.data->>'signature_entrepreneur','')
             then case when new.data->>'signature_entrepreneur' = 'Signé' then 'signature entrepreneur' else 'signature entrepreneur retirée' end
        when coalesce(old.data->>'signature_prepose','') = 'Signé' and coalesce(new.data->>'signature_prepose','') <> 'Signé'
             then 'modification après signature — signature du préposé annulée'
        when coalesce(new.data->>'signature_prepose','') <> coalesce(old.data->>'signature_prepose','') then 'signature préposé'
        when new.signe and not old.signe then 'signature'
        when old.signe then 'modification après signature'
        else 'modification' end;
      if v_det = '{}'::jsonb and v_action = 'modification' then return null; end if;
    end if;
  else
    v_cible := 'complement'; v_no := new.folio_no_ref; v_jour := null;
    if tg_op = 'INSERT' then v_action := 'création'; v_det := prive.difference('{}'::jsonb, new.data);
    else
      v_det := prive.difference(old.data, new.data);
      v_action := case when new.supprime and not old.supprime then 'suppression'
                       when old.supprime and not new.supprime then 'restauration' else 'ajout / modification' end;
      if v_det = '{}'::jsonb and v_action = 'ajout / modification' then return null; end if;
    end if;
  end if;
  insert into public.historique (cible, cible_id, projet_id, folio_no, jour, action, par, par_nom, details)
  values (v_cible, new.id, new.projet_id, v_no, v_jour, v_action, auth.uid(), prive.nom_de(auth.uid()), v_det);
  return null;
end $$;
revoke execute on function prive.journaliser() from public, anon, authenticated;

drop trigger if exists folios_z_historique on public.folios;
create trigger folios_z_historique after insert or update on public.folios
  for each row execute function prive.journaliser();
drop trigger if exists complements_z_historique on public.complements;
create trigger complements_z_historique after insert or update on public.complements
  for each row execute function prive.journaliser();

-- ── Répertoires par chantier ('*' = commun à tous les chantiers) ──
alter table public.repertoires add column if not exists projet_id text not null default '*';
create or replace function public.repertoire_chantier() returns trigger
language plpgsql set search_path = '' as $$
begin
  if jsonb_typeof(new.data) <> 'object' then
    raise exception 'DONNEES_INVALIDES: entrée de répertoire mal formée' using errcode = 'P0001';
  end if;
  new.projet_id := coalesce(nullif(new.data->>'projet_id',''),
                            case when new.store = 'repertoire_ouvriers' then '*' else 'main' end);
  if new.projet_id !~ '^(\*|[A-Za-z0-9._-]{1,60})$' then
    raise exception 'DONNEES_INVALIDES: chantier du répertoire invalide' using errcode = 'P0001';
  end if;
  return new;
end $$;
revoke execute on function public.repertoire_chantier() from public, anon, authenticated;
drop trigger if exists repertoires_a_chantier on public.repertoires;
create trigger repertoires_a_chantier before insert or update on public.repertoires
  for each row execute function public.repertoire_chantier();
-- Existant : métiers EEG communs, le reste appartient à Cavell
update public.repertoires
   set data = data || jsonb_build_object('projet_id', case when store = 'repertoire_ouvriers' then '*' else 'main' end)
 where not (data ? 'projet_id');

drop policy if exists "membres lisent répertoires" on public.repertoires;
create policy "membres lisent répertoires" on public.repertoires for select to authenticated
  using ((select prive.est_membre()) and ((select prive.tous_chantiers()) or projet_id = '*'
          or array[projet_id] <@ (select prive.mes_chantiers())));

-- ── Rappels par email ──
create table if not exists public.rappels_journal (
  projet_id    text not null,
  jour         date not null,
  moment       text not null check (moment in ('matin','soir','test')),
  destinataire uuid,
  email        text,
  statut       text not null,
  detail       text,
  a            timestamptz not null default now(),
  primary key (projet_id, jour, moment)
);
alter table public.rappels_journal enable row level security;
revoke all on public.rappels_journal from public, anon, authenticated;
grant select on public.rappels_journal to authenticated;
grant select, insert, update, delete on public.rappels_journal to service_role;
drop policy if exists "responsable lit les rappels" on public.rappels_journal;
create policy "responsable lit les rappels" on public.rappels_journal for select to authenticated
  using ((select prive.est_chef()));

insert into public.reglages_serveur (cle, valeur)
values ('cron_secret', replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-',''))
on conflict (cle) do nothing;
