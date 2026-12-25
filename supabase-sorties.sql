-- Marwindapp : sorties rendues publiques, pour que d'autres navigateurs s'y joignent.
-- À coller dans Supabase → SQL Editor → New query → Run. Peut être relancé sans rien perdre.
-- Avant : Authentication → Sign In / Providers → activer « Anonymous sign-ins ».
--
-- Principe : l'appli ne lit ni n'écrit jamais dans les tables. Elle passe par les fonctions sp_… ci-dessous,
-- qui décident de ce que chacun a le droit de voir :
--   tout le monde          → secteur, destination, jour, matin ou après-midi, type de bateau, places, mot, pseudo
--   personnes acceptées    → en plus : heure exacte, rendez-vous, bateau, retour
--   jamais envoyé ici      → position du mouillage, route, position GPS, nom et e-mail du compte

create schema if not exists marwind;                     -- schéma non exposé par l'API
revoke all on schema marwind from public, anon, authenticated;

create table if not exists marwind.sorties (
  id uuid primary key default gen_random_uuid(),
  chef uuid not null references auth.users(id) on delete cascade,
  pseudo text not null, jour date not null, moment text not null check (moment in ('matin','apres-midi')),
  act text not null check (act in ('voile','moteur','peche')),
  secteur text not null, dest text not null,
  lat numeric(4,1) not null check (lat between 40 and 60), lon numeric(4,1) not null check (lon between -15 and 10),   -- 0,1° : environ 10 km
  bateau text not null, nb_bateaux int not null check (nb_bateaux between 0 and 10), nb_bord int not null check (nb_bord between 0 and 10),
  mot text not null default '',
  p_heure timestamptz not null, p_rdv text not null default '', p_bateau text not null default '', p_retour text not null default '',   -- réservé aux acceptés
  annulee boolean not null default false, masquee boolean not null default false, cree timestamptz not null default now(),
  check (nb_bateaux + nb_bord > 0)
);
create index if not exists sorties_jour on marwind.sorties (jour);
create table if not exists marwind.demandes (
  id uuid primary key default gen_random_uuid(),
  sortie uuid not null references marwind.sorties(id) on delete cascade,
  qui uuid not null references auth.users(id) on delete cascade,
  pseudo text not null, genre text not null check (genre in ('bateau','bord')), mot text not null default '',
  etat text not null default 'attente' check (etat in ('attente','oui','non')), cree timestamptz not null default now(),
  unique (sortie, qui)
);
create table if not exists marwind.blocages (
  qui uuid not null references auth.users(id) on delete cascade, bloque uuid not null references auth.users(id) on delete cascade, primary key (qui, bloque)
);
-- signalements : à relire dans Supabase → Table Editor → schéma « marwind ». Le texte signalé est recopié, car la sortie s'efface.
create table if not exists marwind.signalements (
  id bigint generated always as identity primary key, sortie uuid not null, vise uuid not null, par uuid not null, motif text not null, contenu text not null,
  cree timestamptz not null default now(), unique (sortie, vise, par)
);
-- pour exclure quelqu'un : ajouter ici la valeur « vise » du signalement
create table if not exists marwind.exclus (qui uuid primary key, cree timestamptz not null default now());

alter table marwind.sorties enable row level security;
alter table marwind.demandes enable row level security;
alter table marwind.blocages enable row level security;
alter table marwind.signalements enable row level security;
alter table marwind.exclus enable row level security;
revoke all on all tables in schema marwind from public, anon, authenticated;

create or replace function marwind.moi() returns uuid language plpgsql stable set search_path = '' as $$
declare u uuid := auth.uid();
begin
  if u is null then raise exception 'Connexion nécessaire'; end if;
  if exists (select 1 from marwind.exclus where qui = u) then raise exception 'Le partage de sorties vous est fermé'; end if;
  return u;
end $$;
create or replace function marwind.auj() returns date language sql stable set search_path = '' as $$ select (now() at time zone 'Europe/Paris')::date $$;
-- texte visible par des inconnus : ni lien, ni e-mail, ni téléphone, ni coordonnées GPS, ni insulte
create or replace function marwind.propre(t text, n int, quoi text, obligatoire boolean default false) returns text language plpgsql immutable set search_path = '' as $$
begin
  t := btrim(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g'));
  if obligatoire and char_length(t) < 2 then raise exception '% : à remplir', quoi; end if;
  if char_length(t) > n then raise exception '% : % caractères au maximum', quoi, n; end if;
  if t ~* '(https?:|www\.|[a-z0-9-]\.(com|fr|net|org|io|bzh|eu|me|app)\M|@)' then raise exception '% : pas de lien ni d''adresse e-mail, ce texte est public', quoi; end if;
  if t ~ '\d([ .\-]?\d){8,}' then raise exception '% : pas de numéro de téléphone, ce texte est public', quoi; end if;
  if t ~ '(^|[^\d.])\d{1,2}[.,]\d{3,}' or t ~ '\d{1,2} ?°' then raise exception '% : pas de coordonnées GPS, ce texte est public', quoi; end if;
  if t ~* '\m(connard|connasse|salope|encul[eé]s?|pute|n[eè]gre|bougnoule|p[eé]d[eé]|nazi)s?\M' then raise exception '% : restez courtois', quoi; end if;
  return t;
end $$;
create or replace function marwind.court(t text, n int) returns text language sql immutable set search_path = '' as $$ select left(btrim(coalesce(t, '')), n) $$;
-- tout s'efface le surlendemain de la sortie, les signalements après 60 jours
create or replace function marwind.menage() returns void language sql set search_path = '' as $$
  delete from marwind.sorties where jour < marwind.auj() - 1;
  delete from marwind.signalements where cree < now() - interval '60 days';
$$;
create or replace function marwind.reste(s uuid, g text) returns int language sql stable set search_path = '' as $$
  select (case g when 'bord' then o.nb_bord else o.nb_bateaux end) - (select count(*) from marwind.demandes d where d.sortie = o.id and d.genre = g and d.etat = 'oui')::int from marwind.sorties o where o.id = s
$$;

-- ---------- liste publique : lisible sans compte, uniquement les colonnes publiques ----------
create or replace function public.sp_liste() returns table (id uuid, pseudo text, jour date, moment text, act text, secteur text, dest text, lat numeric, lon numeric, bateau text, mot text, reste_bateaux int, reste_bord int, mienne boolean, demande text)
language sql stable security definer set search_path = '' as $$
  select o.id, o.pseudo, o.jour, o.moment, o.act, o.secteur, o.dest, o.lat, o.lon, o.bateau, o.mot, marwind.reste(o.id, 'bateau'), marwind.reste(o.id, 'bord'),
    coalesce(o.chef = auth.uid(), false), (select d.etat from marwind.demandes d where d.sortie = o.id and d.qui = auth.uid())
  from marwind.sorties o
  where o.jour >= marwind.auj() and not o.annulee and not o.masquee and o.p_heure > now()
    and not exists (select 1 from marwind.exclus e where e.qui = o.chef)
    and not exists (select 1 from marwind.blocages b where (b.qui = o.chef and b.bloque = auth.uid()) or (b.qui = auth.uid() and b.bloque = o.chef))
  order by o.jour, o.cree limit 300
$$;

create or replace function public.sp_publier(o jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi(); r uuid; h timestamptz := (o->>'heure')::timestamptz; loc timestamp := h at time zone 'Europe/Paris';
begin
  perform marwind.menage(); perform pg_advisory_xact_lock(hashtext(u::text));
  if h is null or h < now() or loc::date > marwind.auj() + 14 then raise exception 'Le départ doit être à venir, dans les 14 jours'; end if;
  if (select count(*) from marwind.sorties where chef = u and not annulee and jour >= marwind.auj()) >= 3 then raise exception 'Trois sorties publiques au maximum en même temps'; end if;
  if (select count(*) from marwind.sorties where chef = u and cree > now() - interval '1 day') >= 6 then raise exception 'Trop de sorties publiées aujourd''hui, réessayez demain'; end if;
  if coalesce((o->>'bateaux')::int, 0) + coalesce((o->>'bord')::int, 0) < 1 then raise exception 'Prévoyez au moins une place'; end if;
  insert into marwind.sorties (chef, pseudo, jour, moment, act, secteur, dest, lat, lon, bateau, nb_bateaux, nb_bord, mot, p_heure, p_rdv, p_bateau, p_retour) values (
    u, marwind.propre(o->>'pseudo', 24, 'Pseudo', true), loc::date, case when loc::time < '12:00' then 'matin' else 'apres-midi' end, o->>'act',
    marwind.propre(o->>'secteur', 60, 'Secteur de départ', true), marwind.propre(o->>'dest', 60, 'Destination', true), round((o->>'lat')::numeric, 1), round((o->>'lon')::numeric, 1),
    marwind.propre(o->>'bateau', 40, 'Type de bateau', true), coalesce((o->>'bateaux')::int, 0), coalesce((o->>'bord')::int, 0), marwind.propre(o->>'mot', 200, 'Mot aux autres'),
    h, marwind.court(o->>'rdv', 300), marwind.court(o->>'p_bateau', 60), marwind.court(o->>'retour', 80)) returning id into r;
  return r;
end $$;

create or replace function public.sp_demander(s uuid, pseudo text, genre text, mot text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi(); o marwind.sorties;
begin
  perform pg_advisory_xact_lock(hashtext(u::text));
  select * into o from marwind.sorties x where x.id = s and not x.annulee and not x.masquee and x.p_heure > now();
  if o.id is null or exists (select 1 from marwind.exclus e where e.qui = o.chef) or exists (select 1 from marwind.blocages b where (b.qui = o.chef and b.bloque = u) or (b.qui = u and b.bloque = o.chef)) then raise exception 'Cette sortie n''est plus proposée'; end if;
  if o.chef = u then raise exception 'C''est votre sortie'; end if;
  if genre is null or genre not in ('bateau', 'bord') then raise exception 'Dites comment vous venez'; end if;
  if marwind.reste(s, genre) < 1 then raise exception 'Il n''y a plus de place'; end if;
  if (select count(*) from marwind.demandes d where d.qui = u and d.cree > now() - interval '1 day') >= 10 then raise exception 'Dix demandes par jour au maximum'; end if;
  begin insert into marwind.demandes (sortie, qui, pseudo, genre, mot) values (s, u, marwind.propre(sp_demander.pseudo, 24, 'Pseudo', true), sp_demander.genre, marwind.court(sp_demander.mot, 300));
  exception when unique_violation then raise exception 'Vous avez déjà fait une demande pour cette sortie'; end;
end $$;

-- mes sorties et mes demandes ; l'heure et le rendez-vous d'un autre ne sont rendus que si ma demande est acceptée
create or replace function public.sp_miennes() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := marwind.moi();
begin
  return jsonb_build_object(
    'publiees', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'jour', o.jour, 'moment', o.moment, 'act', o.act, 'secteur', o.secteur, 'dest', o.dest, 'heure', o.p_heure, 'rdv', o.p_rdv, 'masquee', o.masquee,
        'reste_bateaux', marwind.reste(o.id, 'bateau'), 'reste_bord', marwind.reste(o.id, 'bord'),
        'demandes', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'pseudo', d.pseudo, 'genre', d.genre, 'mot', d.mot, 'etat', d.etat) order by d.cree) from marwind.demandes d where d.sortie = o.id and d.etat <> 'non'), '[]')) order by o.p_heure)
      from marwind.sorties o where o.chef = u and not o.annulee and o.jour >= marwind.auj()), '[]'),
    'demandees', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'pseudo', o.pseudo, 'jour', o.jour, 'moment', o.moment, 'act', o.act, 'secteur', o.secteur, 'dest', o.dest, 'genre', d.genre, 'etat', d.etat, 'annulee', o.annulee or o.masquee)
        || case when d.etat = 'oui' and not o.annulee and not o.masquee then jsonb_build_object('heure', o.p_heure, 'rdv', o.p_rdv, 'bateau', o.p_bateau, 'retour', o.p_retour) else '{}' end order by o.jour)
      from marwind.demandes d join marwind.sorties o on o.id = d.sortie where d.qui = u and o.jour >= marwind.auj()), '[]'));
end $$;

create or replace function public.sp_repondre(d uuid, ok boolean) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi(); x marwind.demandes; o marwind.sorties;
begin
  select * into x from marwind.demandes where id = d;
  select * into o from marwind.sorties where id = x.sortie and chef = u and not annulee for update;
  if o.id is null then raise exception 'Demande introuvable'; end if;
  if ok and x.etat <> 'oui' and marwind.reste(o.id, x.genre) < 1 then raise exception 'Il n''y a plus de place'; end if;
  update marwind.demandes set etat = case when ok then 'oui' else 'non' end where id = d;
end $$;

create or replace function public.sp_modifier(s uuid, heure timestamptz, rdv text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi();
begin
  update marwind.sorties o set p_heure = heure, p_rdv = marwind.court(sp_modifier.rdv, 300), moment = case when (heure at time zone 'Europe/Paris')::time < '12:00' then 'matin' else 'apres-midi' end
    where o.id = s and o.chef = u and not o.annulee and heure > now() and (heure at time zone 'Europe/Paris')::date = o.jour;
  if not found then raise exception 'Choisissez une heure à venir, le même jour. Pour changer de jour, annulez et publiez à nouveau'; end if;
end $$;
create or replace function public.sp_annuler(s uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi();
begin   -- ce qui est privé est effacé tout de suite ; les participants voient « annulée »
  update marwind.sorties set annulee = true, p_rdv = '', p_bateau = '', p_retour = '', mot = '' where id = s and chef = u;
end $$;
create or replace function public.sp_retirer(s uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi();
begin delete from marwind.demandes where sortie = s and qui = u and etat <> 'non'; end $$;

-- signaler et bloquer. d vide : on vise l'organisateur de la sortie s ; sinon l'auteur de la demande d reçue sur ma sortie s
create or replace function public.sp_signaler(s uuid, d uuid, motif text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := marwind.moi(); v uuid; c text;
begin
  if d is null then select chef, concat_ws(' | ', pseudo, secteur, dest, bateau, mot) into v, c from marwind.sorties where id = s;
  else select x.qui, concat_ws(' | ', x.pseudo, x.mot) into v, c from marwind.demandes x join marwind.sorties o on o.id = x.sortie where x.id = d and o.id = s and o.chef = u; end if;
  if v is null or v = u then raise exception 'Signalement impossible'; end if;
  if (select count(*) from marwind.signalements where par = u and cree > now() - interval '1 day') >= 10 then raise exception 'Dix signalements par jour au maximum'; end if;
  insert into marwind.signalements (sortie, vise, par, motif, contenu) values (s, v, u, marwind.court(motif, 200), c) on conflict do nothing;
  insert into marwind.blocages values (u, v) on conflict do nothing;
  delete from marwind.demandes x using marwind.sorties o where o.id = x.sortie and ((o.chef = u and x.qui = v) or (o.chef = v and x.qui = u));
  if d is null and (select count(*) from marwind.signalements where sortie = s and vise = v) >= 3 then update marwind.sorties set masquee = true where id = s; end if;   -- masquée en attendant une relecture
end $$;

create or replace function public.sp_effacer_tout() returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid();
begin
  if u is null then return; end if;
  delete from marwind.sorties where chef = u; delete from marwind.demandes where qui = u;
  if not exists (select 1 from marwind.exclus where qui = u) then delete from auth.users where id = u; end if;
end $$;

-- droits : rien par défaut, puis une fonction à la fois
revoke all on all functions in schema marwind from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['sp_liste()','sp_publier(jsonb)','sp_demander(uuid,text,text,text)','sp_miennes()','sp_repondre(uuid,boolean)','sp_modifier(uuid,timestamptz,text)','sp_annuler(uuid)','sp_retirer(uuid)','sp_signaler(uuid,uuid,text)','sp_effacer_tout()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated'; execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
  grant execute on function public.sp_liste() to anon;
end $$;
notify pgrst, 'reload schema';
