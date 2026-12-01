-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires — BLOC 1/3 : DIAGNOSTIC (lecture seule, rien n'est écrit)
-- Lancer : zsh ~/Pro/Jules/bin/macmini/crm-sql.sh db/69_historique_salaire_1_diagnostic.sql
-- Données sensibles : AUCUN montant individuel n'est affiché, seulement des comptes.
-- ══════════════════════════════════════════════════════════════════════

-- 1. Rien de la 69 n'existe encore (attendu : 0 partout).
select 'table contacts_remuneration_log' as objet, count(*) as existe
  from information_schema.tables where table_schema = 'public' and table_name = 'contacts_remuneration_log'
union all
select 'fonctions crm_*salaire*', count(*) from pg_proc
 where pronamespace = 'public'::regnamespace
   and proname in ('crm_modifier_salaire','crm_annuler_salaire_a_venir','crm_appliquer_salaires_echus',
                   'contacts_remuneration_filet','_crm_cjm_depuis_salaire','_crm_est_cdi','_crm_salaire_controle_acces')
union all
select 'trigger trg_contacts_remuneration_log', count(*) from pg_trigger
 where tgrelid = 'public.contacts'::regclass and tgname = 'trg_contacts_remuneration_log';

-- 2. Colonnes utilisées (attendu : 7 lignes ; id integer, salaire/cjm numeric, cjm_manuel boolean).
select column_name, data_type from information_schema.columns
 where table_schema = 'public' and table_name = 'contacts'
   and column_name in ('id','salaire_annuel','cjm','cjm_manuel','statut','ancien_statut','date_sortie')
 order by column_name;

-- 3. Triggers déjà posés sur contacts (pour savoir avec qui le filet cohabite).
select tgname, pg_get_triggerdef(oid) from pg_trigger
 where tgrelid = 'public.contacts'::regclass and not tgisinternal order by tgname;

-- 4. Périmètre de l'amorçage (comptes seulement).
select
  count(*) filter (where statut = 'Consultant CDI')                                         as cdi_actifs,
  count(*) filter (where statut = 'Consultant CDI' and salaire_annuel is not null)          as cdi_avec_salaire,
  count(*) filter (where statut = 'Consultant CDI' and salaire_annuel is null)              as cdi_sans_salaire,
  count(*) filter (where statut = 'Candidat' and ancien_statut = 'Consultant CDI' and date_sortie is not null
                     and salaire_annuel is not null)                                        as anciens_cdi_avec_salaire,
  count(*) filter (where statut = 'Consultant CDI' and salaire_annuel is not null and date_entree is null) as cdi_salaire_sans_date_entree,
  count(*) filter (where statut = 'Consultant CDI' and cjm_manuel)                          as cdi_cjm_manuel,
  count(*) filter (where statut = 'Consultant CDI' and salaire_annuel is not null and not cjm_manuel
                     and cjm is distinct from round(salaire_annuel / 215 * 1.7, 2))         as cdi_cjm_incoherent,
  count(*) filter (where statut not in ('Consultant CDI') and salaire_annuel is not null
                     and not (statut = 'Candidat' and ancien_statut = 'Consultant CDI'))    as non_cdi_avec_salaire
from public.contacts;

-- 5. Rôles des profils (le test intégré du bloc 2 a besoin d'au moins un commercial).
select role, count(*) from public.profiles group by role order by role;

-- 6. pg_cron absent (la tâche quotidienne passe donc par l'appli + le tick du Mac mini).
select count(*) as pg_cron_installe from pg_extension where extname = 'pg_cron';
