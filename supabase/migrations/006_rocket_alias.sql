-- =====================================================================
--  업데이트 006 · 로켓단 표시 닉네임 (관리자가 정하고, 로켓단 탭에서만 보임)
--  Supabase > SQL Editor 에 전체를 붙여넣고 Run 하세요. 여러 번 실행해도 안전합니다.
-- =====================================================================

alter table public.profiles add column if not exists rocket_alias text;

do $$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'profiles_rocket_alias_check' and conrelid = 'public.profiles'::regclass) then
    alter table public.profiles add constraint profiles_rocket_alias_check
      check (rocket_alias is null or char_length(rocket_alias) between 1 and 16);
  end if;
end $$;

-- 같은 표시 닉네임은 한 사람만
create unique index if not exists profiles_rocket_alias_unique
  on public.profiles (lower(rocket_alias)) where rocket_alias is not null;

-- 관리자만 바꿀 수 있음 (회원이 직접 고칠 수 있는 칸이 아님)
create or replace function public.set_rocket_alias(target uuid, alias text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception '표시 닉네임은 관리자만 바꿀 수 있어요.';
  end if;
  alias := nullif(btrim(alias), '');
  if alias is not null and char_length(alias) > 16 then
    raise exception '표시 닉네임은 16자까지 쓸 수 있어요.';
  end if;
  if alias is not null and not exists (select 1 from public.rocket_roster() r where r.id = target) then
    raise exception '로켓단 · 관리자에게만 표시 닉네임을 줄 수 있어요.';
  end if;
  if alias is not null and exists (select 1 from profiles where lower(rocket_alias) = lower(alias) and id <> target) then
    raise exception '이미 다른 단원이 쓰는 표시 닉네임이에요.';
  end if;
  update profiles set rocket_alias = alias where id = target;
  if not found then
    raise exception '회원을 찾을 수 없어요.';
  end if;
end $$;
revoke all on function public.set_rocket_alias(uuid, text) from public, anon;
grant execute on function public.set_rocket_alias(uuid, text) to authenticated;

-- 로켓단에서 빠지면(일반 회원이 되거나 차단되면) 표시 닉네임도 지움
-- (트리거 이름을 zz_ 로 시작해 guard_profile 다음에 실행되게 함)
create or replace function public.clear_rocket_alias()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.rocket_alias is not null and (new.banned or (new.role = 'member'
     and not (new.mc_verified and exists (select 1 from fixed_admins f where lower(f.mc_name) = lower(new.mc_name))))) then
    new.rocket_alias := null;
  end if;
  return new;
end $$;

drop trigger if exists zz_clear_rocket_alias on public.profiles;
create trigger zz_clear_rocket_alias
  before update on public.profiles
  for each row execute function public.clear_rocket_alias();
