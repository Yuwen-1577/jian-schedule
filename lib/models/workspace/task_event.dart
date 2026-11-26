import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

enum TaskEventKind {
  ddl('ddl'),
  exam('exam');

  const TaskEventKind(this.value);
  final String value;

  static TaskEventKind fromValue(String? value) {
    return value == 'exam' ? TaskEventKind.exam : TaskEventKind.ddl;
  }
}

/// 作业 DDL 与考试倒计时事件。
///
/// `subjectId` 可选：挂在具体课程下时展示在课程专属空间，同时汇总进「今日总览」。
class TaskEvent {
  TaskEvent({
    String? id,
    required this.semesterId,
    this.subjectId,
    this.kind = TaskEventKind.ddl,
    required this.title,
    required this.dueAt,
    this.location = '',
    this.note = '',
    this.isDone = false,
    this.reminderMinutesBefore = 60,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String semesterId;
  final String? subjectId;
  final TaskEventKind kind;
  final String title;
  final DateTime dueAt;
  final String location;
  final String note;
  final bool isDone;
  final int reminderMinutesBefore;
  final SyncMetadata sync;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'semester_id': semesterId,
      'subject_id': subjectId,
      'kind': kind.value,
      'title': title,
      'due_at': dueAt.toUtc().toIso8601String(),
      'location': location,
      'note': note,
      'is_done': isDone ? 1 : 0,
      'reminder_minutes_before': reminderMinutesBefore,
      ...sync.toColumns(),
    };
  }

  factory TaskEvent.fromMap(Map<String, dynamic> map) {
    return TaskEvent(
      id: map['id'] as String?,
      semesterId: map['semester_id'] as String? ?? '',
      subjectId: map['subject_id'] as String?,
      kind: TaskEventKind.fromValue(map['kind'] as String?),
      title: map['title'] as String? ?? '',
      dueAt:
          DateTime.tryParse(map['due_at'] as String? ?? '')?.toLocal() ??
          DateTime.now(),
      location: map['location'] as String? ?? '',
      note: map['note'] as String? ?? '',
      isDone: (map['is_done'] as int? ?? 0) != 0,
      reminderMinutesBefore: map['reminder_minutes_before'] as int? ?? 60,
      sync: SyncMetadata.fromMap(map),
    );
  }

  TaskEvent copyWith({
    String? id,
    String? semesterId,
    String? subjectId,
    bool clearSubject = false,
    TaskEventKind? kind,
    String? title,
    DateTime? dueAt,
    String? location,
    String? note,
    bool? isDone,
    int? reminderMinutesBefore,
    SyncMetadata? sync,
  }) {
    return TaskEvent(
      id: id ?? this.id,
      semesterId: semesterId ?? this.semesterId,
      subjectId: clearSubject ? null : (subjectId ?? this.subjectId),
      kind: kind ?? this.kind,
      title: title ?? this.title,
      dueAt: dueAt ?? this.dueAt,
      location: location ?? this.location,
      note: note ?? this.note,
      isDone: isDone ?? this.isDone,
      reminderMinutesBefore:
          reminderMinutesBefore ?? this.reminderMinutesBefore,
      sync: sync ?? this.sync,
    );
  }
}
