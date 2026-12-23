import 'package:flutter/foundation.dart';

class TimeUtils {
  static int parseMinutes(String time) {
    try {
      final match = RegExp(r'^([01]\d|2[0-3]):([0-5]\d)$').firstMatch(time);
      if (match == null) throw const FormatException('时间格式无效');
      return int.parse(match.group(1)!) * 60 + int.parse(match.group(2)!);
    } catch (e) {
      debugPrint('Failed to parse time "$time": $e');
      return 0;
    }
  }
}

/// 按自然日历日格式化 DDL / 考试倒计时，避免次日 23:59 被向上取整误报为「剩 2 天」。
String formatTaskCountdown(
  DateTime dueAt, {
  DateTime? now,
  bool isDone = false,
}) {
  if (isDone) return '已完成';
  final current = now ?? DateTime.now();
  final diff = dueAt.difference(current);
  final todayDate = DateTime(current.year, current.month, current.day);
  final dueDate = DateTime(dueAt.year, dueAt.month, dueAt.day);
  final calendarDays = dueDate.difference(todayDate).inDays;

  if (diff.isNegative) {
    if (calendarDays >= -1) return '已逾期';
    return '逾期 ${-calendarDays} 天';
  }

  final hhmm =
      '${dueAt.hour.toString().padLeft(2, '0')}:${dueAt.minute.toString().padLeft(2, '0')}';
  if (calendarDays <= 0) {
    if (diff.inMinutes < 60) return '1 小时内';
    if (diff.inHours <= 6) return '${diff.inHours} 小时后';
    return '今天 $hhmm';
  }
  if (calendarDays == 1) {
    return '明天 $hhmm';
  }
  return '剩 $calendarDays 天';
}

/// 剥离常见 Markdown 标记，为速记列表卡片生成干净的纯文本摘要。
String stripMarkdownPreview(String markdown) {
  if (markdown.trim().isEmpty) return '';
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  final cleaned = <String>[];
  for (final rawLine in lines) {
    var line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('```') || line.startsWith('~~~')) continue;
    // 跳过 Markdown 表格分隔线与水平分割线
    if (RegExp(r'^\|?[\s:-]+\|[\s|:-]*$').hasMatch(line)) continue;
    if (RegExp(r'^[-*_]{3,}$').hasMatch(line)) continue;

    // 剥离行首标题、引用、任务复选框和列表符号
    line = line.replaceFirst(RegExp(r'^#{1,6}\s+'), '');
    line = line.replaceFirst(RegExp(r'^>\s?'), '');
    line = line.replaceFirst(RegExp(r'^[-*+]\s+\[[ xX]\]\s+'), '');
    line = line.replaceFirst(RegExp(r'^[-*+]\s+'), '');
    line = line.replaceFirst(RegExp(r'^\d+\.\s+'), '');

    // 剥离图片/链接、强调、删除线与行内代码标记
    line = line.replaceAllMapped(
      RegExp(r'!\[([^\]]*)\]\([^)]*\)'),
      (m) => m.group(1) ?? '',
    );
    line = line.replaceAllMapped(
      RegExp(r'\[([^\]]+)\]\([^)]*\)'),
      (m) => m.group(1) ?? '',
    );
    line = line.replaceAllMapped(
      RegExp(r'`([^`]+)`'),
      (m) => m.group(1) ?? '',
    );
    line = line.replaceAll(RegExp(r'\*\*|__|~~'), '');
    line = line.replaceAllMapped(
      RegExp(r'(?<!\*)\*([^*\n]+)\*(?!\*)'),
      (m) => m.group(1) ?? '',
    );

    // 表格单元格竖线转轻量分隔符
    if (line.contains('|')) {
      line = line
          .split('|')
          .map((cell) => cell.trim())
          .where((cell) => cell.isNotEmpty)
          .join(' · ');
    }

    line = line.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isNotEmpty) cleaned.add(line);
  }
  return cleaned.join(' ');
}
