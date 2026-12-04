-- =====================================================================
-- 2026-12-04：段考週加成提早結束（改成 12/3 結束）＋聖誕小遊戲「打雪仗」領金幣
-- 整份重跑也沒關係。網站更新好（約 1～2 分鐘）之後再執行。
-- 這份不新增資料表，只用到已存在的 app_events、coin_tx 和 taipei_today()、wallet_balance()。
-- =====================================================================

-- 1. 段考週加成：原本 11/30～12/6，改成到 12/3 就結束（執行後立刻不再 ×3、不再掉盲盒券）
update public.app_events set end_day = '2026-12-03'
  where name = '段考週加成' and start_day = '2026-11-30';

-- 2. 小遊戲領獎：多收 'snowball'（打雪仗），只在 12 月（台北時間）開放，每場最多 20、每天最多 40
create or replace function public.claim_game(p_game text, p_score int, p_level int default 1)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int; cap int; lv int := greatest(1, least(coalesce(p_level, 1), 4));
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed', 'granny', 'tower', 'halloween', 'trick', 'words', 'adventure', 'hideseek', 'npc', 'snowball') then raise exception '沒有這個遊戲'; end if;
  if p_game in ('halloween', 'trick') and not (extract(month from public.taipei_today()) = 10
      or (extract(month from public.taipei_today()) = 11 and extract(day from public.taipei_today()) <= 7)) then
    raise exception '萬聖節活動結束了'; end if;
  if p_game = 'snowball' and extract(month from public.taipei_today()) <> 12 then
    raise exception '打雪仗只在 12 月開放'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  cap := 15 + 3 * (lv - 1);
  if p_game in ('halloween', 'trick', 'adventure', 'snowball') then cap := 20; end if;
  if p_game = 'hideseek' then cap := 15; end if;
  if p_game = 'npc' then cap := 5; end if;
  r := greatest(0, least(coalesce(p_score, 0), cap, 40 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_game(text, integer, integer) from public, anon;
grant execute on function public.claim_game(text, integer, integer) to authenticated;

-- 3. 檢查：跑完下面兩行應該看到 end_day = 2026-12-03，以及 snowball 在遊戲清單裡
select name, start_day, end_day, mult from public.app_events where start_day = '2026-11-30';
select position('snowball' in pg_get_functiondef('public.claim_game(text,int,int)'::regprocedure)) > 0 as has_snowball;
