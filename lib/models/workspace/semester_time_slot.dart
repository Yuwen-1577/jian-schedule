import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

/// 学期内单节上课时间段（支持不同学期独立配置作息并参与云端同步）。
class SemesterTimeSlot {
  SemesterTimeSlot({
    String? id,
    required this.semesterId,
    required this.period,
    required this.startTime,
    required this.endTime,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String semesterId;
  final int period;
  final String startTime;
  final String endTime;
  final SyncMetadata sync;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'semester_id': semesterId,
      'period': period,
      'start_time': startTime,
      'end_time': endTime,
      ...sync.toColumns(),
    };
  }

  factory SemesterTimeSlot.fromMap(Map<String, dynamic> map) {
    return SemesterTimeSlot(
      id: map['id'] as String?,
      semesterId: map['semester_id'] as String? ?? '',
      period: map['period'] as int? ?? 1,
      startTime: map['start_time'] as String? ?? '08:00',
      endTime: map['end_time'] as String? ?? '08:45',
      sync: SyncMetadata.fromMap(map),
    );
  }
}
