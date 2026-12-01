#!/bin/zsh
# db/69 — Tâche quotidienne : applique les évolutions de salaire « à venir » dont la date d'effet est arrivée.
# À installer SUR LE MAC MINI (base locale) APRÈS la pose de db/69 en prod :
#   cp bin/crm-salaires-echus.sh ~/bin/  (sur le mini) puis ajouter dans ~/bin/taches.txt :
#   00:20 tous /bin/zsh /Users/jules/bin/crm-salaires-echus.sh
# (launchd calendaire ne marche pas sur le mini : on passe par le tick.)
# L'appli fait aussi l'appel au chargement : ce script garantit l'application même si personne n'ouvre le CRM.
# Idempotent : sans ligne échue, la fonction renvoie 0 et n'écrit rien.
set -euo pipefail
n=$(/opt/homebrew/bin/docker exec -i supabase-db psql -U supabase_admin -d postgres -Atq -v ON_ERROR_STOP=1 \
      -c "select public.crm_appliquer_salaires_echus()")
print "$(date '+%F %T') salaires à échéance appliqués : ${n}"
