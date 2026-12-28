-- 简课表 v3 · 大学生个人学习工作台
-- PostgreSQL / Supabase 全量初始化模板（新项目使用）。
-- 已上线老库请执行 migrations/20261205_v3_hardening.sql，不要直接重复运行本文件替代迁移。
--
-- 业务字段与客户端 SQLite v5 保持 1:1；sync_status 是客户端本地同步标记，
-- 服务端保留同名列以维持字段契约，但 sync_push_batch 会忽略客户端值并统一写为 0。

create extension if not exists "pgcrypto";

-- 1. 学期
create table if not exists public.semesters (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  name text not null,
  semester_start timestamptz not null,
  max_weeks integer not null default 25,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint semesters_pkey primary key (owner_id, id),
  constraint semesters_max_weeks_check check (max_weeks between 1 and 52),
  constraint semesters_sort_order_check check (sort_order >= 0),
  constraint semesters_sync_status_check check (sync_status in (0, 1))
);

-- 2. 学期时间段
create table if not exists public.semester_time_slots (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  semester_id text not null,
  period integer not null,
  start_time text not null,
  end_time text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint semester_time_slots_pkey primary key (owner_id, id),
  constraint semester_time_slots_period_check check (period between 1 and 48),
  constraint semester_time_slots_start_time_check
    check (start_time ~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$'),
  constraint semester_time_slots_end_time_check
    check (end_time ~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$'),
  constraint semester_time_slots_time_order_check check (end_time > start_time),
  constraint semester_time_slots_sync_status_check check (sync_status in (0, 1)),
  constraint semester_time_slots_semester_fkey
    foreign key (owner_id, semester_id)
    references public.semesters(owner_id, id) on delete cascade
);

-- 3. 课程实体（核心聚合根）
create table if not exists public.subjects (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  semester_id text not null,
  name text not null,
  teacher text not null default '',
  color_value bigint not null default 4283215696,
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint subjects_pkey primary key (owner_id, id),
  constraint subjects_semester_identity_unique unique (owner_id, semester_id, id),
  constraint subjects_sync_status_check check (sync_status in (0, 1)),
  constraint subjects_semester_fkey
    foreign key (owner_id, semester_id)
    references public.semesters(owner_id, id) on delete cascade
);

-- 4. 排课节次
create table if not exists public.schedule_slots (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  subject_id text not null,
  day integer not null,
  start_period integer not null,
  duration integer not null default 2,
  room text not null default '',
  active_weeks jsonb not null default '[]'::jsonb,
  reminder_minutes_before integer not null default 15,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint schedule_slots_pkey primary key (owner_id, id),
  constraint schedule_slots_day_check check (day between 1 and 7),
  constraint schedule_slots_start_period_check check (start_period between 1 and 48),
  constraint schedule_slots_duration_check check (duration between 1 and 48),
  constraint schedule_slots_period_range_check
    check (start_period + duration - 1 <= 48),
  constraint schedule_slots_reminder_check
    check (reminder_minutes_before between 0 and 1440),
  constraint schedule_slots_active_weeks_check
    check (jsonb_typeof(active_weeks) = 'array'),
  constraint schedule_slots_sync_status_check check (sync_status in (0, 1)),
  constraint schedule_slots_subject_fkey
    foreign key (owner_id, subject_id)
    references public.subjects(owner_id, id) on delete cascade
);

-- 5. DDL 作业与考试倒计时
create table if not exists public.task_events (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  semester_id text not null,
  subject_id text,
  kind text not null default 'ddl',
  title text not null,
  due_at timestamptz not null,
  location text not null default '',
  note text not null default '',
  is_done boolean not null default false,
  reminder_minutes_before integer not null default 60,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint task_events_pkey primary key (owner_id, id),
  constraint task_events_kind_check check (kind in ('ddl', 'exam')),
  constraint task_events_reminder_check
    check (reminder_minutes_before between 0 and 43200),
  constraint task_events_sync_status_check check (sync_status in (0, 1)),
  constraint task_events_semester_fkey
    foreign key (owner_id, semester_id)
    references public.semesters(owner_id, id) on delete cascade,
  constraint task_events_subject_semester_fkey
    foreign key (owner_id, semester_id, subject_id)
    references public.subjects(owner_id, semester_id, id)
    match simple on delete no action
);

-- 6. 轻量课程 Markdown 笔记
create table if not exists public.course_notes (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  subject_id text not null,
  title text not null,
  markdown text not null default '',
  is_pinned boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint course_notes_pkey primary key (owner_id, id),
  constraint course_notes_sync_status_check check (sync_status in (0, 1)),
  constraint course_notes_subject_fkey
    foreign key (owner_id, subject_id)
    references public.subjects(owner_id, id) on delete cascade
);

-- 7. 课程题库
create table if not exists public.quiz_questions (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  subject_id text not null,
  chapter text not null default '未分章',
  kind text not null default 'single',
  stem text not null,
  options jsonb not null default '{}'::jsonb,
  answer text not null,
  explanation text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint quiz_questions_pkey primary key (owner_id, id),
  constraint quiz_questions_kind_check
    check (kind in ('single', 'multi', 'judge', 'flashcard')),
  constraint quiz_questions_options_check
    check (jsonb_typeof(options) = 'object'),
  constraint quiz_questions_sync_status_check check (sync_status in (0, 1)),
  constraint quiz_questions_subject_fkey
    foreign key (owner_id, subject_id)
    references public.subjects(owner_id, id) on delete cascade
);

-- 8. 刷题与错题状态
create table if not exists public.quiz_attempts (
  owner_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  question_id text not null,
  is_wrong boolean not null default false,
  wrong_count integer not null default 0,
  correct_count integer not null default 0,
  last_reviewed_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  sync_status integer not null default 1,
  constraint quiz_attempts_pkey primary key (owner_id, id),
  constraint quiz_attempts_wrong_count_check check (wrong_count >= 0),
  constraint quiz_attempts_correct_count_check check (correct_count >= 0),
  constraint quiz_attempts_sync_status_check check (sync_status in (0, 1)),
  constraint quiz_attempts_question_fkey
    foreign key (owner_id, question_id)
    references public.quiz_questions(owner_id, id) on delete cascade
);

-- 9. 官方托管 AI 调用配额审计表
create table if not exists public.ai_usage_logs (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  request_id text,
  kind text not null default 'text',
  model text not null default '',
  status text not null default 'reserved',
  created_at timestamptz not null default now(),
  constraint ai_usage_logs_kind_check check (kind in ('text', 'vision')),
  constraint ai_usage_logs_status_check
    check (status in ('reserved', 'succeeded', 'refunded'))
);

-- 常用查询索引
create index if not exists idx_semesters_owner_sort
  on public.semesters (owner_id, sort_order, created_at);
drop index if exists public.idx_time_slots_semester;
create index if not exists idx_subjects_semester
  on public.subjects (owner_id, semester_id, deleted_at);
create index if not exists idx_slots_subject
  on public.schedule_slots (owner_id, subject_id, deleted_at);
create index if not exists idx_tasks_semester_due
  on public.task_events (owner_id, semester_id, due_at, deleted_at);
create index if not exists idx_tasks_subject
  on public.task_events (owner_id, subject_id)
  where subject_id is not null;
create index if not exists idx_notes_subject
  on public.course_notes (owner_id, subject_id, is_pinned, updated_at);
create index if not exists idx_quiz_subject_chapter
  on public.quiz_questions (owner_id, subject_id, chapter, deleted_at);
create index if not exists idx_attempts_question
  on public.quiz_attempts (owner_id, question_id, is_wrong);

-- 活动记录唯一性：软删除墓碑不参与唯一约束。
create unique index if not exists uq_time_slots_active_period
  on public.semester_time_slots (owner_id, semester_id, period)
  where deleted_at is null;
create unique index if not exists uq_attempts_active_question
  on public.quiz_attempts (owner_id, question_id)
  where deleted_at is null;

-- 键集分页索引：与客户端 (updated_at, id) 游标协议严格对应。
create index if not exists idx_semesters_sync_keyset
  on public.semesters (owner_id, updated_at, id);
create index if not exists idx_time_slots_sync_keyset
  on public.semester_time_slots (owner_id, updated_at, id);
create index if not exists idx_subjects_sync_keyset
  on public.subjects (owner_id, updated_at, id);
create index if not exists idx_slots_sync_keyset
  on public.schedule_slots (owner_id, updated_at, id);
create index if not exists idx_tasks_sync_keyset
  on public.task_events (owner_id, updated_at, id);
create index if not exists idx_notes_sync_keyset
  on public.course_notes (owner_id, updated_at, id);
create index if not exists idx_quiz_sync_keyset
  on public.quiz_questions (owner_id, updated_at, id);
create index if not exists idx_attempts_sync_keyset
  on public.quiz_attempts (owner_id, updated_at, id);

create index if not exists idx_ai_usage_owner_day
  on public.ai_usage_logs (owner_id, created_at desc);
create index if not exists idx_ai_usage_global_day
  on public.ai_usage_logs (created_at desc)
  where status in ('reserved', 'succeeded');
create unique index if not exists uq_ai_usage_owner_request
  on public.ai_usage_logs (owner_id, request_id)
  where request_id is not null;

-- RLS：只允许 select / insert / update，不授予物理 delete。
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
    execute format('alter table public.%I enable row level security', tbl);
    execute format('drop policy if exists owner_all on public.%I', tbl);
    execute format('drop policy if exists owner_select on public.%I', tbl);
    execute format('drop policy if exists owner_insert on public.%I', tbl);
    execute format('drop policy if exists owner_update on public.%I', tbl);
    execute format(
      'create policy owner_select on public.%I for select using (auth.uid() = owner_id)',
      tbl
    );
    execute format(
      'create policy owner_insert on public.%I for insert with check (auth.uid() = owner_id)',
      tbl
    );
    execute format(
      'create policy owner_update on public.%I for update using (auth.uid() = owner_id) with check (auth.uid() = owner_id)',
      tbl
    );
    execute format('revoke delete on public.%I from anon, authenticated', tbl);
  end loop;
end $$;

alter table public.ai_usage_logs enable row level security;
drop policy if exists owner_read_ai_usage on public.ai_usage_logs;
create policy owner_read_ai_usage on public.ai_usage_logs
  for select using (auth.uid() = owner_id);
revoke insert, update, delete on public.ai_usage_logs from anon, authenticated;

-- 服务端单调 updated_at：忽略客户端设备时钟，并保证同一行严格递增。
create or replace function public.set_server_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
  if tg_op = 'INSERT' then
    new.updated_at := clock_timestamp();
  else
    new.updated_at := greatest(
      clock_timestamp(),
      old.updated_at + interval '1 microsecond'
    );
  end if;
  return new;
end;
$$;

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
    execute format('drop trigger if exists trg_%I_server_updated_at on public.%I', tbl, tbl);
    execute format(
      'create trigger trg_%I_server_updated_at before insert or update on public.%I for each row execute function public.set_server_updated_at()',
      tbl, tbl
    );
  end loop;
end $$;

-- 条件 LWW 推送 RPC：Track B 客户端调用，SECURITY INVOKER 保持 RLS 生效。
-- p_rows 为 JSON 数组；每行可带 base_updated_at。缺少基线的已存在记录返回
-- conflict_stale，避免旧客户端无条件覆盖服务端新版本。
create or replace function public.sync_push_batch(
  p_table text,
  p_rows jsonb
)
returns table(id text, server_updated_at timestamptz, status text)
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_allowed text[] := array[
    'semesters',
    'semester_time_slots',
    'subjects',
    'schedule_slots',
    'task_events',
    'course_notes',
    'quiz_questions',
    'quiz_attempts'
  ];
  v_owner uuid := auth.uid();
  v_col_types jsonb;
  v_row jsonb;
  v_id text;
  v_base_updated_at timestamptz;
  v_server_updated_at timestamptz;
  v_new_updated_at timestamptz;
  v_typed jsonb;
  v_key text;
  v_coltype text;
  v_set text;
  v_ins_cols text;
  v_ins_vals text;
begin
  if v_owner is null then
    raise exception 'AUTH_REQUIRED' using errcode = '42501';
  end if;
  if p_table is null or not (p_table = any(v_allowed)) then
    raise exception 'TABLE_NOT_ALLOWED' using errcode = '42501';
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'ROWS_MUST_BE_ARRAY' using errcode = '22023';
  end if;
  if jsonb_array_length(p_rows) > 1000 then
    raise exception 'BATCH_TOO_LARGE' using errcode = '22023';
  end if;
  if jsonb_array_length(p_rows) = 0 then
    return;
  end if;

  -- 批量调用前一次性加载目标表的列名 -> SQL 类型映射，避免逐行逐列查询 pg_attribute。
  select coalesce(
    jsonb_object_agg(a.attname::text, format_type(a.atttypid, a.atttypmod)),
    '{}'::jsonb
  )
  into v_col_types
  from pg_attribute a
  where a.attrelid = format('public.%I', p_table)::regclass
    and a.attnum > 0
    and not a.attisdropped;

  for v_row in select value from jsonb_array_elements(p_rows)
  loop
    if jsonb_typeof(v_row) <> 'object' then
      raise exception 'ROW_MUST_BE_OBJECT' using errcode = '22023';
    end if;

    v_id := nullif(v_row->>'id', '');
    if v_id is null then
      raise exception 'ROW_ID_REQUIRED' using errcode = '23502';
    end if;

    if v_row ? 'owner_id' then
      if (v_row->>'owner_id')::uuid <> v_owner then
        raise exception 'OWNER_MISMATCH' using errcode = '42501';
      end if;
    end if;

    if v_row ? 'base_updated_at'
       and jsonb_typeof(v_row->'base_updated_at') <> 'null' then
      v_base_updated_at := nullif(v_row->>'base_updated_at', '')::timestamptz;
    else
      v_base_updated_at := null;
    end if;

    -- 服务端只信任白名单内的业务字段；owner 强制为当前用户，updated_at 由触发器生成。
    v_row := (v_row - 'base_updated_at' - 'updated_at' - 'sync_status')
      || jsonb_build_object('owner_id', v_owner, 'sync_status', 0);

    -- 加 FOR UPDATE 行锁，消除 READ COMMITTED 下的并发 TOCTOU 丢失更新（BE-03）。
    execute format(
      'select updated_at from public.%I where owner_id = $1 and id = $2 for update',
      p_table
    )
    into v_server_updated_at
    using v_owner, v_id;

    if v_server_updated_at is not null then
      if v_base_updated_at is null
         or v_server_updated_at > v_base_updated_at then
        id := v_id;
        server_updated_at := v_server_updated_at;
        status := 'conflict_stale';
        return next;
        continue;
      end if;

      execute format(
        'select to_jsonb(jsonb_populate_record(null::public.%I, $1::jsonb))',
        p_table
      )
      into v_typed
      using v_row;

      v_set := null;
      for v_key in select jsonb_object_keys(v_row)
      loop
        if v_key in ('id', 'owner_id', 'created_at', 'updated_at', 'sync_status') then
          continue;
        end if;

        v_coltype := v_col_types ->> v_key;

        if v_coltype is null then
          continue;
        end if;

        if v_coltype = 'jsonb' then
          v_set := coalesce(v_set || ', ', '')
            || format('%I = ($1::jsonb -> %L)', v_key, v_key);
        else
          v_set := coalesce(v_set || ', ', '')
            || format('%I = ($1::jsonb ->> %L)::%s', v_key, v_key, v_coltype);
        end if;
      end loop;

      if v_set is null then
        v_new_updated_at := v_server_updated_at;
      else
        begin
          execute format(
            'update public.%I set %s, sync_status = 0 where owner_id = $2 and id = $3 and updated_at = $4 returning updated_at',
            p_table, v_set
          )
          into v_new_updated_at
          using v_typed, v_owner, v_id, v_server_updated_at;
        exception when unique_violation then
          id := v_id;
          server_updated_at := v_server_updated_at;
          status := 'conflict_stale';
          return next;
          continue;
        end;

        if v_new_updated_at is null then
          id := v_id;
          server_updated_at := v_server_updated_at;
          status := 'conflict_stale';
          return next;
          continue;
        end if;
      end if;
    else
      if not (v_row ? 'created_at')
         or jsonb_typeof(v_row->'created_at') = 'null' then
        v_row := v_row || jsonb_build_object('created_at', clock_timestamp());
      end if;

      -- 按实际提供的白名单列构造显式 INSERT，未提供的列保留表级 SQL DEFAULT 而非被 jsonb_populate_record 置为 NULL（BE-07）。
      execute format(
        'select to_jsonb(jsonb_populate_record(null::public.%I, $1::jsonb))',
        p_table
      )
      into v_typed
      using v_row;

      v_ins_cols := null;
      v_ins_vals := null;
      for v_key in select jsonb_object_keys(v_row)
      loop
        if v_key = 'updated_at' then
          continue;
        end if;
        v_coltype := v_col_types ->> v_key;
        if v_coltype is null then
          continue;
        end if;
        v_ins_cols := coalesce(v_ins_cols || ', ', '') || format('%I', v_key);
        if v_coltype = 'jsonb' then
          v_ins_vals := coalesce(v_ins_vals || ', ', '')
            || format('($1::jsonb -> %L)', v_key);
        else
          v_ins_vals := coalesce(v_ins_vals || ', ', '')
            || format('($1::jsonb ->> %L)::%s', v_key, v_coltype);
        end if;
      end loop;

      begin
        execute format(
          'insert into public.%I (%s) values (%s) returning updated_at',
          p_table, v_ins_cols, v_ins_vals
        )
        into v_new_updated_at
        using v_typed;
      exception when unique_violation then
        -- 并发插入同主键或碰撞部分唯一索引（uq_time_slots_active_period / uq_attempts_active_question）
        -- 时安全降级为 conflict_stale，避免 23505 中断整批推送（BE-03 / VER-APP-02）。
        execute format(
          'select updated_at from public.%I where owner_id = $1 and id = $2',
          p_table
        )
        into v_server_updated_at
        using v_owner, v_id;

        id := v_id;
        server_updated_at := coalesce(v_server_updated_at, clock_timestamp());
        status := 'conflict_stale';
        return next;
        continue;
      end;
    end if;

    id := v_id;
    server_updated_at := v_new_updated_at;
    status := 'applied';
    return next;
  end loop;
end;
$$;

revoke all on function public.sync_push_batch(text, jsonb) from public, anon;
grant execute on function public.sync_push_batch(text, jsonb) to authenticated;

-- 原子 AI 配额预占：Edge Function 使用 service_role 调用。
-- 返回契约（与既有 RETURNS TABLE 签名 100% 兼容）：
--   - allowed = true,  log_id = <uuid>                      : 预占成功（含已退款 request_id 在额度内的重试）
--   - allowed = false, log_id = <uuid>                      : 重复的 request_id（已处于 reserved 或 succeeded），拒绝重放（调用方返回 HTTP 409）
--   - allowed = false, log_id = null, remaining_quota = 0   : 当日个人免费额度已耗尽（调用方返回 HTTP 429）
--   - allowed = false, log_id = null, remaining_quota > 0   : 当日全站总熔断上限已触发（调用方返回 HTTP 503）
drop function if exists public.reserve_ai_quota(uuid, text, text, integer, text);

create or replace function public.reserve_ai_quota(
  p_owner_id uuid,
  p_kind text,
  p_model text,
  p_daily_limit integer,
  p_request_id text default null,
  p_global_daily_limit integer default null
)
returns table(allowed boolean, log_id uuid, used_count integer, remaining_quota integer)
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_day_start timestamptz;
  v_request_id text;
  v_count integer;
  v_global_count integer;
  v_existing_id uuid;
  v_existing_status text;
  v_new_log_id uuid;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if p_owner_id is null or p_daily_limit is null or p_daily_limit < 1 then
    raise exception 'INVALID_QUOTA_INPUT' using errcode = '22023';
  end if;
  if p_global_daily_limit is not null and p_global_daily_limit < 1 then
    raise exception 'INVALID_GLOBAL_QUOTA_INPUT' using errcode = '22023';
  end if;
  if p_kind not in ('text', 'vision') then
    raise exception 'INVALID_AI_KIND' using errcode = '22023';
  end if;
  if p_model is null or length(p_model) > 200 then
    raise exception 'INVALID_AI_MODEL' using errcode = '22023';
  end if;
  if p_request_id is not null and length(p_request_id) > 128 then
    raise exception 'INVALID_REQUEST_ID' using errcode = '22023';
  end if;

  v_request_id := nullif(btrim(p_request_id), '');

  -- 固定加锁顺序（先全局锁、再单用户锁），彻底避免并发死锁。
  if p_global_daily_limit is not null then
    perform pg_advisory_xact_lock(
      hashtextextended('ai_quota:global', 0)
    );
  end if;
  perform pg_advisory_xact_lock(
    hashtextextended('ai_quota:' || p_owner_id::text, 0)
  );

  v_day_start := (
    date_trunc('day', now() at time zone 'UTC') at time zone 'UTC'
  );

  if v_request_id is not null then
    select l.id, l.status
    into v_existing_id, v_existing_status
    from public.ai_usage_logs l
    where l.owner_id = p_owner_id
      and l.request_id = v_request_id;

    if found and v_existing_status in ('reserved', 'succeeded') then
      select count(*)
      into v_count
      from public.ai_usage_logs l
      where l.owner_id = p_owner_id
        and l.created_at >= v_day_start
        and l.status in ('reserved', 'succeeded');

      allowed := false;
      log_id := v_existing_id;
      used_count := v_count;
      remaining_quota := greatest(0, p_daily_limit - v_count);
      return next;
      return;
    end if;
  end if;

  select count(*)
  into v_count
  from public.ai_usage_logs l
  where l.owner_id = p_owner_id
    and l.created_at >= v_day_start
    and l.status in ('reserved', 'succeeded');

  if v_count >= p_daily_limit then
    allowed := false;
    log_id := null;
    used_count := v_count;
    remaining_quota := 0;
    return next;
    return;
  end if;

  if p_global_daily_limit is not null then
    select count(*)
    into v_global_count
    from public.ai_usage_logs l
    where l.created_at >= v_day_start
      and l.status in ('reserved', 'succeeded');

    if v_global_count >= p_global_daily_limit then
      allowed := false;
      log_id := null;
      used_count := v_count;
      remaining_quota := greatest(1, p_daily_limit - v_count);
      return next;
      return;
    end if;
  end if;

  if v_existing_id is not null and v_existing_status = 'refunded' then
    update public.ai_usage_logs l
    set status = 'reserved',
        kind = p_kind,
        model = p_model,
        created_at = now()
    where l.id = v_existing_id
    returning l.id into v_new_log_id;
  else
    insert into public.ai_usage_logs (
      owner_id, request_id, kind, model, status
    )
    values (
      p_owner_id, v_request_id, p_kind, p_model, 'reserved'
    )
    returning id into v_new_log_id;
  end if;

  allowed := true;
  log_id := v_new_log_id;
  used_count := v_count + 1;
  remaining_quota := greatest(0, p_daily_limit - (v_count + 1));
  return next;
end;
$$;

create or replace function public.finalize_ai_quota(
  p_log_id uuid,
  p_status text
)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_current text;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if p_status not in ('succeeded', 'refunded') then
    raise exception 'INVALID_FINAL_STATUS' using errcode = '22023';
  end if;

  select l.status into v_current
  from public.ai_usage_logs l
  where l.id = p_log_id;

  if not found then
    raise exception 'AI_USAGE_LOG_NOT_FOUND' using errcode = 'P0001';
  end if;

  if v_current = 'reserved' then
    update public.ai_usage_logs l
    set status = p_status
    where l.id = p_log_id;
  elsif v_current <> p_status then
    raise exception 'AI_USAGE_LOG_ALREADY_FINALIZED' using errcode = '55000';
  end if;
end;
$$;

revoke all on function public.reserve_ai_quota(uuid, text, text, integer, text, integer) from public, anon, authenticated;
revoke all on function public.finalize_ai_quota(uuid, text) from public, anon, authenticated;
grant execute on function public.reserve_ai_quota(uuid, text, text, integer, text, integer) to service_role;
grant execute on function public.finalize_ai_quota(uuid, text) to service_role;

-- ============================================================================
-- 私有运维看板只读聚合与维护 RPC（仅授予 service_role，绝不暴露用户课表/笔记正文）
-- ============================================================================

create or replace function public.admin_dashboard_overview()
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_day_start timestamptz := (
    date_trunc('day', now() at time zone 'UTC') at time zone 'UTC'
  );
  v_users jsonb;
  v_ai jsonb;
  v_ai_series jsonb;
  v_user_series jsonb;
  v_tables jsonb;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'total', count(*),
    'today_new', count(*) filter (where created_at >= v_day_start),
    'last_7d_new', count(*) filter (where created_at >= now() - interval '7 days'),
    'confirmed', count(*) filter (where email_confirmed_at is not null),
    'banned', count(*) filter (where banned_until is not null and banned_until > now())
  )
  into v_users
  from auth.users;

  select jsonb_build_object(
    'today_active', count(*) filter (where created_at >= v_day_start and status in ('reserved', 'succeeded')),
    'today_succeeded', count(*) filter (where created_at >= v_day_start and status = 'succeeded'),
    'today_reserved', count(*) filter (where created_at >= v_day_start and status = 'reserved'),
    'today_refunded', count(*) filter (where created_at >= v_day_start and status = 'refunded'),
    'today_vision', count(*) filter (where created_at >= v_day_start and kind = 'vision' and status in ('reserved', 'succeeded')),
    'today_text', count(*) filter (where created_at >= v_day_start and kind = 'text' and status in ('reserved', 'succeeded')),
    'total_all_time', count(*) filter (where status = 'succeeded'),
    'stuck_reserved', count(*) filter (where status = 'reserved' and created_at < now() - interval '15 minutes')
  )
  into v_ai
  from public.ai_usage_logs;

  with days as (
    select generate_series(
      (date_trunc('day', now() at time zone 'UTC') - interval '13 days'),
      date_trunc('day', now() at time zone 'UTC'),
      interval '1 day'
    ) at time zone 'UTC' as day_start
  )
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'day', to_char(d.day_start at time zone 'UTC', 'MM-DD'),
      'succeeded', coalesce(s.succeeded, 0),
      'refunded', coalesce(s.refunded, 0),
      'vision', coalesce(s.vision, 0),
      'text', coalesce(s.text_cnt, 0)
    ) order by d.day_start
  ), '[]'::jsonb)
  into v_ai_series
  from days d
  left join lateral (
    select
      count(*) filter (where l.status = 'succeeded') as succeeded,
      count(*) filter (where l.status = 'refunded') as refunded,
      count(*) filter (where l.kind = 'vision' and l.status in ('reserved', 'succeeded')) as vision,
      count(*) filter (where l.kind = 'text' and l.status in ('reserved', 'succeeded')) as text_cnt
    from public.ai_usage_logs l
    where l.created_at >= d.day_start
      and l.created_at < d.day_start + interval '1 day'
  ) s on true;

  with days as (
    select generate_series(
      (date_trunc('day', now() at time zone 'UTC') - interval '13 days'),
      date_trunc('day', now() at time zone 'UTC'),
      interval '1 day'
    ) at time zone 'UTC' as day_start
  )
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'day', to_char(d.day_start at time zone 'UTC', 'MM-DD'),
      'count', coalesce(u.cnt, 0)
    ) order by d.day_start
  ), '[]'::jsonb)
  into v_user_series
  from days d
  left join lateral (
    select count(*) as cnt
    from auth.users au
    where au.created_at >= d.day_start
      and au.created_at < d.day_start + interval '1 day'
  ) u on true;

  select jsonb_build_array(
    (select jsonb_build_object('name', 'semesters', 'label', '学期', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.semesters),
    (select jsonb_build_object('name', 'semester_time_slots', 'label', '作息时间', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.semester_time_slots),
    (select jsonb_build_object('name', 'subjects', 'label', '课程', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.subjects),
    (select jsonb_build_object('name', 'schedule_slots', 'label', '排课节次', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.schedule_slots),
    (select jsonb_build_object('name', 'task_events', 'label', 'DDL / 考试', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.task_events),
    (select jsonb_build_object('name', 'course_notes', 'label', '课程速记', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.course_notes),
    (select jsonb_build_object('name', 'quiz_questions', 'label', '题库题目', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.quiz_questions),
    (select jsonb_build_object('name', 'quiz_attempts', 'label', '刷题记录', 'active_rows', count(*) filter (where deleted_at is null), 'deleted_rows', count(*) filter (where deleted_at is not null)) from public.quiz_attempts)
  )
  into v_tables;

  return jsonb_build_object(
    'generated_at', now(),
    'users', v_users,
    'ai', v_ai || jsonb_build_object('daily_series_14d', v_ai_series),
    'users_series_14d', v_user_series,
    'tables', v_tables
  );
end;
$$;

create or replace function public.admin_list_users(
  p_query text default '',
  p_limit integer default 50,
  p_offset integer default 0
)
returns table(
  id uuid,
  email text,
  created_at timestamptz,
  last_sign_in_at timestamptz,
  email_confirmed_at timestamptz,
  banned_until timestamptz,
  today_ai_used bigint,
  total_ai_used bigint,
  active_records bigint
)
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_day_start timestamptz := (
    date_trunc('day', now() at time zone 'UTC') at time zone 'UTC'
  );
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 200);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
  v_pattern text := case
    when v_q is null then null
    else '%' || regexp_replace(v_q, '([%_\\])', '\\\1', 'g') || '%'
  end;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  return query
  select
    u.id,
    coalesce(u.email, '')::text as email,
    u.created_at,
    u.last_sign_in_at,
    u.email_confirmed_at,
    u.banned_until,
    coalesce((
      select count(*)
      from public.ai_usage_logs l
      where l.owner_id = u.id
        and l.created_at >= v_day_start
        and l.status in ('reserved', 'succeeded')
    ), 0)::bigint as today_ai_used,
    coalesce((
      select count(*)
      from public.ai_usage_logs l
      where l.owner_id = u.id
        and l.status = 'succeeded'
    ), 0)::bigint as total_ai_used,
    (
      coalesce((select count(*) from public.semesters t where t.owner_id = u.id and t.deleted_at is null), 0) +
      coalesce((select count(*) from public.subjects t where t.owner_id = u.id and t.deleted_at is null), 0) +
      coalesce((select count(*) from public.schedule_slots t where t.owner_id = u.id and t.deleted_at is null), 0) +
      coalesce((select count(*) from public.task_events t where t.owner_id = u.id and t.deleted_at is null), 0) +
      coalesce((select count(*) from public.course_notes t where t.owner_id = u.id and t.deleted_at is null), 0) +
      coalesce((select count(*) from public.quiz_questions t where t.owner_id = u.id and t.deleted_at is null), 0)
    )::bigint as active_records
  from auth.users u
  where v_pattern is null
     or coalesce(u.email, '') ilike v_pattern escape '\'
     or u.id::text ilike v_pattern escape '\'
  order by u.created_at desc
  limit v_limit
  offset v_offset;
end;
$$;

drop function if exists public.admin_list_ai_logs(text, text, integer);

create or replace function public.admin_list_ai_logs(
  p_status text default null,
  p_kind text default null,
  p_limit integer default 100,
  p_offset integer default 0,
  p_query text default ''
)
returns table(
  id uuid,
  owner_id uuid,
  email text,
  request_id text,
  kind text,
  model text,
  status text,
  created_at timestamptz
)
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 100), 1), 300);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_status text := nullif(btrim(coalesce(p_status, '')), '');
  v_kind text := nullif(btrim(coalesce(p_kind, '')), '');
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
  v_pattern text := case
    when v_q is null then null
    else '%' || regexp_replace(v_q, '([%_\\])', '\\\1', 'g') || '%'
  end;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  return query
  select
    l.id,
    l.owner_id,
    coalesce(u.email, '')::text as email,
    coalesce(l.request_id, '')::text as request_id,
    l.kind,
    l.model,
    l.status,
    l.created_at
  from public.ai_usage_logs l
  left join auth.users u on u.id = l.owner_id
  where (v_status is null or l.status = v_status)
    and (v_kind is null or l.kind = v_kind)
    and (
      v_pattern is null
      or coalesce(u.email, '') ilike v_pattern escape '\'
      or coalesce(l.request_id, '') ilike v_pattern escape '\'
      or l.owner_id::text ilike v_pattern escape '\'
      or coalesce(l.model, '') ilike v_pattern escape '\'
    )
  order by l.created_at desc
  limit v_limit
  offset v_offset;
end;
$$;

create or replace function public.admin_refund_stuck_ai_reservations(
  p_older_than_minutes integer default 15
)
returns integer
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_minutes integer := least(greatest(coalesce(p_older_than_minutes, 15), 1), 1440);
  v_updated integer;
begin
  if current_setting('role', true) in ('anon', 'authenticated')
     or (
       session_user = 'authenticator'
       and coalesce(current_setting('role', true), '') <> 'service_role'
     )
     or (
       nullif(current_setting('request.jwt.claim.role', true), '') is not null
       and current_setting('request.jwt.claim.role', true) <> 'service_role'
     ) then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  update public.ai_usage_logs
  set status = 'refunded'
  where status = 'reserved'
    and created_at < now() - make_interval(mins => v_minutes);
  get diagnostics v_updated = row_count;
  return v_updated;
end;
$$;

revoke all on function public.admin_dashboard_overview() from public, anon, authenticated;
revoke all on function public.admin_list_users(text, integer, integer) from public, anon, authenticated;
revoke all on function public.admin_list_ai_logs(text, text, integer, integer, text) from public, anon, authenticated;
revoke all on function public.admin_refund_stuck_ai_reservations(integer) from public, anon, authenticated;
grant execute on function public.admin_dashboard_overview() to service_role;
grant execute on function public.admin_list_users(text, integer, integer) to service_role;
grant execute on function public.admin_list_ai_logs(text, text, integer, integer, text) to service_role;
grant execute on function public.admin_refund_stuck_ai_reservations(integer) to service_role;
