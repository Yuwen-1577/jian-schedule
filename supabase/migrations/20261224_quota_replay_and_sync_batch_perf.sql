-- 简课表 v3 增量加固与性能优化迁移（幂等、零停机）
-- 适用：已部署 schema.sql 或 20261205_v3_hardening.sql 的现网数据库。
-- 修复项：
--   1. reserve_ai_quota：拒绝重放已处于 reserved/succeeded 的 request_id，返回 allowed=false 且保留 log_id，
--      配合 ai-proxy 返回 HTTP 409 (DUPLICATE_REQUEST_ID)，堵住重放绕过每日配额漏洞；保留 refunded 重试能力。
--   2. sync_push_batch：将 pg_attribute 列类型查询从“逐行×逐列”提升至“每次 RPC 调用仅查一次”的 O(1) 内存映射。

begin;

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
-- 返回契约（与既有 RETURNS TABLE 签名 100% 兼容，支持零停机 CREATE OR REPLACE）：
--   - allowed = true,  log_id = <uuid> : 预占成功（含已退款 request_id 在额度内的重试）
--   - allowed = false, log_id = <uuid> : 重复的 request_id（已处于 reserved 或 succeeded），拒绝重放（调用方返回 HTTP 409）
--   - allowed = false, log_id = null   : 当日免费额度已耗尽（调用方返回 HTTP 429）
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
  v_request_id text;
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

  v_request_id := nullif(btrim(p_request_id), '');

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

revoke all on function public.reserve_ai_quota(uuid, text, text, integer, text) from public, anon, authenticated;
grant execute on function public.reserve_ai_quota(uuid, text, text, integer, text) to service_role;

commit;
