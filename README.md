# 简课表 (Simple Schedule)

简课表 V3 是一个 **Local-First（本地优先）** 的大学生课程与学习工作台。当前已发布 **Windows x64 与 Android `v3.4.0` 双端正式版**（Windows 提供中文安装向导 `Setup.exe` 与免安装便携 `.zip`，Android 提供正式签名 `.apk`，**内置官方云同步账号与免费托管 `deepseek-flash` 多模态 AI 开箱即用**，同时支持完全离线与自备模型密钥）。

- 官网与下载页：https://schedule.yarrowiching.com/
- 当前版本：`3.4.0`
- Windows & Android 正式版下载：[GitHub Releases](../../releases)
- 未登录时，核心课表、学习工作台与 BYOK AI 助手完全离线/直连可用；注册账号即可一键开启多端增量云同步与官方免费 AI 额度。
- 官方云同步和托管 AI 均可随时切换为自建后端或自备模型密钥；客户端不会在未登录时上传课程、笔记或错题。

## 主要功能

### 课表与学习工作台

- 周课表、今日课程、当前节次进度、课程重叠展示。
- 多学期/课表集管理，每学期独立学期开始日期和上课时间表。
- 任意周次课程、单双周、课程颜色、教室、教师和提醒。
- 课程空间：DDL/考试、阅读优先 Markdown 速记 2.1（沉浸阅读视图、按需单栏/分栏编辑、快捷格式栏与 4 套学生模板）、单选/多选/判断/闪卡题库（支持 JSON & TSV 批量导入、逐题编辑、1/3/7/14/30 天间隔重复智能复习队列与本轮错题复刷）、自动错题本。
- 纯 Dart 轻量 Agent Harness：独立 AI 对话工作台 + 悬浮快问面板，5 个原生工具（查课表/待办/学习数据/暂存写入/单科隔离出题），内嵌声明式交互卡片与图表（Generative UI），SQLite v7 Append-Only 对话账本 + DeepSeek KV Prefix Cache 友好派生窗口 + 自动/手动 `/compact` 压缩，支持回复一键「存为速记」与消息编辑重发。
- 全格式离线课表互通：原生离线支持 **WakeUp `.bin`**、**教务 Excel `.xlsx` / `.csv` / `.tsv`**（自动识别清单表与含 `<mergeCell>` 纵向连堂合并单元格的二维课表矩阵）、标准 RFC 5545 **`.ics` 系统日历双向导入导出**、同科多时段一次性排课，以及 AI 截屏识图导课、一键复制本周课表文本与零额度服务器健康诊断面板。
- AI 写入先预览再原子提交，支持版本保护的一键撤销与冲突跳过提示。
- Windows 桌面原生体验：无边框融合标题栏、系统托盘与关闭最小化到托盘、Windows 本地课前与 DDL/考试提醒、`Ctrl+K` 全局检索（课程/DDL/Markdown 笔记正文/跨课程题库直达刷题）、文件拖放与剪贴板贴图、同步冲突恢复 UI、本地安全恢复点管理。
- 商业级开源混排字体与高帧率动效：内置 SIL OFL 1.1 开源 `Inter` + 思源黑体四字重 + 思源宋体 + `CascadiaMono`，默认启用「温润书卷体」（支持「现代极简黑体 / 系统原生字体」0ms 秒切）；引入 Google 官方 `animations` 与 M3 Expressive 物理弹簧 + GPU `RasterCache` 纹理缓存级丝滑转场。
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
| Windows | 正式版 GA（`v3.4.0`）；支持便携 `.zip` 与中文 Inno Setup 安装向导（`tools/package_windows.ps1`），开箱内置官方云同步与托管 AI |
| Android | 正式版 GA（`v3.4.0`）；支持正式签名 `.apk`、亮/暗自适应桌面小组件与 Android 12+ 静态预览、精确闹钟与横竖屏无障碍适配，开箱内置官方云同步与托管 AI |
| iOS / macOS | 实验性，原生权限、通知和打包仍需完整验证 |
| Linux | 实验性 |
| Web | 暂不建议发布，数据层和文件导入仍依赖 `dart:io` / SQLite |

## 技术栈

- Flutter 3.41.8 / Dart 3.11+（Android CI 钉扎 JDK 17、Flutter 3.41.8，详见 `docs/build-guide.md`）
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
│   ├── ai_chat_provider.dart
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
│   ├── agent/
│   ├── database_service.dart
│   ├── database_schema.dart
│   ├── notification_service.dart
│   ├── widget_service.dart
│   ├── ics_export_service.dart
│   ├── server_health_service.dart
│   ├── ai_gateway_service.dart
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

- Flutter SDK **3.41.8**（与 GitHub Actions 一致；泛用场景 3.41+）
- Dart SDK 3.11+（随 Flutter；`pubspec.yaml` 约束 `>=3.11.0 <4.0.0`）
- Android SDK：推荐 `platforms;android-36` + `build-tools` 35+（旧文「35+」视为下限）
- JDK 17（Android 构建）
- Visual Studio 2022+ 的 C++ 桌面开发工作负载（Windows 构建）

### 安装依赖

```bash
flutter pub get
```

### 构建 Android APK

> Android V3 收口进行中：请在受控本机环境按 [docs/RELEASE_CHECKLIST.md](docs/RELEASE_CHECKLIST.md) 与 [docs/build-guide.md](docs/build-guide.md) 执行构建与验收。

```bash
flutter build apk --release
```

期望产物文件名：`JianSchedule_v3.1.0.apk`（由 `android/app/build.gradle.kts` 按 `versionName` 重命名），常见输出目录：`build/app/outputs/flutter-apk/`。

> 正式发布使用本机 `android/app/release.keystore` + `android/key.properties`（或环境变量）签名；密钥、密码与 `deploy/.env` 严禁提交仓库或进入 CI。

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
- Windows 凭证使用 DPAPI，安全存储失败时 fail-closed，不会静默回退明文；Android 侧使用 AndroidKeyStore AES-256-GCM 凭证保护（生产环境同样 fail-closed），并配合 P1-19 受限后台分享复制与 PDF 渲染预算防护。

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

自 v3.1.0 起，Windows（安装版 / 便携版）与 Android（正式签名 APK）均已纳入双端正式发布流程，并与 CI 回归门禁保持同步。

## 更新日志

### v3.4.0 (2026-12-28) [全栈 76 项独立审计闭环 · Schema v8、零风险云同步、双端原生稳定性与安全加固]

- **本地 SQLite Schema v8 与多端/多账号云同步数据安全闭环**：
  - **SQLite Schema v8 平滑无损升级（云端 8 张业务表 100% 向后兼容 `v3.2/v3.3`）**：为 8 张同步表补齐 `server_updated_at` 精确基线列，为 `ai_chat_conversations` 补齐 `owner_id` 实现同设备多账号本地隔离；新增 `current_owner_id` 连接级内存缓存，消除高频读路径重复查库开销。
  - **根治新设备登录覆写、跨账号越权与冲突死循环**：新安装空白默认种子标记为 `SyncStatus.synced`，登录后先 Pull 再按需认领并保留原始 `updated_at`；全链路 8 表导出/删除/作息表驱逐严格施加 `owner_id` 边界；`collectDirtyChanges` 按墓碑优先排序杜绝部分唯一索引 `23505` 冲突死锁；`sync_push_batch` 补齐 `FOR UPDATE` 行锁与乐观条件更新，冲突拉取改为 PostgREST `id=in.(...)` 定向按 ID 精准拉取，空表拉取不再回退跨表全局水位；演示工作台重置禁止在已登录态覆写云账号；非空损坏 SQLite 文件头纳入坏库自动隔离；全链路软删除改走单调时间戳防慢时钟复活；一键撤销 AI 变更同步跟踪云端回写后的 `server_updated_at`，彻底修复登录后 4 秒自动同步导致撤销失效的问题。
- **后端防盗刷、邮箱确认注册与运维安全加固**：
  - **托管 AI 配额与防滥用闭环**：收紧注册策略为邮箱确认（`MAILER_AUTOCONFIRM=false`）并在 `ai-proxy` 校验 `email_confirmed_at` 与分 IP 突发限流；客户端 `AccountAuthDialog` 原生承接邮箱确认引导；封堵流式输出 `reasoning_content` 或极小 `maxTokens` 触发上游推理后的免费退款绕过；`tools` 定义纳入 32K 字符上限与总字符预算；Caddy 与 `admin.ts` 全路由强制请求体体积上限防 256MB 容器 OOM。
  - **运维与 Web 安全加固**：数据库备份改为 `chmod 600` 并移出 `--no-acl`，`ss_ai_proxy` 改为只读挂载纯元数据清单 `/backup-meta/backups-manifest.json`（永不接触 `.sql.gz` 明文）；6 个 `SECURITY DEFINER` 运维/配额 RPC 内部强制 `service_role` 断言并用 `psql -1` 单事务部署；提取 `admin.js` / `reset-password.js` 为外部脚本，Caddy 全面收紧至无 `unsafe-inline` 的严格 CSP；修复 `DEEPSEEK_VISION_MODEL` / `ADMIN_SESSION_SECRET` 空串击穿 `??` 回退的问题；升级 CI 密钥扫描与 Deno `--frozen` 检查。
- **AI Agent、解析器与系统服务全面打磨**：
  - **AI 引擎与上下文安全**：`ContextWindowBuilder` 实施 90% 上下文硬预算截断、历史附件/图片去重与全局最多 3 张图上限，并把附件/图片纳入自动压缩净节省估算；调课目标匹配严守 `subjectId` 并在预览改期与原子提交期动态重算剩余周次，杜绝无括号编号课程误合并与静默删课；`query_schedule` 假期返回空课表并修正周日查明日周次；`generate_quizzes` 优先使用本地笔记/错题并校验题型；SSE 分片 `function.name` 拼接与错误体脱敏。
  - **离线解析器与系统服务**：为 `DocumentExtractService` 与 `TabularScheduleImportService` 实现流式有界解压输出流（`_BoundedZipOutputStream`），实时阻断伪造中央目录头的 ZIP 炸弹；统一全链路日历日期运算为纯 UTC 日历日（彻底免疫夏令时偏移），贯通最高 52 周学制；修复 `.ics` DDL `VALARM` `RELATED=END`、常见 `TZID` 与后台 `Isolate.run` 导入；修复 `QuizImportParser` 多行 TSV 与 WakeUp 8 位日期合法性校验；通知调度引入 Zone 安全的串行队列与世代令牌。
- **Flutter 跨端 UI、无障碍与 Android / Windows 原生稳定性**：
  - **跨端 UI & 无障碍**：修复移动端/窄屏 `Ctrl+K` 命令面板导航与今日工作台 AI 提问传参；修复云合并回刷防重入锁竞态；`SharedAxisSwitcher` 与弹窗路由改为直接 `Curve.transform` 零泄漏；全站弹窗控制器统一托管至 `OwnedControllersScope` 消除退场动画 UAF；桌面端补齐学期开学日/总周数编辑、作息表恢复默认与脏离开拦截、窄桌面顶栏水平安全滚动与 DPAPI 异常捕获；修复 `CourseCard` `+N` 角标语义被吞、平板/键盘触达课程与任务操作按钮、AI 图表与周几标签 WCAG AA 对比度、笔记编辑保留原始 `createdAt`、快捷 AI 浮层重开恢复流式结果及单例缓存 `PackageInfo`。
  - **Android 原生小组件 & Windows Win32 Runner**：重写周视图小组件与 API 31+ 预览布局彻底移除非 `@RemoteView` 的 `<TableLayout>`/`<TableRow>`/`<View>`（根治桌面“无法加载微件”）；修正 `WidgetHelper.kt` 节次时间回退表、周一归一化与显式午夜定时刷新绕过 Android 8+ 隐式广播限制；`MainActivity.kt` 剥离多用户 `userId@` 前缀；Gradle 适配 `--split-per-abi` 输出命名；Windows 补齐 `WM_ENDSESSION` 优雅退出、异步 `PostMessage` 窗口拖拽防重入 UAF、托盘退出保留最大化与顶部/左侧任务栏坐标转换、二次实例走 `RestoreFromTray()`、OLE 拖放生命周期原子令牌与 `TYMED_HGLOBAL` 校验、Unicode `Runner.rc` 与 Inno Setup 升级清理旧资源/卸载清理注册表。
- **质量保障**：`flutter analyze --no-pub` 0 issues，`flutter test --no-pub` 全量 **42 个测试套件** 100% 通过（新增 `v3_4_audit_hardening_test.dart` 覆盖 Schema v8、多账号隔离、AI 撤销、伪造头 ZIP 炸弹、OCR 网关、500+ 行分片推送及 Android RemoteViews / Windows C++ ASCII 静态门禁），云端 Deno 与 PostgreSQL 15 全量自检全绿。

### v3.3.0 (2026-12-28) [全栈深度打磨 · 多时段排课、离线表格导入、间隔重复刷题与云端安全加固]

- **核心链路修复与 AI/云同步零摩擦体验**：
  - **修复单科空间添课空 ID 与拆科改名缺陷**：修正从「课程空间 → 加一节排课」进入编辑器时因模板 `id` 为空误走更新分支的问题，并修复多时段课程拆分为新科目时 `_findOrCreateSubjectInTxn` 误命中旧 `subjectId` 的隐蔽缺陷；`insertCourses` 单事务直接返回权威 `subjectId`，省去冗余二次回读。
  - **全端 AI 入口一键登录闭环**：在 AI 全屏对话页、快捷 AI 浮窗、AI 提纲出题、AI 识图导课与设置页连接测试 5 大入口，未登录官方托管模式时直接原地弹出登录/注册窗且完整保留已输入的草稿与附件；新增「恢复官方默认」云端服务地址按钮（与自填地址严格隔离，避免密钥错配）。
  - **AI 审阅卡安全防崩与行内修复闭环**：为任务/考试日期选择器增加年份安全边界夹紧（防越界年份触发 `showDatePicker` 崩溃），为暂存任务、速记与题库条目补全行内编辑与复验解锁能力；Quick AI 浮层优先展示冲突/警告明细并修复关闭后焦点域安全恢复。
  - **移动端今日工作台与云同步可见性**：移动端顶栏新增多端同步冲突提示条，今日工作台新增紧凑云同步状态条（一键登录/同步/冲突处理）与错题速刷焦点卡。
- **竞品级生产力特性补齐（零 Schema 破坏）**：
  - **同门课多时段一次性排课 & 改名消歧**：桌面与移动端新建课程均支持「+ 添加时间段」一次录入每周多次上课并合并检测跨时段冲突；编辑多时段课程改名时主动询问「同步重命名整门课」或「仅拆分本节课」；移动端同步补齐快捷复用已有课程芯片与 92% 屏高滚动约束。
  - **离线 Excel / CSV 课表导入引擎（零网络、零 AI 额度）**：新增 `TabularScheduleImportService`（后台 `Isolate.run` 解析），同时支持按行课程清单与含 `<mergeCell>` 纵向合并单元格的教务二维课表矩阵，接入周课表菜单、空课表引导卡、双端设置页与 `Ctrl+K` 命令面板。
  - **间隔重复智能复习队列**：基于既有 `quiz_attempts` 表纯计算派生 1 / 3 / 7 / 14 / 30 天间隔重复熟练度分层（待攻克 / 待复习 / 巩固中 / 已掌握），单科空间直观展示到期复习数，刷题默认按智能优先级出题并支持切换随机洗牌。
- **无障碍、动效收敛与云端/Web 全栈加固**：
  - 补齐登录弹窗密码显隐 `tooltip` 与全站 5 处残余硬编码动画时长收敛至 `AppMotion.duration`。
  - **云端网关与流式配额公平性**：`ai-proxy` 增量解析上游 SSE 流，对纯 `: keep-alive` 超时、流中 `error` 帧及思考模型耗尽 `max_tokens` 未输出正文/工具调用的场景自动退还用户当次额度并给出明确中文指引；私有运维后台登录防爆破改为优先信任 Caddy `X-Real-IP` + 全局失败熔断 + 2048 有界内存防 OOM，`admin/api/balance` 严格同源防跨站泄露 Key；`admin_list_users` / `admin_list_ai_logs` 转义 `ILIKE` 通配符并补齐分页与搜索。
  - **官网下载页、密码重置页与私有运维台升级**：新增品牌矢量 `favicon.svg`、加固 Caddy `Permissions-Policy` 与严格 CSP；修复官网拉取新版 Release 时 SHA-256 校验值陈旧未同步的问题并新增 WAI-ARIA 键盘 Tab 导航、OpenGraph/JSON-LD 元信息与学生常见问题 FAQ；密码重置页支持 `sessionStorage` 防误刷新与 `token_hash` 验证并修复暗黑主按钮对比度至 `6.55:1`；运维后台修复移动端登出/主题栏隐藏问题，新增用户与日志翻页、搜索重置、防公式注入 CSV 导出及 30s 自动刷新；数据库备份脚本升级为原子 `.tmp` + `gzip -t` 校验落盘。
- **质量保障**：`flutter analyze --no-pub` 0 issues，`flutter test --no-pub` **319/319** 全绿（含 8 条 `v3.3` 专项回归测试），`ai-proxy` Deno 单测与 PostgreSQL 15 全链路 10 项安全/同步/运维自检 100% 通过。

### v3.2.0 (2026-12-25) [官方云同步账号 & 托管多模态 AI 正式上线]

- **官方云端基础设施上线 & 客户端开箱即用**：
  - 正式上线简课表自托管五容器云端栈（PostgreSQL 15 + GoTrue Auth + PostgREST + Deno `ai-proxy` + Caddy 自动 HTTPS，全链路 9 项数据库安全与同步自检 100% 通过，每日 `03:30` 自动加密权限备份）。
  - Windows 与 Android `v3.2.0` 正式包通过 `--dart-define` 内置官方云端服务地址与公开 `Anon Key`，新装无需手动填服务器配置，直接即可注册/登录账号，自动认领并双向增量同步课表、DDL、笔记与题库（同时保留随时切换自建服的自由）。
- **官方托管多模态 AI（`deepseek-flash`）与双层配额熔断**：
  - 服务端正式接入 `deepseek-flash` 多模态推理引擎，单通道统一支持流式对话、多轮原生工具调用与图片/课表识别。
  - **深度适配思考模型多轮工具协议**：客户端（`AiChatTurn` / `AiAgentRunner` / `ContextWindowBuilder` / `UnifiedAiGateway`）与 `ai-proxy` 端到端透传 `assistant(tool_calls)` 的 `reasoning_content`，并对旧版客户端自动补齐兼容字段，避免思考模式多轮工具调用被上游拒收；`UPSTREAM_MAX_TOKENS` 提升至 `8192` 保障长思维链与 JSON 完整输出。
  - **个人日额度 + 全站日熔断双层保护**：个人每日免费额度设为 `20` 次（UTC 0 点 / 北京时间 08:00 自动重置），新增数据库原子全站日熔断上限（`GLOBAL_DAILY_AI_QUOTA=300` + 并发无死锁双锁顺序 + 部分索引 `idx_ai_usage_global_day` + 增量迁移 `20261225_global_daily_ai_quota.sql`），触发全站熔断时返回 `HTTP 503` 友好提示并引导次日恢复或切自备 Key。
- **部署脚本与密码重置页修复**：
  - 修复 `deploy/public/reset-password.html` 未定义变量导致的提交失败、`deploy/init/99-set-role-passwords.sh` 与 `init-db.sh` 在 `supabase/postgres:15.8.1.060` 下的超级用户（`supabase_admin`）初始化顺序问题，以及 `v3_hardening_smoke.sql` 边界断言问题。

### v3.1.1 (2026-12-24) [Windows & Android 双端稳定加固正式版]

- **后端安全与全链路性能优化**：
  - **封堵 AI 配额 `requestId` 复放绕过漏洞**：`reserve_ai_quota` 拒绝已占/已完成的重复 `request_id`，`ai-proxy` 返回 `HTTP 409 Conflict`（保留 `refunded` 失败退款重试），同步提供零停机增量迁移 `supabase/migrations/20261224_quota_replay_and_sync_batch_perf.sql`。
  - **AI 流式与文档解析起飞**：`AiChatPage` 拆分为细粒度 `Selector`、`AiMarkdownBody` 新增 128 条 LRU AST 缓存与富文本 JSON 缓存，流式回复不再全页重解析；`DocumentExtractService` 将 PDF/Office/大文本提取迁入 `Isolate.run`，告别主线程冻结与 ANR 风险；`AiTargetResolver` 预编译正则并消除重复计划校验、`TokenEstimator` 缓存工具定义 Token 并将自动压缩降为 O(N)。
  - **数据库与云同步提速**：新增热路径复合索引与同步状态索引（保持 SQLite v7 兼容）；工作区笔记/题库编辑改为单科局部无闪烁刷新；`refreshPendingDirtyCount` 改为单 SQL `countDirtyChanges` 取代 8 表全扫；Token 刷新移出同步队列锁；`sync_push_batch` 消除逐行 `pg_attribute` 循环；`pullChanges` 改为 8 表并发拉取并去除多余 `Prefer: count=exact`；并行化冷启动独立 I/O。
- **课表体验、数据安全与竞品追齐**：
  - **数据防误删闭环**：载入演示数据前自动保存本地安全恢复点；删除恢复点增加二次确认；桌面/移动端全部 4 条删除课程路径均支持 5 秒「撤销」恢复。
  - **离线 `.ics` 导入与课表增强**：新增纯 Dart 标准日历 `.ics` 离线导入（支持 `RRULE` 周次展开与预览确认，接入周课表、空课表引导卡、设置中心与 `Ctrl+K`）；贯通学期真实 `maxWeeks`（支持新建/编辑学期自选开学日与 16/18/20/25 总周数）；支持可选淡显非本周课程；保存课程前检测时间冲突并让重叠 `+N` 角标可点击切换；首次安装新增第一教学周周一引导。
  - **任务与学习工作区精修**：任务编辑器新增提醒提前量选择（含静音）与切回 DDL 自动清空残留考场地点；按自然日历日计算倒计时（修复次日 23:59 误报“剩 2 天”）；速记列表摘要剥离原始 Markdown 符号；AI 出题关闭/重配防丢额度、题库编辑完整保留 E/F 选项、工作区加载失败显示重试态、先校验 AI 配置再弹隐私授权并全面脱敏异常与面向学生的工程术语。
- **平台能力、无障碍与打包精修**：
  - **Android 升级**：声明 `SCHEDULE_EXACT_ALARM` 支持精确闹钟调度与自动降级，设置页新增系统通知/闹钟设置直达与国产 ROM（HyperOS/ColorOS/OriginOS/HarmonyOS）保活指引；新增 3 款小组件 Android 12+ 静态样式预览（`res/xml-v31/`）；重新签发正式发布证书（`CN=Simple Schedule, OU=Release, O=Yuwen-1577, C=CN`）；修复导出文件 Toast 展示实际保存路径且不被 Android SAF 返回吞掉。
  - **Windows 安装向导与无障碍**：Inno Setup 6 安装与卸载向导全量汉化且 0 警告编译；桌面开关、色盘弹窗（开启十六进制键盘输入）与命令面板全键盘可达，刷题对错新增非纯色图标/文字与 `liveRegion` 播报，强化浅/暗色边框与次要文本 WCAG 对比度，并清理 `today_courses.dart` 等死代码。
- **质量保障**：`flutter analyze` 0 issues，`flutter test` **310/310** 全通过（新增 68 条回归测试），`ai-proxy` 25 条单测全绿，Windows 安装版/便携版 + Android 正式签名 APK 全链路验收通过。

### v3.1.0 (2026-12-21) [Windows & Android 双端正式版]

- **核心可靠性、云同步与后端诊断全面加固**：
  - 修复 Windows/Android 冷启动与通知初始化竞态（移动端延迟至首帧渲染后初始化），隔离课程/任务通知 ID 位空间，支持前台恢复自动重算周次与冷启动点击路由；新增 Android 状态栏纯白单色矢量图标 `@drawable/ic_stat_schedule` 与设置页通知权限诊断。
  - SQLite 完整性自检与坏库隔离扩展至 Android 全平台；云同步 `sync_push_batch` 改为 500 行分片推送，补齐 401 令牌刷新重试与冲突快照持久化。
  - 新增 **一键零额度服务器健康与延迟诊断面板**（`ServerHealthService`），并发探测 `/health`、`/auth/v1/health` 与 `/functions/v1/ai-proxy/health`。
  - 修复 WakeUp `.bin` 节数 `step` / 单双周 `type` 解析、`.xlsx` 稀疏列坐标对齐与 Windows 截图 BMP→PNG 无损转码。
- **WCAG AA 无障碍、响应式与课表旗舰体验**：
  - 暗黑主色升级 `#E08263` / `#1F120E`（对比度 `6.55:1`），12 套莫兰迪预设经 `ensureAccessibleAccent` 全亮/暗模式达 ≥ `4.5:1`，全站严格遵守减弱动效与移动端 48dp 触控规范。
  - 响应式断点升级 `isDesktopSize`（`>=840×500`）防止横屏手机误切桌面侧栏；优化周课表交互：新增可滚动 **5×5 周次课量矩阵选择器**、空白格单击幽灵新建、拖拽调课 Undo Toast、浮动「← 回第 X 周」药丸、一键复制本周课表文本与今日实时倒计时。
- **学习工作区、阅读优先笔记 2.1 与 AI Harness 升级**：
  - **阅读优先 Markdown 速记 2.1**：打开已有速记默认进入居中单栏沉浸阅读视图（不再左右重复展示），支持复制 Markdown、阅读态即时置顶与一键「编辑 (`Ctrl+E`)」；新建笔记直入专注单栏编辑（桌面端支持按需开关「分栏预览」），内置快捷格式工具栏、4 套学生模板与实时字数/阅读时长统计。
  - **刷题与题库闭环**：修复判断题中英文/符号答案归一化与快切提交锁；新增本轮结算页与「仅复刷本轮错题」，单科空间支持科内笔记搜索、题库逐题检索/编辑/删除与 4 题型手动添题。
  - **AI 助手精修**：封堵 `/compact` 与上下文药丸的 P1-20 隐私授权绕过、修复调课换科拆槽风险与待定日期复选框锁死、会话级撤销持久化和新增 AI 回复「存为速记」与用户气泡重发。
- **标准日历导出与代码瘦身**：新增标准 RFC 5545 `.ics` 日历导出（支持课程 `activeWeeks`、`LOCATION`、`VALARM` 与 DDL/考试），并清理废弃旧版 AI 编排代码 3,400+ 行。
- **Android 原生暗黑小组件 & Windows C++ Runner 精修**：重绘 Android 3 款小组件亮/暗色暖纸/炭灰视觉与全 API 进度条；加固 Windows 剪贴板优先读取 `"PNG"`、DPAPI 释放前 `SecureZeroMemory`、独立拖放目标、系统托盘最大化状态恢复与 `WM_ENDSESSION` 处理。
- **质量保障**：`flutter analyze` 0 issues，`flutter test` **242/242** 全通过（含 WCAG AA `meetsGuideline` 与 `320dp + 2.0x` 回归套件），Windows Release + Android 正式签名 APK + MuMu 12 真机亮/暗/横屏/大字号验收全绿。

### v3.0.0 (2026-12-08) [Windows 桌面正式版]

- **V3 正式版里程碑（Windows x64 率先 GA）**：完整交付本地优先（Local-First）的大学生课程与学习工作台，同步提供 **Inno Setup 一键安装向导（`Setup.exe`，支持桌面快捷方式与开机自启提醒）** 与 **免安装便携版（`.zip`）**，离线课表、课程空间、题库错题本与 BYOK 自备 Key AI 助手全部开箱即用。
- **默认启用「温润书卷体」暖纸编辑感排版**：首次打开即呈现思源宋体大标题（`NotoSerifSC`）+ `Inter` 英数等宽数字 + 思源黑体四字重正文（`NotoSansSC`）+ `CascadiaMono` 代码等宽混排，支持在「设置 → 外观与主题」0ms 秒切「现代极简黑体」或「系统原生字体」。
- **120fps M3 Expressive 物理动效与桌面交互**：全面融合 Google `animations` 共享轴转场、物理弹簧微压反馈与纯 GPU 纹理缓存切页，配合无边框融合标题栏、系统托盘、本地课前/DDL 提醒、`Ctrl+K` 全局检索（课程/DDL/笔记正文/题库直达刷题）、文件拖放与剪贴板贴图。
- **纯 Dart Agent Harness 与多格式文档解析**：5 个原生工具自动闭环调度、SQLite v7 Append-Only 账本与 DeepSeek KV Prefix Cache 自动/手动 `/compact` 压缩、声明式交互卡片与图表（Generative UI）、PDF/DOCX/PPTX/XLSX/Markdown/图片解析，全部写操作先预览再原子落库并支持一键撤销。
- **平台路线说明**：Android V3 专项与官方托管云端服务器留待后续 `v3.0.x` / `v3.1` 小版本统一收口发布；当前已预置完整 Supabase 迁移脚本与 `ai-proxy` Edge Function 供自托管部署。
- **质量保障**：`flutter analyze` 0 issues，`flutter test` **220/220** 全通过，GitHub Actions 4/4 门禁全绿。

### v3.0.0-alpha.3 (2026-12-08) [Windows 桌面预览版]

- **商业级开源混排字体体系（100% SIL OFL 1.1）**：内置光学调优的静态四字重 `Inter`（`420/515/610/710`，英数与等宽数字）、四字重思源黑体 `NotoSansSC`（`425/520/620/720`，8,109 常用与学术字符全覆盖，彻底消除 Windows 灰度渲染偏细与微软雅黑缺少中字重的问题）、编辑感大标题思源宋体 `NotoSerifSC`（`620/720`）与代码等宽字体 `CascadiaMono`；启用 `flutter_localizations` + `Locale('zh', 'CN')` 确保正确中文标点与字形整形。
- **三套排版预设实时秒切**：在桌面与移动端「外观与主题」中新增「排版字体风格」切换器，支持 **现代极简黑体**（默认）、**温润书卷体**（思源宋体标题 + 黑体正文）、**系统原生字体** 三套预设持久化并跳过整树 `AnimatedTheme` 重绘实现 0ms 秒切。
- **Google `animations` + M3 Expressive 物理弹簧动效体系**：新增 `AppMotion` 双轨分层 Token（Spatial 物理弹簧 + Effects 临界阻尼曲线）与全站高帧率动效原语（`FadeThroughIndexedStack`、`SharedAxisSwitcher`、`SpringTapScale`、`showExpressiveDialog`、`ExpressiveOverlayTransition`），桌面路由全面升级为 `SharedAxisPageTransitionsBuilder`，并严格尊重系统「减少动画」无障碍设置。
- **Windows 120fps GPU 渲染优化**：全屏切页、设置子面板、`Ctrl+K` 命令面板与右下角 AI 浮层统一采用 `RepaintBoundary` + 纯 GPU 平移/透明度（translation-only），彻底规避 Windows Skia 下中文字形逐帧缩放重光栅化掉帧；AI 历史侧栏改用 `OverflowBox` 锁定内部宽度消除折叠期文本重排；优化 `SpringTapScale` 弹簧收敛容差消除长尾微振。
- **质量保障**：`flutter analyze` 0 issues，`flutter test` **220/220** 全部通过（新增 3 预设排版测试、380dp+1.35x 防溢出测试及 M3 动效原语测试），Windows x64 Release AOT 实机验收通过。

### v3.0.0-alpha.2 (2026-12-07) [Windows 桌面预览版]

- **纯 Dart 轻量 Agent Harness**：独立「AI 助手」全屏对话页与悬浮快问面板，移除手动「规划落库」开关，改由 5 个原生工具（`query_schedule`、`query_tasks`、`query_study_data`、`stage_workspace_plan`、单科隔离 `generate_quizzes`）自动闭环调度；支持 BYOK 与 `supabase/functions/ai-proxy` 双通道透传 `tools`/`tool_calls`/`usage`。
- **SQLite v7 Append-Only 账本与自动压缩**：原始聊天记录永远只追加不覆盖（8 张云同步业务表契约零改动）；采用「固定系统前缀 + 单一 Compaction 摘要 + 不可变日级锚点」的 DeepSeek KV Prefix Cache 友好派生窗口，支持上下文占用显示、双水位自动压缩与 `/compact` 手动一键压缩。
- **原生声明式交互卡片与图表（Generative UI）**：对话回复内实时渲染可勾选 DDL/考试卡片（`task_list`）、可点进课程空间的本周/下周课程日程卡（`schedule_list`）、纯 Flutter 交互式柱状/折线/环形图、指标卡、进度条与复习时间轴；推理模型流式思考过程默认单行折叠并支持瞬时断连自动重试。
- **Windows 原生系统托盘与本地提醒**：新增 Win32 托盘图标、关闭窗口最小化到托盘、原生课前与 DDL/考试桌面提醒调度器，以及设置页即将触发提醒预览与「测试提醒」。
- **桌面工作台效率与安全补全**：上线同步冲突恢复 UI、本地安全恢复点管理 UI、题库 JSON/TSV 自动识别批量导入、`Ctrl+K` 跨课程笔记正文片段与题库直达刷题、Windows 全站 `Microsoft YaHei UI` + `Consolas` 字体统一，以及 Inno Setup 安装向导与一键打包脚本（`tools/package_windows.ps1`）。
- **质量保障**：`flutter analyze` 0 issues，`flutter test` **211/211** 全部通过，`ai-proxy` Deno 19/19 单测与 GitHub Actions 4/4 CI 全绿；已合并主线 `master` 并发布 Windows x64 Pre-release。

### v3.0.0-alpha.1 (2026-12-04) [Windows 桌面预览版]

- **V3 个人学习工作台底座（SQLite Schema v5）**：以「课程实体 (`Subject`)」为中心重构数据模型，聚合多学期排课、DDL/考试倒计时、Markdown 速记、四题型刷题引擎与自动错题本；移除旧强智 WebView 与重型内置字体，原生支持 WakeUp `.bin` 与 JSON v3.0 全量备份及滚动自动恢复点。
- **全局 AI 编排与附件解析**：支持大纲初始化、通知转 DDL/调课、课件转速记/出题、课表识图与错题复盘，本地解析 PDF/DOCX/PPTX/XLSX/Markdown/图片（含资源边界与防 ZIP 炸弹校验），全部写操作先预览确认、单事务落库并支持版本保护一键撤销。
- **Windows 桌面体验与安全加固**：无边框融合标题栏、单实例互斥、OLE 文件拖放、剪贴板识图、`Ctrl+K` 全局命令面板、DPAPI 凭据 fail-closed 保护、APPDATA 原子迁移与 MSVC Control Flow Guard (`/guard:cf`)。
- **可选 Supabase 云同步与 AI 代理后端**：落地复合主键/外键、RLS 行级隔离、服务端单调 `updated_at`、条件 LWW 推送 RPC（`sync_push_batch`）、`(updated_at, id)` 键集分页与原子配额 `ai-proxy` Edge Function，并配套无痕自检脚本 `supabase/tests/v3_hardening_smoke.sql`。

### v2.6.3-rc.1 (2026-09-18) [预发布版]

- **Excel 导入推导增强**：完善纵向合并单元格（RowSpan）的连堂课程时长推导，引入 `_SheetGrid` 跨度映射与 `durationHint` 命名参数透传，避免纵向合并课程时长被截断或生成重复冗余课程。
- **课程详情交互优化**：课程详情浏览面板加入操作中状态保护（`_submitting`）与无障碍加载指示器（`Semantics` + `LinearProgressIndicator`），防止重复点击并提供清晰状态反馈。
- **数据合规与集中校验**：新增集中式课表数据语义校验模块（`ScheduleDataValidator`），在备份导入及 OCR 数据入库前对版本号、周次（1-25）、节次、时间段及课表集引用执行全量边界校验，彻底防范脏数据。
- **Android 小部件链路加固**：小部件过滤链路全面对齐 `allCourses` + `activeWeeks` 动态周次过滤机制，避免跨天数据显示陈旧或单双周角标显示错误。
- **WakeUp 格式迁移工具**：新增独立转换工具 `tools/bin_to_backup.py`，支持将 WakeUp 风格导出的 `.bin` 课表高保真转换为 App 标准 JSON 2.0 备份。
- **质量保障**：全工程 62 项单元测试全部通过，`flutter analyze` 保持 0 错误 0 警告。

### v2.6.2 (2026-07-31)

- **两级诊断报告**：解析失败或结果可能不完整时，可导出安全结构 JSON；经过二次确认后也可导出保留静态 DOM 特征的深度脱敏 HTML。
- **隐私边界**：诊断只在本机生成，不自动上传；移除网址、账号、Cookie、课程名、教师、教室、表单输入、脚本与动态标识，深度报告发送前仍提示人工检查。
- **适配基础设施**：四类强智规则改为可观测的有序规则链，记录各规则有效、无效及校验问题统计，不改变原有课程选择和去重结果。
- **发布自动检查**：新增 GitHub Actions，固定 Flutter 3.41.8 与 JDK 17，自动运行依赖安装、静态分析、完整测试和 Debug APK 构建；CI 不接触正式签名。
- **发布规范**：新增 [Android 发布检查清单](docs/RELEASE_CHECKLIST.md)，覆盖版本、签名、安全、模拟器验收、README、标签和 APK 摘要。

### v2.6.1 (2026-07-31)

- **强智信息补全**：修复课程教师、教室可能丢失的问题，兼容 `老师`、`教师`、`任课老师`、`任课教师`、`教室`、`地点` 和 `上课地点` 等页面标签。
- **导入预览**：新增“缺教师”“缺教室”统计，并在课程卡片中直接展示已解析的教师和教室，避免静默导入残缺信息。
- **可用备份**：JSON 导出改用系统“保存文件”流程，可保存到 Download 等用户选择的位置，并能通过普通文件选择器重新导入。
- **升级兼容**：v2.6.0 可直接覆盖升级并保留数据；若曾用 v2.6.0 导入强智课表，建议在确认预览后选择“替换当前课表”，以清理旧版缺少教师/教室的课程。
- **质量保障**：完成 38 项自动化测试，并在 Android 模拟器验证覆盖升级、备份恢复、真实强智导入和会话退出清理。

### v2.6.0 (2026-07-27)

- **强智教务导入**：支持手动输入学校教务网址并登录，在本机解析 2024 工具提示版、2017 Element UI 版、通用表格版和旧版课表结构。
- **隐私与安全**：网页会话使用无痕 WebView；账号、Cookie 和 HTML 不落盘、不上传。仅 Debug 允许在逐主机警告后访问 HTTP，Release 继续禁止明文流量。
- **导入预览**：区分有效、重复和无效课程；默认仅新增，也可二次确认后原子替换当前课表集，其他课表和时间设置不受影响。
- **交互升级**：重做周课表、日视图、课程编辑与主题设置的交互和视觉层级，保留药丸式周/日视图切换。
- **稳定性**：课程颜色按名称稳定分配；错误周次不再自动扩展为全部周；修复 Windows 启动时调用移动端小组件接口的问题。
- **质量保障**：新增四类合成 HTML、重复导入、事务回滚和安全边界测试；完整测试与 Windows Debug 启动验证通过。
- **签名迁移**：v2.6.0 启用新的正式签名，后续正式更新继续沿用。v2.5.0 及更早版本使用旧签名，无法直接覆盖安装；由于旧版导出文件位于应用私有目录，普通用户无法安全取出，因此无法提供普通用户无损迁移方案。

### v2.5.1 (2026-07-13)

- **新增**：支持通过教务系统网页导入课表，并加入课程详情只读面板与 OCR 导入流程优化。
- **课表稳定性**：修正教学周边界、课表集切换、周视图与日视图同步，以及非连续周次解析问题。
- **导入可靠性**：Excel、OCR 与网页导入统一去重，准确反馈实际导入数量，并完善异常处理。
- **时间与提醒**：增加时间段合法性和重叠校验，修复后台同步竞态、通知时区和节次匹配问题。
- **Android 优化**：修复桌面小部件周次边界、课程结束状态与周视图色块重叠，并补齐联网权限。
- **质量保障**：补充核心逻辑测试；Android 已完成 release 模式构建验证，其他平台标记为实验性支持。
- **Debug 工作流**：Debug 版采用独立包名和应用名称，可与历史正式版并存并保留各自数据。

### v2.5.0 (2026-06-14)

- **核心升级**：智能 OCR 课表导入！支持通过截屏快速解析并导入复杂的二维课表网格，从此告别手动录入。
- **配置自由**：内置全流程大模型解析框架，支持自由填入兼容 OpenAI 格式的 API 接口（默认推荐阿里云通义千问模型）。
- **优化UI**：重构了课表集的展示与切换逻辑，将原本占据页面空间的切换按钮优化为 AppBar 下拉菜单，页面更清爽。
- **优化UI**：智能导入的课程现在会自动从预设调色盘中随机分配好看的马卡龙色，不再是清一色的绿色。
- **修复**：找回了在课程编辑面板中遗失的删除按钮。

### v2.4.0 (2026-06-14)

- 新增：日视图 — 纵向时间轴展示每日课程，精确显示课程时间和间隔
- 新增：底部导航栏（周视图 / 日视图 / 设置），支持 Tab 快速切换
- 新增：日视图当前时间红线实时指示
- 新增：日视图水平日期选择条，支持左右滑动切换周

### v2.3.0 (2026-06-13)

- 重构：课程周次由“单双周/起止周”模式彻底升级为“任意多选周”模式，支持任意跳跃周次的复杂排课
- 数据库：升级至 V4，新增 `activeWeeks` 字段支持数组存储
- 修复：修复打包时 Gradle 内存限制过高导致偶尔崩溃闪退的问题

### v2.2.0 (2026-06-13)

- 优化UI：引入并支持全局自定义中文字体（如高颜值衬线体），提供原生的书卷气息排版
- 优化UI：调整课程卡片莫兰迪底色对比度，解决深色模式卡片过暗以及文字辨识度低的问题
- 优化UI：增加堆叠课程卡片的重叠层数角标，并将其移至卡片右下角以防止遮挡课程名称
- 修复：修复深色模式堆叠卡片时由于颜色相近导致显示重叠错位或融合的问题

### v2.1.0 (2026-06-12)

- 全新设计系统：暖灰中性色、Claude 风格极简视觉、统一间距/圆角/字体 token
- 课程卡片重做：低饱和度背景 + 左侧色条，去掉 BoxShadow
- 主题切换改为 SegmentedButton（浅色/深色/跟随系统）
- 课表网格、时间列、今日课程全部迁移到 colorScheme token
- 修复桌面小部件：学期开始日期同步、周次计算 off-by-one、周视图只显示今天课程
- 修复 Excel 导入：duration 不再硬编码为 2、`[01-02节]` 不再腐蚀周次解析、非连续奇偶周正确识别 weekType

### v2.0.1 (2026-06-12)

- 修复 Android 13+ 通知权限缺失导致提醒静默失败
- 修复开机后通知丢失（新增 BootReceiver 自动重调度）
- 修复暗色模式下课表头部背景、抽屉边框、颜色选择器边框不可见
- 迁移 `Color.value` 废弃 API 至 `toARGB32()`
- 启动时显示加载指示器，Excel 导入新增冲突警告
- 提取公共 `stableId()` 函数，消除重复代码
- 新增 28 个单元测试（总计 39 个），覆盖核心业务逻辑

### v2.0.0 (2026-06-12)

- 新增课程提醒通知，支持 5 分钟~1 小时提前提醒，每门课程独立设置
- 新增 Material 3 种子色主题系统，10 种预设 + 自定义调色盘
- Excel 导入增强：智能表头检测、合并单元格处理、单双周自动分析
- 桌面小部件 Kotlin 端重构，稳定性提升
- 版本号改为动态读取，消除硬编码
- 修复通知 ID 跨平台一致性问题
- 修复 Excel 导入课程 ID 为空导致的数据冲突

### v1.3.1 (2026-05-13)

- 修复桌面小部件数据同步问题

### v1.3.0 (2026-05-13)

- 新增 Android 桌面小部件（今日课程 / 课程列表 / 周课表网格）

### v1.2.0 (2026-05-02)

- 新增 Excel (.xlsx) 课表导入
- 新增多课表集管理

### v1.1.0 (2026-05-01)

- 课程卡片点击进入编辑页
- 修复设置页版本号显示

### v1.0.0 (2026-04-30)

- 首次发布：周课表、课程 CRUD、深色主题、JSON 备份

## 许可

简课表项目本身采用 [MIT License](LICENSE)。

第三方依赖遵循各自许可。特别是 `syncfusion_flutter_pdf` 需要遵守 Syncfusion 官方 Community License 或商业许可条款；项目 MIT 声明不替代该依赖的许可要求。发布前应确认当前使用场景符合 Syncfusion 许可条件。
