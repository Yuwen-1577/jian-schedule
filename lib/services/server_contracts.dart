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

/// 云端增量同步传输结果。
class RemoteSyncPullResult {
  const RemoteSyncPullResult({
    required this.tables,
    required this.serverCursor,
  });

  /// 按 `WorkspaceDatabaseSchema.syncableTables` 表名分组的服务端行记录。
  final Map<String, List<Map<String, dynamic>>> tables;

  /// 本次拉取对应的服务端最新时间游标（ISO-8601 UTC），供下次增量拉取使用。
  final DateTime serverCursor;
}

/// 双向增量同步网关契约（Local-First 本地 SQLite <-> 远端服务器/Supabase）。
abstract class RemoteSyncGateway {
  /// 将本地脏变更按父→子外键顺序推送至远端，返回已确认落库的各表 ID 列表。
  Future<Map<String, List<String>>> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  });

  /// 拉取自 `since` 之后（含软删除墓碑）的全部远端增量变更。
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
  });
}

/// AI 请求模式：支持服务端托管免费配额（DeepSeek Key 保存在服务端，不进客户端）或用户自带 Key。
enum AiRouteMode { serverManaged, customApiKey }

/// 统一 AI 网关契约（同时服务：课表识图、课程 Markdown 提纲生成题库、复习辅助）。
abstract class AiGateway {
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
  });
}
