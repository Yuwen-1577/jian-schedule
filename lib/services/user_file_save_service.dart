import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

typedef UserFileWriter = Future<void> Function(String path, Uint8List bytes);

class UserFileSaveService {
  UserFileSaveService({
    required FilePicker filePicker,
    required bool pickerWritesBytes,
    UserFileWriter? fileWriter,
  }) : _filePicker = filePicker,
       _pickerWritesBytes = pickerWritesBytes,
       _fileWriter = fileWriter ?? _writeFile;

  factory UserFileSaveService.platform() {
    return UserFileSaveService(
      filePicker: FilePicker.platform,
      // SYS-02：加 !kIsWeb 防护避免 Web 端访问 Platform 抛异常
      pickerWritesBytes: !kIsWeb && (Platform.isAndroid || Platform.isIOS),
    );
  }

  final FilePicker _filePicker;
  final bool _pickerWritesBytes;
  final UserFileWriter _fileWriter;

  Future<bool> saveText({
    required String content,
    required String fileName,
    required String dialogTitle,
    required String extension,
  }) async {
    return (await saveTextWithPath(
          content: content,
          fileName: fileName,
          dialogTitle: dialogTitle,
          extension: extension,
        )) !=
        null;
  }

  Future<String?> saveTextWithPath({
    required String content,
    required String fileName,
    required String dialogTitle,
    required String extension,
  }) {
    return saveBytesWithPath(
      bytes: Uint8List.fromList(utf8.encode(content)),
      fileName: fileName,
      dialogTitle: dialogTitle,
      extension: extension,
    );
  }

  Future<bool> saveBytes({
    required Uint8List bytes,
    required String fileName,
    required String dialogTitle,
    required String extension,
  }) async {
    return (await saveBytesWithPath(
          bytes: bytes,
          fileName: fileName,
          dialogTitle: dialogTitle,
          extension: extension,
        )) !=
        null;
  }

  static final RegExp _unsafeFileNameChars = RegExp(
    r'[<>:"/\\|?*\u0000-\u001F]',
  );

  /// 消毒保存文件名，剔除路径分隔符、控制字符与非法 Windows/POSIX 文件名字符（SYS-02）。
  static String sanitizeFileName(String raw, {String fallbackExtension = ''}) {
    var cleaned = raw.replaceAll(_unsafeFileNameChars, '_').trim();
    cleaned = cleaned.replaceAll(RegExp(r'^\.+'), '');
    if (cleaned.isEmpty) {
      cleaned = fallbackExtension.isEmpty
          ? 'export'
          : 'export.$fallbackExtension';
    }
    if (cleaned.length > 180) {
      cleaned = cleaned.substring(0, 180);
    }
    return cleaned;
  }

  Future<String?> saveBytesWithPath({
    required Uint8List bytes,
    required String fileName,
    required String dialogTitle,
    required String extension,
  }) async {
    final safeFileName = sanitizeFileName(
      fileName,
      fallbackExtension: extension,
    );
    final outputPath = await _filePicker.saveFile(
      dialogTitle: dialogTitle,
      fileName: safeFileName,
      type: FileType.custom,
      allowedExtensions: [extension],
      bytes: _pickerWritesBytes ? bytes : null,
      lockParentWindow: true,
    );
    if (outputPath == null) return null;

    if (!_pickerWritesBytes) {
      await _fileWriter(outputPath, bytes);
    }
    return outputPath;
  }

  /// 将文件选择器返回的真实路径格式化为用户可读的短标签（反映实际重命名后的文件名）。
  static String formatSavedPathLabel(
    String savedPath, {
    required String fallbackFileName,
  }) {
    final trimmed = savedPath.trim();
    if (trimmed.isEmpty) return fallbackFileName;
    var normalized = trimmed;
    if (normalized.startsWith('content://')) {
      try {
        normalized = Uri.decodeFull(normalized);
      } catch (_) {}
      final colonIdx = normalized.lastIndexOf(':');
      if (colonIdx != -1 && colonIdx + 1 < normalized.length) {
        normalized = normalized.substring(colonIdx + 1);
      }
    }
    final segments = normalized
        .split(RegExp(r'[/\\]+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) return fallbackFileName;
    final fileName = segments.last;
    if (segments.length >= 2) {
      final parent = segments[segments.length - 2];
      final lowerParent = parent.toLowerCase();
      if (parent.length <= 28 &&
          !parent.endsWith(':') &&
          lowerParent != '0' &&
          lowerParent != 'primary' &&
          lowerParent != 'document' &&
          lowerParent != 'cache' &&
          lowerParent != 'files') {
        return '$parent/$fileName';
      }
    }
    return fileName;
  }

  static Future<void> _writeFile(String path, Uint8List bytes) async {
    // SYS-02：采用同目录临时文件 + 原子 rename 写入，避免写盘中途断电/取消损坏原有目标文件
    final tmpPath = '$path.tmp.${DateTime.now().microsecondsSinceEpoch}';
    final tmpFile = File(tmpPath);
    try {
      await tmpFile.writeAsBytes(bytes, flush: true);
      await tmpFile.rename(path);
    } catch (_) {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      await File(path).writeAsBytes(bytes, flush: true);
    }
  }
}
