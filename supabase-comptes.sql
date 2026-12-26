-- Marwindapp : comptes en ligne, retrouvés sur tous les appareils.
-- À exécuter une fois dans Supabase (SQL Editor). Peut être relancé sans rien effacer.
-- Garder « Confirm email » activé : les droits réservés à une adresse supposent que cette adresse a été vérifiée.
-- Aucun code ni adresse e-mail dans ce fichier, il est public. Les ajouter à la main dans la base :
--   insert into prive.codes (nom, hache, pro) values ('promo', extensions.crypt(lower('LE CODE'), extensions.gen_salt('bf', 10)), true);
--   insert into prive.reserves (email, role, pro) values ('adresse du propriétaire', 'dev', true);

create extension if not exists pgcrypto with schema extensions;
create schema if not exists prive;   -- jamais accessible depuis l'appli
revoke all on schema prive from public;

-- ---------- données synchronisées : une ligne par réglage, trace ou prise ----------
create sequence if not exists prive.revision;
create table if not exists public.elements (
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  cle text not null check (cle ~ '^(reglage|trace|prise):[A-Za-z0-9_-]{1,60}$'),
  donnees jsonb check (octet_length(donnees::text) < 3000000),
  supprime boolean not null default false,
  rev bigint not null default 0,
  modifie timestamptz not null default now(),
  primary key (user_id, cle)
);
create index if not exists elements_rev on public.elements (user_id, rev);

-- Le numéro de révision est donné par la base. Le verrou par compte garantit que deux appareils
-- qui écrivent en même temps ne font jamais apparaître une révision plus ancienne après une plus récente.
create or replace function prive.elements_avant() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 7));
  if tg_op = 'UPDATE' then new.user_id := old.user_id; new.cle := old.cle;
  elsif not exists (select 1 from public.elements e where e.user_id = new.user_id and e.cle = new.cle)
    and (select count(*) from public.elements e where e.user_id = new.user_id) >= 5000 then
    raise exception 'compte plein';
  end if;
  if new.supprime then new.donnees := null; end if;
  new.rev := nextval('prive.revision'); new.modifie := now();
  return new;
end $$;
drop trigger if exists elements_avant on public.elements;
create trigger elements_avant before insert or update on public.elements for each row execute function prive.elements_avant();

alter table public.elements enable row level security;
drop policy if exists "chacun lit ses données" on public.elements;
create policy "chacun lit ses données" on public.elements for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists "chacun ajoute ses données" on public.elements;
create policy "chacun ajoute ses données" on public.elements for insert to authenticated with check (user_id = (select auth.uid()));
drop policy if exists "chacun modifie ses données" on public.elements;
create policy "chacun modifie ses données" on public.elements for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke all on public.elements from anon, authenticated;
grant select, insert, update on public.elements to authenticated;

-- ---------- droits du compte : lus par l'appli, écrits seulement par la base ----------
create table if not exists public.droits (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'user' check (role in ('user', 'dev')),
  pro boolean not null default false
);
alter table public.droits enable row level security;
drop policy if exists "chacun lit ses droits" on public.droits;
create policy "chacun lit ses droits" on public.droits for select to authenticated using (user_id = (select auth.uid()));
revoke all on public.droits from anon, authenticated;
grant select on public.droits to authenticated;

create table if not exists prive.codes (nom text primary key, hache text not null, role text not null default 'user' check (role in ('user', 'dev')), pro boolean not null default false);
create table if not exists prive.reserves (email text primary key, role text not null default 'user' check (role in ('user', 'dev')), pro boolean not null default false);
create table if not exists prive.essais (user_id uuid not null references auth.users(id) on delete cascade, le timestamptz not null default now());
create index if not exists essais_qui on prive.essais (user_id, le);

-- Vrai si le code est accepté. Dix essais par heure et par compte.
create or replace function public.activer_code(p_code text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare moi uuid := auth.uid(); c prive.codes;
begin
  if moi is null then raise exception 'non connecté'; end if;
  perform pg_advisory_xact_lock(hashtextextended(moi::text, 8));
  delete from prive.essais where user_id = moi and le < now() - interval '1 hour';
  if (select count(*) from prive.essais where user_id = moi) >= 10 then raise exception 'trop d''essais'; end if;
  insert into prive.essais (user_id) values (moi);
  select * into c from prive.codes where hache = extensions.crypt(lower(trim(left(p_code, 72))), hache) limit 1;
  if c.nom is null then return false; end if;
  insert into public.droits (user_id, role, pro) values (moi, c.role, c.pro)
    on conflict (user_id) do update set role = case when 'dev' in (public.droits.role, excluded.role) then 'dev' else 'user' end, pro = public.droits.pro or excluded.pro;
  return true;
end $$;
revoke all on function public.activer_code(text) from public, anon;
grant execute on function public.activer_code(text) to authenticated;

-- Une adresse réservée reçoit ses droits au moment où elle est confirmée.
create or replace function prive.reserve_appliquer() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r prive.reserves;
begin
  if new.email_confirmed_at is null then return new; end if;
  delete from prive.reserves where lower(email) = lower(new.email) returning * into r;
  if r.email is not null then
    insert into public.droits (user_id, role, pro) values (new.id, r.role, r.pro) on conflict (user_id) do update set role = excluded.role, pro = excluded.pro;
  end if;
  return new;
end $$;
drop trigger if exists marwind_reserve on auth.users;
create trigger marwind_reserve after insert or update of email_confirmed_at on auth.users for each row execute function prive.reserve_appliquer();

-- Suppression du compte par son propriétaire : tout ce qui précède part avec lui. L'appli efface les photos juste avant.
create or replace function public.supprimer_mon_compte() returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'non connecté'; end if;
  delete from auth.users where id = auth.uid();
end $$;
revoke all on function public.supprimer_mon_compte() from public, anon;
grant execute on function public.supprimer_mon_compte() to authenticated;

-- ---------- photos des prises : dossier privé, un sous-dossier par compte ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('prises', 'prises', false, 3145728, array['image/jpeg']) on conflict (id) do nothing;
drop policy if exists "photos : lire les siennes" on storage.objects;
create policy "photos : lire les siennes" on storage.objects for select to authenticated using (bucket_id = 'prises' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "photos : ajouter les siennes" on storage.objects;
create policy "photos : ajouter les siennes" on storage.objects for insert to authenticated with check (bucket_id = 'prises' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "photos : remplacer les siennes" on storage.objects;
create policy "photos : remplacer les siennes" on storage.objects for update to authenticated using (bucket_id = 'prises' and (storage.foldername(name))[1] = (select auth.uid())::text) with check (bucket_id = 'prises' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "photos : effacer les siennes" on storage.objects;
create policy "photos : effacer les siennes" on storage.objects for delete to authenticated using (bucket_id = 'prises' and (storage.foldername(name))[1] = (select auth.uid())::text);
