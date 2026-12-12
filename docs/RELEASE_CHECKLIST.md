# 简课表 Android V3 发布检查清单

> 适用基线：公开仓库 `Yuwen-1577/jian-schedule`（`3.0.0+31` 及之后合入 Android V3 加固与审查修复的工作分支）。
> 说明：所有实机勾选、APK SHA-256、签名证书指纹与 CI 链接均须在受控环境中实际核验后填写，严禁预填或编造。

## 0. 文档与范围门禁

- [ ] 本清单、`docs/build-guide.md`、`README.md` 与 `docs/ROADMAP.md` 的 Android 段落已与 `android/app/build.gradle.kts`、`.github/workflows/flutter-ci.yml` 对齐。
- [ ] 明确区分「静态核实事实」与「实机验证项」，未编造 APK 哈希、证书指纹或测试结果。
- [ ] Android 原生 P1-19 加固（子任务 1）与通知/小组件/R8 审查关键修复（子任务 2）已合入并经审查通过。

## 1. 代码与版本（保留并升级自 V2）

- [ ] 从最新 `master` 切出干净工作分支，确认没有混入 `AGENTS.md`、签名文件、APK、`key.properties`、`deploy/.env`、真实网页或其他无关文件。
- [ ] `pubspec.yaml` 的版本名与构建号符合发布预期（当前基线 `3.0.0+31`）；若递增则同步记录新旧对照。
- [ ] `README.md` 的功能说明、APK 路径、升级说明与更新日志已同步到实际发布内容。
- [ ] 本地 `flutter pub get`、`flutter analyze`、`flutter test` 全部通过；`pubspec.lock` 无非预期漂移。
- [ ] 目标提交上 GitHub Actions「Flutter CI」4 项门禁通过（Ubuntu Debug APK / Windows Release / Deno `ai-proxy` / Secret Scan）。

## 2. Android 构建与安全（V2 门禁保留 + V3 对齐）

- [ ] 使用 **JDK 17** + **Flutter 3.41.8**（与 CI 钉扎一致）构建正式 APK。
- [ ] 本机 Android SDK 满足 Flutter 3.41.8 插件默认（推荐 `platforms/android-36`，`build-tools` 35+）。
- [ ] Release 使用正式签名（`android/app/release.keystore` + `android/key.properties` 或环境变量 `STORE_PASSWORD` / `KEY_ALIAS` / `KEY_PASSWORD`），**未**使用 `-PuseDebugSigning=true`。
- [ ] Release 启用 `android/app/proguard-rules.pro`（Gson 规则）与 `res/raw/keep.xml`（保留 `@mipmap/ic_launcher`）。
- [ ] 产物命名规则为 `JianSchedule_v${versionName}.apk`（例如 `JianSchedule_v3.0.0.apk`）。
- [ ] 核对包名 `com.suda.yzune.class_schedule`、版本名/版本号、**签名证书指纹**、**APK SHA-256**（回填至任务汇报与发版记录）。
- [ ] 主 Manifest `android:allowBackup="false"` 且配置 `dataExtractionRules`；Release 未开启明文 HTTP；仅 Debug Manifest 允许 `usesCleartextTraffic="true"`。
- [ ] 仓库、日志、CI、Notion 中不包含账号、Cookie、原始 HTML、完整教务网址、签名密码、`deploy/.env` 或私钥。

## 3. 覆盖升级与本地数据（V3 新增）

- [ ] 在模拟器/真机从上一个同签名正式版覆盖安装至 V3。
- [ ] 覆盖升级后 SQLite **Schema v7 迁移成功**，原有课表集/学期、课程、节次时间、任务、笔记、题库与错题无丢失。
- [ ] 升级后冷启动无崩溃，抽样核对升级前后关键数据一致。

## 4. JSON 备份 / 恢复与自动恢复点（V3 新增）

- [ ] V3 完整 JSON 备份可通过系统文件界面保存（如 Download），覆盖课程、任务、笔记、题库和错题。
- [ ] 通过普通文件选择器恢复备份后数据一致。
- [ ] 自动恢复点管理：可查看/创建/回滚，异常中断不留下半残库。

## 5. 云同步与 Local-First（V3 新增）

- [ ] 登录后账号/项目隔离正确；切换账号或退出后本地游客写入不挂到旧 `owner_id`。
- [ ] Access Token 过期场景下 JWT 自动刷新成功；刷新失败时提示重新登录而非静默丢数据。
- [ ] 离线写入后恢复网络的冲突处理可感知（冲突恢复 UI），不出现无提示覆盖。
- [ ] 「忘记密码」流程可发出重置请求（或按测试环境等价验证）。
- [ ] **未登录**时 Local-First：课表、学习工作台、BYOK AI（若配置）离线完整可用，不强制云端。

## 6. Keystore / 系统分享 / PDF（V3 新增；P1-19 验收）

- [ ] AndroidKeyStore AES-256-GCM 凭证读写成功；加密不可用时 **fail-closed**（拒绝明文落盘）。
- [ ] 系统分享（`ACTION_SEND` / `ACTION_SEND_MULTIPLE`）接收：大文件/多文件在后台线程复制不 ANR；超限/超时自动清理 `.part` 半成品；拒绝 `file://` 与本应用私有 Provider URI。
- [ ] 扫描 PDF 转图：宽度/高度/像素/字节预算生效；OOM 转为可恢复错误，不崩溃。

## 7. 通知与 3 款桌面小组件（V3 新增）

- [ ] 课程提醒与 DDL/考试通知在 **Release 包（R8 启用）** 下可正常排程触发，总待发配额留有余量（400 + 64 < 500）；重启/覆盖升级后恢复行为符合预期。
- [ ] 列表 / 紧凑 / 周视图三款小组件添加、点击拉起 App、周次与单双周显示正确（学期开始前 1–6 天不误显第 1 周，Android 7–11 紧凑小组件不崩）。
- [ ] 跨天/时区变更后刷新正常；空课表或单条损坏 JSON 不导致小组件崩溃。

## 8. AI 隐私与写入保护（V3 新增）

- [ ] AI 发送前弹出隐私告知；未授权不得外发。
- [ ] 写入类结果先预览，确认后才落库；撤销具备版本/冲突保护，冲突时有提示而非静默覆盖。

## 9. 教务导入隐私清理（V2 门禁保留）

- [ ] 如触发教务导入/外部导入验证，确认安全结构报告与脱敏页面不含敏感值；退出后网址、Cookie、HTML 与登录态无持久化。

## 10. 模拟器 / 真机收尾

- [ ] 验收结束后关闭 ADB root（若曾开启），清理临时数据库、截图、诊断文件与 `cacheDir/shared_ai` 残留。
- [ ] 回填表已记录版本、文件名、SHA-256、证书指纹及逐项验证结论。

## 11. GitHub 发布（须用户明确授权）

- [ ] 修复分支已推送并按约定合入 `master`（无强制推送或改写历史）——**仅在用户授权后**。
- [ ] 正式标签指向通过验收的提交；Release 标题、说明、兼容性警告、APK 名称与摘要正确。
- [ ] 新版本设为 Latest；上一版本按计划保留。
- [ ] 签名备份目录（仅用户本机）记录提交、标签、Release URL、证书指纹、APK SHA-256 和验收结果；**密钥永不入库**。
