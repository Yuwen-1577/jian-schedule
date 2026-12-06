import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/workspace_models.dart';
import 'package:simple_schedule/pages/workspace/subject_space_view.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_markdown_body.dart';
import 'package:simple_schedule/widgets/ai_chat/ai_rich_block_view.dart';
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

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AiRichBlockView & AiMarkdownBody Generative UI', () {
    testWidgets(
      'task_list 实时绑定 WorkspaceProvider 渲染图二同款 TaskEventRowCard 并支持对话内勾选完成',
      (tester) async {
        final setup = await tester.runAsync(() async {
          final handle = await _openInMemoryDb();
          final sub = Subject(
            id: 'sub-net',
            semesterId: defaultSetId,
            name: '计算机网络',
            colorValue: presetColors[1],
          );
          await handle.db.upsertSubject(sub);
          final task = TaskEvent(
            id: 'task-tcp-1',
            semesterId: defaultSetId,
            subjectId: sub.id,
            kind: TaskEventKind.exam,
            title: '计算机网络期末测验',
            dueAt: DateTime.now().add(const Duration(days: 3)),
            location: '厚德楼 A202 · 座位 18',
          );
          await handle.db.upsertTaskEvent(task);
          final ws = WorkspaceProvider(db: handle.db);
          await ws.syncSemester(defaultSetId, force: true);
          return (raw: handle.raw, db: handle.db, ws: ws, task: task);
        });
        final s = setup!;
        addTearDown(s.ws.dispose);

        final markdown = '''
近十天共有 **1 项**未完成考试：

```ui
${jsonEncode({
          'type': 'task_list',
          'title': '未来 10 天待办',
          'taskIds': ['task-tcp-1'],
        })}
```
''';

        try {
          await tester.pumpWidget(
            ChangeNotifierProvider<WorkspaceProvider>.value(
              value: s.ws,
              child: MaterialApp(
                theme: buildLightTheme(Colors.indigo),
                home: Scaffold(
                  body: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: AiMarkdownBody(markdown: markdown),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(TaskEventRowCard), findsOneWidget);
          expect(find.text('计算机网络期末测验'), findsOneWidget);
          expect(find.text('考试'), findsOneWidget);
          expect(find.text('计算机网络'), findsOneWidget);
          expect(find.textContaining('厚德楼 A202'), findsOneWidget);

          // 直接在 AI 对话流中勾选该任务完成，实时同步到 SQLite 与 WorkspaceProvider
          await tester.tap(find.byType(Checkbox));
          await tester.pump();
          for (
            var i = 0;
            i < 40 && find.text('已完成').evaluate().isEmpty;
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump();
          }
          await tester.pumpAndSettle();

          expect(s.ws.tasks.single.isDone, isTrue);
          expect(find.text('已完成'), findsOneWidget);
        } finally {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await tester.runAsync(s.raw.close);
        }
      },
    );

    testWidgets(
      'bar / line / donut 图表 + stats / progress / timeline + schedule_list 在 380dp 窄屏 1.3x 字号下零溢出且支持交互点击',
      (tester) async {
        final setup = await tester.runAsync(() async {
          final handle = await _openInMemoryDb();
          final schedule = ScheduleProvider(db: handle.db);
          await schedule.loadData();
          return (raw: handle.raw, schedule: schedule);
        });
        final s = setup!;
        addTearDown(s.schedule.dispose);

        String? openedSubjectId;
        const richMarkdown = '''
以下是你的学习数据总览与各科对比：

```ui
{
  "type": "stats",
  "title": "关键指标",
  "items": [
    {"label": "未完成 DDL", "value": "5", "hint": "1 项即将到期", "tone": "urgent"},
    {"label": "本周课时", "value": "16 节", "hint": "覆盖 6 门课", "tone": "primary"},
    {"label": "待复习错题", "value": "12 道", "hint": "已掌握 75%", "tone": "done"}
  ]
}
```

```ui
{
  "type": "chart",
  "chartType": "bar",
  "title": "各科错题数量对比",
  "unit": "道",
  "data": [
    {"label": "数据结构与算法", "value": 5},
    {"label": "计算机网络", "value": 4},
    {"label": "中国近现代史纲要", "value": 3}
  ]
}
```

```ui
{
  "type": "chart",
  "chartType": "donut",
  "title": "课程考核占比",
  "unit": "%",
  "data": [
    {"label": "期末闭卷", "value": 60},
    {"label": "实验上机", "value": 30},
    {"label": "平时表现", "value": 10}
  ]
}
```

```ui
{
  "type": "chart",
  "chartType": "line",
  "title": "近 4 周刷题正确率趋势",
  "unit": "%",
  "data": [
    {"label": "第10周", "value": 62},
    {"label": "第11周", "value": 71},
    {"label": "第12周", "value": 79},
    {"label": "第13周", "value": 86}
  ]
}
```

```ui
{
  "type": "progress",
  "title": "复习进度",
  "items": [
    {"label": "排序与查找", "value": 80, "max": 100, "tone": "done"},
    {"label": "TCP 拥塞控制", "value": 45, "max": 100, "tone": "exam"}
  ]
}
```

```ui
{
  "type": "timeline",
  "title": "考前 3 天冲刺路线",
  "items": [
    {"time": "Day 1", "title": "攻克树与图错题", "detail": "重点复习 Dijkstra 与堆排序", "tag": "重点", "tone": "urgent"},
    {"time": "Day 2", "title": "梳理 TCP/UDP 协议栈", "detail": "完成 10 道变式题", "tag": "巩固", "tone": "primary"}
  ]
}
```

```ui
{
  "type": "schedule_list",
  "title": "周三课程安排",
  "items": [
    {"name": "数据结构与算法", "day": 3, "startPeriod": 1, "endPeriod": 2, "startTime": "08:00", "endTime": "09:40", "room": "博学楼 302", "teacher": "陈教授"}
  ]
}
```
''';

        await tester.binding.setSurfaceSize(const Size(380, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        try {
          await tester.pumpWidget(
            ChangeNotifierProvider<ScheduleProvider>.value(
              value: s.schedule,
              child: MaterialApp(
                theme: buildLightTheme(Colors.indigo),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    textScaler: const TextScaler.linear(1.3),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: AiMarkdownBody(
                      markdown: richMarkdown,
                      onOpenSubject: (id) => openedSubjectId = id,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('各科错题数量对比'), findsOneWidget);
          expect(find.text('课程考核占比'), findsOneWidget);
          expect(find.text('近 4 周刷题正确率趋势'), findsOneWidget);
          expect(find.text('考前 3 天冲刺路线'), findsOneWidget);
          expect(find.text('周三课程安排'), findsOneWidget);

          // 点击柱状图某一项验证交互高亮数值提示胶囊
          await tester.ensureVisible(find.text('数据结构与算法').first);
          await tester.tap(find.text('数据结构与算法').first);
          await tester.pumpAndSettle();
          expect(find.textContaining('数据结构与算法：5道'), findsOneWidget);
          expect(openedSubjectId, isNull);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.runAsync(s.raw.close);
        }
      },
    );

    testWidgets(
      '流式未闭合 ```ui 块显示优雅加载占位条，畸形 JSON 安全降级不崩溃',
      (tester) async {
        const streamingMd = '正在为你整理图表：\n\n```ui\n{"type":"chart","title":"未闭合';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(Colors.indigo),
            home: const Scaffold(
              body: AiMarkdownBody(
                markdown: streamingMd,
                selectable: false,
                isStreaming: true,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(AiRichBlockPendingPlaceholder), findsOneWidget);
        expect(find.textContaining('正在生成可视化卡片'), findsOneWidget);

        const brokenMd = '```ui\n{not valid json at all\n```';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(Colors.indigo),
            home: const Scaffold(
              body: AiMarkdownBody(markdown: brokenMd),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('{not valid json at all'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
