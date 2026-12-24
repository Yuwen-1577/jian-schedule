-- 简课表 v3.2.0 增量迁移：全站每日 AI 总熔断上限（GLOBAL_DAILY_AI_QUOTA）与全局索引
-- 幂等可重复执行；与 supabase/schema.sql 保持完全一致。

create index if not exists idx_ai_usage_global_day
  on public.ai_usage_logs (created_at desc)
  where status in ('reserved', 'succeeded');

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
  if p_owner_id is null or p_daily_limit < 1 then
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

revoke all on function public.reserve_ai_quota(uuid, text, text, integer, text, integer) from public, anon, authenticated;
grant execute on function public.reserve_ai_quota(uuid, text, text, integer, text, integer) to service_role;
