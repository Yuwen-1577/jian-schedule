import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/database_schema.dart';
import '../services/database_service.dart';
import '../services/secure_credential_storage.dart';
import '../services/server_contracts.dart';
import '../services/supabase_cloud_service.dart';

enum CloudSyncStatus { offlineLocal, idle, syncing, synced, error }

class CloudSyncSummary {
  const CloudSyncSummary({
    required this.pushedCount,
    required this.pulledCount,
    required this.syncedAt,
  });

  final int pushedCount;
  final int pulledCount;
  final DateTime syncedAt;
}

/// 账号会话与双向增量云同步状态管理（Local-First：未登录完全离线可用，登录后自动认领并双向同步）。
class CloudSyncProvider extends ChangeNotifier {
  CloudSyncProvider({
    DatabaseService? db,
    AuthGateway? authGateway,
    RemoteSyncGateway? syncGateway,
    SecureCredentialStorage? secureStorage,
  }) : _db = db ?? DatabaseService(),
       _injectedAuthGateway = authGateway,
       _injectedSyncGateway = syncGateway,
       _secureStorage = secureStorage ?? SecureCredentialStorage();

  static const _prefSessionKey = 'cloud_auth_session_v1';
  static const _prefCursorPrefix = 'cloud_sync_cursors_v2_';

  final DatabaseService _db;
  final AuthGateway? _injectedAuthGateway;
  final RemoteSyncGateway? _injectedSyncGateway;
  final SecureCredentialStorage _secureStorage;

  SharedPreferences? _prefs;
  AuthSession? _session;
  String _supabaseUrl = '';
  String _supabaseAnonKey = '';
  CloudSyncStatus _status = CloudSyncStatus.offlineLocal;
  DateTime? _lastSyncedAt;
  DateTime? _lastCursor;
  Map<String, TableSyncCursor> _tableCursors = {};
  int _pendingDirtyCount = 0;
  String? _lastError;
  bool _disposed = false;
  int _authGeneration = 0;
  Future<void> _opQueue = Future<void>.value();

  /// 规范化服务端 Origin（用于绑定会话凭证与隔离不同 Supabase 项目的同步游标，修复 P1-04/P1-05）。
  static String normalizeServerOrigin(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.host.isNotEmpty) {
      final portPart = uri.hasPort ? ':${uri.port}' : '';
      return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$portPart';
    }
    return trimmed.replaceAll(RegExp(r'/+$'), '').toLowerCase();
  }

  String _scopedCursorKey(String serverOrigin, String userId) {
    final scope =
        '${serverOrigin.isEmpty ? 'local' : serverOrigin}|$userId|v${WorkspaceDatabaseSchema.version}';
    final encoded = base64UrlEncode(utf8.encode(scope));
    return '$_prefCursorPrefix$encoded';
  }

  Future<T> _runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _opQueue = _opQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  AuthSession? get session => _session;
  bool get isLoggedIn => _session != null;
  bool get isServerConfigured =>
      (_injectedAuthGateway != null && _injectedSyncGateway != null) ||
      (_supabaseUrl.trim().isNotEmpty && _supabaseAnonKey.trim().isNotEmpty);
  CloudSyncStatus get status => _status;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  int get pendingDirtyCount => _pendingDirtyCount;
  String? get lastError => _lastError;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<void> init({
    required String supabaseUrl,
    required String supabaseAnonKey,
  }) async {
    _supabaseUrl = supabaseUrl.trim();
    _supabaseAnonKey = supabaseAnonKey.trim();
    _prefs = await SharedPreferences.getInstance();
    final currentOrigin = normalizeServerOrigin(_supabaseUrl);

    final rawSession = _prefs == null
        ? ''
        : await _secureStorage.read(_prefs!, _prefSessionKey);
    if (rawSession.isNotEmpty) {
      try {
        final map = jsonDecode(rawSession) as Map<String, dynamic>;
        final token = (map['accessToken'] ?? '').toString();
        final userId = (map['userId'] ?? '').toString();
        final storedOrigin = (map['serverOrigin'] ?? '').toString();
        final originMatches =
            storedOrigin.isEmpty ||
            currentOrigin.isEmpty ||
            storedOrigin == currentOrigin;
        if (token.isNotEmpty && userId.isNotEmpty && originMatches) {
          _session = AuthSession(
            userId: userId,
            email: (map['email'] ?? '').toString(),
            accessToken: token,
            refreshToken: map['refreshToken'] as String?,
            expiresAt: DateTime.tryParse(
              (map['expiresAt'] ?? '').toString(),
            )?.toUtc(),
          );
          _status = CloudSyncStatus.idle;
          await _db.setSyncMeta('current_owner_id', userId);
        } else if (!originMatches) {
          // 服务端端点已切换，丢弃绑定旧端点的会话凭证（P1-05）
          await _prefs?.remove(_prefSessionKey);
          await _db.clearCurrentOwnerId();
        }
      } catch (_) {
        await _prefs?.remove(_prefSessionKey);
      }
    }

    if (_session != null) {
      _loadScopedCursors(currentOrigin, _session!.userId);
    } else {
      _tableCursors = {};
      _lastCursor = null;
      _lastSyncedAt = null;
    }

    await refreshPendingDirtyCount();
    _safeNotify();
  }

  void updateServerConfig({
    required String supabaseUrl,
    required String supabaseAnonKey,
  }) {
    final nextUrl = supabaseUrl.trim();
    final nextKey = supabaseAnonKey.trim();
    if (nextUrl == _supabaseUrl && nextKey == _supabaseAnonKey) return;

    final prevOrigin = normalizeServerOrigin(_supabaseUrl);
    final nextOrigin = normalizeServerOrigin(nextUrl);
    _supabaseUrl = nextUrl;
    _supabaseAnonKey = nextKey;

    if (prevOrigin.isNotEmpty && prevOrigin != nextOrigin) {
      // 切换 Supabase 项目或端点时强制吊销本地会话、清游标与配额，绝不向新端点发送旧 token（P1-05）
      _authGeneration++;
      _session = null;
      _tableCursors = {};
      _lastCursor = null;
      _lastSyncedAt = null;
      _lastError = null;
      _status = CloudSyncStatus.offlineLocal;
      AiQuotaStore.instance.clear();
      unawaited(_prefs?.remove(_prefSessionKey));
      unawaited(_db.clearCurrentOwnerId());
    }
    _safeNotify();
  }

  void _loadScopedCursors(String serverOrigin, String userId) {
    _tableCursors = {};
    _lastCursor = null;
    _lastSyncedAt = null;
    final raw = _prefs?.getString(_scopedCursorKey(serverOrigin, userId));
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final rawTables = decoded['tables'];
      if (rawTables is Map) {
        for (final entry in rawTables.entries) {
          if (entry.value is Map) {
            _tableCursors[entry.key.toString()] = TableSyncCursor.fromJson(
              Map<String, dynamic>.from(entry.value as Map),
            );
          }
        }
      }
      final globalTs = decoded['serverCursor'] as String?;
      if (globalTs != null && globalTs.isNotEmpty) {
        _lastCursor = DateTime.tryParse(globalTs)?.toUtc();
      }
      final syncedAt = decoded['lastSyncedAt'] as String?;
      if (syncedAt != null && syncedAt.isNotEmpty) {
        _lastSyncedAt = DateTime.tryParse(syncedAt)?.toLocal();
      }
    } catch (_) {}
  }

  Future<void> _saveScopedCursors(String serverOrigin, String userId) async {
    if (_prefs == null) return;
    await _prefs!.setString(
      _scopedCursorKey(serverOrigin, userId),
      jsonEncode({
        'serverCursor': _lastCursor?.toUtc().toIso8601String(),
        'lastSyncedAt': _lastSyncedAt?.toUtc().toIso8601String(),
        'tables': {
          for (final entry in _tableCursors.entries)
            entry.key: entry.value.toJson(),
        },
      }),
    );
  }

  AuthGateway _resolveAuthGateway() {
    if (_injectedAuthGateway != null) return _injectedAuthGateway;
    return SupabaseAuthGateway(
      supabaseUrl: _supabaseUrl,
      anonKey: _supabaseAnonKey,
      initialSession: _session,
    );
  }

  RemoteSyncGateway _resolveSyncGateway() {
    if (_injectedSyncGateway != null) return _injectedSyncGateway;
    return SupabaseSyncGateway(
      supabaseUrl: _supabaseUrl,
      anonKey: _supabaseAnonKey,
    );
  }

  Future<void> refreshPendingDirtyCount() async {
    try {
      final dirty = await _db.collectDirtyChanges(ownerId: _session?.userId);
      _pendingDirtyCount = dirty.totalChanges;
      _safeNotify();
    } catch (_) {}
  }

  /// 登录账号 → 认领未归属游客数据 → 隔离读取该账号游标 → 立即执行双向同步。
  Future<CloudSyncSummary> signIn({
    required String email,
    required String password,
    VoidCallback? onDataMerged,
  }) async {
    final gen = ++_authGeneration;
    final origin = normalizeServerOrigin(_supabaseUrl);
    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      final auth = _resolveAuthGateway();
      final session = await auth.signInWithPassword(
        email: email,
        password: password,
      );
      if (_disposed ||
          gen != _authGeneration ||
          normalizeServerOrigin(_supabaseUrl) != origin) {
        throw const CloudServerException('登录过程已被取消');
      }
      await _persistSession(session, serverOrigin: origin);
      await _db.claimLocalDataForOwner(session.userId);
      await _db.ensureActiveSemesterForOwner(session.userId);
      _loadScopedCursors(origin, session.userId);
      return await syncNow(onDataMerged: onDataMerged);
    } catch (e) {
      if (gen == _authGeneration) {
        _lastError = e.toString();
        _status = _session == null
            ? CloudSyncStatus.offlineLocal
            : CloudSyncStatus.error;
        _safeNotify();
      }
      rethrow;
    }
  }

  /// 注册新账号并自动认领离线数据与同步。
  Future<CloudSyncSummary> signUp({
    required String email,
    required String password,
    VoidCallback? onDataMerged,
  }) async {
    final gen = ++_authGeneration;
    final origin = normalizeServerOrigin(_supabaseUrl);
    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      final auth = _resolveAuthGateway();
      final session = await auth.signUpWithPassword(
        email: email,
        password: password,
      );
      if (_disposed ||
          gen != _authGeneration ||
          normalizeServerOrigin(_supabaseUrl) != origin) {
        throw const CloudServerException('注册过程已被取消');
      }
      await _persistSession(session, serverOrigin: origin);
      await _db.claimLocalDataForOwner(session.userId);
      await _db.ensureActiveSemesterForOwner(session.userId);
      _loadScopedCursors(origin, session.userId);
      return await syncNow(onDataMerged: onDataMerged);
    } catch (e) {
      if (gen == _authGeneration) {
        _lastError = e.toString();
        _status = _session == null
            ? CloudSyncStatus.offlineLocal
            : CloudSyncStatus.error;
        _safeNotify();
      }
      rethrow;
    }
  }

  /// 执行一次单通道互斥的「令牌自动续期 → 先拉取合并 (LWW) → 条件推送脏数据 → 按版本清脏」双向同步。
  Future<CloudSyncSummary> syncNow({VoidCallback? onDataMerged}) {
    return _runExclusive(() => _syncNowInternal(onDataMerged: onDataMerged));
  }

  Future<CloudSyncSummary> _syncNowInternal({
    VoidCallback? onDataMerged,
  }) async {
    var activeSession = _session;
    if (activeSession == null) {
      throw const CloudServerException('请先登录账号后再执行云端同步');
    }

    final gen = _authGeneration;
    final origin = normalizeServerOrigin(_supabaseUrl);
    bool isStale() =>
        _disposed ||
        gen != _authGeneration ||
        normalizeServerOrigin(_supabaseUrl) != origin;

    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      // 1. 如 Access Token 已过期且持有 refreshToken，自动静默续期
      if (activeSession.isExpired &&
          (activeSession.refreshToken?.isNotEmpty ?? false)) {
        final auth = _resolveAuthGateway();
        if (auth is SupabaseAuthGateway) {
          final refreshed = await auth.refreshSession(
            activeSession.refreshToken!,
          );
          if (isStale()) {
            throw const CloudServerException('会话已变更，已中止在途同步');
          }
          await _persistSession(refreshed, serverOrigin: origin);
          activeSession = refreshed;
        }
      }

      final syncGateway = _resolveSyncGateway();

      // 2. 先 PULL 远端增量并按 LWW 合并（P1-01：防止离线旧本地覆盖远端新版本）
      final pullResult = await syncGateway.pullChanges(
        session: activeSession,
        since: _lastCursor,
        tableCursors: Map<String, TableSyncCursor>.unmodifiable(_tableCursors),
      );
      if (isStale()) {
        throw const CloudServerException('会话已变更，已中止在途同步');
      }

      var pulledCount = await _db.applyRemoteChanges(
        pullResult.tables,
        activeOwnerId: activeSession.userId,
      );
      _mergePullCursors(pullResult);

      // 3. 收集仍然为脏的本地记录并按父→子外键拓扑序条件推送（P1-01/P1-03/P1-06）
      final dirty = await _db.collectDirtyChanges(ownerId: activeSession.userId);
      var pushedCount = 0;
      if (!dirty.isEmpty) {
        final pushResult = await syncGateway.pushChanges(
          session: activeSession,
          changeSet: dirty,
        );
        if (isStale()) {
          throw const CloudServerException('会话已变更，已中止在途同步');
        }
        await _db.markRowsSyncedConditional(pushResult.acksByTable);
        pushedCount = pushResult.appliedCount;

        // 若服务端因并发更晚版本拒写了部分冲突行，立刻补拉一次收敛到远端最新状态
        if (pushResult.hasConflicts) {
          final conflictPull = await syncGateway.pullChanges(
            session: activeSession,
            since: _lastCursor,
            tableCursors: Map<String, TableSyncCursor>.unmodifiable(
              _tableCursors,
            ),
          );
          if (!isStale()) {
            pulledCount += await _db.applyRemoteChanges(
              conflictPull.tables,
              activeOwnerId: activeSession.userId,
            );
            _mergePullCursors(conflictPull);
          }
        }
      }

      if (isStale()) {
        throw const CloudServerException('会话已变更，已中止在途同步');
      }

      _lastSyncedAt = DateTime.now();
      await _saveScopedCursors(origin, activeSession.userId);

      final remainingDirty = await _db.collectDirtyChanges(
        ownerId: activeSession.userId,
      );
      _pendingDirtyCount = remainingDirty.totalChanges;
      _status = CloudSyncStatus.synced;
      _safeNotify();

      if (pulledCount > 0) {
        onDataMerged?.call();
      }

      return CloudSyncSummary(
        pushedCount: pushedCount,
        pulledCount: pulledCount,
        syncedAt: _lastSyncedAt!,
      );
    } catch (e) {
      if (!isStale()) {
        _lastError = e.toString();
        _status = CloudSyncStatus.error;
        _safeNotify();
      }
      rethrow;
    }
  }

  void _mergePullCursors(RemoteSyncPullResult pullResult) {
    if (pullResult.tableCursors.isNotEmpty) {
      _tableCursors = {
        ..._tableCursors,
        ...pullResult.tableCursors,
      };
    }
    if (pullResult.serverCursor != null) {
      final next = pullResult.serverCursor!.toUtc();
      if (_lastCursor == null || next.isAfter(_lastCursor!)) {
        _lastCursor = next;
      }
    }
  }

  /// 退出云端账号（立即递增世代阻止在途同步回写，清理活跃 owner_id 与会话凭证，不删除本机离线数据）。
  Future<void> signOut() async {
    _authGeneration++;
    final previousAuth = _resolveAuthGateway();
    _session = null;
    _tableCursors = {};
    _lastCursor = null;
    _lastSyncedAt = null;
    _lastError = null;
    _status = CloudSyncStatus.offlineLocal;
    AiQuotaStore.instance.clear();
    await _prefs?.remove(_prefSessionKey);
    await _db.clearCurrentOwnerId();
    _safeNotify();
    try {
      await previousAuth.signOut();
    } catch (_) {}
  }

  Future<void> _persistSession(
    AuthSession session, {
    required String serverOrigin,
  }) async {
    _session = session;
    if (_prefs == null) return;
    await _secureStorage.write(
      _prefs!,
      _prefSessionKey,
      jsonEncode({
        'userId': session.userId,
        'email': session.email,
        'accessToken': session.accessToken,
        'refreshToken': session.refreshToken,
        'expiresAt': session.expiresAt?.toUtc().toIso8601String(),
        'serverOrigin': serverOrigin,
      }),
    );
  }
}
