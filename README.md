# 简课表 (Simple Schedule)

简课表 V3 是一个 **Local-First（本地优先）** 的大学生课程与学习工作台。当前阶段以 **Windows V3 桌面工作台与云端后端完备化** 为优先，已推进至 `v3.0.0-alpha.2`；Android V3 专项暂缓，待后续统一收口。

- 当前版本：`3.0.0-alpha.2`
- Windows x64 预览发布：[GitHub Releases](../../releases)
- 未登录、未配置云端时，核心课表、学习工作台与 BYOK AI 助手完全离线/直连可用。
- 云同步和官方托管 AI 均为可选能力；客户端不会默认上传课程、笔记或错题。

## 主要功能

### 课表与学习工作台

- 周课表、今日课程、当前节次进度、课程重叠展示。
- 多学期/课表集管理，每学期独立学期开始日期和上课时间表。
- 任意周次课程、单双周、课程颜色、教室、教师和提醒。
- 课程空间：DDL/考试、Markdown 速记、单选/多选/判断/闪卡题库（支持 JSON & TSV 批量导入）、自动错题本。
- 纯 Dart 轻量 Agent Harness：独立 AI 对话工作台 + 悬浮快问面板，5 个原生工具（查课表/待办/学习数据/暂存写入/单科隔离出题），内嵌声明式交互卡片与图表（Generative UI），SQLite v7 Append-Only 对话账本 + DeepSeek KV Prefix Cache 友好派生窗口 + 自动/手动 `/compact` 压缩。
- AI 写入先预览再原子提交，支持版本保护的一键撤销与冲突跳过提示。
- Windows 桌面原生体验：无边框融合标题栏、系统托盘与关闭最小化到托盘、Windows 本地课前与 DDL/考试提醒、`Ctrl+K` 全局检索（课程/DDL/Markdown 笔记正文/跨课程题库直达刷题）、文件拖放与剪贴板贴图、同步冲突恢复 UI、本地安全恢复点管理。
- V3 全量备份与自动恢复点，覆盖课程、任务、笔记、题库和错题记录。
- PDF、DOCX、PPTX、XLSX、Markdown、文本和图片附件提取。
- WakeUp `.bin` 课表导入。
- JSON 备份/恢复、Android 桌面小部件、跨端课程与 DDL/考试提醒。

### 云端与 AI

- 可选 Supabase 账号、双向增量同步和软删除墓碑。
- 服务端单调 `updated_at`、复合主键/外键、RLS 行级隔离。
- 条件 LWW 推送 RPC：`sync_push_batch`。
- 官方托管 AI 日配额、原子预占、幂等请求和失败退款。
- 支持自备 DeepSeek/OpenAI 兼容 API Key。

## 平台状态

| 平台 | 状态 |
|---|---|
| Windows | 当前主推平台；支持便携 `.zip` 与 Inno Setup 安装向导（`tools/package_windows.ps1`） |
| Android | V3 专项暂缓；保留现有能力，待 Windows 与后端统一收口后恢复签名、Release APK 和 P1-19 分享/PDF 加固 |
| iOS / macOS | 实验性，原生权限、通知和打包仍需完整验证 |
| Linux | 实验性 |
| Web | 暂不建议发布，数据层和文件导入仍依赖 `dart:io` / SQLite |

## 技术栈

- Flutter 3.41+ / Dart 3.11+
- Provider 状态管理
- SQLite (`sqflite` / `sqflite_common_ffi`)
- `shared_preferences` 配置存储
- Supabase PostgreSQL + RLS
- Deno + Supabase Edge Function
- `flutter_local_notifications`
- `home_widget`
- `syncfusion_flutter_pdf`（用于 PDF 文本提取）

## 项目结构

```text
lib/
├── main.dart
├── models/
│   ├── course.dart
│   ├── schedule_set.dart
│   ├── time_slot.dart
│   ├── ai/
│   └── workspace/
├── providers/
│   ├── schedule_provider.dart
│   ├── workspace_provider.dart
│   ├── settings_provider.dart
│   └── cloud_sync_provider.dart
├── pages/
│   ├── home_page.dart
│   ├── schedule_page.dart
│   ├── course_edit_page.dart
│   ├── course_detail_sheet.dart
│   ├── settings_page.dart
│   ├── desktop/
│   ├── settings/
│   └── workspace/
├── services/
│   ├── database_service.dart
│   ├── database_schema.dart
│   ├── notification_service.dart
│   ├── widget_service.dart
│   ├── ai_gateway_service.dart
│   ├── ai_orchestrator_service.dart
│   ├── ai_commit_coordinator.dart
│   ├── document_extract_service.dart
│   ├── secure_credential_storage.dart
│   └── supabase_cloud_service.dart
├── theme/
├── utils/
└── widgets/

supabase/
├── schema.sql
├── migrations/
└── functions/ai-proxy/
```

更详细的架构说明见 [architecture.md](docs/architecture.md)。

## 快速开始

### 环境要求

- Flutter SDK 3.41+
- Dart SDK 3.11+
- Android SDK（build-tools 35+、platform 35+）
- JDK 17（Android 构建）
- Visual Studio 2022+ 的 C++ 桌面开发工作负载（Windows 构建）

### 安装依赖

```bash
flutter pub get
```

### 构建 Android APK

> Android V3 当前暂缓，以下命令保留供后续统一收口使用。

```bash
flutter build apk --release
```

输出目录：`build/app/outputs/apk/release/`

> 正式发布使用本地 `release.keystore` 签名；密钥、密码和 `key.properties` 不得提交到仓库。

### 构建 Windows Release 与安装包

```bash
# 仅构建 Release
flutter build windows --release

# 一键打包便携 .zip + 可选 Inno Setup 安装向导 + SHA-256 校验
pwsh -File tools/package_windows.ps1
```

输出目录：`build/windows/x64/runner/Release/`（打包产物输出至 `build/windows/dist/`）。

## 配置 Supabase 与托管 AI

详见 [supabase/README.md](supabase/README.md)。

首次初始化新项目时使用 `supabase/schema.sql`；已上线老库执行：

```text
supabase/migrations/20261205_v3_hardening.sql
```

正式包可通过编译期参数注入公开的 Supabase 配置：

```bash
flutter build apk --release \
  --dart-define=SUPABASE_URL=https://<your-project>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<your-anon-public-key>
```

`SUPABASE_ANON_KEY` 是公开客户端标识，不是服务端密钥。`SUPABASE_SERVICE_ROLE_KEY`、DeepSeek Key 和视觉模型 Key 只能保存在 Supabase Edge Function Secrets 中。

## 数据与隐私

- 默认以本地 SQLite 为唯一事实来源，离线写入先落本地。
- 登录后才认领并同步本地数据；退出登录不会自动删除本地数据。
- 业务删除使用 `deleted_at` 软删除墓碑，RLS 不授予客户端物理删除权限。
- AI 文档、课程上下文和错题内容会发送到所选模型服务；首次发送前需要完成隐私告知与授权确认。
- 支持上下文精简开关和授权重置，用户可随时撤回 AI 数据授权。
- Windows 凭证使用 DPAPI，安全存储失败时 fail-closed，不会静默回退明文；Android V3 暂缓期间保留现有 Keystore 实现。

## 测试与 CI

```bash
dart analyze lib test
flutter test
```

Edge Function：

```bash
cd supabase/functions/ai-proxy
deno check index.ts
deno test index_test.ts
```

Supabase 后端自检：

```text
supabase/tests/v3_hardening_smoke.sql
```

GitHub Actions 覆盖：

- Ubuntu：Flutter 分析、测试、Debug APK；
- Windows：Flutter 分析、测试、Release EXE；
- Deno：AI proxy 类型检查和单元测试；
- 基础秘密扫描与 `pubspec.lock` 一致性检查。

当前发布门禁以 Windows V3 与后端稳定为优先；Android job 保留用于回归，但 Android V3 Release 暂缓。

## 许可

简课表项目本身采用 [MIT License](LICENSE)。

第三方依赖遵循各自许可。特别是 `syncfusion_flutter_pdf` 需要遵守 Syncfusion 官方 Community License 或商业许可条款；项目 MIT 声明不替代该依赖的许可要求。发布前应确认当前使用场景符合 Syncfusion 许可条件。
