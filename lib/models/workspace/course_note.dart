import 'package:uuid/uuid.dart';

import 'sync_metadata.dart';

/// 轻量课程 Markdown 速记与外部复习提纲归档。
class CourseNote {
  CourseNote({
    String? id,
    required this.subjectId,
    required this.title,
    this.markdown = '',
    this.isPinned = false,
    SyncMetadata? sync,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       sync = sync ?? SyncMetadata.now();

  final String id;
  final String subjectId;
  final String title;
  final String markdown;
  final bool isPinned;
  final SyncMetadata sync;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'subject_id': subjectId,
      'title': title,
      'markdown': markdown,
      'is_pinned': isPinned ? 1 : 0,
      ...sync.toColumns(),
    };
  }

  factory CourseNote.fromMap(Map<String, dynamic> map) {
    return CourseNote(
      id: map['id'] as String?,
      subjectId: map['subject_id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      markdown: map['markdown'] as String? ?? '',
      isPinned: (map['is_pinned'] as int? ?? 0) != 0,
      sync: SyncMetadata.fromMap(map),
    );
  }

  CourseNote copyWith({
    String? id,
    String? subjectId,
    String? title,
    String? markdown,
    bool? isPinned,
    SyncMetadata? sync,
  }) {
    return CourseNote(
      id: id ?? this.id,
      subjectId: subjectId ?? this.subjectId,
      title: title ?? this.title,
      markdown: markdown ?? this.markdown,
      isPinned: isPinned ?? this.isPinned,
      sync: sync ?? this.sync,
    );
  }
}
