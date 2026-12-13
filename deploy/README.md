# 简课表 V3 · 香港轻量服务器一键部署指南（精简 5 容器栈）

本目录提供专为 **2 核 2G+ 香港/海外轻量应用服务器（Ubuntu 22.04 / 24.04，免 ICP 备案）** 定制的精简生产部署方案：

- **仅 5 个容器，常驻内存 ~350–500 MB**：`db` (`supabase/postgres`) + `auth` (`supabase/gotrue`) + `rest` (`postgrest`) + `ai-proxy` (`denoland/deno`) + `caddy`（自动 Let's Encrypt HTTPS）；
- **100% 兼容简课表客户端与 Supabase Cloud 协议**，无需修改客户端任何接口代码；
- **零公网管理面暴露**：仅开放 `80/443`，未匹配路径统一返回 `404`。

## 前置准备

1. 一台香港/海外云服务器（推荐 Ubuntu 24.04，2 核 2G 起，安全组放行 `22 / 80 / 443`）。
2. 一个域名，将子域名（例如 `api.yourdomain.com`）添加 **A 记录** 指向服务器公网 IP（Android Release 与客户端 AI 网关强制 HTTPS，不可使用裸 IP 明文 HTTP）。
3. **发信（SMTP，可选）**：默认 `MAILER_AUTOCONFIRM=true`，不配 SMTP 即可注册、登录、云同步与使用托管 AI；如需启用「忘记密码」邮件重置，在 `deploy/.env` 填入 SMTP（阿里云封禁 25 端口，请使用 `465` 隐式 TLS 或 `587` STARTTLS，邮件链接会自动跳转至内置的 `/reset-password` 静态重置页）。

## 5 分钟上线步骤

```bash
# 1. 安装 Docker & Docker Compose 插件（Ubuntu）
curl -fsSL https://get.docker.com | sh

# 2. 拉取仓库
git clone https://github.com/Yuwen-1577/jian-schedule.git /opt/jian-schedule
cd /opt/jian-schedule

# 3. 生成 deploy/.env（强随机密码 + 合法签名的 ANON_KEY / SERVICE_ROLE_KEY）
bash deploy/scripts/gen-env.sh api.yourdomain.com admin@yourdomain.com

# 4. 填入你的 DEEPSEEK_API_KEY（以及可选视觉模型与 SMTP 发信配置）
nano deploy/.env

# 5. 启动全部 5 个容器
cd deploy && docker compose up -d

# 6. 初始化数据库表结构、RLS、RPC 并自动跑完无痕自检
cd /opt/jian-schedule && bash deploy/scripts/init-db.sh
```

## 验收与客户端打包

```bash
# 检查网关与 AI 代理健康状态
curl -fsS https://api.yourdomain.com/health
curl -fsS https://api.yourdomain.com/functions/v1/ai-proxy/health

# 开启每日 03:30 自动备份（保留 14 天）
(crontab -l 2>/dev/null; echo "30 3 * * * /opt/jian-schedule/deploy/scripts/backup-db.sh >> /var/log/ss-backup.log 2>&1") | crontab -
```

最后在本机打包内置官方地址的 Windows 安装包：

```powershell
pwsh -File tools/package_windows.ps1 `
  -SupabaseUrl "https://api.yourdomain.com" `
  -SupabaseAnonKey "<deploy/.env 中的 ANON_KEY>"
```
