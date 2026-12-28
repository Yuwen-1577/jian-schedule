/// 同步状态：本地优先（Local-First），离线写入自动标脏，联网后增量推送至服务端。
enum SyncStatus {
  synced(0),
  dirty(1);

  const SyncStatus(this.code);
  final int code;

  static SyncStatus fromCode(int? code) {
    return code == 0 ? SyncStatus.synced : SyncStatus.dirty;
  }
}

/// 所有支持云端账号同步的实体共用的元字段。
///
/// - `ownerId == null` 表示本机未登录游客数据；登录账号后可一键认领为当前用户。
/// - `deletedAt != null` 表示软删除，确保多端同步时删除状态可正确传播。
class SyncMetadata {
  const SyncMetadata({
    this.ownerId,
    required this.createdAt,
    required this.updatedAt,
    this.serverUpdatedAt,
    this.deletedAt,
    this.syncStatus = SyncStatus.dirty,
  });

  final String? ownerId;
  final DateTime createdAt;
  final DateTime updatedAt;
  /// 服务端最近一次权威确认的 `updated_at`（Schema v8 新增，用于条件 LWW `base_updated_at`，BE-03）。
  final DateTime? serverUpdatedAt;
  final DateTime? deletedAt;
  final SyncStatus syncStatus;

  bool get isDeleted => deletedAt != null;
  bool get isDirty => syncStatus == SyncStatus.dirty;

  factory SyncMetadata.now({
    String? ownerId,
    DateTime? clock,
    DateTime? serverUpdatedAt,
    SyncStatus syncStatus = SyncStatus.dirty,
  }) {
    final ts = (clock ?? DateTime.now()).toUtc();
    return SyncMetadata(
      ownerId: ownerId,
      createdAt: ts,
      updatedAt: ts,
      serverUpdatedAt: serverUpdatedAt?.toUtc(),
      syncStatus: syncStatus,
    );
  }

  factory SyncMetadata.fromMap(Map<String, dynamic> map) {
    final now = DateTime.now().toUtc();
    final created = _parseUtc(map['created_at']) ?? now;
    final updated = _parseUtc(map['updated_at']) ?? created;
    return SyncMetadata(
      ownerId: map['owner_id'] as String?,
      createdAt: created,
      updatedAt: updated,
      serverUpdatedAt: _parseUtc(map['server_updated_at']),
      deletedAt: _parseUtc(map['deleted_at']),
      syncStatus: SyncStatus.fromCode(map['sync_status'] as int?),
    );
  }

  Map<String, dynamic> toColumns() {
    return {
      'owner_id': ownerId,
      'created_at': createdAt.toUtc().toIso8601String(),
      'updated_at': updatedAt.toUtc().toIso8601String(),
      'server_updated_at': serverUpdatedAt?.toUtc().toIso8601String(),
      'deleted_at': deletedAt?.toUtc().toIso8601String(),
      'sync_status': syncStatus.code,
    };
  }

  /// 面向远端服务端 API（Supabase / 自建后端）的 JSON 序列化，不含本地 sync_status / server_updated_at。
  Map<String, dynamic> toRemoteColumns() {
    return {
      'owner_id': ownerId,
      'created_at': createdAt.toUtc().toIso8601String(),
      'updated_at': updatedAt.toUtc().toIso8601String(),
      'deleted_at': deletedAt?.toUtc().toIso8601String(),
    };
  }

  SyncMetadata markDirty({
    String? ownerId,
    DateTime? clock,
    bool enforceMonotonic = true,
  }) {
    final now = (clock ?? DateTime.now()).toUtc();
    var nextUpdated = now;
    if (enforceMonotonic) {
      // 始终保证单调不回退（DATA-06），避免慢时钟设备编辑已同步记录后被服务端或 LWW 误判旧版本
      final floor =
          (serverUpdatedAt != null && serverUpdatedAt!.isAfter(updatedAt))
          ? serverUpdatedAt!
          : updatedAt;
      if (!nextUpdated.isAfter(floor)) {
        nextUpdated = floor.add(const Duration(milliseconds: 1));
      }
    }
    return SyncMetadata(
      ownerId: ownerId ?? this.ownerId,
      createdAt: createdAt,
      updatedAt: nextUpdated,
      serverUpdatedAt: serverUpdatedAt,
      deletedAt: deletedAt,
      syncStatus: SyncStatus.dirty,
    );
  }

  SyncMetadata markDeleted({
    DateTime? clock,
    bool enforceMonotonic = true,
  }) {
    final now = (clock ?? DateTime.now()).toUtc();
    var nextUpdated = now;
    if (enforceMonotonic) {
      final floor =
          (serverUpdatedAt != null && serverUpdatedAt!.isAfter(updatedAt))
          ? serverUpdatedAt!
          : updatedAt;
      if (!nextUpdated.isAfter(floor)) {
        nextUpdated = floor.add(const Duration(milliseconds: 1));
      }
    }
    return SyncMetadata(
      ownerId: ownerId,
      createdAt: createdAt,
      updatedAt: nextUpdated,
      serverUpdatedAt: serverUpdatedAt,
      deletedAt: nextUpdated,
      syncStatus: SyncStatus.dirty,
    );
  }

  SyncMetadata markSynced({String? ownerId, DateTime? serverUpdatedAt}) {
    final resolvedServerTs = (serverUpdatedAt ?? this.serverUpdatedAt ?? updatedAt)
        .toUtc();
    return SyncMetadata(
      ownerId: ownerId ?? this.ownerId,
      createdAt: createdAt,
      updatedAt: serverUpdatedAt?.toUtc() ?? updatedAt,
      serverUpdatedAt: resolvedServerTs,
      deletedAt: deletedAt,
      syncStatus: SyncStatus.synced,
    );
  }

  static DateTime? _parseUtc(dynamic value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value)?.toUtc();
  }
}

/// 面向云端服务器的通用增量同步变更集（按表名分组的原始行映射）。
class SyncChangeSet {
  const SyncChangeSet({
    required this.tables,
    required this.generatedAt,
  });

  final Map<String, List<Map<String, dynamic>>> tables;
  final DateTime generatedAt;

  int get totalChanges =>
      tables.values.fold<int>(0, (sum, rows) => sum + rows.length);

  bool get isEmpty => totalChanges == 0;
}
