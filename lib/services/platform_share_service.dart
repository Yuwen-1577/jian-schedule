import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android 系统分享（ACTION_SEND / ACTION_SEND_MULTIPLE）传入的载荷。
class IncomingSharePayload {
  const IncomingSharePayload({
    this.text = '',
    this.filePaths = const [],
  });

  final String text;
  final List<String> filePaths;

  bool get isEmpty => text.trim().isEmpty && filePaths.isEmpty;
}

/// Android 原生桥接服务：系统分享接收、PdfRenderer 扫描页转图、Android Keystore 密钥保护。
class PlatformShareService {
  PlatformShareService._() {
    if (isAndroidRuntime) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onSharedPayload') {
          final parsed = _parsePayload(call.arguments);
          if (parsed != null && !parsed.isEmpty) {
            _shareController.add(parsed);
          }
        }
      });
    }
  }

  static final PlatformShareService instance = PlatformShareService._();

  static const MethodChannel _channel = MethodChannel(
    'com.suda.yzune.class_schedule/platform_ai',
  );

  static bool get isAndroidRuntime =>
      !kIsWeb &&
      Platform.isAndroid &&
      !Platform.environment.containsKey('FLUTTER_TEST');

  final StreamController<IncomingSharePayload> _shareController =
      StreamController<IncomingSharePayload>.broadcast();

  Stream<IncomingSharePayload> get onShare => _shareController.stream;

  Future<IncomingSharePayload?> consumeInitialPayload() async {
    if (!isAndroidRuntime) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'getInitialSharedPayload',
      );
      final parsed = _parsePayload(raw);
      return (parsed == null || parsed.isEmpty) ? null : parsed;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 将扫描版 PDF 的前 `maxPages` 页渲染为 JPEG 字节数组（仅 Android 原生 PdfRenderer 支持）。
  Future<List<Uint8List>> renderPdfPages(
    String path, {
    int maxPages = 3,
  }) async {
    if (!isAndroidRuntime) return const [];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>(
        'renderPdfPages',
        {'path': path, 'maxPages': maxPages},
      );
      if (raw == null) return const [];
      return raw.whereType<Uint8List>().where((b) => b.isNotEmpty).toList();
    } on MissingPluginException {
      return const [];
    } catch (_) {
      return const [];
    }
  }

  Future<String?> protectSecret(String plain) async {
    if (!isAndroidRuntime) return null;
    try {
      return await _channel.invokeMethod<String>('protectSecret', plain);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> unprotectSecret(String cipher) async {
    if (!isAndroidRuntime) return null;
    try {
      return await _channel.invokeMethod<String>('unprotectSecret', cipher);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static IncomingSharePayload? _parsePayload(dynamic raw) {
    if (raw is! Map) return null;
    final text = (raw['text'] ?? '').toString().trim();
    final pathsRaw = raw['paths'];
    final paths = <String>[];
    if (pathsRaw is List) {
      for (final item in pathsRaw) {
        final p = item?.toString().trim() ?? '';
        if (p.isNotEmpty) paths.add(p);
      }
    }
    return IncomingSharePayload(text: text, filePaths: paths);
  }
}
