import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/services/wakeup_bin_parser.dart';

void main() {
  String buildSampleBin({
    String startDate = '2026-8-31',
    int maxWeek = 20,
    bool includeOwnTime = true,
  }) {
    final config = jsonEncode({'courseLen': 50, 'theBreakLen': 10});
    final slots = jsonEncode([
      {'node': 1, 'startTime': '08:00', 'endTime': '08:50', 'timeTable': 1},
      {'node': 2, 'startTime': '09:00', 'endTime': '09:50', 'timeTable': 1},
      {'node': 3, 'startTime': '10:10', 'endTime': '11:00', 'timeTable': 1},
      {'node': 4, 'startTime': '11:10', 'endTime': '12:00', 'timeTable': 1},
      {'node': 5, 'startTime': '14:00', 'endTime': '14:50', 'timeTable': 1},
      // 末尾填充垃圾节次，应被自动裁剪
      {'node': 6, 'startTime': '21:25', 'endTime': '21:30', 'timeTable': 1},
      {'node': 7, 'startTime': '00:00', 'endTime': '00:00', 'timeTable': 1},
    ]);
    final table = jsonEncode({
      'id': 2,
      'tableName': '大二上',
      'startDate': startDate,
      'maxWeek': maxWeek,
      'nodes': 12,
    });
    final courses = jsonEncode([
      {
        'id': 1,
        'courseName': '数据结构',
        'color': '#ff2196f3',
        'note': '带实验课',
        'tableId': 2,
      },
      {
        'id': 2,
        'courseName': '计算机网络',
        'color': '#ffff1744',
        'note': '',
        'tableId': 2,
      },
    ]);
    final items = jsonEncode([
      // 同一门「数据结构」一周两节，应归并到 1 个 Subject 下
      {
        'id': 1,
        'day': 1,
        'startNode': 1,
        'startWeek': 1,
        'endWeek': 8,
        'step': 1,
        'room': '厚德楼A202',
        'teacher': '马老师',
        'ownTime': false,
      },
      {
        'id': 1,
        'day': 3,
        'startNode': 3,
        'startWeek': 2,
        'endWeek': 8,
        'step': 2, // 双周：2, 4, 6, 8
        'room': '实验楼B101',
        'teacher': '马老师',
        'ownTime': false,
      },
      // 第 5 节（最后一节）排 2 节连堂，应自动截短为 duration=1
      {
        'id': 2,
        'day': 5,
        'startNode': 5,
        'startWeek': 1,
        'endWeek': 6,
        'step': 2, // 单周：1, 3, 5
        'room': '厚德楼B506',
        'teacher': '胡老师',
        'ownTime': false,
      },
      if (includeOwnTime)
        {
          'id': 2,
          'day': 6,
          'startNode': 1,
          'startWeek': 4,
          'endWeek': 4,
          'step': 1,
          'room': '操场',
          'teacher': '',
          'ownTime': true,
        },
    ]);
    return '$config\n$slots\n$table\n$courses\n$items\n';
  }

  group('WakeupBinParser', () {
    test('parses BOM-prefixed WakeUp .bin into merged Subjects and Slots', () {
      final rawBytes = <int>[
        0xEF,
        0xBB,
        0xBF,
        ...utf8.encode(buildSampleBin()),
      ];
      final result = WakeupBinParser.parseBytes(rawBytes);

      expect(result.semester.name, '大二上');
      expect(result.semester.semesterStart, DateTime(2026, 8, 31));
      expect(result.semester.semesterStart.weekday, DateTime.monday);

      // 第 6、7 节未被使用，应裁剪到 1-5 节
      expect(result.timeSlots.map((s) => s.period).toList(), [1, 2, 3, 4, 5]);

      // 3 条有效排课归并成 2 个课程实体
      expect(result.subjects.length, 2);
      expect(result.slots.length, 3);

      final dsSubject = result.subjects.firstWhere((s) => s.name == '数据结构');
      expect(dsSubject.colorValue, 0xFF2196F3);
      expect(dsSubject.teacher, '马老师');
      expect(dsSubject.note, '带实验课');

      final dsSlots = result.slots
          .where((s) => s.subjectId == dsSubject.id)
          .toList();
      expect(dsSlots.length, 2);
      expect(dsSlots[0].activeWeeks, [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(dsSlots[1].activeWeeks, [2, 4, 6, 8]);

      // 边界截短 & 单周验证
      final netSubject = result.subjects.firstWhere((s) => s.name == '计算机网络');
      expect(netSubject.colorValue, 0xFFFF1744);
      final netSlot = result.slots.firstWhere(
        (s) => s.subjectId == netSubject.id,
      );
      expect(netSlot.startPeriod, 5);
      expect(netSlot.duration, 1);
      expect(netSlot.activeWeeks, [1, 3, 5]);

      // 应包含过滤填充时间段、ownTime 跳过与节次截短提示
      expect(result.warnings.any((w) => w.contains('ownTime')), isTrue);
      expect(result.warnings.any((w) => w.contains('截短')), isTrue);
      expect(result.warnings.any((w) => w.contains('填充')), isTrue);
    });

    test('normalizes non-Monday startDate to Monday and emits warning', () {
      // 2026-09-02 是周三 -> 归一化到 2026-08-31 周一
      final result = WakeupBinParser.parseText(
        buildSampleBin(startDate: '2026-9-2', includeOwnTime: false),
      );
      expect(result.semester.semesterStart, DateTime(2026, 8, 31));
      expect(result.warnings.any((w) => w.contains('归一化')), isTrue);
    });

    test('rejects invalid non-JSON input with readable message', () {
      expect(
        () => WakeupBinParser.parseText('not a json line'),
        throwsA(isA<WakeupBinParseException>()),
      );
    });
  });
}
