-- 사랑 법정 익명 통계: Supabase SQL Editor에 통째로 붙여넣고 Run 하세요.
-- 이름은 저장하지 않아요. 답, 예상, 유형, 점수만 저장돼요.

create table if not exists public.results (
  id         text primary key check (char_length(id) between 8 and 80),
  created_at timestamptz not null default now(),
  qv         text not null check (char_length(qv) <= 16),
  a1 smallint[] not null check (cardinality(a1) = 12 and a1 <@ array[0,1,2,3]::smallint[]),
  p1 smallint[] not null check (cardinality(p1) = 12 and p1 <@ array[0,1,2,3]::smallint[]),
  a2 smallint[] not null check (cardinality(a2) = 12 and a2 <@ array[0,1,2,3]::smallint[]),
  p2 smallint[] not null check (cardinality(p2) = 12 and p2 <@ array[0,1,2,3]::smallint[]),
  t1 text not null check (char_length(t1) <= 3),
  t2 text not null check (char_length(t2) <= 3),
  st1 text check (char_length(st1) <= 2),
  st2 text check (char_length(st2) <= 2),
  lm1 smallint not null check (lm1 between 0 and 12),
  lm2 smallint not null check (lm2 between 0 and 12),
  s1 real not null check (s1 between 0 and 100),
  s2 real not null check (s2 between 0 and 100)
);

-- 아무나 "추가"만 할 수 있고, 하나하나 읽거나 고치거나 지울 수는 없어요.
alter table public.results enable row level security;
drop policy if exists "anyone can add" on public.results;
create policy "anyone can add" on public.results for insert to anon with check (created_at > now() - interval '1 minute');
revoke all on public.results from anon, authenticated;
grant insert on public.results to anon;

-- 모아 본 숫자(합계)만 돌려주는 함수. 개별 결과는 내보내지 않아요.
create or replace function public.love_stats()
returns json
language sql
stable
security definer
set search_path = public
as $$
with ppl as (
  select qv, t1 t, st1 st, lm1 lm, s1 s, a1 a, p1 p, a2 other from results
  union all
  select qv, t2, st2, lm2, s2, a2, p2, a1 from results
)
select json_build_object(
  'total',   (select count(*) from results),
  'first',   (select min(created_at) from results),
  'last',    (select max(created_at) from results),
  'by_day',  (select coalesce(json_agg(x order by x.d), '[]') from (
                select (created_at at time zone 'Asia/Seoul')::date d, count(*) n from results group by 1) x),
  'types',   (select coalesce(json_object_agg(t, n), '{}') from (select t, count(*) n from ppl group by t) x),
  'pairs',   (select coalesce(json_object_agg(k, n), '{}') from (
                select least(t1,t2) || '+' || greatest(t1,t2) k, count(*) n from results group by 1) x),
  'styles',  (select coalesce(json_object_agg(st, n), '{}') from (select st, count(*) n from ppl where st is not null group by st) x),
  'lovemap', (select coalesce(json_object_agg(lm, n), '{}') from (select lm, count(*) n from ppl group by lm) x),
  'scores',  (select coalesce(json_object_agg(b, n), '{}') from (select (floor(s/10)*10)::int b, count(*) n from ppl group by 1) x),
  'answers', (select coalesce(json_agg(x order by x.qv, x.q, x.o), '[]') from (
                select qv, i-1 q, a[i] o, count(*) n
                from ppl, generate_subscripts(a, 1) i group by qv, i, a[i]) x),
  'predict', (select coalesce(json_agg(x order by x.qv, x.q), '[]') from (
                select qv, i-1 q, count(*) n, sum((p[i] = other[i])::int) hit
                from ppl, generate_subscripts(p, 1) i group by qv, i) x),
  'same',    (select coalesce(json_agg(x order by x.qv, x.q), '[]') from (
                select qv, i-1 q, count(*) n, sum((a1[i] = a2[i])::int) hit
                from results, generate_subscripts(a1, 1) i group by qv, i) x)
);
$$;

revoke all on function public.love_stats() from public;
grant execute on function public.love_stats() to anon;

-- ============================================================
-- 초대 링크 방: 두 사람이 링크로 만나서 진술서를 주고받는 곳.
-- 판결 화면에 이름을 보여줘야 해서 여기에는 이름이 들어가요.
-- 그래서 방 주소(무작위)를 아는 사람만 열 수 있고, 7일 뒤 자동으로 지워져요.
-- 통계 표(results)와는 따로 있어요.
-- ============================================================
create table if not exists public.rooms (
  id         text primary key check (id ~ '^[A-Za-z0-9]{10,24}$'),
  created_at timestamptz not null default now(),
  c1 text check (char_length(c1) <= 64),
  c2 text check (char_length(c2) <= 64),
  k1 text check (char_length(k1) <= 64),
  k2 text check (char_length(k2) <= 64)
);
alter table public.rooms enable row level security;
revoke all on public.rooms from anon, authenticated;

-- 내 자리(1 또는 2)에 진술서 코드를 넣어요. 그 자리를 처음 쓴 기기만 고칠 수 있어요.
create or replace function public.room_put(rid text, slot int, code text, tok text)
returns json
language plpgsql
volatile
security definer
set search_path = public
as $$
declare r rooms;
begin
  delete from rooms where created_at < now() - interval '7 days';
  if slot not in (1, 2) or char_length(tok) < 12 then raise exception 'bad input'; end if;
  insert into rooms(id) values (rid) on conflict (id) do nothing;
  select * into r from rooms where id = rid for update;
  if slot = 1 then
    if r.k1 is not null and r.k1 <> md5(tok) then raise exception 'slot taken'; end if;
    update rooms set c1 = code, k1 = md5(tok) where id = rid returning * into r;
  else
    if r.k2 is not null and r.k2 <> md5(tok) then raise exception 'slot taken'; end if;
    update rooms set c2 = code, k2 = md5(tok) where id = rid returning * into r;
  end if;
  return json_build_object('c1', r.c1, 'c2', r.c2);
end;
$$;

-- 방 하나의 두 진술서를 읽어요 (방 주소를 알아야 해요).
create or replace function public.room_get(rid text)
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object('c1', c1, 'c2', c2, 'k1', k1 is not null, 'k2', k2 is not null)
  from rooms where id = rid and created_at > now() - interval '7 days';
$$;

revoke all on function public.room_put(text, int, text, text) from public;
revoke all on function public.room_get(text) from public;
grant execute on function public.room_put(text, int, text, text) to anon;
grant execute on function public.room_get(text) to anon;
