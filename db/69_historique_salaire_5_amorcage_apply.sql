-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires — AMORÇAGE, ÉTAPE B : APPLY (transactionnel, idempotent)
-- ⚠️ Seulement après le dry-run (_4_amorcage_dryrun) relu ET le GO de Nicolas.
-- Écrit UNIQUEMENT dans contacts_remuneration_log (origine 'amorcage'). contacts n'est pas touché.
-- Rejouable : un CDI déjà amorcé (ou dont l'historique commence déjà) est ignoré.
-- Contrôle intégré : le nombre de lignes écrites doit égaler celui annoncé par le dry-run, sinon ROLLBACK.
-- Retour arrière de l'amorçage seul : delete from public.contacts_remuneration_log where origine = 'amorcage';
-- ══════════════════════════════════════════════════════════════════════
begin;

do $$
declare n_attendu int; n_ecrit int;
begin
  with cible as (
    select c.id, prem.id as prem_id, prem.salaire_ancien
    from public.contacts c
    left join lateral (
      select l.id, l.salaire_ancien from public.contacts_remuneration_log l
       where l.contact_id = c.id and l.annule_le is null order by l.date_effet, l.created_at limit 1) prem on true
    where public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie) and c.salaire_annuel is not null)
  select count(*) into n_attendu from cible where not (prem_id is not null and salaire_ancien is null);

  insert into public.contacts_remuneration_log
    (contact_id, salaire_ancien, salaire_nouveau, cjm_ancien, cjm_nouveau, cjm_manuel, date_effet, motif,
     origine, auteur_id, auteur_nom, applique_le, created_at)
  select c.id, null,
         coalesce(prem.salaire_ancien, c.salaire_annuel),
         null,
         case when prem.id is not null then prem.cjm_ancien else c.cjm end,
         c.cjm_manuel,
         least(coalesce(c.date_entree, c.created_at::date), coalesce(prem.date_effet, 'infinity'::date)),
         'Situation initiale (reprise 12/2026)', 'amorcage', null, 'Système', now(), now()
  from public.contacts c
  left join lateral (
    select l.id, l.salaire_ancien, l.cjm_ancien, l.date_effet
      from public.contacts_remuneration_log l
     where l.contact_id = c.id and l.annule_le is null order by l.date_effet, l.created_at limit 1) prem on true
  where public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie)
    and c.salaire_annuel is not null
    and not (prem.id is not null and prem.salaire_ancien is null);
  get diagnostics n_ecrit = row_count;

  if n_ecrit <> n_attendu then
    raise exception 'Amorçage annulé : % lignes écrites, % attendues.', n_ecrit, n_attendu;
  end if;
  raise notice 'Amorçage : % ligne(s) « Situation initiale » écrite(s).', n_ecrit;
end $$;

commit;

-- Contrôle (attendu : 0)
select count(*) as cdi_avec_salaire_sans_historique from public.contacts c
 where public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie) and c.salaire_annuel is not null
   and not exists (select 1 from public.contacts_remuneration_log l where l.contact_id = c.id);
