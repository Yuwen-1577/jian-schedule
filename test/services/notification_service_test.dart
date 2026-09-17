import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/services/notification_service.dart';

void main() {
  final slot = TimeSlot(period: 1, startTime: '08:00', endTime: '08:45');

  Course course({
    String id = 'course-1',
    String name = '高等数学',
    int day = DateTime.monday,
    List<int> activeWeeks = const [1, 2, 5],
    int reminderMinutesBefore = 15,
  }) {
    return Course(
      id: id,
      name: name,
      day: day,
      startPeriod: 1,
      activeWeeks: activeWeeks,
      reminderMinutesBefore: reminderMinutesBefore,
    );
  }

  group('buildCourseReminderPlans', () {
    test('schedules every future active week, not only the current week', () {
      final plans = buildCourseReminderPlans(
        courses: [course()],
        timeSlots: [slot],
        semesterStart: DateTime(2026, 2, 23),
        now: DateTime(2026, 3, 1, 12),
        maxPendingNotifications: 64,
      );

      expect(plans.map((plan) => plan.week), [2, 5]);
      expect(plans.first.reminderTime, DateTime(2026, 3, 2, 7, 45));
    });

    test('can queue the first week before the semester starts', () {
      final plans = buildCourseReminderPlans(
        courses: [
          course(activeWeeks: const [1]),
        ],
        timeSlots: [slot],
        semesterStart: DateTime(2026, 2, 23),
        now: DateTime(2026, 2, 1),
        maxPendingNotifications: 64,
      );

      expect(plans, hasLength(1));
      expect(plans.single.week, 1);
    });

    test('returns no reminders after the semester has ended', () {
      final plans = buildCourseReminderPlans(
        courses: [
          course(activeWeeks: const [25]),
        ],
        timeSlots: [slot],
        semesterStart: DateTime(2026, 2, 23),
        now: DateTime(2026, 8, 18),
        maxPendingNotifications: 64,
      );

      expect(plans, isEmpty);
    });

    test('keeps the nearest reminders when the platform limit is reached', () {
      final plans = buildCourseReminderPlans(
        courses: [
          course(activeWeeks: const [1, 2, 3]),
        ],
        timeSlots: [slot],
        semesterStart: DateTime(2026, 2, 23),
        now: DateTime(2026, 2, 1),
        maxPendingNotifications: 2,
      );

      expect(plans.map((plan) => plan.week), [1, 2]);
    });

    test('uses a unique notification id for each course occurrence', () {
      final plans = buildCourseReminderPlans(
        courses: [
          course(id: 'same-id', name: 'A', activeWeeks: const [1, 2]),
          course(id: 'same-id', name: 'B', activeWeeks: const [1]),
        ],
        timeSlots: [slot],
        semesterStart: DateTime(2026, 2, 23),
        now: DateTime(2026, 2, 1),
        maxPendingNotifications: 64,
      );

      expect(plans, hasLength(3));
      expect(plans.map((plan) => plan.id).toSet(), hasLength(3));
    });

    test(
      'skips invalid days, times, disabled reminders, and invalid weeks',
      () {
        final plans = buildCourseReminderPlans(
          courses: [
            course(day: 8, activeWeeks: const [1]),
            course(reminderMinutesBefore: 0, activeWeeks: const [1]),
            course(activeWeeks: const [0, 26]),
          ],
          timeSlots: [
            TimeSlot(period: 1, startTime: '25:99', endTime: '26:00'),
          ],
          semesterStart: DateTime(2026, 2, 23),
          now: DateTime(2026, 2, 1),
          maxPendingNotifications: 64,
        );

        expect(plans, isEmpty);
      },
    );
  });
}
