import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/pages/course_detail_sheet.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/widgets/app_toast.dart';

class _FakeScheduleProvider extends ScheduleProvider {
  Completer<void>? addCompleter;
  Completer<void>? deleteCompleter;
  Course? addedCourse;
  String? deletedCourseId;

  @override
  Future<void> addCourse(Course course) {
    addedCourse = course;
    return (addCompleter ??= Completer<void>()).future;
  }

  @override
  Future<void> deleteCourse(String id) {
    deletedCourseId = id;
    return (deleteCompleter ??= Completer<void>()).future;
  }
}

void main() {
  final course = Course(
    id: 'course-1',
    name: '高等数学',
    day: DateTime.monday,
    startPeriod: 1,
    activeWeeks: const [1, 2],
  );

  Future<_FakeScheduleProvider> pumpSheet(WidgetTester tester) async {
    final provider = _FakeScheduleProvider();
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<ScheduleProvider>.value(
        value: provider,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () =>
                    CourseDetailBottomSheet.show(context, course: course),
                child: const Text('打开详情'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开详情'));
    await tester.pumpAndSettle();
    return provider;
  }

  testWidgets('copy waits for persistence and disables actions while pending', (
    tester,
  ) async {
    final provider = await pumpSheet(tester);

    await tester.tap(find.byTooltip('复制'));
    await tester.pump();

    expect(provider.addedCourse?.name, '高等数学（副本）');
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('高等数学'), findsOneWidget);
    expect(
      tester.widget<IconButton>(
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '复制'),
      ).onPressed,
      isNull,
    );

    provider.addCompleter!.complete();
    await tester.pumpAndSettle();

    expect(find.text('高等数学'), findsNothing);
    expect(find.text('已复制课程'), findsOneWidget);
    AppToast.dismiss();
    await tester.pump();
  });

  testWidgets('delete failure keeps the sheet open and reports recovery', (
    tester,
  ) async {
    final provider = await pumpSheet(tester);

    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pump();

    expect(provider.deletedCourseId, course.id);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    provider.deleteCompleter!.completeError(StateError('disk unavailable'));
    await tester.pumpAndSettle();

    expect(find.text('高等数学'), findsOneWidget);
    expect(find.text('删除课程失败，请重试'), findsOneWidget);
    expect(
      tester.widget<IconButton>(
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '删除'),
      ).onPressed,
      isNotNull,
    );
    AppToast.dismiss();
    await tester.pump();
  });
}
