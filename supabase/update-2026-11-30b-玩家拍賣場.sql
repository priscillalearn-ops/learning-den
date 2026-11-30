-- =====================================================================
-- 玩家拍賣場＋新手服裝減量（2026-11-30）
-- 先合併 PR、等網站更新（約 1～2 分鐘）再到 Supabase → SQL Editor 整份貼上執行。整份可以重跑。
--
-- 1. 拍賣場：玩家把自己的服裝、傢俱、寵物、坐騎、盲盒獎品上架，別的玩家用金幣買
--    ・上架時東西先「寄放」在拍賣場（從自己的收藏拿掉，身上穿的、房間擺的也會換回預設），
--      下架就還給你；同一件東西不會同時賣兩次
--    ・買賣全部在資料庫函式裡一次做完（鎖住那筆上架），兩個人同時按買只有一個人買得到
--    ・不能買自己的、不能買已經有的、封鎖關係之間看不到也買不到
--    ・成交收 10% 手續費（至少 1 金幣），賣家拿 90%
--    ・價格上限：商店商品 = 原價 2 倍（至少 50）；盲盒 N 200／R 500／SR 1200／SSR 2500
--    ・每人最多同時上架 8 件
--    ・不能賣：禮包、任務、好感度、花園交換、釣魚、降臨月曆、探險隊、單字卡解鎖的獎勵，
--      還有這次「原本免費、改收費前就穿在身上」補發的服裝
-- 2. 新手服裝減量：忍者、太空人、小廚師、名偵探、海盜、小公主、森林精靈這 19 件改成要買
--    已經穿在身上的同學直接送他（不能拿去拍賣）
-- 3. 金幣怎麼算：錢包 = 賺的 + coin_tx − purchases.price。上架時 purchases 那筆拿掉，
--    同時記一筆 coin_tx −原價（auction:list），所以上架不會多出錢；下架反過來（auction:cancel）；
--    買家的 purchases.price = 成交價；賣家拿 coin_tx +實收（auction:sell）
--    盲盒的抽獎池（gacha_off）完全沒有動到，絕版的盲盒獎品也可以在拍賣場買賣
-- =====================================================================

-- ---------- 1. 新手服裝改收費（先把正在穿的同學補發，再改價格） ----------
alter table public.purchases add column if not exists no_trade boolean not null default false;

insert into public.purchases (user_id, item_id, price, no_trade)
select distinct l.user_id, e.v, 0, true
from public.looks l, jsonb_each_text(l.outfit) e(k, v)
where e.v in ('hat_ninja','hat_astro','hat_chef','hat_detective','hat_pirate','hat_tiara','hat_elf',
              'top_ninja','top_astro','top_chef','top_coat','top_navy','top_royal','top_sport','top_forest',
              'acc_ninja','acc_eyepatch','acc_mustache','acc_freckle')
  and exists (select 1 from public.shop_items s where s.id = e.v)
on conflict (user_id, item_id) do nothing;

update public.shop_items s set price = v.p from (values
  ('hat_ninja',120),('hat_astro',180),('hat_chef',80),('hat_detective',100),('hat_pirate',120),('hat_tiara',200),('hat_elf',100),
  ('top_ninja',120),('top_astro',180),('top_chef',80),('top_coat',120),('top_navy',90),('top_royal',200),('top_sport',60),('top_forest',100),
  ('acc_ninja',60),('acc_eyepatch',50),('acc_mustache',40),('acc_freckle',30)
) v(id, p) where s.id = v.id;

-- ---------- 2. 拍賣場資料表 ----------
create table if not exists public.auction_listings (
  id bigint generated always as identity primary key,
  seller uuid not null references public.profiles on delete cascade,
  item_id text not null references public.shop_items,
  price int not null check (price between 10 and 5000),
  orig_price int not null default 0,
  status text not null default 'active' check (status in ('active', 'sold', 'cancelled')),
  buyer uuid references public.profiles on delete set null,
  seller_seen boolean not null default true,
  created_at timestamptz not null default now(),
  closed_at timestamptz
);
create unique index if not exists auction_one_active on public.auction_listings (seller, item_id) where status = 'active';
create index if not exists auction_active on public.auction_listings (created_at desc) where status = 'active';
alter table public.auction_listings enable row level security;
drop policy if exists "看自己的拍賣" on public.auction_listings;
create policy "看自己的拍賣" on public.auction_listings for select to authenticated
  using (seller = auth.uid() or buyer = auth.uid());

-- 這件東西最多能賣多少；不能賣就回傳 null
create or replace function public.auction_cap(it public.shop_items)
returns int language sql immutable as $$
  select case
    when it.bundle is not null or it.unlock_cards is not null then null
    when it.gacha is not null then case it.gacha when 'N' then 200 when 'R' then 500 when 'SR' then 1200 else 2500 end
    when it.price > 0 then least(5000, greatest(50, it.price * 2))
    else null end;
$$;

-- 逛拍賣場：所有上架中的（封鎖關係之間互相看不到）
create or replace function public.auction_browse()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(x order by x.created_at desc), '[]') from (
    select a.id, a.item_id, a.price, a.created_at, p.name as seller_name, a.seller = auth.uid() as mine
    from public.auction_listings a join public.profiles p on p.id = a.seller
    where a.status = 'active' and not public.is_blocked_between(auth.uid(), a.seller)
    order by a.created_at desc limit 300) x;
$$;

-- 我的拍賣：上架中＋最近賣掉的；順便告訴我哪些東西可以賣、上限多少
create or replace function public.auction_mine()
returns json language plpgsql security definer set search_path = public as $$
declare r json;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select json_build_object(
    'active', coalesce((select json_agg(json_build_object('id', id, 'item_id', item_id, 'price', price, 'created_at', created_at) order by created_at desc)
      from public.auction_listings where seller = auth.uid() and status = 'active'), '[]'),
    'sold', coalesce((select json_agg(json_build_object('id', a.id, 'item_id', a.item_id, 'price', a.price,
        'got', a.price - greatest(1, a.price / 10), 'buyer_name', p.name, 'closed_at', a.closed_at, 'new', not a.seller_seen) order by a.closed_at desc)
      from (select * from public.auction_listings where seller = auth.uid() and status = 'sold' order by closed_at desc limit 20) a
      left join public.profiles p on p.id = a.buyer), '[]'),
    'sellable', coalesce((select json_object_agg(pu.item_id, public.auction_cap(s))
      from public.purchases pu join public.shop_items s on s.id = pu.item_id
      where pu.user_id = auth.uid() and not pu.no_trade and public.auction_cap(s) is not null), '{}'),
    'wallet', public.wallet_balance(auth.uid())) into r;
  update public.auction_listings set seller_seen = true where seller = auth.uid() and status = 'sold' and not seller_seen;
  return r;
end $$;

-- 有沒有新賣掉的（進城市時提示用）
create or replace function public.auction_unseen()
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from public.auction_listings where seller = auth.uid() and status = 'sold' and not seller_seen;
$$;

-- 上架
create or replace function public.auction_list(p_item text, p_price int)
returns json language plpgsql security definer set search_path = public as $$
declare it public.shop_items; pu public.purchases; cap int; lid bigint;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  cap := public.auction_cap(it);
  if cap is null then raise exception '這個是獎勵限定的，不能拍賣'; end if;
  select * into pu from public.purchases where user_id = auth.uid() and item_id = p_item for update;
  if not found then raise exception '你沒有這個東西'; end if;
  if pu.no_trade then raise exception '這件是改版前送你的，不能拍賣'; end if;
  if p_price is null or p_price < 10 or p_price > cap then raise exception '價格要在 10 到 % 金幣之間', cap; end if;
  if (select count(*) from public.auction_listings where seller = auth.uid() and status = 'active') >= 8 then
    raise exception '最多同時上架 8 件，先賣掉或下架幾件'; end if;
  -- 寄放：從收藏拿掉，金幣維持不變
  delete from public.purchases where user_id = auth.uid() and item_id = p_item;
  if pu.price <> 0 then
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -pu.price, 'auction:list', p_item);
  end if;
  -- 身上穿的、房間擺的換回預設
  update public.looks set
    room = coalesce((select jsonb_object_agg(k, v) from jsonb_each(room) e(k, v) where v <> to_jsonb(p_item)), '{}'),
    outfit = coalesce((select jsonb_object_agg(k, v) from jsonb_each(outfit) e(k, v) where v <> to_jsonb(p_item)), '{}'),
    updated_at = now()
  where user_id = auth.uid()
    and (exists (select 1 from jsonb_each(room) e(k, v) where v = to_jsonb(p_item))
      or exists (select 1 from jsonb_each(outfit) e(k, v) where v = to_jsonb(p_item)));
  insert into public.auction_listings (seller, item_id, price, orig_price) values (auth.uid(), p_item, p_price, pu.price)
    returning id into lid;
  return json_build_object('id', lid, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 下架：還給自己（如果這段時間又買了一件一樣的，就把當初的錢退給你）
create or replace function public.auction_cancel(p_id bigint)
returns json language plpgsql security definer set search_path = public as $$
declare a public.auction_listings;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into a from public.auction_listings where id = p_id for update;
  if not found or a.seller <> auth.uid() then raise exception '找不到這筆上架'; end if;
  if a.status <> 'active' then raise exception '這件已經賣掉或下架了'; end if;
  update public.auction_listings set status = 'cancelled', closed_at = now() where id = p_id;
  if exists (select 1 from public.purchases where user_id = auth.uid() and item_id = a.item_id) then
    if a.orig_price <> 0 then
      insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), a.orig_price, 'auction:refund', a.item_id);
    end if;
  else
    insert into public.purchases (user_id, item_id, price) values (auth.uid(), a.item_id, a.orig_price);
    if a.orig_price <> 0 then
      insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), a.orig_price, 'auction:cancel', a.item_id);
    end if;
  end if;
  return json_build_object('item', a.item_id, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 購買：鎖住那筆上架，一次做完扣款、交貨、付錢給賣家
create or replace function public.auction_buy(p_id bigint)
returns json language plpgsql security definer set search_path = public as $$
declare a public.auction_listings; fee int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into a from public.auction_listings where id = p_id for update;
  if not found or a.status <> 'active' then raise exception '這件剛剛被買走或下架了'; end if;
  if a.seller = auth.uid() then raise exception '不能買自己上架的東西'; end if;
  if public.is_blocked_between(auth.uid(), a.seller) then raise exception '沒辦法跟這位同學交易'; end if;
  if exists (select 1 from public.purchases where user_id = auth.uid() and item_id = a.item_id) then
    raise exception '你已經有這個了'; end if;
  if public.wallet_balance(auth.uid()) < a.price then raise exception '金幣不夠'; end if;
  fee := greatest(1, a.price / 10);
  update public.auction_listings set status = 'sold', buyer = auth.uid(), closed_at = now(), seller_seen = false where id = p_id;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), a.item_id, a.price);
  insert into public.coin_tx (user_id, amount, kind, ref) values (a.seller, a.price - fee, 'auction:sell', a.item_id);
  return json_build_object('item', a.item_id, 'price', a.price, 'wallet', public.wallet_balance(auth.uid()));
end $$;

do $$ declare f text; begin
  foreach f in array array['auction_cap(public.shop_items)','auction_browse()','auction_mine()','auction_unseen()',
                           'auction_list(text,integer)','auction_cancel(bigint)','auction_buy(bigint)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------- 3. 檢查（跑完看最後的結果） ----------
--    程式用到的資料表、欄位、函式都在（應該全部 true）
select t as 名稱, to_regclass('public.' || t) is not null as 存在
from unnest(array['auction_listings','purchases','shop_items','coin_tx','looks','profiles','blocks']) t
union all
select 'purchases.no_trade', exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'purchases' and column_name = 'no_trade')
union all
select f, to_regprocedure('public.' || f) is not null
from unnest(array['auction_browse()','auction_mine()','auction_unseen()','auction_list(text,integer)','auction_cancel(bigint)',
                  'auction_buy(bigint)','wallet_balance(uuid)','is_blocked_between(uuid,uuid)','save_look(jsonb,jsonb)']) f;
