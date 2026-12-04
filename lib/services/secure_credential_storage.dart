import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/desktop_window_bar.dart';
import 'platform_share_service.dart';

/// 跨平台敏感凭证加密存储：
/// - Windows 桌面端通过 Win32 DPAPI (`CryptProtectData`) 按当前系统用户加密；
/// - Android 移动端通过 `AndroidKeyStore` AES-256-GCM 硬件密钥库加密；
/// - 读取旧版明文存储时自动无感迁移为 `enc:v1:` 密文；测试/不支持环境透明回退明文，不破坏离线可用性与单测。
class SecureCredentialStorage {
  SecureCredentialStorage({
    Future<String?> Function(String plain)? protect,
    Future<String?> Function(String cipher)? unprotect,
  }) : _protect = protect,
       _unprotect = unprotect;

  static const String _prefix = 'enc:v1:';

  final Future<String?> Function(String plain)? _protect;
  final Future<String?> Function(String cipher)? _unprotect;

  Future<String?> _defaultProtect(String plain) async {
    if (DesktopWindowService.isWindowsDesktop) {
      return DesktopWindowService.instance.protectSecret(plain);
    }
    if (PlatformShareService.isAndroidRuntime) {
      return PlatformShareService.instance.protectSecret(plain);
    }
    return null;
  }

  Future<String?> _defaultUnprotect(String cipher) async {
    if (DesktopWindowService.isWindowsDesktop) {
      return DesktopWindowService.instance.unprotectSecret(cipher);
    }
    if (PlatformShareService.isAndroidRuntime) {
      return PlatformShareService.instance.unprotectSecret(cipher);
    }
    return null;
  }

  Future<String> read(SharedPreferences prefs, String key) async {
    final stored = prefs.getString(key) ?? '';
    if (stored.isEmpty) return '';

    if (stored.startsWith(_prefix)) {
      final cipher = stored.substring(_prefix.length);
      final decrypted = await (_unprotect ?? _defaultUnprotect)(cipher);
      return decrypted ?? '';
    }

    // 检测到旧版明文值，尝试自动升级为加密存储
    final encrypted = await (_protect ?? _defaultProtect)(stored);
    if (encrypted != null && encrypted.isNotEmpty) {
      await prefs.setString(key, '$_prefix$encrypted');
    }
    return stored;
  }

  Future<void> write(SharedPreferences prefs, String key, String value) async {
    if (value.isEmpty) {
      await prefs.remove(key);
      return;
    }
    final encrypted = await (_protect ?? _defaultProtect)(value);
    if (encrypted != null && encrypted.isNotEmpty) {
      await prefs.setString(key, '$_prefix$encrypted');
    } else {
      await prefs.setString(key, value);
    }
  }

  Future<void> remove(SharedPreferences prefs, String key) async {
    await prefs.remove(key);
  }
}
