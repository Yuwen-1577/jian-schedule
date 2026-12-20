# AGENTS.md

## 仓库信息
- GitHub: https://github.com/Yuwen-1577/jian-schedule (公开)
- 用户 GitHub: Yuwen-1577

## 项目概要
简课表 V3（Simple Schedule）Flutter 跨平台大学生个人学习工作台。主力支持 **Android** 与 **Windows**，遵循 Local-First 与温润纸感编辑美学（`#FAF8F5` 暖纸 + `#8A4A35`/`#E08263` 赤陶 + `#1C1B18` 炭灰暗黑模式），集成周课表、今日工作台、DDL/考试倒计时、课程中心、Markdown 速记 2.0、刷题/闪卡/错题本、多轮工具调用 AI 学习助手与 Supabase 自托管云同步。

## 技术栈
- Flutter 3.41+ / Dart 3.11+
- Provider 状态管理（`ScheduleProvider` / `WorkspaceProvider` / `AiChatProvider` / `SettingsProvider` / `CloudSyncProvider`）
- sqflite / sqflite_common_ffi 本地数据库（SQLite Schema v7，8 张云同步表 + 3 张本地 AI 账本表）
- shared_preferences + Windows DPAPI / Android 安全凭证存储
- Google M3 Expressive 物理动效（`animations` + `AppMotion` + `SpringTapScale`）
- Android 原生暗黑自适应小组件（`home_widget` + `WidgetHelper.kt`）与 Windows Win32 原生 Runner（剪贴板 PNG/DIB、拖放、系统托盘、DPAPI）

## 项目结构
```
lib/
├── main.dart                                # 入口，MultiProvider、延迟通知初始化与 Widget backgroundCallback
├── models/
│   ├── course.dart / schedule_set.dart / time_slot.dart  # 课表视图兼容模型
│   ├── workspace/                           # V3 工作台核心实体（Semester / Subject / ScheduleSlot / TaskEvent / CourseNote / QuizQuestion / SyncMetadata）
│   └── ai/                                  # AI Agent 模型（AiActionPlan / AiChatModels / AiContextSnapshot）
├── providers/
│   ├── schedule_provider.dart               # 课表状态（CRUD、周次计算、多学期、拖拽调课、小部件同步）
│   ├── workspace_provider.dart              # 学习工作台状态（科目中心、DDL/考试、速记、题库 CRUD、错题本）
│   ├── ai_chat_provider.dart                # 多轮 AI Agent 状态、会话检索、上下文压缩、P1-20 隐私授权与会话级撤销
│   ├── cloud_sync_provider.dart             # Supabase Auth + 500 行分片双向同步 + 401 刷新重试 + 冲突持久化
│   └── settings_provider.dart               # 主题/字体预设/强调色、AI 路由模式、桌面托盘与提醒配置
├── pages/
│   ├── home_page.dart                       # 跨端主壳（桌面侧栏 + 快捷键 / 移动端底部导航 + 浮动 AI 入口）
│   ├── schedule_page.dart                   # 周课表（PageView 切周、5×5 周次矩阵、空白格幽灵新建、复制本周文本、.ics 导出）
│   ├── course_edit_page.dart / course_detail_sheet.dart  # 课程编辑（含单课提醒与备注）与详情面板
│   ├── time_setting_page.dart / schedule_set_manage_page.dart / about_page.dart
│   ├── settings_page.dart + settings/       # 移动端分组设置页（主题/显示/通知/AI/云同步/数据/关于）
│   ├── desktop/desktop_settings_view.dart   # 桌面端分栏设置中心
│   ├── ai/ai_chat_page.dart                 # 全局 AI 助手全屏页（多轮工具进度、审阅卡、存为速记、消息重发）
│   └── workspace/
│       ├── today_workspace_page.dart        # 今日工作台（实时课程进度、DDL/考试倒计时、快捷操作）
│       ├── subjects_hub_page.dart           # 课程中心
│       ├── subject_space_view.dart          # 单科空间（排课/DDL/速记搜索/题库浏览搜索编辑删除与手工添题）
│       ├── note_editor_page.dart            # Markdown 速记编辑器 2.0（AiMarkdownBody、快捷格式栏、4 套学生模板、实时字数）
│       ├── quiz_session_page.dart           # 沉浸刷题/闪卡（含本轮结算页与「仅复刷本轮错题」）
│       └── task_event_sheet.dart / subject_edit_dialog.dart / ai_quiz_sheet.dart / account_auth_dialog.dart
├── widgets/
│   ├── week_grid.dart / course_card.dart / time_column.dart / today_courses.dart / color_picker.dart
│   ├── ai_chat/                             # AiMarkdownBody / AiPlanPreviewCard / AiRichBlockView
│   ├── quick_ai_overlay.dart                # 快捷 AI 浮窗（含移动端 PopScope 拦截）
│   ├── desktop_command_palette.dart         # Ctrl+K 全局命令面板（含 .ics 导出/搜索/切周）
│   ├── server_health_dialog.dart            # 一键零额度后端健康与延迟诊断面板
│   ├── sync_conflicts_dialog.dart / restore_points_dialog.dart / ai_consent_dialog.dart
│   ├── create_subject_dialog.dart / app_toast.dart / motion_widgets.dart / desktop_window_bar.dart
├── services/
│   ├── database_schema.dart / database_service.dart  # SQLite v7 CRUD、完整性自检与坏库隔离
│   ├── supabase_cloud_service.dart / server_contracts.dart / server_health_service.dart
│   ├── ai_gateway_service.dart / ai_commit_coordinator.dart / ai_target_resolver.dart / ai_quiz_generator.dart
│   ├── agent/                               # AiAgentRunner / AgentTools / AiPlanBuilder / ContextWindowBuilder / TokenEstimator
│   ├── ics_export_service.dart              # 标准 RFC 5545 .ics 日历导出（课程 activeWeeks + VALARM + DDL/考试）
│   ├── document_extract_service.dart        # PDF/DOCX/PPTX/XLSX（按列坐标对齐）/图片（含 BMP→PNG 无损转码）提取
│   ├── wakeup_bin_parser.dart / wakeup_bin_import_helper.dart / ocr_import_service.dart / quiz_import_parser.dart
│   ├── notification_service.dart / desktop_reminder_scheduler.dart / widget_service.dart
│   └── schedule_backup_file_service.dart / schedule_data_validator.dart / user_file_save_service.dart / secure_credential_storage.dart / platform_share_service.dart
├── theme/
│   ├── app_theme.dart                       # 暖纸亮色 & 炭灰暗色主题、WCAG AA 对比度工具函数、字体预设
│   ├── app_motion.dart                      # M3 Expressive 物理曲线与全局减弱动效支持
│   └── responsive.dart                      # 响应式断点（isDesktopSize: width>=840 && height>=500）与 ReadableWidth
└── utils/
    └── constants.dart / time_utils.dart
```

## 关键设计约束
- **SQLite Schema v7 & 云同步兼容**：8 张业务表（`semesters` / `semester_time_slots` / `subjects` / `schedule_slots` / `task_events` / `course_notes` / `quiz_questions` / `sync_meta`）与 `deploy/` Supabase 后端严格对齐；增量推送按 500 行分片。
- **WCAG AA 无障碍**：暗黑主色 `#E08263` / `#1F120E`、12 套莫兰迪预设经 `ensureAccessibleAccent` 保证 ≥ 4.5:1，所有动效遵守 `disableAnimations`，移动端触控目标 ≥ 48dp。
- **Windows MSVC 编码注意**：`windows/runner/*.cpp` 与 `*.h` 必须保持纯 ASCII（含注释），否则 MSVC CP936 会将 `C4819` 视为编译错误。
- **敏感与本地文件红线**：严禁提交 `android/key.properties`、`android/app/release.keystore`、`deploy/.env`、APK 与无关兄弟目录；无需求不改动 `pubspec.lock`。

## 构建与验证命令
```powershell
# 静态分析 & 全量测试
flutter analyze --no-pub
flutter test

# Windows Release 构建
flutter build windows --release

# Android Release / Debug APK 构建（PowerShell）
$env:JAVA_HOME = 'C:\Program Files\Amazon Corretto\jdk17.0.19_10'
$env:ANDROID_HOME = "$env:LOCALAPPDATA\Android\Sdk"
flutter build apk --release
flutter build apk --debug
```
- Windows 输出：`build/windows/x64/runner/Release/class_schedule.exe`
- Android Release 输出：`build/app/outputs/flutter-apk/app-release.apk`
- 包名：`com.suda.yzune.class_schedule`（Debug 为 `.debug`）
