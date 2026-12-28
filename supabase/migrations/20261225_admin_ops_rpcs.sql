-- 简课表 v3.2.x 私有运维后台 RPC（仅授予 service_role，绝不返回用户私密内容）
-- 幂等可重复执行；与 supabase/schema.sql 保持一致。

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
