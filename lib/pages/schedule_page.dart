import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/workspace/workspace_models.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/ocr_import_helper.dart';
import '../services/wakeup_bin_import_helper.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import '../widgets/ai_assistant_sheet.dart';
import '../widgets/app_toast.dart';
import '../widgets/desktop_window_bar.dart';
import '../widgets/today_courses.dart';
import '../widgets/week_grid.dart';
import 'course_edit_page.dart';
import 'desktop/desktop_settings_view.dart';
import 'schedule_set_manage_page.dart';
import 'settings_page.dart';
import 'time_setting_page.dart';
import 'workspace/quiz_session_page.dart';
import 'workspace/subject_space_view.dart';
import 'workspace/task_event_sheet.dart';

class SchedulePage extends StatefulWidget {
  const SchedulePage({
    super.key,
    this.onOpenSubject,
    this.onOpenSettingsTab,
    this.onOpenAiAssistant,
  });

  final ValueChanged<String>? onOpenSubject;
  final ValueChanged<DesktopSettingsTab>? onOpenSettingsTab;
  final VoidCallback? onOpenAiAssistant;

  @override
  State<SchedulePage> createState() => _SchedulePageState();
}

class _SchedulePageState extends State<SchedulePage> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late final PageController _pageController;
  late final ScrollController _weekScrollController;
  String? _scheduleContextSignature;

  static const double _weekChipExtent = 42.0;

  // 桌面端右侧检查器（Inspector）：选中课程显示详情与快捷入口，未选中时展示近期 DDL
  String? _selectedCourseId;
  bool _showInspector = true;

  @override
  void initState() {
    super.initState();
    final viewedWeek = context.read<ScheduleProvider>().viewedWeek;
    _pageController = PageController(initialPage: viewedWeek - 1);
    _weekScrollController = ScrollController(
      initialScrollOffset: ((viewedWeek - 1) * _weekChipExtent).clamp(
        0.0,
        double.infinity,
      ),
    );
  }

  @override
  void dispose() {
    _pageController.dispose();
    _weekScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScheduleProvider>();

    if (!provider.initialized) {
      if (provider.loadError != null) {
        return Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.storage_outlined,
                    size: 36,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    provider.loadError!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.tonalIcon(
                    onPressed: provider.loadData,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('重试加载本地课表'),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    _syncPageWithScheduleContext(provider);
    final viewedWeek = provider.viewedWeek;
    final actualTeachingWeek = provider.actualTeachingWeek;
    final viewedMonday = provider.semesterStart.add(
      Duration(days: (viewedWeek - 1) * 7),
    );
    final screenWide = isDesktopLayout(MediaQuery.sizeOf(context).width);

    if (screenWide) {
      return _buildDesktopSchedule(
        context,
        provider: provider,
        viewedWeek: viewedWeek,
        actualTeachingWeek: actualTeachingWeek,
        viewedMonday: viewedMonday,
      );
    }

    return _buildMobileSchedule(
      context,
      provider: provider,
      viewedWeek: viewedWeek,
      actualTeachingWeek: actualTeachingWeek,
      viewedMonday: viewedMonday,
    );
  }

  Future<void> _showCourseContextMenu(
    BuildContext context,
    ScheduleProvider provider,
    Course course,
    Offset globalPosition,
  ) async {
    setState(() {
      _selectedCourseId = course.id;
    });
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final cs = Theme.of(context).colorScheme;
    final ws = context.read<WorkspaceProvider>();
    final summary =
        ws.findSummaryById(course.subjectId) ??
        ws.findSummaryByName(course.name);

    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (summary != null && widget.onOpenSubject != null)
          const PopupMenuItem<String>(
            value: 'space',
            height: 36,
            child: Row(
              children: [
                Icon(Icons.auto_stories_outlined, size: 16),
                SizedBox(width: 8),
                Text('进入课程空间', style: TextStyle(fontSize: 13)),
              ],
            ),
          ),
        const PopupMenuItem<String>(
          value: 'edit',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.edit_outlined, size: 16),
              SizedBox(width: 8),
              Text('编辑排课', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'copy',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.copy_outlined, size: 16),
              SizedBox(width: 8),
              Text('复制排课', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
        const PopupMenuDivider(height: 6),
        PopupMenuItem<String>(
          value: 'delete',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.delete_outline, size: 16, color: cs.error),
              const SizedBox(width: 8),
              Text(
                '删除排课',
                style: TextStyle(fontSize: 13, color: cs.error),
              ),
            ],
          ),
        ),
      ],
    );

    if (!context.mounted || action == null) return;
    switch (action) {
      case 'space':
        if (summary != null) widget.onOpenSubject?.call(summary.subject.id);
      case 'edit':
        await CourseEditBottomSheet.show(context, course: course);
      case 'copy':
        final cloned = course.copyWith(
          id: const Uuid().v4(),
          name: '${course.name}（副本）',
        );
        await provider.addCourse(cloned);
        if (context.mounted) {
          AppToast.show(context, '已复制排课「${course.name}」');
        }
      case 'delete':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('删除排课'),
            content: Text('确定删除「${course.name}」这一节排课吗？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: TextButton.styleFrom(foregroundColor: cs.error),
                child: const Text('删除'),
              ),
            ],
          ),
        );
        if (ok == true) {
          await provider.deleteCourse(course.id);
          if (mounted) {
            setState(() {
              if (_selectedCourseId == course.id) _selectedCourseId = null;
            });
          }
          if (context.mounted) {
            AppToast.show(context, '已删除排课「${course.name}」');
          }
        }
    }
  }

  /// Windows 桌面端：单行 48px Notion Calendar 顶栏 + 锐利网格 + 可折叠右侧 Inspector
  Widget _buildDesktopSchedule(
    BuildContext context, {
    required ScheduleProvider provider,
    required int viewedWeek,
    required int? actualTeachingWeek,
    required DateTime viewedMonday,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    Course? selectedCourse;
    if (_selectedCourseId != null) {
      for (final c in provider.courses) {
        if (c.id == _selectedCourseId) {
          selectedCourse = c;
          break;
        }
      }
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final canFitInspector = constraints.maxWidth >= 780;
        final inspectorVisible = _showInspector && canFitInspector;

        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.bracketLeft, control: true):
                () {
                  if (viewedWeek > 1) _goToWeek(provider, viewedWeek - 1);
                },
            const SingleActivator(LogicalKeyboardKey.bracketRight, control: true):
                () {
                  if (viewedWeek < maxWeekCount) {
                    _goToWeek(provider, viewedWeek + 1);
                  }
                },
            const SingleActivator(LogicalKeyboardKey.keyT, control: true): () {
              if (actualTeachingWeek != null) {
                _goToWeek(provider, actualTeachingWeek);
              }
            },
            const SingleActivator(LogicalKeyboardKey.keyB, control: true): () {
              setState(() => _showInspector = !_showInspector);
            },
          },
          child: Column(
          children: [
            // 44px 融合式桌面工具栏（含窗口拖拽区与 Windows 11 控制键）
            DesktopHeaderBar(
              leading: [
                Text(
                  '第 $viewedWeek 周',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
                const SizedBox(width: Gap.sm),
                Text(
                  _formatWeekRange(viewedMonday),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
                const SizedBox(width: Gap.md),

                // 紧凑周切换簇：[ < | 今天 | > ]
                Container(
                  height: 28,
                  decoration: BoxDecoration(
                    color: wsColors.cardBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: wsColors.subtleBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ToolbarSegmentBtn(
                        tooltip: '上一周',
                        onTap: viewedWeek > 1
                            ? () => _goToWeek(provider, viewedWeek - 1)
                            : null,
                        child: const Icon(Icons.chevron_left, size: 16),
                      ),
                      Container(
                        width: 0.75,
                        height: 16,
                        color: wsColors.subtleBorder,
                      ),
                      _ToolbarSegmentBtn(
                        tooltip: actualTeachingWeek == viewedWeek
                            ? '当前已是本周'
                            : '回到当前教学周',
                        onTap: (actualTeachingWeek != null &&
                                actualTeachingWeek != viewedWeek)
                            ? () => _goToWeek(provider, actualTeachingWeek)
                            : null,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Text(
                          actualTeachingWeek == viewedWeek ? '本周' : '回本周',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: actualTeachingWeek == viewedWeek
                                ? cs.onSurfaceVariant
                                : cs.primary,
                          ),
                        ),
                      ),
                      Container(
                        width: 0.75,
                        height: 16,
                        color: wsColors.subtleBorder,
                      ),
                      _ToolbarSegmentBtn(
                        tooltip: '下一周',
                        onTap: viewedWeek < maxWeekCount
                            ? () => _goToWeek(provider, viewedWeek + 1)
                            : null,
                        child: const Icon(Icons.chevron_right, size: 16),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Gap.xs),

                // 快速跳周下拉
                PopupMenuButton<int>(
                  tooltip: '跳转至指定周',
                  onSelected: (w) => _goToWeek(provider, w),
                  itemBuilder: (_) => [
                    for (int w = 1; w <= maxWeekCount; w++)
                      PopupMenuItem<int>(
                        value: w,
                        height: 34,
                        child: Row(
                          children: [
                            SizedBox(
                              width: 18,
                              child: w == viewedWeek
                                  ? Icon(
                                      Icons.check,
                                      size: 15,
                                      color: cs.primary,
                                    )
                                  : null,
                            ),
                            Text(
                              '第 $w 周',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: w == viewedWeek
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                            if (w == actualTeachingWeek) ...[
                              const SizedBox(width: 8),
                              Text(
                                '本周',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: cs.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                  child: Container(
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: wsColors.subtleBorder,
                        width: 0.75,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '选周',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.keyboard_arrow_down,
                          size: 15,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              trailing: [
                _DesktopGhostButton(
                  icon: Icons.schedule_outlined,
                  label: '时间表',
                  onTap: () {
                    if (widget.onOpenSettingsTab != null) {
                      widget.onOpenSettingsTab!(DesktopSettingsTab.timetable);
                    } else {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const TimeSettingPage(),
                        ),
                      );
                    }
                  },
                ),
                const SizedBox(width: 2),
                _DesktopGhostButton(
                  icon: Icons.document_scanner_outlined,
                  label: 'AI 识图',
                  onTap: () {
                    final settings = context.read<SettingsProvider>();
                    OcrImportHelper.importFromOcr(context, provider, settings);
                  },
                ),
                const SizedBox(width: 2),
                _DesktopGhostButton(
                  icon: Icons.layers_outlined,
                  label: '学期管理',
                  onTap: () {
                    if (widget.onOpenSettingsTab != null) {
                      widget.onOpenSettingsTab!(DesktopSettingsTab.semesters);
                    } else {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const ScheduleSetManagePage(),
                        ),
                      );
                    }
                  },
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: 28,
                  child: FilledButton.icon(
                    onPressed: () => CourseEditBottomSheet.show(context),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      textStyle: AppTypography.uiStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    icon: const Icon(Icons.add, size: 14),
                    label: const Text('新建课程'),
                  ),
                ),
                if (canFitInspector) ...[
                  const SizedBox(width: 2),
                  IconButton(
                    tooltip: _showInspector ? '收起右侧边栏' : '展开右侧边栏',
                    visualDensity: VisualDensity.compact,
                    iconSize: 17,
                    color: _showInspector ? cs.primary : cs.onSurfaceVariant,
                    icon: const Icon(Icons.view_sidebar_outlined),
                    onPressed: () =>
                        setState(() => _showInspector = !_showInspector),
                  ),
                ],
              ],
            ),

            // 课表主体 + 可折叠右侧 Inspector
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: PageView.builder(
                      controller: _pageController,
                      itemCount: maxWeekCount,
                      onPageChanged: (index) {
                        provider.setWeek(index + 1);
                        _syncWeekScroll(index + 1);
                      },
                      itemBuilder: (context, index) => WeekGrid(
                        week: index + 1,
                        selectedCourseId: _selectedCourseId,
                        onSelectCourse: (course) {
                          setState(() {
                            _selectedCourseId = course.id;
                            _showInspector = true;
                          });
                        },
                        onSecondaryTapCourse: (course, pos) =>
                            _showCourseContextMenu(
                              context,
                              provider,
                              course,
                              pos,
                            ),
                      ),
                    ),
                  ),
                  if (inspectorVisible) ...[
                    VerticalDivider(width: 1, color: wsColors.subtleBorder),
                    SizedBox(
                      width: 288,
                      child: _DesktopScheduleInspector(
                        course: selectedCourse,
                        provider: provider,
                        onClearSelection: () =>
                            setState(() => _selectedCourseId = null),
                        onOpenSubject: widget.onOpenSubject,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          ),
        );
      },
    );
  }

  /// Android 手机端：简洁 AppBar + 周次滑条 + 全屏横滑课表
  Widget _buildMobileSchedule(
    BuildContext context, {
    required ScheduleProvider provider,
    required int viewedWeek,
    required int? actualTeachingWeek,
    required DateTime viewedMonday,
  }) {
    return Scaffold(
      key: _scaffoldKey,
      appBar: AppBar(
        centerTitle: false,
        titleSpacing: 16,
        title: _ScheduleTitle(
          provider: provider,
          subtitle: '第$viewedWeek周 · ${_formatWeekRange(viewedMonday)}',
        ),
        actions: [
          IconButton(
            icon: Icon(
              Icons.auto_awesome_outlined,
              color: Theme.of(context).colorScheme.primary,
            ),
            tooltip: 'AI 助手',
            onPressed: widget.onOpenAiAssistant ??
                () => AiAssistantSheet.show(
                  context,
                  onOpenAiSettings: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const SettingsPage()),
                  ),
                ),
          ),
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: '添加课程',
            onPressed: () => CourseEditBottomSheet.show(context),
          ),
          if (actualTeachingWeek != null && actualTeachingWeek != viewedWeek)
            IconButton(
              icon: const Icon(Icons.today_outlined),
              tooltip: '回到当前教学周',
              onPressed: () => _goToWeek(provider, actualTeachingWeek),
            ),
          PopupMenuButton<String>(
            tooltip: '更多操作',
            onSelected: (value) => _handleMenuSelection(value, provider),
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'today_courses',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.today_outlined),
                  title: Text('今日课程'),
                ),
              ),
              PopupMenuDivider(),
              PopupMenuItem(
                value: 'import_wakeup_bin',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.file_open_outlined),
                  title: Text('导入 WakeUp 课表 (.bin)'),
                ),
              ),
              PopupMenuItem(
                value: 'import_ocr',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.document_scanner_outlined),
                  title: Text('AI 识图导入课表'),
                ),
              ),
              PopupMenuDivider(),
              PopupMenuItem(
                value: 'time',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.schedule_outlined),
                  title: Text('时间设置'),
                ),
              ),
              PopupMenuItem(
                value: 'manage_sets',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.layers_outlined),
                  title: Text('管理课表集'),
                ),
              ),
              PopupMenuItem(
                value: 'settings',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.settings_outlined),
                  title: Text('设置'),
                ),
              ),
            ],
          ),
        ],
      ),
      endDrawer: Drawer(
        child: SafeArea(
          child: Column(
            children: [
              Container(
                height: 52,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: Theme.of(context).dividerColor),
                  ),
                ),
                child: Row(
                  children: [
                    const Text(
                      '今日课程',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              const Expanded(child: TodayCourses()),
            ],
          ),
        ),
      ),
      body: Column(
        children: [
          _WeekSelector(
            viewedWeek: viewedWeek,
            actualTeachingWeek: actualTeachingWeek,
            controller: _weekScrollController,
            onSelected: (week) => _goToWeek(provider, week),
          ),
          Expanded(
            child: PageView.builder(
              controller: _pageController,
              itemCount: maxWeekCount,
              onPageChanged: (index) {
                provider.setWeek(index + 1);
                _syncWeekScroll(index + 1);
              },
              itemBuilder: (context, index) => WeekGrid(week: index + 1),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _handleMenuSelection(
    String value,
    ScheduleProvider provider,
  ) async {
    switch (value) {
      case 'today_courses':
        _scaffoldKey.currentState?.openEndDrawer();
        return;
      case 'import_wakeup_bin':
        await WakeupBinImportHelper.importFromWakeupBin(context, provider);
        return;
      case 'import_ocr':
        if (!mounted) return;
        final settings = context.read<SettingsProvider>();
        await OcrImportHelper.importFromOcr(context, provider, settings);
        return;
      case 'time':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const TimeSettingPage()),
        );
        return;
      case 'settings':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const SettingsPage()),
        );
        return;
      case 'manage_sets':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const ScheduleSetManagePage()),
        );
        return;
    }
  }

  void _goToWeek(ScheduleProvider provider, int week) {
    final targetWeek = week.clamp(1, maxWeekCount);
    provider.setWeek(targetWeek);
    if (_pageController.hasClients) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _pageController.jumpToPage(targetWeek - 1);
      } else {
        _pageController.animateToPage(
          targetWeek - 1,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    }
    _syncWeekScroll(targetWeek);
  }

  void _syncWeekScroll(int week) {
    if (!_weekScrollController.hasClients) return;
    final maxOffset = _weekScrollController.position.maxScrollExtent;
    final target = ((week - 1) * _weekChipExtent - _weekChipExtent * 2).clamp(
      0.0,
      maxOffset,
    );
    if (MediaQuery.disableAnimationsOf(context)) {
      _weekScrollController.jumpTo(target);
    } else {
      _weekScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _syncPageWithScheduleContext(ScheduleProvider provider) {
    final start = provider.semesterStart;
    final signature =
        '${provider.activeSetId}|${start.year}-${start.month}-${start.day}';
    if (_scheduleContextSignature == signature) return;

    _scheduleContextSignature = signature;
    _selectedCourseId = null;
    final targetWeek = provider.viewedWeek;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scheduleContextSignature != signature) return;
      if (provider.viewedWeek != targetWeek) return;
      if (_pageController.hasClients &&
          _pageController.page?.round() != targetWeek - 1) {
        _pageController.jumpToPage(targetWeek - 1);
      }
      _syncWeekScroll(targetWeek);
    });
  }
}

/// 桌面端右侧停靠检查器：选中课程时展示详情与课程空间入口，否则展示近期 DDL 与考试。
class _DesktopScheduleInspector extends StatelessWidget {
  const _DesktopScheduleInspector({
    required this.course,
    required this.provider,
    required this.onClearSelection,
    this.onOpenSubject,
  });

  final Course? course;
  final ScheduleProvider provider;
  final VoidCallback onClearSelection;
  final ValueChanged<String>? onOpenSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    WorkspaceProvider? ws;
    try {
      ws = context.watch<WorkspaceProvider>();
    } on ProviderNotFoundException {
      ws = null;
    }

    if (course == null) {
      final pending = ws?.pendingTasks ?? const [];
      return Container(
        color: wsColors.sidebarBg.withValues(alpha: 0.5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: ScheduleDim.dayHeaderHeight,
              padding: const EdgeInsets.fromLTRB(Gap.md, 0, Gap.xs, 0),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: wsColors.subtleBorder, width: 0.75),
                ),
              ),
              child: Row(
                children: [
                  Text(
                    '近期 DDL 与考试',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const Spacer(),
                  if (ws != null)
                    IconButton(
                      tooltip: '新建 DDL / 考试',
                      visualDensity: VisualDensity.compact,
                      iconSize: 17,
                      icon: const Icon(Icons.add),
                      onPressed: () async {
                        await TaskEventEditorSheet.show(
                          context,
                          semesterId: provider.activeSetId,
                          subjects: ws!.subjects.map((s) => s.subject).toList(),
                          onSave: ws.saveTaskEvent,
                        );
                      },
                    ),
                ],
              ),
            ),
            Expanded(
              child: pending.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(Gap.lg),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.touch_app_outlined,
                            size: 26,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                          ),
                          const SizedBox(height: Gap.sm),
                          Text(
                            '点击课表中的任意课程\n可在此查看详情与直达学习空间',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.6,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: Gap.md),
                          Text(
                            '提示：双击空白格可快速新建课程',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                            ),
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(Gap.md),
                      itemCount: pending.length,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: Gap.sm),
                      itemBuilder: (context, index) {
                        final task = pending[index];
                        final subject = ws?.findSummaryById(task.subjectId);
                        return TaskEventRowCard(
                          event: task,
                          subjectName: subject?.subject.name,
                          compact: true,
                          onToggleDone: () => ws!.toggleTaskDone(task),
                          onTap: () async {
                            await TaskEventEditorSheet.show(
                              context,
                              semesterId: provider.activeSetId,
                              subjects: ws!.subjects
                                  .map((s) => s.subject)
                                  .toList(),
                              existing: task,
                              onSave: ws.saveTaskEvent,
                            );
                          },
                          onDelete: () =>
                              deleteTaskEventWithUndo(context, ws!, task),
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    }

    final c = course!;
    final activeWs = ws;
    final summary =
        activeWs?.findSummaryById(c.subjectId) ??
        activeWs?.findSummaryByName(c.name);
    final timeSlots = provider.timeSlots;
    var timeRange = '';
    if (c.startPeriod >= 1 && c.endPeriod <= timeSlots.length) {
      timeRange =
          '${timeSlots[c.startPeriod - 1].startTime} – ${timeSlots[c.endPeriod - 1].endTime}';
    }
    final subjectPendingTasks = (activeWs != null && summary != null)
        ? activeWs
              .tasksForSubject(summary.subject.id)
              .where((t) => !t.isDone)
              .take(3)
              .toList()
        : const <TaskEvent>[];

    return Container(
      color: wsColors.sidebarBg.withValues(alpha: 0.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: ScheduleDim.dayHeaderHeight,
            padding: const EdgeInsets.fromLTRB(Gap.md, 0, Gap.xs, 0),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: wsColors.subtleBorder, width: 0.75),
              ),
            ),
            child: Row(
              children: [
                Text(
                  '课程详情',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '编辑',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () =>
                      CourseEditBottomSheet.show(context, course: c),
                ),
                IconButton(
                  tooltip: '复制',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.copy_outlined),
                  onPressed: () async {
                    final copy = c.copyWith(
                      id: const Uuid().v4(),
                      name: '${c.name}（副本）',
                    );
                    await provider.addCourse(copy);
                    if (context.mounted) {
                      AppToast.show(context, '已复制排课「${c.name}」');
                    }
                  },
                ),
                IconButton(
                  tooltip: '删除',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  color: cs.error,
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('删除课程'),
                        content: Text('确定删除「${c.name}」这一节排课吗？'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('取消'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            style: TextButton.styleFrom(
                              foregroundColor: cs.error,
                            ),
                            child: const Text('删除'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) {
                      onClearSelection();
                      await provider.deleteCourse(c.id);
                      if (context.mounted) {
                        AppToast.show(context, '已删除排课「${c.name}」');
                      }
                    }
                  },
                ),
                IconButton(
                  tooltip: '关闭详情',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.close),
                  onPressed: onClearSelection,
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(Gap.md),
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 4,
                      height: 22,
                      margin: const EdgeInsets.only(top: 2),
                      decoration: BoxDecoration(
                        color: intToColor(c.colorValue),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: Gap.sm),
                    Expanded(
                      child: Text(
                        c.name,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Gap.md),
                _InspectorMetaRow(
                  icon: Icons.access_time_outlined,
                  label:
                      '${weekdayNames[(c.day - 1).clamp(0, 6)]} · 第 ${c.startPeriod}–${c.endPeriod} 节'
                      '${timeRange.isNotEmpty ? '\n$timeRange' : ''}',
                ),
                const SizedBox(height: Gap.sm),
                _InspectorMetaRow(
                  icon: Icons.date_range_outlined,
                  label: c.formattedWeeks,
                ),
                if (c.room.isNotEmpty) ...[
                  const SizedBox(height: Gap.sm),
                  _InspectorMetaRow(
                    icon: Icons.location_on_outlined,
                    label: c.room,
                  ),
                ],
                if (c.teacher.isNotEmpty) ...[
                  const SizedBox(height: Gap.sm),
                  _InspectorMetaRow(
                    icon: Icons.person_outline,
                    label: c.teacher,
                  ),
                ],
                if (c.note.isNotEmpty) ...[
                  const SizedBox(height: Gap.sm),
                  _InspectorMetaRow(icon: Icons.notes_outlined, label: c.note),
                ],
                if (summary != null) ...[
                  const SizedBox(height: Gap.lg),
                  Container(
                    padding: const EdgeInsets.all(Gap.md),
                    decoration: BoxDecoration(
                      color: wsColors.cardBg,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: wsColors.subtleBorder,
                        width: 0.75,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '课程学习空间',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: Gap.sm),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            _MiniStat(
                              label: '待办',
                              value: '${summary.pendingTaskCount}',
                            ),
                            _MiniStat(
                              label: '速记',
                              value: '${summary.noteCount}',
                            ),
                            _MiniStat(
                              label: '题库',
                              value: '${summary.quizCount}',
                            ),
                          ],
                        ),
                        const SizedBox(height: Gap.md),
                        FilledButton.icon(
                          onPressed: () {
                            if (onOpenSubject != null) {
                              onOpenSubject!(summary.subject.id);
                            } else {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => SubjectSpacePage(
                                    subjectId: summary.subject.id,
                                  ),
                                ),
                              );
                            }
                          },
                          icon: const Icon(
                            Icons.auto_stories_outlined,
                            size: 16,
                          ),
                          label: const Text('打开课程专属空间'),
                        ),
                        const SizedBox(height: Gap.sm),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: activeWs == null
                                    ? null
                                    : () async {
                                        final res =
                                            await TaskEventEditorSheet.show(
                                              context,
                                              semesterId: provider.activeSetId,
                                              subjects: activeWs.subjects
                                                  .map((s) => s.subject)
                                                  .toList(),
                                              initialSubjectId:
                                                  summary.subject.id,
                                              onSave: activeWs.saveTaskEvent,
                                            );
                                        if (res != null && context.mounted) {
                                          AppToast.show(
                                            context,
                                            '已添加「${res.title}」',
                                          );
                                        }
                                      },
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 30),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.add_task_outlined,
                                  size: 14,
                                ),
                                label: const Text(
                                  '记 DDL',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                            ),
                            if (summary.wrongQuizCount > 0) ...[
                              const SizedBox(width: Gap.xs),
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => QuizSessionPage(
                                        subjectId: summary.subject.id,
                                        subjectName: summary.subject.name,
                                        wrongOnly: true,
                                      ),
                                    ),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(0, 30),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  icon: Icon(
                                    Icons.bolt_outlined,
                                    size: 14,
                                    color: wsColors.urgent,
                                  ),
                                  label: Text(
                                    '刷错题 (${summary.wrongQuizCount})',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                if (subjectPendingTasks.isNotEmpty && activeWs != null) ...[
                  const SizedBox(height: Gap.lg),
                  Text(
                    '本课程待办',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Gap.xs),
                  for (final task in subjectPendingTasks) ...[
                    TaskEventRowCard(
                      event: task,
                      compact: true,
                      onToggleDone: () => activeWs.toggleTaskDone(task),
                      onTap: () async {
                        await TaskEventEditorSheet.show(
                          context,
                          semesterId: provider.activeSetId,
                          subjects: activeWs.subjects
                              .map((s) => s.subject)
                              .toList(),
                          existing: task,
                          onSave: activeWs.saveTaskEvent,
                        );
                      },
                      onDelete: () =>
                          deleteTaskEventWithUndo(context, activeWs, task),
                    ),
                    const SizedBox(height: Gap.xs),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InspectorMetaRow extends StatelessWidget {
  const _InspectorMetaRow({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 15, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: Gap.sm),
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              height: 1.45,
              color: cs.onSurface,
              fontFeatures: tabularFigureFeatures,
            ),
          ),
        ),
      ],
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            fontFeatures: tabularFigureFeatures,
          ),
        ),
        Text(
          label,
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _ToolbarSegmentBtn extends StatelessWidget {
  const _ToolbarSegmentBtn({
    required this.child,
    required this.tooltip,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(horizontal: 6),
  });

  final Widget child;
  final String tooltip;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(5),
        child: Padding(
          padding: padding,
          child: Center(
            child: Opacity(opacity: onTap == null ? 0.35 : 1, child: child),
          ),
        ),
      ),
    );
  }
}

class _DesktopGhostButton extends StatelessWidget {
  const _DesktopGhostButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: cs.onSurfaceVariant),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: cs.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScheduleTitle extends StatelessWidget {
  const _ScheduleTitle({required this.provider, required this.subtitle});

  final ScheduleProvider provider;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final title = provider.activeSet?.name ?? '简课表';
    final titleContent = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              ],
            ),
          ),
          if (provider.scheduleSets.length > 1) ...[
            const SizedBox(width: 4),
            const Icon(Icons.arrow_drop_down, size: 20),
          ],
        ],
      ),
    );

    if (provider.scheduleSets.length <= 1) return titleContent;

    return PopupMenuButton<String>(
      tooltip: '切换课表集',
      onSelected: (id) => provider.switchSet(id),
      itemBuilder: (context) => provider.scheduleSets.map((set) {
        final selected = set.id == provider.activeSetId;
        return PopupMenuItem(
          value: set.id,
          child: Row(
            children: [
              Icon(
                selected ? Icons.check : Icons.layers_outlined,
                size: 18,
                color: selected
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  set.name,
                  style: TextStyle(
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        );
      }).toList(),
      child: Semantics(
        button: true,
        label: '当前课表集：$title，点击切换',
        child: titleContent,
      ),
    );
  }
}

class _WeekSelector extends StatelessWidget {
  const _WeekSelector({
    required this.viewedWeek,
    required this.actualTeachingWeek,
    required this.controller,
    required this.onSelected,
  });

  final int viewedWeek;
  final int? actualTeachingWeek;
  final ScrollController controller;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(bottom: BorderSide(color: ws.subtleBorder, width: 0.75)),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.chevron_left, size: 20),
            tooltip: '上一周',
            onPressed: viewedWeek > 1 ? () => onSelected(viewedWeek - 1) : null,
          ),
          Expanded(
            child: ListView.builder(
              controller: controller,
              scrollDirection: Axis.horizontal,
              itemExtent: 42.0,
              itemCount: maxWeekCount,
              itemBuilder: (context, index) {
                final week = index + 1;
                final selected = week == viewedWeek;
                final isActual = week == actualTeachingWeek;
                return Semantics(
                  button: true,
                  selected: selected,
                  label: '第$week周${isActual ? '，当前教学周' : ''}',
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 5,
                    ),
                    child: Material(
                      color: selected ? cs.primary : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                      child: InkWell(
                        onTap: () => onSelected(week),
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          width: 38,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              Text(
                                '$week',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: selected ? cs.onPrimary : cs.onSurface,
                                  fontFeatures: tabularFigureFeatures,
                                ),
                              ),
                              if (isActual && !selected)
                                Positioned(
                                  bottom: 3,
                                  child: Container(
                                    width: 4,
                                    height: 4,
                                    decoration: BoxDecoration(
                                      color: cs.primary,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          IconButton(
            icon: const Icon(Icons.chevron_right, size: 20),
            tooltip: '下一周',
            onPressed: viewedWeek < maxWeekCount
                ? () => onSelected(viewedWeek + 1)
                : null,
          ),
        ],
      ),
    );
  }
}

String _formatWeekRange(DateTime monday) {
  final sunday = monday.add(const Duration(days: 6));
  if (monday.month == sunday.month) {
    return '${monday.month}月${monday.day}—${sunday.day}日';
  }
  return '${monday.month}月${monday.day}日—${sunday.month}月${sunday.day}日';
}
