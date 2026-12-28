import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
import '../models/course.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/notification_service.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import '../widgets/app_toast.dart';
import '../widgets/color_picker.dart';
import '../widgets/motion_widgets.dart';

/// Android 保存带提醒的课程或任务后，若系统通知权限尚未开启，主动说明并引导开启。
Future<void> promptAndroidReminderPermissionIfNeeded(
  BuildContext context, {
  required String featureLabel,
}) async {
  if (kIsWeb ||
      !Platform.isAndroid ||
      (!kReleaseMode && Platform.environment.containsKey('FLUTTER_TEST'))) {
    return;
  }
  final enabled = await NotificationService().areNotificationsEnabled();
  if (enabled || !context.mounted) return;
  final shouldRequest = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('开启通知权限以接收提醒'),
      content: Text(
        '你已为该$featureLabel开启提前提醒，但系统通知权限尚未授权；不开启将无法在到点时推送通知。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('暂不开启'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('立即开启'),
        ),
      ],
    ),
  );
  if (shouldRequest != true || !context.mounted) return;
  final granted = await NotificationService().requestPermissions();
  if (!context.mounted) return;
  AppToast.show(
    context,
    granted
        ? '已开启系统通知，提醒将按时推送'
        : '通知权限未授予，可在「设置 → 提醒与通知」随时开启',
    isError: !granted,
  );
}

class CourseEditBottomSheet extends StatefulWidget {
  final Course? initialCourse;
  final int? initialDay;
  final int? initialStartPeriod;
  final int? initialDuration;
  final List<int>? initialWeeks;

  const CourseEditBottomSheet({
    super.key,
    this.initialCourse,
    this.initialDay,
    this.initialStartPeriod,
    this.initialDuration,
    this.initialWeeks,
  });

  static Future<void> show(
    BuildContext context, {
    Course? course,
    int? day,
    int? startPeriod,
    int? duration,
    List<int>? initialWeeks,
  }) {
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final editor = CourseEditBottomSheet(
      initialCourse: course,
      initialDay: day,
      initialStartPeriod: startPeriod,
      initialDuration: duration,
      initialWeeks: initialWeeks,
    );
    if (wide) {
      return showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540, maxHeight: 720),
            child: editor,
          ),
        ),
      );
    }
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.92,
          ),
          child: editor,
        ),
      ),
    );
  }

  @override
  State<CourseEditBottomSheet> createState() => _CourseEditBottomSheetState();
}

class _ExtraCourseSlot {
  _ExtraCourseSlot({
    required this.day,
    required this.startPeriod,
    required this.duration,
    required this.room,
    required List<int> activeWeeks,
  }) : activeWeeks = List<int>.from(activeWeeks)..sort();

  int day;
  int startPeriod;
  int duration;
  String room;
  List<int> activeWeeks;

  String get formattedWeeks => Course(
    id: '',
    name: '',
    day: day,
    startPeriod: startPeriod,
    duration: duration,
    activeWeeks: activeWeeks,
  ).formattedWeeks;

  String snapshot() =>
      '$day:$startPeriod:$duration:$room:${(List<int>.from(activeWeeks)..sort()).join(',')}';
}

class _CourseEditBottomSheetState extends State<CourseEditBottomSheet> {
  static const List<int> _reminderOptions = [0, 5, 10, 15, 30, 60];

  final _formKey = GlobalKey<FormState>();
  bool _showAdvanced = false;
  final List<_ExtraCourseSlot> _extraSlots = [];

  late TextEditingController _nameCtrl;
  late TextEditingController _roomCtrl;
  late TextEditingController _teacherCtrl;
  late TextEditingController _noteCtrl;
  late int _day;
  late int _startPeriod;
  late int _duration;
  late List<int> _activeWeeks;
  late int _colorValue;
  late int _reminderMinutesBefore;
  int? _reminderDropdownValue;
  bool _submitting = false;
  bool _allowPop = false;
  bool _boundsNormalized = false;
  String? _weeksError;
  late String _initialSnapshot;

  @override
  void initState() {
    super.initState();
    final course = widget.initialCourse;
    _nameCtrl = TextEditingController(text: course?.name ?? '');
    _roomCtrl = TextEditingController(text: course?.room ?? '');
    _teacherCtrl = TextEditingController(text: course?.teacher ?? '');
    _noteCtrl = TextEditingController(text: course?.note ?? '');

    _day = course?.day ?? widget.initialDay ?? DateTime.now().weekday;
    _startPeriod = course?.startPeriod ?? widget.initialStartPeriod ?? 1;
    _duration = course?.duration ?? widget.initialDuration ?? 2;
    _activeWeeks = List.from(course?.activeWeeks ?? []);
    if (_activeWeeks.isEmpty && course == null) {
      final presetWeeks = widget.initialWeeks;
      _activeWeeks = (presetWeeks != null && presetWeeks.isNotEmpty)
          ? (List<int>.from(presetWeeks)..sort())
          : List.generate(16, (i) => i + 1);
    }
    _colorValue = course?.colorValue ?? presetColors[0];
    final reminder = course?.reminderMinutesBefore ?? 15;
    _reminderMinutesBefore = reminder;
    _reminderDropdownValue = _reminderOptions.contains(reminder)
        ? reminder
        : null;
    _initialSnapshot = _formSnapshot();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_boundsNormalized) {
      _boundsNormalized = true;
      final provider = context.read<ScheduleProvider>();
      final maxPeriods = provider.timeSlots.length;
      if (maxPeriods > 0) {
        _startPeriod = _startPeriod.clamp(1, maxPeriods);
        final maxDur = (maxPeriods - _startPeriod + 1).clamp(1, maxPeriods);
        _duration = _duration.clamp(1, maxDur);
      }
      if (widget.initialCourse == null &&
          (widget.initialWeeks == null || widget.initialWeeks!.isEmpty)) {
        final semesterMax = provider.maxWeeks.clamp(1, maxWeekCount);
        final defaultEnd = semesterMax < 16 ? semesterMax : 16;
        _activeWeeks = List.generate(defaultEnd, (i) => i + 1);
      }
      _initialSnapshot = _formSnapshot();
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _roomCtrl.dispose();
    _teacherCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _editTime() async {
    final provider = context.read<ScheduleProvider>();
    final maxPeriods = provider.timeSlots.length;
    if (maxPeriods == 0) return;

    int tempDay = _day;
    int tempStart = _startPeriod.clamp(1, maxPeriods);
    int tempDuration = _duration;
    if (tempStart + tempDuration - 1 > maxPeriods) {
      tempDuration = maxPeriods - tempStart + 1;
    }

    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final cs = Theme.of(ctx).colorScheme;
            return AlertDialog(
              title: const Text('修改上课时间', style: TextStyle(fontSize: 18)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('星期'),
                      DropdownButton<int>(
                        value: tempDay,
                        underline: const SizedBox(),
                        items: List.generate(
                          7,
                          (i) => DropdownMenuItem(
                            value: i + 1,
                            child: Text(weekdayNames[i]),
                          ),
                        ),
                        onChanged: (v) => setDialogState(() => tempDay = v!),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('开始节次'),
                      DropdownButton<int>(
                        value: tempStart,
                        underline: const SizedBox(),
                        items: List.generate(
                          maxPeriods,
                          (i) => DropdownMenuItem(
                            value: i + 1,
                            child: Text('第 ${i + 1} 节'),
                          ),
                        ),
                        onChanged: (v) {
                          setDialogState(() {
                            tempStart = v!;
                            if (tempStart + tempDuration - 1 > maxPeriods) {
                              tempDuration = maxPeriods - tempStart + 1;
                            }
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('持续节次'),
                      DropdownButton<int>(
                        value: tempDuration,
                        underline: const SizedBox(),
                        items: List.generate(
                          maxPeriods - tempStart + 1,
                          (i) => DropdownMenuItem(
                            value: i + 1,
                            child: Text('${i + 1} 节'),
                          ),
                        ),
                        onChanged: (v) =>
                            setDialogState(() => tempDuration = v!),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  style: TextButton.styleFrom(foregroundColor: cs.primary),
                  child: const Text('确定'),
                ),
              ],
            );
          },
        );
      },
    );

    if (result == true) {
      setState(() {
        _day = tempDay;
        _startPeriod = tempStart;
        _duration = tempDuration;
      });
    }
  }

  String _formatActiveWeeks() {
    if (_activeWeeks.isEmpty) return '未设置';
    final tempCourse = Course(
      id: '',
      name: '',
      day: 1,
      startPeriod: 1,
      activeWeeks: _activeWeeks,
    );
    return tempCourse.formattedWeeks;
  }

  String _formatReminder(int minutes) {
    if (minutes <= 0) return '不提醒';
    if (minutes >= 60) return '1小时前';
    return '$minutes分钟前';
  }

  Future<void> _editWeeks() async {
    final tempWeeks = List<int>.from(_activeWeeks);
    final cs = Theme.of(context).colorScheme;
    final semesterMaxWeeks =
        context.read<ScheduleProvider>().maxWeeks.clamp(1, maxWeekCount);
    final gridWeekCount = tempWeeks
        .fold<int>(semesterMaxWeeks, (maxW, w) => w > maxW ? w : maxW)
        .clamp(1, maxWeekCount);

    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              contentPadding: const EdgeInsets.all(16),
              title: const Text(
                '选择上课周数',
                style: TextStyle(fontSize: 18),
                textAlign: TextAlign.center,
              ),
              content: SizedBox(
                width: 320,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: GridView.builder(
                          shrinkWrap: true,
                          itemCount: gridWeekCount,
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 5,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                              ),
                          itemBuilder: (context, index) {
                            final week = index + 1;
                            final isSelected = tempWeeks.contains(week);
                            return Semantics(
                              button: true,
                              selected: isSelected,
                              label: '第$week周',
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () {
                                  setDialogState(() {
                                    if (isSelected) {
                                      tempWeeks.remove(week);
                                    } else {
                                      tempWeeks.add(week);
                                    }
                                  });
                                },
                                child: ExcludeSemantics(
                                  child: Container(
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: isSelected
                                          ? cs.primary
                                          : cs.surfaceContainerHigh,
                                    ),
                                    child: Text(
                                      '$week',
                                      style: TextStyle(
                                        color: isSelected
                                            ? cs.onPrimary
                                            : cs.onSurface,
                                        fontWeight: isSelected
                                            ? FontWeight.bold
                                            : FontWeight.normal,
                                        fontFeatures: tabularFigureFeatures,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 4,
                        alignment: WrapAlignment.center,
                        children: [
                          if (semesterMaxWeeks > 16)
                            TextButton(
                              onPressed: () {
                                setDialogState(() {
                                  tempWeeks
                                    ..clear()
                                    ..addAll(List.generate(16, (i) => i + 1));
                                });
                              },
                              child: const Text('1–16周'),
                            ),
                          TextButton(
                            onPressed: () {
                              setDialogState(() {
                                tempWeeks
                                  ..clear()
                                  ..addAll(
                                    List.generate(
                                      semesterMaxWeeks,
                                      (i) => i + 1,
                                    ),
                                  );
                              });
                            },
                            child: const Text('全学期'),
                          ),
                          TextButton(
                            onPressed: () {
                              setDialogState(() {
                                tempWeeks
                                  ..clear()
                                  ..addAll(
                                    List.generate(
                                      semesterMaxWeeks,
                                      (i) => i + 1,
                                    ).where((w) => w % 2 == 1),
                                  );
                              });
                            },
                            child: const Text('单周'),
                          ),
                          TextButton(
                            onPressed: () {
                              setDialogState(() {
                                tempWeeks
                                  ..clear()
                                  ..addAll(
                                    List.generate(
                                      semesterMaxWeeks,
                                      (i) => i + 1,
                                    ).where((w) => w % 2 == 0),
                                  );
                              });
                            },
                            child: const Text('双周'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: tempWeeks.isEmpty
                      ? null
                      : () => Navigator.pop(ctx, true),
                  style: TextButton.styleFrom(foregroundColor: cs.primary),
                  child: const Text('确定'),
                ),
              ],
            );
          },
        );
      },
    );

    if (result == true) {
      setState(() {
        _activeWeeks = tempWeeks;
        _weeksError = null;
      });
    }
  }

  Future<void> _addOrEditExtraSlot({int? editIndex}) async {
    final provider = context.read<ScheduleProvider>();
    final slotsCount = provider.timeSlots.length;
    final maxPeriods = slotsCount > 0 ? slotsCount : 12;
    final semesterMaxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);
    final existing = editIndex != null ? _extraSlots[editIndex] : null;

    int tempDay = existing?.day ??
        (_extraSlots.isEmpty
            ? ((_day + 1) <= 5 ? _day + 2 : 1).clamp(1, 7)
            : ((_extraSlots.last.day % 7) + 1));
    int tempStart = (existing?.startPeriod ?? _startPeriod).clamp(1, maxPeriods);
    int tempDuration = (existing?.duration ?? _duration).clamp(
      1,
      (maxPeriods - tempStart + 1).clamp(1, maxPeriods),
    );
    var tempWeeks = List<int>.from(
      existing != null && existing.activeWeeks.isNotEmpty
          ? existing.activeWeeks
          : _activeWeeks,
    )..sort();
    if (tempWeeks.isEmpty) {
      final defaultEnd = semesterMaxWeeks < 16 ? semesterMaxWeeks : 16;
      tempWeeks = List.generate(defaultEnd, (i) => i + 1);
    }
    var showWeekGrid = false;
    final roomCtrl = TextEditingController(
      text: existing?.room ?? _roomCtrl.text.trim(),
    );

    final weeksAll = List.generate(semesterMaxWeeks, (i) => i + 1);
    final weeks1to16 =
        semesterMaxWeeks > 16 ? List.generate(16, (i) => i + 1) : null;
    final weeksOdd = weeksAll.where((w) => w % 2 == 1).toList();
    final weeksEven = weeksAll.where((w) => w % 2 == 0).toList();

    // UI-03：由 OwnedControllersScope 随退场动画结束释放 roomCtrl，杜绝关闭动画期 UAF
    final savedRoom = await showDialog<String>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [roomCtrl],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final cs = Theme.of(ctx).colorScheme;
            final maxDur = (maxPeriods - tempStart + 1).clamp(1, maxPeriods);
            final safeDur = tempDuration.clamp(1, maxDur);
            final gridWeekCount = tempWeeks
                .fold<int>(semesterMaxWeeks, (maxW, w) => w > maxW ? w : maxW)
                .clamp(1, maxWeekCount);
            final formatted = Course(
              id: '',
              name: '',
              day: tempDay,
              startPeriod: tempStart,
              duration: safeDur,
              activeWeeks: tempWeeks,
            ).formattedWeeks;

            return AlertDialog(
              title: Text(
                existing == null ? '添加额外上课时间段' : '修改额外上课时间段',
                style: const TextStyle(fontSize: 17),
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: tempDay.clamp(1, 7),
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '星期',
                                isDense: true,
                              ),
                              items: List.generate(
                                7,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text(weekdayNames[i]),
                                ),
                              ),
                              onChanged: (v) {
                                if (v != null) {
                                  setDialogState(() => tempDay = v);
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: tempStart,
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '开始',
                                isDense: true,
                              ),
                              items: List.generate(
                                maxPeriods,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text('第${i + 1}节'),
                                ),
                              ),
                              onChanged: (v) {
                                if (v == null) return;
                                setDialogState(() {
                                  tempStart = v;
                                  final remain = maxPeriods - tempStart + 1;
                                  if (tempDuration > remain) {
                                    tempDuration = remain.clamp(1, maxPeriods);
                                  }
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: safeDur,
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '持续',
                                isDense: true,
                              ),
                              items: List.generate(
                                maxDur,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text('${i + 1}节'),
                                ),
                              ),
                              onChanged: (v) {
                                if (v != null) {
                                  setDialogState(() => tempDuration = v);
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: roomCtrl,
                        style: const TextStyle(fontSize: 13.5),
                        decoration: const InputDecoration(
                          labelText: '此时段教室（可选）',
                          hintText: '留空则沿用主时段教室',
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Text(
                            '上课周数：',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              tempWeeks.isEmpty ? '请至少选一周' : formatted,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: tempWeeks.isEmpty
                                    ? cs.error
                                    : cs.primary,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          TextButton(
                            onPressed: () => setDialogState(
                              () => showWeekGrid = !showWeekGrid,
                            ),
                            child: Text(
                              showWeekGrid ? '收起周次' : '按周点选',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          if (_activeWeeks.isNotEmpty)
                            ChoiceChip(
                              label: const Text(
                                '同主时段',
                                style: TextStyle(fontSize: 11.5),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _sameWeeks(tempWeeks, _activeWeeks),
                              onSelected: (_) => setDialogState(() {
                                tempWeeks = List<int>.from(_activeWeeks)..sort();
                              }),
                            ),
                          for (final preset in [
                            if (weeks1to16 != null) ('1–16周', weeks1to16),
                            ('全学期', weeksAll),
                            ('单周', weeksOdd),
                            ('双周', weeksEven),
                          ])
                            ChoiceChip(
                              label: Text(
                                preset.$1,
                                style: const TextStyle(fontSize: 11.5),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _sameWeeks(tempWeeks, preset.$2),
                              onSelected: (_) => setDialogState(() {
                                tempWeeks = List<int>.from(preset.$2);
                              }),
                            ),
                        ],
                      ),
                      if (showWeekGrid) ...[
                        const SizedBox(height: 10),
                        SizedBox(
                          width: 300,
                          height: 180,
                          child: GridView.builder(
                            itemCount: gridWeekCount,
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 5,
                                  mainAxisSpacing: 6,
                                  crossAxisSpacing: 6,
                                ),
                            itemBuilder: (_, idx) {
                              final week = idx + 1;
                              final selected = tempWeeks.contains(week);
                              return Semantics(
                                button: true,
                                selected: selected,
                                label: '第$week周',
                                child: InkWell(
                                  customBorder: const CircleBorder(),
                                  onTap: () => setDialogState(() {
                                    if (selected) {
                                      tempWeeks.remove(week);
                                    } else {
                                      tempWeeks.add(week);
                                      tempWeeks.sort();
                                    }
                                  }),
                                  child: ExcludeSemantics(
                                    child: Container(
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: selected
                                            ? cs.primary
                                            : cs.surfaceContainerHigh,
                                      ),
                                      child: Text(
                                        '$week',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: selected
                                              ? cs.onPrimary
                                              : cs.onSurface,
                                          fontWeight: selected
                                              ? FontWeight.w700
                                              : FontWeight.normal,
                                          fontFeatures: tabularFigureFeatures,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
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
                  onPressed: tempWeeks.isEmpty
                      ? null
                      : () => Navigator.pop(ctx, roomCtrl.text.trim()),
                  child: const Text('确定'),
                ),
              ],
            );
          },
        ),
      ),
    );

    if (savedRoom != null && mounted) {
      final maxDur = (maxPeriods - tempStart + 1).clamp(1, maxPeriods);
      final slot = _ExtraCourseSlot(
        day: tempDay.clamp(1, 7),
        startPeriod: tempStart,
        duration: tempDuration.clamp(1, maxDur),
        room: savedRoom,
        activeWeeks: tempWeeks,
      );
      setState(() {
        if (editIndex != null) {
          _extraSlots[editIndex] = slot;
        } else {
          _extraSlots.add(slot);
        }
      });
    }
  }

  Widget _buildExtraSlotsSection(BuildContext context, ColorScheme cs) {
    final wsColors = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: wsColors.subtleBorder, width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.event_repeat_outlined, size: 15, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _extraSlots.isEmpty
                      ? '同一门课每周上多次？可一次录入全部时段'
                      : '已附带 ${_extraSlots.length} 个额外上课时间段',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _submitting ? null : () => _addOrEditExtraSlot(),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                icon: const Icon(Icons.add, size: 15),
                label: const Text(
                  '添加时间段',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          if (_extraSlots.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (int i = 0; i < _extraSlots.length; i++)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
                  decoration: BoxDecoration(
                    color: wsColors.cardBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: wsColors.subtleBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '时段 ${i + 2}：${weekdayNames[_extraSlots[i].day - 1]} '
                          '第${_extraSlots[i].startPeriod}-${_extraSlots[i].startPeriod + _extraSlots[i].duration - 1}节'
                          '${_extraSlots[i].room.isNotEmpty ? ' · ${_extraSlots[i].room}' : ''}'
                          ' · ${_extraSlots[i].formattedWeeks}',
                          style: const TextStyle(fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        tooltip: '修改此时段',
                        visualDensity: VisualDensity.compact,
                        iconSize: 15,
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: _submitting
                            ? null
                            : () => _addOrEditExtraSlot(editIndex: i),
                      ),
                      IconButton(
                        tooltip: '移除此时段',
                        visualDensity: VisualDensity.compact,
                        iconSize: 15,
                        icon: Icon(Icons.close, color: cs.error),
                        onPressed: _submitting
                            ? null
                            : () => setState(() => _extraSlots.removeAt(i)),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Future<void> _save() async {
    if (_submitting) return;
    if (!_formKey.currentState!.validate()) return;
    if (_activeWeeks.isEmpty) {
      setState(() => _weeksError = '请至少选择一周');
      return;
    }
    final provider = context.read<ScheduleProvider>();
    final maxPeriods = provider.timeSlots.length;
    final safeStart = maxPeriods > 0
        ? _startPeriod.clamp(1, maxPeriods)
        : _startPeriod;
    final safeDur = maxPeriods > 0
        ? _duration.clamp(1, (maxPeriods - safeStart + 1).clamp(1, maxPeriods))
        : _duration;
    final isEditing =
        widget.initialCourse != null && widget.initialCourse!.id.isNotEmpty;
    final trimmedName = _nameCtrl.text.trim();
    final trimmedRoom = _roomCtrl.text.trim();
    final trimmedTeacher = _teacherCtrl.text.trim();
    final trimmedNote = _noteCtrl.text.trim();
    final targetSetId =
        widget.initialCourse?.scheduleSetId ?? provider.activeSetId;

    final course = Course(
      id: isEditing ? widget.initialCourse!.id : const Uuid().v4(),
      subjectId: widget.initialCourse?.subjectId,
      name: trimmedName,
      room: trimmedRoom,
      teacher: trimmedTeacher,
      day: _day.clamp(1, 7),
      startPeriod: safeStart,
      duration: safeDur,
      activeWeeks: List<int>.from(_activeWeeks)..sort(),
      colorValue: _colorValue,
      note: trimmedNote,
      scheduleSetId: targetSetId,
      reminderMinutesBefore: _reminderMinutesBefore,
    );

    final coursesToSave = <Course>[course];
    if (!isEditing && _extraSlots.isNotEmpty) {
      for (final extra in _extraSlots) {
        final extraStart = maxPeriods > 0
            ? extra.startPeriod.clamp(1, maxPeriods)
            : extra.startPeriod;
        final extraDur = maxPeriods > 0
            ? extra.duration.clamp(
                1,
                (maxPeriods - extraStart + 1).clamp(1, maxPeriods),
              )
            : extra.duration;
        final extraWeeks = extra.activeWeeks.isNotEmpty
            ? (List<int>.from(extra.activeWeeks)..sort())
            : (List<int>.from(_activeWeeks)..sort());
        final candidate = Course(
          id: const Uuid().v4(),
          subjectId: widget.initialCourse?.subjectId,
          name: trimmedName,
          room: extra.room.trim().isNotEmpty ? extra.room.trim() : trimmedRoom,
          teacher: trimmedTeacher,
          day: extra.day.clamp(1, 7),
          startPeriod: extraStart,
          duration: extraDur,
          activeWeeks: extraWeeks,
          colorValue: _colorValue,
          note: trimmedNote,
          scheduleSetId: targetSetId,
          reminderMinutesBefore: _reminderMinutesBefore,
        );
        final isExactDup = coursesToSave.any(
          (c) =>
              c.day == candidate.day &&
              c.startPeriod == candidate.startPeriod &&
              c.duration == candidate.duration &&
              _sameWeeks(c.activeWeeks, candidate.activeWeeks),
        );
        if (!isExactDup) {
          coursesToSave.add(candidate);
        }
      }
    }

    // 保存前检测所有待存时段与既有课程（以及多个新建时段之间）是否存在同星期、节次与周次重叠冲突
    final conflicts = <({Course other, List<int> overlapWeeks})>[];
    for (int idx = 0; idx < coursesToSave.length; idx++) {
      final candidate = coursesToSave[idx];
      final newWeeksSet = candidate.activeWeeks.toSet();
      for (final existing in provider.courses) {
        if (existing.id == candidate.id) continue;
        if (existing.day != candidate.day) continue;
        final periodOverlap =
            existing.startPeriod < candidate.startPeriod + candidate.duration &&
            existing.startPeriod + existing.duration > candidate.startPeriod;
        if (!periodOverlap) continue;
        final sharedWeeks =
            existing.activeWeeks.where(newWeeksSet.contains).toList()..sort();
        if (sharedWeeks.isNotEmpty) {
          conflicts.add((other: existing, overlapWeeks: sharedWeeks));
        }
      }
      for (int prev = 0; prev < idx; prev++) {
        final sibling = coursesToSave[prev];
        if (sibling.day != candidate.day) continue;
        final periodOverlap =
            sibling.startPeriod < candidate.startPeriod + candidate.duration &&
            sibling.startPeriod + sibling.duration > candidate.startPeriod;
        if (!periodOverlap) continue;
        final sharedWeeks =
            sibling.activeWeeks.where(newWeeksSet.contains).toList()..sort();
        if (sharedWeeks.isNotEmpty) {
          conflicts.add((other: sibling, overlapWeeks: sharedWeeks));
        }
      }
    }
    if (conflicts.isNotEmpty) {
      final conflictLines = conflicts.take(3).map((item) {
        final wPreview = item.overlapWeeks.length <= 4
            ? '第 ${item.overlapWeeks.join('、')} 周'
            : '第 ${item.overlapWeeks.first}–${item.overlapWeeks.last} 周等 ${item.overlapWeeks.length} 周';
        return '• ${item.other.name}（${weekdayNames[(item.other.day - 1).clamp(0, 6)]} 第${item.other.startPeriod}-${item.other.endPeriod}节，$wPreview）';
      }).join('\n');
      final allowOverlap = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发现课程时间冲突'),
          content: Text(
            '当前排课与以下课程时间重叠：\n\n$conflictLines\n\n是否仍要保存并形成堆叠卡片？（可在格子里点击右下角「+N」切换查看）',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('返回修改'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('仍要保存'),
            ),
          ],
        ),
      );
      if (allowOverlap != true || !mounted) return;
    }

    // 编辑多时段课程且修改了课程名时，明确询问「同步重命名整门课程」还是「仅拆分本节排课」
    var renameWholeSubject = false;
    if (isEditing) {
      final oldName = widget.initialCourse!.name.trim();
      final subjId = widget.initialCourse!.subjectId;
      final siblingCount = (subjId != null && subjId.isNotEmpty)
          ? provider.courses
                .where((c) => c.id != course.id && c.subjectId == subjId)
                .length
          : 0;
      if (oldName != trimmedName && siblingCount > 0) {
        final renameChoice = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('选择课程改名范围'),
            content: Text(
              '「$oldName」在本学期还有另外 $siblingCount 节排课（共享同一课程空间、速记与题库）。\n\n'
              '要将整门课程统一改名为「$trimmedName」，还是仅将当前这一节拆分为独立新课程？',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, null),
                child: const Text('取消'),
              ),
              OutlinedButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('仅拆分本节课'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('同步重命名整门课'),
              ),
            ],
          ),
        );
        if (renameChoice == null || !mounted) return;
        renameWholeSubject = renameChoice;
      }
    }

    setState(() => _submitting = true);
    try {
      if (isEditing) {
        await provider.updateCourse(
          course,
          renameWholeSubject: renameWholeSubject,
        );
      } else {
        await provider.addCourses(coursesToSave);
      }
      if (mounted) {
        try {
          context.read<WorkspaceProvider>().refresh();
        } on ProviderNotFoundException {
          // 单测未挂载 WorkspaceProvider 时安全跳过
        }
      }
      if (!mounted) return;
      if (_reminderMinutesBefore > 0) {
        await promptAndroidReminderPermissionIfNeeded(
          context,
          featureLabel: '课程',
        );
      }
      if (!mounted) return;
      _closeSheet();
    } catch (error) {
      if (!mounted) return;
      setState(() => _submitting = false);
      AppToast.show(context, '保存失败，请重试：$error', isError: true);
    }
  }

  Future<void> _delete() async {
    if (_submitting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除课程'),
        content: const Text('确定要删除这门课程吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      setState(() => _submitting = true);
      final provider = context.read<ScheduleProvider>();
      final deletedCourse = widget.initialCourse!;
      final rootContext = Navigator.of(context).context;
      final overlay = Overlay.maybeOf(context, rootOverlay: true);
      try {
        await provider.deleteCourse(deletedCourse.id);
        if (!mounted) return;
        _closeSheet();
        if (rootContext.mounted) {
          AppToast.show(
            rootContext,
            '已删除排课「${deletedCourse.name}」',
            actionLabel: '撤销',
            onAction: () {
              provider.addCourse(deletedCourse).catchError((Object e) {
                debugPrint('Undo delete course failed: $e');
              });
            },
            duration: const Duration(milliseconds: 5000),
            overlay: overlay,
          );
        }
      } catch (error) {
        if (!mounted) return;
        setState(() => _submitting = false);
        AppToast.show(context, '删除失败，请重试：$error', isError: true);
      }
    }
  }

  String _formSnapshot() {
    final weeks = List<int>.from(_activeWeeks)..sort();
    return [
      _nameCtrl.text,
      _roomCtrl.text,
      _teacherCtrl.text,
      _noteCtrl.text,
      _day,
      _startPeriod,
      _duration,
      weeks.join(','),
      _colorValue,
      _reminderMinutesBefore,
      _extraSlots.map((s) => s.snapshot()).join(';'),
    ].join('|');
  }

  bool get _isDirty => _formSnapshot() != _initialSnapshot;

  void _closeSheet() {
    if (!mounted) return;
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  Future<void> _attemptClose() async {
    if (_submitting) return;
    if (!_isDirty) {
      _closeSheet();
      return;
    }

    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('放弃修改？'),
        content: const Text('尚未保存的课程信息会丢失。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('继续编辑'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('放弃修改'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) {
      _closeSheet();
    }
  }

  bool _sameWeeks(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    final sa = List<int>.from(a)..sort();
    final sb = List<int>.from(b)..sort();
    for (int i = 0; i < sa.length; i++) {
      if (sa[i] != sb[i]) return false;
    }
    return true;
  }

  void _pickDesktopCustomColor() {
    var pickerColor = intToColor(_colorValue);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('自定义课程颜色'),
        content: SingleChildScrollView(
          child: ColorPicker(
            pickerColor: pickerColor,
            onColorChanged: (c) => pickerColor = c,
            enableAlpha: false,
            labelTypes: const [],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              setState(() => _colorValue = pickerColor.toARGB32());
              Navigator.pop(ctx);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isEditing =
        widget.initialCourse != null && widget.initialCourse!.id.isNotEmpty;
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final wsColors = WorkspaceColors.of(context);

    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _attemptClose();
      },
      child: wide
          ? _buildDesktopDialog(context, cs, wsColors, isEditing)
          : _buildMobileSheet(context, cs, isEditing),
    );
  }

  Widget _buildDesktopDialog(
    BuildContext context,
    ColorScheme cs,
    WorkspaceColors wsColors,
    bool isEditing,
  ) {
    final provider = context.watch<ScheduleProvider>();
    final slotsCount = provider.timeSlots.length;
    final maxPeriods = slotsCount > 0 ? slotsCount : 12;
    final safeStart = _startPeriod.clamp(1, maxPeriods);
    final maxDur = (maxPeriods - safeStart + 1).clamp(1, maxPeriods);
    final safeDur = _duration.clamp(1, maxDur);
    final semesterMaxWeeks = provider.maxWeeks.clamp(1, maxWeekCount);

    WorkspaceProvider? ws;
    try {
      ws = context.read<WorkspaceProvider>();
    } on ProviderNotFoundException {
      ws = null;
    }
    final subjects = (!isEditing && ws != null)
        ? ws.subjects
        : const <SubjectSummary>[];

    final weeksAll = List.generate(semesterMaxWeeks, (i) => i + 1);
    final weeks1to16 = semesterMaxWeeks > 16
        ? List.generate(16, (i) => i + 1)
        : null;
    final weeksOdd = weeksAll.where((w) => w % 2 == 1).toList();
    final weeksEven = weeksAll.where((w) => w % 2 == 0).toList();

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (!_submitting) _attemptClose();
        },
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
          if (!_submitting) _save();
        },
      },
      child: Focus(
        autofocus: isEditing,
        child: Container(
        color: wsColors.cardBg,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部标题栏：左标题 + 右侧删除/关闭（与其他桌面弹窗一致）
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Gap.lg,
                  Gap.md,
                  Gap.sm,
                  Gap.sm,
                ),
                child: Row(
                  children: [
                    Icon(
                      isEditing
                          ? Icons.edit_calendar_outlined
                          : Icons.calendar_month_outlined,
                      size: 18,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isEditing ? '编辑排课' : '新建课程',
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (isEditing)
                      IconButton(
                        tooltip: '删除课程',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.delete_outline,
                          size: 18,
                          color: cs.error,
                        ),
                        onPressed: _submitting ? null : _delete,
                      ),
                    IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: _submitting ? null : _attemptClose,
                    ),
                  ],
                ),
              ),
              Divider(color: wsColors.subtleBorder),

              // 表单内容区
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(Gap.lg),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (subjects.isNotEmpty) ...[
                        Text(
                          '快速复用本学期已有课程',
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
                            for (final s in subjects.take(8))
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                avatar: Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: intToColor(s.subject.colorValue),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                label: Text(
                                  s.subject.name,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                onPressed: () {
                                  setState(() {
                                    _nameCtrl.text = s.subject.name;
                                    _teacherCtrl.text = s.subject.teacher;
                                    _colorValue = s.subject.colorValue;
                                  });
                                },
                              ),
                          ],
                        ),
                        const SizedBox(height: Gap.md),
                      ],

                      TextFormField(
                        controller: _nameCtrl,
                        autofocus: !isEditing,
                        style: const TextStyle(fontSize: 14),
                        decoration: const InputDecoration(
                          labelText: '课程名称 *',
                          hintText: '例如：高等数学',
                          isDense: true,
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? '请输入名称' : null,
                      ),
                      const SizedBox(height: Gap.md),
                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _roomCtrl,
                              style: const TextStyle(fontSize: 14),
                              decoration: const InputDecoration(
                                labelText: '教室',
                                hintText: '如 致知楼 A301',
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: Gap.md),
                          Expanded(
                            child: TextFormField(
                              controller: _teacherCtrl,
                              style: const TextStyle(fontSize: 14),
                              decoration: const InputDecoration(
                                labelText: '教师',
                                hintText: '授课教师',
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Gap.md),

                      // 桌面内联三列排课时间（免去嵌套二级弹窗）
                      Row(
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: _day.clamp(1, 7),
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '星期',
                                isDense: true,
                              ),
                              items: List.generate(
                                7,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text(weekdayNames[i]),
                                ),
                              ),
                              onChanged: (v) {
                                if (v != null) setState(() => _day = v);
                              },
                            ),
                          ),
                          const SizedBox(width: Gap.sm),
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: safeStart,
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '开始节次',
                                isDense: true,
                              ),
                              items: List.generate(
                                maxPeriods,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text('第 ${i + 1} 节'),
                                ),
                              ),
                              onChanged: (v) {
                                if (v == null) return;
                                setState(() {
                                  _startPeriod = v;
                                  final remain = maxPeriods - _startPeriod + 1;
                                  if (_duration > remain) {
                                    _duration = remain.clamp(1, maxPeriods);
                                  }
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: Gap.sm),
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: safeDur,
                              isDense: true,
                              decoration: const InputDecoration(
                                labelText: '持续节次',
                                isDense: true,
                              ),
                              items: List.generate(
                                maxDur,
                                (i) => DropdownMenuItem(
                                  value: i + 1,
                                  child: Text('${i + 1} 节'),
                                ),
                              ),
                              onChanged: (v) {
                                if (v != null) setState(() => _duration = v);
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Gap.md),

                      // 上课周数快捷预设 + 自定义
                      Row(
                        children: [
                          Text(
                            '上课周数',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _weeksError ?? _formatActiveWeeks(),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: _weeksError != null
                                    ? cs.error
                                    : cs.primary,
                                fontFeatures: tabularFigureFeatures,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final preset in [
                            if (weeks1to16 != null) ('1–16周', weeks1to16),
                            ('全学期', weeksAll),
                            ('单周', weeksOdd),
                            ('双周', weeksEven),
                          ])
                            ChoiceChip(
                              label: Text(
                                preset.$1,
                                style: const TextStyle(fontSize: 12),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _sameWeeks(_activeWeeks, preset.$2),
                              onSelected: (_) {
                                setState(() {
                                  _activeWeeks = List<int>.from(preset.$2);
                                  _weeksError = null;
                                });
                              },
                            ),
                          OutlinedButton.icon(
                            onPressed: _editWeeks,
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(0, 30),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                            ),
                            icon: const Icon(
                              Icons.date_range_outlined,
                              size: 14,
                            ),
                            label: const Text(
                              '自定义…',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      if (!isEditing) ...[
                        const SizedBox(height: Gap.md),
                        _buildExtraSlotsSection(context, cs),
                      ],
                      const SizedBox(height: Gap.md),

                      // 紧凑单行课程配色
                      Text(
                        '课程颜色',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (int i = 0; i < presetColors.length; i++)
                            Semantics(
                              button: true,
                              selected: _colorValue == presetColors[i],
                              label: '课程颜色 ${i + 1}',
                              child: Tooltip(
                                message: '课程颜色 ${i + 1}',
                                child: ExcludeSemantics(
                                  child: InkWell(
                                    onTap: () => setState(
                                      () => _colorValue = presetColors[i],
                                    ),
                                    customBorder: const CircleBorder(),
                                    child: Container(
                                      width: 26,
                                      height: 26,
                                      decoration: BoxDecoration(
                                        color: intToColor(presetColors[i]),
                                        shape: BoxShape.circle,
                                        border: _colorValue == presetColors[i]
                                            ? Border.all(
                                                color: cs.onSurface,
                                                width: 2,
                                              )
                                            : Border.all(
                                                color: wsColors.subtleBorder,
                                                width: 0.75,
                                              ),
                                      ),
                                      child: _colorValue == presetColors[i]
                                          ? Icon(
                                              Icons.check,
                                              size: 13,
                                              color: isDarkColor(
                                                      presetColors[i])
                                                  ? Colors.white
                                                  : Colors.black87,
                                            )
                                          : null,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          Semantics(
                            button: true,
                            selected: !presetColors.contains(_colorValue),
                            label: '自定义课程颜色',
                            child: Tooltip(
                              message: '自定义颜色',
                              child: ExcludeSemantics(
                                child: InkWell(
                                  onTap: _pickDesktopCustomColor,
                                  customBorder: const CircleBorder(),
                                  child: Container(
                                    width: 26,
                                    height: 26,
                                    decoration: BoxDecoration(
                                      color: !presetColors.contains(_colorValue)
                                          ? intToColor(_colorValue)
                                          : null,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color:
                                            !presetColors.contains(_colorValue)
                                            ? cs.onSurface
                                            : wsColors.subtleBorder,
                                        width:
                                            !presetColors.contains(_colorValue)
                                            ? 2
                                            : 1,
                                      ),
                                    ),
                                    child: !presetColors.contains(_colorValue)
                                        ? Icon(
                                            Icons.check,
                                            size: 13,
                                            color: isDarkColor(_colorValue)
                                                ? Colors.white
                                                : Colors.black87,
                                          )
                                        : Icon(
                                            Icons.palette_outlined,
                                            size: 13,
                                            color: cs.onSurfaceVariant,
                                          ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Gap.md),
                      // 课前提醒与课程备注（与移动端双向对齐）
                      Row(
                        children: [
                          Text(
                            '课前提醒',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: Gap.md),
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              initialValue: _reminderDropdownValue,
                              isDense: true,
                              decoration: const InputDecoration(
                                contentPadding: EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                              ),
                              hint: Text(
                                '保留 ${_formatReminder(_reminderMinutesBefore)}',
                              ),
                              items: _reminderOptions
                                  .map(
                                    (minutes) => DropdownMenuItem<int>(
                                      value: minutes,
                                      child: Text(_formatReminder(minutes)),
                                    ),
                                  )
                                  .toList(),
                              onChanged: _submitting
                                  ? null
                                  : (value) {
                                      if (value == null) return;
                                      setState(() {
                                        _reminderDropdownValue = value;
                                        _reminderMinutesBefore = value;
                                      });
                                    },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Gap.md),
                      TextFormField(
                        controller: _noteCtrl,
                        minLines: 1,
                        maxLines: 3,
                        style: const TextStyle(fontSize: 13.5),
                        decoration: const InputDecoration(
                          labelText: '课程备注（可选）',
                          hintText: '例如：带实验报告、考核方式、参考教材…',
                          isDense: true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // 底部桌面标准操作栏
              Divider(color: wsColors.subtleBorder),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Gap.lg,
                  vertical: Gap.md,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '提示：Ctrl+Enter 快速保存 · 单击空白格或拖拽调课',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: Gap.sm),
                    OutlinedButton(
                      onPressed: _submitting ? null : _attemptClose,
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: Gap.sm),
                    FilledButton(
                      onPressed: _submitting ? null : _save,
                      child: _submitting
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: cs.onPrimary,
                              ),
                            )
                          : const Text('保存'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildMobileSheet(
    BuildContext context,
    ColorScheme cs,
    bool isEditing,
  ) {
    WorkspaceProvider? ws;
    try {
      ws = context.read<WorkspaceProvider>();
    } on ProviderNotFoundException {
      ws = null;
    }
    final subjects = (widget.initialCourse == null && ws != null)
        ? ws.subjects
        : const <SubjectSummary>[];

    return Container(
      padding: const EdgeInsets.all(Gap.xl),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppRadius.lg),
        ),
      ),
      child: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: '关闭',
                    onPressed: _submitting ? null : _attemptClose,
                  ),
                  Expanded(
                    child: Text(
                      isEditing ? '编辑课程' : '添加课程',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                        color: cs.onSurface,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                  if (isEditing)
                    IconButton(
                      icon: Icon(Icons.delete_outline, color: cs.error),
                      tooltip: '删除课程',
                      onPressed: _submitting ? null : _delete,
                    )
                  else
                    const SizedBox(width: 48),
                ],
              ),
              const SizedBox(height: Gap.xl),
              if (subjects.isNotEmpty) ...[
                Text(
                  '快速复用已有课程',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final s in subjects.take(6))
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        avatar: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: intToColor(s.subject.colorValue),
                            shape: BoxShape.circle,
                          ),
                        ),
                        label: Text(
                          s.subject.name,
                          style: const TextStyle(fontSize: 12),
                        ),
                        onPressed: () {
                          setState(() {
                            _nameCtrl.text = s.subject.name;
                            _teacherCtrl.text = s.subject.teacher;
                            _colorValue = s.subject.colorValue;
                          });
                        },
                      ),
                  ],
                ),
                const SizedBox(height: Gap.md),
              ],
              TextFormField(
                controller: _nameCtrl,
                decoration: const InputDecoration(labelText: '课程名称'),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? '请输入名称' : null,
              ),
              const SizedBox(height: Gap.md),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _roomCtrl,
                      decoration: const InputDecoration(labelText: '教室'),
                    ),
                  ),
                  const SizedBox(width: Gap.md),
                  Expanded(
                    child: TextFormField(
                      controller: _teacherCtrl,
                      decoration: const InputDecoration(labelText: '教师'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Gap.lg),

              Material(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: InkWell(
                  onTap: _editTime,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: Padding(
                    padding: const EdgeInsets.all(Gap.md),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '上课时间',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                        Row(
                          children: [
                            Text(
                              '${weekdayNames[_day - 1]} 第$_startPeriod-${_startPeriod + _duration - 1}节',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(width: Gap.sm),
                            Icon(
                              Icons.edit_outlined,
                              size: 16,
                              color: cs.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: Gap.md),
              Material(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: InkWell(
                  onTap: _editWeeks,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: Padding(
                    padding: const EdgeInsets.all(Gap.md),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '上课周数',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                        Expanded(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Flexible(
                                child: Text(
                                  _formatActiveWeeks(),
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.right,
                                ),
                              ),
                              const SizedBox(width: Gap.sm),
                              Icon(
                                Icons.edit_outlined,
                                size: 16,
                                color: cs.onSurfaceVariant,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_weeksError != null) ...[
                const SizedBox(height: Gap.xs),
                Text(
                  _weeksError!,
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ],
              if (!isEditing) ...[
                const SizedBox(height: Gap.md),
                _buildExtraSlotsSection(context, cs),
              ],

              const SizedBox(height: Gap.md),
              Material(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Gap.md,
                    vertical: Gap.sm,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '上课提醒',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      DropdownButton<int>(
                        value: _reminderDropdownValue,
                        hint: Text(
                          '保留 ${_formatReminder(_reminderMinutesBefore)}',
                        ),
                        underline: const SizedBox(),
                        items: _reminderOptions
                            .map(
                              (minutes) => DropdownMenuItem<int>(
                                value: minutes,
                                child: Text(_formatReminder(minutes)),
                              ),
                            )
                            .toList(),
                        onChanged: (value) {
                          if (value == null) return;
                          setState(() {
                            _reminderDropdownValue = value;
                            _reminderMinutesBefore = value;
                          });
                        },
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: Gap.md),
              TextFormField(
                controller: _noteCtrl,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '课程备注（可选）',
                  hintText: '考核方式、实验安排或教材提醒…',
                ),
              ),

              const SizedBox(height: Gap.lg),
              Semantics(
                button: true,
                expanded: _showAdvanced,
                child: InkWell(
                  onTap: _submitting
                      ? null
                      : () => setState(() => _showAdvanced = !_showAdvanced),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          '高级选项（颜色）',
                          style: TextStyle(color: cs.primary, fontSize: 13),
                        ),
                        Icon(
                          _showAdvanced
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          color: cs.primary,
                          size: 18,
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              if (_showAdvanced) ...[
                const SizedBox(height: Gap.lg),
                CourseColorPicker(
                  selectedColor: _colorValue,
                  onColorSelected: (c) => setState(() => _colorValue = c),
                ),
              ],

              const SizedBox(height: Gap.xl),
              SafeArea(
                top: false,
                child: FilledButton(
                  onPressed: _submitting ? null : _save,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(double.infinity, 50),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                  ),
                  child: _submitting
                      ? SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.onPrimary,
                          ),
                        )
                      : const Text(
                          '保存',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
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
