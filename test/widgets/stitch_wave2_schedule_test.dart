import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/pages/course_detail_sheet.dart';
import 'package:simple_schedule/pages/home_page.dart';
import 'package:simple_schedule/pages/schedule_page.dart';
import 'package:simple_schedule/pages/schedule_set_manage_page.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/widgets/app_toast.dart';
import 'package:simple_schedule/widgets/course_card.dart';
import 'package:simple_schedule/widgets/restore_points_dialog.dart';
import 'package:simple_schedule/widgets/week_grid.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Database raw, DatabaseService db})> _openInMemoryDb() async {
  final raw = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: WorkspaceDatabaseSchema.version,
      singleInstance: false,
      onConfigure: DatabaseService.onConfigure,
      onCreate: DatabaseService.onCreate,
      onUpgrade: DatabaseService.onUpgrade,
    ),
  );
  return (raw: raw, db: DatabaseService.withDatabase(raw));
}

class _StubCloudSyncProvider extends CloudSyncProvider {
  _StubCloudSyncProvider({
    this.configured = true,
    this.stubStatus = CloudSyncStatus.synced,
  });

  bool configured;
  CloudSyncStatus stubStatus;
  bool stubSessionExpired = false;
  String? stubError;
  int syncNowCalls = 0;

  @override
  bool get isServerConfigured => configured;

  @override
  CloudSyncStatus get status => stubStatus;

  @override
  bool get isSessionExpired => stubSessionExpired;

  @override
  String? get lastError => stubError;

  @override
  Future<CloudSyncSummary> syncNow({VoidCallback? onDataMerged}) async {
    syncNowCalls++;
    stubStatus = CloudSyncStatus.synced;
    stubError = null;
    notifyListeners();
    return CloudSyncSummary(
      pushedCount: 0,
      pulledCount: 0,
      syncedAt: DateTime.now(),
    );
  }

  void setState({
    CloudSyncStatus? status,
    bool? sessionExpired,
    String? error,
  }) {
    if (status != null) stubStatus = status;
    if (sessionExpired != null) stubSessionExpired = sessionExpired;
    stubError = error;
    notifyListeners();
  }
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

  group('Wave 2 — RestorePointsDialog delete confirmation', () {
    testWidgets('requires confirmation dialog before deleting a restore point', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final tempDir = await Directory.systemTemp.createTemp('wave2_rp_');
        final schedule = ScheduleProvider(db: handle.db);
        await schedule.loadData();
        await schedule.createLocalRestorePoint(
          restorePointDirResolver: () async => tempDir.path,
        );
        return (raw: handle.raw, tempDir: tempDir, schedule: schedule);
      });
      final s = setup!;
      addTearDown(s.schedule.dispose);
      Future<String> dirResolver() async => s.tempDir.path;

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<ScheduleProvider>.value(
            value: s.schedule,
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: Scaffold(
                body: RestorePointsDialog(
                  restorePointDirResolver: dirResolver,
                ),
              ),
            ),
          ),
        );
        for (
          var i = 0;
          i < 15 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('回滚至此快照'), findsOneWidget);
        expect(find.text('删除'), findsOneWidget);

        // 点击删除后应先弹出二次确认对话框，快照尚未被删除
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除此安全恢复点？'), findsOneWidget);
        expect(find.text('确认删除'), findsOneWidget);

        // 点击取消，快照应完整保留
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.text('回滚至此快照'), findsOneWidget);
        final afterCancel = await tester.runAsync(
          () => s.schedule.listLocalRestorePoints(
            restorePointDirResolver: dirResolver,
          ),
        );
        expect(afterCancel!.length, 1);

        // 再次点击删除并确认删除
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认删除'));
        await tester.pump();
        for (
          var i = 0;
          i < 20 && find.text('暂无本地恢复点').evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('暂无本地恢复点'), findsOneWidget);
        final afterDelete = await tester.runAsync(
          () => s.schedule.listLocalRestorePoints(
            restorePointDirResolver: dirResolver,
          ),
        );
        expect(afterDelete, isEmpty);
      } finally {
        AppToast.dismiss();
        await tester.runAsync(() async {
          await s.raw.close();
          if (await s.tempDir.exists()) {
            await s.tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('Wave 2 — Course delete Undo toast', () {
    testWidgets('deleting course from detail sheet shows Undo toast and restores course on tap', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        await schedule.loadData();
        final course = Course(
          id: 'course-undo-1',
          name: '高等数学',
          room: '厚德楼 201',
          teacher: '张老师',
          day: DateTime.monday,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2, 3, 4],
          colorValue: 0xFFBDB2B0,
        );
        await schedule.addCourse(course);
        return (raw: handle.raw, schedule: schedule, course: course);
      });
      final s = setup!;
      addTearDown(s.schedule.dispose);

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<ScheduleProvider>.value(
            value: s.schedule,
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: Builder(
                builder: (context) => Scaffold(
                  body: FilledButton(
                    onPressed: () => CourseDetailBottomSheet.show(
                      context,
                      course: s.course,
                    ),
                    child: const Text('打开课程详情'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开课程详情'));
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('删除'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, '删除'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();

        expect(s.schedule.courses, isEmpty);
        expect(find.text('已删除排课「高等数学」'), findsOneWidget);
        expect(find.text('撤销'), findsOneWidget);

        // 点击撤销应立即恢复被删课程
        await tester.tap(find.text('撤销'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();

        expect(s.schedule.courses.length, 1);
        expect(s.schedule.courses.single.id, 'course-undo-1');
        expect(s.schedule.courses.single.name, '高等数学');
      } finally {
        AppToast.dismiss();
        await tester.runAsync(s.raw.close);
      }
    });
  });

  group('Wave 2 — SchedulePage respects provider.maxWeeks', () {
    testWidgets('limits week matrix, week selector and PageView to 18 weeks', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        final settings = SettingsProvider();
        await settings.init();
        await schedule.loadData();
        final sem18 = await schedule.createSet('2026春', maxWeeks: 18);
        await schedule.switchSet(sem18.id);
        schedule.setWeek(18);
        return (raw: handle.raw, schedule: schedule, settings: settings);
      });
      final s = setup!;
      addTearDown(() {
        s.schedule.dispose();
        s.settings.dispose();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
              ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: const SchedulePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 在第 18 周时，“下一周”按钮必须禁用（上限为 18 而非 25）
        final nextWeekBtn = tester.widget<IconButton>(
          find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == '下一周',
          ),
        );
        expect(nextWeekBtn.onPressed, isNull);

        // 打开全学期周次总览矩阵，应只渲染 1..18 周，不出现第 19 周
        await tester.tap(find.byTooltip('全学期周次总览'));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.bySemanticsLabel(RegExp('^第18周')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.bySemanticsLabel(RegExp('^第19周')),
          ),
          findsNothing,
        );
      } finally {
        await tester.runAsync(s.raw.close);
      }
    });
  });

  group('Wave 2 — WeekGrid non-current-week ghost cards & empty onboarding & stack bounds', () {
    testWidgets('shows [非本周] ghost card only when showNonCurrentWeekCourses is true', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        final settings = SettingsProvider();
        await settings.init();
        await schedule.loadData();
        await schedule.addCourse(
          Course(
            id: 'active-w1',
            name: '大学物理',
            room: '理科楼 101',
            day: DateTime.monday,
            startPeriod: 1,
            duration: 2,
            activeWeeks: const [1],
            colorValue: 0xFFBDB2B0,
          ),
        );
        // 与 active-w1 同节次重叠的非本周课程不应覆盖本周课程
        await schedule.addCourse(
          Course(
            id: 'inactive-overlap',
            name: '物理实验',
            day: DateTime.monday,
            startPeriod: 1,
            duration: 2,
            activeWeeks: const [2],
            colorValue: 0xFFC8D6D1,
          ),
        );
        // 不冲突的非本周课程应在开启开关后淡显
        await schedule.addCourse(
          Course(
            id: 'inactive-free',
            name: '线性代数',
            room: '教二 305',
            day: DateTime.tuesday,
            startPeriod: 1,
            duration: 2,
            activeWeeks: const [2, 4, 6],
            colorValue: 0xFFBAC0CA,
          ),
        );
        return (raw: handle.raw, schedule: schedule, settings: settings);
      });
      final s = setup!;
      addTearDown(() {
        s.schedule.dispose();
        s.settings.dispose();
      });

      Course? tappedCourse;
      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
              ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: Scaffold(
                body: WeekGrid(
                  week: 1,
                  onSelectCourse: (c) => tappedCourse = c,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 默认关闭：仅显示本周课程，隐藏非本周课程
        expect(find.text('大学物理'), findsOneWidget);
        expect(find.textContaining('[非本周]'), findsNothing);

        // 开启开关：非冲突时段出现 [非本周] 淡显卡片，冲突时段仍由本周课程占据
        await tester.runAsync(
          () => s.settings.setShowNonCurrentWeekCourses(true),
        );
        await tester.pumpAndSettle();

        expect(find.text('[非本周] 线性代数'), findsOneWidget);
        expect(find.textContaining('物理实验'), findsNothing);

        // 点击 [非本周] 卡片可查看详情
        await tester.tap(find.text('[非本周] 线性代数'));
        await tester.pump();
        expect(tappedCourse?.id, 'inactive-free');
      } finally {
        await tester.runAsync(s.raw.close);
      }
    });

    testWidgets('0-course empty banner exposes clickable WakeUp (.bin), AI 识图 & 手动添课 actions', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        final settings = SettingsProvider();
        await settings.init();
        await schedule.loadData();
        return (raw: handle.raw, schedule: schedule, settings: settings);
      });
      final s = setup!;
      addTearDown(() {
        s.schedule.dispose();
        s.settings.dispose();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var wakeupTapped = false;
      var ocrTapped = false;
      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
              ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: Scaffold(
                body: WeekGrid(
                  week: 1,
                  onImportWakeupBin: () => wakeupTapped = true,
                  onImportOcr: () => ocrTapped = true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('导入 WakeUp (.bin)'), findsOneWidget);
        expect(find.text('AI 识图'), findsOneWidget);
        expect(find.text('手动添课'), findsOneWidget);

        await tester.tap(find.text('导入 WakeUp (.bin)'));
        await tester.pump();
        expect(wakeupTapped, isTrue);

        await tester.tap(find.text('AI 识图'));
        await tester.pump();
        expect(ocrTapped, isTrue);
      } finally {
        await tester.runAsync(s.raw.close);
      }
    });

    testWidgets('stacked overlapping course cards stay strictly within day column on 390dp phone', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        final settings = SettingsProvider();
        await settings.init();
        await schedule.loadData();
        for (int i = 0; i < 3; i++) {
          await schedule.addCourse(
            Course(
              id: 'stack-$i',
              name: '重叠课$i',
              day: DateTime.monday,
              startPeriod: 1,
              duration: 2,
              activeWeeks: const [1],
              colorValue: 0xFFBDB2B0,
            ),
          );
        }
        return (raw: handle.raw, schedule: schedule, settings: settings);
      });
      final s = setup!;
      addTearDown(() {
        s.schedule.dispose();
        s.settings.dispose();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
              ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: const Scaffold(body: WeekGrid(week: 1)),
            ),
          ),
        );
        await tester.pumpAndSettle();

        const mondayColumnRightEdge =
            ScheduleDim.timeColumnWidth +
            (390.0 - ScheduleDim.timeColumnWidth) / 7.0;
        final cardFinders = find.byType(CourseCard);
        expect(cardFinders, findsNWidgets(3));
        for (final element in cardFinders.evaluate()) {
          final box = element.renderObject as RenderBox;
          final rightEdge = box.localToGlobal(Offset(box.size.width, 0)).dx;
          expect(
            rightEdge,
            lessThanOrEqualTo(mondayColumnRightEdge),
            reason:
                'Stacked card right edge $rightEdge must not bleed into Tuesday column ($mondayColumnRightEdge)',
          );
        }
      } finally {
        await tester.runAsync(s.raw.close);
      }
    });
  });

  group('Wave 2 — Mobile cloud sync banner & Semester creation maxWeeks', () {
    testWidgets('mobile HomePage shows compact sync error/expired banner only when needed', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        final workspace = WorkspaceProvider(db: handle.db);
        final settings = SettingsProvider();
        await settings.init();
        await schedule.loadData();
        await workspace.syncSemester(schedule.activeSetId);
        return (
          raw: handle.raw,
          schedule: schedule,
          workspace: workspace,
          settings: settings,
        );
      });
      final s = setup!;
      final cloud = _StubCloudSyncProvider(
        configured: true,
        stubStatus: CloudSyncStatus.synced,
      );
      addTearDown(() {
        s.schedule.dispose();
        s.workspace.dispose();
        s.settings.dispose();
        cloud.dispose();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ScheduleProvider>.value(value: s.schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(
                value: s.workspace,
              ),
              ChangeNotifierProvider<SettingsProvider>.value(value: s.settings),
              ChangeNotifierProvider<CloudSyncProvider>.value(value: cloud),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: const HomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 正常已同步时不显示横幅
        expect(find.text('云同步异常'), findsNothing);
        expect(find.text('云端登录已过期'), findsNothing);

        // 发生同步错误时显示横幅与重试按钮
        cloud.setState(
          status: CloudSyncStatus.error,
          error: 'network timeout',
        );
        await tester.pumpAndSettle();
        expect(find.text('云同步异常'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);

        await tester.tap(find.text('重试'));
        await tester.pumpAndSettle();
        expect(cloud.syncNowCalls, 1);
        expect(find.text('云同步异常'), findsNothing);

        // 会话过期时显示重新登录提示
        cloud.setState(
          status: CloudSyncStatus.idle,
          sessionExpired: true,
        );
        await tester.pumpAndSettle();
        expect(find.text('云端登录已过期'), findsOneWidget);
        expect(find.text('重新登录'), findsOneWidget);
      } finally {
        AppToast.dismiss();
        await tester.runAsync(s.raw.close);
      }
    });

    testWidgets('ScheduleSetManagePage creates semester with chosen maxWeeks', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        final handle = await _openInMemoryDb();
        final schedule = ScheduleProvider(db: handle.db);
        await schedule.loadData();
        return (raw: handle.raw, schedule: schedule);
      });
      final s = setup!;
      addTearDown(s.schedule.dispose);

      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<ScheduleProvider>.value(
            value: s.schedule,
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: const ScheduleSetManagePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('学期管理'), findsOneWidget);

        await tester.tap(find.byTooltip('新建学期'));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '2026春季学期');
        await tester.tap(find.text('18 周'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('创建'));
        await tester.pump();
        for (
          var i = 0;
          i < 25 && s.schedule.activeSet?.name != '2026春季学期';
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(s.schedule.activeSet?.name, '2026春季学期');
        expect(s.schedule.maxWeeks, 18);
      } finally {
        AppToast.dismiss();
        await tester.runAsync(s.raw.close);
      }
    });
  });
}
