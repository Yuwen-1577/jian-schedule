import 'package:flutter/foundation.dart';

import '../models/workspace/sync_metadata.dart';

/// 已登录的云端账号会话。
class AuthSession {
  const AuthSession({
    required this.userId,
    required this.email,
    required this.accessToken,
    this.refreshToken,
    this.expiresAt,
  });

  final String userId;
  final String email;
  final String accessToken;
  final String? refreshToken;
  final DateTime? expiresAt;

  bool get isExpired =>
      expiresAt != null && DateTime.now().toUtc().isAfter(expiresAt!);
}

/// 账号认证契约（可对接 Supabase Auth 或自建服务器 JWT 认证）。
abstract class AuthGateway {
  AuthSession? get currentSession;

  Future<AuthSession> signInWithPassword({
    required String email,
    required String password,
  });

  Future<AuthSession> signUpWithPassword({
    required String email,
    required String password,
  });

  Future<void> signOut();
}

/// 单表增量拉取键集游标（按 `(updated_at, id)` 稳定翻页，避免同毫秒记录被 `gt` 遗漏或跨表游标跳行）。
@immutable
class TableSyncCursor {
  const TableSyncCursor({
    required this.updatedAtIso,
    this.lastId = '',
  });

  final String updatedAtIso;
  final String lastId;

  Map<String, dynamic> toJson() => {
    'updatedAtIso': updatedAtIso,
    'lastId': lastId,
  };

  factory TableSyncCursor.fromJson(Map<String, dynamic> json) {
    return TableSyncCursor(
      updatedAtIso: (json['updatedAtIso'] ?? '').toString(),
      lastId: (json['lastId'] ?? '').toString(),
    );
  }
}

/// 单行条件推送 ACK（用于按 `id + expectedLocalUpdatedAt` 防吞掉并发编辑，并回写服务端权威时间戳）。
@immutable
class SyncRowAck {
  const SyncRowAck({
    required this.id,
    required this.expectedLocalUpdatedAt,
    this.serverUpdatedAt,
    this.conflictStale = false,
  });

  final String id;
  final String expectedLocalUpdatedAt;
  final String? serverUpdatedAt;
  final bool conflictStale;
}

/// 批量推送结果（按表分组返回已应用 ACK 与因远端较新而拒写的冲突行 ID）。
class RemoteSyncPushResult {
  const RemoteSyncPushResult({
    required this.acksByTable,
    this.conflictIdsByTable = const {},
  });

  final Map<String, List<SyncRowAck>> acksByTable;
  final Map<String, List<String>> conflictIdsByTable;

  int get appliedCount => acksByTable.values.fold<int>(
    0,
    (sum, rows) => sum + rows.where((r) => !r.conflictStale).length,
  );

  bool get hasConflicts =>
      conflictIdsByTable.values.any((ids) => ids.isNotEmpty) ||
      acksByTable.values.any((rows) => rows.any((r) => r.conflictStale));
}

/// 同步冲突记录：服务端因远端版本更晚拒写 (`conflict_stale`) 时，保留被覆盖前的本机行快照供用户人工恢复。
@immutable
class SyncConflictRecord {
  SyncConflictRecord({
    required this.table,
    required this.recordId,
    required this.displayTitle,
    required this.detectedAt,
    required Map<String, dynamic> localSnapshot,
    this.localSummary = '',
    this.serverUpdatedAt,
  }) : localSnapshot = Map<String, dynamic>.unmodifiable(
         Map<String, dynamic>.from(localSnapshot),
       );

  final String table;
  final String recordId;
  final String displayTitle;
  final String localSummary;
  final String? serverUpdatedAt;
  final DateTime detectedAt;
  final Map<String, dynamic> localSnapshot;

  String get key => '$table::$recordId';

  String get tableLabel => tableDisplayName(table);

  bool get wasLocalDelete =>
      (localSnapshot['deleted_at']?.toString().trim().isNotEmpty ?? false);

  static String tableDisplayName(String table) => switch (table) {
    'semesters' => '学期',
    'semester_time_slots' => '作息时间',
    'subjects' => '课程',
    'schedule_slots' => '排课节次',
    'task_events' => 'DDL / 考试',
    'course_notes' => '课程笔记',
    'quiz_questions' => '题库题目',
    'quiz_attempts' => '刷题记录',
    _ => table,
  };
}

/// 云端增量同步传输结果。
class RemoteSyncPullResult {
  const RemoteSyncPullResult({
    required this.tables,
    this.serverCursor,
    this.tableCursors = const {},
  });

  /// 按 `WorkspaceDatabaseSchema.syncableTables` 表名分组的服务端行记录。
  final Map<String, List<Map<String, dynamic>>> tables;

  /// 兼容旧调用方的全局最新服务端时间游标（仅来自服务端返回行，不再伪造本机时间）。
  final DateTime? serverCursor;

  /// 各表独立的 `(updated_at, id)` 键集游标。
  final Map<String, TableSyncCursor> tableCursors;
}

/// 双向增量同步网关契约（Local-First 本地 SQLite <-> 远端服务器/Supabase）。
abstract class RemoteSyncGateway {
  /// 将本地脏变更按父→子外键顺序条件推送至远端，返回已确认落库的各表行 ACK 与冲突列表。
  Future<RemoteSyncPushResult> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  });

  /// 按 `(updated_at, id)` 键集分页拉取远端全部增量变更（含软删除墓碑）。
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
    Map<String, TableSyncCursor>? tableCursors,
  });
}

/// AI 请求模式：支持服务端托管免费配额（DeepSeek Key 保存在服务端，不进客户端）或用户自带 Key。
enum AiRouteMode { serverManaged, customApiKey }

/// 多图视觉输入载体。
class AiImagePayload {
  const AiImagePayload({
    required this.bytes,
    this.mimeType = 'image/jpeg',
    this.label = '',
  });

  final List<int> bytes;
  final String mimeType;
  final String label;
}

/// AI 请求主动取消令牌（中止在途 HTTP/SSE 连接）。
class AiCancelToken {
  bool _cancelled = false;
  final List<VoidCallback> _listeners = [];

  bool get isCancelled => _cancelled;

  void addCancelListener(VoidCallback listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeCancelListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final copy = List<VoidCallback>.from(_listeners);
    _listeners.clear();
    for (final fn in copy) {
      try {
        fn();
      } catch (_) {}
    }
  }
}

/// 请求被用户主动取消时抛出的受控异常。
class AiCancelledException implements Exception {
  const AiCancelledException([this.message = '已取消本次 AI 任务']);

  final String message;

  @override
  String toString() => message;
}

/// 官方托管 AI 每日配额状态（由 `ai-proxy` 响应透传）。
@immutable
class AiQuotaInfo {
  const AiQuotaInfo({
    required this.dailyQuota,
    required this.remainingQuota,
    required this.updatedAt,
  });

  final int dailyQuota;
  final int remainingQuota;
  final DateTime updatedAt;
}

/// 全局共享的最新配额通知器，供设置页与全局 AI 工作台实时展示剩余免费次数。
class AiQuotaStore {
  AiQuotaStore._();

  static final AiQuotaStore instance = AiQuotaStore._();

  final ValueNotifier<AiQuotaInfo?> quota = ValueNotifier<AiQuotaInfo?>(null);

  void update({required int dailyQuota, required int remainingQuota}) {
    quota.value = AiQuotaInfo(
      dailyQuota: dailyQuota,
      remainingQuota: remainingQuota.clamp(0, dailyQuota),
      updatedAt: DateTime.now(),
    );
  }

  void clear() {
    quota.value = null;
  }
}

/// 期望的 AI 输出格式。
enum AiResponseFormat { text, jsonObject }

/// 多轮对话历史消息载体。
@immutable
class AiChatTurn {
  const AiChatTurn({
    required this.role, // 'user' | 'assistant' | 'system'
    required this.content,
    this.images = const [],
  });

  final String role;
  final String content;
  final List<AiImagePayload> images;
}

/// 富 AI 网关完成结果（包含正文、可选思维链与终止原因）。
@immutable
class AiCompletionResult {
  const AiCompletionResult({
    required this.content,
    this.reasoningContent = '',
    this.finishReason,
  });

  final String content;
  final String reasoningContent;
  final String? finishReason;
}

/// AI 网关调用异常（包含用户可读提示、可选 HTTP 状态码与技术诊断摘要）。
class AiGatewayException implements Exception {
  const AiGatewayException(
    this.message, {
    this.statusCode,
    this.technicalDetail,
  });

  final String message;
  final int? statusCode;
  final String? technicalDetail;

  @override
  String toString() => message;
}

/// 统一 AI 网关契约（同时服务：课表识图、课程 Markdown 提纲生成题库、全局文档编排与复习辅助）。
abstract class AiGateway {
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  });
}

/// 扩展 AI 网关契约：支持多轮对话历史、`response_format`、`max_tokens`、`finish_reason` 与独立思维链流回调。
abstract class RichAiGateway implements AiGateway {
  Future<AiCompletionResult> completeRich({
    required String systemPrompt,
    required String userPrompt,
    List<AiChatTurn> history = const [],
    List<AiImagePayload> images = const [],
    AiResponseFormat responseFormat = AiResponseFormat.text,
    int? maxTokens,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  });
}
