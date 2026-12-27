import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/course_edit_page.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/tabular_schedule_import_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_plan_preview_card.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

Uint8List _buildSampleMatrixXlsx() {
  final archive = Archive();

  void addXml(String path, String xml) {
    final bytes = utf8.encode(xml);
    archive.addFile(ArchiveFile(path, bytes.length, bytes));
  }

  addXml(
    'xl/workbook.xml',
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<sheets><sheet name="个人课表" sheetId="1" r:id="rId1" '
    'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"/></sheets>'
    '</workbook>',
  );

  final strings = [
    '节次',
    '星期一',
    '星期二',
    '星期三',
    '第1节',
    '第2节',
    '第3节',
    '数据结构\n(1-16周)\n张敏\n致知楼A301',
    '大学物理实验\n1-15单周\n王磊\n理学楼B204',
  ];
  final sstBuf = StringBuffer(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
    'count="${strings.length}" uniqueCount="${strings.length}">',
  );
  for (final s in strings) {
    final escaped = const HtmlEscape().convert(s);
    sstBuf.write('<si><t>$escaped</t></si>');
  }
  sstBuf.write('</sst>');
  addXml('xl/sharedStrings.xml', sstBuf.toString());

  // B2:B3 merged vertically (Monday period 1-2 -> duration 2);
  // D4 single cell (Wednesday period 3).
  addXml(
    'xl/worksheets/sheet1.xml',
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<sheetData>'
    '<row r="1">'
    '<c r="A1" t="s"><v>0</v></c>'
    '<c r="B1" t="s"><v>1</v></c>'
    '<c r="C1" t="s"><v>2</v></c>'
    '<c r="D1" t="s"><v>3</v></c>'
    '</row>'
    '<row r="2">'
    '<c r="A2" t="s"><v>4</v></c>'
    '<c r="B2" t="s"><v>7</v></c>'
    '</row>'
    '<row r="3">'
    '<c r="A3" t="s"><v>5</v></c>'
    '<c r="B3" t="s"><v>7</v></c>'
    '</row>'
    '<row r="4">'
    '<c r="A4" t="s"><v>6</v></c>'
    '<c r="D4" t="s"><v>8</v></c>'
    '</row>'
    '</sheetData>'
    '<mergeCells count="1">'
    '<mergeCell ref="B2:B3"/>'
    '</mergeCells>'
    '</worksheet>',
  );

  final encoded = ZipEncoder().encode(archive);
  return Uint8List.fromList(encoded);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Wave 2B — TabularScheduleImportService offline CSV/TSV/XLSX parser', () {
    test('parses row-per-course CSV with BOM, odd/even/range weeks, room and teacher', () {
      const csv = '\uFEFF课程名称,星期,节次,上课周数,教室,任课教师,备注\r\n'
          '"高等数学A(上)",周一,1-2,1-16周,理学楼 101,陈教授,带教材\r\n'
          '线性代数,星期三,3-4,"1-15单",致远楼 203,刘老师,\r\n'
          '大学英语听说,5,5-6,"2-16双周",外语楼 402,Sarah,耳机\r\n';

      final res = TabularScheduleImportService.parseCsv(
        csv,
        scheduleSetId: 'sem-2026',
        maxWeeks: 18,
        maxPeriods: 12,
        sourceName: 'courses.csv',
      );

      expect(res.detectedFormat, equals('list'));
      expect(res.courses, hasLength(3));

      final math = res.courses[0];
      expect(math.name, equals('高等数学A(上)'));
      expect(math.day, equals(1));
      expect(math.startPeriod, equals(1));
      expect(math.duration, equals(2));
      expect(math.activeWeeks, equals(List.generate(16, (i) => i + 1)));
      expect(math.room, equals('理学楼 101'));
      expect(math.teacher, equals('陈教授'));

      final algebra = res.courses[1];
      expect(algebra.day, equals(3));
      expect(algebra.startPeriod, equals(3));
      expect(algebra.duration, equals(2));
      expect(algebra.activeWeeks, equals([1, 3, 5, 7, 9, 11, 13, 15]));

      final english = res.courses[2];
      expect(english.day, equals(5));
      expect(english.startPeriod, equals(5));
      expect(english.duration, equals(2));
      expect(english.activeWeeks, equals([2, 4, 6, 8, 10, 12, 14, 16]));
    });

    test('parses TSV list format seamlessly', () {
      const tsv = '课程\t周几\t开始节次\t结束节次\t周次\t地点\n'
          '操作系统\t周二\t3\t4\t1-8,10-16\t计科楼305\n';
      final res = TabularScheduleImportService.parseCsv(
        tsv,
        scheduleSetId: 'sem-2026',
      );
      expect(res.courses, hasLength(1));
      expect(res.courses.single.name, equals('操作系统'));
      expect(res.courses.single.day, equals(2));
      expect(res.courses.single.startPeriod, equals(3));
      expect(res.courses.single.duration, equals(2));
      expect(res.courses.single.activeWeeks.contains(9), isFalse);
      expect(res.courses.single.activeWeeks.length, equals(15));
    });

    test('parses 2D XLSX timetable matrix with vertical <mergeCell> span', () {
      final bytes = _buildSampleMatrixXlsx();
      final res = TabularScheduleImportService.parseXlsxBytes(
        bytes,
        scheduleSetId: 'sem-2026',
        maxWeeks: 18,
        maxPeriods: 12,
        sourceName: 'timetable.xlsx',
      );

      expect(res.detectedFormat, equals('matrix'));
      expect(res.courses, hasLength(2));

      final ds = res.courses.firstWhere((c) => c.name.contains('数据结构'));
      expect(ds.day, equals(1));
      expect(ds.startPeriod, equals(1));
      expect(ds.duration, equals(2)); // Derived from B2:B3 merged cells!
      expect(ds.activeWeeks, equals(List.generate(16, (i) => i + 1)));

      final phys = res.courses.firstWhere((c) => c.name.contains('大学物理实验'));
      expect(phys.day, equals(3));
      expect(phys.startPeriod, equals(3));
      expect(phys.activeWeeks, equals([1, 3, 5, 7, 9, 11, 13, 15]));
    });

    test('rejects empty CSV with friendly TabularScheduleParseException', () {
      expect(
        () => TabularScheduleImportService.parseCsv(
          '   \n  ',
          scheduleSetId: 'sem-1',
        ),
        throwsA(isA<TabularScheduleParseException>()),
      );
    });
  });

  group('Wave 2C — QuizAttempt spaced-mastery intervals and priority score', () {
    test('computes spaced intervals [1, 3, 7, 14, 30]d and orders wrong > due > new > learning > mastered', () {
      final base = DateTime.utc(2026, 10, 1, 8, 0);

      final wrong = QuizAttempt(
        questionId: 'q-wrong',
        isWrong: true,
        wrongCount: 2,
        correctCount: 1,
        lastReviewedAt: base,
      );
      expect(wrong.reviewInterval, equals(Duration.zero));
      expect(wrong.masteryTier(base), equals(QuizMasteryTier.wrong));
      expect(wrong.isDueForReview(base), isTrue);

      final step1 = QuizAttempt(
        questionId: 'q-step1',
        isWrong: false,
        wrongCount: 0,
        correctCount: 1,
        lastReviewedAt: base,
      );
      expect(step1.reviewInterval, equals(const Duration(days: 1)));
      expect(
        step1.masteryTier(base.add(const Duration(hours: 12))),
        equals(QuizMasteryTier.learning),
      );
      expect(
        step1.masteryTier(base.add(const Duration(hours: 25))),
        equals(QuizMasteryTier.due),
      );

      final mastered = QuizAttempt(
        questionId: 'q-mastered',
        isWrong: false,
        wrongCount: 0,
        correctCount: 4,
        lastReviewedAt: base,
      );
      expect(mastered.reviewInterval, equals(const Duration(days: 14)));
      expect(
        mastered.masteryTier(base.add(const Duration(days: 2))),
        equals(QuizMasteryTier.mastered),
      );

      final checkClock = base.add(const Duration(hours: 30));
      final wrongScore = wrong.reviewPriorityScore(checkClock);
      final dueScore = step1.reviewPriorityScore(checkClock);
      const newQuestionScore = 450;
      final learningFresh = QuizAttempt(
        questionId: 'q-learning',
        isWrong: false,
        wrongCount: 0,
        correctCount: 1,
        lastReviewedAt: checkClock,
      ).reviewPriorityScore(checkClock);
      final masteredScore = mastered.reviewPriorityScore(checkClock);

      expect(wrongScore, greaterThan(dueScore));
      expect(dueScore, greaterThan(newQuestionScore));
      expect(newQuestionScore, greaterThan(learningFresh));
      expect(learningFresh, greaterThan(masteredScore));
    });
  });

  group('Wave 1 & Wave 2A — Multi-slot creation, empty-ID slot fix, and subject rename disambiguation', () {
    test('addCourses populates authoritative subjectId and updateCourse disambiguates whole-subject rename vs single-slot split', () async {
      SharedPreferences.setMockInitialValues({});
      final (:raw, :db) = await _openInMemoryDb();
      addTearDown(() async => raw.close());

      final schedule = ScheduleProvider(db: db);
      await schedule.loadData();

      await schedule.addCourses([
        Course(
          id: 'slot-1',
          name: '计算机网络',
          teacher: '林教授',
          room: '信工楼 201',
          day: 1,
          startPeriod: 1,
          duration: 2,
          activeWeeks: const [1, 2, 3, 4, 5, 6, 7, 8],
        ),
        Course(
          id: 'slot-2',
          name: '计算机网络',
          teacher: '林教授',
          room: '信工楼 305（实验）',
          day: 4,
          startPeriod: 3,
          duration: 2,
          activeWeeks: const [1, 3, 5, 7],
        ),
      ]);

      expect(schedule.courses, hasLength(2));
      final firstSubjectId = schedule.courses.first.subjectId;
      expect(firstSubjectId, isNotNull);
      expect(firstSubjectId, isNotEmpty);
      expect(schedule.courses.last.subjectId, equals(firstSubjectId));

      // 1) renameWholeSubject: true -> both slots update to new subject name & keep same subjectId
      final slot1Edited = schedule.courses
          .firstWhere((c) => c.id == 'slot-1')
          .copyWith(name: '计算机网络（荣誉）');
      await schedule.updateCourse(slot1Edited, renameWholeSubject: true);

      expect(
        schedule.courses.map((c) => c.name).toSet(),
        equals({'计算机网络（荣誉）'}),
      );
      expect(
        schedule.courses.map((c) => c.subjectId).toSet(),
        equals({firstSubjectId}),
      );

      // 2) renameWholeSubject: false -> only edited slot splits into a new subject; sibling stays intact
      final slot2Split = schedule.courses
          .firstWhere((c) => c.id == 'slot-2')
          .copyWith(name: '网络协议综合实验');
      await schedule.updateCourse(slot2Split, renameWholeSubject: false);

      final after1 = schedule.courses.firstWhere((c) => c.id == 'slot-1');
      final after2 = schedule.courses.firstWhere((c) => c.id == 'slot-2');
      expect(after1.name, equals('计算机网络（荣誉）'));
      expect(after1.subjectId, equals(firstSubjectId));
      expect(after2.name, equals('网络协议综合实验'));
      expect(after2.subjectId, isNot(equals(firstSubjectId)));
    });

    testWidgets('CourseEditBottomSheet with empty-ID template (SubjectSpaceView add-slot flow) generates UUID and preserves subjectId', (tester) async {
      tester.view.physicalSize = const Size(1280, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final env = (await tester.runAsync(_openInMemoryDb))!;
      addTearDown(() => tester.runAsync(() => env.raw.close()));

      final schedule = ScheduleProvider(db: env.db);
      final workspace = WorkspaceProvider(
        db: env.db,
        onScheduleTaskReminders: (_) async {},
      );
      late Subject createdSubject;
      await tester.runAsync(() async {
        await schedule.loadData();
        await workspace.syncSemester(schedule.activeSetId);
        createdSubject = await workspace.createSubject(
          name: '编译原理',
          teacher: '周教授',
          colorValue: 0xFFC6613F,
        );
      });

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: schedule),
            ChangeNotifierProvider.value(value: workspace),
          ],
          child: MaterialApp(
            theme: buildLightTheme(const Color(0xFF8A4A35)),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => FilledButton(
                  onPressed: () => CourseEditBottomSheet.show(
                    ctx,
                    course: Course(
                      id: '',
                      subjectId: createdSubject.id,
                      name: createdSubject.name,
                      teacher: createdSubject.teacher,
                      day: 2,
                      startPeriod: 3,
                      duration: 2,
                      activeWeeks: const [1, 2, 3, 4],
                      colorValue: createdSubject.colorValue,
                      scheduleSetId: schedule.activeSetId,
                      reminderMinutesBefore: 0,
                    ),
                  ),
                  child: const Text('打开添课'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开添课'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      for (int i = 0;
          i < 30 &&
              (schedule.courses.isEmpty ||
                  find.byType(CourseEditBottomSheet).evaluate().isNotEmpty);
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(schedule.courses, hasLength(1));
      expect(schedule.courses.single.id, isNotEmpty);
      expect(schedule.courses.single.subjectId, equals(createdSubject.id));
      expect(schedule.courses.single.name, equals('编译原理'));
      // 等待后台 WorkspaceProvider.refresh 完成，避免 tearDown 提前关库日志干扰
      for (int i = 0; i < 15 && workspace.loading; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    });
  });

  group('Wave 1 — AiPlanPreviewCard out-of-range date clamp & inline quiz repair unlock', () {
    testWidgets('clamps out-of-range task year safely and unlocks repaired quiz question', (tester) async {
      final taskOp = StagedTaskEventOp(
        id: 't-1',
        event: TaskEvent(
          semesterId: 'sem-1',
          kind: TaskEventKind.ddl,
          title: '远期论文截止',
          dueAt: DateTime(2099, 6, 15, 23, 59),
        ),
        subjectName: '软件工程',
      );
      final brokenQuizOp = StagedQuizQuestionOp(
        id: 'q-1',
        resolutionKey: '软件工程',
        subjectName: '软件工程',
        question: QuizQuestion(
          subjectId: 'sub-1',
          kind: QuizQuestionKind.single,
          stem: '以下哪项属于敏捷宣言核心价值？',
          options: const {'A': '个体和互动高于流程和工具', 'B': '详尽的文档'},
          answer: '',
        ),
        selected: false,
        validationWarning: '单选题缺少标准答案',
      );
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.general,
        summary: '测试计划',
        activeSemesterId: 'sem-1',
        activeSemesterName: '2026秋',
        taskEvents: [taskOp],
        quizQuestions: [brokenQuizOp],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(const Color(0xFF8A4A35)),
          home: Scaffold(
            body: SingleChildScrollView(
              child: AiPlanPreviewCard(
                plan: plan,
                commitStatus: AiChatCommitStatus.pending,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Open task inline edit dialog and tap date picker button — must NOT crash on year 2099!
      await tester.tap(find.byTooltip('编辑待办 / 考试'));
      await tester.pumpAndSettle();
      expect(find.text('编辑待办 / 考试'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.calendar_today_outlined));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(DatePickerDialog))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存修正'));
      await tester.pumpAndSettle();

      // 2) Open locked quiz question inline edit dialog, supply valid answer 'A', and verify unlock!
      expect(brokenQuizOp.selected, isFalse);
      expect(brokenQuizOp.validationWarning, isNotNull);

      await tester.tap(find.byTooltip('编辑题目'));
      await tester.pumpAndSettle();
      expect(find.text('编辑待入库题目'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, '标准答案（如 A 或 AB）'),
        'A',
      );
      await tester.tap(find.text('保存修正'));
      await tester.pumpAndSettle();

      expect(brokenQuizOp.question.answer, equals('A'));
      expect(brokenQuizOp.validationWarning, isNull);
      expect(brokenQuizOp.selected, isTrue);
    });
  });
}
