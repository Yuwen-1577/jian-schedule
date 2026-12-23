import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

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
      pickerWritesBytes: Platform.isAndroid || Platform.isIOS,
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

  Future<String?> saveBytesWithPath({
    required Uint8List bytes,
    required String fileName,
    required String dialogTitle,
    required String extension,
  }) async {
    final outputPath = await _filePicker.saveFile(
      dialogTitle: dialogTitle,
      fileName: fileName,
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

  static Future<void> _writeFile(String path, Uint8List bytes) {
    return File(path).writeAsBytes(bytes, flush: true);
  }
}
