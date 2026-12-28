import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/desktop_window_bar.dart';
import 'platform_share_service.dart';

/// 当生产环境的系统级加密保护不可用时抛出的显式失败异常（P1-11 fail-closed）。
class SecureStorageException implements Exception {
  const SecureStorageException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 跨平台敏感凭证加密存储：
/// - Windows 桌面端通过 Win32 DPAPI (`CryptProtectData`) 按当前系统用户加密；
/// - Android 移动端通过 `AndroidKeyStore` AES-256-GCM 硬件密钥库加密；
/// - 生产环境严格 fail-closed：加密失败时拒绝明文落盘并抛出 [SecureStorageException]；
/// - 仅在单元测试环境（未注入自定义加密器时）或显式指定回退开关时允许明文桩存储。
class SecureCredentialStorage {
  SecureCredentialStorage({
    Future<String?> Function(String plain)? protect,
    Future<String?> Function(String cipher)? unprotect,
    bool? allowInsecurePlaintextFallback,
  }) : _protect = protect,
       _unprotect = unprotect,
       _allowInsecurePlaintextFallback = allowInsecurePlaintextFallback;

  static const String _prefix = 'enc:v1:';

  final Future<String?> Function(String plain)? _protect;
  final Future<String?> Function(String cipher)? _unprotect;
  final bool? _allowInsecurePlaintextFallback;

  bool get _canFallbackToPlaintext {
    if (_allowInsecurePlaintextFallback != null) {
      return _allowInsecurePlaintextFallback;
    }
    return !kReleaseMode &&
        !kIsWeb &&
        Platform.environment.containsKey('FLUTTER_TEST') &&
        _protect == null;
  }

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

    // 检测到旧版明文值，尝试自动升级为加密存储；生产环境下升级失败不保留静态明文
    final encrypted = await (_protect ?? _defaultProtect)(stored);
    if (encrypted != null && encrypted.isNotEmpty) {
      await prefs.setString(key, '$_prefix$encrypted');
      return stored;
    }
    if (_canFallbackToPlaintext) {
      return stored;
    }
    await prefs.remove(key);
    return '';
  }

  Future<void> write(SharedPreferences prefs, String key, String value) async {
    if (value.isEmpty) {
      await prefs.remove(key);
      return;
    }
    final encrypted = await (_protect ?? _defaultProtect)(value);
    if (encrypted != null && encrypted.isNotEmpty) {
      await prefs.setString(key, '$_prefix$encrypted');
      return;
    }
    if (_canFallbackToPlaintext) {
      await prefs.setString(key, value);
      return;
    }
    throw const SecureStorageException(
      '当前系统安全凭证存储不可用，已拒绝明文保存敏感密钥或登录令牌',
    );
  }

  Future<void> remove(SharedPreferences prefs, String key) async {
    await prefs.remove(key);
  }
}
