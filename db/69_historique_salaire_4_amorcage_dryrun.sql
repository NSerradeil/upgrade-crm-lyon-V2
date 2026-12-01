-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires — AMORÇAGE, ÉTAPE A : DRY-RUN (lecture seule, rien n'est écrit)
-- À lancer APRÈS le bloc 2. Montre ce que l'étape B (_5_amorcage_apply) écrirait. GO de Nicolas avant B.
-- Règle (spec §4) : une ligne « Situation initiale (reprise 12/2026) » par CDI (actif ou sorti) ayant un salaire,
--   date d'effet = date d'entrée (à défaut : date de création de la fiche),
--   salaire = le salaire AVANT la première évolution déjà tracée s'il y en a une, sinon le salaire actuel.
-- Un CDI dont l'historique commence déjà (ligne de création, ou amorçage déjà fait) n'est pas touché.
-- Données sensibles : agrégats seulement.
-- ══════════════════════════════════════════════════════════════════════

with cible as (
  select c.id, c.date_entree, c.created_at,
         coalesce(c.date_entree, c.created_at::date) as date_effet,
         prem.salaire_ancien as sal_avant_premiere, prem.cjm_ancien as cjm_avant_premiere,
         c.salaire_annuel, c.cjm, c.cjm_manuel,
         prem.id is not null as a_deja_des_lignes,
         prem.salaire_ancien is null and prem.id is not null as historique_deja_commence
  from public.contacts c
  left join lateral (
    select l.id, l.salaire_ancien, l.cjm_ancien from public.contacts_remuneration_log l
     where l.contact_id = c.id and l.annule_le is null
     order by l.date_effet, l.created_at limit 1) prem on true
  where public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie)
    and c.salaire_annuel is not null
)
select
  count(*)                                                       as cdi_avec_salaire,
  count(*) filter (where not historique_deja_commence)           as lignes_qui_seraient_creees,
  count(*) filter (where historique_deja_commence)               as deja_amorces_ignores,
  count(*) filter (where a_deja_des_lignes and not historique_deja_commence) as partent_du_salaire_avant_1re_evolution,
  count(*) filter (where not historique_deja_commence and date_entree is null) as date_effet_par_defaut_creation_fiche,
  min(date_effet) filter (where not historique_deja_commence)    as date_effet_min,
  max(date_effet) filter (where not historique_deja_commence)    as date_effet_max,
  count(*) filter (where not historique_deja_commence and date_effet > (now() at time zone 'Europe/Paris')::date) as date_effet_future_anormale,
  round(avg(coalesce(sal_avant_premiere, salaire_annuel)) filter (where not historique_deja_commence), -3) as salaire_moyen_arrondi_k
from cible;
