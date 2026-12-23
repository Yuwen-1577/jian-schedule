import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/database_service.dart';
import '../theme/app_theme.dart';
import 'app_toast.dart';

/// 本地安全恢复点管理弹窗：查看导入覆盖前自动保存的最近 5 份快照，支持手动快照、一键回滚与删除。
class RestorePointsDialog extends StatefulWidget {
  const RestorePointsDialog({super.key, this.restorePointDirResolver});

  final Future<String> Function()? restorePointDirResolver;

  static Future<void> show(
    BuildContext context, {
    Future<String> Function()? restorePointDirResolver,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => RestorePointsDialog(
        restorePointDirResolver: restorePointDirResolver,
      ),
    );
  }

  @override
  State<RestorePointsDialog> createState() => _RestorePointsDialogState();
}

class _RestorePointsDialogState extends State<RestorePointsDialog> {
  List<LocalRestorePointInfo> _points = const [];
  bool _loading = true;
  bool _creating = false;
  String? _busyPath;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadPoints();
  }

  Future<void> _loadPoints() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final schedule = context.read<ScheduleProvider>();
      final items = await schedule.listLocalRestorePoints(
        restorePointDirResolver: widget.restorePointDirResolver,
      );
      if (!mounted) return;
      setState(() {
        _points = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _refreshRelatedProviders() {
    try {
      context.read<WorkspaceProvider>().refresh();
    } on ProviderNotFoundException {
      // 独立测试上下文可能未注入 WorkspaceProvider
    }
    try {
      context.read<CloudSyncProvider>().refreshPendingDirtyCount();
    } on ProviderNotFoundException {
      // 独立测试上下文可能未注入 CloudSyncProvider
    }
  }

  Future<void> _createNow() async {
    if (_creating) return;
    setState(() => _creating = true);
    try {
      final schedule = context.read<ScheduleProvider>();
      final path = await schedule.createLocalRestorePoint(
        restorePointDirResolver: widget.restorePointDirResolver,
      );
      if (!mounted) return;
      if (path == null) {
        AppToast.show(context, '当前平台不支持本地安全快照', isError: true);
      } else {
        AppToast.show(context, '已创建当前工作台的本地安全快照');
        await _loadPoints();
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '创建快照失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _confirmAndRestore(LocalRestorePointInfo point) async {
    if (_busyPath != null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认回滚至此恢复点？'),
        content: Text(
          '将把全部学期、课表、DDL、笔记与题库恢复到 ${DateFormat('yyyy-MM-dd HH:mm:ss').format(point.createdAt)} 的状态。\n\n'
          '回滚前系统会自动为当前数据先保存一份新快照，支持随时再次撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认回滚'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _busyPath = point.path);
    try {
      final schedule = context.read<ScheduleProvider>();
      await schedule.restoreFromLocalRestorePoint(
        point.path,
        restorePointDirResolver: widget.restorePointDirResolver,
      );
      if (!mounted) return;
      _refreshRelatedProviders();
      AppToast.show(context, '已回滚至所选恢复点（当前旧数据已自动另存备份）');
      await _loadPoints();
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '回滚失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _busyPath = null);
    }
  }

  Future<void> _deletePoint(LocalRestorePointInfo point) async {
    if (_busyPath != null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除此安全恢复点？'),
        content: Text(
          '将永久删除 ${DateFormat('yyyy-MM-dd HH:mm:ss').format(point.createdAt)} 的本地安全快照，删除后无法恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busyPath = point.path);
    try {
      final schedule = context.read<ScheduleProvider>();
      await schedule.deleteLocalRestorePoint(
        point.path,
        restorePointDirResolver: widget.restorePointDirResolver,
      );
      if (!mounted) return;
      AppToast.show(context, '已删除该安全恢复点');
      await _loadPoints();
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '删除失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _busyPath = null);
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.history_rounded, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '本地安全恢复点',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '每次 JSON 覆盖导入或回滚前，系统都会自动保留最近 5 份全量本地快照（含课表、DDL、笔记与题库）。',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 32),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    '加载恢复点失败：$_error',
                    style: TextStyle(color: cs.error, fontSize: 13),
                  ),
                )
              else if (_points.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Column(
                    children: [
                      Icon(
                        Icons.inventory_2_outlined,
                        size: 36,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '暂无本地恢复点',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '你可以现在手动创建一份安全快照，或在覆盖导入时自动生成。',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: _points.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final point = _points[index];
                      final busy = _busyPath == point.path;
                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: point.isValid
                                ? ws.subtleBorder
                                : cs.error.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    DateFormat(
                                      'yyyy-MM-dd HH:mm:ss',
                                    ).format(point.createdAt),
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: tabularFigureFeatures,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  _formatBytes(point.sizeBytes),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            if (!point.isValid)
                              Text(
                                point.errorMessage ?? '快照文件已损坏',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.error,
                                ),
                              )
                            else
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  _MetaPill('学期 ${point.semestersCount}'),
                                  _MetaPill('课程 ${point.subjectsCount}'),
                                  _MetaPill('排课 ${point.slotsCount}'),
                                  if (point.tasksCount > 0)
                                    _MetaPill('DDL ${point.tasksCount}'),
                                  if (point.notesCount > 0)
                                    _MetaPill('笔记 ${point.notesCount}'),
                                  if (point.questionsCount > 0)
                                    _MetaPill('题库 ${point.questionsCount}'),
                                ],
                              ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.end,
                              children: [
                                OutlinedButton(
                                  onPressed: _busyPath != null
                                      ? null
                                      : () => _deletePoint(point),
                                  child: const Text('删除'),
                                ),
                                if (point.isValid)
                                  FilledButton.tonalIcon(
                                    onPressed: _busyPath != null
                                        ? null
                                        : () => _confirmAndRestore(point),
                                    icon: busy
                                        ? const SizedBox(
                                            width: 13,
                                            height: 13,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(
                                            Icons.settings_backup_restore_rounded,
                                            size: 15,
                                          ),
                                    label: Text(busy ? '回滚中…' : '回滚至此快照'),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              const SizedBox(height: 14),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _creating || _busyPath != null
                        ? null
                        : _createNow,
                    icon: _creating
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.add_circle_outline_rounded, size: 15),
                    label: Text(_creating ? '创建中…' : '立即创建安全快照'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaPill extends StatelessWidget {
  const _MetaPill(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: cs.onSurfaceVariant,
          fontFeatures: tabularFigureFeatures,
        ),
      ),
    );
  }
}
