import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../models/course.dart';
import '../../models/time_slot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../pages/workspace/subject_space_view.dart';
import '../../pages/workspace/task_event_sheet.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../utils/constants.dart';
import '../app_toast.dart';

/// 流式生成中尚未闭合的 ` ```ui ` 块占位条（避免把半截 JSON 甩给用户）。
class AiRichBlockPendingPlaceholder extends StatelessWidget {
  const AiRichBlockPendingPlaceholder({super.key, this.label = '正在生成可视化卡片…'});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              label,
              style: AppTypography.uiStyle(
                fontSize: 12.5,
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 简课表 V3 原生 Generative UI 组件目录渲染器（参考 ChatGPT Intelligent UI 与 A2UI 声明式协议）：
///
/// 支持 ` ```ui ` / ` ```ui-chart ` / ` ```ui-tasks ` / ` ```ui-schedule ` 代码块，
/// 将 AI 输出的轻量 JSON 声明实时渲染为原生交互式 Flutter 组件：
/// - `task_list`：实时绑定 [WorkspaceProvider] 的 DDL / 考试卡片列表（复用 [TaskEventRowCard]，支持对话内直接勾选完成与点击编辑）；
/// - `schedule_list`：实时绑定 [ScheduleProvider] 的课程日程卡片列表（支持点击跳转课程空间）；
/// - `chart`：纯 Flutter 绘制的交互式柱状图 (`bar`)、折线图 (`line`)、环形图 (`donut`/`pie`)，支持悬停/点击查看精确数值；
/// - `stats`：关键指标 Bento 卡片网格；
/// - `progress`：分项进度条列表；
/// - `timeline`：复习/备考时间轴路线图。
class AiRichBlockView extends StatelessWidget {
  const AiRichBlockView({
    super.key,
    required this.rawJson,
    this.languageHint = 'ui',
    this.onOpenSubject,
  });

  final String rawJson;
  final String languageHint;
  final ValueChanged<String>? onOpenSubject;

  static const int _maxPayloadCacheEntries = 64;
  static final RegExp _trailingCommaRx = RegExp(r',\s*([}\]])');
  static final LinkedHashMap<String, Map<String, dynamic>?> _payloadCache =
      LinkedHashMap<String, Map<String, dynamic>?>();

  @visibleForTesting
  static int debugDecodeCount = 0;

  @visibleForTesting
  static void clearDecodeCacheForTest() {
    _payloadCache.clear();
    debugDecodeCount = 0;
  }

  static bool isRichBlockLanguage(String lang) {
    final normalized = lang.trim().toLowerCase();
    return normalized == 'ui' ||
        normalized == 'ui-json' ||
        normalized == 'a2ui' ||
        normalized == 'chart' ||
        normalized == 'ui-chart' ||
        normalized == 'ui-tasks' ||
        normalized == 'ui-schedule' ||
        normalized == 'ui-stats' ||
        normalized == 'ui-timeline' ||
        normalized == 'ui-progress';
  }

  Map<String, dynamic>? _decodePayload() {
    final trimmed = rawJson.trim();
    if (trimmed.isEmpty) return null;
    if (_payloadCache.containsKey(trimmed)) {
      final hit = _payloadCache.remove(trimmed);
      _payloadCache[trimmed] = hit;
      return hit;
    }

    debugDecodeCount++;
    Map<String, dynamic>? result;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        result = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {
      // 容错处理末尾多余逗号
      try {
        final cleaned = trimmed.replaceAll(_trailingCommaRx, r'$1');
        final decoded = jsonDecode(cleaned);
        if (decoded is Map) {
          result = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    if (_payloadCache.length >= _maxPayloadCacheEntries) {
      _payloadCache.remove(_payloadCache.keys.first);
    }
    _payloadCache[trimmed] = result;
    return result;
  }

  String _inferType(Map<String, dynamic> payload) {
    final rawType = (payload['type'] ?? '').toString().trim().toLowerCase();
    if (rawType.isNotEmpty) return rawType;
    final hint = languageHint.trim().toLowerCase();
    if (hint.contains('chart')) return 'chart';
    if (hint.contains('task')) return 'task_list';
    if (hint.contains('schedule')) return 'schedule_list';
    if (hint.contains('stat')) return 'stats';
    if (hint.contains('timeline')) return 'timeline';
    if (hint.contains('progress')) return 'progress';
    if (payload['chartType'] != null || payload['data'] is List) return 'chart';
    if (payload['taskIds'] is List) return 'task_list';
    return '';
  }

  @override
  Widget build(BuildContext context) {
    final payload = _decodePayload();
    if (payload == null) {
      return _MalformedBlockFallback(raw: rawJson);
    }

    final type = _inferType(payload);
    final Widget? child = switch (type) {
      'task_list' || 'tasks' || 'ddl_list' => _AiTaskListCard(payload: payload),
      'schedule_list' || 'schedule' || 'courses' => _AiScheduleListCard(
        payload: payload,
        onOpenSubject: onOpenSubject,
      ),
      'chart' || 'bar_chart' || 'line_chart' || 'pie_chart' || 'donut_chart' =>
        _AiInteractiveChartCard(
          payload: payload,
          fallbackChartType: switch (type) {
            'line_chart' => 'line',
            'pie_chart' || 'donut_chart' => 'donut',
            _ => 'bar',
          },
        ),
      'stats' || 'kpi' || 'metrics' => _AiStatsGridCard(payload: payload),
      'progress' || 'bars' => _AiProgressListCard(payload: payload),
      'timeline' || 'roadmap' => _AiTimelineCard(payload: payload),
      _ => null,
    };

    if (child == null) {
      return _MalformedBlockFallback(raw: rawJson);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: child,
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 1. 实时绑定 DDL / 考试卡片列表（与今日工作台图二 1:1 视觉统一，支持对话内直接勾选完成）
// ═══════════════════════════════════════════════════════════════════════════

class _AiTaskListCard extends StatelessWidget {
  const _AiTaskListCard({required this.payload});

  final Map<String, dynamic> payload;

  WorkspaceProvider? _tryWatchWorkspace(BuildContext context) {
    try {
      return context.watch<WorkspaceProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final ws = _tryWatchWorkspace(context);
    final title = (payload['title'] ?? '').toString().trim();

    final subjectMap = <String, Subject>{
      if (ws != null)
        for (final s in ws.subjects) s.subject.id: s.subject,
    };
    final subjectByName = <String, Subject>{
      if (ws != null)
        for (final s in ws.subjects) s.subject.name.trim(): s.subject,
    };

    final resolved = <_ResolvedTaskEntry>[];
    final seenLiveIds = <String>{};

    // 模式 A：显式 taskIds 绑定本地实时任务
    final rawIds = payload['taskIds'];
    if (rawIds is List && ws != null) {
      final liveById = {for (final t in ws.tasks) t.id: t};
      for (final rawId in rawIds) {
        final id = rawId?.toString().trim() ?? '';
        final live = liveById[id];
        if (live != null && seenLiveIds.add(live.id)) {
          final subj = subjectMap[live.subjectId];
          resolved.add(
            _ResolvedTaskEntry(
              event: live,
              isLive: true,
              subjectName: subj?.name,
              subjectColor: subj != null ? intToColor(subj.colorValue) : null,
            ),
          );
        }
      }
    }

    // 模式 B：显式 items 列表（优先按 id 或标题关联本地实时任务，未命中则按静态展示）
    final rawItems = payload['items'];
    if (rawItems is List && rawItems.isNotEmpty) {
      final liveById = {
        if (ws != null)
          for (final t in ws.tasks) t.id: t,
      };
      final liveByTitle = {
        if (ws != null)
          for (final t in ws.tasks) t.title.trim().toLowerCase(): t,
      };

      for (final item in rawItems) {
        if (item is! Map) continue;
        final id = (item['id'] ?? '').toString().trim();
        final itemTitle = (item['title'] ?? '').toString().trim();
        final live =
            (id.isNotEmpty ? liveById[id] : null) ??
            (itemTitle.isNotEmpty
                ? liveByTitle[itemTitle.toLowerCase()]
                : null);
        if (live != null) {
          if (!seenLiveIds.add(live.id)) continue;
          final subj = subjectMap[live.subjectId];
          resolved.add(
            _ResolvedTaskEntry(
              event: live,
              isLive: true,
              subjectName:
                  subj?.name ?? _optNonEmpty(item['subjectName']?.toString()),
              subjectColor: subj != null ? intToColor(subj.colorValue) : null,
            ),
          );
          continue;
        }
        if (itemTitle.isEmpty) continue;
        final parsedDue =
            _parseFlexibleDateTime((item['dueAt'] ?? '').toString()) ??
            DateTime.now().add(const Duration(days: 1));
        final kindStr = (item['kind'] ?? 'ddl').toString().trim().toLowerCase();
        final subjName = _optNonEmpty(item['subjectName']?.toString());
        final matchedSubj = subjName != null ? subjectByName[subjName] : null;
        final synthetic = TaskEvent(
          id: id.isNotEmpty ? id : 'preview_${itemTitle.hashCode}',
          semesterId: (ws != null && ws.semesterId.isNotEmpty)
              ? ws.semesterId
              : defaultSetId,
          subjectId: matchedSubj?.id,
          kind: kindStr == 'exam' ? TaskEventKind.exam : TaskEventKind.ddl,
          title: itemTitle,
          dueAt: parsedDue,
          location: (item['location'] ?? '').toString().trim(),
          note: (item['note'] ?? '').toString().trim(),
          isDone: item['isDone'] == true,
        );
        resolved.add(
          _ResolvedTaskEntry(
            event: synthetic,
            isLive: false,
            subjectName: matchedSubj?.name ?? subjName,
            subjectColor: matchedSubj != null
                ? intToColor(matchedSubj.colorValue)
                : null,
          ),
        );
      }
    }

    // 模式 C：按 scope / days 自动查询本地实时待办（零幻觉）
    if (resolved.isEmpty && ws != null) {
      final scope = (payload['scope'] ?? 'upcoming').toString().toLowerCase();
      // UI-06：对 LLM 输出的 days 限幅 1..3650，防止超大整数导致 Duration(days:) 抛 ArgumentError 崩掉会话
      final rawDays = _asNum(payload['days'])?.toInt();
      final days = (rawDays != null && rawDays > 0)
          ? rawDays.clamp(1, 3650)
          : null;
      final includeOverdue = payload['includeOverdue'] != false;
      final includeDone = payload['includeDone'] == true;
      final now = DateTime.now();
      final horizon = days != null
          ? now.add(Duration(days: days))
          : null;

      final filtered = ws.tasks.where((t) {
        if (!includeDone && t.isDone) return false;
        if (scope == 'overdue') {
          return !t.isDone && t.dueAt.isBefore(now);
        }
        if (scope == 'all') return true;
        // upcoming
        if (!includeOverdue && t.dueAt.isBefore(now)) return false;
        if (horizon != null && t.dueAt.isAfter(horizon)) return false;
        return true;
      }).toList()..sort((a, b) => a.dueAt.compareTo(b.dueAt));

      for (final live in filtered.take(15)) {
        final subj = subjectMap[live.subjectId];
        resolved.add(
          _ResolvedTaskEntry(
            event: live,
            isLive: true,
            subjectName: subj?.name,
            subjectColor: subj != null ? intToColor(subj.colorValue) : null,
          ),
        );
      }
    }

    if (resolved.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: wsColors.cardBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: wsColors.subtleBorder, width: 0.75),
        ),
        child: Row(
          children: [
            Icon(Icons.task_alt_rounded, size: 17, color: wsColors.done),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title.isNotEmpty ? '$title：暂无符合条件的待办事项' : '当前时间范围内暂无未完成 DDL 或考试',
                style: AppTypography.uiStyle(
                  fontSize: 13,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final pendingCount = resolved.where((e) => !e.event.isDone).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 2, right: 2),
            child: Row(
              children: [
                Icon(Icons.event_note_outlined, size: 15, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: AppTypography.uiStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  '$pendingCount 待办 / 共 ${resolved.length} 项',
                  style: AppTypography.uiStyle(
                    fontSize: 11.5,
                    color: pendingCount > 0
                        ? wsColors.urgent
                        : cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              ],
            ),
          ),
        ],
        for (int i = 0; i < resolved.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          TaskEventRowCard(
            event: resolved[i].event,
            subjectName: resolved[i].subjectName,
            subjectColor: resolved[i].subjectColor,
            compact: true,
            onToggleDone: () {
              if (resolved[i].isLive && ws != null) {
                ws.toggleTaskDone(resolved[i].event);
              } else {
                AppToast.show(context, '该条为预览项，如需管理请先写入工作台');
              }
            },
            onTap: () async {
              if (!resolved[i].isLive || ws == null) return;
              await TaskEventEditorSheet.show(
                context,
                semesterId: ws.semesterId.isNotEmpty
                    ? ws.semesterId
                    : resolved[i].event.semesterId,
                subjects: ws.subjects.map((s) => s.subject).toList(),
                existing: resolved[i].event,
                onSave: ws.saveTaskEvent,
              );
            },
            onDelete: () {
              if (resolved[i].isLive && ws != null) {
                deleteTaskEventWithUndo(context, ws, resolved[i].event);
              }
            },
          ),
        ],
      ],
    );
  }
}

class _ResolvedTaskEntry {
  const _ResolvedTaskEntry({
    required this.event,
    required this.isLive,
    this.subjectName,
    this.subjectColor,
  });

  final TaskEvent event;
  final bool isLive;
  final String? subjectName;
  final Color? subjectColor;
}

// ═══════════════════════════════════════════════════════════════════════════
// 2. 实时课程日程卡片列表（schedule_list）
// ═══════════════════════════════════════════════════════════════════════════

class _AiScheduleListCard extends StatelessWidget {
  const _AiScheduleListCard({
    required this.payload,
    this.onOpenSubject,
  });

  final Map<String, dynamic> payload;
  final ValueChanged<String>? onOpenSubject;

  ScheduleProvider? _tryWatchSchedule(BuildContext context) {
    try {
      return context.watch<ScheduleProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final schedule = _tryWatchSchedule(context);
    final title = (payload['title'] ?? '').toString().trim();

    final items = <_ScheduleDisplayItem>[];
    final rawItems = payload['items'];
    if (rawItems is List && rawItems.isNotEmpty) {
      for (final raw in rawItems) {
        if (raw is! Map) continue;
        final name = (raw['name'] ?? raw['subjectName'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        final day = _asNum(raw['day'])?.toInt();
        final sp = _asNum(raw['startPeriod'])?.toInt();
        final ep = _asNum(raw['endPeriod'])?.toInt();
        final timeRange = (raw['time'] ?? '').toString().trim();
        final startTime = (raw['startTime'] ?? '').toString().trim();
        final endTime = (raw['endTime'] ?? '').toString().trim();
        final timeLabel = timeRange.isNotEmpty
            ? timeRange
            : (startTime.isNotEmpty && endTime.isNotEmpty
                  ? '$startTime–$endTime'
                  : (sp != null
                        ? '第$sp${ep != null && ep > sp ? '–$ep' : ''}节'
                        : ''));
        final periodLabel = sp != null
            ? '第$sp${ep != null && ep > sp ? '–$ep' : ''}节'
            : '';
        final dayLabel = day != null && day >= 1 && day <= 7
            ? '周${weekdayShortNames[day - 1]}'
            : '';

        String? matchedSubjectId;
        Color? matchedColor;
        if (schedule != null) {
          for (final c in schedule.courses) {
            if (c.name == name) {
              matchedSubjectId = c.subjectId;
              matchedColor = intToColor(c.colorValue);
              break;
            }
          }
        }

        items.add(
          _ScheduleDisplayItem(
            name: name,
            dayLabel: dayLabel,
            timeLabel: timeLabel,
            periodLabel: periodLabel,
            room: (raw['room'] ?? '').toString().trim(),
            teacher: (raw['teacher'] ?? '').toString().trim(),
            weeks: (raw['weeks'] ?? '').toString().trim(),
            accent:
                matchedColor ??
                intToColor(presetColors[items.length % presetColors.length]),
            subjectId: matchedSubjectId,
          ),
        );
      }
    } else if (schedule != null) {
      final scope = (payload['scope'] ?? 'today').toString().toLowerCase();
      final explicitWeek = _asNum(payload['week'])?.toInt();
      final explicitDay = _asNum(payload['day'])?.toInt();
      final now = DateTime.now();
      final targetDate = scope == 'tomorrow'
          ? now.add(const Duration(days: 1))
          : now;
      final baseWeek =
          calculateTeachingWeekOrNull(schedule.semesterStart, targetDate) ??
          schedule.viewedWeek;
      final week = explicitWeek != null && explicitWeek >= 1 && explicitWeek <= 25
          ? explicitWeek
          : (scope == 'next_week'
                ? (baseWeek + 1).clamp(1, 25)
                : baseWeek);
      final isWholeWeek =
          scope == 'week' ||
          scope == 'next_week' ||
          (explicitWeek != null && explicitDay == null);

      final List<Course> matchedCourses;
      if (isWholeWeek) {
        matchedCourses = schedule.courses
            .where((c) => c.isActiveInWeek(week))
            .toList()
          ..sort((a, b) {
            final d = a.day.compareTo(b.day);
            return d != 0 ? d : a.startPeriod.compareTo(b.startPeriod);
          });
      } else {
        final targetDay = (explicitDay != null && explicitDay >= 1 && explicitDay <= 7)
            ? explicitDay
            : targetDate.weekday;
        matchedCourses = schedule.getCoursesForDay(week, targetDay);
      }

      for (final c in matchedCourses.take(isWholeWeek ? 24 : 12)) {
        final timeRange = _formatCourseClock(c, schedule.timeSlots);
        items.add(
          _ScheduleDisplayItem(
            name: c.name,
            dayLabel: isWholeWeek
                ? '周${weekdayShortNames[(c.day - 1).clamp(0, 6)]}'
                : '',
            timeLabel: timeRange,
            periodLabel: '第${c.startPeriod}–${c.endPeriod}节',
            room: c.room,
            teacher: c.teacher,
            weeks: c.formattedWeeks,
            accent: intToColor(c.colorValue),
            subjectId: c.subjectId,
          ),
        );
      }
    }

    if (items.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: wsColors.cardBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: wsColors.subtleBorder, width: 0.75),
        ),
        child: Text(
          title.isNotEmpty ? '$title：暂无排课' : '所选时间段暂无排课安排',
          style: AppTypography.uiStyle(
            fontSize: 13,
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 2),
            child: Row(
              children: [
                Icon(Icons.schedule_rounded, size: 15, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: AppTypography.uiStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  '${items.length} 节课',
                  style: AppTypography.uiStyle(
                    fontSize: 11.5,
                    color: cs.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              ],
            ),
          ),
        for (int i = 0; i < items.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          _buildCourseTile(context, items[i], cs, wsColors),
        ],
      ],
    );
  }

  Widget _buildCourseTile(
    BuildContext context,
    _ScheduleDisplayItem item,
    ColorScheme cs,
    WorkspaceColors wsColors,
  ) {
    final canOpen = item.subjectId != null && onOpenSubject != null;
    final metaParts = <String>[
      if (item.dayLabel.isNotEmpty) item.dayLabel,
      if (item.timeLabel.isNotEmpty) item.timeLabel,
      if (item.periodLabel.isNotEmpty && item.periodLabel != item.timeLabel)
        item.periodLabel,
      if (item.room.isNotEmpty) '@${item.room}',
      if (item.teacher.isNotEmpty) item.teacher,
    ];

    return Material(
      color: wsColors.cardBg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: canOpen ? () => onOpenSubject!(item.subjectId!) : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: wsColors.subtleBorder, width: 0.75),
          ),
          child: Row(
            children: [
              Container(
                width: 3.5,
                height: 36,
                decoration: BoxDecoration(
                  color: item.accent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      style: AppTypography.uiStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (metaParts.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        metaParts.join(' · '),
                        style: AppTypography.uiStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                          fontFeatures: tabularFigureFeatures,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              if (canOpen)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatCourseClock(Course c, List<TimeSlot> slots) {
    TimeSlot? s;
    TimeSlot? e;
    for (final slot in slots) {
      if (slot.period == c.startPeriod) s = slot;
      if (slot.period == c.endPeriod) e = slot;
    }
    if (s != null && e != null) {
      return '${s.startTime}–${e.endTime}';
    }
    return '第${c.startPeriod}–${c.endPeriod}节';
  }
}

class _ScheduleDisplayItem {
  const _ScheduleDisplayItem({
    required this.name,
    required this.dayLabel,
    required this.timeLabel,
    required this.periodLabel,
    required this.room,
    required this.teacher,
    required this.weeks,
    required this.accent,
    this.subjectId,
  });

  final String name;
  final String dayLabel;
  final String timeLabel;
  final String periodLabel;
  final String room;
  final String teacher;
  final String weeks;
  final Color accent;
  final String? subjectId;
}

// ═══════════════════════════════════════════════════════════════════════════
// 3. 实时交互式图表（柱状图 bar / 折线图 line / 环形占比图 donut）
// ═══════════════════════════════════════════════════════════════════════════

class _ChartDatum {
  const _ChartDatum({
    required this.label,
    required this.value,
    required this.color,
    this.note = '',
  });

  final String label;
  final double value;
  final Color color;
  final String note;
}

class _AiInteractiveChartCard extends StatefulWidget {
  const _AiInteractiveChartCard({
    required this.payload,
    this.fallbackChartType = 'bar',
  });

  final Map<String, dynamic> payload;
  final String fallbackChartType;

  @override
  State<_AiInteractiveChartCard> createState() =>
      _AiInteractiveChartCardState();
}

class _AiInteractiveChartCardState extends State<_AiInteractiveChartCard> {
  int? _activeIndex;

  static const List<Color> _chartPalette = [
    Color(0xFFC6613F), // 暖陶土
    Color(0xFF4F7CAC), // 湖蓝
    Color(0xFF5B8C6E), // 鼠尾草绿
    Color(0xFFD18A2E), // 琥珀黄
    Color(0xFF8A6EA8), // 灰紫
    Color(0xFFC45B6E), // 玫瑰红
    Color(0xFF3E8E8E), // 青松
    Color(0xFF7B766B), // 暖灰
  ];

  List<_ChartDatum> _parseData({
    required Color background,
    required bool isDark,
  }) {
    final rawList = widget.payload['data'] ?? widget.payload['items'];
    if (rawList is! List) return const [];
    final out = <_ChartDatum>[];
    for (int i = 0; i < rawList.length; i++) {
      final item = rawList[i];
      if (item is! Map) continue;
      final label = (item['label'] ?? item['name'] ?? '').toString().trim();
      final val = _asNum(item['value'] ?? item['count'] ?? item['y'])?.toDouble();
      if (label.isEmpty || val == null || val.isNaN || val.isInfinite) continue;
      final rawColor =
          _parseHexColor(item['color']?.toString()) ??
          _chartPalette[out.length % _chartPalette.length];
      // UI-12：确保图表强调色与文字在当前亮/暗色卡片背景上满足 WCAG AA 4.5:1 对比度
      final color = ensureAccessibleAccent(
        rawColor,
        background,
        isDark: isDark,
      );
      out.add(
        _ChartDatum(
          label: label,
          value: val,
          color: color,
          note: (item['note'] ?? '').toString().trim(),
        ),
      );
    }
    return out;
  }

  String _formatNumber(double v) {
    if ((v - v.roundToDouble()).abs() < 0.001) {
      return v.round().toString();
    }
    return v.toStringAsFixed(1);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final data = _parseData(background: ws.cardBg, isDark: isDark);
    if (data.isEmpty) {
      return const SizedBox.shrink();
    }

    final title = (widget.payload['title'] ?? '').toString().trim();
    final subtitle = (widget.payload['subtitle'] ?? '').toString().trim();
    final unit = (widget.payload['unit'] ?? '').toString().trim();
    final chartType = (widget.payload['chartType'] ?? widget.fallbackChartType)
        .toString()
        .trim()
        .toLowerCase();

    final total = data.fold<double>(0, (s, d) => s + math.max(0, d.value));
    final activeIdx =
        (_activeIndex != null &&
            _activeIndex! >= 0 &&
            _activeIndex! < data.length)
        ? _activeIndex
        : null;
    final activeItem = activeIdx != null ? data[activeIdx] : null;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ws.subtleBorder, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty || activeItem != null)
            Wrap(
              spacing: 8,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (title.isNotEmpty)
                  Text(
                    title,
                    style: AppTypography.uiStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                if (activeItem != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: activeItem.color.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${activeItem.label}：${_formatNumber(activeItem.value)}$unit'
                      '${total > 0 ? ' (${(activeItem.value / total * 100).toStringAsFixed(0)}%)' : ''}',
                      style: AppTypography.uiStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: activeItem.color,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ),
              ],
            ),
          if (subtitle.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              subtitle,
              style: AppTypography.uiStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
          if (chartType == 'pie' || chartType == 'donut')
            _buildDonutChart(context, data, total, unit, activeIdx)
          else if (chartType == 'line')
            _buildLineChart(context, data, unit, activeIdx)
          else
            _buildBarChart(context, data, total, unit, activeIdx),
        ],
      ),
    );
  }

  Widget _buildBarChart(
    BuildContext context,
    List<_ChartDatum> data,
    double total,
    String unit,
    int? activeIdx,
  ) {
    final cs = Theme.of(context).colorScheme;
    final maxVal = data.fold<double>(0, (m, d) => math.max(m, d.value));
    final safeMax = maxVal <= 0 ? 1.0 : maxVal;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (int i = 0; i < data.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          MouseRegion(
            onEnter: (_) => setState(() => _activeIndex = i),
            onExit: (_) => setState(() {
              if (_activeIndex == i) _activeIndex = null;
            }),
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() {
                _activeIndex = _activeIndex == i ? null : i;
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: data[i].color,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            data[i].label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.uiStyle(
                              fontSize: 12.5,
                              fontWeight: activeIdx == i
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '${_formatNumber(data[i].value)}$unit',
                          style: AppTypography.uiStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: activeIdx == i
                                ? data[i].color
                                : cs.onSurface,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(5),
                      child: SizedBox(
                        height: activeIdx == i ? 11 : 9,
                        child: LayoutBuilder(
                          builder: (context, c) {
                            final frac = (data[i].value / safeMax).clamp(
                              0.0,
                              1.0,
                            );
                            return Stack(
                              children: [
                                Container(
                                  width: c.maxWidth,
                                  color: cs.onSurface.withValues(alpha: 0.06),
                                ),
                                AnimatedContainer(
                                  duration: AppMotion.duration(
                                    context,
                                    const Duration(milliseconds: 220),
                                  ),
                                  width: math.max(
                                    data[i].value > 0 ? 4.0 : 0.0,
                                    c.maxWidth * frac,
                                  ),
                                  decoration: BoxDecoration(
                                    color: activeIdx == null || activeIdx == i
                                        ? data[i].color
                                        : data[i].color.withValues(alpha: 0.45),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildLineChart(
    BuildContext context,
    List<_ChartDatum> data,
    String unit,
    int? activeIdx,
  ) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final lineColor = data.first.color;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 150,
          child: LayoutBuilder(
            builder: (context, constraints) {
              return GestureDetector(
                onTapUp: (details) {
                  if (data.length <= 1) {
                    setState(() => _activeIndex = 0);
                    return;
                  }
                  const leftPad = 12.0;
                  const rightPad = 12.0;
                  final usableW = math.max(
                    1.0,
                    constraints.maxWidth - leftPad - rightPad,
                  );
                  final rel =
                      ((details.localPosition.dx - leftPad) / usableW).clamp(
                        0.0,
                        1.0,
                      );
                  final idx = (rel * (data.length - 1)).round().clamp(
                    0,
                    data.length - 1,
                  );
                  setState(() => _activeIndex = idx);
                },
                child: CustomPaint(
                  size: Size(constraints.maxWidth, 150),
                  painter: _LineChartPainter(
                    data: data,
                    lineColor: lineColor,
                    gridColor: ws.subtleBorder,
                    activeIndex: activeIdx,
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (int i = 0; i < data.length; i++)
              InkWell(
                borderRadius: BorderRadius.circular(5),
                onTap: () => setState(() {
                  _activeIndex = _activeIndex == i ? null : i;
                }),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: activeIdx == i
                        ? lineColor.withValues(alpha: 0.14)
                        : cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    '${data[i].label}: ${_formatNumber(data[i].value)}$unit',
                    style: AppTypography.uiStyle(
                      fontSize: 11,
                      fontWeight: activeIdx == i
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: activeIdx == i ? lineColor : cs.onSurfaceVariant,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildDonutChart(
    BuildContext context,
    List<_ChartDatum> data,
    double total,
    String unit,
    int? activeIdx,
  ) {
    final cs = Theme.of(context).colorScheme;
    final centerPrimary = activeIdx != null
        ? '${_formatNumber(data[activeIdx].value)}$unit'
        : '${_formatNumber(total)}$unit';
    final centerSub = activeIdx != null ? data[activeIdx].label : '合计';

    final donut = SizedBox(
      width: 132,
      height: 132,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: const Size(132, 132),
            painter: _DonutChartPainter(
              data: data,
              total: total <= 0 ? 1 : total,
              activeIndex: activeIdx,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  centerPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.uiStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
                Text(
                  centerSub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.uiStyle(
                    fontSize: 11,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    final legend = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (int i = 0; i < data.length; i++)
          MouseRegion(
            onEnter: (_) => setState(() => _activeIndex = i),
            onExit: (_) => setState(() {
              if (_activeIndex == i) _activeIndex = null;
            }),
            child: InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: () => setState(() {
                _activeIndex = _activeIndex == i ? null : i;
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: data[i].color,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        data[i].label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.uiStyle(
                          fontSize: 12.5,
                          fontWeight: activeIdx == i
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_formatNumber(data[i].value)}$unit'
                      '${total > 0 ? ' · ${(data[i].value / total * 100).toStringAsFixed(0)}%' : ''}',
                      style: AppTypography.uiStyle(
                        fontSize: 11.5,
                        color: activeIdx == i
                            ? data[i].color
                            : cs.onSurfaceVariant,
                        fontWeight: activeIdx == i
                            ? FontWeight.w700
                            : FontWeight.w500,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 340) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              donut,
              const SizedBox(height: 12),
              Align(alignment: Alignment.centerLeft, child: legend),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            donut,
            const SizedBox(width: 18),
            Expanded(child: legend),
          ],
        );
      },
    );
  }
}

class _LineChartPainter extends CustomPainter {
  const _LineChartPainter({
    required this.data,
    required this.lineColor,
    required this.gridColor,
    this.activeIndex,
  });

  final List<_ChartDatum> data;
  final Color lineColor;
  final Color gridColor;
  final int? activeIndex;

  @override
  void paint(Canvas canvas, Size size) {
    const padX = 12.0;
    const padTop = 14.0;
    const padBottom = 14.0;
    final usableW = math.max(1.0, size.width - padX * 2);
    final usableH = math.max(1.0, size.height - padTop - padBottom);

    // 水平参考线
    final gridPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.7)
      ..strokeWidth = 0.75;
    for (int g = 0; g <= 3; g++) {
      final y = padTop + usableH * (g / 3);
      canvas.drawLine(Offset(padX, y), Offset(size.width - padX, y), gridPaint);
    }

    final minV = data.map((d) => d.value).reduce(math.min);
    final maxV = data.map((d) => d.value).reduce(math.max);
    final low = math.min(0.0, minV);
    final span = math.max(1e-6, maxV - low);

    final pts = <Offset>[];
    for (int i = 0; i < data.length; i++) {
      final x = data.length == 1
          ? padX + usableW / 2
          : padX + usableW * (i / (data.length - 1));
      final normY = (data[i].value - low) / span;
      final y = padTop + usableH * (1.0 - normY);
      pts.add(Offset(x, y));
    }

    if (pts.length >= 2) {
      final areaPath = Path()..moveTo(pts.first.dx, padTop + usableH);
      for (final p in pts) {
        areaPath.lineTo(p.dx, p.dy);
      }
      areaPath
        ..lineTo(pts.last.dx, padTop + usableH)
        ..close();

      final areaPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            lineColor.withValues(alpha: 0.22),
            lineColor.withValues(alpha: 0.02),
          ],
        ).createShader(Rect.fromLTWH(0, padTop, size.width, usableH));
      canvas.drawPath(areaPath, areaPaint);

      final linePath = Path()..moveTo(pts.first.dx, pts.first.dy);
      for (int i = 1; i < pts.length; i++) {
        linePath.lineTo(pts[i].dx, pts[i].dy);
      }
      final linePaint = Paint()
        ..color = lineColor
        ..strokeWidth = 2.2
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawPath(linePath, linePaint);
    }

    for (int i = 0; i < pts.length; i++) {
      final isActive = activeIndex == i;
      canvas.drawCircle(
        pts[i],
        isActive ? 5.2 : 3.4,
        Paint()..color = lineColor,
      );
      canvas.drawCircle(
        pts[i],
        isActive ? 2.4 : 1.5,
        Paint()..color = Colors.white,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LineChartPainter oldDelegate) =>
      oldDelegate.data != data ||
      oldDelegate.activeIndex != activeIndex ||
      oldDelegate.lineColor != lineColor;
}

class _DonutChartPainter extends CustomPainter {
  const _DonutChartPainter({
    required this.data,
    required this.total,
    this.activeIndex,
  });

  final List<_ChartDatum> data;
  final double total;
  final int? activeIndex;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = math.min(size.width, size.height) / 2 - 12;
    var startAngle = -math.pi / 2;

    for (int i = 0; i < data.length; i++) {
      final val = math.max(0.0, data[i].value);
      final sweep = (val / total) * math.pi * 2;
      if (sweep <= 0) continue;
      final isActive = activeIndex == i;
      final paint = Paint()
        ..color = activeIndex == null || isActive
            ? data[i].color
            : data[i].color.withValues(alpha: 0.42)
        ..style = PaintingStyle.stroke
        ..strokeWidth = isActive ? 20 : 16
        ..strokeCap = StrokeCap.butt;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: baseRadius),
        startAngle,
        math.max(0.02, sweep - 0.025),
        false,
        paint,
      );
      startAngle += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _DonutChartPainter oldDelegate) =>
      oldDelegate.data != data || oldDelegate.activeIndex != activeIndex;
}

// ═══════════════════════════════════════════════════════════════════════════
// 4. 关键指标 Bento 卡片（stats）
// ═══════════════════════════════════════════════════════════════════════════

class _AiStatsGridCard extends StatelessWidget {
  const _AiStatsGridCard({required this.payload});

  final Map<String, dynamic> payload;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final rawItems = payload['items'] ?? payload['data'];
    if (rawItems is! List || rawItems.isEmpty) return const SizedBox.shrink();
    final title = (payload['title'] ?? '').toString().trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 2),
            child: Text(
              title,
              style: AppTypography.uiStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        LayoutBuilder(
          builder: (context, constraints) {
            final itemWidth = constraints.maxWidth < 340
                ? (constraints.maxWidth - 8) / 2
                : math.max(120.0, (constraints.maxWidth - 24) / 3);
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final raw in rawItems)
                  if (raw is Map)
                    Builder(
                      builder: (context) {
                        final label = (raw['label'] ?? '').toString().trim();
                        final value = (raw['value'] ?? '').toString().trim();
                        final hint = (raw['hint'] ?? '').toString().trim();
                        final tone = (raw['tone'] ?? '').toString().toLowerCase();
                        final accent = _resolveToneColor(tone, cs, ws);
                        return ConstrainedBox(
                          constraints: BoxConstraints(
                            minWidth: math.min(itemWidth, constraints.maxWidth),
                            maxWidth: constraints.maxWidth,
                          ),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: ws.cardBg,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: ws.subtleBorder,
                                width: 0.75,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.uiStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  value,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.uiStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w700,
                                    color: accent,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                                if (hint.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    hint,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppTypography.uiStyle(
                                      fontSize: 11,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
              ],
            );
          },
        ),
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 5. 分项进度条（progress）
// ═══════════════════════════════════════════════════════════════════════════

class _AiProgressListCard extends StatelessWidget {
  const _AiProgressListCard({required this.payload});

  final Map<String, dynamic> payload;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final rawItems = payload['items'] ?? payload['data'];
    if (rawItems is! List || rawItems.isEmpty) return const SizedBox.shrink();
    final title = (payload['title'] ?? '').toString().trim();

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            Text(
              title,
              style: AppTypography.uiStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 10),
          ],
          for (int i = 0; i < rawItems.length; i++)
            if (rawItems[i] is Map) ...[
              if (i > 0) const SizedBox(height: 10),
              Builder(
                builder: (context) {
                  final raw = rawItems[i] as Map;
                  final label = (raw['label'] ?? '').toString().trim();
                  final val = _asNum(raw['value'])?.toDouble() ?? 0;
                  final maxVal = _asNum(raw['max'])?.toDouble() ?? 100;
                  final frac = maxVal > 0 ? (val / maxVal).clamp(0.0, 1.0) : 0.0;
                  final hint = (raw['hint'] ?? '').toString().trim();
                  final accent = _resolveToneColor(
                    (raw['tone'] ?? '').toString().toLowerCase(),
                    cs,
                    ws,
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.uiStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: cs.onSurface,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            hint.isNotEmpty
                                ? hint
                                : '${(frac * 100).round()}%',
                            style: AppTypography.uiStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: accent,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(5),
                        child: LinearProgressIndicator(
                          value: frac,
                          minHeight: 7,
                          color: accent,
                          backgroundColor: accent.withValues(alpha: 0.14),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 6. 时间轴 / 复习路线图（timeline）
// ═══════════════════════════════════════════════════════════════════════════

class _AiTimelineCard extends StatelessWidget {
  const _AiTimelineCard({required this.payload});

  final Map<String, dynamic> payload;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final rawItems = payload['items'] ?? payload['steps'];
    if (rawItems is! List || rawItems.isEmpty) return const SizedBox.shrink();
    final title = (payload['title'] ?? '').toString().trim();

    final items = rawItems.whereType<Map>().toList();
    if (items.isEmpty) return const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ws.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            Text(
              title,
              style: AppTypography.uiStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 10),
          ],
          for (int i = 0; i < items.length; i++)
            Builder(
              builder: (context) {
                final item = items[i];
                final time = (item['time'] ?? item['date'] ?? '').toString().trim();
                final itemTitle = (item['title'] ?? '').toString().trim();
                final detail = (item['detail'] ?? item['note'] ?? '').toString().trim();
                final tag = (item['tag'] ?? '').toString().trim();
                final accent = _resolveToneColor(
                  (item['tone'] ?? '').toString().toLowerCase(),
                  cs,
                  ws,
                );
                final isLast = i == items.length - 1;
                return IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: 18,
                        child: Column(
                          children: [
                            Container(
                              width: 9,
                              height: 9,
                              margin: const EdgeInsets.only(top: 5),
                              decoration: BoxDecoration(
                                color: accent,
                                shape: BoxShape.circle,
                              ),
                            ),
                            if (!isLast)
                              Expanded(
                                child: Container(
                                  width: 1.5,
                                  margin: const EdgeInsets.symmetric(vertical: 3),
                                  color: ws.subtleBorder,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(bottom: isLast ? 0 : 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (time.isNotEmpty)
                                    Text(
                                      time,
                                      style: AppTypography.uiStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: accent,
                                        fontFeatures: tabularFigureFeatures,
                                      ),
                                    ),
                                  if (tag.isNotEmpty)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: accent.withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        tag,
                                        style: AppTypography.uiStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: accent,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              if (itemTitle.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  itemTitle,
                                  style: AppTypography.uiStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface,
                                  ),
                                ),
                              ],
                              if (detail.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  detail,
                                  style: AppTypography.uiStyle(
                                    fontSize: 12,
                                    height: 1.45,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _MalformedBlockFallback extends StatefulWidget {
  const _MalformedBlockFallback({required this.raw});

  final String raw;

  @override
  State<_MalformedBlockFallback> createState() =>
      _MalformedBlockFallbackState();
}

class _MalformedBlockFallbackState extends State<_MalformedBlockFallback> {
  bool _showRaw = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 15,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '此可视化卡片格式不完整，暂无法渲染',
                  style: AppTypography.uiStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _showRaw = !_showRaw),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 26),
                ),
                child: Text(
                  _showRaw ? '收起原始数据' : '查看原始数据',
                  style: AppTypography.uiStyle(fontSize: 11.5),
                ),
              ),
            ],
          ),
          ClipRect(
            child: Align(
              alignment: Alignment.topLeft,
              heightFactor: _showRaw ? 1.0 : 0.0,
              child: IgnorePointer(
                ignoring: !_showRaw,
                child: ExcludeSemantics(
                  excluding: !_showRaw,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: SelectableText(
                      widget.raw.trim(),
                      style: AppTypography.monoStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── 工具函数 ─────────────────────────────────────────────────────────────

final RegExp _shortMonthDayRx = RegExp(
  r'^(\d{1,2})-(\d{1,2})(?:T(\d{1,2}):(\d{2}))?',
);

num? _asNum(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v.trim());
  return null;
}

String? _optNonEmpty(String? v) {
  final t = v?.trim() ?? '';
  return t.isEmpty ? null : t;
}

Color _resolveToneColor(String tone, ColorScheme cs, WorkspaceColors ws) {
  return switch (tone) {
    'urgent' || 'danger' || 'error' || 'red' => ws.urgent,
    'exam' || 'warning' || 'amber' || 'orange' => ws.exam,
    'done' || 'success' || 'green' => ws.done,
    _ => cs.primary,
  };
}

Color? _parseHexColor(String? raw) {
  if (raw == null) return null;
  final s = raw.trim().replaceFirst('#', '');
  if (s.length == 6) {
    final val = int.tryParse('FF$s', radix: 16);
    return val != null ? Color(val) : null;
  }
  if (s.length == 8) {
    final val = int.tryParse(s, radix: 16);
    return val != null ? Color(val) : null;
  }
  return null;
}

DateTime? _parseFlexibleDateTime(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return null;
  final normalized = t.replaceAll('/', '-').replaceAll(' ', 'T');
  final direct = DateTime.tryParse(normalized);
  if (direct != null) return direct;
  // 兼容 "12-09 09:00" 或 "12/09 09:00"（补当前年份）
  final mdMatch = _shortMonthDayRx.firstMatch(normalized);
  if (mdMatch != null) {
    final now = DateTime.now();
    return DateTime(
      now.year,
      int.parse(mdMatch.group(1)!),
      int.parse(mdMatch.group(2)!),
      int.tryParse(mdMatch.group(3) ?? '') ?? 23,
      int.tryParse(mdMatch.group(4) ?? '') ?? 59,
    );
  }
  try {
    return DateFormat('yyyy-MM-dd HH:mm').parse(t);
  } catch (_) {
    return null;
  }
}
