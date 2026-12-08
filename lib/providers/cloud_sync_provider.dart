import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/workspace/sync_metadata.dart';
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
    this.conflictCount = 0,
  });

  final int pushedCount;
  final int pulledCount;
  final DateTime syncedAt;
  final int conflictCount;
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
  static const _maxStoredConflicts = 50;
  static const Duration _tokenRefreshLeadTime = Duration(seconds: 60);
  static const Duration defaultAutoSyncDebounce = Duration(seconds: 4);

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
  List<SyncConflictRecord> _recentConflicts = [];
  int _pendingDirtyCount = 0;
  String? _lastError;
  bool _disposed = false;
  int _authGeneration = 0;
  Future<void> _opQueue = Future<void>.value();
  Timer? _autoSyncTimer;
  VoidCallback? _boundDataMergedCallback;
  bool _autoSyncRunning = false;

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
  List<SyncConflictRecord> get recentConflicts =>
      List<SyncConflictRecord>.unmodifiable(_recentConflicts);
  bool get hasConflicts => _recentConflicts.isNotEmpty;
  int get conflictCount => _recentConflicts.length;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    super.dispose();
  }

  /// 绑定后台自动同步拉取到远端变更后的 UI 刷新回调（由 `HomePage` 统一挂载）。
  void bindAutoSyncRefresh(VoidCallback? onDataMerged) {
    _boundDataMergedCallback = onDataMerged;
  }

  void cancelPendingAutoSync() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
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
      _recentConflicts = [];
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
      cancelPendingAutoSync();
      _session = null;
      _tableCursors = {};
      _recentConflicts = [];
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

  /// 获取可用的云端 Access Token；若已过期或即将在 60 秒内过期（或 [forceRefresh] 为 true），
  /// 在串行队列中自动使用 `refresh_token` 静默续期并持久化，彻底避免官方托管 AI 1 小时后 401 断连。
  Future<String?> ensureValidAccessToken({bool forceRefresh = false}) async {
    final current = _session;
    if (current == null) return null;
    if (!forceRefresh && !current.willExpireWithin(_tokenRefreshLeadTime)) {
      return current.accessToken;
    }

    return _runExclusive(() async {
      final latest = _session;
      if (latest == null) return null;
      // 若前一个排队请求已完成续期，则直接复用最新 token，避免重复消费单次旋转的 refresh_token。
      if (!forceRefresh && !latest.willExpireWithin(_tokenRefreshLeadTime)) {
        return latest.accessToken;
      }
      if (forceRefresh &&
          latest.accessToken != current.accessToken &&
          !latest.willExpireWithin(_tokenRefreshLeadTime)) {
        return latest.accessToken;
      }

      final refreshToken = latest.refreshToken?.trim() ?? '';
      if (refreshToken.isEmpty) {
        return latest.isExpired ? null : latest.accessToken;
      }

      final gen = _authGeneration;
      final origin = normalizeServerOrigin(_supabaseUrl);
      final auth = _resolveAuthGateway();
      if (auth is! SupabaseAuthGateway) {
        return latest.accessToken;
      }

      try {
        final refreshed = await auth.refreshSession(refreshToken);
        if (_disposed ||
            gen != _authGeneration ||
            normalizeServerOrigin(_supabaseUrl) != origin) {
          return null;
        }
        await _persistSession(refreshed, serverOrigin: origin);
        _safeNotify();
        return refreshed.accessToken;
      } on CloudServerException catch (e) {
        // Refresh Token 已被服务端吊销或过期（400/401）：明确报错提示重新登录
        if (e.statusCode == 400 || e.statusCode == 401) {
          if (gen == _authGeneration) {
            _lastError = '登录凭证已过期，请重新登录';
            _status = CloudSyncStatus.error;
            _safeNotify();
          }
          rethrow;
        }
        // 瞬时网络波动：若当前 token 尚未彻底过期则回退原 token，否则透传异常
        if (!latest.isExpired && !forceRefresh) {
          return latest.accessToken;
        }
        rethrow;
      }
    });
  }

  /// 发送密码重置邮件（Supabase GoTrue `/auth/v1/recover`）。
  Future<void> sendPasswordResetEmail(String email) async {
    if (!isServerConfigured) {
      throw const CloudServerException('请先配置云端服务地址（Supabase URL 与 Anon Key）');
    }
    final auth = _resolveAuthGateway();
    if (auth is SupabaseAuthGateway) {
      await auth.resetPasswordForEmail(email);
      return;
    }
    throw const CloudServerException('当前认证网关不支持邮箱重置密码');
  }

  /// 本地工作台发生写入后调用：刷新待同步计数，若存在脏记录则在防抖窗口后自动静默同步。
  /// 远端拉取合并写入的数据均为 `sync_status = 0`，因此不会触发循环回推。
  Future<void> onLocalWorkspaceChanged({
    VoidCallback? onDataMerged,
    Duration debounce = defaultAutoSyncDebounce,
  }) async {
    if (_disposed) return;
    if (onDataMerged != null) {
      _boundDataMergedCallback = onDataMerged;
    }
    await refreshPendingDirtyCount();
    if (_disposed ||
        !isLoggedIn ||
        !isServerConfigured ||
        _pendingDirtyCount <= 0) {
      return;
    }
    scheduleAutoSync(debounce: debounce, onDataMerged: onDataMerged);
  }

  /// 预约一次防抖后台自动同步（短时间内连续多次编辑合并为单次推送）。
  void scheduleAutoSync({
    Duration debounce = defaultAutoSyncDebounce,
    VoidCallback? onDataMerged,
  }) {
    if (_disposed || !isLoggedIn || !isServerConfigured) return;
    if (onDataMerged != null) {
      _boundDataMergedCallback = onDataMerged;
    }
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer(debounce, () {
      _autoSyncTimer = null;
      unawaited(_runSilentBackgroundSync(onDataMerged: onDataMerged));
    });
  }

  /// 冷启动或窗口回到前台时按节流间隔静默同步（离线或弱网时静默降级，不弹打扰性错误）。
  Future<void> syncIfDue({
    Duration minInterval = const Duration(minutes: 3),
    VoidCallback? onDataMerged,
  }) async {
    if (_disposed || !isLoggedIn || !isServerConfigured) return;
    if (onDataMerged != null) {
      _boundDataMergedCallback = onDataMerged;
    }
    if (_status == CloudSyncStatus.syncing || _autoSyncRunning) return;

    await refreshPendingDirtyCount();
    if (_disposed || !isLoggedIn || !isServerConfigured) return;

    final neverSynced = _lastSyncedAt == null;
    final hasDirty = _pendingDirtyCount > 0;
    final intervalElapsed =
        _lastSyncedAt != null &&
        DateTime.now().difference(_lastSyncedAt!) >= minInterval;

    if (!neverSynced && !hasDirty && !intervalElapsed) return;
    await _runSilentBackgroundSync(onDataMerged: onDataMerged);
  }

  Future<void> _runSilentBackgroundSync({VoidCallback? onDataMerged}) async {
    if (_disposed || !isLoggedIn || !isServerConfigured || _autoSyncRunning) {
      return;
    }
    _autoSyncRunning = true;
    try {
      await syncNow(onDataMerged: onDataMerged ?? _boundDataMergedCallback);
    } catch (e) {
      // 后台自动同步失败时仅记录状态（离线可继续本地使用），不抛出未捕获异步异常
      debugPrint('CloudSyncProvider background auto-sync skipped/failed: $e');
    } finally {
      _autoSyncRunning = false;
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
      // 1. 如 Access Token 已过期或即将在 60 秒内过期且持有 refreshToken，自动静默续期
      if (activeSession.willExpireWithin(_tokenRefreshLeadTime) &&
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
      var conflictCount = 0;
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

        // 若服务端因并发更晚版本拒写了部分冲突行，记录被覆盖前的本机快照并立刻补拉一次收敛到远端最新状态
        if (pushResult.hasConflicts) {
          final detectedNow = DateTime.now();
          final captured = _extractConflictRecords(
            dirty: dirty,
            pushResult: pushResult,
            detectedAt: detectedNow,
          );
          conflictCount = captured.records.length;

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
              forceOverwriteExpectedUpdatedAtByTable:
                  captured.forceOverwriteExpected,
            );
            _mergePullCursors(conflictPull);
            _recordConflicts(captured.records);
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
        conflictCount: conflictCount,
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

  /// 确认已阅所有同步冲突（保留已收敛的云端版本）。
  void acknowledgeConflicts() {
    if (_recentConflicts.isEmpty) return;
    _recentConflicts = [];
    _safeNotify();
  }

  /// 忽略单条冲突提醒（保留已收敛的云端版本）。
  void dismissConflict(SyncConflictRecord conflict) {
    final before = _recentConflicts.length;
    _recentConflicts = _recentConflicts
        .where((item) => item.key != conflict.key)
        .toList();
    if (_recentConflicts.length != before) {
      _safeNotify();
    }
  }

  /// 将某条冲突恢复为被覆盖前的本机版本，并在已登录时立即重推覆盖云端（串行化防并发交错）。
  Future<CloudSyncSummary?> keepLocalConflictAndResync(
    SyncConflictRecord conflict, {
    VoidCallback? onDataMerged,
    bool triggerSync = true,
  }) {
    return _runExclusive(() async {
      final restored = await _db.restoreConflictLocalSnapshot(
        table: conflict.table,
        localSnapshot: conflict.localSnapshot,
        serverUpdatedAtIso: conflict.serverUpdatedAt,
        activeOwnerId: _session?.userId,
      );
      if (!restored) {
        throw const CloudServerException('无法恢复该条本机快照，记录格式已失效或归属不匹配');
      }
      _recentConflicts = _recentConflicts
          .where((item) => item.key != conflict.key)
          .toList();
      await refreshPendingDirtyCount();
      onDataMerged?.call();
      _safeNotify();

      if (triggerSync && _session != null) {
        return await _syncNowInternal(onDataMerged: onDataMerged);
      }
      return null;
    });
  }

  ({
    List<SyncConflictRecord> records,
    Map<String, Map<String, String>> forceOverwriteExpected,
  })
  _extractConflictRecords({
    required SyncChangeSet dirty,
    required RemoteSyncPushResult pushResult,
    required DateTime detectedAt,
  }) {
    final records = <SyncConflictRecord>[];
    final forceOverwriteExpected = <String, Map<String, String>>{};

    for (final table in WorkspaceDatabaseSchema.syncableTables) {
      final dirtyRows = dirty.tables[table];
      final dirtyById = <String, Map<String, dynamic>>{
        if (dirtyRows != null)
          for (final row in dirtyRows)
            if ((row['id']?.toString() ?? '').isNotEmpty)
              row['id'].toString(): row,
      };

      final staleAcksById = <String, SyncRowAck>{};
      for (final ack in pushResult.acksByTable[table] ?? const <SyncRowAck>[]) {
        if (ack.conflictStale && ack.id.isNotEmpty) {
          staleAcksById[ack.id] = ack;
        }
      }
      for (final id in pushResult.conflictIdsByTable[table] ?? const <String>[]) {
        if (id.isNotEmpty && !staleAcksById.containsKey(id)) {
          final localUpdated = dirtyById[id]?['updated_at']?.toString() ?? '';
          staleAcksById[id] = SyncRowAck(
            id: id,
            expectedLocalUpdatedAt: localUpdated,
            conflictStale: true,
          );
        }
      }
      if (staleAcksById.isEmpty) continue;

      final forceForTable = <String, String>{};
      for (final entry in staleAcksById.entries) {
        final id = entry.key;
        final ack = entry.value;
        final snapshot = dirtyById[id];
        forceForTable[id] = ack.expectedLocalUpdatedAt.isNotEmpty
            ? ack.expectedLocalUpdatedAt
            : (snapshot?['updated_at']?.toString() ?? '');
        if (snapshot == null) continue;
        final desc = _describeConflictRow(table, snapshot);
        records.add(
          SyncConflictRecord(
            table: table,
            recordId: id,
            displayTitle: desc.title,
            localSummary: desc.summary,
            serverUpdatedAt: ack.serverUpdatedAt,
            detectedAt: detectedAt,
            localSnapshot: snapshot,
          ),
        );
      }
      if (forceForTable.isNotEmpty) {
        forceOverwriteExpected[table] = forceForTable;
      }
    }

    return (records: records, forceOverwriteExpected: forceOverwriteExpected);
  }

  void _recordConflicts(List<SyncConflictRecord> incoming) {
    if (incoming.isEmpty) return;
    final byKey = <String, SyncConflictRecord>{};
    for (final record in incoming) {
      byKey[record.key] = record;
    }
    for (final existing in _recentConflicts) {
      byKey.putIfAbsent(existing.key, () => existing);
    }
    final merged = byKey.values.toList()
      ..sort((a, b) => b.detectedAt.compareTo(a.detectedAt));
    _recentConflicts = merged.length > _maxStoredConflicts
        ? merged.sublist(0, _maxStoredConflicts)
        : merged;
  }

  ({String title, String summary}) _describeConflictRow(
    String table,
    Map<String, dynamic> row,
  ) {
    final deleted =
        (row['deleted_at']?.toString().trim().isNotEmpty ?? false);
    String clean(dynamic v) => (v ?? '').toString().trim();

    switch (table) {
      case 'semesters':
        final name = clean(row['name']);
        return (
          title: name.isEmpty ? '未命名学期' : name,
          summary: deleted ? '本机操作：删除该学期' : '开学日 ${clean(row['start_date'])}',
        );
      case 'semester_time_slots':
        final period = clean(row['period']);
        final start = clean(row['start_time']);
        final end = clean(row['end_time']);
        return (
          title: period.isEmpty ? '作息节次' : '第 $period 节',
          summary: deleted ? '本机操作：删除节次' : '$start - $end',
        );
      case 'subjects':
        final name = clean(row['name']);
        final teacher = clean(row['teacher']);
        return (
          title: name.isEmpty ? '未命名课程' : name,
          summary: deleted
              ? '本机操作：删除课程'
              : (teacher.isEmpty ? '课程信息已修改' : '教师：$teacher'),
        );
      case 'schedule_slots':
        const dayNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
        final dayInt = int.tryParse(clean(row['day']));
        final dayLabel = (dayInt != null && dayInt >= 1 && dayInt <= 7)
            ? dayNames[dayInt - 1]
            : '周${clean(row['day'])}';
        final sp = clean(row['start_period']);
        final dur = int.tryParse(clean(row['duration'])) ?? 1;
        final room = clean(row['room']);
        final endP = (int.tryParse(sp) ?? 1) + dur - 1;
        return (
          title: '$dayLabel 第$sp-$endP节',
          summary: deleted
              ? '本机操作：删除该排课'
              : (room.isEmpty ? '排课节次已修改' : '地点：$room'),
        );
      case 'task_events':
        final title = clean(row['title']);
        final kind = clean(row['kind']) == 'exam' ? '考试' : 'DDL';
        final done = row['is_done'] == 1 || row['is_done'] == true;
        return (
          title: title.isEmpty ? '未命名$kind' : title,
          summary: deleted
              ? '本机操作：删除该$kind'
              : '$kind · ${done ? '已完成' : '待办'}',
        );
      case 'course_notes':
        final title = clean(row['title']);
        return (
          title: title.isEmpty ? '未命名笔记' : title,
          summary: deleted ? '本机操作：删除笔记' : 'Markdown 笔记内容已修改',
        );
      case 'quiz_questions':
        final stem = clean(row['stem']);
        final shortStem = stem.length > 28 ? '${stem.substring(0, 28)}…' : stem;
        return (
          title: shortStem.isEmpty ? '题库题目' : shortStem,
          summary: deleted
              ? '本机操作：删除题目'
              : '章节：${clean(row['chapter']).isEmpty ? '未分章' : clean(row['chapter'])}',
        );
      case 'quiz_attempts':
        return (
          title: '刷题作答记录',
          summary: deleted
              ? '本机操作：清除作答记录'
              : '答对 ${clean(row['correct_count'])} 次 · 错题 ${clean(row['wrong_count'])} 次',
        );
      default:
        return (
          title: clean(row['id']),
          summary: deleted ? '本机操作：删除记录' : '本机存在未同步修改',
        );
    }
  }

  /// 退出云端账号（立即递增世代阻止在途同步回写，清理活跃 owner_id 与会话凭证，不删除本机离线数据）。
  Future<void> signOut() async {
    _authGeneration++;
    cancelPendingAutoSync();
    final previousAuth = _resolveAuthGateway();
    _session = null;
    _tableCursors = {};
    _recentConflicts = [];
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
