import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:syncfusion_flutter_pdf/pdf.dart';
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart';

import 'platform_share_service.dart';
import 'server_contracts.dart';

/// 附件类型分类。
enum AiAttachmentKind { document, image, text }

/// 端侧文档/图片提取与预算控制后的统一附件模型。
class AiAttachment {
  const AiAttachment({
    required this.id,
    required this.name,
    required this.kind,
    this.path,
    this.mimeType = 'text/plain',
    this.sizeBytes = 0,
    this.imageBytes,
    this.extractedText = '',
    this.pageCount = 0,
    this.wasTruncated = false,
    this.truncationNote,
    this.scannedImages = const [],
    this.errorMessage,
    this.warningMessage,
  });

  final String id;
  final String name;
  final AiAttachmentKind kind;
  final String? path;
  final String mimeType;
  final int sizeBytes;
  final Uint8List? imageBytes;
  final String extractedText;
  final int pageCount;
  final bool wasTruncated;
  final String? truncationNote;
  final List<AiImagePayload> scannedImages;
  final String? errorMessage;
  final String? warningMessage;

  bool get hasError => errorMessage != null && errorMessage!.isNotEmpty;
  bool get hasUsableContent =>
      !hasError &&
      (extractedText.trim().isNotEmpty ||
          (imageBytes != null && imageBytes!.isNotEmpty) ||
          scannedImages.isNotEmpty);
}

/// 文本预算裁剪结果（优先保留大纲、评分、考试、DDL、教学日历与章节要点）。
class BudgetedTextResult {
  const BudgetedTextResult({
    required this.text,
    required this.wasTruncated,
    required this.totalChars,
    required this.keptChars,
    this.truncationNote,
    this.detectedHeadings = const [],
  });

  final String text;
  final bool wasTruncated;
  final int totalChars;
  final int keptChars;
  final String? truncationNote;
  final List<String> detectedHeadings;
}

/// 跨平台纯 Dart 多格式文档提取与预处理服务：
/// - 支持 `.txt` / `.md` / `.markdown` / `.csv` / `.json`
/// - 支持 `.docx`（段落与 Markdown 表格）、`.pptx`（按页排序幻灯片 + 演讲者备注）、`.xlsx`（共享字符串 + 表格）
/// - 支持 `.pdf`（`syncfusion_flutter_pdf` 文本提取 + 加密检测 + 扫描版 PDF 自动降级为图像页）
/// - 支持 `.png` / `.jpg` / `.jpeg` / `.webp` / `.bmp` / `.gif`（按托管/BYOK 模式自动执行原图大小上限保护）
class DocumentExtractService {
  DocumentExtractService._();

  static const int defaultTextBudgetChars = 18000;
  static const int maxDocumentFileBytes = 25 * 1024 * 1024;
  static const int maxImageBytesServerManaged = 5500 * 1024; // ~5.5MB -> <= 7.5MB base64 < 8MB ai-proxy limit
  static const int maxImageBytesCustomKey = 10 * 1024 * 1024;

  // P1-18 文档与图像解析资源边界（防止 ZIP 炸弹、深层 XML、超长 PDF、伪装/超大图片导致 OOM/卡死）
  static const int maxZipEntries = 500;
  static const int maxSingleXmlEntryBytes = 4 * 1024 * 1024;
  static const int maxTotalZipUncompressedBytes = 32 * 1024 * 1024;
  static const double maxZipCompressionRatio = 100.0;
  static const int maxXmlDepth = 64;
  static const int maxXmlNodes = 80000;
  static const int maxExtractedRawChars = 200000;
  static const int maxPdfPagesToInspect = 80;
  static const int maxPdfExtractedChars = 120000;
  static const int maxImageDimension = 12000;
  static const int maxImagePixels = 40000000;

  static const Set<String> supportedTextExts = {
    '.txt',
    '.md',
    '.markdown',
    '.csv',
    '.json',
  };
  static const Set<String> supportedOfficeExts = {'.docx', '.pptx', '.xlsx'};
  static const Set<String> supportedImageExts = {
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.bmp',
    '.gif',
  };
  static const Set<String> supportedExtensions = {
    ...supportedTextExts,
    ...supportedOfficeExts,
    '.pdf',
    ...supportedImageExts,
  };

  static const _uuid = Uuid();

  static final RegExp _multiNewlineRx = RegExp(r'\n{3,}');
  static final RegExp _whitespaceRx = RegExp(r'\s+');
  static final RegExp _dtdEntityRx = RegExp(
    r'<!(?:DOCTYPE|ENTITY)\b',
    caseSensitive: false,
  );
  static final RegExp _pptxSlideRx = RegExp(
    r'^ppt/slides/slide(\d+)\.xml$',
    caseSensitive: false,
  );
  static final RegExp _pptxNoteRx = RegExp(
    r'^ppt/notesslides/notesslide(\d+)\.xml$',
    caseSensitive: false,
  );
  static final RegExp _xlsxSheetRx = RegExp(
    r'^xl/worksheets/sheet(\d+)\.xml$',
    caseSensitive: false,
  );
  static final RegExp _headingsDetectRx = RegExp(
    r'^(?:#{1,3}\s+.+|第[一二三四五六七八九十\d]+[章讲节周].*)$',
    multiLine: true,
  );
  static final RegExp _highSignalRx = RegExp(
    r'(考核|成绩|占比|平时|期中|期末|考试|作业|实验|截止|DDL|提交|教学日历|进度|第\s*\d+\s*周|学分|参考书|教材|重点|难点|核心|目录|大纲)',
    caseSensitive: false,
  );
  static final RegExp _splitHeadingRx = RegExp(
    r'^(?:#{1,3}\s+|---\s*第\s*\d+\s*页\s*---|第[一二三四五六七八九十\d]+[章讲单元]\s*)',
  );
  static const int _textIsolateThresholdBytes = 8 * 1024;

  /// 从本地文件路径读取并解析附件（调用 AI 之前完成零 Token 格式与大小校验）。
  static Future<AiAttachment> extractFromFile(
    String filePath, {
    AiRouteMode routeMode = AiRouteMode.customApiKey,
    int textBudgetChars = defaultTextBudgetChars,
    Future<List<Uint8List>> Function(String path, {int maxPages})?
    pdfPageRenderer,
  }) async {
    final file = File(filePath);
    final name = p.basename(filePath);
    final ext = p.extension(filePath).toLowerCase();

    if (!await file.exists()) {
      return AiAttachment(
        id: _uuid.v4(),
        name: name,
        path: filePath,
        kind: AiAttachmentKind.document,
        errorMessage: '找不到文件「$name」，请确认文件未被移动或删除',
      );
    }

    final size = await file.length();
    if (size == 0) {
      return AiAttachment(
        id: _uuid.v4(),
        name: name,
        path: filePath,
        kind: AiAttachmentKind.document,
        errorMessage: '文件「$name」为空文件，无法解析',
      );
    }

    final unsupportedReason = unsupportedReasonForExtension(ext);
    if (unsupportedReason != null) {
      return AiAttachment(
        id: _uuid.v4(),
        name: name,
        path: filePath,
        kind: AiAttachmentKind.document,
        sizeBytes: size,
        errorMessage: unsupportedReason,
      );
    }

    if (supportedImageExts.contains(ext)) {
      // IO-05：磁盘图片统一走 extractFromBytes 管道，确保磁盘 .bmp 也能无损转码 PNG 并受托管 5.5 MB 上限约束
      final preReadLimit = ext == '.bmp'
          ? 32 * 1024 * 1024
          : (routeMode == AiRouteMode.serverManaged
              ? maxImageBytesServerManaged
              : maxImageBytesCustomKey);
      if (size > preReadLimit) {
        final limitMb = (preReadLimit / (1024 * 1024)).toStringAsFixed(1);
        return AiAttachment(
          id: _uuid.v4(),
          name: name,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: size,
          errorMessage: routeMode == AiRouteMode.serverManaged && ext != '.bmp'
              ? '官方托管模式单张图片上限为 $limitMb MB，当前图片过大，请裁剪压缩或切换自备 API Key'
              : '图片过大（超过 $limitMb MB 上限），请压缩后重试',
        );
      }
      final bytes = await file.readAsBytes();
      return extractFromBytes(
        bytes: bytes,
        fileName: name,
        filePath: filePath,
        routeMode: routeMode,
        textBudgetChars: textBudgetChars,
        pdfPageRenderer: pdfPageRenderer,
      );
    }

    if (size > maxDocumentFileBytes) {
      return AiAttachment(
        id: _uuid.v4(),
        name: name,
        path: filePath,
        kind: AiAttachmentKind.document,
        sizeBytes: size,
        errorMessage: '文档过大（超过 25 MB），请拆分章节或导出关键页后重试',
      );
    }

    final bytes = await file.readAsBytes();
    return extractFromBytes(
      bytes: bytes,
      fileName: name,
      filePath: filePath,
      routeMode: routeMode,
      textBudgetChars: textBudgetChars,
      pdfPageRenderer: pdfPageRenderer,
    );
  }

  /// 直接从内存字节解析（支持剪贴板粘贴图片、单测与跨平台无缝测试）。
  static Future<AiAttachment> extractFromBytes({
    required Uint8List bytes,
    required String fileName,
    String? filePath,
    String? mimeTypeOverride,
    AiRouteMode routeMode = AiRouteMode.customApiKey,
    int textBudgetChars = defaultTextBudgetChars,
    Future<List<Uint8List>> Function(String path, {int maxPages})?
    pdfPageRenderer,
    Future<Uint8List?> Function(Uint8List bmpBytes)? bmpToPngTranscoder,
  }) async {
    final ext = p.extension(fileName).toLowerCase();

    if (bytes.isEmpty) {
      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.document,
        errorMessage: '附件「$fileName」内容为空',
      );
    }

    if (supportedImageExts.contains(ext) ||
        (mimeTypeOverride?.startsWith('image/') ?? false)) {
      var effectiveBytes = bytes;
      var effectiveName = fileName;
      final limit = routeMode == AiRouteMode.serverManaged
          ? maxImageBytesServerManaged
          : maxImageBytesCustomKey;
      // 原始 BMP（如 Windows 剪贴板 1080p 截图约 8.3 MB）需先校验文件头与像素上限，
      // 再自动无损转码为 PNG（通常 < 500 KB），避免触发 5.5 MB 上限或被 ai-proxy 400 拒收。
      const maxRawBmpBytes = 32 * 1024 * 1024;
      var inspected = inspectImageBytes(effectiveBytes);
      if (inspected != null && inspected.mimeType == 'image/bmp') {
        if (effectiveBytes.length > maxRawBmpBytes) {
          return AiAttachment(
            id: _uuid.v4(),
            name: effectiveName,
            path: filePath,
            kind: AiAttachmentKind.image,
            mimeType: 'image/bmp',
            sizeBytes: effectiveBytes.length,
            errorMessage: 'BMP 原始图片过大（超过 32 MB），请裁剪或另存为 PNG/JPG 后重试',
          );
        }
        if (inspected.width > maxImageDimension ||
            inspected.height > maxImageDimension ||
            inspected.width * inspected.height > maxImagePixels) {
          return AiAttachment(
            id: _uuid.v4(),
            name: effectiveName,
            path: filePath,
            kind: AiAttachmentKind.image,
            mimeType: inspected.mimeType,
            sizeBytes: effectiveBytes.length,
            errorMessage:
                '图片分辨率过大（${inspected.width}×${inspected.height}），请缩放后重试',
          );
        }
        final transcoded = await (bmpToPngTranscoder ?? _defaultTranscodeBmpToPng)(
          effectiveBytes,
        );
        if (transcoded != null && transcoded.isNotEmpty) {
          final pngInspected = inspectImageBytes(transcoded);
          if (pngInspected != null) {
            effectiveBytes = transcoded;
            inspected = pngInspected;
            if (effectiveName.toLowerCase().endsWith('.bmp')) {
              effectiveName =
                  '${effectiveName.substring(0, effectiveName.length - 4)}.png';
            }
          }
        } else if (routeMode == AiRouteMode.serverManaged) {
          return AiAttachment(
            id: _uuid.v4(),
            name: effectiveName,
            path: filePath,
            kind: AiAttachmentKind.image,
            mimeType: 'image/bmp',
            sizeBytes: effectiveBytes.length,
            errorMessage: '官方托管模式暂不支持 BMP 图片，请转换为 PNG 或 JPG 后重试',
          );
        }
      }

      if (effectiveBytes.length > limit) {
        final limitMb = (limit / (1024 * 1024)).toStringAsFixed(1);
        return AiAttachment(
          id: _uuid.v4(),
          name: effectiveName,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: inspected?.mimeType ??
              mimeTypeOverride ??
              mimeTypeForExtension(ext),
          sizeBytes: effectiveBytes.length,
          errorMessage: '图片超过 $limitMb MB 上限，请裁剪或压缩后重试',
        );
      }
      if (inspected == null) {
        return AiAttachment(
          id: _uuid.v4(),
          name: effectiveName,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: mimeTypeOverride ?? mimeTypeForExtension(ext),
          sizeBytes: effectiveBytes.length,
          errorMessage: '「$effectiveName」不是有效的图片文件（文件头校验失败或格式损坏）',
        );
      }
      if (inspected.width > maxImageDimension ||
          inspected.height > maxImageDimension ||
          inspected.width * inspected.height > maxImagePixels) {
        return AiAttachment(
          id: _uuid.v4(),
          name: effectiveName,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: inspected.mimeType,
          sizeBytes: effectiveBytes.length,
          errorMessage:
              '图片分辨率过大（${inspected.width}×${inspected.height}），请缩放后重试',
        );
      }
      return AiAttachment(
        id: _uuid.v4(),
        name: effectiveName,
        path: filePath,
        kind: AiAttachmentKind.image,
        mimeType: inspected.mimeType,
        sizeBytes: effectiveBytes.length,
        imageBytes: effectiveBytes,
      );
    }

    final unsupported = unsupportedReasonForExtension(ext);
    if (unsupported != null) {
      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.document,
        sizeBytes: bytes.length,
        errorMessage: unsupported,
      );
    }

    try {
      if (supportedTextExts.contains(ext)) {
        final budgeted = bytes.length >= _textIsolateThresholdBytes
            ? await Isolate.run(
                () => _extractTextBudgetedInIsolate(bytes, textBudgetChars),
              )
            : _extractTextBudgetedInIsolate(bytes, textBudgetChars);
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.text,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        );
      }

      if (ext == '.docx') {
        final budgeted = await Isolate.run(
          () => _extractDocxBudgetedInIsolate(bytes, textBudgetChars),
        );
        if (budgeted == null) {
          return AiAttachment(
            id: _uuid.v4(),
            name: fileName,
            path: filePath,
            kind: AiAttachmentKind.document,
            mimeType: mimeTypeForExtension(ext),
            sizeBytes: bytes.length,
            errorMessage: '未在「$fileName」中提取到有效文字（可能全为图片）',
          );
        }
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        );
      }

      if (ext == '.pptx') {
        final result = await Isolate.run(
          () => _extractPptxBudgetedInIsolate(bytes, textBudgetChars),
        );
        if (result.budgeted == null) {
          return AiAttachment(
            id: _uuid.v4(),
            name: fileName,
            path: filePath,
            kind: AiAttachmentKind.document,
            mimeType: mimeTypeForExtension(ext),
            sizeBytes: bytes.length,
            pageCount: result.slideCount,
            errorMessage: '未在「$fileName」的幻灯片中提取到文字内容（可能为纯图 PPT）',
          );
        }
        final budgeted = result.budgeted!;
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          pageCount: result.slideCount,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        );
      }

      if (ext == '.xlsx') {
        final result = await Isolate.run(
          () => _extractXlsxBudgetedInIsolate(bytes, textBudgetChars),
        );
        if (result.budgeted == null) {
          return AiAttachment(
            id: _uuid.v4(),
            name: fileName,
            path: filePath,
            kind: AiAttachmentKind.document,
            mimeType: mimeTypeForExtension(ext),
            sizeBytes: bytes.length,
            pageCount: result.sheetCount,
            errorMessage: '未在表格「$fileName」中读取到单元格数据',
          );
        }
        final budgeted = result.budgeted!;
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          pageCount: result.sheetCount,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        );
      }

      if (ext == '.pdf') {
        return await _extractPdfAttachment(
          bytes: bytes,
          fileName: fileName,
          filePath: filePath,
          routeMode: routeMode,
          textBudgetChars: textBudgetChars,
          pdfPageRenderer: pdfPageRenderer,
        );
      }
    } on FormatException catch (e) {
      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.document,
        sizeBytes: bytes.length,
        errorMessage: '解析「$fileName」受限：${e.message}',
      );
    } catch (e) {
      final msg = e.toString();
      if (msg.toLowerCase().contains('password') ||
          msg.toLowerCase().contains('encrypt')) {
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          sizeBytes: bytes.length,
          errorMessage: '检测到加密或受密码保护的文档「$fileName」，请先解除密码或截图导入',
        );
      }
      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.document,
        sizeBytes: bytes.length,
        errorMessage: '解析「$fileName」失败：文件可能已损坏或格式不标准',
      );
    }

    return AiAttachment(
      id: _uuid.v4(),
      name: fileName,
      path: filePath,
      kind: AiAttachmentKind.document,
      sizeBytes: bytes.length,
      errorMessage: '暂不支持解析「$fileName」',
    );
  }

  static BudgetedTextResult _extractTextBudgetedInIsolate(
    Uint8List bytes,
    int textBudgetChars,
  ) {
    final rawText = _decodeTextBytes(bytes);
    return budgetDocumentText(rawText, maxChars: textBudgetChars);
  }

  static BudgetedTextResult? _extractDocxBudgetedInIsolate(
    Uint8List bytes,
    int textBudgetChars,
  ) {
    final rawText = extractDocxText(bytes);
    if (rawText.trim().isEmpty) return null;
    return budgetDocumentText(rawText, maxChars: textBudgetChars);
  }

  static ({int slideCount, BudgetedTextResult? budgeted})
  _extractPptxBudgetedInIsolate(Uint8List bytes, int textBudgetChars) {
    final (rawText, slideCount) = extractPptxText(bytes);
    if (rawText.trim().isEmpty) {
      return (slideCount: slideCount, budgeted: null);
    }
    return (
      slideCount: slideCount,
      budgeted: budgetDocumentText(rawText, maxChars: textBudgetChars),
    );
  }

  static ({int sheetCount, BudgetedTextResult? budgeted})
  _extractXlsxBudgetedInIsolate(Uint8List bytes, int textBudgetChars) {
    final (rawText, sheetCount) = extractXlsxText(bytes);
    if (rawText.trim().isEmpty) {
      return (sheetCount: sheetCount, budgeted: null);
    }
    return (
      sheetCount: sheetCount,
      budgeted: budgetDocumentText(rawText, maxChars: textBudgetChars),
    );
  }

  static ({
    int pageCount,
    int scannedPages,
    bool stoppedEarlyForBudget,
    bool isLikelyScanned,
    BudgetedTextResult budgeted,
    List<Uint8List> embeddedJpegs,
  })
  _extractPdfInIsolate({
    required Uint8List bytes,
    required int textBudgetChars,
    required int maxSingleEmbeddedJpegBytes,
    required bool scanEmbeddedJpegsIfScanned,
  }) {
    PdfDocument? document;
    try {
      document = PdfDocument(inputBytes: bytes);
      final pageCount = document.pages.count;
      final pagesToScan = pageCount > maxPdfPagesToInspect
          ? maxPdfPagesToInspect
          : pageCount;
      final extractor = PdfTextExtractor(document);
      final pageTexts = <String>[];
      var totalEffectiveChars = 0;
      var totalExtractedChars = 0;
      var scannedPages = 0;
      var stoppedEarlyForBudget = false;

      for (var i = 0; i < pagesToScan; i++) {
        scannedPages++;
        final rawPage = extractor.extractText(
          startPageIndex: i,
          endPageIndex: i,
        );
        final cleaned = rawPage
            .replaceAll('\r\n', '\n')
            .replaceAll(_multiNewlineRx, '\n\n')
            .trim();
        totalEffectiveChars += cleaned.replaceAll(_whitespaceRx, '').length;
        if (cleaned.isNotEmpty) {
          final remaining = maxPdfExtractedChars - totalExtractedChars;
          if (remaining <= 0) {
            stoppedEarlyForBudget = true;
            break;
          }
          final slice = cleaned.length > remaining
              ? cleaned.substring(0, remaining)
              : cleaned;
          pageTexts.add('--- 第 ${i + 1} 页 ---\n$slice');
          totalExtractedChars += slice.length;
          if (totalExtractedChars >= maxPdfExtractedChars &&
              i + 1 < pageCount) {
            stoppedEarlyForBudget = true;
            break;
          }
        }
      }

      final avgCharsPerPage = scannedPages > 0
          ? totalEffectiveChars / scannedPages
          : 0.0;
      final isLikelyScanned = pageCount > 0 && avgCharsPerPage < 50;
      final combinedText = pageTexts.join('\n\n');
      final budgeted = budgetDocumentText(
        combinedText,
        maxChars: textBudgetChars,
      );
      final embeddedJpegs = (isLikelyScanned && scanEmbeddedJpegsIfScanned)
          ? extractEmbeddedJpegsFromPdf(
              bytes,
              maxImages: 3,
              maxSingleBytes: maxSingleEmbeddedJpegBytes,
            )
          : const <Uint8List>[];

      return (
        pageCount: pageCount,
        scannedPages: scannedPages,
        stoppedEarlyForBudget: stoppedEarlyForBudget,
        isLikelyScanned: isLikelyScanned,
        budgeted: budgeted,
        embeddedJpegs: embeddedJpegs,
      );
    } finally {
      document?.dispose();
    }
  }

  static Future<AiAttachment> _extractPdfAttachment({
    required Uint8List bytes,
    required String fileName,
    String? filePath,
    required AiRouteMode routeMode,
    required int textBudgetChars,
    Future<List<Uint8List>> Function(String path, {int maxPages})?
    pdfPageRenderer,
  }) async {
    final maxSingleEmbeddedJpegBytes = routeMode == AiRouteMode.serverManaged
        ? 2200 * 1024
        : 5 * 1024 * 1024;
    final hasFilePath = filePath != null && filePath.isNotEmpty;

    final parsed = await Isolate.run(
      () => _extractPdfInIsolate(
        bytes: bytes,
        textBudgetChars: textBudgetChars,
        maxSingleEmbeddedJpegBytes: maxSingleEmbeddedJpegBytes,
        scanEmbeddedJpegsIfScanned: !hasFilePath,
      ),
    );

    final pageCount = parsed.pageCount;
    final scannedPages = parsed.scannedPages;
    final stoppedEarlyForBudget = parsed.stoppedEarlyForBudget;
    final budgeted = parsed.budgeted;

    if (parsed.isLikelyScanned) {
      final renderedImages = <AiImagePayload>[];
      if (hasFilePath) {
        final renderer =
            pdfPageRenderer ?? PlatformShareService.instance.renderPdfPages;
        final rendered = await renderer(filePath, maxPages: 3);
        for (var i = 0; i < rendered.length; i++) {
          renderedImages.add(
            AiImagePayload(
              bytes: rendered[i],
              mimeType: 'image/jpeg',
              label: '$fileName 第${i + 1}页',
            ),
          );
        }
      }
      // Windows 等无原生 PdfRenderer 环境：在后台 Isolate 中提取扫描 PDF 内嵌 JPEG 图像流
      if (renderedImages.isEmpty) {
        final embeddedJpegs = hasFilePath
            ? await Isolate.run(
                () => extractEmbeddedJpegsFromPdf(
                  bytes,
                  maxImages: 3,
                  maxSingleBytes: maxSingleEmbeddedJpegBytes,
                ),
              )
            : parsed.embeddedJpegs;
        for (var i = 0; i < embeddedJpegs.length; i++) {
          renderedImages.add(
            AiImagePayload(
              bytes: embeddedJpegs[i],
              mimeType: 'image/jpeg',
              label: '$fileName 扫描页${i + 1}',
            ),
          );
        }
      }

      if (renderedImages.isNotEmpty) {
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: 'application/pdf',
          sizeBytes: bytes.length,
          pageCount: pageCount,
          extractedText: budgeted.text,
          scannedImages: renderedImages,
          warningMessage:
              '检测到扫描版 PDF（共 $pageCount 页），已自动提取前 ${renderedImages.length} 页图像走视觉模型识别',
        );
      }

      if (budgeted.text.trim().isEmpty) {
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: 'application/pdf',
          sizeBytes: bytes.length,
          pageCount: pageCount,
          errorMessage:
              '检测到纯图扫描版 PDF（共 $pageCount 页，无可选文字层且非 JPEG 图像流），请截图关键页后按 Ctrl+V 粘贴或拖入图片',
        );
      }

      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.document,
        mimeType: 'application/pdf',
        sizeBytes: bytes.length,
        pageCount: pageCount,
        extractedText: budgeted.text,
        wasTruncated: budgeted.wasTruncated,
        truncationNote: budgeted.truncationNote,
        warningMessage: 'PDF 文字稀疏（疑似含扫描页），若识别不完整建议截图补充',
      );
    }

    final pageCapNote =
        (pageCount > maxPdfPagesToInspect || stoppedEarlyForBudget)
        ? 'PDF 共 $pageCount 页，已按安全上限提取前 $scannedPages 页内容；如需处理后半部分请拆页或指定章节'
        : null;
    return AiAttachment(
      id: _uuid.v4(),
      name: fileName,
      path: filePath,
      kind: AiAttachmentKind.document,
      mimeType: 'application/pdf',
      sizeBytes: bytes.length,
      pageCount: pageCount,
      extractedText: budgeted.text,
      wasTruncated: budgeted.wasTruncated || pageCapNote != null,
      truncationNote: pageCapNote ?? budgeted.truncationNote,
      warningMessage: pageCapNote,
    );
  }

  /// 在零解压分配下预先校验 ZIP 中央目录（防条目泛滥、超大规模解压与高压缩比 ZIP 炸弹），
  /// 配合 [readArchiveEntryBounded] 的流式字节上限解压，彻底防御伪造中央目录头的 ZIP 炸弹（IO-01 / IO-02）。
  static Archive decodeZipSafely(
    Uint8List bytes, {
    int maxArchiveBytes = maxDocumentFileBytes,
    int maxEntries = maxZipEntries,
    int maxDeclaredTotalUncompressed = maxTotalZipUncompressedBytes,
  }) {
    if (bytes.length > maxArchiveBytes) {
      throw FormatException(
        '压缩文档超过 ${(maxArchiveBytes / (1024 * 1024)).toStringAsFixed(0)} MB 上限',
      );
    }
    final zipDir = ZipDirectory();
    try {
      zipDir.read(InputMemoryStream(bytes));
    } catch (_) {
      throw const FormatException('压缩文档结构损坏或不是有效的 OOXML 文件');
    }

    final headers = zipDir.fileHeaders;
    if (headers.isEmpty) {
      throw const FormatException('压缩文档为空');
    }
    if (headers.length > maxEntries) {
      throw FormatException('压缩文档包含过多条目（${headers.length} > $maxEntries），已拒绝解析');
    }

    var totalUncompressed = 0;
    for (final h in headers) {
      final uncomp = h.uncompressedSize;
      final comp = h.compressedSize;
      if (uncomp < 0 || comp < 0) {
        throw const FormatException('压缩文档条目大小异常');
      }
      totalUncompressed += uncomp;
      if (totalUncompressed > maxDeclaredTotalUncompressed) {
        throw const FormatException('压缩文档解压总大小超过安全上限，已停止解析');
      }
      if (uncomp > 512 * 1024 &&
          comp > 0 &&
          (uncomp / comp) > maxZipCompressionRatio) {
        throw const FormatException('检测到异常高压缩比压缩包（疑似 ZIP 炸弹），已拒绝解析');
      }
    }

    return ZipDecoder().decodeBytes(bytes);
  }

  /// 对单个 ZIP 条目执行真实流式字节上限解压（绝不信任伪造的 `entry.size` 声明，在 inflate 过程中越界即刻中止，IO-01 / IO-02）。
  static Uint8List readArchiveEntryBounded(
    ArchiveFile entry, {
    required int maxBytes,
    String limitErrorMessage = '文档内单个条目解压后超过安全上限（疑似 ZIP 炸弹），已中止解析',
  }) {
    final bounded = _BoundedZipOutputStream(
      maxBytes: maxBytes,
      errorMessage: limitErrorMessage,
    );
    entry.writeContent(bounded, freeMemory: true);
    return bounded.getBytes();
  }

  static Archive _decodeArchiveSafely(Uint8List bytes) => decodeZipSafely(bytes);

  static String _readBoundedXmlEntry(ArchiveFile entry) {
    final raw = readArchiveEntryBounded(
      entry,
      maxBytes: maxSingleXmlEntryBytes,
      limitErrorMessage: '文档内单个 XML 解压后超过 4 MB 上限（疑似 ZIP 炸弹）',
    );
    final text = utf8.decode(raw, allowMalformed: true);
    final headerProbe = text.length > 2048 ? text.substring(0, 2048) : text;
    if (_dtdEntityRx.hasMatch(headerProbe)) {
      throw const FormatException('文档 XML 包含不受支持的实体/DTD 声明，已拒绝解析');
    }
    return text;
  }

  /// 解析 XML 并使用显式迭代栈校验最大深度与总节点数，避免深层嵌套导致栈溢出或 O(n²) 遍历。
  static XmlDocument _parseXmlBounded(String xmlString) {
    final doc = XmlDocument.parse(xmlString);
    var visitedNodes = 0;
    final stack = <(XmlNode, int)>[(doc, 0)];
    while (stack.isNotEmpty) {
      final (node, depth) = stack.removeLast();
      if (depth > maxXmlDepth) {
        throw const FormatException('文档 XML 嵌套深度超过安全上限，已拒绝解析');
      }
      visitedNodes++;
      if (visitedNodes > maxXmlNodes) {
        throw const FormatException('文档 XML 节点数量过多，已拒绝解析');
      }
      final children = node.children;
      for (var i = children.length - 1; i >= 0; i--) {
        stack.add((children[i], depth + 1));
      }
    }
    return doc;
  }

  /// 通过真实文件魔数与头部结构校验图片格式与分辨率（不轻信扩展名，修复 P1-18）。
  static ({String mimeType, int width, int height})? inspectImageBytes(
    Uint8List bytes,
  ) {
    if (bytes.length < 12) return null;

    // PNG: 89 50 4E 47 0D 0A 1A 0A + IHDR (width/height @ 16..23)
    if (bytes.length >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      final bd = ByteData.sublistView(bytes, 16, 24);
      final w = bd.getUint32(0, Endian.big);
      final h = bd.getUint32(4, Endian.big);
      if (w <= 0 || h <= 0) return null;
      return (mimeType: 'image/png', width: w, height: h);
    }

    // GIF: GIF87a / GIF89a (width/height @ 6..9 little-endian)
    if (bytes.length >= 10 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38 &&
        (bytes[4] == 0x37 || bytes[4] == 0x39) &&
        bytes[5] == 0x61) {
      final bd = ByteData.sublistView(bytes, 6, 10);
      final w = bd.getUint16(0, Endian.little);
      final h = bd.getUint16(2, Endian.little);
      if (w <= 0 || h <= 0) return null;
      return (mimeType: 'image/gif', width: w, height: h);
    }

    // BMP: 'BM' (width/height @ 18..25 little-endian int32)
    if (bytes.length >= 26 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      final bd = ByteData.sublistView(bytes, 18, 26);
      final w = bd.getInt32(0, Endian.little);
      final h = bd.getInt32(4, Endian.little).abs();
      if (w <= 0 || h <= 0) return null;
      return (mimeType: 'image/bmp', width: w, height: h);
    }

    // WebP: RIFF....WEBP
    if (bytes.length >= 30 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      final chunk = String.fromCharCodes(bytes.sublist(12, 16));
      if (chunk == 'VP8X' && bytes.length >= 30) {
        final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
        final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
        if (w <= 0 || h <= 0) return null;
        return (mimeType: 'image/webp', width: w, height: h);
      }
      if (chunk == 'VP8 ' && bytes.length >= 30) {
        final bd = ByteData.sublistView(bytes, 26, 30);
        final w = bd.getUint16(0, Endian.little) & 0x3FFF;
        final h = bd.getUint16(2, Endian.little) & 0x3FFF;
        if (w <= 0 || h <= 0) return null;
        return (mimeType: 'image/webp', width: w, height: h);
      }
      if (chunk == 'VP8L' && bytes.length >= 25 && bytes[20] == 0x2F) {
        final bits =
            bytes[21] |
            (bytes[22] << 8) |
            (bytes[23] << 16) |
            (bytes[24] << 24);
        final w = (bits & 0x3FFF) + 1;
        final h = ((bits >> 14) & 0x3FFF) + 1;
        if (w <= 0 || h <= 0) return null;
        return (mimeType: 'image/webp', width: w, height: h);
      }
      return null;
    }

    // JPEG: FF D8 FF + scan SOF0/SOF1/SOF2 marker
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      var i = 2;
      while (i + 9 < bytes.length) {
        if (bytes[i] != 0xFF) return null;
        while (i < bytes.length && bytes[i] == 0xFF) {
          i++;
        }
        if (i >= bytes.length) break;
        final marker = bytes[i++];
        if (marker == 0xD9 || marker == 0xDA) break;
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
        if (i + 2 > bytes.length) break;
        final segLen = (bytes[i] << 8) | bytes[i + 1];
        if (segLen < 2 || i + segLen > bytes.length) break;
        final isSof =
            (marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF);
        if (isSof && segLen >= 7) {
          final h = (bytes[i + 3] << 8) | bytes[i + 4];
          final w = (bytes[i + 5] << 8) | bytes[i + 6];
          if (w <= 0 || h <= 0) return null;
          return (mimeType: 'image/jpeg', width: w, height: h);
        }
        i += segLen;
      }
      return null;
    }

    return null;
  }

  /// 提取 `.docx` 段落与表格（转换为 Markdown 表格保留考核周次/成绩占比结构）。
  static String extractDocxText(Uint8List bytes) {
    final archive = _decodeArchiveSafely(bytes);
    final docEntry = archive.files.cast<ArchiveFile?>().firstWhere(
      (f) => f != null && f.name.toLowerCase() == 'word/document.xml',
      orElse: () => null,
    );
    if (docEntry == null) {
      throw const FormatException('Missing word/document.xml');
    }

    final xmlString = _readBoundedXmlEntry(docEntry);
    final doc = _parseXmlBounded(xmlString);
    XmlElement? body;
    for (final child in doc.rootElement.children.whereType<XmlElement>()) {
      if (child.localName == 'body') {
        body = child;
        break;
      }
    }
    if (body == null) return '';

    final out = StringBuffer();
    for (final node in body.children.whereType<XmlElement>()) {
      if (out.length >= maxExtractedRawChars) break;
      if (node.localName == 'p') {
        final line = _extractWordParagraph(node);
        if (line.isNotEmpty) {
          out.writeln(line);
        }
      } else if (node.localName == 'tbl') {
        final tableMd = _extractWordTable(node);
        if (tableMd.isNotEmpty) {
          out.writeln();
          out.writeln(tableMd);
          out.writeln();
        }
      }
    }
    return out.toString().trim();
  }

  static String _extractWordParagraph(XmlElement pElem) {
    String? styleVal;
    final buf = StringBuffer();
    final stack = <XmlElement>[pElem];
    while (stack.isNotEmpty && buf.length < 16000) {
      final elem = stack.removeLast();
      final name = elem.localName;
      if (name == 'pStyle' && styleVal == null) {
        styleVal = elem.getAttribute('w:val') ?? elem.getAttribute('val') ?? '';
        continue;
      }
      if (name == 't') {
        buf.write(elem.innerText);
        continue;
      }
      if (name == 'tab') {
        buf.write(' ');
        continue;
      }
      if (name == 'br') {
        buf.write('\n');
        continue;
      }
      final children = elem.children;
      for (var i = children.length - 1; i >= 0; i--) {
        final c = children[i];
        if (c is XmlElement) stack.add(c);
      }
    }
    final text = buf.toString().trim();
    if (text.isEmpty) return '';

    final lowerStyle = (styleVal ?? '').toLowerCase();
    if (lowerStyle.contains('heading1') || lowerStyle == '1') {
      return '# $text';
    }
    if (lowerStyle.contains('heading2') || lowerStyle == '2') {
      return '## $text';
    }
    if (lowerStyle.contains('heading3') || lowerStyle == '3') {
      return '### $text';
    }
    return text;
  }

  static String _extractWordTable(XmlElement tblElem) {
    final rows = <List<String>>[];
    for (final tr in tblElem.children.whereType<XmlElement>().where(
      (e) => e.localName == 'tr',
    )) {
      final cells = <String>[];
      for (final tc in tr.children.whereType<XmlElement>().where(
        (e) => e.localName == 'tc',
      )) {
        final cellParts = tc.children
            .whereType<XmlElement>()
            .where((e) => e.localName == 'p')
            .map(_extractWordParagraph)
            .where((s) => s.isNotEmpty)
            .toList();
        cells.add(cellParts.join(' / ').replaceAll('|', '｜'));
      }
      if (cells.any((c) => c.isNotEmpty)) {
        rows.add(cells);
      }
    }
    if (rows.isEmpty) return '';
    final maxCols = rows.fold<int>(
      0,
      (prev, r) => r.length > prev ? r.length : prev,
    );
    final buf = StringBuffer();
    for (var i = 0; i < rows.length; i++) {
      final padded = [
        ...rows[i],
        ...List.filled(maxCols - rows[i].length, ''),
      ];
      buf.writeln('| ${padded.join(' | ')} |');
      if (i == 0) {
        buf.writeln('| ${List.filled(maxCols, '---').join(' | ')} |');
      }
    }
    return buf.toString().trim();
  }

  /// 提取 `.pptx` 按页号排序的幻灯片正文与演讲者备注。
  static (String, int) extractPptxText(Uint8List bytes) {
    final archive = _decodeArchiveSafely(bytes);

    final slides = <(int, ArchiveFile)>[];
    final notesBySlide = <int, ArchiveFile>{};

    for (final file in archive.files) {
      final mSlide = _pptxSlideRx.firstMatch(file.name);
      if (mSlide != null) {
        slides.add((int.parse(mSlide.group(1)!), file));
        continue;
      }
      final mNote = _pptxNoteRx.firstMatch(file.name);
      if (mNote != null) {
        notesBySlide[int.parse(mNote.group(1)!)] = file;
      }
    }
    slides.sort((a, b) => a.$1.compareTo(b.$1));

    final buf = StringBuffer();
    for (final (num, slideFile) in slides) {
      if (buf.length >= maxExtractedRawChars) break;
      final slideText = _extractDrawingMlText(_readBoundedXmlEntry(slideFile));
      final noteFile = notesBySlide[num];
      final noteText = noteFile == null
          ? ''
          : _extractDrawingMlText(_readBoundedXmlEntry(noteFile));
      if (slideText.isEmpty && noteText.isEmpty) continue;
      buf.writeln('## 第 $num 页');
      if (slideText.isNotEmpty) buf.writeln(slideText);
      if (noteText.isNotEmpty) {
        buf.writeln('> 讲者备注：$noteText');
      }
      buf.writeln();
    }
    return (buf.toString().trim(), slides.length);
  }

  static String _extractDrawingMlText(String xmlString) {
    final doc = _parseXmlBounded(xmlString);
    final lines = <String>[];
    final stack = <XmlElement>[doc.rootElement];
    while (stack.isNotEmpty && lines.length < 4000) {
      final elem = stack.removeLast();
      if (elem.localName == 'p') {
        final lineBuf = StringBuffer();
        final pStack = <XmlElement>[elem];
        while (pStack.isNotEmpty) {
          final inner = pStack.removeLast();
          if (inner.localName == 't') {
            lineBuf.write(inner.innerText);
            continue;
          }
          final pChildren = inner.children;
          for (var i = pChildren.length - 1; i >= 0; i--) {
            final c = pChildren[i];
            if (c is XmlElement) pStack.add(c);
          }
        }
        final text = lineBuf.toString().trim();
        if (text.isNotEmpty) lines.add(text);
        continue;
      }
      final children = elem.children;
      for (var i = children.length - 1; i >= 0; i--) {
        final c = children[i];
        if (c is XmlElement) stack.add(c);
      }
    }
    return lines.join('\n');
  }

  /// 提取 `.xlsx` 共享字符串表与各工作表单元格（输出为 Markdown 表格）。
  static (String, int) extractXlsxText(Uint8List bytes) {
    final archive = _decodeArchiveSafely(bytes);
    final sharedStrings = <String>[];

    final ssFile = archive.files.cast<ArchiveFile?>().firstWhere(
      (f) => f != null && f.name.toLowerCase() == 'xl/sharedstrings.xml',
      orElse: () => null,
    );
    if (ssFile != null) {
      final doc = _parseXmlBounded(_readBoundedXmlEntry(ssFile));
      for (final si in doc.rootElement.children.whereType<XmlElement>()) {
        if (si.localName != 'si') continue;
        final buf = StringBuffer();
        final sStack = <XmlElement>[si];
        while (sStack.isNotEmpty) {
          final el = sStack.removeLast();
          if (el.localName == 't') {
            buf.write(el.innerText);
            continue;
          }
          final children = el.children;
          for (var i = children.length - 1; i >= 0; i--) {
            final c = children[i];
            if (c is XmlElement) sStack.add(c);
          }
        }
        sharedStrings.add(buf.toString());
      }
    }

    final sheets = <(int, ArchiveFile)>[];
    for (final file in archive.files) {
      final m = _xlsxSheetRx.firstMatch(file.name);
      if (m != null) {
        sheets.add((int.parse(m.group(1)!), file));
      }
    }
    sheets.sort((a, b) => a.$1.compareTo(b.$1));

    final buf = StringBuffer();
    for (final (sheetIndex, sheetFile) in sheets) {
      if (buf.length >= maxExtractedRawChars) break;
      final doc = _parseXmlBounded(_readBoundedXmlEntry(sheetFile));
      XmlElement? sheetData;
      for (final child in doc.rootElement.children.whereType<XmlElement>()) {
        if (child.localName == 'sheetData') {
          sheetData = child;
          break;
        }
      }
      if (sheetData == null) continue;
      final rows = <List<String>>[];
      for (final row in sheetData.children.whereType<XmlElement>()) {
        if (row.localName != 'row') continue;
        if (rows.length >= 2000) break;
        final cells = <String>[];
        for (final c in row.children.whereType<XmlElement>()) {
          if (c.localName != 'c') continue;
          final type = c.getAttribute('t') ?? '';
          String val = '';
          if (type == 's') {
            final idxStr = c.children
                .whereType<XmlElement>()
                .where((e) => e.localName == 'v')
                .map((e) => e.innerText.trim())
                .firstOrNull;
            final idx = int.tryParse(idxStr ?? '');
            if (idx != null && idx >= 0 && idx < sharedStrings.length) {
              val = sharedStrings[idx];
            }
          } else if (type == 'inlineStr') {
            final cellBuf = StringBuffer();
            final cStack = <XmlElement>[c];
            while (cStack.isNotEmpty) {
              final el = cStack.removeLast();
              if (el.localName == 't') {
                cellBuf.write(el.innerText);
                continue;
              }
              final children = el.children;
              for (var i = children.length - 1; i >= 0; i--) {
                final child = children[i];
                if (child is XmlElement) cStack.add(child);
              }
            }
            val = cellBuf.toString();
          } else {
            val = c.children
                .whereType<XmlElement>()
                .where((e) => e.localName == 'v')
                .map((e) => e.innerText.trim())
                .firstOrNull ??
                '';
          }
          final cellText = val
              .replaceAll('\n', ' ')
              .replaceAll('|', '｜')
              .trim();
          final colIndex = _xlsxColumnIndexFromRef(c.getAttribute('r'));
          if (colIndex != null && colIndex >= 0 && colIndex < 256) {
            while (cells.length < colIndex) {
              cells.add('');
            }
            if (colIndex < cells.length) {
              cells[colIndex] = cellText;
            } else {
              cells.add(cellText);
            }
          } else {
            cells.add(cellText);
          }
        }
        if (cells.any((x) => x.isNotEmpty)) {
          rows.add(cells);
        }
      }
      if (rows.isEmpty) continue;
      buf.writeln('## 工作表 $sheetIndex');
      final maxCols = rows.fold<int>(
        0,
        (prev, r) => r.length > prev ? r.length : prev,
      );
      for (var i = 0; i < rows.length; i++) {
        final padded = [
          ...rows[i],
          ...List.filled(maxCols - rows[i].length, ''),
        ];
        buf.writeln('| ${padded.join(' | ')} |');
        if (i == 0) {
          buf.writeln('| ${List.filled(maxCols, '---').join(' | ')} |');
        }
        if (buf.length >= maxExtractedRawChars) break;
      }
      buf.writeln();
    }

    return (buf.toString().trim(), sheets.length);
  }

  /// 将 XLSX 单元格坐标（如 `"C5"` / `"AA12"`）解析为 0-based 列号，避免稀疏行省略空单元格时右列左移。
  static int? _xlsxColumnIndexFromRef(String? cellRef) {
    if (cellRef == null || cellRef.isEmpty) return null;
    var col = 0;
    var letters = 0;
    for (var i = 0; i < cellRef.length; i++) {
      final unit = cellRef.codeUnitAt(i);
      if (unit >= 65 && unit <= 90) {
        col = col * 26 + (unit - 64);
        letters++;
      } else if (unit >= 97 && unit <= 122) {
        col = col * 26 + (unit - 96);
        letters++;
      } else {
        break;
      }
    }
    if (letters == 0) return null;
    return col - 1;
  }

  /// 利用 Flutter 引擎编解码器将 BMP 内存字节无损转码为 PNG（用于 Windows 剪贴板粘贴截图）。
  static Future<Uint8List?> _defaultTranscodeBmpToPng(
    Uint8List bmpBytes,
  ) async {
    try {
      final codec = await ui.instantiateImageCodec(bmpBytes);
      try {
        final frame = await codec.getNextFrame();
        try {
          final data = await frame.image.toByteData(
            format: ui.ImageByteFormat.png,
          );
          return data?.buffer.asUint8List();
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  /// 纯 Dart 扫描提取 PDF 内嵌的 JPEG 页面流（兼容扫描仪生成的图像 PDF）。
  /// IO-05：按 JPEG 标记段长度步进跳过 APP1/EXIF 等元数据段（避免误命中 EXIF 缩略图内的 `FF D9` 截断图像），
  /// 进入 SOS 熵编码流后再准确查找顶层 `FF D9`（跳过 `FF 00` 字节填充与 `FF D0..D7` 复位标记）。
  static List<Uint8List> extractEmbeddedJpegsFromPdf(
    Uint8List pdfBytes, {
    int maxImages = 3,
    int minImageBytes = 8 * 1024,
    int maxSingleBytes = 4 * 1024 * 1024,
  }) {
    final images = <Uint8List>[];
    var i = 0;
    final n = pdfBytes.length;
    while (i + 3 < n && images.length < maxImages) {
      // JPEG SOI: FF D8 FF
      if (pdfBytes[i] == 0xFF &&
          pdfBytes[i + 1] == 0xD8 &&
          pdfBytes[i + 2] == 0xFF) {
        final foundEnd = _findJpegEoiOffset(
          pdfBytes,
          i,
          maxEnd: (i + maxSingleBytes).clamp(0, n),
        );
        if (foundEnd != -1) {
          final len = foundEnd - i;
          if (len >= minImageBytes && len <= maxSingleBytes) {
            images.add(Uint8List.sublistView(pdfBytes, i, foundEnd));
          }
          i = foundEnd;
          continue;
        }
      }
      i++;
    }
    return images;
  }

  static int _findJpegEoiOffset(
    Uint8List bytes,
    int soiOffset, {
    required int maxEnd,
  }) {
    var pos = soiOffset + 2;
    var inEntropyScan = false;
    while (pos + 1 < maxEnd) {
      if (!inEntropyScan) {
        if (bytes[pos] != 0xFF) {
          return -1;
        }
        while (pos < maxEnd && bytes[pos] == 0xFF) {
          pos++;
        }
        if (pos >= maxEnd) return -1;
        final marker = bytes[pos++];
        if (marker == 0xD9) {
          return pos;
        }
        if (marker == 0x00 ||
            marker == 0x01 ||
            (marker >= 0xD0 && marker <= 0xD8)) {
          continue;
        }
        if (pos + 2 > maxEnd) return -1;
        final segLen = (bytes[pos] << 8) | bytes[pos + 1];
        if (segLen < 2 || pos + segLen > maxEnd) return -1;
        pos += segLen;
        if (marker == 0xDA) {
          // SOS（Start of Scan）：后续进入熵编码压缩图像数据
          inEntropyScan = true;
        }
      } else {
        if (bytes[pos] != 0xFF) {
          pos++;
          continue;
        }
        var nextPos = pos + 1;
        while (nextPos < maxEnd && bytes[nextPos] == 0xFF) {
          nextPos++;
        }
        if (nextPos >= maxEnd) return -1;
        final marker = bytes[nextPos];
        if (marker == 0x00 || (marker >= 0xD0 && marker <= 0xD7)) {
          // 字节填充 FF 00 或 RSTn 复位标记：仍在当前扫描流内
          pos = nextPos + 1;
          continue;
        }
        if (marker == 0xD9) {
          return nextPos + 1;
        }
        // 遇到其他非扫描标记（如渐进式 JPEG 的下一段 DHT/SOS）：切回标记段解析模式
        pos = nextPos - 1;
        inEntropyScan = false;
      }
    }
    return -1;
  }

  /// 智能文档预算裁剪：
  /// 未超限时原样保留；超限时按段落/章节打分，优先保留开头元信息 + 高信号段落（考核、DDL、日期、周次、重点章节）。
  static BudgetedTextResult budgetDocumentText(
    String rawText, {
    int maxChars = defaultTextBudgetChars,
  }) {
    final normalized = rawText
        .replaceAll('\r\n', '\n')
        .replaceAll(_multiNewlineRx, '\n\n')
        .trim();
    final headings = _headingsDetectRx
        .allMatches(normalized)
        .map((m) => m.group(0)!.trim())
        .toList();

    if (normalized.length <= maxChars) {
      return BudgetedTextResult(
        text: normalized,
        wasTruncated: false,
        totalChars: normalized.length,
        keptChars: normalized.length,
        detectedHeadings: headings,
      );
    }

    final chunkCap = (maxChars ~/ 3).clamp(320, 1800);
    final chunks = _splitByHeadingsOrParagraphs(
      normalized,
      maxChunkChars: chunkCap,
    );

    final scored = <({int index, String text, int score})>[];
    for (var i = 0; i < chunks.length; i++) {
      final c = chunks[i];
      var score = _highSignalRx.allMatches(c).length * 10;
      if (i < 2) score += 50; // 始终保留开头课程基本信息与目录
      if (c.contains('| --- |')) score += 20; // 表格往往包含教学进度/成绩占比
      scored.add((index: i, text: c, score: score));
    }

    // 选出得分最高且总字数在 maxChars 内的段落，再按原始文档顺序拼回
    final ranked = List.of(scored)..sort((a, b) => b.score.compareTo(a.score));
    final selectedIndices = <int>{};
    var usedChars = 0;
    for (final item in ranked) {
      final addLen = item.text.length + 2;
      if (usedChars + addLen <= maxChars) {
        selectedIndices.add(item.index);
        usedChars += addLen;
      } else if (selectedIndices.isEmpty) {
        // 单个超长块兜底硬截断
        return BudgetedTextResult(
          text: normalized.substring(0, maxChars),
          wasTruncated: true,
          totalChars: normalized.length,
          keptChars: maxChars,
          truncationNote:
              '文档较长（共 ${normalized.length} 字），已聚焦抽取前 $maxChars 字核心内容，如需覆盖后半部分可在指令中指定章节',
          detectedHeadings: headings,
        );
      }
    }

    final ordered = scored
        .where((s) => selectedIndices.contains(s.index))
        .map((s) => s.text)
        .join('\n\n');

    return BudgetedTextResult(
      text: ordered,
      wasTruncated: true,
      totalChars: normalized.length,
      keptChars: ordered.length,
      truncationNote:
          '文档较长（共 ${normalized.length} 字），已优先保留课程概况、考核日程、表格与高频考点约 ${ordered.length} 字；如需覆盖其余章节可在指令中指定',
      detectedHeadings: headings,
    );
  }

  static List<String> _splitByHeadingsOrParagraphs(
    String text, {
    int maxChunkChars = 1800,
  }) {
    final blocks = <String>[];
    final lines = text.split('\n');
    final current = StringBuffer();

    void flush() {
      final s = current.toString().trim();
      if (s.isNotEmpty) blocks.add(s);
      current.clear();
    }

    for (final line in lines) {
      final trimmed = line.trim();
      if (_splitHeadingRx.hasMatch(trimmed) && current.isNotEmpty) {
        flush();
      } else if (trimmed.isEmpty && current.length >= maxChunkChars ~/ 4) {
        flush();
        continue;
      }
      current.writeln(line);
      if (current.length >= maxChunkChars) {
        flush();
      }
    }
    flush();
    return blocks;
  }

  static String _decodeTextBytes(Uint8List bytes) {
    // 剔除 UTF-8 BOM
    var data = bytes;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      data = Uint8List.sublistView(bytes, 3);
    }
    try {
      return utf8.decode(data);
    } on FormatException {
      return utf8.decode(data, allowMalformed: true);
    }
  }

  static String? unsupportedReasonForExtension(String ext) {
    if (supportedExtensions.contains(ext)) return null;
    return switch (ext) {
      '.xls' => '暂不支持旧版 .xls 格式，请先另存为 .xlsx 或导出为 PDF 后再拖入',
      '.doc' => '暂不支持旧版二进制 .doc 格式，请另存为 .docx 或 PDF 后再拖入',
      '.ppt' => '暂不支持旧版二进制 .ppt 格式，请另存为 .pptx 或 PDF 后再拖入',
      '.pages' || '.key' || '.numbers' => '暂不支持 Apple iWork 格式，请先导出为 PDF 或 .docx/.pptx',
      '.zip' || '.rar' || '.7z' => '请先解压压缩包，再拖入其中的文档或图片',
      '.exe' || '.msi' || '.apk' || '.dmg' || '.dll' => '不支持可执行程序或安装包，请拖入课程大纲、课件或截图',
      '' => '未识别到文件扩展名，请拖入 .pdf/.docx/.pptx/.xlsx/.md/.txt 或常见图片',
      _ => '暂不支持 $ext 文件，目前支持 .pdf、.docx、.pptx、.xlsx、.md、.txt 及常见图片',
    };
  }

  static String mimeTypeForExtension(String ext) {
    return switch (ext.toLowerCase()) {
      '.png' => 'image/png',
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.webp' => 'image/webp',
      '.bmp' => 'image/bmp',
      '.gif' => 'image/gif',
      '.pdf' => 'application/pdf',
      '.docx' =>
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      '.pptx' =>
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      '.xlsx' =>
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      '.md' || '.markdown' => 'text/markdown',
      '.csv' => 'text/csv',
      '.json' => 'application/json',
      _ => 'text/plain',
    };
  }
}

/// 真实流式字节上限 ZIP 输出流（IO-01 / IO-02）：
/// 无论 ZIP 中央目录头如何伪造 `uncompressedSize`，在 inflate 解压过程中一旦输出总量超过 [maxBytes]
/// （含 LZ77 `writeBackReference` 与 `reserve` 预分配），立即抛出 `FormatException` 中止解压，彻底杜绝 ZIP 炸弹 OOM。
class _BoundedZipOutputStream extends OutputMemoryStream {
  _BoundedZipOutputStream({
    required this.maxBytes,
    required this.errorMessage,
  });

  final int maxBytes;
  final String errorMessage;

  void _ensureCapacityForAdditional(int additionalBytes) {
    if (additionalBytes < 0 || length + additionalBytes > maxBytes) {
      throw FormatException(errorMessage);
    }
  }

  @override
  void reserve(int total) {
    if (total <= 0) return;
    final capped = total > maxBytes ? maxBytes : total;
    super.reserve(capped);
  }

  @override
  void writeByte(int value) {
    _ensureCapacityForAdditional(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final len = length ?? bytes.length;
    _ensureCapacityForAdditional(len);
    super.writeBytes(bytes, length: length);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _ensureCapacityForAdditional(end - start);
    super.writeRange(bytes, start, end);
  }

  @override
  void writeStream(InputStream stream) {
    _ensureCapacityForAdditional(stream.length);
    super.writeStream(stream);
  }

  @override
  void writeBackReference(int distance, int count) {
    _ensureCapacityForAdditional(count);
    super.writeBackReference(distance, count);
  }
}
