# Déploiement — Upgrade CRM Lyon V2

Runbook du déploiement. **À lire avant tout déploiement** (créé le 2026-06-27, après avoir
constaté qu'aucune doc n'existait).

## Architecture en couches (tout n'a pas besoin d'un « déploiement »)

| Couche | Où ça vit | Comment ça devient « live » |
|---|---|---|
| **Données** | Supabase (PostgreSQL + PostgREST + RLS) | **Immédiat.** Toute écriture (app, MCP, SQL Editor) est live tout de suite. Aucun commit/déploiement. |
| **Schéma DB** (tables, RLS, migrations) | Supabase, géré **à la main** | Depuis le 08/10 (base sur le Mac mini) : `zsh ~/Pro/Jules/bin/macmini/crm-sql.sh db/XX.sql` (Studio en repli). Les fichiers `db/` sont versionnés pour la traçabilité, mais ne s'appliquent PAS tout seuls. |
| **App web** (`index.html`, PWA mono-fichier) | GitHub Pages | **Push sur `main`** → workflow `pages-build-deployment` rebuild auto. URL : https://nserradeil.github.io/upgrade-crm-lyon-V2/ |
| **Serveur MCP** (`../upgrade-crm-mcp-src/server/index.mjs`) | Local, **PAS un dépôt git** | Sauver le fichier ; le process MCP le charge au (re)démarrage de la session Claude. Rien à pousser. |

### Notes de version — Serveur MCP
- **8.29.0 (06/10/2026)** : pipeline prospect renommé. « Qualifié » devient « RDV effectué », « En veille » devient « À relancer », « Perdu » est fusionné dans « Ne pas recontacter » (verrou conservé, `motif_perte` facultatif). Campagnes : le motif de sortie `profil` pose « Ne pas recontacter » (GO) avec le motif « Pas le bon interlocuteur ». Migration `db/56_pipeline_prospect_renommage.sql`.
- **8.28.0 (30/09/2026)** : garde-fou trio des campagnes. `agent_mission_create` (kind=campagne) crée dans le même geste les trois missions récurrentes enfants (alimentation, envois, lecture) ; sortie explicite `sans_trio` (motif obligatoire, `config.sans_trio`). Nouveau `server/campagne-trio.mjs`. Aucune migration. Détecteur côté Jules : `bin/jules-campagnes-trio-check.py` (bilan santé).
- **8.24.0 (23/09/2026)** : le scan des plateformes devient une CAMPAGNE. `agent_sequence_upsert` accepte `target_kind='plateforme'` (+ `cadence_jours`, `heure_passage`, `playbook_path`, `resume_at`, statut `paused`) ; nouveaux outils `agent_sequence_passage` (enregistrer UN passage de scan : étape atteinte, besoins vus/nouveaux, motif obligatoire sous le gate de couverture) et `agent_scan_stats` (stat par plateforme, matière de la proposition d'ajustement de cadence). `agent_sequence_due_today` rappelle d'abord les pauses arrivées à terme et couvre désormais les plateformes.
- **8.20.0 (18/09/2026)** : `agent_event_list` — lecture filtrée du journal `agent_events` (mission_id/task_id/sequence_id, kinds, since/until, limit≤500), en complément d'`agent_event_log` (écriture) et `agent_status` (derniers N tous sujets). Sert au brief (envoyés hier, acceptations, alertes quota) et à tout récap de campagne.
- **8.19.0 (18/09/2026)** : garde anti-doublon de missions — `agent_mission_create` (kind=oneshot) refuse de créer une mission proche d'une mission existante (surtout done/cancelled) et propose de la rouvrir ; `force:true` pour créer quand même. Nouveau fichier `server/agent-similar.mjs` (normalizeTitle/similarity/findSimilar).
- **8.18.0 (17/09/2026)** : outils MCP `agent_*` (noyau d'état Jules) — fichier `server/agent-tools.mjs`.

### Migrations à appliquer (en ordre)
- 🟢 `db/69_historique_salaire_{1_diagnostic,2_apply,3_verif,4_amorcage_dryrun,5_amorcage_apply,rollback}.sql` (01/12/2026) — historique des salaires (fiche collaborateur, onglet Agence) : table `contacts_remuneration_log`, fonctions `crm_modifier_salaire`, `crm_annuler_salaire_a_venir`, `crm_appliquer_salaires_echus`, trigger filet `trg_contacts_remuneration_log` (trace tout changement direct de salaire/CJM d'un CDI). Ne modifie ni policy ni trigger existant. **Ordre : bloc 1 → bloc 2 (auto-testé, tout ou rien, écrit en rôle commercial) → dry-run 4 → GO Nicolas → amorçage 5 → bloc 3, PUIS pousser l'app** (l'app 69 verrouille le salaire dans « Modifier » : sans la base, le bouton « Modifier le salaire » répondrait « la base n'a pas encore reçu la mise à jour »). Puis installer la tâche quotidienne sur le mini : `bin/crm-salaires-echus.sh` dans `~/bin/` + ligne `00:20 tous /bin/zsh /Users/jules/bin/crm-salaires-echus.sh` dans `~/bin/taches.txt` (l'appli applique aussi les échéances au chargement). Le MCP n'a pas besoin de suivre (ses écritures de salaire sont tracées par le filet) ; un outil MCP `crm_modifier_salaire` serait un plus.
- 🔴 `db/60_suppression_archive_{1_diagnostic,2_apply,3_verif,rollback}.sql` (05/11/2026) — suppression par le responsable avec corbeille (comptes + contacts) : tables `corbeille` / `corbeille_journal`, fonctions `supprimer_fiche`, `restaurer_fiche`, `purger_corbeille`, `purger_corbeille_auto` (12 mois, à brancher sur le tick du mini), politique `delete_contacts` réduite à l'admin, garde `trg_garde_suppression_directe` (erreur claire sur un DELETE direct d'un non-admin), garde `trg_garde_detachement` (un non-admin ne vide plus en masse, ni hors de l'appli, le lien contact/compte de l'historique, des tâches, candidatures, besoins et missions : neutralise les suppressions du connecteur 8.34). **Ordre inverse de d'habitude : pousser l'app D'ABORD, puis appliquer le bloc 2 dans la foulée** (l'ancienne app efface l'historique d'un contact avant de tenter de le supprimer ; l'app nouvelle sans la base affiche seulement « fonction introuvable »). Puis faire recharger la page à l'équipe. Bloc 2 auto-testé (22 notices OK, tout ou rien). Contrôle après mise en ligne : en commercial, vider le contact d'une de ses tâches dans l'appli doit passer. Le connecteur MCP 8.34.0 doit suivre (lot 3) : voir la spec `SPECS_CRM/2026-11-05-suppression-responsable-archive.md` § 7.
- 🟢 `db/59_transfert_responsabilite_{1_diagnostic,2_apply,3_verif,rollback}.sql` (02/11/2026) — bouton « Changer de responsable » sur un contact ou un compte, pour son responsable actuel (et l'admin). Ajoute la fonction `transferer_responsabilite` + le journal `transferts_responsabilite` ; ne modifie ni policy ni trigger existant. **À appliquer AVANT de pousser l'app** : sans elle, le bouton s'affiche mais le transfert échoue avec un message d'erreur (rien de cassé). Bloc 2 auto-testé (notices OK T1 à T8, tout ou rien).
- 🔴 `db/56_pipeline_prospect_renommage.sql` (06/10/2026) — renomme/fusionne les étapes du pipeline prospect (données seulement, sauvegarde dans `_pipeline_renommage_20261006`) + trigger de transition `trg_contacts_etape_legacy` (traduit les anciens libellés écrits par un vieux client ; à supprimer quand le MCP 8.29.0 est installé partout). **À appliquer dans la même fenêtre que le push de l'app** et la réinstallation du `.mcpb` 8.29.0.
- `db/20_agence.sql` — onglet Agence : colonnes collaborateur sur `contacts` (date_entree, date_sortie, salaire_annuel, cjm_manuel, statut_rh, statut_rh_depuis, type_presta, manager_trigramme), `profiles.partner_lead`, `is_my_consultant()` élargi. **À appliquer AVANT de pousser l'app** (le `select` de `fetchAll` référence les nouvelles colonnes → 400 sinon).
- ⚠️ `agence-calc.js` doit être poussé AVEC `index.html` (dépendance dure du shell : 404 = écran blanc).
- `db/47_domaine_task_types.sql` (22/09/2026) — colonne `agent_task_types.domaine` (linkedin/plateformes/autre) : permet au scheduler Jules de paralleliser les taches navigateur par domaine au lieu d'un verrou global (`bin/jules-scheduler.py`). A appliquer avant de deployer le scheduler cote domaine — sans elle, `agent_task_types.domaine` est absent et le scheduler retombe sur le comportement « un seul domaine a la fois » (safe, mais pas de gain de parallelisme).

- 🔴 `db/48_agent_sequences_pause.sql` (23/09/2026) — statut `paused` + colonne `resume_at` sur `agent_sequences`, et fonction `agent_sequences_reprendre_dues()` (fin de pause automatique). **À appliquer AVANT de pousser l'app** : sans elle, le bouton ⏸ de la barre de transport des personnes suivies échoue sur la contrainte `agent_sequences_statut_check` (message d'erreur propre, rien de cassé, mais la pause est inopérante) et l'appel RPC de reprise est ignoré en silence.

- 🔴 `db/49_agent_sequences_plateforme.sql` (23/09/2026) — **le scan devient une campagne**. Élargit `agent_sequences.target_kind` à `'plateforme'`, ajoute le cycle d'étapes par type de cible (`agent_sequence_patterns`), la cadence/heure/playbook propres à chaque séquence, la table de rendement `agent_sequence_passages` (+ trigger qui fait avancer et replanifier la séquence), la fonction `agent_scan_stats(p_jours)`, les types de tâches `scan.plateforme` / `scan.recap`, et **seede la campagne « Veille plateformes » et ses 22 séquences** depuis `routines/scan-plateformes/platforms.json` (toutes quotidiennes, heures étalées 07h40→11h00 ; AXA XL seedée `stopped` avec son motif). Idempotente, et **ne touche aucune séquence de personne** (contrainte élargie, colonnes nullables, encodage d'étape des personnes inchangé). **À appliquer AVANT de pousser l'app** : sans elle, le cockpit affiche « Personnes suivies » et rien de plus (aucune séquence de plateforme n'existe), et le scheduler journalise « migration db/49 appliquée ? » sans rien casser.

- 🔴 `db/50_agent_tasks_sans_cr.sql` (25/09/2026) — nouveau statut `sans_cr` sur `agent_tasks` (worker sorti rc=0 sans avoir appelé `agent_task_done`, distinct de `done`/`failed`). **À appliquer avant de déployer le scheduler qui l'écrit** (`bin/jules-scheduler.py`) : sans elle, la clôture d'une tâche sortie en silence échoue sur `agent_tasks_statut_check` (le scheduler journalise l'erreur, la tâche reste `claimed` jusqu'à reprise du bail — rien de cassé, juste pas de correctif actif).

## Déployer l'app (le seul vrai « déploiement »)

GitHub Pages sert depuis **`main`**, path `/`. ⚠️ **Toujours partir de `origin/main` à jour** :
le repo reçoit des commits « staging: preview CRM » fréquents — une branche locale vieille
de quelques jours peut être loin derrière (piège vécu le 27/06 : base périmée de 32 commits).

```bash
cd upgrade-crm-lyon-V2
git fetch origin && git checkout main && git reset --hard origin/main   # repartir de la prod À JOUR
# ... appliquer les changements sur index.html ...
git add index.html db/ DEPLOY.md
git commit -m "..."
git push origin main                  # déclenche pages-build-deployment
```

⚠️ `git reset --hard` **supprime les fichiers non encore commités** (db/, etc.) — committer ou
sauvegarder AVANT. (Autre piège vécu le 27/06.)

Build : ~1-2 min. Suivre : `gh run list --repo NSerradeil/upgrade-crm-lyon-V2 --limit 3`.

### 🔴 RÈGLE (Nicolas, 29/06) : LOCAL D'ABORD, JAMAIS DE PUSH DIRECT EN PROD
Tout changement de `index.html` se valide **en local AVANT le push sur `main`** :
1. servir en local (`python3 -m http.server`), ouvrir l'app, vérifier visuellement le changement ;
2. **soumettre la preview à Nicolas** (URL localhost ou screenshot) et **attendre son OK** ;
3. **seulement après**, `git push origin main` (= prod, live immédiat).
Il n'y a pas de staging GitHub Pages (Pages ne sert que `main`) → la preview locale EST l'étape de validation.

### Vérifier AVANT de pousser (pas de tests auto)
Aucun framework de test. `index.html` est un mono-fichier React compilé par **Babel standalone
en navigateur** → une erreur de syntaxe JSX casse TOUTE l'app (écran blanc). Donc avant push :
```bash
python3 -m http.server 8799    # dans upgrade-crm-lyon-V2/
# ouvrir http://localhost:8799/index.html, vérifier la console :
#   - une SyntaxError / "Unexpected token" Babel = FATAL, ne pas pousser
#   - la note "[BABEL] code generator has deoptimised ... exceeds 500KB" = bénigne (normale)
# confirmer que la page de connexion s'affiche (React monté).
```

### ⚠️ Cache service-worker (PWA)
`service-worker.js` met l'app en cache. Après un déploiement, un simple refresh ne suffit pas
toujours : **hard refresh** (Cmd+Shift+R) ou recharger 2×. PWA installée sur mobile : fermer/rouvrir.

## Staging (convention historique)

Une branche `staging` existe + des commits « staging: preview CRM (timestamp) » faits à la main.
Un SPEC mentionne `bash supabase/deploy_staging.sh` (règle « staging uniquement, jamais main »)
**mais ce script n'existe pas dans le repo** (référence morte). Pas de pipeline staging
automatisé à ce jour, et GitHub Pages ne déploie que `main`.

## Règle projet
Pas de commit/push sans demande explicite de Nicolas.

## Changer de backend (config.json)

L'appli et le connecteur MCP (8.30.0+) lisent l'adresse et la clé publique du backend dans `config.json`, publié à côté de `index.html` (GitHub Pages). Pour basculer : modifier `supabase_url` et `supabase_key` dans ce fichier, commit, push. Les valeurs d'origine (cloud) restent en repli dans `index.html` et `server/backend-config.mjs`. Les variables d'environnement `SUPABASE_URL` / `SUPABASE_ANON_KEY` priment pour le MCP.
