-- ============================================================
--  勉強会ライブアプリ  SQL ①（共通＋モード1 投票）
--  貼る場所： Supabaseの画面 左メニュー「SQL Editor」→「New query」
--            ここを全部コピーして貼り、右下の「Run」を押す
--  何度貼って実行しても壊れないように書いてあります
-- ============================================================

-- ------------------------------------------------------------
-- 0) 司会用の「あいことば」
--    参加者の端末からは絶対に読めないテーブル（GRANTしない）
--    ★下の 'kaigi2026' を、あなたの好きな文字列に変えてください
-- ------------------------------------------------------------
create table if not exists public.host_secret (
  id    int  primary key default 1,
  token text not null,
  constraint host_secret_single check (id = 1)
);

insert into public.host_secret (id, token) values (1, 'kaigi2026')
on conflict (id) do nothing;   -- 2回目以降の実行では、設定済みのあいことばを守る

-- ★あいことばを変えるとき（SQL Editorでこの1行だけ実行すればOK）
--   update public.host_secret set token = 'すきな文字列' where id = 1;

-- ------------------------------------------------------------
-- 1) rooms：画面の状態をみんなで共有する「1行だけ」のテーブル
--    司会が書き換えると、全員の画面に即座に届く（Realtime）
-- ------------------------------------------------------------
create table if not exists public.rooms (
  id               int    primary key default 1,
  mode             text   not null default 'wait',   -- wait / poll / quiz / amida
  phase            text   not null default 'idle',   -- 投票: open / closed
  poll_title       text   not null default '',
  poll_round       int    not null default 1,        -- 1=本投票 2=決選投票
  quiz_order       jsonb  not null default '[]',     -- モード2で使う
  quiz_index       int    not null default 0,
  quiz_question_id bigint,
  answer_count     int    not null default 0,
  rev              bigint not null default 0,        -- 変更のたびに+1（画面の再読込の合図）
  updated_at       timestamptz not null default now(),
  constraint rooms_single check (id = 1)
);

insert into public.rooms (id) values (1) on conflict (id) do nothing;

-- ------------------------------------------------------------
-- 2) players：参加者（ニックネームと点数だけ。個人情報は持たない）
-- ------------------------------------------------------------
create table if not exists public.players (
  id         bigint generated always as identity primary key,
  nickname   text   not null,
  score      int    not null default 0,
  created_at timestamptz not null default now()
);

create unique index if not exists players_nickname_uniq
  on public.players (lower(nickname));

-- ------------------------------------------------------------
-- 3) 投票（モード1）
-- ------------------------------------------------------------
create table if not exists public.poll_options (
  id          bigint generated always as identity primary key,
  label       text   not null,
  description text   not null default '',
  url         text   not null default '',
  sort_order  int    not null default 0,
  round       int    not null default 1,
  created_at  timestamptz not null default now()
);

create table if not exists public.poll_votes (
  id         bigint generated always as identity primary key,
  option_id  bigint not null references public.poll_options(id) on delete cascade,
  player_id  bigint not null references public.players(id)      on delete cascade,
  round      int    not null default 1,
  created_at timestamptz not null default now(),
  unique (player_id, round)      -- 1人1票（押し直しは上書き）
);

-- ============================================================
--  ここから「操作の入口」＝関数（RPC）
--  参加者の端末はテーブルに直接書き込めない。書き込みは必ずこの関数を通る。
--  security definer ＝ 関数の中だけ特別な権限で動く（＝ルールを関数側で守る）
-- ============================================================

-- 司会のあいことばを確かめる（内部用。参加者からは呼べない）
create or replace function public.assert_host(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_token is null
     or p_token <> (select token from public.host_secret where id = 1) then
    raise exception '司会のあいことばが違います';
  end if;
end $$;

revoke all on function public.assert_host(text) from public;

-- 参加する（同じニックネームなら前のIDを返す＝スマホが寝ても戻れる）
create or replace function public.join_room(p_nickname text)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_name text; v_id bigint;
begin
  v_name := btrim(coalesce(p_nickname, ''));
  if char_length(v_name) < 1 or char_length(v_name) > 20 then
    raise exception 'ニックネームは1〜20文字で入れてください';
  end if;
  select id into v_id from public.players where lower(nickname) = lower(v_name);
  if v_id is null then
    insert into public.players (nickname) values (v_name) returning id into v_id;
  end if;
  return v_id;
end $$;

-- 投票する（受付中以外は弾く。押し直しは上書き）
create or replace function public.cast_vote(p_player_id bigint, p_option_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare v_mode text; v_phase text; v_round int;
begin
  select mode, phase, poll_round into v_mode, v_phase, v_round
    from public.rooms where id = 1;
  if v_mode <> 'poll' or v_phase <> 'open' then
    raise exception '今は投票を受け付けていません';
  end if;
  if not exists (select 1 from public.players where id = p_player_id) then
    raise exception '参加者が見つかりません。もう一度参加してください';
  end if;
  if not exists (select 1 from public.poll_options
                 where id = p_option_id and round = v_round) then
    raise exception '選択肢が見つかりません';
  end if;
  insert into public.poll_votes (option_id, player_id, round)
  values (p_option_id, p_player_id, v_round)
  on conflict (player_id, round)
    do update set option_id = excluded.option_id, created_at = now();
end $$;

-- 司会：モードを切り替える
create or replace function public.host_set_mode(p_token text, p_mode text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  if p_mode not in ('wait', 'poll', 'quiz', 'amida') then
    raise exception 'モード名が違います';
  end if;
  update public.rooms
     set mode = p_mode, phase = 'idle', rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 司会：受付の開始／締切（投票の open / closed など）
create or replace function public.host_set_phase(p_token text, p_phase text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  update public.rooms
     set phase = p_phase, rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 司会：お題と選択肢を登録して投票を始める（前の票は消える）
create or replace function public.host_set_poll(p_token text, p_title text, p_options jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare r jsonb; i int := 0;
begin
  perform public.assert_host(p_token);
  if jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) < 2 then
    raise exception '選択肢は2つ以上にしてください';
  end if;
  delete from public.poll_votes where true;
  delete from public.poll_options where true;
  for r in select * from jsonb_array_elements(p_options) loop
    i := i + 1;
    insert into public.poll_options (label, description, url, sort_order, round)
    values (btrim(coalesce(r->>'label', '')),
            btrim(coalesce(r->>'description', '')),
            btrim(coalesce(r->>'url', '')),
            i, 1);
  end loop;
  update public.rooms
     set mode = 'poll', phase = 'open', poll_title = btrim(coalesce(p_title, '')),
         poll_round = 1, rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 司会：上位2つで決選投票（同数なら登録順で先の方）
create or replace function public.host_poll_runoff(p_token text)
returns void language plpgsql security definer set search_path = public as $$
declare r record; v_round int; i int := 0;
begin
  perform public.assert_host(p_token);
  select poll_round into v_round from public.rooms where id = 1;

  if (select count(*) from public.poll_options where round = v_round) < 2 then
    raise exception '選択肢が2つ以上ないと決選投票はできません';
  end if;

  for r in
    select o.label, o.description, o.url
      from public.poll_options o
      left join public.poll_votes v
        on v.option_id = o.id and v.round = o.round
     where o.round = v_round
     group by o.id, o.label, o.description, o.url, o.sort_order
     order by count(v.id) desc, o.sort_order asc
     limit 2
  loop
    i := i + 1;
    insert into public.poll_options (label, description, url, sort_order, round)
    values (r.label, r.description, r.url, i, v_round + 1);
  end loop;

  update public.rooms
     set mode = 'poll', phase = 'open', poll_round = v_round + 1,
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 司会：お題と票を消して、作り直せる状態に戻す
create or replace function public.host_clear_poll(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.poll_votes where true;
  delete from public.poll_options where true;
  update public.rooms
     set poll_title = '', poll_round = 1, phase = 'idle',
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 司会：参加者を1人消す（テストで入れた名前の掃除用）
create or replace function public.host_remove_player(p_token text, p_player_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.players where id = p_player_id;
  update public.rooms set rev = rev + 1, updated_at = now() where id = 1;
end $$;

-- 司会：全データをリセット（本番前の掃除用）
create or replace function public.host_reset_all(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.poll_votes where true;
  delete from public.poll_options where true;
  delete from public.players where true;
  update public.rooms
     set mode = 'wait', phase = 'idle', poll_title = '', poll_round = 1,
         quiz_order = '[]'::jsonb, quiz_index = 0, quiz_question_id = null,
         answer_count = 0, rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- ============================================================
--  安全の設定（ここが今日の主役）
--  ① GRANT：そのロールがテーブルに触れるか（2026年の新仕様で明示が必要）
--  ② RLS  ：触れるとして、どの行に何をしていいか
--  参加者＝anon。読むのはOK、書き込みは関数経由だけ。
-- ============================================================

-- ① GRANT（読み取りだけ許可。書き込み権限は渡さない）
grant usage on schema public to anon, authenticated, service_role;

grant select on public.rooms        to anon, authenticated, service_role;
grant select on public.players      to anon, authenticated, service_role;
grant select on public.poll_options to anon, authenticated, service_role;
grant select on public.poll_votes   to anon, authenticated, service_role;

-- 念のため、書き込み権限が付いていたら取り上げる（二重の守り）
revoke insert, update, delete, truncate on public.rooms        from anon, authenticated;
revoke insert, update, delete, truncate on public.players      from anon, authenticated;
revoke insert, update, delete, truncate on public.poll_options from anon, authenticated;
revoke insert, update, delete, truncate on public.poll_votes   from anon, authenticated;

-- あいことばのテーブルは、参加者からも司会画面からも読めない
revoke all on public.host_secret from anon, authenticated;

-- ② RLS（全テーブルで有効化）
alter table public.host_secret  enable row level security;
alter table public.rooms        enable row level security;
alter table public.players      enable row level security;
alter table public.poll_options enable row level security;
alter table public.poll_votes   enable row level security;

-- 読み取りのポリシーだけ作る。書き込みのポリシーは作らない＝直接書き込みは全部不可
drop policy if exists "読み取り可" on public.rooms;
create policy "読み取り可" on public.rooms
  for select to anon, authenticated using (true);

drop policy if exists "読み取り可" on public.players;
create policy "読み取り可" on public.players
  for select to anon, authenticated using (true);

drop policy if exists "読み取り可" on public.poll_options;
create policy "読み取り可" on public.poll_options
  for select to anon, authenticated using (true);

drop policy if exists "読み取り可" on public.poll_votes;
create policy "読み取り可" on public.poll_votes
  for select to anon, authenticated using (true);

-- host_secret にはポリシーを1つも作らない（＝誰も読めない。関数の中からだけ見える）

-- ③ 関数を呼ぶ許可（参加者が呼べるのは join_room と cast_vote だけ）
grant execute on function public.join_room(text)            to anon, authenticated;
grant execute on function public.cast_vote(bigint, bigint)   to anon, authenticated;

-- 司会用の関数も anon から呼べるようにするが、
-- 中で「あいことば」を確かめるので、知らない人は実行しても弾かれる
grant execute on function public.host_set_mode(text, text)         to anon, authenticated;
grant execute on function public.host_set_phase(text, text)        to anon, authenticated;
grant execute on function public.host_set_poll(text, text, jsonb)  to anon, authenticated;
grant execute on function public.host_poll_runoff(text)            to anon, authenticated;
grant execute on function public.host_clear_poll(text)             to anon, authenticated;
grant execute on function public.host_remove_player(text, bigint)  to anon, authenticated;
grant execute on function public.host_reset_all(text)              to anon, authenticated;

-- ============================================================
--  Realtime（変更を全員の画面へ自動で届ける）
--  publication に入れたテーブルだけが対象。すでに入っていてもエラーにしない。
-- ============================================================
do $$ begin
  alter publication supabase_realtime add table public.rooms;
exception when duplicate_object then null; end $$;

do $$ begin
  alter publication supabase_realtime add table public.players;
exception when duplicate_object then null; end $$;

do $$ begin
  alter publication supabase_realtime add table public.poll_votes;
exception when duplicate_object then null; end $$;

-- 確認用：これが3行返れば Realtime の登録はOK
select tablename from pg_publication_tables
 where pubname = 'supabase_realtime' and schemaname = 'public'
 order by tablename;
