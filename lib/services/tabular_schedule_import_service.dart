import 'dart:convert';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart';

import '../models/course.dart';
import '../utils/constants.dart';
import 'document_extract_service.dart';

class TabularScheduleParseException implements Exception {
  const TabularScheduleParseException(this.message);
  final String message;

  @override
  String toString() => message;
}

@immutable
class TabularScheduleImportResult {
  const TabularScheduleImportResult({
    required this.courses,
    this.warnings = const [],
    this.sourceName = '',
    this.detectedFormat = 'list',
  });

  final List<Course> courses;
  final List<String> warnings;
  final String sourceName;

  /// `'list'`（按行课程清单）或 `'matrix'`（二维星期×节次课表网格）
  final String detectedFormat;

  bool get isEmpty => courses.isEmpty;
}

class _MergedCellSpan {
  const _MergedCellSpan({
    required this.startRow,
    required this.endRow,
    required this.startCol,
    required this.endCol,
  });

  final int startRow; // 0-based
  final int endRow; // 0-based inclusive
  final int startCol;
  final int endCol;

  int get rowSpan => (endRow - startRow + 1).clamp(1, 48);
}

class _ParsedSheet {
  const _ParsedSheet({
    required this.rows,
    this.merges = const [],
  });

  final List<List<String>> rows;
  final List<_MergedCellSpan> merges;

  int rowSpanAt(int r, int c) {
    for (final m in merges) {
      if (r == m.startRow && c == m.startCol) {
        return m.rowSpan;
      }
    }
    return 1;
  }

  bool isCoveredSecondaryCell(int r, int c) {
    for (final m in merges) {
      if (r >= m.startRow &&
          r <= m.endRow &&
          c >= m.startCol &&
          c <= m.endCol &&
          !(r == m.startRow && c == m.startCol)) {
        return true;
      }
    }
    return false;
  }
}

/// 纯 Dart 确定性离线 `.csv` / `.xlsx` 课表导入引擎（零网络依赖、零 AI 额度消耗）。
///
/// 同时兼容两类主流高校/第三方导出格式：
/// 1. **按行课程清单表**（含表头：课程名、星期、开始节次/节次、周次、教室、教师等）；
/// 2. **二维星期 × 节次课表矩阵**（含 `<mergeCell>` 纵向连堂合并单元格自动时长推导，以及常见正方/强智/金智多行文本块解析）。
class TabularScheduleImportService {
  TabularScheduleImportService._();

  static const int maxFileBytes = 10 * 1024 * 1024;
  static const int maxXmlBytes = 20 * 1024 * 1024;
  static const int maxRows = 2000;
  static const int maxCols = 64;
  static const _uuid = Uuid();

  static TabularScheduleImportResult parseCsv(
    String csvContent, {
    required String scheduleSetId,
    int maxWeeks = 20,
    int maxPeriods = 12,
    String sourceName = '',
  }) {
    if (csvContent.length > maxFileBytes) {
      throw const TabularScheduleParseException('CSV 文件过大（最大支持 10 MB）');
    }
    final trimmed = csvContent.replaceFirst('\uFEFF', '').trim();
    if (trimmed.isEmpty) {
      throw const TabularScheduleParseException('CSV 文件内容为空');
    }
    final rows = _parseCsvRows(trimmed);
    return _parseSheet(
      _ParsedSheet(rows: rows),
      scheduleSetId: scheduleSetId,
      maxWeeks: maxWeeks.clamp(1, maxAllowedSemesterWeeks),
      maxPeriods: maxPeriods.clamp(1, 48),
      sourceName: sourceName,
    );
  }

  static TabularScheduleImportResult parseXlsxBytes(
    Uint8List bytes, {
    required String scheduleSetId,
    int maxWeeks = 20,
    int maxPeriods = 12,
    String sourceName = '',
  }) {
    if (bytes.isEmpty) {
      throw const TabularScheduleParseException('Excel (.xlsx) 文件为空');
    }
    if (bytes.length > maxFileBytes) {
      throw const TabularScheduleParseException('Excel 文件过大（最大支持 10 MB）');
    }
    final sheet = _extractFirstXlsxSheet(bytes);
    return _parseSheet(
      sheet,
      scheduleSetId: scheduleSetId,
      maxWeeks: maxWeeks.clamp(1, maxAllowedSemesterWeeks),
      maxPeriods: maxPeriods.clamp(1, 48),
      sourceName: sourceName,
    );
  }

  /// 支持在后台 Isolate 中一键完成字节解码与表格解析，避免阻塞 UI 帧。
  static TabularScheduleImportResult parseBytesAuto({
    required Uint8List bytes,
    required String fileName,
    required String scheduleSetId,
    int maxWeeks = 20,
    int maxPeriods = 12,
  }) {
    if (bytes.length > maxFileBytes) {
      throw const TabularScheduleParseException('课表文件过大（最大支持 10 MB）');
    }
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.xlsx')) {
      return parseXlsxBytes(
        bytes,
        scheduleSetId: scheduleSetId,
        maxWeeks: maxWeeks,
        maxPeriods: maxPeriods,
        sourceName: fileName,
      );
    }
    if (lower.endsWith('.xls')) {
      throw const TabularScheduleParseException(
        '暂不支持旧版二进制 .xls 格式，请先在 Excel / WPS 中另存为 .xlsx 或 .csv 后再导入',
      );
    }
    final text = _decodeTextWithFallback(bytes);
    return parseCsv(
      text,
      scheduleSetId: scheduleSetId,
      maxWeeks: maxWeeks,
      maxPeriods: maxPeriods,
      sourceName: fileName,
    );
  }

  static String _decodeTextWithFallback(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const TabularScheduleParseException('文件内容为空');
    }
    var slice = bytes;
    if (slice.length >= 3 &&
        slice[0] == 0xEF &&
        slice[1] == 0xBB &&
        slice[2] == 0xBF) {
      slice = Uint8List.sublistView(slice, 3);
    }
    try {
      return utf8.decode(slice, allowMalformed: false);
    } on FormatException {
      return utf8.decode(slice, allowMalformed: true);
    }
  }

  // ── CSV / TSV 解析 ──────────────────────────────────────────

  static List<List<String>> _parseCsvRows(String input) {
    // 若首行含制表符且不含逗号，兼容 TSV 分隔
    final firstLineEnd = input.indexOf('\n');
    final firstLine = firstLineEnd == -1 ? input : input.substring(0, firstLineEnd);
    final delimiter =
        (firstLine.contains('\t') && !firstLine.contains(',')) ? '\t' : ',';

    final rows = <List<String>>[];
    var currentRow = <String>[];
    final field = StringBuffer();
    var inQuotes = false;

    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (inQuotes) {
        if (ch == '"') {
          if (i + 1 < input.length && input[i + 1] == '"') {
            field.write('"');
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          field.write(ch);
        }
      } else {
        if (ch == '"') {
          inQuotes = true;
        } else if (ch == delimiter) {
          if (currentRow.length < maxCols) {
            currentRow.add(field.toString().trim());
          }
          field.clear();
        } else if (ch == '\r' || ch == '\n') {
          if (ch == '\r' && i + 1 < input.length && input[i + 1] == '\n') {
            i++;
          }
          if (currentRow.length < maxCols) {
            currentRow.add(field.toString().trim());
          }
          field.clear();
          if (currentRow.any((c) => c.isNotEmpty)) {
            rows.add(currentRow);
            if (rows.length >= maxRows) break;
          }
          currentRow = <String>[];
        } else {
          field.write(ch);
        }
      }
    }
    if (field.isNotEmpty || currentRow.isNotEmpty) {
      if (currentRow.length < maxCols) {
        currentRow.add(field.toString().trim());
      }
      if (currentRow.any((c) => c.isNotEmpty) && rows.length < maxRows) {
        rows.add(currentRow);
      }
    }
    return rows;
  }

  // ── XLSX 第一工作表解析（含 sharedStrings 与 mergeCells） ─────

  static _ParsedSheet _extractFirstXlsxSheet(Uint8List bytes) {
    final Archive archive;
    try {
      // IO-01：先执行 ZIP 中央目录安全校验，再按字节上限流式解压目标 XML，彻底防 ZIP 炸弹 OOM
      archive = DocumentExtractService.decodeZipSafely(
        bytes,
        maxArchiveBytes: maxFileBytes,
        maxEntries: 500,
        maxDeclaredTotalUncompressed: 32 * 1024 * 1024,
      );
    } on FormatException catch (e) {
      throw TabularScheduleParseException(e.message);
    } catch (_) {
      throw const TabularScheduleParseException('无法解压 .xlsx 文件，文件可能已损坏');
    }

    ArchiveFile? findEntryCaseInsensitive(String expectedLower) {
      for (final f in archive.files) {
        if (f.isFile &&
            f.name.replaceAll('\\', '/').toLowerCase() == expectedLower) {
          return f;
        }
      }
      return null;
    }

    final sharedStrings = <String>[];
    final sstFile = findEntryCaseInsensitive('xl/sharedstrings.xml');
    if (sstFile != null) {
      final Uint8List sstBytes;
      try {
        sstBytes = DocumentExtractService.readArchiveEntryBounded(
          sstFile,
          maxBytes: maxXmlBytes,
          limitErrorMessage: 'Excel 共享字符串表体积超出安全上限（疑似 ZIP 炸弹）',
        );
      } on FormatException catch (e) {
        throw TabularScheduleParseException(e.message);
      }
      final doc = XmlDocument.parse(utf8.decode(sstBytes, allowMalformed: true));
      for (final si in doc.findAllElements('si')) {
        final buf = StringBuffer();
        for (final t in si.findAllElements('t')) {
          buf.write(t.innerText);
        }
        sharedStrings.add(buf.toString());
      }
    }

    ArchiveFile? sheetFile = findEntryCaseInsensitive('xl/worksheets/sheet1.xml');
    if (sheetFile == null) {
      for (final f in archive.files) {
        final lowerName = f.name.replaceAll('\\', '/').toLowerCase();
        if (f.isFile &&
            lowerName.startsWith('xl/worksheets/sheet') &&
            lowerName.endsWith('.xml')) {
          sheetFile = f;
          break;
        }
      }
    }
    if (sheetFile == null) {
      throw const TabularScheduleParseException('Excel 文件中未找到工作表');
    }
    final Uint8List sheetBytes;
    try {
      sheetBytes = DocumentExtractService.readArchiveEntryBounded(
        sheetFile,
        maxBytes: maxXmlBytes,
        limitErrorMessage: 'Excel 工作表体积超出安全上限（疑似 ZIP 炸弹）',
      );
    } on FormatException catch (e) {
      throw TabularScheduleParseException(e.message);
    }

    final doc = XmlDocument.parse(utf8.decode(sheetBytes, allowMalformed: true));
    final grid = <int, Map<int, String>>{};
    var maxR = -1;
    var maxC = -1;

    for (final rowEl in doc.findAllElements('row')) {
      final rAttr = int.tryParse(rowEl.getAttribute('r') ?? '');
      final rowIdx = (rAttr != null && rAttr >= 1) ? rAttr - 1 : (maxR + 1);
      if (rowIdx >= maxRows) break;
      var colCursor = 0;

      for (final cEl in rowEl.findElements('c')) {
        final ref = cEl.getAttribute('r');
        final parsedCoord = ref == null ? null : _parseCellRef(ref);
        final colIdx = parsedCoord?.$2 ?? colCursor;
        colCursor = colIdx + 1;
        if (colIdx >= maxCols) continue;

        final type = cEl.getAttribute('t') ?? '';
        String val = '';
        if (type == 'inlineStr') {
          final buf = StringBuffer();
          for (final t in cEl.findAllElements('t')) {
            buf.write(t.innerText);
          }
          val = buf.toString();
        } else {
          final vText = cEl.getElement('v')?.innerText ?? '';
          if (type == 's') {
            final sstIdx = int.tryParse(vText);
            if (sstIdx != null &&
                sstIdx >= 0 &&
                sstIdx < sharedStrings.length) {
              val = sharedStrings[sstIdx];
            }
          } else {
            val = vText;
          }
        }
        val = val.trim();
        if (val.isNotEmpty) {
          (grid[rowIdx] ??= <int, String>{})[colIdx] = val;
          if (rowIdx > maxR) maxR = rowIdx;
          if (colIdx > maxC) maxC = colIdx;
        }
      }
    }

    final merges = <_MergedCellSpan>[];
    for (final mc in doc.findAllElements('mergeCell')) {
      final ref = mc.getAttribute('ref') ?? '';
      final parts = ref.split(':');
      if (parts.length != 2) continue;
      final a = _parseCellRef(parts[0]);
      final b = _parseCellRef(parts[1]);
      if (a == null || b == null) continue;
      merges.add(
        _MergedCellSpan(
          startRow: math.min(a.$1, b.$1),
          endRow: math.max(a.$1, b.$1),
          startCol: math.min(a.$2, b.$2),
          endCol: math.max(a.$2, b.$2),
        ),
      );
      if (math.max(a.$1, b.$1) > maxR && math.max(a.$1, b.$1) < maxRows) {
        maxR = math.max(a.$1, b.$1);
      }
    }

    if (maxR < 0 || maxC < 0) {
      return const _ParsedSheet(rows: []);
    }

    final rows = List<List<String>>.generate(
      maxR + 1,
      (r) {
        final rowMap = grid[r];
        return List<String>.generate(
          maxC + 1,
          (c) => rowMap?[c] ?? '',
          growable: false,
        );
      },
      growable: false,
    );
    return _ParsedSheet(rows: rows, merges: merges);
  }

  static (int row, int col)? _parseCellRef(String ref) {
    final m = RegExp(r'^([A-Za-z]+)(\d+)$').firstMatch(ref.trim());
    if (m == null) return null;
    final letters = m.group(1)!.toUpperCase();
    // IO-01：Excel 最大列为 XFD（3 字母）；限制 <= 6 字母彻底防止 64 位整数溢出为负列号绕过 maxCols
    if (letters.length > 6) return null;
    final row1 = int.tryParse(m.group(2)!);
    if (row1 == null || row1 < 1) return null;
    var col = 0;
    for (var i = 0; i < letters.length; i++) {
      col = col * 26 + (letters.codeUnitAt(i) - 64);
    }
    if (col < 1) return null;
    return (row1 - 1, col - 1);
  }

  // ── 格式自动识别与分发 ──────────────────────────────────────

  static TabularScheduleImportResult _parseSheet(
    _ParsedSheet sheet, {
    required String scheduleSetId,
    required int maxWeeks,
    required int maxPeriods,
    required String sourceName,
  }) {
    if (sheet.rows.isEmpty) {
      return TabularScheduleImportResult(
        courses: const [],
        warnings: const ['表格中没有任何非空行'],
        sourceName: sourceName,
      );
    }

    // 1. 尝试识别按行课程清单表头（前 10 行内）
    final listHeader = _detectListHeader(sheet.rows);
    if (listHeader != null) {
      return _parseAsCourseList(
        sheet.rows,
        headerRow: listHeader.rowIndex,
        colMap: listHeader.colMap,
        scheduleSetId: scheduleSetId,
        maxWeeks: maxWeeks,
        maxPeriods: maxPeriods,
        sourceName: sourceName,
      );
    }

    // 2. 尝试识别二维星期 × 节次课表网格（前 12 行内包含 >= 3 个星期列）
    final matrixHeader = _detectMatrixHeader(sheet.rows);
    if (matrixHeader != null) {
      return _parseAsWeeklyMatrix(
        sheet,
        headerRow: matrixHeader.rowIndex,
        dayByCol: matrixHeader.dayByCol,
        scheduleSetId: scheduleSetId,
        maxWeeks: maxWeeks,
        maxPeriods: maxPeriods,
        sourceName: sourceName,
      );
    }

    return TabularScheduleImportResult(
      courses: const [],
      warnings: const [
        '未能识别表头结构：清单表需包含「课程名称 / 星期 / 节次」列，二维课表需包含「周一～周五」表头行',
      ],
      sourceName: sourceName,
    );
  }

  static String _normHeader(String raw) =>
      raw.replaceAll(RegExp(r'[\s_\-()（）\[\]【】:：*]+'), '').toLowerCase();

  static ({int rowIndex, Map<String, int> colMap})? _detectListHeader(
    List<List<String>> rows,
  ) {
    final limit = math.min(rows.length, 10);
    for (var r = 0; r < limit; r++) {
      final row = rows[r];
      final map = <String, int>{};
      for (var c = 0; c < row.length; c++) {
        final h = _normHeader(row[c]);
        if (h.isEmpty) continue;
        if (!map.containsKey('name') &&
            const {
              '课程名称',
              '课程名',
              '课程',
              '科目',
              '科目名称',
              'name',
              'course',
              'coursename',
              'subject',
            }.contains(h)) {
          map['name'] = c;
        } else if (!map.containsKey('day') &&
            const {
              '星期',
              '周几',
              '星期几',
              '上课星期',
              'day',
              'weekday',
              'dayofweek',
            }.contains(h)) {
          map['day'] = c;
        } else if (!map.containsKey('start') &&
            const {
              '开始节次',
              '起始节次',
              '起始节',
              '节次',
              '上课节次',
              '节数范围',
              'startperiod',
              'period',
              'periods',
              'section',
            }.contains(h)) {
          map['start'] = c;
        } else if (!map.containsKey('end') &&
            const {'结束节次', '终止节次', '结束节', 'endperiod'}.contains(h)) {
          map['end'] = c;
        } else if (!map.containsKey('duration') &&
            const {'持续节次', '持续节数', '节数', '连堂节数', 'step', 'duration'}
                .contains(h)) {
          map['duration'] = c;
        } else if (!map.containsKey('weeks') &&
            const {
              '周次',
              '上课周次',
              '上课周数',
              '周数',
              '教学周',
              'weeks',
              'activeweeks',
            }.contains(h)) {
          map['weeks'] = c;
        } else if (!map.containsKey('room') &&
            const {
              '教室',
              '上课教室',
              '上课地点',
              '地点',
              'room',
              'classroom',
              'location',
            }.contains(h)) {
          map['room'] = c;
        } else if (!map.containsKey('teacher') &&
            const {'教师', '任课教师', '老师', '任课老师', '授课教师', 'teacher', 'instructor'}
                .contains(h)) {
          map['teacher'] = c;
        } else if (!map.containsKey('note') &&
            const {'备注', '说明', 'note', 'remark', 'remarks'}.contains(h)) {
          map['note'] = c;
        }
      }
      if (map.containsKey('name') &&
          map.containsKey('day') &&
          map.containsKey('start')) {
        return (rowIndex: r, colMap: map);
      }
    }
    return null;
  }

  static ({int rowIndex, Map<int, int> dayByCol})? _detectMatrixHeader(
    List<List<String>> rows,
  ) {
    final limit = math.min(rows.length, 12);
    for (var r = 0; r < limit; r++) {
      final row = rows[r];
      final dayByCol = <int, int>{};
      for (var c = 0; c < row.length; c++) {
        final d = _parseWeekdayStrictHeader(row[c]);
        if (d != null && !dayByCol.containsValue(d)) {
          dayByCol[c] = d;
        }
      }
      if (dayByCol.length >= 3) {
        return (rowIndex: r, dayByCol: dayByCol);
      }
    }
    return null;
  }

  // ── 1. 按行课程清单解析 ──────────────────────────────────────

  static TabularScheduleImportResult _parseAsCourseList(
    List<List<String>> rows, {
    required int headerRow,
    required Map<String, int> colMap,
    required String scheduleSetId,
    required int maxWeeks,
    required int maxPeriods,
    required String sourceName,
  }) {
    final courses = <Course>[];
    final warnings = <String>[];
    final colorByName = <String, int>{};
    var defaultedWeeksCount = 0;

    String cell(List<String> row, String key) {
      final idx = colMap[key];
      if (idx == null || idx < 0 || idx >= row.length) return '';
      return row[idx].trim();
    }

    for (var r = headerRow + 1; r < rows.length; r++) {
      final row = rows[r];
      if (row.every((c) => c.trim().isEmpty)) continue;

      final name = cell(row, 'name');
      if (name.isEmpty) continue;

      final day = _parseWeekday(cell(row, 'day'));
      if (day == null) {
        warnings.add('第 ${r + 1} 行「$name」无法识别星期（${cell(row, 'day')}），已跳过');
        continue;
      }

      final startRaw = cell(row, 'start');
      final endRaw = cell(row, 'end');
      final durRaw = cell(row, 'duration');
      final periodSpan = _parsePeriodSpan(
        startRaw: startRaw,
        endRaw: endRaw,
        durRaw: durRaw,
      );
      if (periodSpan == null) {
        warnings.add('第 ${r + 1} 行「$name」无法识别节次（$startRaw），已跳过');
        continue;
      }

      final (startP, durP) = periodSpan;
      if (startP < 1 || startP > maxPeriods) {
        warnings.add('第 ${r + 1} 行「$name」开始节次 $startP 超出当前作息上限（$maxPeriods 节），已跳过');
        continue;
      }
      final clampedDur = (startP + durP - 1 > maxPeriods)
          ? (maxPeriods - startP + 1)
          : durP;

      final weeksRaw = cell(row, 'weeks');
      var weeks = parseWeeksText(weeksRaw, maxWeeks: maxWeeks);
      if (weeks.isEmpty) {
        defaultedWeeksCount++;
        final defEnd = math.min(16, maxWeeks);
        weeks = List<int>.generate(defEnd, (i) => i + 1);
      }

      final color = colorByName.putIfAbsent(
        name,
        () => presetColors[colorByName.length % presetColors.length],
      );

      courses.add(
        Course(
          id: _uuid.v4(),
          name: name,
          room: cell(row, 'room'),
          teacher: cell(row, 'teacher'),
          day: day,
          startPeriod: startP,
          duration: clampedDur,
          activeWeeks: weeks,
          colorValue: color,
          note: cell(row, 'note'),
          scheduleSetId: scheduleSetId,
        ),
      );
    }

    if (defaultedWeeksCount > 0) {
      warnings.add(
        '有 $defaultedWeeksCount 条课程未填写周次，已默认按 1–${math.min(16, maxWeeks)} 周导入',
      );
    }

    return TabularScheduleImportResult(
      courses: _deduplicateCourses(courses),
      warnings: warnings,
      sourceName: sourceName,
      detectedFormat: 'list',
    );
  }

  // ── 2. 二维星期 × 节次矩阵解析 ───────────────────────────────

  static TabularScheduleImportResult _parseAsWeeklyMatrix(
    _ParsedSheet sheet, {
    required int headerRow,
    required Map<int, int> dayByCol,
    required String scheduleSetId,
    required int maxWeeks,
    required int maxPeriods,
    required String sourceName,
  }) {
    final courses = <Course>[];
    final warnings = <String>[];
    final colorByName = <String, int>{};
    final minDayCol = dayByCol.keys.reduce(math.min);

    var sequentialPeriod = 0;
    for (var r = headerRow + 1; r < sheet.rows.length; r++) {
      final row = sheet.rows[r];
      // 从左侧标签列提取该行对应的起始节次与行本身自带的跨度（如 "第1-2节"）
      int? rowStartPeriod;
      int rowLabelDuration = 1;
      for (var c = 0; c < minDayCol && c < row.length; c++) {
        final label = row[c].trim();
        if (label.isEmpty) continue;
        final span = _parseRowPeriodLabel(label);
        if (span != null) {
          rowStartPeriod = span.$1;
          rowLabelDuration = span.$2;
          break;
        }
      }
      if (rowStartPeriod == null) {
        // 若该行完全无任何星期格内容则跳过（如午休分隔行）
        final hasAnyCourseText = dayByCol.keys.any(
          (c) => c < row.length && row[c].trim().isNotEmpty,
        );
        if (!hasAnyCourseText) continue;
        sequentialPeriod++;
        rowStartPeriod = sequentialPeriod;
      } else {
        sequentialPeriod = rowStartPeriod + rowLabelDuration - 1;
      }

      if (rowStartPeriod > maxPeriods) continue;

      for (final entry in dayByCol.entries) {
        final col = entry.key;
        final day = entry.value;
        if (sheet.isCoveredSecondaryCell(r, col)) continue;
        if (col >= row.length) continue;
        final rawCell = row[col].trim();
        if (rawCell.isEmpty) continue;

        final mergeSpan = sheet.rowSpanAt(r, col);
        final defaultDuration = math.max(rowLabelDuration, mergeSpan);

        final parsedBlocks = _parseMatrixCellBlocks(
          rawCell,
          fallbackStartPeriod: rowStartPeriod,
          fallbackDuration: defaultDuration,
          maxWeeks: maxWeeks,
          maxPeriods: maxPeriods,
        );
        for (final item in parsedBlocks) {
          final color = colorByName.putIfAbsent(
            item.name,
            () => presetColors[colorByName.length % presetColors.length],
          );
          courses.add(
            Course(
              id: _uuid.v4(),
              name: item.name,
              room: item.room,
              teacher: item.teacher,
              day: day,
              startPeriod: item.startPeriod,
              duration: item.duration,
              activeWeeks: item.weeks,
              colorValue: color,
              scheduleSetId: scheduleSetId,
            ),
          );
        }
      }
    }

    return TabularScheduleImportResult(
      courses: _deduplicateCourses(courses),
      warnings: warnings,
      sourceName: sourceName,
      detectedFormat: 'matrix',
    );
  }

  static List<
    ({
      String name,
      String teacher,
      String room,
      int startPeriod,
      int duration,
      List<int> weeks,
    })
  >
  _parseMatrixCellBlocks(
    String rawCell, {
    required int fallbackStartPeriod,
    required int fallbackDuration,
    required int maxWeeks,
    required int maxPeriods,
  }) {
    final normalized = rawCell.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    // 按空行或连续分隔线切分同一单元格内的多门单双周/分段课
    final rawBlocks = normalized
        .split(RegExp(r'\n\s*\n+|(?:\n\s*[-─━=]{3,}\s*\n)'))
        .map((b) => b.trim())
        .where((b) => b.isNotEmpty)
        .toList();

    final results = <
      ({
        String name,
        String teacher,
        String room,
        int startPeriod,
        int duration,
        List<int> weeks,
      })
    >[];

    for (final block in rawBlocks) {
      final tokens = block
          .split(RegExp(r'[\n◇]+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (tokens.isEmpty) continue;

      final name = tokens.first
          .replaceAll(RegExp(r'^[★☆●•·\s]+'), '')
          .trim();
      if (name.isEmpty || _parseWeekdayStrictHeader(name) != null) continue;

      var startP = fallbackStartPeriod;
      var durP = fallbackDuration;
      List<int> weeks = const [];
      var teacher = '';
      var room = '';

      for (var i = 1; i < tokens.length; i++) {
        final t = tokens[i];
        // 检查是否显式标注节次（如 "[03-04节]" 或 "(3-4节)"）
        final pMatch = RegExp(r'(\d{1,2})\s*[-~～至]\s*(\d{1,2})\s*节').firstMatch(t);
        if (pMatch != null) {
          final a = int.tryParse(pMatch.group(1)!);
          final b = int.tryParse(pMatch.group(2)!);
          if (a != null && b != null && b >= a) {
            startP = a;
            durP = b - a + 1;
          }
        }
        // 提取周次（优先匹配含“周”的片段）
        if (weeks.isEmpty && t.contains('周')) {
          final cleanedForWeeks = t.replaceAll(
            RegExp(r'\[?\d{1,2}(?:\s*[-~～至]\s*\d{1,2})?\s*节\]?'),
            '',
          );
          final parsedW = parseWeeksText(cleanedForWeeks, maxWeeks: maxWeeks);
          if (parsedW.isNotEmpty) {
            weeks = parsedW;
            continue;
          }
        }
        if (pMatch != null && !t.contains('楼') && !t.contains('室')) {
          continue;
        }
        // 识别教室 vs 教师
        final looksLikeRoom = RegExp(
          r'(教|楼|室|馆|场|区|院|中心|机房|实验|[A-Za-z]\d{2,4}|\d{3,4})',
        ).hasMatch(t);
        if (room.isEmpty && looksLikeRoom) {
          room = t.replaceFirst(RegExp(r'^(地点|教室)[：:]\s*'), '');
        } else if (teacher.isEmpty) {
          teacher = t.replaceFirst(RegExp(r'^(教师|老师)[：:]\s*'), '');
        } else if (room.isEmpty) {
          room = t;
        }
      }

      if (weeks.isEmpty) {
        final defEnd = math.min(16, maxWeeks);
        weeks = List<int>.generate(defEnd, (i) => i + 1);
      }
      final safeStart = startP.clamp(1, maxPeriods);
      final safeDur = durP.clamp(1, (maxPeriods - safeStart + 1).clamp(1, maxPeriods));

      results.add((
        name: name,
        teacher: teacher,
        room: room,
        startPeriod: safeStart,
        duration: safeDur,
        weeks: weeks,
      ));
    }

    return results;
  }

  // ── 通用解析工具 ────────────────────────────────────────────

  static int? _parseWeekdayStrictHeader(String raw) {
    final s = raw.trim().toLowerCase();
    if (s.isEmpty || s.length > 16) return null;
    const patterns = <int, List<String>>{
      1: ['周一', '星期一', '礼拜一', 'monday', 'mon'],
      2: ['周二', '星期二', '礼拜二', 'tuesday', 'tue', 'tues'],
      3: ['周三', '星期三', '礼拜三', 'wednesday', 'wed'],
      4: ['周四', '星期四', '礼拜四', 'thursday', 'thu', 'thur', 'thurs'],
      5: ['周五', '星期五', '礼拜五', 'friday', 'fri'],
      6: ['周六', '星期六', '礼拜六', 'saturday', 'sat'],
      7: ['周日', '周天', '星期日', '星期天', '礼拜日', '礼拜天', 'sunday', 'sun'],
    };
    for (final entry in patterns.entries) {
      for (final token in entry.value) {
        if (s == token || s.startsWith('$token ') || s.startsWith('$token(') || s.startsWith('$token（')) {
          return entry.key;
        }
      }
    }
    return null;
  }

  static int? _parseWeekday(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    final direct = int.tryParse(s);
    if (direct != null && direct >= 1 && direct <= 7) return direct;
    final headerMatch = _parseWeekdayStrictHeader(s);
    if (headerMatch != null) return headerMatch;
    const cnMap = {
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '日': 7,
      '天': 7,
      '七': 7,
    };
    for (final e in cnMap.entries) {
      if (s.contains('周${e.key}') || s.contains('星期${e.key}')) {
        return e.value;
      }
    }
    if (cnMap.containsKey(s)) return cnMap[s];
    return null;
  }

  static (int start, int duration)? _parsePeriodSpan({
    required String startRaw,
    String endRaw = '',
    String durRaw = '',
  }) {
    // IO-06：先剥离 HH:mm 时间段，防止 "第1-2节(08:00-09:40)" 被误提取为 1-40 节
    final s = startRaw.replaceAll(RegExp(r'\d{1,2}:\d{2}'), '').trim();
    if (s.isEmpty) return null;

    // 如 "3-4", "第3-4节", "01-02", "1,2", "3~5节"
    final rangeMatch = RegExp(r'(\d{1,2})\s*(?:[-~～至,，、])\s*(\d{1,2})').firstMatch(s);
    if (rangeMatch != null) {
      final nums = RegExp(r'\d{1,2}')
          .allMatches(s)
          .map((m) => int.parse(m.group(0)!))
          .toList();
      if (nums.length >= 2 && nums.last >= nums.first && nums.first >= 1) {
        return (nums.first, nums.last - nums.first + 1);
      }
    }

    final startNumMatch = RegExp(r'(\d{1,2})').firstMatch(s);
    if (startNumMatch == null) return null;
    final start = int.parse(startNumMatch.group(1)!);
    if (start < 1) return null;

    final durNum = int.tryParse(RegExp(r'\d+').firstMatch(durRaw)?.group(0) ?? '');
    if (durNum != null && durNum >= 1) {
      return (start, durNum);
    }
    final cleanedEnd = endRaw.replaceAll(RegExp(r'\d{1,2}:\d{2}'), '').trim();
    final endNum = int.tryParse(RegExp(r'\d+').firstMatch(cleanedEnd)?.group(0) ?? '');
    if (endNum != null && endNum >= start) {
      return (start, endNum - start + 1);
    }
    return (start, 2);
  }

  static (int start, int duration)? _parseRowPeriodLabel(String label) {
    final cleaned = label.replaceAll(RegExp(r'\d{1,2}:\d{2}'), '').trim();
    if (cleaned.isEmpty) return null;
    final range = RegExp(r'(\d{1,2})\s*[-~～至]\s*(\d{1,2})').firstMatch(cleaned);
    if (range != null) {
      final a = int.parse(range.group(1)!);
      final b = int.parse(range.group(2)!);
      if (a >= 1 && b >= a && a <= 48) return (a, b - a + 1);
    }
    final single = RegExp(r'第?\s*(\d{1,2})\s*节?').firstMatch(cleaned);
    if (single != null) {
      final n = int.parse(single.group(1)!);
      if (n >= 1 && n <= 48) return (n, 1);
    }
    return null;
  }

  /// 解析周次表达式（如 `"1-16"`, `"1-16周(单)"`, `"2-16双"`, `"1-8,10-16周"`）。
  /// IO-06：分片独立识别单/双周避免跨逗号污染；整段超出 `[1, maxWeeks]` 的区间直接丢弃而不再 clamp 伪造边界周。
  static List<int> parseWeeksText(String raw, {int maxWeeks = 25}) {
    final s = raw.trim();
    if (s.isEmpty || maxWeeks < 1) return const [];

    final segments = s.split(RegExp(r'[,，、;；/]+'));
    final nonEmptySegs =
        segments.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (nonEmptySegs.isEmpty) return const [];
    final hasMultiple = nonEmptySegs.length > 1;
    final lastSeg = nonEmptySegs.last;
    final earlierHaveParity = nonEmptySegs
        .take(nonEmptySegs.length - 1)
        .any((seg) => seg.contains('单') || seg.contains('双'));
    final trailingGlobalOdd =
        hasMultiple &&
        !earlierHaveParity &&
        RegExp(r'[\(（]\s*单周?\s*[\)）]\s*$').hasMatch(lastSeg);
    final trailingGlobalEven =
        hasMultiple &&
        !earlierHaveParity &&
        RegExp(r'[\(（]\s*双周?\s*[\)）]\s*$').hasMatch(lastSeg);

    final weeks = <int>{};

    for (final t in nonEmptySegs) {
      final segOdd = (t.contains('单') && !t.contains('双')) || trailingGlobalOdd;
      final segEven = (t.contains('双') && !t.contains('单')) || trailingGlobalEven;

      final range = RegExp(r'(\d{1,2})\s*[-~～至]\s*(\d{1,2})').firstMatch(t);
      if (range != null) {
        final a = int.parse(range.group(1)!);
        final b = int.parse(range.group(2)!);
        final rawLo = math.min(a, b);
        final rawHi = math.max(a, b);
        final lo = math.max(1, rawLo);
        final hi = math.min(maxWeeks, rawHi);
        if (lo <= hi) {
          for (var w = lo; w <= hi; w++) {
            if (segOdd && w.isEven) continue;
            if (segEven && w.isOdd) continue;
            weeks.add(w);
          }
        }
        continue;
      }

      for (final m in RegExp(r'\d{1,2}').allMatches(t)) {
        final w = int.parse(m.group(0)!);
        if (w >= 1 && w <= maxWeeks) {
          if (segOdd && w.isEven) continue;
          if (segEven && w.isOdd) continue;
          weeks.add(w);
        }
      }
    }

    return weeks.toList()..sort();
  }

  static List<Course> _deduplicateCourses(List<Course> input) {
    final mergedByKey = <String, Course>{};
    for (final c in input) {
      final key =
          '${c.name.trim()}|${c.day}|${c.startPeriod}|${c.duration}|${c.room.trim()}|${c.teacher.trim()}';
      final prev = mergedByKey[key];
      if (prev == null) {
        mergedByKey[key] = c;
      } else {
        final unionWeeks = {...prev.activeWeeks, ...c.activeWeeks}.toList()
          ..sort();
        mergedByKey[key] = prev.copyWith(activeWeeks: unionWeeks);
      }
    }
    return mergedByKey.values.toList();
  }
}
