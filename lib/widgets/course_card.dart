import 'package:flutter/material.dart';
import '../models/course.dart';
import '../theme/app_theme.dart';
import '../utils/constants.dart';
import 'motion_widgets.dart';

class CourseCard extends StatefulWidget {
  final Course course;
  final double width;
  final double height;
  final VoidCallback? onTap;
  final void Function(Offset globalPosition)? onSecondaryTap;
  final int? stackCount;
  final bool selected;

  const CourseCard({
    super.key,
    required this.course,
    required this.width,
    required this.height,
    this.onTap,
    this.onSecondaryTap,
    this.stackCount,
    this.selected = false,
  });

  @override
  State<CourseCard> createState() => _CourseCardState();
}

class _CourseCardState extends State<CourseCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final isDark = cs.brightness == Brightness.dark;

    final baseColor = intToColor(widget.course.colorValue);
    // 桌面日历风格（Notion Calendar / Fantastical）：高辨识左侧色条 + 极克制低饱和底色
    final tintAlpha = widget.selected
        ? (isDark ? 0.38 : 0.32)
        : (_hovered ? (isDark ? 0.28 : 0.25) : (isDark ? 0.22 : 0.18));
    final bgColor = Color.alphaBlend(
      baseColor.withValues(alpha: tintAlpha),
      ws.cardBg,
    );
    final accentColor = _enrichAccent(baseColor, isDark);
    final borderColor = widget.selected
        ? accentColor
        : (_hovered
              ? accentColor.withValues(alpha: 0.65)
              : accentColor.withValues(alpha: isDark ? 0.35 : 0.38));

    final compactPhone = widget.width < 66;

    Widget content = _buildCardContent(
      context,
      bgColor: bgColor,
      accentColor: accentColor,
      borderColor: borderColor,
      compactPhone: compactPhone,
    );

    return LongPressDraggable<Course>(
      data: widget.course,
      feedback: Material(
        color: Colors.transparent,
        child: Opacity(opacity: 0.88, child: content),
      ),
      childWhenDragging: Opacity(opacity: 0.3, child: content),
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Semantics(
          container: true,
          button: widget.onTap != null,
          selected: widget.selected,
          onTap: widget.onTap,
          label: [
            widget.course.name,
            weekdayNames[(widget.course.day - 1).clamp(0, 6)],
            '第${widget.course.startPeriod}到${widget.course.endPeriod}节',
            if (widget.course.formattedWeeks.isNotEmpty)
              widget.course.formattedWeeks,
            if (widget.course.room.isNotEmpty) widget.course.room,
            if (widget.course.teacher.isNotEmpty) widget.course.teacher,
            if (widget.stackCount != null && widget.stackCount! > 1)
              '另有${widget.stackCount! - 1}门重叠课程',
          ].join('，'),
          child: ExcludeSemantics(
            child: SpringTapScale(
              pressedScale: 0.974,
              enabled: widget.onTap != null,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: widget.onTap,
                  onSecondaryTapDown: widget.onSecondaryTap != null
                      ? (details) =>
                            widget.onSecondaryTap!(details.globalPosition)
                      : null,
                  borderRadius: BorderRadius.circular(
                    ScheduleDim.courseCardRadius,
                  ),
                  child: content,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 将过浅的莫兰迪色稍微加深作为左侧色条，确保白纸与炭墨底上都有利落对比度。
  Color _enrichAccent(Color color, bool isDark) {
    final hsl = HSLColor.fromColor(color);
    if (isDark) {
      return hsl
          .withSaturation((hsl.saturation + 0.2).clamp(0.28, 0.72))
          .withLightness(hsl.lightness.clamp(0.55, 0.72))
          .toColor();
    }
    return hsl
        .withSaturation((hsl.saturation + 0.22).clamp(0.32, 0.72))
        .withLightness(hsl.lightness.clamp(0.36, 0.52))
        .toColor();
  }

  /// 精简 WakeUp 常见带【楼栋前缀】的教室名（如 `【厚德楼B(E1B)】厚德楼B501` → `厚德楼B501`），
  /// 保证课表色块内第一眼就能看到具体教室号；右侧检查器仍完整保留原始字段。
  String _compactRoomLabel(String raw) {
    final trimmed = raw.trim();
    final match = RegExp(r'^【[^】]+】\s*(.+)$').firstMatch(trimmed);
    if (match != null && match.group(1)!.trim().isNotEmpty) {
      return match.group(1)!.trim();
    }
    return trimmed;
  }

  Widget _buildCardContent(
    BuildContext context, {
    required Color bgColor,
    required Color accentColor,
    required Color borderColor,
    required bool compactPhone,
  }) {
    final cs = Theme.of(context).colorScheme;
    final course = widget.course;
    final tightDesktop = !compactPhone && widget.width < 114;
    final isEightCharTight = tightDesktop && course.name.runes.length == 8;

    return Container(
      width: widget.width,
      height: widget.height,
      margin: const EdgeInsets.all(1.5),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(ScheduleDim.courseCardRadius),
        child: AnimatedContainer(
          duration: AppMotion.duration(context, AppMotion.fastEffectsDuration),
          curve: AppMotion.fastEffectsCurve,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(ScheduleDim.courseCardRadius),
            border: Border.all(
              color: borderColor,
              width: widget.selected ? 1.5 : 0.75,
            ),
            boxShadow: widget.selected
                ? [
                    BoxShadow(
                      color: accentColor.withValues(alpha: 0.18),
                      blurRadius: 8,
                    ),
                  ]
                : null,
          ),
          child: Stack(
            children: [
              // 左侧 3px 利落强调条
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: compactPhone ? 2.5 : 3.5,
                child: ColoredBox(color: accentColor),
              ),
              Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    compactPhone ? 4.5 : (tightDesktop ? 6.5 : 8.5),
                    compactPhone ? 4 : (tightDesktop ? 5.5 : 6),
                    compactPhone ? 3 : (tightDesktop ? 4.5 : 7),
                    4,
                  ),
                  child: SingleChildScrollView(
                    physics: const NeverScrollableScrollPhysics(),
                    child: Column(
                      crossAxisAlignment: compactPhone
                          ? CrossAxisAlignment.center
                          : CrossAxisAlignment.start,
                      children: [
                        Text(
                          course.name,
                          style: TextStyle(
                            fontSize: compactPhone
                                ? 11.5
                                : (isEightCharTight
                                      ? 10.6
                                      : (tightDesktop ? 12.0 : 12.5)),
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                            height: 1.25,
                            letterSpacing: isEightCharTight
                                ? -0.35
                                : (tightDesktop ? -0.25 : -0.1),
                          ),
                          textAlign: compactPhone
                              ? TextAlign.center
                              : TextAlign.left,
                          maxLines: widget.height > 100 ? 3 : 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (course.room.isNotEmpty) ...[
                          const SizedBox(height: 2.5),
                          Text(
                            compactPhone
                                ? '@${_compactRoomLabel(course.room)}'
                                : _compactRoomLabel(course.room),
                            style: TextStyle(
                              fontSize: compactPhone
                                  ? 10.5
                                  : (tightDesktop ? 11.0 : 11.5),
                              fontWeight: FontWeight.w500,
                              color: accentColor,
                              height: 1.2,
                            ),
                            textAlign: compactPhone
                                ? TextAlign.center
                                : TextAlign.left,
                            maxLines: widget.height >= 100 ? 2 : 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        if (course.teacher.isNotEmpty &&
                            widget.height >= 72) ...[
                          const SizedBox(height: 1.5),
                          Text(
                            course.teacher,
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                              height: 1.2,
                            ),
                            textAlign: compactPhone
                                ? TextAlign.center
                                : TextAlign.left,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (widget.stackCount != null && widget.stackCount! > 1)
                Positioned(
                  right: 3,
                  bottom: 3,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: accentColor,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '+${widget.stackCount! - 1}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontFeatures: tabularFigureFeatures,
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
