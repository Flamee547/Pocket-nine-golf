-- Lets the game owner set a level's difficulty. Run owner.sql first. Safe to run more than once.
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
