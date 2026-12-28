import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/ai/ai_chat_models.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/demo_workspace_seeder.dart';
import 'package:simple_schedule/services/document_extract_service.dart';
import 'package:simple_schedule/services/ocr_import_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';
import 'package:simple_schedule/services/tabular_schedule_import_service.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StubOcrGateway implements AiGateway {
  _StubOcrGateway(this.response);
  final String response;
  String? lastMimeType;
  int? lastImageBytesLength;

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
    lastMimeType = imageMimeType;
    lastImageBytesLength = imageBytes?.length;
    return response;
  }
}

/// 构造一个中央目录头伪造声明极小解压体积、但真实 deflate 载荷超过上限的 ZIP 炸弹字节流（IO-01 / IO-02）。
Uint8List _buildForgedHeaderZipBomb({
  required String entryPath,
  required int realPayloadBytes,
}) {
  final payload = Uint8List(realPayloadBytes)..fillRange(0, realPayloadBytes, 0x41);
  final archive = Archive()
    ..addFile(ArchiveFile(entryPath, payload.length, payload));
  final encoded = Uint8List.fromList(ZipEncoder().encode(archive));
  final bytes = Uint8List.fromList(encoded);

  // 定位中央目录头 PK\x01\x02，将 uncompressed size (offset +24, uint32 LE) 篡改为 100 字节
  for (int i = 0; i <= bytes.length - 46; i++) {
    if (bytes[i] == 0x50 &&
        bytes[i + 1] == 0x4B &&
        bytes[i + 2] == 0x01 &&
        bytes[i + 3] == 0x02) {
      final bd = ByteData.sublistView(bytes);
      bd.setUint32(i + 24, 100, Endian.little);
    }
  }
  return bytes;
}

Future<({Database raw, DatabaseService db})> _openV8Db() async {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('SQLite Schema v8, DATA-01/02/03/06/07 & VER-APP-02', () {
    test('DATA-01: pristine default seed is synced & claimLocalDataForOwner preserves updated_at', () async {
      final env = await _openV8Db();
      addTearDown(env.raw.close);

      expect(await env.db.countDirtyChanges(), 0);
      expect(await env.db.isPristineDefaultWorkspace(), isTrue);

      // 离线新建一门带历史时间戳的课程 -> 不再 pristine
      final oldTs = DateTime.utc(2025, 11, 1, 8, 0);
      await env.raw.insert('subjects', {
        'id': 'sub-offline',
        'semester_id': defaultSetId,
        'name': '离线课程',
        'teacher': '',
        'color_value': presetColors[0],
        'note': '',
        'owner_id': null,
        'created_at': oldTs.toIso8601String(),
        'updated_at': oldTs.toIso8601String(),
        'server_updated_at': null,
        'deleted_at': null,
        'sync_status': SyncStatus.dirty.code,
      });
      expect(await env.db.isPristineDefaultWorkspace(), isFalse);

      // 认领时保留原有 updated_at，绝不刷成 nowUtc 覆写远端新版
      await env.db.claimLocalDataForOwner('user-a');
      final rows = await env.raw.query(
        'subjects',
        where: 'id = ?',
        whereArgs: ['sub-offline'],
      );
      expect(rows.single['owner_id'], 'user-a');
      expect(rows.single['updated_at'], oldTs.toIso8601String());
    });

    test('DATA-02 & VER-APP-02: strict owner isolation in exportToJson, AI chat & tombstone-first dirty ordering', () async {
      final env = await _openV8Db();
      addTearDown(env.raw.close);

      await env.db.claimLocalDataForOwner('owner-a');
      await env.db.upsertSubject(
        Subject(
          id: 'sub-a',
          semesterId: defaultSetId,
          name: 'A 的课程',
          sync: SyncMetadata.now(ownerId: 'owner-a'),
        ),
      );
      await env.db.upsertAiConversation(
        AiChatConversation(id: 'conv-a', title: 'A 的私密对话'),
      );

      // 注入账号 B 的本地数据（模拟共享设备）
      final nowIso = DateTime.now().toUtc().toIso8601String();
      await env.raw.insert('semesters', {
        'id': 'sem-b',
        'name': 'B 学期',
        'semester_start': defaultSemesterStart.toIso8601String(),
        'max_weeks': 20,
        'sort_order': 1,
        'owner_id': 'owner-b',
        'created_at': nowIso,
        'updated_at': nowIso,
        'server_updated_at': nowIso,
        'deleted_at': null,
        'sync_status': SyncStatus.synced.code,
      });
      await env.raw.insert('subjects', {
        'id': 'sub-b',
        'semester_id': 'sem-b',
        'name': 'B 的私密课程',
        'teacher': '',
        'color_value': presetColors[1],
        'note': '',
        'owner_id': 'owner-b',
        'created_at': nowIso,
        'updated_at': nowIso,
        'server_updated_at': nowIso,
        'deleted_at': null,
        'sync_status': SyncStatus.synced.code,
      });
      await env.raw.insert('ai_chat_conversations', {
        'id': 'conv-b',
        'owner_id': 'owner-b',
        'title': 'B 的私密对话',
        'is_pinned': 0,
        'created_at': nowIso,
        'updated_at': nowIso,
      });

      // A 导出全量备份绝不包含 B 的任何科目或学期
      final exported = jsonDecode(await env.db.exportToJson()) as Map<String, dynamic>;
      final subjects = (exported['subjects'] as List).cast<Map<String, dynamic>>();
      expect(subjects.map((e) => e['id']), contains('sub-a'));
      expect(subjects.map((e) => e['id']), isNot(contains('sub-b')));

      // A 查询本地 AI 会话绝不泄露 B 的会话
      final convsA = await env.db.listAiConversations();
      expect(convsA.map((c) => c.id), contains('conv-a'));
      expect(convsA.map((c) => c.id), isNot(contains('conv-b')));

      // VER-APP-02：saveTimeSlots 软删旧槽位并新建后，collectDirtyChanges 必须先推墓碑再推新活跃行
      await env.db.saveTimeSlots(defaultTimeSlots, semesterId: defaultSetId);
      final dirty = await env.db.collectDirtyChanges(ownerId: 'owner-a');
      final slotRows = dirty.tables['semester_time_slots'] ?? const [];
      final firstActiveIdx = slotRows.indexWhere((r) => r['deleted_at'] == null);
      final lastTombstoneIdx = slotRows.lastIndexWhere((r) => r['deleted_at'] != null);
      if (firstActiveIdx >= 0 && lastTombstoneIdx >= 0) {
        expect(lastTombstoneIdx, lessThan(firstActiveIdx));
      }
    });

    test('DATA-03: DemoWorkspaceSeeder blocks reset when cloud account is active', () async {
      final env = await _openV8Db();
      addTearDown(env.raw.close);

      await env.db.setSyncMeta('current_owner_id', 'logged-in-user');
      await expectLater(
        () => DemoWorkspaceSeeder.resetAndSeedShowcase(env.db),
        throwsA(isA<StateError>()),
      );
    });

    test('DATA-07: resolveDatabaseFilePath quarantines non-empty file with corrupt SQLite header', () async {
      final root = await Directory.systemTemp.createTemp('ss_corrupt_hdr_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final supportDir = Directory(p.join(root.path, 'support'))..createSync();
      final legacyDir = Directory(p.join(root.path, 'legacy'))..createSync();
      final dbDir = Directory(p.join(supportDir.path, 'databases'))..createSync();
      final target = File(p.join(dbDir.path, 'schedule.db'));
      await target.writeAsString('NOT_A_VALID_SQLITE_HEADER_BYTES');

      final resolved = await DatabaseService.resolveDatabaseFilePath(
        forceWindowsMode: true,
        appSupportDirResolver: () async => supportDir.path,
        legacyDbDirResolver: () async => legacyDir.path,
      );
      expect(resolved, target.path);
      expect(await target.exists(), isFalse);
      final quarantined = dbDir
          .listSync()
          .where((e) => p.basename(e.path).startsWith('schedule.db.corrupt.'))
          .toList();
      expect(quarantined, hasLength(1));
    });

    test('DATA-11 / VER-AI-01: AI Undo still succeeds after cloud sync rewrites updated_at to server_updated_at', () async {
      final env = await _openV8Db();
      addTearDown(env.raw.close);
      AiUndoHistory.instance.clear();

      await env.db.setSyncMeta('current_owner_id', 'user-undo');
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '新增微积分 DDL',
        activeSemesterId: defaultSetId,
        activeSemesterName: '我的课表',
        taskEvents: [
          StagedTaskEventOp(
            id: 'op-t1',
            event: TaskEvent(
              id: 'task-undo-1',
              semesterId: defaultSetId,
              kind: TaskEventKind.ddl,
              title: '作业四',
              dueAt: DateTime(2026, 12, 20, 23, 59),
            ),
          ),
        ],
      );

      final commitRes = await env.db.applyAiActionPlan(plan, ownerId: 'user-undo');
      AiUndoHistory.instance.record(commitRes.undoSnapshot);

      // 模拟 4 秒后云同步回写服务器生成的 server_updated_at（与本地 committedAtIso 不同）
      final serverTs = DateTime.now()
          .toUtc()
          .add(const Duration(seconds: 5))
          .toIso8601String();
      await env.db.markRowsSyncedConditional({
        'task_events': [
          SyncRowAck(
            id: 'task-undo-1',
            expectedLocalUpdatedAt: commitRes.undoSnapshot.committedAtIso,
            serverUpdatedAt: serverTs,
          ),
        ],
      });

      // 即使云端已改写 updated_at，一键撤销仍须精准成功回滚！
      final undoRes = await env.db.rollbackAiUndoSnapshot(commitRes.undoSnapshot);
      expect(undoRes.revertedCount, 1);
      expect(undoRes.skippedModifiedCount, 0);
      final remaining = await env.db.getTaskEvents(semesterId: defaultSetId);
      expect(remaining, isEmpty);
    });

    test('VER-AI-02: applyAiActionPlan dynamically recomputes remaining weeks on edited reschedule', () async {
      final env = await _openV8Db();
      addTearDown(env.raw.close);

      final subj = Subject(id: 'sub-phys', semesterId: defaultSetId, name: '大学物理');
      await env.db.upsertSubject(subj);
      final origSlot = ScheduleSlot(
        id: 'slot-phys-orig',
        subjectId: 'sub-phys',
        day: 1,
        startPeriod: 1,
        duration: 2,
        room: '教一 101',
        activeWeeks: const [1, 2, 3, 4, 5, 6],
      );
      await env.db.upsertScheduleSlot(origSlot);

      // 模拟暂存时原本想调第 5 周（旧 splitRemainingWeeks 冻结为 [1,2,3,4,6]），
      // 但用户在审核卡片把目标改成了第 6 周！
      final plan = AiActionPlan(
        workflowKind: AiWorkflowKind.noticeScheduleDdl,
        summary: '物理调课',
        activeSemesterId: defaultSetId,
        activeSemesterName: '我的课表',
        subjectResolutions: [
          AiSubjectResolution(
            key: '大学物理',
            proposedName: '大学物理',
            proposedColorValue: presetColors[0],
            assignedSubjectId: 'sub-phys',
            createNew: false,
          ),
        ],
        scheduleSlots: [
          StagedScheduleSlotOp(
            id: 'op-slot-1',
            slotId: 'slot-phys-moved',
            resolutionKey: '大学物理',
            subjectId: 'sub-phys',
            subjectName: '大学物理',
            day: 3,
            startPeriod: 5,
            duration: 2,
            room: '教二 202',
            activeWeeks: const [6], // 用户改成了第 6 周
            splitOriginalSlotId: 'slot-phys-orig',
            splitRemainingWeeks: const [1, 2, 3, 4, 6], // 过期的旧冻结数组
          ),
        ],
      );

      await env.db.applyAiActionPlan(plan);
      final slots = await env.db.getScheduleSlotsBySubject('sub-phys');
      final origAfter = slots.firstWhere((s) => s.id == 'slot-phys-orig');
      final movedAfter = slots.firstWhere((s) => s.id == 'slot-phys-moved');

      // 原课必须保留第 5 周并准确移除第 6 周（绝不能静默删第 5 周且重复第 6 周）
      expect(origAfter.activeWeeks, equals([1, 2, 3, 4, 5]));
      expect(movedAfter.activeWeeks, equals([6]));
    });
  });

  group('BE-03 & TEST-01 — SupabaseSyncGateway chunking (>500 rows) & base_updated_at', () {
    test('pushChanges splits 620 rows into 2 batches, strips server_updated_at, and sends server_updated_at as base_updated_at', () async {
      final batchSizes = <int>[];
      final capturedBaseUpdatedAts = <String?>[];
      final strippedCheckPassed = <bool>[];

      final client = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final rows = (body['p_rows'] as List).cast<Map<String, dynamic>>();
        batchSizes.add(rows.length);
        for (final item in rows) {
          capturedBaseUpdatedAts.add(item['base_updated_at'] as String?);
          strippedCheckPassed.add(!item.containsKey('server_updated_at'));
        }
        return http.Response(
          jsonEncode([
            for (final item in rows)
              {
                'id': item['id'],
                'status': 'applied',
                'server_updated_at': '2026-12-28T10:00:00Z',
              },
          ]),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final gw = SupabaseSyncGateway(
        supabaseUrl: 'https://schedule.yarrowiching.com',
        anonKey: 'anon-test-key',
        client: client,
      );

      final dirtyRows = List.generate(
        620,
        (i) => {
          'id': 'q-$i',
          'subject_id': 'sub-1',
          'chapter': '第1章',
          'kind': 'flashcard',
          'stem': '题目 $i',
          'options': '{}',
          'answer': '答案 $i',
          'explanation': '',
          'created_at': '2026-12-01T00:00:00Z',
          'updated_at': '2026-12-28T09:00:00Z',
          'server_updated_at': '2026-12-20T00:00:00Z',
          'deleted_at': null,
          'sync_status': 1,
        },
      );

      final result = await gw.pushChanges(
        session: AuthSession(
          userId: 'u-1',
          email: 'u@test.com',
          accessToken: 'jwt-token',
          refreshToken: 'rt-1',
          expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        ),
        changeSet: SyncChangeSet(
          generatedAt: DateTime.now().toUtc(),
          tables: {'quiz_questions': dirtyRows},
        ),
      );

      expect(batchSizes, equals([500, 120]));
      expect(result.acksByTable['quiz_questions']?.length, 620);
      expect(capturedBaseUpdatedAts.every((v) => v == '2026-12-20T00:00:00Z'), isTrue);
      expect(strippedCheckPassed.every((v) => v), isTrue);
    });
  });

  group('IO-01 / IO-02 / IO-03 / TEST-01 — ZIP bomb defense, DST math, OCR & native invariants', () {
    test('IO-01 & IO-02: forged-header ZIP bomb is rejected mid-stream by DocumentExtractService & TabularScheduleImportService', () async {
      // 伪造中央目录头声称 100 字节，但真实解压流 > 4.5 MB（超过单 XML 4MB 上限）
      final bombXlsx = _buildForgedHeaderZipBomb(
        entryPath: 'xl/worksheets/sheet1.xml',
        realPayloadBytes: 5 * 1024 * 1024,
      );

      expect(
        () => TabularScheduleImportService.parseXlsxBytes(
          bombXlsx,
          scheduleSetId: 'sem-1',
        ),
        throwsA(isA<TabularScheduleParseException>()),
      );

      final extracted = await DocumentExtractService.extractFromBytes(
        bytes: bombXlsx,
        fileName: 'forged_bomb.xlsx',
      );
      expect(extracted.extractedText, isEmpty);
      expect(extracted.errorMessage, isNotNull);
      expect(extracted.errorMessage, contains('受限'));
    });

    test('IO-03 & DATA-12: pure calendar day arithmetic and maxWeeks up to 52', () {
      // 非周一日期归一化到周一
      final wed = DateTime(2026, 9, 9);
      final monday = normalizeSemesterStart(wed);
      expect(monday.weekday, DateTime.monday);
      expect(monday, DateTime(2026, 9, 7));

      // 纯日历加减天与教学周边界（支持 16 周短学期与 40 周长学期）
      final wk17Date = addCalendarDays(monday, 16 * 7);
      expect(calendarDayDiff(monday, wk17Date), 112);
      expect(calculateTeachingWeekOrNull(monday, wk17Date, maxWeeks: 16), isNull);
      expect(calculateTeachingWeekOrNull(monday, wk17Date, maxWeeks: 40), 17);
    });

    test('TEST-01: OcrImportService parses valid PNG via DocumentExtractService and gateway', () async {
      final tmpDir = await Directory.systemTemp.createTemp('ss_ocr_test_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });
      // 1x1 合法 PNG 字节
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final imgFile = File(p.join(tmpDir.path, 'timetable.png'));
      await imgFile.writeAsBytes(pngBytes);

      final gw = _StubOcrGateway(
        jsonEncode({
          'courses': [
            {
              'name': '编译原理',
              'teacher': '周教授',
              'room': '教三 301',
              'day': 2,
              'startPeriod': 3,
              'duration': 2,
              'activeWeeks': [1, 2, 3, 4],
            },
          ],
        }),
      );

      final courses = await OcrImportService.parseImageWithGateway(
        imagePath: imgFile.path,
        gateway: gw,
      );
      expect(courses, hasLength(1));
      expect(courses.single.name, '编译原理');
      expect(courses.single.day, 2);
      expect(courses.single.startPeriod, 3);
      expect(courses.single.duration, 2);
      expect(gw.lastMimeType, 'image/png');
    });

    test('AND-01 & WIN-ASCII: Android widget XMLs strictly use @RemoteView widgets & Windows runner C++ is 100% pure ASCII', () {
      final layoutDir = Directory(
        p.join('android', 'app', 'src', 'main', 'res', 'layout'),
      );
      expect(layoutDir.existsSync(), isTrue);
      final forbiddenTagRx = RegExp(r'<(TableLayout|TableRow|View)\b');
      for (final entity in layoutDir.listSync().whereType<File>()) {
        if (!entity.path.endsWith('.xml')) continue;
        final content = entity.readAsStringSync();
        expect(
          forbiddenTagRx.hasMatch(content),
          isFalse,
          reason: '${entity.path} contains a non-@RemoteView XML tag',
        );
      }

      final winRunnerDir = Directory(p.join('windows', 'runner'));
      expect(winRunnerDir.existsSync(), isTrue);
      for (final entity in winRunnerDir.listSync().whereType<File>()) {
        if (!entity.path.endsWith('.cpp') && !entity.path.endsWith('.h')) {
          continue;
        }
        final rawBytes = entity.readAsBytesSync();
        final nonAsciiCount = rawBytes.where((b) => b > 127).length;
        expect(
          nonAsciiCount,
          0,
          reason: '${entity.path} contains $nonAsciiCount non-ASCII bytes (breaks MSVC CP936)',
        );
      }
    });
  });
}
