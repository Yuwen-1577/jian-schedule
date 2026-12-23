import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/pages/desktop/desktop_settings_view.dart';
import 'package:simple_schedule/pages/settings/data_section.dart';
import 'package:simple_schedule/pages/settings/notification_section.dart';
import 'package:simple_schedule/pages/settings/theme_section.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/ics_import_helper.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/provider_extensions.dart';
import 'package:simple_schedule/widgets/app_toast.dart';
import 'package:simple_schedule/widgets/desktop_command_palette.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _CounterNotifier extends ChangeNotifier {
  int count = 0;

  void increment() {
    count++;
    notifyListeners();
  }
}

Future<({Database raw, DatabaseService db})> _openInMemoryDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: (db) async => db.execute('PRAGMA foreign_keys = ON'),
      onCreate: (db, _) async {
        await WorkspaceDatabaseSchema.createV5Tables(db);
        await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
      },
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDown(() {
    AppToast.dismiss();
  });

  group('OptionalProviderRead (BuildContext.tryRead / tryWatch)', () {
    testWidgets('returns null when provider is absent and value when present', (
      tester,
    ) async {
      _CounterNotifier? readAbsent;
      _CounterNotifier? watchAbsent;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              readAbsent = ctx.tryRead<_CounterNotifier>();
              watchAbsent = ctx.tryWatch<_CounterNotifier>();
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(readAbsent, isNull);
      expect(watchAbsent, isNull);

      final counter = _CounterNotifier();
      addTearDown(counter.dispose);

      _CounterNotifier? readPresent;
      await tester.pumpWidget(
        ChangeNotifierProvider<_CounterNotifier>.value(
          value: counter,
          child: MaterialApp(
            home: Builder(
              builder: (ctx) {
                readPresent = ctx.tryRead<_CounterNotifier>();
                final watched = ctx.tryWatch<_CounterNotifier>();
                return Text('count:${watched?.count ?? -1}');
              },
            ),
          ),
        ),
      );

      expect(readPresent, same(counter));
      expect(find.text('count:0'), findsOneWidget);

      counter.increment();
      await tester.pump();
      expect(find.text('count:1'), findsOneWidget);
    });
  });

  group('AppToast error multiline & duration defaults', () {
    testWidgets(
      'uses maxLines: 4 and 4000ms default duration for errors, honors custom duration',
      (tester) async {
        late BuildContext capturedCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(const Color(0xFFC6613F)),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  capturedCtx = ctx;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        );

        // 1. Normal toast: maxLines == 2, default 2600ms
        AppToast.show(capturedCtx, '普通提示信息');
        await tester.pump();
        final normalText = tester.widget<Text>(find.text('普通提示信息'));
        expect(normalText.maxLines, equals(2));
        expect(AppToast.activeDuration, equals(const Duration(milliseconds: 2600)));

        // 2. Error toast: maxLines == 4, default 4000ms
        const longError = '解析失败：第 1 行到第 4 行的详细错误信息需要完整展示给学生查看，不应在第二行被截断。';
        AppToast.show(capturedCtx, longError, isError: true);
        await tester.pump();
        final errorText = tester.widget<Text>(find.text(longError));
        expect(errorText.maxLines, equals(4));
        expect(AppToast.activeDuration, equals(const Duration(milliseconds: 4000)));

        // Still visible at 3000ms, dismissed after 4000ms
        await tester.pump(const Duration(milliseconds: 3000));
        expect(find.text(longError), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 1100));
        expect(find.text(longError), findsNothing);

        // 3. Explicit custom duration is honored even for errors
        AppToast.show(
          capturedCtx,
          '自定义时长错误',
          isError: true,
          duration: const Duration(milliseconds: 1200),
        );
        await tester.pump();
        expect(AppToast.activeDuration, equals(const Duration(milliseconds: 1200)));
        await tester.pump(const Duration(milliseconds: 1300));
        expect(find.text('自定义时长错误'), findsNothing);
      },
    );
  });

  group('Theme tokens WCAG AA contrast', () {
    test('outline meets >= 3:1 and onSurfaceVariant meets >= 4.5:1 on all containers', () {
      const seed = Color(0xFFC6613F);
      final light = buildLightTheme(seed);
      final dark = buildDarkTheme(seed);

      for (final pair in [
        (light, WorkspaceColors.light),
        (dark, WorkspaceColors.dark),
      ]) {
        final cs = pair.$1.colorScheme;
        final ws = pair.$2;

        expect(
          wcagContrastRatio(cs.outline, cs.surface),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          wcagContrastRatio(cs.outline, ws.cardBg),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          wcagContrastRatio(cs.onSurfaceVariant, cs.surface),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          wcagContrastRatio(cs.onSurfaceVariant, cs.surfaceContainerHighest),
          greaterThanOrEqualTo(4.5),
        );
      }
    });
  });

  group('DesktopSettingsView keyboard switch, ColorPicker hex input & 23:59 guard', () {
    testWidgets(
      '_DesktopToggleSwitch supports Semantics toggled state, keyboard focus and Space/Enter activation',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final env = (await tester.runAsync(_openInMemoryDb))!;
        final schedule = ScheduleProvider(db: env.db);
        final settings = SettingsProvider();
        await tester.runAsync(() async {
          await schedule.loadData();
          await settings.init();
        });
        addTearDown(() async {
          schedule.dispose();
          settings.dispose();
          await tester.runAsync(() => env.raw.close());
        });

        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final semanticsHandle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
                ChangeNotifierProvider<SettingsProvider>.value(value: settings),
              ],
              child: MaterialApp(
                theme: buildLightTheme(const Color(0xFFC6613F)),
                home: const Scaffold(
                  body: DesktopSettingsView(
                    initialTab: DesktopSettingsTab.general,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final initialValue = settings.showWeekends;
          final switchFinder = find.byWidgetPredicate(
            (w) =>
                w is Semantics &&
                w.properties.label == '在周课表中显示周末' &&
                w.properties.toggled != null,
          );
          expect(switchFinder, findsOneWidget);

          // Verify toggled semantics flag
          final semNode = tester.getSemantics(switchFinder);
          expect(
            semNode.flagsCollection.isToggled,
            initialValue ? Tristate.isTrue : Tristate.isFalse,
          );

          // Focus the FocusableActionDetector inside the switch and toggle via Space & Enter
          final gestureFinder = find.descendant(
            of: switchFinder,
            matching: find.byType(GestureDetector),
          );
          expect(gestureFinder, findsOneWidget);
          final focusNode = Focus.of(tester.element(gestureFinder));
          focusNode.requestFocus();
          await tester.pumpAndSettle();

          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pumpAndSettle();
          expect(settings.showWeekends, equals(!initialValue));

          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(settings.showWeekends, equals(initialValue));
        } finally {
          semanticsHandle.dispose();
        }
      },
    );

    testWidgets('ColorPicker dialog exposes hexInputBar in ThemeSection and DesktopSettingsView', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      final schedule = ScheduleProvider(db: env.db);
      final settings = SettingsProvider();
      await tester.runAsync(() async {
        await schedule.loadData();
        await settings.init();
      });
      addTearDown(() async {
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(() => env.raw.close());
      });

      // 1. Mobile ThemeSection ColorPicker
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsProvider>.value(
          value: settings,
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: const Scaffold(
              body: SingleChildScrollView(child: ThemeSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.bySemanticsLabel('自定义主题色'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.bySemanticsLabel('自定义主题色'));
      await tester.pumpAndSettle();

      final mobilePicker = tester.widget<ColorPicker>(find.byType(ColorPicker));
      expect(mobilePicker.hexInputBar, isTrue);
      expect(
        find.descendant(
          of: find.byType(ColorPicker),
          matching: find.byType(TextField),
        ),
        findsOneWidget,
      );

      // 2. DesktopSettingsView Appearance ColorPicker
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: const Scaffold(
              body: DesktopSettingsView(
                initialTab: DesktopSettingsTab.appearance,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byTooltip('自定义颜色'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byTooltip('自定义颜色'));
      await tester.pumpAndSettle();

      final desktopPicker = tester.widget<ColorPicker>(
        find.byType(ColorPicker),
      );
      expect(desktopPicker.hexInputBar, isTrue);
      expect(
        find.descendant(
          of: find.byType(ColorPicker),
          matching: find.byType(TextField),
        ),
        findsOneWidget,
      );
    });

    testWidgets('Desktop _TimetablePane rejects appending a slot when last end is near 23:59', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      final schedule = ScheduleProvider(db: env.db);
      final settings = SettingsProvider();
      await tester.runAsync(() async {
        await schedule.loadData();
        await settings.init();
        await schedule.saveTimeSlots([
          TimeSlot(period: 1, startTime: '23:00', endTime: '23:50'),
        ]);
      });
      addTearDown(() async {
        schedule.dispose();
        settings.dispose();
        await tester.runAsync(() => env.raw.close());
      });

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: const Scaffold(
              body: DesktopSettingsView(
                initialTab: DesktopSettingsTab.timetable,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('第 1 节'), findsOneWidget);
      expect(find.text('第 2 节'), findsNothing);

      await tester.tap(find.text('新增节次'));
      await tester.pumpAndSettle();

      expect(find.text('第 2 节'), findsNothing);
      expect(find.textContaining('23:59'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
    });
  });

  group('DataSection & IcsImportHelper (.ics import)', () {
    testWidgets('DataSection exposes 导入系统日历 (.ics) and IcsImportHelper imports courses & tasks', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      final schedule = ScheduleProvider(db: env.db);
      final workspace = WorkspaceProvider(
        db: env.db,
        onScheduleTaskReminders: (_) async {},
      );
      await tester.runAsync(() async {
        await schedule.loadData();
        await schedule.setSemesterStart(DateTime(2026, 9, 7));
        await workspace.syncSemester(schedule.activeSetId, force: true);
      });
      addTearDown(() async {
        schedule.dispose();
        workspace.dispose();
        await tester.runAsync(() => env.raw.close());
      });

      late BuildContext hostCtx;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SingleChildScrollView(child: DataSection());
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('导入系统日历 (.ics)'), findsOneWidget);

      const sampleIcs =
          'BEGIN:VCALENDAR\r\n'
          'VERSION:2.0\r\n'
          'X-WR-CALNAME:2026秋测试课表\r\n'
          'BEGIN:VEVENT\r\n'
          'SUMMARY:离散数学\r\n'
          'LOCATION:理教 204\r\n'
          'DTSTART:20260907T080000\r\n'
          'DTEND:20260907T094000\r\n'
          'RRULE:FREQ=WEEKLY;COUNT=2\r\n'
          'END:VEVENT\r\n'
          'BEGIN:VEVENT\r\n'
          'SUMMARY:[DDL] 第一次作业\r\n'
          'DTSTART:20260914T220000\r\n'
          'DTEND:20260914T235900\r\n'
          'END:VEVENT\r\n'
          'END:VCALENDAR\r\n';

      // Trigger importFromContent and verify preview + persistence
      var importCompleted = false;
      Object? importError;
      IcsImportHelper.importFromContent(
        hostCtx,
        sampleIcs,
        schedule,
        workspaceProvider: workspace,
      ).then((_) => importCompleted = true, onError: (Object e) {
        importError = e;
        importCompleted = true;
      });
      await tester.pumpAndSettle();

      expect(find.text('导入系统日历 (.ics)'), findsNWidgets(2));
      expect(find.textContaining('离散数学'), findsOneWidget);
      expect(find.textContaining('第一次作业'), findsOneWidget);

      await tester.tap(find.text('确认导入'));
      // Allow DialogRoute exit transition to finish so showDialog() resolves.
      await tester.pumpAndSettle();
      for (var i = 0; i < 60 && !importCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(importError, isNull);
      expect(importCompleted, isTrue);
      await tester.pumpAndSettle();

      expect(schedule.courses.any((c) => c.name == '离散数学'), isTrue);
      expect(workspace.pendingTasks.any((t) => t.title == '第一次作业'), isTrue);

      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 11));
    });
  });

  group('Android NotificationSection permissions & ROM keep-alive guide', () {
    testWidgets('renders exact alarm, system settings deep-link, and ROM guide cleanly at 380dp', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(380, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(const Color(0xFFC6613F)),
          home: const MediaQuery(
            data: MediaQueryData(
              size: Size(380, 820),
              textScaler: TextScaler.linear(1.3),
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: NotificationSection(
                  forceAndroidForTest: true,
                  initialNotificationGrantedForTest: false,
                  initialExactAlarmGrantedForTest: false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('打开系统通知设置'), findsOneWidget);
      expect(find.text('精确课前闹钟权限'), findsOneWidget);
      expect(find.text('打开系统闹钟设置'), findsOneWidget);
      expect(find.text('收不到提醒？查看国产系统保活指引'), findsOneWidget);

      await tester.tap(find.text('收不到提醒？查看国产系统保活指引'));
      await tester.pumpAndSettle();

      expect(find.textContaining('HyperOS'), findsWidgets);
      expect(find.textContaining('ColorOS'), findsWidgets);
      expect(find.textContaining('OriginOS'), findsWidgets);
      expect(find.textContaining('HarmonyOS'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  group('DesktopCommandPalette keyboard arrow & Tab sync', () {
    testWidgets('arrow navigation & Enter runs selected action without error', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      final schedule = ScheduleProvider(db: env.db);
      final workspace = WorkspaceProvider(
        db: env.db,
        onScheduleTaskReminders: (_) async {},
      );
      final settings = SettingsProvider();
      await tester.runAsync(() async {
        await schedule.loadData();
        await workspace.syncSemester(schedule.activeSetId, force: true);
        await settings.init();
      });
      addTearDown(() async {
        schedule.dispose();
        workspace.dispose();
        settings.dispose();
        await tester.runAsync(() => env.raw.close());
      });

      int? selectedTab;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 560,
                  height: 480,
                  child: DesktopCommandPalette(
                    onSelectTab: (tab) => selectedTab = tab,
                    onSelectSubject: (_) {},
                    onOpenSettingsTab: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '切换到');
      await tester.pumpAndSettle();

      // Down arrow moves from 今日总览 (0) -> 周课表 (1)
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(selectedTab, equals(1));
    });
  });
}
