-- ============================================================
--  勉強会ライブアプリ  SQL ③（モード3 あみだくじ）
--  貼る場所： SQL Editor →「New query」→ 全部貼って Run
--  ※ 先に SQL_01 と SQL_02 を実行しておくこと
-- ============================================================

-- あみだくじは「1回分」だけ保存する（1行だけのテーブル）
create table if not exists public.amida (
  id         int primary key default 1,
  names      jsonb not null default '[]'::jsonb,  -- 上に並ぶ人（スタート時に固定）
  results    jsonb not null default '[]'::jsonb,  -- 下に並ぶ結果（司会が入力）
  ladder     jsonb not null default '[]'::jsonb,  -- 横線の位置（全員で同じ絵を描くため）
  rows_n     int   not null default 0,
  assign     jsonb not null default '[]'::jsonb,  -- 何番目の人が何番目の結果か
  revealed   int   not null default 0,            -- 何人目まで発表したか
  created_at timestamptz not null default now(),
  constraint amida_single check (id = 1)
);

insert into public.amida (id) values (1) on conflict (id) do nothing;

-- ------------------------------------------------------------
--  【司会】あみだくじを作ってスタートする
--    ・そのとき参加している人を上に並べる
--    ・横線をランダムに引き、たどった結果をここで確定させる
--    ・結果が人数より少なければ「はずれ」で埋める
-- ------------------------------------------------------------
create or replace function public.host_amida_start(p_token text, p_results jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_names jsonb; n int; w int; rws int;
  arr int[]; res int[]; v_results jsonb;
  i int; r int; c int; pos int;
begin
  perform public.assert_host(p_token);

  select coalesce(jsonb_agg(nickname order by created_at), '[]'::jsonb)
    into v_names from public.players;
  n := jsonb_array_length(v_names);
  if n < 2 then raise exception '参加者が2人以上必要です'; end if;

  v_results := coalesce(p_results, '[]'::jsonb);
  if jsonb_typeof(v_results) <> 'array' then raise exception '結果の形式が違います'; end if;
  if jsonb_array_length(v_results) > n then
    raise exception '結果の数（%）が参加者の数（%）より多いです', jsonb_array_length(v_results), n;
  end if;
  -- 足りない分は「はずれ」で埋める
  while jsonb_array_length(v_results) < n loop
    v_results := v_results || to_jsonb('はずれ'::text);
  end loop;

  -- 横線をランダムに引く（隣り合う線は作らない）
  w   := n - 1;
  rws := greatest(8, n * 2);
  arr := array_fill(0, array[rws * w]);
  for r in 1..rws loop
    c := 1;
    while c <= w loop
      if random() < 0.45 then
        arr[(r - 1) * w + c] := 1;
        c := c + 2;
      else
        c := c + 1;
      end if;
    end loop;
  end loop;

  -- 上から順にたどって、行き先を確定させる
  res := array_fill(0, array[n]);
  for i in 1..n loop
    pos := i;
    for r in 1..rws loop
      if pos <= w and arr[(r - 1) * w + pos] = 1 then
        pos := pos + 1;
      elsif pos > 1 and arr[(r - 1) * w + pos - 1] = 1 then
        pos := pos - 1;
      end if;
    end loop;
    res[i] := pos;
  end loop;

  update public.amida
     set names = v_names, results = v_results,
         ladder = to_jsonb(arr), rows_n = rws,
         assign = to_jsonb(res), revealed = 0, created_at = now()
   where id = 1;

  update public.rooms
     set mode = 'amida', phase = 'ready', rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 【司会】次の1人の結果を見せる
create or replace function public.host_amida_next(p_token text)
returns void language plpgsql security definer set search_path = public as $$
declare v_n int; v_rev int;
begin
  perform public.assert_host(p_token);
  select jsonb_array_length(names), revealed into v_n, v_rev from public.amida where id = 1;
  if v_rev >= v_n then return; end if;
  update public.amida set revealed = v_rev + 1 where id = 1;
  update public.rooms
     set phase = case when v_rev + 1 >= v_n then 'done' else 'ready' end,
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 【司会】全員いっぺんに見せる
create or replace function public.host_amida_all(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  update public.amida set revealed = jsonb_array_length(names) where id = 1;
  update public.rooms set phase = 'done', rev = rev + 1, updated_at = now() where id = 1;
end $$;

-- 【司会】全データのリセットに、あみだくじも含める（SQL②の関数を上書き）
create or replace function public.host_reset_all(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.quiz_answers where true;
  delete from public.poll_votes   where true;
  delete from public.poll_options where true;
  delete from public.players      where true;
  update public.amida
     set names = '[]'::jsonb, results = '[]'::jsonb, ladder = '[]'::jsonb,
         rows_n = 0, assign = '[]'::jsonb, revealed = 0
   where id = 1;
  update public.rooms
     set mode = 'wait', phase = 'idle', poll_title = '', poll_round = 1,
         quiz_order = '[]'::jsonb, quiz_index = 0, quiz_question_id = null,
         answer_count = 0, question_started_at = null,
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- ============================================================
--  安全の設定
-- ============================================================
grant select on public.amida to anon, authenticated, service_role;
revoke insert, update, delete, truncate on public.amida from anon, authenticated;

alter table public.amida enable row level security;

drop policy if exists "読み取り可" on public.amida;
create policy "読み取り可" on public.amida
  for select to anon, authenticated using (true);

grant execute on function public.host_amida_start(text, jsonb) to anon, authenticated;
grant execute on function public.host_amida_next(text)         to anon, authenticated;
grant execute on function public.host_amida_all(text)          to anon, authenticated;

do $$ begin
  alter publication supabase_realtime add table public.amida;
exception when duplicate_object then null; end $$;

-- 確認用：これが4行返ればOK（amida / players / poll_votes / rooms）
select tablename from pg_publication_tables
 where pubname = 'supabase_realtime' and schemaname = 'public'
 order by tablename;
