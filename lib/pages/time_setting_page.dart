import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/time_slot.dart';
import '../providers/schedule_provider.dart';
import '../services/schedule_data_validator.dart';
import '../utils/time_utils.dart';
import '../widgets/app_toast.dart';

class _EditableSlotItem {
  _EditableSlotItem({required this.uid, required this.slot});

  final int uid;
  final TimeSlot slot;
}

class TimeSettingPage extends StatefulWidget {
  const TimeSettingPage({super.key});

  @override
  State<TimeSettingPage> createState() => _TimeSettingPageState();
}

class _TimeSettingPageState extends State<TimeSettingPage> {
  late List<_EditableSlotItem> _items;
  late String _boundSetId;
  late String _initialSignature;
  int _nextUid = 1;
  bool _saving = false;
  bool _allowPop = false;

  List<_EditableSlotItem> _copySlots(Iterable<TimeSlot> slots) {
    return slots
        .map(
          (slot) => _EditableSlotItem(
            uid: _nextUid++,
            slot: TimeSlot(
              period: slot.period,
              startTime: slot.startTime,
              endTime: slot.endTime,
            ),
          ),
        )
        .toList();
  }

  String _computeSignature() => _items
      .map((e) => '${e.slot.period}:${e.slot.startTime}-${e.slot.endTime}')
      .join('|');

  bool get _isDirty => _computeSignature() != _initialSignature;

  @override
  void initState() {
    super.initState();
    final provider = context.read<ScheduleProvider>();
    _boundSetId = provider.activeSetId;
    _items = _copySlots(provider.timeSlots);
    _initialSignature = _computeSignature();
  }

  Future<void> _pickTime(BuildContext context, int index, bool isStart) async {
    if (_saving) return;
    final slot = _items[index].slot;
    final initialTime = isStart ? slot.startTime : slot.endTime;
    final parts = initialTime.split(':');
    final hour = (parts.length == 2 ? int.tryParse(parts[0]) : null) ?? 8;
    final minute = (parts.length == 2 ? int.tryParse(parts[1]) : null) ?? 0;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: hour.clamp(0, 23),
        minute: minute.clamp(0, 59),
      ),
    );
    if (time != null && mounted) {
      setState(() {
        final formatted =
            '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
        if (isStart) {
          _items[index].slot.startTime = formatted;
        } else {
          _items[index].slot.endTime = formatted;
        }
      });
    }
  }

  void _addSlot() {
    if (_saving) return;
    final newPeriod = _items.isEmpty ? 1 : _items.last.slot.period + 1;
    String startTime = '08:00';
    String endTime = '08:45';
    if (_items.isNotEmpty) {
      final lastEndMin = TimeUtils.parseMinutes(_items.last.slot.endTime);
      // 严守 24 小时上限，避免晚间追加节次生成非法 "24:xx"
      const maxMinuteOfDay = 23 * 60 + 59;
      if (lastEndMin >= maxMinuteOfDay - 15) {
        AppToast.show(context, '最后一节已接近 23:59，无法继续追加时间段', isError: true);
        return;
      }
      final newStartTotal = (lastEndMin + 10).clamp(0, maxMinuteOfDay - 1);
      final newEndTotal = (newStartTotal + 45).clamp(
        newStartTotal + 1,
        maxMinuteOfDay,
      );
      startTime =
          '${(newStartTotal ~/ 60).toString().padLeft(2, '0')}:${(newStartTotal % 60).toString().padLeft(2, '0')}';
      endTime =
          '${(newEndTotal ~/ 60).toString().padLeft(2, '0')}:${(newEndTotal % 60).toString().padLeft(2, '0')}';
    }
    setState(() {
      _items.add(
        _EditableSlotItem(
          uid: _nextUid++,
          slot: TimeSlot(
            period: newPeriod,
            startTime: startTime,
            endTime: endTime,
          ),
        ),
      );
    });
  }

  void _removeSlot(int index) {
    if (_saving || _items.length <= 1) return;
    setState(() {
      _items.removeAt(index);
      for (int i = 0; i < _items.length; i++) {
        _items[i].slot.period = i + 1;
      }
    });
  }

  String? _validateSlots() {
    int? previousEnd;
    for (final item in _items) {
      final slot = item.slot;
      final start = TimeUtils.parseMinutes(slot.startTime);
      final end = TimeUtils.parseMinutes(slot.endTime);
      if (end <= start) {
        return '第 ${slot.period} 节的结束时间必须晚于开始时间';
      }
      if (previousEnd != null && start < previousEnd) {
        return '第 ${slot.period} 节与前一节时间重叠';
      }
      previousEnd = end;
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving) return;
    final validationError = _validateSlots();
    if (validationError != null) {
      AppToast.show(context, validationError, isError: true);
      return;
    }

    setState(() => _saving = true);
    final provider = context.read<ScheduleProvider>();
    try {
      await provider.saveTimeSlots(
        _items.map((e) => e.slot).toList(),
        semesterId: _boundSetId,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        _allowPop = true;
      });
      AppToast.show(context, '上课时间表已保存');
      Navigator.pop(context);
    } on ScheduleDataValidationException catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      AppToast.show(context, e.message, isError: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      AppToast.show(context, '保存失败：$e', isError: true);
    }
  }

  void _resetToDefault() {
    if (_saving) return;
    setState(() {
      _items = _copySlots(defaultTimeSlots);
    });
    AppToast.show(context, '已恢复默认作息（点击右上角保存生效）');
  }

  Future<void> _attemptLeave() async {
    if (_saving) return;
    if (!_isDirty) {
      setState(() => _allowPop = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.pop(context);
      });
      return;
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃未保存的时间修改？'),
        content: const Text('返回后当前对作息时间表的修改将不会生效。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续编辑'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('放弃修改'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) {
      setState(() => _allowPop = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.pop(context);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: _allowPop || (!_saving && !_isDirty),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _attemptLeave();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('上课时间设置'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: '恢复默认',
              onPressed: _saving ? null : _resetToDefault,
            ),
            TextButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? '保存中…' : '保存'),
            ),
          ],
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.all(12),
                itemCount: _items.length,
                itemBuilder: (context, index) {
                  final item = _items[index];
                  final slot = item.slot;
                  return Card(
                    key: ValueKey(item.uid),
                    margin: const EdgeInsets.only(bottom: 8),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(18),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              '${slot.period}',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    onTap: _saving
                                        ? null
                                        : () => _pickTime(context, index, true),
                                    borderRadius: BorderRadius.circular(6),
                                    child: InputDecorator(
                                      decoration: const InputDecoration(
                                        labelText: '开始',
                                        border: OutlineInputBorder(),
                                        contentPadding: EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                      ),
                                      child: Text(
                                        slot.startTime,
                                        style: const TextStyle(fontSize: 16),
                                      ),
                                    ),
                                  ),
                                ),
                                const Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 8),
                                  child: Text(
                                    '—',
                                    style: TextStyle(fontSize: 18),
                                  ),
                                ),
                                Expanded(
                                  child: InkWell(
                                    onTap: _saving
                                        ? null
                                        : () =>
                                              _pickTime(context, index, false),
                                    borderRadius: BorderRadius.circular(6),
                                    child: InputDecorator(
                                      decoration: const InputDecoration(
                                        labelText: '结束',
                                        border: OutlineInputBorder(),
                                        contentPadding: EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                      ),
                                      child: Text(
                                        slot.endTime,
                                        style: const TextStyle(fontSize: 16),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '删除第 ${slot.period} 节',
                            icon: Icon(
                              Icons.remove_circle_outline,
                              color: _items.length > 1 && !_saving
                                  ? cs.error
                                  : cs.outline,
                              size: 20,
                            ),
                            onPressed: _items.length > 1 && !_saving
                                ? () => _removeSlot(index)
                                : null,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: OutlinedButton.icon(
                  onPressed: _saving ? null : _addSlot,
                  icon: const Icon(Icons.add),
                  label: const Text('添加时间段'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(double.infinity, 48),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
