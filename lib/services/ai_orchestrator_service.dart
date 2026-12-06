import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/course.dart';
import '../models/time_slot.dart';
import '../models/workspace/workspace_models.dart';
import '../providers/workspace_provider.dart';
import '../utils/constants.dart';
import 'ai_gateway_service.dart';
import 'ai_quiz_generator.dart';
import 'ai_target_resolver.dart';
import 'database_service.dart';
import 'document_extract_service.dart';
import 'server_contracts.dart';

/// 全局 AI 编排输入请求。
class AiOrchestrationRequest {
  const AiOrchestrationRequest({
    required this.prompt,
    this.attachments = const [],
    this.workflowHint,
    this.generateQuizzes = true,
    this.quizCount = 6,
    this.includeWorkspaceContext = true,
  });

  final String prompt;
  final List<AiAttachment> attachments;
  final AiWorkflowKind? workflowHint;
  final bool generateQuizzes;
  final int quizCount;

  /// 是否向远端 AI 附带当前学期的课程名、排课槽位、未完成 DDL 与错题本摘要（P1-20）。
  /// 关闭后仅发送用户显式输入的指令文本与主动添加的附件，并在端侧本地完成目标匹配。
  final bool includeWorkspaceContext;
}

/// 全局 AI 只读上下文快照（从当前活跃学期与 SQLite 收集）。
class AiContextSnapshot {
  const AiContextSnapshot({
    required this.semesterId,
    required this.semesterName,
    required this.semesterStart,
    required this.timeSlots,
    required this.subjects,
    required this.courses,
    required this.pendingTasks,
    required this.now,
    this.subjectSummaries = const [],
  });

  final String semesterId;
  final String semesterName;
  final DateTime semesterStart;
  final List<TimeSlot> timeSlots;
  final List<Subject> subjects;
  final List<Course> courses;
  final List<TaskEvent> pendingTasks;
  final DateTime now;
  final List<SubjectSummary> subjectSummaries;

  int get maxPeriod => timeSlots.isNotEmpty ? timeSlots.last.period : 12;
}

/// 简课表 V3 全局 AI 跨模块编排服务：
/// 支持 5 大核心工作流（大纲初始化+出题、通知调课/DDL、课件转速记+刷题、课表识图建表、错题复盘计划），
/// 统一产出可预览、可消歧、可部分勾选的 `AiActionPlan`，绝不静默改库。
class AiOrchestratorService {
  AiOrchestratorService({
    required this.gateway,
    DatabaseService? db,
  }) : _db = db ?? DatabaseService();

  final AiGateway gateway;
  final DatabaseService _db;
  static const _uuid = Uuid();

  static const String _plannerSystemPrompt = '''
你是「简课表 V3」的全局学习工作台编排引擎。用户会丢给你课程大纲、PPT课件、微信群通知、课表截图、学习笔记或自然语言指令。
你的职责是将输入精准拆解为结构化操作计划 JSON，交给用户预览确认后写入本地数据库。

严格规则：
1. 只输出纯净 JSON（严禁任何 Markdown 代码块围栏或额外寒暄），必须以 `{` 开头、`}` 结尾。
2. 优先复用上下文中「当前学期已有课程」的名称（如用户说“高数”且已有“高等数学”，请填写“高等数学”）。
3. 严禁凭空编造未在材料中出现的日期或节次；若大纲给出“第X周周Y”，请直接填入 relativeWeek (1-25) 与 relativeWeekday (1-7)，客户端会结合学期开学日期精确换算。
4. 若用户请求“调课”（例如把第9周周三1-2节调到教二305），在 scheduleSlots 中设 action="reschedule"，并尽量填写 originalDay、originalStartPeriod、moveWeeks。
5. 自然对话与可视化展示要求（务必遵守）：
   - 若用户只是**咨询/查询**（例如「最近十天有什么 DDL」「我周三有哪些课」「对比各科错题数量」），不需要新建或修改任何数据，请将 subjects、scheduleSlots、taskEvents、courseNotes、quizTopics、quizQuestions 全部留空 []，并在 reply 字段中直接用清晰自然的 Markdown 回复，同时按需在 reply 中嵌入 ` ```ui ` 声明式可视化块（JSON 字符串内换行请正确转义为 \n）：
     * 展示未完成 DDL / 考试列表时：先给 1 句简短总结，紧接着嵌入 ` ```ui\n{"type":"task_list","title":"未来 10 天待办","taskIds":["任务id1","任务id2"]}\n``` `（优先填上下文中真实的 task id，客户端会自动渲成带倒计时与可勾选复选框的实景待办卡片，切勿把多条待办挤成一段长文字）。
     * 展示课表安排时：嵌入 ` ```ui\n{"type":"schedule_list","title":"今日/本周课程","scope":"today"}\n``` `（或 `"day": 3`）。
     * 展示数量对比、占比或趋势时：嵌入 ` ```ui\n{"type":"chart","chartType":"bar","title":"...","unit":"道","data":[{"label":"课程A","value":4}]}\n``` `（chartType 支持 bar / line / donut）。
     * 展示概览指标、进度或复习路线图时：可使用 `stats` / `progress` / `timeline` 块。
   - 若用户确实需要**创建/整理/写入**内容（如出题、整理速记、安排待办、导入课表），请在 reply 字段写一段简洁自然的中文说明（例如「以下是依据你最近的错题本为你整理的复盘速记与变式题，请审阅：」），并在下方对应数组填充结构化内容。
6. 输出 JSON Schema：
{
  "workflowKind": "syllabus_init | notice_schedule_ddl | notes_to_quiz | timetable_import | wrong_quiz_review | general",
  "reply": "面向用户的自然中文 Markdown 回复（纯问答时直接排版作答；含写入项时作简洁引导说明）",
  "summary": "简短的一句话摘要（供操作历史与撤销记录展示）",
  "suggestNewSemester": false,
  "suggestedSemesterName": "",
  "subjects": [
    {
      "name": "课程名称",
      "teacher": "教师姓名（无则空）",
      "note": "考核占比/学分/课程简介摘要（无则空）",
      "sourceFile": "来源文件名（无则空）"
    }
  ],
  "scheduleSlots": [
    {
      "subjectName": "对应课程名称",
      "action": "create | reschedule",
      "day": 1,
      "startPeriod": 1,
      "duration": 2,
      "room": "教室",
      "activeWeeks": [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16],
      "originalDay": null,
      "originalStartPeriod": null,
      "moveWeeks": [],
      "sourceFile": ""
    }
  ],
  "taskEvents": [
    {
      "subjectName": "关联课程名称（通用任务可空）",
      "kind": "ddl | exam",
      "title": "具体作业/实验/考试/复习任务标题",
      "dueAt": "YYYY-MM-DD HH:mm（已知明确公历日期时填）",
      "relativeWeek": null,
      "relativeWeekday": null,
      "relativeTime": "23:59",
      "location": "考场或提交地点（无则空）",
      "note": "补充说明（无则空）",
      "sourceFile": ""
    }
  ],
  "courseNotes": [
    {
      "subjectName": "关联课程名称",
      "title": "结构化速记标题",
      "markdown": "清晰的 Markdown 正文（含标题、要点列表、公式/代码等）",
      "isPinned": false,
      "sourceFile": ""
    }
  ],
  "quizTopics": [
    {
      "subjectName": "关联课程名称",
      "chapter": "具体章节或专题名（严禁填未分章）",
      "focus": "本章节核心考点与出题方向",
      "count": 4
    }
  ],
  "quizQuestions": [
    {
      "subjectName": "关联课程名称",
      "chapter": "章节名",
      "kind": "single | multi | judge | flashcard",
      "stem": "题干",
      "options": {"A": "...", "B": "...", "C": "...", "D": "..."},
      "answer": "A",
      "explanation": "解析",
      "sourceFile": ""
    }
  ]
}
''';

  /// 端到端分析用户输入与附件，构建可供预览与消歧的 `AiActionPlan`。
  Future<AiActionPlan> analyzeAndPlan({
    required AiOrchestrationRequest request,
    required AiContextSnapshot context,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onStageChanged,
    ValueChanged<String>? onStreamDelta,
  }) async {
    _checkCancelled(cancelToken);

    final usableAttachments = request.attachments
        .where((a) => a.hasUsableContent)
        .toList();
    final cleanedPrompt = request.prompt.trim();

    if (cleanedPrompt.isEmpty && usableAttachments.isEmpty) {
      throw const AiGatewayException('请先输入你的需求，或拖入/选择至少一份有效文档或图片');
    }

    final inferredKind = _inferWorkflowKind(
      hint: request.workflowHint,
      prompt: cleanedPrompt,
      attachments: usableAttachments,
    );

    // WF-5 错题复盘：仅在允许附带学习上下文时才从 SQLite 拉取相关科目的真实错题（P1-20），
    // 同时保留分科目错题摘要映射，防止 Step B 跨科目错题混装并误标为同一门课程。
    var wrongQuizDigest = '';
    var wrongQuizBySubject = <String, ({String name, String digest})>{};
    if (inferredKind == AiWorkflowKind.wrongQuizReview &&
        request.includeWorkspaceContext) {
      onStageChanged?.call('正在查询本地错题本…');
      final digestResult = await _buildWrongQuizDigest(
        prompt: cleanedPrompt,
        subjects: context.subjects,
      );
      wrongQuizDigest = digestResult.combined;
      wrongQuizBySubject = digestResult.bySubject;
      _checkCancelled(cancelToken);
    }

    onStageChanged?.call('正在构建课程上下文与 AI 规划…');
    final userPrompt = _buildPlannerUserPrompt(
      request: request,
      context: context,
      inferredKind: inferredKind,
      usableAttachments: usableAttachments,
      wrongQuizDigest: wrongQuizDigest,
    );

    // 聚合视觉图像（图片附件 + 扫描版 PDF 自动转出的页图，最多 3 张）
    final images = <AiImagePayload>[];
    for (final att in usableAttachments) {
      if (att.imageBytes != null && att.imageBytes!.isNotEmpty) {
        images.add(
          AiImagePayload(
            bytes: att.imageBytes!,
            mimeType: att.mimeType,
            label: att.name,
          ),
        );
      }
      if (att.scannedImages.isNotEmpty) {
        images.addAll(att.scannedImages);
      }
    }
    final cappedImages = images.take(3).toList();

    final firstResult = await _invokeGateway(
      systemPrompt: _plannerSystemPrompt,
      userPrompt: userPrompt,
      images: cappedImages,
      responseFormat: AiResponseFormat.jsonObject,
      maxTokens: 8192,
      temperature: 0.2,
      cancelToken: cancelToken,
      onDelta: onStreamDelta,
    );
    _checkCancelled(cancelToken);

    final decoded = await _decodeOrRecoverPlannerJson(
      firstResult: firstResult,
      userPrompt: userPrompt,
      images: cappedImages,
      cancelToken: cancelToken,
      onStageChanged: onStageChanged,
    );
    final workflowKind = decoded['workflowKind'] is String
        ? AiWorkflowKind.fromValue(decoded['workflowKind'] as String)
        : inferredKind;

    // 阶段 B：若用户勾选生成测验且 Step A 尚未给出足够题目（常见于大纲/课件/错题复盘），调用 AiQuizGenerator 补足章节题库
    final parsedInlineQuizzes = _extractRawList(decoded['quizQuestions']);
    final quizTopics = _extractRawList(decoded['quizTopics']);
    final stepBQuestions = <({String subjectName, String? sourceFile, QuizQuestion question})>[];

    final shouldRunStepB =
        request.generateQuizzes &&
        parsedInlineQuizzes.isEmpty &&
        (quizTopics.isNotEmpty ||
            workflowKind == AiWorkflowKind.syllabusInit ||
            workflowKind == AiWorkflowKind.notesToQuiz ||
            workflowKind == AiWorkflowKind.wrongQuizReview);

    if (shouldRunStepB) {
      final courseNotesRaw = _extractRawList(decoded['courseNotes']);
      final subjectGroups = _buildStepBSubjectGroups(
        decoded: decoded,
        quizTopics: quizTopics,
        wrongQuizBySubject: wrongQuizBySubject,
        fallbackPrompt: cleanedPrompt,
        totalQuizBudget: request.quizCount.clamp(2, 15),
      );
      final firstDocName = usableAttachments.isNotEmpty
          ? usableAttachments.first.name
          : null;

      for (var idx = 0; idx < subjectGroups.length; idx++) {
        _checkCancelled(cancelToken);
        final group = subjectGroups[idx];
        final subjectMaterial = _composeSubjectScopedQuizMaterial(
          subjectName: group.subjectName,
          normKey: group.normKey,
          isMultiSubject: subjectGroups.length > 1,
          usableAttachments: usableAttachments,
          wrongQuizBySubject: wrongQuizBySubject,
          courseNotesRaw: courseNotesRaw,
          prompt: cleanedPrompt,
        );
        final chapterHint = group.topics
            .map((t) => (t['chapter'] ?? '').toString().trim())
            .where((c) => c.isNotEmpty)
            .toSet()
            .take(3)
            .join(' / ');
        final topicGuide = group.topics
            .map((t) {
              final ch = (t['chapter'] ?? '').toString().trim();
              final focus = (t['focus'] ?? '').toString().trim();
              return '- 章节「$ch」：$focus';
            })
            .where((s) => s.length > 6)
            .join('\n');

        final combinedSourceParts = <String>[
          if (subjectGroups.length > 1)
            '【严格科目限定】本次仅针对课程「${group.subjectName}」出题，严禁混入其他学科的知识点或题目。',
          if (topicGuide.isNotEmpty) '重点出题章节方向：\n$topicGuide',
          if (subjectMaterial.isNotEmpty) '本科目学习材料：\n$subjectMaterial',
        ];
        final combinedSource = combinedSourceParts.join('\n\n').trim();
        if (combinedSource.length < 15) continue;

        onStageChanged?.call(
          subjectGroups.length > 1
              ? '正在为「${group.subjectName}」生成测验题库（${idx + 1}/${subjectGroups.length}）…'
              : '正在按章节生成测验题库…',
        );

        try {
          final generated = await AiQuizGenerator.generateFromMarkdown(
            gateway: gateway,
            subjectId: '__pending__',
            subjectName: group.subjectName,
            markdownSource: combinedSource,
            count: group.count,
            chapterHint: chapterHint.isEmpty ? '核心考点' : chapterHint,
            cancelToken: cancelToken,
          );
          for (final q in generated) {
            stepBQuestions.add((
              subjectName: group.subjectName,
              sourceFile: firstDocName,
              question: q,
            ));
          }
        } on AiCancelledException {
          rethrow;
        } catch (_) {
          // 单个科目出题阶段失败不阻塞 Step A 或其他科目已成功提取的内容
        }
      }
    }

    onStageChanged?.call('正在匹配归属课程并检测冲突…');
    return _assembleActionPlan(
      decoded: decoded,
      workflowKind: workflowKind,
      context: context,
      attachments: request.attachments,
      stepBQuestions: stepBQuestions,
    );
  }

  AiWorkflowKind _inferWorkflowKind({
    required AiWorkflowKind? hint,
    required String prompt,
    required List<AiAttachment> attachments,
  }) {
    if (hint != null && hint != AiWorkflowKind.general) return hint;
    final lower = prompt.toLowerCase();
    if (RegExp(r'(错题|复盘|易错|变式|复习指南|刷错)').hasMatch(lower)) {
      return AiWorkflowKind.wrongQuizReview;
    }
    if (RegExp(r'(大纲|syllabus|教学日历|考核|培养方案)').hasMatch(lower) ||
        attachments.any(
          (a) => RegExp(r'(大纲|syllabus|教学进度)', caseSensitive: false)
              .hasMatch(a.name),
        )) {
      return AiWorkflowKind.syllabusInit;
    }
    if (RegExp(r'(课表|排课|课程表|timetable)').hasMatch(lower)) {
      return AiWorkflowKind.timetableImport;
    }
    if (RegExp(r'(调课|改到|挪到|换教室|ddl|截止|交作业|实验报告|期中|期末考试)')
        .hasMatch(lower)) {
      return AiWorkflowKind.noticeScheduleDdl;
    }
    if (attachments.any((a) => a.name.toLowerCase().endsWith('.pptx'))) {
      return AiWorkflowKind.notesToQuiz;
    }
    if (attachments.isNotEmpty &&
        attachments.every((a) => a.kind == AiAttachmentKind.image) &&
        cleanedLength(prompt) < 10) {
      return AiWorkflowKind.timetableImport;
    }
    return AiWorkflowKind.general;
  }

  int cleanedLength(String s) => s.trim().length;

  Future<({String combined, Map<String, ({String name, String digest})> bySubject})>
  _buildWrongQuizDigest({
    required String prompt,
    required List<Subject> subjects,
  }) async {
    // 识别指令中点名的科目；若未点名则汇总当前学期全部含错题的科目
    final targeted = <Subject>[];
    for (final s in subjects) {
      if (prompt.contains(s.name) ||
          AiTargetResolver.computeSubjectSimilarity(prompt, s.name) >= 0.45) {
        targeted.add(s);
      }
    }
    // 也扫描常见简称
    if (targeted.isEmpty) {
      final tokens = prompt
          .split(RegExp(r'[\s,，、。；;和与及把的]+'))
          .where((t) => t.length >= 2);
      for (final token in tokens) {
        for (final s in subjects) {
          if (AiTargetResolver.computeSubjectSimilarity(token, s.name) >= 0.72 &&
              !targeted.any((e) => e.id == s.id)) {
            targeted.add(s);
          }
        }
      }
    }

    final querySubjects = targeted.isNotEmpty ? targeted : subjects;
    final buf = StringBuffer();
    final bySubject = <String, ({String name, String digest})>{};
    var totalWrong = 0;

    for (final subj in querySubjects) {
      final wrongList = await _db.getQuizQuestionsBySubject(
        subj.id,
        wrongOnly: true,
      );
      if (wrongList.isEmpty) continue;
      final subBuf = StringBuffer()
        ..writeln('### 课程：${subj.name}（错题 ${wrongList.length} 道）');
      for (final q in wrongList.take(12)) {
        totalWrong++;
        subBuf.writeln('- [${q.chapter}] ${q.stem}');
        subBuf.writeln('  正确答案：${q.answer}');
        if (q.explanation.isNotEmpty) {
          subBuf.writeln('  解析：${q.explanation}');
        }
      }
      final subText = subBuf.toString().trim();
      final normKey = AiTargetResolver.normalizeName(subj.name);
      final key = normKey.isEmpty ? subj.name.trim() : normKey;
      bySubject[key] = (name: subj.name, digest: subText);
      buf.writeln(subText);
      buf.writeln();
    }

    if (totalWrong == 0) {
      return (
        combined: '（当前学期所选科目暂无错题记录，请结合用户指令给出复习建议与巩固计划）',
        bySubject: const <String, ({String name, String digest})>{},
      );
    }
    return (combined: buf.toString().trim(), bySubject: bySubject);
  }

  String _buildPlannerUserPrompt({
    required AiOrchestrationRequest request,
    required AiContextSnapshot context,
    required AiWorkflowKind inferredKind,
    required List<AiAttachment> usableAttachments,
    required String wrongQuizDigest,
  }) {
    final nowFmt = DateFormat('yyyy-MM-dd HH:mm (EEEE)', 'en_US').format(context.now);
    final semStartFmt = DateFormat('yyyy-MM-dd').format(context.semesterStart);
    final currentWeek = calculateTeachingWeekOrNull(
      context.semesterStart,
      context.now,
    );

    final buf = StringBuffer()
      ..writeln('## 当前学期上下文')
      ..writeln('- 第一教学周周一：$semStartFmt')
      ..writeln('- 当前本地时间：$nowFmt（当前教学周：${currentWeek ?? '学期外'}）')
      ..writeln('- 每日最大节次：${context.maxPeriod}');

    if (request.includeWorkspaceContext) {
      buf
        ..writeln('- 学期名称：${context.semesterName}')
        ..writeln(
          '- 当前学期已有课程（共 ${context.subjects.length} 门）：'
          '${context.subjects.isEmpty ? '无' : context.subjects.map((s) => s.teacher.isNotEmpty ? '${s.name}(${s.teacher})' : s.name).join('、')}',
        );

      if (context.courses.isNotEmpty) {
        buf.writeln('- 当前排课槽位（供调课匹配用）：');
        for (final c in context.courses.take(30)) {
          buf.writeln(
            '  * ${c.name} | 周${weekdayShortNames[(c.day - 1).clamp(0, 6)]} '
            '第${c.startPeriod}-${c.endPeriod}节 | ${c.room} | ${c.formattedWeeks}',
          );
        }
      }

      if (context.pendingTasks.isNotEmpty) {
        final subjNameById = {for (final s in context.subjects) s.id: s.name};
        buf.writeln('- 近期已有未完成 DDL/考试（附真实 id，可直接用于 task_list 展示或避免重复生成）：');
        for (final t in context.pendingTasks.take(20)) {
          final sName = subjNameById[t.subjectId];
          final loc = t.location.trim().isNotEmpty ? ' @${t.location.trim()}' : '';
          buf.writeln(
            '  * [id=${t.id}] [${t.kind == TaskEventKind.exam ? '考试' : 'DDL'}] '
            '${t.title} (${DateFormat('yyyy-MM-dd HH:mm').format(t.dueAt)})'
            '${sName != null ? ' · $sName' : ''}$loc',
          );
        }
      }

      if (context.subjectSummaries.isNotEmpty) {
        buf.writeln('- 各科学习统计（可直接用于 chart / stats / progress 可视化）：');
        for (final s in context.subjectSummaries.take(20)) {
          buf.writeln(
            '  * ${s.subject.name}：排课 ${s.slotCount} 节、待办 ${s.pendingTaskCount} 条、速记 ${s.noteCount} 篇、题库 ${s.quizCount} 道（错题 ${s.wrongQuizCount} 道）',
          );
        }
      }
    } else {
      buf.writeln(
        '- 隐私精简模式已启用：未附带当前学期名称、已有课程列表、排课槽位、未完成 DDL 与本地错题本摘要，请仅基于下方用户显式指令与附件内容提取结构化计划。',
      );
    }

    buf
      ..writeln()
      ..writeln('## 任务意图提示')
      ..writeln('- 推断工作流：${inferredKind.value}（${inferredKind.label}）')
      ..writeln(
        request.generateQuizzes
            ? '- 是否需要出题：是（请仅输出精简的 quizTopics 指定出题章节与考点，将 quizQuestions 留空 []，客户端会在下一步专项出题；切勿在规划 JSON 中堆砌大段题干以防超长截断）'
            : '- 是否需要出题：否（本次跳过出题，quizTopics 与 quizQuestions 均留空 []）',
      );
    if (inferredKind == AiWorkflowKind.wrongQuizReview) {
      buf.writeln(
        '- 错题复盘输出规范：courseNotes 中的 markdown 保持条理精炼（无需嵌套冗余代码块），优先通过 taskEvents 安排具体复盘时段，并${request.generateQuizzes ? '输出 quizTopics 供专项生成变式练习题' : '无需生成练习题'}。',
      );
    }

    if (request.prompt.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln('## 用户指令')
        ..writeln(request.prompt.trim());
    }

    if (wrongQuizDigest.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('## 本地错题本实时查询结果')
        ..writeln(wrongQuizDigest);
    }

    if (usableAttachments.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('## 用户附件材料（共 ${usableAttachments.length} 份）');
      var remainingBudget = 17500;
      for (final att in usableAttachments) {
        buf.writeln('### [来源文件: ${att.name}]');
        if (att.extractedText.trim().isNotEmpty) {
          final slice = att.extractedText.length > remainingBudget
              ? '${att.extractedText.substring(0, remainingBudget)}\n...（已按总预算截断）'
              : att.extractedText;
          buf.writeln(slice);
          remainingBudget = (remainingBudget - slice.length).clamp(0, 17500);
        } else if (att.imageBytes != null || att.scannedImages.isNotEmpty) {
          buf.writeln('（此附件为视觉图像输入，请直接结合附带图片识别内容）');
        }
        buf.writeln();
      }
    }

    return buf.toString();
  }

  static const String _repairSystemPrompt = '''
你是严格的 JSON 修复与压缩引擎。用户会提供原始规划需求以及上一次模型输出（可能被截断、混杂多余文本、或 JSON 语法有误）。
请直接输出一个合法、完整、紧凑的 JSON 对象，严格匹配原规划 Schema（workflowKind、reply、summary、subjects、scheduleSlots、taskEvents、courseNotes、quizTopics、quizQuestions）。
硬性规则：
1. 必须直接以 `{` 开头、`}` 结尾，严禁输出任何 Markdown 代码块围栏或解释文字。
2. 所有字符串内部的双引号、换行、反斜杠必须正确转义；严禁使用 ``` 代码块围栏。
3. 精简 courseNotes[].markdown 与非关键文本长度，优先保留全部 subjects、scheduleSlots、taskEvents、quizTopics，将 quizQuestions 保持为空数组 [] 以防止再次超长截断。
''';

  Future<AiCompletionResult> _invokeGateway({
    required String systemPrompt,
    required String userPrompt,
    required List<AiImagePayload> images,
    AiResponseFormat responseFormat = AiResponseFormat.jsonObject,
    int? maxTokens = 8192,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  }) async {
    final gw = gateway;
    if (gw is RichAiGateway) {
      return gw.completeRich(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        images: images,
        responseFormat: responseFormat,
        maxTokens: maxTokens,
        temperature: temperature,
        cancelToken: cancelToken,
        onDelta: onDelta,
      );
    }
    final content = await gw.complete(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      imageBytes: images.isNotEmpty ? images.first.bytes : null,
      imageMimeType: images.isNotEmpty ? images.first.mimeType : null,
      extraImages: images.length > 1 ? images.sublist(1) : null,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return AiCompletionResult(content: content);
  }

  Future<Map<String, dynamic>> _decodeOrRecoverPlannerJson({
    required AiCompletionResult firstResult,
    required String userPrompt,
    required List<AiImagePayload> images,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onStageChanged,
  }) async {
    final wasLengthTruncated = firstResult.finishReason == 'length';
    if (!wasLengthTruncated) {
      try {
        return _decodePlannerJson(firstResult.content);
      } on AiGatewayException {
        // 进入一次严格 JSON 自动修复重试
      }
    }

    onStageChanged?.call('正在修复并校验 AI 规划结构…');
    final repairPrompt = _buildRepairUserPrompt(
      originalUserPrompt: userPrompt,
      brokenOutput: firstResult.content,
      wasTruncated: wasLengthTruncated,
    );
    final repairedResult = await _invokeGateway(
      systemPrompt: _repairSystemPrompt,
      userPrompt: repairPrompt,
      images: firstResult.content.trim().length < 50 ? images : const [],
      responseFormat: AiResponseFormat.jsonObject,
      maxTokens: 8192,
      temperature: 0,
      cancelToken: cancelToken,
      onDelta: null,
    );
    _checkCancelled(cancelToken);

    if (repairedResult.finishReason == 'length') {
      throw AiGatewayException(
        '模型输出超出长度上限被截断，请减少附件或分批分析后重试',
        technicalDetail: _buildTechnicalDetail(repairedResult),
      );
    }

    try {
      return _decodePlannerJson(repairedResult.content);
    } on AiGatewayException catch (e) {
      if (wasLengthTruncated) {
        throw AiGatewayException(
          '模型输出超出长度上限被截断，请减少附件或分批分析后重试',
          technicalDetail:
              e.technicalDetail ?? _buildTechnicalDetail(repairedResult),
        );
      }
      throw AiGatewayException(
        e.message,
        technicalDetail:
            e.technicalDetail ?? _buildTechnicalDetail(repairedResult),
      );
    }
  }

  String _buildRepairUserPrompt({
    required String originalUserPrompt,
    required String brokenOutput,
    required bool wasTruncated,
  }) {
    final truncatedSource = originalUserPrompt.length > 6000
        ? '${originalUserPrompt.substring(0, 6000)}\n...（上下文已精简）'
        : originalUserPrompt;
    final brokenSlice = brokenOutput.trim().length > 4000
        ? brokenOutput.trim().substring(0, 4000)
        : brokenOutput.trim();
    return '''
上次输出原因：${wasTruncated ? '输出因达到长度上限被截断 (finish_reason=length)' : '输出不是合法 JSON 对象'}。
请根据原始请求与残缺输出，重新生成一份精简、完整且严格合法的 JSON（courseNotes 正文保持简洁且不要包含 ``` 代码块，quizQuestions 留空 [] 仅保留 quizTopics）。

## 原始请求摘要
$truncatedSource

## 上次无效/截断输出
$brokenSlice
''';
  }

  String? _buildTechnicalDetail(AiCompletionResult result) {
    final reason = result.finishReason != null
        ? 'finish_reason=${result.finishReason}; '
        : '';
    final snippet = _sanitizeSnippet(result.content);
    if (reason.isEmpty && snippet == null) return null;
    return '$reason${snippet ?? ''}'.trim();
  }

  String? _sanitizeSnippet(String raw, {String? error}) {
    final compact = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    final clipped = compact.length > 360
        ? '${compact.substring(0, 360)}…'
        : compact;
    if (error != null && error.isNotEmpty) {
      return clipped.isEmpty ? 'error=$error' : 'error=$error | raw=$clipped';
    }
    return clipped.isEmpty ? null : 'raw=$clipped';
  }

  Map<String, dynamic> _decodePlannerJson(String raw) {
    final extracted = UnifiedAiGateway.extractJsonPayload(raw);
    dynamic decoded;
    try {
      decoded = jsonDecode(extracted);
    } on FormatException catch (e) {
      throw AiGatewayException(
        'AI 规划响应不是有效 JSON，请点击「重试」或精简输入',
        technicalDetail: _sanitizeSnippet(raw, error: e.message),
      );
    }
    if (decoded is! Map) {
      throw AiGatewayException(
        'AI 规划响应格式异常（根节点必须为 JSON 对象）',
        technicalDetail: _sanitizeSnippet(raw),
      );
    }
    return Map<String, dynamic>.from(decoded);
  }

  AiActionPlan _assembleActionPlan({
    required Map<String, dynamic> decoded,
    required AiWorkflowKind workflowKind,
    required AiContextSnapshot context,
    required List<AiAttachment> attachments,
    required List<({String subjectName, String? sourceFile, QuizQuestion question})>
    stepBQuestions,
  }) {
    final resolutionByKey = <String, AiSubjectResolution>{};
    var newColorIndex = 0;

    AiSubjectResolution ensureResolution(
      String rawName, {
      String teacher = '',
      String note = '',
    }) {
      final trimmed = rawName.trim().isEmpty ? '未命名课程' : rawName.trim();
      final key = AiTargetResolver.normalizeName(trimmed);
      final normalizedKey = key.isEmpty ? trimmed : key;
      final existing = resolutionByKey[normalizedKey];
      if (existing != null) return existing;

      final resolved = AiTargetResolver.resolveSubject(
        key: normalizedKey,
        proposedName: trimmed,
        proposedTeacher: teacher,
        proposedNote: note,
        existingSubjects: context.subjects,
        fallbackColorValue: AiTargetResolver.pickNextColor(
          context.subjects,
          newColorIndex++,
        ),
      );
      resolutionByKey[normalizedKey] = resolved;
      return resolved;
    }

    // 1. 解析科目（按规范化名称跨多附件去重）
    final stagedSubjects = <StagedSubjectOp>[];
    final seenSubjectKeys = <String>{};
    for (final raw in _extractRawList(decoded['subjects'])) {
      if (raw is! Map) continue;
      final name = (raw['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final teacher = (raw['teacher'] ?? '').toString().trim();
      final note = (raw['note'] ?? '').toString().trim();
      final sourceFile = _optStr(raw['sourceFile']);
      final res = ensureResolution(name, teacher: teacher, note: note);
      if (!seenSubjectKeys.add(res.key)) continue;

      // 只有新建科目或确实有新备注/教师信息需要更新时才展示在科目变更区
      if (res.createNew || note.isNotEmpty || teacher.isNotEmpty) {
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.displayTargetName,
            teacher: teacher,
            colorValue: res.proposedColorValue,
            note: note,
            isNew: res.createNew,
            sourceFile: sourceFile,
          ),
        );
      }
    }

    // 2. 解析排课与调课
    final stagedSlots = <StagedScheduleSlotOp>[];
    for (final raw in _extractRawList(decoded['scheduleSlots'])) {
      if (raw is! Map) continue;
      final subjName = (raw['subjectName'] ?? raw['name'] ?? '').toString().trim();
      if (subjName.isEmpty) continue;
      final res = ensureResolution(subjName);
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: _optStr(raw['sourceFile']),
          ),
        );
      }

      final day = _readInt(raw['day'], 1);
      final startPeriod = _readInt(raw['startPeriod'], 1);
      final duration = _readInt(raw['duration'], 2);
      final room = (raw['room'] ?? '').toString().trim();
      final action = (raw['action'] ?? 'create').toString().trim().toLowerCase();
      final moveWeeks = _readWeekList(raw['moveWeeks']);
      final parsedWeeks = _readWeekList(raw['activeWeeks']);
      final isReschedule = action == 'reschedule';

      // 严禁对缺失的调课周次或排课周次盲目默认 1-16 周（修复 P1-16）
      final List<int> activeWeeks;
      String? missingWeeksWarning;
      if (isReschedule) {
        activeWeeks = moveWeeks.isNotEmpty ? moveWeeks : parsedWeeks;
        if (activeWeeks.isEmpty) {
          missingWeeksWarning = 'AI 未提取出明确调课周次，已取消默认勾选以防大范围误调';
        }
      } else {
        activeWeeks = parsedWeeks.isNotEmpty ? parsedWeeks : moveWeeks;
        if (activeWeeks.isEmpty) {
          missingWeeksWarning = '缺少明确上课周次，请核对后再勾选';
        }
      }

      String? splitOriginalSlotId;
      List<int>? splitRemainingWeeks;
      String? beforeSummary;

      if (isReschedule && activeWeeks.isNotEmpty) {
        final origDay = _readNullableInt(raw['originalDay']) ?? day;
        final origStart =
            _readNullableInt(raw['originalStartPeriod']) ?? startPeriod;
        final match = _findSlotForReschedule(
          courses: context.courses,
          subjectId: res.matchedSubjectId,
          subjectName: res.displayTargetName,
          origDay: origDay,
          origStartPeriod: origStart,
        );
        if (match != null) {
          splitOriginalSlotId = match.id;
          splitRemainingWeeks = match.activeWeeks
              .where((w) => !activeWeeks.contains(w))
              .toList()
            ..sort();
          beforeSummary =
              '原排课：周${weekdayShortNames[(match.day - 1).clamp(0, 6)]} '
              '第${match.startPeriod}-${match.endPeriod}节 '
              '${match.room}（${match.formattedWeeks}）';
        }
      }

      stagedSlots.add(
        StagedScheduleSlotOp(
          id: _uuid.v4(),
          slotId: _uuid.v4(),
          resolutionKey: res.key,
          subjectId: res.assignedSubjectId,
          subjectName: res.displayTargetName,
          day: day,
          startPeriod: startPeriod,
          duration: duration,
          room: room,
          activeWeeks: activeWeeks,
          isReschedule: isReschedule,
          beforeSummary: beforeSummary,
          splitOriginalSlotId: splitOriginalSlotId,
          splitRemainingWeeks: splitRemainingWeeks,
          selected: missingWeeksWarning == null,
          validationWarning: missingWeeksWarning,
          sourceFile: _optStr(raw['sourceFile']),
        ),
      );
    }

    // 3. 解析 DDL / 考试（支持相对教学周精确换算公历日期）
    final stagedTasks = <StagedTaskEventOp>[];
    for (final raw in _extractRawList(decoded['taskEvents'])) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      AiSubjectResolution? res;
      if (subjName.isNotEmpty) {
        res = ensureResolution(subjName);
        if (res.createNew && !seenSubjectKeys.contains(res.key)) {
          seenSubjectKeys.add(res.key);
          stagedSubjects.add(
            StagedSubjectOp(
              id: _uuid.v4(),
              resolutionKey: res.key,
              subjectId: res.assignedSubjectId,
              semesterId: context.semesterId,
              name: res.proposedName,
              colorValue: res.proposedColorValue,
              isNew: true,
              sourceFile: _optStr(raw['sourceFile']),
            ),
          );
        }
      }

      final resolvedDueAt = _resolveTaskDueAt(
        rawDueAt: (raw['dueAt'] ?? '').toString().trim(),
        relativeWeek: _readNullableInt(raw['relativeWeek']),
        relativeWeekday: _readNullableInt(raw['relativeWeekday']),
        relativeTime: (raw['relativeTime'] ?? '23:59').toString().trim(),
        semesterStart: context.semesterStart,
      );
      final missingDueAtWarning = resolvedDueAt == null
          ? 'AI 未提取到明确截止时间，已取消默认勾选（请手动确认日期）'
          : null;
      final placeholderDue = DateTime(
        context.now.year,
        context.now.month,
        context.now.day,
        23,
        59,
      );

      final kind = TaskEventKind.fromValue((raw['kind'] ?? 'ddl').toString());
      final event = TaskEvent(
        id: _uuid.v4(),
        semesterId: context.semesterId,
        subjectId: res?.assignedSubjectId,
        kind: kind,
        title: title,
        dueAt: resolvedDueAt ?? placeholderDue,
        location: (raw['location'] ?? '').toString().trim(),
        note: (raw['note'] ?? '').toString().trim(),
        reminderMinutesBefore: kind == TaskEventKind.exam ? 120 : 60,
      );

      stagedTasks.add(
        StagedTaskEventOp(
          id: _uuid.v4(),
          event: event,
          resolutionKey: res?.key,
          subjectName: res?.displayTargetName,
          selected: missingDueAtWarning == null,
          validationWarning: missingDueAtWarning,
          sourceFile: _optStr(raw['sourceFile']),
        ),
      );
    }

    // 4. 解析 Markdown 速记
    final stagedNotes = <StagedCourseNoteOp>[];
    for (final raw in _extractRawList(decoded['courseNotes'])) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      final markdown = (raw['markdown'] ?? '').toString().trim();
      if (title.isEmpty && markdown.isEmpty) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      final fallbackNoteSubject = resolutionByKey.length == 1
          ? resolutionByKey.values.first.proposedName
          : '学习速记';
      final res = ensureResolution(
        subjName.isNotEmpty ? subjName : fallbackNoteSubject,
      );
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: _optStr(raw['sourceFile']),
          ),
        );
      }

      stagedNotes.add(
        StagedCourseNoteOp(
          id: _uuid.v4(),
          note: CourseNote(
            id: _uuid.v4(),
            subjectId: res.assignedSubjectId,
            title: title.isEmpty ? '${res.displayTargetName} · 要点速记' : title,
            markdown: markdown,
            isPinned: raw['isPinned'] == true ||
                workflowKind == AiWorkflowKind.syllabusInit,
          ),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          sourceFile: _optStr(raw['sourceFile']),
        ),
      );
    }

    // 5. 解析题库（Step A 内联题目 + Step B 章节专项生成题目）
    final stagedQuizzes = <StagedQuizQuestionOp>[];
    for (final raw in _extractRawList(decoded['quizQuestions'])) {
      if (raw is! Map) continue;
      final subjName = (raw['subjectName'] ?? '').toString().trim();
      final fallbackQuizSubject = resolutionByKey.length == 1
          ? resolutionByKey.values.first.proposedName
          : '综合练习';
      final res = ensureResolution(
        subjName.isNotEmpty ? subjName : fallbackQuizSubject,
      );
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: _optStr(raw['sourceFile']),
          ),
        );
      }
      try {
        final singleParsed = AiQuizGenerator.parseGeneratedQuestions(
          rawOutput: jsonEncode({'questions': [raw]}),
          subjectId: res.assignedSubjectId,
          fallbackChapter: '核心考点',
        );
        for (final q in singleParsed) {
          stagedQuizzes.add(
            StagedQuizQuestionOp(
              id: _uuid.v4(),
              question: q,
              resolutionKey: res.key,
              subjectName: res.displayTargetName,
              sourceFile: _optStr(raw['sourceFile']),
            ),
          );
        }
      } catch (_) {}
    }

    for (final item in stepBQuestions) {
      final res = ensureResolution(item.subjectName);
      if (res.createNew && !seenSubjectKeys.contains(res.key)) {
        seenSubjectKeys.add(res.key);
        stagedSubjects.add(
          StagedSubjectOp(
            id: _uuid.v4(),
            resolutionKey: res.key,
            subjectId: res.assignedSubjectId,
            semesterId: context.semesterId,
            name: res.proposedName,
            colorValue: res.proposedColorValue,
            isNew: true,
            sourceFile: item.sourceFile,
          ),
        );
      }
      stagedQuizzes.add(
        StagedQuizQuestionOp(
          id: _uuid.v4(),
          question: item.question.copyWith(subjectId: res.assignedSubjectId),
          resolutionKey: res.key,
          subjectName: res.displayTargetName,
          sourceFile: item.sourceFile,
        ),
      );
    }

    final suggestNewSemester = decoded['suggestNewSemester'] == true;
    final suggestedSemesterName = (decoded['suggestedSemesterName'] ?? '')
        .toString()
        .trim();

    final warnings = <String>[
      for (final att in attachments)
        if (att.warningMessage != null && att.warningMessage!.isNotEmpty)
          '${att.name}：${att.warningMessage!}',
    ];
    final truncationNotes = <String>[
      for (final att in attachments)
        if (att.wasTruncated && att.truncationNote != null)
          '${att.name}：${att.truncationNote!}',
    ];

    final plan = AiActionPlan(
      workflowKind: workflowKind,
      summary: (decoded['summary'] ?? '').toString().trim().isNotEmpty
          ? (decoded['summary'] as String).trim()
          : '已整理待确认内容，请审阅后写入工作台',
      reply: (decoded['reply'] ?? '').toString().trim(),
      activeSemesterId: context.semesterId,
      activeSemesterName: context.semesterName,
      targetSemesterMode: suggestNewSemester
          ? AiTargetSemesterMode.createNewSemester
          : AiTargetSemesterMode.activeSemester,
      newSemesterName: suggestedSemesterName.isNotEmpty
          ? suggestedSemesterName
          : '${context.semesterName}（AI 导入）',
      newSemesterStart: context.semesterStart,
      subjectResolutions: resolutionByKey.values.toList(),
      subjects: stagedSubjects,
      scheduleSlots: stagedSlots,
      taskEvents: stagedTasks,
      courseNotes: stagedNotes,
      quizQuestions: stagedQuizzes,
      warnings: warnings,
      truncationNotes: truncationNotes,
    );

    AiTargetResolver.validateAndAnnotatePlan(
      plan: plan,
      existingCourses: context.courses,
      existingTasks: context.pendingTasks,
      maxPeriod: context.maxPeriod,
    );
    return plan;
  }

  Course? _findSlotForReschedule({
    required List<Course> courses,
    required String? subjectId,
    required String subjectName,
    required int origDay,
    required int origStartPeriod,
  }) {
    final matchingSubject = courses.where((c) {
      if (subjectId != null && c.subjectId == subjectId) return true;
      return AiTargetResolver.computeSubjectSimilarity(c.name, subjectName) >=
          0.75;
    }).toList();
    if (matchingSubject.isEmpty) return null;

    final exactSlot = matchingSubject.cast<Course?>().firstWhere(
      (c) => c!.day == origDay && c.startPeriod == origStartPeriod,
      orElse: () => null,
    );
    if (exactSlot != null) return exactSlot;

    return matchingSubject.cast<Course?>().firstWhere(
      (c) => c!.day == origDay,
      orElse: () => matchingSubject.first,
    );
  }

  /// 解析精确公历时间或相对教学周；缺失或格式非法时返回 `null`（绝不编造“+2天 23:59”，修复 P1-16）。
  DateTime? _resolveTaskDueAt({
    required String rawDueAt,
    required int? relativeWeek,
    required int? relativeWeekday,
    required String relativeTime,
    required DateTime semesterStart,
  }) {
    if (rawDueAt.isNotEmpty) {
      final normalized = rawDueAt.replaceAll('/', '-').replaceAll(' ', 'T');
      final parsed = DateTime.tryParse(normalized);
      if (parsed != null && parsed.year >= 2000 && parsed.year <= 2100) {
        return parsed;
      }
    }

    if (relativeWeek != null && relativeWeek >= 1 && relativeWeek <= maxWeekCount) {
      final weekday = (relativeWeekday ?? 5).clamp(1, 7);
      final monday = normalizeSemesterStart(semesterStart);
      final date = monday.add(Duration(days: (relativeWeek - 1) * 7 + (weekday - 1)));
      final (hour, minute) = _parseHourMinute(relativeTime);
      return DateTime(date.year, date.month, date.day, hour, minute);
    }

    return null;
  }

  (int, int) _parseHourMinute(String raw) {
    final parts = raw.split(':');
    if (parts.length >= 2) {
      final h = int.tryParse(parts[0].trim());
      final m = int.tryParse(parts[1].trim());
      if (h != null && m != null && h >= 0 && h <= 23 && m >= 0 && m <= 59) {
        return (h, m);
      }
    }
    return (23, 59);
  }

  List<
    ({
      String subjectName,
      String normKey,
      List<Map<String, dynamic>> topics,
      int count,
    })
  >
  _buildStepBSubjectGroups({
    required Map<String, dynamic> decoded,
    required List<dynamic> quizTopics,
    required Map<String, ({String name, String digest})> wrongQuizBySubject,
    required String fallbackPrompt,
    required int totalQuizBudget,
  }) {
    final groupedTopics = <String, List<Map<String, dynamic>>>{};
    final displayNameByKey = <String, String>{};
    final requestedWeightByKey = <String, int>{};
    final orderedKeys = <String>[];

    String resolveGroupKey(String rawSubject) {
      final norm = AiTargetResolver.normalizeName(rawSubject);
      final candidate = norm.isEmpty ? rawSubject.trim() : norm;
      for (final existingKey in orderedKeys) {
        final existingName = displayNameByKey[existingKey]!;
        if (existingKey == candidate ||
            AiTargetResolver.computeSubjectSimilarity(rawSubject, existingName) >=
                0.82) {
          return existingKey;
        }
      }
      return candidate;
    }

    for (final raw in quizTopics) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final subj = (map['subjectName'] ?? '').toString().trim();
      if (subj.isEmpty) continue;
      final key = resolveGroupKey(subj);
      if (!groupedTopics.containsKey(key)) {
        orderedKeys.add(key);
        displayNameByKey[key] = subj;
        groupedTopics[key] = <Map<String, dynamic>>[];
        requestedWeightByKey[key] = 0;
      }
      groupedTopics[key]!.add(map);
      final topicCount = _readNullableInt(map['count']) ?? 2;
      requestedWeightByKey[key] =
          requestedWeightByKey[key]! + topicCount.clamp(1, 10);
    }

    // 若 Step A 输出的科目名均未命中任何真实错题科目（例如笼统写了“全科错题”），且本地查到了真实错题科目，
    // 优先按真实错题科目拆组，避免跨科混题或错题摘要无法匹配。
    if (wrongQuizBySubject.isNotEmpty && orderedKeys.isNotEmpty) {
      final hasAnyRealSubjectMatch = orderedKeys.any(
        (k) => wrongQuizBySubject.entries.any(
          (e) =>
              e.key == k ||
              _subjectNameMatchesGroup(
                candidateName: e.value.name,
                groupSubjectName: displayNameByKey[k]!,
                groupNormKey: k,
              ),
        ),
      );
      if (!hasAnyRealSubjectMatch) {
        orderedKeys.clear();
        displayNameByKey.clear();
        groupedTopics.clear();
        requestedWeightByKey.clear();
      }
    }

    // 若 Step A 未拆分出带科目名的 quizTopics，但本地查到了多科错题，则直接按真实错题科目拆组
    if (orderedKeys.isEmpty && wrongQuizBySubject.isNotEmpty) {
      for (final entry in wrongQuizBySubject.entries) {
        orderedKeys.add(entry.key);
        displayNameByKey[entry.key] = entry.value.name;
        groupedTopics[entry.key] = const [];
        requestedWeightByKey[entry.key] = 2;
      }
    }

    // 兜底单科场景（如单份大纲/课件未填 quizTopics.subjectName）
    if (orderedKeys.isEmpty) {
      final primary = _pickPrimarySubjectName(
        decoded: decoded,
        quizTopics: quizTopics,
        fallbackPrompt: fallbackPrompt,
      );
      final norm = AiTargetResolver.normalizeName(primary);
      final key = norm.isEmpty ? primary : norm;
      orderedKeys.add(key);
      displayNameByKey[key] = primary;
      groupedTopics[key] = quizTopics
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      requestedWeightByKey[key] = totalQuizBudget;
    }

    // 按总题量预算均衡分配给各科目（最多不超过 totalQuizBudget 个科目，每科至少 1 题）
    final cappedKeys = orderedKeys.take(totalQuizBudget).toList();
    if (cappedKeys.length == 1) {
      final k = cappedKeys.first;
      return [
        (
          subjectName: displayNameByKey[k]!,
          normKey: k,
          topics: groupedTopics[k]!,
          count: totalQuizBudget,
        ),
      ];
    }

    final totalWeight = cappedKeys.fold<int>(
      0,
      (sum, k) => sum + (requestedWeightByKey[k] ?? 1),
    );
    final counts = <String, int>{
      for (final k in cappedKeys) k: 1,
    };
    var remaining = totalQuizBudget - cappedKeys.length;
    if (remaining > 0 && totalWeight > 0) {
      final remainders = <({String key, double frac})>[];
      for (final k in cappedKeys) {
        final share = remaining * (requestedWeightByKey[k] ?? 1) / totalWeight;
        final whole = share.floor();
        counts[k] = counts[k]! + whole;
        remainders.add((key: k, frac: share - whole));
      }
      var assigned = counts.values.fold<int>(0, (a, b) => a + b);
      remainders.sort((a, b) => b.frac.compareTo(a.frac));
      var rIdx = 0;
      while (assigned < totalQuizBudget && remainders.isNotEmpty) {
        final k = remainders[rIdx % remainders.length].key;
        counts[k] = counts[k]! + 1;
        assigned++;
        rIdx++;
      }
    }

    return [
      for (final k in cappedKeys)
        (
          subjectName: displayNameByKey[k]!,
          normKey: k,
          topics: groupedTopics[k]!,
          count: counts[k]!,
        ),
    ];
  }

  bool _subjectNameMatchesGroup({
    required String candidateName,
    required String groupSubjectName,
    required String groupNormKey,
  }) {
    final trimmed = candidateName.trim();
    if (trimmed.isEmpty) return false;
    final candNorm = AiTargetResolver.normalizeName(trimmed);
    if (candNorm.isNotEmpty && candNorm == groupNormKey) return true;
    return AiTargetResolver.computeSubjectSimilarity(
          trimmed,
          groupSubjectName,
        ) >=
        0.75;
  }

  String _composeSubjectScopedQuizMaterial({
    required String subjectName,
    required String normKey,
    required bool isMultiSubject,
    required List<AiAttachment> usableAttachments,
    required Map<String, ({String name, String digest})> wrongQuizBySubject,
    required List<dynamic> courseNotesRaw,
    required String prompt,
  }) {
    final parts = <String>[];

    // 1. 仅附带当前科目的错题摘要，严禁混入其他科目的错题
    for (final entry in wrongQuizBySubject.entries) {
      if (entry.key == normKey ||
          _subjectNameMatchesGroup(
            candidateName: entry.value.name,
            groupSubjectName: subjectName,
            groupNormKey: normKey,
          )) {
        parts.add(entry.value.digest);
      }
    }

    // 2. 仅附带归属于当前科目的速记笔记（单科场景下允许匿名笔记兜底）
    for (final n in courseNotesRaw) {
      if (n is! Map) continue;
      final md = (n['markdown'] ?? '').toString().trim();
      if (md.isEmpty) continue;
      final noteSubj = (n['subjectName'] ?? '').toString().trim();
      final matched =
          (noteSubj.isEmpty && !isMultiSubject) ||
          _subjectNameMatchesGroup(
            candidateName: noteSubj,
            groupSubjectName: subjectName,
            groupNormKey: normKey,
          );
      if (matched) {
        parts.add(md);
      }
    }

    // 3. 附件材料
    for (final att in usableAttachments) {
      if (att.extractedText.trim().isNotEmpty) {
        parts.add('【${att.name}】\n${att.extractedText.trim()}');
      }
    }

    if (parts.isEmpty && prompt.isNotEmpty) {
      parts.add(prompt);
    }
    return parts.join('\n\n').trim();
  }

  String _pickPrimarySubjectName({
    required Map<String, dynamic> decoded,
    required List<dynamic> quizTopics,
    required String fallbackPrompt,
  }) {
    for (final item in quizTopics) {
      if (item is Map) {
        final s = (item['subjectName'] ?? '').toString().trim();
        if (s.isNotEmpty) return s;
      }
    }
    for (final item in _extractRawList(decoded['subjects'])) {
      if (item is Map) {
        final s = (item['name'] ?? '').toString().trim();
        if (s.isNotEmpty) return s;
      }
    }
    for (final item in _extractRawList(decoded['courseNotes'])) {
      if (item is Map) {
        final s = (item['subjectName'] ?? '').toString().trim();
        if (s.isNotEmpty) return s;
      }
    }
    return fallbackPrompt.length > 16
        ? fallbackPrompt.substring(0, 16)
        : (fallbackPrompt.isEmpty ? '课程学习' : fallbackPrompt);
  }

  List<dynamic> _extractRawList(dynamic raw) {
    return raw is List ? raw : const [];
  }

  String? _optStr(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    return s.isEmpty ? null : s;
  }

  int _readInt(dynamic raw, int fallback) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString() ?? '') ?? fallback;
  }

  int? _readNullableInt(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw.toString());
  }

  List<int> _readWeekList(dynamic raw) {
    if (raw is! List) return const [];
    final out = <int>[];
    for (final item in raw) {
      final w = _readNullableInt(item);
      if (w != null && w >= 1 && w <= maxWeekCount) {
        out.add(w);
      }
    }
    return out.toSet().toList()..sort();
  }

  void _checkCancelled(AiCancelToken? token) {
    if (token?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
  }
}
