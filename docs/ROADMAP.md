# 简课表 V3 路线图

> 当前版本：`v3.0.0-alpha.1`
> 当前阶段：Windows V3 便携预览版验证 + 后端与 CI 稳定
> Android V3：暂缓，待 Windows 与后端统一收口后恢复

## 1. 当前状态

`v3.0.0-alpha.1` Windows x64 便携预览版已通过 GitHub Pre-release 发布，可直接下载解压运行。

已落地能力：

- Windows V3 桌面工作台、命令面板、拖放、DPAPI 凭证保护；
- Windows 原生 C++ 健壮性修复与 MSVC CFG 加固；
- SQLite Schema v5 安全 upsert，移除父表 `INSERT OR REPLACE` 级联删除风险；
- V3 全量备份与自动恢复点；
- AI 预览、单事务提交、版本保护撤销；
- 客户端接入 `sync_push_batch` 条件 LWW；
- `(updated_at, id)` 键集分页；
- 账号、项目、会话和游标隔离；
- 凭证 fail-closed，不再静默回退明文；
- 文档、ZIP、XML、PDF、图片和 WakeUp 资源边界；
- AI 发送前隐私告知、首次授权确认、上下文精简开关和授权重置；
- Supabase 复合主键/外键、RLS、服务端时间戳和原子配额；
- Ubuntu / Windows / Deno CI 与基础秘密扫描；
- Supabase 无痕自检脚本 `tests/v3_hardening_smoke.sql`。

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

### v3.0.0-alpha.2：Windows 与后端稳定

- 在真实 Windows 环境验证预览版升级、备份恢复、云同步和 AI 配额；
- 运行 Supabase smoke SQL 并修复集成问题；
- 完善同步冲突提示和恢复路径；
- 修复 Windows 原生边界问题；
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
