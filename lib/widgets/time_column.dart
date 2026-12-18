import 'package:flutter/material.dart';
import '../models/time_slot.dart';
import '../theme/app_theme.dart';

class TimeColumn extends StatelessWidget {
  final List<TimeSlot> timeSlots;
  final double periodHeight;
  final double width;

  const TimeColumn({
    super.key,
    required this.timeSlots,
    required this.periodHeight,
    this.width = ScheduleDim.timeColumnWidth,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);

    return Container(
      width: width,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(right: BorderSide(color: ws.subtleBorder, width: 0.75)),
      ),
      child: Column(
        children: timeSlots.map((slot) {
          return Container(
            height: periodHeight,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: ws.subtleBorder.withValues(alpha: 0.55),
                  width: 0.5,
                ),
              ),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.center,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${slot.period}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                      height: 1.15,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    slot.startTime,
                    style: TextStyle(
                      fontSize: 10,
                      color: cs.onSurfaceVariant,
                      height: 1.15,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                  Text(
                    slot.endTime,
                    style: TextStyle(
                      fontSize: 9.5,
                      color: cs.onSurfaceVariant,
                      height: 1.15,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ],
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}
