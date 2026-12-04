import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  static const _prefCursorKey = 'cloud_sync_cursor_v1';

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
  int _pendingDirtyCount = 0;
  String? _lastError;
  bool _disposed = false;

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

    final rawSession = _prefs == null
        ? ''
        : await _secureStorage.read(_prefs!, _prefSessionKey);
    if (rawSession.isNotEmpty) {
      try {
        final map = jsonDecode(rawSession) as Map<String, dynamic>;
        final token = (map['accessToken'] ?? '').toString();
        final userId = (map['userId'] ?? '').toString();
        if (token.isNotEmpty && userId.isNotEmpty) {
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
        }
      } catch (_) {
        await _prefs?.remove(_prefSessionKey);
      }
    }

    final rawCursor = _prefs?.getString(_prefCursorKey);
    if (rawCursor != null && rawCursor.isNotEmpty) {
      _lastCursor = DateTime.tryParse(rawCursor)?.toUtc();
      _lastSyncedAt = _lastCursor?.toLocal();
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
    _supabaseUrl = nextUrl;
    _supabaseAnonKey = nextKey;
    _safeNotify();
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

  /// 登录账号 → 自动认领当前设备所有本地离线数据 → 立即执行一次双向同步。
  Future<CloudSyncSummary> signIn({
    required String email,
    required String password,
    VoidCallback? onDataMerged,
  }) async {
    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      final auth = _resolveAuthGateway();
      final session = await auth.signInWithPassword(
        email: email,
        password: password,
      );
      await _persistSession(session);
      await _db.claimLocalDataForOwner(session.userId);
      return await syncNow(onDataMerged: onDataMerged);
    } catch (e) {
      _lastError = e.toString();
      _status = _session == null
          ? CloudSyncStatus.offlineLocal
          : CloudSyncStatus.error;
      _safeNotify();
      rethrow;
    }
  }

  /// 注册新账号并自动认领离线数据与同步。
  Future<CloudSyncSummary> signUp({
    required String email,
    required String password,
    VoidCallback? onDataMerged,
  }) async {
    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      final auth = _resolveAuthGateway();
      final session = await auth.signUpWithPassword(
        email: email,
        password: password,
      );
      await _persistSession(session);
      await _db.claimLocalDataForOwner(session.userId);
      return await syncNow(onDataMerged: onDataMerged);
    } catch (e) {
      _lastError = e.toString();
      _status = _session == null
          ? CloudSyncStatus.offlineLocal
          : CloudSyncStatus.error;
      _safeNotify();
      rethrow;
    }
  }

  /// 执行一次完整的「令牌自动续期 → 推送本地脏数据 → 拉取远端增量 → LWW 合并」双向同步。
  Future<CloudSyncSummary> syncNow({VoidCallback? onDataMerged}) async {
    var activeSession = _session;
    if (activeSession == null) {
      throw const CloudServerException('请先登录账号后再执行云端同步');
    }

    _lastError = null;
    _status = CloudSyncStatus.syncing;
    _safeNotify();

    try {
      // 如 Access Token 已过期且持有 refreshToken，自动静默续期
      if (activeSession.isExpired &&
          (activeSession.refreshToken?.isNotEmpty ?? false)) {
        final auth = _resolveAuthGateway();
        if (auth is SupabaseAuthGateway) {
          final refreshed = await auth.refreshSession(
            activeSession.refreshToken!,
          );
          await _persistSession(refreshed);
          activeSession = refreshed;
        }
      }

      final syncGateway = _resolveSyncGateway();

      // 1. 收集并推送本地脏记录（严格父→子外键顺序）
      final dirty = await _db.collectDirtyChanges(ownerId: activeSession.userId);
      var pushedCount = 0;
      if (!dirty.isEmpty) {
        final confirmedIds = await syncGateway.pushChanges(
          session: activeSession,
          changeSet: dirty,
        );
        await _db.markRowsSynced(confirmedIds);
        for (final ids in confirmedIds.values) {
          pushedCount += ids.length;
        }
      }

      // 2. 拉取远端自上次游标之后的增量变更（含软删除墓碑）
      final pullResult = await syncGateway.pullChanges(
        session: activeSession,
        since: _lastCursor,
      );

      // 3. 按父→子拓扑顺序执行 LWW 合并落库
      final pulledCount = await _db.applyRemoteChanges(pullResult.tables);

      _lastCursor = pullResult.serverCursor.toUtc();
      _lastSyncedAt = DateTime.now();
      await _prefs?.setString(_prefCursorKey, _lastCursor!.toIso8601String());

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
      _lastError = e.toString();
      _status = CloudSyncStatus.error;
      _safeNotify();
      rethrow;
    }
  }

  /// 退出云端账号（仅断开同步凭证，不删除用户本地离线数据）。
  Future<void> signOut() async {
    try {
      await _resolveAuthGateway().signOut();
    } catch (_) {}
    _session = null;
    _lastCursor = null;
    _lastSyncedAt = null;
    _lastError = null;
    _status = CloudSyncStatus.offlineLocal;
    await _prefs?.remove(_prefSessionKey);
    await _prefs?.remove(_prefCursorKey);
    _safeNotify();
  }

  Future<void> _persistSession(AuthSession session) async {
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
      }),
    );
  }
}
