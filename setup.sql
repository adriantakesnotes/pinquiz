-- =====================================================================
--  PinQuiz database setup
--  Paste ALL of this into Supabase → SQL Editor → New query → Run.
--  It is safe to run more than once.
-- =====================================================================

-- ---------- 1. Profiles (one per account, holds the username) ----------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  username   text not null check (char_length(username) between 3 and 24),
  created_at timestamptz not null default now()
);
create unique index if not exists profiles_username_lower on public.profiles (lower(username));
alter table public.profiles enable row level security;

drop policy if exists "Profiles are public" on public.profiles;
create policy "Profiles are public" on public.profiles for select using (true);
-- Players can change their own username (only that column; letters, numbers, - and _ only)
drop policy if exists "Players rename themselves" on public.profiles;
create policy "Players rename themselves" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
alter table public.profiles drop constraint if exists profiles_username_format;
alter table public.profiles add constraint profiles_username_format
  check (username ~ '^[A-Za-z0-9_-]{3,24}$') not valid;

-- Make a profile automatically when someone signs up
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  base  text;
  final text;
  n     int := 0;
begin
  base := left(regexp_replace(coalesce(new.raw_user_meta_data->>'username', ''), '[^A-Za-z0-9_-]', '', 'g'), 20);
  if char_length(base) < 3 then
    -- No username typed (e.g. signed in with Google): pick a cute random name,
    -- so a player's real name or email never shows up on public leaderboards.
    base := (array['Pink','Sunny','Starry','Lucky','Happy','Mint','Lilac','Comet','Cozy','Sparkly','Peachy','Bubbly'])[1 + floor(random() * 12)::int]
         || (array['Panda','Bunny','Kitty','Fox','Otter','Koala','Penguin','Hamster','Owl','Dolphin','Bear','Duckling'])[1 + floor(random() * 12)::int]
         || (1000 + floor(random() * 9000)::int)::text;
  end if;
  final := base;
  while exists (select 1 from public.profiles where lower(username) = lower(final)) loop
    n := n + 1;
    final := left(base, 20) || n::text;
  end loop;
  insert into public.profiles (id, username) values (new.id, final);
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- 2. Games ----------
create table if not exists public.games (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title         text not null check (char_length(title) between 1 and 120),
  description   text not null default '' check (char_length(description) <= 1000),
  category      text not null default 'Other',
  image_url     text not null,
  image_path    text,
  img_w         int  not null default 700,
  img_h         int  not null default 550,
  pins          jsonb not null default '[]'::jsonb check (jsonb_array_length(pins) <= 300),
  is_public     boolean not null default true,
  plays         int  not null default 0,
  credit_name   text,
  credit_url    text,
  source_url    text,
  source_site   text,
  credit_locked boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
-- How many chances players get (added in version 2; safe if it already exists)
alter table public.games add column if not exists chances text not null default 'all';
alter table public.games drop constraint if exists games_chances_check;
alter table public.games add constraint games_chances_check
  check (chances in ('all', 'lives1', 'lives3', 'lives5', 'lives10', 'perdot1', 'perdot3'));
-- "Group questions with same text" (added in version 3)
alter table public.games add column if not exists group_same boolean not null default false;
create index if not exists games_public_plays   on public.games (is_public, plays desc);
create index if not exists games_public_created on public.games (is_public, created_at desc);
create index if not exists games_owner          on public.games (owner_id);
alter table public.games enable row level security;

drop policy if exists "Public games are visible"  on public.games;
drop policy if exists "Owners see their games"     on public.games;
drop policy if exists "Users create own games"     on public.games;
drop policy if exists "Owners update their games"  on public.games;
drop policy if exists "Owners delete their games"  on public.games;
create policy "Public games are visible" on public.games for select using (is_public);
create policy "Owners see their games"    on public.games for select using (owner_id = auth.uid());
create policy "Users create own games"    on public.games for insert with check (owner_id = auth.uid());
create policy "Owners update their games" on public.games for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "Owners delete their games" on public.games for delete using (owner_id = auth.uid());

-- Protect play counts, and keep credits on imported/copied games from being removed
create or replace function public.games_before_write()
returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' then
    new.owner_id   := old.owner_id;
    new.created_at := old.created_at;
    if coalesce(current_setting('app.bump_plays', true), '') <> '1' then
      new.plays := old.plays;
    end if;
    if old.credit_locked then
      new.credit_name   := old.credit_name;
      new.credit_url    := old.credit_url;
      new.source_url    := old.source_url;
      new.source_site   := old.source_site;
      new.credit_locked := true;
    end if;
  else
    new.plays := 0;
  end if;
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists games_before_write on public.games;
create trigger games_before_write
  before insert or update on public.games
  for each row execute function public.games_before_write();

-- Open a game by its link (works for public AND unlisted games)
create or replace function public.get_game(gid uuid)
returns json language sql stable security definer set search_path = public as $$
  select row_to_json(t) from (
    select g.*, p.username as owner_name
    from public.games g join public.profiles p on p.id = g.owner_id
    where g.id = gid
  ) t;
$$;

-- Count a finished play
create or replace function public.increment_plays(gid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.bump_plays', '1', true);
  update public.games set plays = plays + 1 where id = gid;
end $$;

grant execute on function public.get_game(uuid)        to anon, authenticated;
grant execute on function public.increment_plays(uuid) to anon, authenticated;

-- ---------- 3. Scores (leaderboards) ----------
create table if not exists public.scores (
  id         bigint generated always as identity primary key,
  game_id    uuid not null references public.games(id) on delete cascade,
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  score      int  not null check (score between 0 and 100),
  time_ms    int  not null check (time_ms >= 0),
  created_at timestamptz not null default now()
);
alter table public.scores add column if not exists mistakes int not null default 0 check (mistakes >= 0);
alter table public.scores add column if not exists chances  text not null default 'all';
alter table public.scores add column if not exists grouped  boolean not null default false;
create index if not exists scores_game on public.scores (game_id, score desc, time_ms asc);
alter table public.scores enable row level security;

-- Every score remembers the game's chance setting, and impossible times are refused
create or replace function public.scores_before_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  g public.games;
  questions int;
begin
  select * into g from public.games where id = new.game_id;
  if not found then raise exception 'Game not found'; end if;
  new.chances    := g.chances;
  new.grouped    := g.group_same;
  new.created_at := now();
  if g.group_same then
    select count(distinct lower(trim(p->>'label'))) into questions from jsonb_array_elements(g.pins) p;
  else
    questions := jsonb_array_length(g.pins);
  end if;
  if new.score > 0 and new.time_ms < 150 * ceil(new.score / 100.0 * greatest(1, questions)) then
    raise exception 'That score is too fast to be real';
  end if;
  return new;
end $$;

drop trigger if exists scores_before_insert on public.scores;
create trigger scores_before_insert
  before insert on public.scores
  for each row execute function public.scores_before_insert();

-- Top 10: each player's best run, most accurate first, then fastest
create or replace function public.leaderboard(gid uuid)
returns table (rank bigint, username text, score int, time_ms int, mistakes int, played_at timestamptz, is_me boolean)
language sql stable security definer set search_path = public as $$
  with best as (
    select distinct on (s.user_id) s.*
    from public.scores s join public.games g on g.id = s.game_id
    where s.game_id = gid and s.chances = g.chances and s.grouped = g.group_same
    order by s.user_id, s.score desc, s.time_ms asc, s.created_at asc
  )
  select row_number() over (order by b.score desc, b.time_ms asc, b.created_at asc),
         p.username, b.score, b.time_ms, b.mistakes, b.created_at, (b.user_id = auth.uid())
  from best b join public.profiles p on p.id = b.user_id
  order by b.score desc, b.time_ms asc, b.created_at asc
  limit 10;
$$;

-- Where the logged-in player stands on a game (even outside the top 10)
create or replace function public.my_rank(gid uuid)
returns table (rank bigint, score int, time_ms int, mistakes int, players bigint)
language sql stable security definer set search_path = public as $$
  with best as (
    select distinct on (s.user_id) s.*
    from public.scores s join public.games g on g.id = s.game_id
    where s.game_id = gid and s.chances = g.chances and s.grouped = g.group_same
    order by s.user_id, s.score desc, s.time_ms asc, s.created_at asc
  ), ranked as (
    select b.*, row_number() over (order by b.score desc, b.time_ms asc, b.created_at asc) as rk,
           count(*) over () as total
    from best b
  )
  select rk, score, time_ms, mistakes, total from ranked where user_id = auth.uid();
$$;

-- Let a player delete their own account (their games and scores go with it)
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please log in first.'; end if;
  delete from auth.users where id = auth.uid();
end $$;
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

grant execute on function public.leaderboard(uuid) to anon, authenticated;
grant execute on function public.my_rank(uuid)     to anon, authenticated;

drop policy if exists "Scores are public"      on public.scores;
drop policy if exists "Players add own scores" on public.scores;
create policy "Scores are public"      on public.scores for select using (true);
create policy "Players add own scores" on public.scores for insert with check (user_id = auth.uid());

-- ---------- 4. Picture storage ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('game-images', 'game-images', true, 5242880,
        array['image/png', 'image/jpeg', 'image/webp', 'image/gif'])
on conflict (id) do nothing;

drop policy if exists "Users upload own pictures" on storage.objects;
drop policy if exists "Users delete own pictures" on storage.objects;
drop policy if exists "Users see own pictures"    on storage.objects;
-- (deleting or replacing a picture also needs this "see your own files" rule, or Postgres quietly deletes nothing)
create policy "Users see own pictures" on storage.objects for select to authenticated
  using (bucket_id = 'game-images' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "Users upload own pictures" on storage.objects for insert to authenticated
  with check (bucket_id = 'game-images' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "Users delete own pictures" on storage.objects for delete to authenticated
  using (bucket_id = 'game-images' and (storage.foldername(name))[1] = auth.uid()::text);

-- ---------- 5. Let the website reach these tables ----------
-- (the security rules above still decide what each visitor may do)
grant usage on schema public to anon, authenticated;
grant select on public.profiles to anon, authenticated;
grant update (username) on public.profiles to authenticated;
grant select on public.games to anon, authenticated;
grant insert, update, delete on public.games to authenticated;
grant select on public.scores to anon, authenticated;
grant insert on public.scores to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- Done! You should see "Success. No rows returned".
