#!/usr/bin/env bash
# 等待 PostgreSQL 与 GoTrue 完成 auth.users 迁移后，导入简课表 schema.sql 并执行无痕安全自检。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$DEPLOY_DIR"

if [[ ! -f ".env" ]]; then
  echo "错误: 缺少 deploy/.env，请先运行 gen-env.sh。"
  exit 1
fi

set -a
source .env
set +a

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

echo "==> 3/4 应用 supabase/schema.sql..."
docker exec -i ss_db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f /supabase/schema.sql

echo "==> 4/4 执行无痕后端加固自检 (supabase/tests/v3_hardening_smoke.sql)..."
docker exec -i ss_db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f /supabase/tests/v3_hardening_smoke.sql

echo ""
echo "全部通过！正在重启 rest 与 ai-proxy 刷新 PostgREST schema 缓存..."
docker compose restart rest ai-proxy
echo "初始化完成！可验证：curl -fsS https://${API_DOMAIN}/health"
