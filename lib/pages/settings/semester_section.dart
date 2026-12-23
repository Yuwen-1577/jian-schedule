import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/settings_provider.dart';
import '../../utils/constants.dart';
import '../../widgets/app_toast.dart';
import '../schedule_set_manage_page.dart';
import '../time_setting_page.dart';
import 'settings_widgets.dart';

class SemesterSection extends StatelessWidget {
  const SemesterSection({super.key});

  Future<void> _pickSemesterStart(
    BuildContext context,
    ScheduleProvider provider,
  ) async {
    final date = await showDatePicker(
      context: context,
      initialDate: provider.semesterStart,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (date == null || !context.mounted) return;

    final normalized = normalizeSemesterStart(date);
    await provider.setSemesterStart(normalized);
    if (!context.mounted) return;
    await context.read<SettingsProvider>().markSemesterStartConfirmed(true);
    if (!context.mounted || normalized == date) return;

    AppToast.show(
      context,
      '已自动调整为本周周一：${normalized.year}年${normalized.month}月${normalized.day}日',
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScheduleProvider>();
    final actualTeachingWeek = provider.actualTeachingWeek;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: '学期与课表设置'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.date_range),
                title: const Text('第一教学周周一'),
                subtitle: Text(
                  '${provider.semesterStart.year}年${provider.semesterStart.month}月${provider.semesterStart.day}日',
                ),
                trailing: const Icon(Icons.edit, size: 18),
                onTap: () => _pickSemesterStart(context, provider),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.today),
                title: const Text('当前教学周'),
                subtitle: Text(
                  actualTeachingWeek == null
                      ? '当前日期不在本学期内'
                      : '第 $actualTeachingWeek 周',
                ),
                trailing: const Text('自动计算'),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.schedule_outlined),
                title: const Text('上课时间表'),
                subtitle: Text('当前共 ${provider.timeSlots.length} 节课'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const TimeSettingPage()),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.layers_outlined),
                title: const Text('学期 / 课表集管理'),
                subtitle: Text(
                  '${provider.activeSet?.name ?? '默认课表'}（共 ${provider.scheduleSets.length} 个）',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const ScheduleSetManagePage(),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}
