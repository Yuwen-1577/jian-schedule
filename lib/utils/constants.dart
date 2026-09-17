import 'package:flutter/material.dart';

// FNV-1a 哈希，将 UUID 字符串转为稳定的 32 位正整数
int stableId(String uuid) {
  int hash = 0x811c9dc5; // FNV offset basis
  for (int i = 0; i < uuid.length; i++) {
    hash ^= uuid.codeUnitAt(i);
    hash = (hash * 0x01000193) & 0xFFFFFFFF; // FNV prime, 32-bit
  }
  return hash & 0x7FFFFFFF; // 确保正数
}

// 周几名称
const List<String> weekdayNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
const List<String> weekdayShortNames = ['一', '二', '三', '四', '五', '六', '日'];

// 预设课程颜色 (莫兰迪/柔和色系，适合玻璃拟物化)
const List<int> presetColors = [
  0xFFBDB2B0, // 奶茶/暖灰
  0xFFC8D6D1, // 柔和灰绿
  0xFFDCD2C6, // 拿铁色
  0xFFBAC0CA, // 灰蓝
  0xFFD5C4C4, // 藕荷色/浅玫瑰
  0xFFC1D4C7, // 浅薄荷
  0xFFC4B8C1, // 灰紫
  0xFFE5DED5, // 浅米色
  0xFFB9C2B7, // 莫兰迪绿
  0xFFCCC6C0, // 暖沙色
  0xFFC8CAD0, // 烟灰蓝
  0xFFD4CCB8, // 柔和卡其
];

// 颜色转 Color
Color intToColor(int value) => Color(value);

// 获取颜色亮度，用于决定文字颜色
bool isDarkColor(int colorValue) {
  final color = Color(colorValue);
  final luminance = color.computeLuminance();
  return luminance < 0.5;
}

/// 将任意日期归一化为其所在教学周的周一（00:00）。
///
/// 课表的星期字段固定使用周一到周日，因此学期边界也必须使用同一规则，
/// 否则选择周中日期会让整学期的周次整体错位。
DateTime normalizeSemesterStart(DateTime date) {
  final dateOnly = DateTime(date.year, date.month, date.day);
  return dateOnly.subtract(Duration(days: dateOnly.weekday - DateTime.monday));
}

// 学期开始日期 (动态计算：取最近的周一作为默认值)
DateTime get defaultSemesterStart {
  return normalizeSemesterStart(DateTime.now());
}

// 计算指定日期对应的教学周。
// 统一截断为日期，避免学期起始时间的时分秒导致边界偏差。
int? calculateTeachingWeekOrNull(DateTime semesterStart, DateTime date) {
  final startDate = normalizeSemesterStart(semesterStart);
  final targetDate = DateTime(date.year, date.month, date.day);
  final diffDays = targetDate.difference(startDate).inDays;
  if (diffDays < 0) return null;

  final week = diffDays ~/ 7 + 1;
  return week <= maxWeekCount ? week : null;
}

// 兼容需要始终落在可浏览范围内的场景。
int calculateTeachingWeek(DateTime semesterStart, DateTime date) {
  final teachingWeek = calculateTeachingWeekOrNull(semesterStart, date);
  if (teachingWeek != null) return teachingWeek;

  final startDate = normalizeSemesterStart(semesterStart);
  final targetDate = DateTime(date.year, date.month, date.day);
  return targetDate.isBefore(startDate) ? 1 : maxWeekCount;
}

// 计算当前教学周
int calculateCurrentWeek(DateTime semesterStart) {
  return calculateTeachingWeek(semesterStart, DateTime.now());
}

// 当前日期不在学期范围内时返回 null，避免把假期误报为第 1/25 周。
int? calculateCurrentTeachingWeek(DateTime semesterStart) {
  return calculateTeachingWeekOrNull(semesterStart, DateTime.now());
}

// 默认课表集 ID
const String defaultSetId = 'default';

// 推荐主题色（Material 3 种子色）
const List<Color> seedColors = [
  Color(0xFF2196F3), // 蓝色
  Color(0xFF3F51B5), // 靛蓝
  Color(0xFF673AB7), // 深紫
  Color(0xFF9C27B0), // 紫色
  Color(0xFFE91E63), // 粉色
  Color(0xFFF44336), // 红色
  Color(0xFFFF9800), // 橙色
  Color(0xFF4CAF50), // 绿色
  Color(0xFF009688), // 青色
  Color(0xFF607D8B), // 蓝灰
];

// 最大周数
const int maxWeekCount = 25;
