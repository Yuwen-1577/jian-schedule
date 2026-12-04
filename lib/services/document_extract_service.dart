import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
      final limit = routeMode == AiRouteMode.serverManaged
          ? maxImageBytesServerManaged
          : maxImageBytesCustomKey;
      if (size > limit) {
        final limitMb = (limit / (1024 * 1024)).toStringAsFixed(1);
        return AiAttachment(
          id: _uuid.v4(),
          name: name,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: size,
          errorMessage: routeMode == AiRouteMode.serverManaged
              ? '官方托管模式单张图片上限为 $limitMb MB，当前图片过大，请裁剪压缩或切换自备 API Key'
              : '图片过大（超过 $limitMb MB 上限），请压缩后重试',
        );
      }
      final bytes = await file.readAsBytes();
      return AiAttachment(
        id: _uuid.v4(),
        name: name,
        path: filePath,
        kind: AiAttachmentKind.image,
        mimeType: mimeTypeForExtension(ext),
        sizeBytes: size,
        imageBytes: bytes,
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
      final limit = routeMode == AiRouteMode.serverManaged
          ? maxImageBytesServerManaged
          : maxImageBytesCustomKey;
      if (bytes.length > limit) {
        final limitMb = (limit / (1024 * 1024)).toStringAsFixed(1);
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.image,
          mimeType: mimeTypeOverride ?? mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          errorMessage: '图片超过 $limitMb MB 上限，请裁剪或压缩后重试',
        );
      }
      return AiAttachment(
        id: _uuid.v4(),
        name: fileName,
        path: filePath,
        kind: AiAttachmentKind.image,
        mimeType: mimeTypeOverride ?? mimeTypeForExtension(ext),
        sizeBytes: bytes.length,
        imageBytes: bytes,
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
        final rawText = _decodeTextBytes(bytes);
        final budgeted = budgetDocumentText(rawText, maxChars: textBudgetChars);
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
        final rawText = extractDocxText(bytes);
        if (rawText.trim().isEmpty) {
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
        final budgeted = budgetDocumentText(rawText, maxChars: textBudgetChars);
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
        final (rawText, slideCount) = extractPptxText(bytes);
        if (rawText.trim().isEmpty) {
          return AiAttachment(
            id: _uuid.v4(),
            name: fileName,
            path: filePath,
            kind: AiAttachmentKind.document,
            mimeType: mimeTypeForExtension(ext),
            sizeBytes: bytes.length,
            pageCount: slideCount,
            errorMessage: '未在「$fileName」的幻灯片中提取到文字内容（可能为纯图 PPT）',
          );
        }
        final budgeted = budgetDocumentText(rawText, maxChars: textBudgetChars);
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          pageCount: slideCount,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        );
      }

      if (ext == '.xlsx') {
        final (rawText, sheetCount) = extractXlsxText(bytes);
        if (rawText.trim().isEmpty) {
          return AiAttachment(
            id: _uuid.v4(),
            name: fileName,
            path: filePath,
            kind: AiAttachmentKind.document,
            mimeType: mimeTypeForExtension(ext),
            sizeBytes: bytes.length,
            pageCount: sheetCount,
            errorMessage: '未在表格「$fileName」中读取到单元格数据',
          );
        }
        final budgeted = budgetDocumentText(rawText, maxChars: textBudgetChars);
        return AiAttachment(
          id: _uuid.v4(),
          name: fileName,
          path: filePath,
          kind: AiAttachmentKind.document,
          mimeType: mimeTypeForExtension(ext),
          sizeBytes: bytes.length,
          pageCount: sheetCount,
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

  static Future<AiAttachment> _extractPdfAttachment({
    required Uint8List bytes,
    required String fileName,
    String? filePath,
    required AiRouteMode routeMode,
    required int textBudgetChars,
    Future<List<Uint8List>> Function(String path, {int maxPages})?
    pdfPageRenderer,
  }) async {
    PdfDocument? document;
    try {
      document = PdfDocument(inputBytes: bytes);
      final pageCount = document.pages.count;
      final extractor = PdfTextExtractor(document);
      final pageTexts = <String>[];
      var totalEffectiveChars = 0;

      for (var i = 0; i < pageCount; i++) {
        final rawPage = extractor.extractText(
          startPageIndex: i,
          endPageIndex: i,
        );
        final cleaned = rawPage
            .replaceAll('\r\n', '\n')
            .replaceAll(RegExp(r'\n{3,}'), '\n\n')
            .trim();
        totalEffectiveChars += cleaned.replaceAll(RegExp(r'\s+'), '').length;
        if (cleaned.isNotEmpty) {
          pageTexts.add('--- 第 ${i + 1} 页 ---\n$cleaned');
        }
      }

      final avgCharsPerPage = pageCount > 0
          ? totalEffectiveChars / pageCount
          : 0.0;
      final isLikelyScanned = pageCount > 0 && avgCharsPerPage < 50;

      if (isLikelyScanned) {
        final renderedImages = <AiImagePayload>[];
        if (filePath != null && filePath.isNotEmpty) {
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
        // Windows 等无原生 PdfRenderer 环境：尝试直接提取扫描 PDF 中内嵌的 JPEG 图像流
        if (renderedImages.isEmpty) {
          final embeddedJpegs = extractEmbeddedJpegsFromPdf(
            bytes,
            maxImages: 3,
            maxSingleBytes: routeMode == AiRouteMode.serverManaged
                ? 2200 * 1024
                : 5 * 1024 * 1024,
          );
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

        final combinedText = pageTexts.join('\n\n');
        final budgeted = budgetDocumentText(
          combinedText,
          maxChars: textBudgetChars,
        );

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

      final combined = pageTexts.join('\n\n');
      final budgeted = budgetDocumentText(combined, maxChars: textBudgetChars);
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
      );
    } finally {
      document?.dispose();
    }
  }

  /// 提取 `.docx` 段落与表格（转换为 Markdown 表格保留考核周次/成绩占比结构）。
  static String extractDocxText(Uint8List bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final docEntry = archive.files.cast<ArchiveFile?>().firstWhere(
      (f) => f != null && f.name.toLowerCase() == 'word/document.xml',
      orElse: () => null,
    );
    if (docEntry == null) {
      throw const FormatException('Missing word/document.xml');
    }

    final xmlString = utf8.decode(
      docEntry.content as List<int>,
      allowMalformed: true,
    );
    final doc = XmlDocument.parse(xmlString);
    final body = doc.descendants
        .whereType<XmlElement>()
        .where((e) => e.localName == 'body')
        .firstOrNull;
    if (body == null) return '';

    final out = StringBuffer();
    for (final node in body.children.whereType<XmlElement>()) {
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
    final styleVal = pElem.descendants
        .whereType<XmlElement>()
        .where((e) => e.localName == 'pStyle')
        .map((e) => e.getAttribute('w:val') ?? e.getAttribute('val') ?? '')
        .firstOrNull;

    final buf = StringBuffer();
    for (final elem in pElem.descendants.whereType<XmlElement>()) {
      if (elem.localName == 't') {
        buf.write(elem.innerText);
      } else if (elem.localName == 'tab') {
        buf.write(' ');
      } else if (elem.localName == 'br') {
        buf.write('\n');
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
    final archive = ZipDecoder().decodeBytes(bytes);
    final slidePattern = RegExp(
      r'^ppt/slides/slide(\d+)\.xml$',
      caseSensitive: false,
    );
    final notePattern = RegExp(
      r'^ppt/notesslides/notesslide(\d+)\.xml$',
      caseSensitive: false,
    );

    final slides = <(int, ArchiveFile)>[];
    final notesBySlide = <int, ArchiveFile>{};

    for (final file in archive.files) {
      final mSlide = slidePattern.firstMatch(file.name);
      if (mSlide != null) {
        slides.add((int.parse(mSlide.group(1)!), file));
        continue;
      }
      final mNote = notePattern.firstMatch(file.name);
      if (mNote != null) {
        notesBySlide[int.parse(mNote.group(1)!)] = file;
      }
    }
    slides.sort((a, b) => a.$1.compareTo(b.$1));

    final buf = StringBuffer();
    for (final (num, slideFile) in slides) {
      final slideText = _extractDrawingMlText(slideFile.content as List<int>);
      final noteFile = notesBySlide[num];
      final noteText = noteFile == null
          ? ''
          : _extractDrawingMlText(noteFile.content as List<int>);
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

  static String _extractDrawingMlText(List<int> xmlBytes) {
    final doc = XmlDocument.parse(utf8.decode(xmlBytes, allowMalformed: true));
    final lines = <String>[];
    for (final pElem in doc.descendants.whereType<XmlElement>().where(
      (e) => e.localName == 'p',
    )) {
      final text = pElem.descendants
          .whereType<XmlElement>()
          .where((e) => e.localName == 't')
          .map((e) => e.innerText)
          .join()
          .trim();
      if (text.isNotEmpty) lines.add(text);
    }
    return lines.join('\n');
  }

  /// 提取 `.xlsx` 共享字符串表与各工作表单元格（输出为 Markdown 表格）。
  static (String, int) extractXlsxText(Uint8List bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final sharedStrings = <String>[];

    final ssFile = archive.files.cast<ArchiveFile?>().firstWhere(
      (f) => f != null && f.name.toLowerCase() == 'xl/sharedstrings.xml',
      orElse: () => null,
    );
    if (ssFile != null) {
      final doc = XmlDocument.parse(
        utf8.decode(ssFile.content as List<int>, allowMalformed: true),
      );
      for (final si in doc.descendants.whereType<XmlElement>().where(
        (e) => e.localName == 'si',
      )) {
        final txt = si.descendants
            .whereType<XmlElement>()
            .where((e) => e.localName == 't')
            .map((e) => e.innerText)
            .join();
        sharedStrings.add(txt);
      }
    }

    final sheetPattern = RegExp(
      r'^xl/worksheets/sheet(\d+)\.xml$',
      caseSensitive: false,
    );
    final sheets = <(int, ArchiveFile)>[];
    for (final file in archive.files) {
      final m = sheetPattern.firstMatch(file.name);
      if (m != null) {
        sheets.add((int.parse(m.group(1)!), file));
      }
    }
    sheets.sort((a, b) => a.$1.compareTo(b.$1));

    final buf = StringBuffer();
    for (final (sheetIndex, sheetFile) in sheets) {
      final doc = XmlDocument.parse(
        utf8.decode(sheetFile.content as List<int>, allowMalformed: true),
      );
      final rows = <List<String>>[];
      for (final row in doc.descendants.whereType<XmlElement>().where(
        (e) => e.localName == 'row',
      )) {
        final cells = <String>[];
        for (final c in row.children.whereType<XmlElement>().where(
          (e) => e.localName == 'c',
        )) {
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
            val = c.descendants
                .whereType<XmlElement>()
                .where((e) => e.localName == 't')
                .map((e) => e.innerText)
                .join();
          } else {
            val = c.children
                .whereType<XmlElement>()
                .where((e) => e.localName == 'v')
                .map((e) => e.innerText.trim())
                .firstOrNull ??
                '';
          }
          cells.add(val.replaceAll('\n', ' ').replaceAll('|', '｜').trim());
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
      }
      buf.writeln();
    }

    return (buf.toString().trim(), sheets.length);
  }

  /// 纯 Dart 扫描提取 PDF 内嵌的 JPEG 页面流（兼容扫描仪生成的图像 PDF）。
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
        var j = i + 3;
        var foundEnd = -1;
        final searchLimit = (i + maxSingleBytes).clamp(0, n - 1);
        while (j + 1 <= searchLimit) {
          if (pdfBytes[j] == 0xFF && pdfBytes[j + 1] == 0xD9) {
            foundEnd = j + 2;
            break;
          }
          j++;
        }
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

  /// 智能文档预算裁剪：
  /// 未超限时原样保留；超限时按段落/章节打分，优先保留开头元信息 + 高信号段落（考核、DDL、日期、周次、重点章节）。
  static BudgetedTextResult budgetDocumentText(
    String rawText, {
    int maxChars = defaultTextBudgetChars,
  }) {
    final normalized = rawText
        .replaceAll('\r\n', '\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
    final headings = RegExp(r'^(?:#{1,3}\s+.+|第[一二三四五六七八九十\d]+[章讲节周].*)$', multiLine: true)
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
    final highSignal = RegExp(
      r'(考核|成绩|占比|平时|期中|期末|考试|作业|实验|截止|DDL|提交|教学日历|进度|第\s*\d+\s*周|学分|参考书|教材|重点|难点|核心|目录|大纲)',
      caseSensitive: false,
    );

    final scored = <({int index, String text, int score})>[];
    for (var i = 0; i < chunks.length; i++) {
      final c = chunks[i];
      var score = highSignal.allMatches(c).length * 10;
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
    final headingRx = RegExp(
      r'^(?:#{1,3}\s+|---\s*第\s*\d+\s*页\s*---|第[一二三四五六七八九十\d]+[章讲单元]\s*)',
    );

    void flush() {
      final s = current.toString().trim();
      if (s.isNotEmpty) blocks.add(s);
      current.clear();
    }

    for (final line in lines) {
      final trimmed = line.trim();
      if (headingRx.hasMatch(trimmed) && current.isNotEmpty) {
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
