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
