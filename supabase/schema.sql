-- 简课表 v3 · 大学生个人学习工作台
-- 云端 PostgreSQL / Supabase 建表与行级安全隔离 (RLS) 模板
-- 字段命名与客户端 SQLite v5 (lib/services/database_schema.dart) 保持 1:1 严格一致。

create extension if not exists "pgcrypto";

-- 1. 学期
create table if not exists public.semesters (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null,
  semester_start timestamptz not null,
  max_weeks integer not null default 25,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 2. 学期时间段
create table if not exists public.semester_time_slots (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  semester_id text not null references public.semesters(id) on delete cascade,
  period integer not null,
  start_time text not null,
  end_time text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 3. 课程实体（核心聚合根）
create table if not exists public.subjects (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  semester_id text not null references public.semesters(id) on delete cascade,
  name text not null,
  teacher text not null default '',
  color_value bigint not null default 4283215696,
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 4. 排课节次
create table if not exists public.schedule_slots (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  subject_id text not null references public.subjects(id) on delete cascade,
  day integer not null,
  start_period integer not null,
  duration integer not null default 2,
  room text not null default '',
  active_weeks jsonb not null default '[]'::jsonb,
  reminder_minutes_before integer not null default 15,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 5. DDL 作业与考试倒计时
create table if not exists public.task_events (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  semester_id text not null references public.semesters(id) on delete cascade,
  subject_id text references public.subjects(id) on delete set null,
  kind text not null default 'ddl',
  title text not null,
  due_at timestamptz not null,
  location text not null default '',
  note text not null default '',
  is_done boolean not null default false,
  reminder_minutes_before integer not null default 60,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 6. 轻量课程 Markdown 笔记
create table if not exists public.course_notes (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  subject_id text not null references public.subjects(id) on delete cascade,
  title text not null,
  markdown text not null default '',
  is_pinned boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 7. 课程题库（单选/多选/判断/问答闪卡）
create table if not exists public.quiz_questions (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  subject_id text not null references public.subjects(id) on delete cascade,
  chapter text not null default '未分章',
  kind text not null default 'single',
  stem text not null,
  options jsonb not null default '{}'::jsonb,
  answer text not null,
  explanation text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 8. 刷题与错题状态
create table if not exists public.quiz_attempts (
  id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  question_id text not null references public.quiz_questions(id) on delete cascade,
  is_wrong boolean not null default false,
  wrong_count integer not null default 0,
  correct_count integer not null default 0,
  last_reviewed_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- 增量同步核心索引：(owner_id, updated_at)
create index if not exists idx_semesters_sync on public.semesters (owner_id, updated_at);
create index if not exists idx_time_slots_sync on public.semester_time_slots (owner_id, updated_at);
create index if not exists idx_subjects_sync on public.subjects (owner_id, updated_at);
create index if not exists idx_slots_sync on public.schedule_slots (owner_id, updated_at);
create index if not exists idx_tasks_sync on public.task_events (owner_id, updated_at);
create index if not exists idx_notes_sync on public.course_notes (owner_id, updated_at);
create index if not exists idx_quiz_sync on public.quiz_questions (owner_id, updated_at);
create index if not exists idx_attempts_sync on public.quiz_attempts (owner_id, updated_at);

-- 行级安全策略 (RLS)：每个账号只能读写属于自己的数据
do $$
declare
  tbl text;
begin
  foreach tbl in array array[
    'semesters',
    'semester_time_slots',
    'subjects',
    'schedule_slots',
    'task_events',
    'course_notes',
    'quiz_questions',
    'quiz_attempts'
  ] loop
    execute format('alter table public.%I enable row level security;', tbl);
    execute format('drop policy if exists "owner_all" on public.%I;', tbl);
    execute format(
      'create policy "owner_all" on public.%I for all using (auth.uid() = owner_id) with check (auth.uid() = owner_id);',
      tbl
    );
  end loop;
end $$;

-- 9. 官方托管 AI 调用配额审计表（仅服务端 Edge Function 使用 service_role 写入，客户端只读本人记录）
create table if not exists public.ai_usage_logs (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  kind text not null default 'text',
  model text not null default '',
  created_at timestamptz not null default now()
);

create index if not exists idx_ai_usage_owner_day
  on public.ai_usage_logs (owner_id, created_at desc);

alter table public.ai_usage_logs enable row level security;
drop policy if exists "owner_read_ai_usage" on public.ai_usage_logs;
create policy "owner_read_ai_usage" on public.ai_usage_logs
  for select using (auth.uid() = owner_id);
