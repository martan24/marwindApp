-- Marwindapp : base partagée des dangers signalés (rochers, épaves…)
-- À coller une seule fois dans Supabase → SQL Editor → New query → Run.

create table if not exists rocks (
  id bigint generated always as identity primary key,
  lat double precision not null check (lat between 40 and 60),
  lon double precision not null check (lon between -15 and 10),
  kind text not null check (kind in ('rocher','immerge','epave','autre')),
  note text check (char_length(note) <= 200),
  dev text check (char_length(dev) <= 64),
  created_at timestamptz not null default now(),
  confirms int not null default 0,
  flags int not null default 0
);
create index if not exists rocks_pos on rocks (lat, lon);

create table if not exists rock_votes (
  rock_id bigint not null references rocks(id) on delete cascade,
  dev text not null check (char_length(dev) <= 64),
  vote smallint not null check (vote in (1, -1)),
  created_at timestamptz not null default now(),
  primary key (rock_id, dev)          -- un seul avis par appareil et par danger
);

alter table rocks enable row level security;
alter table rock_votes enable row level security;

-- tout le monde peut lire et ajouter ; personne ne peut modifier ni supprimer depuis l'appli
drop policy if exists "lecture" on rocks;
create policy "lecture" on rocks for select using (true);
drop policy if exists "ajout" on rocks;
create policy "ajout" on rocks for insert with check (confirms = 0 and flags = 0);
drop policy if exists "vote" on rock_votes;
create policy "vote" on rock_votes for insert with check (true);

-- les compteurs 👍 / 🚩 sont mis à jour automatiquement par la base
create or replace function rock_vote_count() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.vote = 1 then update rocks set confirms = confirms + 1 where id = new.rock_id;
  else update rocks set flags = flags + 1 where id = new.rock_id; end if;
  return new;
end $$;
drop trigger if exists rock_vote_count on rock_votes;
create trigger rock_vote_count after insert on rock_votes for each row execute function rock_vote_count();
