# 构建指南

> 对齐基准：`android/app/build.gradle.kts` 与 `.github/workflows/flutter-ci.yml`。

## 环境钉扎（与 CI 一致）

| 组件 | 要求 | 说明 |
| --- | --- | --- |
| JDK | **17**（Amazon Corretto / Eclipse Temurin 等） | 与 CI 及 `build.gradle.kts` `JavaVersion.VERSION_17` 一致 |
| Flutter | **3.41.8** stable（泛用场景 3.41+） | 推荐与 CI 钉扎版本完全一致，避免 `compileSdk` 默认值漂移 |
| Dart | 随 Flutter 3.41.8（`pubspec.yaml` 约束 `>=3.11.0 <4.0.0`） | 内置 |
| Android SDK | 推荐 `platforms;android-36` + `build-tools` **35+**（minSdk 24，旧文「35+」视为下限） | `compileSdk`/`targetSdk` 委托 `flutter.compileSdkVersion` 等 |
| 正式签名 | 本机 `android/app/release.keystore` + `android/key.properties` **或** 环境变量 | **严禁**提交至 Git、CI 或公开协作文档 |

## 从头构建的完整步骤

### 1. 安装 Java JDK 17

```powershell
winget install Amazon.Corretto.17.JDK
```

验证：`java -version` 应显示 `17.x`。

### 2. 安装 Android SDK

```bash
sdkmanager "platform-tools" "build-tools;35.0.0" "platforms;android-36" "cmdline-tools;latest"
yes | sdkmanager --licenses
```

环境变量示例（按本机路径调整）：

```bash
export ANDROID_HOME="$HOME/AppData/Local/Android/Sdk"
export JAVA_HOME="/c/Program Files/Amazon Corretto/jdk17.0.19_10"
```

### 3. 安装 Flutter SDK 3.41.8

```bash
git clone https://github.com/flutter/flutter.git -b 3.41.8 --depth 1 /d/flutter
export PATH="/d/flutter/bin:$PATH"
flutter doctor
```

### 4. 获取源码并安装依赖

```bash
cd <project-dir>/
flutter pub get
git diff --exit-code -- pubspec.lock
```

### 5. 配置正式签名（仅本机）

在 `android/key.properties`（位于 `android/` 根目录，与 `app/` 同级，**勿提交**）写入：

```properties
storePassword=***
keyPassword=***
keyAlias=release
```

并将正式密钥库放于 `android/app/release.keystore`（**勿提交**）；或者通过环境变量 `STORE_PASSWORD`、`KEY_ALIAS`、`KEY_PASSWORD` 注入。

> 仅本地调试可用 `-PuseDebugSigning=true` 让 Release 变体临时借用 Debug 签名；**正式发布包严禁使用**。

### 6. 构建正式 APK

```bash
flutter build apk --release
```

- 产物文件名（由 `android/app/build.gradle.kts` `applicationVariants` 自动重命名）：`JianSchedule_v3.0.0.apk`（随 `versionName` 变化）
- 常见输出目录：`build/app/outputs/flutter-apk/`（若 Gradle 变体目录不同，以实际生成的 `JianSchedule_v*.apk` 为准）

如需在编译期注入公开 Supabase 配置（`SUPABASE_ANON_KEY` 为客户端公开密钥，非服务端密钥）：

```bash
flutter build apk --release \
  --dart-define=SUPABASE_URL=https://<your-project>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<your-anon-public-key>
```

### 7. 安装到设备

```bash
adb install -r build/app/outputs/flutter-apk/JianSchedule_v3.0.0.apk
```

覆盖升级请使用 `-r`，安装后按 [RELEASE_CHECKLIST.md](RELEASE_CHECKLIST.md) 逐项验收。

### 8. 校验签名与哈希（正式发版前）

```bash
sha256sum build/app/outputs/flutter-apk/JianSchedule_v3.0.0.apk
apksigner verify --print-certs build/app/outputs/flutter-apk/JianSchedule_v3.0.0.apk
```

## CI 门禁摘要（不接触正式签名）

- Ubuntu：`flutter analyze` → `flutter test` → `flutter build apk --debug`
- Windows：`flutter analyze` → `flutter test` → `flutter build windows --release`
- Deno：`supabase/functions/ai-proxy` `deno check` + `deno test`
- Secret scan：扫描跟踪文件中的私钥头、`sk-`、`ghp_`、`STORE_PASSWORD=` 等敏感模式

## 常见问题

| 问题 | 解决 |
| --- | --- |
| `"plugins require symlink support"` | 开启 Windows 开发者模式 |
| NDK license not accepted | `yes \| sdkmanager --licenses` |
| NDK `source.properties` missing | 删除 `$ANDROID_HOME/ndk/` 重试 |
| Kotlin daemon compilation failed | `flutter clean` 后重试 |
| Lint: MainActivity not Activity | 清除构建缓存后重试 |
| HTTP 429 from `dl.google.com` | 高频下载触发限流，稍后重试 |
| Release 签名密码为空导致失败 | 检查本机 `android/key.properties` 或环境变量；勿将密钥写入仓库 |
| 找不到 `app-release.apk` | 已重命名为 `JianSchedule_v${versionName}.apk` |

## 安全红线

- 严禁提交：`android/app/release.keystore`、`android/key.properties`、`deploy/.env`、含真实密码的日志或未经授权的正式 APK。
- 文档与 CI 示例中的密钥一律使用占位符。
