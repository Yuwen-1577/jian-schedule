import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 桌面本地提醒类型。
enum ScheduledReminderKind { course, ddl, exam }

/// 单条已排期的桌面提醒项（用于调度触发与设置页可观测预览）。
@immutable
class ScheduledReminderItem {
  const ScheduledReminderItem({
    required this.key,
    required this.kind,
    required this.title,
    required this.body,
    required this.fireAt,
    this.targetTime,
    this.payload = '',
  });

  final String key;
  final ScheduledReminderKind kind;
  final String title;
  final String body;
  final DateTime fireAt;
  final DateTime? targetTime;
  final String payload;
}

typedef DesktopReminderDispatcher =
    Future<bool> Function(ScheduledReminderItem item);

/// 纯 Dart Windows 桌面提醒调度器：
/// - 同时管理课前提醒与 DDL / 考试提醒；
/// - 周期轮询 + 防重复触发 + 休眠唤醒宽限窗口（默认 5 分钟，避免积压旧提醒轰炸）；
/// - 暴露 `upcomingNotifier` 供设置面板实时展示即将触发的提醒。
class DesktopReminderScheduler {
  DesktopReminderScheduler({
    required DesktopReminderDispatcher dispatcher,
    DateTime Function()? nowProvider,
    this.pollInterval = const Duration(seconds: 30),
    this.graceWindow = const Duration(minutes: 5),
    this.allowTimerInTests = false,
  }) : _dispatcher = dispatcher,
       _nowProvider = nowProvider ?? DateTime.now;

  final DesktopReminderDispatcher _dispatcher;
  final DateTime Function() _nowProvider;
  final Duration pollInterval;
  final Duration graceWindow;
  final bool allowTimerInTests;

  final ValueNotifier<List<ScheduledReminderItem>> upcomingNotifier =
      ValueNotifier<List<ScheduledReminderItem>>(const []);

  List<ScheduledReminderItem> _courseItems = const [];
  List<ScheduledReminderItem> _taskItems = const [];
  final Map<String, DateTime> _firedKeys = <String, DateTime>{};
  Timer? _timer;
  bool _enabled = true;
  bool _checking = false;
  bool _disposed = false;
  int _firedCount = 0;
  DateTime? _lastCheckedAt;
  String? _lastError;

  bool get enabled => _enabled;
  bool get isRunning => _timer?.isActive ?? false;
  int get firedCount => _firedCount;
  DateTime? get lastCheckedAt => _lastCheckedAt;
  String? get lastError => _lastError;
  List<ScheduledReminderItem> get upcomingReminders => upcomingNotifier.value;

  void start() {
    if (_disposed || (_timer != null && _timer!.isActive)) return;
    if (!allowTimerInTests &&
        !kReleaseMode &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(checkAndFireDueReminders());
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (_enabled) {
      start();
    } else {
      stop();
    }
    _rebuildUpcoming(_nowProvider());
  }

  void setCourseReminders(List<ScheduledReminderItem> items) {
    _courseItems = List<ScheduledReminderItem>.unmodifiable(items);
    _rebuildUpcoming(_nowProvider());
    if (_enabled && isRunning) {
      unawaited(checkAndFireDueReminders());
    }
  }

  void setTaskReminders(List<ScheduledReminderItem> items) {
    _taskItems = List<ScheduledReminderItem>.unmodifiable(items);
    _rebuildUpcoming(_nowProvider());
    if (_enabled && isRunning) {
      unawaited(checkAndFireDueReminders());
    }
  }

  void clearCourseReminders() {
    _courseItems = const [];
    _rebuildUpcoming(_nowProvider());
  }

  void clearTaskReminders() {
    _taskItems = const [];
    _rebuildUpcoming(_nowProvider());
  }

  void cancelByPayload(String payload) {
    if (payload.isEmpty) return;
    _courseItems = _courseItems
        .where((item) => item.payload != payload)
        .toList(growable: false);
    _taskItems = _taskItems
        .where((item) => item.payload != payload)
        .toList(growable: false);
    _rebuildUpcoming(_nowProvider());
  }

  void clearAll() {
    _courseItems = const [];
    _taskItems = const [];
    _firedKeys.clear();
    _rebuildUpcoming(_nowProvider());
  }

  /// 扫描当前全部提醒计划并触发已到点（且在宽限窗口内）的桌面通知。
  Future<int> checkAndFireDueReminders({DateTime? now}) async {
    if (_disposed || _checking) return 0;
    _checking = true;
    final current = now ?? _nowProvider();
    _lastCheckedAt = current;
    var dispatched = 0;

    try {
      _pruneOldFiredKeys(current);
      if (!_enabled) {
        _rebuildUpcoming(current);
        return 0;
      }

      final combined = _combinedSorted();
      for (final item in combined) {
        if (_disposed) break;
        if (_firedKeys.containsKey(item.key)) continue;
        if (item.fireAt.isAfter(current)) continue;

        final lateness = current.difference(item.fireAt);
        if (lateness > graceWindow) {
          // 超过休眠宽限期的过期提醒静默标记，避免开机/唤醒后轰炸旧通知
          _firedKeys[item.key] = current;
          continue;
        }

        try {
          final delivered = await _dispatcher(item);
          if (_disposed) break;
          if (delivered) {
            _firedKeys[item.key] = current;
            _firedCount++;
            dispatched++;
            _lastError = null;
          }
        } catch (e) {
          _lastError = '$e';
          debugPrint('DesktopReminderScheduler dispatch failed: $e');
        }
      }
      _rebuildUpcoming(current);
      return dispatched;
    } finally {
      _checking = false;
    }
  }

  List<ScheduledReminderItem> _combinedSorted() {
    final all = <ScheduledReminderItem>[..._courseItems, ..._taskItems];
    all.sort((a, b) {
      final cmp = a.fireAt.compareTo(b.fireAt);
      return cmp != 0 ? cmp : a.key.compareTo(b.key);
    });
    return all;
  }

  void _rebuildUpcoming(DateTime now) {
    if (_disposed) return;
    final cutoff = now.subtract(graceWindow);
    final upcoming = _combinedSorted()
        .where(
          (item) =>
              !_firedKeys.containsKey(item.key) &&
              !item.fireAt.isBefore(cutoff),
        )
        .toList(growable: false);
    upcomingNotifier.value = upcoming;
  }

  void _pruneOldFiredKeys(DateTime now) {
    final expireBefore = now.subtract(const Duration(hours: 24));
    _firedKeys.removeWhere((_, firedAt) => firedAt.isBefore(expireBefore));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    stop();
    upcomingNotifier.dispose();
  }
}
