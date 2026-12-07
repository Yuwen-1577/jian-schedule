# 简课表 V3 路线图

> 当前版本：`v3.0.0-alpha.2`
> 当前阶段：Windows V3 桌面完整能力收口 + 后端服务器随时可上线
> Android V3：暂缓，待 Windows 与后端统一收口后恢复

## 1. 当前状态

`v3.0.0-alpha.2` 已完成 Windows 桌面端全栈功能闭环与服务器部署就绪。

已落地能力：

- Windows V3 桌面工作台、命令面板（`Ctrl+K` 支持课程/DDL/笔记正文/全学期题库直达）、拖放、剪贴板识图、DPAPI 凭证保护；
- Windows 原生 C++ 系统托盘、关闭最小化到托盘、原生桌面本地提醒（课前 + DDL/考试调度与设置页可观测预览）与 MSVC CFG 加固；
- 纯 Dart 轻量 Agent Harness：独立 AI 对话页 + 悬浮快问面板、5 个原生工具（查课/DDL/学习数据/预览写入/单科隔离出题）、声明式卡片与图表（Generative UI）、SQLite v7 Append-Only 账本与 KV-Cache 友好派生窗口、自动/手动 `/compact` 压缩；
- 题库支持 JSON 与 TSV 制表符自动识别批量导入；
- SQLite Schema v7 安全 upsert（8 张云同步业务表契约零破坏）；
- V3 全量备份、自动恢复点管理 UI 与同步冲突恢复 UI；
- Windows 便携包与 Inno Setup 6 安装向导一键打包脚本（`tools/package_windows.ps1`）；
- AI 预览、单事务提交、版本保护撤销与冲突跳过提示；
- 客户端接入 `sync_push_batch` 条件 LWW 与 `(updated_at, id)` 键集分页；
- 账号、项目、会话和游标隔离，凭证 fail-closed；
- 文档、ZIP、XML、PDF、图片和 WakeUp 资源边界；
- AI 发送前隐私告知、首次授权确认、上下文精简开关和授权重置；
- Supabase 复合主键/外键、RLS、服务端时间戳、原子配额与 Agent v2 `ai-proxy` 透传；
- Ubuntu / Windows / Deno CI 与基础秘密扫描；
- Supabase 无痕自检脚本 `tests/v3_hardening_smoke.sql` 与上线核对清单（`supabase/README.md`）。

## 2. 当前优先方向

1. **Windows V3 优先**：以已发布的 alpha.1 便携预览版为基线收集问题并做稳定性修复。
2. **后端与同步稳定**：完善 Supabase 迁移、RLS、同步冲突和配额集成验证。
3. **数据安全优先**：任何备份、同步、AI 提交和撤销都不得静默丢数据。
4. **本地优先**：未登录、未配置云端时核心功能完整可用。
5. **AI 可控**：结果先预览，写操作需确认，失败可退款，输入边界清晰。
6. **Android V3 暂缓**：保留回归门禁，但暂停 Android 专项开发、签名与 Release APK 收口。

## 3. 里程碑

### v3.0.0-alpha.1：Windows 便携预览版（已发布）

- Windows x64 便携包；
- 数据完整性、同步、AI 隐私和资源边界加固；
- 后端 schema、迁移、Edge Function 和 CI 基础门禁；
- GitHub Pre-release 发布。

### v3.0.0-alpha.2：Windows 完整功能与后端就绪（当前）

- 完成 Windows 本地课前与 DDL/考试提醒调度、系统托盘与最小化到托盘；
- 完成纯 Dart Agent Harness（5 原生工具 + SQLite v7 Append-Only 账本 + `/compact` 压缩）与声明式卡片/图表；
- 完成同步冲突恢复 UI、本地恢复点管理 UI、TSV/JSON 题库批量导入与 `Ctrl+K` 笔记正文/题库全局直达；
- 提供 Windows Inno Setup 安装包与一键打包脚本，以及 Supabase 服务器部署上线核对清单；
- 保持 Android 回归 job 通过，但不扩展 Android V3 功能。

### v3.0.0-beta.1：跨功能稳定性

- 通知、Widget、时区和系统时间变化可靠性；
- Provider 世代保护和跨学期竞态；
- 时间表缩短与课程节次校验；
- AI 输出严格校验和撤销冲突处理；
- 文档、许可、秘密扫描和发布清单完整。

### v3.0.0-rc.1：发布候选

- Windows Release 候选包；
- Supabase 全量迁移、RLS、同步和配额集成验收；
- 干净环境安装、升级、备份恢复和云同步验证；
- 决定是否恢复 Android V3 收口。

### v3.0.0：首个 V3 正式版

- Windows 正式 Release；
- 根据 rc.1 验收结果决定 Android V3 是否同步进入正式版；
- 明确 iOS/macOS/Linux/Web 实验性状态；
- 公布 Windows 构建信息和 APK（如恢复）哈希/证书指纹。

## 4. Android V3 暂缓项

以下工作当前暂停，待 Windows 与后端统一收口后重新排期：

- Android V3 Release APK 与正式签名；
- P1-19 Android 分享/PDF 资源边界和主线程复制问题；
- Android 通知、Widget、分享和 Keystore 的 V3 专项验收；
- Android 覆盖升级、Release 构建和发布渠道收口。

暂缓期间保留现有 Android 代码和 CI 回归，不主动扩展新功能。

## 5. 后续计划

### v3.1：体验与可观测性

- 通知权限、下一次提醒和调度异常可视化；
- Widget 数据版本化、跨日/时区可靠刷新；
- 同步冲突记录和用户可选解决入口；
- 桌面端窄屏、大字体、读屏和键盘操作完善。

### v3.2：导入与备份体系

- 统一导入适配器接口和诊断格式；
- Excel、WakeUp、OCR/截图和 AI 大纲共享校验、去重和事务提交；
- 备份格式版本化和恢复点策略持续完善；
- 损坏文档、ZIP/PDF 资源限制和取消机制。

### v3.3：数据模型演进

- 可配置学期周数和时间表配置；
- 独立学术事件模型；
- 更细粒度的同步冲突和删除历史；
- 在真实需求明确后再评估 Web 和 Apple 正式支持。

## 6. 质量与发布门槛

- Windows 与 Ubuntu 的 Flutter 分析、测试和构建必须通过。
- Edge Function 必须通过 Deno 类型检查和单元测试。
- Supabase 迁移必须通过 smoke SQL、RLS 和复合外键验证。
- 禁止提交私钥、API Key、个人课表备份和课程资料。
- `pubspec.lock` 不得在 `flutter pub get` 后发生非预期漂移。
- 正式签名不进入 CI；CI 不接触正式密钥。
- Windows 发布前验证：安装、升级、备份恢复、同步、AI 配额、凭证和错误脱敏。
- Android V3 恢复后重新执行签名、Release APK、覆盖升级和 P1-19 验收。

## 7. 非目标

当前阶段不追求：

- Android V3 新功能和 Release 发布；
- 广告、社交、校园社交和协作编辑；
- 默认上传用户学习数据；
- 用远程开关替代本地数据修复；
- 为兼容旧客户端保留无条件覆盖同步；
- 在数据安全未达标前大规模扩展新平台。
