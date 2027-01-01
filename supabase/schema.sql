-- Learning Den 陪你一起讀書啦：Supabase 資料庫
-- 用法：Supabase 後台 → SQL Editor → New query → 整份貼上 → Run。重跑也不會壞。
-- 原則：學生只能改自己的資料；留言大家看得到；答題紀錄只有自己看得到，統計數字用函式算。

-- 玩家資料（只存暱稱、等級、班級代碼，不存 email）
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 10),
  tier text not null check (tier in ('kid','teen','sage')),
  class_code text check (char_length(class_code) <= 8),
  created_at timestamptz not null default now()
);

-- 今日一題作答（每人每天每個等級一筆）
create table if not exists public.answers (
  user_id uuid not null references public.profiles on delete cascade,
  day date not null,
  tier text not null,
  qid text not null,
  choice int not null,
  correct boolean not null,
  created_at timestamptz not null default now(),
  primary key (user_id, day, tier)
);
create index if not exists answers_qid_day on public.answers (qid, day);

-- 留言（老師把 hidden 改成 true 就會從畫面消失）
create table if not exists public.comments (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  day date not null,
  tier text not null,
  body text not null check (char_length(body) between 1 and 60),
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists comments_day_tier on public.comments (day, tier, created_at);

-- 檢舉（只有老師在後台看得到）
create table if not exists public.reports (
  id bigint generated always as identity primary key,
  comment_id bigint not null references public.comments on delete cascade,
  reporter uuid not null default auth.uid() references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  unique (comment_id, reporter)
);

-- 封鎖名單
create table if not exists public.blocks (
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  blocked_id uuid not null references public.profiles on delete cascade,
  primary key (user_id, blocked_id)
);

-- 讀書房專注紀錄
create table if not exists public.focus_sessions (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  day date not null,
  minutes int not null check (minutes between 1 and 120),
  created_at timestamptz not null default now()
);

-- 單字卡收藏
create table if not exists public.cards (
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  word text not null,
  zh text not null default '',
  n int not null default 1,
  primary key (user_id, word)
);

-- ---------- 權限（Row Level Security） ----------
alter table public.profiles enable row level security;
alter table public.answers enable row level security;
alter table public.comments enable row level security;
alter table public.reports enable row level security;
alter table public.blocks enable row level security;
alter table public.focus_sessions enable row level security;
alter table public.cards enable row level security;

drop policy if exists "看得到大家的暱稱" on public.profiles;
create policy "看得到大家的暱稱" on public.profiles for select to authenticated using (true);
drop policy if exists "建立自己的資料" on public.profiles;
create policy "建立自己的資料" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "修改自己的資料" on public.profiles;
create policy "修改自己的資料" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "只看自己的作答" on public.answers;
create policy "只看自己的作答" on public.answers for select to authenticated using (user_id = auth.uid());
drop policy if exists "只寫自己的作答" on public.answers;
create policy "只寫自己的作答" on public.answers for insert to authenticated
  with check (user_id = auth.uid() and day between current_date - 1 and current_date + 1);

drop policy if exists "看得到沒被隱藏的留言" on public.comments;
create policy "看得到沒被隱藏的留言" on public.comments for select to authenticated using (not hidden or user_id = auth.uid());
drop policy if exists "用自己的名義留言" on public.comments;
create policy "用自己的名義留言" on public.comments for insert to authenticated
  with check (user_id = auth.uid() and not hidden
    and tier = (select p.tier from public.profiles p where p.id = auth.uid())
    -- 國小只能送貼圖
    and (tier <> 'kid' or body in ('讚','好難','我答對','加油','好好玩')));

drop policy if exists "送出檢舉" on public.reports;
create policy "送出檢舉" on public.reports for insert to authenticated with check (reporter = auth.uid());

drop policy if exists "管理自己的封鎖名單" on public.blocks;
create policy "管理自己的封鎖名單" on public.blocks for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "自己的專注紀錄" on public.focus_sessions;
create policy "自己的專注紀錄" on public.focus_sessions for select to authenticated using (user_id = auth.uid());
drop policy if exists "寫入自己的專注紀錄" on public.focus_sessions;
create policy "寫入自己的專注紀錄" on public.focus_sessions for insert to authenticated
  with check (user_id = auth.uid() and day between current_date - 1 and current_date + 1);

drop policy if exists "自己的單字卡" on public.cards;
create policy "自己的單字卡" on public.cards for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------- 統計：今天這題幾個人答、答對幾個（不透露是誰） ----------
create or replace function public.daily_stats(p_qid text, p_day date)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('total', count(*), 'correct', count(*) filter (where correct))
  from public.answers where qid = p_qid and day = p_day;
$$;
revoke all on function public.daily_stats(text, date) from public, anon;
grant execute on function public.daily_stats(text, date) to authenticated;

-- =====================================================================
-- 好友與私訊：曾經連續打卡才解鎖（後面的更新改成 7 天）；國小不開放；只能加同等級的人
-- （打卡日 = 有作答或有完成專注的那天；只能記今天，不能補登過去）
-- =====================================================================

-- 這個人最長連續打卡幾天
create or replace function public.best_streak(p uuid)
returns int language sql stable security definer set search_path = public as $$
  with d as (
    select day from public.answers where user_id = p
    union select day from public.focus_sessions where user_id = p),
  g as (select day - (row_number() over (order by day))::int as grp from d)
  select coalesce(max(n), 0)::int from (select count(*) as n from g group by grp) x;
$$;

-- 能不能用好友與私訊
create or replace function public.dm_ok(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = p and tier <> 'kid')
     and public.best_streak(p) >= 15;
$$;

create table if not exists public.friendships (
  requester uuid not null default auth.uid() references public.profiles on delete cascade,
  addressee uuid not null references public.profiles on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  primary key (requester, addressee),
  check (requester <> addressee)
);

create or replace function public.are_friends(x uuid, y uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.friendships where status = 'accepted'
    and ((requester = x and addressee = y) or (requester = y and addressee = x)));
$$;

create or replace function public.is_blocked_between(x uuid, y uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.blocks
    where (user_id = x and blocked_id = y) or (user_id = y and blocked_id = x));
$$;

alter table public.friendships enable row level security;
drop policy if exists "看自己的好友關係" on public.friendships;
create policy "看自己的好友關係" on public.friendships for select to authenticated
  using (requester = auth.uid() or addressee = auth.uid());
drop policy if exists "送出好友邀請" on public.friendships;
create policy "送出好友邀請" on public.friendships for insert to authenticated
  with check (
    requester = auth.uid() and status = 'pending'
    and public.dm_ok(auth.uid()) and public.dm_ok(addressee)
    and (select tier from public.profiles where id = auth.uid()) = (select tier from public.profiles where id = addressee)
    and not public.is_blocked_between(auth.uid(), addressee)
    and not exists (select 1 from public.friendships f where f.requester = addressee and f.addressee = auth.uid()));
drop policy if exists "接受好友邀請" on public.friendships;
create policy "接受好友邀請" on public.friendships for update to authenticated
  using (addressee = auth.uid()) with check (addressee = auth.uid() and status = 'accepted');
drop policy if exists "取消或刪除好友" on public.friendships;
create policy "取消或刪除好友" on public.friendships for delete to authenticated
  using (requester = auth.uid() or addressee = auth.uid());

-- 私訊（管理員在後台看得到內容；畫面上會提醒學生）
create table if not exists public.messages (
  id bigint generated always as identity primary key,
  sender uuid not null default auth.uid() references public.profiles on delete cascade,
  recipient uuid not null references public.profiles on delete cascade,
  body text not null check (char_length(body) between 1 and 200),
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists messages_pair on public.messages (sender, recipient, created_at);
create index if not exists messages_unread on public.messages (recipient) where read_at is null;

alter table public.messages enable row level security;
drop policy if exists "看自己的私訊" on public.messages;
create policy "看自己的私訊" on public.messages for select to authenticated
  using (sender = auth.uid() or recipient = auth.uid());
drop policy if exists "只能傳給好友" on public.messages;
create policy "只能傳給好友" on public.messages for insert to authenticated
  with check (sender = auth.uid() and read_at is null
    and public.dm_ok(auth.uid()) and public.are_friends(auth.uid(), recipient)
    and not public.is_blocked_between(auth.uid(), recipient));

-- 標成已讀（只改 read_at，不讓人改訊息內容）
create or replace function public.mark_read(p_friend uuid)
returns void language sql security definer set search_path = public as $$
  update public.messages set read_at = now()
  where recipient = auth.uid() and sender = p_friend and read_at is null;
$$;
revoke all on function public.mark_read(uuid) from public, anon;
grant execute on function public.mark_read(uuid) to authenticated;

-- 用好友代碼（使用者編號前 6 碼）找人，只回傳暱稱和等級
create or replace function public.find_by_code(p_code text)
returns table (id uuid, name text, tier text)
language sql stable security definer set search_path = public as $$
  select id, name, tier from public.profiles
  where char_length(p_code) = 6 and upper(left(id::text, 6)) = upper(p_code) limit 1;
$$;
revoke all on function public.find_by_code(text) from public, anon;
grant execute on function public.find_by_code(text) to authenticated;

-- 私訊檢舉（老師在後台看得到被檢舉的訊息）
create table if not exists public.message_reports (
  id bigint generated always as identity primary key,
  message_id bigint not null references public.messages on delete cascade,
  reporter uuid not null default auth.uid() references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  unique (message_id, reporter)
);
alter table public.message_reports enable row level security;
drop policy if exists "檢舉收到的私訊" on public.message_reports;
create policy "檢舉收到的私訊" on public.message_reports for insert to authenticated
  with check (reporter = auth.uid()
    and exists (select 1 from public.messages m where m.id = message_id and m.recipient = auth.uid()));

revoke all on function public.best_streak(uuid) from public, anon;
grant execute on function public.best_streak(uuid) to authenticated;

-- 新私訊即時推播
do $$ begin
  alter publication supabase_realtime add table public.messages;
exception when duplicate_object then null; end $$;

-- =====================================================================
-- 錯題本、班級排行（2026-09-28 新增；整份重跑即可）
-- =====================================================================
create table if not exists public.mistakes (
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  qid text not null,
  n int not null default 1,
  updated_at timestamptz not null default now(),
  primary key (user_id, qid)
);
alter table public.mistakes enable row level security;
drop policy if exists "自己的錯題本" on public.mistakes;
create policy "自己的錯題本" on public.mistakes for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- 目前連續打卡天數（以台灣日期算，今天還沒打卡也算到昨天為止）
create or replace function public.current_streak(p uuid)
returns int language sql stable security definer set search_path = public as $$
  with d as (
    select day from public.answers where user_id = p
    union select day from public.focus_sessions where user_id = p),
  g as (select day, day - (row_number() over (order by day))::int as grp from d),
  runs as (select max(day) as last_day, count(*) as n from g group by grp)
  select coalesce((select n from runs
    where last_day >= (now() at time zone 'Asia/Taipei')::date - 1
    order by last_day desc limit 1), 0)::int;
$$;

-- 同班（同班級代碼）本週專注排行；沒填班級代碼就回傳空的
create or replace function public.class_board()
returns table (name text, tier text, week_minutes int, streak int, is_me boolean)
language sql stable security definer set search_path = public as $$
  select p.name, p.tier,
    coalesce((select sum(f.minutes) from public.focus_sessions f
      where f.user_id = p.id and f.day > (now() at time zone 'Asia/Taipei')::date - 7), 0)::int,
    public.current_streak(p.id),
    p.id = auth.uid()
  from public.profiles p
  where p.class_code is not null
    and p.class_code = (select class_code from public.profiles where id = auth.uid())
  order by 3 desc, 4 desc
  limit 30;
$$;
revoke all on function public.current_streak(uuid) from public, anon;
grant execute on function public.current_streak(uuid) to authenticated;
revoke all on function public.class_board() from public, anon;
grant execute on function public.class_board() to authenticated;

-- =====================================================================
-- 老師後台（2026-09-28 新增；整份重跑即可）
-- teachers：誰是老師（classes 留空 = 看得到所有班）
-- mutes：被老師禁言的學生
-- 兩張表都開 RLS 但不給任何學生權限，只能透過下面的 teacher_* 函式或後台 SQL 操作
-- 把自己設成老師（登入過網站一次之後，在 SQL Editor 執行）：
--   insert into public.teachers (user_id) select id from auth.users where email = '你的 Gmail';
-- =====================================================================
create table if not exists public.teachers (
  user_id uuid primary key references auth.users on delete cascade,
  classes text[]
);
alter table public.teachers enable row level security;

create table if not exists public.mutes (
  user_id uuid primary key references public.profiles on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.mutes enable row level security;

create or replace function public.is_teacher()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.teachers where user_id = auth.uid());
$$;

-- 老師看得到這個班嗎
create or replace function public.teacher_can_see(p_class text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.teachers t where t.user_id = auth.uid()
    and (t.classes is null or p_class = any (t.classes)));
$$;

create or replace function public.is_muted(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.mutes where user_id = p);
$$;

-- 被禁言就不能留言、傳私訊
drop policy if exists "用自己的名義留言" on public.comments;
create policy "用自己的名義留言" on public.comments for insert to authenticated
  with check (user_id = auth.uid() and not hidden and not public.is_muted(auth.uid())
    and tier = (select p.tier from public.profiles p where p.id = auth.uid())
    and (tier <> 'kid' or body in ('讚','好難','我答對','加油','好好玩')));
drop policy if exists "只能傳給好友" on public.messages;
create policy "只能傳給好友" on public.messages for insert to authenticated
  with check (sender = auth.uid() and read_at is null and not public.is_muted(auth.uid())
    and public.dm_ok(auth.uid()) and public.are_friends(auth.uid(), recipient)
    and not public.is_blocked_between(auth.uid(), recipient));

-- 老師看得到的班級與人數
create or replace function public.teacher_classes()
returns table (class_code text, students int)
language sql stable security definer set search_path = public as $$
  select coalesce(p.class_code, ''), count(*)::int from public.profiles p
  where public.teacher_can_see(p.class_code)
     or (p.class_code is null and exists (select 1 from public.teachers t where t.user_id = auth.uid() and t.classes is null))
  group by 1 order by 1;
$$;

-- 班級學生報表（p_class 傳 '' 代表沒填班級代碼的學生）
create or replace function public.teacher_class_report(p_class text)
returns table (user_id uuid, name text, email text, tier text, muted boolean,
  today_done boolean, streak int, best int, week_minutes int,
  week_answers int, week_correct int, mistakes int, last_day date)
language sql stable security definer set search_path = public as $$
  with t as (select (now() at time zone 'Asia/Taipei')::date as d),
  s as (select p.* from public.profiles p
    where coalesce(p.class_code, '') = p_class
      and (public.teacher_can_see(p.class_code)
        or (p.class_code is null and exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null)))),
  act as (select user_id, day from public.answers union select user_id, day from public.focus_sessions)
  select s.id, s.name, u.email::text, s.tier, public.is_muted(s.id),
    exists (select 1 from act a, t where a.user_id = s.id and a.day = t.d),
    public.current_streak(s.id), public.best_streak(s.id),
    coalesce((select sum(f.minutes) from public.focus_sessions f, t where f.user_id = s.id and f.day > t.d - 7), 0)::int,
    (select count(*) from public.answers a, t where a.user_id = s.id and a.day > t.d - 7)::int,
    (select count(*) from public.answers a, t where a.user_id = s.id and a.day > t.d - 7 and a.correct)::int,
    (select count(*) from public.mistakes m where m.user_id = s.id)::int,
    (select max(day) from act a where a.user_id = s.id)
  from s left join auth.users u on u.id = s.id
  order by 6 desc, 7 desc, s.name;
$$;

-- 被檢舉的留言
create or replace function public.teacher_comment_reports()
returns table (comment_id bigint, body text, day date, hidden boolean,
  author_id uuid, author text, class_code text, reports int, last_report timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.body, c.day, c.hidden, c.user_id, p.name, p.class_code, count(r.id)::int, max(r.created_at)
  from public.reports r join public.comments c on c.id = r.comment_id join public.profiles p on p.id = c.user_id
  where public.is_teacher() and (public.teacher_can_see(p.class_code)
    or exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null))
  group by c.id, p.name, p.class_code order by max(r.created_at) desc limit 100;
$$;

-- 被檢舉的私訊
create or replace function public.teacher_message_reports()
returns table (message_id bigint, body text, created_at timestamptz,
  sender_id uuid, sender text, recipient text, class_code text, reports int)
language sql stable security definer set search_path = public as $$
  select m.id, m.body, m.created_at, m.sender, ps.name, pr.name, ps.class_code, count(r.id)::int
  from public.message_reports r join public.messages m on m.id = r.message_id
  join public.profiles ps on ps.id = m.sender join public.profiles pr on pr.id = m.recipient
  where public.is_teacher() and (public.teacher_can_see(ps.class_code)
    or exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null))
  group by m.id, ps.name, pr.name, ps.class_code order by max(r.created_at) desc limit 100;
$$;

-- 班級最近 7 天的留言（含已隱藏）
create or replace function public.teacher_recent_comments(p_class text)
returns table (comment_id bigint, body text, day date, created_at timestamptz, hidden boolean, author_id uuid, author text)
language sql stable security definer set search_path = public as $$
  select c.id, c.body, c.day, c.created_at, c.hidden, c.user_id, p.name
  from public.comments c join public.profiles p on p.id = c.user_id
  where coalesce(p.class_code, '') = p_class
    and (public.teacher_can_see(p.class_code)
      or (p.class_code is null and exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null)))
    and c.day > (now() at time zone 'Asia/Taipei')::date - 7
  order by c.created_at desc limit 100;
$$;

-- 老師的處理動作（每個都先確認是老師）
create or replace function public.teacher_hide_comment(p_id bigint, p_hidden boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  update public.comments set hidden = p_hidden where id = p_id;
end $$;

create or replace function public.teacher_dismiss_comment(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  delete from public.reports where comment_id = p_id;
end $$;

create or replace function public.teacher_delete_message(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  delete from public.messages where id = p_id;
end $$;

create or replace function public.teacher_dismiss_message(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  delete from public.message_reports where message_id = p_id;
end $$;

create or replace function public.teacher_set_muted(p_user uuid, p_muted boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  if p_muted then insert into public.mutes (user_id) values (p_user) on conflict do nothing;
  else delete from public.mutes where user_id = p_user; end if;
end $$;

do $$ declare f text; begin
  foreach f in array array['is_teacher()','teacher_can_see(text)','is_muted(uuid)','teacher_classes()',
    'teacher_class_report(text)','teacher_comment_reports()','teacher_message_reports()',
    'teacher_recent_comments(text)','teacher_hide_comment(bigint,boolean)','teacher_dismiss_comment(bigint)',
    'teacher_delete_message(bigint)','teacher_dismiss_message(bigint)','teacher_set_muted(uuid,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- =====================================================================
-- 金幣、商店、房間與服裝（2026-09-28 新增；整份重跑即可）
-- 金幣不存在任何表裡：每次都從作答、專注、連續天數算出來，再扣掉買過的東西
-- =====================================================================
create table if not exists public.shop_items (
  id text primary key,
  slot text not null,
  price int not null check (price >= 0)
);
alter table public.shop_items enable row level security;
drop policy if exists "大家看得到商品" on public.shop_items;
create policy "大家看得到商品" on public.shop_items for select to authenticated using (true);

create table if not exists public.purchases (
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  item_id text not null references public.shop_items,
  price int not null,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table public.purchases enable row level security;
drop policy if exists "看自己買過的東西" on public.purchases;
create policy "看自己買過的東西" on public.purchases for select to authenticated using (user_id = auth.uid());

-- 房間佈置和服裝（大家都能來參觀，只能透過 save_look 修改）
create table if not exists public.looks (
  user_id uuid primary key references public.profiles on delete cascade,
  room jsonb not null default '{}',
  outfit jsonb not null default '{}',
  updated_at timestamptz not null default now()
);
alter table public.looks enable row level security;
drop policy if exists "可以參觀別人的房間" on public.looks;
create policy "可以參觀別人的房間" on public.looks for select to authenticated using (true);

-- 賺到的金幣（跟網頁 coinsEarned() 同一套算法）
create or replace function public.coins_earned(p uuid)
returns int language sql stable security definer set search_path = public as $$
  select (50
    + coalesce((select sum(10 + case when correct then 5 else 0 end) from public.answers where user_id = p), 0)
    + coalesce((select sum(least(m, 150)) from (
        select sum(minutes) as m from public.focus_sessions where user_id = p group by day) x), 0)
    + coalesce((select sum(c) from (values (3,20),(7,50),(15,100),(30,200),(60,400),(100,800)) v(d, c)
        where public.best_streak(p) >= d), 0)
  )::int;
$$;

create or replace function public.my_wallet()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('earned', e, 'spent', s, 'balance', e - s) from (
    select public.coins_earned(auth.uid()) as e,
      coalesce((select sum(price) from public.purchases where user_id = auth.uid()), 0)::int as s) x;
$$;

-- 買東西：價格以資料庫為準，金幣不夠就擋下
create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if it.price = 0 or exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then
    return public.coins_earned(auth.uid()) - coalesce((select sum(price) from public.purchases where user_id = auth.uid()), 0);
  end if;
  bal := public.coins_earned(auth.uid()) - coalesce((select sum(price) from public.purchases where user_id = auth.uid()), 0);
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;

-- 存房間佈置：每一格都要是這個位置的商品，而且是免費或買過的
create or replace function public.save_look(p_room jsonb, p_outfit jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if exists (
    select 1 from (select key, value from jsonb_each_text(coalesce(p_room, '{}'))
                   union all select key, value from jsonb_each_text(coalesce(p_outfit, '{}'))) kv
    left join public.shop_items s on s.id = kv.value
    where s.id is null or s.slot <> kv.key
       or (s.price > 0 and not exists (select 1 from public.purchases pu where pu.user_id = auth.uid() and pu.item_id = s.id))
  ) then raise exception '有還沒買的東西'; end if;
  insert into public.looks (user_id, room, outfit, updated_at) values (auth.uid(), coalesce(p_room, '{}'), coalesce(p_outfit, '{}'), now())
  on conflict (user_id) do update set room = excluded.room, outfit = excluded.outfit, updated_at = now();
end $$;

do $$ declare f text; begin
  foreach f in array array['coins_earned(uuid)','my_wallet()','buy_item(text)','save_look(jsonb,jsonb)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;


-- =====================================================================
-- 送禮給好友（2026-09-28 新增；整份重跑即可）
-- 金幣一次 10–100、每天最多送出 200；禮物是商店裡要付費的東西，對方沒有才能送
-- =====================================================================
create table if not exists public.gifts (
  id bigint generated always as identity primary key,
  sender uuid not null default auth.uid() references public.profiles on delete cascade,
  recipient uuid not null references public.profiles on delete cascade,
  kind text not null check (kind in ('coins', 'item')),
  amount int,
  item_id text,
  note text check (char_length(note) <= 30),
  seen boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.gifts enable row level security;
drop policy if exists "看自己送的和收到的禮物" on public.gifts;
create policy "看自己送的和收到的禮物" on public.gifts for select to authenticated using (sender = auth.uid() or recipient = auth.uid());

create or replace function public.send_gift(p_to uuid, p_kind text, p_amount int, p_item text, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare it public.shop_items; sent int; note text := nullif(trim(coalesce(p_note, '')), '');
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not public.are_friends(auth.uid(), p_to) then raise exception '只能送禮物給好友'; end if;
  if public.is_blocked_between(auth.uid(), p_to) then raise exception '沒辦法送給這位同學'; end if;
  if public.is_muted(auth.uid()) then note := null; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if p_kind = 'coins' then
    if p_amount is null or p_amount < 10 or p_amount > 100 then raise exception '一次可以送 10 到 100 金幣'; end if;
    select coalesce(-sum(amount), 0) into sent from public.coin_tx
      where user_id = auth.uid() and kind = 'gift_out' and day = public.taipei_today();
    if sent + p_amount > 200 then raise exception '今天送出的金幣已經到上限 200 了'; end if;
    if public.wallet_balance(auth.uid()) < p_amount then raise exception '金幣不夠'; end if;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -p_amount, 'gift_out', p_to::text), (p_to, p_amount, 'gift_in', auth.uid()::text);
  elsif p_kind = 'item' then
    select * into it from public.shop_items where id = p_item;
    if not found or it.price = 0 then raise exception '這個不能當禮物'; end if;
    if exists (select 1 from public.purchases where user_id = p_to and item_id = p_item) then raise exception '對方已經有這個了'; end if;
    if public.wallet_balance(auth.uid()) < it.price then raise exception '金幣不夠'; end if;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -it.price, 'gift_item', p_to::text);
    insert into public.purchases (user_id, item_id, price) values (p_to, p_item, 0);
  else raise exception '禮物種類不對'; end if;
  insert into public.gifts (sender, recipient, kind, amount, item_id, note)
    values (auth.uid(), p_to, p_kind, case when p_kind = 'coins' then p_amount end, case when p_kind = 'item' then p_item end, note);
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.my_gifts()
returns table (id bigint, sender_name text, kind text, amount int, item_id text, note text, seen boolean, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select g.id, p.name, g.kind, g.amount, g.item_id, g.note, g.seen, g.created_at
  from public.gifts g join public.profiles p on p.id = g.sender
  where g.recipient = auth.uid() order by g.created_at desc limit 20;
$$;

create or replace function public.gifts_seen()
returns void language sql security definer set search_path = public as $$
  update public.gifts set seen = true where recipient = auth.uid() and not seen;
$$;

do $$ declare f text; begin
  foreach f in array array['send_gift(uuid,text,integer,text,text)','my_gifts()','gifts_seen()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;


-- =====================================================================
-- 魔法餐廳與新小遊戲（2026-09-28 新增；整份重跑即可）
-- 每天吃一次飯＝打卡；復活也算一餐
-- =====================================================================
create table if not exists public.meals (
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  food text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, day)
);
alter table public.meals enable row level security;
drop policy if exists "看自己的吃飯紀錄" on public.meals;
create policy "看自己的吃飯紀錄" on public.meals for select to authenticated using (user_id = auth.uid());

create or replace function public.eat(p_food text)
returns json language plpgsql security definer set search_path = public as $$
declare price int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  price := case p_food when 'bento' then 0 when 'noodles' then 20 when 'tea' then 15 when 'pizza' then 30
    when 'sushi' then 35 when 'cake' then 40 when 'revive_quiz' then 0 when 'revive_pay' then 100 end;
  if price is null then raise exception '菜單上沒有這個'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.meals where user_id = auth.uid() and day = public.taipei_today()) then raise exception '今天已經吃過了'; end if;
  if public.wallet_balance(auth.uid()) < price then raise exception '金幣不夠'; end if;
  if price > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -price, 'meal', p_food); end if;
  insert into public.meals (user_id, food) values (auth.uid(), p_food);
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

-- 小遊戲領獎（加上恐怖阿嬤、單字守城）
create or replace function public.claim_game(p_game text, p_score int)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed', 'granny', 'tower') then raise exception '沒有這個遊戲'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  r := greatest(0, least(coalesce(p_score, 0), 15, 30 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.eat(text) from public, anon;
grant execute on function public.eat(text) to authenticated;
revoke all on function public.claim_game(text, integer) from public, anon;
grant execute on function public.claim_game(text, integer) to authenticated;


-- =====================================================================
-- 老師訊息、布告欄、任務區（2026-09-29 新增；整份重跑即可）
-- =====================================================================
alter table public.teachers add column if not exists title text not null default '宇宙超年輕大魔法師';

-- 老師看得到這位學生嗎（依學生的班級代碼）
create or replace function public.teacher_sees_student(p_student uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_teacher() and public.teacher_can_see((select class_code from public.profiles where id = p_student));
$$;

-- 私訊：好友之間照舊；老師可以傳給自己班的學生；學生可以回覆傳過訊息給他的老師
drop policy if exists "只能傳給好友" on public.messages;
create policy "只能傳給好友" on public.messages for insert to authenticated
  with check (sender = auth.uid() and read_at is null and (
    (not public.is_muted(auth.uid()) and public.dm_ok(auth.uid()) and public.are_friends(auth.uid(), recipient)
      and not public.is_blocked_between(auth.uid(), recipient))
    or public.teacher_sees_student(recipient)
    or (exists (select 1 from public.teachers t where t.user_id = recipient)
        and exists (select 1 from public.messages m where m.sender = recipient and m.recipient = auth.uid()))));

-- 老師的稱號
create or replace function public.teacher_me()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('title', title, 'classes', classes) from public.teachers where user_id = auth.uid();
$$;
create or replace function public.set_teacher_title(p_title text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  if char_length(trim(coalesce(p_title, ''))) not between 1 and 16 then raise exception '稱號要 1 到 16 個字'; end if;
  update public.teachers set title = trim(p_title) where user_id = auth.uid();
end $$;

-- 學生的「老師信箱」：傳過訊息給我的老師
create or replace function public.my_teacher_contacts()
returns table (teacher_id uuid, title text)
language sql stable security definer set search_path = public as $$
  select distinct t.user_id, t.title from public.teachers t
  where exists (select 1 from public.messages m where m.sender = t.user_id and m.recipient = auth.uid());
$$;

-- 老師的「學生訊息」：跟哪些學生有對話
create or replace function public.teacher_threads()
returns table (student_id uuid, name text, class_code text, last_body text, last_at timestamptz, unread int)
language sql stable security definer set search_path = public as $$
  with m as (
    select case when sender = auth.uid() then recipient else sender end as other, body, created_at, sender, read_at
    from public.messages where sender = auth.uid() or recipient = auth.uid())
  select p.id, p.name, p.class_code,
    (select body from m m2 where m2.other = p.id order by created_at desc limit 1),
    (select max(created_at) from m m3 where m3.other = p.id),
    (select count(*) from m m4 where m4.other = p.id and m4.sender = p.id and m4.read_at is null)::int
  from public.profiles p
  where public.is_teacher() and p.id in (select other from m) and not exists (select 1 from public.teachers x where x.user_id = p.id)
  order by 5 desc limit 100;
$$;

-- 布告欄
create table if not exists public.announcements (
  id bigint generated always as identity primary key,
  teacher uuid not null default auth.uid() references auth.users on delete cascade,
  class_code text,
  title text not null check (char_length(title) between 1 and 30),
  body text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now()
);
alter table public.announcements enable row level security;

create or replace function public.list_announcements()
returns table (id bigint, class_code text, title text, body text, created_at timestamptz, author text, mine boolean)
language sql stable security definer set search_path = public as $$
  select a.id, a.class_code, a.title, a.body, a.created_at, t.title, a.teacher = auth.uid()
  from public.announcements a join public.teachers t on t.user_id = a.teacher
  where a.teacher = auth.uid()
     or a.class_code is null
     or a.class_code = (select class_code from public.profiles where id = auth.uid())
  order by a.created_at desc limit 30;
$$;
create or replace function public.post_announcement(p_class text, p_title text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以發公告'; end if;
  if p_class is not null and not public.teacher_can_see(p_class) then raise exception '你沒有這個班的權限'; end if;
  if p_class is null and not exists (select 1 from public.teachers where user_id = auth.uid() and classes is null) then
    raise exception '只有能看全部班級的老師可以發給全部班級'; end if;
  insert into public.announcements (class_code, title, body) values (nullif(p_class, ''), trim(p_title), trim(p_body));
end $$;
create or replace function public.delete_announcement(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.announcements where id = p_id and teacher = auth.uid();
end $$;

-- 任務區：每日、每週（系統）和老師出的任務；進度由資料庫計算，達成才能領金幣
create table if not exists public.missions (
  id bigint generated always as identity primary key,
  teacher uuid not null default auth.uid() references auth.users on delete cascade,
  class_code text,
  title text not null check (char_length(title) between 1 and 30),
  kind text not null check (kind in ('answer_days', 'focus_minutes', 'meal_days', 'challenge_wins', 'checkin_days')),
  target int not null check (target between 1 and 10000),
  reward int not null check (reward between 1 and 100),
  start_day date not null default public.taipei_today(),
  end_day date not null,
  created_at timestamptz not null default now()
);
alter table public.missions enable row level security;
create table if not exists public.quest_claims (
  user_id uuid not null references public.profiles on delete cascade,
  quest text not null,
  period text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, quest, period)
);
alter table public.quest_claims enable row level security;
drop policy if exists "看自己領過的任務" on public.quest_claims;
create policy "看自己領過的任務" on public.quest_claims for select to authenticated using (user_id = auth.uid());

create or replace function public.quest_progress(p uuid, p_kind text, d1 date, d2 date)
returns int language sql stable security definer set search_path = public as $$
  select (case p_kind
    when 'answer_days' then (select count(distinct day) from public.answers where user_id = p and day between d1 and d2)
    when 'focus_minutes' then (select coalesce(sum(minutes), 0) from public.focus_sessions where user_id = p and day between d1 and d2)
    when 'meal_days' then (select count(*) from public.meals where user_id = p and day between d1 and d2)
    when 'challenge_wins' then (select count(*) from public.challenges where user_id = p and day between d1 and d2 and done and payout > stake)
    when 'games' then (select count(*) from public.coin_tx where user_id = p and kind like 'game:%' and day between d1 and d2)
    when 'checkin_days' then (select count(*) from (select day from public.answers where user_id = p and day between d1 and d2
                              union select day from public.focus_sessions where user_id = p and day between d1 and d2) x)
    else 0 end)::int;
$$;

create or replace function public.quest_board()
returns json language sql stable security definer set search_path = public as $$
  with me as (select auth.uid() as uid, (select class_code from public.profiles where id = auth.uid()) as cls,
                     (select tier from public.profiles where id = auth.uid()) as tier),
  d as (select public.taipei_today() as t, date_trunc('week', public.taipei_today())::date as w),
  q as (
    select v.key, v.grp, v.title, v.kind, v.target, v.reward,
      case when v.grp = 'daily' then d.t else d.w end as d1, d.t as d2,
      case when v.grp = 'daily' then d.t::text else 'W' || d.w::text end as period, null::text as author, null::date as end_day
    from d, (values
      ('d_meal', 'daily', '去餐廳吃飯', 'meal_days', 1, 5),
      ('d_answer', 'daily', '答今日一題', 'answer_days', 1, 5),
      ('d_focus', 'daily', '在讀書房專注 25 分鐘', 'focus_minutes', 25, 10),
      ('d_games', 'daily', '玩 2 場小遊戲', 'games', 2, 5),
      ('w_checkin', 'weekly', '本週打卡 5 天', 'checkin_days', 5, 30),
      ('w_focus', 'weekly', '本週專注 3 小時', 'focus_minutes', 180, 40),
      ('w_chal', 'weekly', '雙倍挑戰贏 1 次', 'challenge_wins', 1, 20)) v(key, grp, title, kind, target, reward)
    where not (v.key = 'w_chal' and (select tier from me) = 'kid')
    union all
    select 'm' || m.id, 'teacher', m.title, m.kind, m.target, m.reward, m.start_day, least(d.t, m.end_day), 'm', t.title, m.end_day
    from public.missions m join public.teachers t on t.user_id = m.teacher, d, me
    where d.t between m.start_day and m.end_day and (m.class_code is null or m.class_code = me.cls))
  select coalesce(json_agg(json_build_object('key', q.key, 'grp', q.grp, 'title', q.title, 'kind', q.kind, 'target', q.target,
      'reward', q.reward, 'author', q.author, 'end_day', q.end_day,
      'progress', public.quest_progress(me.uid, q.kind, q.d1, q.d2),
      'claimed', exists (select 1 from public.quest_claims c where c.user_id = me.uid and c.quest = q.key and c.period = q.period))), '[]'::json)
  from q, me;
$$;

create or replace function public.claim_quest(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare q json; per text;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select x into q from json_array_elements(public.quest_board()) x where x->>'key' = p_key;
  if q is null then raise exception '找不到這個任務'; end if;
  if (q->>'claimed')::boolean then raise exception '已經領過了'; end if;
  if (q->>'progress')::int < (q->>'target')::int then raise exception '任務還沒完成'; end if;
  per := case q->>'grp' when 'daily' then public.taipei_today()::text
                        when 'weekly' then 'W' || date_trunc('week', public.taipei_today())::date::text else 'm' end;
  insert into public.quest_claims (user_id, quest, period) values (auth.uid(), p_key, per);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), (q->>'reward')::int, 'quest', p_key);
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

-- 老師出任務、刪任務、看自己出的任務
create or replace function public.post_mission(p_class text, p_title text, p_kind text, p_target int, p_reward int, p_days int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以出任務'; end if;
  if p_class is not null and not public.teacher_can_see(p_class) then raise exception '你沒有這個班的權限'; end if;
  if p_class is null and not exists (select 1 from public.teachers where user_id = auth.uid() and classes is null) then
    raise exception '只有能看全部班級的老師可以發給全部班級'; end if;
  if p_days not between 1 and 60 then raise exception '天數要在 1 到 60 天之間'; end if;
  insert into public.missions (class_code, title, kind, target, reward, end_day)
  values (nullif(p_class, ''), trim(p_title), p_kind, p_target, p_reward, public.taipei_today() + p_days - 1);
end $$;
create or replace function public.delete_mission(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.missions where id = p_id and teacher = auth.uid();
end $$;
create or replace function public.my_missions()
returns table (id bigint, class_code text, title text, kind text, target int, reward int, start_day date, end_day date, claims int)
language sql stable security definer set search_path = public as $$
  select m.id, m.class_code, m.title, m.kind, m.target, m.reward, m.start_day, m.end_day,
    (select count(*) from public.quest_claims c where c.quest = 'm' || m.id)::int
  from public.missions m where m.teacher = auth.uid() order by m.created_at desc limit 50;
$$;

do $$ declare f text; begin
  foreach f in array array['teacher_sees_student(uuid)','teacher_me()','set_teacher_title(text)','my_teacher_contacts()','teacher_threads()',
    'list_announcements()','post_announcement(text,text,text)','delete_announcement(bigint)','quest_progress(uuid,text,date,date)',
    'quest_board()','claim_quest(text)','post_mission(text,text,text,integer,integer,integer)','delete_mission(bigint)','my_missions()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.quest_progress(uuid, text, date, date) from authenticated;

-- =====================================================================
-- 學生回覆老師、老師署名、隨機任務、好友 7 天解鎖（2026-09-29 第二次更新；整份重跑即可）
-- =====================================================================
-- 老師的真名（學生看到「稱號（名字）」）
alter table public.teachers add column if not exists name text;
update public.teachers set name = 'Priscilla 老師' where name is null;

create or replace function public.teacher_label(p uuid)
returns text language sql stable security definer set search_path = public as $$
  select title || coalesce('（' || nullif(trim(name), '') || '）', '') from public.teachers where user_id = p;
$$;

-- 學生只能回覆「傳過訊息給他的老師」（老師名單學生讀不到，所以用函式判斷）
create or replace function public.can_reply_teacher(p_teacher uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.teachers where user_id = p_teacher)
     and exists (select 1 from public.messages where sender = p_teacher and recipient = auth.uid());
$$;

drop policy if exists "只能傳給好友" on public.messages;
create policy "只能傳給好友" on public.messages for insert to authenticated
  with check (sender = auth.uid() and read_at is null and (
    (not public.is_muted(auth.uid()) and public.dm_ok(auth.uid()) and public.are_friends(auth.uid(), recipient)
      and not public.is_blocked_between(auth.uid(), recipient))
    or public.teacher_sees_student(recipient)
    or public.can_reply_teacher(recipient)));

create or replace function public.teacher_me()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('title', title, 'name', name, 'classes', classes) from public.teachers where user_id = auth.uid();
$$;
create or replace function public.set_teacher_name(p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  if char_length(trim(coalesce(p_name, ''))) > 12 then raise exception '名字最多 12 個字'; end if;
  update public.teachers set name = nullif(trim(p_name), '') where user_id = auth.uid();
end $$;

create or replace function public.my_teacher_contacts()
returns table (teacher_id uuid, title text)
language sql stable security definer set search_path = public as $$
  select distinct t.user_id, public.teacher_label(t.user_id) from public.teachers t
  where exists (select 1 from public.messages m where m.sender = t.user_id and m.recipient = auth.uid());
$$;

create or replace function public.list_announcements()
returns table (id bigint, class_code text, title text, body text, created_at timestamptz, author text, mine boolean)
language sql stable security definer set search_path = public as $$
  select a.id, a.class_code, a.title, a.body, a.created_at, public.teacher_label(a.teacher), a.teacher = auth.uid()
  from public.announcements a
  where a.teacher = auth.uid()
     or a.class_code is null
     or a.class_code = (select class_code from public.profiles where id = auth.uid())
  order by a.created_at desc limit 30;
$$;

-- 好友與私訊改成曾經連續打卡 7 天解鎖
create or replace function public.dm_ok(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = p and tier <> 'kid')
     and public.best_streak(p) >= 7;
$$;

-- 任務進度（加上：答對、留言、存錢、小遊戲賺的金幣）
create or replace function public.quest_progress(p uuid, p_kind text, d1 date, d2 date)
returns int language sql stable security definer set search_path = public as $$
  select (case p_kind
    when 'answer_days' then (select count(distinct day) from public.answers where user_id = p and day between d1 and d2)
    when 'answer_correct' then (select count(*) from public.answers where user_id = p and correct and day between d1 and d2)
    when 'focus_minutes' then (select coalesce(sum(minutes), 0) from public.focus_sessions where user_id = p and day between d1 and d2)
    when 'meal_days' then (select count(*) from public.meals where user_id = p and day between d1 and d2)
    when 'challenge_wins' then (select count(*) from public.challenges where user_id = p and day between d1 and d2 and done and payout > stake)
    when 'games' then (select count(*) from public.coin_tx where user_id = p and kind like 'game:%' and day between d1 and d2)
    when 'game_coins' then (select coalesce(sum(amount), 0) from public.coin_tx where user_id = p and kind like 'game:%' and day between d1 and d2)
    when 'comments' then (select count(*) from public.comments where user_id = p and day between d1 and d2)
    when 'bank_deposits' then (select count(*) from public.bank_log where user_id = p and kind = 'deposit'
                               and (created_at at time zone 'Asia/Taipei')::date between d1 and d2)
    when 'checkin_days' then (select count(*) from (select day from public.answers where user_id = p and day between d1 and d2
                              union select day from public.focus_sessions where user_id = p and day between d1 and d2) x)
    else 0 end)::int;
$$;

-- 任務板：每日、每週各抽「簡單、普通、困難」一個（每個人每天／每週不一樣），加上老師任務
create or replace function public.quest_board()
returns json language sql stable security definer set search_path = public as $$
  with me as (select auth.uid() as uid, (select class_code from public.profiles where id = auth.uid()) as cls,
                     (select tier from public.profiles where id = auth.uid()) as tier),
  d as (select public.taipei_today() as t, date_trunc('week', public.taipei_today())::date as w),
  pool as (select * from (values
    ('d_meal','daily',1,'去餐廳吃飯','meal_days',1,5,true),
    ('d_answer','daily',1,'答今日一題','answer_days',1,5,true),
    ('d_comment','daily',1,'在今日一題留言或送貼圖','comments',1,5,true),
    ('d_game1','daily',1,'玩 1 場小遊戲','games',1,5,true),
    ('d_bank','daily',1,'到銀行存一次錢','bank_deposits',1,5,true),
    ('d_correct','daily',2,'答對今日一題','answer_correct',1,10,true),
    ('d_focus25','daily',2,'在讀書房專注 25 分鐘','focus_minutes',25,10,true),
    ('d_game2','daily',2,'玩 2 場小遊戲','games',2,10,true),
    ('d_gcoin15','daily',2,'小遊戲賺到 15 金幣','game_coins',15,10,true),
    ('d_focus50','daily',3,'在讀書房專注 50 分鐘','focus_minutes',50,20,true),
    ('d_game4','daily',3,'玩 4 場小遊戲','games',4,20,true),
    ('d_gcoin30','daily',3,'小遊戲賺到 30 金幣','game_coins',30,20,true),
    ('d_chal','daily',3,'雙倍挑戰贏 1 次','challenge_wins',1,20,false),
    ('w_meal4','weekly',1,'本週吃飯 4 天','meal_days',4,20,true),
    ('w_check3','weekly',1,'本週打卡 3 天','checkin_days',3,20,true),
    ('w_answer3','weekly',1,'本週答今日一題 3 天','answer_days',3,20,true),
    ('w_check5','weekly',2,'本週打卡 5 天','checkin_days',5,40,true),
    ('w_focus120','weekly',2,'本週專注 2 小時','focus_minutes',120,40,true),
    ('w_correct4','weekly',2,'本週答對今日一題 4 次','answer_correct',4,40,true),
    ('w_game8','weekly',2,'本週玩 8 場小遊戲','games',8,40,true),
    ('w_check7','weekly',3,'本週每天都打卡（7 天）','checkin_days',7,80,true),
    ('w_focus300','weekly',3,'本週專注 5 小時','focus_minutes',300,80,true),
    ('w_correct7','weekly',3,'本週答對今日一題 7 次','answer_correct',7,80,true),
    ('w_chal3','weekly',3,'本週雙倍挑戰贏 3 次','challenge_wins',3,80,false)
  ) v(key, grp, lvl, title, kind, target, reward, kid_ok)),
  picked as (
    select p.*, case when p.grp = 'daily' then d.t else d.w end as d1, d.t as d2,
      case when p.grp = 'daily' then d.t::text else 'W' || d.w::text end as period,
      row_number() over (partition by p.grp, p.lvl order by md5(me.uid::text || (case when p.grp = 'daily' then d.t else d.w end)::text || p.key)) as rn
    from pool p, d, me where p.kid_ok or me.tier <> 'kid'),
  q as (
    select key, grp, lvl, title, kind, target, reward, d1, d2, period, null::text as author, null::date as end_day from picked where rn = 1
    union all
    select 'm' || m.id, 'teacher', 0, m.title, m.kind, m.target, m.reward, m.start_day, least(d.t, m.end_day), 'm',
      public.teacher_label(m.teacher), m.end_day
    from public.missions m, d, me
    where d.t between m.start_day and m.end_day and (m.class_code is null or m.class_code = me.cls))
  select coalesce(json_agg(json_build_object('key', q.key, 'grp', q.grp, 'lvl', q.lvl, 'title', q.title, 'kind', q.kind,
      'target', q.target, 'reward', q.reward, 'author', q.author, 'end_day', q.end_day,
      'progress', public.quest_progress(me.uid, q.kind, q.d1, q.d2),
      'claimed', exists (select 1 from public.quest_claims c where c.user_id = me.uid and c.quest = q.key and c.period = q.period))
      order by q.grp, q.lvl), '[]'::json)
  from q, me;
$$;

do $$ declare f text; begin
  foreach f in array array['teacher_label(uuid)','can_reply_teacher(uuid)','teacher_me()','set_teacher_name(text)',
    'my_teacher_contacts()','list_announcements()','dm_ok(uuid)','quest_board()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.quest_progress(uuid, text, date, date) from public, anon, authenticated;


-- =====================================================================
-- 單字卡收集獎勵、稀有與限定商品（2026-09-29 第三次更新；整份重跑即可）
-- =====================================================================
alter table public.shop_items add column if not exists unlock_cards int;
alter table public.shop_items add column if not exists avail_from text;
alter table public.shop_items add column if not exists avail_until text;

-- 現在買得到嗎：不是單字卡獎勵、而且在限定期間內（月-日）
create or replace function public.item_on_sale(it public.shop_items)
returns boolean language sql stable as $$
  select it.unlock_cards is null and (it.avail_from is null
    or to_char(public.taipei_today(), 'MM-DD') between it.avail_from and it.avail_until);
$$;

create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  bal := public.wallet_balance(auth.uid());
  if it.price = 0 or exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then return bal; end if;
  if it.unlock_cards is not null then raise exception '這個要收集單字卡才能解鎖'; end if;
  if not public.item_on_sale(it) then raise exception '這個限定商品現在沒有販售'; end if;
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;

create or replace function public.send_gift(p_to uuid, p_kind text, p_amount int, p_item text, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare it public.shop_items; sent int; note text := nullif(trim(coalesce(p_note, '')), '');
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not public.are_friends(auth.uid(), p_to) then raise exception '只能送禮物給好友'; end if;
  if public.is_blocked_between(auth.uid(), p_to) then raise exception '沒辦法送給這位同學'; end if;
  if public.is_muted(auth.uid()) then note := null; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if p_kind = 'coins' then
    if p_amount is null or p_amount < 10 or p_amount > 100 then raise exception '一次可以送 10 到 100 金幣'; end if;
    select coalesce(-sum(amount), 0) into sent from public.coin_tx
      where user_id = auth.uid() and kind = 'gift_out' and day = public.taipei_today();
    if sent + p_amount > 200 then raise exception '今天送出的金幣已經到上限 200 了'; end if;
    if public.wallet_balance(auth.uid()) < p_amount then raise exception '金幣不夠'; end if;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -p_amount, 'gift_out', p_to::text), (p_to, p_amount, 'gift_in', auth.uid()::text);
  elsif p_kind = 'item' then
    select * into it from public.shop_items where id = p_item;
    if not found or it.price = 0 or not public.item_on_sale(it) then raise exception '這個不能當禮物'; end if;
    if exists (select 1 from public.purchases where user_id = p_to and item_id = p_item) then raise exception '對方已經有這個了'; end if;
    if public.wallet_balance(auth.uid()) < it.price then raise exception '金幣不夠'; end if;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -it.price, 'gift_item', p_to::text);
    insert into public.purchases (user_id, item_id, price) values (p_to, p_item, 0);
  else raise exception '禮物種類不對'; end if;
  insert into public.gifts (sender, recipient, kind, amount, item_id, note)
    values (auth.uid(), p_to, p_kind, case when p_kind = 'coins' then p_amount end, case when p_kind = 'item' then p_item end, note);
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

-- 單字卡收集到門檻就自動得到獎勵（用資料庫的單字卡張數判斷）
create or replace function public.claim_card_rewards()
returns json language plpgsql security definer set search_path = public as $$
declare n int; got text[];
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select count(*) into n from public.cards where user_id = auth.uid();
  with ins as (
    insert into public.purchases (user_id, item_id, price)
    select auth.uid(), s.id, 0 from public.shop_items s
    where s.unlock_cards is not null and s.unlock_cards <= n
      and not exists (select 1 from public.purchases p where p.user_id = auth.uid() and p.item_id = s.id)
    returning item_id)
  select coalesce(array_agg(item_id), '{}') into got from ins;
  return json_build_object('cards', n, 'granted', got);
end $$;

revoke all on function public.claim_card_rewards() from public, anon;
grant execute on function public.claim_card_rewards() to authenticated;

-- =====================================================================
-- 魔法盲盒（2026-09-29 第四次更新；整份重跑即可）
-- 機率 SSR 2%／SR 10%／R 28%／N 60%；50 抽保底 SSR；十連保底 SR；每天最多 10 抽；
-- 重複轉金幣（N 10／R 25／SR 80／SSR 200）；答完今日一題每天免費抽一次；只能用讀書賺的金幣
-- =====================================================================
alter table public.shop_items add column if not exists gacha text;
alter table public.shop_items add column if not exists bundle text;
-- 盲盒換批（2026-11-28）：gacha_off = true 是絕版的舊批，抽不到；抽過的人 purchases 照樣保留
alter table public.shop_items add column if not exists gacha_off boolean not null default false;

create or replace function public.item_on_sale(it public.shop_items)
returns boolean language sql stable as $$
  select it.unlock_cards is null and it.gacha is null and (it.avail_from is null
    or case when it.avail_from <= it.avail_until   -- avail_from > avail_until 代表跨年（12-31～01-03）
         then to_char(public.taipei_today(), 'MM-DD') between it.avail_from and it.avail_until
         else to_char(public.taipei_today(), 'MM-DD') >= it.avail_from
           or to_char(public.taipei_today(), 'MM-DD') <= it.avail_until end);
$$;

create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  bal := public.wallet_balance(auth.uid());
  if it.price = 0 or exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then return bal; end if;
  if it.gacha is not null then raise exception '這個只能從魔法盲盒抽到'; end if;
  if it.unlock_cards is not null then raise exception '這個要收集單字卡才能解鎖'; end if;
  if not public.item_on_sale(it) then raise exception '這個限定商品現在沒有販售'; end if;
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;

create table if not exists public.gacha_state (
  user_id uuid primary key references public.profiles on delete cascade,
  pity int not null default 0,
  day date,
  pulls int not null default 0,
  free_day date
);
alter table public.gacha_state enable row level security;
drop policy if exists "看自己的盲盒紀錄" on public.gacha_state;
create policy "看自己的盲盒紀錄" on public.gacha_state for select to authenticated using (user_id = auth.uid());

create or replace function public.gacha_info()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'pity', coalesce((select pity from public.gacha_state where user_id = auth.uid()), 0),
    'pulls', coalesce((select pulls from public.gacha_state where user_id = auth.uid() and day = public.taipei_today()), 0),
    'free_used', coalesce((select free_day = public.taipei_today() from public.gacha_state where user_id = auth.uid()), false));
$$;

create or replace function public.gacha_pull(p_n int, p_free boolean)
returns json language plpgsql security definer set search_path = public as $$
declare st public.gacha_state; res json[] := '{}'; r float; rar text; it text; got_sr boolean := false; dup boolean; refund int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_n not in (1, 10) then raise exception '一次抽 1 個或 10 個'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  insert into public.gacha_state (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  select * into st from public.gacha_state where user_id = auth.uid() for update;
  if st.day is distinct from public.taipei_today() then st.day := public.taipei_today(); st.pulls := 0; end if;
  if coalesce(p_free, false) then
    if p_n <> 1 then raise exception '免費抽一次只能抽 1 個'; end if;
    if st.free_day = public.taipei_today() then raise exception '今天的免費抽已經用過了'; end if;
    if not exists (select 1 from public.answers where user_id = auth.uid() and day = public.taipei_today()) then
      raise exception '先答今日一題，就能免費抽一次'; end if;
    st.free_day := public.taipei_today();
  else
    if st.pulls + p_n > 10 then raise exception '今天最多抽 10 次，明天再來'; end if;
    if public.wallet_balance(auth.uid()) < (case p_n when 1 then 50 else 450 end) then raise exception '金幣不夠'; end if;
    st.pulls := st.pulls + p_n;
    insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), -(case p_n when 1 then 50 else 450 end), 'gacha');
  end if;
  for i in 1..p_n loop
    st.pity := st.pity + 1;
    r := random();
    rar := case when st.pity >= 50 or r < .02 then 'SSR' when r < .12 then 'SR' when r < .40 then 'R' else 'N' end;
    if p_n = 10 and i = 10 and not got_sr and rar in ('N', 'R') then rar := 'SR'; end if;
    if rar in ('SR', 'SSR') then got_sr := true; end if;
    if rar = 'SSR' then st.pity := 0; end if;
    select id into it from public.shop_items where gacha = rar and not gacha_off order by random() limit 1;
    dup := exists (select 1 from public.purchases where user_id = auth.uid() and item_id = it);
    if dup then
      refund := case rar when 'N' then 10 when 'R' then 25 when 'SR' then 80 else 200 end;
      insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), refund, 'gacha_refund', it);
    else
      refund := 0;
      insert into public.purchases (user_id, item_id, price) values (auth.uid(), it, 0);
    end if;
    res := res || json_build_object('item', it, 'rarity', rar, 'dup', dup, 'refund', refund);
  end loop;
  update public.gacha_state set pity = st.pity, day = st.day, pulls = st.pulls, free_day = st.free_day where user_id = auth.uid();
  return json_build_object('results', array_to_json(res), 'wallet', public.wallet_balance(auth.uid()), 'pity', st.pity, 'pulls', st.pulls);
end $$;

revoke all on function public.gacha_info() from public, anon;
grant execute on function public.gacha_info() to authenticated;
revoke all on function public.gacha_pull(integer, boolean) from public, anon;
grant execute on function public.gacha_pull(integer, boolean) to authenticated;

-- 商品價格（由 tools/shop-sql.js 從 index.html 的 SHOP 自動產生，不要手改）
-- SHOP_SEED_START
insert into public.shop_items (id, slot, price, unlock_cards, avail_from, avail_until, gacha, bundle, gacha_off) values
  ('wall_lilac', 'wall', 0, null, null, null, null, null, false),
  ('wall_mint', 'wall', 40, null, null, null, null, null, false),
  ('wall_peach', 'wall', 40, null, null, null, null, null, false),
  ('wall_sky', 'wall', 60, null, null, null, null, null, false),
  ('wall_night', 'wall', 120, null, null, null, null, null, false),
  ('floor_wood', 'floor', 0, null, null, null, null, null, false),
  ('floor_tile', 'floor', 40, null, null, null, null, null, false),
  ('floor_carpet', 'floor', 60, null, null, null, null, null, false),
  ('floor_grass', 'floor', 80, null, null, null, null, null, false),
  ('win_day', 'window', 0, null, null, null, null, null, false),
  ('win_night', 'window', 80, null, null, null, null, null, false),
  ('win_rain', 'window', 80, null, null, null, null, null, false),
  ('win_sakura', 'window', 150, null, null, null, null, null, false),
  ('poster_none', 'poster', 0, null, null, null, null, null, false),
  ('poster_star', 'poster', 50, null, null, null, null, null, false),
  ('poster_heart', 'poster', 50, null, null, null, null, null, false),
  ('poster_book', 'poster', 80, null, null, null, null, null, false),
  ('poster_moon', 'poster', 100, null, null, null, null, null, false),
  ('bed_blue', 'bed', 0, null, null, null, null, null, false),
  ('bed_pink', 'bed', 60, null, null, null, null, null, false),
  ('bed_star', 'bed', 150, null, null, null, null, null, false),
  ('desk_wood', 'desk', 0, null, null, null, null, null, false),
  ('desk_white', 'desk', 60, null, null, null, null, null, false),
  ('desk_pink', 'desk', 80, null, null, null, null, null, false),
  ('chair_wood', 'chair', 0, null, null, null, null, null, false),
  ('chair_pink', 'chair', 60, null, null, null, null, null, false),
  ('chair_gamer', 'chair', 150, null, null, null, null, null, false),
  ('lamp_none', 'lamp', 0, null, null, null, null, null, false),
  ('lamp_yellow', 'lamp', 50, null, null, null, null, null, false),
  ('lamp_mint', 'lamp', 70, null, null, null, null, null, false),
  ('plant_none', 'plant', 0, null, null, null, null, null, false),
  ('plant_green', 'plant', 40, null, null, null, null, null, false),
  ('plant_cactus', 'plant', 60, null, null, null, null, null, false),
  ('plant_flower', 'plant', 90, null, null, null, null, null, false),
  ('rug_none', 'rug', 0, null, null, null, null, null, false),
  ('rug_red', 'rug', 40, null, null, null, null, null, false),
  ('rug_blue', 'rug', 40, null, null, null, null, null, false),
  ('rug_rainbow', 'rug', 120, null, null, null, null, null, false),
  ('pet_none', 'pet', 0, null, null, null, null, null, false),
  ('pet_slime', 'pet', 250, null, null, null, null, null, false),
  ('pet_cat', 'pet', 300, null, null, null, null, null, false),
  ('pet_dog', 'pet', 300, null, null, null, null, null, false),
  ('pet_owl', 'pet', 400, null, null, null, null, null, false),
  ('pet_maltese', 'pet', 300, null, null, null, null, null, false),
  ('pet_bunny', 'pet', 250, null, null, null, null, null, false),
  ('pet_penguin', 'pet', 300, null, null, null, null, null, false),
  ('pet_dino', 'pet', 350, null, null, null, null, null, false),
  ('pet_dino_pink', 'pet', 350, null, null, null, null, null, false),
  ('pet_dino_rex', 'pet', 500, null, null, null, null, null, false),
  ('pet_unicorn', 'pet', 1000, null, null, null, null, null, false),
  ('pet_phoenix', 'pet', 1200, null, null, null, null, null, false),
  ('pet_dragon_gold', 'pet', 1500, null, null, null, null, null, false),
  ('hat_rainbow', 'hat', 800, null, null, null, null, null, false),
  ('wall_galaxy', 'wall', 600, null, null, null, null, null, false),
  ('bed_castle', 'bed', 900, null, null, null, null, null, false),
  ('hat_pumpkin', 'hat', 150, null, '10-01', '11-07', null, null, false),
  ('pet_bat', 'pet', 350, null, '10-01', '11-07', null, null, false),
  ('wall_halloween', 'wall', 200, null, '10-01', '11-07', null, null, false),
  ('floor_halloween', 'floor', 150, null, '10-01', '11-07', null, null, false),
  ('win_hallow', 'window', 150, null, '10-01', '11-07', null, null, false),
  ('poster_ghost', 'poster', 100, null, '10-01', '11-07', null, null, false),
  ('poster_bat', 'poster', 100, null, '10-01', '11-07', null, null, false),
  ('bed_coffin', 'bed', 350, null, '10-01', '11-07', null, null, false),
  ('lamp_ghost', 'lamp', 120, null, '10-01', '11-07', null, null, false),
  ('plant_jack', 'plant', 100, null, '10-01', '11-07', null, null, false),
  ('rug_web', 'rug', 120, null, '10-01', '11-07', null, null, false),
  ('pet_ghost', 'pet', 350, null, '10-01', '11-07', null, null, false),
  ('pet_pumpkin', 'pet', 400, null, '10-01', '11-07', null, null, false),
  ('pet_spider', 'pet', 250, null, '10-01', '11-07', null, null, false),
  ('hat_witch_purple', 'hat', 200, null, '10-01', '11-07', null, null, false),
  ('hat_horns', 'hat', 180, null, '10-01', '11-07', null, null, false),
  ('hat_mummy', 'hat', 180, null, '10-01', '11-07', null, null, false),
  ('top_vampire', 'top', 150, null, '10-01', '11-07', null, null, false),
  ('top_pumpkin', 'top', 120, null, '10-01', '11-07', null, null, false),
  ('acc_fangs', 'acc', 100, null, '10-01', '11-07', null, null, false),
  ('acc_mask', 'acc', 120, null, '10-01', '11-07', null, null, false),
  ('pet_skeleton', 'pet', 380, null, '10-01', '11-07', null, null, false),
  ('pet_candymon', 'pet', 300, null, '10-01', '11-07', null, null, false),
  ('plant_cauldron', 'plant', 160, null, '10-01', '11-07', null, null, false),
  ('poster_candy', 'poster', 100, null, '10-01', '11-07', null, null, false),
  ('lamp_jack', 'lamp', 140, null, '10-01', '11-07', null, null, false),
  ('rug_candy', 'rug', 130, null, '10-01', '11-07', null, null, false),
  ('win_witch', 'window', 180, null, '10-01', '11-07', null, null, false),
  ('hat_witch_green', 'hat', 200, null, '10-01', '11-07', null, null, false),
  ('top_witch', 'top', 150, null, '10-01', '11-07', null, null, false),
  ('acc_bolts', 'acc', 120, null, '10-01', '11-07', null, null, false),
  ('acc_catears', 'acc', 150, null, '10-01', '11-07', null, null, false),
  ('hat_santa', 'hat', 150, null, '12-01', '12-31', null, null, false),
  ('pet_reindeer', 'pet', 400, null, '12-01', '12-31', null, null, false),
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
  ('bed_xmas', 'bed', 350, null, '12-01', '12-31', null, null, false),
  ('hat_party', 'hat', 150, null, '12-31', '01-03', null, null, false),
  ('top_newyear', 'top', 150, null, '12-31', '01-03', null, null, false),
  ('poster_fireworks', 'poster', 100, null, '12-31', '01-03', null, null, false),
  ('win_fireworks', 'window', 180, null, '12-31', '01-03', null, null, false),
  ('hat_explorer', 'hat', 9999, null, null, null, null, 'expedition', false),
  ('pet_babydragon', 'pet', 9999, null, null, null, null, 'expedition', false),
  ('pet_snowman', 'pet', 9999, null, '12-01', '12-31', null, 'advent', false),
  ('hat_goldsanta', 'hat', 9999, null, '12-01', '12-31', null, 'advent', false),
  ('poster_xmas', 'poster', 120, null, '12-01', '12-31', null, null, false),
  ('poster_potion', 'poster', 9999, null, null, null, 'N', null, true),
  ('poster_rune', 'poster', 9999, null, null, null, 'N', null, true),
  ('rug_star', 'rug', 9999, null, null, null, 'N', null, true),
  ('plant_mushroom', 'plant', 9999, null, null, null, 'N', null, true),
  ('lamp_candle', 'lamp', 9999, null, null, null, 'N', null, true),
  ('acc_leaf', 'acc', 9999, null, null, null, 'N', null, true),
  ('hat_witch', 'hat', 9999, null, null, null, 'R', null, true),
  ('top_robe_star', 'top', 9999, null, null, null, 'R', null, true),
  ('pet_frog', 'pet', 9999, null, null, null, 'R', null, true),
  ('wall_rune', 'wall', 9999, null, null, null, 'R', null, true),
  ('acc_moon', 'acc', 9999, null, null, null, 'R', null, true),
  ('pet_blackcat', 'pet', 9999, null, null, null, 'SR', null, true),
  ('hat_crystal', 'hat', 9999, null, null, null, 'SR', null, true),
  ('bed_cloud', 'bed', 9999, null, null, null, 'SR', null, true),
  ('acc_fairy', 'acc', 9999, null, null, null, 'SR', null, true),
  ('pet_dragon_rainbow', 'pet', 9999, null, null, null, 'SSR', null, true),
  ('acc_maple', 'acc', 9999, null, null, null, 'N', null, true),
  ('poster_maple', 'poster', 9999, null, null, null, 'N', null, true),
  ('rug_autumn', 'rug', 9999, null, null, null, 'N', null, true),
  ('hat_beret', 'hat', 9999, null, null, null, 'R', null, true),
  ('pet_hedgehog', 'pet', 9999, null, null, null, 'R', null, true),
  ('lamp_lantern', 'lamp', 9999, null, null, null, 'R', null, true),
  ('pet_fox', 'pet', 9999, null, null, null, 'SR', null, true),
  ('acc_flowercrown', 'acc', 9999, null, null, null, 'SR', null, true),
  ('pet_moonrabbit', 'pet', 9999, null, null, null, 'SSR', null, true),
  ('hat_galaxy', 'hat', 9999, null, null, null, 'SSR', null, true),
  ('hat_star_crown', 'hat', 9999, null, null, null, 'SSR', null, true),
  ('wall_aurora', 'wall', 9999, null, null, null, 'SSR', null, true),
  ('acc_snowflake', 'acc', 9999, null, null, null, 'N', null, false),
  ('poster_snow', 'poster', 9999, null, null, null, 'N', null, false),
  ('rug_snow', 'rug', 9999, null, null, null, 'N', null, false),
  ('plant_holly', 'plant', 9999, null, null, null, 'N', null, false),
  ('hat_beanie', 'hat', 9999, null, null, null, 'R', null, false),
  ('top_sweater', 'top', 9999, null, null, null, 'R', null, false),
  ('pet_polar', 'pet', 9999, null, null, null, 'R', null, false),
  ('lamp_icicle', 'lamp', 9999, null, null, null, 'R', null, false),
  ('pet_snowfox', 'pet', 9999, null, null, null, 'SR', null, false),
  ('acc_earmuff', 'acc', 9999, null, null, null, 'SR', null, false),
  ('win_snow', 'window', 9999, null, null, null, 'SR', null, false),
  ('pet_icedragon', 'pet', 9999, null, null, null, 'SSR', null, false),
  ('hat_icecrown', 'hat', 9999, null, null, null, 'SSR', null, false),
  ('acc_bell', 'acc', 9999, null, null, null, 'N', null, false),
  ('poster_sock', 'poster', 9999, null, null, null, 'N', null, false),
  ('plant_poinsettia', 'plant', 9999, null, null, null, 'N', null, false),
  ('top_xmasknit', 'top', 9999, null, null, null, 'R', null, false),
  ('pet_nutcracker', 'pet', 9999, null, null, null, 'R', null, false),
  ('lamp_cane', 'lamp', 9999, null, null, null, 'R', null, false),
  ('acc_xmaslights', 'acc', 9999, null, null, null, 'SR', null, false),
  ('win_santa', 'window', 9999, null, null, null, 'SR', null, false),
  ('pet_xmasstar', 'pet', 9999, null, null, null, 'SSR', null, false),
  ('hat_xmastree', 'hat', 9999, null, null, null, 'SSR', null, false),
  ('hat_antler', 'hat', 9999, null, null, null, null, 'xmasgift', false),
  ('acc_snowwings', 'acc', 9999, null, null, null, null, 'xmasgift', false),
  ('pet_giftsprite', 'pet', 9999, null, null, null, null, 'xmasgift', false),
  ('bed_sleigh', 'bed', 9999, null, null, null, null, 'xmasgift', false),
  ('hat_firework', 'hat', 9999, null, null, null, null, 'nygift', false),
  ('acc_glasses2027', 'acc', 9999, null, null, null, null, 'nygift', false),
  ('pet_luckysheep', 'pet', 9999, null, null, null, null, 'nygift', false),
  ('lamp_countdown', 'lamp', 9999, null, null, null, null, 'nygift', false),
  ('pet_chick', 'pet', 9999, null, null, null, null, 'starter', false),
  ('hat_grad', 'hat', 9999, 10, null, null, null, null, false),
  ('pet_bookfairy', 'pet', 9999, 30, null, null, null, null, false),
  ('wall_library', 'wall', 9999, 60, null, null, null, null, false),
  ('hat_wiz_gold', 'hat', 9999, 100, null, null, null, null, false),
  ('hat_none', 'hat', 0, null, null, null, null, null, false),
  ('hair_long', 'hat', 0, null, null, null, null, null, false),
  ('hair_ponytail', 'hat', 0, null, null, null, null, null, false),
  ('hair_bun', 'hat', 0, null, null, null, null, null, false),
  ('hair_spiky', 'hat', 0, null, null, null, null, null, false),
  ('hair_curly', 'hat', 0, null, null, null, null, null, false),
  ('hair_bob', 'hat', 0, null, null, null, null, null, false),
  ('hat_ninja', 'hat', 120, null, null, null, null, null, false),
  ('hat_astro', 'hat', 180, null, null, null, null, null, false),
  ('hat_chef', 'hat', 80, null, null, null, null, null, false),
  ('hat_detective', 'hat', 100, null, null, null, null, null, false),
  ('hat_pirate', 'hat', 120, null, null, null, null, null, false),
  ('hat_tiara', 'hat', 200, null, null, null, null, null, false),
  ('hat_elf', 'hat', 100, null, null, null, null, null, false),
  ('hat_wiz_p', 'hat', 0, null, null, null, null, null, false),
  ('hat_helmet', 'hat', 0, null, null, null, null, null, false),
  ('hat_wiz_b', 'hat', 60, null, null, null, null, null, false),
  ('hat_cap_r', 'hat', 50, null, null, null, null, null, false),
  ('hat_cap_b', 'hat', 50, null, null, null, null, null, false),
  ('hat_bunny', 'hat', 150, null, null, null, null, null, false),
  ('hat_cat', 'hat', 150, null, null, null, null, null, false),
  ('hat_crown', 'hat', 400, null, null, null, null, null, false),
  ('hat_friend_crown', 'hat', 9999, null, null, null, null, 'invite', false),
  ('hat_fisher', 'hat', 9999, null, null, null, null, 'fish', false),
  ('acc_friendband', 'acc', 9999, null, null, null, null, 'friend', false),
  ('acc_heartwings', 'acc', 9999, null, null, null, null, 'friend', false),
  ('hat_straw', 'hat', 9999, null, null, null, null, 'farm', false),
  ('hat_pumpkinhelm', 'hat', 9999, null, null, null, null, 'farm', false),
  ('top_apron', 'top', 9999, null, null, null, null, 'farm', false),
  ('acc_carrot', 'acc', 9999, null, null, null, null, 'farm', false),
  ('acc_sunflower', 'acc', 9999, null, null, null, null, 'farm', false),
  ('acc_starcape', 'acc', 9999, null, null, null, null, 'farm', false),
  ('top_blue', 'top', 0, null, null, null, null, null, false),
  ('top_red', 'top', 0, null, null, null, null, null, false),
  ('top_purple', 'top', 0, null, null, null, null, null, false),
  ('top_green', 'top', 30, null, null, null, null, null, false),
  ('top_yellow', 'top', 30, null, null, null, null, null, false),
  ('top_pink', 'top', 30, null, null, null, null, null, false),
  ('top_black', 'top', 60, null, null, null, null, null, false),
  ('top_white', 'top', 60, null, null, null, null, null, false),
  ('top_ninja', 'top', 120, null, null, null, null, null, false),
  ('top_astro', 'top', 180, null, null, null, null, null, false),
  ('top_chef', 'top', 80, null, null, null, null, null, false),
  ('top_coat', 'top', 120, null, null, null, null, null, false),
  ('top_navy', 'top', 90, null, null, null, null, null, false),
  ('top_royal', 'top', 200, null, null, null, null, null, false),
  ('top_sport', 'top', 60, null, null, null, null, null, false),
  ('top_forest', 'top', 100, null, null, null, null, null, false),
  ('hair_brown', 'hair', 0, null, null, null, null, null, false),
  ('hair_black', 'hair', 0, null, null, null, null, null, false),
  ('hair_blond', 'hair', 0, null, null, null, null, null, false),
  ('hair_pink', 'hair', 0, null, null, null, null, null, false),
  ('hair_blue', 'hair', 0, null, null, null, null, null, false),
  ('hair_red', 'hair', 0, null, null, null, null, null, false),
  ('hair_white', 'hair', 0, null, null, null, null, null, false),
  ('hair_purple', 'hair', 0, null, null, null, null, null, false),
  ('hair_green', 'hair', 0, null, null, null, null, null, false),
  ('hair_gray', 'hair', 0, null, null, null, null, null, false),
  ('hair_orange', 'hair', 0, null, null, null, null, null, false),
  ('skin_1', 'skin', 0, null, null, null, null, null, false),
  ('skin_2', 'skin', 0, null, null, null, null, null, false),
  ('skin_3', 'skin', 0, null, null, null, null, null, false),
  ('skin_4', 'skin', 0, null, null, null, null, null, false),
  ('skin_5', 'skin', 0, null, null, null, null, null, false),
  ('skin_6', 'skin', 0, null, null, null, null, null, false),
  ('acc_none', 'acc', 0, null, null, null, null, null, false),
  ('ride_none', 'ride', 0, null, null, null, null, null, false),
  ('ride_skate', 'ride', 200, null, null, null, null, null, false),
  ('ride_broom', 'ride', 350, null, null, null, null, null, false),
  ('ride_bike', 'ride', 500, null, null, null, null, null, false),
  ('ride_cloud', 'ride', 900, null, null, null, null, null, false),
  ('ride_unicorn', 'ride', 1500, null, null, null, null, null, false),
  ('acc_ninja', 'acc', 60, null, null, null, null, null, false),
  ('acc_eyepatch', 'acc', 50, null, null, null, null, null, false),
  ('acc_mustache', 'acc', 40, null, null, null, null, null, false),
  ('acc_freckle', 'acc', 30, null, null, null, null, null, false),
  ('acc_beard', 'acc', 0, null, null, null, null, null, false),
  ('acc_glasses', 'acc', 80, null, null, null, null, null, false),
  ('acc_scarf', 'acc', 60, null, null, null, null, null, false),
  ('acc_phones', 'acc', 120, null, null, null, null, null, false),
  ('acc_cape', 'acc', 200, null, null, null, null, null, false),
  ('acc_headband', 'acc', 40, null, null, null, null, null, false),
  ('acc_bow', 'acc', 50, null, null, null, null, null, false),
  ('acc_bowtie', 'acc', 60, null, null, null, null, null, false),
  ('acc_star', 'acc', 70, null, null, null, null, null, false),
  ('acc_round', 'acc', 80, null, null, null, null, null, false),
  ('acc_pearl', 'acc', 90, null, null, null, null, null, false),
  ('acc_halo', 'acc', 250, null, null, null, null, null, false),
  ('acc_wings', 'acc', 300, null, null, null, null, null, false)
on conflict (id) do update set slot = excluded.slot, price = excluded.price, unlock_cards = excluded.unlock_cards, avail_from = excluded.avail_from, avail_until = excluded.avail_until, gacha = excluded.gacha, bundle = excluded.bundle, gacha_off = excluded.gacha_off;
-- SHOP_SEED_END

-- 內部判斷用的函式不開放給未登入的人（2026-09-28 補）
do $$ declare f text; begin
  foreach f in array array['dm_ok(uuid)','are_friends(uuid,uuid)','is_blocked_between(uuid,uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- =====================================================================
-- 自選範圍的留言、遊戲區、雙倍挑戰、銀行（2026-09-28 新增；整份重跑即可）
-- 金幣流水帳 coin_tx 只能由下面的函式寫入；錢包 = 活動賺的 + 流水帳 − 購物
-- 雙倍挑戰要用到 question_keys（答案表），另外跑 supabase/question_keys.sql
-- =====================================================================
alter table public.comments add column if not exists qid text;
create index if not exists comments_qid_day on public.comments (qid, day);

create or replace function public.taipei_today()
returns date language sql stable as $$ select (now() at time zone 'Asia/Taipei')::date $$;

create table if not exists public.coin_tx (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  amount int not null,
  kind text not null,
  ref text,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now()
);
create index if not exists coin_tx_user_day on public.coin_tx (user_id, day);
alter table public.coin_tx enable row level security;
drop policy if exists "看自己的金幣紀錄" on public.coin_tx;
create policy "看自己的金幣紀錄" on public.coin_tx for select to authenticated using (user_id = auth.uid());

create or replace function public.wallet_balance(p uuid)
returns int language sql stable security definer set search_path = public as $$
  select (public.coins_earned(p)
    + coalesce((select sum(amount) from public.coin_tx where user_id = p), 0)
    - coalesce((select sum(price) from public.purchases where user_id = p), 0))::int;
$$;

create or replace function public.my_wallet()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('balance', public.wallet_balance(auth.uid()),
    'tx', coalesce((select sum(amount) from public.coin_tx where user_id = auth.uid()), 0));
$$;

create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  bal := public.wallet_balance(auth.uid());
  if it.price = 0 or exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then return bal; end if;
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;

-- 小遊戲領獎：每場最多 15，每種遊戲每天最多 30
create or replace function public.claim_game(p_game text, p_score int)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed') then raise exception '沒有這個遊戲'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  r := greatest(0, least(coalesce(p_score, 0), 15, 30 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 銀行：活存每天 2% 利息（每天最多 20），複利，最多補算 30 天
create table if not exists public.bank (
  user_id uuid primary key references public.profiles on delete cascade,
  balance int not null default 0 check (balance >= 0),
  settled date not null default public.taipei_today()
);
create table if not exists public.bank_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  amount int not null,
  kind text not null check (kind in ('deposit', 'withdraw', 'interest')),
  created_at timestamptz not null default now()
);
alter table public.bank enable row level security;
alter table public.bank_log enable row level security;
drop policy if exists "看自己的存款" on public.bank;
create policy "看自己的存款" on public.bank for select to authenticated using (user_id = auth.uid());
drop policy if exists "看自己的存摺" on public.bank_log;
create policy "看自己的存摺" on public.bank_log for select to authenticated using (user_id = auth.uid());

create or replace function public.bank_settle(p uuid)
returns void language plpgsql security definer set search_path = public as $$
declare b public.bank; d int; bal int; add int; total int := 0;
begin
  insert into public.bank (user_id) values (p) on conflict (user_id) do nothing;
  select * into b from public.bank where user_id = p for update;
  d := least(public.taipei_today() - b.settled, 30);
  bal := b.balance;
  for i in 1..greatest(d, 0) loop
    add := least(floor(bal * 0.02)::int, 20);
    bal := bal + add; total := total + add;
  end loop;
  update public.bank set balance = bal, settled = public.taipei_today() where user_id = p;
  if total > 0 then insert into public.bank_log (user_id, amount, kind) values (p, total, 'interest'); end if;
end $$;

create or replace function public.bank_state()
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform public.bank_settle(auth.uid());
  return json_build_object(
    'balance', (select balance from public.bank where user_id = auth.uid()),
    'wallet', public.wallet_balance(auth.uid()),
    'log', coalesce((select json_agg(x) from (select amount, kind, created_at from public.bank_log
      where user_id = auth.uid() order by created_at desc limit 10) x), '[]'::json));
end $$;

-- 存錢（正數）或領錢（負數）
create or replace function public.bank_move(p_amount int)
returns json language plpgsql security definer set search_path = public as $$
declare b int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_amount = 0 then raise exception '金額不能是 0'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  perform public.bank_settle(auth.uid());
  select balance into b from public.bank where user_id = auth.uid();
  if p_amount > 0 and public.wallet_balance(auth.uid()) < p_amount then raise exception '錢包的金幣不夠'; end if;
  if p_amount < 0 and b < -p_amount then raise exception '存款不夠'; end if;
  update public.bank set balance = balance + p_amount where user_id = auth.uid();
  insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), -p_amount, 'bank');
  insert into public.bank_log (user_id, amount, kind) values (auth.uid(), abs(p_amount), case when p_amount > 0 then 'deposit' else 'withdraw' end);
  return public.bank_state();
end $$;

-- 雙倍挑戰：押 10–100 金幣答 5 題，資料庫出題也由資料庫改
create table if not exists public.question_keys (
  qid text primary key,
  tier text not null,
  unit text not null,
  a int not null
);
alter table public.question_keys enable row level security;

create table if not exists public.challenges (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  stake int not null,
  qids text[] not null,
  created_at timestamptz not null default now(),
  day date not null default public.taipei_today(),
  done boolean not null default false,
  correct int,
  payout int
);
alter table public.challenges enable row level security;
drop policy if exists "看自己的挑戰" on public.challenges;
create policy "看自己的挑戰" on public.challenges for select to authenticated using (user_id = auth.uid());

create or replace function public.start_challenge(p_stake int, p_units text[])
returns json language plpgsql security definer set search_path = public as $$
declare t text; qs text[]; cid bigint;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select tier into t from public.profiles where id = auth.uid();
  if t is null or t = 'kid' then raise exception '雙倍挑戰要國中以上才能玩'; end if;
  if p_stake < 10 or p_stake > 100 then raise exception '押注要在 10 到 100 金幣之間'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if (select count(*) from public.challenges where user_id = auth.uid() and day = public.taipei_today()) >= 3 then
    raise exception '今天的 3 次挑戰用完了，明天再來'; end if;
  if public.wallet_balance(auth.uid()) < p_stake then raise exception '金幣不夠'; end if;
  select array_agg(qid) into qs from (select qid from public.question_keys
    where tier = t and (coalesce(cardinality(p_units), 0) = 0 or unit = any (p_units))
    order by random() limit 5) x;
  if coalesce(cardinality(qs), 0) < 5 then raise exception '這個範圍的題目不夠 5 題'; end if;
  insert into public.challenges (user_id, stake, qids) values (auth.uid(), p_stake, qs) returning id into cid;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -p_stake, 'challenge', cid::text);
  return json_build_object('id', cid, 'qids', qs, 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.submit_challenge(p_id bigint, p_answers int[])
returns json language plpgsql security definer set search_path = public as $$
declare c public.challenges; k int[]; n int := 0; pay int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into c from public.challenges where id = p_id and user_id = auth.uid() and not done for update;
  if not found then raise exception '找不到這場挑戰'; end if;
  select array_agg(q.a order by x.i) into k from unnest(c.qids) with ordinality x(qid, i) join public.question_keys q on q.qid = x.qid;
  if now() - c.created_at <= interval '5 minutes' then
    for i in 1..cardinality(c.qids) loop
      if p_answers[i] is not null and p_answers[i] = k[i] then n := n + 1; end if;
    end loop;
  end if;
  pay := case n when 5 then c.stake * 2 when 4 then c.stake * 3 / 2 when 3 then c.stake else 0 end;
  update public.challenges set done = true, correct = n, payout = pay where id = p_id;
  if pay > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), pay, 'challenge_win', p_id::text); end if;
  return json_build_object('correct', n, 'payout', pay, 'keys', k, 'wallet', public.wallet_balance(auth.uid()));
end $$;

do $$ declare f text; begin
  foreach f in array array['wallet_balance(uuid)','claim_game(text,integer)','bank_settle(uuid)','bank_state()','bank_move(integer)',
    'start_challenge(integer,text[])','submit_challenge(bigint,integer[])'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.bank_settle(uuid) from authenticated;

-- =====================================================================
-- 新手大禮包（2026-09-30 更新；整份重跑即可）
-- 每個帳號領一次：300 金幣、禮包限定寵物「新手小雞」、3 張盲盒券。舊帳號下次登入也會領到。
-- =====================================================================
alter table public.shop_items add column if not exists bundle text;
alter table public.gacha_state add column if not exists tickets int not null default 0;
insert into public.shop_items (id, slot, price, bundle) values ('pet_chick', 'pet', 9999, 'starter')
  on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

create table if not exists public.starter_claims (
  user_id uuid primary key references public.profiles on delete cascade,
  claimed_at timestamptz not null default now()
);
alter table public.starter_claims enable row level security;
drop policy if exists "看自己的新手禮包" on public.starter_claims;
create policy "看自己的新手禮包" on public.starter_claims for select to authenticated using (user_id = auth.uid());

create or replace function public.claim_starter_pack()
returns json language plpgsql security definer set search_path = public as $$
declare got boolean;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  insert into public.starter_claims (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  got := found;
  if got then
    insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), 300, 'starter');
    insert into public.purchases (user_id, item_id, price)
      select auth.uid(), 'pet_chick', 0
      where not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'pet_chick');
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 3)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 3;
  end if;
  return json_build_object('claimed', got, 'wallet', public.wallet_balance(auth.uid()),
    'tickets', coalesce((select tickets from public.gacha_state where user_id = auth.uid()), 0));
end $$;

-- 禮包限定、盲盒限定、單字卡解鎖的東西都不能直接買
create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  bal := public.wallet_balance(auth.uid());
  if exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then return bal; end if;
  if it.bundle is not null then raise exception '這個是新手大禮包限定的'; end if;
  if it.price = 0 then return bal; end if;
  if it.gacha is not null then raise exception '這個只能從魔法盲盒抽到'; end if;
  if it.unlock_cards is not null then raise exception '這個要收集單字卡才能解鎖'; end if;
  if not public.item_on_sale(it) then raise exception '這個限定商品現在沒有販售'; end if;
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;

create or replace function public.gacha_info()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'pity', coalesce((select pity from public.gacha_state where user_id = auth.uid()), 0),
    'pulls', coalesce((select pulls from public.gacha_state where user_id = auth.uid() and day = public.taipei_today()), 0),
    'free_used', coalesce((select free_day = public.taipei_today() from public.gacha_state where user_id = auth.uid()), false),
    'tickets', coalesce((select tickets from public.gacha_state where user_id = auth.uid()), 0));
$$;

-- 抽盲盒：多了 p_ticket（用盲盒券抽一次，不算每日 10 抽）
drop function if exists public.gacha_pull(integer, boolean);
create or replace function public.gacha_pull(p_n int, p_free boolean, p_ticket boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare st public.gacha_state; res json[] := '{}'; r float; rar text; it text; got_sr boolean := false; dup boolean; refund int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_n not in (1, 10) then raise exception '一次抽 1 個或 10 個'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  insert into public.gacha_state (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  select * into st from public.gacha_state where user_id = auth.uid() for update;
  if st.day is distinct from public.taipei_today() then st.day := public.taipei_today(); st.pulls := 0; end if;
  if coalesce(p_ticket, false) then
    if p_n <> 1 then raise exception '一張盲盒券抽 1 個'; end if;
    if st.tickets < 1 then raise exception '沒有盲盒券了'; end if;
    st.tickets := st.tickets - 1;
  elsif coalesce(p_free, false) then
    if p_n <> 1 then raise exception '免費抽一次只能抽 1 個'; end if;
    if st.free_day = public.taipei_today() then raise exception '今天的免費抽已經用過了'; end if;
    if not exists (select 1 from public.answers where user_id = auth.uid() and day = public.taipei_today()) then
      raise exception '先答今日一題，就能免費抽一次'; end if;
    st.free_day := public.taipei_today();
  else
    if st.pulls + p_n > 10 then raise exception '今天最多抽 10 次，明天再來'; end if;
    if public.wallet_balance(auth.uid()) < (case p_n when 1 then 50 else 450 end) then raise exception '金幣不夠'; end if;
    st.pulls := st.pulls + p_n;
    insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), -(case p_n when 1 then 50 else 450 end), 'gacha');
  end if;
  for i in 1..p_n loop
    st.pity := st.pity + 1;
    r := random();
    rar := case when st.pity >= 50 or r < .02 then 'SSR' when r < .12 then 'SR' when r < .40 then 'R' else 'N' end;
    if p_n = 10 and i = 10 and not got_sr and rar in ('N', 'R') then rar := 'SR'; end if;
    if rar in ('SR', 'SSR') then got_sr := true; end if;
    if rar = 'SSR' then st.pity := 0; end if;
    select id into it from public.shop_items where gacha = rar and not gacha_off order by random() limit 1;
    dup := exists (select 1 from public.purchases where user_id = auth.uid() and item_id = it);
    if dup then
      refund := case rar when 'N' then 10 when 'R' then 25 when 'SR' then 80 else 200 end;
      insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), refund, 'gacha_refund', it);
    else
      refund := 0;
      insert into public.purchases (user_id, item_id, price) values (auth.uid(), it, 0);
    end if;
    res := res || json_build_object('item', it, 'rarity', rar, 'dup', dup, 'refund', refund);
  end loop;
  update public.gacha_state set pity = st.pity, day = st.day, pulls = st.pulls, free_day = st.free_day, tickets = st.tickets where user_id = auth.uid();
  return json_build_object('results', array_to_json(res), 'wallet', public.wallet_balance(auth.uid()), 'pity', st.pity, 'pulls', st.pulls, 'tickets', st.tickets);
end $$;

revoke all on function public.claim_starter_pack() from public, anon;
grant execute on function public.claim_starter_pack() to authenticated;
revoke all on function public.gacha_info() from public, anon;
grant execute on function public.gacha_info() to authenticated;
revoke all on function public.gacha_pull(integer, boolean, boolean) from public, anon;
grant execute on function public.gacha_pull(integer, boolean, boolean) to authenticated;
revoke all on function public.buy_item(text) from public, anon;
grant execute on function public.buy_item(text) to authenticated;

-- =====================================================================
-- 年級大群（2026-10-01 更新；整份重跑即可）
-- 讀書房照年級分：國小／國一～國三／高一～高三。班級代碼還是可以自己打，不受影響。
-- 舊學生會用班級代碼猜年級（國中 7xx→國一、8xx→國二、9xx→國三；高中 1xx→高一…；國小全部→國小），
-- 猜不到的留空，學生下次登入會被請去選年級。
-- =====================================================================
alter table public.profiles add column if not exists grade text;
alter table public.profiles drop constraint if exists profiles_grade_ok;

update public.profiles set grade = case
    when tier = 'kid' then '國小'
    when tier = 'teen' and class_code ~ '^\s*(7|七|國一)' then '國一'
    when tier = 'teen' and class_code ~ '^\s*(8|八|國二)' then '國二'
    when tier = 'teen' and class_code ~ '^\s*(9|九|國三)' then '國三'
    when tier = 'sage' and class_code ~ '^\s*(1|一|高一)' then '高一'
    when tier = 'sage' and class_code ~ '^\s*(2|二|高二)' then '高二'
    when tier = 'sage' and class_code ~ '^\s*(3|三|高三)' then '高三'
  end
  where grade is null;

alter table public.profiles add constraint profiles_grade_ok check (
  grade is null
  or (tier = 'kid' and grade = '國小')
  or (tier = 'teen' and grade in ('國一', '國二', '國三'))
  or (tier = 'sage' and grade in ('高一', '高二', '高三', '大學')));

-- =====================================================================
-- 邀請好友獎勵（2026-10-01 更新；整份重跑即可）
-- 被邀請的人：建角色 7 天內填邀請碼，+100。
-- 邀請的人：好友答今日一題滿 3 天，+100（最多 10 位）；成功 3 位送「友情皇冠」（hat_friend_crown，買不到）。
-- =====================================================================
alter table public.profiles add column if not exists invite_code text;
update public.profiles set invite_code = upper(substr(md5(random()::text || id::text), 1, 6)) where invite_code is null;
alter table public.profiles alter column invite_code set default upper(substr(md5(random()::text), 1, 6));
create unique index if not exists profiles_invite_code on public.profiles (invite_code);

insert into public.shop_items (id, slot, price, bundle) values ('hat_friend_crown', 'hat', 9999, 'invite')
  on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

create table if not exists public.referrals (
  invitee uuid primary key references public.profiles on delete cascade,
  inviter uuid not null references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  paid boolean not null default false
);
create index if not exists referrals_inviter on public.referrals (inviter);
alter table public.referrals enable row level security;
drop policy if exists "看自己的邀請" on public.referrals;
create policy "看自己的邀請" on public.referrals for select to authenticated
  using (inviter = auth.uid() or invitee = auth.uid());

-- 填邀請碼
create or replace function public.use_invite(p_code text)
returns json language plpgsql security definer set search_path = public as $$
declare me public.profiles; who public.profiles;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into me from public.profiles where id = auth.uid();
  if not found then raise exception '請先建立角色'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.referrals where invitee = auth.uid()) then raise exception '你已經填過邀請碼了'; end if;
  if me.created_at < now() - interval '7 days' then raise exception '加入超過 7 天就不能填邀請碼了'; end if;
  select * into who from public.profiles where invite_code = upper(trim(p_code));
  if not found then raise exception '找不到這個邀請碼，檢查一下有沒有打錯'; end if;
  if who.id = auth.uid() then raise exception '不能填自己的邀請碼'; end if;
  if exists (select 1 from public.referrals where invitee = who.id and inviter = auth.uid()) then
    raise exception '你邀請過他，不能互相填喔'; end if;
  insert into public.referrals (invitee, inviter) values (auth.uid(), who.id);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), 100, 'invite_join', who.id::text);
  return json_build_object('inviter', who.name, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 結算邀請獎勵＋回傳邀請狀態
create or replace function public.claim_invites()
returns json language plpgsql security definer set search_path = public as $$
declare r record; done int; newly text[] := '{}'; crown_new boolean := false; me public.profiles;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into me from public.profiles where id = auth.uid();
  if not found then raise exception '請先建立角色'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select count(*) into done from public.referrals where inviter = auth.uid() and paid;
  for r in
    select f.invitee, p.name from public.referrals f join public.profiles p on p.id = f.invitee
    where f.inviter = auth.uid() and not f.paid
      and (select count(distinct a.day) from public.answers a where a.user_id = f.invitee) >= 3
    order by f.created_at
  loop
    exit when done >= 10;
    update public.referrals set paid = true where invitee = r.invitee;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), 100, 'invite_reward', r.invitee::text);
    done := done + 1; newly := newly || r.name;
  end loop;
  if done >= 3 and not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'hat_friend_crown') then
    insert into public.purchases (user_id, item_id, price) values (auth.uid(), 'hat_friend_crown', 0);
    crown_new := true;
  end if;
  return json_build_object(
    'code', me.invite_code,
    'wallet', public.wallet_balance(auth.uid()),
    'newly', to_json(newly),
    'crown', done >= 3,
    'crown_new', crown_new,
    'can_enter', me.created_at >= now() - interval '7 days'
      and not exists (select 1 from public.referrals where invitee = auth.uid()),
    'friends', coalesce((select json_agg(json_build_object('name', p.name, 'paid', f.paid,
        'days', (select count(distinct a.day) from public.answers a where a.user_id = f.invitee)) order by f.created_at)
      from public.referrals f join public.profiles p on p.id = f.invitee where f.inviter = auth.uid()), '[]'::json));
end $$;

revoke all on function public.use_invite(text) from public, anon;
grant execute on function public.use_invite(text) to authenticated;
revoke all on function public.claim_invites() from public, anon;
grant execute on function public.claim_invites() to authenticated;

-- 活動限定（禮包、邀請）都不能直接買
create or replace function public.buy_item(p_item text)
returns int language plpgsql security definer set search_path = public as $$
declare it public.shop_items; bal int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into it from public.shop_items where id = p_item;
  if not found then raise exception '沒有這個商品'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  bal := public.wallet_balance(auth.uid());
  if exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then return bal; end if;
  if it.bundle = 'invite' then raise exception '友情皇冠要成功邀請 3 位好友才拿得到'; end if;
  if it.bundle is not null then raise exception '這個是新手大禮包限定的'; end if;
  if it.price = 0 then return bal; end if;
  if it.gacha is not null then raise exception '這個只能從魔法盲盒抽到'; end if;
  if it.unlock_cards is not null then raise exception '這個要收集單字卡才能解鎖'; end if;
  if not public.item_on_sale(it) then raise exception '這個限定商品現在沒有販售'; end if;
  if bal < it.price then raise exception '金幣不夠'; end if;
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, it.price);
  return bal - it.price;
end $$;
revoke all on function public.buy_item(text) from public, anon;
grant execute on function public.buy_item(text) to authenticated;

-- =====================================================================
-- 讀書房聊天室、萬聖節商品（2026-10-01 第三次更新；整份重跑即可）
-- 聊天室跟讀書房同一間（年級房 g-國三 或自由房 free），只看得到最近 24 小時。
-- 國小只能送貼圖、國中 30 字、高中 60 字；3 秒一則、每天 100 則；被禁言不能聊；3 人檢舉自動隱藏。
-- =====================================================================
create table if not exists public.room_chat (
  id bigint generated always as identity primary key,
  room text not null,
  user_id uuid not null references public.profiles on delete cascade,
  name text not null,
  tier text not null,
  body text not null check (char_length(body) between 1 and 60),
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists room_chat_room_id on public.room_chat (room, id desc);
alter table public.room_chat enable row level security;

-- 我能進的聊天室：自由房＋自己的年級房（還沒選年級就是等級房）
create or replace function public.my_rooms()
returns text[] language sql stable security definer set search_path = public as $$
  select array['free', case when p.grade is not null then 'g-' || p.grade else 't-' || p.tier end]
  from public.profiles p where p.id = auth.uid();
$$;

drop policy if exists "看自己房間的聊天" on public.room_chat;
create policy "看自己房間的聊天" on public.room_chat for select to authenticated
  using ((room = any (public.my_rooms()) and not hidden and created_at > now() - interval '1 day') or public.is_teacher());

create table if not exists public.room_chat_reports (
  chat_id bigint not null references public.room_chat on delete cascade,
  reporter uuid not null references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  primary key (chat_id, reporter)
);
alter table public.room_chat_reports enable row level security;

create or replace function public.send_room_chat(p_room text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare me public.profiles; b text := trim(coalesce(p_body, '')); lim int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into me from public.profiles where id = auth.uid();
  if not found then raise exception '請先建立角色'; end if;
  if not (p_room = any (public.my_rooms())) then raise exception '你不在這間讀書房'; end if;
  if public.is_muted(auth.uid()) then raise exception '你被老師暫停發言了'; end if;
  if b = '' then raise exception '先寫點什麼'; end if;
  if me.tier = 'kid' and b not in ('讚', '好難', '我答對', '加油', '好好玩') then raise exception '見習魔法師用貼圖聊天喔'; end if;
  lim := case me.tier when 'teen' then 30 else 60 end;
  if char_length(b) > lim then raise exception '太長了'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.room_chat where user_id = auth.uid() and created_at > now() - interval '3 seconds') then
    raise exception '慢一點，3 秒後再送'; end if;
  if (select count(*) from public.room_chat where user_id = auth.uid() and created_at > now() - interval '1 day') >= 100 then
    raise exception '今天聊太多了，明天再來'; end if;
  insert into public.room_chat (room, user_id, name, tier, body) values (p_room, auth.uid(), me.name, me.tier, b);
end $$;

create or replace function public.report_room_chat(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.room_chat where id = p_id and room = any (public.my_rooms())) then raise exception '找不到這則訊息'; end if;
  insert into public.room_chat_reports (chat_id, reporter) values (p_id, auth.uid()) on conflict do nothing;
  if (select count(*) from public.room_chat_reports where chat_id = p_id) >= 3 then
    update public.room_chat set hidden = true where id = p_id; end if;
end $$;

create or replace function public.teacher_chat_reports()
returns table (chat_id bigint, room text, body text, created_at timestamptz, hidden boolean, author_id uuid, author text, reports int)
language sql stable security definer set search_path = public as $$
  select c.id, c.room, c.body, c.created_at, c.hidden, c.user_id, c.name, count(r.chat_id)::int
  from public.room_chat_reports r join public.room_chat c on c.id = r.chat_id
  where public.is_teacher()
  group by c.id order by max(r.created_at) desc limit 100;
$$;

create or replace function public.teacher_hide_chat(p_id bigint, p_hidden boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  update public.room_chat set hidden = p_hidden where id = p_id;
end $$;

create or replace function public.teacher_dismiss_chat(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception '只有老師可以操作'; end if;
  delete from public.room_chat_reports where chat_id = p_id;
  update public.room_chat set hidden = false where id = p_id;
end $$;

revoke all on function public.my_rooms() from public, anon;
grant execute on function public.my_rooms() to authenticated;
revoke all on function public.send_room_chat(text, text) from public, anon;
grant execute on function public.send_room_chat(text, text) to authenticated;
revoke all on function public.report_room_chat(bigint) from public, anon;
grant execute on function public.report_room_chat(bigint) to authenticated;
revoke all on function public.teacher_chat_reports() from public, anon;
grant execute on function public.teacher_chat_reports() to authenticated;
revoke all on function public.teacher_hide_chat(bigint, boolean) from public, anon;
grant execute on function public.teacher_hide_chat(bigint, boolean) to authenticated;
revoke all on function public.teacher_dismiss_chat(bigint) from public, anon;
grant execute on function public.teacher_dismiss_chat(bigint) to authenticated;

-- 新聊天即時推播
do $$ begin
  alter publication supabase_realtime add table public.room_chat;
exception when duplicate_object then null; end $$;

-- 小遊戲關卡：每場上限 15／18／21／24（第 1～4 關），每種遊戲每天最多 40
drop function if exists public.claim_game(text, integer);
create or replace function public.claim_game(p_game text, p_score int, p_level int default 1)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int; lv int := greatest(1, least(coalesce(p_level, 1), 4));
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed', 'granny', 'tower') then raise exception '沒有這個遊戲'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  r := greatest(0, least(coalesce(p_score, 0), 15 + 3 * (lv - 1), 40 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_game(text, integer, integer) from public, anon;
grant execute on function public.claim_game(text, integer, integer) to authenticated;

-- =====================================================================
-- 地圖金幣、萬聖節糖果大作戰（2026-10-02 更新；整份重跑即可）
-- =====================================================================
-- 小遊戲領獎：加上萬聖節（每場最多 20），其他遊戲照關卡 15／18／21／24，每種每天最多 40
create or replace function public.claim_game(p_game text, p_score int, p_level int default 1)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int; cap int; lv int := greatest(1, least(coalesce(p_level, 1), 4));
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed', 'granny', 'tower', 'halloween', 'trick', 'words', 'adventure', 'hideseek', 'npc') then raise exception '沒有這個遊戲'; end if;
  if p_game in ('halloween', 'trick') and not (extract(month from public.taipei_today()) = 10
      or (extract(month from public.taipei_today()) = 11 and extract(day from public.taipei_today()) <= 7)) then
    raise exception '萬聖節活動結束了'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  cap := 15 + 3 * (lv - 1);
  if p_game in ('halloween', 'trick', 'adventure') then cap := 20; end if;
  if p_game = 'hideseek' then cap := 15; end if;
  if p_game = 'npc' then cap := 5; end if;
  r := greatest(0, least(coalesce(p_score, 0), cap, 40 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_game(text, integer, integer) from public, anon;
grant execute on function public.claim_game(text, integer, integer) to authenticated;

-- 地圖金幣：每天 8 枚（編號 0～7），每枚只能撿一次，一枚 2～5 金幣
create or replace function public.claim_map_coin(p_idx int)
returns json language plpgsql security definer set search_path = public as $$
declare amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_idx is null or p_idx < 0 or p_idx > 7 then raise exception '沒有這枚金幣'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.coin_tx where user_id = auth.uid() and kind = 'map_coin'
      and ref = p_idx::text and day = public.taipei_today()) then
    return json_build_object('amount', 0, 'wallet', public.wallet_balance(auth.uid())); end if;
  amt := 2 + floor(random() * 4)::int;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'map_coin', p_idx::text);
  return json_build_object('amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_map_coin(integer) from public, anon;
grant execute on function public.claim_map_coin(integer) to authenticated;

-- =====================================================================
-- 年級排行、讀書會（公會）與公會任務（2026-10-02 第二次更新；整份重跑即可）
-- 年級排行：同年級（還沒選年級就同等級）最近 7 天專注排行。
-- 讀書會：填一樣班級代碼的同學就是同一個讀書會；每週有大家一起完成的公會任務，
--         目標依人數調整，達成後每個成員各自領一次獎勵。
-- =====================================================================
create or replace function public.grade_board()
returns table (name text, tier text, week_minutes int, streak int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with me as (select coalesce('g-' || grade, 't-' || tier) as k from public.profiles where id = auth.uid())
  select p.name, p.tier,
    coalesce((select sum(f.minutes) from public.focus_sessions f
      where f.user_id = p.id and f.day > public.taipei_today() - 7), 0)::int,
    public.current_streak(p.id),
    p.id = auth.uid()
  from public.profiles p, me
  where coalesce('g-' || p.grade, 't-' || p.tier) = me.k
  order by 3 desc, 4 desc
  limit 30;
$$;

create table if not exists public.guild_claims (
  user_id uuid not null references public.profiles on delete cascade,
  week date not null,
  key text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, week, key)
);
alter table public.guild_claims enable row level security;
drop policy if exists "看自己的公會領獎" on public.guild_claims;
create policy "看自己的公會領獎" on public.guild_claims for select to authenticated using (user_id = auth.uid());

-- 讀書會這週的進度（成員、任務）
create or replace function public.guild_info()
returns json language plpgsql stable security definer set search_path = public as $$
declare cls text; w date := date_trunc('week', public.taipei_today())::date; n int;
  foc int; ans int; mea int; chk int; res json;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select class_code into cls from public.profiles where id = auth.uid();
  if cls is null then return json_build_object('name', null); end if;
  select count(*) into n from public.profiles where class_code = cls;
  select coalesce(sum(f.minutes), 0) into foc from public.focus_sessions f join public.profiles p on p.id = f.user_id where p.class_code = cls and f.day >= w;
  select count(*) into ans from public.answers a join public.profiles p on p.id = a.user_id where p.class_code = cls and a.day >= w;
  select count(*) into mea from public.meals m join public.profiles p on p.id = m.user_id where p.class_code = cls and m.day >= w;
  select count(*) into chk from public.profiles p where p.class_code = cls and (
    exists (select 1 from public.answers a where a.user_id = p.id and a.day >= w)
    or exists (select 1 from public.focus_sessions f where f.user_id = p.id and f.day >= w));
  select json_build_object(
    'name', cls, 'count', n, 'week', w,
    'members', coalesce((select json_agg(x order by x.week_minutes desc) from (
      select p.name, p.tier, p.id = auth.uid() as is_me,
        coalesce((select sum(f.minutes) from public.focus_sessions f where f.user_id = p.id and f.day >= w), 0)::int as week_minutes,
        (select count(*) from public.answers a where a.user_id = p.id and a.day >= w)::int as answers,
        public.current_streak(p.id) as streak
      from public.profiles p where p.class_code = cls limit 60) x), '[]'::json),
    'missions', json_build_array(
      json_build_object('key', 'g_focus', 'title', '大家一起專注', 'unit', '分鐘', 'progress', foc, 'target', 60 * least(n, 30), 'reward', 50,
        'claimed', exists (select 1 from public.guild_claims where user_id = auth.uid() and week = w and key = 'g_focus')),
      json_build_object('key', 'g_answer', 'title', '大家一起答今日一題', 'unit', '次', 'progress', ans, 'target', 3 * least(n, 30), 'reward', 40,
        'claimed', exists (select 1 from public.guild_claims where user_id = auth.uid() and week = w and key = 'g_answer')),
      json_build_object('key', 'g_meal', 'title', '大家一起去餐廳吃飯', 'unit', '次', 'progress', mea, 'target', 4 * least(n, 30), 'reward', 30,
        'claimed', exists (select 1 from public.guild_claims where user_id = auth.uid() and week = w and key = 'g_meal')),
      json_build_object('key', 'g_all', 'title', '每位成員這週都打卡', 'unit', '人', 'progress', chk, 'target', n, 'reward', 60,
        'claimed', exists (select 1 from public.guild_claims where user_id = auth.uid() and week = w and key = 'g_all'))
    )) into res;
  return res;
end $$;

create or replace function public.claim_guild(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare g json; m json; w date := date_trunc('week', public.taipei_today())::date;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  g := public.guild_info();
  if g->>'name' is null then raise exception '先填班級代碼加入讀書會'; end if;
  select value into m from json_array_elements(g->'missions') where value->>'key' = p_key;
  if m is null then raise exception '沒有這個公會任務'; end if;
  if (m->>'claimed')::boolean then raise exception '這週已經領過了'; end if;
  if (m->>'progress')::int < (m->>'target')::int then raise exception '讀書會還沒完成這個任務'; end if;
  insert into public.guild_claims (user_id, week, key) values (auth.uid(), w, p_key);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), (m->>'reward')::int, 'guild', p_key);
  return json_build_object('reward', (m->>'reward')::int, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.grade_board() from public, anon;
grant execute on function public.grade_board() to authenticated;
revoke all on function public.guild_info() from public, anon;
grant execute on function public.guild_info() to authenticated;
revoke all on function public.claim_guild(text) from public, anon;
grant execute on function public.claim_guild(text) to authenticated;

-- =====================================================================
-- 連續登入獎勵（2026-10-03 更新；整份重跑即可）
-- 每天第一次打開 app 領一次；7 天一輪：10／15／20／25／30／40／50 金幣，第 7 天再送盲盒券 1 張。
-- 中間漏一天就從第 1 天重來。
-- =====================================================================
create table if not exists public.login_claims (
  user_id uuid not null references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  streak int not null,
  created_at timestamptz not null default now(),
  primary key (user_id, day)
);
alter table public.login_claims enable row level security;
drop policy if exists "看自己的登入紀錄" on public.login_claims;
create policy "看自己的登入紀錄" on public.login_claims for select to authenticated using (user_id = auth.uid());

create or replace function public.claim_login()
returns json language plpgsql security definer set search_path = public as $$
declare t date := public.taipei_today(); prev int; st int; d int; amt int; tk int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select streak into st from public.login_claims where user_id = auth.uid() and day = t;
  if found then
    return json_build_object('claimed', false, 'streak', st, 'day', (st - 1) % 7 + 1, 'wallet', public.wallet_balance(auth.uid()));
  end if;
  select streak into prev from public.login_claims where user_id = auth.uid() and day = t - 1;
  st := coalesce(prev, 0) + 1;
  d := (st - 1) % 7 + 1;
  amt := (array[10, 15, 20, 25, 30, 40, 50])[d];
  insert into public.login_claims (user_id, day, streak) values (auth.uid(), t, st);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'login', d::text);
  if d = 7 then
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 1)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 1;
  end if;
  select tickets into tk from public.gacha_state where user_id = auth.uid();
  return json_build_object('claimed', true, 'streak', st, 'day', d, 'coins', amt, 'ticket', d = 7,
    'tickets', coalesce(tk, 0), 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_login() from public, anon;
grant execute on function public.claim_login() to authenticated;

-- =====================================================================
-- 全部同學排行（2026-10-05 更新；整份重跑即可）
-- 不分年級、不分班，所有人最近 7 天專注排行；回傳前 200 名，自己不在裡面也會附上（排名照算）。
-- =====================================================================
create or replace function public.all_board()
returns table (name text, tier text, week_minutes int, streak int, is_me boolean, rank int)
language sql stable security definer set search_path = public as $$
  with s as (
    select p.id, p.name, p.tier,
      coalesce((select sum(f.minutes) from public.focus_sessions f
        where f.user_id = p.id and f.day > public.taipei_today() - 7), 0)::int as week_minutes
    from public.profiles p
  ), r as (
    select s.*, rank() over (order by week_minutes desc)::int as rk from s
  )
  select r.name, r.tier, r.week_minutes, public.current_streak(r.id), r.id = auth.uid(), r.rk
  from r
  where r.rk <= 200 or r.id = auth.uid()
  order by r.rk, r.name
  limit 201;
$$;
revoke all on function public.all_board() from public, anon;
grant execute on function public.all_board() to authenticated;

-- =====================================================================
-- 活動週（段考預備週加成）（2026-10-05 第二次更新；整份重跑即可）
-- app_events 放活動期間：期間內 答今日一題、專注、個人任務、讀書會任務 的金幣 × mult；
-- 答完今日一題、專注滿 25 分鐘各有一次機會（drop_rate）抽到盲盒券，每天最多 2 張。
-- 以後段考週只要新增一列，例如：
--   insert into public.app_events (name, start_day, end_day) values ('期中考加成', '2026-11-16', '2026-11-22');
-- =====================================================================
create table if not exists public.app_events (
  id bigint generated always as identity primary key,
  name text not null,
  start_day date not null,
  end_day date not null,
  mult int not null default 2 check (mult between 1 and 5),
  drop_rate numeric not null default 0.4 check (drop_rate between 0 and 1),
  unique (name, start_day)
);
alter table public.app_events enable row level security;
drop policy if exists "大家看得到活動" on public.app_events;
create policy "大家看得到活動" on public.app_events for select to authenticated using (true);
-- 10/5 這週是段考預備週（段考在下週）；如果之前已經用「段考週加成」建好，就改名
update public.app_events set name = '段考預備週加成' where name = '段考週加成' and start_day = '2026-10-05';
insert into public.app_events (name, start_day, end_day, mult, drop_rate)
  values ('段考預備週加成', '2026-10-05', '2026-10-11', 2, 0.4) on conflict (name, start_day) do nothing;
insert into public.app_events (name, start_day, end_day, mult, drop_rate) values
  ('新年加成', '2026-12-31', '2027-01-03', 2, 0.4),
  ('期末考預備週加成', '2027-01-11', '2027-01-17', 2, 0.4),
  ('期末考週加成', '2027-01-18', '2027-01-20', 3, 0.4)
  on conflict (name, start_day) do nothing;

create or replace function public.event_mult(d date)
returns int language sql stable security definer set search_path = public as $$
  select coalesce((select max(mult) from public.app_events where d between start_day and end_day), 1);
$$;

-- 今天的活動（沒有就回傳 null）
create or replace function public.current_event()
returns json language sql stable security definer set search_path = public as $$
  select (select json_build_object('name', name, 'start', start_day, 'end', end_day, 'mult', mult, 'drop', drop_rate)
    from public.app_events where public.taipei_today() between start_day and end_day order by mult desc limit 1);
$$;

-- 金幣公式：活動期間的答題、專注再多算 (mult − 1) 倍
create or replace function public.coins_earned(p uuid)
returns int language sql stable security definer set search_path = public as $$
  select (50
    + coalesce((select sum((10 + case when correct then 5 else 0 end) * public.event_mult(day)) from public.answers where user_id = p), 0)
    + coalesce((select sum(least(m, 150) * public.event_mult(day)) from (
        select day, sum(minutes) as m from public.focus_sessions where user_id = p group by day) x), 0)
    + coalesce((select sum(c) from (values (3,20),(7,50),(15,100),(30,200),(60,400),(100,800)) v(d, c)
        where public.best_streak(p) >= d), 0)
  )::int;
$$;

-- 個人任務：活動期間獎勵 × mult
create or replace function public.claim_quest(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare q json; per text; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select value into q from json_array_elements(public.quest_board()) where value->>'key' = p_key;
  if q is null then raise exception '找不到這個任務'; end if;
  if (q->>'claimed')::boolean then raise exception '已經領過了'; end if;
  if (q->>'progress')::int < (q->>'target')::int then raise exception '任務還沒完成'; end if;
  per := case q->>'grp' when 'daily' then public.taipei_today()::text
                        when 'weekly' then 'W' || date_trunc('week', public.taipei_today())::date::text else 'm' end;
  amt := (q->>'reward')::int * public.event_mult(public.taipei_today());
  insert into public.quest_claims (user_id, quest, period) values (auth.uid(), p_key, per);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'quest', p_key);
  return json_build_object('wallet', public.wallet_balance(auth.uid()), 'reward', amt);
end $$;

-- 讀書會任務：活動期間獎勵 × mult
create or replace function public.claim_guild(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare g json; m json; w date := date_trunc('week', public.taipei_today())::date; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  g := public.guild_info();
  if g->>'name' is null then raise exception '先填班級代碼加入讀書會'; end if;
  select value into m from json_array_elements(g->'missions') where value->>'key' = p_key;
  if m is null then raise exception '沒有這個公會任務'; end if;
  if (m->>'claimed')::boolean then raise exception '這週已經領過了'; end if;
  if (m->>'progress')::int < (m->>'target')::int then raise exception '讀書會還沒完成這個任務'; end if;
  amt := (m->>'reward')::int * public.event_mult(public.taipei_today());
  insert into public.guild_claims (user_id, week, key) values (auth.uid(), w, p_key);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'guild', p_key);
  return json_build_object('reward', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 活動驚喜：答完今日一題、專注滿 25 分鐘，各抽一次盲盒券
create table if not exists public.event_drops (
  user_id uuid not null references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  kind text not null check (kind in ('answer', 'focus')),
  won boolean not null,
  primary key (user_id, day, kind)
);
alter table public.event_drops enable row level security;

create or replace function public.event_roll(p_kind text)
returns json language plpgsql security definer set search_path = public as $$
declare t date := public.taipei_today(); rate numeric; win boolean; tk int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select max(drop_rate) into rate from public.app_events where t between start_day and end_day;
  if rate is null then return json_build_object('won', false, 'active', false); end if;
  if p_kind = 'answer' and not exists (select 1 from public.answers where user_id = auth.uid() and day = t) then
    return json_build_object('won', false); end if;
  if p_kind = 'focus' and not exists (select 1 from public.focus_sessions where user_id = auth.uid() and day = t and minutes >= 25) then
    return json_build_object('won', false); end if;
  if p_kind not in ('answer', 'focus') then raise exception '沒有這種抽獎'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.event_drops where user_id = auth.uid() and day = t and kind = p_kind) then
    return json_build_object('won', false, 'rolled', true); end if;
  win := random() < rate;
  insert into public.event_drops (user_id, day, kind, won) values (auth.uid(), t, p_kind, win);
  if win then
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 1)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 1;
  end if;
  select tickets into tk from public.gacha_state where user_id = auth.uid();
  return json_build_object('won', win, 'tickets', coalesce(tk, 0));
end $$;

revoke all on function public.event_mult(date) from public, anon;
grant execute on function public.event_mult(date) to authenticated;
revoke all on function public.current_event() from public, anon;
grant execute on function public.current_event() to authenticated;
revoke all on function public.event_roll(text) from public, anon;
grant execute on function public.event_roll(text) to authenticated;

-- =====================================================================
-- 魔法花園（2026-10-08 更新；整份重跑即可）
-- 每人 6 塊地。買種子種下，真實時間長大後收成換金幣；每塊地最多澆 3 次水，每次收成 +15%。
-- 魔法水每天重算：登入 1 ＋ 答今日一題 2 ＋ 每次專注滿 25 分鐘 1（最多 3）。
-- 去同學花園幫忙澆水不用自己的水，幫忙的人 +2 金幣（每天最多 5 次）。
-- =====================================================================
create or replace function public.garden_crop(p text, out hours int, out seed int, out coins int)
language sql immutable as $$
  select v.h, v.s, v.c from (values
    ('wheat', 1, 10, 16), ('carrot', 3, 20, 36), ('tomato', 6, 30, 58),
    ('pumpkin', 12, 50, 100), ('sunflower', 24, 80, 170), ('starfruit', 48, 120, 280)
  ) v(id, h, s, c) where v.id = p;
$$;

create table if not exists public.garden_plots (
  user_id uuid not null references public.profiles on delete cascade,
  slot int not null check (slot between 0 and 5),
  crop text,
  planted_at timestamptz,
  waters int not null default 0,
  primary key (user_id, slot)
);
alter table public.garden_plots enable row level security;
drop policy if exists "大家看得到花園" on public.garden_plots;
create policy "大家看得到花園" on public.garden_plots for select to authenticated using (true);

create table if not exists public.garden_helps (
  id bigint generated always as identity primary key,
  owner uuid not null references public.profiles on delete cascade,
  helper uuid not null references public.profiles on delete cascade,
  slot int not null,
  planted_at timestamptz not null,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now(),
  unique (owner, slot, planted_at, helper)
);
create index if not exists garden_helps_owner on public.garden_helps (owner, created_at desc);
create index if not exists garden_helps_helper_day on public.garden_helps (helper, day);
alter table public.garden_helps enable row level security;

create or replace function public.garden_water_left(p uuid)
returns int language sql stable security definer set search_path = public as $$
  select greatest(0, 1
    + case when exists (select 1 from public.answers where user_id = p and day = public.taipei_today()) then 2 else 0 end
    + least(3, (select count(*) from public.focus_sessions where user_id = p and day = public.taipei_today() and minutes >= 25))::int
    - (select count(*) from public.garden_helps where helper = p and owner = p and day = public.taipei_today())::int);
$$;

create or replace function public.garden_info(p_user uuid default null)
returns json language plpgsql stable security definer set search_path = public as $$
declare u uuid := coalesce(p_user, auth.uid());
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  return json_build_object(
    'is_me', u = auth.uid(),
    'name', (select name from public.profiles where id = u),
    'plots', coalesce((select json_agg(json_build_object('slot', g.slot, 'crop', g.crop, 'planted_at', g.planted_at, 'waters', g.waters,
        'watered_by_me', exists (select 1 from public.garden_helps h where h.owner = u and h.slot = g.slot and h.planted_at = g.planted_at and h.helper = auth.uid()))
        order by g.slot) from public.garden_plots g where g.user_id = u and g.crop is not null), '[]'::json),
    'water_left', case when u = auth.uid() then public.garden_water_left(u) end,
    'helps_today', (select count(*) from public.garden_helps where helper = auth.uid() and owner <> auth.uid() and day = public.taipei_today()),
    'helpers', case when u = auth.uid() then coalesce((select json_agg(x) from (
        select p.name, h.created_at, (select crop from public.garden_plots g where g.user_id = u and g.slot = h.slot) as crop
        from public.garden_helps h join public.profiles p on p.id = h.helper
        where h.owner = u and h.helper <> u and h.created_at > now() - interval '3 days'
        order by h.created_at desc limit 12) x), '[]'::json) end);
end $$;

create or replace function public.garden_plant(p_slot int, p_crop text)
returns json language plpgsql security definer set search_path = public as $$
declare c record;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_slot not between 0 and 5 then raise exception '沒有這塊地'; end if;
  select * into c from public.garden_crop(p_crop);
  if c.hours is null then raise exception '沒有這種種子'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.garden_plots where user_id = auth.uid() and slot = p_slot and crop is not null) then raise exception '這塊地已經種了'; end if;
  if public.wallet_balance(auth.uid()) < c.seed then raise exception '金幣不夠買種子'; end if;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -c.seed, 'seed', p_crop);
  insert into public.garden_plots (user_id, slot, crop, planted_at, waters) values (auth.uid(), p_slot, p_crop, now(), 0)
    on conflict (user_id, slot) do update set crop = excluded.crop, planted_at = excluded.planted_at, waters = 0;
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.garden_water(p_owner uuid, p_slot int)
returns json language plpgsql security definer set search_path = public as $$
declare g public.garden_plots; c record; reward int := 0; helped int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(p_owner::text));
  select * into g from public.garden_plots where user_id = p_owner and slot = p_slot for update;
  if g.crop is null then raise exception '這塊地沒有種東西'; end if;
  select * into c from public.garden_crop(g.crop);
  if now() >= g.planted_at + make_interval(hours => c.hours) then raise exception '已經成熟了，不用再澆水'; end if;
  if g.waters >= 3 then raise exception '這株已經澆滿 3 次了'; end if;
  if exists (select 1 from public.garden_helps where owner = p_owner and slot = p_slot and planted_at = g.planted_at and helper = auth.uid()) then
    raise exception '你已經幫這株澆過水了'; end if;
  if p_owner = auth.uid() then
    if public.garden_water_left(auth.uid()) < 1 then raise exception '今天的魔法水用完了，答題或專注可以拿到更多'; end if;
  else
    select count(*) into helped from public.garden_helps where helper = auth.uid() and owner <> auth.uid() and day = public.taipei_today();
    if helped < 5 then reward := 2; end if;
  end if;
  insert into public.garden_helps (owner, helper, slot, planted_at) values (p_owner, auth.uid(), p_slot, g.planted_at);
  update public.garden_plots set waters = waters + 1 where user_id = p_owner and slot = p_slot;
  if reward > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), reward, 'garden_help', p_owner::text); end if;
  return json_build_object('reward', reward, 'wallet', public.wallet_balance(auth.uid()), 'water_left', public.garden_water_left(auth.uid()));
end $$;

create or replace function public.garden_harvest(p_slot int)
returns json language plpgsql security definer set search_path = public as $$
declare g public.garden_plots; c record; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into g from public.garden_plots where user_id = auth.uid() and slot = p_slot for update;
  if g.crop is null then raise exception '這塊地沒有種東西'; end if;
  select * into c from public.garden_crop(g.crop);
  if now() < g.planted_at + make_interval(hours => c.hours) then raise exception '還沒成熟喔'; end if;
  amt := round(c.coins * (1 + 0.15 * least(g.waters, 3)));
  update public.garden_plots set crop = null, planted_at = null, waters = 0 where user_id = auth.uid() and slot = p_slot;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'harvest', g.crop);
  return json_build_object('amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.garden_info(uuid) from public, anon;
grant execute on function public.garden_info(uuid) to authenticated;
revoke all on function public.garden_plant(integer, text) from public, anon;
grant execute on function public.garden_plant(integer, text) to authenticated;
revoke all on function public.garden_water(uuid, integer) from public, anon;
grant execute on function public.garden_water(uuid, integer) to authenticated;
revoke all on function public.garden_harvest(integer) from public, anon;
grant execute on function public.garden_harvest(integer) to authenticated;
revoke all on function public.garden_water_left(uuid) from public, anon;

-- =====================================================================
-- 魔法花園：偷菜與稻草人（2026-10-08 第二次更新；整份重跑即可）
-- 別人的作物成熟 30 分鐘後可以偷：每次偷走收成的 10%（至少 2 金幣），每株最多被偷 3 次，
-- 同一株一個人只能偷一次，每人每天最多偷 5 次。
-- 稻草人：30 金幣守 24 小時，小偷有 40% 會被抓到，被抓到要賠主人 5 金幣。
-- =====================================================================
alter table public.garden_plots add column if not exists stolen int not null default 0;

create table if not exists public.garden_steals (
  id bigint generated always as identity primary key,
  owner uuid not null references public.profiles on delete cascade,
  thief uuid not null references public.profiles on delete cascade,
  slot int not null,
  planted_at timestamptz not null,
  crop text,
  amount int not null,
  caught boolean not null default false,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now(),
  unique (owner, slot, planted_at, thief)
);
create index if not exists garden_steals_owner on public.garden_steals (owner, created_at desc);
create index if not exists garden_steals_thief_day on public.garden_steals (thief, day);
alter table public.garden_steals enable row level security;

create table if not exists public.garden_scarecrows (
  user_id uuid primary key references public.profiles on delete cascade,
  until timestamptz not null
);
alter table public.garden_scarecrows enable row level security;

create or replace function public.garden_info(p_user uuid default null)
returns json language plpgsql stable security definer set search_path = public as $$
declare u uuid := coalesce(p_user, auth.uid());
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  return json_build_object(
    'is_me', u = auth.uid(),
    'name', (select name from public.profiles where id = u),
    'scarecrow_until', (select until from public.garden_scarecrows where user_id = u and until > now()),
    'plots', coalesce((select json_agg(json_build_object('slot', g.slot, 'crop', g.crop, 'planted_at', g.planted_at, 'waters', g.waters, 'stolen', g.stolen,
        'watered_by_me', exists (select 1 from public.garden_helps h where h.owner = u and h.slot = g.slot and h.planted_at = g.planted_at and h.helper = auth.uid()),
        'stolen_by_me', exists (select 1 from public.garden_steals t where t.owner = u and t.slot = g.slot and t.planted_at = g.planted_at and t.thief = auth.uid()))
        order by g.slot) from public.garden_plots g where g.user_id = u and g.crop is not null), '[]'::json),
    'water_left', case when u = auth.uid() then public.garden_water_left(u) end,
    'helps_today', (select count(*) from public.garden_helps where helper = auth.uid() and owner <> auth.uid() and day = public.taipei_today()),
    'steals_today', (select count(*) from public.garden_steals where thief = auth.uid() and day = public.taipei_today()),
    'helpers', case when u = auth.uid() then coalesce((select json_agg(x order by x.at desc) from (
        select p.name, 'help' as kind, h.created_at as at, (select crop from public.garden_plots g where g.user_id = u and g.slot = h.slot) as crop, 0 as amount, false as caught
        from public.garden_helps h join public.profiles p on p.id = h.helper
        where h.owner = u and h.helper <> u and h.created_at > now() - interval '3 days'
        union all
        select p.name, 'steal', t.created_at, t.crop, t.amount, t.caught
        from public.garden_steals t join public.profiles p on p.id = t.thief
        where t.owner = u and t.created_at > now() - interval '3 days'
        order by 3 desc limit 15) x), '[]'::json) end);
end $$;

create or replace function public.garden_steal(p_owner uuid, p_slot int)
returns json language plpgsql security definer set search_path = public as $$
declare g public.garden_plots; c record; amt int; n int; guard boolean;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_owner = auth.uid() then raise exception '不能偷自己的菜'; end if;
  perform pg_advisory_xact_lock(hashtext(p_owner::text));
  select * into g from public.garden_plots where user_id = p_owner and slot = p_slot for update;
  if g.crop is null then raise exception '這塊地沒有東西可以偷'; end if;
  select * into c from public.garden_crop(g.crop);
  if now() < g.planted_at + make_interval(hours => c.hours) + interval '30 minutes' then raise exception '成熟 30 分鐘後才能偷，給主人一點時間收成'; end if;
  if g.stolen >= 3 then raise exception '這株已經被偷 3 次了，留一點給主人吧'; end if;
  if exists (select 1 from public.garden_steals where owner = p_owner and slot = p_slot and planted_at = g.planted_at and thief = auth.uid()) then
    raise exception '這株你已經偷過了'; end if;
  select count(*) into n from public.garden_steals where thief = auth.uid() and day = public.taipei_today();
  if n >= 5 then raise exception '今天已經偷 5 次了，明天再來'; end if;
  guard := exists (select 1 from public.garden_scarecrows where user_id = p_owner and until > now());
  if guard and random() < 0.4 then
    insert into public.garden_steals (owner, thief, slot, planted_at, crop, amount, caught) values (p_owner, auth.uid(), p_slot, g.planted_at, g.crop, 5, true);
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -5, 'steal_caught', p_owner::text);
    insert into public.coin_tx (user_id, amount, kind, ref) values (p_owner, 5, 'scarecrow', auth.uid()::text);
    return json_build_object('caught', true, 'amount', 5, 'wallet', public.wallet_balance(auth.uid()));
  end if;
  amt := greatest(2, round(c.coins * (1 + 0.15 * least(g.waters, 3)) * 0.1));
  insert into public.garden_steals (owner, thief, slot, planted_at, crop, amount) values (p_owner, auth.uid(), p_slot, g.planted_at, g.crop, amt);
  update public.garden_plots set stolen = stolen + 1 where user_id = p_owner and slot = p_slot;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'steal', p_owner::text);
  return json_build_object('caught', false, 'amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.garden_scarecrow()
returns json language plpgsql security definer set search_path = public as $$
declare u timestamptz;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if public.wallet_balance(auth.uid()) < 30 then raise exception '金幣不夠（稻草人要 30 金幣）'; end if;
  insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), -30, 'scarecrow_buy');
  insert into public.garden_scarecrows (user_id, until) values (auth.uid(), now() + interval '24 hours')
    on conflict (user_id) do update set until = greatest(public.garden_scarecrows.until, now()) + interval '24 hours'
    returning until into u;
  return json_build_object('until', u, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 收成：扣掉被偷走的部分（每次 10%）
create or replace function public.garden_harvest(p_slot int)
returns json language plpgsql security definer set search_path = public as $$
declare g public.garden_plots; c record; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into g from public.garden_plots where user_id = auth.uid() and slot = p_slot for update;
  if g.crop is null then raise exception '這塊地沒有種東西'; end if;
  select * into c from public.garden_crop(g.crop);
  if now() < g.planted_at + make_interval(hours => c.hours) then raise exception '還沒成熟喔'; end if;
  amt := round(c.coins * (1 + 0.15 * least(g.waters, 3)) * (1 - 0.1 * least(g.stolen, 3)));
  update public.garden_plots set crop = null, planted_at = null, waters = 0, stolen = 0 where user_id = auth.uid() and slot = p_slot;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'harvest', g.crop);
  return json_build_object('amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 種新的作物時，被偷次數歸零
create or replace function public.garden_plant(p_slot int, p_crop text)
returns json language plpgsql security definer set search_path = public as $$
declare c record;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_slot not between 0 and 5 then raise exception '沒有這塊地'; end if;
  select * into c from public.garden_crop(p_crop);
  if c.hours is null then raise exception '沒有這種種子'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.garden_plots where user_id = auth.uid() and slot = p_slot and crop is not null) then raise exception '這塊地已經種了'; end if;
  if public.wallet_balance(auth.uid()) < c.seed then raise exception '金幣不夠買種子'; end if;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), -c.seed, 'seed', p_crop);
  insert into public.garden_plots (user_id, slot, crop, planted_at, waters, stolen) values (auth.uid(), p_slot, p_crop, now(), 0, 0)
    on conflict (user_id, slot) do update set crop = excluded.crop, planted_at = excluded.planted_at, waters = 0, stolen = 0;
  return json_build_object('wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.garden_steal(uuid, integer) from public, anon;
grant execute on function public.garden_steal(uuid, integer) to authenticated;
revoke all on function public.garden_scarecrow() from public, anon;
grant execute on function public.garden_scarecrow() to authenticated;

-- =====================================================================
-- 花園倉庫、交換所、自己下廚（2026-10-08 第四次更新；整份重跑即可）
-- 收成可以「賣掉換金幣」或「收進倉庫」：小麥 4、胡蘿蔔／番茄 3、南瓜／向日葵／星星果 2 個，澆滿 3 次多 1 個，被偷 2 次以上少 1 個。
-- 倉庫的作物可以到交換所換花園限定配件，或到餐廳自己下廚（每天最多 3 道，第一道也算當天吃飯）。
-- =====================================================================
create table if not exists public.garden_items (
  user_id uuid not null references public.profiles on delete cascade,
  item text not null,
  qty int not null default 0 check (qty >= 0),
  primary key (user_id, item)
);
alter table public.garden_items enable row level security;
drop policy if exists "看自己的倉庫" on public.garden_items;
create policy "看自己的倉庫" on public.garden_items for select to authenticated using (user_id = auth.uid());

create table if not exists public.cook_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  dish text not null,
  water int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists cook_log_user_day on public.cook_log (user_id, day);
alter table public.cook_log enable row level security;
drop policy if exists "看自己的料理" on public.cook_log;
create policy "看自己的料理" on public.cook_log for select to authenticated using (user_id = auth.uid());

create or replace function public.garden_units(p text)
returns int language sql immutable as $$
  select case p when 'wheat' then 4 when 'carrot' then 3 when 'tomato' then 3 else 2 end;
$$;

-- 用掉倉庫的作物（不夠就報錯）
create or replace function public.use_items(p_user uuid, p_need jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare k text; v int; have int;
begin
  for k, v in select key, value::int from jsonb_each_text(p_need) loop
    select qty into have from public.garden_items where user_id = p_user and item = k for update;
    if coalesce(have, 0) < v then raise exception '材料不夠'; end if;
    update public.garden_items set qty = qty - v where user_id = p_user and item = k;
  end loop;
end $$;

-- 魔法水：再加上今天下廚得到的水
create or replace function public.garden_water_left(p uuid)
returns int language sql stable security definer set search_path = public as $$
  select greatest(0, 1
    + case when exists (select 1 from public.answers where user_id = p and day = public.taipei_today()) then 2 else 0 end
    + least(3, (select count(*) from public.focus_sessions where user_id = p and day = public.taipei_today() and minutes >= 25))::int
    + coalesce((select sum(water) from public.cook_log where user_id = p and day = public.taipei_today()), 0)::int
    - (select count(*) from public.garden_helps where helper = p and owner = p and day = public.taipei_today())::int);
$$;

-- 收成：p_keep = true 收進倉庫，否則賣掉換金幣
drop function if exists public.garden_harvest(integer);
create or replace function public.garden_harvest(p_slot int, p_keep boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare g public.garden_plots; c record; amt int; n int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into g from public.garden_plots where user_id = auth.uid() and slot = p_slot for update;
  if g.crop is null then raise exception '這塊地沒有種東西'; end if;
  select * into c from public.garden_crop(g.crop);
  if now() < g.planted_at + make_interval(hours => c.hours) then raise exception '還沒成熟喔'; end if;
  update public.garden_plots set crop = null, planted_at = null, waters = 0, stolen = 0 where user_id = auth.uid() and slot = p_slot;
  if coalesce(p_keep, false) then
    n := greatest(1, public.garden_units(g.crop) + case when g.waters >= 3 then 1 else 0 end - case when g.stolen >= 2 then 1 else 0 end);
    insert into public.garden_items (user_id, item, qty) values (auth.uid(), g.crop, n)
      on conflict (user_id, item) do update set qty = public.garden_items.qty + n;
    return json_build_object('kept', n, 'crop', g.crop, 'wallet', public.wallet_balance(auth.uid()));
  end if;
  amt := round(c.coins * (1 + 0.15 * least(g.waters, 3)) * (1 - 0.1 * least(g.stolen, 3)));
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'harvest', g.crop);
  return json_build_object('amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 交換所：作物換花園限定配件
create or replace function public.farm_exchange(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare need jsonb;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  need := case p_item
    when 'hat_straw' then '{"wheat":8}' when 'acc_carrot' then '{"carrot":5}' when 'top_apron' then '{"tomato":5}'
    when 'hat_pumpkinhelm' then '{"pumpkin":4}' when 'acc_sunflower' then '{"sunflower":3}' when 'acc_starcape' then '{"starfruit":3}' end;
  if need is null then raise exception '交換所沒有這個'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.purchases where user_id = auth.uid() and item_id = p_item) then raise exception '你已經有了'; end if;
  perform public.use_items(auth.uid(), need);
  insert into public.purchases (user_id, item_id, price) values (auth.uid(), p_item, 0);
  return json_build_object('ok', true);
end $$;

-- 自己下廚：每天最多 3 道；第一道也算當天吃飯
create or replace function public.cook(p_dish text)
returns json language plpgsql security definer set search_path = public as $$
declare need jsonb; coins int := 0; water int := 0; ticket int := 0; n int; meal boolean := false;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select r.need::jsonb, r.c, r.w, r.t into need, coins, water, ticket from (values
    ('d_bread',  '{"wheat":2}',               0, 1, 0),
    ('d_soup',   '{"carrot":1,"tomato":1}',  45, 0, 0),
    ('d_pasta',  '{"wheat":1,"tomato":2}',   20, 2, 0),
    ('d_pie',    '{"pumpkin":1,"wheat":1}',  80, 0, 0),
    ('d_salad',  '{"sunflower":1,"carrot":1}', 140, 0, 0),
    ('d_sundae', '{"starfruit":1,"wheat":1}', 100, 0, 1)
  ) r(id, need, c, w, t) where r.id = p_dish;
  if need is null then raise exception '沒有這道料理'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select count(*) into n from public.cook_log where user_id = auth.uid() and day = public.taipei_today();
  if n >= 3 then raise exception '今天已經煮 3 道了，明天再來'; end if;
  perform public.use_items(auth.uid(), need);
  insert into public.cook_log (user_id, dish, water) values (auth.uid(), p_dish, water);
  if coins > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), coins, 'dish', p_dish); end if;
  if ticket > 0 then
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), ticket)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + ticket;
  end if;
  if not exists (select 1 from public.meals where user_id = auth.uid() and day = public.taipei_today()) then
    insert into public.meals (user_id, food) values (auth.uid(), p_dish); meal := true;
  end if;
  return json_build_object('coins', coins, 'water', water, 'ticket', ticket, 'meal', meal, 'cooked_today', n + 1,
    'wallet', public.wallet_balance(auth.uid()));
end $$;

-- 花園資訊：自己的話多回傳倉庫
create or replace function public.my_items()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'items', coalesce((select json_object_agg(item, qty) from public.garden_items where user_id = auth.uid() and qty > 0), '{}'::json),
    'cooked_today', (select count(*) from public.cook_log where user_id = auth.uid() and day = public.taipei_today()));
$$;

revoke all on function public.use_items(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.garden_harvest(integer, boolean) from public, anon;
grant execute on function public.garden_harvest(integer, boolean) to authenticated;
revoke all on function public.farm_exchange(text) from public, anon;
grant execute on function public.farm_exchange(text) to authenticated;
revoke all on function public.cook(text) from public, anon;
grant execute on function public.cook(text) to authenticated;
revoke all on function public.my_items() from public, anon;
grant execute on function public.my_items() to authenticated;

-- =====================================================================
-- 好友與私訊直接開放（2026-10-08 第五次更新；整份重跑即可）
-- 不用再連續打卡 7 天；國小（kid）一樣不開放私訊。
-- =====================================================================
create or replace function public.dm_ok(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = p and tier <> 'kid');
$$;

-- =====================================================================
-- 好友全面開放＋友情好感度（2026-10-08 第六次更新；整份重跑即可）
-- 好友：不用連續打卡；國中、高中可以互加；國小只能加國小（國小之間也能私訊）。
-- 好感度：私訊（每人每天第一則 +1）、送禮 +3、幫忙澆水 +1（每天最多 2）、偷好友的菜 −2；
--         每對好友每天最多加 6 點。升級時雙方都拿獎勵：好朋友 10 點 +20、麻吉 30 點 +50、
--         摯友 60 點 +100＋友情手環、靈魂伴侶 100 點 +200＋愛心翅膀。
-- =====================================================================
create or replace function public.dm_ok(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = p);
$$;

-- 國小只能加國小；國中、高中可以互加
drop policy if exists "送出好友邀請" on public.friendships;
create policy "送出好友邀請" on public.friendships for insert to authenticated
  with check (
    requester = auth.uid() and status = 'pending'
    and public.dm_ok(auth.uid()) and public.dm_ok(addressee)
    and ((select tier from public.profiles where id = auth.uid()) = 'kid') = ((select tier from public.profiles where id = addressee) = 'kid')
    and not public.is_blocked_between(auth.uid(), addressee)
    and not exists (select 1 from public.friendships f where f.requester = addressee and f.addressee = auth.uid()));

insert into public.shop_items (id, slot, price, bundle) values
  ('acc_friendband', 'acc', 9999, 'friend'), ('acc_heartwings', 'acc', 9999, 'friend')
  on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

create table if not exists public.friend_points (
  a uuid not null references public.profiles on delete cascade,
  b uuid not null references public.profiles on delete cascade,
  points int not null default 0,
  level int not null default 1,
  primary key (a, b),
  check (a < b)
);
alter table public.friend_points enable row level security;
drop policy if exists "看自己的好感度" on public.friend_points;
create policy "看自己的好感度" on public.friend_points for select to authenticated using (a = auth.uid() or b = auth.uid());

create table if not exists public.friend_point_log (
  id bigint generated always as identity primary key,
  a uuid not null, b uuid not null, actor uuid not null,
  kind text not null, amount int not null,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now()
);
create index if not exists friend_point_log_pair_day on public.friend_point_log (a, b, day);
alter table public.friend_point_log enable row level security;

create or replace function public.friend_level(pts int)
returns int language sql immutable as $$
  select case when pts >= 100 then 5 when pts >= 60 then 4 when pts >= 30 then 3 when pts >= 10 then 2 else 1 end;
$$;

-- 加減好感度（觸發器呼叫）
create or replace function public.bump_affinity(x uuid, y uuid, p_kind text, p_amt int, p_actor uuid)
returns void language plpgsql security definer set search_path = public as $$
declare pa uuid := least(x, y); pb uuid := greatest(x, y); got int; n int; amt int := p_amt; oldlv int; newlv int; pts int; lv int;
begin
  if x = y or not public.are_friends(x, y) then return; end if;
  perform pg_advisory_xact_lock(hashtext(pa::text || pb::text));
  if amt > 0 then
    select count(*) into n from public.friend_point_log where a = pa and b = pb and day = public.taipei_today() and actor = p_actor and kind = p_kind;
    if p_kind in ('msg', 'gift') and n >= 1 then return; end if;
    if p_kind = 'water' and n >= 2 then return; end if;
    select coalesce(sum(amount), 0) into got from public.friend_point_log where a = pa and b = pb and day = public.taipei_today() and amount > 0;
    amt := least(amt, 6 - got);
    if amt <= 0 then return; end if;
  end if;
  insert into public.friend_point_log (a, b, actor, kind, amount) values (pa, pb, p_actor, p_kind, amt);
  insert into public.friend_points (a, b, points) values (pa, pb, 0) on conflict (a, b) do nothing;
  select level into oldlv from public.friend_points where a = pa and b = pb for update;
  update public.friend_points set points = greatest(0, points + amt) where a = pa and b = pb returning points into pts;
  newlv := public.friend_level(pts);
  -- 只在第一次升到某一級時發獎勵（等級不會往下掉）
  if newlv > oldlv then
    for lv in oldlv + 1 .. newlv loop
      insert into public.coin_tx (user_id, amount, kind, ref) values
        (pa, (array[0, 20, 50, 100, 200])[lv], 'friend_lv', pb::text), (pb, (array[0, 20, 50, 100, 200])[lv], 'friend_lv', pa::text);
      if lv = 4 then
        insert into public.purchases (user_id, item_id, price) select u, 'acc_friendband', 0 from unnest(array[pa, pb]) u
          where not exists (select 1 from public.purchases where user_id = u and item_id = 'acc_friendband');
      elsif lv = 5 then
        insert into public.purchases (user_id, item_id, price) select u, 'acc_heartwings', 0 from unnest(array[pa, pb]) u
          where not exists (select 1 from public.purchases where user_id = u and item_id = 'acc_heartwings');
      end if;
    end loop;
    update public.friend_points set level = newlv where a = pa and b = pb;
  end if;
end $$;
revoke all on function public.bump_affinity(uuid, uuid, text, int, uuid) from public, anon, authenticated;

create or replace function public.trg_aff_msg() returns trigger language plpgsql security definer set search_path = public as $$
begin perform public.bump_affinity(new.sender, new.recipient, 'msg', 1, new.sender); return new; end $$;
drop trigger if exists aff_msg on public.messages;
create trigger aff_msg after insert on public.messages for each row execute function public.trg_aff_msg();

create or replace function public.trg_aff_gift() returns trigger language plpgsql security definer set search_path = public as $$
begin perform public.bump_affinity(new.sender, new.recipient, 'gift', 3, new.sender); return new; end $$;
drop trigger if exists aff_gift on public.gifts;
create trigger aff_gift after insert on public.gifts for each row execute function public.trg_aff_gift();

create or replace function public.trg_aff_water() returns trigger language plpgsql security definer set search_path = public as $$
begin if new.helper <> new.owner then perform public.bump_affinity(new.helper, new.owner, 'water', 1, new.helper); end if; return new; end $$;
drop trigger if exists aff_water on public.garden_helps;
create trigger aff_water after insert on public.garden_helps for each row execute function public.trg_aff_water();

create or replace function public.trg_aff_steal() returns trigger language plpgsql security definer set search_path = public as $$
begin if not new.caught then perform public.bump_affinity(new.thief, new.owner, 'steal', -2, new.thief); end if; return new; end $$;
drop trigger if exists aff_steal on public.garden_steals;
create trigger aff_steal after insert on public.garden_steals for each row execute function public.trg_aff_steal();

-- 我和每位好友的好感度
create or replace function public.my_affinity()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('uid', case when a = auth.uid() then b else a end, 'points', points, 'level', level,
    'today', coalesce((select sum(amount) from public.friend_point_log l where l.a = f.a and l.b = f.b and l.day = public.taipei_today() and amount > 0), 0))), '[]'::json)
  from public.friend_points f where a = auth.uid() or b = auth.uid();
$$;
revoke all on function public.my_affinity() from public, anon;
grant execute on function public.my_affinity() to authenticated;

-- =====================================================================
-- 專注紀錄防重複（2026-10-10 更新；整份重跑即可）
-- 每次專注有自己的編號 client_id；存不上會自動重試，有編號就不會重複算兩次。
-- =====================================================================
alter table public.focus_sessions add column if not exists client_id text;
create unique index if not exists focus_sessions_client_id on public.focus_sessions (client_id);

-- =====================================================================
-- 老師補登專注時間（2026-10-10 第二次更新；整份重跑即可）
-- 老師可以幫自己看得到的學生補登最近 30 天內的專注時間（一次 1～120 分鐘），每筆都留紀錄。
-- 補登的時間會照一般專注計算：金幣（每天上限照舊）、連續打卡、排行、讀書會任務都會算進去。
-- =====================================================================
create table if not exists public.teacher_focus_adds (
  id bigint generated always as identity primary key,
  teacher uuid not null references auth.users on delete cascade,
  student uuid not null references public.profiles on delete cascade,
  day date not null,
  minutes int not null,
  note text,
  created_at timestamptz not null default now()
);
create index if not exists teacher_focus_adds_student on public.teacher_focus_adds (student, created_at desc);
alter table public.teacher_focus_adds enable row level security;

create or replace function public.teacher_add_focus(p_student uuid, p_day date, p_minutes int, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare cls text;
begin
  if not public.is_teacher() then raise exception '只有老師可以補登'; end if;
  select class_code into cls from public.profiles where id = p_student;
  if not found then raise exception '找不到這位學生'; end if;
  if not (public.teacher_can_see(cls) or exists (select 1 from public.teachers t where t.user_id = auth.uid() and t.classes is null)) then
    raise exception '你沒有這位學生的權限'; end if;
  if p_minutes is null or p_minutes not between 1 and 120 then raise exception '一次可以補登 1 到 120 分鐘'; end if;
  if p_day is null or p_day > public.taipei_today() or p_day < public.taipei_today() - 30 then raise exception '只能補登最近 30 天內的日期'; end if;
  insert into public.focus_sessions (user_id, day, minutes, client_id)
    values (p_student, p_day, p_minutes, 'teacher-' || gen_random_uuid()::text);
  insert into public.teacher_focus_adds (teacher, student, day, minutes, note)
    values (auth.uid(), p_student, p_day, p_minutes, nullif(trim(coalesce(p_note, '')), ''));
  return json_build_object('ok', true);
end $$;

create or replace function public.teacher_focus_adds_for(p_student uuid)
returns table (day date, minutes int, note text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select day, minutes, note, created_at from public.teacher_focus_adds
  where student = p_student and public.is_teacher()
  order by created_at desc limit 10;
$$;

revoke all on function public.teacher_add_focus(uuid, date, integer, text) from public, anon;
grant execute on function public.teacher_add_focus(uuid, date, integer, text) to authenticated;
revoke all on function public.teacher_focus_adds_for(uuid) from public, anon;
grant execute on function public.teacher_focus_adds_for(uuid) to authenticated;

-- =====================================================================
-- 段考週 ×3、盲盒秋季新品（2026-10-12 更新；整份重跑即可）
-- =====================================================================
-- 段考週：10/12～10/18 答題、專注、任務金幣 ×3，盲盒券掉落一樣 40%
insert into public.app_events (name, start_day, end_day, mult, drop_rate)
  values ('段考週加成', '2026-10-12', '2026-10-18', 3, 0.4)
  on conflict (name, start_day) do update set end_day = excluded.end_day, mult = excluded.mult, drop_rate = excluded.drop_rate;


-- =====================================================================
-- 老師頒獎（2026-10-16 更新；整份重跑即可）
-- 老師可以頒獎給自己看得到的學生（例如「段考考王」），一次送 1～5000 金幣，學生下次打開會看到慶祝畫面。
-- =====================================================================
create table if not exists public.teacher_awards (
  id bigint generated always as identity primary key,
  teacher uuid not null references auth.users on delete cascade,
  student uuid not null references public.profiles on delete cascade,
  title text not null check (char_length(title) between 1 and 20),
  coins int not null check (coins between 0 and 5000),
  note text check (char_length(note) <= 60),
  seen boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists teacher_awards_student on public.teacher_awards (student, created_at desc);
alter table public.teacher_awards enable row level security;
drop policy if exists "看自己的獎" on public.teacher_awards;
create policy "看自己的獎" on public.teacher_awards for select to authenticated using (student = auth.uid());

create or replace function public.teacher_award(p_student uuid, p_title text, p_coins int, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare cls text;
begin
  if not public.is_teacher() then raise exception '只有老師可以頒獎'; end if;
  select class_code into cls from public.profiles where id = p_student;
  if not found then raise exception '找不到這位學生'; end if;
  if not (public.teacher_can_see(cls) or exists (select 1 from public.teachers t where t.user_id = auth.uid() and t.classes is null)) then
    raise exception '你沒有這位學生的權限'; end if;
  if coalesce(trim(p_title), '') = '' then raise exception '要寫獎項名稱'; end if;
  if p_coins is null or p_coins not between 0 and 5000 then raise exception '金幣要在 0 到 5000 之間'; end if;
  insert into public.teacher_awards (teacher, student, title, coins, note)
    values (auth.uid(), p_student, left(trim(p_title), 20), p_coins, left(nullif(trim(coalesce(p_note, '')), ''), 60));
  if p_coins > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (p_student, p_coins, 'award', left(trim(p_title), 20)); end if;
  return json_build_object('ok', true);
end $$;

-- 學生：我的獎（含還沒看過的）
create or replace function public.my_awards()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', a.id, 'title', a.title, 'coins', a.coins, 'note', a.note, 'seen', a.seen,
    'created_at', a.created_at, 'teacher', public.teacher_label(a.teacher)) order by a.created_at desc), '[]'::json)
  from public.teacher_awards a where a.student = auth.uid();
$$;
create or replace function public.awards_seen()
returns void language sql security definer set search_path = public as $$
  update public.teacher_awards set seen = true where student = auth.uid() and not seen;
$$;

revoke all on function public.teacher_award(uuid, text, integer, text) from public, anon;
grant execute on function public.teacher_award(uuid, text, integer, text) to authenticated;
revoke all on function public.my_awards() from public, anon;
grant execute on function public.my_awards() to authenticated;
revoke all on function public.awards_seen() from public, anon;
grant execute on function public.awards_seen() to authenticated;


-- =====================================================================
-- 專注時數明細、補登改成小時、全班補登（2026-10-17 更新；整份重跑即可）
-- 「本週」都是最近 7 天：上週讀的時間會滑出本週，但沒有不見。這裡讓老師看到每位學生的累計總時數和每天明細。
-- 補登：一次最多 60 小時，資料庫會自動拆成每筆 2 小時存（每天的專注金幣上限照舊）。
-- =====================================================================
-- 每位學生：累計總分鐘、最近 7 天、最近 14 天每天的分鐘
create or replace function public.teacher_focus_totals(p_class text)
returns table (user_id uuid, total_minutes int, week_minutes int, days json)
language sql stable security definer set search_path = public as $$
  select p.id,
    coalesce((select sum(f.minutes) from public.focus_sessions f where f.user_id = p.id), 0)::int,
    coalesce((select sum(f.minutes) from public.focus_sessions f where f.user_id = p.id and f.day > public.taipei_today() - 7), 0)::int,
    coalesce((select json_object_agg(d.day, d.m) from (select f.day, sum(f.minutes)::int as m from public.focus_sessions f
      where f.user_id = p.id and f.day > public.taipei_today() - 14 group by f.day) d), '{}'::json)
  from public.profiles p
  where public.is_teacher() and coalesce(p.class_code, '') = coalesce(p_class, '')
    and (public.teacher_can_see(p.class_code)
      or exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null));
$$;

-- 學生自己的累計總分鐘
create or replace function public.my_focus_total()
returns int language sql stable security definer set search_path = public as $$
  select coalesce(sum(minutes), 0)::int from public.focus_sessions where user_id = auth.uid();
$$;

-- 補登：一次 1～3600 分鐘（60 小時），拆成每筆最多 120 分鐘
drop function if exists public.teacher_add_focus(uuid, date, integer, text);
create or replace function public.teacher_add_focus(p_student uuid, p_day date, p_minutes int, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare cls text; left_m int := p_minutes; chunk int;
begin
  if not public.is_teacher() then raise exception '只有老師可以補登'; end if;
  select class_code into cls from public.profiles where id = p_student;
  if not found then raise exception '找不到這位學生'; end if;
  if not (public.teacher_can_see(cls) or exists (select 1 from public.teachers t where t.user_id = auth.uid() and t.classes is null)) then
    raise exception '你沒有這位學生的權限'; end if;
  if p_minutes is null or p_minutes not between 1 and 3600 then raise exception '一次可以補登 1 分鐘到 60 小時'; end if;
  if p_day is null or p_day > public.taipei_today() or p_day < public.taipei_today() - 30 then raise exception '只能補登最近 30 天內的日期'; end if;
  while left_m > 0 loop
    chunk := least(left_m, 120);
    insert into public.focus_sessions (user_id, day, minutes, client_id) values (p_student, p_day, chunk, 'teacher-' || gen_random_uuid()::text);
    left_m := left_m - chunk;
  end loop;
  insert into public.teacher_focus_adds (teacher, student, day, minutes, note)
    values (auth.uid(), p_student, p_day, p_minutes, nullif(trim(coalesce(p_note, '')), ''));
  return json_build_object('ok', true);
end $$;

-- 全班補登：班上每位學生都補一樣的時數
create or replace function public.teacher_add_focus_class(p_class text, p_day date, p_minutes int, p_note text)
returns json language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  if not public.is_teacher() then raise exception '只有老師可以補登'; end if;
  for r in select p.id from public.profiles p
    where coalesce(p.class_code, '') = coalesce(p_class, '') and p.id not in (select user_id from public.teachers)
  loop
    perform public.teacher_add_focus(r.id, p_day, p_minutes, p_note);
    n := n + 1;
  end loop;
  return json_build_object('count', n);
end $$;

revoke all on function public.teacher_focus_totals(text) from public, anon;
grant execute on function public.teacher_focus_totals(text) to authenticated;
revoke all on function public.my_focus_total() from public, anon;
grant execute on function public.my_focus_total() to authenticated;
revoke all on function public.teacher_add_focus(uuid, date, integer, text) from public, anon;
grant execute on function public.teacher_add_focus(uuid, date, integer, text) to authenticated;
revoke all on function public.teacher_add_focus_class(text, date, integer, text) from public, anon;
grant execute on function public.teacher_add_focus_class(text, date, integer, text) to authenticated;

-- =====================================================================
-- 學生自己刪除帳號（2026-10-20 更新；整份重跑即可）
-- App Store 和 Google Play 都規定 app 裡要能自己刪除帳號。
-- 刪除後：角色、作答、專注、單字卡、房間、花園、好友、私訊、留言、金幣紀錄全部一起刪掉，無法復原。
-- =====================================================================
create or replace function public.delete_my_account(p_confirm text)
returns void language plpgsql security definer set search_path = public, auth as $$
declare u uuid := auth.uid();
begin
  if u is null then raise exception '請先登入'; end if;
  if coalesce(p_confirm, '') <> '刪除' then raise exception '請輸入「刪除」確認'; end if;
  -- 沒有外鍵連到帳號的紀錄先手動清掉
  delete from public.friend_point_log where a = u or b = u or actor = u;
  delete from public.friend_points where a = u or b = u;
  -- 刪掉登入帳號；角色和所有學習紀錄會跟著一起刪除（on delete cascade）
  delete from auth.users where id = u;
end $$;
revoke all on function public.delete_my_account(text) from public, anon;
grant execute on function public.delete_my_account(text) to authenticated;

-- =====================================================================
-- 上架建議箱（2026-10-20 第二次更新；整份重跑即可）
-- 學生寫建議（每天最多 3 則）；老師看建議、給 100～1000 金幣或只說謝謝、可以回覆；學生下次打開會收到通知。
-- =====================================================================
create table if not exists public.suggestions (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  category text not null check (category in ('feature', 'question', 'bug', 'other')),
  body text not null check (char_length(body) between 5 and 300),
  status text not null default 'new' check (status in ('new', 'rewarded', 'thanked')),
  reward int not null default 0,
  reply text check (char_length(reply) <= 100),
  notified boolean not null default false,
  created_at timestamptz not null default now(),
  handled_at timestamptz
);
create index if not exists suggestions_user on public.suggestions (user_id, created_at desc);
create index if not exists suggestions_status on public.suggestions (status, created_at desc);
alter table public.suggestions enable row level security;
drop policy if exists "看自己的建議" on public.suggestions;
create policy "看自己的建議" on public.suggestions for select to authenticated using (user_id = auth.uid());

create or replace function public.submit_suggestion(p_category text, p_body text)
returns json language plpgsql security definer set search_path = public as $$
declare b text := trim(coalesce(p_body, ''));
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  if char_length(b) < 5 then raise exception '建議至少寫 5 個字'; end if;
  if char_length(b) > 300 then raise exception '建議最多 300 字'; end if;
  if p_category not in ('feature', 'question', 'bug', 'other') then raise exception '類型不對'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if (select count(*) from public.suggestions where user_id = auth.uid() and created_at > now() - interval '1 day') >= 3 then
    raise exception '今天已經寫 3 則了，明天再來'; end if;
  insert into public.suggestions (user_id, category, body) values (auth.uid(), p_category, b);
  return json_build_object('ok', true);
end $$;

create or replace function public.my_suggestions()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', id, 'category', category, 'body', body, 'status', status, 'reward', reward,
    'reply', reply, 'notified', notified, 'created_at', created_at) order by created_at desc), '[]'::json)
  from public.suggestions where user_id = auth.uid();
$$;
create or replace function public.suggestions_seen()
returns void language sql security definer set search_path = public as $$
  update public.suggestions set notified = true where user_id = auth.uid() and status <> 'new' and not notified;
$$;

-- 老師：看建議（還沒處理的排前面）
create or replace function public.teacher_suggestions()
returns table (id bigint, name text, tier text, class_code text, category text, body text, status text, reward int, reply text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select s.id, p.name, p.tier, p.class_code, s.category, s.body, s.status, s.reward, s.reply, s.created_at
  from public.suggestions s join public.profiles p on p.id = s.user_id
  where public.is_teacher() and (public.teacher_can_see(p.class_code)
    or exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null))
  order by (s.status = 'new') desc, s.created_at desc limit 200;
$$;

-- 老師：給獎勵（0 = 只說謝謝；100～1000 金幣），每則只能處理一次
create or replace function public.teacher_reward_suggestion(p_id bigint, p_coins int, p_reply text)
returns json language plpgsql security definer set search_path = public as $$
declare sg public.suggestions; cls text;
begin
  if not public.is_teacher() then raise exception '只有老師可以處理建議'; end if;
  select * into sg from public.suggestions where id = p_id for update;
  if not found then raise exception '找不到這則建議'; end if;
  select class_code into cls from public.profiles where id = sg.user_id;
  if not (public.teacher_can_see(cls) or exists (select 1 from public.teachers x where x.user_id = auth.uid() and x.classes is null)) then
    raise exception '你沒有這位學生的權限'; end if;
  if sg.status <> 'new' then raise exception '這則已經處理過了'; end if;
  if p_coins is null or not (p_coins = 0 or p_coins between 100 and 1000) then raise exception '金幣要是 0（只說謝謝）或 100～1000'; end if;
  update public.suggestions set status = case when p_coins > 0 then 'rewarded' else 'thanked' end, reward = p_coins,
    reply = left(nullif(trim(coalesce(p_reply, '')), ''), 100), handled_at = now(), notified = false where id = p_id;
  if p_coins > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (sg.user_id, p_coins, 'suggestion', p_id::text); end if;
  return json_build_object('ok', true);
end $$;

revoke all on function public.submit_suggestion(text, text) from public, anon;
grant execute on function public.submit_suggestion(text, text) to authenticated;
revoke all on function public.my_suggestions() from public, anon;
grant execute on function public.my_suggestions() to authenticated;
revoke all on function public.suggestions_seen() from public, anon;
grant execute on function public.suggestions_seen() to authenticated;
revoke all on function public.teacher_suggestions() from public, anon;
grant execute on function public.teacher_suggestions() to authenticated;
revoke all on function public.teacher_reward_suggestion(bigint, integer, text) from public, anon;
grant execute on function public.teacher_reward_suggestion(bigint, integer, text) to authenticated;

-- =====================================================================
-- 新手任務（2026-10-20 第三次更新；整份重跑即可）
-- 給 10/20 以後加入的新同學：吃第一餐、答第一題、專注一次、種第一顆菜、買第一件東西，每個 +30 金幣；
-- 全部完成再 +100 金幣和 2 張盲盒券。由資料庫確認真的做到了才發。
-- =====================================================================
create table if not exists public.newbie_claims (
  user_id uuid not null references public.profiles on delete cascade,
  step text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, step)
);
alter table public.newbie_claims enable row level security;
drop policy if exists "看自己的新手任務" on public.newbie_claims;
create policy "看自己的新手任務" on public.newbie_claims for select to authenticated using (user_id = auth.uid());

create or replace function public.newbie_done(u uuid, p_step text)
returns boolean language sql stable security definer set search_path = public as $$
  select case p_step
    when 'meal' then exists (select 1 from public.meals where user_id = u)
    when 'answer' then exists (select 1 from public.answers where user_id = u)
    when 'focus' then exists (select 1 from public.focus_sessions where user_id = u)
    when 'plant' then exists (select 1 from public.garden_plots where user_id = u)
    when 'buy' then exists (select 1 from public.purchases where user_id = u and price > 0)
    when 'all' then (select count(*) from public.newbie_claims where user_id = u and step in ('meal', 'answer', 'focus', 'plant', 'buy')) = 5
    else false end;
$$;

create or replace function public.newbie_status()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'eligible', coalesce((select created_at >= '2026-10-20' from public.profiles where id = auth.uid()), false),
    'done', (select json_object_agg(s, public.newbie_done(auth.uid(), s)) from unnest(array['meal','answer','focus','plant','buy','all']) s),
    'claimed', coalesce((select json_agg(step) from public.newbie_claims where user_id = auth.uid()), '[]'::json));
$$;

create or replace function public.claim_newbie(p_step text)
returns json language plpgsql security definer set search_path = public as $$
declare amt int; tk int := 0;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not coalesce((select created_at >= '2026-10-20' from public.profiles where id = auth.uid()), false) then
    raise exception '新手任務只給新加入的同學'; end if;
  if p_step not in ('meal', 'answer', 'focus', 'plant', 'buy', 'all') then raise exception '沒有這個任務'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.newbie_claims where user_id = auth.uid() and step = p_step) then raise exception '已經領過了'; end if;
  if not public.newbie_done(auth.uid(), p_step) then raise exception '還沒完成這個任務'; end if;
  amt := case when p_step = 'all' then 100 else 30 end;
  insert into public.newbie_claims (user_id, step) values (auth.uid(), p_step);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'newbie', p_step);
  if p_step = 'all' then
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 2)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 2;
    select tickets into tk from public.gacha_state where user_id = auth.uid();
  end if;
  return json_build_object('coins', amt, 'tickets', tk, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.newbie_status() from public, anon;
grant execute on function public.newbie_status() to authenticated;
revoke all on function public.claim_newbie(text) from public, anon;
grant execute on function public.claim_newbie(text) to authenticated;

-- =====================================================================
-- 湖邊釣單字＋大頭菜市場（2026-10-20 第四次更新；整份重跑即可）
-- 釣魚：拋竿（資料庫決定是哪種魚）→ 答對單字題才釣得上來（答案由資料庫對 question_keys 判斷）。
--       有的魚只在早上／白天／傍晚／晚上出現，楓葉魚只在 10～11 月。每天前 15 隻有金幣。
--       圖鑑收集 5 種 +50、10 種 +150、全部 14 種送「釣魚帽」。
-- 市場：作物收購價每天中午和半夜各變一次，原價的 0.6～2 倍。
-- ※ 國小的答案也要加進 question_keys：請另外再跑一次最新的 supabase/question_keys.sql。
-- =====================================================================
create table if not exists public.fish_casts (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  species text not null,
  used boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists fish_casts_user on public.fish_casts (user_id, created_at desc);
alter table public.fish_casts enable row level security;

create table if not exists public.fish_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  species text not null,
  coins int not null default 0,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now()
);
create index if not exists fish_log_user on public.fish_log (user_id, day);
alter table public.fish_log enable row level security;
drop policy if exists "看自己的魚" on public.fish_log;
create policy "看自己的魚" on public.fish_log for select to authenticated using (user_id = auth.uid());

create table if not exists public.fish_bonus (
  user_id uuid not null references public.profiles on delete cascade,
  level int not null,
  primary key (user_id, level)
);
alter table public.fish_bonus enable row level security;

insert into public.shop_items (id, slot, price, bundle) values ('hat_fisher', 'hat', 9999, 'fish')
  on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

-- 魚的資料：id、稀有度、出現時段（any／morning 5–11／day 11–17／evening 17–21／night 21–5／autumn 10～11 月）
create or replace function public.fish_table()
returns table (id text, rarity text, slot text)
language sql immutable as $$
  select * from (values
    ('crucian','N','any'), ('goldfish','N','any'), ('loach','N','day'),
    ('carp','R','any'), ('puffer','R','evening'), ('salmon','R','morning'), ('jelly','R','night'),
    ('koi','SR','day'), ('octopus','SR','evening'), ('tuna','SR','morning'), ('maple','SR','autumn'),
    ('shark','SSR','evening'), ('moonfish','SSR','night'), ('starfish','SSR','any')
  ) v(id, rarity, slot);
$$;

create or replace function public.fish_cast()
returns json language plpgsql security definer set search_path = public as $$
declare h int := extract(hour from now() at time zone 'Asia/Taipei'); m int := extract(month from public.taipei_today());
  slotnow text; r float; rar text; sp text; cid bigint;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  if (select count(*) from public.fish_casts where user_id = auth.uid() and created_at > now() - interval '3 seconds') > 0 then
    raise exception '慢一點，魚會被嚇跑'; end if;
  slotnow := case when h between 5 and 10 then 'morning' when h between 11 and 16 then 'day' when h between 17 and 20 then 'evening' else 'night' end;
  r := random();
  rar := case when r < 0.03 then 'SSR' when r < 0.15 then 'SR' when r < 0.45 then 'R' else 'N' end;
  select f.id into sp from public.fish_table() f
    where f.rarity = rar and (f.slot = 'any' or f.slot = slotnow or (f.slot = 'autumn' and m in (10, 11)))
    order by random() limit 1;
  if sp is null then select f.id into sp from public.fish_table() f where f.rarity = 'N' and f.slot = 'any' order by random() limit 1; end if;
  insert into public.fish_casts (user_id, species) values (auth.uid(), sp) returning id into cid;
  return json_build_object('cast', cid, 'species', sp);
end $$;

create or replace function public.fish_reel(p_cast bigint, p_qid text, p_choice int)
returns json language plpgsql security definer set search_path = public as $$
declare c public.fish_casts; ok boolean; rar text; amt int := 0; n int; kinds int; bonus int := 0; lv int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into c from public.fish_casts where id = p_cast and user_id = auth.uid() for update;
  if not found or c.used then raise exception '這次釣魚已經結束了'; end if;
  if c.created_at < now() - interval '3 minutes' then raise exception '魚等太久跑掉了'; end if;
  update public.fish_casts set used = true where id = p_cast;
  ok := exists (select 1 from public.question_keys where qid = p_qid and a = p_choice);
  if not ok then return json_build_object('caught', false); end if;
  select f.rarity into rar from public.fish_table() f where f.id = c.species;
  select count(*) into n from public.fish_log where user_id = auth.uid() and day = public.taipei_today();
  if n < 15 then amt := case rar when 'N' then 3 when 'R' then 6 when 'SR' then 15 else 40 end; end if;
  insert into public.fish_log (user_id, species, coins) values (auth.uid(), c.species, amt);
  if amt > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'fish', c.species); end if;
  -- 圖鑑獎勵：5 種 +50、10 種 +150、14 種送釣魚帽
  select count(distinct species) into kinds from public.fish_log where user_id = auth.uid();
  foreach lv in array array[5, 10, 14] loop
    if kinds >= lv and not exists (select 1 from public.fish_bonus where user_id = auth.uid() and level = lv) then
      insert into public.fish_bonus (user_id, level) values (auth.uid(), lv);
      if lv = 14 then
        insert into public.purchases (user_id, item_id, price) select auth.uid(), 'hat_fisher', 0
          where not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'hat_fisher');
      else
        bonus := bonus + case lv when 5 then 50 else 150 end;
        insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), case lv when 5 then 50 else 150 end, 'fish_dex', lv::text);
      end if;
    end if;
  end loop;
  return json_build_object('caught', true, 'species', c.species, 'coins', amt, 'bonus', bonus, 'kinds', kinds,
    'hat', kinds >= 14, 'today', n + 1, 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.my_fish()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'counts', coalesce((select json_object_agg(species, c) from (select species, count(*) c from public.fish_log where user_id = auth.uid() group by species) x), '{}'::json),
    'today', (select count(*) from public.fish_log where user_id = auth.uid() and day = public.taipei_today()));
$$;

-- ---------- 大頭菜市場 ----------
create or replace function public.market_base(p text)
returns int language sql immutable as $$
  select case p when 'wheat' then 4 when 'carrot' then 12 when 'tomato' then 19 when 'pumpkin' then 50 when 'sunflower' then 85 when 'starfruit' then 140 end;
$$;
-- 倍率：每種作物、每天、上午／下午各一個，0.60～2.00
create or replace function public.market_mult(p text, d date, half int)
returns numeric language sql immutable as $$
  select round(0.6 + (abs(hashtext(p || d::text || half::text)::bigint) % 141) / 100.0, 2);
$$;
create or replace function public.market_now()
returns table (d date, half int) language sql stable as $$
  select public.taipei_today(), case when extract(hour from now() at time zone 'Asia/Taipei') < 12 then 0 else 1 end;
$$;
create or replace function public.market_prices()
returns json language sql stable security definer set search_path = public as $$
  with n as (select * from public.market_now()),
  crops as (select unnest(array['wheat','carrot','tomato','pumpkin','sunflower','starfruit']) c)
  select json_build_object('day', n.d, 'half', n.half, 'prices', json_agg(json_build_object(
    'crop', crops.c, 'base', public.market_base(crops.c),
    'mult', public.market_mult(crops.c, n.d, n.half),
    'prev', case when n.half = 1 then public.market_mult(crops.c, n.d, 0) else public.market_mult(crops.c, n.d - 1, 1) end,
    'price', round(public.market_base(crops.c) * public.market_mult(crops.c, n.d, n.half)))))
  from n, crops group by n.d, n.half;
$$;
create or replace function public.market_sell(p_crop text, p_qty int)
returns json language plpgsql security definer set search_path = public as $$
declare n record; each_price int; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if public.market_base(p_crop) is null then raise exception '市場不收這個'; end if;
  if p_qty is null or p_qty < 1 or p_qty > 999 then raise exception '數量不對'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into n from public.market_now();
  each_price := round(public.market_base(p_crop) * public.market_mult(p_crop, n.d, n.half));
  perform public.use_items(auth.uid(), jsonb_build_object(p_crop, p_qty));
  amt := each_price * p_qty;
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'market', p_crop);
  return json_build_object('amount', amt, 'each', each_price, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.fish_cast() from public, anon;
grant execute on function public.fish_cast() to authenticated;
revoke all on function public.fish_reel(bigint, text, integer) from public, anon;
grant execute on function public.fish_reel(bigint, text, integer) to authenticated;
revoke all on function public.my_fish() from public, anon;
grant execute on function public.my_fish() to authenticated;
revoke all on function public.market_prices() from public, anon;
grant execute on function public.market_prices() to authenticated;
revoke all on function public.market_sell(text, integer) from public, anon;
grant execute on function public.market_sell(text, integer) to authenticated;

-- =====================================================================
-- 每日特別訪客、成就、房間評分（2026-10-21 更新；整份重跑即可）
-- =====================================================================

-- ---------- 每日特別訪客：owl 貓頭鷹博士（3 題，每題 +10）、merchant 旅行商人（高價收購作物）、cat 幸運貓（每天抽一次）----------
create table if not exists public.visitor_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  kind text not null,
  ref text,
  amount int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists visitor_log_user_day on public.visitor_log (user_id, day);
alter table public.visitor_log enable row level security;

create or replace function public.visitor_kind(d date)
returns text language sql immutable as $$
  select (array['owl', 'merchant', 'cat'])[(1 + (abs(hashtext('visitor' || d::text)::bigint) % 3))::int];
$$;
-- 旅行商人今天要的作物、數量、每個價格（市場原價的 2.2 倍）
create or replace function public.visitor_wants(d date, out crop text, out qty int, out each_price int)
language sql immutable as $$
  select c, (1 + (abs(hashtext('want' || d::text)::bigint) % 3))::int, round(public.market_base(c) * 2.2)::int
  from (select (array['wheat','carrot','tomato','pumpkin','sunflower','starfruit'])[(1 + (abs(hashtext('crop' || d::text)::bigint) % 6))::int] c) x;
$$;

create or replace function public.visitor_today()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('kind', public.visitor_kind(public.taipei_today()),
    'wants', (select json_build_object('crop', w.crop, 'qty', w.qty, 'each', w.each_price) from public.visitor_wants(public.taipei_today()) w),
    'done', coalesce((select json_agg(json_build_object('kind', kind, 'ref', ref, 'amount', amount)) from public.visitor_log
      where user_id = auth.uid() and day = public.taipei_today()), '[]'::json));
$$;

create or replace function public.visitor_owl(p_qid text, p_choice int)
returns json language plpgsql security definer set search_path = public as $$
declare n int; ok boolean;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if public.visitor_kind(public.taipei_today()) <> 'owl' then raise exception '貓頭鷹博士今天不在'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select count(*) into n from public.visitor_log where user_id = auth.uid() and day = public.taipei_today() and kind = 'owl';
  if n >= 3 then raise exception '今天的 3 題已經答完了'; end if;
  ok := exists (select 1 from public.question_keys where qid = p_qid and a = p_choice);
  insert into public.visitor_log (user_id, kind, ref, amount) values (auth.uid(), 'owl', p_qid, case when ok then 10 else 0 end);
  if ok then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), 10, 'visitor', 'owl'); end if;
  return json_build_object('correct', ok, 'left', 2 - n, 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.visitor_trade()
returns json language plpgsql security definer set search_path = public as $$
declare w record; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if public.visitor_kind(public.taipei_today()) <> 'merchant' then raise exception '旅行商人今天不在'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.visitor_log where user_id = auth.uid() and day = public.taipei_today() and kind = 'merchant') then
    raise exception '今天已經賣給商人了'; end if;
  select * into w from public.visitor_wants(public.taipei_today());
  perform public.use_items(auth.uid(), jsonb_build_object(w.crop, w.qty));
  amt := w.qty * w.each_price;
  insert into public.visitor_log (user_id, kind, ref, amount) values (auth.uid(), 'merchant', w.crop, amt);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'visitor', 'merchant');
  return json_build_object('amount', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.visitor_cat()
returns json language plpgsql security definer set search_path = public as $$
declare r float; amt int := 0; tk int := 0;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if public.visitor_kind(public.taipei_today()) <> 'cat' then raise exception '幸運貓今天不在'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.visitor_log where user_id = auth.uid() and day = public.taipei_today() and kind = 'cat') then
    raise exception '今天已經抽過了，明天再來'; end if;
  r := random();
  if r < 0.15 then
    tk := 1;
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 1)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 1;
  else
    amt := case when r < 0.25 then 100 when r < 0.5 then 50 when r < 0.75 then 30 else 10 end;
    insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'visitor', 'cat');
  end if;
  insert into public.visitor_log (user_id, kind, ref, amount) values (auth.uid(), 'cat', case when tk > 0 then 'ticket' else 'coins' end, amt);
  return json_build_object('coins', amt, 'ticket', tk, 'wallet', public.wallet_balance(auth.uid()),
    'tickets', (select tickets from public.gacha_state where user_id = auth.uid()));
end $$;

-- ---------- 成就：15 種、每種 3 級（20／60／150 金幣）----------
create table if not exists public.achievement_claims (
  user_id uuid not null references public.profiles on delete cascade,
  metric text not null,
  tier int not null,
  created_at timestamptz not null default now(),
  primary key (user_id, metric, tier)
);
alter table public.achievement_claims enable row level security;
drop policy if exists "看自己的成就" on public.achievement_claims;
create policy "看自己的成就" on public.achievement_claims for select to authenticated using (user_id = auth.uid());

create or replace function public.achievement_metrics(u uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'answers', (select count(*) from public.answers where user_id = u),
    'correct', (select count(*) from public.answers where user_id = u and correct),
    'focus_hours', (select (coalesce(sum(minutes), 0) / 60)::int from public.focus_sessions where user_id = u),
    'streak', public.best_streak(u),
    'cards', (select count(*) from public.cards where user_id = u),
    'buys', (select count(*) from public.purchases where user_id = u and price > 0),
    'harvests', (select count(*) from public.coin_tx where user_id = u and kind in ('harvest', 'market')),
    'fish', (select count(*) from public.fish_log where user_id = u),
    'fish_kinds', (select count(distinct species) from public.fish_log where user_id = u),
    'friends', (select count(*) from public.friendships where status = 'accepted' and (requester = u or addressee = u)),
    'gifts', (select count(*) from public.gifts where sender = u),
    'waters', (select count(*) from public.garden_helps where helper = u and owner <> u),
    'dishes', (select count(*) from public.cook_log where user_id = u),
    'games', (select count(*) from public.coin_tx where user_id = u and kind like 'game:%'),
    'login', (select coalesce(max(streak), 0) from public.login_claims where user_id = u));
$$;
create or replace function public.achievement_tiers(p text)
returns int[] language sql immutable as $$
  select case p
    when 'answers' then array[10,50,200] when 'correct' then array[10,50,200] when 'focus_hours' then array[5,30,100]
    when 'streak' then array[3,7,30] when 'cards' then array[20,100,300] when 'buys' then array[5,20,50]
    when 'harvests' then array[5,30,100] when 'fish' then array[10,50,200] when 'fish_kinds' then array[5,10,14]
    when 'friends' then array[1,5,10] when 'gifts' then array[1,10,30] when 'waters' then array[5,30,100]
    when 'dishes' then array[3,20,60] when 'games' then array[10,50,200] when 'login' then array[7,30,100] end;
$$;
create or replace function public.my_achievements()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('metrics', public.achievement_metrics(auth.uid()),
    'claimed', coalesce((select json_agg(metric || ':' || tier) from public.achievement_claims where user_id = auth.uid()), '[]'::json));
$$;
create or replace function public.claim_achievement(p_metric text, p_tier int)
returns json language plpgsql security definer set search_path = public as $$
declare t int[] := public.achievement_tiers(p_metric); v int; amt int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if t is null or p_tier not between 1 and 3 then raise exception '沒有這個成就'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.achievement_claims where user_id = auth.uid() and metric = p_metric and tier = p_tier) then raise exception '已經領過了'; end if;
  v := (public.achievement_metrics(auth.uid()) ->> p_metric)::int;
  if v < t[p_tier] then raise exception '還沒達成'; end if;
  amt := (array[20, 60, 150])[p_tier];
  insert into public.achievement_claims (user_id, metric, tier) values (auth.uid(), p_metric, p_tier);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'achievement', p_metric || ':' || p_tier);
  return json_build_object('coins', amt, 'wallet', public.wallet_balance(auth.uid()));
end $$;

-- ---------- 房間評分：依家具稀有度和成套主題算分，每週領一次 ----------
create table if not exists public.room_claims (
  user_id uuid not null references public.profiles on delete cascade,
  week date not null,
  stars int not null,
  primary key (user_id, week)
);
alter table public.room_claims enable row level security;

create or replace function public.room_score(u uuid)
returns int language sql stable security definer set search_path = public as $$
  with items as (
    select s.* from public.looks l, jsonb_each_text(l.room) kv
    join public.shop_items s on s.id = kv.value
    where l.user_id = u and kv.key in ('wall','floor','window','poster','bed','desk','chair','lamp','plant','rug','pet')),
  pts as (
    select sum(case
      when gacha = 'SSR' then 300 when gacha = 'SR' then 150 when gacha = 'R' then 80 when gacha = 'N' then 40
      when bundle is not null or unlock_cards is not null then 120
      when price > 0 then least(300, price / 2) else 0 end) as p,
      count(*) filter (where price > 0 or gacha is not null or bundle is not null or unlock_cards is not null) as filled,
      count(*) filter (where avail_from = '10-01') as halloween,
      count(*) filter (where avail_from = '12-01') as xmas
    from items)
  select (coalesce(p, 0) + case when filled >= 11 then 200 else 0 end
    + case when halloween >= 3 then 200 else 0 end + case when xmas >= 3 then 200 else 0 end)::int from pts;
$$;
create or replace function public.room_stars(score int)
returns int language sql immutable as $$
  select case when score >= 1500 then 5 when score >= 1000 then 4 when score >= 600 then 3 when score >= 300 then 2 when score >= 100 then 1 else 0 end;
$$;
create or replace function public.room_rating(p_user uuid default null)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('score', public.room_score(coalesce(p_user, auth.uid())), 'stars', public.room_stars(public.room_score(coalesce(p_user, auth.uid()))),
    'claimed', exists (select 1 from public.room_claims where user_id = auth.uid() and week = date_trunc('week', public.taipei_today())::date));
$$;
create or replace function public.claim_room_rating()
returns json language plpgsql security definer set search_path = public as $$
declare st int := public.room_stars(public.room_score(auth.uid())); w date := date_trunc('week', public.taipei_today())::date; amt int; tk int := 0;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if st < 1 then raise exception '房間還要再布置一下，至少要 1 顆星（100 分）'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if exists (select 1 from public.room_claims where user_id = auth.uid() and week = w) then raise exception '這週已經領過了，下週一再來'; end if;
  amt := (array[20, 50, 100, 200, 300])[st];
  insert into public.room_claims (user_id, week, stars) values (auth.uid(), w, st);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'room_rating', st::text);
  if st = 5 then
    tk := 1;
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 1)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 1;
  end if;
  return json_build_object('stars', st, 'coins', amt, 'ticket', tk, 'wallet', public.wallet_balance(auth.uid()));
end $$;

do $$ declare f text; begin
  foreach f in array array['visitor_today()','visitor_owl(text,integer)','visitor_trade()','visitor_cat()','my_achievements()',
    'claim_achievement(text,integer)','room_rating(uuid)','claim_room_rating()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.achievement_metrics(uuid) from public, anon, authenticated;
revoke all on function public.room_score(uuid) from public, anon, authenticated;

-- =====================================================================
-- 揮手打招呼、讀書小桌（2026-10-23；整份重跑即可）
-- 揮手：好友之間每天第一次揮手 +1 好感度（揮手本身走即時連線，不存資料庫）。
-- 讀書小桌：同一桌的人專注時間重疊 10 分鐘以上，雙方各 +20 金幣（每人每天最多 3 次），是好友再 +1 好感度。
--   後完成的人送出時，資料庫會找同桌的人剛存的專注紀錄比對時間，一次發給兩邊，先完成的人也拿得到。
-- =====================================================================

-- 加減好感度（觸發器呼叫）
create or replace function public.bump_affinity(x uuid, y uuid, p_kind text, p_amt int, p_actor uuid)
returns void language plpgsql security definer set search_path = public as $$
declare pa uuid := least(x, y); pb uuid := greatest(x, y); got int; n int; amt int := p_amt; oldlv int; newlv int; pts int; lv int;
begin
  if x = y or not public.are_friends(x, y) then return; end if;
  perform pg_advisory_xact_lock(hashtext(pa::text || pb::text));
  if amt > 0 then
    select count(*) into n from public.friend_point_log where a = pa and b = pb and day = public.taipei_today() and actor = p_actor and kind = p_kind;
    if p_kind in ('msg', 'gift', 'wave', 'table') and n >= 1 then return; end if;
    if p_kind = 'water' and n >= 2 then return; end if;
    select coalesce(sum(amount), 0) into got from public.friend_point_log where a = pa and b = pb and day = public.taipei_today() and amount > 0;
    amt := least(amt, 6 - got);
    if amt <= 0 then return; end if;
  end if;
  insert into public.friend_point_log (a, b, actor, kind, amount) values (pa, pb, p_actor, p_kind, amt);
  insert into public.friend_points (a, b, points) values (pa, pb, 0) on conflict (a, b) do nothing;
  select level into oldlv from public.friend_points where a = pa and b = pb for update;
  update public.friend_points set points = greatest(0, points + amt) where a = pa and b = pb returning points into pts;
  newlv := public.friend_level(pts);
  -- 只在第一次升到某一級時發獎勵（等級不會往下掉）
  if newlv > oldlv then
    for lv in oldlv + 1 .. newlv loop
      insert into public.coin_tx (user_id, amount, kind, ref) values
        (pa, (array[0, 20, 50, 100, 200])[lv], 'friend_lv', pb::text), (pb, (array[0, 20, 50, 100, 200])[lv], 'friend_lv', pa::text);
      if lv = 4 then
        insert into public.purchases (user_id, item_id, price) select u, 'acc_friendband', 0 from unnest(array[pa, pb]) u
          where not exists (select 1 from public.purchases where user_id = u and item_id = 'acc_friendband');
      elsif lv = 5 then
        insert into public.purchases (user_id, item_id, price) select u, 'acc_heartwings', 0 from unnest(array[pa, pb]) u
          where not exists (select 1 from public.purchases where user_id = u and item_id = 'acc_heartwings');
      end if;
    end loop;
    update public.friend_points set level = newlv where a = pa and b = pb;
  end if;
end $$;
revoke all on function public.bump_affinity(uuid, uuid, text, int, uuid) from public, anon, authenticated;

create or replace function public.wave_friend(p_to uuid)
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_to is null or p_to = auth.uid() then return json_build_object('ok', false); end if;
  if public.are_friends(auth.uid(), p_to) then
    perform public.bump_affinity(auth.uid(), p_to, 'wave', 1, auth.uid());
  end if;
  return json_build_object('ok', true);
end $$;
revoke all on function public.wave_friend(uuid) from public, anon;
grant execute on function public.wave_friend(uuid) to authenticated;

create table if not exists public.table_bonus (
  client_id text primary key,
  user_id uuid not null references public.profiles on delete cascade,
  day date not null default public.taipei_today(),
  created_at timestamptz not null default now()
);
create index if not exists table_bonus_user_day on public.table_bonus (user_id, day);
alter table public.table_bonus enable row level security;
drop policy if exists "看自己的小桌獎勵" on public.table_bonus;
create policy "看自己的小桌獎勵" on public.table_bonus for select to authenticated using (user_id = auth.uid());

-- 發一次小桌獎勵（同一次專注只發一次、每人每天最多 3 次）；有發回傳 true
create or replace function public.give_table_bonus(p_user uuid, p_cid text)
returns boolean language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_cid is null then return false; end if;
  perform pg_advisory_xact_lock(hashtext('table' || p_user::text));
  select count(*)::int into n from public.table_bonus where user_id = p_user and day = public.taipei_today();
  if n >= 3 then return false; end if;
  insert into public.table_bonus (client_id, user_id) values (p_cid, p_user) on conflict do nothing;
  if not found then return false; end if;
  insert into public.coin_tx (user_id, amount, kind, ref) values (p_user, 20, 'table', p_cid);
  return true;
end $$;
revoke all on function public.give_table_bonus(uuid, text) from public, anon, authenticated;

create or replace function public.claim_table_bonus(p_sid text, p_mates uuid[])
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); s record; m record; b1 timestamptz; got boolean := false; names text[] := '{}';
begin
  if me is null then return json_build_object('got', 0); end if;
  select * into s from public.focus_sessions where client_id = p_sid and user_id = me;
  if not found or s.minutes < 15 then return json_build_object('got', 0, 'wallet', public.wallet_balance(me)); end if;
  b1 := s.created_at - make_interval(mins => s.minutes);
  for m in
    select f.user_id, f.client_id, f.created_at, f.minutes, p.name from public.focus_sessions f join public.profiles p on p.id = f.user_id
    where f.user_id = any(p_mates[1:3]) and f.user_id <> me and f.day >= s.day - 1 and f.minutes >= 15
      and f.created_at > b1 and f.created_at - make_interval(mins => f.minutes) < s.created_at
      and least(s.created_at, f.created_at) - greatest(b1, f.created_at - make_interval(mins => f.minutes)) >= interval '10 minutes'
  loop
    if public.give_table_bonus(me, s.client_id) then got := true; end if;
    perform public.give_table_bonus(m.user_id, m.client_id);
    perform public.bump_affinity(me, m.user_id, 'table', 1, me);
    names := names || m.name;
  end loop;
  return json_build_object('got', case when got then 20 else 0 end, 'mates', to_json(names), 'wallet', public.wallet_balance(me));
end $$;
revoke all on function public.claim_table_bonus(text, uuid[]) from public, anon;
grant execute on function public.claim_table_bonus(text, uuid[]) to authenticated;


-- =====================================================================
-- 聖誕降臨月曆（2026-11-09；整份重跑即可）
-- 12/1～12/25 每天可以開當天那一格：資料庫出一題聖誕單字（照學生等級），答對才打開。
--   答錯會告訴你正確答案，可以再要一題，直到答對為止（每 2 秒最多出一題）。
-- 獎勵：平常 20 金幣、5／10／15／20 號 50 金幣、24／25 號 100 金幣。
--   今年開滿 10 格送「雪人」寵物、開滿 20 格送「金色聖誕帽」（只能從月曆拿，不能買）。
-- 錯過的日子不能補開，所以 25 格裡開到 20 格就夠了。
-- =====================================================================

create table if not exists public.advent_opens (
  user_id uuid not null references public.profiles on delete cascade,
  yr int not null,
  day int not null,
  coins int not null default 0,
  created_at timestamptz not null default now(),
  primary key (user_id, yr, day)
);
alter table public.advent_opens enable row level security;
drop policy if exists "看自己開過的月曆" on public.advent_opens;
create policy "看自己開過的月曆" on public.advent_opens for select to authenticated using (user_id = auth.uid());

-- 出過的題目（只給資料庫函式用，學生看不到答案）
create table if not exists public.advent_asks (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  right_text text not null,
  ans int not null,
  used boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.advent_asks enable row level security;

insert into public.shop_items (id, slot, price, avail_from, avail_until, bundle) values
  ('pet_snowman', 'pet', 9999, '12-01', '12-31', 'advent'),
  ('hat_goldsanta', 'hat', 9999, '12-01', '12-31', 'advent')
on conflict (id) do update set slot = excluded.slot, price = excluded.price, avail_from = excluded.avail_from,
  avail_until = excluded.avail_until, bundle = excluded.bundle;

-- 聖誕單字：1 國小、2 國中、3 高中（網頁的 XMAS_WORDS 要跟這裡一樣）
create or replace function public.xmas_words()
returns table (en text, zh text, lv int)
language sql immutable as $$
  values
  ('snow','雪',1),('tree','樹',1),('star','星星',1),('gift','禮物',1),('bell','鈴鐺',1),('sock','襪子',1),('cake','蛋糕',1),('cold','冷的',1),
  ('red','紅色的',1),('green','綠色的',1),('hat','帽子',1),('card','卡片',1),('candle','蠟燭',1),('cookie','餅乾',1),('snowman','雪人',1),('happy','快樂的',1),
  ('reindeer','麋鹿',2),('chimney','煙囪',2),('sleigh','雪橇',2),('ornament','裝飾品',2),('stocking','聖誕襪',2),('wrap','包裝',2),('celebrate','慶祝',2),('holiday','假期',2),
  ('jingle','叮噹聲',2),('carol','聖誕頌歌',2),('snowflake','雪花',2),('mitten','連指手套',2),('scarf','圍巾',2),('fireplace','壁爐',2),('wish','願望',2),('angel','天使',2),
  ('wreath','花圈',3),('mistletoe','槲寄生',3),('festive','節日氣氛的',3),('gingerbread','薑餅',3),('tradition','傳統',3),('generous','慷慨的',3),('eve','前夕',3),('merry','歡樂的',3),
  ('frost','霜',3),('blizzard','暴風雪',3),('cozy','溫暖舒適的',3),('gratitude','感激',3),('tinsel','金蔥彩條',3),('evergreen','常青樹',3),('festival','節慶',3),('chestnut','栗子',3)
$$;

-- 今天是月曆的第幾格（12/1～12/25 以外是 null）
create or replace function public.advent_day()
returns int language sql stable as $$
  select case when extract(month from public.taipei_today()) = 12 and extract(day from public.taipei_today()) <= 25
    then extract(day from public.taipei_today())::int end;
$$;

create or replace function public.advent_state()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'today', public.advent_day(),
    'opened', coalesce((select json_object_agg(day, coins) from public.advent_opens
      where user_id = auth.uid() and yr = extract(year from public.taipei_today())::int), '{}'::json));
$$;

create or replace function public.advent_ask()
returns json language plpgsql security definer set search_path = public as $$
declare d int := public.advent_day(); y int := extract(year from public.taipei_today())::int;
  t text; lvs int[]; w record; en_q boolean := random() < 0.5; rt text; opts text[]; aid bigint;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if d is null then raise exception '降臨月曆只在 12/1 到 12/25 開放'; end if;
  if exists (select 1 from public.advent_opens where user_id = auth.uid() and yr = y and day = d) then
    raise exception '今天這格已經打開了，明天再來！'; end if;
  if exists (select 1 from public.advent_asks where user_id = auth.uid() and created_at > now() - interval '2 seconds') then
    raise exception '慢一點，再試一次'; end if;
  select tier into t from public.profiles where id = auth.uid();
  if t is null then raise exception '請先建立角色'; end if;
  lvs := case t when 'kid' then array[1] when 'sage' then array[2, 3] else array[1, 2] end;
  select * into w from public.xmas_words() x where x.lv = any(lvs) order by random() limit 1;
  rt := case when en_q then w.zh else w.en end;
  select array_agg(o order by random()) into opts from (
    select rt as o
    union all
    select * from (select case when en_q then x.zh else x.en end from public.xmas_words() x
      where x.lv = any(lvs) and x.en <> w.en order by random() limit 3) z
  ) q;
  insert into public.advent_asks (user_id, right_text, ans) values (auth.uid(), rt, array_position(opts, rt) - 1) returning id into aid;
  return json_build_object('ask', aid, 'q', case when en_q then '「' || w.en || '」是什麼意思？' else '「' || w.zh || '」的英文是？' end,
    'options', to_json(opts));
end $$;

create or replace function public.advent_open(p_ask bigint, p_choice int)
returns json language plpgsql security definer set search_path = public as $$
declare d int := public.advent_day(); y int := extract(year from public.taipei_today())::int;
  a public.advent_asks; amt int; total int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into a from public.advent_asks where id = p_ask and user_id = auth.uid() for update;
  if not found or a.used then raise exception '這題已經答過了，再開一次'; end if;
  if a.created_at < now() - interval '5 minutes' then raise exception '想太久了，再開一次'; end if;
  update public.advent_asks set used = true where id = p_ask;
  if d is null then raise exception '降臨月曆只在 12/1 到 12/25 開放'; end if;
  if exists (select 1 from public.advent_opens where user_id = auth.uid() and yr = y and day = d) then
    raise exception '今天這格已經打開了，明天再來！'; end if;
  if p_choice is distinct from a.ans then return json_build_object('ok', false, 'right', a.right_text); end if;
  amt := case when d in (24, 25) then 100 when d % 5 = 0 then 50 else 20 end;
  insert into public.advent_opens (user_id, yr, day, coins) values (auth.uid(), y, d, amt);
  insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), amt, 'advent', y || '-' || d);
  select count(*) into total from public.advent_opens where user_id = auth.uid() and yr = y;
  if total >= 10 then
    insert into public.purchases (user_id, item_id, price) select auth.uid(), 'pet_snowman', 0
      where not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'pet_snowman');
  end if;
  if total >= 20 then
    insert into public.purchases (user_id, item_id, price) select auth.uid(), 'hat_goldsanta', 0
      where not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'hat_goldsanta');
  end if;
  return json_build_object('ok', true, 'right', a.right_text, 'day', d, 'coins', amt, 'total', total,
    'snowman', total = 10, 'gold', total = 20, 'wallet', public.wallet_balance(auth.uid()));
end $$;

revoke all on function public.advent_state() from public, anon;
revoke all on function public.advent_ask() from public, anon;
revoke all on function public.advent_open(bigint, int) from public, anon;
grant execute on function public.advent_state() to authenticated;
grant execute on function public.advent_ask() to authenticated;
grant execute on function public.advent_open(bigint, int) to authenticated;


-- =====================================================================
-- 派遣探險隊、NPC 謝禮（2026-11-17；整份重跑即可）
-- 探險隊：選城裡的 NPC 當隊員，出發前答 3 題補給問答（資料庫對答案），時間到回來領獎。
--   迷霧森林 1 小時（1 人）15～25 金幣、水晶洞穴 3 小時（2 人）40～60、暗影城堡 8 小時（3 人）90～130。
--   成功率 50% ＋ 每答對一題 10% ＋ 隊員等級 × 2%（最高 95%）；失敗只拿 3 成。
--   隊員每出隊 3 次升 1 級（最高 10 級）；小雪在隊上探險時間少 20%。最多同時 2 隊，每天探險金幣最多 200。
--   洞穴、城堡成功有 6% 掉「探險家帽」，城堡成功有 5% 掉「小火龍」寵物（只能從探險拿）。
-- NPC 謝禮：幫城裡的人做完當天的事，領 5 金幣（claim_game('npc')，每天最多 40）。
-- =====================================================================
create table if not exists public.expeditions (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade,
  area text not null,
  heroes text[] not null,
  correct int not null default 0,
  started_at timestamptz not null default now(),
  ends_at timestamptz not null,
  claimed boolean not null default false,
  result jsonb
);
create index if not exists expeditions_user on public.expeditions (user_id, claimed);
alter table public.expeditions enable row level security;
drop policy if exists "看自己的探險隊" on public.expeditions;
create policy "看自己的探險隊" on public.expeditions for select to authenticated using (user_id = auth.uid());

insert into public.shop_items (id, slot, price, bundle) values
  ('hat_explorer', 'hat', 9999, 'expedition'), ('pet_babydragon', 'pet', 9999, 'expedition')
on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

create or replace function public.exp_heroes()
returns text[] language sql immutable as $$
  select array['owl','keeper','libr','chef','gardener','fisher','knight','snow','merchant','banker','postman','clown','clerk','guildmaster']
$$;

create or replace function public.exp_level(u uuid, h text)
returns int language sql stable security definer set search_path = public as $$
  select least(10, 1 + (select count(*)::int from public.expeditions x where x.user_id = u and x.claimed and h = any(x.heroes)) / 3);
$$;

create or replace function public.start_expedition(p_area text, p_heroes text[], p_answers jsonb)
returns json language plpgsql security definer set search_path = public as $$
declare need int; hrs numeric; ok int; nid bigint; ends timestamptz;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  need := case p_area when 'forest' then 1 when 'cave' then 2 when 'castle' then 3 end;
  if need is null then raise exception '沒有這個地方'; end if;
  hrs := case p_area when 'forest' then 1 when 'cave' then 3 else 8 end;
  if coalesce(array_length(p_heroes, 1), 0) <> need or (select count(distinct h) from unnest(p_heroes) h) <> need
     or not (p_heroes <@ public.exp_heroes()) then raise exception '這個地方要 % 位不同的隊員', need; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if (select count(*) from public.expeditions where user_id = auth.uid() and not claimed) >= 2 then raise exception '最多同時派 2 支探險隊'; end if;
  if exists (select 1 from public.expeditions where user_id = auth.uid() and not claimed and heroes && p_heroes) then raise exception '有隊員還在探險中'; end if;
  with a as (select e from jsonb_array_elements(case when jsonb_typeof(p_answers) = 'array' then p_answers else '[]'::jsonb end) e limit 3)
  select count(distinct k.qid) into ok from a join public.question_keys k on k.qid = a.e->>'qid' and k.a = (a.e->>'choice')::int;
  ends := now() + make_interval(secs => (hrs * 3600 * case when 'snow' = any(p_heroes) then 0.8 else 1 end)::int);
  insert into public.expeditions (user_id, area, heroes, correct, ends_at) values (auth.uid(), p_area, p_heroes, ok, ends) returning id into nid;
  return json_build_object('id', nid, 'ends_at', ends, 'correct', ok);
end $$;

create or replace function public.claim_expedition(p_id bigint)
returns json language plpgsql security definer set search_path = public as $$
declare e public.expeditions; lv int; chance numeric; ok boolean; lo int; hi int; amt int; got int; r int; drp text;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select * into e from public.expeditions where id = p_id and user_id = auth.uid() for update;
  if not found or e.claimed then raise exception '這支探險隊已經領過了'; end if;
  if now() < e.ends_at then raise exception '探險隊還沒回來'; end if;
  select coalesce(sum(public.exp_level(auth.uid(), h)), 0) into lv from unnest(e.heroes) h;
  chance := least(0.95, 0.5 + 0.1 * e.correct + 0.02 * lv);
  ok := random() < chance;
  lo := case e.area when 'forest' then 15 when 'cave' then 40 else 90 end;
  hi := case e.area when 'forest' then 25 when 'cave' then 60 else 130 end;
  amt := lo + floor(random() * (hi - lo + 1))::int;
  if not ok then amt := ceil(amt * 0.3)::int; end if;
  select coalesce(sum(amount), 0) into got from public.coin_tx where user_id = auth.uid() and kind = 'expedition' and day = public.taipei_today();
  r := greatest(0, least(amt, 200 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind, ref) values (auth.uid(), r, 'expedition', e.area); end if;
  if ok and e.area <> 'forest' and random() < 0.06 and not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'hat_explorer') then
    drp := 'hat_explorer';
  elsif ok and e.area = 'castle' and random() < 0.05 and not exists (select 1 from public.purchases where user_id = auth.uid() and item_id = 'pet_babydragon') then
    drp := 'pet_babydragon';
  end if;
  if drp is not null then insert into public.purchases (user_id, item_id, price) values (auth.uid(), drp, 0); end if;
  update public.expeditions set claimed = true, result = json_build_object('ok', ok, 'coins', r, 'drop', drp)::jsonb where id = p_id;
  return json_build_object('ok', ok, 'coins', r, 'raw', amt, 'drop', drp, 'chance', round(chance * 100), 'wallet', public.wallet_balance(auth.uid()));
end $$;

create or replace function public.my_expeditions()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'active', coalesce((select json_agg(json_build_object('id', id, 'area', area, 'heroes', heroes, 'correct', correct, 'ends_at', ends_at) order by ends_at)
      from public.expeditions where user_id = auth.uid() and not claimed), '[]'::json),
    'levels', (select json_object_agg(h, public.exp_level(auth.uid(), h)) from unnest(public.exp_heroes()) h),
    'today', (select coalesce(sum(amount), 0) from public.coin_tx where user_id = auth.uid() and kind = 'expedition' and day = public.taipei_today()));
$$;

revoke all on function public.start_expedition(text, text[], jsonb) from public, anon;
revoke all on function public.claim_expedition(bigint) from public, anon;
revoke all on function public.my_expeditions() from public, anon;
grant execute on function public.start_expedition(text, text[], jsonb) to authenticated;
grant execute on function public.claim_expedition(bigint) to authenticated;
grant execute on function public.my_expeditions() to authenticated;

-- NPC 謝禮：claim_game 多收 'npc'（每次 5、每天 40）
create or replace function public.claim_game(p_game text, p_score int, p_level int default 1)
returns json language plpgsql security definer set search_path = public as $$
declare got int; r int; cap int; lv int := greatest(1, least(coalesce(p_level, 1), 4));
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if p_game not in ('match', 'speed', 'granny', 'tower', 'halloween', 'trick', 'words', 'adventure', 'hideseek', 'npc') then raise exception '沒有這個遊戲'; end if;
  if p_game in ('halloween', 'trick') and not (extract(month from public.taipei_today()) = 10
      or (extract(month from public.taipei_today()) = 11 and extract(day from public.taipei_today()) <= 7)) then
    raise exception '萬聖節活動結束了'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  select coalesce(sum(amount), 0) into got from public.coin_tx
    where user_id = auth.uid() and kind = 'game:' || p_game and day = public.taipei_today();
  cap := 15 + 3 * (lv - 1);
  if p_game in ('halloween', 'trick', 'adventure') then cap := 20; end if;
  if p_game = 'hideseek' then cap := 15; end if;
  if p_game = 'npc' then cap := 5; end if;
  r := greatest(0, least(coalesce(p_score, 0), cap, 40 - got));
  if r > 0 then insert into public.coin_tx (user_id, amount, kind) values (auth.uid(), r, 'game:' || p_game); end if;
  return json_build_object('reward', r, 'wallet', public.wallet_balance(auth.uid()));
end $$;
revoke all on function public.claim_game(text, integer, integer) from public, anon;
grant execute on function public.claim_game(text, integer, integer) to authenticated;



-- =====================================================================
-- 探險隊員存進資料庫（2026-11-18；整份重跑即可）
-- 以前「邀請加入探險隊」只記在學生自己的裝置，換手機要重收；現在存在資料庫，跨裝置都一樣。
-- 冒險公會騎士每個人一開始就有。派遣時資料庫會確認隊員真的已經邀請過。
-- =====================================================================
create table if not exists public.hero_recruits (
  user_id uuid not null references public.profiles on delete cascade,
  hero text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, hero)
);
alter table public.hero_recruits enable row level security;
drop policy if exists "看自己的隊員" on public.hero_recruits;
create policy "看自己的隊員" on public.hero_recruits for select to authenticated using (user_id = auth.uid());

-- 邀請一位或多位隊員（網頁第一次連上時，會把以前存在裝置裡的隊員一起補上）
create or replace function public.recruit_heroes(p_heroes text[])
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  insert into public.hero_recruits (user_id, hero)
    select auth.uid(), h from unnest(coalesce(p_heroes, '{}')) h where h = any(public.exp_heroes())
    on conflict do nothing;
  return (select json_agg(hero) from public.hero_recruits where user_id = auth.uid());
end $$;

create or replace function public.my_recruits()
returns text[] language sql stable security definer set search_path = public as $$
  select array['knight'] || coalesce((select array_agg(hero) from public.hero_recruits where user_id = auth.uid() and hero <> 'knight'), '{}');
$$;

-- 派遣：多檢查隊員是不是自己的
create or replace function public.start_expedition(p_area text, p_heroes text[], p_answers jsonb)
returns json language plpgsql security definer set search_path = public as $$
declare need int; hrs numeric; ok int; nid bigint; ends timestamptz;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  need := case p_area when 'forest' then 1 when 'cave' then 2 when 'castle' then 3 end;
  if need is null then raise exception '沒有這個地方'; end if;
  hrs := case p_area when 'forest' then 1 when 'cave' then 3 else 8 end;
  if coalesce(array_length(p_heroes, 1), 0) <> need or (select count(distinct h) from unnest(p_heroes) h) <> need
     or not (p_heroes <@ public.exp_heroes()) then raise exception '這個地方要 % 位不同的隊員', need; end if;
  if not (p_heroes <@ public.my_recruits()) then raise exception '有隊員還沒加入你的探險隊'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if (select count(*) from public.expeditions where user_id = auth.uid() and not claimed) >= 2 then raise exception '最多同時派 2 支探險隊'; end if;
  if exists (select 1 from public.expeditions where user_id = auth.uid() and not claimed and heroes && p_heroes) then raise exception '有隊員還在探險中'; end if;
  with a as (select e from jsonb_array_elements(case when jsonb_typeof(p_answers) = 'array' then p_answers else '[]'::jsonb end) e limit 3)
  select count(distinct k.qid) into ok from a join public.question_keys k on k.qid = a.e->>'qid' and k.a = (a.e->>'choice')::int;
  ends := now() + make_interval(secs => (hrs * 3600 * case when 'snow' = any(p_heroes) then 0.8 else 1 end)::int);
  insert into public.expeditions (user_id, area, heroes, correct, ends_at) values (auth.uid(), p_area, p_heroes, ok, ends) returning id into nid;
  return json_build_object('id', nid, 'ends_at', ends, 'correct', ok);
end $$;

-- 我的探險隊：多回傳 recruits
create or replace function public.my_expeditions()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'active', coalesce((select json_agg(json_build_object('id', id, 'area', area, 'heroes', heroes, 'correct', correct, 'ends_at', ends_at) order by ends_at)
      from public.expeditions where user_id = auth.uid() and not claimed), '[]'::json),
    'levels', (select json_object_agg(h, public.exp_level(auth.uid(), h)) from unnest(public.exp_heroes()) h),
    'recruits', to_json(public.my_recruits()),
    'today', (select coalesce(sum(amount), 0) from public.coin_tx where user_id = auth.uid() and kind = 'expedition' and day = public.taipei_today()));
$$;

revoke all on function public.recruit_heroes(text[]) from public, anon;
revoke all on function public.my_recruits() from public, anon;
grant execute on function public.recruit_heroes(text[]) to authenticated;
grant execute on function public.my_recruits() to authenticated;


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


-- ▼▼▼ update-2026-12-04-段考週結束與打雪仗.sql ▼▼▼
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

-- ▼▼▼ update-2026-12-23-專屬聖誕大禮包.sql ▼▼▼
-- =====================================================================
-- 專屬聖誕大禮包（2026-12-23；整份重跑也沒關係）
-- 每個帳號領一次：4 件聖誕限定商品（麋鹿角髮箍、雪晶天使翅膀、禮物盒精靈、聖誕雪橇床）＋10 張盲盒券（許願池免費抽 10 次，不花金幣、不算每日 10 抽）。
-- 領取期間：執行後立刻開放，到 12/31（台北時間）為止。券沒有使用期限。
-- 限定商品只有禮包拿得到：不能買、盲盒抽不到、不能拍賣（bundle = 'xmasgift'）。
-- 新增 4 筆商品、1 張資料表 xmas_gift_claims、1 個函式 claim_xmas_gift()；不改任何現有的表、函式和機率。
-- 請先執行這份、再合併 PR：更新紀錄會公告禮包，先開好才領得到（還沒跑時網頁只是不出現禮包，不會壞）。
-- =====================================================================

insert into public.shop_items (id, slot, price, bundle) values
  ('hat_antler', 'hat', 9999, 'xmasgift'),
  ('acc_snowwings', 'acc', 9999, 'xmasgift'),
  ('pet_giftsprite', 'pet', 9999, 'xmasgift'),
  ('bed_sleigh', 'bed', 9999, 'xmasgift')
on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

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
    insert into public.purchases (user_id, item_id, price)
      select auth.uid(), s.id, 0 from public.shop_items s
      where s.bundle = 'xmasgift'
        and not exists (select 1 from public.purchases p where p.user_id = auth.uid() and p.item_id = s.id);
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 10)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 10;
  end if;
  return json_build_object('claimed', got,
    'tickets', coalesce((select tickets from public.gacha_state where user_id = auth.uid()), 0));
end $$;
revoke all on function public.claim_xmas_gift() from public, anon;
grant execute on function public.claim_xmas_gift() to authenticated;

-- 檢查：應該看到 資料表 = xmas_gift_claims、函式 = claim_xmas_gift()、限定商品 = 4
select to_regclass('public.xmas_gift_claims') as 資料表, to_regprocedure('public.claim_xmas_gift()') as 函式,
  (select count(*) from public.shop_items where bundle = 'xmasgift') as 限定商品;

-- ▼▼▼ update-2026-12-31-跨年大禮包.sql ▼▼▼
-- =====================================================================
-- 2027 跨年大禮包（2026-12-31；整份重跑也沒關係）
-- 每個帳號領一次：4 件跨年限定商品（煙火頭飾、跨年派對眼鏡、2027 福氣小羊、倒數彩球燈）＋10 張盲盒券（許願池免費抽，不花金幣、不算每日 10 抽）。
-- 領取期間：12/31～1/3（台北時間）。券沒有使用期限。year 固定記 2027，所以 12/31 領過的人 1/1 不能再領一次。
-- 限定商品只有禮包拿得到：不能買、盲盒抽不到、不能拍賣（bundle = 'nygift'）。
-- 新增 4 筆商品、1 張資料表 ny_gift_claims、1 個函式 claim_ny_gift()；不改任何現有的表、函式和機率。
-- 請先執行這份、再合併 PR：更新紀錄會公告禮包，先開好才領得到（還沒跑時網頁只是不出現禮包，不會壞）。
-- =====================================================================

insert into public.shop_items (id, slot, price, bundle) values
  ('hat_firework', 'hat', 9999, 'nygift'),
  ('acc_glasses2027', 'acc', 9999, 'nygift'),
  ('pet_luckysheep', 'pet', 9999, 'nygift'),
  ('lamp_countdown', 'lamp', 9999, 'nygift')
on conflict (id) do update set slot = excluded.slot, price = excluded.price, bundle = excluded.bundle;

create table if not exists public.ny_gift_claims (
  user_id uuid not null references public.profiles on delete cascade,
  year int not null,
  claimed_at timestamptz not null default now(),
  primary key (user_id, year)
);
alter table public.ny_gift_claims enable row level security;
drop policy if exists "看自己的跨年禮包" on public.ny_gift_claims;
create policy "看自己的跨年禮包" on public.ny_gift_claims for select to authenticated using (user_id = auth.uid());
revoke all on public.ny_gift_claims from anon, authenticated;
grant select on public.ny_gift_claims to authenticated;

create or replace function public.claim_ny_gift()
returns json language plpgsql security definer set search_path = public as $$
declare got boolean; d date := public.taipei_today();
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception '請先建立角色'; end if;
  if d < date '2026-12-31' or d > date '2027-01-03' then raise exception '跨年大禮包的領取時間結束了'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  insert into public.ny_gift_claims (user_id, year) values (auth.uid(), 2027)
    on conflict (user_id, year) do nothing;
  got := found;
  if got then
    insert into public.purchases (user_id, item_id, price)
      select auth.uid(), s.id, 0 from public.shop_items s
      where s.bundle = 'nygift'
        and not exists (select 1 from public.purchases p where p.user_id = auth.uid() and p.item_id = s.id);
    insert into public.gacha_state (user_id, tickets) values (auth.uid(), 10)
      on conflict (user_id) do update set tickets = public.gacha_state.tickets + 10;
  end if;
  return json_build_object('claimed', got,
    'tickets', coalesce((select tickets from public.gacha_state where user_id = auth.uid()), 0));
end $$;
revoke all on function public.claim_ny_gift() from public, anon;
grant execute on function public.claim_ny_gift() to authenticated;

-- 檢查：應該看到 資料表 = ny_gift_claims、函式 = claim_ny_gift()、限定商品 = 4
select to_regclass('public.ny_gift_claims') as 資料表, to_regprocedure('public.claim_ny_gift()') as 函式,
  (select count(*) from public.shop_items where bundle = 'nygift') as 限定商品;
