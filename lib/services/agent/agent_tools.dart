import 'dart:convert';

import 'package:intl/intl.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_context_snapshot.dart';
import '../../models/course.dart';
import '../../models/time_slot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/workspace_provider.dart';
import '../../utils/constants.dart';
import '../ai_quiz_generator.dart';
import '../ai_target_resolver.dart';
import '../database_service.dart';
import '../document_extract_service.dart';
import '../server_contracts.dart';
import 'ai_plan_builder.dart';

/// 单轮 Agent 执行期共享状态（保存工具调用过程中累积的暂存计划与上下文信息）。
class AgentRunState {
  AgentRunState({
    required this.db,
    required this.gateway,
    required this.includeWorkspaceContext,
    this.contextSnapshot,
    this.attachments = const [],
    this.workflowHint,
    this.quizCountHint = 6,
    this.cancelToken,
    DateTime? now,
  }) : now = now ?? contextSnapshot?.now ?? DateTime.now();

  final DatabaseService db;
  final AiGateway gateway;
  final bool includeWorkspaceContext;
  final AiContextSnapshot? contextSnapshot;
  final List<AiAttachment> attachments;
  final AiWorkflowKind? workflowHint;
  final int quizCountHint;
  final AiCancelToken? cancelToken;
  final DateTime now;

  AiActionPlan? stagedPlan;
}

/// 原生工具注册中心（OpenAI Function Calling Schema + P1-20 隐私过滤）。
class AgentToolRegistry {
  AgentToolRegistry._();

  static const String toolQuerySchedule = 'query_schedule';
  static const String toolQueryTasks = 'query_tasks';
  static const String toolQueryStudyData = 'query_study_data';
  static const String toolStageWorkspacePlan = 'stage_workspace_plan';
  static const String toolGenerateQuizzes = 'generate_quizzes';

  static const Set<String> readOnlyWorkspaceTools = {
    toolQuerySchedule,
    toolQueryTasks,
    toolQueryStudyData,
  };

  static const List<AiToolDefinition> _fullDefinitions = [
    _queryScheduleDef,
    _queryTasksDef,
    _queryStudyDataDef,
    _stageWorkspacePlanDef,
    _generateQuizzesDef,
  ];

  static const List<AiToolDefinition> _privacyDefinitions = [
    _stageWorkspacePlanDef,
    _generateQuizzesDef,
  ];

  /// 根据 P1-20 隐私开关返回允许暴露给远端模型的工具定义列表。
  /// 当 [includeWorkspaceContext] 为 `false` 时，直接省略 3 个只读查询工具。
  static List<AiToolDefinition> definitionsFor({
    required bool includeWorkspaceContext,
  }) {
    return includeWorkspaceContext ? _fullDefinitions : _privacyDefinitions;
  }

  /// 生成用于前端进度胶囊的人类可读工具状态文案。
  static String progressLabel(
    String toolName,
    Map<String, dynamic>? arguments, {
    bool isCompleted = false,
    bool isError = false,
  }) {
    if (isError) {
      return switch (toolName) {
        toolQuerySchedule => '课表查询受限或失败',
        toolQueryTasks => '待办查询受限或失败',
        toolQueryStudyData => '学习数据查询受限或失败',
        toolStageWorkspacePlan => '操作清单暂存失败',
        toolGenerateQuizzes => '专项出题失败',
        _ => '工具执行失败',
      };
    }

    if (isCompleted) {
      return switch (toolName) {
        toolQuerySchedule => '已查询课表',
        toolQueryTasks => '已查询待办/DDL',
        toolQueryStudyData => '已查询学习数据',
        toolStageWorkspacePlan => '已生成操作审阅清单',
        toolGenerateQuizzes => '已生成练习题草稿',
        _ => '已完成 $toolName',
      };
    }

    switch (toolName) {
      case toolQuerySchedule:
        final scope = (arguments?['scope'] ?? '').toString();
        return switch (scope) {
          'today' => '正在查询今日课表…',
          'tomorrow' => '正在查询明日课表…',
          'week' => '正在查询本周课表…',
          'subject' => '正在按课程查询排课…',
          _ => '正在查询课表安排…',
        };
      case toolQueryTasks:
        final scope = (arguments?['scope'] ?? '').toString();
        return switch (scope) {
          'overdue' => '正在查询逾期任务…',
          'completed' => '正在查询已完成任务…',
          _ => '正在查询待办与考试…',
        };
      case toolQueryStudyData:
        final dt = (arguments?['dataType'] ?? '').toString();
        return switch (dt) {
          'notes' => '正在读取课程速记…',
          'wrong_quizzes' => '正在查询本地错题本…',
          'quizzes' => '正在查询课程题库…',
          _ => '正在统计各科学习数据…',
        };
      case toolStageWorkspacePlan:
        return '正在整理可审阅的操作清单…';
      case toolGenerateQuizzes:
        final subj = (arguments?['subjectName'] ?? '').toString().trim();
        return subj.isNotEmpty
            ? '正在为「$subj」生成练习题…'
            : '正在按单科生成练习题…';
      default:
        return '正在执行 $toolName…';
    }
  }

  static const AiToolDefinition _queryScheduleDef = AiToolDefinition(
    name: toolQuerySchedule,
    description: '查询当前学期的课表排课与作息时间表。仅在需要了解课程安排、节次时间、教室或周次时调用。',
    parameters: {
      'type': 'object',
      'properties': {
        'scope': {
          'type': 'string',
          'enum': ['today', 'tomorrow', 'week', 'day', 'subject', 'all'],
          'description': '查询范围：today(今天)、tomorrow(明天)、week(整周)、day(指定星期几)、subject(按课程名)、all(全学期排课)',
        },
        'week': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 25,
          'description': '可选教学周次（1-25），默认当前教学周',
        },
        'day': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 7,
          'description': '当 scope=day 时的星期几（1=周一 ... 7=周日）',
        },
        'subjectName': {
          'type': 'string',
          'description': '当 scope=subject 时的课程名称或简称',
        },
        'includeTimeSlots': {
          'type': 'boolean',
          'description': '是否返回作息时间表（每节课起止时间），默认 true',
        },
      },
      'required': ['scope'],
    },
  );

  static const AiToolDefinition _queryTasksDef = AiToolDefinition(
    name: toolQueryTasks,
    description: '查询当前学期的作业 DDL 与考试安排（含真实任务 id，可用于 ```ui task_list 卡片）。',
    parameters: {
      'type': 'object',
      'properties': {
        'scope': {
          'type': 'string',
          'enum': ['upcoming', 'overdue', 'all', 'completed'],
          'description': '查询范围：upcoming(未来待办)、overdue(已逾期)、all(全部)、completed(已完成)，默认 upcoming',
        },
        'days': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 180,
          'description': 'upcoming 范围内的未来天数窗口',
        },
        'kind': {
          'type': 'string',
          'enum': ['all', 'ddl', 'exam'],
          'description': '任务类型过滤，默认 all',
        },
        'subjectName': {
          'type': 'string',
          'description': '可选课程名称过滤',
        },
        'includeDone': {
          'type': 'boolean',
          'description': '是否包含已完成任务，默认 false',
        },
      },
    },
  );

  static const AiToolDefinition _queryStudyDataDef = AiToolDefinition(
    name: toolQueryStudyData,
    description: '查询各科学习统计（排课数/待办数/笔记数/题库/错题数）、课程 Markdown 速记摘要或题库/错题详情。',
    parameters: {
      'type': 'object',
      'properties': {
        'dataType': {
          'type': 'string',
          'enum': ['summary', 'notes', 'wrong_quizzes', 'quizzes'],
          'description': '查询数据类型：summary(各科统计)、notes(课程速记)、wrong_quizzes(错题本)、quizzes(题库)',
        },
        'subjectName': {
          'type': 'string',
          'description': '可选课程名称过滤（查询 notes/wrong_quizzes/quizzes 时建议指定）',
        },
        'chapter': {
          'type': 'string',
          'description': '可选章节过滤',
        },
        'limit': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 20,
          'description': '返回条数上限（1-20），默认 10',
        },
      },
      'required': ['dataType'],
    },
  );

  static const AiToolDefinition _stageWorkspacePlanDef = AiToolDefinition(
    name: toolStageWorkspacePlan,
    description:
        '将需要新增或修改的课程、排课/调课、DDL/考试与 Markdown 速记暂存为审阅操作清单（Preview-Before-Write，不会直接写库，用户确认后才会生效）。纯查询/闲聊请勿调用。',
    parameters: {
      'type': 'object',
      'properties': {
        'workflowKind': {
          'type': 'string',
          'enum': [
            'syllabus_init',
            'notice_schedule_ddl',
            'notes_to_quiz',
            'timetable_import',
            'wrong_quiz_review',
            'general',
          ],
        },
        'summary': {'type': 'string', 'description': '简短中文操作摘要'},
        'suggestNewSemester': {'type': 'boolean'},
        'suggestedSemesterName': {'type': 'string'},
        'subjects': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'name': {'type': 'string'},
              'teacher': {'type': 'string'},
              'note': {'type': 'string'},
              'sourceFile': {'type': 'string'},
            },
            'required': ['name'],
          },
        },
        'scheduleSlots': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'subjectName': {'type': 'string'},
              'action': {
                'type': 'string',
                'enum': ['create', 'reschedule'],
              },
              'day': {'type': 'integer', 'minimum': 1, 'maximum': 7},
              'startPeriod': {'type': 'integer', 'minimum': 1},
              'duration': {'type': 'integer', 'minimum': 1},
              'room': {'type': 'string'},
              'activeWeeks': {
                'type': 'array',
                'items': {'type': 'integer'},
              },
              'originalDay': {'type': 'integer'},
              'originalStartPeriod': {'type': 'integer'},
              'moveWeeks': {
                'type': 'array',
                'items': {'type': 'integer'},
              },
              'sourceFile': {'type': 'string'},
            },
            'required': ['subjectName', 'day', 'startPeriod'],
          },
        },
        'taskEvents': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'subjectName': {'type': 'string'},
              'kind': {'type': 'string', 'enum': ['ddl', 'exam']},
              'title': {'type': 'string'},
              'dueAt': {'type': 'string', 'description': 'YYYY-MM-DD HH:mm'},
              'relativeWeek': {'type': 'integer'},
              'relativeWeekday': {'type': 'integer'},
              'relativeTime': {'type': 'string'},
              'location': {'type': 'string'},
              'note': {'type': 'string'},
              'sourceFile': {'type': 'string'},
            },
            'required': ['title'],
          },
        },
        'courseNotes': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'subjectName': {'type': 'string'},
              'title': {'type': 'string'},
              'markdown': {'type': 'string'},
              'isPinned': {'type': 'boolean'},
              'sourceFile': {'type': 'string'},
            },
            'required': ['title', 'markdown'],
          },
        },
      },
      'required': ['summary'],
    },
  );

  static const AiToolDefinition _generateQuizzesDef = AiToolDefinition(
    name: toolGenerateQuizzes,
    description:
        '按单科隔离生成复习练习题并暂存到操作审阅清单（Preview-Before-Write）。若同时需要为多个科目出题，请分别针对单个 subjectName 调用本工具。',
    parameters: {
      'type': 'object',
      'properties': {
        'subjectName': {
          'type': 'string',
          'description': '目标单科课程名称（必填）',
        },
        'chapterHint': {'type': 'string', 'description': '章节或专题提示'},
        'focus': {'type': 'string', 'description': '重点考点或出题方向（如变式训练/概念辨析）'},
        'count': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 20,
          'description': '生成题量（1-20），默认 6',
        },
        'allowedKinds': {
          'type': 'array',
          'items': {
            'type': 'string',
            'enum': ['single', 'multi', 'judge', 'flashcard'],
          },
        },
        'includeWrongQuizzes': {
          'type': 'boolean',
          'description': '是否结合该科目本地错题本做变式出题（隐私模式下自动禁用），默认 false',
        },
        'sourceText': {
          'type': 'string',
          'description': '用于出题的笔记、知识点或题干改写参考原文',
        },
      },
      'required': ['subjectName'],
    },
  );
}

/// 原生工具执行器（含 P1-20 隐私拦截/脱敏与实时 SQLite + 内存快照融合读取）。
class AgentToolExecutor {
  AgentToolExecutor._();

  static final RegExp _whitespaceRx = RegExp(r'\s+');

  static Future<String> execute({
    required String name,
    required Map<String, dynamic> arguments,
    required AgentRunState state,
  }) async {
    if (state.cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }

    if (!state.includeWorkspaceContext &&
        AgentToolRegistry.readOnlyWorkspaceTools.contains(name)) {
      return jsonEncode({
        'ok': false,
        'error': 'privacy_mode_enabled',
        'message': '用户已关闭「携带课表」，禁止读取本地学习数据。',
      });
    }

    return switch (name) {
      AgentToolRegistry.toolQuerySchedule => _executeQuerySchedule(
        arguments,
        state,
      ),
      AgentToolRegistry.toolQueryTasks => _executeQueryTasks(arguments, state),
      AgentToolRegistry.toolQueryStudyData => _executeQueryStudyData(
        arguments,
        state,
      ),
      AgentToolRegistry.toolStageWorkspacePlan => _executeStageWorkspacePlan(
        arguments,
        state,
      ),
      AgentToolRegistry.toolGenerateQuizzes => _executeGenerateQuizzes(
        arguments,
        state,
      ),
      _ => jsonEncode({
        'ok': false,
        'error': 'unknown_tool',
        'message': '未知工具：$name',
      }),
    };
  }

  static Future<
    ({
      AiContextSnapshot snapshot,
      List<TaskEvent> allTasks,
      Map<String, SubjectSummary> summaryById,
    })
  >
  _loadWorkspaceData(AgentRunState state) async {
    final fallback = state.contextSnapshot;
    final semesterId = fallback?.semesterId ?? defaultSetId;
    final db = state.db;

    final semester = await db.getSemester(semesterId);
    final dbTimeSlots = await db.getTimeSlots(semesterId: semesterId);
    final dbSubjects = await db.getSubjectsBySemester(semesterId);
    final dbCourses = await db.getCoursesBySet(semesterId);
    final dbTasks = await db.getTaskEvents(
      semesterId: semesterId,
      includeDone: true,
    );
    final dbStats = await db.getSubjectStatsBySemester(semesterId);

    final effectiveTimeSlots = dbTimeSlots.isNotEmpty
        ? dbTimeSlots
        : (fallback != null && fallback.timeSlots.isNotEmpty
              ? fallback.timeSlots
              : defaultTimeSlots);
    final effectiveSubjects = dbSubjects.isNotEmpty
        ? dbSubjects
        : (fallback?.subjects ?? const <Subject>[]);
    final effectiveCourses = dbCourses.isNotEmpty
        ? dbCourses
        : (fallback?.courses ?? const <Course>[]);
    final effectiveAllTasks = dbTasks.isNotEmpty
        ? dbTasks
        : (fallback?.pendingTasks ?? const <TaskEvent>[]);
    final pendingTasks =
        effectiveAllTasks.where((t) => !t.isDone).toList(growable: false);

    final summaryById = <String, SubjectSummary>{};
    if (dbSubjects.isNotEmpty && dbStats.isNotEmpty) {
      for (final subj in dbSubjects) {
        final st = dbStats[subj.id];
        summaryById[subj.id] = SubjectSummary(
          subject: subj,
          slotCount: st?['slotCount'] ?? 0,
          pendingTaskCount: st?['pendingTaskCount'] ?? 0,
          noteCount: st?['noteCount'] ?? 0,
          quizCount: st?['quizCount'] ?? 0,
          wrongQuizCount: st?['wrongQuizCount'] ?? 0,
        );
      }
    } else if (fallback != null && fallback.subjectSummaries.isNotEmpty) {
      for (final s in fallback.subjectSummaries) {
        summaryById[s.subject.id] = s;
      }
    } else {
      for (final subj in effectiveSubjects) {
        final slotCount = effectiveCourses
            .where(
              (c) =>
                  c.subjectId == subj.id ||
                  AiTargetResolver.computeSubjectSimilarity(c.name, subj.name) >=
                      0.85,
            )
            .length;
        final pendingCount = pendingTasks
            .where((t) => t.subjectId == subj.id)
            .length;
        summaryById[subj.id] = SubjectSummary(
          subject: subj,
          slotCount: slotCount,
          pendingTaskCount: pendingCount,
          noteCount: 0,
          quizCount: 0,
          wrongQuizCount: 0,
        );
      }
    }

    final usingSnapshotFallback =
        dbSubjects.isEmpty &&
        dbCourses.isEmpty &&
        dbTasks.isEmpty &&
        fallback != null &&
        (fallback.subjects.isNotEmpty ||
            fallback.courses.isNotEmpty ||
            fallback.pendingTasks.isNotEmpty);

    final snapshot = AiContextSnapshot(
      semesterId: semesterId,
      semesterName: usingSnapshotFallback
          ? fallback.semesterName
          : (semester?.name ?? fallback?.semesterName ?? '我的课表'),
      semesterStart: usingSnapshotFallback
          ? fallback.semesterStart
          : (semester?.semesterStart ??
              fallback?.semesterStart ??
              defaultSemesterStart),
      timeSlots: effectiveTimeSlots,
      subjects: effectiveSubjects,
      courses: effectiveCourses,
      pendingTasks: pendingTasks,
      now: fallback?.now ?? state.now,
      subjectSummaries: summaryById.values.toList(),
    );

    return (
      snapshot: snapshot,
      allTasks: effectiveAllTasks,
      summaryById: summaryById,
    );
  }

  static Future<String> _executeQuerySchedule(
    Map<String, dynamic> args,
    AgentRunState state,
  ) async {
    final data = await _loadWorkspaceData(state);
    final snap = data.snapshot;
    final scope = (args['scope'] ?? 'week').toString().trim().toLowerCase();
    final includeTimeSlots = args['includeTimeSlots'] != false;
    final now = snap.now;
    final currentWeek = calculateTeachingWeekOrNull(snap.semesterStart, now);
    final requestedWeek = AiPlanBuilder.readNullableInt(args['week']);
    final effectiveWeek = requestedWeek ?? currentWeek;
    final requestedDay = AiPlanBuilder.readNullableInt(args['day']);
    final subjectFilter = (args['subjectName'] ?? '').toString().trim();

    final slotByPeriod = <int, TimeSlot>{
      for (final ts in snap.timeSlots) ts.period: ts,
    };

    var queriedWeek = effectiveWeek;
    Iterable<Course> filtered = snap.courses;
    switch (scope) {
      case 'today':
        final todayDay = now.weekday;
        // AI-04：假期/学期外（effectiveWeek == null）返回空课表，绝不返回该星期全学期所有课程
        if (effectiveWeek == null) {
          filtered = const <Course>[];
        } else {
          filtered = filtered.where(
            (c) => c.day == todayDay && c.isActiveInWeek(effectiveWeek),
          );
        }
        break;
      case 'tomorrow':
        final tomorrow = addCalendarDays(now, 1);
        final tomorrowWeek =
            requestedWeek ??
            calculateTeachingWeekOrNull(snap.semesterStart, tomorrow);
        // AI-04：周日查明天时 queriedWeek 应准确反映明日（下周一）所在教学周
        queriedWeek = tomorrowWeek;
        if (tomorrowWeek == null) {
          filtered = const <Course>[];
        } else {
          filtered = filtered.where(
            (c) => c.day == tomorrow.weekday && c.isActiveInWeek(tomorrowWeek),
          );
        }
        break;
      case 'day':
        final targetDay = (requestedDay ?? now.weekday).clamp(1, 7);
        if (requestedWeek != null) {
          filtered = filtered.where(
            (c) => c.day == targetDay && c.isActiveInWeek(requestedWeek),
          );
        } else if (effectiveWeek != null) {
          filtered = filtered.where(
            (c) => c.day == targetDay && c.isActiveInWeek(effectiveWeek),
          );
        } else {
          filtered = const <Course>[];
        }
        break;
      case 'week':
        if (effectiveWeek != null) {
          filtered = filtered.where((c) => c.isActiveInWeek(effectiveWeek));
        } else {
          filtered = const <Course>[];
        }
        break;
      case 'subject':
        if (subjectFilter.isNotEmpty) {
          filtered = filtered.where(
            (c) => _matchesSubjectName(c.name, subjectFilter),
          );
        }
        if (requestedWeek != null) {
          filtered = filtered.where((c) => c.isActiveInWeek(requestedWeek));
        }
        break;
      case 'all':
      default:
        if (requestedWeek != null) {
          filtered = filtered.where((c) => c.isActiveInWeek(requestedWeek));
        }
        break;
    }

    final sorted = filtered.toList()
      ..sort((a, b) {
        final d = a.day.compareTo(b.day);
        return d != 0 ? d : a.startPeriod.compareTo(b.startPeriod);
      });

    final totalCount = sorted.length;
    final capped = sorted.take(40).toList();

    return jsonEncode({
      'ok': true,
      'scope': scope,
      'currentDate': DateFormat('yyyy-MM-dd').format(now),
      'currentWeekday': now.weekday,
      'currentTeachingWeek': currentWeek,
      'queriedWeek': queriedWeek,
      'semesterName': snap.semesterName,
      'semesterStart': DateFormat('yyyy-MM-dd').format(snap.semesterStart),
      'maxPeriod': snap.maxPeriod,
      if (includeTimeSlots)
        'timeSlots': [
          for (final ts in snap.timeSlots)
            {
              'period': ts.period,
              'startTime': ts.startTime,
              'endTime': ts.endTime,
            },
        ],
      'totalCount': totalCount,
      'truncated': totalCount > 40,
      'courses': [
        for (final c in capped)
          {
            'subjectId': c.subjectId,
            'name': c.name,
            'teacher': c.teacher,
            'room': c.room,
            'day': c.day,
            'startPeriod': c.startPeriod,
            'endPeriod': c.endPeriod,
            'startTime': slotByPeriod[c.startPeriod]?.startTime ?? '',
            'endTime': slotByPeriod[c.endPeriod]?.endTime ?? '',
            'activeWeeks': c.activeWeeks,
          },
      ],
    });
  }

  static Future<String> _executeQueryTasks(
    Map<String, dynamic> args,
    AgentRunState state,
  ) async {
    final data = await _loadWorkspaceData(state);
    final snap = data.snapshot;
    final now = snap.now;
    final scope =
        (args['scope'] ?? 'upcoming').toString().trim().toLowerCase();
    final days = AiPlanBuilder.readNullableInt(args['days'])?.clamp(1, 180);
    final kindFilter = (args['kind'] ?? 'all').toString().trim().toLowerCase();
    final subjectFilter = (args['subjectName'] ?? '').toString().trim();
    final includeDone =
        scope == 'completed' ? true : (args['includeDone'] == true);

    final subjNameById = {
      for (final s in snap.subjects) s.id: s.name,
    };

    Iterable<TaskEvent> filtered = data.allTasks;
    if (!includeDone) {
      filtered = filtered.where((t) => !t.isDone);
    }
    if (kindFilter == 'ddl') {
      filtered = filtered.where((t) => t.kind == TaskEventKind.ddl);
    } else if (kindFilter == 'exam') {
      filtered = filtered.where((t) => t.kind == TaskEventKind.exam);
    }
    if (subjectFilter.isNotEmpty) {
      filtered = filtered.where((t) {
        final sName = subjNameById[t.subjectId] ?? '';
        return (sName.isNotEmpty && _matchesSubjectName(sName, subjectFilter)) ||
            t.title.toLowerCase().contains(subjectFilter.toLowerCase());
      });
    }

    switch (scope) {
      case 'completed':
        filtered = filtered.where((t) => t.isDone);
        break;
      case 'overdue':
        filtered = filtered.where((t) => !t.isDone && t.dueAt.isBefore(now));
        break;
      case 'upcoming':
        final windowEnd =
            days != null ? now.add(Duration(days: days)) : null;
        filtered = filtered.where((t) {
          if (t.isDone) return false;
          if (t.dueAt.isBefore(now)) return false;
          if (windowEnd != null && t.dueAt.isAfter(windowEnd)) return false;
          return true;
        });
        break;
      case 'all':
      default:
        break;
    }

    final sorted = filtered.toList()
      ..sort((a, b) => a.dueAt.compareTo(b.dueAt));
    final todayDate = DateTime(now.year, now.month, now.day);
    final capped = sorted.take(30).toList();

    return jsonEncode({
      'ok': true,
      'scope': scope,
      'now': DateFormat('yyyy-MM-dd HH:mm').format(now),
      'totalCount': sorted.length,
      'truncated': sorted.length > 30,
      'tasks': [
        for (final t in capped)
          {
            'id': t.id,
            'title': t.title,
            'kind': t.kind.value,
            'dueAt': DateFormat('yyyy-MM-dd HH:mm').format(t.dueAt),
            'subjectId': t.subjectId,
            'subjectName': subjNameById[t.subjectId],
            'location': t.location,
            'isDone': t.isDone,
            'daysRemaining': calendarDayDiff(todayDate, t.dueAt),
          },
      ],
    });
  }

  static Future<String> _executeQueryStudyData(
    Map<String, dynamic> args,
    AgentRunState state,
  ) async {
    final data = await _loadWorkspaceData(state);
    final snap = data.snapshot;
    final dataType =
        (args['dataType'] ?? 'summary').toString().trim().toLowerCase();
    final subjectFilter = (args['subjectName'] ?? '').toString().trim();
    final chapterFilter = (args['chapter'] ?? '').toString().trim();
    final limit =
        (AiPlanBuilder.readNullableInt(args['limit']) ?? 10).clamp(1, 20);

    final matchingSubjects = subjectFilter.isEmpty
        ? snap.subjects
        : snap.subjects
            .where((s) => _matchesSubjectName(s.name, subjectFilter))
            .toList();
    final subjNameById = {
      for (final s in snap.subjects) s.id: s.name,
    };

    if (dataType == 'summary') {
      final summaries = subjectFilter.isEmpty
          ? snap.subjectSummaries
          : snap.subjectSummaries
              .where((s) => _matchesSubjectName(s.subject.name, subjectFilter))
              .toList();
      return jsonEncode({
        'ok': true,
        'dataType': 'summary',
        'semesterName': snap.semesterName,
        'subjects': [
          for (final s in summaries.take(limit))
            {
              'subjectId': s.subject.id,
              'name': s.subject.name,
              'teacher': s.subject.teacher,
              'slotCount': s.slotCount,
              'pendingTaskCount': s.pendingTaskCount,
              'noteCount': s.noteCount,
              'quizCount': s.quizCount,
              'wrongQuizCount': s.wrongQuizCount,
            },
        ],
      });
    }

    if (dataType == 'notes') {
      final notes = <CourseNote>[];
      if (subjectFilter.isEmpty) {
        final all = await state.db.getNotesBySemester(snap.semesterId);
        notes.addAll(all);
      } else {
        for (final s in matchingSubjects) {
          notes.addAll(await state.db.getNotesBySubject(s.id));
        }
      }
      final capped = notes.take(limit).toList();
      return jsonEncode({
        'ok': true,
        'dataType': 'notes',
        'totalCount': notes.length,
        'notes': [
          for (final n in capped)
            {
              'id': n.id,
              'subjectId': n.subjectId,
              'subjectName': subjNameById[n.subjectId] ?? '',
              'title': n.title,
              'isPinned': n.isPinned,
              'markdown': _truncateText(n.markdown, 1200),
            },
        ],
      });
    }

    if (dataType == 'wrong_quizzes' || dataType == 'quizzes') {
      final wrongOnly = dataType == 'wrong_quizzes';
      final questions = <QuizQuestion>[];
      final targetSubjects =
          subjectFilter.isEmpty ? snap.subjects : matchingSubjects;
      for (final s in targetSubjects) {
        final list = await state.db.getQuizQuestionsBySubject(
          s.id,
          chapter: chapterFilter.isEmpty ? null : chapterFilter,
          wrongOnly: wrongOnly,
        );
        questions.addAll(list);
      }
      final capped = questions.take(limit).toList();
      return jsonEncode({
        'ok': true,
        'dataType': dataType,
        'totalCount': questions.length,
        'questions': [
          for (final q in capped)
            {
              'id': q.id,
              'subjectId': q.subjectId,
              'subjectName': subjNameById[q.subjectId] ?? '',
              'chapter': q.chapter,
              'kind': q.kind.value,
              'stem': _truncateText(q.stem, 300),
              'options': q.options,
              'answer': q.answer,
              'explanation': _truncateText(q.explanation, 300),
            },
        ],
      });
    }

    return jsonEncode({
      'ok': false,
      'error': 'unsupported_data_type',
      'message': '不支持的 dataType：$dataType',
    });
  }

  static Future<String> _executeStageWorkspacePlan(
    Map<String, dynamic> args,
    AgentRunState state,
  ) async {
    final snap = state.includeWorkspaceContext
        ? (await _loadWorkspaceData(state)).snapshot
        : (state.contextSnapshot ??
            AiContextSnapshot(
              semesterId: defaultSetId,
              semesterName: '我的课表',
              semesterStart: defaultSemesterStart,
              timeSlots: defaultTimeSlots,
              subjects: const [],
              courses: const [],
              pendingTasks: const [],
              now: state.now,
            ));

    final wfRaw = (args['workflowKind'] ?? '').toString().trim();
    final workflowKind = wfRaw.isNotEmpty
        ? AiWorkflowKind.fromValue(wfRaw)
        : (state.workflowHint ?? AiWorkflowKind.general);

    final built = AiPlanBuilder.buildFromDecodedJson(
      decoded: args,
      workflowKind: workflowKind,
      context: snap,
      attachmentMetadata: [
        for (final att in state.attachments)
          AiAttachmentLike(
            name: att.name,
            warningMessage: att.warningMessage,
            wasTruncated: att.wasTruncated,
            truncationNote: att.truncationNote,
          ),
      ],
      validateAgainstWorkspace: state.includeWorkspaceContext,
      // 由下方 mergePlans 统一执行单次全实体校验，避免重复校验与冲突告警翻倍
      runValidation: false,
    );

    final merged = AiPlanBuilder.mergePlans(
      base: state.stagedPlan,
      incoming: built,
      context: snap,
      validateAgainstWorkspace: state.includeWorkspaceContext,
    );
    state.stagedPlan = merged;

    // P1-20 隐私脱敏：关闭携带课表时，严禁向远端 LLM 回传消歧候选、冲突详情或已有实体名
    if (!state.includeWorkspaceContext) {
      return jsonEncode({
        'ok': true,
        'stagedCounts': {
          'subjects': merged.subjects.length,
          'scheduleSlots': merged.scheduleSlots.length,
          'taskEvents': merged.taskEvents.length,
          'courseNotes': merged.courseNotes.length,
          'quizQuestions': merged.quizQuestions.length,
        },
        'privacyMode': true,
      });
    }

    final needsDisambiguation = <Map<String, dynamic>>[
      for (final r in merged.subjectResolutions)
        if (r.needsDisambiguation)
          {
            'resolutionKey': r.key,
            'proposedName': r.proposedName,
            'candidates': [
              for (final c in r.candidates)
                {
                  'name': c.name,
                  'teacher': c.teacher,
                  'score': double.parse(c.score.toStringAsFixed(2)),
                },
            ],
          },
    ];

    final conflicts = <Map<String, dynamic>>[
      for (final slot in merged.scheduleSlots)
        if (slot.conflictWarning != null && slot.conflictWarning!.isNotEmpty)
          {
            'type': 'schedule_conflict',
            'subjectName': slot.subjectName,
            'day': slot.day,
            'startPeriod': slot.startPeriod,
            'endPeriod': slot.endPeriod,
            'detail': slot.conflictWarning,
          },
      for (final task in merged.taskEvents)
        if (task.isPossibleDuplicate)
          {
            'type': 'duplicate_task',
            'title': task.event.title,
            'detail': task.duplicateReason ?? '可能与已有任务重复',
          },
    ];

    final warnings = <String>[
      for (final s in merged.subjects)
        if (s.validationWarning != null) '${s.name}: ${s.validationWarning}',
      for (final slot in merged.scheduleSlots)
        if (slot.validationWarning != null)
          '${slot.subjectName}: ${slot.validationWarning}',
      for (final task in merged.taskEvents)
        if (task.validationWarning != null)
          '${task.event.title}: ${task.validationWarning}',
      for (final note in merged.courseNotes)
        if (note.validationWarning != null)
          '${note.note.title}: ${note.validationWarning}',
      ...merged.warnings,
    ];

    return jsonEncode({
      'ok': true,
      'stagedSummary': {
        'subjects': [
          for (final s in merged.subjects)
            {
              'name': s.name,
              'teacher': s.teacher,
              'isNew': s.isNew,
            },
        ],
        'scheduleSlots': [
          for (final sl in merged.scheduleSlots)
            {
              'subjectName': sl.subjectName,
              'action': sl.isReschedule ? 'reschedule' : 'create',
              'day': sl.day,
              'startPeriod': sl.startPeriod,
              'endPeriod': sl.endPeriod,
              'room': sl.room,
              'activeWeeks': sl.activeWeeks,
              'selected': sl.selected,
            },
        ],
        'taskEvents': [
          for (final t in merged.taskEvents)
            {
              'subjectName': t.subjectName,
              'kind': t.event.kind.value,
              'title': t.event.title,
              'dueAt': DateFormat('yyyy-MM-dd HH:mm').format(t.event.dueAt),
              'selected': t.selected,
            },
        ],
        'courseNotes': [
          for (final n in merged.courseNotes)
            {
              'subjectName': n.subjectName,
              'title': n.note.title,
              'charCount': n.note.markdown.length,
            },
        ],
      },
      'needsDisambiguation': needsDisambiguation,
      'conflicts': conflicts,
      'warnings': warnings,
    });
  }

  static Future<String> _executeGenerateQuizzes(
    Map<String, dynamic> args,
    AgentRunState state,
  ) async {
    final subjectName = (args['subjectName'] ?? '').toString().trim();
    if (subjectName.isEmpty) {
      return jsonEncode({
        'ok': false,
        'error': 'missing_subject_name',
        'message': 'generate_quizzes 必须指定单个 subjectName（课程名称）。',
      });
    }

    final chapterHint = (args['chapterHint'] ?? '').toString().trim();
    final focus = (args['focus'] ?? '').toString().trim();
    final count =
        (AiPlanBuilder.readNullableInt(args['count']) ?? state.quizCountHint)
            .clamp(1, 20);
    final includeWrongQuizzes =
        state.includeWorkspaceContext && (args['includeWrongQuizzes'] == true);
    final sourceText = (args['sourceText'] ?? '').toString().trim();

    final allowedKinds = <QuizQuestionKind>{};
    if (args['allowedKinds'] is List) {
      for (final raw in args['allowedKinds'] as List) {
        final s = raw.toString().trim().toLowerCase();
        if (s.isEmpty) continue;
        allowedKinds.add(QuizQuestionKind.fromValue(s));
      }
    }
    if (allowedKinds.isEmpty) {
      allowedKinds.addAll(const {
        QuizQuestionKind.single,
        QuizQuestionKind.multi,
        QuizQuestionKind.judge,
        QuizQuestionKind.flashcard,
      });
    }

    final materialParts = <String>[];
    if (focus.isNotEmpty) {
      materialParts.add('出题重点与方向：$focus');
    }
    if (sourceText.isNotEmpty) {
      materialParts.add(sourceText);
    }

    // 读取同一轮内已经暂存的同科速记笔记（stagedPlan.courseNotes）
    final currentStaged = state.stagedPlan;
    if (currentStaged != null && currentStaged.courseNotes.isNotEmpty) {
      final singleSubjectInPlan = currentStaged.subjectResolutions.length <= 1;
      for (final noteOp in currentStaged.courseNotes) {
        if (_matchesSubjectName(noteOp.subjectName, subjectName) ||
            (singleSubjectInPlan && noteOp.subjectName.trim().isEmpty)) {
          final md = noteOp.note.markdown.trim();
          if (md.isNotEmpty) {
            materialParts.add('【本轮整理速记：${noteOp.note.title}】\n$md');
          }
        }
      }
    }

    // AI-04：优先拼装该单科精准本地速记与错题本，再追加通用会话附件，
    // 避免大体积跨科附件把单科笔记/错题挤出 12,000 字符出题预算。
    AiContextSnapshot? loadedSnap;
    if (state.includeWorkspaceContext) {
      loadedSnap = (await _loadWorkspaceData(state)).snapshot;
      final matchedSubjects = loadedSnap.subjects
          .where((s) => _matchesSubjectName(s.name, subjectName))
          .toList();
      if (matchedSubjects.isNotEmpty) {
        final targetSubj = matchedSubjects.first;
        final notes = await state.db.getNotesBySubject(targetSubj.id);
        for (final n in notes.take(4)) {
          if (n.markdown.trim().isNotEmpty) {
            materialParts.add(
              '【课程速记：${n.title}】\n${_truncateText(n.markdown.trim(), 1500)}',
            );
          }
        }
        if (includeWrongQuizzes) {
          final wrongList = await state.db.getQuizQuestionsBySubject(
            targetSubj.id,
            chapter: chapterHint.isEmpty ? null : chapterHint,
            wrongOnly: true,
          );
          if (wrongList.isNotEmpty) {
            final buf = StringBuffer('【${targetSubj.name} 本地错题本】\n');
            for (final q in wrongList.take(10)) {
              buf.writeln('- [${q.chapter}] ${q.stem}');
              buf.writeln('  正确答案：${q.answer}');
              if (q.explanation.isNotEmpty) {
                buf.writeln('  解析：${q.explanation}');
              }
            }
            materialParts.add(buf.toString().trim());
          }
        }
      }
    }

    // 再附带本轮用户附件中的提取文本（单科未提供独立本地材料时作为补充）
    String? firstDocName;
    for (final att in state.attachments) {
      if (att.extractedText.trim().isNotEmpty) {
        firstDocName ??= att.name;
        materialParts.add('【附件：${att.name}】\n${att.extractedText.trim()}');
      }
    }

    final combinedSource = materialParts.join('\n\n').trim();
    if (combinedSource.length < 15) {
      return jsonEncode({
        'ok': false,
        'error': 'insufficient_material',
        'message': '缺少足够的单科学习材料（至少 15 字）以生成高质量题目，请提供 sourceText、课程速记或附件。',
      });
    }

    final generated = await AiQuizGenerator.generateFromMarkdown(
      gateway: state.gateway,
      subjectId: '__pending__',
      subjectName: subjectName,
      markdownSource:
          '【严格单科限定】仅围绕课程「$subjectName」出题。\n\n$combinedSource',
      count: count,
      chapterHint: chapterHint,
      cancelToken: state.cancelToken,
      allowedKinds: allowedKinds,
    );

    final snap = state.includeWorkspaceContext
        ? (loadedSnap ?? (await _loadWorkspaceData(state)).snapshot)
        : (state.contextSnapshot ??
            AiContextSnapshot(
              semesterId: defaultSetId,
              semesterName: '我的课表',
              semesterStart: defaultSemesterStart,
              timeSlots: defaultTimeSlots,
              subjects: const [],
              courses: const [],
              pendingTasks: const [],
              now: state.now,
            ));

    final merged = AiPlanBuilder.mergeQuizQuestionsIntoPlan(
      base: state.stagedPlan,
      subjectName: subjectName,
      questions: generated,
      context: snap,
      sourceFile: firstDocName,
      validateAgainstWorkspace: state.includeWorkspaceContext,
    );
    state.stagedPlan = merged;

    final chapters = <String>{
      for (final q in generated)
        if (q.chapter.trim().isNotEmpty) q.chapter.trim(),
    }.toList();

    return jsonEncode({
      'ok': true,
      'subjectName': subjectName,
      'generatedCount': generated.length,
      'chapters': chapters,
      'questionsOutline': [
        for (var i = 0; i < generated.length; i++)
          {
            'index': i + 1,
            'chapter': generated[i].chapter,
            'kind': generated[i].kind.value,
            'stemPreview': _truncateText(
              generated[i].stem.replaceAll(_whitespaceRx, ' ').trim(),
              80,
            ),
            'answer': generated[i].answer,
          },
      ],
    });
  }

  static bool _matchesSubjectName(String candidate, String query) {
    final c = candidate.trim();
    final q = query.trim();
    if (c.isEmpty || q.isEmpty) return false;
    if (c.toLowerCase() == q.toLowerCase()) return true;
    final cNorm = AiTargetResolver.normalizeName(c);
    final qNorm = AiTargetResolver.normalizeName(q);
    if (cNorm.isNotEmpty && cNorm == qNorm) return true;
    return AiTargetResolver.computeSubjectSimilarity(c, q) >= 0.72;
  }

  static String _truncateText(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    if (maxChars <= 3) return text.substring(0, maxChars);
    return '${text.substring(0, maxChars - 1)}…';
  }
}
