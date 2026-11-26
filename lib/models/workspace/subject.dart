import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

/// 课程实体（以「课程」为核心聚合的枢纽）。
///
/// 一门课（如《数据结构》）只对应一条 Subject，下挂多个排课节次、DDL/考试、
/// Markdown 速记与刷题题库。
class Subject {
  Subject({
    String? id,
    required this.semesterId,
    required this.name,
    this.teacher = '',
    this.colorValue = 0xFF4CAF50,
    this.note = '',
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String semesterId;
  final String name;
  final String teacher;
  final int colorValue;
  final String note;
  final SyncMetadata sync;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'semester_id': semesterId,
      'name': name,
      'teacher': teacher,
      'color_value': colorValue,
      'note': note,
      ...sync.toColumns(),
    };
  }

  factory Subject.fromMap(Map<String, dynamic> map) {
    return Subject(
      id: map['id'] as String?,
      semesterId: map['semester_id'] as String? ?? '',
      name: map['name'] as String? ?? '',
      teacher: map['teacher'] as String? ?? '',
      colorValue: map['color_value'] as int? ?? 0xFF4CAF50,
      note: map['note'] as String? ?? '',
      sync: SyncMetadata.fromMap(map),
    );
  }

  Subject copyWith({
    String? id,
    String? semesterId,
    String? name,
    String? teacher,
    int? colorValue,
    String? note,
    SyncMetadata? sync,
  }) {
    return Subject(
      id: id ?? this.id,
      semesterId: semesterId ?? this.semesterId,
      name: name ?? this.name,
      teacher: teacher ?? this.teacher,
      colorValue: colorValue ?? this.colorValue,
      note: note ?? this.note,
      sync: sync ?? this.sync,
    );
  }
}
