import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../models/workspace/workspace_models.dart';
import '../utils/constants.dart';

/// WakeUp `.bin` 课表解析异常（消息可直接展示给用户）。
class WakeupBinParseException implements Exception {
  const WakeupBinParseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 纯 Dart 解析 WakeUp 风格 `.bin` 课表文件的结构化产出。
class WakeupBinImportResult {
  const WakeupBinImportResult({
    required this.semester,
    required this.timeSlots,
    required this.subjects,
    required this.slots,
    required this.warnings,
  });

  final Semester semester;
  final List<SemesterTimeSlot> timeSlots;
  final List<Subject> subjects;
  final List<ScheduleSlot> slots;
  final List<String> warnings;
}

/// 纯 Dart、零第三方重依赖的 WakeUp 风格 `.bin` 课表解析器。
///
/// `.bin` 实质是每行一个 JSON 值的 UTF-8 文本（可能带 BOM），包含：
/// 全局配置、时间段数组、课表配置、课程名单、上课安排 5 类行。
class WakeupBinParser {
  static const int maxFileBytes = 10 * 1024 * 1024;
  static const int maxLines = 2000;
  static const int maxJsonDepth = 16;
  static const int maxItems = 5000;
  static const int maxCoursesMeta = 2000;
  static const int maxTables = 50;
  static const int maxTimeSlots = 48;
  static const int defaultDuration = 2;
  static const int defaultReminderMinutes = 15;
  static final RegExp _timePattern = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');

  static Future<WakeupBinImportResult> parseFile(
    String filePath, {
    int durationPerItem = defaultDuration,
    String? ownerId,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const WakeupBinParseException('找不到所选文件');
    }
    final length = await file.length();
    if (length == 0) {
      throw const WakeupBinParseException('文件为空');
    }
    if (length > maxFileBytes) {
      throw const WakeupBinParseException('文件过大，最大支持 10 MB');
    }
    final bytes = await file.readAsBytes();
    final stem = _fileStem(filePath);
    return parseBytes(
      bytes,
      fallbackName: stem,
      durationPerItem: durationPerItem,
      ownerId: ownerId,
    );
  }

  static WakeupBinImportResult parseBytes(
    List<int> bytes, {
    String fallbackName = '导入课表',
    int durationPerItem = defaultDuration,
    String? ownerId,
    DateTime? clock,
  }) {
    if (bytes.isEmpty) {
      throw const WakeupBinParseException('文件为空');
    }
    if (bytes.length > maxFileBytes) {
      throw const WakeupBinParseException('文件过大，最大支持 10 MB');
    }
    var data = bytes;
    // 去掉 UTF-8 BOM
    if (data.length >= 3 &&
        data[0] == 0xEF &&
        data[1] == 0xBB &&
        data[2] == 0xBF) {
      data = data.sublist(3);
    }
    final String text;
    try {
      text = utf8.decode(data);
    } on FormatException catch (e) {
      throw WakeupBinParseException('文件不是有效的 UTF-8 文本：${e.message}');
    }
    return parseText(
      text,
      fallbackName: fallbackName,
      durationPerItem: durationPerItem,
      ownerId: ownerId,
      clock: clock,
    );
  }

  static WakeupBinImportResult parseText(
    String text, {
    String fallbackName = '导入课表',
    int durationPerItem = defaultDuration,
    String? ownerId,
    DateTime? clock,
  }) {
    final values = _readJsonLines(text);
    final classified = _classify(values);
    final warnings = <String>[];

    final tables = classified.tables;
    final items = classified.items;
    final coursesMeta = classified.courses;
    final rawSlots = classified.timeSlots;

    if (items.isEmpty) {
      throw const WakeupBinParseException(
        '文件里没有找到任何上课安排（缺少 startNode/day/startWeek 字段）',
      );
    }

    if (tables.length > 1) {
      warnings.add('文件含 ${tables.length} 个课表，仅导入第 1 个（其余已忽略）');
    }
    final table = tables.isNotEmpty ? tables.first : const <String, dynamic>{};

    final rawTableName = (table['tableName']?.toString() ?? '').trim();
    final tableName = rawTableName.isNotEmpty
        ? rawTableName
        : (fallbackName.trim().isNotEmpty ? fallbackName.trim() : '导入课表');

    var maxWeek = _toInt(table['maxWeek']) ?? maxWeekCount;
    if (maxWeek < 1) maxWeek = maxWeekCount;
    final effectiveMaxWeek = maxWeek > maxWeekCount ? maxWeekCount : maxWeek;
    if (maxWeek > maxWeekCount) {
      warnings.add('文件学期周数 $maxWeek 超过上限 $maxWeekCount，已按 $maxWeekCount 周截断');
    }

    final parsedDate = _parseStartDate(table['startDate']);
    final semesterStart = parsedDate.monday;
    if (tables.isEmpty) {
      warnings.add('文件缺少课表配置，开学日期已按本周周一生成，请在设置中核对');
    } else if (parsedDate.wasNormalized && table['startDate'] != null) {
      warnings.add(
        '学期开始日 ${table['startDate']} 不是周一，已自动归一化到 '
        '${_formatIsoDate(semesterStart)}',
      );
    }

    // 1. 解析并裁剪时间段
    final parsedSlots = _extractValidTimeSlots(
      rawSlots,
      items,
      durationPerItem,
      warnings,
    );
    final maxPeriod = parsedSlots.last.period;

    final now = (clock ?? DateTime.now()).toUtc();
    final sync = SyncMetadata.now(ownerId: ownerId, clock: now);
    const uuid = Uuid();

    final semesterId = uuid.v4();
    final semester = Semester(
      id: semesterId,
      name: tableName,
      semesterStart: semesterStart,
      maxWeeks: effectiveMaxWeek,
      sync: sync,
    );

    final semesterTimeSlots = parsedSlots
        .map(
          (slot) => SemesterTimeSlot(
            id: uuid.v4(),
            semesterId: semesterId,
            period: slot.period,
            startTime: slot.startTime,
            endTime: slot.endTime,
            sync: sync,
          ),
        )
        .toList();

    // 2. 索引课程元数据
    final metaById = <int, Map<String, dynamic>>{};
    for (final meta in coursesMeta) {
      final id = _toInt(meta['id']);
      if (id != null) metaById[id] = meta;
    }

    // 3. 归并 Subject + 生成 ScheduleSlot
    final subjectByKey = <String, Subject>{};
    final scheduleSlots = <ScheduleSlot>[];
    var droppedOwnTime = 0;
    var droppedOverflow = 0;
    var droppedInvalid = 0;
    var clampedCount = 0;

    for (final item in items) {
      if (item['ownTime'] == true) {
        droppedOwnTime++;
        continue;
      }

      final day = _toInt(item['day']);
      final startNode = _toInt(item['startNode']);
      if (day == null || day < 1 || day > 7 || startNode == null || startNode < 1) {
        droppedInvalid++;
        continue;
      }
      if (startNode > maxPeriod) {
        droppedOverflow++;
        continue;
      }

      // 兼容两种 WakeUp .bin 方言：
      // 1) 标准 WakeUp 导出同时包含 `type`（0全周/1单周/2双周）和 `step`（连续节数）；
      // 2) 精简方言省略 `type`，将 `step` 用作周步长、`stepDuration` 用作连续节数。
      final hasWeekType = item.containsKey('type');
      var duration = hasWeekType
          ? (_toInt(item['stepDuration']) ??
                _toInt(item['step']) ??
                durationPerItem)
          : (_toInt(item['stepDuration']) ?? durationPerItem);
      if (duration < 1) duration = 1;
      if (startNode + duration - 1 > maxPeriod) {
        duration = maxPeriod - startNode + 1;
        clampedCount++;
      }
      if (duration < 1) {
        droppedOverflow++;
        continue;
      }

      final startWeek = _toInt(item['startWeek']) ?? 1;
      final endWeek = _toInt(item['endWeek']) ?? effectiveMaxWeek;
      final List<int> weeks;
      if (hasWeekType) {
        final weekType = _toInt(item['type']) ?? 0;
        weeks = _weeksFromType(startWeek, endWeek, weekType, effectiveMaxWeek);
      } else {
        final step = _toInt(item['step']) ?? 1;
        weeks = _weeksFromRange(startWeek, endWeek, step, effectiveMaxWeek);
      }
      if (weeks.isEmpty) {
        droppedInvalid++;
        continue;
      }

      final courseIdKey = _toInt(item['id']);
      final meta = courseIdKey != null ? metaById[courseIdKey] : null;
      final rawName =
          (meta?['courseName']?.toString() ?? '课程${courseIdKey ?? ''}').trim();
      if (rawName.isEmpty) {
        droppedInvalid++;
        continue;
      }

      final teacher = (item['teacher']?.toString() ?? '').trim();
      final room = (item['room']?.toString() ?? '').trim();
      final note = (meta?['note']?.toString() ?? '').trim();
      final colorValue = _parseColor(meta?['color']);

      // 按课程名归并 Subject（同一门课多次排课共享同一个课程空间）
      var subject = subjectByKey[rawName];
      if (subject == null) {
        subject = Subject(
          id: uuid.v4(),
          semesterId: semesterId,
          name: rawName,
          teacher: teacher,
          colorValue: colorValue,
          note: note,
          sync: sync,
        );
        subjectByKey[rawName] = subject;
      } else if (subject.teacher.isEmpty && teacher.isNotEmpty) {
        subject = subject.copyWith(teacher: teacher);
        subjectByKey[rawName] = subject;
      }

      scheduleSlots.add(
        ScheduleSlot(
          id: uuid.v4(),
          subjectId: subject.id,
          day: day,
          startPeriod: startNode,
          duration: duration,
          room: room,
          activeWeeks: weeks,
          reminderMinutesBefore: defaultReminderMinutes,
          sync: sync,
        ),
      );
    }

    if (scheduleSlots.isEmpty) {
      throw const WakeupBinParseException('没有解析出任何可导入的课程安排');
    }

    if (droppedOwnTime > 0) {
      warnings.add('已跳过 $droppedOwnTime 条自定义时间(ownTime)的安排：无法映射到固定节次');
    }
    if (droppedOverflow > 0) {
      warnings.add('已跳过 $droppedOverflow 条超出时间表范围的安排（起始节次 > $maxPeriod）');
    }
    if (droppedInvalid > 0) {
      warnings.add('已跳过 $droppedInvalid 条字段缺失或周次无效的安排');
    }
    if (clampedCount > 0) {
      warnings.add('$clampedCount 条安排因超出最大节次已自动截短');
    }

    return WakeupBinImportResult(
      semester: semester,
      timeSlots: semesterTimeSlots,
      subjects: subjectByKey.values.toList(),
      slots: scheduleSlots,
      warnings: warnings,
    );
  }

  static List<dynamic> _readJsonLines(String text) {
    if (text.length > maxFileBytes) {
      throw const WakeupBinParseException('文件内容过大，最大支持 10 MB');
    }
    final values = <dynamic>[];
    final lines = const LineSplitter().convert(text);
    if (lines.length > maxLines) {
      throw const WakeupBinParseException('文件行数超过安全上限（最多 2000 行）');
    }
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final dynamic decoded;
      try {
        decoded = jsonDecode(line);
      } on FormatException catch (e) {
        throw WakeupBinParseException('第 ${i + 1} 行不是有效 JSON：${e.message}');
      }
      _ensureMaxDepth(decoded, maxJsonDepth);
      values.add(decoded);
    }
    if (values.isEmpty) {
      throw const WakeupBinParseException('文件为空或不包含任何有效 JSON 内容');
    }
    return values;
  }

  static void _ensureMaxDepth(dynamic root, int maxDepth) {
    final stack = <(dynamic, int)>[(root, 0)];
    var visited = 0;
    const maxTotalNodes = 120000;
    while (stack.isNotEmpty) {
      final (node, depth) = stack.removeLast();
      if (depth > maxDepth) {
        throw const WakeupBinParseException('文件 JSON 嵌套深度超过安全上限');
      }
      visited++;
      if (visited > maxTotalNodes) {
        throw const WakeupBinParseException('文件 JSON 对象数量超过安全上限');
      }
      if (node is List) {
        for (final item in node) {
          if (item is List || item is Map) {
            stack.add((item, depth + 1));
          }
        }
      } else if (node is Map) {
        for (final val in node.values) {
          if (val is List || val is Map) {
            stack.add((val, depth + 1));
          }
        }
      }
    }
  }

  static _ClassifiedLines _classify(List<dynamic> values) {
    final tables = <Map<String, dynamic>>[];
    var timeSlots = <Map<String, dynamic>>[];
    var courses = <Map<String, dynamic>>[];
    var items = <Map<String, dynamic>>[];

    for (final value in values) {
      if (value is List && value.isNotEmpty && value.first is Map) {
        final first = Map<String, dynamic>.from(value.first as Map);
        final keys = first.keys.toSet();
        final maps = value
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        if (keys.contains('courseName')) {
          if (maps.length > maxCoursesMeta) {
            throw const WakeupBinParseException('课程定义数量超过安全上限（最多 2000 门）');
          }
          courses = maps;
        } else if ((keys.contains('startNode') || keys.contains('day')) &&
            keys.contains('startWeek')) {
          if (maps.length > maxItems) {
            throw const WakeupBinParseException('排课记录数量超过安全上限（最多 5000 条）');
          }
          items = maps;
        } else if (keys.contains('startTime') &&
            keys.contains('endTime') &&
            keys.contains('node')) {
          if (maps.length > 200) {
            throw const WakeupBinParseException('时间段记录数量超过安全上限');
          }
          timeSlots = maps;
        } else if (keys.contains('tableName') || keys.contains('startDate')) {
          if (tables.length + maps.length > maxTables) {
            throw const WakeupBinParseException('课表配置数量超过安全上限');
          }
          tables.addAll(maps);
        }
      } else if (value is Map) {
        final map = Map<String, dynamic>.from(value);
        if (map.containsKey('tableName') || map.containsKey('startDate')) {
          tables.add(map);
        }
      }
    }
    return _ClassifiedLines(
      tables: tables,
      timeSlots: timeSlots,
      courses: courses,
      items: items,
    );
  }

  static List<_RawSlot> _extractValidTimeSlots(
    List<Map<String, dynamic>> rawSlots,
    List<Map<String, dynamic>> items,
    int defaultItemDuration,
    List<String> warnings,
  ) {
    final seenPeriods = <int>{};
    final valid = <_RawSlot>[];
    var droppedPlaceholderCount = 0;

    for (final entry in rawSlots) {
      final node = _toInt(entry['node']);
      final start = (entry['startTime']?.toString() ?? '').trim();
      final end = (entry['endTime']?.toString() ?? '').trim();
      if (node == null || node < 1 || node > maxTimeSlots) continue;
      if (!_timePattern.hasMatch(start) || !_timePattern.hasMatch(end)) {
        continue;
      }
      if (start == end || start == '00:00') {
        droppedPlaceholderCount++;
        continue;
      }
      final startMin = _minutesOf(start);
      final endMin = _minutesOf(end);
      if (startMin >= endMin) {
        droppedPlaceholderCount++;
        continue;
      }
      // WakeUp 导出文件在真实作息后会填充连续的 5 分钟短区间（如 21:25-21:30）
      if (endMin - startMin < 20) {
        droppedPlaceholderCount++;
        continue;
      }
      if (!seenPeriods.add(node)) continue;
      valid.add(_RawSlot(period: node, startTime: start, endTime: end));
    }

    valid.sort((a, b) => a.period.compareTo(b.period));

    // 只保留从第 1 节开始连续且不重叠的时间段
    final continuous = <_RawSlot>[];
    var expected = 1;
    int? prevEnd;
    for (final slot in valid) {
      if (slot.period != expected) break;
      final startMin = _minutesOf(slot.startTime);
      if (prevEnd != null && startMin < prevEnd) break;
      continuous.add(slot);
      prevEnd = _minutesOf(slot.endTime);
      expected++;
    }

    if (continuous.length != valid.length && continuous.isNotEmpty) {
      warnings.add('时间段编号不连续或存在重叠，已保留前 ${continuous.length} 个有效连续节次');
    }
    if (droppedPlaceholderCount > 0) {
      warnings.add('已自动过滤 $droppedPlaceholderCount 条导出文件中的无效/填充时间段');
    }

    if (continuous.isEmpty) {
      throw const WakeupBinParseException('文件里没有找到有效的时间段配置');
    }

    // 仅当导出文件包含明显超出实际最大结束节次的大段尾部空行（>12节）时再裁剪
    var highestEndNode = 0;
    for (final item in items) {
      if (item['ownTime'] == true) continue;
      final node = _toInt(item['startNode']);
      if (node == null) continue;
      final hasWeekType = item.containsKey('type');
      final dur = hasWeekType
          ? (_toInt(item['stepDuration']) ??
                _toInt(item['step']) ??
                defaultItemDuration)
          : (_toInt(item['stepDuration']) ?? defaultItemDuration);
      final endNode = node + (dur < 1 ? 1 : dur) - 1;
      if (endNode > highestEndNode) highestEndNode = endNode;
    }

    if (highestEndNode > 0 && continuous.length > 12) {
      final keepUntil = highestEndNode > 12 ? highestEndNode : 12;
      final trimmed = continuous.where((s) => s.period <= keepUntil).toList();
      if (trimmed.isNotEmpty && trimmed.length < continuous.length) {
        warnings.add(
          '已忽略第 ${keepUntil + 1}-${continuous.last.period} 节未使用的尾部填充时间段',
        );
        return trimmed;
      }
    }

    return continuous;
  }

  static List<int> _weeksFromType(
    int start,
    int end,
    int weekType,
    int maxWeek,
  ) {
    final safeStart = start < 1 ? 1 : start;
    final safeEnd = end > maxWeek ? maxWeek : end;
    if (safeEnd < safeStart) return const [];
    final weeks = <int>[];
    for (var w = safeStart; w <= safeEnd; w++) {
      if (weekType == 1 && w.isEven) continue;
      if (weekType == 2 && w.isOdd) continue;
      weeks.add(w);
    }
    return weeks;
  }

  static List<int> _weeksFromRange(
    int start,
    int end,
    int step,
    int maxWeek,
  ) {
    final safeStep = step < 1 ? 1 : step;
    final safeStart = start < 1 ? 1 : start;
    final safeEnd = end > maxWeek ? maxWeek : end;
    if (safeEnd < safeStart) return const [];
    final weeks = <int>[];
    for (var w = safeStart; w <= safeEnd; w += safeStep) {
      weeks.add(w);
    }
    return weeks;
  }

  static int _parseColor(dynamic raw, {int fallback = 0xFF4CAF50}) {
    if (raw is int) return raw & 0xFFFFFFFF;
    if (raw is String) {
      var text = raw.trim();
      if (text.startsWith('#')) text = text.substring(1);
      if (text.length == 6) text = 'ff$text';
      if (text.length == 8) {
        final parsed = int.tryParse(text, radix: 16);
        if (parsed != null) return parsed & 0xFFFFFFFF;
      }
    }
    return fallback;
  }

  static _ParsedDate _parseStartDate(dynamic raw) {
    if (raw is! String || raw.trim().isEmpty) {
      final today = DateTime.now();
      return _ParsedDate(normalizeSemesterStart(today), wasNormalized: true);
    }
    final text = raw.trim();
    final match = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$')
        .firstMatch(text);
    DateTime? parsed;
    if (match != null) {
      final y = int.parse(match.group(1)!);
      final m = int.parse(match.group(2)!);
      final d = int.parse(match.group(3)!);
      if (m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        parsed = DateTime(y, m, d);
        if (parsed.year != y || parsed.month != m || parsed.day != d) {
          parsed = null;
        }
      }
    } else if (RegExp(r'^\d{8}$').hasMatch(text)) {
      final y = int.parse(text.substring(0, 4));
      final m = int.parse(text.substring(4, 6));
      final d = int.parse(text.substring(6, 8));
      // IO-08：校验 8 位数字日期为真实合法公历日期（拒绝 20260231 等溢出日期）
      if (m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        final candidate = DateTime(y, m, d);
        if (candidate.year == y &&
            candidate.month == m &&
            candidate.day == d) {
          parsed = candidate;
        }
      }
    }
    if (parsed == null) {
      throw WakeupBinParseException('无法解析学期开始日期：$raw');
    }
    final monday = normalizeSemesterStart(parsed);
    return _ParsedDate(monday, wasNormalized: monday != parsed);
  }

  static int _minutesOf(String hhmm) {
    final parts = hhmm.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  static int? _toInt(dynamic value) {
    if (value is int) return value;
    if (value is num && value.isFinite && value == value.roundToDouble()) {
      return value.toInt();
    }
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static String _formatIsoDate(DateTime date) {
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '${date.year}-$m-$d';
  }

  static String _fileStem(String filePath) {
    final base = filePath.split(RegExp(r'[/\\]')).last;
    final dot = base.lastIndexOf('.');
    return dot > 0 ? base.substring(0, dot) : base;
  }
}

class _ClassifiedLines {
  const _ClassifiedLines({
    required this.tables,
    required this.timeSlots,
    required this.courses,
    required this.items,
  });

  final List<Map<String, dynamic>> tables;
  final List<Map<String, dynamic>> timeSlots;
  final List<Map<String, dynamic>> courses;
  final List<Map<String, dynamic>> items;
}

class _RawSlot {
  const _RawSlot({
    required this.period,
    required this.startTime,
    required this.endTime,
  });

  final int period;
  final String startTime;
  final String endTime;
}

class _ParsedDate {
  const _ParsedDate(this.monday, {required this.wasNormalized});

  final DateTime monday;
  final bool wasNormalized;
}
