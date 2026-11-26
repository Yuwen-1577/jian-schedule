import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/wakeup_bin_import_helper.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import 'schedule_page.dart';
import 'settings_page.dart';
import 'workspace/subject_space_view.dart';
import 'workspace/subjects_hub_page.dart';
import 'workspace/today_workspace_page.dart';

/// 双端自适应主工作台骨架：
/// - 窄屏 (`< 840px`，Android 手机)：极简三栏底栏（今日 / 课表 / 课程）
/// - 宽屏 (`>= 840px`，Windows 桌面)：248px 温润暖灰左侧边栏 + 主工作区
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // 0: 今日总览, 1: 周课表, 2: 课程空间
  int _currentIndex = 1;

  void _openSubjectFromAnywhere(String subjectId, {required bool isDesktop}) {
    final ws = context.read<WorkspaceProvider>();
    ws.selectSubject(subjectId);
    if (isDesktop) {
      setState(() => _currentIndex = 2);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SubjectSpacePage(subjectId: subjectId),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final ws = context.watch<WorkspaceProvider>();
    final pendingTasks = ws.pendingTaskCount;

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = isDesktopLayout(constraints.maxWidth);

        final body = IndexedStack(
          index: _currentIndex,
          children: [
            TodayWorkspacePage(
              onOpenSubject: (id) =>
                  _openSubjectFromAnywhere(id, isDesktop: wide),
            ),
            const SchedulePage(),
            const SubjectsHubPage(),
          ],
        );

        if (wide) {
          return Scaffold(
            body: Row(
              children: [
                _DesktopSidebar(
                  currentIndex: _currentIndex,
                  pendingTaskCount: pendingTasks,
                  onSelectTab: (index) => setState(() => _currentIndex = index),
                  onSelectSubject: (id) =>
                      _openSubjectFromAnywhere(id, isDesktop: true),
                ),
                VerticalDivider(
                  width: 1,
                  color: WorkspaceColors.of(context).subtleBorder,
                ),
                Expanded(child: body),
              ],
            ),
          );
        }

        // 手机端：干净极简的三栏底部导航
        return Scaffold(
          body: body,
          bottomNavigationBar: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: WorkspaceColors.of(context).subtleBorder,
                  width: 0.75,
                ),
              ),
            ),
            child: NavigationBar(
              selectedIndex: _currentIndex,
              onDestinationSelected: (index) =>
                  setState(() => _currentIndex = index),
              destinations: [
                NavigationDestination(
                  icon: Badge(
                    isLabelVisible: pendingTasks > 0,
                    label: Text('$pendingTasks'),
                    child: const Icon(Icons.wb_sunny_outlined),
                  ),
                  selectedIcon: Badge(
                    isLabelVisible: pendingTasks > 0,
                    label: Text('$pendingTasks'),
                    child: const Icon(Icons.wb_sunny),
                  ),
                  label: '今日',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.calendar_view_week_outlined),
                  selectedIcon: Icon(Icons.calendar_view_week),
                  label: '课表',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.auto_stories_outlined),
                  selectedIcon: Icon(Icons.auto_stories),
                  label: '课程',
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Windows 宽屏左侧固定边栏（Linear / Things 3 编辑感结构）。
class _DesktopSidebar extends StatelessWidget {
  const _DesktopSidebar({
    required this.currentIndex,
    required this.pendingTaskCount,
    required this.onSelectTab,
    required this.onSelectSubject,
  });

  final int currentIndex;
  final int pendingTaskCount;
  final ValueChanged<int> onSelectTab;
  final ValueChanged<String> onSelectSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final schedule = context.watch<ScheduleProvider>();
    final workspace = context.watch<WorkspaceProvider>();
    final teachingWeek = schedule.actualTeachingWeek;

    return Container(
      width: 248,
      color: wsColors.sidebarBg,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶部品牌与学期切换器
            Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.lg, Gap.md, Gap.md),
              child: PopupMenuButton<String>(
                tooltip: '切换学期',
                onSelected: (id) => schedule.switchSet(id),
                itemBuilder: (_) => [
                  for (final set in schedule.scheduleSets)
                    PopupMenuItem(
                      value: set.id,
                      child: Row(
                        children: [
                          Icon(
                            set.id == schedule.activeSetId
                                ? Icons.check
                                : Icons.layers_outlined,
                            size: 18,
                          ),
                          const SizedBox(width: Gap.sm),
                          Expanded(child: Text(set.name)),
                        ],
                      ),
                    ),
                ],
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Gap.md,
                    vertical: Gap.sm,
                  ),
                  decoration: BoxDecoration(
                    color: wsColors.cardBg,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: wsColors.subtleBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Icon(
                          Icons.schedule,
                          size: 16,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: Gap.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              schedule.activeSet?.name ?? '简课表',
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              teachingWeek == null
                                  ? '假期 / 学期外'
                                  : '第 $teachingWeek 周',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.unfold_more,
                        size: 16,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // 主导航
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Gap.md),
              child: Column(
                children: [
                  _SidebarNavItem(
                    icon: Icons.wb_sunny_outlined,
                    selectedIcon: Icons.wb_sunny,
                    label: '今日总览',
                    selected: currentIndex == 0,
                    badge: pendingTaskCount > 0 ? '$pendingTaskCount' : null,
                    onTap: () => onSelectTab(0),
                  ),
                  const SizedBox(height: 2),
                  _SidebarNavItem(
                    icon: Icons.calendar_view_week_outlined,
                    selectedIcon: Icons.calendar_view_week,
                    label: '周课表',
                    selected: currentIndex == 1,
                    onTap: () => onSelectTab(1),
                  ),
                  const SizedBox(height: 2),
                  _SidebarNavItem(
                    icon: Icons.auto_stories_outlined,
                    selectedIcon: Icons.auto_stories,
                    label: '课程空间',
                    selected: currentIndex == 2,
                    badge: workspace.subjects.isNotEmpty
                        ? '${workspace.subjects.length}'
                        : null,
                    onTap: () => onSelectTab(2),
                  ),
                ],
              ),
            ),

            const SizedBox(height: Gap.lg),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Gap.lg),
              child: Text(
                '本学期课程',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: Gap.xs),

            // 课程快速直达列表
            Expanded(
              child: workspace.subjects.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(Gap.lg),
                      child: Text(
                        '暂无课程',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: Gap.md),
                      itemCount: workspace.subjects.length,
                      itemBuilder: (context, index) {
                        final item = workspace.subjects[index];
                        final active =
                            currentIndex == 2 &&
                            workspace.selectedSubjectId == item.subject.id;
                        return InkWell(
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          onTap: () => onSelectSubject(item.subject.id),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: Gap.md,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: active
                                  ? cs.primary.withValues(alpha: 0.1)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: intToColor(item.subject.colorValue),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: Gap.sm),
                                Expanded(
                                  child: Text(
                                    item.subject.name,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: active
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color: active
                                          ? cs.primary
                                          : cs.onSurface,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (item.pendingTaskCount > 0)
                                  Text(
                                    '${item.pendingTaskCount}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: wsColors.urgent,
                                      fontFeatures: tabularFigureFeatures,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // 底部快捷工具与云同步预留胶囊
            Divider(color: wsColors.subtleBorder),
            Padding(
              padding: const EdgeInsets.all(Gap.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _SidebarNavItem(
                    icon: Icons.file_open_outlined,
                    selectedIcon: Icons.file_open,
                    label: '导入 WakeUp (.bin)',
                    selected: false,
                    onTap: () => WakeupBinImportHelper.importFromWakeupBin(
                      context,
                      schedule,
                    ),
                  ),
                  const SizedBox(height: 2),
                  _SidebarNavItem(
                    icon: Icons.settings_outlined,
                    selectedIcon: Icons.settings,
                    label: '设置',
                    selected: false,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const SettingsPage()),
                    ),
                  ),
                  const SizedBox(height: Gap.sm),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Gap.md,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: wsColors.cardBg,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: wsColors.subtleBorder,
                        width: 0.75,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.cloud_off_outlined,
                          size: 15,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: Gap.sm),
                        Expanded(
                          child: Text(
                            '本地模式 · 云同步筹备中',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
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

class _SidebarNavItem extends StatelessWidget {
  const _SidebarNavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? cs.primary.withValues(alpha: 0.12) : Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Gap.md,
            vertical: 9,
          ),
          child: Row(
            children: [
              Icon(
                selected ? selectedIcon : icon,
                size: 19,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: Gap.md),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? cs.primary : cs.onSurface,
                  ),
                ),
              ),
              if (badge != null)
                Text(
                  badge!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: selected ? cs.primary : cs.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
