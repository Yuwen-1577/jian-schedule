import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest.dart' as tz;
import '../models/course.dart';
import '../models/time_slot.dart';
import '../utils/constants.dart';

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

  // Samsung devices reject apps with 500 or more alarms. Leave headroom for
  // other app/plugin alarms while still covering a typical full semester.
  static const int androidPendingLimit = 450;
  // Apple platforms retain at most 64 pending local notifications per app.
  static const int darwinPendingLimit = 64;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// 初始化通知服务
  Future<bool> initialize() async {
    if (_initialized) return true;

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

    await cancelAll();
    final now = DateTime.now();
    final plans = buildCourseReminderPlans(
      courses: courses,
      timeSlots: timeSlots,
      semesterStart: semesterStart,
      now: now,
      maxPendingNotifications: maxPendingNotifications,
    );

    for (final plan in plans) {
      final course = plan.course;
      final body = course.room.isNotEmpty
          ? '${course.room}${course.teacher.isNotEmpty ? " · ${course.teacher}" : ""}'
          : (course.teacher.isNotEmpty ? course.teacher : '');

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
        ),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        payload: course.id,
      );
    }

    debugPrint(
      'Scheduled ${plans.length} future course reminders '
      '(limit: $maxPendingNotifications)',
    );
  }

  /// 取消所有通知
  Future<void> cancelAll() async {
    if (!_initialized) return;
    await _plugin.cancelAll();
  }

  /// 取消指定课程的通知
  Future<void> cancelForCourse(String courseId) async {
    if (!_initialized) return;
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
