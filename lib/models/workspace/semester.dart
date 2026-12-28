import 'package:uuid/uuid.dart';

import '../../utils/constants.dart';
import 'sync_metadata.dart';

/// 学期实体（取代旧版 ScheduleSet，作为课程、时间表与任务归档的顶层容器）。
class Semester {
  Semester({
    String? id,
    required this.name,
    required DateTime semesterStart,
    int maxWeeks = maxWeekCount,
    this.sortOrder = 0,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       semesterStart = normalizeSemesterStart(semesterStart),
       maxWeeks = maxWeeks.clamp(1, maxAllowedSemesterWeeks).toInt(),
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String name;
  final DateTime semesterStart;
  final int maxWeeks;
  final int sortOrder;
  final SyncMetadata sync;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'semester_start': semesterStart.toIso8601String(),
      'max_weeks': maxWeeks,
      'sort_order': sortOrder,
      ...sync.toColumns(),
    };
  }

  factory Semester.fromMap(Map<String, dynamic> map) {
    final rawStart =
        map['semester_start'] as String? ??
        map['semesterStart'] as String? ??
        '';
    return Semester(
      id: map['id'] as String?,
      name: map['name'] as String? ?? '我的学期',
      semesterStart:
          DateTime.tryParse(rawStart)?.toLocal() ?? defaultSemesterStart,
      maxWeeks: (map['max_weeks'] as int?) ?? maxWeekCount,
      sortOrder: (map['sort_order'] as int?) ?? (map['sortOrder'] as int?) ?? 0,
      sync: SyncMetadata.fromMap(map),
    );
  }

  Semester copyWith({
    String? id,
    String? name,
    DateTime? semesterStart,
    int? maxWeeks,
    int? sortOrder,
    SyncMetadata? sync,
  }) {
    return Semester(
      id: id ?? this.id,
      name: name ?? this.name,
      semesterStart: semesterStart ?? this.semesterStart,
      maxWeeks: maxWeeks ?? this.maxWeeks,
      sortOrder: sortOrder ?? this.sortOrder,
      sync: sync ?? this.sync,
    );
  }
}
