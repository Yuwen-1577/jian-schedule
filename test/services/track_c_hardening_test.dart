import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/course.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/ai_orchestrator_service.dart';
import 'package:simple_schedule/services/ai_quiz_generator.dart';
import 'package:simple_schedule/services/ai_target_resolver.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/wakeup_bin_parser.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_assistant_sheet.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

class _RecordingAiGateway implements AiGateway {
  _RecordingAiGateway(this._responses);

  final List<String> _responses;
  int callCount = 0;
  final List<String> capturedUserPrompts = [];

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  }) async {
    capturedUserPrompts.add(userPrompt);
    final idx = callCount++;
    final res = idx < _responses.length ? _responses[idx] : _responses.last;
    onDelta?.call(res);
    return res;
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

Uint8List _zipEntries(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, data) {
    archive.addFile(ArchiveFile(name, data.length, data));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 构造一个带自定义宽高的最小合法 PNG 文件头（含 PNG 签名 + IHDR 块）。
Uint8List _buildMinimalPngHeader(int width, int height) {
  final bytes = ByteData(29);
  const sig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (var i = 0; i < sig.length; i++) {
    bytes.setUint8(i, sig[i]);
  }
  bytes.setUint32(8, 13, Endian.big); // IHDR length
  bytes.setUint8(12, 0x49); // 'I'
  bytes.setUint8(13, 0x48); // 'H'
  bytes.setUint8(14, 0x44); // 'D'
  bytes.setUint8(15, 0x52); // 'R'
  bytes.setUint32(16, width, Endian.big);
  bytes.setUint32(20, height, Endian.big);
  bytes.setUint8(24, 8);
  bytes.setUint8(25, 2);
  return bytes.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Track C — P1-16 AI Orchestration & Validation Hardening', () {
    test(
      'preserves course identity suffixes while keeping suffix-less alias ambiguous',
      () {
        expect(
          AiTargetResolver.normalizeName('高等数学(一)'),
          isNot(AiTargetResolver.normalizeName('高等数学(二)')),
        );
        expect(
          AiTargetResolver.computeSubjectSimilarity('高等数学(一)', '高等数学(二)'),
          lessThanOrEqualTo(0.52),
        );

        final existing = [
          Subject(
            id: 'sub-math-1',
            semesterId: defaultSetId,
            name: '高等数学(一)',
            teacher: '王教授',
            colorValue: presetColors[0],
          ),
          Subject(
            id: 'sub-math-2',
            semesterId: defaultSetId,
            name: '高等数学(二)',
            teacher: '李教授',
            colorValue: presetColors[1],
          ),
        ];

        // 明确带序号 (二) 时精准绑定到高等数学(二)，不会误绑 (一)
        final exactTwo = AiTargetResolver.resolveSubject(
          key: AiTargetResolver.normalizeName('高等数学(二)'),
          proposedName: '高等数学(二)',
          existingSubjects: existing,
          fallbackColorValue: presetColors[2],
        );
        expect(exactTwo.isAmbiguous, isFalse);
        expect(exactTwo.matchedSubjectId, 'sub-math-2');
        expect(exactTwo.createNew, isFalse);

        // 带序号 (三) 但库里只有 (一)/(二) 时绝不静默误合并到 (一)
        final newThree = AiTargetResolver.resolveSubject(
          key: AiTargetResolver.normalizeName('高等数学(三)'),
          proposedName: '高等数学(三)',
          existingSubjects: existing,
          fallbackColorValue: presetColors[3],
        );
        expect(newThree.matchedSubjectId, isNull);
        expect(newThree.createNew, isTrue);

        // 不带序号的简称「高数」仍应触发歧义消歧（保留两个候选）
        final ambiguous = AiTargetResolver.resolveSubject(
          key: AiTargetResolver.normalizeName('高数'),
          proposedName: '高数',
          existingSubjects: existing,
          fallbackColorValue: presetColors[4],
        );
        expect(ambiguous.isAmbiguous, isTrue);
        expect(ambiguous.candidates.length, 2);
      },
    );

    test(
      'applies teacher conflict penalty to prevent silent merge across different teachers',
      () {
        final existing = [
          Subject(
            id: 'sub-phy-1',
            semesterId: defaultSetId,
            name: '大学物理',
            teacher: '张教授',
            colorValue: presetColors[0],
          ),
        ];

        final differentTeacher = AiTargetResolver.resolveSubject(
          key: AiTargetResolver.normalizeName('大学物理'),
          proposedName: '大学物理',
          proposedTeacher: '陈教授',
          existingSubjects: existing,
          fallbackColorValue: presetColors[1],
        );
        // 名称完全相同(1.0) - 教师冲突惩罚(0.22) = 0.78 < 0.82 -> 触发消歧而非静默自动合并
        expect(differentTeacher.isAmbiguous, isTrue);
        expect(differentTeacher.needsDisambiguation, isTrue);
        expect(differentTeacher.confidence, lessThan(0.82));
      },
    );

    test(
      'AiQuizGenerator & AiTargetResolver reject answers outside options or invalid judge answers',
      () {
        final rawJson = jsonEncode({
          'questions': [
            {
              'chapter': '第1章',
              'kind': 'single',
              'stem': '错误答案越界单选',
              'options': {'A': '1', 'B': '2', 'C': '3', 'D': '4'},
              'answer': 'E',
              'explanation': '越界答案',
            },
            {
              'chapter': '第1章',
              'kind': 'judge',
              'stem': '非法判断题答案',
              'options': {},
              'answer': 'MAYBE',
              'explanation': '非法',
            },
            {
              'chapter': '第1章',
              'kind': 'multi',
              'stem': '合法多选题',
              'options': {'A': '甲', 'B': '乙', 'C': '丙'},
              'answer': 'A,C',
              'explanation': '正确',
            },
            {
              'chapter': '第1章',
              'kind': 'judge',
              'stem': '合法判断题',
              'options': {},
              'answer': '对',
              'explanation': '正确',
            },
          ],
        });

        final parsed = AiQuizGenerator.parseGeneratedQuestions(
          rawOutput: rawJson,
          subjectId: 'sub-1',
        );
        expect(parsed.length, 2);
        expect(parsed[0].kind, QuizQuestionKind.multi);
        expect(parsed[0].answer, 'AC');
        expect(parsed[1].kind, QuizQuestionKind.judge);
        expect(parsed[1].answer, 'T');

        expect(
          AiTargetResolver.validateQuizQuestion(
            QuizQuestion(
              id: 'q-bad',
              subjectId: 'sub-1',
              kind: QuizQuestionKind.single,
              stem: '坏题',
              options: const {'A': '一', 'B': '二'},
              answer: 'C',
            ),
          ),
          isNotNull,
        );
        expect(
          AiTargetResolver.validateQuizQuestion(
            QuizQuestion(
              id: 'q-bad-judge',
              subjectId: 'sub-1',
              kind: QuizQuestionKind.judge,
              stem: '坏判断',
              answer: 'X',
            ),
          ),
          isNotNull,
        );
      },
    );

    test(
      'orchestrator refuses fabricated dueAt/weeks and flags intra-plan conflicts & duplicates',
      () async {
        final ctx = await _openInMemoryDb();
        addTearDown(ctx.raw.close);

        final gateway = _RecordingAiGateway([
          jsonEncode({
            'workflowKind': 'notice_schedule_ddl',
            'summary': '边界测试',
            'subjects': [
              {'name': '操作系统', 'teacher': '周老师'},
            ],
            'scheduleSlots': [
              {
                'subjectName': '操作系统',
                'action': 'create',
                'day': 1,
                'startPeriod': 1,
                'duration': 2,
                'room': '教一101',
                'activeWeeks': [3, 4],
              },
              {
                // 与计划内前一条排课同周同节冲突
                'subjectName': '操作系统',
                'action': 'create',
                'day': 1,
                'startPeriod': 2,
                'duration': 2,
                'room': '教一202',
                'activeWeeks': [3],
              },
              {
                // 缺少 moveWeeks 与 activeWeeks 的调课，绝不能伪造 1-16 周
                'subjectName': '操作系统',
                'action': 'reschedule',
                'day': 2,
                'startPeriod': 3,
                'duration': 2,
                'room': '教二305',
                'activeWeeks': [],
                'moveWeeks': [],
              },
            ],
            'taskEvents': [
              {
                // 缺少截止日期，绝不能伪造 now + 2 天
                'subjectName': '操作系统',
                'kind': 'ddl',
                'title': '无明确截止时间的实验报告',
              },
              {
                'subjectName': '操作系统',
                'kind': 'ddl',
                'title': '实验一提交',
                'dueAt': '2026-10-15 23:59',
              },
              {
                // 与前一条计划内任务在 24 小时内同名重复
                'subjectName': '操作系统',
                'kind': 'ddl',
                'title': '实验一提交',
                'dueAt': '2026-10-16 12:00',
              },
            ],
          }),
        ]);

        final orchestrator = AiOrchestratorService(
          gateway: gateway,
          db: ctx.db,
        );
        final plan = await orchestrator.analyzeAndPlan(
          request: const AiOrchestrationRequest(
            prompt: '解析通知',
            generateQuizzes: false,
          ),
          context: AiContextSnapshot(
            semesterId: defaultSetId,
            semesterName: '2026秋',
            semesterStart: DateTime(2026, 9, 7),
            timeSlots: defaultTimeSlots,
            subjects: const [],
            courses: const [],
            pendingTasks: const [],
            now: DateTime(2026, 10, 1, 10, 0),
          ),
        );

        expect(plan.scheduleSlots.length, 3);
        // 计划内成对冲突检测（冲突双方均标出告警）
        expect(plan.scheduleSlots[0].conflictWarning, isNotNull);
        expect(plan.scheduleSlots[0].conflictWarning, contains('本批次'));
        expect(plan.scheduleSlots[1].conflictWarning, isNotNull);
        expect(plan.scheduleSlots[1].conflictWarning, contains('本批次'));
        // 缺失周次不伪造 1-16 周，默认取消勾选并给校验提示
        expect(plan.scheduleSlots[2].selected, isFalse);
        expect(plan.scheduleSlots[2].validationWarning, isNotNull);

        expect(plan.taskEvents.length, 3);
        // 缺失日期不伪造 now+2d，默认取消勾选
        expect(plan.taskEvents[0].selected, isFalse);
        expect(plan.taskEvents[0].validationWarning, isNotNull);
        // 计划内 24h 同名去重
        expect(plan.taskEvents[1].isPossibleDuplicate, isFalse);
        expect(plan.taskEvents[2].isPossibleDuplicate, isTrue);
        expect(plan.taskEvents[2].selected, isFalse);
      },
    );

    test(
      'applyAiActionPlan enforces live semester maxPeriod inside transaction',
      () async {
        final ctx = await _openInMemoryDb();
        addTearDown(ctx.raw.close);

        // 将当前学期时间表缩短为仅 8 节
        await ctx.db.saveTimeSlots(
          defaultTimeSlots.take(8).toList(),
          semesterId: defaultSetId,
        );

        final resolution = AiSubjectResolution(
          key: '离散数学',
          proposedName: '离散数学',
          proposedColorValue: 0xFFC6613F,
          assignedSubjectId: 'sub-discrete',
          createNew: true,
        );
        final plan = AiActionPlan(
          workflowKind: AiWorkflowKind.general,
          summary: '超节次校验测试',
          activeSemesterId: defaultSetId,
          activeSemesterName: '默认课表',
          subjectResolutions: [resolution],
          subjects: [
            StagedSubjectOp(
              id: 'op-sub',
              resolutionKey: '离散数学',
              subjectId: 'sub-discrete',
              semesterId: defaultSetId,
              name: '离散数学',
              colorValue: 0xFFC6613F,
              isNew: true,
            ),
          ],
          scheduleSlots: [
            StagedScheduleSlotOp(
              id: 'op-slot-oob',
              slotId: 'slot-oob-1',
              resolutionKey: '离散数学',
              subjectId: 'sub-discrete',
              subjectName: '离散数学',
              day: 1,
              startPeriod: 7,
              duration: 4, // 7 + 4 - 1 = 10 > 8
              activeWeeks: const [1, 2],
            ),
          ],
        );

        await expectLater(
          ctx.db.applyAiActionPlan(plan),
          throwsA(isA<StateError>()),
        );
        // 事务应完整回滚，不残留半成品科目
        final subjects = await ctx.db.getSubjectsBySemester(defaultSetId);
        expect(subjects, isEmpty);
      },
    );
  });

  group(
    'Track C — P1-18 Document, Archive, XML, PDF, Image & WakeUp Bounds',
    () {
      test('rejects high-ratio ZIP bomb before decompression', () async {
        final hugeRepetitiveXml = utf8.encode(
          '<w:document><w:body><w:p><w:t>${'A' * (3 * 1024 * 1024)}</w:t></w:p></w:body></w:document>',
        );
        final zipBomb = _zipEntries({'word/document.xml': hugeRepetitiveXml});
        expect(zipBomb.length, lessThan(20 * 1024));

        final att = await DocumentExtractService.extractFromBytes(
          bytes: zipBomb,
          fileName: 'bomb.docx',
        );
        expect(att.hasError, isTrue);
        expect(att.errorMessage, contains('压缩比'));
      });

      test('rejects ZIP with excessive entry count (>500)', () async {
        final entries = <String, List<int>>{
          for (var i = 0; i < 505; i++) 'entry_$i.txt': const [65],
        };
        final zipBytes = _zipEntries(entries);
        final att = await DocumentExtractService.extractFromBytes(
          bytes: zipBytes,
          fileName: 'many_entries.docx',
        );
        expect(att.hasError, isTrue);
        expect(att.errorMessage, contains('过多条目'));
      });

      test(
        'rejects DOCX containing DOCTYPE/ENTITY or excessive XML nesting (>64)',
        () async {
          final entityXml = utf8.encode(
            '<!DOCTYPE foo [<!ENTITY xxe "boom">]><w:document><w:body><w:p><w:t>&xxe;</w:t></w:p></w:body></w:document>',
          );
          final attEntity = await DocumentExtractService.extractFromBytes(
            bytes: _zipEntries({'word/document.xml': entityXml}),
            fileName: 'xxe.docx',
          );
          expect(attEntity.hasError, isTrue);
          expect(attEntity.errorMessage, contains('DTD'));

          final open = List.filled(70, '<a>').join();
          final close = List.filled(70, '</a>').join();
          final deepXml = utf8.encode(
            '<w:document>$open text $close</w:document>',
          );
          final attDeep = await DocumentExtractService.extractFromBytes(
            bytes: _zipEntries({'word/document.xml': deepXml}),
            fileName: 'deep.docx',
          );
          expect(attDeep.hasError, isTrue);
          expect(attDeep.errorMessage, contains('嵌套深度'));
        },
      );

      test(
        'caps PDF extraction at maxPdfPagesToInspect (80) with truncation warning',
        () async {
          final doc = PdfDocument();
          final font = PdfStandardFont(PdfFontFamily.helvetica, 12);
          for (var i = 1; i <= 85; i++) {
            final page = doc.pages.add();
            page.graphics.drawString(
              'Lecture Page $i Content: Operating Systems Scheduling Deadlock Virtual Memory File Systems Networking TCP UDP Protocol Analysis.',
              font,
              bounds: const Rect.fromLTWH(20, 20, 500, 120),
            );
          }
          final pdfBytes = Uint8List.fromList(await doc.save());
          doc.dispose();

          final att = await DocumentExtractService.extractFromBytes(
            bytes: pdfBytes,
            fileName: 'long_slides.pdf',
          );
          expect(att.hasError, isFalse);
          expect(att.pageCount, 85);
          expect(att.warningMessage, contains('80'));
          expect(att.extractedText, contains('Lecture Page 1 Content'));
          expect(att.extractedText, isNot(contains('Lecture Page 85 Content')));
        },
      );

      test(
        'inspectImageBytes rejects disguised text and oversized dimensions, accepts valid PNG',
        () async {
          final disguised = Uint8List.fromList(
            utf8.encode('not really a png image'),
          );
          final badAtt = await DocumentExtractService.extractFromBytes(
            bytes: disguised,
            fileName: 'fake.png',
          );
          expect(badAtt.hasError, isTrue);
          expect(badAtt.errorMessage, contains('不是有效的图片文件'));

          final oversizedPng = _buildMinimalPngHeader(20000, 20000);
          final bigAtt = await DocumentExtractService.extractFromBytes(
            bytes: oversizedPng,
            fileName: 'huge_dims.png',
          );
          expect(bigAtt.hasError, isTrue);
          expect(bigAtt.errorMessage, contains('分辨率过大'));

          final validPng = _buildMinimalPngHeader(800, 600);
          final okAtt = await DocumentExtractService.extractFromBytes(
            bytes: validPng,
            fileName: 'ok.png',
          );
          expect(okAtt.hasError, isFalse);
          expect(okAtt.mimeType, 'image/png');
        },
      );

      test('WakeupBinParser enforces maxLines, maxJsonDepth, and maxItems', () {
        final tooManyLines = List.filled(2005, '{}').join('\n');
        expect(
          () => WakeupBinParser.parseText(tooManyLines),
          throwsA(isA<WakeupBinParseException>()),
        );

        final deepJson = '${'[' * 20}1${']' * 20}';
        expect(
          () => WakeupBinParser.parseText(deepJson),
          throwsA(isA<WakeupBinParseException>()),
        );

        final manyItems = List.generate(
          5005,
          (i) => {
            'id': 1,
            'day': 1,
            'startNode': 1,
            'step': 2,
            'startWeek': 1,
            'endWeek': 16,
          },
        );
        final payload = [
          jsonEncode({
            'tableName': '爆量测试',
            'startDate': '2026-09-07',
            'maxWeek': 16,
          }),
          jsonEncode([
            {'id': 1, 'courseName': '高数'},
          ]),
          jsonEncode(manyItems),
        ].join('\n');
        expect(
          () => WakeupBinParser.parseText(payload),
          throwsA(isA<WakeupBinParseException>()),
        );
      });
    },
  );

  group('Track C — P1-20 AI Data Disclosure, Consent & Context Minimization', () {
    test(
      'SettingsProvider persists route-scoped consent and context toggle',
      () async {
        SharedPreferences.setMockInitialValues({});
        final settings = SettingsProvider();
        await settings.init();

        expect(settings.hasAiDataConsentFor(AiRouteMode.serverManaged), isFalse);
        expect(settings.hasAiDataConsentFor(AiRouteMode.customApiKey), isFalse);
        expect(settings.aiShareWorkspaceContext, isTrue);

        await settings.setAiDataConsent(AiRouteMode.customApiKey, true);
        await settings.setAiShareWorkspaceContext(false);

        final reloaded = SettingsProvider();
        await reloaded.init();
        expect(reloaded.hasAiDataConsentFor(AiRouteMode.customApiKey), isTrue);
        expect(
          reloaded.hasAiDataConsentFor(AiRouteMode.serverManaged),
          isFalse,
        );
        expect(reloaded.aiShareWorkspaceContext, isFalse);

        await reloaded.resetAiDataConsents();
        expect(reloaded.hasAiDataConsentFor(AiRouteMode.customApiKey), isFalse);
        expect(
          reloaded.hasAiDataConsentFor(AiRouteMode.serverManaged),
          isFalse,
        );
      },
    );

    test(
      'orchestrator omits local courses, tasks, and wrong quizzes when includeWorkspaceContext is false',
      () async {
        final ctx = await _openInMemoryDb();
        addTearDown(ctx.raw.close);

        await ctx.db.upsertSubject(
          Subject(
            id: 'sub-secret',
            semesterId: defaultSetId,
            name: '机密课程XYZ',
            teacher: '机密教师',
            colorValue: presetColors[0],
          ),
        );
        await ctx.db.insertQuizQuestions([
          QuizQuestion(
            id: 'q-wrong-1',
            subjectId: 'sub-secret',
            chapter: '第1章',
            kind: QuizQuestionKind.single,
            stem: 'SECRET_WRONG_QUIZ_STEM_999',
            options: const {'A': '对', 'B': '错'},
            answer: 'A',
          ),
        ]);
        await ctx.db.recordQuizAttempt(
          questionId: 'q-wrong-1',
          correct: false,
        );

        final gateway = _RecordingAiGateway([
          jsonEncode({'workflowKind': 'wrong_quiz_review', 'summary': 'ok'}),
          jsonEncode({'workflowKind': 'wrong_quiz_review', 'summary': 'ok'}),
        ]);
        final orchestrator = AiOrchestratorService(gateway: gateway, db: ctx.db);

        final snapshot = AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '秘密学期名ABC',
          semesterStart: DateTime(2026, 9, 7),
          timeSlots: defaultTimeSlots,
          subjects: [
            Subject(
              id: 'sub-secret',
              semesterId: defaultSetId,
              name: '机密课程XYZ',
              teacher: '机密教师',
              colorValue: presetColors[0],
            ),
          ],
          courses: [
            Course(
              id: 'c-secret',
              name: '机密课程XYZ',
              room: '秘密教室404',
              teacher: '机密教师',
              day: 1,
              startPeriod: 1,
              duration: 2,
              activeWeeks: const [1, 2],
              colorValue: presetColors[0],
              scheduleSetId: defaultSetId,
            ),
          ],
          pendingTasks: [
            TaskEvent(
              id: 't-secret',
              semesterId: defaultSetId,
              subjectId: 'sub-secret',
              kind: TaskEventKind.ddl,
              title: 'SECRET_TASK_TITLE_777',
              dueAt: DateTime(2026, 10, 20, 23, 59),
            ),
          ],
          now: DateTime(2026, 10, 1),
        );

        // 关闭上下文共享
        await orchestrator.analyzeAndPlan(
          request: const AiOrchestrationRequest(
            prompt: '帮我做错题复盘',
            workflowHint: AiWorkflowKind.wrongQuizReview,
            generateQuizzes: false,
            includeWorkspaceContext: false,
          ),
          context: snapshot,
        );
        final redactedPrompt = gateway.capturedUserPrompts.first;
        expect(redactedPrompt, isNot(contains('秘密学期名ABC')));
        expect(redactedPrompt, isNot(contains('机密课程XYZ')));
        expect(redactedPrompt, isNot(contains('秘密教室404')));
        expect(redactedPrompt, isNot(contains('SECRET_TASK_TITLE_777')));
        expect(redactedPrompt, isNot(contains('SECRET_WRONG_QUIZ_STEM_999')));

        // 开启上下文共享
        await orchestrator.analyzeAndPlan(
          request: const AiOrchestrationRequest(
            prompt: '帮我做错题复盘',
            workflowHint: AiWorkflowKind.wrongQuizReview,
            generateQuizzes: false,
            includeWorkspaceContext: true,
          ),
          context: snapshot,
        );
        final fullPrompt = gateway.capturedUserPrompts[1];
        expect(fullPrompt, contains('秘密学期名ABC'));
        expect(fullPrompt, contains('机密课程XYZ'));
        expect(fullPrompt, contains('SECRET_TASK_TITLE_777'));
        expect(fullPrompt, contains('SECRET_WRONG_QUIZ_STEM_999'));
      },
    );

    testWidgets(
      'AiAssistantSheet blocks network call until user confirms consent dialog',
      (tester) async {
        final setup = await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          final ctx = await _openInMemoryDb();
          final settings = SettingsProvider();
          await settings.init();
          final schedule = ScheduleProvider(db: ctx.db);
          await schedule.loadData();
          final workspace = WorkspaceProvider(db: ctx.db);
          await workspace.syncSemester(schedule.activeSetId, force: true);
          return (
            raw: ctx.raw,
            db: ctx.db,
            settings: settings,
            schedule: schedule,
            workspace: workspace,
          );
        });
        final s = setup!;
        addTearDown(() async => tester.runAsync(s.raw.close));

        final gateway = _RecordingAiGateway([
          jsonEncode({
            'workflowKind': 'notice_schedule_ddl',
            'summary': '识别 1 条任务',
            'taskEvents': [
              {
                'subjectName': '高等数学',
                'kind': 'ddl',
                'title': '作业一',
                'dueAt': '2026-10-20 23:59',
              },
            ],
          }),
        ]);

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: s.settings),
              ChangeNotifierProvider.value(value: s.schedule),
              ChangeNotifierProvider.value(value: s.workspace),
            ],
            child: MaterialApp(
              theme: buildLightTheme(s.settings.seedColor),
              home: Scaffold(
                body: AiAssistantSheet(
                  gatewayOverride: gateway,
                  dbOverride: s.db,
                  forceConsentCheck: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('发送至：'), findsOneWidget);
        expect(find.textContaining('附带当前学期课表'), findsOneWidget);

        await tester.enterText(find.byType(TextField).first, '高数作业一 10月20日交');
        await tester.tap(find.text('开始分析预览'));
        await tester.pumpAndSettle();

        // 弹出首次外发告知确认弹窗
        expect(find.text('AI 数据外发告知与确认'), findsOneWidget);
        expect(gateway.callCount, 0);

        // 点击「暂不发送」：阻断网络请求，不记录授权
        await tester.tap(find.text('暂不发送'));
        await tester.pumpAndSettle();
        expect(gateway.callCount, 0);
        expect(s.settings.hasAiDataConsentFor(s.settings.aiRouteMode), isFalse);

        // 再次点击并同意授权：记录授权并成功进入预览页
        await tester.tap(find.text('开始分析预览'));
        await tester.pumpAndSettle();
        expect(find.text('AI 数据外发告知与确认'), findsOneWidget);
        await tester.tap(find.text('知晓并授权发送'));
        await tester.pumpAndSettle();

        expect(s.settings.hasAiDataConsentFor(s.settings.aiRouteMode), isTrue);
        expect(gateway.callCount, 1);
        expect(find.text('作业一'), findsOneWidget);
      },
    );
  });
}
