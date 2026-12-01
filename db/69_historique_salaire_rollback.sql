-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires — ROLLBACK
-- Retire le trigger filet, les fonctions et la table de journal.
-- ⚠️ L'historique saisi depuis la pose est PERDU (sauvegarde ci-dessous avant suppression).
-- Les salaires/CJM actuels de contacts NE sont PAS touchés (ils restent à leur dernière valeur appliquée).
-- Les évolutions « à venir » non encore appliquées ne s'appliqueront plus.
-- ⚠️ Remettre l'app d'avant (sans le bouton « Modifier le salaire ») AVANT ou JUSTE APRÈS ce rollback :
--    l'app 69 sans la base affiche un message d'erreur au clic, et l'historique vide.
-- ══════════════════════════════════════════════════════════════════════
begin;

-- Sauvegarde du journal (si la table existe), datée.
do $$ begin
  if to_regclass('public.contacts_remuneration_log') is not null then
    execute format('create table if not exists public.%I as table public.contacts_remuneration_log',
                   '_rem_log_bak_' || to_char(now(), 'YYYYMMDD_HH24MI'));
  end if;
end $$;

drop trigger if exists trg_contacts_remuneration_log on public.contacts;
drop function if exists public.contacts_remuneration_filet();
drop function if exists public.crm_appliquer_salaires_echus();
drop function if exists public.crm_annuler_salaire_a_venir(uuid);
drop function if exists public.crm_modifier_salaire(bigint, numeric, date, text);
drop function if exists public._crm_salaire_controle_acces(bigint);
drop function if exists public._crm_est_cdi(text, text, date);
drop function if exists public._crm_cjm_depuis_salaire(numeric);
drop table if exists public.contacts_remuneration_log;

commit;

-- Vérif (attendu : 0 / 0)
select count(*) as table_restante from information_schema.tables where table_schema='public' and table_name='contacts_remuneration_log';
select count(*) as trigger_restant from pg_trigger where tgrelid='public.contacts'::regclass and tgname='trg_contacts_remuneration_log';
