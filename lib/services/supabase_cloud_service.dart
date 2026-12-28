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

/// 批量推送中途失败时携带前面已成功落库批次的 ACK，防止重推产生假冲突（DATA-10）。
class PartialSyncPushException extends CloudServerException {
  const PartialSyncPushException(
    super.message, {
    super.statusCode,
    required this.partialResult,
  });

  final RemoteSyncPushResult partialResult;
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

  /// 向指定邮箱发送密码重置邮件（Supabase GoTrue `/auth/v1/recover`）。
  Future<void> resetPasswordForEmail(String email) async {
    _ensureConfigured();
    final trimmed = email.trim();
    if (trimmed.isEmpty || !trimmed.contains('@')) {
      throw const CloudServerException('请输入有效的注册邮箱地址');
    }
    final uri = UnifiedAiGateway.validateSecureUri(
      '$_baseUrl/auth/v1/recover',
      label: '云端重置密码地址',
    );
    final res = await _post(
      uri,
      headers: _baseHeaders(),
      body: {'email': trimmed},
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw CloudServerException(
        _extractError(res, fallback: '发送重置密码邮件失败（HTTP ${res.statusCode}）'),
        statusCode: res.statusCode,
      );
    }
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
    this.pageSize = 500,
    this.pushBatchSize = 500,
    this.useConditionalPushRpc = true,
  }) : _baseUrl = supabaseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
       _anonKey = anonKey.trim(),
       _client = client;

  static const int _maxPagesPerTable = 500;

  final String _baseUrl;
  final String _anonKey;
  final http.Client? _client;
  final Duration timeout;
  final int pageSize;
  /// 单次推送分片上限（服务端 `sync_push_batch` 上限 1000 行，默认按 500 行安全分片防 `BATCH_TOO_LARGE`）。
  final int pushBatchSize;
  final bool useConditionalPushRpc;

  @override
  Future<RemoteSyncPushResult> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  }) async {
    final acksByTable = <String, List<SyncRowAck>>{};
    final conflictIdsByTable = <String, List<String>>{};
    if (changeSet.isEmpty) {
      return const RemoteSyncPushResult(acksByTable: {});
    }

    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    CloudServerException wrapPartial(CloudServerException err) {
      if (acksByTable.isNotEmpty || conflictIdsByTable.isNotEmpty) {
        return PartialSyncPushException(
          err.message,
          statusCode: err.statusCode,
          partialResult: RemoteSyncPushResult(
            acksByTable: Map<String, List<SyncRowAck>>.from(acksByTable),
            conflictIdsByTable: Map<String, List<String>>.from(
              conflictIdsByTable,
            ),
          ),
        );
      }
      return err;
    }

    try {
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final rows = changeSet.tables[table];
        if (rows == null || rows.isEmpty) continue;

        final localUpdatedById = <String, String>{};
        final baseServerUpdatedById = <String, String>{};
        final pgRows = <Map<String, dynamic>>[];
        for (final row in rows) {
          final id = row['id']?.toString() ?? '';
          if (id.isEmpty) continue;
          final localUpdated = row['updated_at']?.toString() ?? '';
          final serverBase = row['server_updated_at']?.toString() ?? '';
          localUpdatedById[id] = localUpdated;
          if (serverBase.isNotEmpty) {
            baseServerUpdatedById[id] = serverBase;
          }
          pgRows.add(toPostgresRow(table, row, ownerId: session.userId));
        }
        if (pgRows.isEmpty) continue;

        final effectiveBatchSize = pushBatchSize.clamp(1, 1000);
        final tableAcks = <SyncRowAck>[];
        final tableConflicts = <String>[];
        var rpcAvailable = useConditionalPushRpc;

        for (var offset = 0; offset < pgRows.length; offset += effectiveBatchSize) {
          final end = (offset + effectiveBatchSize).clamp(0, pgRows.length);
          final chunk = pgRows.sublist(offset, end);

          var rpcHandled = false;
          if (rpcAvailable) {
            final rpcUri = UnifiedAiGateway.validateSecureUri(
              '$_baseUrl/rest/v1/rpc/sync_push_batch',
              label: '云端同步地址',
            );
            final rpcRows = chunk.map((r) {
              final id = r['id']?.toString() ?? '';
              // BE-03：仅使用服务端确认过的 server_updated_at 作为 base_updated_at，严禁用本地时钟充当乐观锁版本
              final baseTs = baseServerUpdatedById[id] ?? '';
              return {
                ...r,
                if (baseTs.isNotEmpty) 'base_updated_at': baseTs,
              };
            }).toList();
            final rpcRes = await client
                .post(
                  rpcUri,
                  headers: {
                    'Content-Type': 'application/json; charset=utf-8',
                    'apikey': _anonKey,
                    'Authorization': 'Bearer ${session.accessToken}',
                    'Accept': 'application/json',
                  },
                  body: jsonEncode({'p_table': table, 'p_rows': rpcRows}),
                )
                .timeout(timeout);

            if (rpcRes.statusCode == 401) {
              if (tableAcks.isNotEmpty) acksByTable[table] = tableAcks;
              if (tableConflicts.isNotEmpty) {
                conflictIdsByTable[table] = tableConflicts;
              }
              throw wrapPartial(
                const CloudServerException('登录凭证已过期，请重新登录', statusCode: 401),
              );
            }
            if (rpcRes.statusCode >= 200 && rpcRes.statusCode < 300) {
              rpcHandled = true;
              final decoded = jsonDecode(utf8.decode(rpcRes.bodyBytes));
              if (decoded is List) {
                for (final item in decoded) {
                  if (item is! Map) continue;
                  final id = item['id']?.toString() ?? '';
                  if (id.isEmpty) continue;
                  final status = (item['status'] ?? 'applied').toString();
                  final serverUpdated = item['server_updated_at']?.toString();
                  final isConflict = status == 'conflict_stale';
                  if (isConflict) {
                    tableConflicts.add(id);
                  }
                  tableAcks.add(
                    SyncRowAck(
                      id: id,
                      expectedLocalUpdatedAt: localUpdatedById[id] ?? '',
                      serverUpdatedAt: serverUpdated,
                      conflictStale: isConflict,
                    ),
                  );
                }
              }
            } else if (rpcRes.statusCode == 404) {
              rpcAvailable = false;
            } else {
              if (tableAcks.isNotEmpty) acksByTable[table] = tableAcks;
              if (tableConflicts.isNotEmpty) {
                conflictIdsByTable[table] = tableConflicts;
              }
              throw wrapPartial(
                CloudServerException(
                  '推送表 $table 失败（HTTP ${rpcRes.statusCode}）：${_shortBody(rpcRes)}',
                  statusCode: rpcRes.statusCode,
                ),
              );
            }
          }

          if (!rpcHandled) {
            // 兼容尚未部署 sync_push_batch RPC 的老后端：使用复合主键 (owner_id, id) 分片 upsert
            final uri = UnifiedAiGateway.validateSecureUri(
              '$_baseUrl/rest/v1/$table?on_conflict=owner_id,id',
              label: '云端同步地址',
            );
            final res = await client
                .post(
                  uri,
                  headers: {
                    'Content-Type': 'application/json; charset=utf-8',
                    'apikey': _anonKey,
                    'Authorization': 'Bearer ${session.accessToken}',
                    'Prefer':
                        'resolution=merge-duplicates,return=representation',
                  },
                  body: jsonEncode(chunk),
                )
                .timeout(timeout);

            if (res.statusCode == 401) {
              if (tableAcks.isNotEmpty) acksByTable[table] = tableAcks;
              if (tableConflicts.isNotEmpty) {
                conflictIdsByTable[table] = tableConflicts;
              }
              throw wrapPartial(
                const CloudServerException('登录凭证已过期，请重新登录', statusCode: 401),
              );
            }
            if (res.statusCode < 200 || res.statusCode >= 300) {
              if (tableAcks.isNotEmpty) acksByTable[table] = tableAcks;
              if (tableConflicts.isNotEmpty) {
                conflictIdsByTable[table] = tableConflicts;
              }
              throw wrapPartial(
                CloudServerException(
                  '推送表 $table 失败（HTTP ${res.statusCode}）：${_shortBody(res)}',
                  statusCode: res.statusCode,
                ),
              );
            }

            final serverUpdatedById = <String, String>{};
            if (res.bodyBytes.isNotEmpty) {
              try {
                final decoded = jsonDecode(utf8.decode(res.bodyBytes));
                if (decoded is List) {
                  for (final item in decoded) {
                    if (item is Map) {
                      final id = item['id']?.toString() ?? '';
                      final ts = item['updated_at']?.toString() ?? '';
                      if (id.isNotEmpty && ts.isNotEmpty) {
                        serverUpdatedById[id] = ts;
                      }
                    }
                  }
                }
              } catch (_) {}
            }

            for (final pgRow in chunk) {
              final id = pgRow['id']?.toString() ?? '';
              if (id.isEmpty) continue;
              tableAcks.add(
                SyncRowAck(
                  id: id,
                  expectedLocalUpdatedAt: localUpdatedById[id] ?? '',
                  serverUpdatedAt: serverUpdatedById[id],
                ),
              );
            }
          }
        }
        if (tableAcks.isNotEmpty) acksByTable[table] = tableAcks;
        if (tableConflicts.isNotEmpty) {
          conflictIdsByTable[table] = tableConflicts;
        }
      }
      return RemoteSyncPushResult(
        acksByTable: acksByTable,
        conflictIdsByTable: conflictIdsByTable,
      );
    } on TimeoutException {
      throw wrapPartial(const CloudServerException('推送云端同步数据超时'));
    } on http.ClientException catch (e) {
      throw wrapPartial(CloudServerException('同步网络连接失败：${e.message}'));
    } finally {
      if (ownsClient) client.close();
    }
  }

  @override
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
    Map<String, TableSyncCursor>? tableCursors,
  }) async {
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    // DATA-05：当已启用按表独立游标时，空表绝不回退到其他表推进的全局 since 水位，防止永久跳过并发写入记录。
    final fallbackSince =
        (tableCursors == null || tableCursors.isEmpty) ? since : null;
    try {
      // 8 张同步表并发键集拉取（不携带 Prefer: count=exact，避免每次分页触发额外 COUNT(*) 全表扫描）。
      final outcomes = await Future.wait<_TablePullOutcome>([
        for (final table in WorkspaceDatabaseSchema.syncableTables)
          _pullSingleTableSafe(
            client: client,
            table: table,
            session: session,
            since: fallbackSince,
            existingCursor: tableCursors?[table],
          ),
      ]);

      // 优先上抛 401，确保上层 runWith401Retry 稳定触发静默续期并重试。
      _TablePullOutcome? firstFailure;
      for (final outcome in outcomes) {
        final err = outcome.error;
        if (err == null) continue;
        if (err is CloudServerException && err.statusCode == 401) {
          Error.throwWithStackTrace(err, outcome.stackTrace!);
        }
        firstFailure ??= outcome;
      }
      if (firstFailure != null) {
        Error.throwWithStackTrace(
          firstFailure.error!,
          firstFailure.stackTrace!,
        );
      }

      final pulledTables = <String, List<Map<String, dynamic>>>{};
      final nextTableCursors = <String, TableSyncCursor>{
        if (tableCursors != null) ...tableCursors,
      };
      DateTime? latestCursor = since?.toUtc();

      // 按 WorkspaceDatabaseSchema.syncableTables 确定性父→子拓扑序汇总结果。
      for (final outcome in outcomes) {
        if (outcome.rows.isNotEmpty) {
          pulledTables[outcome.table] = outcome.rows;
        }
        if (outcome.nextCursor != null) {
          nextTableCursors[outcome.table] = outcome.nextCursor!;
        }
        final tableLatest = outcome.latestUpdatedAt;
        if (tableLatest != null &&
            (latestCursor == null || tableLatest.isAfter(latestCursor))) {
          latestCursor = tableLatest;
        }
      }

      return RemoteSyncPullResult(
        tables: pulledTables,
        serverCursor: latestCursor,
        tableCursors: nextTableCursors,
      );
    } finally {
      if (ownsClient) client.close();
    }
  }

  Future<_TablePullOutcome> _pullSingleTableSafe({
    required http.Client client,
    required String table,
    required AuthSession session,
    required DateTime? since,
    required TableSyncCursor? existingCursor,
  }) async {
    try {
      return await _pullSingleTable(
        client: client,
        table: table,
        session: session,
        since: since,
        existingCursor: existingCursor,
      );
    } on TimeoutException catch (_, st) {
      return _TablePullOutcome.failure(
        table: table,
        error: const CloudServerException('拉取云端数据超时'),
        stackTrace: st,
      );
    } on http.ClientException catch (e, st) {
      return _TablePullOutcome.failure(
        table: table,
        error: CloudServerException('同步网络连接失败：${e.message}'),
        stackTrace: st,
      );
    } catch (e, st) {
      return _TablePullOutcome.failure(
        table: table,
        error: e,
        stackTrace: st,
      );
    }
  }

  Future<_TablePullOutcome> _pullSingleTable({
    required http.Client client,
    required String table,
    required AuthSession session,
    required DateTime? since,
    required TableSyncCursor? existingCursor,
  }) async {
    final effectivePageSize = pageSize < 1 ? 1 : pageSize;
    final baseUri = UnifiedAiGateway.validateSecureUri(
      '$_baseUrl/rest/v1/$table',
      label: '云端拉取地址',
    );
    var cursorTs =
        (existingCursor != null && existingCursor.updatedAtIso.isNotEmpty)
        ? existingCursor.updatedAtIso
        : since?.toUtc().toIso8601String();
    var cursorId = existingCursor?.lastId ?? '';
    final allConverted = <Map<String, dynamic>>[];
    TableSyncCursor? nextCursor;
    DateTime? latestUpdatedAt;

    for (var page = 0; page < _maxPagesPerTable; page++) {
      final query = <String, String>{
        'select': '*',
        'owner_id': 'eq.${session.userId}',
        'order': 'updated_at.asc,id.asc',
        'limit': '$effectivePageSize',
      };
      if (cursorTs != null && cursorTs.isNotEmpty) {
        if (cursorId.isNotEmpty) {
          query['or'] =
              '(updated_at.gt.$cursorTs,and(updated_at.eq.$cursorTs,id.gt.${_quotePostgrestFilter(cursorId)}))';
        } else {
          query['updated_at'] = 'gt.$cursorTs';
        }
      }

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
      if (decoded is! List || decoded.isEmpty) {
        break;
      }

      var pageLastTs = cursorTs ?? '';
      var pageLastId = cursorId;
      for (final item in decoded) {
        if (item is! Map) continue;
        final row = Map<String, dynamic>.from(item);
        final rowTs = row['updated_at']?.toString() ?? '';
        final rowId = row['id']?.toString() ?? '';
        final updatedAt = DateTime.tryParse(rowTs)?.toUtc();
        if (updatedAt != null &&
            (latestUpdatedAt == null || updatedAt.isAfter(latestUpdatedAt))) {
          latestUpdatedAt = updatedAt;
        }
        if (rowTs.isNotEmpty && rowId.isNotEmpty) {
          pageLastTs = rowTs;
          pageLastId = rowId;
        }
        allConverted.add(fromPostgresRow(table, row));
      }

      final cursorAdvanced =
          pageLastTs != (cursorTs ?? '') || pageLastId != cursorId;
      if (pageLastTs.isNotEmpty) {
        cursorTs = pageLastTs;
        cursorId = pageLastId;
        nextCursor = TableSyncCursor(
          updatedAtIso: cursorTs,
          lastId: cursorId,
        );
      }

      final hasMoreByRange = _hasMoreFromContentRange(
        res.headers['content-range'],
        decoded.length,
      );
      final reachedEnd =
          !cursorAdvanced ||
          (decoded.length < effectivePageSize && !hasMoreByRange);
      if (reachedEnd) break;
    }

    return _TablePullOutcome.success(
      table: table,
      rows: allConverted,
      nextCursor: nextCursor,
      latestUpdatedAt: latestUpdatedAt,
    );
  }

  static String _quotePostgrestFilter(String raw) {
    final escaped = raw.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    return '"$escaped"';
  }

  static bool _hasMoreFromContentRange(String? header, int pageCount) {
    if (header == null || header.trim().isEmpty || pageCount <= 0) {
      return false;
    }
    final match = RegExp(r'^(\d+)-(\d+)/(\d+)$').firstMatch(header.trim());
    if (match == null) return false;
    final end = int.tryParse(match.group(2)!);
    final total = int.tryParse(match.group(3)!);
    if (end == null || total == null) return false;
    return end + 1 < total;
  }

  /// 按表和主键 ID 定向拉取服务端当前行（不依赖已推进增量游标，彻底消除 DATA-04 / VER-STACK-01 冲突死循环与并发 Pull 父表补拉）。
  Future<RemoteSyncPullResult> pullRowsByIds({
    required AuthSession session,
    required Map<String, List<String>> idsByTable,
  }) async {
    if (idsByTable.isEmpty) {
      return const RemoteSyncPullResult(tables: {});
    }
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    const idChunkSize = 100;
    try {
      final pulledTables = <String, List<Map<String, dynamic>>>{};
      for (final table in WorkspaceDatabaseSchema.syncableTables) {
        final rawIds = idsByTable[table];
        if (rawIds == null || rawIds.isEmpty) continue;
        final uniqueIds = rawIds
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList();
        if (uniqueIds.isEmpty) continue;

        final baseUri = UnifiedAiGateway.validateSecureUri(
          '$_baseUrl/rest/v1/$table',
          label: '云端定向拉取地址',
        );
        final rows = <Map<String, dynamic>>[];
        for (var i = 0; i < uniqueIds.length; i += idChunkSize) {
          final end = (i + idChunkSize).clamp(0, uniqueIds.length);
          final chunk = uniqueIds.sublist(i, end);
          final inExpr =
              'in.(${chunk.map(_quotePostgrestFilter).join(',')})';
          final uri = baseUri.replace(
            queryParameters: {
              'select': '*',
              'owner_id': 'eq.${session.userId}',
              'id': inExpr,
            },
          );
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
              '定向拉取表 $table 失败（HTTP ${res.statusCode}）：${_shortBody(res)}',
              statusCode: res.statusCode,
            );
          }
          final decoded = jsonDecode(utf8.decode(res.bodyBytes));
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map) {
                rows.add(
                  fromPostgresRow(table, Map<String, dynamic>.from(item)),
                );
              }
            }
          }
        }
        if (rows.isNotEmpty) {
          pulledTables[table] = rows;
        }
      }
      return RemoteSyncPullResult(tables: pulledTables);
    } on TimeoutException {
      throw const CloudServerException('定向拉取云端冲突记录超时');
    } on http.ClientException catch (e) {
      throw CloudServerException('同步网络连接失败：${e.message}');
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// 将 SQLite v8 行转换为 Postgres / Supabase JSON 载荷（bool、jsonb、owner_id，剔除仅本地同步列）。
  static Map<String, dynamic> toPostgresRow(
    String table,
    Map<String, dynamic> sqliteRow, {
    required String ownerId,
  }) {
    final map = Map<String, dynamic>.from(sqliteRow)
      ..remove('sync_status')
      ..remove('server_updated_at')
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

class _TablePullOutcome {
  const _TablePullOutcome.success({
    required this.table,
    required this.rows,
    required this.nextCursor,
    required this.latestUpdatedAt,
  }) : error = null,
       stackTrace = null;

  const _TablePullOutcome.failure({
    required this.table,
    required this.error,
    required this.stackTrace,
  }) : rows = const [],
       nextCursor = null,
       latestUpdatedAt = null;

  final String table;
  final List<Map<String, dynamic>> rows;
  final TableSyncCursor? nextCursor;
  final DateTime? latestUpdatedAt;
  final Object? error;
  final StackTrace? stackTrace;
}
