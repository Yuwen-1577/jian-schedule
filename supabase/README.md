# 简课表 v3 · 云端后端部署指南 (Supabase + DeepSeek Edge Proxy)

本目录包含简课表 v3 的完整云端基础设施模板：
- `schema.sql`：8 张与客户端 SQLite v5 严格 1:1 对应的同步业务表 + `ai_usage_logs` 每日配额表 + 行级安全隔离 (RLS) 策略。
- `functions/ai-proxy/index.ts`：服务端 DeepSeek / 多模态视觉统一代理，验证客户端 JWT 并按日限流，客户端永远不持有服务端主密钥。

---

## 1. 初始化数据库与 RLS 权限

1. 登录 [Supabase Dashboard](https://supabase.com/dashboard) 创建一个新项目（建议选择新加坡 / 东京区域以获得低延迟）。
2. 打开左侧 **SQL Editor**，将 [`schema.sql`](./schema.sql) 的全部内容粘贴并点击 **Run**。
3. 在 **Authentication → Providers → Email** 中确认已开启邮箱登录（若希望新用户注册后立即自动同步而无需跳邮箱验证，可暂时关闭 *Confirm email*）。

---

## 2. 配置 Edge Function 密钥并部署 `ai-proxy`

安装 [Supabase CLI](https://supabase.com/docs/guides/cli) 后在仓库根目录执行：

```bash
supabase login
supabase link --project-ref <你的-project-ref>

# 配置服务端 AI 密钥与每日免费配额（不会进入 Git 仓库或客户端安装包）
supabase secrets set \
  DEEPSEEK_API_KEY="sk-你的真实DeepSeek密钥" \
  DEEPSEEK_API_URL="https://api.deepseek.com/chat/completions" \
  DEEPSEEK_MODEL="deepseek-chat" \
  DAILY_AI_QUOTA="20"

# （可选）若「课表截图识图」希望单独路由至视觉大模型（如 Qwen-VL / Gemini / GPT-4o-mini）：
supabase secrets set \
  DEEPSEEK_VISION_API_URL="https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions" \
  DEEPSEEK_VISION_API_KEY="sk-你的视觉模型密钥" \
  DEEPSEEK_VISION_MODEL="qwen-vl-max"

# 部署 AI 代理函数
supabase functions deploy ai-proxy
```

---

## 3. 在客户端启用云同步与官方托管 AI

在 Supabase **Project Settings → API** 中获取 `Project URL` 与 `anon public` Key，支持以下两种接入方式：

### 方式 A：正式发行包编译期注入（推荐，普通学生开箱即用）

```bash
# Android Release APK
flutter build apk --release \
  --dart-define=SUPABASE_URL=https://<你的项目>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<你的-anon-public-key>

# Windows Release EXE
flutter build windows --release \
  --dart-define=SUPABASE_URL=https://<你的项目>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<你的-anon-public-key>
```

### 方式 B：自建后端 / 开发调试运行时配置

直接启动应用，进入 **设置 → AI 与云同步 → 云端服务地址 → 配置服务**，粘贴 `Project URL` 与 `Anon Key` 保存后即可立即登录与双向增量同步。

---

## 4. 安全说明

- `SUPABASE_ANON_KEY` 是可公开的客户端标识，数据隔离完全由 PostgreSQL **Row Level Security (`auth.uid() = owner_id`)** 在数据库层强制保障。
- `DEEPSEEK_API_KEY` 与 `SUPABASE_SERVICE_ROLE_KEY` **绝不能**通过 `--dart-define` 打包进客户端，只能保存在 Supabase Edge Function Secrets 中。
