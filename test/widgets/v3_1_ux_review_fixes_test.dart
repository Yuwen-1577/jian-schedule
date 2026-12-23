import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/pages/course_edit_page.dart';
import 'package:simple_schedule/pages/workspace/account_auth_dialog.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/ocr_import_helper.dart';
import 'package:simple_schedule/services/schedule_backup_file_service.dart';
import 'package:simple_schedule/services/user_file_save_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/time_utils.dart';
import 'package:simple_schedule/widgets/course_card.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeFilePicker extends FilePicker {
  _FakeFilePicker({required this.result});

  final String? result;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    return result;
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

  group('UX Review #11 — formatTaskCountdown natural calendar days', () {
    test('tomorrow 23:59 from tonight 22:00 formats as 明天 23:59 instead of 剩 2 天', () {
      final now = DateTime(2026, 12, 21, 22, 0);
      final tomorrowNight = DateTime(2026, 12, 22, 23, 59);
      expect(
        formatTaskCountdown(tomorrowNight, now: now),
        equals('明天 23:59'),
      );
    });

    test('same-day, multi-day, overdue, and completed tasks format accurately', () {
      final now = DateTime(2026, 12, 21, 10, 0);
      expect(
        formatTaskCountdown(DateTime(2026, 12, 21, 10, 45), now: now),
        equals('1 小时内'),
      );
      expect(
        formatTaskCountdown(DateTime(2026, 12, 21, 14, 0), now: now),
        equals('4 小时后'),
      );
      expect(
        formatTaskCountdown(DateTime(2026, 12, 21, 23, 59), now: now),
        equals('今天 23:59'),
      );
      expect(
        formatTaskCountdown(DateTime(2026, 12, 24, 23, 59), now: now),
        equals('剩 3 天'),
      );
      expect(
        formatTaskCountdown(DateTime(2026, 12, 21, 9, 0), now: now),
        equals('已逾期'),
      );
      expect(
        formatTaskCountdown(DateTime(2026, 12, 18, 23, 59), now: now),
        equals('逾期 3 天'),
      );
      expect(
        formatTaskCountdown(
          DateTime(2026, 12, 18, 23, 59),
          now: now,
          isDone: true,
        ),
        equals('已完成'),
      );
    });
  });

  group('UX Review #19 — stripMarkdownPreview clean plain text', () {
    test('strips headings, lists, emphasis, code, links and table dividers', () {
      const md = '''
# 极限与连续
- [x] **定义**：当 `x -> 0` 时，*sin(x)/x = 1*
> 参考 [教材链接](https://example.com)

| 概念 | 结论 |
| --- | --- |
| 洛必达 | 0/0 型适用 |
''';
      final preview = stripMarkdownPreview(md);
      expect(preview, contains('极限与连续'));
      expect(preview, contains('定义：当 x -> 0 时，sin(x)/x = 1'));
      expect(preview, contains('参考 教材链接'));
      expect(preview, contains('洛必达 · 0/0 型适用'));
      expect(preview, isNot(contains('#')));
      expect(preview, isNot(contains('**')));
      expect(preview, isNot(contains('`')));
      expect(preview, isNot(contains('---')));
      expect(preview, isNot(contains('https://example.com')));
    });
  });

  group('UX Review #10 & #21 — UserFileSaveService real path reporting', () {
    test('returns user-chosen renamed path and formats readable short label', () async {
      final service = ScheduleBackupFileService(
        filePicker: _FakeFilePicker(
          result: r'C:\Users\OMEN\Desktop\ux-calendar-backup.json',
        ),
        pickerWritesBytes: false,
        fileWriter: (_, _) async {},
      );
      final savedPath = await service.saveJsonWithPath(
        jsonContent: '{}',
        fileName: 'schedule_backup_default.json',
      );
      expect(savedPath, equals(r'C:\Users\OMEN\Desktop\ux-calendar-backup.json'));
      expect(
        UserFileSaveService.formatSavedPathLabel(
          savedPath!,
          fallbackFileName: 'schedule_backup_default.json',
        ),
        equals('Desktop/ux-calendar-backup.json'),
      );
    });

    test('formats Android SAF content URI cleanly', () {
      const uri =
          'content://com.android.externalstorage.documents/document/primary%3ADownload%2Fmy_schedule.json';
      expect(
        UserFileSaveService.formatSavedPathLabel(
          uri,
          fallbackFileName: 'fallback.json',
        ),
        equals('Download/my_schedule.json'),
      );
    });
  });

  group('UX Review #3, #7 & #18 — CourseCard +N switcher & room ellipsis', () {
    testWidgets('invokes onStackBadgeTap and renders room cleanly without @', (
      tester,
    ) async {
      var badgeTapped = false;
      final course = Course(
        id: 'c-1',
        name: '高等数学',
        room: '教三-201',
        day: 1,
        startPeriod: 1,
        duration: 2,
        activeWeeks: const [1, 2, 3],
        colorValue: 0xFF8A4A35,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(const Color(0xFF8A4A35)),
          home: Scaffold(
            body: Center(
              child: CourseCard(
                course: course,
                width: 68,
                height: 112,
                stackCount: 2,
                onStackBadgeTap: () => badgeTapped = true,
              ),
            ),
          ),
        ),
      );

      expect(find.text('教三-201'), findsOneWidget);
      expect(find.text('@教三-201'), findsNothing);
      final roomText = tester.widget<Text>(find.text('教三-201'));
      expect(roomText.maxLines, equals(1));
      expect(roomText.softWrap, isFalse);

      await tester.tap(find.text('+1'));
      await tester.pump();
      expect(badgeTapped, isTrue);
    });
  });

  group('UX Review #2 & #16 — AccountAuthDialog unconfigured server feedback', () {
    testWidgets('shows unconfigured server error before email validation and on forgot password', (
      tester,
    ) async {
      final cloud = CloudSyncProvider();

      await tester.pumpWidget(
        ChangeNotifierProvider<CloudSyncProvider>.value(
          value: cloud,
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFF8A4A35)),
            home: const Scaffold(body: AccountAuthDialog()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap login with empty email -> must complain about unconfigured server FIRST
      await tester.tap(find.widgetWithText(FilledButton, '登录并开始同步'));
      await tester.pumpAndSettle();
      expect(find.textContaining('填写 Supabase 信息'), findsOneWidget);
      expect(find.textContaining('请输入有效的邮箱地址'), findsNothing);

      // Tap forgot password while unconfigured -> must show guidance instead of silently disabled
      await tester.tap(find.text('忘记密码？'));
      await tester.pumpAndSettle();
      expect(find.textContaining('找回密码'), findsOneWidget);
    });
  });

  group('UX Review #5 — OcrImportHelper unconfigured AI modal guidance', () {
    testWidgets('displays modal AlertDialog and triggers onOpenAiSettings CTA', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      addTearDown(() => tester.runAsync(() => env.raw.close()));

      final schedule = ScheduleProvider(db: env.db);
      final settings = SettingsProvider();
      await tester.runAsync(() async {
        await schedule.loadData();
        await settings.init();
      });

      var openedAiSettings = false;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFF8A4A35)),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => OcrImportHelper.importFromOcr(
                    ctx,
                    schedule,
                    settings,
                    onOpenAiSettings: () => openedAiSettings = true,
                  ),
                  child: const Text('触发识图'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('触发识图'));
      await tester.pumpAndSettle();

      expect(find.text('尚未配置 AI 识图引擎'), findsOneWidget);
      await tester.tap(find.text('前往配置 AI'));
      await tester.pumpAndSettle();
      expect(openedAiSettings, isTrue);
    });
  });

  group('UX Review #3, #13 & #20 — CourseEditBottomSheet conflict detection & defaults', () {
    testWidgets('warns on overlapping course save and respects initialWeeks', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      addTearDown(() => tester.runAsync(() => env.raw.close()));

      final schedule = ScheduleProvider(db: env.db);
      await tester.runAsync(() async {
        await schedule.loadData();
        await schedule.addCourse(
          Course(
            id: 'existing-overlap',
            name: '大学物理',
            room: '理科楼 101',
            day: 3,
            startPeriod: 1,
            duration: 2,
            activeWeeks: const [17],
            colorValue: 0xFF8A4A35,
          ),
        );
      });

      tester.view.physicalSize = const Size(1024, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ChangeNotifierProvider<ScheduleProvider>.value(
          value: schedule,
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFF8A4A35)),
            home: const Scaffold(
              body: CourseEditBottomSheet(
                initialDay: 3,
                initialStartPeriod: 1,
                initialDuration: 2,
                initialWeeks: [17],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextFormField).first, '数值分析');
      await tester.tap(find.byType(FilledButton).last);
      await tester.pumpAndSettle();

      expect(find.text('发现课程时间冲突'), findsOneWidget);
      expect(find.textContaining('大学物理'), findsOneWidget);

      await tester.tap(find.text('返回修改'));
      await tester.pumpAndSettle();
      expect(schedule.courses.length, equals(1));
    });
  });
}
