-- =====================================================================
--  로켓단 마을 사이트 · Supabase 스키마
--  Supabase 대시보드 > SQL Editor 에 전체를 붙여넣고 Run 하세요.
--  여러 번 실행해도 안전하도록 작성되어 있습니다.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. 고정 관리자 (마인크래프트 닉네임)
--    ▼ 아래 고정 관리자 닉네임 (바꾸려면 여기를 수정)
-- ---------------------------------------------------------------------
create table if not exists public.fixed_admins (
  mc_name text primary key
);
insert into public.fixed_admins (mc_name) values ('debug_stick')
on conflict do nothing;

-- ---------------------------------------------------------------------
-- 1. 회원 프로필 (디스코드 로그인 시 자동 생성)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id              uuid primary key references auth.users(id) on delete cascade,
  discord_id      text,
  discord_name    text,
  discord_avatar  text,
  mc_name         text check (mc_name ~ '^[A-Za-z0-9_]{1,16}$'),
  mc_uuid         text,
  mc_verified     boolean not null default false,
  mc_verified_via text,                       -- 'microsoft' | 'admin'
  role            text not null default 'member'
                  check (role in ('member', 'rocket', 'admin')),
  banned          boolean not null default false,   -- 차단된 회원
  created_at      timestamptz not null default now()
);
alter table public.profiles add column if not exists banned boolean not null default false;


-- 인증된 닉네임은 한 사람만 가질 수 있음
create unique index if not exists profiles_verified_mc_name
  on public.profiles (lower(mc_name)) where mc_verified;

-- ---------------------------------------------------------------------
-- 2. 권한 확인 함수
-- ---------------------------------------------------------------------
create or replace function public.is_fixed_admin(uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from profiles p
    join fixed_admins f on lower(f.mc_name) = lower(p.mc_name)
    where p.id = uid and p.mc_verified and not p.banned
  );
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' and not banned from profiles where id = auth.uid()), false)
      or public.is_fixed_admin(auth.uid());
$$;

create or replace function public.is_rocket()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role in ('rocket', 'admin') and not banned from profiles where id = auth.uid()), false)
      or public.is_fixed_admin(auth.uid());
$$;

create or replace function public.is_verified()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select mc_verified and not banned from profiles where id = auth.uid()), false);
$$;

create or replace function public.my_access()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'admin',    public.is_admin(),
    'rocket',   public.is_rocket(),
    'fixed',    public.is_fixed_admin(auth.uid()),
    'verified', public.is_verified(),
    'banned',   coalesce((select banned from profiles where id = auth.uid()), false)
  );
$$;

-- 차단 목록 (디스코드 계정 기준)
create table if not exists public.banned_users (
  discord_id  text primary key,
  name        text,                 -- 차단할 때의 닉네임 (기록용)
  reason      text,
  banned_by   uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);
alter table public.banned_users enable row level security;
revoke all on public.banned_users from anon, authenticated;
grant select on public.banned_users to authenticated;
drop policy if exists banned_read on public.banned_users;
create policy banned_read on public.banned_users
  for select to authenticated using (public.is_admin());

-- ---------------------------------------------------------------------
-- 3. 가입 시 프로필 생성 트리거
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, discord_id, discord_name, discord_avatar, banned)
  values (
    new.id,
    new.raw_user_meta_data ->> 'provider_id',
    coalesce(new.raw_user_meta_data -> 'custom_claims' ->> 'global_name',
             new.raw_user_meta_data ->> 'full_name',
             new.raw_user_meta_data ->> 'name'),
    new.raw_user_meta_data ->> 'avatar_url',
    exists (select 1 from public.banned_users b where b.discord_id = new.raw_user_meta_data ->> 'provider_id')
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 4. 프로필 변경 보호 트리거
--    - 일반 회원: 자기 닉네임만 바꿀 수 있고, 바꾸면 인증이 풀림
--    - 관리자: 인증/권한 변경 가능 (관리자 권한 부여·회수는 고정 관리자만)
--    - 고정 관리자의 닉네임·인증은 사이트에서 못 바꿈 (SQL에서만)
-- ---------------------------------------------------------------------
create or replace function public.guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- 서버 함수(서비스 키)나 SQL Editor 에서의 변경은 그대로 허용
  if auth.uid() is null then
    return new;
  end if;

  new.id := old.id;
  new.discord_id := old.discord_id;
  new.created_at := old.created_at;

  if public.is_fixed_admin(old.id)
     and (new.mc_name is distinct from old.mc_name
          or new.mc_verified is distinct from old.mc_verified) then
    raise exception '고정 관리자의 닉네임과 인증 상태는 사이트에서 바꿀 수 없습니다';
  end if;

  if public.is_admin() then
    if new.role is distinct from old.role
       and (new.role = 'admin' or old.role = 'admin')
       and not public.is_fixed_admin(auth.uid()) then
      raise exception '관리자 권한은 고정 관리자만 주거나 뺄 수 있습니다';
    end if;
    if new.mc_name is distinct from old.mc_name then
      new.mc_uuid := null;
    end if;
    if new.mc_verified and (not old.mc_verified or new.mc_name is distinct from old.mc_name) then
      new.mc_verified_via := 'admin';
    end if;
    if not new.mc_verified then
      new.mc_verified_via := null;
    end if;
    return new;
  end if;

  -- 일반 회원 (RLS 때문에 본인 행만 여기까지 옴)
  new.role := old.role;
  new.mc_verified := old.mc_verified;
  new.mc_verified_via := old.mc_verified_via;
  new.mc_uuid := old.mc_uuid;
  if new.mc_name is distinct from old.mc_name then
    new.mc_verified := false;
    new.mc_verified_via := null;
    new.mc_uuid := null;
  end if;
  return new;
end $$;

drop trigger if exists guard_profile on public.profiles;
create trigger guard_profile
  before update on public.profiles
  for each row execute function public.guard_profile();

-- ---------------------------------------------------------------------
-- 5. 게시판 (공지 / 포켓몬 의뢰 / PVP 대회 / 경매 모집)
-- ---------------------------------------------------------------------
create table if not exists public.posts (
  id          bigint generated always as identity primary key,
  board       text not null check (board in ('notice', 'request', 'pvp', 'auction')),
  title       text not null check (char_length(title) between 1 and 80),
  body        text not null default '' check (char_length(body) <= 2000),
  meta        jsonb not null default '{}'::jsonb,
  status      text not null default 'open' check (status in ('open', 'closed')),
  author_id   uuid default auth.uid() references public.profiles(id) on delete set null,
  closes_at   timestamptz,                      -- 이 시각이 지나면 자동 마감
  notified_at timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists posts_board_created on public.posts (board, created_at desc);

-- 의뢰 수락 / 대회 참가 / 경매 참여 신청
create table if not exists public.entries (
  id          bigint generated always as identity primary key,
  post_id     bigint not null references public.posts(id) on delete cascade,
  user_id     uuid default auth.uid() references public.profiles(id) on delete set null,
  message     text not null default '' check (char_length(message) <= 300),
  notified_at timestamptz,
  created_at  timestamptz not null default now(),
  unique (post_id, user_id)
);

-- ---------------------------------------------------------------------
-- 6. 로켓단 전용: 보유 포켓몬 / 구해요 / 거래 예약
-- ---------------------------------------------------------------------
create table if not exists public.rocket_listings (
  id         bigint generated always as identity primary key,
  kind       text not null check (kind in ('have', 'need')),
  pokemon    text not null check (char_length(pokemon) between 1 and 40),
  details    text not null default '' check (char_length(details) <= 500),
  meta       jsonb not null default '{}'::jsonb,   -- 포켓몬 상세 (특성, 성격, 개체값, 이로치)
  status     text not null default 'open' check (status in ('open', 'done')),
  author_id  uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.rocket_reservations (
  id           bigint generated always as identity primary key,
  listing_id   bigint not null references public.rocket_listings(id) on delete cascade,
  requester_id uuid default auth.uid() references public.profiles(id) on delete set null,
  message      text not null check (char_length(message) between 1 and 300),
  status       text not null default 'pending' check (status in ('pending', 'done', 'cancelled')),
  notified_at  timestamptz,
  created_at   timestamptz not null default now()
);

-- 회원이 삭제돼도 글·신청·예약은 남기고 작성자만 비움 ('탈퇴한 회원'으로 표시)
do $$
declare r record;
begin
  for r in
    select con.conname, rel.relname
    from pg_constraint con
    join pg_class rel on rel.oid = con.conrelid
    join pg_namespace n on n.oid = rel.relnamespace
    where n.nspname = 'public' and con.contype = 'f'
      and con.confrelid = 'public.profiles'::regclass
      and rel.relname in ('posts', 'entries', 'rocket_listings', 'rocket_reservations')
  loop
    execute format('alter table public.%I drop constraint %I', r.relname, r.conname);
  end loop;
end $$;
alter table public.posts               alter column author_id    drop not null;
alter table public.entries             alter column user_id      drop not null;
alter table public.rocket_listings     alter column author_id    drop not null;
alter table public.rocket_reservations alter column requester_id drop not null;
alter table public.posts               add constraint posts_author_id_fkey
  foreign key (author_id) references public.profiles(id) on delete set null;
alter table public.entries             add constraint entries_user_id_fkey
  foreign key (user_id) references public.profiles(id) on delete set null;
alter table public.rocket_listings     add constraint rocket_listings_author_id_fkey
  foreign key (author_id) references public.profiles(id) on delete set null;
alter table public.rocket_reservations add constraint rocket_reservations_requester_id_fkey
  foreign key (requester_id) references public.profiles(id) on delete set null;

-- 예전에 만든 DB에도 새 칸이 생기도록
alter table public.posts           add column if not exists closes_at timestamptz;
alter table public.rocket_listings add column if not exists meta jsonb not null default '{}'::jsonb;

-- 포켓몬 의뢰: 의뢰자의 거래 수락 / 거절 (상태는 서버만 바꿈)
alter table public.entries add column if not exists status        text not null default 'pending';
alter table public.entries add column if not exists decided_at    timestamptz;
alter table public.entries add column if not exists dm_channel_id text;
alter table public.entries add column if not exists dm_message_id text;
do $$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'entries_status_check' and conrelid = 'public.entries'::regclass) then
    alter table public.entries add constraint entries_status_check
      check (status in ('pending', 'accepted', 'declined'));
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 7. 테이블 권한 (컬럼 단위로 필요한 것만 허용)
-- ---------------------------------------------------------------------
revoke all on public.fixed_admins, public.profiles, public.posts, public.entries,
              public.rocket_listings, public.rocket_reservations from anon;
revoke insert, update, delete on public.fixed_admins, public.profiles, public.posts,
              public.entries, public.rocket_listings, public.rocket_reservations from authenticated;

grant select on public.fixed_admins, public.profiles, public.posts, public.entries,
              public.rocket_listings, public.rocket_reservations to authenticated;

grant update (discord_name, discord_avatar, mc_name, mc_verified, role) on public.profiles to authenticated;

grant insert (board, title, body, meta, closes_at) on public.posts to authenticated;
grant update (title, body, meta, status, closes_at) on public.posts to authenticated;
grant delete on public.posts to authenticated;

grant insert (post_id, message) on public.entries to authenticated;
grant delete on public.entries to authenticated;

grant insert (kind, pokemon, details, meta) on public.rocket_listings to authenticated;
grant update (pokemon, details, status, meta) on public.rocket_listings to authenticated;
grant delete on public.rocket_listings to authenticated;

grant insert (listing_id, message) on public.rocket_reservations to authenticated;
grant update (status) on public.rocket_reservations to authenticated;

grant usage, select on all sequences in schema public to authenticated;

-- ---------------------------------------------------------------------
-- 8. 행 단위 보안 (RLS)
-- ---------------------------------------------------------------------
alter table public.fixed_admins        enable row level security;
alter table public.profiles            enable row level security;
alter table public.posts               enable row level security;
alter table public.entries             enable row level security;
alter table public.rocket_listings     enable row level security;
alter table public.rocket_reservations enable row level security;

-- 고정 관리자 목록: 로그인한 사람은 읽기만
drop policy if exists fixed_admins_read on public.fixed_admins;
create policy fixed_admins_read on public.fixed_admins
  for select to authenticated using (true);

-- 프로필
drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles
  for select to authenticated using (true);

drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update to authenticated
  using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());

-- 게시글
drop policy if exists posts_read on public.posts;
create policy posts_read on public.posts
  for select to authenticated using (true);

drop policy if exists posts_insert on public.posts;
create policy posts_insert on public.posts
  for insert to authenticated
  with check (author_id = auth.uid()
              and public.is_verified()
              and (board not in ('notice', 'pvp', 'auction') or public.is_admin()));  -- 공지·PVP 대회·경매는 관리자만

drop policy if exists posts_update on public.posts;
create policy posts_update on public.posts
  for update to authenticated
  using (author_id = auth.uid() or public.is_admin())
  with check (author_id = auth.uid() or public.is_admin());

drop policy if exists posts_delete on public.posts;
create policy posts_delete on public.posts
  for delete to authenticated using (public.is_admin());

-- 신청
drop policy if exists entries_read on public.entries;
create policy entries_read on public.entries
  for select to authenticated using (true);

drop policy if exists entries_insert on public.entries;
create policy entries_insert on public.entries
  for insert to authenticated
  with check (user_id = auth.uid()
              and public.is_verified()
              and exists (select 1 from public.posts p
                          where p.id = post_id and p.status = 'open' and p.board <> 'notice'
                            and p.author_id is not null
                            and (p.closes_at is null or p.closes_at > now())));

drop policy if exists entries_delete on public.entries;
create policy entries_delete on public.entries
  for delete to authenticated
  using ((user_id = auth.uid() and status = 'pending') or public.is_admin());

-- 로켓단 게시글
drop policy if exists rocket_listings_read on public.rocket_listings;
create policy rocket_listings_read on public.rocket_listings
  for select to authenticated using (public.is_rocket());

drop policy if exists rocket_listings_insert on public.rocket_listings;
create policy rocket_listings_insert on public.rocket_listings
  for insert to authenticated
  with check (public.is_rocket() and author_id = auth.uid());

drop policy if exists rocket_listings_update on public.rocket_listings;
create policy rocket_listings_update on public.rocket_listings
  for update to authenticated
  using (public.is_rocket() and (author_id = auth.uid() or public.is_admin()))
  with check (public.is_rocket() and (author_id = auth.uid() or public.is_admin()));

drop policy if exists rocket_listings_delete on public.rocket_listings;
create policy rocket_listings_delete on public.rocket_listings
  for delete to authenticated
  using (public.is_rocket() and (author_id = auth.uid() or public.is_admin()));

-- 로켓단 예약 (당사자와 관리자만 볼 수 있음)
drop policy if exists rocket_reservations_read on public.rocket_reservations;
create policy rocket_reservations_read on public.rocket_reservations
  for select to authenticated
  using (public.is_rocket() and (
           requester_id = auth.uid()
           or public.is_admin()
           or exists (select 1 from public.rocket_listings l
                      where l.id = listing_id and l.author_id = auth.uid())));

drop policy if exists rocket_reservations_insert on public.rocket_reservations;
create policy rocket_reservations_insert on public.rocket_reservations
  for insert to authenticated
  with check (public.is_rocket()
              and requester_id = auth.uid()
              and exists (select 1 from public.rocket_listings l
                          where l.id = listing_id and l.status = 'open'
                            and l.author_id <> auth.uid()));

drop policy if exists rocket_reservations_update on public.rocket_reservations;
create policy rocket_reservations_update on public.rocket_reservations
  for update to authenticated
  using (public.is_rocket() and (
           requester_id = auth.uid()
           or public.is_admin()
           or exists (select 1 from public.rocket_listings l
                      where l.id = listing_id and l.author_id = auth.uid())))
  with check (true);

-- ---------------------------------------------------------------------
-- 9. 글 규칙 (포켓몬 의뢰 7일 마감·1인 1의뢰, PVP·경매 기본 7일 마감, 마감 시각)
-- ---------------------------------------------------------------------
--    - 포켓몬 의뢰(관리자 제외): 7일 뒤 자동 마감, 모집 중인 의뢰는 1인 1개, 마감 후 다시 열기 불가
--    - 마감 시각은 지금보다 뒤여야 함
create or replace function public.guard_post()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- 서버 함수(서비스 키)나 SQL Editor 에서의 변경은 그대로 허용
  if auth.uid() is null then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if new.board = 'request' and not public.is_admin() then
      perform pg_advisory_xact_lock(hashtext('request:' || new.author_id::text));
      if exists (select 1 from posts
                 where author_id = new.author_id and board = 'request' and status = 'open'
                   and (closes_at is null or closes_at > now())) then
        raise exception '이미 모집 중인 포켓몬 의뢰가 있어요. 기존 의뢰가 마감된 뒤에 올릴 수 있어요.';
      end if;
      new.closes_at := now() + interval '7 days';
    end if;
    -- PVP 대회 · 경매: 마감 시각을 비워 두면 7일 뒤 자동 마감 (관리자 포함)
    if new.board in ('pvp', 'auction') and new.closes_at is null then
      new.closes_at := now() + interval '7 days';
    end if;
    if new.closes_at is not null and new.closes_at <= now() then
      raise exception '마감 시각은 지금보다 뒤여야 해요.';
    end if;
    return new;
  end if;

  -- UPDATE
  if old.board = 'request' and not public.is_admin() then
    new.closes_at := old.closes_at;
    if new.status = 'open' and old.status <> 'open' then
      raise exception '마감된 의뢰는 다시 열 수 없어요. 새 의뢰를 올려 주세요.';
    end if;
  end if;
  if old.board in ('pvp', 'auction') and new.closes_at is distinct from old.closes_at then
    if new.closes_at is null then
      new.closes_at := now() + interval '7 days';
    elsif new.closes_at <= now() then
      raise exception '마감 시각은 지금보다 뒤여야 해요.';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists guard_post on public.posts;
create trigger guard_post
  before insert or update on public.posts
  for each row execute function public.guard_post();


-- 끝. 이제 사이트에서 디스코드로 로그인한 뒤 SETUP.md 의 "고정 관리자 인증" 단계를 진행하세요.

-- ---------------------------------------------------------------------
-- 로켓단 회의 일정 (불참 날짜 + 메모, 회의 확정 알림)
-- ---------------------------------------------------------------------
-- 1) 불참 날짜: 한 사람이 하루에 한 줄, 짧은 메모 (예: 21시 이후 가능)
create table if not exists public.meeting_absences (
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  day        date not null,
  note       text not null default '' check (char_length(note) <= 40),
  created_at timestamptz not null default now(),
  primary key (user_id, day)
);

-- 2) 확정된 회의 (관리자가 서버를 통해서만 만들고 취소함 → 로켓단 전원에게 DM)
create table if not exists public.meetings (
  id         bigint generated always as identity primary key,
  starts_at  timestamptz not null,
  note       text not null default '' check (char_length(note) <= 300),
  status     text not null default 'set' check (status in ('set', 'cancelled')),
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists meetings_starts_at on public.meetings (starts_at);

-- 3) 로켓단 명단 (로켓단 · 관리자 · 고정 관리자, 차단 제외)
create or replace function public.rocket_roster()
returns setof public.profiles language sql stable security definer set search_path = public as $$
  select p.* from profiles p
  where not p.banned
    and (p.role in ('rocket', 'admin')
         or (p.mc_verified and exists (select 1 from fixed_admins f where lower(f.mc_name) = lower(p.mc_name))))
  order by lower(coalesce(p.mc_name, p.discord_name, ''));
$$;
revoke all on function public.rocket_roster() from public, anon;
grant execute on function public.rocket_roster() to authenticated, service_role;

-- 4) 권한: 로켓단만 보고, 자기 불참만 표시 · 수정 · 취소
revoke all on public.meeting_absences, public.meetings from anon;
revoke insert, update, delete on public.meeting_absences, public.meetings from authenticated;
grant select on public.meeting_absences, public.meetings to authenticated;
grant insert (day, note) on public.meeting_absences to authenticated;
grant update (note) on public.meeting_absences to authenticated;
grant delete on public.meeting_absences to authenticated;

alter table public.meeting_absences enable row level security;
alter table public.meetings         enable row level security;

drop policy if exists meeting_absences_read on public.meeting_absences;
create policy meeting_absences_read on public.meeting_absences
  for select to authenticated using (public.is_rocket());

drop policy if exists meeting_absences_insert on public.meeting_absences;
create policy meeting_absences_insert on public.meeting_absences
  for insert to authenticated
  with check (user_id = auth.uid() and public.is_rocket()
              and day >= (now() at time zone 'Asia/Seoul')::date
              and day <= (now() at time zone 'Asia/Seoul')::date + 366);

drop policy if exists meeting_absences_update on public.meeting_absences;
create policy meeting_absences_update on public.meeting_absences
  for update to authenticated
  using (user_id = auth.uid() and public.is_rocket())
  with check (user_id = auth.uid() and public.is_rocket());

drop policy if exists meeting_absences_delete on public.meeting_absences;
create policy meeting_absences_delete on public.meeting_absences
  for delete to authenticated
  using ((user_id = auth.uid() and public.is_rocket()) or public.is_admin());

drop policy if exists meetings_read on public.meetings;
create policy meetings_read on public.meetings
  for select to authenticated using (public.is_rocket());

-- ---------------------------------------------------------------------
-- 로켓단 표시 닉네임 (관리자가 정하고, 로켓단 탭에서만 보임)
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 로켓단 회의 일정: 내 일정 확인 완료 (회의 확정 시 서버가 초기화)
-- ---------------------------------------------------------------------
create table if not exists public.meeting_checks (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  checked_at timestamptz not null default now()
);

-- 로켓단만 볼 수 있고, 바꾸는 건 아래 함수로만 (본인 것만)
revoke all on public.meeting_checks from anon;
revoke insert, update, delete on public.meeting_checks from authenticated;
grant select on public.meeting_checks to authenticated;

alter table public.meeting_checks enable row level security;
drop policy if exists meeting_checks_read on public.meeting_checks;
create policy meeting_checks_read on public.meeting_checks
  for select to authenticated using (public.is_rocket());

create or replace function public.meeting_check(checked boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_rocket() then
    raise exception '로켓단만 일정 확인을 할 수 있어요.';
  end if;
  if checked then
    insert into meeting_checks (user_id, checked_at) values (auth.uid(), now())
      on conflict (user_id) do update set checked_at = excluded.checked_at;
  else
    delete from meeting_checks where user_id = auth.uid();
  end if;
end $$;
revoke all on function public.meeting_check(boolean) from public, anon;
grant execute on function public.meeting_check(boolean) to authenticated;
