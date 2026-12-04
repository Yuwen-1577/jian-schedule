# 简课表 V3 云端后端部署与自检指南

本目录包含简课表 V3 的 Supabase 基础设施：

- `schema.sql`：新项目全量初始化模板。
- `migrations/20261205_v3_hardening.sql`：已上线老库的安全升级迁移。
- `tests/v3_hardening_smoke.sql`：单事务、无痕的后端加固自检脚本。
- `functions/ai-proxy/`：官方托管 AI 代理与 Deno 单元测试。

## 1. 数据库初始化

### 1.1 新项目

1. 在 Supabase Dashboard 创建项目。
2. 在 SQL Editor 执行 [`schema.sql`](./schema.sql)。
3. 在 Authentication → Providers → Email 中开启邮箱登录。
4. 执行 [`tests/v3_hardening_smoke.sql`](./tests/v3_hardening_smoke.sql) 验证复合主键、外键、CHECK、RLS、触发器和 RPC。

### 1.2 已上线老库

不要用 `schema.sql` 的 `CREATE TABLE IF NOT EXISTS` 替代升级。老库必须执行：

```text
migrations/20261205_v3_hardening.sql
```

迁移会在单事务中：

- 清理重复活动记录和跨账号/缺失父记录引用；
- 将 8 张业务表主键改为 `(owner_id, id)`；
- 建立复合外键和业务 CHECK；
- 增加活动记录部分唯一索引；
- 移除客户端物理 DELETE 权限；
- 安装服务端单调 `updated_at` 触发器；
- 创建 `sync_push_batch`、`reserve_ai_quota`、`finalize_ai_quota`。

若迁移因非法历史数据失败，请根据错误信息先修复数据，再重新执行。迁移开启事务，失败不会留下半成品结构。

## 2. 运行无痕自检

在 Supabase SQL Editor 或本地 PostgreSQL 中以 `postgres` / `service_role` 运行：

```text
tests/v3_hardening_smoke.sql
```

脚本行为：

- 自动创建两个固定测试账号；
- 模拟 `authenticated` 角色和 `auth.uid()`；
- 覆盖复合主键、跨账号外键、跨学期任务、部分唯一索引、CHECK、触发器、RLS、同步 RPC 和配额 RPC；
- 最后执行 `ROLLBACK`，不保留任何测试数据。

若脚本报错，事务会中止。请先执行 `ROLLBACK;` 再排查。

## 3. 配置 Edge Function

安装 Supabase CLI 后：

```bash
supabase login
supabase link --project-ref <你的-project-ref>
```

### 3.1 必需环境变量

| 变量 | 说明 | 默认值 |
|---|---|---|
| `DEEPSEEK_API_URL` | 文本上游 OpenAI 兼容 Chat Completions 地址 | `https://api.deepseek.com/chat/completions` |
| `DEEPSEEK_API_KEY` | 文本上游 API Key | 无，必须配置 |
| `DEEPSEEK_MODEL` | 文本模型名 | `deepseek-chat` |
| `DAILY_AI_QUOTA` | 每账号每日 UTC 免费额度 | `20` |
| `UPSTREAM_MAX_TOKENS` | 上游最大输出 token | `4096` |

### 3.2 可选视觉模型变量

| 变量 | 说明 |
|---|---|
| `DEEPSEEK_VISION_API_URL` | 视觉上游地址；不配置时复用文本上游 |
| `DEEPSEEK_VISION_API_KEY` | 视觉上游独立 Key |
| `DEEPSEEK_VISION_MODEL` | 视觉模型名；不配置时复用文本模型 |

**跨源安全规则：**

- 上游 URL 必须是合法 `https:` 地址。
- 若 `DEEPSEEK_VISION_API_URL` 与 `DEEPSEEK_API_URL` origin 不同，必须配置独立的 `DEEPSEEK_VISION_API_KEY`。
- 缺失独立视觉 Key 时函数直接返回 503，绝不把文本主 Key 发送到第三方视觉主机。
- 同源视觉上游未配置独立 Key 时，可复用文本 Key。

### 3.3 配置示例

```bash
supabase secrets set \
  DEEPSEEK_API_URL="https://api.deepseek.com/chat/completions" \
  DEEPSEEK_API_KEY="sk-你的真实DeepSeek密钥" \
  DEEPSEEK_MODEL="deepseek-chat" \
  DAILY_AI_QUOTA="20" \
  UPSTREAM_MAX_TOKENS="4096"

# 可选：跨源视觉模型必须同时配置独立 Key
supabase secrets set \
  DEEPSEEK_VISION_API_URL="https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions" \
  DEEPSEEK_VISION_API_KEY="sk-你的视觉模型密钥" \
  DEEPSEEK_VISION_MODEL="qwen-vl-max"

supabase functions deploy ai-proxy
```

`SUPABASE_URL`、`SUPABASE_ANON_KEY`、`SUPABASE_SERVICE_ROLE_KEY` 由 Supabase Edge Runtime 自动注入，不需要手动打包进客户端。

## 4. 客户端接入

在 Supabase Project Settings → API 获取 Project URL 与 anon public key。

### 4.1 编译期注入

```bash
flutter build windows --release \
  --dart-define=SUPABASE_URL=https://<你的项目>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<你的-anon-public-key>
```

Android Release 暂缓，后续统一收口时再使用相同参数构建 APK。

### 4.2 运行时配置

启动应用后进入“设置 → AI 与云同步 → 云端服务地址”，填写 Project URL 和 Anon Key。

## 5. 同步接口

### 5.1 条件推送

```sql
public.sync_push_batch(p_table text, p_rows jsonb)
returns table(id text, server_updated_at timestamptz, status text)
```

- 每行可选 `base_updated_at`；
- `owner_id` 强制为当前 `auth.uid()`；
- 新记录返回 `applied`；
- 服务端版本晚于基线时返回 `conflict_stale`；
- 服务端统一写入 `updated_at` 和 `sync_status = 0`。

### 5.2 键集分页拉取

使用 `(updated_at, id)` 作为游标：

```text
updated_at > cursor_updated_at
OR (updated_at = cursor_updated_at AND id > cursor_id)
ORDER BY updated_at ASC, id ASC
```

## 6. AI Proxy HTTP 契约

请求字段：

```json
{
  "systemPrompt": "可选",
  "userPrompt": "必填",
  "temperature": 0.2,
  "imageBase64": "可选",
  "imageMimeType": "image/jpeg",
  "imagesBase64": [],
  "requestId": "可选幂等 ID"
}
```

响应：

- 200：`{ content, model, dailyQuota, remainingQuota }`
- 429：`{ error, dailyQuota, remainingQuota: 0 }`
- 4xx/5xx：`{ error }`

限制：

- 请求体最大 12 MB；
- `systemPrompt` 最大 6000 字符；
- `userPrompt` 最大 24000 字符；
- 最多 3 张图片；
- 图片仅允许 JPEG/PNG/WebP/GIF，并校验 Base64 与文件魔数；
- 上游超时 55 秒，响应最大 2 MB；
- 配额通过 `reserve_ai_quota` 原子预占，成功 `succeeded`，失败/超时 `refunded`。

## 7. 本地校验

```bash
cd supabase/functions/ai-proxy
deno check index.ts
deno test index_test.ts
```

数据库脚本可通过 PostgreSQL 解析器或 Supabase SQL Editor 校验。CI 中的 `edge-function` job 会执行 Deno 类型检查和单元测试。

## 8. 安全说明

- `SUPABASE_ANON_KEY` 是公开客户端标识，不是服务端密钥。
- `SUPABASE_SERVICE_ROLE_KEY`、`DEEPSEEK_API_KEY`、`DEEPSEEK_VISION_API_KEY` 只能保存在 Edge Function Secrets。
- RLS 只授予业务表 `select/insert/update`，不授予物理 `delete`。
- 删除使用 `deleted_at` 墓碑同步。
- 不要在客户端、日志、备份或 GitHub 仓库中保存上述服务端密钥。
