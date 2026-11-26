import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

/// 排课节次（多对一归属于某个 [Subject]）。
class ScheduleSlot {
  ScheduleSlot({
    String? id,
    required this.subjectId,
    required this.day,
    required this.startPeriod,
    this.duration = 2,
    this.room = '',
    List<int> activeWeeks = const [],
    this.reminderMinutesBefore = 15,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       activeWeeks = List<int>.unmodifiable(
         (activeWeeks.toSet().toList()..sort()),
       ),
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String subjectId;
  final int day; // 1=周一 ... 7=周日
  final int startPeriod;
  final int duration;
  final String room;
  final List<int> activeWeeks;
  final int reminderMinutesBefore;
  final SyncMetadata sync;

  int get endPeriod => startPeriod + duration - 1;

  bool isActiveInWeek(int week) => activeWeeks.contains(week);

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'subject_id': subjectId,
      'day': day,
      'start_period': startPeriod,
      'duration': duration,
      'room': room,
      'active_weeks': jsonEncode(activeWeeks),
      'reminder_minutes_before': reminderMinutesBefore,
      ...sync.toColumns(),
    };
  }

  factory ScheduleSlot.fromMap(Map<String, dynamic> map) {
    return ScheduleSlot(
      id: map['id'] as String?,
      subjectId: map['subject_id'] as String? ?? '',
      day: map['day'] as int? ?? 1,
      startPeriod: map['start_period'] as int? ?? 1,
      duration: map['duration'] as int? ?? 2,
      room: map['room'] as String? ?? '',
      activeWeeks: _parseWeeks(map['active_weeks']),
      reminderMinutesBefore: map['reminder_minutes_before'] as int? ?? 15,
      sync: SyncMetadata.fromMap(map),
    );
  }

  ScheduleSlot copyWith({
    String? id,
    String? subjectId,
    int? day,
    int? startPeriod,
    int? duration,
    String? room,
    List<int>? activeWeeks,
    int? reminderMinutesBefore,
    SyncMetadata? sync,
  }) {
    return ScheduleSlot(
      id: id ?? this.id,
      subjectId: subjectId ?? this.subjectId,
      day: day ?? this.day,
      startPeriod: startPeriod ?? this.startPeriod,
      duration: duration ?? this.duration,
      room: room ?? this.room,
      activeWeeks: activeWeeks ?? this.activeWeeks,
      reminderMinutesBefore:
          reminderMinutesBefore ?? this.reminderMinutesBefore,
      sync: sync ?? this.sync,
    );
  }

  static List<int> _parseWeeks(dynamic raw) {
    if (raw == null) return const [];
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is List) {
        return decoded
            .whereType<num>()
            .map((e) => e.toInt())
            .where((w) => w > 0)
            .toSet()
            .toList()
          ..sort();
      }
    } catch (_) {}
    return const [];
  }
}
