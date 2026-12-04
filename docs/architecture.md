# 简课表 V3 架构文档

> 当前版本：`v3.0.0-alpha.1`
> 当前阶段：Windows V3 便携预览版 + 后端稳定
> Android V3 暂缓，保留回归门禁，待 Windows 与后端统一收口后恢复

## 1. 总体架构

简课表 V3 采用 **Local-First + 可选云同步**：

```text
Flutter UI
   │
   ▼
Provider / ChangeNotifier
   │
   ▼
DatabaseService（SQLite Schema v5）
   │
   ├── 本地课表、学习工作台、备份、通知、Widget
   │
   └── CloudSyncProvider
          │
          ▼
   SupabaseSyncGateway
          │
          ├── sync_push_batch RPC（条件 LWW）
          ├── PostgREST keyset pull（updated_at, id）
          └── RLS + 复合外键 + 服务端 updated_at
```

核心原则：

1. 本地 SQLite 是事实来源，离线可用。
2. 所有业务写入先落本地并标记 dirty。
3. 云同步只同步 8 张业务表；`sync_meta` 保留在本地。
4. 删除使用 `deleted_at` 墓碑，不依赖物理删除。
5. AI 结果必须经过预览确认，再通过单事务写入。

## 2. 客户端分层

### 2.1 模型层

- `Course`：面向旧课表 UI/Widget/通知的投影模型。
- `Semester`：学期/课表集，聚合课程、时间表、任务、笔记和题库。
- `Subject`：课程聚合根。
- `ScheduleSlot`：具体排课节次。
- `SemesterTimeSlot`：学期内每节课的起止时间。
- `TaskEvent`：DDL 或考试。
- `CourseNote`：Markdown 速记。
- `QuizQuestion` / `QuizAttempt`：题库和错题状态。
- `SyncMetadata`：owner、created/updated/deleted、sync_status。

### 2.2 状态层

- `ScheduleProvider`：活跃学期、课程投影、时间表、周次、Widget 和课程提醒。
- `WorkspaceProvider`：课程空间、DDL/考试、笔记、题库、错题本。
- `SettingsProvider`：主题、AI 路由、Supabase 配置。
- `CloudSyncProvider`：会话、令牌续期、同步状态、游标和脏数据计数。

### 2.3 服务层

- `DatabaseService`：SQLite CRUD、迁移、备份、同步原语、AI 原子提交/撤销。
- `SupabaseCloudService`：Supabase Auth、PostgREST push/pull、类型转换。
- `UnifiedAiGateway`：官方托管代理和 BYOK 直连。
- `AiOrchestratorService`：多工作流规划、附件提取、上下文组装。
- `AiCommitCoordinator`：预览计划提交、Provider 刷新、通知和撤销协调。
- `DocumentExtractService`：PDF/Office/文本/图片提取。
- `NotificationService` / `WidgetService`：本地提醒与 Android 小部件。

## 3. SQLite Schema v5

本地数据库包含 `sync_meta` 和 8 张同步业务表。

### 3.1 sync_meta

```text
key TEXT PRIMARY KEY
value TEXT NOT NULL
```

用于保存当前 owner、迁移标记等本地同步元数据。

### 3.2 8 张同步业务表

| 表 | 作用 | 关键外键 |
|---|---|---|
| `semesters` | 学期/课表集 | — |
| `semester_time_slots` | 学期内作息时间表 | `semester_id -> semesters` |
| `subjects` | 课程聚合根 | `semester_id -> semesters` |
| `schedule_slots` | 排课节次 | `subject_id -> subjects` |
| `task_events` | DDL/考试 | `semester_id -> semesters`，`subject_id -> subjects` |
| `course_notes` | Markdown 速记 | `subject_id -> subjects` |
| `quiz_questions` | 题库 | `subject_id -> subjects` |
| `quiz_attempts` | 答题/错题状态 | `question_id -> quiz_questions` |

所有业务表统一包含：

```text
id
owner_id
created_at
updated_at
deleted_at
sync_status
```

`sync_status` 是客户端本地标记：`0=synced`，`1=dirty`。

### 3.3 安全 Upsert

SQLite 父表更新禁止使用 `INSERT OR REPLACE`，因为在外键开启时 REPLACE 会先删除父行并触发级联删除。

`DatabaseService` 使用事务内 `UPDATE → 0 行时 INSERT` 的安全 upsert。

## 4. 云同步架构

### 4.1 账号隔离

- 服务端 8 张业务表主键为 `(owner_id, id)`。
- 所有子表外键绑定 `owner_id`。
- `task_events` 额外使用 `(owner_id, semester_id, subject_id)` 复合外键，保证任务、课程和学期归属一致。
- RLS 只允许当前 `auth.uid()` select/insert/update，不授予 delete。

### 4.2 服务端时间戳

8 张业务表都有 `BEFORE INSERT OR UPDATE` 触发器：

- 忽略客户端 `updated_at`；
- 使用服务端 `clock_timestamp()`；
- 同一行更新时间严格递增至少 1 微秒。

客户端不能再用设备时钟决定 LWW 或游标。

### 4.3 条件推送 RPC

```sql
public.sync_push_batch(p_table text, p_rows jsonb)
returns table(id text, server_updated_at timestamptz, status text)
```

- `SECURITY INVOKER`，依赖 RLS。
- `p_table` 必须在 8 张同步表白名单内。
- 每行必须包含 `id`，可选 `base_updated_at`。
- `owner_id` 强制为 `auth.uid()`。
- 已存在记录且服务端版本晚于基线：返回 `conflict_stale`。
- 否则插入/更新并返回 `applied` 和最新服务端时间戳。

### 4.4 键集分页拉取

客户端使用以下条件逐页拉取：

```text
owner_id = current_user
updated_at > cursor_updated_at
OR (updated_at = cursor_updated_at AND id > cursor_id)
ORDER BY updated_at ASC, id ASC
```

服务端索引为 `(owner_id, updated_at, id)`。

### 4.5 软删除

- 所有业务表保留 `deleted_at`。
- 删除先写本地墓碑并标脏。
- 同步推送墓碑后，其他设备拉取并应用软删除。
- RLS 不授予物理 delete，避免删除无法传播。

## 5. AI 架构

```text
用户指令 + 附件
      │
      ▼
隐私告知 / 首次授权 / 上下文精简开关
      │
      ▼
DocumentExtractService
      │
      ▼
AiOrchestratorService
      │
      ├── 本地上下文（学期、课程、任务、错题）
      ├── UnifiedAiGateway
      │      ├── 官方托管 Supabase Edge Function
      │      └── BYOK OpenAI 兼容接口
      ▼
AiActionPlan 预览
      │
      ▼
AiCommitCoordinator
      │
      ▼
DatabaseService.applyAiActionPlan（单事务）
      │
      ├── Provider 刷新
      ├── 通知/Widget 同步
      └── 版本保护撤销快照
```

### 5.1 Edge Function

`supabase/functions/ai-proxy/index.ts` 负责：

- Supabase JWT 验证；
- 请求体 12 MB 流式限量；
- `systemPrompt` / `userPrompt` 长度限制；
- 最多 3 张图片，MIME 白名单和文件魔数校验；
- 视觉跨源密钥配对校验；
- 上游 55 秒超时、2 MB 响应限制、`max_tokens` 限制；
- 原子配额预占、成功结算和失败退款；
- 客户端只收到脱敏错误。

### 5.2 配额 RPC

```sql
public.reserve_ai_quota(
  p_owner_id uuid,
  p_kind text,
  p_model text,
  p_daily_limit integer,
  p_request_id text default null
)

public.finalize_ai_quota(p_log_id uuid, p_status text)
```

- 使用 `pg_advisory_xact_lock` 防止并发超发。
- `request_id` 支持幂等。
- 当日只统计 `reserved` 和 `succeeded`。
- `refunded` 不占用额度。

## 6. 备份与恢复

V3 已实现完整工作台备份与自动恢复点，覆盖：

- 学期；
- 课程与排课；
- 每学期时间表；
- DDL/考试；
- Markdown 笔记；
- 题库；
- 答题/错题记录；
- 稳定 ID 和外键关系。

恢复前自动生成恢复点，正式写入在单事务内完成。旧版 v1/v2 课表备份只能恢复课表投影，不能替代完整 V3 备份。

## 7. 安全边界

- Windows 凭证使用 DPAPI；安全存储失败时 fail-closed，不会静默回退明文。
- Android 凭证保留 Android Keystore AES-256-GCM 实现；Android V3 暂缓期间不扩展专项能力。
- Supabase anon key 可以公开；service role 和模型密钥只能保存在服务端。
- AI 输入可能离开设备，首次发送前必须完成隐私告知和授权确认。
- 用户可切换上下文精简模式或重置 AI 授权。
- 文档解析限制解压量、页数、像素、文本预算和 WakeUp 结构规模，避免 OOM/ANR。
- Windows Release 启用 MSVC CFG，并对窗口消息、拖放 COM、剪贴板和注册表边界做防御性校验。

## 8. CI 与后端自检

GitHub Actions `Flutter CI` 包含：

- `quality`：Ubuntu Flutter 分析、测试、Debug APK；
- `windows`：Windows Flutter 分析、测试、Release EXE；
- `edge-function`：Deno 类型检查和 AI proxy 单元测试；
- `security`：跟踪文件秘密扫描。

Supabase 提供无痕自检脚本：

```text
supabase/tests/v3_hardening_smoke.sql
```

脚本在单事务中验证复合主键、复合外键、部分唯一索引、CHECK、服务端触发器、RLS、同步 RPC 和配额 RPC，最终 `ROLLBACK`。

## 9. 平台说明

- Windows：当前主推平台，`v3.0.0-alpha.1` x64 便携预览版已发布。
- Android：V3 专项暂缓，保留回归门禁；签名、Release APK 和 P1-19 分享/PDF 加固待统一收口。
- iOS/macOS/Linux：实验性，需要单独验证通知、Keychain、文件选择和打包。
- Web：当前不建议发布，数据层和文件处理仍依赖 `dart:io` / SQLite。
