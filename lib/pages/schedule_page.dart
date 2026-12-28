import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../models/workspace/workspace_models.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/ics_export_service.dart';
import '../services/ics_import_helper.dart';
import '../services/ocr_import_helper.dart';
import '../services/tabular_schedule_import_helper.dart';
import '../services/wakeup_bin_import_helper.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import '../utils/provider_extensions.dart';
import '../widgets/app_toast.dart';
import '../widgets/desktop_window_bar.dart';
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
    this.onOpenCommandPalette,
  });

  final ValueChanged<String>? onOpenSubject;
  final ValueChanged<DesktopSettingsTab>? onOpenSettingsTab;
  final VoidCallback? onOpenAiAssistant;
  final VoidCallback? onOpenCommandPalette;

  @override
  State<SchedulePage> createState() => _SchedulePageState();
}

class _SchedulePageState extends State<SchedulePage> {
  late final PageController _pageController;
  late final ScrollController _weekScrollController;
  String? _scheduleContextSignature;
  int? _lastSyncedWeek;
  bool? _lastScreenWide;

  static const double _weekChipExtent = 48.0;

  // 桌面端右侧检查器（Inspector）：选中课程显示详情与快捷入口，未选中时展示近期 DDL
  String? _selectedCourseId;
  bool _showInspector = true;

  @override
  void initState() {
    super.initState();
    final provider = context.read<ScheduleProvider>();
    final maxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
    final viewedWeek = provider.viewedWeek.clamp(1, maxWeeks);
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
    final maxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
    final viewedWeek = provider.viewedWeek.clamp(1, maxWeeks);
    final rawActual = provider.actualTeachingWeek;
    final actualTeachingWeek =
        (rawActual != null && rawActual <= maxWeeks) ? rawActual : null;
    final viewedMonday = provider.semesterStart.add(
      Duration(days: (viewedWeek - 1) * 7),
    );
    final screenWide = isDesktopSize(MediaQuery.sizeOf(context));
    _syncExternalWeekOrLayoutChange(provider, viewedWeek, screenWide);

    if (screenWide) {
      return _buildDesktopSchedule(
        context,
        provider: provider,
        maxWeeks: maxWeeks,
        viewedWeek: viewedWeek,
        actualTeachingWeek: actualTeachingWeek,
        viewedMonday: viewedMonday,
      );
    }

    return _buildMobileSchedule(
      context,
      provider: provider,
      maxWeeks: maxWeeks,
      viewedWeek: viewedWeek,
      actualTeachingWeek: actualTeachingWeek,
      viewedMonday: viewedMonday,
    );
  }

  List<Course> _overlappingCoursesInWeek(
    ScheduleProvider provider,
    int week,
    Course target,
  ) {
    return provider.courses
        .where(
          (other) =>
              other.day == target.day &&
              other.isActiveInWeek(week) &&
              other.startPeriod <= target.endPeriod &&
              target.startPeriod <= other.endPeriod,
        )
        .toList();
  }

  void _clearSelectedIfInactiveInWeek(ScheduleProvider provider, int week) {
    if (_selectedCourseId == null) return;
    Course? selected;
    for (final c in provider.courses) {
      if (c.id == _selectedCourseId) {
        selected = c;
        break;
      }
    }
    if (selected == null || !selected.isActiveInWeek(week)) {
      if (mounted) {
        setState(() => _selectedCourseId = null);
      } else {
        _selectedCourseId = null;
      }
    }
  }

  Future<void> _showCourseContextMenu(
    BuildContext context,
    ScheduleProvider provider,
    Course course,
    Offset globalPosition,
    int viewedWeek,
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
    final overlappingOthers = _overlappingCoursesInWeek(
      provider,
      viewedWeek,
      course,
    ).where((other) => other.id != course.id).toList();

    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (overlappingOthers.isNotEmpty) ...[
          for (final other in overlappingOthers)
            PopupMenuItem<String>(
              value: 'select:${other.id}',
              height: 36,
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: intToColor(other.colorValue),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '切换至：${other.name}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
          const PopupMenuDivider(height: 6),
        ],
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
    if (action.startsWith('select:')) {
      final targetId = action.substring('select:'.length);
      setState(() {
        _selectedCourseId = targetId;
        _showInspector = true;
      });
      return;
    }
    switch (action) {
      case 'space':
        if (summary != null) widget.onOpenSubject?.call(summary.subject.id);
      case 'edit':
        await CourseEditBottomSheet.show(context, course: course);
      case 'copy':
        try {
          final cloned = course.copyWith(
            id: const Uuid().v4(),
            name: '${course.name}（副本）',
          );
          await provider.addCourse(cloned);
          if (context.mounted) {
            AppToast.show(context, '已复制排课「${course.name}」');
          }
        } catch (e) {
          if (context.mounted) {
            AppToast.show(context, '复制失败：$e', isError: true);
          }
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
          try {
            await provider.deleteCourse(course.id);
            if (mounted) {
              setState(() {
                if (_selectedCourseId == course.id) _selectedCourseId = null;
              });
            }
            if (context.mounted) {
              AppToast.show(
                context,
                '已删除排课「${course.name}」',
                actionLabel: '撤销',
                onAction: () {
                  provider.addCourse(course).catchError((Object e) {
                    debugPrint('Undo delete course failed: $e');
                  });
                },
                duration: const Duration(milliseconds: 5000),
              );
            }
          } catch (e) {
            if (context.mounted) {
              AppToast.show(context, '删除失败：$e', isError: true);
            }
          }
        }
    }
  }

  /// Windows 桌面端：单行 48px Notion Calendar 顶栏 + 锐利网格 + 可折叠右侧 Inspector
  Widget _buildDesktopSchedule(
    BuildContext context, {
    required ScheduleProvider provider,
    required int maxWeeks,
    required int viewedWeek,
    required int? actualTeachingWeek,
    required DateTime viewedMonday,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final showNonCurrentWeek =
        context.watch<SettingsProvider>().showNonCurrentWeekCourses;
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
        final showInlineSecondaryTools = constraints.maxWidth >= 820;
        final showDateRange = constraints.maxWidth >= 680;
        final inspectorVisible = _showInspector && canFitInspector;

        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.bracketLeft, control: true):
                () {
                  if (viewedWeek > 1) _goToWeek(provider, viewedWeek - 1);
                },
            const SingleActivator(LogicalKeyboardKey.bracketRight, control: true):
                () {
                  if (viewedWeek < maxWeeks) {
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
          // UI-09：确保切换到周课表后自动获得键盘焦点，Ctrl+B / Ctrl+[ / ] / T 快捷键立即可用
          child: Focus(
            autofocus: true,
            child: Column(
            children: [
              // 44px 融合式桌面工具栏（窄桌面自动收纳次要工具进溢出菜单，杜绝 RenderFlex 溢出）
              DesktopHeaderBar(
                leading: [
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => _showWeekMatrixPicker(
                      context,
                      provider,
                      viewedWeek: viewedWeek,
                      actualTeachingWeek: actualTeachingWeek,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '第 $viewedWeek 周',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.grid_view_rounded,
                            size: 13,
                            color: cs.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (showDateRange) ...[
                    const SizedBox(width: Gap.sm),
                    Text(
                      _formatWeekRange(viewedMonday),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                        fontFeatures: tabularFigureFeatures,
                      ),
                    ),
                  ],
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
                          onTap: viewedWeek < maxWeeks
                              ? () => _goToWeek(provider, viewedWeek + 1)
                              : null,
                          child: const Icon(Icons.chevron_right, size: 16),
                        ),
                      ],
                    ),
                  ),
                ],
                trailing: [
                  if (showInlineSecondaryTools) ...[
                    _DesktopGhostButton(
                      icon: Icons.schedule_outlined,
                      label: '时间表',
                      onTap: () {
                        if (widget.onOpenSettingsTab != null) {
                          widget.onOpenSettingsTab!(
                            DesktopSettingsTab.timetable,
                          );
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
                        OcrImportHelper.importFromOcr(
                          context,
                          provider,
                          settings,
                          onOpenAiSettings: widget.onOpenSettingsTab != null
                              ? () => widget.onOpenSettingsTab!(
                                    DesktopSettingsTab.ai,
                                  )
                              : null,
                        );
                      },
                    ),
                    const SizedBox(width: 2),
                    _DesktopGhostButton(
                      icon: Icons.layers_outlined,
                      label: '学期管理',
                      onTap: () {
                        if (widget.onOpenSettingsTab != null) {
                          widget.onOpenSettingsTab!(
                            DesktopSettingsTab.semesters,
                          );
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
                    const SizedBox(width: 2),
                  ],
                  PopupMenuButton<String>(
                    tooltip: '更多课表操作',
                    iconSize: 18,
                    icon: const Icon(Icons.more_horiz_rounded),
                    onSelected: (value) =>
                        _handleDesktopMenuSelection(value, provider, viewedWeek),
                    itemBuilder: (_) => [
                      if (!showInlineSecondaryTools) ...[
                        const PopupMenuItem(
                          value: 'time',
                          child: Text('上课时间表'),
                        ),
                        const PopupMenuItem(
                          value: 'import_ocr',
                          child: Text('AI 识图导入课表'),
                        ),
                        const PopupMenuItem(
                          value: 'manage_sets',
                          child: Text('学期管理'),
                        ),
                        const PopupMenuDivider(),
                      ],
                      PopupMenuItem(
                        value: 'toggle_non_current_week',
                        child: Text(
                          showNonCurrentWeek ? '隐藏非本周课程' : '显示非本周课程',
                        ),
                      ),
                      PopupMenuItem(
                        value: 'week_matrix',
                        child: Text('全学期周次总览 (共$maxWeeks周)'),
                      ),
                      const PopupMenuItem(
                        value: 'copy_week_text',
                        child: Text('复制本周课表文本'),
                      ),
                      const PopupMenuItem(
                        value: 'export_ics',
                        child: Text('导出系统日历 (.ics)'),
                      ),
                      const PopupMenuItem(
                        value: 'import_ics',
                        child: Text('导入系统日历 (.ics)'),
                      ),
                      const PopupMenuItem(
                        value: 'import_tabular',
                        child: Text('导入 Excel / CSV 课表'),
                      ),
                      const PopupMenuItem(
                        value: 'import_wakeup_bin',
                        child: Text('导入 WakeUp (.bin)'),
                      ),
                    ],
                  ),
                  const SizedBox(width: 4),
                  SizedBox(
                    height: 28,
                    child: FilledButton.icon(
                      onPressed: () => CourseEditBottomSheet.show(
                        context,
                        initialWeeks: viewedWeek > 16 ? [viewedWeek] : null,
                      ),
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
                      itemCount: maxWeeks,
                      onPageChanged: (index) {
                        final nextWeek = index + 1;
                        provider.setWeek(nextWeek);
                        _syncWeekScroll(nextWeek);
                        _clearSelectedIfInactiveInWeek(provider, nextWeek);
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
                              index + 1,
                            ),
                        onImportWakeupBin: () =>
                            WakeupBinImportHelper.importFromWakeupBin(
                              context,
                              provider,
                            ),
                        onImportOcr: () {
                          final settings = context.read<SettingsProvider>();
                          OcrImportHelper.importFromOcr(
                            context,
                            provider,
                            settings,
                            onOpenAiSettings: widget.onOpenSettingsTab != null
                                ? () => widget.onOpenSettingsTab!(
                                    DesktopSettingsTab.ai,
                                  )
                                : null,
                          );
                        },
                      ),
                    ),
                  ),
                  if (inspectorVisible) ...[
                    VerticalDivider(width: 1, color: wsColors.subtleBorder),
                    SizedBox(
                      width: 288,
                      child: _DesktopScheduleInspector(
                        course: selectedCourse,
                        viewedWeek: viewedWeek,
                        provider: provider,
                        onSelectCourse: (id) =>
                            setState(() => _selectedCourseId = id),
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
          ),
        );
      },
    );
  }

  /// Android 手机端：简洁 AppBar + 周次滑条 + 全屏横滑课表 + 浮动回本周药丸
  Widget _buildMobileSchedule(
    BuildContext context, {
    required ScheduleProvider provider,
    required int maxWeeks,
    required int viewedWeek,
    required int? actualTeachingWeek,
    required DateTime viewedMonday,
  }) {
    final cs = Theme.of(context).colorScheme;
    final showNonCurrentWeek =
        context.watch<SettingsProvider>().showNonCurrentWeekCourses;
    final showReturnPill =
        actualTeachingWeek != null && actualTeachingWeek != viewedWeek;

    return Scaffold(
      appBar: AppBar(
        centerTitle: false,
        titleSpacing: 16,
        title: _ScheduleTitle(
          provider: provider,
          subtitle: '第$viewedWeek周 · ${_formatWeekRange(viewedMonday)}',
        ),
        actions: [
          if (widget.onOpenCommandPalette != null)
            IconButton(
              icon: const Icon(Icons.search_rounded, size: 21),
              tooltip: '全局搜索 (Ctrl+K)',
              onPressed: widget.onOpenCommandPalette,
            ),
          IconButton(
            icon: const Icon(Icons.grid_view_rounded, size: 20),
            tooltip: '全学期周次总览',
            onPressed: () => _showWeekMatrixPicker(
              context,
              provider,
              viewedWeek: viewedWeek,
              actualTeachingWeek: actualTeachingWeek,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: '添加课程',
            onPressed: () => CourseEditBottomSheet.show(
              context,
              initialWeeks: viewedWeek > 16 ? [viewedWeek] : null,
            ),
          ),
          PopupMenuButton<String>(
            tooltip: '更多操作',
            onSelected: (value) =>
                _handleMenuSelection(value, provider, viewedWeek),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'toggle_non_current_week',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    showNonCurrentWeek
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                  ),
                  title: Text(showNonCurrentWeek ? '隐藏非本周课程' : '显示非本周课程'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'copy_week_text',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.copy_all_outlined),
                  title: Text('复制本周课表文本'),
                ),
              ),
              const PopupMenuItem(
                value: 'export_ics',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.event_available_outlined),
                  title: Text('导出系统日历 (.ics)'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'import_wakeup_bin',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.file_open_outlined),
                  title: Text('导入 WakeUp 课表 (.bin)'),
                ),
              ),
              const PopupMenuItem(
                value: 'import_ics',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.event_note_outlined),
                  title: Text('导入系统日历 (.ics)'),
                ),
              ),
              const PopupMenuItem(
                value: 'import_tabular',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.table_view_outlined),
                  title: Text('导入 Excel / CSV 课表'),
                ),
              ),
              const PopupMenuItem(
                value: 'import_ocr',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.document_scanner_outlined),
                  title: Text('AI 识图导入课表'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'time',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.schedule_outlined),
                  title: Text('时间设置'),
                ),
              ),
              const PopupMenuItem(
                value: 'manage_sets',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.layers_outlined),
                  title: Text('学期管理'),
                ),
              ),
              const PopupMenuItem(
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
      body: Stack(
        children: [
          Column(
            children: [
              _WeekSelector(
                viewedWeek: viewedWeek,
                maxWeeks: maxWeeks,
                actualTeachingWeek: actualTeachingWeek,
                controller: _weekScrollController,
                onSelected: (week) => _goToWeek(provider, week),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _pageController,
                  itemCount: maxWeeks,
                  onPageChanged: (index) {
                    final nextWeek = index + 1;
                    provider.setWeek(nextWeek);
                    _syncWeekScroll(nextWeek);
                    _clearSelectedIfInactiveInWeek(provider, nextWeek);
                  },
                  itemBuilder: (context, index) => WeekGrid(
                    week: index + 1,
                    onOpenSubject: widget.onOpenSubject,
                    onImportWakeupBin: () =>
                        WakeupBinImportHelper.importFromWakeupBin(
                          context,
                          provider,
                        ),
                    onImportOcr: () {
                      final settings = context.read<SettingsProvider>();
                      OcrImportHelper.importFromOcr(
                        context,
                        provider,
                        settings,
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
          if (showReturnPill)
            Positioned(
              left: 0,
              right: 0,
              bottom: 18,
              child: Center(
                child: Semantics(
                  button: true,
                  label: '回到当前第$actualTeachingWeek周',
                  child: Material(
                    elevation: 3,
                    shadowColor: Colors.black.withValues(alpha: 0.16),
                    color: cs.primary,
                    borderRadius: BorderRadius.circular(999),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => _goToWeek(provider, actualTeachingWeek),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        child: Text(
                          actualTeachingWeek < viewedWeek
                              ? '← 回第 $actualTeachingWeek 周'
                              : '回第 $actualTeachingWeek 周 →',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: cs.onPrimary,
                            fontFeatures: tabularFigureFeatures,
                          ),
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

  Future<void> _copyWeekScheduleText(
    ScheduleProvider provider,
    int week,
  ) async {
    final buf = StringBuffer();
    final setName = provider.activeSet?.name ?? '简课表';
    buf.writeln('$setName · 第$week周课表');
    final slotsByPeriod = {for (final s in provider.timeSlots) s.period: s};
    var count = 0;
    for (int day = 1; day <= 7; day++) {
      final dayCourses = provider.getCoursesForDay(week, day);
      if (dayCourses.isEmpty) continue;
      buf.writeln('\n【${weekdayNames[day - 1]}】');
      for (final c in dayCourses) {
        count++;
        final start = slotsByPeriod[c.startPeriod]?.startTime;
        final end = slotsByPeriod[c.endPeriod]?.endTime;
        final timePart = (start != null && end != null)
            ? ' ($start-$end)'
            : '';
        final roomPart = c.room.isNotEmpty ? ' @${c.room}' : '';
        final teacherPart = c.teacher.isNotEmpty ? ' · ${c.teacher}' : '';
        buf.writeln(
          '- 第${c.startPeriod}-${c.endPeriod}节$timePart ${c.name}$roomPart$teacherPart',
        );
      }
    }
    if (count == 0) {
      AppToast.show(context, '第 $week 周暂无课程可复制');
      return;
    }
    await Clipboard.setData(ClipboardData(text: buf.toString().trim()));
    if (mounted) {
      AppToast.show(context, '已复制第 $week 周课表（共 $count 节）');
    }
  }

  Future<void> _showWeekMatrixPicker(
    BuildContext context,
    ScheduleProvider provider, {
    required int viewedWeek,
    required int? actualTeachingWeek,
  }) async {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.grid_view_rounded, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '选择教学周（含周课量密度）',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (actualTeachingWeek != null &&
                        actualTeachingWeek != viewedWeek)
                      TextButton(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _goToWeek(provider, actualTeachingWeek);
                        },
                        child: Text('回第$actualTeachingWeek周'),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: GridView.builder(
                    shrinkWrap: true,
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 5,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: 1.05,
                        ),
                    itemCount: provider.maxWeeks.clamp(1, maxWeekCount),
                    itemBuilder: (_, idx) {
                      final week = idx + 1;
                      final selected = week == viewedWeek;
                      final isActual = week == actualTeachingWeek;
                      var courseCount = 0;
                      for (final c in provider.courses) {
                        if (c.isActiveInWeek(week)) courseCount++;
                      }
                      final dotCount = courseCount == 0
                          ? 0
                          : (courseCount <= 4
                                ? 1
                                : (courseCount <= 9 ? 2 : 3));
                      return Semantics(
                        button: true,
                        selected: selected,
                        label:
                            '第$week周，共$courseCount节课${isActual ? '，当前教学周' : ''}',
                        child: Material(
                          color: selected
                              ? cs.primary
                              : (isActual
                                    ? cs.primary.withValues(alpha: 0.10)
                                    : wsColors.cardBg),
                          borderRadius: BorderRadius.circular(8),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () {
                              Navigator.pop(ctx);
                              _goToWeek(provider, week);
                            },
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: selected
                                      ? cs.primary
                                      : (isActual
                                            ? cs.primary.withValues(alpha: 0.45)
                                            : wsColors.subtleBorder),
                                  width: isActual || selected ? 1.2 : 0.75,
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    '$week',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                      color: selected
                                          ? cs.onPrimary
                                          : (isActual
                                                ? cs.primary
                                                : cs.onSurface),
                                      fontFeatures: tabularFigureFeatures,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      if (dotCount == 0)
                                        Text(
                                          '空',
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            color: selected
                                                ? cs.onPrimary.withValues(
                                                    alpha: 0.8,
                                                  )
                                                : cs.onSurfaceVariant,
                                          ),
                                        )
                                      else
                                        for (int d = 0; d < dotCount; d++)
                                          Container(
                                            width: 4,
                                            height: 4,
                                            margin: const EdgeInsets.symmetric(
                                              horizontal: 1.5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: selected
                                                  ? cs.onPrimary
                                                  : cs.primary,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handleDesktopMenuSelection(
    String value,
    ScheduleProvider provider,
    int viewedWeek,
  ) async {
    switch (value) {
      case 'toggle_non_current_week':
        final settings = context.read<SettingsProvider>();
        final next = !settings.showNonCurrentWeekCourses;
        await settings.setShowNonCurrentWeekCourses(next);
        if (mounted) {
          AppToast.show(context, next ? '已显示非本周课程（淡显）' : '已隐藏非本周课程');
        }
      case 'week_matrix':
        final maxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
        final rawActual = provider.actualTeachingWeek;
        await _showWeekMatrixPicker(
          context,
          provider,
          viewedWeek: viewedWeek,
          actualTeachingWeek:
              (rawActual != null && rawActual <= maxWeeks) ? rawActual : null,
        );
      case 'copy_week_text':
        await _copyWeekScheduleText(provider, viewedWeek);
      case 'export_ics':
        await IcsExportService.exportInteractive(
          context,
          schedule: provider,
          workspace: context.tryRead<WorkspaceProvider>(),
        );
      case 'import_ics':
        await IcsImportHelper.importFromIcs(
          context,
          provider,
          workspaceProvider: context.tryRead<WorkspaceProvider>(),
        );
      case 'import_tabular':
        await TabularScheduleImportHelper.importFromFile(
          context,
          provider,
          workspaceProvider: context.tryRead<WorkspaceProvider>(),
        );
      case 'import_wakeup_bin':
        await WakeupBinImportHelper.importFromWakeupBin(context, provider);
      case 'import_ocr':
        if (!mounted) return;
        final settings = context.read<SettingsProvider>();
        await OcrImportHelper.importFromOcr(
          context,
          provider,
          settings,
          onOpenAiSettings: widget.onOpenSettingsTab != null
              ? () => widget.onOpenSettingsTab!(DesktopSettingsTab.ai)
              : null,
        );
      case 'time':
        if (widget.onOpenSettingsTab != null) {
          widget.onOpenSettingsTab!(DesktopSettingsTab.timetable);
        } else {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const TimeSettingPage()),
          );
        }
      case 'manage_sets':
        if (widget.onOpenSettingsTab != null) {
          widget.onOpenSettingsTab!(DesktopSettingsTab.semesters);
        } else {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const ScheduleSetManagePage()),
          );
        }
    }
  }

  Future<void> _handleMenuSelection(
    String value,
    ScheduleProvider provider,
    int viewedWeek,
  ) async {
    switch (value) {
      case 'toggle_non_current_week':
        final settings = context.read<SettingsProvider>();
        final next = !settings.showNonCurrentWeekCourses;
        await settings.setShowNonCurrentWeekCourses(next);
        if (mounted) {
          AppToast.show(context, next ? '已显示非本周课程（淡显）' : '已隐藏非本周课程');
        }
        return;
      case 'copy_week_text':
        await _copyWeekScheduleText(provider, viewedWeek);
        return;
      case 'export_ics':
        await IcsExportService.exportInteractive(
          context,
          schedule: provider,
          workspace: context.tryRead<WorkspaceProvider>(),
        );
        return;
      case 'import_ics':
        await IcsImportHelper.importFromIcs(
          context,
          provider,
          workspaceProvider: context.tryRead<WorkspaceProvider>(),
        );
        return;
      case 'import_tabular':
        await TabularScheduleImportHelper.importFromFile(
          context,
          provider,
          workspaceProvider: context.tryRead<WorkspaceProvider>(),
        );
        return;
      case 'import_wakeup_bin':
        await WakeupBinImportHelper.importFromWakeupBin(context, provider);
        return;
      case 'import_ocr':
        if (!mounted) return;
        final settings = context.read<SettingsProvider>();
        await OcrImportHelper.importFromOcr(
          context,
          provider,
          settings,
          onOpenAiSettings: widget.onOpenSettingsTab != null
              ? () => widget.onOpenSettingsTab!(DesktopSettingsTab.ai)
              : null,
        );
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
    final maxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
    final targetWeek = week.clamp(1, maxWeeks);
    provider.setWeek(targetWeek);
    _clearSelectedIfInactiveInWeek(provider, targetWeek);
    if (_pageController.hasClients) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _pageController.jumpToPage(targetWeek - 1);
      } else {
        _pageController.animateToPage(
          targetWeek - 1,
          duration: AppMotion.duration(
            context,
            const Duration(milliseconds: 220),
          ),
          curve: Curves.easeOutCubic,
        );
      }
    }
    _syncWeekScroll(targetWeek);
  }

  void _syncWeekScroll(int week) {
    if (!_weekScrollController.hasClients) return;
    final pos = _weekScrollController.position;
    final centerOffset =
        (week - 1) * _weekChipExtent -
        (pos.viewportDimension - _weekChipExtent) / 2;
    final target = centerOffset.clamp(0.0, pos.maxScrollExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      _weekScrollController.jumpTo(target);
    } else {
      _weekScrollController.animateTo(
        target,
        duration: AppMotion.duration(
          context,
          const Duration(milliseconds: 180),
        ),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _syncExternalWeekOrLayoutChange(
    ScheduleProvider provider,
    int viewedWeek,
    bool screenWide,
  ) {
    final weekChanged = _lastSyncedWeek != null && _lastSyncedWeek != viewedWeek;
    final layoutChanged = _lastScreenWide != null && _lastScreenWide != screenWide;
    _lastSyncedWeek = viewedWeek;
    _lastScreenWide = screenWide;
    if (!weekChanged && !layoutChanged) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (weekChanged) {
        _clearSelectedIfInactiveInWeek(provider, viewedWeek);
      }
      if (_pageController.hasClients &&
          _pageController.page?.round() != viewedWeek - 1) {
        _pageController.jumpToPage(viewedWeek - 1);
      }
      _syncWeekScroll(viewedWeek);
    });
  }

  void _syncPageWithScheduleContext(ScheduleProvider provider) {
    final start = provider.semesterStart;
    final maxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
    final signature =
        '${provider.activeSetId}|${start.year}-${start.month}-${start.day}|$maxWeeks';
    if (_scheduleContextSignature == signature) return;

    _scheduleContextSignature = signature;
    _selectedCourseId = null;
    final targetWeek = provider.viewedWeek.clamp(1, maxWeeks);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scheduleContextSignature != signature) return;
      final clampedNow = provider.viewedWeek.clamp(1, maxWeeks);
      if (clampedNow != targetWeek) return;
      if (provider.viewedWeek > maxWeeks) {
        provider.setWeek(maxWeeks);
      }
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
    required this.viewedWeek,
    required this.provider,
    required this.onSelectCourse,
    required this.onClearSelection,
    this.onOpenSubject,
  });

  final Course? course;
  final int viewedWeek;
  final ScheduleProvider provider;
  final ValueChanged<String> onSelectCourse;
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
                            '提示：单击空白格预览，再点或双击快速新建课程',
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
    final overlappingInWeek = provider.courses
        .where(
          (other) =>
              other.day == c.day &&
              other.isActiveInWeek(viewedWeek) &&
              other.startPeriod <= c.endPeriod &&
              c.startPeriod <= other.endPeriod,
        )
        .toList();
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
                    try {
                      final copy = c.copyWith(
                        id: const Uuid().v4(),
                        name: '${c.name}（副本）',
                      );
                      await provider.addCourse(copy);
                      if (context.mounted) {
                        AppToast.show(context, '已复制排课「${c.name}」');
                      }
                    } catch (e) {
                      if (context.mounted) {
                        AppToast.show(context, '复制失败：$e', isError: true);
                      }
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
                      try {
                        await provider.deleteCourse(c.id);
                        if (!context.mounted) return;
                        onClearSelection();
                        AppToast.show(
                            context,
                            '已删除排课「${c.name}」',
                            actionLabel: '撤销',
                            onAction: () {
                              provider.addCourse(c).catchError((Object e) {
                                debugPrint('Undo delete course failed: $e');
                              });
                            },
                            duration: const Duration(milliseconds: 5000),
                          );
                      } catch (e) {
                        if (context.mounted) {
                          AppToast.show(context, '删除失败：$e', isError: true);
                        }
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
                if (overlappingInWeek.length > 1) ...[
                  const SizedBox(height: Gap.md),
                  Container(
                    padding: const EdgeInsets.all(Gap.sm),
                    decoration: BoxDecoration(
                      color: wsColors.cardBg,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: wsColors.subtleBorder,
                        width: 0.75,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '此时段有 ${overlappingInWeek.length} 门重叠课程',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final item in overlappingInWeek)
                              ChoiceChip(
                                label: Text(
                                  item.name,
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                selected: item.id == c.id,
                                visualDensity: VisualDensity.compact,
                                onSelected: (_) => onSelectCourse(item.id),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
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
      tooltip: '切换学期',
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
        label: '当前学期：$title，点击切换',
        child: ExcludeSemantics(child: titleContent),
      ),
    );
  }
}

class _WeekSelector extends StatelessWidget {
  const _WeekSelector({
    required this.viewedWeek,
    required this.maxWeeks,
    required this.actualTeachingWeek,
    required this.controller,
    required this.onSelected,
  });

  final int viewedWeek;
  final int maxWeeks;
  final int? actualTeachingWeek;
  final ScrollController controller;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      height: 48,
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
              itemExtent: 48.0,
              itemCount: maxWeeks,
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
                      vertical: 4,
                    ),
                    child: Material(
                      color: selected ? cs.primary : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      child: InkWell(
                        onTap: () => onSelected(week),
                        borderRadius: BorderRadius.circular(8),
                        child: ExcludeSemantics(
                          child: SizedBox(
                            width: 44,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                Text(
                                  '$week',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected
                                        ? cs.onPrimary
                                        : cs.onSurface,
                                    fontFeatures: tabularFigureFeatures,
                                  ),
                                ),
                                if (isActual && !selected)
                                  Positioned(
                                    bottom: 4,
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
                  ),
                );
              },
            ),
          ),
          IconButton(
            icon: const Icon(Icons.chevron_right, size: 20),
            tooltip: '下一周',
            onPressed: viewedWeek < maxWeeks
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
