-- ═══ Folio v7.3.1 — historique : pas de ligne quand rien n'a changé (réenvoi identique, simple horodatage) ═══
create or replace function prive.journaliser() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_action text; v_det jsonb; v_cible text; v_no int; v_jour date;
begin
  if tg_table_name = 'folios' then
    v_cible := 'folio'; v_no := new.folio_no; v_jour := new.date_folio;
    if tg_op = 'INSERT' then v_action := 'création'; v_det := prive.difference('{}'::jsonb, new.data);
    else
      v_det := prive.difference(old.data, new.data);
      -- rien n'a changé (réenvoi identique, simple horodatage) : pas de ligne d'historique
      if v_det = '{}'::jsonb and new.supprime = old.supprime and new.signe = old.signe
         and new.visa_at is not distinct from old.visa_at then return null; end if;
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
    end if;
  else
    v_cible := 'complement'; v_no := new.folio_no_ref; v_jour := null;
    if tg_op = 'INSERT' then v_action := 'création'; v_det := prive.difference('{}'::jsonb, new.data);
    else
      v_det := prive.difference(old.data, new.data);
      if v_det = '{}'::jsonb and new.supprime = old.supprime then return null; end if;
      v_action := case when new.supprime and not old.supprime then 'suppression'
                       when old.supprime and not new.supprime then 'restauration' else 'ajout / modification' end;
    end if;
  end if;
  insert into public.historique (cible, cible_id, projet_id, folio_no, jour, action, par, par_nom, details)
  values (v_cible, new.id, new.projet_id, v_no, v_jour, v_action, auth.uid(), prive.nom_de(auth.uid()), v_det);
  return null;
end $$;
revoke execute on function prive.journaliser() from public, anon, authenticated;
