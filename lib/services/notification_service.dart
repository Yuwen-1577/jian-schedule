import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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

/// 通知 ID 命名空间隔离掩码：
/// - 课程提醒：bit 30 = 0 (`0x00000000..0x3FFFFFFF`)
/// - 任务/DDL 提醒：bit 30 = 1 (`0x40000000..0x7FFFFFFF`)
/// 彻底避免跨类型哈希碰撞导致彼此覆盖或错误取消。
@visibleForTesting
const int courseNotificationIdMask = 0x3fffffff;

@visibleForTesting
const int taskNotificationIdFlag = 0x40000000;

@visibleForTesting
int normalizeCourseNotificationId(int raw) => raw & courseNotificationIdMask;

@visibleForTesting
int normalizeTaskNotificationId(int raw) =>
    (raw & courseNotificationIdMask) | taskNotificationIdFlag;

/// 根据是否具备精确闹钟权限选择 Android 排程模式：
/// 已授权时优先 `exactAllowWhileIdle` 以确保课前与考试提醒准点送达；
/// 未授权时优雅降级为 `inexactAllowWhileIdle`，避免抛出异常或丢弃提醒。
@visibleForTesting
AndroidScheduleMode selectAndroidScheduleMode({
  required bool canScheduleExactAlarms,
}) {
  return canScheduleExactAlarms
      ? AndroidScheduleMode.exactAllowWhileIdle
      : AndroidScheduleMode.inexactAllowWhileIdle;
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
    var id = normalizeTaskNotificationId(stableId('task:${candidate.task.id}'));
    while (!usedIds.add(id)) {
      id = normalizeTaskNotificationId(id + 1);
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
      if (week < 1 || week > maxAllowedSemesterWeeks) continue;
      // IO-03：纯日历加天，免疫夏令时 23/25 小时日偏移
      final courseDate = addCalendarDays(
        semesterDate,
        (week - 1) * 7 + course.day - 1,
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
    var id = normalizeCourseNotificationId(
      stableId('${candidate.course.id}@${candidate.week}'),
    );
    while (!usedIds.add(id)) {
      id = normalizeCourseNotificationId(id + 1);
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
  // Apple platforms retain at most 64 pending local notifications per app
  // across ALL types: reserve 40 for courses + 24 for DDL/exams = 64 total.
  static const int darwinPendingLimit = 40;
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

  /// 不同平台下课程提醒的默认安全上限（与 DDL/考试提醒共享平台配额，不超系统限制）。
  static int get defaultCoursePendingLimit {
    if (kIsWeb) return 0;
    if (Platform.isAndroid) return androidPendingLimit;
    if (Platform.isWindows) return desktopPendingLimit;
    return darwinPendingLimit;
  }

  /// 不同平台下 DDL/考试提醒的默认安全上限（为课程提醒留出余量）。
  static int get defaultTaskPendingLimit =>
      (!kIsWeb && (Platform.isAndroid || Platform.isWindows)) ? 64 : 24;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  final StreamController<String> _tapController =
      StreamController<String>.broadcast();
  DesktopReminderScheduler? _desktopScheduler;
  bool _initialized = false;
  bool _tzDatabaseLoaded = false;
  bool _desktopRemindersEnabled = true;
  bool _initialLaunchPayloadConsumed = false;
  Future<bool>? _initFuture;
  Future<void>? _courseScheduleQueue;
  int _courseScheduleGen = 0;
  Future<void>? _taskScheduleQueue;
  int _taskScheduleGen = 0;
  String? _lastScheduleError;

  static const String _androidSmallIcon = '@drawable/ic_stat_schedule';
  static const MethodChannel _systemSettingsChannel = MethodChannel(
    'com.suda.yzune.class_schedule/system_settings',
  );

  bool get isInitialized => _initialized;
  bool get desktopRemindersEnabled => _desktopRemindersEnabled;
  String? get lastScheduleError => _lastScheduleError;

  /// 通知点击事件流（payload 为 `courseId` 或 `task:<taskId>`），供 UI 路由至对应课程/待办。
  Stream<String> get tapStream => _tapController.stream;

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

  /// 发送一条即时测试提醒（Windows 触发系统托盘通知；Android/iOS/macOS 触发本地测试通知）。
  Future<bool> sendTestNotification() async {
    if (isWindowsDesktop) {
      return DesktopWindowService.instance.showDesktopNotification(
        title: '简课表 · 桌面提醒测试',
        body: '课前与 DDL / 考试到点提醒已就绪，开启最小化到托盘后可在后台持续提醒。',
      );
    }
    if (!isSupportedPlatform) return false;
    if (!_initialized) {
      await initialize(requestPermissionsImmediately: true);
    }
    if (!_initialized) return false;
    try {
      await _plugin.show(
        normalizeCourseNotificationId(0x3ffffff0),
        '简课表 · 提醒测试',
        '课程与 DDL / 考试到点提醒已就绪，点击可返回简课表。',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'course_reminder',
            '课程提醒',
            channelDescription: '上课前自动提醒',
            importance: Importance.high,
            priority: Priority.high,
            icon: _androidSmallIcon,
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
        payload: 'test:ping',
      );
      return true;
    } catch (e) {
      debugPrint('sendTestNotification failed: $e');
      return false;
    }
  }

  /// 初始化通知服务（幂等防并发；移动端可在首帧后调用以避免阻塞冷启动）。
  Future<bool> initialize({bool requestPermissionsImmediately = false}) async {
    if (_initialized) return true;
    final inFlight = _initFuture;
    if (inFlight != null) return inFlight;

    final future = _initializeInternal(
      requestPermissionsImmediately: requestPermissionsImmediately,
    );
    _initFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_initFuture, future)) {
        _initFuture = null;
      }
    }
  }

  Future<bool> _initializeInternal({
    required bool requestPermissionsImmediately,
  }) async {
    if (isWindowsDesktop) {
      final scheduler = _ensureDesktopScheduler();
      scheduler.setEnabled(_desktopRemindersEnabled);
      if (_desktopRemindersEnabled) {
        scheduler.start();
      }
      _initialized = true;
      return true;
    }

    // 初始化时区数据并同步设备本地时区
    if (!_tzDatabaseLoaded) {
      tz.initializeTimeZones();
      _tzDatabaseLoaded = true;
    }
    await refreshLocalTimezone();

    // Android 初始化（使用纯白单色矢量小图标，避免状态栏显示为纯白方块）
    const androidSettings = AndroidInitializationSettings(_androidSmallIcon);

    // iOS / macOS 初始化（不在阻塞期强弹系统权限，按需显式申请）
    final iosSettings = DarwinInitializationSettings(
      requestAlertPermission: requestPermissionsImmediately,
      requestBadgePermission: requestPermissionsImmediately,
      requestSoundPermission: requestPermissionsImmediately,
    );

    final settings = InitializationSettings(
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

    if (requestPermissionsImmediately) {
      await requestPermissions();
    }

    return _initialized;
  }

  /// 刷新设备本地时区（供应用回到前台或跨时区旅行后调用，避免单次失败后永久回落 UTC）。
  Future<bool> refreshLocalTimezone() async {
    if (isWindowsDesktop || kIsWeb) return true;
    if (!_tzDatabaseLoaded) {
      tz.initializeTimeZones();
      _tzDatabaseLoaded = true;
    }
    try {
      final localTimezone = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(localTimezone.identifier));
      return true;
    } catch (e) {
      debugPrint('刷新设备时区失败，保持当前时区: $e');
      return false;
    }
  }

  /// 显式申请通知权限（Android 13+ POST_NOTIFICATIONS / iOS & macOS 提醒权限）。
  Future<bool> requestPermissions() async {
    if (isWindowsDesktop) return _desktopRemindersEnabled;
    if (!_initialized) {
      await initialize(requestPermissionsImmediately: false);
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android != null) {
      return await android.requestNotificationsPermission() ?? false;
    }
    final ios = _plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >();
    if (ios != null) {
      return await ios.requestPermissions(
            alert: true,
            badge: true,
            sound: true,
          ) ??
          false;
    }
    return true;
  }

  /// 获取因点击通知冷启动应用时的 payload（仅消费一次）。
  Future<String?> takeInitialLaunchPayload() async {
    if (_initialLaunchPayloadConsumed || isWindowsDesktop || kIsWeb) {
      return null;
    }
    _initialLaunchPayloadConsumed = true;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp ?? false) {
        final payload = details?.notificationResponse?.payload?.trim();
        if (payload != null && payload.isNotEmpty) return payload;
      }
    } catch (e) {
      debugPrint('getNotificationAppLaunchDetails failed: $e');
    }
    return null;
  }

  /// 通知点击回调：推送 payload 给主界面完成路由。
  void _onNotificationTapped(NotificationResponse response) {
    final payload = response.payload?.trim();
    debugPrint('Notification tapped: $payload');
    if (payload != null && payload.isNotEmpty && !_tapController.isClosed) {
      _tapController.add(payload);
    }
  }

  /// Schedules the nearest future reminders across the remaining semester.
  /// SYS-01：串行队列 + 世代令牌，确保并发调用不会在取消旧提醒与循环排程之间交错遗留过期提醒。
  Future<void> scheduleFutureReminders({
    required List<Course> courses,
    required List<TimeSlot> timeSlots,
    required DateTime semesterStart,
    required int maxPendingNotifications,
  }) {
    final gen = ++_courseScheduleGen;
    final snapshotCourses = List<Course>.from(courses);
    final snapshotSlots = List<TimeSlot>.from(timeSlots);
    final prev = _courseScheduleQueue;
    final current = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
        if (gen != _courseScheduleGen) return;
        await _scheduleFutureRemindersInternal(
          gen: gen,
          courses: snapshotCourses,
          timeSlots: snapshotSlots,
          semesterStart: semesterStart,
          maxPendingNotifications: maxPendingNotifications,
        );
      } finally {
        if (_courseScheduleGen == gen) {
          _courseScheduleQueue = null;
        }
      }
    }();
    if (_courseScheduleGen == gen) {
      _courseScheduleQueue = current;
    }
    return current;
  }

  Future<void> _scheduleFutureRemindersInternal({
    required int gen,
    required List<Course> courses,
    required List<TimeSlot> timeSlots,
    required DateTime semesterStart,
    required int maxPendingNotifications,
  }) async {
    if (!_initialized || gen != _courseScheduleGen) return;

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

    var scheduleMode = await _resolveAndroidScheduleMode();
    String? firstError;
    int scheduledCount = 0;
    for (final plan in plans) {
      if (gen != _courseScheduleGen) return;
      final course = plan.course;
      final body = course.room.isNotEmpty
          ? '${course.room}${course.teacher.isNotEmpty ? " · ${course.teacher}" : ""}'
          : (course.teacher.isNotEmpty ? course.teacher : '准备上课');

      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'course_reminder',
          '课程提醒',
          channelDescription: '上课前自动提醒',
          importance: Importance.high,
          priority: Priority.high,
          icon: _androidSmallIcon,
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
      );
      final title = '${course.name} - ${course.reminderMinutesBefore}分钟后上课';
      final scheduledDate = tz.TZDateTime.from(plan.reminderTime, tz.local);

      try {
        await _zonedScheduleWithFallback(
          id: plan.id,
          title: title,
          body: body,
          scheduledDate: scheduledDate,
          details: details,
          scheduleMode: scheduleMode,
          onDowngradedToInexact: () {
            scheduleMode = AndroidScheduleMode.inexactAllowWhileIdle;
          },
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
      '(limit: $maxPendingNotifications, mode: ${scheduleMode.name})',
    );
  }

  /// 为当前学期的未完成 DDL 与考试安排本地提醒（独立频道 + 串行队列 + 世代校验，SYS-01）。
  Future<void> scheduleTaskReminders({
    required List<TaskEvent> tasks,
    int maxPendingNotifications = 64,
  }) {
    final gen = ++_taskScheduleGen;
    final snapshotTasks = List<TaskEvent>.from(tasks);
    final prev = _taskScheduleQueue;
    final current = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
        if (gen != _taskScheduleGen) return;
        await _scheduleTaskRemindersInternal(
          gen: gen,
          tasks: snapshotTasks,
          maxPendingNotifications: maxPendingNotifications,
        );
      } finally {
        if (_taskScheduleGen == gen) {
          _taskScheduleQueue = null;
        }
      }
    }();
    if (_taskScheduleGen == gen) {
      _taskScheduleQueue = current;
    }
    return current;
  }

  Future<void> _scheduleTaskRemindersInternal({
    required int gen,
    required List<TaskEvent> tasks,
    required int maxPendingNotifications,
  }) async {
    if (!_initialized || gen != _taskScheduleGen) return;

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

    var scheduleMode = await _resolveAndroidScheduleMode();
    String? firstError;
    int scheduledCount = 0;
    for (final plan in plans) {
      if (gen != _taskScheduleGen) return;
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

      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'task_ddl_reminder',
          'DDL 与考试提醒',
          channelDescription: '作业截止与考试前自动提醒',
          importance: Importance.high,
          priority: Priority.high,
          icon: _androidSmallIcon,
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
      );
      final title = '$prefix · ${task.title}（$leadLabel）';
      final scheduledDate = tz.TZDateTime.from(plan.reminderTime, tz.local);

      try {
        await _zonedScheduleWithFallback(
          id: plan.id,
          title: title,
          body: body,
          scheduledDate: scheduledDate,
          details: details,
          scheduleMode: scheduleMode,
          onDowngradedToInexact: () {
            scheduleMode = AndroidScheduleMode.inexactAllowWhileIdle;
          },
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
      'Scheduled $scheduledCount/${plans.length} future task/exam reminders '
      '(mode: ${scheduleMode.name})',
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

  /// 检查 Android 是否已具备精确闹钟权限（Android 12+ `SCHEDULE_EXACT_ALARM`）。
  /// 非 Android 平台无需单独授权，返回 true。
  Future<bool> canScheduleExactAlarms() async {
    if (kIsWeb) return false;
    if (!Platform.isAndroid) return true;
    if (!_initialized) {
      await initialize(requestPermissionsImmediately: false);
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return false;
    try {
      return await android.canScheduleExactNotifications() ?? false;
    } catch (e) {
      debugPrint('canScheduleExactNotifications failed: $e');
      return false;
    }
  }

  /// 申请 Android 精确闹钟权限（Android 12+ 拉起系统「闹钟和提醒」授权页）。
  Future<bool> requestExactAlarmsPermission() async {
    if (kIsWeb) return false;
    if (!Platform.isAndroid) return true;
    if (!_initialized) {
      await initialize(requestPermissionsImmediately: false);
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return false;
    try {
      return await android.requestExactAlarmsPermission() ?? false;
    } catch (e) {
      debugPrint('requestExactAlarmsPermission failed: $e');
      return false;
    }
  }

  /// 打开 Android 系统应用通知设置页（当通知权限被永久拒绝时引导用户手动开启）。
  Future<bool> openSystemNotificationSettings() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _systemSettingsChannel.invokeMethod<bool>(
            'openNotificationSettings',
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('openSystemNotificationSettings failed: $e');
      return false;
    }
  }

  /// 打开 Android 系统「闹钟和提醒」精确闹钟设置页（API 31+；低版本回落至应用通知设置页）。
  Future<bool> openExactAlarmSettings() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _systemSettingsChannel.invokeMethod<bool>(
            'openExactAlarmSettings',
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('openExactAlarmSettings failed: $e');
      return false;
    }
  }

  Future<AndroidScheduleMode> _resolveAndroidScheduleMode() async {
    if (kIsWeb || !Platform.isAndroid) {
      return AndroidScheduleMode.inexactAllowWhileIdle;
    }
    final canExact = await canScheduleExactAlarms();
    return selectAndroidScheduleMode(canScheduleExactAlarms: canExact);
  }

  Future<void> _zonedScheduleWithFallback({
    required int id,
    required String title,
    required String body,
    required tz.TZDateTime scheduledDate,
    required NotificationDetails details,
    required AndroidScheduleMode scheduleMode,
    required VoidCallback onDowngradedToInexact,
    required String payload,
  }) async {
    try {
      await _plugin.zonedSchedule(
        id,
        title,
        body,
        scheduledDate,
        details,
        androidScheduleMode: scheduleMode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        payload: payload,
      );
    } on PlatformException catch (e) {
      if (scheduleMode == AndroidScheduleMode.exactAllowWhileIdle &&
          e.code == 'exact_alarms_not_permitted') {
        onDowngradedToInexact();
        await _plugin.zonedSchedule(
          id,
          title,
          body,
          scheduledDate,
          details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: payload,
        );
        return;
      }
      rethrow;
    }
  }
}
