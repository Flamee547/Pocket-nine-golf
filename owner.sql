-- Pocket Nine Golf owner powers. Run online.sql first.
-- BEFORE RUNNING: on the LAST lines, replace YOUR_USERNAME with your game username.
create table if not exists public.game_owner (user_id uuid primary key references auth.users(id) on delete cascade);
create table if not exists public.banned (
  user_id uuid primary key references auth.users(id) on delete cascade,
  at timestamptz not null default now()
);
-- players can't read or write these; only the functions below, and you in the dashboard
alter table public.game_owner enable row level security;
alter table public.banned enable row level security;
revoke all on public.game_owner, public.banned from anon, authenticated;

create or replace function public.golf_is_owner() returns boolean
language sql security definer set search_path = public as $$
  select exists (select 1 from game_owner where user_id = auth.uid())
$$;

create or replace function public.golf_need_owner() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not golf_is_owner() then raise exception 'Only the game owner can do that.'; end if;
end $$;

create or replace function public.golf_admin_delete_level(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform golf_need_owner();
  delete from levels where id = p_id;
  if not found then raise exception 'That level is already gone.'; end if;
end $$;

create or replace function public.golf_admin_rename_level(p_id bigint, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := left(trim(p_name), 24);
begin
  perform golf_need_owner();
  if coalesce(n, '') = '' then raise exception 'Type a name first.'; end if;
  -- the name is stored twice: on the row and inside the level itself
  update levels set name = n, data = jsonb_set(data::text::jsonb, '{name}', to_jsonb(n))::text where id = p_id;
  if not found then raise exception 'That level is already gone.'; end if;
end $$;

create or replace function public.golf_admin_is_banned(p_user uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  perform golf_need_owner();
  return exists (select 1 from banned where user_id = p_user);
end $$;

create or replace function public.golf_admin_ban(p_user uuid, p_ban boolean, p_delete_levels boolean default false) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform golf_need_owner();
  if p_user = auth.uid() then raise exception 'You cannot ban yourself.'; end if;
  if not p_ban then delete from banned where user_id = p_user; return; end if;
  insert into banned (user_id) values (p_user) on conflict do nothing;
  delete from invites where from_id = p_user;
  delete from friendships where from_id = p_user and not accepted;
  if p_delete_levels then delete from levels where owner = p_user; end if;
end $$;

create or replace function public.golf_admin_find(p_username text) returns uuid
language plpgsql security definer set search_path = public as $$
declare them uuid;
begin
  perform golf_need_owner();
  select user_id into them from profiles where username = lower(trim(p_username));
  if them is null then raise exception 'No player with that username.'; end if;
  return them;
end $$;

create or replace function public.golf_admin_banned() returns json
language plpgsql security definer set search_path = public as $$
begin
  perform golf_need_owner();
  return coalesce((select json_agg(json_build_object('id', b.user_id, 'name', coalesce(p.name, 'Unknown')) order by b.at desc)
    from banned b left join profiles p on p.user_id = b.user_id), '[]');
end $$;

-- banned accounts can't publish, host or join a match, invite, or send friend requests
create or replace function public.golf_block_banned() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from banned where user_id = auth.uid()) then
    raise exception 'You have been banned from online play.';
  end if;
  return new;
end $$;
drop trigger if exists golf_banned on public.levels;
create trigger golf_banned before insert on public.levels for each row execute function public.golf_block_banned();
drop trigger if exists golf_banned on public.lobby_players;
create trigger golf_banned before insert on public.lobby_players for each row execute function public.golf_block_banned();
drop trigger if exists golf_banned on public.invites;
create trigger golf_banned before insert or update on public.invites for each row execute function public.golf_block_banned();
drop trigger if exists golf_banned on public.friendships;
create trigger golf_banned before insert on public.friendships for each row execute function public.golf_block_banned();

-- publishing needs an account, so a ban can't be dodged by signing out
drop policy if exists "guests can publish" on public.levels;
revoke insert on public.levels from anon;

-- the leaderboard again, now without banned players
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

revoke all on function public.golf_is_owner(), public.golf_need_owner(), public.golf_admin_delete_level(bigint),
  public.golf_admin_rename_level(bigint, text), public.golf_admin_is_banned(uuid), public.golf_admin_ban(uuid, boolean, boolean),
  public.golf_admin_find(text), public.golf_admin_banned(), public.golf_block_banned() from public, anon, authenticated;
grant execute on function public.golf_is_owner(), public.golf_admin_delete_level(bigint),
  public.golf_admin_rename_level(bigint, text), public.golf_admin_is_banned(uuid), public.golf_admin_ban(uuid, boolean, boolean),
  public.golf_admin_find(text), public.golf_admin_banned() to authenticated;

notify pgrst, 'reload schema';

-- owner-set difficulties (also in difficulty.sql)
alter table public.levels add column if not exists difficulty text;

create or replace function public.golf_admin_set_difficulty(p_id bigint, p_difficulty text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform golf_need_owner();
  if p_difficulty is not null and p_difficulty not in ('Beginner','Easy','Medium','Hard','Expert','Insane','Extreme','Nightmare') then
    raise exception 'No such difficulty.';
  end if;
  update levels set difficulty = p_difficulty where id = p_id;
  if not found then raise exception 'That level is already gone.'; end if;
end $$;

-- players can't pick their own difficulty while publishing, or change it later
create or replace function public.golf_keep_difficulty() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not golf_is_owner() then new.difficulty := null; end if;
  return new;
end $$;
drop trigger if exists golf_difficulty on public.levels;
create trigger golf_difficulty before insert on public.levels for each row execute function public.golf_keep_difficulty();
revoke update on public.levels from anon, authenticated;

revoke all on function public.golf_admin_set_difficulty(bigint, text), public.golf_keep_difficulty() from public, anon, authenticated;
grant execute on function public.golf_admin_set_difficulty(bigint, text) to authenticated;

notify pgrst, 'reload schema';

-- make yourself the one owner: change YOUR_USERNAME below
do $$
declare me uuid;
begin
  select user_id into me from public.profiles where username = lower('YOUR_USERNAME');
  if me is null then raise exception 'No player with that username. Replace YOUR_USERNAME with yours, and sign in to the game once first.'; end if;
  delete from public.game_owner;
  insert into public.game_owner values (me);
end $$;
