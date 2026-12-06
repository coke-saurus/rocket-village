-- =====================================================================
--  업데이트 007 · 로켓단 회의 일정: "내 일정 확인 완료"
--  확인한 사람만 불참이 아닌 날에 "참석 가능"으로 셈. 회의를 확정하면 확인 상태만 초기화
--  (불참 체크는 그대로). Supabase > SQL Editor 에 붙여넣고 Run. 여러 번 실행해도 안전합니다.
--  005 를 먼저 실행해야 합니다.
-- =====================================================================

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
