# 简课表 V3 路线图

> 当前版本：`v3.0.0`（Windows x64 已正式发布；`pubspec.yaml` `3.0.0+31`）
> 当前阶段：Windows 正式版维护 + 香港自托管后端准备；Android V3 恢复收口
> Android V3：收口进行中（原生 P1-19 加固 → 通知/小组件/R8 修复 → V3 验收文档 → 正式签名与实机总验收）；总验收通过前不视为 Android GA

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
6. **Android V3 收口**：在 Windows/后端基线已发布的前提下，完成 P1-19 原生加固、小组件/通知/R8 审查修复、V3 验收清单与正式签名 Release；总验收通过前 CI 持续保留 Debug APK 回归，不发布未加固正式包。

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

## 4. Android V3 收口项（原暂缓，现恢复排期）

以下工作已按协作区子任务 1–4 推进收口，在总验收并经用户审查通过前不作为已发布能力宣传：

- P1-19 Android 原生分享/PDF 资源边界、主线程复制与 Keystore 通道加固（子任务 1）；
- Android 通知、Widget（含 API 31 兼容与学期前周次修复）与 Release R8/ProGuard 配置核查修复（子任务 2）；
- V3 验收清单、覆盖升级方案（Schema v7）与构建发版文档升级（子任务 3）；
- Android V3 Release APK 正式签名构建、哈希/指纹校验与模拟器/真机总验收（子任务 4）。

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
- Android V3 收口必须执行：JDK 17 + Flutter 3.41.8 正式签名构建、产物 `JianSchedule_v${versionName}.apk`、证书指纹与 SHA-256 回填、覆盖升级（Schema v7）、备份恢复、Keystore/分享/PDF、通知与三款小组件、云同步与 AI 隐私告知（见 `docs/RELEASE_CHECKLIST.md`）。

## 7. 非目标

当前阶段不追求：

- 在 Android V3 总验收经用户审查通过前宣传或分发 Android 正式包；
- 广告、社交、校园社交和协作编辑；
- 默认上传用户学习数据；
- 用远程开关替代本地数据修复；
- 为兼容旧客户端保留无条件覆盖同步；
- 在数据安全未达标前大规模扩展新平台。
