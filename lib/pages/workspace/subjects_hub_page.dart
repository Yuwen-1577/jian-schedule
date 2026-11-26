import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/schedule_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../utils/constants.dart';
import 'subject_space_view.dart';

/// 「课程中心」：窄屏下为干净卡片列表（点击推入课程空间），宽屏下自动升级为 Master-Detail 分栏工作区。
class SubjectsHubPage extends StatefulWidget {
  const SubjectsHubPage({super.key});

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
    final nameCtrl = TextEditingController();
    final teacherCtrl = TextEditingController();
    var selectedColor = presetColors.first;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('新建课程空间'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: '课程名称 *',
                    hintText: '例如：中国近现代史纲要',
                  ),
                ),
                const SizedBox(height: Gap.md),
                TextField(
                  controller: teacherCtrl,
                  decoration: const InputDecoration(labelText: '授课教师（可选）'),
                ),
                const SizedBox(height: Gap.md),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final c in presetColors.take(8))
                      InkWell(
                        onTap: () => setDialogState(() => selectedColor = c),
                        customBorder: const CircleBorder(),
                        child: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: intToColor(c),
                            shape: BoxShape.circle,
                            border: selectedColor == c
                                ? Border.all(
                                    color: Theme.of(ctx).colorScheme.onSurface,
                                    width: 2.5,
                                  )
                                : null,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );

    final name = nameCtrl.text.trim();
    final teacher = teacherCtrl.text.trim();
    nameCtrl.dispose();
    teacherCtrl.dispose();

    if (confirmed != true || name.isEmpty || !mounted) return;
    await context.read<WorkspaceProvider>().createSubject(
      name: name,
      teacher: teacher,
      colorValue: selectedColor,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ws = context.watch<WorkspaceProvider>();
    final schedule = context.watch<ScheduleProvider>();
    final wsColors = WorkspaceColors.of(context);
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

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = isDesktopLayout(constraints.maxWidth);

        final listPane = Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Gap.lg,
                Gap.lg,
                Gap.lg,
                Gap.sm,
              ),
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
            const SizedBox(height: Gap.xs),
            Expanded(
              child: filtered.isEmpty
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
                        final selected =
                            wide && ws.selectedSubjectId == item.subject.id;
                        return _SubjectSummaryCard(
                          summary: item,
                          selected: selected,
                          onTap: () {
                            ws.selectSubject(item.subject.id);
                            if (!wide) {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => SubjectSpacePage(
                                    subjectId: item.subject.id,
                                  ),
                                ),
                              );
                            }
                          },
                        );
                      },
                    ),
            ),
          ],
        );

        if (!wide) {
          return SafeArea(child: listPane);
        }

        // Windows 宽屏：Master-Detail 双栏工作区
        final activeSubjectId =
            ws.selectedSubjectId ??
            (ws.subjects.isNotEmpty ? ws.subjects.first.subject.id : null);

        return Row(
          children: [
            SizedBox(width: 320, child: listPane),
            VerticalDivider(width: 1, color: wsColors.subtleBorder),
            Expanded(
              child: activeSubjectId == null
                  ? Center(
                      child: Text(
                        '在左侧新建或选择一门课程，进入专属学习空间',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  : SubjectSpaceView(subjectId: activeSubjectId),
            ),
          ],
        );
      },
    );
  }
}

class _SubjectSummaryCard extends StatelessWidget {
  const _SubjectSummaryCard({
    required this.summary,
    required this.selected,
    required this.onTap,
  });

  final SubjectSummary summary;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final accent = intToColor(summary.subject.colorValue);

    return Material(
      color: selected ? cs.primary.withValues(alpha: 0.08) : ws.cardBg,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: Container(
          padding: const EdgeInsets.all(Gap.md),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: selected ? cs.primary : ws.subtleBorder,
              width: selected ? 1.2 : 0.75,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 40,
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(AppRadius.full),
                ),
              ),
              const SizedBox(width: Gap.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      summary.subject.name,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (summary.subject.teacher.isNotEmpty)
                          summary.subject.teacher,
                        '${summary.noteCount} 笔记',
                        '${summary.quizCount} 题',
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
              if (summary.pendingTaskCount > 0)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: ws.urgentBg,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                  ),
                  child: Text(
                    '${summary.pendingTaskCount} 待办',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: ws.urgent,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
