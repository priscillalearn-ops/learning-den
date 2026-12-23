-- =====================================================================
-- 專屬聖誕大禮包（2026-12-23；整份重跑也沒關係）
-- 每個帳號領一次：盲盒抽卡包＝10 張盲盒券（許願池免費抽 10 次，不花金幣、不算每日 10 抽）。
-- 領取期間：執行後立刻開放，到 12/31（台北時間）為止。券沒有使用期限。
-- 新增 1 張資料表 xmas_gift_claims、1 個函式 claim_xmas_gift()；不改任何現有的表、函式和機率。
-- 請先執行這份、再合併 PR：更新紀錄會公告禮包，先開好才領得到（還沒跑時網頁只是不出現禮包，不會壞）。
-- =====================================================================

create table if not exists public.xmas_gift_claims (
  user_id uuid not null references public.profiles on delete cascade,
  year int not null,
  claimed_at timestamptz not null default now(),
  primary key (user_id, year)
);
alter table public.xmas_gift_claims enable row level security;
drop policy if exists "看自己的聖誕禮包" on public.xmas_gift_claims;
create policy "看自己的聖誕禮包" on public.xmas_gift_claims for select to authenticated using (user_id = auth.uid());
revoke all on public.xmas_gift_claims from anon, authenticated;
grant select on public.xmas_gift_claims to authenticated;

create or replace function public.claim_xmas_gift()
returns json language plpgsql security definer set search_path = public as $$
declare got boolean; d date := public.taipei_today();
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  if d < date '2026-12-23' or d > date '2026-12-31' then raise exception '聖誕大禮包的領取時間結束了'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  insert into public.xmas_gift_claims (user_id, year) values (auth.uid(), extract(year from d)::int)
    on conflict (user_id, year) do nothing;
  got := found;
  if got then
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 10)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 10;
  end if;
  return json_build_object('claimed', got,
    'tickets', coalesce((select tickets from public.gacha_state where user_id = auth.uid()), 0));
end $$;
revoke all on function public.claim_xmas_gift() from public, anon;
grant execute on function public.claim_xmas_gift() to authenticated;

-- 檢查：應該看到 資料表 = xmas_gift_claims、函式 = claim_xmas_gift()
select to_regclass('public.xmas_gift_claims') as 資料表, to_regprocedure('public.claim_xmas_gift()') as 函式;
