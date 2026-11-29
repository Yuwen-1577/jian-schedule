import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/workspace/sync_metadata.dart';
import 'ai_gateway_service.dart';
import 'database_schema.dart';
import 'server_contracts.dart';

class CloudServerException implements Exception {
  const CloudServerException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 纯 `package:http` 实现的 Supabase GoTrue 账号认证网关（零重型 SDK 依赖，全平台通用）。
class SupabaseAuthGateway implements AuthGateway {
  SupabaseAuthGateway({
    required String supabaseUrl,
    required String anonKey,
    AuthSession? initialSession,
    http.Client? client,
    this.timeout = const Duration(seconds: 20),
  }) : _baseUrl = supabaseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
       _anonKey = anonKey.trim(),
       _session = initialSession,
       _client = client;

  final String _baseUrl;
  final String _anonKey;
  final http.Client? _client;
  final Duration timeout;
  AuthSession? _session;

  @override
  AuthSession? get currentSession => _session;

  @override
  Future<AuthSession> signInWithPassword({
    required String email,
    required String password,
  }) async {
    _ensureConfigured();
    final uri = UnifiedAiGateway.validateSecureUri(
      '$_baseUrl/auth/v1/token?grant_type=password',
      label: '云端认证地址',
    );
    final res = await _post(
      uri,
      headers: _baseHeaders(),
      body: {'email': email.trim(), 'password': password},
    );
    final session = _parseSessionResponse(res, fallbackError: '登录失败，请检查邮箱和密码');
    _session = session;
    return session;
  }

  @override
  Future<AuthSession> signUpWithPassword({
    required String email,
    required String password,
  }) async {
    _ensureConfigured();
    final uri = UnifiedAiGateway.validateSecureUri(
      '$_baseUrl/auth/v1/signup',
      label: '云端注册地址',
    );
    final res = await _post(
      uri,
      headers: _baseHeaders(),
      body: {'email': email.trim(), 'password': password},
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw CloudServerException(
        _extractError(res, fallback: '注册失败（HTTP ${res.statusCode}）'),
        statusCode: res.statusCode,
      );
    }
    final decoded = _decodeMap(res);
    // 若服务端开启了邮箱验证，signup 返回 user 但无 access_token
    if (decoded['access_token'] == null) {
      throw const CloudServerException('注册成功！请先前往邮箱点击确认链接，再回来登录。');
    }
    final session = _sessionFromJson(decoded);
    _session = session;
    return session;
  }

  /// 使用 `refresh_token` 静默续期会话。
  Future<AuthSession> refreshSession(String refreshToken) async {
    _ensureConfigured();
    final uri = UnifiedAiGateway.validateSecureUri(
      '$_baseUrl/auth/v1/token?grant_type=refresh_token',
      label: '云端续期地址',
    );
    final res = await _post(
      uri,
      headers: _baseHeaders(),
      body: {'refresh_token': refreshToken},
    );
    final session = _parseSessionResponse(res, fallbackError: '登录凭证已过期，请重新登录');
    _session = session;
    return session;
  }

  @override
  Future<void> signOut() async {
    final token = _session?.accessToken;
    _session = null;
    if (_baseUrl.isEmpty || _anonKey.isEmpty || token == null || token.isEmpty) {
      return;
    }
    try {
      final uri = UnifiedAiGateway.validateSecureUri(
        '$_baseUrl/auth/v1/logout',
        label: '云端退出地址',
      );
      await _post(
        uri,
        headers: {
          ..._baseHeaders(),
          'Authorization': 'Bearer $token',
        },
        body: const {},
      );
    } catch (_) {
      // 本地清理已完成，忽略远端登出网络错误
    }
  }

  void _ensureConfigured() {
    if (_baseUrl.isEmpty || _anonKey.isEmpty) {
      throw const CloudServerException('请先配置云端服务地址（Supabase URL 与 Anon Key）');
    }
  }

  Map<String, String> _baseHeaders() => {
    'Content-Type': 'application/json; charset=utf-8',
    'apikey': _anonKey,
  };

  Future<http.Response> _post(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
  }) async {
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    try {
      return await client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
    } on TimeoutException {
      throw const CloudServerException('连接云端服务器超时，请检查网络');
    } on http.ClientException catch (e) {
      throw CloudServerException('无法连接云端服务器：${e.message}');
    } finally {
      if (ownsClient) client.close();
    }
  }

  AuthSession _parseSessionResponse(
    http.Response res, {
    required String fallbackError,
  }) {
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw CloudServerException(
        _extractError(res, fallback: fallbackError),
        statusCode: res.statusCode,
      );
    }
    return _sessionFromJson(_decodeMap(res));
  }

  static AuthSession _sessionFromJson(Map<String, dynamic> map) {
    final accessToken = (map['access_token'] ?? '').toString().trim();
    final user = map['user'] is Map
        ? Map<String, dynamic>.from(map['user'] as Map)
        : const <String, dynamic>{};
    final userId = (user['id'] ?? map['user_id'] ?? '').toString().trim();
    final email = (user['email'] ?? map['email'] ?? '').toString().trim();
    if (accessToken.isEmpty || userId.isEmpty) {
      throw const CloudServerException('服务端返回的账号会话缺少关键凭证');
    }
    final expiresIn = (map['expires_in'] as num?)?.toInt();
    final expiresAt = expiresIn != null
        ? DateTime.now().toUtc().add(Duration(seconds: expiresIn))
        : DateTime.tryParse((map['expires_at'] ?? '').toString())?.toUtc();
    return AuthSession(
      userId: userId,
      email: email,
      accessToken: accessToken,
      refreshToken: (map['refresh_token'] as String?)?.trim(),
      expiresAt: expiresAt,
    );
  }

  static Map<String, dynamic> _decodeMap(http.Response res) {
    try {
      final decoded = jsonDecode(utf8.decode(res.bodyBytes));
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    throw const CloudServerException('云端服务器返回了非预期响应格式');
  }

  static String _extractError(http.Response res, {required String fallback}) {
    try {
      final decoded = jsonDecode(utf8.decode(res.bodyBytes));
      if (decoded is Map) {
        final msg =
            decoded['error_description'] ?? decoded['msg'] ?? decoded['message'];
        if (msg is String && msg.trim().isNotEmpty) return msg.trim();
      }
    } catch (_) {}
    return fallback;
  }
}

/// 纯 `package:http` 实现的 Supabase PostgREST 双向增量同步网关。
///
/// 严格遵守 `WorkspaceDatabaseSchema.syncableTables` 父→子外键拓扑序，
/// 自动完成 SQLite 本地行（INTEGER bool / TEXT JSON）与 Postgres 行（boolean / jsonb）的双向无损转换。
class SupabaseSyncGateway implements RemoteSyncGateway {
  SupabaseSyncGateway({
    required String supabaseUrl,
    required String anonKey,
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
  }) : _baseUrl = supabaseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
       _anonKey = anonKey.trim(),
       _client = client;

  final String _baseUrl;
  final String _anonKey;
  final http.Client? _client;
  final Duration timeout;

  @override
  Future<Map<String, List<String>>> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  }) async {
    final syncedIds = <String, List<String>>{};
    if (changeSet.isEmpty) return syncedIds;

    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    try {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final rows = changeSet.tables[table];
        if (rows == null || rows.isEmpty) continue;

        final payload = rows
            .map((row) => toPostgresRow(table, row, ownerId: session.userId))
            .toList();

        final uri = UnifiedAiGateway.validateSecureUri(
          '$_baseUrl/rest/v1/$table?on_conflict=id',
          label: '云端同步地址',
        );

        final res = await client
            .post(
              uri,
              headers: {
                'Content-Type': 'application/json; charset=utf-8',
                'apikey': _anonKey,
                'Authorization': 'Bearer ${session.accessToken}',
                'Prefer': 'resolution=merge-duplicates,return=minimal',
              },
              body: jsonEncode(payload),
            )
            .timeout(timeout);

        if (res.statusCode == 401) {
          throw const CloudServerException('登录凭证已过期，请重新登录', statusCode: 401);
        }
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw CloudServerException(
            '推送表 $table 失败（HTTP ${res.statusCode}）：${_shortBody(res)}',
            statusCode: res.statusCode,
          );
        }

        syncedIds[table] = rows
            .map((r) => r['id']?.toString() ?? '')
            .where((id) => id.isNotEmpty)
            .toList();
      }
      return syncedIds;
    } on TimeoutException {
      throw const CloudServerException('推送云端同步数据超时');
    } on http.ClientException catch (e) {
      throw CloudServerException('同步网络连接失败：${e.message}');
    } finally {
      if (ownsClient) client.close();
    }
  }

  @override
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
  }) async {
    final pulledTables = <String, List<Map<String, dynamic>>>{};
    DateTime latestCursor = since?.toUtc() ?? DateTime.now().toUtc();

    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    try {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final query = <String, String>{
          'select': '*',
          'owner_id': 'eq.${session.userId}',
          'order': 'updated_at.asc',
          if (since != null) 'updated_at': 'gt.${since.toUtc().toIso8601String()}',
        };
        final baseUri = UnifiedAiGateway.validateSecureUri(
          '$_baseUrl/rest/v1/$table',
          label: '云端拉取地址',
        );
        final uri = baseUri.replace(queryParameters: query);

        final res = await client
            .get(
              uri,
              headers: {
                'apikey': _anonKey,
                'Authorization': 'Bearer ${session.accessToken}',
                'Accept': 'application/json',
              },
            )
            .timeout(timeout);

        if (res.statusCode == 401) {
          throw const CloudServerException('登录凭证已过期，请重新登录', statusCode: 401);
        }
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw CloudServerException(
            '拉取表 $table 失败（HTTP ${res.statusCode}）：${_shortBody(res)}',
            statusCode: res.statusCode,
          );
        }

        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is! List) continue;

        final converted = <Map<String, dynamic>>[];
        for (final item in decoded) {
          if (item is! Map) continue;
          final row = Map<String, dynamic>.from(item);
          final updatedAt = DateTime.tryParse(
            row['updated_at']?.toString() ?? '',
          )?.toUtc();
          if (updatedAt != null && updatedAt.isAfter(latestCursor)) {
            latestCursor = updatedAt;
          }
          converted.add(fromPostgresRow(table, row));
        }

        if (converted.isNotEmpty) {
          pulledTables[table] = converted;
        }
      }

      return RemoteSyncPullResult(
        tables: pulledTables,
        serverCursor: latestCursor,
      );
    } on TimeoutException {
      throw const CloudServerException('拉取云端数据超时');
    } on http.ClientException catch (e) {
      throw CloudServerException('同步网络连接失败：${e.message}');
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// 将 SQLite v5 行转换为 Postgres / Supabase JSON 载荷（bool、jsonb、owner_id）。
  static Map<String, dynamic> toPostgresRow(
    String table,
    Map<String, dynamic> sqliteRow, {
    required String ownerId,
  }) {
    final map = Map<String, dynamic>.from(sqliteRow)
      ..remove('sync_status')
      ..['owner_id'] = ownerId;

    if (table == 'schedule_slots' && map['active_weeks'] is String) {
      try {
        map['active_weeks'] = jsonDecode(map['active_weeks'] as String);
      } catch (_) {
        map['active_weeks'] = const <int>[];
      }
    }
    if (table == 'quiz_questions' && map['options'] is String) {
      try {
        map['options'] = jsonDecode(map['options'] as String);
      } catch (_) {
        map['options'] = const <String, String>{};
      }
    }
    if (table == 'task_events' && map['is_done'] is int) {
      map['is_done'] = (map['is_done'] as int) != 0;
    }
    if (table == 'course_notes' && map['is_pinned'] is int) {
      map['is_pinned'] = (map['is_pinned'] as int) != 0;
    }
    if (table == 'quiz_attempts' && map['is_wrong'] is int) {
      map['is_wrong'] = (map['is_wrong'] as int) != 0;
    }
    return map;
  }

  /// 将 Postgres / Supabase 行转换为本地 SQLite v5 兼容行。
  static Map<String, dynamic> fromPostgresRow(
    String table,
    Map<String, dynamic> pgRow,
  ) {
    final map = Map<String, dynamic>.from(pgRow);
    if (table == 'schedule_slots' && map['active_weeks'] is List) {
      map['active_weeks'] = jsonEncode(map['active_weeks']);
    }
    if (table == 'quiz_questions' && map['options'] is Map) {
      map['options'] = jsonEncode(map['options']);
    }
    if (table == 'task_events' && map['is_done'] is bool) {
      map['is_done'] = (map['is_done'] as bool) ? 1 : 0;
    }
    if (table == 'course_notes' && map['is_pinned'] is bool) {
      map['is_pinned'] = (map['is_pinned'] as bool) ? 1 : 0;
    }
    if (table == 'quiz_attempts' && map['is_wrong'] is bool) {
      map['is_wrong'] = (map['is_wrong'] as bool) ? 1 : 0;
    }
    return map;
  }

  static String _shortBody(http.Response res) {
    try {
      final text = utf8.decode(res.bodyBytes).trim();
      return text.length > 160 ? '${text.substring(0, 160)}…' : text;
    } catch (_) {
      return '';
    }
  }
}
