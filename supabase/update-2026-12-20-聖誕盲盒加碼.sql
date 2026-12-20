-- =====================================================================
-- 聖誕盲盒加碼：許願池盲盒多 10 款聖誕新品（2026-12-20；整份重跑也沒關係）
-- 冬季雪夜系列 13 款照樣抽得到（不絕版），加上這 10 款共 23 款。
-- 機率（N 60%／R 28%／SR 10%／SSR 2%）、保底、每天 10 抽、重複換金幣都不變。
-- 只新增 shop_items 的資料列，沒有新資料表、沒有改函式；gacha_pull 會自動從新品裡抽。
-- ⚠ 請先合併 PR、等網站更新好（約 1～2 分鐘）再執行，否則舊版網頁看不懂新獎品。
-- =====================================================================

insert into public.shop_items (id, slot, price, unlock_cards, avail_from, avail_until, gacha, bundle, gacha_off) values
  ('acc_bell', 'acc', 9999, null, null, null, 'N', null, false),
  ('poster_sock', 'poster', 9999, null, null, null, 'N', null, false),
  ('plant_poinsettia', 'plant', 9999, null, null, null, 'N', null, false),
  ('top_xmasknit', 'top', 9999, null, null, null, 'R', null, false),
  ('pet_nutcracker', 'pet', 9999, null, null, null, 'R', null, false),
  ('lamp_cane', 'lamp', 9999, null, null, null, 'R', null, false),
  ('acc_xmaslights', 'acc', 9999, null, null, null, 'SR', null, false),
  ('win_santa', 'window', 9999, null, null, null, 'SR', null, false),
  ('pet_xmasstar', 'pet', 9999, null, null, null, 'SSR', null, false),
  ('hat_xmastree', 'hat', 9999, null, null, null, 'SSR', null, false)
on conflict (id) do update set slot = excluded.slot, price = excluded.price, unlock_cards = excluded.unlock_cards, avail_from = excluded.avail_from, avail_until = excluded.avail_until, gacha = excluded.gacha, bundle = excluded.bundle, gacha_off = excluded.gacha_off;

-- 檢查：應該看到 N 7／R 7／SR 5／SSR 4（共 23 款抽得到）
select gacha, count(*) as 抽得到的款數 from public.shop_items
where gacha is not null and not gacha_off group by gacha order by gacha;
