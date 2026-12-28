import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import '../../widgets/create_subject_dialog.dart';
import '../../widgets/desktop_window_bar.dart';
import '../../widgets/motion_widgets.dart';
import 'subject_edit_dialog.dart';
import 'subject_space_view.dart';

/// 「课程空间」：
/// - 手机窄屏 (`< 840px`)：单列卡片列表，点击推入全屏课程空间；
/// - Windows 桌面 (`>= 840px`)：彻底去除冗余双侧栏！
///   - 选中具体课程时：直接全宽呈现该课程的专属工作台（带顶部面包屑返回总览）；
///   - 未选中时：呈现 48px 桌面顶栏 + 多列课程卡片网格总览。
class SubjectsHubPage extends StatefulWidget {
  const SubjectsHubPage({super.key, this.onOpenAiAssistant});

  final VoidCallback? onOpenAiAssistant;

  @override
  State<SubjectsHubPage> createState() => _SubjectsHubPageState();
}

class _SubjectsHubPageState extends State<SubjectsHubPage> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _showCreateSubjectDialog() async {
    await CreateSubjectDialog.show(context);
  }

  Widget _buildLoadErrorState(BuildContext context, WorkspaceProvider ws) {
    final cs = Theme.of(context).colorScheme;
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
                      onPressed: ws.loading ? null : ws.refresh,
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

  Widget _buildLoadErrorBanner(
    BuildContext context,
    WorkspaceProvider ws, {
    EdgeInsetsGeometry margin = const EdgeInsets.fromLTRB(
      Gap.lg,
      Gap.sm,
      Gap.lg,
      0,
    ),
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        margin: margin,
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
              onPressed: ws.loading ? null : ws.refresh,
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
    final ws = context.watch<WorkspaceProvider>();
    final schedule = context.watch<ScheduleProvider>();
    final cs = Theme.of(context).colorScheme;

    final filtered = _query.isEmpty
        ? ws.subjects
        : ws.subjects
              .where(
                (s) =>
                    s.subject.name.toLowerCase().contains(_query) ||
                    s.subject.teacher.toLowerCase().contains(_query),
              )
              .toList();

    final desktop = isDesktopSize(MediaQuery.sizeOf(context));

    // Windows 桌面端：选中课程时直接全宽展开，带面包屑返回网格总览（拒绝双侧栏拥挤）
    if (desktop && ws.selectedSubjectId != null) {
      return SubjectSpaceView(
        subjectId: ws.selectedSubjectId!,
        onBackToAllSubjects: () => ws.selectSubject(null),
      );
    }

    if (desktop) {
      return Column(
        children: [
          DesktopHeaderBar(
            leading: [
              const Text(
                '全部课程',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: Gap.sm),
              Text(
                '${schedule.activeSet?.name ?? '当前学期'} · ${ws.subjects.length} 门',
                style: TextStyle(
                  fontSize: 12.5,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
            ],
            trailing: [
              SizedBox(
                width: 200,
                height: 28,
                child: Semantics(
                  label: '搜索课程或教师',
                  child: TextField(
                    controller: _searchController,
                    textAlignVertical: TextAlignVertical.center,
                    style: const TextStyle(fontSize: 12.5),
                    onChanged: (v) =>
                        setState(() => _query = v.trim().toLowerCase()),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '搜索课程或教师…',
                      hintStyle: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                      prefixIcon: const Icon(Icons.search, size: 15),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 30,
                        maxHeight: 28,
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              tooltip: '清空搜索',
                              padding: EdgeInsets.zero,
                              icon: const Icon(Icons.close, size: 14),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _query = '');
                              },
                            )
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Gap.sm),
              SizedBox(
                height: 28,
                child: FilledButton.icon(
                  onPressed: _showCreateSubjectDialog,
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
            ],
          ),
          if (ws.loadError != null && ws.subjects.isNotEmpty)
            _buildLoadErrorBanner(
              context,
              ws,
              margin: const EdgeInsets.fromLTRB(Gap.xl, Gap.md, Gap.xl, 0),
            ),
          Expanded(
            child: ws.loadError != null && ws.subjects.isEmpty
                ? _buildLoadErrorState(context, ws)
                : ws.loading && ws.subjects.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : filtered.isEmpty
                ? Center(
                    child: Text(
                      ws.subjects.isEmpty
                          ? '本学期还没有课程，可导入 WakeUp 课表或点击右上角新建'
                          : '没有匹配的课程',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final cols = constraints.maxWidth >= 920
                          ? 3
                          : (constraints.maxWidth >= 560 ? 2 : 1);
                      return GridView.builder(
                        padding: const EdgeInsets.all(Gap.xl),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: cols,
                          crossAxisSpacing: Gap.md,
                          mainAxisSpacing: Gap.md,
                          mainAxisExtent: 92,
                        ),
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final item = filtered[index];
                          return _SubjectSummaryCard(
                            summary: item,
                            selected: false,
                            onTap: () => ws.selectSubject(item.subject.id),
                          );
                        },
                      );
                    },
                  ),
          ),
        ],
      );
    }

    // Android 手机窄屏列表
    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.lg, Gap.lg, Gap.sm),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '课程空间',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                        ),
                      ),
                      Text(
                        '${schedule.activeSet?.name ?? '当前学期'} · 共 ${ws.subjects.length} 门课',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                          fontFeatures: tabularFigureFeatures,
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: _showCreateSubjectDialog,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('新建'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Gap.lg,
              vertical: Gap.xs,
            ),
            child: Semantics(
              label: '搜索课程或教师',
              child: TextField(
                controller: _searchController,
                onChanged: (v) =>
                    setState(() => _query = v.trim().toLowerCase()),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索课程或教师…',
                  prefixIcon: const Icon(Icons.search, size: 19),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          tooltip: '清空搜索',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        )
                      : null,
                ),
              ),
            ),
          ),
          if (ws.loadError != null && ws.subjects.isNotEmpty)
            _buildLoadErrorBanner(context, ws),
          const SizedBox(height: Gap.xs),
          Expanded(
            child: ws.loadError != null && ws.subjects.isEmpty
                ? _buildLoadErrorState(context, ws)
                : ws.loading && ws.subjects.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(Gap.xl),
                      child: Text(
                        ws.subjects.isEmpty
                            ? '本学期还没有课程\n可先导入 WakeUp 课表或点击右上角新建'
                            : '没有匹配的课程',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: cs.onSurfaceVariant,
                          height: 1.6,
                        ),
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(
                      Gap.lg,
                      Gap.xs,
                      Gap.lg,
                      Gap.xl,
                    ),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) => const SizedBox(height: Gap.sm),
                    itemBuilder: (context, index) {
                      final item = filtered[index];
                      return _SubjectSummaryCard(
                        summary: item,
                        selected: false,
                        onTap: () {
                          ws.selectSubject(item.subject.id);
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  SubjectSpacePage(subjectId: item.subject.id),
                            ),
                          );
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _SubjectSummaryCard extends StatefulWidget {
  const _SubjectSummaryCard({
    required this.summary,
    required this.selected,
    required this.onTap,
  });

  final SubjectSummary summary;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SubjectSummaryCard> createState() => _SubjectSummaryCardState();
}

class _SubjectSummaryCardState extends State<_SubjectSummaryCard> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final desktop = isDesktopSize(MediaQuery.sizeOf(context));
    final summary = widget.summary;
    final accent = intToColor(summary.subject.colorValue);

    final bgColor = widget.selected
        ? cs.primary.withValues(alpha: 0.08)
        : (_hovered
              ? Color.alphaBlend(
                  cs.onSurface.withValues(alpha: 0.025),
                  ws.cardBg,
                )
              : ws.cardBg);
    final borderColor = widget.selected
        ? cs.primary
        : (_hovered ? accent.withValues(alpha: 0.65) : ws.subtleBorder);

    final showMenu =
        !DesktopWindowService.isWindowsDesktop || _hovered || _focused;
    return Semantics(
      button: true,
      selected: widget.selected,
      child: SpringTapScale(
        pressedScale: 0.985,
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (f) {
          if (mounted && _focused != f) setState(() => _focused = f);
        },
        child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: AppMotion.duration(context, AppMotion.fastEffectsDuration),
          curve: AppMotion.fastEffectsCurve,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: borderColor,
              width: widget.selected ? 1.2 : 0.75,
            ),
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Gap.md,
                  vertical: 11,
                ),
                child: Row(
              children: [
                Container(
                  width: 3.5,
                  height: 44,
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                  ),
                ),
                const SizedBox(width: Gap.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              summary.subject.name,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (desktop)
                            // UI-11：触屏安卓平板与键盘焦点用户均可触达操作菜单，不再用 IgnorePointer 拦截
                            AnimatedOpacity(
                              opacity: showMenu ? 1.0 : 0.0,
                              duration: AppMotion.duration(
                                context,
                                const Duration(milliseconds: 120),
                              ),
                              child: SizedBox(
                                width: 28,
                                height: 24,
                                child: PopupMenuButton<String>(
                                    tooltip: '课程操作',
                                    padding: EdgeInsets.zero,
                                    icon: Icon(
                                      Icons.more_horiz,
                                      size: 16,
                                      color: cs.onSurfaceVariant,
                                    ),
                                    onSelected: (action) async {
                                      if (action == 'edit') {
                                        await SubjectEditDialog.show(
                                          context,
                                          subject: summary.subject,
                                        );
                                      } else if (action == 'delete') {
                                        await SubjectEditDialog.confirmDelete(
                                          context,
                                          summary.subject,
                                        );
                                      }
                                    },
                                    itemBuilder: (ctx) => [
                                      const PopupMenuItem(
                                        value: 'edit',
                                        height: 36,
                                        child: Text(
                                          '编辑课程信息',
                                          style: TextStyle(fontSize: 13),
                                        ),
                                      ),
                                      PopupMenuItem(
                                        value: 'delete',
                                        height: 36,
                                        child: Text(
                                          '删除课程空间',
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: Theme.of(
                                              ctx,
                                            ).colorScheme.error,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              [
                                if (summary.subject.teacher.isNotEmpty)
                                  summary.subject.teacher,
                                '${summary.slotCount} 节排课',
                                '${summary.noteCount} 速记',
                                '${summary.quizCount} 题',
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (summary.wrongQuizCount > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: ws.examBg,
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                '${summary.wrongQuizCount} 错题',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: ws.exam,
                                  fontFeatures: tabularFigureFeatures,
                                ),
                              ),
                            ),
                          ],
                          if (summary.pendingTaskCount > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: ws.urgentBg,
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                '${summary.pendingTaskCount} 待办',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: ws.urgent,
                                  fontFeatures: tabularFigureFeatures,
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
            ),
          ),
        ),
      ),
      ),
      ),
      ),
      ),
    );
  }
}
