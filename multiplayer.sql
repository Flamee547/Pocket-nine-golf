-- Pocket Nine Golf multiplayer. Run once in Supabase: SQL Editor, paste, Run.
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
       'idle', extract(epoch from now() - seen)::int, 'me', id = me.id, 'host', joined = host) order by joined)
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
