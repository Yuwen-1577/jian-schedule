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
    this.deletedAt,
    this.syncStatus = SyncStatus.dirty,
  });

  final String? ownerId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;
  final SyncStatus syncStatus;

  bool get isDeleted => deletedAt != null;
  bool get isDirty => syncStatus == SyncStatus.dirty;

  factory SyncMetadata.now({
    String? ownerId,
    DateTime? clock,
    SyncStatus syncStatus = SyncStatus.dirty,
  }) {
    final ts = (clock ?? DateTime.now()).toUtc();
    return SyncMetadata(
      ownerId: ownerId,
      createdAt: ts,
      updatedAt: ts,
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
      deletedAt: _parseUtc(map['deleted_at']),
      syncStatus: SyncStatus.fromCode(map['sync_status'] as int?),
    );
  }

  Map<String, dynamic> toColumns() {
    return {
      'owner_id': ownerId,
      'created_at': createdAt.toUtc().toIso8601String(),
      'updated_at': updatedAt.toUtc().toIso8601String(),
      'deleted_at': deletedAt?.toUtc().toIso8601String(),
      'sync_status': syncStatus.code,
    };
  }

  /// 面向远端服务端 API（Supabase / 自建后端）的 JSON 序列化，不含本地 sync_status。
  Map<String, dynamic> toRemoteColumns() {
    return {
      'owner_id': ownerId,
      'created_at': createdAt.toUtc().toIso8601String(),
      'updated_at': updatedAt.toUtc().toIso8601String(),
      'deleted_at': deletedAt?.toUtc().toIso8601String(),
    };
  }

  SyncMetadata markDirty({String? ownerId, DateTime? clock}) {
    final now = (clock ?? DateTime.now()).toUtc();
    // 未显式注入时钟时保证单调不回退，避免慢时钟设备编辑已同步记录后被服务端误判 conflict_stale
    final nextUpdated = clock == null && !now.isAfter(updatedAt)
        ? updatedAt.add(const Duration(milliseconds: 1))
        : now;
    return SyncMetadata(
      ownerId: ownerId ?? this.ownerId,
      createdAt: createdAt,
      updatedAt: nextUpdated,
      deletedAt: deletedAt,
      syncStatus: SyncStatus.dirty,
    );
  }

  SyncMetadata markDeleted({DateTime? clock}) {
    final now = (clock ?? DateTime.now()).toUtc();
    final nextUpdated = clock == null && !now.isAfter(updatedAt)
        ? updatedAt.add(const Duration(milliseconds: 1))
        : now;
    return SyncMetadata(
      ownerId: ownerId,
      createdAt: createdAt,
      updatedAt: nextUpdated,
      deletedAt: nextUpdated,
      syncStatus: SyncStatus.dirty,
    );
  }

  SyncMetadata markSynced({String? ownerId}) {
    return SyncMetadata(
      ownerId: ownerId ?? this.ownerId,
      createdAt: createdAt,
      updatedAt: updatedAt,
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
