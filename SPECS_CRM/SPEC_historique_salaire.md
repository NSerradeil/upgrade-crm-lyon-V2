# SPEC : historique des salaires (fiche collaborateur) : V2 de l'onglet Agence

Statut : spécifiée, décisions tranchées le 2026-12-01, maquette `maquette_historique_salaire.html` VALIDÉE par Nicolas le 01/12/2026, puis codage en session CRM (demandé le 2026-12-01). Le point « Historique des changements de salaire/CJM
(`contacts_remuneration_log`) » était classé « Exclus (V2) » dans `SPEC_agence_effectifs.md` : on y est.

## Besoin (mots de Nicolas)
Pouvoir **mettre à jour le salaire** depuis la fiche du collaborateur : le **CJM se met à jour automatiquement**, et on **garde
l'historique des changements de salaire** (visible dans la fiche).

## État actuel
- `contacts.salaire_annuel` (brut annuel, CDI), `contacts.cjm` (= round(salaire / 215 × 1,7, 2)), `contacts.cjm_manuel` (CJM saisi à la main).
- Le salaire se modifie dans le formulaire Collaborateur ; l'ancienne valeur est **écrasée**, aucune trace.
- Photos existantes à ne pas toucher : `mission_periods.cjm_consultant`, `interco_imputations.cjm_snapshot`.

## Ce qu'on construit
### 1. Table `contacts_remuneration_log` (migration db/NN, 3 blocs + rollback : diagnostic, apply transactionnel, vérif)
| Colonne | Type | Rôle |
|---|---|---|
| `id` | uuid pk | |
| `contact_id` | uuid fk contacts (on delete cascade) | le collaborateur |
| `salaire_ancien` / `salaire_nouveau` | numeric(10,2) | brut annuel ; ancien null = première ligne |
| `cjm_ancien` / `cjm_nouveau` | numeric(10,2) | CJM avant / après |
| `cjm_manuel` | boolean | le CJM après était-il saisi à la main |
| `date_effet` | date | à partir de quand (défaut : aujourd'hui) |
| `motif` | text | libre : augmentation annuelle, promotion, rattrapage, correction de saisie… |
| `auteur_id` | uuid | qui a saisi (auth.uid()) |
| `created_at` | timestamptz default now() | |
Index (contact_id, date_effet desc). RLS : lecture = mêmes droits que la lecture du salaire (tous ceux qui voient l'onglet Agence,
décision Nicolas du 14/09) ; écriture uniquement par la fonction ci-dessous (pas d'INSERT direct).

### 2. Fonction `crm_modifier_salaire(p_contact, p_salaire, p_date_effet, p_motif)` (security definer, droits à vérifier en rôle commercial)
- Contrôle d'accès identique à l'UPDATE actuel de `contacts` (UPDATE tout commercial, partner scopé `is_my_consultant`).
- Une seule transaction : calcule le CJM (`round(p_salaire / 215 * 1.7, 2)`) sauf si `cjm_manuel` est vrai (alors CJM inchangé, signalé),
  met à jour `contacts`, insère la ligne de journal.
- Refuse : salaire ≤ 0, contact non CDI, salaire identique à l'actuel (pas de ligne vide).
- Droits des fonctions : EXECUTE authenticated + 009 + 92 + essai d'écriture en rôle commercial (leçon de l'incident `_norm` du 20/11).

### 3. Filet de sécurité (trigger sur `contacts`)
Tout changement de `salaire_annuel` qui n'arrive pas par la fonction (import, MCP, SQL à la main) crée quand même une ligne de journal
(motif « modification directe »). Ainsi l'historique n'a pas de trou.

### 4. Amorçage
Une ligne par CDI ayant déjà un salaire : `salaire_nouveau` = salaire actuel, `date_effet` = `date_entree`, motif « situation initiale
(reprise 12/2026) ». Dry-run puis GO avant apply.

### 5. Interface (fiche collaborateur, `index.html`, TabAgence)
- Le champ Salaire devient **lecture + bouton « Modifier le salaire »** : mini-formulaire (nouveau salaire, date d'effet, motif),
  **aperçu du nouveau CJM en direct**, confirmation. Le champ n'est plus modifiable en place (sinon on perd l'historique).
- Nouveau bloc **« Évolution »** sous Salaire/CJM : frise datée (date d'effet, ancien → nouveau, variation en %, CJM, motif, auteur),
  plus récente en haut, petit graphique si ≥ 3 points.
- Le CJM manuel reste possible (coche `cjm_manuel`) et est tracé dans le journal.

## Maquette
`SPECS_CRM/maquette_historique_salaire.html` (interactive, données d'exemple, style du CRM : Outfit, bleu nuit, ombre rouge, angles droits). Montre : salaire et CJM en grand + bouton « Modifier le salaire » ; formulaire avec aperçu avant/après en direct (salaire, CJM, variation en %) et message sur la date d'effet ; bloc « Évolution » = courbe en escalier + frise (Actuel, À venir en pointillé bleu, situation initiale) ; états « sans historique » et « CJM saisi à la main ». Une fois validée : la reprendre telle quelle dans `index.html` (TabAgence, fiche collaborateur).

## Décisions de Nicolas (01/12/2026), toutes tranchées
1. **Missions : NON.** Un changement de salaire ne recalcule PAS le CJM des `mission_periods` passées (elles gardent leur photo). Rien à coder de ce côté en V2.
2. **Date d'effet future : OUI.** Une augmentation peut être saisie à l'avance (ex. 1er janvier). Le journal garde la ligne avec sa date d'effet ; `contacts.salaire_annuel` et `cjm` ne changent qu'à la date d'effet : tâche quotidienne qui applique les lignes arrivées à échéance (même mécanique que les alertes de l'onglet Agence). Dans la frise, une ligne future est marquée « à venir ».
3. **Visibilité : tout le monde.** Salaire et historique visibles de tous ceux qui voient l'onglet Agence (règle du 14/09 inchangée).
4. **Salariés partis : OUI.** L'historique est conservé après la date de sortie (aucune purge, `on delete cascade` seulement si le contact est supprimé).

## Livraison (méthode CRM staged)
SQL en 3 blocs + rollback → staging → prod ; app en sous-livraisons : (a) migration + fonction + trigger + amorçage, (b) bloc « Évolution » en lecture, (c) bouton « Modifier le salaire ». Playwright smoke test à chaque étape. Session CRM dédiée, pas celle de Jules.

## Implémentation (01/12/2026, branche feat/historique-salaire, db/69) : écarts et ajouts par rapport au §1-5
- `contact_id` est en **bigint** (et non uuid) : `contacts.id` est un entier.
- Colonnes ajoutées au journal : `origine` (fonction / direct / creation / amorcage), `auteur_nom` (nom figé pour l'affichage),
  `applique_le` (null = « à venir »), `annule_le` / `annule_par`.
- `crm_annuler_salaire_a_venir(p_log)` : retirer une évolution future saisie par erreur (bouton « Annuler » sur la ligne « À venir »).
- Une seule évolution « à venir » à la fois par collaborateur ; date d'effet antérieure à la dernière évolution en place refusée.
- Tâche quotidienne : `crm_appliquer_salaires_echus()` (pas de pg_cron sur la base) appelée par l'appli au chargement et par le
  tick du Mac mini (`bin/crm-salaires-echus.sh`).
- Le filet trace aussi un changement de CJM seul sur un CDI (saisie manuelle / recalcul), conformément au §5 dernier point.
- Formulaire « Modifier » du contact : salaire en lecture seule dès qu'il est renseigné (renvoi vers la fiche) ; la création d'un
  collaborateur garde la saisie du salaire (tracée « saisie à la création de la fiche »).
