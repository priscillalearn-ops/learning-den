-- =====================================================================
-- 2026-11-30：段考週加成 ×3（11/30～12/6）＋聖誕節新品 12 件（12/1～12/31 販售）
-- 整份重跑也沒關係。請等網站更新好（約 1～2 分鐘）再執行。
-- =====================================================================

-- 1. 段考週加成：答題、專注金幣 ×3，每天各一次機會掉盲盒券
insert into public.app_events (name, start_day, end_day, mult, drop_rate)
  values ('段考週加成', '2026-11-30', '2026-12-06', 3, 0.4) on conflict (name, start_day) do nothing;

-- 2. 聖誕節新品（不放進資料庫的話，學生按購買會失敗）
insert into public.shop_items (id, slot, price, unlock_cards, avail_from, avail_until, gacha, bundle, gacha_off) values
  ('pet_gingerbread', 'pet', 300, null, '12-01', '12-31', null, null, false),
  ('hat_santa_green', 'hat', 150, null, '12-01', '12-31', null, null, false),
  ('top_santa', 'top', 150, null, '12-01', '12-31', null, null, false),
  ('top_elf', 'top', 150, null, '12-01', '12-31', null, null, false),
  ('wall_xmas', 'wall', 200, null, '12-01', '12-31', null, null, false),
  ('floor_xmas', 'floor', 150, null, '12-01', '12-31', null, null, false),
  ('win_xmas', 'window', 180, null, '12-01', '12-31', null, null, false),
  ('poster_gift', 'poster', 100, null, '12-01', '12-31', null, null, false),
  ('plant_xmastree', 'plant', 160, null, '12-01', '12-31', null, null, false),
  ('lamp_wreath', 'lamp', 140, null, '12-01', '12-31', null, null, false),
  ('rug_cane', 'rug', 130, null, '12-01', '12-31', null, null, false),
  ('bed_xmas', 'bed', 350, null, '12-01', '12-31', null, null, false)
on conflict (id) do update set slot = excluded.slot, price = excluded.price, unlock_cards = excluded.unlock_cards, avail_from = excluded.avail_from, avail_until = excluded.avail_until, gacha = excluded.gacha, bundle = excluded.bundle, gacha_off = excluded.gacha_off;
