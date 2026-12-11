-- =====================================================================
-- 2026-12-11：跨年活動（12/31～1/3）＋期末考週金幣加成
-- 整份重跑也沒關係。網站更新好（約 1～2 分鐘）之後再執行。
-- 這份不新增資料表，只用到已存在的 app_events、shop_items 和 item_on_sale()、taipei_today()。
-- =====================================================================

-- 1. 限定商品可以跨年賣：avail_from > avail_until 代表跨年（例如 12-31～01-03）
--    原本的萬聖節（10-01～11-07）、聖誕節（12-01～12-31）判斷方式不變。
create or replace function public.item_on_sale(it public.shop_items)
returns boolean language sql stable as $$
  select it.unlock_cards is null and it.gacha is null and (it.avail_from is null
    or case when it.avail_from <= it.avail_until
         then to_char(public.taipei_today(), 'MM-DD') between it.avail_from and it.avail_until
         else to_char(public.taipei_today(), 'MM-DD') >= it.avail_from
           or to_char(public.taipei_today(), 'MM-DD') <= it.avail_until end);
$$;

-- 2. 新年限定商品 4 件（只在 12/31～1/3 能買）
insert into public.shop_items (id, slot, price, avail_from, avail_until) values
  ('hat_party',        'hat',    150, '12-31', '01-03'),
  ('top_newyear',      'top',    150, '12-31', '01-03'),
  ('poster_fireworks', 'poster', 100, '12-31', '01-03'),
  ('win_fireworks',    'window', 180, '12-31', '01-03')
on conflict (id) do update set slot = excluded.slot, price = excluded.price,
  avail_from = excluded.avail_from, avail_until = excluded.avail_until;

-- 3. 金幣加成週：新年 ×2、期末考預備週 ×2、期末考週 ×3（同名同日期就不重複加）
insert into public.app_events (name, start_day, end_day, mult, drop_rate)
select v.name, v.s::date, v.e::date, v.m, 0.4
from (values ('新年加成',         '2026-12-31', '2027-01-03', 2),
             ('期末考預備週加成', '2027-01-11', '2027-01-17', 2),
             ('期末考週加成',     '2027-01-18', '2027-01-20', 3)) v(name, s, e, m)
where not exists (select 1 from public.app_events a where a.name = v.name and a.start_day = v.s::date);

-- 4. 檢查：應該看到 3 筆活動、4 件商品，以及 on_sale_now = false（今天還沒到 12/31）
select name, start_day, end_day, mult from public.app_events where start_day >= '2026-12-31' order by start_day;
select id, price, avail_from, avail_until, public.item_on_sale(s) as on_sale_now
  from public.shop_items s where id in ('hat_party', 'top_newyear', 'poster_fireworks', 'win_fireworks');
