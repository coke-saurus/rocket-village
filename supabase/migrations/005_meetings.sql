-- =====================================================================
--  업데이트 005 · 로켓단 회의 일정 (불참 날짜 + 메모, 회의 확정 알림)
--  Supabase > SQL Editor 에 전체를 붙여넣고 Run 하세요. 여러 번 실행해도 안전합니다.
-- =====================================================================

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
