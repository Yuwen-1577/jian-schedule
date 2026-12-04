import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../models/ai/ai_action_plan.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import 'database_service.dart';
import 'notification_service.dart';

/// 全局 AI 预览计划的原子写入、一键撤销与跨 Provider / 云同步 / 提醒联动协调器。
class AiCommitCoordinator {
  AiCommitCoordinator._();

  static Future<AiCommitResult> commit({
    required BuildContext context,
    required AiActionPlan plan,
    DatabaseService? db,
  }) async {
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    final cloud = _tryReadCloud(context);
    final service = db ?? DatabaseService();

    final result = await service.applyAiActionPlan(
      plan,
      ownerId: cloud?.session?.userId,
    );

    if (result.totalApplied > 0 && !result.undoSnapshot.isEmpty) {
      AiUndoHistory.instance.record(result.undoSnapshot);
    }

    if (result.createdSemesterId != null) {
      await schedule.loadData();
      await schedule.switchSet(result.createdSemesterId!);
    } else if (result.touchedScheduleTables) {
      await schedule.loadData();
    } else {
      await workspace.refresh();
    }

    await cloud?.refreshPendingDirtyCount();
    await _syncTaskNotificationsIfAndroid(workspace);
    return result;
  }

  static Future<AiUndoResult> undo({
    required BuildContext context,
    required AiUndoSnapshot snapshot,
    DatabaseService? db,
  }) async {
    if (snapshot.isEmpty) {
      return const AiUndoResult(revertedCount: 0, skippedModifiedCount: 0);
    }
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    final cloud = _tryReadCloud(context);
    final service = db ?? DatabaseService();

    final undoResult = await service.rollbackAiUndoSnapshot(snapshot);
    AiUndoHistory.instance.clearIfMatches(snapshot);

    final touchedSchedule =
        snapshot.createdSemesterId != null ||
        snapshot.createdSubjectIds.isNotEmpty ||
        snapshot.createdSlotIds.isNotEmpty ||
        snapshot.previousSubjectRows.isNotEmpty ||
        snapshot.previousSlotRows.isNotEmpty;

    if (snapshot.createdSemesterId != null &&
        snapshot.previousActiveSemesterId != null) {
      await schedule.loadData();
      final stillExists = await service.getSemester(
        snapshot.createdSemesterId!,
      );
      if (stillExists == null) {
        await schedule.switchSet(snapshot.previousActiveSemesterId!);
      }
    } else if (touchedSchedule) {
      await schedule.loadData();
    } else {
      await workspace.refresh();
    }

    await cloud?.refreshPendingDirtyCount();
    await _syncTaskNotificationsIfAndroid(workspace);
    return undoResult;
  }

  static CloudSyncProvider? _tryReadCloud(BuildContext context) {
    try {
      return context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  static Future<void> _syncTaskNotificationsIfAndroid(
    WorkspaceProvider workspace,
  ) async {
    if (kIsWeb ||
        !Platform.isAndroid ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    try {
      await NotificationService().scheduleTaskReminders(tasks: workspace.tasks);
    } catch (_) {}
  }
}
