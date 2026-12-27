import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../models/workspace/workspace_models.dart';
import '../pages/course_edit_page.dart';
import '../pages/desktop/desktop_settings_view.dart';
import '../pages/workspace/account_auth_dialog.dart';
import '../pages/workspace/note_editor_page.dart';
import '../pages/workspace/quiz_session_page.dart';
import '../pages/workspace/task_event_sheet.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/ics_export_service.dart';
import '../services/ics_import_helper.dart';
import '../services/ocr_import_helper.dart';
import '../services/tabular_schedule_import_helper.dart';
import '../services/wakeup_bin_import_helper.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import '../utils/provider_extensions.dart';
import 'app_toast.dart';
import 'motion_widgets.dart';

class _PaletteAction {
  const _PaletteAction({
    required this.group,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.onRun,
    this.accentColor,
    this.shortcutHint,
    this.keywords = '',
  });

  final String group;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color? accentColor;
  final String? shortcutHint;
  final String keywords;
  final VoidCallback onRun;

  bool matches(String query) {
    if (query.isEmpty) return true;
    final q = query.toLowerCase();
    return title.toLowerCase().contains(q) ||
        subtitle.toLowerCase().contains(q) ||
        group.toLowerCase().contains(q) ||
        keywords.toLowerCase().contains(q);
  }
}

/// Windows 桌面全局 `Ctrl+K` 命令面板（Linear / Claude Desktop 风格）：
/// 瞬时检索所有课程空间、待办 DDL/考试与常用高频动作，全程支持键盘 ↑/↓/Enter/Esc 操作。
class DesktopCommandPalette extends StatefulWidget {
  const DesktopCommandPalette({
    super.key,
    required this.onSelectTab,
    required this.onSelectSubject,
    required this.onOpenSettingsTab,
    this.onOpenAiAssistant,
  });

  final ValueChanged<int> onSelectTab;
  final ValueChanged<String> onSelectSubject;
  final ValueChanged<DesktopSettingsTab> onOpenSettingsTab;
  final ValueChanged<String>? onOpenAiAssistant;

  static Future<void> show(
    BuildContext context, {
    required ValueChanged<int> onSelectTab,
    required ValueChanged<String> onSelectSubject,
    required ValueChanged<DesktopSettingsTab> onOpenSettingsTab,
    ValueChanged<String>? onOpenAiAssistant,
  }) {
    return showExpressiveDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.30),
      alignment: const Alignment(0, -0.32),
      builder: (dialogCtx) {
        final size = MediaQuery.sizeOf(dialogCtx);
        final narrow = size.width < 600;
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: narrow ? 12 : 24,
            vertical: narrow ? 16 : 0,
          ),
          child: Material(
            color: Colors.transparent,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 560,
                maxHeight: narrow ? size.height * 0.72 : 480,
              ),
              child: DesktopCommandPalette(
                onSelectTab: onSelectTab,
                onSelectSubject: onSelectSubject,
                onOpenSettingsTab: onOpenSettingsTab,
                onOpenAiAssistant: onOpenAiAssistant,
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  State<DesktopCommandPalette> createState() => _DesktopCommandPaletteState();
}

class _DesktopCommandPaletteState extends State<DesktopCommandPalette> {
  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _listCtrl = ScrollController();
  int _activeIndex = 0;
  bool _executed = false;
  String? _cachedQuery;
  List<_PaletteAction> _cachedFiltered = const [];

  void _runAction(_PaletteAction action) {
    if (_executed) return;
    _executed = true;
    action.onRun();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cachedQuery = null;
  }

  List<_PaletteAction> _getFilteredActions(
    BuildContext context,
    String query,
    ColorScheme cs,
  ) {
    if (_cachedQuery == query) {
      return _cachedFiltered;
    }
    final all = _buildAllActions(context, query: query);
    final filtered = all.where((a) => a.matches(query)).toList();
    if (query.isNotEmpty && widget.onOpenAiAssistant != null) {
      final nav = Navigator.of(context);
      filtered.add(
        _PaletteAction(
          group: 'AI 助手',
          title: '向 AI 助手提问或编排「$query」',
          subtitle: '支持课程问答、调课、DDL、考试、大纲速记与错题复盘',
          icon: Icons.auto_awesome,
          accentColor: cs.primary,
          shortcutHint: 'Enter',
          onRun: () {
            nav.pop();
            widget.onOpenAiAssistant!(query);
          },
        ),
      );
    }
    _cachedQuery = query;
    _cachedFiltered = filtered;
    return filtered;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    _inputFocus.dispose();
    _listCtrl.dispose();
    super.dispose();
  }

  List<_PaletteAction> _buildAllActions(
    BuildContext context, {
    required String query,
  }) {
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    final settings = context.read<SettingsProvider>();
    final cloud = context.tryRead<CloudSyncProvider>();

    final nav = Navigator.of(context);
    final rootContext = nav.context;
    final actions = <_PaletteAction>[];

    // 1. 常用快捷动作
    actions.addAll([
      if (widget.onOpenAiAssistant != null)
        _PaletteAction(
          group: '快捷操作',
          title: 'AI 助手（对话 / 文档 / 调课 / 出题）',
          subtitle: '进入 AI 对话工作台，拖入课程大纲、PPT、课表截图或直接提问',
          icon: Icons.auto_awesome_outlined,
          shortcutHint: 'Ctrl+J',
          keywords: 'ai assistant syllabus pdf ppt docx quiz ddl chat 助手 大纲 出题 调课',
          onRun: () {
            nav.pop();
            widget.onOpenAiAssistant!('');
          },
        ),
      _PaletteAction(
        group: '快捷操作',
        title: '新建课程排课',
        subtitle: '向当前学期添加一门课程或排课节次',
        icon: Icons.add_box_outlined,
        shortcutHint: 'Ctrl+N',
        keywords: 'new course add xinjian kecheng',
        onRun: () {
          nav.pop();
          CourseEditBottomSheet.show(rootContext);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '记一条 DDL / 考试倒计时',
        subtitle: '快速记录作业截止时间或考试考场',
        icon: Icons.add_task_outlined,
        keywords: 'ddl exam task zuoye kaoshi',
        onRun: () async {
          nav.pop();
          final created = await TaskEventEditorSheet.show(
            rootContext,
            semesterId: schedule.activeSetId,
            subjects: workspace.subjects.map((s) => s.subject).toList(),
            onSave: workspace.saveTaskEvent,
          );
          if (created != null && rootContext.mounted) {
            AppToast.show(rootContext, '已添加「${created.title}」');
          }
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '切换到「今日总览」',
        subtitle: '查看今日时间线与待办 DDL',
        icon: Icons.wb_sunny_outlined,
        shortcutHint: 'Ctrl+1',
        keywords: 'today jinri',
        onRun: () {
          nav.pop();
          widget.onSelectTab(0);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '切换到「周课表」',
        subtitle: '查看当前学期每周课程网格',
        icon: Icons.calendar_view_week_outlined,
        shortcutHint: 'Ctrl+2',
        keywords: 'week schedule kebiao',
        onRun: () {
          nav.pop();
          widget.onSelectTab(1);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '切换到「全部课程空间」',
        subtitle: '按课程管理排课、速记与刷题题库',
        icon: Icons.auto_stories_outlined,
        shortcutHint: 'Ctrl+3',
        keywords: 'subjects kecheng kongjian',
        onRun: () {
          nav.pop();
          workspace.selectSubject(null);
          widget.onSelectTab(2);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: settings.themeMode == ThemeMode.dark
            ? '切换为浅色暖纸外观'
            : '切换为深色炭墨外观',
        subtitle: '立即切换桌面浅色/深色主题与窗口边框',
        icon: settings.themeMode == ThemeMode.dark
            ? Icons.light_mode_outlined
            : Icons.dark_mode_outlined,
        keywords: 'theme dark light zhuti shense qianse',
        onRun: () {
          nav.pop();
          final next = settings.themeMode == ThemeMode.dark
              ? ThemeMode.light
              : ThemeMode.dark;
          settings.setThemeMode(next);
          AppToast.show(
            rootContext,
            next == ThemeMode.dark ? '已切换为深色炭墨主题' : '已切换为浅色暖纸主题',
          );
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: 'AI 截图识图导课',
        subtitle: '上传教务系统课表截图，一键识别排课',
        icon: Icons.document_scanner_outlined,
        keywords: 'ocr ai vision shitu daoke',
        onRun: () {
          nav.pop();
          OcrImportHelper.importFromOcr(rootContext, schedule, settings);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '导出系统日历 (.ics)',
        subtitle: '将当前学期课程与未完成 DDL/考试导出为 Apple / Google / Outlook 日历',
        icon: Icons.event_available_outlined,
        keywords: 'ics ical calendar export rili daochu 导出 日历',
        onRun: () {
          nav.pop();
          IcsExportService.exportInteractive(
            rootContext,
            schedule: schedule,
            workspace: workspace,
          );
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '导入系统日历 (.ics)',
        subtitle: '从本地标准日历文件 (.ics) 导入课程排课与 DDL / 考试到当前学期',
        icon: Icons.event_note_outlined,
        keywords: 'ics ical calendar import rili daoru 导入 日历',
        onRun: () {
          nav.pop();
          IcsImportHelper.importFromIcs(
            rootContext,
            schedule,
            workspaceProvider: workspace,
          );
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '导入 Excel / CSV 课表（离线）',
        subtitle: '零额度离线解析教务二维矩阵或清单式 .xlsx / .csv 课表文件',
        icon: Icons.table_view_outlined,
        keywords: 'excel xlsx csv tsv table import 离线 表格 教务 导入 课表',
        onRun: () {
          nav.pop();
          TabularScheduleImportHelper.importFromFile(
            rootContext,
            schedule,
            workspaceProvider: workspace,
          );
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '导入 WakeUp 课表 (.bin)',
        subtitle: '选择本地 WakeUp 导出文件并创建新学期',
        icon: Icons.file_open_outlined,
        keywords: 'wakeup bin import daoru',
        onRun: () {
          nav.pop();
          WakeupBinImportHelper.importFromWakeupBin(rootContext, schedule);
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: (cloud?.isLoggedIn ?? false) ? '立即执行云端双向同步' : '登录 / 注册云同步账号',
        subtitle: (cloud?.isLoggedIn ?? false)
            ? '推送本机变更并拉取其他设备最新数据'
            : '同步 Android 与 Windows 课表、笔记与题库',
        icon: Icons.cloud_sync_outlined,
        keywords: 'sync cloud login account tongbu denglu',
        onRun: () async {
          nav.pop();
          if (cloud != null && cloud.isLoggedIn) {
            try {
              final summary = await cloud.syncNow(
                onDataMerged: () {
                  schedule.loadData();
                  workspace.refresh();
                },
              );
              if (rootContext.mounted) {
                AppToast.show(
                  rootContext,
                  '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）',
                );
              }
            } catch (e) {
              if (rootContext.mounted) {
                AppToast.show(rootContext, '同步失败：$e', isError: true);
              }
            }
          } else {
            await AccountAuthDialog.show(
              rootContext,
              onOpenServerSettings: () =>
                  widget.onOpenSettingsTab(DesktopSettingsTab.ai),
            );
          }
        },
      ),
      _PaletteAction(
        group: '快捷操作',
        title: '打开偏好设置',
        subtitle: '学期、外观、上课时间表与 AI 云同步配置',
        icon: Icons.settings_outlined,
        shortcutHint: 'Ctrl+,',
        keywords: 'settings preferences shezhi',
        onRun: () {
          nav.pop();
          widget.onOpenSettingsTab(DesktopSettingsTab.general);
        },
      ),
    ]);

    // 2. 本学期所有课程空间
    for (final summary in workspace.subjects) {
      final subj = summary.subject;
      actions.add(
        _PaletteAction(
          group: '课程空间',
          title: subj.name,
          subtitle: [
            if (subj.teacher.isNotEmpty) subj.teacher,
            '${summary.slotCount} 节排课',
            '${summary.pendingTaskCount} 待办',
            '${summary.noteCount} 速记',
            '${summary.quizCount} 题',
          ].join(' · '),
          icon: Icons.book_outlined,
          accentColor: intToColor(subj.colorValue),
          keywords: '${subj.teacher} ${subj.note}',
          onRun: () {
            nav.pop();
            widget.onSelectSubject(subj.id);
          },
        ),
      );
    }

    // 3. 待办 DDL 与考试
    for (final task in workspace.pendingTasks) {
      final subjectName = workspace
          .findSummaryById(task.subjectId)
          ?.subject
          .name;
      actions.add(
        _PaletteAction(
          group: 'DDL 与考试',
          title: task.title,
          subtitle: [
            task.kind == TaskEventKind.exam ? '考试' : 'DDL',
            DateFormat('M/d HH:mm').format(task.dueAt),
            if (subjectName != null) subjectName,
            if (task.location.isNotEmpty) '@${task.location}',
          ].join(' · '),
          icon: task.kind == TaskEventKind.exam
              ? Icons.event_note_outlined
              : Icons.task_alt_outlined,
          keywords: '${subjectName ?? ''} ${task.location} ${task.note}',
          onRun: () async {
            nav.pop();
            final updated = await TaskEventEditorSheet.show(
              rootContext,
              semesterId: schedule.activeSetId,
              subjects: workspace.subjects.map((s) => s.subject).toList(),
              existing: task,
              onSave: workspace.saveTaskEvent,
            );
            if (updated != null && rootContext.mounted) {
              AppToast.show(rootContext, '已更新「${updated.title}」');
            }
          },
        ),
      );
    }

    // 4. Markdown 速记与复习提纲（支持标题与正文片段检索）
    final lowerQuery = query.toLowerCase();
    for (final note in workspace.semesterNotes) {
      final subj = workspace.findSummaryById(note.subjectId)?.subject;
      final compactBody = note.markdown
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      final bodySnippet = _extractMatchSnippet(compactBody, lowerQuery);
      final indexedBody = compactBody.length > 2000
          ? compactBody.substring(0, 2000)
          : compactBody;
      actions.add(
        _PaletteAction(
          group: 'Markdown 速记',
          title: note.title,
          subtitle: [
            if (subj != null) subj.name,
            if (note.isPinned) '已置顶',
            if (bodySnippet != null)
              '正文：$bodySnippet'
            else
              '${note.markdown.trim().length} 字',
          ].join(' · '),
          icon: note.isPinned
              ? Icons.push_pin_outlined
              : Icons.description_outlined,
          accentColor: subj != null ? intToColor(subj.colorValue) : null,
          keywords: '${subj?.name ?? ''} note markdown suji $indexedBody',
          onRun: () async {
            nav.pop();
            final saved = await Navigator.of(rootContext).push<CourseNote>(
              MaterialPageRoute(
                builder: (_) => NoteEditorPage(
                  subjectId: note.subjectId,
                  subjectName: subj?.name ?? '课程速记',
                  existing: note,
                  onSave: workspace.saveNote,
                ),
              ),
            );
            if (saved != null && rootContext.mounted) {
              AppToast.show(rootContext, '已保存速记「${saved.title}」');
            }
          },
        ),
      );
    }

    // 5. 跨课程题库与闪卡（空查询仅展示前 12 条，输入关键词时检索整学期全部题库）
    final quizPool = query.isEmpty
        ? workspace.semesterQuestions.take(12)
        : workspace.semesterQuestions;
    for (final q in quizPool) {
      final subj = workspace.findSummaryById(q.subjectId)?.subject;
      final compactStem = q.stem.replaceAll(RegExp(r'\s+'), ' ').trim();
      final displayStem = compactStem.length > 48
          ? '${compactStem.substring(0, 48)}…'
          : compactStem;
      final optionsText = q.options.values.join(' ');
      actions.add(
        _PaletteAction(
          group: '课程题库',
          title: displayStem,
          subtitle: [
            if (subj != null) subj.name,
            q.kind.label,
            if (q.chapter.isNotEmpty) q.chapter,
          ].join(' · '),
          icon: q.kind == QuizQuestionKind.flashcard
              ? Icons.style_outlined
              : Icons.quiz_outlined,
          accentColor: subj != null ? intToColor(subj.colorValue) : null,
          keywords:
              '${subj?.name ?? ''} ${q.chapter} ${q.kind.label} '
              '$compactStem $optionsText ${q.answer} ${q.explanation} quiz 题库 刷题',
          onRun: () {
            nav.pop();
            Navigator.of(rootContext).push(
              MaterialPageRoute(
                builder: (_) => QuizSessionPage(
                  subjectId: q.subjectId,
                  subjectName: subj?.name ?? '课程题库',
                  initialQuestionId: q.id,
                ),
              ),
            );
          },
        ),
      );
    }

    return actions;
  }

  static String? _extractMatchSnippet(String text, String lowerQuery) {
    if (lowerQuery.isEmpty || text.isEmpty) return null;
    final idx = text.toLowerCase().indexOf(lowerQuery);
    if (idx < 0) return null;
    final start = (idx - 12).clamp(0, text.length);
    final end = (idx + lowerQuery.length + 28).clamp(0, text.length);
    final prefix = start > 0 ? '…' : '';
    final suffix = end < text.length ? '…' : '';
    return '$prefix${text.substring(start, end)}$suffix';
  }

  void _scrollToActive(int index) {
    if (!_listCtrl.hasClients) return;
    final target = (index * 52.0 - 96.0).clamp(
      0.0,
      _listCtrl.position.maxScrollExtent,
    );
    if (AppMotion.reduceMotion(context)) {
      _listCtrl.jumpTo(target);
      return;
    }
    _listCtrl.animateTo(
      target,
      duration: AppMotion.duration(context, const Duration(milliseconds: 110)),
      curve: Curves.easeOut,
    );
  }

  void _moveSelection(int delta, List<_PaletteAction> filtered) {
    if (filtered.isEmpty) return;
    final next = (_activeIndex + delta + filtered.length) % filtered.length;
    setState(() => _activeIndex = next);
    _scrollToActive(next);
    if (!_inputFocus.hasFocus) {
      _inputFocus.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final query = _queryCtrl.text.trim();
    final filtered = _getFilteredActions(context, query, cs);

    if (_activeIndex >= filtered.length) {
      _activeIndex = filtered.isEmpty ? 0 : filtered.length - 1;
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _moveSelection(1, filtered),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _moveSelection(-1, filtered),
        const SingleActivator(LogicalKeyboardKey.enter): () {
          if (filtered.isNotEmpty) {
            _runAction(filtered[_activeIndex]);
          }
        },
      },
      child: Container(
        decoration: BoxDecoration(
          color: ws.cardBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: ws.subtleBorder, width: 1),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.18),
              blurRadius: 28,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 搜索输入栏
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
              child: Row(
                children: [
                  Icon(Icons.search, size: 19, color: cs.onSurfaceVariant),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _queryCtrl,
                      focusNode: _inputFocus,
                      onChanged: (_) => setState(() => _activeIndex = 0),
                      onSubmitted: (_) {
                        if (filtered.isNotEmpty) {
                          _runAction(filtered[_activeIndex]);
                        }
                      },
                      style: const TextStyle(fontSize: 14.5),
                      decoration: InputDecoration(
                        hintText: '搜索课程、DDL、考试或输入指令…',
                        hintStyle: TextStyle(
                          fontSize: 14,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                        ),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 4),
                      ),
                    ),
                  ),
                  const _KeycapBadge(label: 'ESC'),
                ],
              ),
            ),
            Divider(color: ws.subtleBorder),

            // 结果列表
            Flexible(
              child: filtered.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(28),
                      child: Text(
                        '没有找到与「$query」匹配的课程或指令',
                        style: TextStyle(
                          fontSize: 13,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _listCtrl,
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      itemCount: filtered.length,
                      itemBuilder: (context, index) {
                        final item = filtered[index];
                        final active = index == _activeIndex;
                        final showGroupHeader =
                            index == 0 ||
                            filtered[index - 1].group != item.group;

                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (showGroupHeader)
                              Padding(
                                padding: EdgeInsets.fromLTRB(
                                  10,
                                  index == 0 ? 4 : 10,
                                  10,
                                  4,
                                ),
                                child: Text(
                                  item.group,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant.withValues(
                                      alpha: 0.85,
                                    ),
                                  ),
                                ),
                              ),
                            Semantics(
                              button: true,
                              selected: active,
                              child: MouseRegion(
                                onEnter: (_) {
                                  if (_activeIndex != index) {
                                    setState(() => _activeIndex = index);
                                  }
                                },
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: active
                                        ? cs.primary.withValues(alpha: 0.11)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(
                                      color: active
                                          ? cs.primary.withValues(alpha: 0.72)
                                          : Colors.transparent,
                                      width: 1.25,
                                    ),
                                  ),
                                  child: Material(
                                    color: Colors.transparent,
                                    borderRadius: BorderRadius.circular(7),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(7),
                                      focusColor: Colors.transparent,
                                      onFocusChange: (focused) {
                                        if (focused && _activeIndex != index) {
                                          setState(() => _activeIndex = index);
                                          _scrollToActive(index);
                                        }
                                      },
                                      onTap: () => _runAction(item),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 8,
                                        ),
                                        child: Row(
                                          children: [
                                            Container(
                                              width: 3,
                                              height: 20,
                                              margin: const EdgeInsets.only(
                                                right: 8,
                                              ),
                                              decoration: BoxDecoration(
                                                color: active
                                                    ? cs.primary
                                                    : Colors.transparent,
                                                borderRadius:
                                                    BorderRadius.circular(2),
                                              ),
                                            ),
                                            if (item.accentColor != null)
                                              Container(
                                                width: 9,
                                                height: 9,
                                                margin:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 4,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: item.accentColor,
                                                  shape: BoxShape.circle,
                                                ),
                                              )
                                            else
                                              Icon(
                                                item.icon,
                                                size: 16,
                                                color: active
                                                    ? cs.primary
                                                    : cs.onSurfaceVariant,
                                              ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                    item.title,
                                                    style: TextStyle(
                                                      fontSize: 13.5,
                                                      fontWeight: active
                                                          ? FontWeight.w600
                                                          : FontWeight.w500,
                                                      color: cs.onSurface,
                                                    ),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                  ),
                                                  Text(
                                                    item.subtitle,
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      color:
                                                          cs.onSurfaceVariant,
                                                    ),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                  ),
                                                ],
                                              ),
                                            ),
                                            if (item.shortcutHint != null) ...[
                                              const SizedBox(width: 8),
                                              _KeycapBadge(
                                                label: item.shortcutHint!,
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
            ),

            // 底部键盘提示条
            Divider(color: ws.subtleBorder),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              child: Row(
                children: [
                  Text(
                    '↑↓ / Tab 选择  ·  Enter 执行  ·  Esc 关闭',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '共 ${filtered.length} 项',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _KeycapBadge extends StatelessWidget {
  const _KeycapBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
      decoration: BoxDecoration(
        color: ws.sidebarBg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w500,
          color: cs.onSurfaceVariant,
          fontFeatures: tabularFigureFeatures,
        ),
      ),
    );
  }
}
