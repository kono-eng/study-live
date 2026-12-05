-- ============================================================
--  勉強会ライブアプリ  SQL ②（モード2 早押しクイズ）
--  貼る場所： SQL Editor →「New query」→ 全部貼って Run
--  ※ 先に SQL_01 を実行しておくこと
-- ============================================================

-- rooms に「問題を出した時刻」を足す（早さの点数計算に使う）
alter table public.rooms add column if not exists question_started_at timestamptz;

-- ------------------------------------------------------------
--  問題（正解が入っているので、参加者には絶対に見せない）
-- ------------------------------------------------------------
create table if not exists public.quiz_questions (
  id          bigint generated always as identity primary key,
  category    text not null default '',
  body        text not null,
  c1 text not null, c2 text not null, c3 text not null, c4 text not null,
  correct     int  not null check (correct between 1 and 4),
  explanation text not null default '',
  source      text not null default '',
  created_at  timestamptz not null default now()
);

-- ------------------------------------------------------------
--  回答（正解発表の前は、誰からも読めない）
-- ------------------------------------------------------------
create table if not exists public.quiz_answers (
  id          bigint generated always as identity primary key,
  question_id bigint not null references public.quiz_questions(id) on delete cascade,
  player_id   bigint not null references public.players(id) on delete cascade,
  choice      int    not null check (choice between 1 and 4),
  is_correct  boolean not null,
  points      int    not null default 0,
  created_at  timestamptz not null default now(),
  unique (question_id, player_id)   -- 1問1回だけ
);

-- ============================================================
--  関数（RPC）
-- ============================================================

-- 【参加者も司会も使う】いま出ている問題を取る
--   正解と解説は、司会が「正解を見る」を押すまで返さない ← ここが肝
create or replace function public.get_current_question()
returns table (
  id bigint, category text, body text,
  c1 text, c2 text, c3 text, c4 text,
  correct int, explanation text,
  q_index int, q_total int
)
language plpgsql security definer set search_path = public as $$
declare v_room public.rooms%rowtype; v_open boolean;
begin
  select * into v_room from public.rooms where rooms.id = 1;
  if v_room.quiz_question_id is null then return; end if;
  v_open := v_room.phase in ('reveal', 'final');   -- 発表後だけ正解を渡す
  return query
    select q.id, q.category, q.body, q.c1, q.c2, q.c3, q.c4,
           case when v_open then q.correct     else null end,
           case when v_open then q.explanation else ''   end,
           v_room.quiz_index,
           coalesce(jsonb_array_length(v_room.quiz_order), 0)
      from public.quiz_questions q
     where q.id = v_room.quiz_question_id;
end $$;

-- 【参加者】回答する（正誤と点数はサーバー側で計算する＝ごまかせない）
create or replace function public.submit_quiz_answer(p_player_id bigint, p_choice int)
returns void language plpgsql security definer set search_path = public as $$
declare v_room public.rooms%rowtype; v_correct int; v_ok boolean;
        v_sec numeric; v_pts int;
begin
  select * into v_room from public.rooms where rooms.id = 1;
  if v_room.mode <> 'quiz' or v_room.phase <> 'question' then
    raise exception '今は回答を受け付けていません';
  end if;
  if p_choice is null or p_choice < 1 or p_choice > 4 then
    raise exception '選択肢が正しくありません';
  end if;
  if not exists (select 1 from public.players where id = p_player_id) then
    raise exception '参加者が見つかりません。もう一度参加してください';
  end if;
  if exists (select 1 from public.quiz_answers
              where question_id = v_room.quiz_question_id and player_id = p_player_id) then
    raise exception 'この問題はもう回答しています';
  end if;

  select correct into v_correct from public.quiz_questions where id = v_room.quiz_question_id;
  v_ok  := (p_choice = v_correct);
  v_sec := extract(epoch from (now() - coalesce(v_room.question_started_at, now())));
  -- 正解なら1000点から1秒ごとに35点ずつ減る（下限300点）。不正解は0点。
  v_pts := case when v_ok then greatest(300, 1000 - floor(v_sec * 35)::int) else 0 end;

  insert into public.quiz_answers (question_id, player_id, choice, is_correct, points)
  values (v_room.quiz_question_id, p_player_id, p_choice, v_ok, v_pts);

  update public.rooms
     set answer_count = answer_count + 1, rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 【司会】問題を一覧する（正解つき。あいことばが要る）
create or replace function public.host_list_questions(p_token text)
returns setof public.quiz_questions
language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  return query select * from public.quiz_questions order by category, id;
end $$;

-- 【司会】CSVなどから問題をまとめて追加
create or replace function public.host_add_questions(p_token text, p_rows jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare r jsonb; n int := 0;
begin
  perform public.assert_host(p_token);
  if jsonb_typeof(p_rows) <> 'array' then raise exception '形式が違います'; end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    if btrim(coalesce(r->>'body','')) = '' then continue; end if;
    insert into public.quiz_questions (category, body, c1, c2, c3, c4, correct, explanation, source)
    values (btrim(coalesce(r->>'category','')),
            btrim(r->>'body'),
            btrim(coalesce(r->>'c1','')), btrim(coalesce(r->>'c2','')),
            btrim(coalesce(r->>'c3','')), btrim(coalesce(r->>'c4','')),
            least(4, greatest(1, coalesce((r->>'correct')::int, 1))),
            btrim(coalesce(r->>'explanation','')),
            btrim(coalesce(r->>'source','')));
    n := n + 1;
  end loop;
  update public.rooms set rev = rev + 1, updated_at = now() where id = 1;
  return n;
end $$;

-- 【司会】1問だけ追加・修正（p_id が null なら新規）
create or replace function public.host_upsert_question(
  p_token text, p_id bigint, p_category text, p_body text,
  p_c1 text, p_c2 text, p_c3 text, p_c4 text,
  p_correct int, p_explanation text, p_source text)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  perform public.assert_host(p_token);
  if btrim(coalesce(p_body,'')) = '' then raise exception '問題文を入れてください'; end if;
  if p_id is null then
    insert into public.quiz_questions (category, body, c1, c2, c3, c4, correct, explanation, source)
    values (coalesce(p_category,''), p_body, coalesce(p_c1,''), coalesce(p_c2,''),
            coalesce(p_c3,''), coalesce(p_c4,''),
            least(4, greatest(1, coalesce(p_correct,1))),
            coalesce(p_explanation,''), coalesce(p_source,''))
    returning id into v_id;
  else
    update public.quiz_questions
       set category = coalesce(p_category,''), body = p_body,
           c1 = coalesce(p_c1,''), c2 = coalesce(p_c2,''),
           c3 = coalesce(p_c3,''), c4 = coalesce(p_c4,''),
           correct = least(4, greatest(1, coalesce(p_correct,1))),
           explanation = coalesce(p_explanation,''), source = coalesce(p_source,'')
     where id = p_id
    returning id into v_id;
  end if;
  update public.rooms set rev = rev + 1, updated_at = now() where id = 1;
  return v_id;
end $$;

-- 【司会】1問消す
create or replace function public.host_delete_question(p_token text, p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.quiz_questions where id = p_id;
  update public.rooms set rev = rev + 1, updated_at = now() where id = 1;
end $$;

-- 【司会】クイズを開始（カテゴリと出題数を決める。0なら全部。点数はここでリセット）
create or replace function public.host_start_quiz(p_token text, p_category text, p_count int)
returns void language plpgsql security definer set search_path = public as $$
declare v_order jsonb;
begin
  perform public.assert_host(p_token);

  select coalesce(jsonb_agg(id), '[]'::jsonb) into v_order
    from (select id from public.quiz_questions
           where coalesce(p_category,'') = '' or category = p_category
           order by random()
           limit case when coalesce(p_count,0) <= 0 then 1000 else p_count end) t;

  if jsonb_array_length(v_order) = 0 then
    raise exception 'そのカテゴリに問題がありません';
  end if;

  delete from public.quiz_answers where true;
  update public.players set score = 0 where true;

  update public.rooms
     set mode = 'quiz', phase = 'question',
         quiz_order = v_order, quiz_index = 0,
         quiz_question_id = (v_order->>0)::bigint,
         answer_count = 0, question_started_at = now(),
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 【司会】正解を見せる（このときに点数を加算する）
create or replace function public.host_reveal(p_token text)
returns void language plpgsql security definer set search_path = public as $$
declare v_room public.rooms%rowtype;
begin
  perform public.assert_host(p_token);
  select * into v_room from public.rooms where rooms.id = 1;
  if v_room.phase <> 'question' then return; end if;   -- 二重加算を防ぐ

  update public.players p
     set score = p.score + a.points
    from public.quiz_answers a
   where a.player_id = p.id and a.question_id = v_room.quiz_question_id;

  update public.rooms set phase = 'reveal', rev = rev + 1, updated_at = now() where id = 1;
end $$;

-- 【司会】次の問題へ（最後まで行ったら最終結果）
create or replace function public.host_next_question(p_token text)
returns void language plpgsql security definer set search_path = public as $$
declare v_room public.rooms%rowtype; v_next int;
begin
  perform public.assert_host(p_token);
  select * into v_room from public.rooms where rooms.id = 1;
  v_next := v_room.quiz_index + 1;

  if v_next >= coalesce(jsonb_array_length(v_room.quiz_order), 0) then
    update public.rooms set phase = 'final', rev = rev + 1, updated_at = now() where id = 1;
  else
    update public.rooms
       set quiz_index = v_next,
           quiz_question_id = (v_room.quiz_order->>v_next)::bigint,
           phase = 'question', answer_count = 0, question_started_at = now(),
           rev = rev + 1, updated_at = now()
     where id = 1;
  end if;
end $$;

-- 【司会】クイズを終えて準備画面に戻る（問題と点数は残す）
create or replace function public.host_quiz_end(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  update public.rooms
     set phase = 'idle', quiz_order = '[]'::jsonb, quiz_index = 0,
         quiz_question_id = null, answer_count = 0,
         rev = rev + 1, updated_at = now()
   where id = 1;
end $$;

-- 【司会】全データをリセット（SQL①の関数を上書き。問題文は消さない）
create or replace function public.host_reset_all(p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_host(p_token);
  delete from public.quiz_answers where true;
  delete from public.poll_votes where true;
  delete from public.poll_options where true;
  delete from public.players where true;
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

-- 問題テーブルは参加者に一切渡さない（GRANTしない＝正解が外に出ない）
revoke all on public.quiz_questions from anon, authenticated;
grant select, insert, update, delete on public.quiz_questions to service_role;

-- 回答テーブルは「正解発表のあとだけ」読める
grant select on public.quiz_answers to anon, authenticated, service_role;
revoke insert, update, delete, truncate on public.quiz_answers from anon, authenticated;

alter table public.quiz_questions enable row level security;
alter table public.quiz_answers   enable row level security;

-- quiz_questions にはポリシーを作らない＝誰も直接は読めない

drop policy if exists "発表後だけ読める" on public.quiz_answers;
create policy "発表後だけ読める" on public.quiz_answers
  for select to anon, authenticated
  using (exists (select 1 from public.rooms
                  where id = 1 and phase in ('reveal', 'final')));

grant execute on function public.get_current_question()                 to anon, authenticated;
grant execute on function public.submit_quiz_answer(bigint, int)        to anon, authenticated;
grant execute on function public.host_list_questions(text)              to anon, authenticated;
grant execute on function public.host_add_questions(text, jsonb)        to anon, authenticated;
grant execute on function public.host_upsert_question(text, bigint, text, text, text, text, text, text, int, text, text)
                                                                        to anon, authenticated;
grant execute on function public.host_delete_question(text, bigint)     to anon, authenticated;
grant execute on function public.host_start_quiz(text, text, int)       to anon, authenticated;
grant execute on function public.host_reveal(text)                      to anon, authenticated;
grant execute on function public.host_next_question(text)               to anon, authenticated;
grant execute on function public.host_quiz_end(text)                    to anon, authenticated;

-- 確認用：参加者の役(anon)が quiz_questions に触れないことを確かめる
select has_table_privilege('anon', 'public.quiz_questions', 'select') as 参加者は問題を読めるか;
