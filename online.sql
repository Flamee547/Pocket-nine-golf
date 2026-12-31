-- Pocket Nine Golf: multiplayer, friends, online status, invites and the leaderboard. Run in Supabase: SQL Editor, paste, Run.
-- Safe to run again.
-- Pocket Nine Golf multiplayer. Run once in Supabase: SQL Editor, paste, Run.
-- the game's one owner (filled by owner.sql); players only ever see a yes or no
create table if not exists public.game_owner (user_id uuid primary key references auth.users(id) on delete cascade);
alter table public.game_owner enable row level security;
revoke all on public.game_owner from anon, authenticated;

create table if not exists public.lobbies (
  code text primary key,
  started boolean not null default false,
  created_at timestamptz not null default now()
);
create table if not exists public.lobby_players (
  id uuid primary key default gen_random_uuid(),
  code text not null references public.lobbies(code) on delete cascade,
  secret uuid not null default gen_random_uuid(),
  name text not null,
  scores int[] not null default '{}',
  gone boolean not null default false,
  joined bigint generated always as identity,
  seen timestamptz not null default now()
);
-- no direct access to the tables: players only go through the functions below
alter table public.lobbies enable row level security;
alter table public.lobby_players enable row level security;
revoke all on public.lobbies, public.lobby_players from anon, authenticated;

-- the owner tag in a lobby is set here from who is signed in, never from what the game sends
alter table public.lobby_players add column if not exists owner boolean not null default false;
create or replace function public.golf_mark_owner() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.owner := exists (select 1 from game_owner where user_id = auth.uid());
  return new;
end $$;
drop trigger if exists golf_owner_tag on public.lobby_players;
create trigger golf_owner_tag before insert on public.lobby_players for each row execute function public.golf_mark_owner();
revoke all on function public.golf_mark_owner() from public, anon, authenticated;

create or replace function public.golf_join(p_code text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare l lobbies; p lobby_players;
begin
  select * into l from lobbies where code = upper(trim(p_code)) for update;
  if not found then raise exception 'No lobby with that code.'; end if;
  if l.started then raise exception 'That match has already started.'; end if;
  if (select count(*) from lobby_players where code = l.code) >= 8 then raise exception 'That lobby is full.'; end if;
  insert into lobby_players (code, name)
    values (l.code, coalesce(nullif(left(trim(p_name), 16), ''), 'Player')) returning * into p;
  return json_build_object('code', p.code, 'id', p.id, 'secret', p.secret);
end $$;

create or replace function public.golf_create(p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare c text; n int;
begin
  delete from lobbies where created_at < now() - interval '1 day';
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '')
      into c from generate_series(1, 5);
    insert into lobbies (code) values (c) on conflict do nothing;
    get diagnostics n = row_count;
    exit when n = 1;
  end loop;
  return golf_join(c, p_name);
end $$;

-- saves your scores (holes can be added, never rewritten) and returns the lobby
create or replace function public.golf_sync(p_id uuid, p_secret uuid, p_scores int[] default '{}') returns json
language plpgsql security definer set search_path = public as $$
declare me lobby_players; l lobbies; host bigint;
begin
  select * into me from lobby_players where id = p_id and secret = p_secret;
  if not found then raise exception 'You are no longer in that lobby.'; end if;
  select * into l from lobbies where code = me.code;
  update lobby_players set seen = now(), gone = false,
    scores = case when l.started
      and cardinality(p_scores) > cardinality(me.scores) and cardinality(p_scores) <= 18
      and 0 < all(p_scores) and p_scores[1:cardinality(me.scores)] = me.scores
      then p_scores else me.scores end
    where id = me.id;
  select min(joined) into host from lobby_players where code = l.code and not gone;
  return json_build_object('code', l.code, 'started', l.started, 'players',
    (select json_agg(json_build_object('name', name, 'scores', scores, 'gone', gone,
       'idle', extract(epoch from now() - seen)::int, 'me', id = me.id, 'host', joined = host, 'owner', owner) order by joined)
     from lobby_players where code = l.code));
end $$;

create or replace function public.golf_start(p_id uuid, p_secret uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me lobby_players;
begin
  select * into me from lobby_players where id = p_id and secret = p_secret;
  if not found then raise exception 'You are no longer in that lobby.'; end if;
  if me.joined <> (select min(joined) from lobby_players where code = me.code and not gone)
    then raise exception 'Only the host can start.'; end if;
  update lobbies set started = true where code = me.code;
end $$;

create or replace function public.golf_leave(p_id uuid, p_secret uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me lobby_players;
begin
  select * into me from lobby_players where id = p_id and secret = p_secret;
  if not found then return; end if;
  if (select started from lobbies where code = me.code)
    then update lobby_players set gone = true where id = me.id;
    else delete from lobby_players where id = me.id;
  end if;
end $$;

revoke all on function public.golf_join(text, text), public.golf_create(text), public.golf_sync(uuid, uuid, int[]),
  public.golf_start(uuid, uuid), public.golf_leave(uuid, uuid) from public;
grant execute on function public.golf_join(text, text), public.golf_create(text), public.golf_sync(uuid, uuid, int[]),
  public.golf_start(uuid, uuid), public.golf_leave(uuid, uuid) to anon, authenticated;

notify pgrst, 'reload schema';
-- Pocket Nine Golf profiles and friends. Run once in Supabase: SQL Editor, paste, Run.
create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique,
  name text not null,
  stats jsonb not null default '{}',
  seen timestamptz not null default now()
);
create table if not exists public.friendships (
  from_id uuid not null references public.profiles(user_id) on delete cascade,
  to_id uuid not null references public.profiles(user_id) on delete cascade,
  accepted boolean not null default false,
  primary key (from_id, to_id),
  check (from_id <> to_id)
);
create unique index if not exists friendships_pair on public.friendships (least(from_id, to_id), greatest(from_id, to_id));
-- no direct access to the tables: players only go through the functions below
alter table public.profiles enable row level security;
alter table public.friendships enable row level security;
revoke all on public.profiles, public.friendships from anon, authenticated;

-- your username comes from your sign-in, so nobody can take yours
create or replace function public.golf_me(p_name text, p_stats jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare mail text := auth.jwt() ->> 'email'; u text;
begin
  if auth.uid() is null or mail not like '%@pocket-nine-golf.a2flamee547.workers.dev' then raise exception 'Sign in first.'; end if;
  u := split_part(mail, '@', 1);
  if length(p_stats::text) > 1000 then raise exception 'Too much profile data.'; end if;
  insert into profiles (user_id, username, name, stats)
    values (auth.uid(), u, case when lower(p_name) = u then p_name else u end, p_stats)
    on conflict (user_id) do update set name = excluded.name, stats = excluded.stats, seen = now();
end $$;

create or replace function public.golf_card(p_id uuid) returns json
language sql security definer set search_path = public as $$
  select json_build_object('id', user_id, 'name', name, 'stats', stats,
    'owner', exists (select 1 from game_owner o where o.user_id = p.user_id),
    'levels', (select count(*) from levels where owner = p.user_id),
    'relation', case
      when p.user_id = auth.uid() then 'me'
      when exists (select 1 from friendships where accepted and least(from_id, to_id) = least(p.user_id, auth.uid()) and greatest(from_id, to_id) = greatest(p.user_id, auth.uid())) then 'friends'
      when exists (select 1 from friendships where from_id = auth.uid() and to_id = p.user_id) then 'sent'
      when exists (select 1 from friendships where from_id = p.user_id and to_id = auth.uid()) then 'received'
      else 'none' end)
  from profiles p where user_id = p_id
$$;

create or replace function public.golf_profile(p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare c json;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  c := golf_card(p_id);
  if c is null then raise exception 'That player has no profile yet.'; end if;
  return c;
end $$;

-- action is 'add', 'accept' or 'remove' (remove also declines or cancels a request)
create or replace function public.golf_friend(p_username text, p_action text) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); them uuid;
begin
  if not exists (select 1 from profiles where user_id = me) then raise exception 'Sign in first.'; end if;
  select user_id into them from profiles where username = lower(trim(p_username));
  if them is null then raise exception 'No player with that username. They need to sign in to the updated game first.'; end if;
  if them = me then raise exception 'That is you.'; end if;
  if p_action = 'remove' then
    delete from friendships where (from_id = me and to_id = them) or (from_id = them and to_id = me);
    return 'removed';
  end if;
  update friendships set accepted = true where from_id = them and to_id = me;
  if found then return 'friends'; end if;
  if p_action = 'accept' then raise exception 'That request is no longer there.'; end if;
  if exists (select 1 from friendships where from_id = me and to_id = them and accepted) then return 'friends'; end if;
  if (select count(*) from friendships where from_id = me and not accepted) >= 50 then raise exception 'You have too many requests waiting.'; end if;
  insert into friendships (from_id, to_id) values (me, them) on conflict do nothing;
  return 'sent';
end $$;

create or replace function public.golf_friends() returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Sign in first.'; end if;
  return json_build_object(
    'friends', coalesce((select json_agg(golf_card(p.user_id) order by p.username) from friendships f
       join profiles p on p.user_id = case when f.from_id = me then f.to_id else f.from_id end
       where f.accepted and me in (f.from_id, f.to_id)), '[]'),
    'incoming', coalesce((select json_agg(p.name order by p.username) from friendships f join profiles p on p.user_id = f.from_id where f.to_id = me and not f.accepted), '[]'),
    'outgoing', coalesce((select json_agg(p.name order by p.username) from friendships f join profiles p on p.user_id = f.to_id where f.from_id = me and not f.accepted), '[]'));
end $$;

revoke all on function public.golf_me(text, jsonb), public.golf_card(uuid), public.golf_profile(uuid),
  public.golf_friend(text, text), public.golf_friends() from public, anon, authenticated;
grant execute on function public.golf_me(text, jsonb), public.golf_profile(uuid),
  public.golf_friend(text, text), public.golf_friends() to authenticated;

notify pgrst, 'reload schema';
-- who is online, and invitations to a multiplayer lobby
create table if not exists public.invites (
  from_id uuid not null references public.profiles(user_id) on delete cascade,
  to_id uuid not null references public.profiles(user_id) on delete cascade,
  code text not null references public.lobbies(code) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (from_id, to_id)
);
alter table public.invites enable row level security;
revoke all on public.invites from anon, authenticated;

create or replace function public.golf_is_friend(a uuid, b uuid) returns boolean
language sql security definer set search_path = public as $$
  select exists (select 1 from friendships where accepted
    and least(from_id, to_id) = least(a, b) and greatest(from_id, to_id) = greatest(a, b))
$$;

-- the game calls this every few seconds: it marks you online and returns what is waiting for you
create or replace function public.golf_ping() returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  update profiles set seen = now() where user_id = me;
  if not found then raise exception 'Sign in first.'; end if;
  return json_build_object(
    'requests', (select count(*) from friendships where to_id = me and not accepted),
    'online', coalesce((select json_agg(p.user_id) from profiles p
       where p.seen > now() - interval '30 seconds' and golf_is_friend(me, p.user_id)), '[]'),
    'invites', coalesce((select json_agg(json_build_object('id', i.from_id, 'from', p.name, 'code', i.code, 'at', i.created_at) order by i.created_at desc)
       from invites i join profiles p on p.user_id = i.from_id join lobbies l on l.code = i.code
       where i.to_id = me and not l.started and i.created_at > now() - interval '2 minutes'
         and golf_is_friend(me, i.from_id)), '[]'));
end $$;

-- you can only invite a friend, and only to the lobby you are in
create or replace function public.golf_invite(p_to uuid, p_player uuid, p_secret uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c text;
begin
  if me is null then raise exception 'Sign in first.'; end if;
  if not golf_is_friend(me, p_to) then raise exception 'You can only invite friends.'; end if;
  select l.code into c from lobby_players q join lobbies l on l.code = q.code
    where q.id = p_player and q.secret = p_secret and not q.gone and not l.started;
  if c is null then raise exception 'You need to be in a lobby that has not started.'; end if;
  insert into invites (from_id, to_id, code) values (me, p_to, c)
    on conflict (from_id, to_id) do update set code = excluded.code, created_at = now();
end $$;

create or replace function public.golf_dismiss(p_from uuid) returns void
language sql security definer set search_path = public as $$
  delete from invites where to_id = auth.uid() and from_id = p_from
$$;

revoke all on function public.golf_is_friend(uuid, uuid), public.golf_ping(),
  public.golf_invite(uuid, uuid, uuid), public.golf_dismiss(uuid) from public, anon, authenticated;
grant execute on function public.golf_ping(), public.golf_invite(uuid, uuid, uuid), public.golf_dismiss(uuid) to authenticated;

notify pgrst, 'reload schema';
-- accounts the owner has banned (filled by owner.sql)
create table if not exists public.banned (
  user_id uuid primary key references auth.users(id) on delete cascade,
  at timestamptz not null default now()
);
alter table public.banned enable row level security;
revoke all on public.banned from anon, authenticated;

-- global leaderboard: the best 50 signed-in players, plus your own place. Anyone may look.
create or replace function public.golf_leaderboard(p_kind text) returns json
language plpgsql security definer set search_path = public as $$
declare out json;
begin
  if p_kind not in ('all', 'front', 'back', 'aces') then raise exception 'No such leaderboard.'; end if;
  with s as (
    select user_id, name, stats ->> 'ball' as ball,
      case when stats ->> p_kind ~ '^[0-9]{1,6}$' then (stats ->> p_kind)::int end as v
    from profiles p where not exists (select 1 from banned b where b.user_id = p.user_id)),
  r as (
    select *, rank() over (order by case when p_kind = 'aces' then -v else v end) as place,
      row_number() over (order by case when p_kind = 'aces' then -v else v end, name) as n
    from s
    where v >= case p_kind when 'all' then 18 when 'aces' then 1 else 9 end)
  select coalesce(json_agg(json_build_object('id', user_id, 'name', name, 'ball', ball, 'score', v,
      'place', place, 'me', coalesce(user_id = auth.uid(), false)) order by n), '[]')
    into out from r where n <= 50 or user_id = auth.uid();
  return out;
end $$;

revoke all on function public.golf_leaderboard(text) from public;
grant execute on function public.golf_leaderboard(text) to anon, authenticated;

notify pgrst, 'reload schema';
