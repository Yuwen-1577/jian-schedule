-- 简课表 v3 安全升级迁移
-- 适用：从旧版 Supabase schema（单列 id 主键、无复合外键/CHECK/触发器）升级。
-- 执行前请备份数据库。迁移开启单事务，失败整体回滚。

begin;

create extension if not exists "pgcrypto";

-- 1. 补齐与客户端 SQLite v5 1:1 的本地同步标记列。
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
    execute format(
      'alter table public.%I add column if not exists sync_status integer not null default 1',
      tbl
    );
  end loop;
end $$;

-- 2. 扩展 AI 配额审计表；历史记录视为已成功用量。
alter table public.ai_usage_logs
  add column if not exists request_id text;
alter table public.ai_usage_logs
  add column if not exists status text;
update public.ai_usage_logs set status = 'succeeded' where status is null;
alter table public.ai_usage_logs
  alter column status set default 'reserved';
alter table public.ai_usage_logs
  alter column status set not null;

-- 3. 清理重复活动记录（保留最新一条，其余转墓碑）。
with ranked as (
  select
    owner_id,
    id,
    row_number() over (
      partition by owner_id, semester_id, period
      order by updated_at desc, id desc
    ) as rn
  from public.semester_time_slots
  where deleted_at is null
)
update public.semester_time_slots t
set deleted_at = coalesce(t.deleted_at, clock_timestamp()),
    updated_at = clock_timestamp()
from ranked r
where t.owner_id = r.owner_id
  and t.id = r.id
  and r.rn > 1;

with ranked as (
  select
    owner_id,
    id,
    row_number() over (
      partition by owner_id, question_id
      order by updated_at desc, id desc
    ) as rn
  from public.quiz_attempts
  where deleted_at is null
)
update public.quiz_attempts a
set deleted_at = coalesce(a.deleted_at, clock_timestamp()),
    updated_at = clock_timestamp()
from ranked r
where a.owner_id = r.owner_id
  and a.id = r.id
  and r.rn > 1;

-- 4. 清理跨账号/缺失父记录的孤儿；任务课程归属不一致时保留任务并清空 subject_id。
delete from public.semester_time_slots c
where not exists (
  select 1 from public.semesters p
  where p.owner_id = c.owner_id and p.id = c.semester_id
);

delete from public.subjects c
where not exists (
  select 1 from public.semesters p
  where p.owner_id = c.owner_id and p.id = c.semester_id
);

delete from public.schedule_slots c
where not exists (
  select 1 from public.subjects p
  where p.owner_id = c.owner_id and p.id = c.subject_id
);

delete from public.task_events c
where not exists (
  select 1 from public.semesters p
  where p.owner_id = c.owner_id and p.id = c.semester_id
);

update public.task_events c
set subject_id = null,
    updated_at = clock_timestamp()
where c.subject_id is not null
  and not exists (
    select 1
    from public.subjects p
    where p.owner_id = c.owner_id
      and p.semester_id = c.semester_id
      and p.id = c.subject_id
  );

delete from public.course_notes c
where not exists (
  select 1 from public.subjects p
  where p.owner_id = c.owner_id and p.id = c.subject_id
);

delete from public.quiz_questions c
where not exists (
  select 1 from public.subjects p
  where p.owner_id = c.owner_id and p.id = c.subject_id
);

delete from public.quiz_attempts c
where not exists (
  select 1 from public.quiz_questions p
  where p.owner_id = c.owner_id and p.id = c.question_id
);

-- 5. 若仍有无法安全自动修复的越界数据，立即失败并要求人工处理。
do $$
begin
  if exists (
    select 1 from public.semesters
    where max_weeks not between 1 and 52 or sort_order < 0
  ) then
    raise exception 'INVALID_SEMESTER_DATA: max_weeks/sort_order out of range';
  end if;

  if exists (
    select 1 from public.semester_time_slots
    where period not between 1 and 48
       or start_time !~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$'
       or end_time !~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$'
       or end_time <= start_time
  ) then
    raise exception 'INVALID_TIME_SLOT_DATA: period/time invalid';
  end if;

  if exists (
    select 1 from public.schedule_slots
    where day not between 1 and 7
       or start_period not between 1 and 48
       or duration not between 1 and 48
       or start_period + duration - 1 > 48
       or reminder_minutes_before not between 0 and 1440
       or jsonb_typeof(active_weeks) <> 'array'
  ) then
    raise exception 'INVALID_SCHEDULE_SLOT_DATA: schedule fields invalid';
  end if;

  if exists (
    select 1 from public.task_events
    where kind not in ('ddl', 'exam')
       or reminder_minutes_before not between 0 and 43200
  ) then
    raise exception 'INVALID_TASK_EVENT_DATA: kind/reminder invalid';
  end if;

  if exists (
    select 1 from public.quiz_questions
    where kind not in ('single', 'multi', 'judge', 'flashcard')
       or jsonb_typeof(options) <> 'object'
  ) then
    raise exception 'INVALID_QUIZ_QUESTION_DATA: kind/options invalid';
  end if;

  if exists (
    select 1 from public.quiz_attempts
    where wrong_count < 0 or correct_count < 0
  ) then
    raise exception 'INVALID_QUIZ_ATTEMPT_DATA: negative counters';
  end if;
end $$;

-- 6. 删除旧单列外键和主键，随后建立复合主键/外键。
alter table public.semester_time_slots
  drop constraint if exists semester_time_slots_semester_id_fkey;
alter table public.subjects
  drop constraint if exists subjects_semester_id_fkey;
alter table public.schedule_slots
  drop constraint if exists schedule_slots_subject_id_fkey;
alter table public.task_events
  drop constraint if exists task_events_semester_id_fkey;
alter table public.task_events
  drop constraint if exists task_events_subject_id_fkey;
alter table public.course_notes
  drop constraint if exists course_notes_subject_id_fkey;
alter table public.quiz_questions
  drop constraint if exists quiz_questions_subject_id_fkey;
alter table public.quiz_attempts
  drop constraint if exists quiz_attempts_question_id_fkey;

alter table public.semesters drop constraint if exists semesters_pkey;
alter table public.semester_time_slots drop constraint if exists semester_time_slots_pkey;
alter table public.subjects drop constraint if exists subjects_pkey;
alter table public.schedule_slots drop constraint if exists schedule_slots_pkey;
alter table public.task_events drop constraint if exists task_events_pkey;
alter table public.course_notes drop constraint if exists course_notes_pkey;
alter table public.quiz_questions drop constraint if exists quiz_questions_pkey;
alter table public.quiz_attempts drop constraint if exists quiz_attempts_pkey;

alter table public.semesters
  add constraint semesters_pkey primary key (owner_id, id);
alter table public.semester_time_slots
  add constraint semester_time_slots_pkey primary key (owner_id, id);
alter table public.subjects
  add constraint subjects_pkey primary key (owner_id, id);
alter table public.subjects
  add constraint subjects_semester_identity_unique unique (owner_id, semester_id, id);
alter table public.schedule_slots
  add constraint schedule_slots_pkey primary key (owner_id, id);
alter table public.task_events
  add constraint task_events_pkey primary key (owner_id, id);
alter table public.course_notes
  add constraint course_notes_pkey primary key (owner_id, id);
alter table public.quiz_questions
  add constraint quiz_questions_pkey primary key (owner_id, id);
alter table public.quiz_attempts
  add constraint quiz_attempts_pkey primary key (owner_id, id);

alter table public.semester_time_slots
  add constraint semester_time_slots_semester_fkey
  foreign key (owner_id, semester_id)
  references public.semesters(owner_id, id) on delete cascade;
alter table public.subjects
  add constraint subjects_semester_fkey
  foreign key (owner_id, semester_id)
  references public.semesters(owner_id, id) on delete cascade;
alter table public.schedule_slots
  add constraint schedule_slots_subject_fkey
  foreign key (owner_id, subject_id)
  references public.subjects(owner_id, id) on delete cascade;
alter table public.task_events
  add constraint task_events_semester_fkey
  foreign key (owner_id, semester_id)
  references public.semesters(owner_id, id) on delete cascade;
alter table public.task_events
  add constraint task_events_subject_semester_fkey
  foreign key (owner_id, semester_id, subject_id)
  references public.subjects(owner_id, semester_id, id)
  match simple on delete no action;
alter table public.course_notes
  add constraint course_notes_subject_fkey
  foreign key (owner_id, subject_id)
  references public.subjects(owner_id, id) on delete cascade;
alter table public.quiz_questions
  add constraint quiz_questions_subject_fkey
  foreign key (owner_id, subject_id)
  references public.subjects(owner_id, id) on delete cascade;
alter table public.quiz_attempts
  add constraint quiz_attempts_question_fkey
  foreign key (owner_id, question_id)
  references public.quiz_questions(owner_id, id) on delete cascade;

-- 7. CHECK 约束。
alter table public.semesters drop constraint if exists semesters_max_weeks_check;
alter table public.semesters add constraint semesters_max_weeks_check
  check (max_weeks between 1 and 52);
alter table public.semesters drop constraint if exists semesters_sort_order_check;
alter table public.semesters add constraint semesters_sort_order_check
  check (sort_order >= 0);

alter table public.semester_time_slots drop constraint if exists semester_time_slots_period_check;
alter table public.semester_time_slots add constraint semester_time_slots_period_check
  check (period between 1 and 48);
alter table public.semester_time_slots drop constraint if exists semester_time_slots_start_time_check;
alter table public.semester_time_slots add constraint semester_time_slots_start_time_check
  check (start_time ~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$');
alter table public.semester_time_slots drop constraint if exists semester_time_slots_end_time_check;
alter table public.semester_time_slots add constraint semester_time_slots_end_time_check
  check (end_time ~ '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$');
alter table public.semester_time_slots drop constraint if exists semester_time_slots_time_order_check;
alter table public.semester_time_slots add constraint semester_time_slots_time_order_check
  check (end_time > start_time);

alter table public.schedule_slots drop constraint if exists schedule_slots_day_check;
alter table public.schedule_slots add constraint schedule_slots_day_check
  check (day between 1 and 7);
alter table public.schedule_slots drop constraint if exists schedule_slots_start_period_check;
alter table public.schedule_slots add constraint schedule_slots_start_period_check
  check (start_period between 1 and 48);
alter table public.schedule_slots drop constraint if exists schedule_slots_duration_check;
alter table public.schedule_slots add constraint schedule_slots_duration_check
  check (duration between 1 and 48);
alter table public.schedule_slots drop constraint if exists schedule_slots_period_range_check;
alter table public.schedule_slots add constraint schedule_slots_period_range_check
  check (start_period + duration - 1 <= 48);
alter table public.schedule_slots drop constraint if exists schedule_slots_reminder_check;
alter table public.schedule_slots add constraint schedule_slots_reminder_check
  check (reminder_minutes_before between 0 and 1440);
alter table public.schedule_slots drop constraint if exists schedule_slots_active_weeks_check;
alter table public.schedule_slots add constraint schedule_slots_active_weeks_check
  check (jsonb_typeof(active_weeks) = 'array');

alter table public.task_events drop constraint if exists task_events_kind_check;
alter table public.task_events add constraint task_events_kind_check
  check (kind in ('ddl', 'exam'));
alter table public.task_events drop constraint if exists task_events_reminder_check;
alter table public.task_events add constraint task_events_reminder_check
  check (reminder_minutes_before between 0 and 43200);

alter table public.quiz_questions drop constraint if exists quiz_questions_kind_check;
alter table public.quiz_questions add constraint quiz_questions_kind_check
  check (kind in ('single', 'multi', 'judge', 'flashcard'));
alter table public.quiz_questions drop constraint if exists quiz_questions_options_check;
alter table public.quiz_questions add constraint quiz_questions_options_check
  check (jsonb_typeof(options) = 'object');

alter table public.quiz_attempts drop constraint if exists quiz_attempts_wrong_count_check;
alter table public.quiz_attempts add constraint quiz_attempts_wrong_count_check
  check (wrong_count >= 0);
alter table public.quiz_attempts drop constraint if exists quiz_attempts_correct_count_check;
alter table public.quiz_attempts add constraint quiz_attempts_correct_count_check
  check (correct_count >= 0);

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
    execute format('alter table public.%I drop constraint if exists %I', tbl, tbl || '_sync_status_check');
    execute format(
      'alter table public.%I add constraint %I check (sync_status in (0, 1))',
      tbl, tbl || '_sync_status_check'
    );
  end loop;
end $$;

alter table public.ai_usage_logs drop constraint if exists ai_usage_logs_kind_check;
alter table public.ai_usage_logs add constraint ai_usage_logs_kind_check
  check (kind in ('text', 'vision'));
alter table public.ai_usage_logs drop constraint if exists ai_usage_logs_status_check;
alter table public.ai_usage_logs add constraint ai_usage_logs_status_check
  check (status in ('reserved', 'succeeded', 'refunded'));

-- 8. 唯一约束与查询/键集分页索引。
create unique index if not exists uq_time_slots_active_period
  on public.semester_time_slots (owner_id, semester_id, period)
  where deleted_at is null;
create unique index if not exists uq_attempts_active_question
  on public.quiz_attempts (owner_id, question_id)
  where deleted_at is null;
create unique index if not exists uq_ai_usage_owner_request
  on public.ai_usage_logs (owner_id, request_id)
  where request_id is not null;

create index if not exists idx_semesters_owner_sort
  on public.semesters (owner_id, sort_order, created_at);
create index if not exists idx_time_slots_semester
  on public.semester_time_slots (owner_id, semester_id, period)
  where deleted_at is null;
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
create index if not exists idx_ai_usage_owner_day
  on public.ai_usage_logs (owner_id, created_at desc);

-- 移除旧版两列同步索引，避免与键集分页索引重复维护。
drop index if exists public.idx_semesters_sync;
drop index if exists public.idx_time_slots_sync;
drop index if exists public.idx_subjects_sync;
drop index if exists public.idx_slots_sync;
drop index if exists public.idx_tasks_sync;
drop index if exists public.idx_notes_sync;
drop index if exists public.idx_quiz_sync;
drop index if exists public.idx_attempts_sync;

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

-- 9. RLS：撤销旧 for all 策略，只保留 select/insert/update。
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

-- 10. 服务端单调 updated_at 触发器。
-- 老库可能曾被客户端写入未来时间；先钳制到当前服务端时间，避免污染键集游标。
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
    execute format(
      'update public.%I set updated_at = least(updated_at, clock_timestamp()) where updated_at > clock_timestamp()',
      tbl
    );
  end loop;
end $$;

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
  v_row jsonb;
  v_id text;
  v_base_updated_at timestamptz;
  v_server_updated_at timestamptz;
  v_new_updated_at timestamptz;
  v_typed jsonb;
  v_key text;
  v_coltype text;
  v_set text;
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

    execute format(
      'select updated_at from public.%I where owner_id = $1 and id = $2',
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

        select format_type(a.atttypid, a.atttypmod)
        into v_coltype
        from pg_attribute a
        where a.attrelid = format('public.%I', p_table)::regclass
          and a.attname = v_key
          and a.attnum > 0
          and not a.attisdropped;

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
        execute format(
          'update public.%I set %s, sync_status = 0 where owner_id = $2 and id = $3 returning updated_at',
          p_table, v_set
        )
        into v_new_updated_at
        using v_typed, v_owner, v_id;

        if v_new_updated_at is null then
          raise exception 'ROW_UPDATE_FAILED' using errcode = 'P0001';
        end if;
      end if;
    else
      if not (v_row ? 'created_at')
         or jsonb_typeof(v_row->'created_at') = 'null' then
        v_row := v_row || jsonb_build_object('created_at', clock_timestamp());
      end if;

      execute format(
        'insert into public.%I select (jsonb_populate_record(null::public.%I, $1::jsonb)).* returning updated_at',
        p_table, p_table
      )
      into v_new_updated_at
      using v_row;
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
create or replace function public.reserve_ai_quota(
  p_owner_id uuid,
  p_kind text,
  p_model text,
  p_daily_limit integer,
  p_request_id text default null
)
returns table(allowed boolean, log_id uuid, used_count integer, remaining_quota integer)
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_day_start timestamptz;
  v_count integer;
  v_existing_id uuid;
  v_existing_status text;
  v_new_log_id uuid;
begin
  if p_owner_id is null or p_daily_limit < 1 then
    raise exception 'INVALID_QUOTA_INPUT' using errcode = '22023';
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

  perform pg_advisory_xact_lock(
    hashtextextended('ai_quota:' || p_owner_id::text, 0)
  );

  v_day_start := (
    date_trunc('day', now() at time zone 'UTC') at time zone 'UTC'
  );

  if p_request_id is not null then
    select l.id, l.status
    into v_existing_id, v_existing_status
    from public.ai_usage_logs l
    where l.owner_id = p_owner_id
      and l.request_id = p_request_id;

    if found and v_existing_status in ('reserved', 'succeeded') then
      select count(*)
      into v_count
      from public.ai_usage_logs l
      where l.owner_id = p_owner_id
        and l.created_at >= v_day_start
        and l.status in ('reserved', 'succeeded');

      allowed := true;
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
      p_owner_id, p_request_id, p_kind, p_model, 'reserved'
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

revoke all on function public.reserve_ai_quota(uuid, text, text, integer, text) from public, anon, authenticated;
revoke all on function public.finalize_ai_quota(uuid, text) from public, anon, authenticated;
grant execute on function public.reserve_ai_quota(uuid, text, text, integer, text) to service_role;
grant execute on function public.finalize_ai_quota(uuid, text) to service_role;

commit;
