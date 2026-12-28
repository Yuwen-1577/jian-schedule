import 'dart:convert';
import 'dart:io';

import 'package:animations/animations.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../models/course.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/quiz_import_parser.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../../utils/time_utils.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';
import '../../widgets/motion_widgets.dart';
import '../course_edit_page.dart';
import 'ai_quiz_sheet.dart';
import 'note_editor_page.dart';
import 'quiz_session_page.dart';
import 'subject_edit_dialog.dart';
import 'task_event_sheet.dart';

/// 手机端独立推入的「课程专属空间」页面壳。
class SubjectSpacePage extends StatelessWidget {
  const SubjectSpacePage({super.key, required this.subjectId});

  final String subjectId;

  @override
  Widget build(BuildContext context) {
    final summary = context.watch<WorkspaceProvider>().findSummaryById(
      subjectId,
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(summary?.subject.name ?? '课程空间'),
        actions: [
          if (summary != null)
            PopupMenuButton<String>(
              tooltip: '课程操作',
              onSelected: (action) async {
                if (action == 'edit') {
                  await SubjectEditDialog.show(
                    context,
                    subject: summary.subject,
                  );
                } else if (action == 'delete') {
                  final deleted = await SubjectEditDialog.confirmDelete(
                    context,
                    summary.subject,
                  );
                  if (deleted && context.mounted) {
                    Navigator.of(context).pop();
                  }
                }
              },
              itemBuilder: (ctx) => [
                const PopupMenuItem(
                  value: 'edit',
                  child: Text('编辑课程信息'),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: Text(
                    '删除课程空间',
                    style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                  ),
                ),
              ],
            ),
        ],
      ),
      body: SubjectSpaceView(subjectId: subjectId, showHeaderTitle: false),
    );
  }
}

/// 课程专属空间核心视图：既可作为手机独立页内容，也可在 Windows 桌面直接全宽呈现。
class SubjectSpaceView extends StatefulWidget {
  const SubjectSpaceView({
    super.key,
    required this.subjectId,
    this.showHeaderTitle = true,
    this.onBackToAllSubjects,
  });

  final String subjectId;
  final bool showHeaderTitle;
  final VoidCallback? onBackToAllSubjects;

  @override
  State<SubjectSpaceView> createState() => _SubjectSpaceViewState();
}

class _SubjectSpaceViewState extends State<SubjectSpaceView> {
  int _tabIndex = 0; // 0: 概览/排课, 1: DDL与考试, 2: 笔记, 3: 刷题
  int _previousTabIndex = 0;
  final TextEditingController _noteSearchCtrl = TextEditingController();
  final TextEditingController _quizSearchCtrl = TextEditingController();
  String _noteQuery = '';
  String _quizQuery = '';
  QuizQuestionKind? _quizKindFilter;

  @override
  void dispose() {
    _noteSearchCtrl.dispose();
    _quizSearchCtrl.dispose();
    super.dispose();
  }

  void _selectTab(int next) {
    if (next == _tabIndex) return;
    setState(() {
      _previousTabIndex = _tabIndex;
      _tabIndex = next;
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<WorkspaceProvider>().loadSubjectDetail(widget.subjectId);
    });
  }

  @override
  void didUpdateWidget(covariant SubjectSpaceView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.subjectId != widget.subjectId) {
      _noteSearchCtrl.clear();
      _quizSearchCtrl.clear();
      _noteQuery = '';
      _quizQuery = '';
      _quizKindFilter = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.read<WorkspaceProvider>().loadSubjectDetail(widget.subjectId);
      });
    }
  }

  Future<void> _addOrEditTask(Subject subject, {TaskEvent? existing}) async {
    final ws = context.read<WorkspaceProvider>();
    await TaskEventEditorSheet.show(
      context,
      semesterId: subject.semesterId,
      subjects: ws.subjects.map((s) => s.subject).toList(),
      initialSubjectId: subject.id,
      existing: existing,
      onSave: ws.saveTaskEvent,
    );
  }

  Future<void> _openNoteEditor(Subject subject, {CourseNote? existing}) async {
    final ws = context.read<WorkspaceProvider>();
    await Navigator.of(context).push<CourseNote>(
      MaterialPageRoute(
        builder: (_) => NoteEditorPage(
          subjectId: subject.id,
          subjectName: subject.name,
          existing: existing,
          onSave: ws.saveNote,
        ),
      ),
    );
  }

  Future<void> _showImportQuizDialog(Subject subject) async {
    final controller = TextEditingController();
    final ws = context.read<WorkspaceProvider>();

    // UI-03 + UI-05：OwnedControllersScope 随退场动画结束释放；Android 平板统一使用 FileType.any + bytes 回退
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [controller],
        builder: (ctx) => AlertDialog(
          title: const Text('导入课程题库 (JSON / TSV)'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '自动识别两种格式：\n'
                    '• JSON：题目数组或 {"questions": [...]}（兼容历史/Java 刷题格式）\n'
                    '• TSV（Tab 分隔）：支持带表头，或「题干\\t答案\\t解析\\t章节」（闪卡）与「题干\\t答案\\tA\\tB\\tC\\tD\\t解析\\t章节」（客观题）',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.5,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Gap.md),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final isAndroid = !kIsWeb && Platform.isAndroid;
                      final picked = await FilePicker.platform.pickFiles(
                        type: isAndroid ? FileType.any : FileType.custom,
                        allowedExtensions: isAndroid
                            ? null
                            : const ['json', 'tsv', 'txt'],
                        withData: isAndroid,
                      );
                      if (!ctx.mounted || picked == null || picked.files.isEmpty) {
                        return;
                      }
                      final pickedFile = picked.files.first;
                      try {
                        String text;
                        final path = pickedFile.path;
                        if (path != null && path.isNotEmpty) {
                          final file = File(path);
                          final length = await file.length();
                          if (length > QuizImportParser.maxImportBytes) {
                            if (ctx.mounted) {
                              AppToast.show(
                                ctx,
                                '文件超过 2 MB 上限，请拆分后导入',
                                isError: true,
                              );
                            }
                            return;
                          }
                          text = await file.readAsString();
                        } else if (pickedFile.bytes != null) {
                          if (pickedFile.bytes!.length >
                              QuizImportParser.maxImportBytes) {
                            if (ctx.mounted) {
                              AppToast.show(
                                ctx,
                                '文件超过 2 MB 上限，请拆分后导入',
                                isError: true,
                              );
                            }
                            return;
                          }
                          text = utf8.decode(
                            pickedFile.bytes!,
                            allowMalformed: true,
                          );
                        } else {
                          if (ctx.mounted) {
                            AppToast.show(ctx, '无法读取所选文件', isError: true);
                          }
                          return;
                        }
                        if (!ctx.mounted) return;
                        controller.text = text;
                      } catch (e) {
                        if (ctx.mounted) {
                          AppToast.show(ctx, '读取文件失败：$e', isError: true);
                        }
                      }
                    },
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: const Text('从本地选择 .json / .tsv / .txt 文件'),
                  ),
                  const SizedBox(height: Gap.md),
                  TextField(
                    controller: controller,
                    maxLines: 6,
                    decoration: const InputDecoration(
                      labelText: '或直接粘贴 JSON / TSV 内容',
                      hintText:
                          'JSON: [{"chapter":"第一章","kind":"single","stem":"题干","options":{"A":"..."},"answer":"A"}]\n'
                          'TSV: 什么是进程与线程的区别？\t进程是资源分配单位，线程是调度单位\t核心考点\t第一章',
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, null),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: const Text('导入题库'),
            ),
          ],
        ),
      ),
    );

    if (raw == null || raw.isEmpty || !mounted) return;

    try {
      final count = await ws.importQuizText(
        subjectId: subject.id,
        rawSource: raw,
      );
      if (!mounted) return;
      AppToast.show(context, '已导入 $count 道题目到「${subject.name}」');
    } catch (e) {
      if (!mounted) return;
      AppToast.show(context, '题库导入失败：$e', isError: true);
    }
  }

  Future<void> _showQuestionEditorDialog(
    Subject subject, {
    QuizQuestion? existing,
  }) async {
    final ws = context.read<WorkspaceProvider>();
    final saved = await showDialog<QuizQuestion>(
      context: context,
      builder: (_) => _QuizQuestionEditorDialog(
        subjectId: subject.id,
        existing: existing,
        onSave: (q) => existing == null
            ? ws.addQuizQuestion(q)
            : ws.saveQuizQuestion(q),
      ),
    );
    if (saved != null && mounted) {
      AppToast.show(
        context,
        existing == null ? '已添加${saved.kind.label}' : '已更新题目',
      );
    }
  }

  Future<void> _deleteNoteWithUndo(
    Subject subject,
    CourseNote note,
  ) async {
    final ws = context.read<WorkspaceProvider>();
    await ws.deleteNote(subject.id, note.id);
    if (!mounted) return;
    AppToast.show(
      context,
      '已删除速记「${note.title}」',
      actionLabel: '撤销',
      onAction: () => ws.saveNote(note),
      duration: const Duration(milliseconds: 4000),
    );
  }

  Future<void> _deleteQuestionWithUndo(
    Subject subject,
    QuizQuestion question,
  ) async {
    final ws = context.read<WorkspaceProvider>();
    await ws.deleteQuizQuestion(subject.id, question.id);
    if (!mounted) return;
    AppToast.show(
      context,
      '已删除题目',
      actionLabel: '撤销',
      onAction: () => ws.saveQuizQuestion(question),
      duration: const Duration(milliseconds: 4000),
    );
  }

  Future<void> _retryLoad(WorkspaceProvider ws) async {
    final missingSummary = ws.findSummaryById(widget.subjectId) == null;
    final isWorkspaceLevelError =
        (ws.loadError?.contains('工作台') ?? false) ||
        (ws.loadError?.contains('待办') ?? false);
    if (ws.semesterId.isNotEmpty &&
        (missingSummary || isWorkspaceLevelError)) {
      await ws.refresh();
      if (mounted && ws.findSummaryById(widget.subjectId) != null) {
        await ws.loadSubjectDetail(widget.subjectId);
      }
    } else {
      await ws.loadSubjectDetail(widget.subjectId);
    }
  }

  Widget _buildLoadErrorBanner(BuildContext context, WorkspaceProvider ws) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(Gap.xl, Gap.md, Gap.xl, 0),
        padding: const EdgeInsets.symmetric(
          horizontal: Gap.md,
          vertical: Gap.sm,
        ),
        decoration: BoxDecoration(
          color: wsColors.urgentBg,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(
            color: wsColors.urgent.withValues(alpha: 0.35),
            width: 0.75,
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 18, color: wsColors.urgent),
            const SizedBox(width: Gap.sm),
            Expanded(
              child: Text(
                ws.loadError!,
                style: TextStyle(fontSize: 12.5, color: cs.onSurface),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: Gap.sm),
            TextButton.icon(
              onPressed: ws.loading ? null : () => _retryLoad(ws),
              icon: const Icon(Icons.refresh, size: 15),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final ws = context.watch<WorkspaceProvider>();
    final schedule = context.watch<ScheduleProvider>();
    final summary = ws.findSummaryById(widget.subjectId);

    if (summary == null) {
      if (ws.loadError != null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(Gap.xl),
            child: Semantics(
              liveRegion: true,
              container: true,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(Gap.xl),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.error_outline, size: 36, color: cs.error),
                        const SizedBox(height: Gap.sm),
                        const Text(
                          '加载课程数据失败',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: Gap.xs),
                        Text(
                          ws.loadError!,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                            height: 1.45,
                          ),
                        ),
                        const SizedBox(height: Gap.md),
                        FilledButton.tonalIcon(
                          onPressed: ws.loading ? null : () => _retryLoad(ws),
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
      if (ws.loading) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(
        child: Text(
          '请选择一门课程查看专属空间',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }

    final subject = summary.subject;
    final accent = intToColor(subject.colorValue);
    final slots = ws.slotsForSubject(subject.id);
    final tasks = ws.tasksForSubject(subject.id);
    final notes = ws.notesForSubject(subject.id);
    final questions = ws.questionsForSubject(subject.id);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部课程面包屑 + 信息条 + 利落下划线分页栏（告别臃肿胶囊）
        Container(
          color: cs.surface,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.onBackToAllSubjects != null)
                DesktopHeaderBar(
                  leading: [
                    Semantics(
                      button: true,
                      label: '返回全部课程总览',
                      child: InkWell(
                        onTap: widget.onBackToAllSubjects,
                        borderRadius: BorderRadius.circular(5),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.grid_view_outlined,
                                size: 14,
                                color: cs.onSurfaceVariant,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                '全部课程',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Text(
                        '/',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                    Container(
                      width: 8,
                      height: 8,
                      margin: const EdgeInsets.only(right: 7, left: 4),
                      decoration: BoxDecoration(
                        color: accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 260),
                      child: Text(
                        subject.name,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  trailing: [
                    Text(
                      [
                        if (subject.teacher.isNotEmpty) subject.teacher,
                        '${summary.slotCount} 节排课',
                        '${summary.noteCount} 速记',
                        '${summary.quizCount} 题',
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                    const SizedBox(width: Gap.xs),
                    PopupMenuButton<String>(
                      tooltip: '课程操作',
                      icon: Icon(
                        Icons.more_horiz,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                      onSelected: (action) async {
                        if (action == 'edit') {
                          await SubjectEditDialog.show(
                            context,
                            subject: subject,
                          );
                        } else if (action == 'delete') {
                          await SubjectEditDialog.confirmDelete(
                            context,
                            subject,
                          );
                        }
                      },
                      itemBuilder: (ctx) => [
                        const PopupMenuItem(
                          value: 'edit',
                          height: 36,
                          child: Row(
                            children: [
                              Icon(Icons.edit_outlined, size: 16),
                              SizedBox(width: 8),
                              Text('编辑课程信息', style: TextStyle(fontSize: 13)),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'delete',
                          height: 36,
                          child: Row(
                            children: [
                              Icon(
                                Icons.delete_outline,
                                size: 16,
                                color: Theme.of(ctx).colorScheme.error,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '删除课程空间',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: Theme.of(ctx).colorScheme.error,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Gap.lg,
                    Gap.md,
                    Gap.lg,
                    Gap.xs,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 3.5,
                        height: 30,
                        decoration: BoxDecoration(
                          color: accent,
                          borderRadius: BorderRadius.circular(AppRadius.full),
                        ),
                      ),
                      const SizedBox(width: Gap.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (widget.showHeaderTitle)
                              Text(
                                subject.name,
                                style: AppTypography.displayStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            Text(
                              [
                                if (subject.teacher.isNotEmpty)
                                  '教师：${subject.teacher}',
                                '${summary.slotCount} 节排课',
                                '${summary.pendingTaskCount} 项待办',
                                '${summary.noteCount} 篇速记',
                                '${summary.quizCount} 道题',
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12,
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

              // 利落水平下划线 Tab 栏（Linear / Notion Desktop 风格）
              Container(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: wsColors.subtleBorder,
                      width: 0.75,
                    ),
                  ),
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxWidth < 520;
                    final tabs = [
                      compact ? '概览' : '排课概览',
                      compact
                          ? '任务(${summary.pendingTaskCount})'
                          : 'DDL / 考试 (${summary.pendingTaskCount})',
                      compact
                          ? '速记(${summary.noteCount})'
                          : '速记 (${summary.noteCount})',
                      compact
                          ? '刷题(${summary.quizCount})'
                          : '刷题 (${summary.quizCount})',
                    ];
                    return Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: compact ? Gap.sm : Gap.lg,
                      ),
                      child: Row(
                        children: [
                          for (int i = 0; i < tabs.length; i++)
                            if (compact)
                              Expanded(
                                child: _UnderlineTabItem(
                                  label: tabs[i],
                                  selected: _tabIndex == i,
                                  centered: true,
                                  onTap: () => _selectTab(i),
                                ),
                              )
                            else ...[
                              _UnderlineTabItem(
                                label: tabs[i],
                                selected: _tabIndex == i,
                                centered: false,
                                onTap: () => _selectTab(i),
                              ),
                              const SizedBox(width: Gap.md),
                            ],
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),

        if (ws.loadError != null)
          Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 880),
              child: _buildLoadErrorBanner(context, ws),
            ),
          ),

        // 内容区：严格左对齐顶栏中轴，最大宽度 880 保持舒适阅读节奏
        Expanded(
          child: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 880),
              child: SharedAxisSwitcher(
                transitionType: SharedAxisTransitionType.horizontal,
                reverse: _tabIndex < _previousTabIndex,
                child: KeyedSubtree(
                  key: ValueKey<String>('subject_tab_$_tabIndex'),
                  child: switch (_tabIndex) {
                    0 => _buildOverviewTab(
                      context,
                      subject,
                      slots,
                      schedule,
                      accent,
                    ),
                    1 => _buildTasksTab(context, subject, tasks),
                    2 => _buildNotesTab(context, subject, notes),
                    _ => _buildQuizTab(
                      context,
                      subject,
                      notes,
                      questions,
                      summary,
                    ),
                  },
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOverviewTab(
    BuildContext context,
    Subject subject,
    List<ScheduleSlot> slots,
    ScheduleProvider schedule,
    Color accent,
  ) {
    final cs = Theme.of(context).colorScheme;

    return ListView(
      key: const ValueKey('tab-overview'),
      padding: const EdgeInsets.all(Gap.xl),
      children: [
        // 快捷操作栏（克制中性线框按钮，告别深色下的浑浊棕底）
        Wrap(
          spacing: Gap.sm,
          runSpacing: Gap.sm,
          children: [
            OutlinedButton.icon(
              onPressed: () => _addOrEditTask(subject),
              icon: const Icon(Icons.add_task_outlined, size: 16),
              label: const Text('记 DDL / 考试'),
            ),
            OutlinedButton.icon(
              onPressed: () => _openNoteEditor(subject),
              icon: const Icon(Icons.edit_note_outlined, size: 17),
              label: const Text('写课堂速记'),
            ),
            OutlinedButton.icon(
              onPressed: () => CourseEditBottomSheet.show(
                context,
                course: Course(
                  id: '',
                  subjectId: subject.id,
                  name: subject.name,
                  teacher: subject.teacher,
                  day: DateTime.monday,
                  startPeriod: 1,
                  duration: 2,
                  activeWeeks: List.generate(16, (i) => i + 1),
                  colorValue: subject.colorValue,
                  note: subject.note,
                  scheduleSetId: subject.semesterId,
                ),
              ),
              icon: const Icon(Icons.calendar_today_outlined, size: 15),
              label: const Text('加一节排课'),
            ),
          ],
        ),
        const SizedBox(height: Gap.xl),

        Text(
          '排课时间',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Gap.sm),
        if (slots.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(Gap.lg),
              child: Text(
                '当前没有排课节次，该课程仍保留其笔记与题库。',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          )
        else
          for (final slot in slots) ...[
            Card(
              child: ListTile(
                leading: Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Text(
                    '周${weekdayShortNames[(slot.day - 1).clamp(0, 6)]}',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      // UI-12：确保周几标签在浅色/暗黑胶囊背景上满足 WCAG AA 4.5:1 对比度
                      color: ensureAccessibleAccent(
                        accent,
                        Color.alphaBlend(
                          accent.withValues(alpha: 0.14),
                          Theme.of(context).colorScheme.surfaceContainerLow,
                        ),
                        isDark: Theme.of(context).brightness == Brightness.dark,
                      ),
                    ),
                  ),
                ),
                title: Text(
                  '第 ${slot.startPeriod}–${slot.endPeriod} 节'
                  '${slot.room.isNotEmpty ? ' · ${slot.room}' : ''}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
                subtitle: Text(
                  Course(
                    id: slot.id,
                    name: subject.name,
                    day: slot.day,
                    startPeriod: slot.startPeriod,
                    duration: slot.duration,
                    activeWeeks: slot.activeWeeks,
                  ).formattedWeeks,
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
                trailing: IconButton(
                  tooltip: '编辑这节排课',
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  onPressed: () {
                    final matched = schedule.courses.where(
                      (c) => c.id == slot.id,
                    );
                    if (matched.isNotEmpty) {
                      CourseEditBottomSheet.show(
                        context,
                        course: matched.first,
                      );
                    }
                  },
                ),
              ),
            ),
            const SizedBox(height: Gap.sm),
          ],

        if (subject.note.isNotEmpty) ...[
          const SizedBox(height: Gap.lg),
          Text(
            '课程备注',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Gap.sm),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(Gap.lg),
              child: SelectableText(
                subject.note,
                style: const TextStyle(fontSize: 14, height: 1.6),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildTasksTab(
    BuildContext context,
    Subject subject,
    List<TaskEvent> tasks,
  ) {
    final cs = Theme.of(context).colorScheme;
    final ws = context.read<WorkspaceProvider>();

    return ListView(
      key: const ValueKey('tab-tasks'),
      padding: const EdgeInsets.all(Gap.xl),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '本课程 DDL 与考试',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: Gap.sm),
            FilledButton.tonalIcon(
              onPressed: () => _addOrEditTask(subject),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('新建任务'),
            ),
          ],
        ),
        const SizedBox(height: Gap.md),
        if (tasks.isEmpty)
          _EmptyPanel(
            icon: Icons.task_alt_outlined,
            title: '暂无作业或考试安排',
            subtitle: '把实验报告截止日、期中期末考试记在这里，系统会自动汇总进「今日总览」倒计时。',
            actionLabel: '新建 DDL / 考试',
            onAction: () => _addOrEditTask(subject),
          )
        else
          for (final task in tasks) ...[
            TaskEventRowCard(
              event: task,
              onToggleDone: () => ws.toggleTaskDone(task),
              onTap: () => _addOrEditTask(subject, existing: task),
              onDelete: () => deleteTaskEventWithUndo(context, ws, task),
            ),
            const SizedBox(height: Gap.sm),
          ],
      ],
    );
  }

  Widget _buildNotesTab(
    BuildContext context,
    Subject subject,
    List<CourseNote> notes,
  ) {
    final cs = Theme.of(context).colorScheme;
    final lowerQuery = _noteQuery.trim().toLowerCase();
    final visibleNotes = lowerQuery.isEmpty
        ? notes
        : notes
              .where(
                (n) =>
                    n.title.toLowerCase().contains(lowerQuery) ||
                    n.markdown.toLowerCase().contains(lowerQuery),
              )
              .toList();

    return ListView(
      key: const ValueKey('tab-notes'),
      padding: const EdgeInsets.all(Gap.xl),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '课堂速记与提纲归档 (Markdown)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: Gap.sm),
            FilledButton.tonalIcon(
              onPressed: () => _openNoteEditor(subject),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('新建速记'),
            ),
          ],
        ),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: Gap.sm),
          Semantics(
            label: '搜索本课程速记',
            child: TextField(
              controller: _noteSearchCtrl,
              onChanged: (v) => setState(() => _noteQuery = v),
              decoration: InputDecoration(
                hintText: '搜索本课程速记标题或正文…',
                prefixIcon: const Icon(Icons.search, size: 18),
                isDense: true,
                suffixIcon: _noteQuery.isNotEmpty
                    ? IconButton(
                        tooltip: '清空搜索',
                        icon: const Icon(Icons.close, size: 16),
                        onPressed: () {
                          _noteSearchCtrl.clear();
                          setState(() => _noteQuery = '');
                        },
                      )
                    : null,
              ),
            ),
          ),
        ],
        const SizedBox(height: Gap.md),
        if (notes.isEmpty)
          _EmptyPanel(
            icon: Icons.description_outlined,
            title: '还没有速记或提纲',
            subtitle: '记录课堂重点，或粘贴整理后的 Markdown 复习提纲。',
            actionLabel: '写第一篇速记',
            onAction: () => _openNoteEditor(subject),
          )
        else if (visibleNotes.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(Gap.xl),
              child: Center(
                child: Text(
                  '没有找到包含「$_noteQuery」的速记',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
            ),
          )
        else
          for (final note in visibleNotes) ...[
            Card(
              child: InkWell(
                borderRadius: BorderRadius.circular(AppRadius.md),
                onTap: () => _openNoteEditor(subject, existing: note),
                child: Padding(
                  padding: const EdgeInsets.all(Gap.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (note.isPinned) ...[
                            Icon(Icons.push_pin, size: 15, color: cs.primary),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: Text(
                              note.title,
                              style: const TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          IconButton(
                            tooltip: '用这篇速记 AI 出题',
                            icon: Icon(
                              Icons.auto_awesome_outlined,
                              size: 17,
                              color: cs.primary,
                            ),
                            onPressed: () => AiQuizGenerateSheet.show(
                              context,
                              subjectId: subject.id,
                              subjectName: subject.name,
                              notes: notes,
                              initialNoteId: note.id,
                            ),
                          ),
                          IconButton(
                            tooltip: '删除速记',
                            icon: Icon(
                              Icons.delete_outline,
                              size: 18,
                              color: cs.onSurfaceVariant,
                            ),
                            onPressed: () => _deleteNoteWithUndo(subject, note),
                          ),
                        ],
                      ),
                      if (stripMarkdownPreview(note.markdown).isNotEmpty) ...[
                        const SizedBox(height: Gap.xs),
                        Text(
                          stripMarkdownPreview(note.markdown),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            height: 1.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: Gap.sm),
          ],
      ],
    );
  }

  Widget _buildQuizTab(
    BuildContext context,
    Subject subject,
    List<CourseNote> notes,
    List<QuizQuestion> questions,
    SubjectSummary summary,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final ws = context.watch<WorkspaceProvider>();
    final attempts = ws.attemptsForSubject(subject.id);
    final now = DateTime.now().toUtc();
    var dueReviewCount = 0;
    var masteredCount = 0;
    for (final q in questions) {
      final a = attempts[q.id];
      if (a == null) continue;
      if (a.isDueForReview(now)) {
        dueReviewCount++;
      } else if (a.masteryTier(now) == QuizMasteryTier.mastered) {
        masteredCount++;
      }
    }
    final chapters = questions.map((q) => q.chapter).toSet().toList();

    return ListView(
      key: const ValueKey('tab-quiz'),
      padding: const EdgeInsets.all(Gap.xl),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(Gap.xl),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: Gap.xl,
                  runSpacing: Gap.md,
                  children: [
                    _MetricBox(
                      label: '总题量',
                      value: '${summary.quizCount}',
                      color: cs.primary,
                    ),
                    _MetricBox(
                      label: '待攻克错题',
                      value: '${summary.wrongQuizCount}',
                      color: summary.wrongQuizCount > 0
                          ? wsColors.urgent
                          : wsColors.done,
                    ),
                    _MetricBox(
                      label: '到期复习',
                      value: '$dueReviewCount',
                      color: dueReviewCount > 0 ? wsColors.exam : wsColors.done,
                    ),
                    _MetricBox(
                      label: '已掌握',
                      value: '$masteredCount',
                      color: wsColors.done,
                    ),
                    _MetricBox(
                      label: '章节数',
                      value: '${chapters.length}',
                      color: cs.onSurface,
                    ),
                  ],
                ),
                const SizedBox(height: Gap.lg),
                Wrap(
                  spacing: Gap.sm,
                  runSpacing: Gap.sm,
                  children: [
                    FilledButton.icon(
                      onPressed: questions.isEmpty
                          ? null
                          : () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => QuizSessionPage(
                                  subjectId: subject.id,
                                  subjectName: subject.name,
                                ),
                              ),
                            ),
                      icon: const Icon(Icons.play_arrow_rounded, size: 20),
                      label: Text(
                        dueReviewCount > 0
                            ? '智能刷题 (待复习 $dueReviewCount)'
                            : '开始刷题',
                      ),
                    ),
                    if (summary.wrongQuizCount > 0)
                      FilledButton.tonalIcon(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => QuizSessionPage(
                              subjectId: subject.id,
                              subjectName: subject.name,
                              wrongOnly: true,
                            ),
                          ),
                        ),
                        icon: Icon(
                          Icons.bolt_outlined,
                          size: 18,
                          color: wsColors.urgent,
                        ),
                        label: Text('刷错题 (${summary.wrongQuizCount})'),
                      ),
                    FilledButton.tonalIcon(
                      onPressed: () => AiQuizGenerateSheet.show(
                        context,
                        subjectId: subject.id,
                        subjectName: subject.name,
                        notes: notes,
                      ),
                      icon: Icon(
                        Icons.auto_awesome,
                        size: 17,
                        color: cs.primary,
                      ),
                      label: const Text('AI 提纲出题'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _showImportQuizDialog(subject),
                      icon: const Icon(Icons.upload_file_outlined, size: 18),
                      label: const Text('导入 JSON/TSV 题库'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _showQuestionEditorDialog(subject),
                      icon: const Icon(Icons.add_circle_outline, size: 18),
                      label: const Text('手动添题'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (chapters.isNotEmpty) ...[
          const SizedBox(height: Gap.lg),
          Text(
            '按章节练习',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Gap.sm),
          for (final chapter in chapters) ...[
            Card(
              child: ListTile(
                title: Text(chapter),
                subtitle: Text(
                  '${questions.where((q) => q.chapter == chapter).length} 道题',
                  style: const TextStyle(fontFeatures: tabularFigureFeatures),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => QuizSessionPage(
                      subjectId: subject.id,
                      subjectName: subject.name,
                      initialChapter: chapter,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: Gap.sm),
          ],
        ],
        if (questions.isNotEmpty) ...[
          const SizedBox(height: Gap.lg),
          ..._buildQuestionBankBrowser(context, subject, questions),
        ],
      ],
    );
  }

  List<Widget> _buildQuestionBankBrowser(
    BuildContext context,
    Subject subject,
    List<QuizQuestion> questions,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final lowerQuery = _quizQuery.trim().toLowerCase();
    final filtered = questions.where((q) {
      if (_quizKindFilter != null && q.kind != _quizKindFilter) return false;
      if (lowerQuery.isEmpty) return true;
      return q.stem.toLowerCase().contains(lowerQuery) ||
          q.chapter.toLowerCase().contains(lowerQuery) ||
          q.answer.toLowerCase().contains(lowerQuery) ||
          q.explanation.toLowerCase().contains(lowerQuery);
    }).toList();

    return [
      Row(
        children: [
          Expanded(
            child: Text(
              '题库管理（${filtered.length} / ${questions.length} 题）',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
                fontFeatures: tabularFigureFeatures,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: Gap.sm),
      Semantics(
        label: '搜索本课程题库',
        child: TextField(
          controller: _quizSearchCtrl,
          onChanged: (v) => setState(() => _quizQuery = v),
          decoration: InputDecoration(
            hintText: '搜索题干、章节、答案或解析…',
            prefixIcon: const Icon(Icons.search, size: 18),
            isDense: true,
            suffixIcon: _quizQuery.isNotEmpty
                ? IconButton(
                    tooltip: '清空搜索',
                    icon: const Icon(Icons.close, size: 16),
                    onPressed: () {
                      _quizSearchCtrl.clear();
                      setState(() => _quizQuery = '');
                    },
                  )
                : null,
          ),
        ),
      ),
      const SizedBox(height: Gap.sm),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          ChoiceChip(
            label: const Text('全部', style: TextStyle(fontSize: 12)),
            visualDensity: VisualDensity.compact,
            selected: _quizKindFilter == null,
            onSelected: (_) => setState(() => _quizKindFilter = null),
          ),
          for (final kind in QuizQuestionKind.values)
            ChoiceChip(
              label: Text(kind.label, style: const TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              selected: _quizKindFilter == kind,
              onSelected: (sel) =>
                  setState(() => _quizKindFilter = sel ? kind : null),
            ),
        ],
      ),
      const SizedBox(height: Gap.sm),
      if (filtered.isEmpty)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(Gap.xl),
            child: Center(
              child: Text(
                '没有符合筛选条件的题目',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          ),
        )
      else
        for (final q in filtered) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.sm, Gap.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          q.kind.label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: cs.primary,
                          ),
                        ),
                      ),
                      Builder(
                        builder: (context) {
                          final attempt = context
                              .watch<WorkspaceProvider>()
                              .attemptsForSubject(subject.id)[q.id];
                          if (attempt == null) return const SizedBox.shrink();
                          final tier = attempt.masteryTier();
                          final (label, fg, bg) = switch (tier) {
                            QuizMasteryTier.wrong => (
                              '错 ${attempt.wrongCount} 次',
                              wsColors.urgent,
                              wsColors.urgentBg,
                            ),
                            QuizMasteryTier.due => (
                              '待复习',
                              wsColors.exam,
                              wsColors.examBg,
                            ),
                            QuizMasteryTier.learning => (
                              '巩固中',
                              cs.primary,
                              cs.primary.withValues(alpha: 0.10),
                            ),
                            QuizMasteryTier.mastered => (
                              '已掌握',
                              wsColors.done,
                              wsColors.doneBg,
                            ),
                          };
                          return Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: bg,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: fg,
                                  fontFeatures: tabularFigureFeatures,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          q.chapter,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '编辑题目',
                        visualDensity: VisualDensity.compact,
                        iconSize: 17,
                        icon: Icon(
                          Icons.edit_outlined,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: () =>
                            _showQuestionEditorDialog(subject, existing: q),
                      ),
                      IconButton(
                        tooltip: '删除题目',
                        visualDensity: VisualDensity.compact,
                        iconSize: 17,
                        icon: Icon(
                          Icons.delete_outline,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: () => _deleteQuestionWithUndo(subject, q),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    q.stem,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '答案：${q.answer}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: wsColors.done,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: Gap.xs),
        ],
    ];
  }
}

/// 支持单选 / 多选 / 判断 / 问答闪卡 4 种题型的手动新增与编辑弹窗。
class _QuizQuestionEditorDialog extends StatefulWidget {
  const _QuizQuestionEditorDialog({
    required this.subjectId,
    required this.onSave,
    this.existing,
  });

  final String subjectId;
  final QuizQuestion? existing;
  final Future<void> Function(QuizQuestion question) onSave;

  @override
  State<_QuizQuestionEditorDialog> createState() =>
      _QuizQuestionEditorDialogState();
}

class _QuizQuestionEditorDialogState extends State<_QuizQuestionEditorDialog> {
  static const List<String> _standardOptionKeys = [
    'A',
    'B',
    'C',
    'D',
    'E',
    'F',
  ];

  late QuizQuestionKind _kind;
  late final TextEditingController _chapterCtrl;
  late final TextEditingController _stemCtrl;
  late final TextEditingController _answerCtrl;
  late final TextEditingController _explanationCtrl;
  late final List<String> _optionKeys;
  late final Map<String, TextEditingController> _optCtrls;
  final Set<String> _selectedKeys = {};
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final ex = widget.existing;
    _kind = ex?.kind ?? QuizQuestionKind.single;
    _chapterCtrl = TextEditingController(text: ex?.chapter ?? '重点复习');
    _stemCtrl = TextEditingController(text: ex?.stem ?? '');
    _answerCtrl = TextEditingController(text: ex?.answer ?? '');
    _explanationCtrl = TextEditingController(text: ex?.explanation ?? '');

    final existingOptKeys = (ex != null &&
            (ex.kind == QuizQuestionKind.single ||
                ex.kind == QuizQuestionKind.multi))
        ? ex.options.keys
              .map((k) => k.trim())
              .where((k) => k.isNotEmpty)
              .toList()
        : const <String>[];
    final usesNonStandardKeys =
        existingOptKeys.isNotEmpty &&
        existingOptKeys.every(
          (k) => !_standardOptionKeys.contains(k.toUpperCase()),
        );
    if (usesNonStandardKeys) {
      _optionKeys = List<String>.from(existingOptKeys);
    } else {
      _optionKeys = ['A', 'B', 'C', 'D'];
      for (final rawKey in existingOptKeys) {
        final key = _standardOptionKeys.contains(rawKey.toUpperCase())
            ? rawKey.toUpperCase()
            : rawKey;
        if (!_optionKeys.contains(key)) {
          _optionKeys.add(key);
        }
      }
    }

    String initialOptionText(String key) {
      if (ex == null) return '';
      if (ex.options.containsKey(key)) return ex.options[key] ?? '';
      for (final entry in ex.options.entries) {
        if (entry.key.trim().toUpperCase() == key.toUpperCase()) {
          return entry.value;
        }
      }
      return '';
    }

    _optCtrls = {
      for (final k in _optionKeys)
        k: TextEditingController(text: initialOptionText(k)),
    };
    if (ex != null && ex.kind != QuizQuestionKind.flashcard) {
      final expected = QuizImportParser.resolveObjectiveExpectedKeys(ex);
      for (final expectedKey in expected) {
        final matched = _optionKeys.firstWhere(
          (k) => k.toUpperCase() == expectedKey.toUpperCase(),
          orElse: () => expectedKey,
        );
        _selectedKeys.add(matched);
      }
    } else if (_kind == QuizQuestionKind.judge) {
      _selectedKeys.add('T');
    } else if (_kind == QuizQuestionKind.single) {
      _selectedKeys.add(_optionKeys.first);
    }
  }

  String? get _nextAddableOptionKey {
    for (final key in _standardOptionKeys) {
      if (!_optionKeys.contains(key)) return key;
    }
    return null;
  }

  void _addOption() {
    final nextKey = _nextAddableOptionKey;
    if (nextKey == null) return;
    setState(() {
      _optionKeys.add(nextKey);
      _optCtrls[nextKey] = TextEditingController();
      _error = null;
    });
  }

  final List<TextEditingController> _retiredCtrls = [];

  void _removeOption(String key) {
    if (_optionKeys.length <= 2) return;
    setState(() {
      _optionKeys.remove(key);
      _selectedKeys.remove(key);
      // UI-03：延迟至 State.dispose() 释放被删除选项的控制器，避免当前帧焦点 TextField UAF
      final removed = _optCtrls.remove(key);
      if (removed != null) {
        _retiredCtrls.add(removed);
      }
      if (_kind == QuizQuestionKind.single && _selectedKeys.isEmpty) {
        _selectedKeys.add(_optionKeys.first);
      }
      _error = null;
    });
  }

  @override
  void dispose() {
    _chapterCtrl.dispose();
    _stemCtrl.dispose();
    _answerCtrl.dispose();
    _explanationCtrl.dispose();
    for (final c in _optCtrls.values) {
      c.dispose();
    }
    for (final c in _retiredCtrls) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final stem = _stemCtrl.text.trim();
    if (stem.isEmpty) {
      setState(() => _error = '请输入题干内容');
      return;
    }

    final options = <String, String>{};
    late String answer;

    switch (_kind) {
      case QuizQuestionKind.flashcard:
        answer = _answerCtrl.text.trim();
        if (answer.isEmpty) {
          setState(() => _error = '请输入参考答案');
          return;
        }
      case QuizQuestionKind.judge:
        options['T'] = '正确';
        options['F'] = '错误';
        answer = _selectedKeys.contains('F') ? 'F' : 'T';
      case QuizQuestionKind.single:
      case QuizQuestionKind.multi:
        for (final key in _optionKeys) {
          final text = _optCtrls[key]?.text.trim() ?? '';
          if (text.isNotEmpty) {
            options[key] = text;
          }
        }
        if (options.length < 2) {
          setState(() => _error = '选择题至少填写 2 个非空选项');
          return;
        }
        final validSelected = _selectedKeys
            .where((k) => options.containsKey(k))
            .toList()
          ..sort((a, b) {
            final ia = _optionKeys.indexOf(a);
            final ib = _optionKeys.indexOf(b);
            if (ia != -1 && ib != -1) return ia.compareTo(ib);
            return a.compareTo(b);
          });
        if (validSelected.isEmpty) {
          setState(() => _error = '请选择至少 1 个正确答案选项');
          return;
        }
        if (_kind == QuizQuestionKind.multi && validSelected.length < 2) {
          setState(() => _error = '多选题请至少选择 2 个正确选项');
          return;
        }
        answer = validSelected.join();
    }

    final chapter = _chapterCtrl.text.trim().isEmpty
        ? '重点复习'
        : _chapterCtrl.text.trim();
    final explanation = _explanationCtrl.text.trim();
    final ex = widget.existing;
    final question = ex != null
        ? ex.copyWith(
            chapter: chapter,
            kind: _kind,
            stem: stem,
            options: options,
            answer: answer,
            explanation: explanation,
          )
        : QuizQuestion(
            subjectId: widget.subjectId,
            chapter: chapter,
            kind: _kind,
            stem: stem,
            options: options,
            answer: answer,
            explanation: explanation,
          );

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(question);
      if (!mounted) return;
      Navigator.of(context).pop(question);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存题目失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isObjectiveChoice =
        _kind == QuizQuestionKind.single || _kind == QuizQuestionKind.multi;

    return AlertDialog(
      title: Text(widget.existing == null ? '手动添加题目' : '编辑题目'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final kind in QuizQuestionKind.values)
                    ChoiceChip(
                      label: Text(kind.label, style: const TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                      selected: _kind == kind,
                      onSelected: _saving
                          ? null
                          : (_) {
                              setState(() {
                                _kind = kind;
                                _error = null;
                                if (kind == QuizQuestionKind.judge) {
                                  _selectedKeys
                                    ..clear()
                                    ..add('T');
                                } else if (kind == QuizQuestionKind.single &&
                                    (_selectedKeys.length != 1 ||
                                        !_optionKeys.contains(
                                          _selectedKeys.first,
                                        ))) {
                                  _selectedKeys
                                    ..clear()
                                    ..add(_optionKeys.first);
                                } else if (kind == QuizQuestionKind.multi) {
                                  _selectedKeys.removeWhere(
                                    (k) => !_optionKeys.contains(k),
                                  );
                                }
                              });
                            },
                    ),
                ],
              ),
              const SizedBox(height: Gap.md),
              TextField(
                controller: _chapterCtrl,
                decoration: const InputDecoration(
                  labelText: '章节 / 分组',
                  isDense: true,
                ),
              ),
              const SizedBox(height: Gap.md),
              TextField(
                controller: _stemCtrl,
                maxLines: 3,
                minLines: 2,
                decoration: InputDecoration(
                  labelText: _kind == QuizQuestionKind.flashcard
                      ? '问题 / 名词 *'
                      : '题干内容 *',
                  hintText: '输入清晰的题干或提问',
                ),
              ),
              const SizedBox(height: Gap.md),
              if (isObjectiveChoice) ...[
                for (var i = 0; i < _optionKeys.length; i++) ...[
                  Builder(
                    builder: (context) {
                      final key = _optionKeys[i];
                      final canRemove =
                          _optionKeys.length > 2 &&
                          i == _optionKeys.length - 1;
                      return TextField(
                        controller: _optCtrls[key],
                        decoration: InputDecoration(
                          labelText: '选项 $key${i < 2 ? ' *' : ''}',
                          isDense: true,
                          suffixIcon: canRemove
                              ? IconButton(
                                  tooltip: '移除选项 $key',
                                  icon: const Icon(
                                    Icons.remove_circle_outline,
                                    size: 18,
                                  ),
                                  onPressed: _saving
                                      ? null
                                      : () => _removeOption(key),
                                )
                              : null,
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: Gap.sm),
                ],
                if (_nextAddableOptionKey != null) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _saving ? null : _addOption,
                      icon: const Icon(Icons.add, size: 16),
                      label: Text('添加选项 $_nextAddableOptionKey'),
                    ),
                  ),
                  const SizedBox(height: Gap.xs),
                ] else
                  const SizedBox(height: Gap.xs),
                Text(
                  _kind == QuizQuestionKind.multi ? '正确答案（可多选）' : '正确答案',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final key in _optionKeys)
                      FilterChip(
                        label: Text(key),
                        selected: _selectedKeys.contains(key),
                        onSelected: (sel) {
                          setState(() {
                            if (_kind == QuizQuestionKind.single) {
                              _selectedKeys
                                ..clear()
                                ..add(key);
                            } else {
                              if (sel) {
                                _selectedKeys.add(key);
                              } else {
                                _selectedKeys.remove(key);
                              }
                            }
                          });
                        },
                      ),
                  ],
                ),
              ] else if (_kind == QuizQuestionKind.judge) ...[
                Text(
                  '正确答案',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'T', label: Text('正确 (T)')),
                    ButtonSegment(value: 'F', label: Text('错误 (F)')),
                  ],
                  selected: {_selectedKeys.contains('F') ? 'F' : 'T'},
                  onSelectionChanged: (v) {
                    setState(() {
                      _selectedKeys
                        ..clear()
                        ..add(v.first);
                    });
                  },
                ),
              ] else ...[
                TextField(
                  controller: _answerCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '参考答案 *',
                    hintText: '输入背诵要点或完整解答',
                  ),
                ),
              ],
              const SizedBox(height: Gap.md),
              TextField(
                controller: _explanationCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: '答案解析（可选）',
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: Gap.sm),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(fontSize: 12.5, color: cs.error),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          child: Text(
            _saving ? '保存中…' : (widget.existing == null ? '添加题目' : '保存修改'),
          ),
        ),
      ],
    );
  }
}

/// 删除 DDL / 考试后提供 4 秒「撤销」浮层，防止桌面误触丢失任务。
Future<void> deleteTaskEventWithUndo(
  BuildContext context,
  WorkspaceProvider ws,
  TaskEvent task,
) async {
  await ws.deleteTaskEvent(task.id);
  if (!context.mounted) return;
  AppToast.show(
    context,
    '已删除「${task.title}」',
    actionLabel: '撤销',
    onAction: () => ws.saveTaskEvent(task),
    duration: const Duration(milliseconds: 4000),
  );
}

/// 复用的 DDL / 考试倒计时行卡片（课程空间与「今日总览」共用同一套语义视觉）。
class TaskEventRowCard extends StatefulWidget {
  const TaskEventRowCard({
    super.key,
    required this.event,
    required this.onToggleDone,
    required this.onTap,
    required this.onDelete,
    this.subjectName,
    this.subjectColor,
    this.compact = false,
  });

  final TaskEvent event;
  final VoidCallback onToggleDone;
  final VoidCallback onTap;
  final VoidCallback onDelete;
  final String? subjectName;
  final Color? subjectColor;
  final bool compact;

  @override
  State<TaskEventRowCard> createState() => _TaskEventRowCardState();
}

class _TaskEventRowCardState extends State<TaskEventRowCard> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final desktop = isDesktopSize(MediaQuery.sizeOf(context));
    final event = widget.event;
    final compact = widget.compact;
    final now = DateTime.now();
    final diff = event.dueAt.difference(now);
    final calendarDays = calendarDayDiff(now, event.dueAt);
    final isOverdue = !event.isDone && diff.isNegative;
    final isUrgent =
        !event.isDone && !isOverdue && (calendarDays <= 1 || diff.inHours <= 48);
    final isExam = event.kind == TaskEventKind.exam;

    final countdown = formatTaskCountdown(
      event.dueAt,
      now: now,
      isDone: event.isDone,
    );

    final badgeColor = event.isDone
        ? ws.done
        : (isOverdue || isUrgent)
        ? ws.urgent
        : (isExam ? ws.exam : cs.onSurfaceVariant);
    final badgeBg = event.isDone
        ? ws.doneBg
        : (isOverdue || isUrgent)
        ? ws.urgentBg
        : (isExam ? ws.examBg : cs.surfaceContainerLow);

    return SpringTapScale(
      pressedScale: 0.988,
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (f) {
          if (mounted && _focused != f) setState(() => _focused = f);
        },
        child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Card(
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: widget.onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Gap.md,
              vertical: Gap.md,
            ),
            child: Row(
              children: [
                Semantics(
                  label:
                      '${event.isDone ? '标记未完成' : '标记已完成'}：${event.title}',
                  child: Checkbox(
                    value: event.isDone,
                    onChanged: (_) => widget.onToggleDone(),
                    shape: const CircleBorder(),
                  ),
                ),
                const SizedBox(width: Gap.xs),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (isExam) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: ws.examBg,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                '考试',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: ws.exam,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: Text(
                              event.title,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                decoration: event.isDone
                                    ? TextDecoration.lineThrough
                                    : null,
                                color: event.isDone
                                    ? cs.onSurfaceVariant
                                    : cs.onSurface,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Wrap(
                        spacing: Gap.sm,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            DateFormat('M/d HH:mm').format(event.dueAt),
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                          if (widget.subjectName != null &&
                              widget.subjectName!.isNotEmpty)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: widget.subjectColor ?? cs.primary,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    widget.subjectName!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          if (event.location.isNotEmpty)
                            Text(
                              '@${event.location}',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          if (compact)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: badgeBg,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                countdown,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: badgeColor,
                                  fontFeatures: tabularFigureFeatures,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (!compact) ...[
                  const SizedBox(width: Gap.sm),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                    child: Text(
                      countdown,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: badgeColor,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  if (desktop)
                    // UI-11：触屏安卓平板与键盘焦点用户均可直接触达删除按钮，不用 IgnorePointer 阻断
                    AnimatedOpacity(
                      opacity:
                          (!DesktopWindowService.isWindowsDesktop ||
                              _hovered ||
                              _focused)
                          ? 1.0
                          : 0.0,
                      duration: AppMotion.duration(
                        context,
                        AppMotion.fastEffectsDuration,
                      ),
                      curve: AppMotion.fastEffectsCurve,
                      child: IconButton(
                        tooltip: '删除',
                        constraints: BoxConstraints.tightFor(
                          width: DesktopWindowService.isWindowsDesktop ? 28 : 48,
                          height: DesktopWindowService.isWindowsDesktop ? 28 : 48,
                        ),
                        padding: EdgeInsets.zero,
                        icon: Icon(
                          Icons.close,
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: widget.onDelete,
                      ),
                    )
                  else
                    IconButton(
                      tooltip: '删除',
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      icon: Icon(
                        Icons.close,
                        size: 16,
                        color: cs.onSurfaceVariant,
                      ),
                      onPressed: widget.onDelete,
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
      ),
      ),
    );
  }
}

class _MetricBox extends StatelessWidget {
  const _MetricBox({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: TextStyle(
            fontSize: 26,
            fontWeight: FontWeight.w700,
            color: color,
            fontFeatures: tabularFigureFeatures,
            height: 1.1,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _EmptyPanel extends StatelessWidget {
  const _EmptyPanel({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Gap.xxl),
        child: Column(
          children: [
            Icon(
              icon,
              size: 40,
              color: cs.onSurfaceVariant.withValues(alpha: 0.55),
            ),
            const SizedBox(height: Gap.md),
            Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: Gap.xs),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Gap.lg),
            FilledButton.tonal(onPressed: onAction, child: Text(actionLabel)),
          ],
        ),
      ),
    );
  }
}

/// 桌面与手机共用的利落下划线分页项（替代厚重胶囊按钮）。
class _UnderlineTabItem extends StatelessWidget {
  const _UnderlineTabItem({
    required this.label,
    required this.selected,
    required this.centered,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool centered;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: ExcludeSemantics(
        child: SpringTapScale(
          pressedScale: 0.96,
          child: InkWell(
            onTap: onTap,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
            child: AnimatedContainer(
              duration: AppMotion.duration(
                context,
                AppMotion.fastEffectsDuration,
              ),
              curve: AppMotion.fastEffectsCurve,
              height: 36,
              alignment: centered ? Alignment.center : Alignment.centerLeft,
              padding: EdgeInsets.symmetric(horizontal: centered ? 4 : 6),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color: selected ? cs.primary : Colors.transparent,
                    width: 2,
                  ),
                ),
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: centered ? 12.5 : 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? cs.onSurface : cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
