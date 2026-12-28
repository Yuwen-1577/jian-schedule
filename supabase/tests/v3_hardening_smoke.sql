-- 简课表 V3 Supabase 加固自检
-- 用法：在 Supabase SQL Editor 或本地 PostgreSQL 以 postgres/service_role 运行。
-- 脚本开启单事务并最终 ROLLBACK，不保留测试用户、业务数据或配额记录。

begin;

create or replace function pg_temp.assert_true(condition boolean, message text)
returns void
language plpgsql
as $$
begin
  if condition is distinct from true then
    raise exception 'ASSERTION_FAILED: %', message;
  end if;
end;
$$;

-- 0. 创建两个固定测试账号；ROLLBACK 后自动消失。
insert into auth.users (id, email, aud, role, created_at, updated_at)
values
  ('00000000-0000-4000-8000-0000000000a1', 'track-a2-a@example.invalid', 'authenticated', 'authenticated', now(), now()),
  ('00000000-0000-4000-8000-0000000000b2', 'track-a2-b@example.invalid', 'authenticated', 'authenticated', now(), now())
on conflict (id) do nothing;

-- 1. 复合主键：不同 owner 可使用相同 id='default'。
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-4000-8000-0000000000a1';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-0000000000a1","role":"authenticated"}';

do $$
begin
  insert into public.semesters (
    owner_id, id, name, semester_start, max_weeks, sort_order
  ) values
    (auth.uid(), 'default', 'A 默认学期', '2026-09-01T00:00:00Z', 25, 0),
    (auth.uid(), 'sem-only-a', '仅属于 A 的学期', '2026-09-01T00:00:00Z', 25, 1);
end;
$$;

set local request.jwt.claim.sub = '00000000-0000-4000-8000-0000000000b2';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-0000000000b2","role":"authenticated"}';

do $$
begin
  insert into public.semesters (
    owner_id, id, name, semester_start, max_weeks, sort_order
  ) values (
    auth.uid(), 'default', 'B 默认学期', '2026-09-01T00:00:00Z', 25, 0
  );

  perform pg_temp.assert_true(
    exists (
      select 1 from public.semesters
      where owner_id = auth.uid() and id = 'default'
    ),
    'owner B 无法创建 id=default 的学期'
  );
end;
$$;

reset role;

-- 2. 跨账号子表外键必须被拒绝（B 引用 A 真实存在的 sem-only-a 学期）。
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-4000-8000-0000000000b2';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-0000000000b2","role":"authenticated"}';

do $$
begin
  begin
    insert into public.subjects (
      owner_id, id, semester_id, name
    ) values (
      auth.uid(), 'cross-owner-subject',
      'sem-only-a',
      '跨账号课程'
    );
    raise exception 'EXPECTED_FOREIGN_KEY_VIOLATION';
  exception when foreign_key_violation then
    null;
  end;
end;
$$;

reset role;

-- 3. 准备同账号多学期数据，验证任务复合外键。
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-4000-8000-0000000000a1';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-0000000000a1","role":"authenticated"}';

do $$
begin
  insert into public.semesters (
    owner_id, id, name, semester_start, max_weeks, sort_order
  ) values
    (auth.uid(), 'sem-a1', 'A1', '2026-09-01T00:00:00Z', 25, 1),
    (auth.uid(), 'sem-a2', 'A2', '2027-02-01T00:00:00Z', 25, 2);

  insert into public.subjects (
    owner_id, id, semester_id, name
  ) values (
    auth.uid(), 'subject-a1', 'sem-a1', 'A1 课程'
  );
end;
$$;

do $$
begin
  begin
    insert into public.task_events (
      owner_id, id, semester_id, subject_id, kind, title, due_at
    ) values (
      auth.uid(), 'task-cross-semester', 'sem-a2', 'subject-a1',
      'ddl', '跨学期任务', now()
    );
    raise exception 'EXPECTED_FOREIGN_KEY_VIOLATION';
  exception when foreign_key_violation then
    null;
  end;

  insert into public.task_events (
    owner_id, id, semester_id, subject_id, kind, title, due_at
  ) values (
    auth.uid(), 'task-null-subject', 'sem-a2', null,
    'ddl', '无课程任务', now()
  );

  perform pg_temp.assert_true(
    exists (
      select 1 from public.task_events
      where owner_id = auth.uid() and id = 'task-null-subject' and subject_id is null
    ),
    'subject_id IS NULL 的跨学期任务应被允许'
  );
end;
$$;

reset role;

-- 4. 活动记录部分唯一索引：重复拒绝，软删除后允许重建。
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-4000-8000-0000000000a1';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-0000000000a1","role":"authenticated"}';

do $$
begin
  insert into public.semester_time_slots (
    owner_id, id, semester_id, period, start_time, end_time
  ) values (
    auth.uid(), 'ts-a1-1', 'sem-a1', 1, '08:00', '08:45'
  );

  begin
    insert into public.semester_time_slots (
      owner_id, id, semester_id, period, start_time, end_time
    ) values (
      auth.uid(), 'ts-a1-1-duplicate', 'sem-a1', 1, '08:00', '08:45'
    );
    raise exception 'EXPECTED_UNIQUE_VIOLATION';
  exception when unique_violation then
    null;
  end;

  update public.semester_time_slots
  set deleted_at = now()
  where owner_id = auth.uid() and id = 'ts-a1-1';

  insert into public.semester_time_slots (
    owner_id, id, semester_id, period, start_time, end_time
  ) values (
    auth.uid(), 'ts-a1-1-rebuilt', 'sem-a1', 1, '08:00', '08:45'
  );

  perform pg_temp.assert_true(
    exists (
      select 1 from public.semester_time_slots
      where owner_id = auth.uid() and id = 'ts-a1-1-rebuilt' and deleted_at is null
    ),
    '软删除后应允许重建同节次时间段'
  );
end;
$$;

do $$
begin
  insert into public.quiz_questions (
    owner_id, id, subject_id, kind, stem, options, answer
  ) values (
    auth.uid(), 'question-a1', 'subject-a1', 'single', '测试题', '{"A":"正确"}', 'A'
  );

  insert into public.quiz_attempts (
    owner_id, id, question_id, is_wrong, wrong_count, correct_count, last_reviewed_at
  ) values (
    auth.uid(), 'attempt-a1', 'question-a1', false, 0, 1, now()
  );

  begin
    insert into public.quiz_attempts (
      owner_id, id, question_id, is_wrong, wrong_count, correct_count, last_reviewed_at
    ) values (
      auth.uid(), 'attempt-a1-duplicate', 'question-a1', false, 0, 1, now()
    );
    raise exception 'EXPECTED_UNIQUE_VIOLATION';
  exception when unique_violation then
    null;
  end;

  update public.quiz_attempts
  set deleted_at = now()
  where owner_id = auth.uid() and id = 'attempt-a1';

  insert into public.quiz_attempts (
    owner_id, id, question_id, is_wrong, wrong_count, correct_count, last_reviewed_at
  ) values (
    auth.uid(), 'attempt-a1-rebuilt', 'question-a1', false, 0, 1, now()
  );

  perform pg_temp.assert_true(
    exists (
      select 1 from public.quiz_attempts
      where owner_id = auth.uid() and id = 'attempt-a1-rebuilt' and deleted_at is null
    ),
    '软删除后应允许重建同题 attempt'
  );
end;
$$;

-- 5. CHECK 约束。
do $$
begin
  begin
    insert into public.schedule_slots (
      owner_id, id, subject_id, day, start_period, duration, active_weeks
    ) values (
      auth.uid(), 'slot-invalid-day', 'subject-a1', 8, 1, 1, '[1]'::jsonb
    );
    raise exception 'EXPECTED_CHECK_VIOLATION';
  exception when check_violation then
    null;
  end;

  begin
    insert into public.schedule_slots (
      owner_id, id, subject_id, day, start_period, duration, active_weeks
    ) values (
      auth.uid(), 'slot-invalid-range', 'subject-a1', 1, 48, 2, '[1]'::jsonb
    );
    raise exception 'EXPECTED_CHECK_VIOLATION';
  exception when check_violation then
    null;
  end;

  begin
    insert into public.schedule_slots (
      owner_id, id, subject_id, day, start_period, duration, active_weeks
    ) values (
      auth.uid(), 'slot-invalid-weeks', 'subject-a1', 1, 1, 1, '{}'::jsonb
    );
    raise exception 'EXPECTED_CHECK_VIOLATION';
  exception when check_violation then
    null;
  end;

  begin
    insert into public.semester_time_slots (
      owner_id, id, semester_id, period, start_time, end_time
    ) values (
      auth.uid(), 'ts-invalid-time', 'sem-a1', 2, '10:00', '09:00'
    );
    raise exception 'EXPECTED_CHECK_VIOLATION';
  exception when check_violation then
    null;
  end;
end;
$$;

-- 6. 服务端 updated_at 触发器：忽略客户端旧/未来时间并单调递增。
do $$
declare
  v_first timestamptz;
  v_second timestamptz;
begin
  insert into public.semesters (
    owner_id, id, name, semester_start, max_weeks, sort_order, updated_at
  ) values (
    auth.uid(), 'sem-trigger', '触发器测试', '2026-09-01T00:00:00Z', 25, 3,
    '2000-01-01T00:00:00Z'
  )
  returning updated_at into v_first;

  perform pg_temp.assert_true(
    v_first between now() - interval '1 minute' and now() + interval '1 minute',
    'INSERT 时 updated_at 应使用服务端当前时间'
  );

  update public.semesters
  set name = '触发器测试更新', updated_at = '2099-01-01T00:00:00Z'
  where owner_id = auth.uid() and id = 'sem-trigger'
  returning updated_at into v_second;

  perform pg_temp.assert_true(
    v_second > v_first and v_second between now() - interval '1 minute' and now() + interval '1 minute',
    'UPDATE 时 updated_at 应忽略客户端未来时间并单调递增'
  );
end;
$$;

-- 7. authenticated 无物理 DELETE 权限。
do $$
begin
  begin
    delete from public.semesters
    where owner_id = auth.uid() and id = 'sem-trigger';
    raise exception 'EXPECTED_INSUFFICIENT_PRIVILEGE';
  exception when insufficient_privilege then
    null;
  end;
end;
$$;

-- 8. sync_push_batch：applied / update(含 jsonb 与未知字段过滤) / conflict_stale / created_at 兜底 / sync_status=0。
do $$
declare
  r record;
  r2 record;
  r3 record;
  r4 record;
  r5 record;
  v_created timestamptz;
  v_sync integer;
  v_name text;
  v_weeks jsonb;
begin
  select * into r
  from public.sync_push_batch(
    'semesters',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-default',
      'name', 'RPC 学期',
      'semester_start', '2026-09-01T00:00:00Z',
      'max_weeks', 25,
      'sort_order', 4,
      'updated_at', '2099-01-01T00:00:00Z',
      'sync_status', 1
    ))
  );

  perform pg_temp.assert_true(r.status = 'applied', 'sync_push_batch 新记录应返回 applied');
  perform pg_temp.assert_true(r.server_updated_at is not null, 'sync_push_batch 应返回服务端时间戳');

  select created_at, sync_status into v_created, v_sync
  from public.semesters
  where owner_id = auth.uid() and id = 'rpc-default';

  perform pg_temp.assert_true(v_created is not null, 'created_at 缺省兜底失败');
  perform pg_temp.assert_true(v_sync = 0, 'sync_status 应统一写为 0');

  select * into r2
  from public.sync_push_batch(
    'semesters',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-default',
      'name', 'RPC 旧版本',
      'semester_start', '2026-09-01T00:00:00Z',
      'max_weeks', 25,
      'sort_order', 4,
      'base_updated_at', (r.server_updated_at - interval '1 day')::text
    ))
  );

  perform pg_temp.assert_true(r2.status = 'conflict_stale', '过旧 base_updated_at 应返回 conflict_stale');
  perform pg_temp.assert_true(r2.server_updated_at = r.server_updated_at, '冲突响应应返回最新服务端时间戳');

  -- 使用最新 base_updated_at 执行 UPDATE，同时携带受保护/未知字段，验证列类型映射缓存更新生效。
  select * into r3
  from public.sync_push_batch(
    'semesters',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-default',
      'name', 'RPC 已更新学期',
      'max_weeks', 20,
      'sync_status', 1,
      'unknown_ignored_col', 'should-not-fail',
      'base_updated_at', r.server_updated_at::text
    ))
  );

  perform pg_temp.assert_true(r3.status = 'applied', '携带最新 base_updated_at 的更新应返回 applied');
  perform pg_temp.assert_true(r3.server_updated_at > r.server_updated_at, '更新后服务端时间戳应严格递增');

  select name, sync_status into v_name, v_sync
  from public.semesters
  where owner_id = auth.uid() and id = 'rpc-default';

  perform pg_temp.assert_true(v_name = 'RPC 已更新学期' and v_sync = 0, 'UPDATE 应写入新字段并保持 sync_status=0');

  -- 验证 jsonb 列（schedule_slots.active_weeks）在更新路径的精确类型映射。
  select * into r4
  from public.sync_push_batch(
    'schedule_slots',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-slot-1',
      'subject_id', 'subject-a1',
      'day', 1,
      'start_period', 1,
      'duration', 2,
      'room', '教一 101',
      'active_weeks', '[1,2,3]'::jsonb,
      'reminder_minutes_before', 15
    ))
  );
  perform pg_temp.assert_true(r4.status = 'applied', 'schedule_slots 插入应返回 applied');

  select * into r5
  from public.sync_push_batch(
    'schedule_slots',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-slot-1',
      'room', '教二 202',
      'active_weeks', '[2,4,6]'::jsonb,
      'base_updated_at', r4.server_updated_at::text
    ))
  );
  perform pg_temp.assert_true(r5.status = 'applied', 'schedule_slots jsonb 更新应返回 applied');

  select active_weeks into v_weeks
  from public.schedule_slots
  where owner_id = auth.uid() and id = 'rpc-slot-1';

  perform pg_temp.assert_true(v_weeks = '[2,4,6]'::jsonb, 'schedule_slots.active_weeks jsonb 更新值不匹配');

  -- 验证 BE-07：省略带 SQL DEFAULT 的 NOT NULL 列（max_weeks / sort_order）插入应保留表级默认值而非失败。
  select * into r4
  from public.sync_push_batch(
    'semesters',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-default-omitted-cols',
      'name', '省略默认列测试学期',
      'semester_start', '2026-09-07T00:00:00Z'
    ))
  );
  perform pg_temp.assert_true(r4.status = 'applied', 'BE-07: 省略 DEFAULT 列插入应返回 applied');

  -- 验证 BE-03 / VER-APP-02：碰撞部分唯一索引 uq_time_slots_active_period 时返回 conflict_stale 而不抛出未捕获 23505。
  select * into r4
  from public.sync_push_batch(
    'semester_time_slots',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-ts-1',
      'semester_id', 'rpc-default',
      'period', 1,
      'start_time', '08:00',
      'end_time', '08:45'
    ))
  );
  perform pg_temp.assert_true(r4.status = 'applied', '首次插入作息槽应成功');

  select * into r5
  from public.sync_push_batch(
    'semester_time_slots',
    jsonb_build_array(jsonb_build_object(
      'id', 'rpc-ts-dup-period',
      'semester_id', 'rpc-default',
      'period', 1,
      'start_time', '08:10',
      'end_time', '08:55'
    ))
  );
  perform pg_temp.assert_true(r5.status = 'conflict_stale', 'BE-03: 碰撞部分唯一索引应返回 conflict_stale 而非中止整批');
end;
$$;

reset role;

-- 9. AI 配额：单人上限、拒绝重放（reserved/succeeded）、退款后重试与全站日熔断上限。
do $$
declare
  r1 record;
  r2 record;
  r3 record;
  r4 record;
  r5 record;
  r6 record;
  r7 record;
  r8 record;
begin
  select * into r1
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 1, 'smoke-request-1'
  );
  perform pg_temp.assert_true(r1.allowed and r1.used_count = 1 and r1.log_id is not null, '首次配额预占应允许');

  select * into r2
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 1, 'smoke-request-1'
  );
  perform pg_temp.assert_true(
    not r2.allowed and r2.used_count = 1 and r2.log_id = r1.log_id,
    'reserved 状态重复 request_id 必须拒绝重放并返回已有 log_id 供 409 识别'
  );

  select * into r3
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 1, 'smoke-request-2'
  );
  perform pg_temp.assert_true(
    not r3.allowed and r3.log_id is null and r3.remaining_quota = 0,
    '达到上限应返回 allowed=false 且 log_id 为 null 供 429 识别'
  );

  perform public.finalize_ai_quota(r1.log_id, 'refunded');

  select * into r4
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 1, 'smoke-request-1'
  );
  perform pg_temp.assert_true(
    r4.allowed and r4.log_id = r1.log_id and r4.used_count = 1,
    '退款后的同一 request_id 在额度内应允许重试'
  );

  perform public.finalize_ai_quota(r4.log_id, 'succeeded');

  select * into r5
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 5, 'smoke-request-1'
  );
  perform pg_temp.assert_true(
    not r5.allowed and r5.log_id = r4.log_id and r5.used_count = 1 and r5.remaining_quota = 4,
    'succeeded 状态重复 request_id 即使仍有余量也必须拒绝重放'
  );

  select * into r6
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', 5, 'smoke-request-3'
  );
  perform pg_temp.assert_true(
    r6.allowed and r6.used_count = 2 and r6.remaining_quota = 3,
    '新 request_id 在剩余额度内应允许预占'
  );

  -- 此时全站今日已有 2 条活跃记录（r4 succeeded + r6 reserved）；设置全站上限为 2，验证 user B 被熔断。
  select * into r7
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000b2', 'text', 'test-model', 5, 'smoke-global-1', 2
  );
  perform pg_temp.assert_true(
    not r7.allowed and r7.log_id is null and r7.used_count = 0 and r7.remaining_quota = 5,
    '达到全站日熔断上限时应返回 allowed=false, log_id=null 且 remaining_quota>0 供 503 识别'
  );

  -- 退还 r6 后全站活跃数降为 1，user B 再次请求应放行。
  perform public.finalize_ai_quota(r6.log_id, 'refunded');
  -- 验证 BE-08：p_daily_limit IS NULL 必须抛出 22023。
  begin
    perform * from public.reserve_ai_quota(
      '00000000-0000-4000-8000-0000000000a1', 'text', 'test-model', null, 'smoke-null-limit'
    );
    raise exception 'EXPECTED_INVALID_QUOTA_INPUT';
  exception when invalid_parameter_value then
    null;
  end;

  select * into r8
  from public.reserve_ai_quota(
    '00000000-0000-4000-8000-0000000000b2', 'text', 'test-model', 5, 'smoke-global-1', 2
  );
  perform pg_temp.assert_true(
    r8.allowed and r8.log_id is not null and r8.used_count = 1 and r8.remaining_quota = 4,
    '释放全站活跃占用后其他用户应可正常预占'
  );
end;
$$;

-- 10. 私有运维 RPC 权限隔离（含即使 GRANT EXECUTE TO PUBLIC 仍由函数体内部角色断言阻断 BE-05）。
grant execute on function public.admin_dashboard_overview() to authenticated;
set local role authenticated;
do $$
begin
  begin
    perform public.admin_dashboard_overview();
    raise exception 'EXPECTED_SERVICE_ROLE_REQUIRED';
  exception when insufficient_privilege then
    null;
  end;
end;
$$;

reset role;
revoke execute on function public.admin_dashboard_overview() from authenticated;

do $$
declare
  v_ov jsonb;
  v_user_cnt integer;
  v_wildcard_cnt integer;
  v_log_cnt integer;
  v_filtered_log_cnt integer;
begin
  v_ov := public.admin_dashboard_overview();
  perform pg_temp.assert_true(
    (v_ov->'users'->>'total')::integer >= 2 and jsonb_array_length(v_ov->'tables') = 8,
    'admin_dashboard_overview 应返回完整用户与 8 张表聚合统计'
  );
  select count(*) into v_user_cnt from public.admin_list_users('track-a2', 10, 0);
  perform pg_temp.assert_true(v_user_cnt >= 2, 'admin_list_users 应支持邮箱检索');
  select count(*) into v_wildcard_cnt from public.admin_list_users('100%', 10, 0);
  perform pg_temp.assert_true(v_wildcard_cnt = 0, 'admin_list_users 必须转义 % 通配符防止枚举全部用户');
  select count(*) into v_log_cnt from public.admin_list_ai_logs(null, null, 20, 0, '');
  perform pg_temp.assert_true(v_log_cnt >= 1, 'admin_list_ai_logs 应返回审计记录');
  select count(*) into v_filtered_log_cnt from public.admin_list_ai_logs(null, null, 20, 0, 'smoke-request-1');
  perform pg_temp.assert_true(v_filtered_log_cnt >= 1, 'admin_list_ai_logs 应支持按 request_id 关键字检索与分页');
  perform public.admin_refund_stuck_ai_reservations(15);
end;
$$;

rollback;
