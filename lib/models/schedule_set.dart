import 'package:uuid/uuid.dart';
import '../utils/constants.dart';

class ScheduleSet {
  final String id;
  String name;
  DateTime semesterStart;
  int sortOrder;
  final int maxWeeks;

  ScheduleSet({
    String? id,
    required this.name,
    required this.semesterStart,
    this.sortOrder = 0,
    int maxWeeks = maxWeekCount,
  }) : id = id ?? const Uuid().v4(),
       maxWeeks = maxWeeks.clamp(1, maxAllowedSemesterWeeks).toInt();

  ScheduleSet copyWith({
    String? id,
    String? name,
    DateTime? semesterStart,
    int? sortOrder,
    int? maxWeeks,
  }) {
    return ScheduleSet(
      id: id ?? this.id,
      name: name ?? this.name,
      semesterStart: semesterStart ?? this.semesterStart,
      sortOrder: sortOrder ?? this.sortOrder,
      maxWeeks: maxWeeks ?? this.maxWeeks,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'semesterStart': semesterStart.toIso8601String(),
      'sortOrder': sortOrder,
      'maxWeeks': maxWeeks,
    };
  }

  Map<String, dynamic> toJson() => toMap();

  factory ScheduleSet.fromMap(Map<String, dynamic> map) {
    final rawMaxWeeks = map['maxWeeks'] ?? map['max_weeks'];
    final parsedMaxWeeks = rawMaxWeeks is int
        ? rawMaxWeeks
        : (rawMaxWeeks is num ? rawMaxWeeks.toInt() : maxWeekCount);
    return ScheduleSet(
      id: map['id'] as String? ?? '',
      name: map['name'] as String? ?? '',
      semesterStart:
          DateTime.tryParse(
            (map['semesterStart'] ?? map['semester_start']) as String? ?? '',
          )?.toLocal() ??
          defaultSemesterStart,
      sortOrder: (map['sortOrder'] ?? map['sort_order']) as int? ?? 0,
      maxWeeks: parsedMaxWeeks,
    );
  }

  factory ScheduleSet.fromJson(Map<String, dynamic> json) =>
      ScheduleSet.fromMap(json);
}
