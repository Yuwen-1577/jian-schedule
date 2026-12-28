#!/usr/bin/env bash
# 一键生成 deploy/.env（强随机密码、JWT_SECRET 及合法签名的 ANON_KEY / SERVICE_ROLE_KEY）
# 用法：bash deploy/scripts/gen-env.sh api.yourdomain.com admin@yourdomain.com

set -euo pipefail

DOMAIN="${1:-}"
EMAIL="${2:-}"
if [[ -z "$DOMAIN" || -z "$EMAIL" ]]; then
  echo "用法: bash deploy/scripts/gen-env.sh <API域名> <HTTPS证书邮箱>"
  echo "示例: bash deploy/scripts/gen-env.sh api.schedule.top admin@schedule.top"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$DEPLOY_DIR/.env"

if [[ -f "$ENV_FILE" ]]; then
  echo "错误: $ENV_FILE 已存在。为避免覆盖线上密钥，请先手动备份或删除后再重新生成。"
  exit 1
fi

umask 077

read -r POSTGRES_PASSWORD JWT_SECRET ANON_KEY SERVICE_ROLE_KEY ADMIN_PASSWORD ADMIN_SESSION_SECRET < <(python3 - <<'PY'
import base64, hashlib, hmac, json, secrets, time

def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")

def sign_jwt(payload: dict, secret: str) -> str:
    header = b64url(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
    body = b64url(json.dumps(payload, separators=(",", ":")).encode())
    sig = hmac.new(secret.encode(), f"{header}.{body}".encode(), hashlib.sha256).digest()
    return f"{header}.{body}.{b64url(sig)}"

pg_pw = secrets.token_urlsafe(24).replace("-", "A").replace("_", "B")
jwt_secret = secrets.token_urlsafe(40)
admin_pw = secrets.token_urlsafe(18).replace("-", "K").replace("_", "M")
admin_secret = secrets.token_urlsafe(32)
now = int(time.time())
exp = now + 10 * 365 * 24 * 3600  # 10 年有效期的公开 anon 与服务内 service_role 密钥

anon_key = sign_jwt({"role": "anon", "iss": "supabase", "iat": now, "exp": exp}, jwt_secret)
service_key = sign_jwt({"role": "service_role", "iss": "supabase", "iat": now, "exp": exp}, jwt_secret)
print(pg_pw, jwt_secret, anon_key, service_key, admin_pw, admin_secret)
PY
)

cat > "$ENV_FILE" <<EOF
API_DOMAIN=${DOMAIN}
CADDY_EMAIL=${EMAIL}

POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
JWT_SECRET=${JWT_SECRET}
JWT_EXP=3600
ANON_KEY=${ANON_KEY}
SERVICE_ROLE_KEY=${SERVICE_ROLE_KEY}

DISABLE_SIGNUP=false
MAILER_AUTOCONFIRM=false
SMTP_HOST=
SMTP_PORT=465
SMTP_USER=
SMTP_PASS=
SMTP_ADMIN_EMAIL=${EMAIL}
SMTP_SENDER_NAME=简课表

DEEPSEEK_API_URL=https://api.deepseek.com/chat/completions
DEEPSEEK_API_KEY=REPLACE_WITH_YOUR_DEEPSEEK_API_KEY
DEEPSEEK_MODEL=deepseek-flash
DAILY_AI_QUOTA=20
GLOBAL_DAILY_AI_QUOTA=300
UPSTREAM_MAX_TOKENS=8192

DEEPSEEK_VISION_API_URL=
DEEPSEEK_VISION_API_KEY=
DEEPSEEK_VISION_MODEL=

ADMIN_USERNAME=admin
ADMIN_PASSWORD=${ADMIN_PASSWORD}
ADMIN_SESSION_SECRET=${ADMIN_SESSION_SECRET}
EOF

chmod 600 "$ENV_FILE"
echo "已生成 $ENV_FILE (权限 600)。"
echo "下一步："
echo "  1. 编辑 $ENV_FILE，填入真实 DEEPSEEK_API_KEY（以及可选视觉模型与 SMTP）；"
echo "  2. 执行 docker compose -f deploy/docker-compose.yml up -d；"
echo "  3. 执行 bash deploy/scripts/init-db.sh 初始化数据库并跑通无痕自检。"
echo ""
echo "客户端打包注入参数（请保存）："
echo "  SUPABASE_URL=https://${DOMAIN}"
echo "  SUPABASE_ANON_KEY=${ANON_KEY}"
