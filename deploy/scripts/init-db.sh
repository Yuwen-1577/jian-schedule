#!/usr/bin/env bash
# 等待 PostgreSQL 与 GoTrue 完成 auth.users 迁移后，在单事务中导入简课表 schema.sql 并执行无痕安全自检。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$DEPLOY_DIR"

if [[ ! -f ".env" ]]; then
  echo "错误: 缺少 deploy/.env，请先运行 gen-env.sh。"
  exit 1
fi

# INFRA-03：安全逐行解析 .env 键值，不执行 source 避免元字符命令注入
read_env_var() {
  local key="$1"
  local line
  line="$(grep -E "^${key}=" .env | tail -n 1 || true)"
  line="${line#${key}=}"
  line="${line%$'\r'}"
  if [[ "$line" == \"*\" && "$line" == *\" ]]; then
    line="${line:1:${#line}-2}"
  elif [[ "$line" == \'*\' && "$line" == *\' ]]; then
    line="${line:1:${#line}-2}"
  fi
  printf '%s' "$line"
}

POSTGRES_PASSWORD="$(read_env_var POSTGRES_PASSWORD)"
API_DOMAIN="$(read_env_var API_DOMAIN)"
if [[ -z "$POSTGRES_PASSWORD" || -z "$API_DOMAIN" ]]; then
  echo "错误: deploy/.env 缺少 POSTGRES_PASSWORD 或 API_DOMAIN。" >&2
  exit 1
fi

echo "==> 1/4 等待 auth (GoTrue) 完成 auth.users 建表..."
AUTH_READY=0
for i in $(seq 1 30); do
  if docker exec ss_db psql -U postgres -d postgres -tAc "select to_regclass('auth.users')" | grep -q "auth.users"; then
    AUTH_READY=1
    break
  fi
  sleep 2
done
if [[ "$AUTH_READY" != "1" ]]; then
  echo "错误: 等待 60 秒后仍未检测到 auth.users，请先检查 docker compose logs auth。" >&2
  exit 1
fi

echo "==> 2/4 同步 supabase_auth_admin / authenticator 密码与权限..."
docker exec -e PGPASSWORD="${POSTGRES_PASSWORD}" -i ss_db psql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -v pg_pass="${POSTGRES_PASSWORD}" <<'SQL'
SELECT format('ALTER USER supabase_auth_admin WITH PASSWORD %L', :'pg_pass') \gexec
SELECT format('ALTER USER authenticator WITH PASSWORD %L', :'pg_pass') \gexec
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
SQL

echo "==> 3/4 单事务原子应用 supabase/schema.sql..."
docker exec -i ss_db psql -U postgres -d postgres -1 -v ON_ERROR_STOP=1 -f /supabase/schema.sql

echo "==> 4/4 执行无痕后端加固自检 (supabase/tests/v3_hardening_smoke.sql)..."
docker exec -i ss_db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f /supabase/tests/v3_hardening_smoke.sql

echo ""
echo "全部通过！正在重启 rest 与 ai-proxy 刷新 PostgREST schema 缓存..."
docker compose restart rest ai-proxy
echo "初始化完成！可验证：curl -fsS https://${API_DOMAIN}/health"
