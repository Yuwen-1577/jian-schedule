import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../services/document_extract_service.dart';
import 'ai_action_plan.dart';

/// AI 规划消息的本地入库提交状态。
enum AiChatCommitStatus {
  none('none'),
  pending('pending'),
  committed('committed'),
  undone('undone');

  const AiChatCommitStatus(this.value);
  final String value;

  static AiChatCommitStatus fromValue(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    for (final item in values) {
      if (item.value == normalized) return item;
    }
    return AiChatCommitStatus.none;
  }
}

/// AI 对话消息模式：普通自由问答 vs 跨模块结构化规划。
enum AiChatMessageMode {
  chat('chat'),
  plan('plan');

  const AiChatMessageMode(this.value);
  final String value;

  static AiChatMessageMode fromValue(String? raw) {
    return (raw ?? '').trim().toLowerCase() == 'plan'
        ? AiChatMessageMode.plan
        : AiChatMessageMode.chat;
  }
}

/// 历史会话侧栏的时间分组枚举。
enum AiChatTimeGroup {
  pinned('置顶'),
  today('今天'),
  last7Days('近 7 天'),
  last30Days('近 30 天'),
  older('更早');

  const AiChatTimeGroup(this.label);
  final String label;
}

/// 持久化到 SQLite 的轻量化附件元数据（不落盘大体积图片字节或全文）。
class AiChatAttachmentMeta {
  const AiChatAttachmentMeta({
    required this.id,
    required this.name,
    required this.kind,
    this.mimeType = 'text/plain',
    this.sizeBytes = 0,
    this.pageCount = 0,
    this.wasTruncated = false,
    this.truncationNote,
    this.warningMessage,
    this.errorMessage,
  });

  final String id;
  final String name;
  final AiAttachmentKind kind;
  final String mimeType;
  final int sizeBytes;
  final int pageCount;
  final bool wasTruncated;
  final String? truncationNote;
  final String? warningMessage;
  final String? errorMessage;

  factory AiChatAttachmentMeta.fromAttachment(AiAttachment attachment) {
    return AiChatAttachmentMeta(
      id: attachment.id,
      name: attachment.name,
      kind: attachment.kind,
      mimeType: attachment.mimeType,
      sizeBytes: attachment.sizeBytes,
      pageCount: attachment.pageCount,
      wasTruncated: attachment.wasTruncated,
      truncationNote: attachment.truncationNote,
      warningMessage: attachment.warningMessage,
      errorMessage: attachment.errorMessage,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
    'pageCount': pageCount,
    'wasTruncated': wasTruncated,
    'truncationNote': truncationNote,
    'warningMessage': warningMessage,
    'errorMessage': errorMessage,
  };

  factory AiChatAttachmentMeta.fromJson(Map<String, dynamic> json) {
    final kindRaw = (json['kind'] ?? '').toString();
    final kind = AiAttachmentKind.values.firstWhere(
      (k) => k.name == kindRaw,
      orElse: () => AiAttachmentKind.document,
    );
    return AiChatAttachmentMeta(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      kind: kind,
      mimeType: (json['mimeType'] ?? 'text/plain').toString(),
      sizeBytes: _asInt(json['sizeBytes'], 0),
      pageCount: _asInt(json['pageCount'], 0),
      wasTruncated: json['wasTruncated'] == true,
      truncationNote: json['truncationNote'] as String?,
      warningMessage: json['warningMessage'] as String?,
      errorMessage: json['errorMessage'] as String?,
    );
  }
}

/// 本地 AI 会话线程（仅存本机 SQLite，不进云端同步队列）。
class AiChatConversation {
  AiChatConversation({
    String? id,
    required this.title,
    this.semesterId,
    this.isPinned = false,
    this.lastMessagePreview = '',
    this.messageCount = 0,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       createdAt = (createdAt ?? DateTime.now()).toUtc(),
       updatedAt = (updatedAt ?? createdAt ?? DateTime.now()).toUtc();

  final String id;
  final String title;
  final String? semesterId;
  final bool isPinned;
  final String lastMessagePreview;
  final int messageCount;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, dynamic> toMap() => {
    'id': id,
    'title': title,
    'semester_id': semesterId,
    'is_pinned': isPinned ? 1 : 0,
    'last_message_preview': lastMessagePreview,
    'message_count': messageCount,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };

  factory AiChatConversation.fromMap(Map<String, dynamic> map) {
    final now = DateTime.now().toUtc();
    final created =
        DateTime.tryParse((map['created_at'] ?? '').toString())?.toUtc() ?? now;
    final updated =
        DateTime.tryParse((map['updated_at'] ?? '').toString())?.toUtc() ??
        created;
    return AiChatConversation(
      id: map['id'] as String?,
      title: (map['title'] ?? '新对话').toString(),
      semesterId: map['semester_id'] as String?,
      isPinned: _asInt(map['is_pinned'], 0) != 0,
      lastMessagePreview: (map['last_message_preview'] ?? '').toString(),
      messageCount: _asInt(map['message_count'], 0),
      createdAt: created,
      updatedAt: updated,
    );
  }

  AiChatConversation copyWith({
    String? id,
    String? title,
    String? semesterId,
    bool clearSemesterId = false,
    bool? isPinned,
    String? lastMessagePreview,
    int? messageCount,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return AiChatConversation(
      id: id ?? this.id,
      title: title ?? this.title,
      semesterId: clearSemesterId ? null : (semesterId ?? this.semesterId),
      isPinned: isPinned ?? this.isPinned,
      lastMessagePreview: lastMessagePreview ?? this.lastMessagePreview,
      messageCount: messageCount ?? this.messageCount,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// 本地 AI 会话消息（支持纯对话、思维链展示、附件元数据与结构化 `AiActionPlan` 卡片）。
class AiChatMessage {
  AiChatMessage({
    String? id,
    required this.conversationId,
    required this.role,
    this.mode = AiChatMessageMode.chat,
    this.content = '',
    this.reasoningContent = '',
    List<AiChatAttachmentMeta> attachments = const [],
    this.plan,
    this.commitStatus = AiChatCommitStatus.none,
    this.workflowKind,
    this.errorMessage,
    this.errorDetail,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) : id = (id == null || id.isEmpty) ? const Uuid().v4() : id,
       attachments = List<AiChatAttachmentMeta>.unmodifiable(attachments),
       createdAt = (createdAt ?? DateTime.now()).toUtc(),
       updatedAt = (updatedAt ?? createdAt ?? DateTime.now()).toUtc();

  final String id;
  final String conversationId;

  /// `'user'` | `'assistant'` | `'system'`
  final String role;
  final AiChatMessageMode mode;
  final String content;
  final String reasoningContent;
  final List<AiChatAttachmentMeta> attachments;
  final AiActionPlan? plan;
  final AiChatCommitStatus commitStatus;
  final AiWorkflowKind? workflowKind;
  final String? errorMessage;
  final String? errorDetail;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isUser => role == 'user';
  bool get isAssistant => role == 'assistant';
  bool get hasError => errorMessage != null && errorMessage!.trim().isNotEmpty;
  bool get hasAttachments => attachments.isNotEmpty;

  Map<String, dynamic> toMap() => {
    'id': id,
    'conversation_id': conversationId,
    'role': role,
    'mode': mode.value,
    'content': content,
    'reasoning_content': reasoningContent,
    'attachments_json': jsonEncode(
      attachments.map((a) => a.toJson()).toList(),
    ),
    'plan_json': plan != null ? jsonEncode(plan!.toJson()) : null,
    'commit_status': commitStatus.value,
    'workflow_kind': workflowKind?.value,
    'error_message': errorMessage,
    'error_detail': errorDetail,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };

  factory AiChatMessage.fromMap(Map<String, dynamic> map) {
    final now = DateTime.now().toUtc();
    final created =
        DateTime.tryParse((map['created_at'] ?? '').toString())?.toUtc() ?? now;
    final updated =
        DateTime.tryParse((map['updated_at'] ?? '').toString())?.toUtc() ??
        created;

    final attachments = <AiChatAttachmentMeta>[];
    final attRaw = map['attachments_json'];
    if (attRaw is String && attRaw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(attRaw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              attachments.add(
                AiChatAttachmentMeta.fromJson(Map<String, dynamic>.from(item)),
              );
            }
          }
        }
      } catch (_) {}
    }

    AiActionPlan? plan;
    final planRaw = map['plan_json'];
    if (planRaw is String && planRaw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(planRaw);
        if (decoded is Map) {
          plan = AiActionPlan.fromJson(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {}
    }

    final wfRaw = map['workflow_kind'] as String?;
    return AiChatMessage(
      id: map['id'] as String?,
      conversationId: (map['conversation_id'] ?? '').toString(),
      role: (map['role'] ?? 'user').toString(),
      mode: AiChatMessageMode.fromValue(map['mode'] as String?),
      content: (map['content'] ?? '').toString(),
      reasoningContent: (map['reasoning_content'] ?? '').toString(),
      attachments: attachments,
      plan: plan,
      commitStatus: AiChatCommitStatus.fromValue(
        map['commit_status'] as String?,
      ),
      workflowKind: (wfRaw != null && wfRaw.trim().isNotEmpty)
          ? AiWorkflowKind.fromValue(wfRaw)
          : null,
      errorMessage: map['error_message'] as String?,
      errorDetail: map['error_detail'] as String?,
      createdAt: created,
      updatedAt: updated,
    );
  }

  AiChatMessage copyWith({
    String? id,
    String? conversationId,
    String? role,
    AiChatMessageMode? mode,
    String? content,
    String? reasoningContent,
    List<AiChatAttachmentMeta>? attachments,
    AiActionPlan? plan,
    bool clearPlan = false,
    AiChatCommitStatus? commitStatus,
    AiWorkflowKind? workflowKind,
    bool clearWorkflowKind = false,
    String? errorMessage,
    bool clearErrorMessage = false,
    String? errorDetail,
    bool clearErrorDetail = false,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return AiChatMessage(
      id: id ?? this.id,
      conversationId: conversationId ?? this.conversationId,
      role: role ?? this.role,
      mode: mode ?? this.mode,
      content: content ?? this.content,
      reasoningContent: reasoningContent ?? this.reasoningContent,
      attachments: attachments ?? this.attachments,
      plan: clearPlan ? null : (plan ?? this.plan),
      commitStatus: commitStatus ?? this.commitStatus,
      workflowKind: clearWorkflowKind
          ? null
          : (workflowKind ?? this.workflowKind),
      errorMessage: clearErrorMessage
          ? null
          : (errorMessage ?? this.errorMessage),
      errorDetail: clearErrorDetail ? null : (errorDetail ?? this.errorDetail),
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// 按置顶与本地自然日历时间段分组会话（置顶 / 今天 / 近 7 天 / 近 30 天 / 更早），组内按 `updatedAt` 降序。
Map<AiChatTimeGroup, List<AiChatConversation>> groupConversationsByTime(
  List<AiChatConversation> conversations, {
  DateTime? now,
}) {
  final localNow = (now ?? DateTime.now()).toLocal();
  final todayStart = DateTime(localNow.year, localNow.month, localNow.day);

  final buckets = <AiChatTimeGroup, List<AiChatConversation>>{
    for (final g in AiChatTimeGroup.values) g: <AiChatConversation>[],
  };

  for (final conv in conversations) {
    if (conv.isPinned) {
      buckets[AiChatTimeGroup.pinned]!.add(conv);
      continue;
    }
    final localUpdated = conv.updatedAt.toLocal();
    final updatedDay = DateTime(
      localUpdated.year,
      localUpdated.month,
      localUpdated.day,
    );
    final dayDiff = todayStart.difference(updatedDay).inDays;
    if (dayDiff <= 0) {
      buckets[AiChatTimeGroup.today]!.add(conv);
    } else if (dayDiff < 7) {
      buckets[AiChatTimeGroup.last7Days]!.add(conv);
    } else if (dayDiff < 30) {
      buckets[AiChatTimeGroup.last30Days]!.add(conv);
    } else {
      buckets[AiChatTimeGroup.older]!.add(conv);
    }
  }

  final result = <AiChatTimeGroup, List<AiChatConversation>>{};
  for (final group in AiChatTimeGroup.values) {
    final list = buckets[group]!;
    if (list.isEmpty) continue;
    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    result[group] = List<AiChatConversation>.unmodifiable(list);
  }
  return result;
}

int _asInt(dynamic value, int fallback) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}
