-- ══════════════════════════════════════════════════════════════════════
-- 69 — Historique des salaires (fiche collaborateur, onglet Agence) — 01/12/2026
-- Spec : SPECS_CRM/SPEC_historique_salaire.md (décisions de Nicolas du 01/12 incluses)
-- BLOC 2/3 — APPLY (transactionnel, auto-testé, tout ou rien)
--
-- CE QUE ÇA AJOUTE (aucune table existante n'est modifiée, aucune donnée existante n'est réécrite) :
--   1. Table `contacts_remuneration_log` : une ligne par changement de salaire (ou de CJM d'un CDI).
--      Lecture : admin, commercial, partner (= tous ceux qui voient l'onglet Agence, règle du 14/09).
--      Écriture : AUCUNE en direct ; seulement par les fonctions ci-dessous et le trigger filet.
--   2. `crm_modifier_salaire(p_contact, p_salaire, p_date_effet, p_motif)` : la porte normale.
--      - date d'effet ≤ aujourd'hui (heure de Paris) : contacts.salaire_annuel + cjm mis à jour tout de suite ;
--      - date d'effet future : la ligne est gardée « à venir », la fiche ne bouge pas avant la date.
--   3. `crm_annuler_salaire_a_venir(p_log)` : retirer une évolution future saisie par erreur.
--   4. `crm_appliquer_salaires_echus()` : applique les lignes « à venir » arrivées à échéance.
--      Appelée par l'appli au chargement (comme les alertes Agence) ET par le tick quotidien du Mac mini.
--      Idempotente : sans ligne échue, elle ne fait rien.
--   5. Trigger filet `trg_contacts_remuneration_log` (AFTER INSERT/UPDATE sur contacts) : tout changement
--      de salaire qui n'arrive pas par la fonction (ancien formulaire, MCP, import, SQL) est quand même tracé.
--
-- CE QUI NE BOUGE PAS (décision Nicolas n°1) : mission_periods.cjm_consultant, interco_imputations.cjm_snapshot.
-- Les policies de `contacts` et ses 3 triggers existants : inchangés.
--
-- DROITS : les fonctions sont dans le schéma public (comme transferer_responsabilite, db/59) : 009/92 (schéma
-- jules) ne les touchent pas. EXECUTE explicite à authenticated (+ service_role), retiré à anon/public.
-- Le trigger est SECURITY DEFINER : un commercial qui écrit contacts n'a besoin d'aucun droit sur le journal.
-- Les tests ci-dessous écrivent SOUS LE RÔLE authenticated d'un commercial (leçon de l'incident _norm du 20/11).
--
-- Lancer (superuser, arrêt à la 1re erreur, relance PostgREST) :
--   zsh ~/Pro/Jules/bin/macmini/crm-sql.sh db/69_historique_salaire_2_apply.sql
-- Puis l'amorçage (dry-run d'abord) : db/69_historique_salaire_4_amorcage_dryrun.sql, puis _5_amorcage_apply.sql
-- Retour arrière : db/69_historique_salaire_rollback.sql
-- ══════════════════════════════════════════════════════════════════════

begin;

-- ─── 1. Journal ───
create table if not exists public.contacts_remuneration_log (
  id               uuid        primary key default gen_random_uuid(),
  contact_id       bigint      not null references public.contacts(id) on delete cascade,
  salaire_ancien   numeric(10,2),                       -- null = première ligne connue
  salaire_nouveau  numeric(10,2),                       -- null seulement si un salaire a été effacé en direct
  cjm_ancien       numeric(10,2),
  cjm_nouveau      numeric(10,2),
  cjm_manuel       boolean     not null default false,  -- le CJM « après » était-il saisi à la main
  date_effet       date        not null default ((now() at time zone 'Europe/Paris')::date),
  motif            text,
  origine          text        not null default 'fonction'
                   check (origine in ('fonction','direct','creation','amorcage')),
  auteur_id        uuid,                                -- auth.uid() de la saisie (null = système / SQL)
  auteur_nom       text,                                -- nom figé au moment de la saisie (affichage)
  applique_le      timestamptz,                         -- null = « à venir » (date d'effet future)
  annule_le        timestamptz,
  annule_par       uuid,
  created_at       timestamptz not null default now()
);
create index if not exists contacts_remuneration_log_contact_idx
  on public.contacts_remuneration_log (contact_id, date_effet desc, created_at desc);
create index if not exists contacts_remuneration_log_a_venir_idx
  on public.contacts_remuneration_log (date_effet) where applique_le is null and annule_le is null;

comment on table public.contacts_remuneration_log is
  'db/69 : historique des salaires/CJM des collaborateurs. Écrit UNIQUEMENT par crm_modifier_salaire, '
  'crm_appliquer_salaires_echus, crm_annuler_salaire_a_venir et le trigger filet trg_contacts_remuneration_log.';

alter table public.contacts_remuneration_log enable row level security;
revoke all on public.contacts_remuneration_log from anon, authenticated;
grant select on public.contacts_remuneration_log to authenticated;
grant select, insert, update, delete on public.contacts_remuneration_log to service_role;

drop policy if exists contacts_remuneration_log_lecture on public.contacts_remuneration_log;
create policy contacts_remuneration_log_lecture on public.contacts_remuneration_log
  for select to authenticated
  using (get_my_role() = any (array['admin','commercial','partner']));
-- Aucune policy INSERT/UPDATE/DELETE : seules les fonctions (propriétaires de la table) y écrivent.


-- ─── 2. Helpers internes ───
create or replace function public._crm_cjm_depuis_salaire(p_salaire numeric)
returns numeric language sql immutable as $$
  select case when p_salaire is null then null else round(p_salaire / 215 * 1.7, 2) end;
$$;

-- Le contact est-il (ou était-il, s'il est sorti) un CDI ? Même règle que AgenceCalc.statutAgence.
create or replace function public._crm_est_cdi(p_statut text, p_ancien_statut text, p_date_sortie date)
returns boolean language sql immutable as $$
  select p_statut = 'Consultant CDI'
      or (p_statut = 'Candidat' and p_ancien_statut = 'Consultant CDI' and p_date_sortie is not null);
$$;

-- Droit d'écrire le salaire de ce contact : identique à l'UPDATE de contacts (admin/commercial tous,
-- partner seulement ses consultants via is_my_consultant). Lève une exception sinon. Renvoie le nom de l'auteur.
create or replace function public._crm_salaire_controle_acces(p_contact bigint)
returns text language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v_uid uuid := auth.uid(); v_nom text; v_role text;
begin
  if v_uid is null then
    raise exception 'Salaire : aucune session utilisateur (connexion requise).' using errcode = 'P0001';
  end if;
  select p.nom, p.role into v_nom, v_role from public.profiles p where p.id = v_uid;
  if v_role is null or v_role not in ('admin','commercial','partner') then
    raise exception 'Salaire : réservé aux commerciaux, partners et à l''administration.' using errcode = 'P0001';
  end if;
  if v_role = 'partner' and not public.is_my_consultant(p_contact) then
    raise exception 'Salaire : ce collaborateur n''est pas dans ton périmètre de partner.' using errcode = 'P0001';
  end if;
  return v_nom;
end $$;
revoke all on function public._crm_salaire_controle_acces(bigint) from public, anon, authenticated;


-- ─── 3. La porte normale : crm_modifier_salaire ───
create or replace function public.crm_modifier_salaire(
  p_contact bigint, p_salaire numeric, p_date_effet date default null, p_motif text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_auj      date := (now() at time zone 'Europe/Paris')::date;
  v_date     date := coalesce(p_date_effet, (now() at time zone 'Europe/Paris')::date);
  v_nom      text;
  c          record;
  v_cjm_new  numeric;
  v_derniere date;
  v_prevue   record;
  v_id       uuid;
  v_motif    text := nullif(trim(coalesce(p_motif, '')), '');
begin
  v_nom := public._crm_salaire_controle_acces(p_contact);

  select id, statut, ancien_statut, date_sortie, salaire_annuel, cjm, cjm_manuel
    into c from public.contacts where id = p_contact for update;
  if not found then
    raise exception 'Salaire : collaborateur % introuvable.', p_contact using errcode = 'P0001';
  end if;
  if not public._crm_est_cdi(c.statut, c.ancien_statut, c.date_sortie) then
    raise exception 'Salaire : seul un collaborateur CDI a un salaire (statut actuel : %).', coalesce(c.statut, '—')
      using errcode = 'P0001';
  end if;
  if p_salaire is null or p_salaire <= 0 then
    raise exception 'Salaire : le montant doit être supérieur à 0.' using errcode = 'P0001';
  end if;
  if p_salaire >= 100000000 then
    raise exception 'Salaire : montant hors limites.' using errcode = 'P0001';
  end if;
  if round(p_salaire, 2) = c.salaire_annuel then
    raise exception 'Salaire : ce montant est déjà le salaire actuel.' using errcode = 'P0001';
  end if;

  -- Pas d'évolution datée AVANT la dernière déjà en place (l'historique resterait incohérent).
  select max(date_effet) into v_derniere from public.contacts_remuneration_log
   where contact_id = p_contact and applique_le is not null and annule_le is null and salaire_nouveau is not null;
  if v_derniere is not null and v_date < v_derniere then
    raise exception 'Salaire : la date d''effet (%) est antérieure à la dernière évolution enregistrée (%).',
      to_char(v_date, 'DD/MM/YYYY'), to_char(v_derniere, 'DD/MM/YYYY') using errcode = 'P0001';
  end if;

  -- Une seule évolution « à venir » à la fois : plus simple à lire, et pas d'ordre ambigu.
  if v_date > v_auj then
    select id, date_effet into v_prevue from public.contacts_remuneration_log
     where contact_id = p_contact and applique_le is null and annule_le is null limit 1;
    if found then
      raise exception 'Salaire : une évolution est déjà prévue le % ; annule-la d''abord pour en saisir une autre.',
        to_char(v_prevue.date_effet, 'DD/MM/YYYY') using errcode = 'P0001';
    end if;
  end if;

  v_cjm_new := case when c.cjm_manuel then c.cjm else public._crm_cjm_depuis_salaire(p_salaire) end;

  if v_date <= v_auj then
    -- Application immédiate. Le drapeau dit au trigger filet de ne pas doubler la ligne.
    perform set_config('crm.salaire_via_fonction', 'on', true);
    update public.contacts set salaire_annuel = round(p_salaire, 2), cjm = v_cjm_new, updated_at = now()
     where id = p_contact;
    perform set_config('crm.salaire_via_fonction', '', true);
  end if;

  insert into public.contacts_remuneration_log
    (contact_id, salaire_ancien, salaire_nouveau, cjm_ancien, cjm_nouveau, cjm_manuel, date_effet, motif,
     origine, auteur_id, auteur_nom, applique_le)
  values
    (p_contact, c.salaire_annuel, round(p_salaire, 2), c.cjm, v_cjm_new, c.cjm_manuel, v_date, v_motif,
     'fonction', auth.uid(), v_nom, case when v_date <= v_auj then now() end)
  returning id into v_id;

  return jsonb_build_object('id', v_id, 'contact_id', p_contact, 'a_venir', v_date > v_auj,
    'date_effet', v_date, 'cjm_manuel', c.cjm_manuel, 'cjm_inchange', c.cjm_manuel);
end;
$$;
comment on function public.crm_modifier_salaire(bigint, numeric, date, text) is
  'db/69 : modifie le salaire d''un CDI (CJM recalculé sauf CJM manuel), trace la ligne d''historique. '
  'Date d''effet future = ligne « à venir », appliquée par crm_appliquer_salaires_echus().';
revoke all on function public.crm_modifier_salaire(bigint, numeric, date, text) from public, anon;
grant execute on function public.crm_modifier_salaire(bigint, numeric, date, text) to authenticated, service_role;


-- ─── 4. Annuler une évolution à venir ───
create or replace function public.crm_annuler_salaire_a_venir(p_log uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare l record;
begin
  select id, contact_id, applique_le, annule_le into l
    from public.contacts_remuneration_log where id = p_log for update;
  if not found then
    raise exception 'Salaire : évolution introuvable.' using errcode = 'P0001';
  end if;
  perform public._crm_salaire_controle_acces(l.contact_id);
  if l.applique_le is not null then
    raise exception 'Salaire : cette évolution est déjà appliquée ; saisis plutôt un nouveau salaire.' using errcode = 'P0001';
  end if;
  if l.annule_le is not null then
    raise exception 'Salaire : cette évolution est déjà annulée.' using errcode = 'P0001';
  end if;
  update public.contacts_remuneration_log set annule_le = now(), annule_par = auth.uid() where id = p_log;
  return jsonb_build_object('id', p_log, 'annule', true);
end;
$$;
revoke all on function public.crm_annuler_salaire_a_venir(uuid) from public, anon;
grant execute on function public.crm_annuler_salaire_a_venir(uuid) to authenticated, service_role;


-- ─── 5. Tâche quotidienne : appliquer les lignes arrivées à échéance ───
create or replace function public.crm_appliquer_salaires_echus()
returns integer
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_auj date := (now() at time zone 'Europe/Paris')::date;
  l record; c record; v_cjm numeric; n integer := 0;
begin
  for l in select id, contact_id, salaire_nouveau from public.contacts_remuneration_log
            where applique_le is null and annule_le is null and date_effet <= v_auj
            order by date_effet, created_at
            for update skip locked
  loop
    select salaire_annuel, cjm, cjm_manuel into c from public.contacts where id = l.contact_id for update;
    v_cjm := case when c.cjm_manuel then c.cjm else public._crm_cjm_depuis_salaire(l.salaire_nouveau) end;
    perform set_config('crm.salaire_via_fonction', 'on', true);
    update public.contacts set salaire_annuel = l.salaire_nouveau, cjm = v_cjm, updated_at = now()
     where id = l.contact_id;
    perform set_config('crm.salaire_via_fonction', '', true);
    -- « avant » = la situation réelle au moment où l'évolution s'applique.
    update public.contacts_remuneration_log
       set applique_le = now(), salaire_ancien = c.salaire_annuel, cjm_ancien = c.cjm,
           cjm_nouveau = v_cjm, cjm_manuel = c.cjm_manuel
     where id = l.id;
    n := n + 1;
  end loop;
  return n;
end;
$$;
comment on function public.crm_appliquer_salaires_echus() is
  'db/69 : applique les évolutions de salaire « à venir » dont la date d''effet est arrivée. Idempotente. '
  'Appelée par l''appli au chargement et par le tick quotidien du Mac mini.';
revoke all on function public.crm_appliquer_salaires_echus() from public, anon;
grant execute on function public.crm_appliquer_salaires_echus() to authenticated, service_role;


-- ─── 6. Filet : tout changement direct de salaire (ou de CJM d'un CDI) est tracé ───
create or replace function public.contacts_remuneration_filet()
returns trigger
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_uid uuid := auth.uid(); v_nom text; v_origine text; v_motif text;
begin
  if coalesce(current_setting('crm.salaire_via_fonction', true), '') = 'on' then
    return new;   -- la fonction écrit sa propre ligne
  end if;

  if tg_op = 'INSERT' then
    if new.salaire_annuel is null then return new; end if;
    v_origine := 'creation'; v_motif := 'saisie à la création de la fiche';
  else
    if new.salaire_annuel is distinct from old.salaire_annuel then
      v_origine := 'direct'; v_motif := 'modification directe';
    elsif (new.cjm is distinct from old.cjm or new.cjm_manuel is distinct from old.cjm_manuel)
          and public._crm_est_cdi(new.statut, new.ancien_statut, new.date_sortie) then
      v_origine := 'direct';
      v_motif := case when new.cjm_manuel then 'CJM saisi à la main' else 'CJM recalculé depuis le salaire' end;
    else
      return new;
    end if;
  end if;

  if v_uid is not null then select nom into v_nom from public.profiles where id = v_uid; end if;

  insert into public.contacts_remuneration_log
    (contact_id, salaire_ancien, salaire_nouveau, cjm_ancien, cjm_nouveau, cjm_manuel, date_effet, motif,
     origine, auteur_id, auteur_nom, applique_le)
  values
    (new.id,
     case when tg_op = 'UPDATE' then old.salaire_annuel end, new.salaire_annuel,
     case when tg_op = 'UPDATE' then old.cjm end, new.cjm, coalesce(new.cjm_manuel, false),
     (now() at time zone 'Europe/Paris')::date, v_motif, v_origine, v_uid, coalesce(v_nom, 'Système'), now());
  return new;
end;
$$;
revoke all on function public.contacts_remuneration_filet() from public, anon, authenticated;

drop trigger if exists trg_contacts_remuneration_log on public.contacts;
create trigger trg_contacts_remuneration_log
  after insert or update of salaire_annuel, cjm, cjm_manuel on public.contacts
  for each row execute function public.contacts_remuneration_filet();


-- ─── 7. Tests intégrés (chaque cas est annulé ; un échec annule TOUTE la migration) ───
do $$
declare
  com_id uuid; com_nom text; par_id uuid;
  c_cdi bigint; c_non_cdi bigint; c_hors_partner bigint;
  s0 numeric; j0 numeric; m0 boolean;
  v numeric; vj numeric; n int; r jsonb; lid uuid;
  v_jwt text; v_jwt_par text;
  v_auj date := (now() at time zone 'Europe/Paris')::date;
begin
  select p.id, p.nom into com_id, com_nom from public.profiles p
   left join auth.users u on u.id = p.id
   where p.role = 'commercial' and u.deleted_at is null order by p.nom limit 1;
  select p.id into par_id from public.profiles p where p.role = 'partner' and not coalesce(p.partner_lead, false)
   order by p.nom limit 1;
  select id into c_cdi from public.contacts
   where statut = 'Consultant CDI' and salaire_annuel is not null and not cjm_manuel order by id limit 1;
  select id into c_non_cdi from public.contacts where statut = 'Prospect' order by id limit 1;
  if com_id is null or c_cdi is null or c_non_cdi is null then
    raise exception 'Tests impossibles : il faut un commercial, un CDI avec salaire (CJM calculé) et un prospect.';
  end if;
  if par_id is not null then
    select id into c_hors_partner from public.contacts c
     where statut = 'Consultant CDI' and salaire_annuel is not null
       and not exists (select 1 from public.partner_consultants pc
                        where pc.contact_consultant_id = c.id and pc.partner_id = par_id)
     order by id limit 1;
  end if;
  select salaire_annuel, cjm, cjm_manuel into s0, j0, m0 from public.contacts where id = c_cdi;
  v_jwt     := json_build_object('sub', com_id, 'role', 'authenticated')::text;
  v_jwt_par := json_build_object('sub', par_id, 'role', 'authenticated')::text;
  raise notice 'Tests : commercial = %, CDI test = #%, non CDI = #%, partner présent = %', com_nom, c_cdi, c_non_cdi, par_id is not null;

  -- T1 : un commercial modifie le salaire (effet aujourd'hui) → salaire + CJM recalculé, UNE ligne (pas de doublon du filet).
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    r := public.crm_modifier_salaire(c_cdi, s0 + 1000, null, 'Augmentation annuelle');
    select count(*) into n from public.contacts_remuneration_log where contact_id = c_cdi;   -- lu EN commercial (RLS)
    reset role;
    select salaire_annuel, cjm into v, vj from public.contacts where id = c_cdi;
    if v <> s0 + 1000 then raise exception 'KO T1 : salaire = %', v; end if;
    if vj <> round((s0 + 1000) / 215 * 1.7, 2) then raise exception 'KO T1 : cjm = %', vj; end if;
    if n <> (select count(*) from public.contacts_remuneration_log where contact_id = c_cdi) then
      raise exception 'KO T1 : le commercial ne lit pas tout l''historique (RLS)'; end if;
    select count(*) into n from public.contacts_remuneration_log
     where contact_id = c_cdi and created_at = now();
    if n <> 1 then raise exception 'KO T1 : % ligne(s) de journal au lieu de 1', n; end if;
    select count(*) into n from public.contacts_remuneration_log
     where contact_id = c_cdi and created_at = now() and origine = 'fonction' and applique_le is not null
       and salaire_ancien = s0 and auteur_nom = com_nom and motif = 'Augmentation annuelle';
    if n <> 1 then raise exception 'KO T1 : contenu de la ligne inattendu'; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T1 : modification immédiate (salaire, CJM, une ligne, lisible par le commercial)';
  end;

  -- T2 : date d'effet future → la fiche ne bouge pas, ligne « à venir » ; une 2e future est refusée ;
  --      à échéance, crm_appliquer_salaires_echus l'applique (échéance simulée en reculant la date).
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    r := public.crm_modifier_salaire(c_cdi, s0 + 2000, v_auj + 31, 'Promotion');
    begin
      perform public.crm_modifier_salaire(c_cdi, s0 + 3000, v_auj + 60, null);
      raise exception 'KO T2 : deuxième évolution future acceptée';
    exception when others then
      if sqlerrm like 'KO%' then raise; end if;
      if sqlerrm not like 'Salaire : une évolution est déjà prévue%' then raise exception 'KO T2 : mauvais refus (%)', sqlerrm; end if;
    end;
    reset role;
    select salaire_annuel into v from public.contacts where id = c_cdi;
    if v <> s0 then raise exception 'KO T2 : la fiche a bougé avant la date (%)', v; end if;
    lid := (r->>'id')::uuid;
    if (select applique_le from public.contacts_remuneration_log where id = lid) is not null then
      raise exception 'KO T2 : ligne future marquée appliquée'; end if;
    if public.crm_appliquer_salaires_echus() <> 0 then raise exception 'KO T2 : application avant échéance'; end if;
    update public.contacts_remuneration_log set date_effet = v_auj where id = lid;   -- simule l'échéance
    perform set_config('request.jwt.claims', v_jwt, true);
    set local role authenticated;
    n := public.crm_appliquer_salaires_echus();   -- appelée comme le ferait l'appli d'un commercial
    reset role;
    if n <> 1 then raise exception 'KO T2 : % ligne(s) appliquée(s) au lieu de 1', n; end if;
    select salaire_annuel, cjm into v, vj from public.contacts where id = c_cdi;
    if v <> s0 + 2000 or vj <> round((s0 + 2000) / 215 * 1.7, 2) then raise exception 'KO T2 : après échéance salaire %, cjm %', v, vj; end if;
    if (select applique_le from public.contacts_remuneration_log where id = lid) is null then raise exception 'KO T2 : non marquée'; end if;
    if (select count(*) from public.contacts_remuneration_log where contact_id = c_cdi and created_at = now()) <> 1 then
      raise exception 'KO T2 : le filet a doublé la ligne à l''application'; end if;
    if public.crm_appliquer_salaires_echus() <> 0 then raise exception 'KO T2 : application non idempotente'; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T2 : date future gardée « à venir », appliquée à échéance, une seule à la fois, idempotent';
  end;

  -- T3 : annuler une évolution à venir.
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    r := public.crm_modifier_salaire(c_cdi, s0 + 2000, v_auj + 31, null);
    perform public.crm_annuler_salaire_a_venir((r->>'id')::uuid);
    reset role;
    update public.contacts_remuneration_log set date_effet = v_auj where id = (r->>'id')::uuid;
    if public.crm_appliquer_salaires_echus() <> 0 then raise exception 'KO T3 : ligne annulée appliquée'; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T3 : une évolution annulée ne s''applique jamais';
  end;

  -- T4 : refus — montant ≤ 0, montant identique, contact non CDI, sans session.
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    begin perform public.crm_modifier_salaire(c_cdi, 0, null, null); raise exception 'KO T4a';
    exception when others then if sqlerrm like 'KO%' or sqlerrm not like 'Salaire : le montant doit%' then raise exception 'KO T4a (%)', sqlerrm; end if; end;
    begin perform public.crm_modifier_salaire(c_cdi, s0, null, null); raise exception 'KO T4b';
    exception when others then if sqlerrm like 'KO%' or sqlerrm not like 'Salaire : ce montant est déjà%' then raise exception 'KO T4b (%)', sqlerrm; end if; end;
    begin perform public.crm_modifier_salaire(c_non_cdi, 40000, null, null); raise exception 'KO T4c';
    exception when others then if sqlerrm like 'KO%' or sqlerrm not like 'Salaire : seul un collaborateur CDI%' then raise exception 'KO T4c (%)', sqlerrm; end if; end;
    reset role;
    perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
    perform set_config('request.jwt.claim.sub', '', true);
    begin perform public.crm_modifier_salaire(c_cdi, s0 + 1, null, null); raise exception 'KO T4d';
    exception when others then if sqlerrm like 'KO%' or sqlerrm not like 'Salaire : aucune session%' then raise exception 'KO T4d (%)', sqlerrm; end if; end;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T4 : refus montant ≤ 0, identique, non CDI, sans session';
  end;

  -- T5 : partner hors périmètre → refusé.
  if par_id is not null and c_hors_partner is not null then
    begin
      perform set_config('request.jwt.claims', v_jwt_par, true);
      perform set_config('request.jwt.claim.sub', par_id::text, true);
      set local role authenticated;
      perform public.crm_modifier_salaire(c_hors_partner, 99999, null, null);
      raise exception 'KO T5 : partner hors périmètre accepté';
    exception when others then
      if sqlerrm like 'KO%' then raise; end if;
      if sqlerrm not like 'Salaire : ce collaborateur n''est pas dans ton périmètre%' then raise exception 'KO T5 : mauvais refus (%)', sqlerrm; end if;
      raise notice 'OK T5 : partner hors périmètre refusé';
    end;
  else
    raise notice 'T5 sauté : pas de partner simple ou pas de CDI hors de son périmètre';
  end if;

  -- T6 : filet — un commercial modifie le salaire EN DIRECT (ancien formulaire / MCP) → ligne « modification directe ».
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    update public.contacts set salaire_annuel = s0 + 500, cjm = round((s0 + 500) / 215 * 1.7, 2) where id = c_cdi;
    reset role;
    select count(*) into n from public.contacts_remuneration_log
     where contact_id = c_cdi and created_at = now() and origine = 'direct' and motif = 'modification directe'
       and salaire_ancien = s0 and salaire_nouveau = s0 + 500 and auteur_nom = com_nom;
    if n <> 1 then raise exception 'KO T6 : % ligne(s) filet', n; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T6 : modification directe tracée par le filet (écriture en rôle commercial)';
  end;

  -- T7 : filet — une mise à jour SANS changement de salaire/CJM (ex. le formulaire renvoie les mêmes valeurs) → aucune ligne.
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    update public.contacts set salaire_annuel = s0, cjm = j0, cjm_manuel = m0, updated_at = now() where id = c_cdi;
    reset role;
    select count(*) into n from public.contacts_remuneration_log where contact_id = c_cdi and created_at = now();
    if n <> 0 then raise exception 'KO T7 : % ligne(s) pour une mise à jour sans changement', n; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T7 : pas de ligne vide sur une mise à jour à l''identique';
  end;

  -- T8 : CJM manuel — un nouveau salaire laisse le CJM inchangé ; la saisie manuelle du CJM est tracée.
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    update public.contacts set cjm = 123.45, cjm_manuel = true where id = c_cdi;   -- saisie manuelle (filet)
    r := public.crm_modifier_salaire(c_cdi, s0 + 4000, null, null);
    reset role;
    select cjm into vj from public.contacts where id = c_cdi;
    if vj <> 123.45 then raise exception 'KO T8 : CJM manuel écrasé (%)', vj; end if;
    if not (r->>'cjm_inchange')::boolean then raise exception 'KO T8 : CJM inchangé non signalé'; end if;
    select count(*) into n from public.contacts_remuneration_log
     where contact_id = c_cdi and created_at = now() and motif = 'CJM saisi à la main' and cjm_nouveau = 123.45;
    if n <> 1 then raise exception 'KO T8 : saisie manuelle du CJM non tracée'; end if;
    raise exception 'TEST_ANNULE';
  exception when others then
    if sqlerrm <> 'TEST_ANNULE' then raise; end if;
    raise notice 'OK T8 : CJM manuel respecté et tracé';
  end;

  -- T9 : le journal n'est pas écrivable en direct par un commercial ; anon ne lit rien.
  begin
    perform set_config('request.jwt.claims', v_jwt, true);
    perform set_config('request.jwt.claim.sub', com_id::text, true);
    set local role authenticated;
    insert into public.contacts_remuneration_log (contact_id, salaire_nouveau) values (c_cdi, 1);
    raise exception 'KO T9 : insertion directe acceptée';
  exception when others then
    if sqlerrm like 'KO%' then raise; end if;
    raise notice 'OK T9 : journal non écrivable en direct (%)', sqlerrm;
  end;
  begin
    set local role anon;
    perform 1 from public.contacts_remuneration_log limit 1;
    raise exception 'KO T9b : anon lit le journal';
  exception when others then
    if sqlerrm like 'KO%' then raise; end if;
    raise notice 'OK T9b : anon sans accès (%)', sqlerrm;
  end;

  -- T10 : droits posés comme attendu.
  if not has_function_privilege('authenticated', 'public.crm_modifier_salaire(bigint,numeric,date,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.crm_appliquer_salaires_echus()', 'execute')
     or not has_function_privilege('authenticated', 'public.crm_annuler_salaire_a_venir(uuid)', 'execute')
     or has_function_privilege('anon', 'public.crm_modifier_salaire(bigint,numeric,date,text)', 'execute') then
    raise exception 'KO T10 : droits EXECUTE inattendus';
  end if;
  raise notice 'OK T10 : EXECUTE authenticated oui, anon non';

  -- Contrôle final : les tests n'ont rien laissé.
  if (select salaire_annuel from public.contacts where id = c_cdi) <> s0 then raise exception 'KO final : salaire test modifié'; end if;
  raise notice 'TOUS LES TESTS OK';
end $$;

commit;
