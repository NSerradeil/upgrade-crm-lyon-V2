-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires — BLOC 3/3 : VÉRIFICATION (lecture seule)
-- Lancer après le bloc 2 (et après l'amorçage pour la partie 4).
-- ══════════════════════════════════════════════════════════════════════

-- 1. Objets posés (attendu : 1 / 7 / 1).
select 'table' as objet, count(*) as n from information_schema.tables
 where table_schema = 'public' and table_name = 'contacts_remuneration_log'
union all
select 'fonctions', count(*) from pg_proc where pronamespace = 'public'::regnamespace
   and proname in ('crm_modifier_salaire','crm_annuler_salaire_a_venir','crm_appliquer_salaires_echus',
                   'contacts_remuneration_filet','_crm_cjm_depuis_salaire','_crm_est_cdi','_crm_salaire_controle_acces')
union all
select 'trigger filet', count(*) from pg_trigger
 where tgrelid = 'public.contacts'::regclass and tgname = 'trg_contacts_remuneration_log';

-- 2. Droits (attendu : authenticated t t t, anon f f f ; table : authenticated SELECT seulement).
select r.rolname,
  has_function_privilege(r.rolname, 'public.crm_modifier_salaire(bigint,numeric,date,text)', 'execute') as modifier,
  has_function_privilege(r.rolname, 'public.crm_annuler_salaire_a_venir(uuid)', 'execute')               as annuler,
  has_function_privilege(r.rolname, 'public.crm_appliquer_salaires_echus()', 'execute')                  as appliquer,
  has_table_privilege(r.rolname, 'public.contacts_remuneration_log', 'select')                           as lire_journal,
  has_table_privilege(r.rolname, 'public.contacts_remuneration_log', 'insert')                           as ecrire_journal
from pg_roles r where r.rolname in ('authenticated','anon') order by 1;

-- 3. RLS active + une seule policy (lecture).
select relrowsecurity as rls_active,
  (select count(*) from pg_policy where polrelid = 'public.contacts_remuneration_log'::regclass) as nb_policies
from pg_class where oid = 'public.contacts_remuneration_log'::regclass;

-- 4. Après amorçage : chaque CDI avec salaire a au moins une ligne (attendu : 0 manquant).
select count(*) as cdi_avec_salaire_sans_historique from public.contacts c
 where public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie) and c.salaire_annuel is not null
   and not exists (select 1 from public.contacts_remuneration_log l where l.contact_id = c.id);

-- 5. Répartition du journal (comptes seulement).
select origine, (applique_le is null and annule_le is null) as a_venir, count(*)
  from public.contacts_remuneration_log group by 1, 2 order by 1, 2;

-- 6. Lignes à venir échues non appliquées (attendu : 0 après le passage du tick).
select count(*) as echues_non_appliquees from public.contacts_remuneration_log
 where applique_le is null and annule_le is null and date_effet <= (now() at time zone 'Europe/Paris')::date;
