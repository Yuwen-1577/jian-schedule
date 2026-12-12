import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest.dart' as tz;
import '../models/course.dart';
import '../models/time_slot.dart';
import '../models/workspace/task_event.dart';
import '../utils/constants.dart';
import '../widgets/desktop_window_bar.dart';
import 'desktop_reminder_scheduler.dart';

@immutable
class CourseReminderPlan {
  const CourseReminderPlan({
    required this.id,
    required this.course,
    required this.week,
    required this.reminderTime,
  });

  final int id;
  final Course course;
  final int week;
  final DateTime reminderTime;
}

@immutable
class TaskReminderPlan {
  const TaskReminderPlan({
    required this.id,
    required this.task,
    required this.reminderTime,
  });

  final int id;
  final TaskEvent task;
  final DateTime reminderTime;
}

/// 纯函数：为未完成的 DDL 与考试生成有序、受配额限制的提醒计划。
@visibleForTesting
List<TaskReminderPlan> buildTaskReminderPlans({
  required List<TaskEvent> tasks,
  required DateTime now,
  int maxPendingNotifications = 64,
}) {
  if (maxPendingNotifications <= 0) return const [];
  final candidates = <TaskReminderPlan>[];

  for (final task in tasks) {
    if (task.isDone || task.sync.isDeleted) continue;
    final minutes = task.reminderMinutesBefore;
    if (minutes <= 0) continue;
    final reminderTime = task.dueAt.subtract(Duration(minutes: minutes));
    if (reminderTime.isBefore(now)) continue;
    candidates.add(
      TaskReminderPlan(
        id: 0,
        task: task,
        reminderTime: reminderTime,
      ),
    );
  }

  candidates.sort((a, b) {
    final byTime = a.reminderTime.compareTo(b.reminderTime);
    return byTime != 0 ? byTime : a.task.id.compareTo(b.task.id);
  });

  final usedIds = <int>{};
  final plans = <TaskReminderPlan>[];
  for (final candidate in candidates.take(maxPendingNotifications)) {
    var id = stableId('task:${candidate.task.id}');
    while (!usedIds.add(id)) {
      id = (id + 1) & 0x7fffffff;
    }
    plans.add(
      TaskReminderPlan(
        id: id,
        task: candidate.task,
        reminderTime: candidate.reminderTime,
      ),
    );
  }
  return plans;
}

/// Builds a chronological, bounded list of reminders for the rest of a term.
/// Keeping this calculation pure makes semester boundaries and platform limits
/// testable without invoking a platform notification channel.
@visibleForTesting
List<CourseReminderPlan> buildCourseReminderPlans({
  required List<Course> courses,
  required List<TimeSlot> timeSlots,
  required DateTime semesterStart,
  required DateTime now,
  required int maxPendingNotifications,
}) {
  if (maxPendingNotifications <= 0) return const [];

  final slotsByPeriod = {for (final slot in timeSlots) slot.period: slot};
  final semesterDate = DateTime(
    semesterStart.year,
    semesterStart.month,
    semesterStart.day,
  );
  final candidates = <CourseReminderPlan>[];

  for (final course in courses) {
    if (course.reminderMinutesBefore <= 0 ||
        course.day < DateTime.monday ||
        course.day > DateTime.sunday) {
      continue;
    }

    final slot = slotsByPeriod[course.startPeriod];
    if (slot == null) continue;
    final timeParts = slot.startTime.split(':');
    if (timeParts.length != 2) continue;
    final hour = int.tryParse(timeParts[0]);
    final minute = int.tryParse(timeParts[1]);
    if (hour == null ||
        minute == null ||
        hour < 0 ||
        hour > 23 ||
        minute < 0 ||
        minute > 59) {
      continue;
    }

    for (final week in course.activeWeeks.toSet()) {
      if (week < 1 || week > maxWeekCount) continue;
      final courseDate = semesterDate.add(
        Duration(days: (week - 1) * 7 + course.day - 1),
      );
      final classTime = DateTime(
        courseDate.year,
        courseDate.month,
        courseDate.day,
        hour,
        minute,
      );
      final reminderTime = classTime.subtract(
        Duration(minutes: course.reminderMinutesBefore),
      );
      if (reminderTime.isBefore(now)) continue;
      candidates.add(
        CourseReminderPlan(
          id: 0,
          course: course,
          week: week,
          reminderTime: reminderTime,
        ),
      );
    }
  }

  candidates.sort((a, b) {
    final byTime = a.reminderTime.compareTo(b.reminderTime);
    if (byTime != 0) return byTime;
    final byCourse = a.course.id.compareTo(b.course.id);
    return byCourse != 0 ? byCourse : a.week.compareTo(b.week);
  });

  final usedIds = <int>{};
  final plans = <CourseReminderPlan>[];
  for (final candidate in candidates.take(maxPendingNotifications)) {
    var id = stableId('${candidate.course.id}@${candidate.week}');
    while (!usedIds.add(id)) {
      id = (id + 1) & 0x7fffffff;
    }
    plans.add(
      CourseReminderPlan(
        id: id,
        course: candidate.course,
        week: candidate.week,
        reminderTime: candidate.reminderTime,
      ),
    );
  }
  return plans;
}

/// 课程提醒通知服务
/// 封装 flutter_local_notifications，提供课程提醒的调度和管理
class NotificationService {
  static final NotificationService _instance = NotificationService._();
  factory NotificationService() => _instance;
  NotificationService._();

  // Samsung devices reject apps with 500 or more alarms. Reserve headroom for
  // task reminders (up to 64) and plugin alarms so total pending stays < 500.
  static const int androidPendingLimit = 400;
  // Apple platforms retain at most 64 pending local notifications per app.
  static const int darwinPendingLimit = 64;
  // Windows in-process desktop reminder scheduler has no OS alarm cap.
  static const int desktopPendingLimit = 128;

  /// 当前运行平台是否支持本地推送提醒（Android / iOS / macOS / Windows 桌面）。
  static bool get isSupportedPlatform =>
      !kIsWeb &&
      (Platform.isAndroid ||
          Platform.isIOS ||
          Platform.isMacOS ||
          Platform.isWindows);

  static bool get isWindowsDesktop => !kIsWeb && Platform.isWindows;

  /// 不同平台下 DDL/考试提醒的默认安全上限（为课程提醒留出余量）。
  static int get defaultTaskPendingLimit =>
      (!kIsWeb && (Platform.isAndroid || Platform.isWindows)) ? 64 : 24;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  DesktopReminderScheduler? _desktopScheduler;
  bool _initialized = false;
  bool _desktopRemindersEnabled = true;
  String? _lastScheduleError;

  bool get isInitialized => _initialized;
  bool get desktopRemindersEnabled => _desktopRemindersEnabled;
  String? get lastScheduleError => _lastScheduleError;

  ValueListenable<List<ScheduledReminderItem>>
      get upcomingRemindersListenable =>
          _ensureDesktopScheduler().upcomingNotifier;

  List<ScheduledReminderItem> get upcomingReminders =>
      _ensureDesktopScheduler().upcomingReminders;

  DesktopReminderScheduler _ensureDesktopScheduler() {
    return _desktopScheduler ??= DesktopReminderScheduler(
      dispatcher: (item) => DesktopWindowService.instance
          .showDesktopNotification(title: item.title, body: item.body),
    )..setEnabled(_desktopRemindersEnabled);
  }

  /// 开关 Windows 桌面本地提醒（立即启停后台轮询并刷新预览）。
  void setDesktopRemindersEnabled(bool enabled) {
    _desktopRemindersEnabled = enabled;
    _desktopScheduler?.setEnabled(enabled);
  }

  /// 发送一条即时测试提醒（Windows 端触发系统托盘通知）。
  Future<bool> sendTestNotification() async {
    if (isWindowsDesktop) {
      return DesktopWindowService.instance.showDesktopNotification(
        title: '简课表 · 桌面提醒测试',
        body: '课前与 DDL / 考试到点提醒已就绪，开启最小化到托盘后可在后台持续提醒。',
      );
    }
    return false;
  }

  /// 初始化通知服务
  Future<bool> initialize() async {
    if (_initialized) return true;

    if (isWindowsDesktop) {
      final scheduler = _ensureDesktopScheduler();
      scheduler.setEnabled(_desktopRemindersEnabled);
      if (_desktopRemindersEnabled) {
        scheduler.start();
      }
      _initialized = true;
      return true;
    }

    // 初始化时区数据
    tz.initializeTimeZones();
    try {
      final localTimezone = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(localTimezone.identifier));
    } catch (e) {
      debugPrint('获取设备时区失败，将使用 UTC: $e');
    }

    // Android 初始化
    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );

    // iOS 初始化
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );

    const settings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
      macOS: iosSettings,
    );

    _initialized =
        await _plugin.initialize(
          settings,
          onDidReceiveNotificationResponse: _onNotificationTapped,
        ) ??
        false;

    // 请求 Android 13+ 权限
    await _requestPermissions();

    return _initialized;
  }

  /// 请求通知权限
  Future<void> _requestPermissions() async {
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android != null) {
      await android.requestNotificationsPermission();
    }
  }

  /// 通知点击回调
  void _onNotificationTapped(NotificationResponse response) {
    // 打开 app 即可，不需要特殊处理
    debugPrint('Notification tapped: ${response.payload}');
  }

  /// Schedules the nearest future reminders across the remaining semester.
  Future<void> scheduleFutureReminders({
    required List<Course> courses,
    required List<TimeSlot> timeSlots,
    required DateTime semesterStart,
    required int maxPendingNotifications,
  }) async {
    if (!_initialized) return;

    final now = DateTime.now();
    final plans = buildCourseReminderPlans(
      courses: courses,
      timeSlots: timeSlots,
      semesterStart: semesterStart,
      now: now,
      maxPendingNotifications: maxPendingNotifications,
    );

    final desktopItems = plans
        .map((plan) {
          final course = plan.course;
          final body = course.room.isNotEmpty
              ? '${course.room}${course.teacher.isNotEmpty ? " · ${course.teacher}" : ""}'
              : (course.teacher.isNotEmpty ? course.teacher : '准备上课');
          return ScheduledReminderItem(
            key:
                'course:${course.id}@${plan.week}@${plan.reminderTime.millisecondsSinceEpoch}',
            kind: ScheduledReminderKind.course,
            title: '${course.name} · ${course.reminderMinutesBefore}分钟后上课',
            body: body,
            fireAt: plan.reminderTime,
            targetTime: plan.reminderTime.add(
              Duration(minutes: course.reminderMinutesBefore),
            ),
            payload: course.id,
          );
        })
        .toList(growable: false);
    _ensureDesktopScheduler().setCourseReminders(desktopItems);

    if (isWindowsDesktop) {
      _lastScheduleError = null;
      return;
    }

    await _cancelCourseRemindersOnly();

    String? firstError;
    int scheduledCount = 0;
    for (final plan in plans) {
      final course = plan.course;
      final body = course.room.isNotEmpty
          ? '${course.room}${course.teacher.isNotEmpty ? " · ${course.teacher}" : ""}'
          : (course.teacher.isNotEmpty ? course.teacher : '准备上课');

      try {
        await _plugin.zonedSchedule(
          plan.id,
          '${course.name} - ${course.reminderMinutesBefore}分钟后上课',
          body,
          tz.TZDateTime.from(plan.reminderTime, tz.local),
          const NotificationDetails(
            android: AndroidNotificationDetails(
              'course_reminder',
              '课程提醒',
              channelDescription: '上课前自动提醒',
              importance: Importance.high,
              priority: Priority.high,
              icon: '@mipmap/ic_launcher',
            ),
            iOS: DarwinNotificationDetails(
              presentAlert: true,
              presentBadge: true,
              presentSound: true,
            ),
            macOS: DarwinNotificationDetails(
              presentAlert: true,
              presentBadge: true,
              presentSound: true,
            ),
          ),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: course.id,
        );
        scheduledCount++;
      } catch (e) {
        firstError ??= '部分课程提醒排程失败：$e';
        debugPrint('Course reminder schedule error (id=${plan.id}): $e');
      }
    }

    _lastScheduleError = firstError;
    debugPrint(
      'Scheduled $scheduledCount/${plans.length} future course reminders '
      '(limit: $maxPendingNotifications)',
    );
  }

  /// 为当前学期的未完成 DDL 与考试安排本地提醒（使用独立频道与 payload 前缀，不冲掉课程提醒）。
  Future<void> scheduleTaskReminders({
    required List<TaskEvent> tasks,
    int maxPendingNotifications = 64,
  }) async {
    if (!_initialized) return;

    final plans = buildTaskReminderPlans(
      tasks: tasks,
      now: DateTime.now(),
      maxPendingNotifications: maxPendingNotifications,
    );

    final desktopItems = plans
        .map((plan) {
          final task = plan.task;
          final prefix = task.kind == TaskEventKind.exam ? '考试提醒' : 'DDL 提醒';
          final leadLabel = task.reminderMinutesBefore >= 60
              ? '${(task.reminderMinutesBefore / 60).round()}小时后'
              : '${task.reminderMinutesBefore}分钟后';
          final bodyParts = <String>[
            if (task.location.trim().isNotEmpty) '地点：${task.location.trim()}',
            if (task.note.trim().isNotEmpty) task.note.trim(),
          ];
          return ScheduledReminderItem(
            key:
                'task:${task.id}@${plan.reminderTime.millisecondsSinceEpoch}',
            kind: task.kind == TaskEventKind.exam
                ? ScheduledReminderKind.exam
                : ScheduledReminderKind.ddl,
            title: '$prefix · ${task.title}（$leadLabel）',
            body: bodyParts.isEmpty ? '请及时处理该项日程' : bodyParts.join(' · '),
            fireAt: plan.reminderTime,
            targetTime: task.dueAt,
            payload: 'task:${task.id}',
          );
        })
        .toList(growable: false);
    _ensureDesktopScheduler().setTaskReminders(desktopItems);

    if (isWindowsDesktop) {
      _lastScheduleError = null;
      return;
    }

    await _cancelTaskRemindersOnly();

    String? firstError;
    int scheduledCount = 0;
    for (final plan in plans) {
      final task = plan.task;
      final prefix = task.kind == TaskEventKind.exam ? '考试提醒' : 'DDL 提醒';
      final leadLabel = task.reminderMinutesBefore >= 60
          ? '${(task.reminderMinutesBefore / 60).round()}小时后'
          : '${task.reminderMinutesBefore}分钟后';
      final bodyParts = <String>[
        if (task.location.trim().isNotEmpty) '地点：${task.location.trim()}',
        if (task.note.trim().isNotEmpty) task.note.trim(),
      ];
      final body = bodyParts.isEmpty ? '请及时处理该项日程' : bodyParts.join(' · ');

      try {
        await _plugin.zonedSchedule(
          plan.id,
          '$prefix · ${task.title}（$leadLabel）',
          body,
          tz.TZDateTime.from(plan.reminderTime, tz.local),
          const NotificationDetails(
            android: AndroidNotificationDetails(
              'task_ddl_reminder',
              'DDL 与考试提醒',
              channelDescription: '作业截止与考试前自动提醒',
              importance: Importance.high,
              priority: Priority.high,
              icon: '@mipmap/ic_launcher',
            ),
            iOS: DarwinNotificationDetails(
              presentAlert: true,
              presentBadge: true,
              presentSound: true,
            ),
            macOS: DarwinNotificationDetails(
              presentAlert: true,
              presentBadge: true,
              presentSound: true,
            ),
          ),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: 'task:${task.id}',
        );
        scheduledCount++;
      } catch (e) {
        firstError ??= '部分任务提醒排程失败：$e';
        debugPrint('Task reminder schedule error (id=${plan.id}): $e');
      }
    }

    _lastScheduleError = firstError;
    debugPrint(
      'Scheduled $scheduledCount/${plans.length} future task/exam reminders',
    );
  }

  Future<void> _cancelCourseRemindersOnly() async {
    final pending = await _plugin.pendingNotificationRequests();
    for (final request in pending) {
      if (!(request.payload?.startsWith('task:') ?? false)) {
        await _plugin.cancel(request.id);
      }
    }
  }

  Future<void> _cancelTaskRemindersOnly() async {
    final pending = await _plugin.pendingNotificationRequests();
    for (final request in pending) {
      if (request.payload?.startsWith('task:') ?? false) {
        await _plugin.cancel(request.id);
      }
    }
  }

  /// 取消所有通知
  Future<void> cancelAll() async {
    if (!_initialized) return;
    _desktopScheduler?.clearAll();
    if (isWindowsDesktop) return;
    await _plugin.cancelAll();
  }

  /// 取消指定课程的通知
  Future<void> cancelForCourse(String courseId) async {
    if (!_initialized) return;
    _desktopScheduler?.cancelByPayload(courseId);
    if (isWindowsDesktop) return;
    final pending = await _plugin.pendingNotificationRequests();
    for (final request in pending) {
      if (request.payload == courseId) {
        await _plugin.cancel(request.id);
      }
    }
  }

  /// 检查通知权限状态
  Future<bool> areNotificationsEnabled() async {
    if (!_initialized) return false;
    if (isWindowsDesktop) return _desktopRemindersEnabled;
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android != null) {
      return await android.areNotificationsEnabled() ?? false;
    }
    return true; // 其他平台默认可用
  }
}
