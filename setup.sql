-- ============================================================================
-- 부서 업무보드 — 데이터베이스 세팅
--
-- 기준 문서 : docs/PRD-v3.md
--             10.3 데이터 스키마 / 10.4 보안 / 3.3 상태 전이 / F-03 삭제 모델
-- 실행 위치 : Supabase 대시보드 → SQL Editor
--
-- 이 파일은 두 상황 모두에서 그대로 실행된다.
--   · 새 프로젝트    → 전체 생성
--   · v2.0 운영 중   → 부족한 것만 추가 (기존 데이터 유지)
-- 여러 번 실행해도 결과가 같도록 작성했다. 중간에 실패하면 원인을 고치고
-- 처음부터 다시 실행하면 된다.
-- ============================================================================


-- ============================================================================
-- 사전 점검 — v2.0 데이터가 있는 프로젝트에서만 필요
-- ============================================================================
-- 아래 5절에서 길이 CHECK를 건다. 기존 데이터가 이를 위반하면 그 지점에서
-- 실행이 멈춘다. 멈추는 것이 맞다 — 조용히 넘어가면 규약이 깨진 채로 남는다.
-- v2.0 운영 중인 프로젝트라면 먼저 아래 주석을 풀어 위반 행을 확인한다.
--
-- select 'title 길이 위반' as 항목, id, left(title, 30) as 값
--   from public.tasks where char_length(title) not between 1 and 100
-- union all
-- select 'description 길이 위반', id, left(description, 30)
--   from public.tasks where char_length(description) > 2000
-- union all
-- select 'content 길이 위반', id, left(content, 30)
--   from public.comments where char_length(content) not between 1 and 500
-- union all
-- select 'author 길이 위반', id, left(author, 30)
--   from public.comments where char_length(author) not between 1 and 40;


-- ============================================================================
-- 1. 확장
-- ============================================================================
create extension if not exists pgcrypto;


-- ============================================================================
-- 2. 테이블 — 없으면 생성
-- ============================================================================
-- 이미 있는 테이블은 건너뛴다. v2.0 테이블에 부족한 컬럼은 3절에서 채운다.

create table if not exists public.tasks (
  id           uuid        primary key default gen_random_uuid(),
  title        text        not null,
  description  text        not null default '',
  assignee     text        not null default '',   -- 미지정은 NULL이 아니라 '' (10.7)
  due_date     date,                              -- 미지정은 NULL (10.7)
  priority     text        not null default 'medium',
  status       text        not null default 'todo',
  sort_order   numeric     not null default 0,    -- 이웃 중간값 방식 (F-01)
  completed_at timestamptz,                       -- 트리거로만 갱신 (3.3)
  deleted_at   timestamptz,                       -- 소프트 삭제 표식 (F-03)
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create table if not exists public.comments (
  id         uuid        primary key default gen_random_uuid(),
  task_id    uuid        not null references public.tasks(id) on delete cascade,
  author     text        not null,
  content    text        not null,
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  id         uuid    primary key default gen_random_uuid(),
  name       text    not null unique,
  sort_order integer not null default 0
);

-- 활동 로그 (F-11)
-- task_id 를 SET NULL 로 둔 이유: 원본 업무가 정리되어 사라져도 로그 한 줄은
-- 읽을 수 있어야 한다. 그래서 제목을 task_title 에 따로 복사해 둔다.
create table if not exists public.activity_log (
  id         uuid        primary key default gen_random_uuid(),
  task_id    uuid        references public.tasks(id) on delete set null,
  task_title text        not null default '',
  actor      text        not null default '이름 미설정',
  action     text        not null,
  detail     text        not null default '',
  created_at timestamptz not null default now()
);


-- ============================================================================
-- 3. v2.0 → v3.0 컬럼 보강
-- ============================================================================
-- 위 create 문은 테이블이 이미 있으면 통째로 건너뛴다. v2.0 테이블에
-- 없던 컬럼은 여기서 개별로 추가한다.

alter table public.tasks add column if not exists description  text        not null default '';
alter table public.tasks add column if not exists assignee     text        not null default '';
alter table public.tasks add column if not exists completed_at timestamptz;
alter table public.tasks add column if not exists deleted_at   timestamptz;

alter table public.activity_log add column if not exists task_title text not null default '';
alter table public.activity_log add column if not exists detail     text not null default '';


-- sort_order : double precision → numeric
-- float8 은 이웃 중간값을 반복해 쪼갤 때 정밀도가 먼저 무너진다. numeric 은
-- 십진 정밀도를 유지해 재번호 매기기 시점을 훨씬 뒤로 미룬다. (PRD 10.3)
do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public'
       and table_name   = 'tasks'
       and column_name  = 'sort_order'
       and data_type   <> 'numeric'
  ) then
    alter table public.tasks
      alter column sort_order type numeric using sort_order::numeric;
  end if;
end $$;


-- ============================================================================
-- 4. 백필
-- ============================================================================

-- 백필 동안 이 테이블의 사용자 트리거를 모두 끈다.
--   completed_at 을 updated_at 에서 뽑아내는데, updated_at 트리거가 켜져
--   있으면 같은 UPDATE 에서 updated_at 이 now() 로 밀린다. 완료 업무 전체의
--   수정일시가 마이그레이션 시각으로 덮여 CSV 의 수정일시 열이 의미를 잃는다.
--   v2.0 트리거의 이름을 모르므로 이름 대신 USER 로 일괄 처리한다.
--   트리거가 하나도 없는 새 프로젝트에서도 문제없이 지나간다.
alter table public.tasks disable trigger user;

-- 빈 텍스트를 NULL 로 두지 않는다 (10.7). NOT NULL 을 걸기 전에 먼저 채운다.
update public.tasks set description = '' where description is null;
update public.tasks set assignee    = '' where assignee    is null;

-- 이미 완료된 업무의 completed_at 을 updated_at 으로 채운다.
-- 정확한 완료 시각은 남아 있지 않으므로 마지막 수정 시각으로 근사한다.
-- IS NULL 조건이 있어 재실행해도 기존 값을 덮어쓰지 않는다.
update public.tasks
   set completed_at = updated_at
 where status = 'done'
   and completed_at is null;

alter table public.tasks enable trigger user;

-- deleted_at 백필은 두지 않는다.
--   이 컬럼은 3절에서 새로 추가되므로 기존 행은 이미 전부 NULL 이다.
--   `update tasks set deleted_at = null` 을 써두면 이 파일을 재실행할 때마다
--   그동안 삭제한 업무가 전부 되살아난다. 재실행 가능해야 한다는 요구와
--   정면으로 충돌하므로 의도적으로 비워 둔다.


-- ============================================================================
-- 5. 제약
-- ============================================================================
-- Postgres 에 `add constraint if not exists` 가 없다.
-- drop → add 순서로 걸어 재실행 가능하게 만든다.

alter table public.tasks alter column description set not null;
alter table public.tasks alter column assignee    set not null;
alter table public.tasks alter column description set default '';
alter table public.tasks alter column assignee    set default '';

alter table public.tasks drop constraint if exists tasks_title_len;
alter table public.tasks add  constraint tasks_title_len
  check (char_length(title) between 1 and 100);

alter table public.tasks drop constraint if exists tasks_description_len;
alter table public.tasks add  constraint tasks_description_len
  check (char_length(description) <= 2000);

alter table public.tasks drop constraint if exists tasks_priority_chk;
alter table public.tasks add  constraint tasks_priority_chk
  check (priority in ('high', 'medium', 'low'));

alter table public.tasks drop constraint if exists tasks_status_chk;
alter table public.tasks add  constraint tasks_status_chk
  check (status in ('todo', 'doing', 'done'));

alter table public.comments drop constraint if exists comments_author_len;
alter table public.comments add  constraint comments_author_len
  check (char_length(author) between 1 and 40);

alter table public.comments drop constraint if exists comments_content_len;
alter table public.comments add  constraint comments_content_len
  check (char_length(content) between 1 and 500);

alter table public.activity_log drop constraint if exists activity_log_action_chk;
alter table public.activity_log add  constraint activity_log_action_chk
  check (action in (
    'create', 'delete', 'restore', 'status', 'assignee', 'due_date', 'comment_delete'
  ));


-- ============================================================================
-- 6. 트리거
-- ============================================================================

-- 6.1 updated_at 자동 갱신
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists trg_tasks_updated_at on public.tasks;
create trigger trg_tasks_updated_at
  before update on public.tasks
  for each row execute function public.set_updated_at();


-- 6.2 completed_at 자동 갱신 (PRD 3.3)
--
-- 상태를 바꾸는 경로가 셋이다 — 드래그, 상세 패널 선택, 모바일 `다음 단계로`.
-- 앱에서 처리하면 세 곳에 같은 코드를 넣어야 하고, 한 곳만 빠뜨려도
-- 완료 14일 필터와 마감 레일이 조용히 어긋난다. 경로가 몇 개든 결과가
-- 같아야 하므로 DB 트리거로 처리한다.
--
-- 상태가 바뀌지 않은 UPDATE 에서는 completed_at 을 건드리지 않는다.
-- 4절 백필로 채워 넣은 근사값이 다음 수정 때 날아가면 안 되기 때문이다.
create or replace function public.sync_completed_at()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' then
    new.completed_at := case when new.status = 'done' then now() else null end;

  elsif new.status is distinct from old.status then
    new.completed_at := case when new.status = 'done' then now() else null end;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_tasks_completed_at on public.tasks;
create trigger trg_tasks_completed_at
  before insert or update on public.tasks
  for each row execute function public.sync_completed_at();


-- ============================================================================
-- 7. 인덱스
-- ============================================================================
-- 모든 조회에 `deleted_at is null` 이 붙으므로(F-03) 주요 인덱스도 부분
-- 인덱스로 만든다. 삭제된 행이 인덱스에서 빠져 크기와 갱신 비용이 준다.

create index if not exists idx_tasks_status_sort
  on public.tasks (status, sort_order)
  where deleted_at is null;

create index if not exists idx_tasks_due_date
  on public.tasks (due_date)
  where deleted_at is null;

create index if not exists idx_tasks_assignee
  on public.tasks (assignee);

create index if not exists idx_tasks_completed_at
  on public.tasks (completed_at);

create index if not exists idx_comments_task_id
  on public.comments (task_id, created_at);

create index if not exists idx_activity_log_created_at
  on public.activity_log (created_at desc);

-- v2.0 에서 만든 전체 인덱스가 남아 있으면 부분 인덱스와 중복된다.
-- 이름을 모르므로 자동으로 지우지 않는다. 아래로 확인하고 필요한 것만
-- 손으로 drop 한다.
--
-- select indexname, indexdef from pg_indexes
--  where schemaname = 'public' and tablename in ('tasks', 'comments', 'activity_log')
--  order by tablename, indexname;


-- ============================================================================
-- 8. RLS (PRD 10.4)
-- ============================================================================
-- 인증이 없는 구조다. anon 키는 브라우저에 노출되므로 URL 과 키를 아는
-- 사람은 누구나 조회·수정할 수 있다. 여기서 하는 일은 "권한 최소화"가
-- 아니라 "노출 범위를 네 테이블로 한정"하는 것이다.

alter table public.tasks        enable row level security;
alter table public.comments     enable row level security;
alter table public.members      enable row level security;
alter table public.activity_log enable row level security;

-- 8.1 tasks / comments / members — 전체 CRUD 허용
drop policy if exists tasks_anon_all on public.tasks;
create policy tasks_anon_all on public.tasks
  for all to anon using (true) with check (true);

drop policy if exists comments_anon_all on public.comments;
create policy comments_anon_all on public.comments
  for all to anon using (true) with check (true);

drop policy if exists members_anon_all on public.members;
create policy members_anon_all on public.members
  for all to anon using (true) with check (true);

-- 8.2 activity_log — INSERT·SELECT 만
--
-- 흔적을 지울 수 없게 하는 것이 목적이다(10.4 3번). UPDATE·DELETE 는
-- 정책을 만들지 않는다. RLS 가 켜진 테이블에서 정책이 없는 동작은 거부된다.
drop policy if exists activity_log_anon_select on public.activity_log;
create policy activity_log_anon_select on public.activity_log
  for select to anon using (true);

drop policy if exists activity_log_anon_insert on public.activity_log;
create policy activity_log_anon_insert on public.activity_log
  for insert to anon with check (true);

-- 만약 이전 실행에서 전체 허용 정책을 만들었다면 여기서 제거된다.
drop policy if exists activity_log_anon_all on public.activity_log;

-- 8.3 테이블 권한
--
-- Supabase 는 public 스키마의 새 테이블에 anon 권한을 기본으로 준다.
-- RLS 가 이미 막고 있지만, 권한 자체를 회수해 방어선을 하나 더 둔다.
-- 정책과 권한 중 하나만 실수로 풀려도 로그는 남는다.
grant  select, insert                 on public.activity_log to anon;
revoke update, delete                 on public.activity_log from anon;
grant  select, insert, update, delete on public.tasks    to anon;
grant  select, insert, update, delete on public.comments to anon;
grant  select, insert, update, delete on public.members  to anon;


-- ============================================================================
-- 9. Realtime (PRD 11장 세팅 절차 3)
-- ============================================================================
-- 구독 대상은 tasks 와 comments 다. members 와 activity_log 는 실시간
-- 반영이 필요 없다.
--
-- replica identity full 이 필요한 이유: 기본 설정에서는 UPDATE 이벤트의
-- old 값에 기본키만 담긴다. 어떤 필드가 바뀌었는지 판별해야 에코 억제와
-- 변경 하이라이트가 동작한다(10.5).

alter table public.tasks    replica identity full;
alter table public.comments replica identity full;

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime'
       and schemaname = 'public' and tablename = 'tasks'
  ) then
    alter publication supabase_realtime add table public.tasks;
  end if;

  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime'
       and schemaname = 'public' and tablename = 'comments'
  ) then
    alter publication supabase_realtime add table public.comments;
  end if;
exception
  when undefined_object then
    raise notice 'supabase_realtime 퍼블리케이션이 없습니다. 대시보드 Database > Replication 에서 tasks, comments 를 켜 주세요.';
end $$;


-- ============================================================================
-- 10. 정기 운영 작업 (PRD 11장)
-- ============================================================================
-- 자동화하지 않는다. 크론이나 Edge Function 을 붙이면 "서버 운영 없음"
-- 원칙이 무너지고, 그 자동화 자체가 인수인계 대상이 된다.
--
-- 담당자가 분기 1회 SQL Editor 에서 아래 주석을 풀어 실행한다.
-- 담당자가 지정되지 않으면 이 작업은 실행되지 않는다.
--
-- ----------------------------------------------------------------------------
-- (1) 삭제 후 30일 지난 업무 하드 삭제
--     소프트 삭제한 업무는 이 시점까지만 복구할 수 있다.
--     메모는 FK CASCADE 로 함께 지워진다.
--     활동 로그의 task_id 는 SET NULL 이 되고 task_title 로 내용은 남는다.
--
--     실행 전 대상 확인:
--     select count(*) from public.tasks
--      where deleted_at is not null and deleted_at < now() - interval '30 days';
--
--     delete from public.tasks
--      where deleted_at is not null
--        and deleted_at < now() - interval '30 days';
--
-- ----------------------------------------------------------------------------
-- (2) 90일 지난 활동 로그 삭제
--     화면에는 최근 30건만 나오지만 행은 계속 쌓인다.
--
--     delete from public.activity_log
--      where created_at < now() - interval '90 days';
--
-- ----------------------------------------------------------------------------
-- (3) CSV 전체 백업
--     앱의 CSV 내보내기로 필터를 모두 해제한 뒤 내려받아
--     부서 공유 폴더에 보관한다. 무료 티어 정책이 바뀔 때의 대비책이다.
--
-- ----------------------------------------------------------------------------
-- (4) 프로젝트 정지 여부 확인
--     Supabase 무료 티어는 7일간 접속이 없으면 프로젝트를 일시 정지한다.
--     장기 휴무 뒤에는 대시보드에서 상태를 확인한다.
-- ============================================================================
