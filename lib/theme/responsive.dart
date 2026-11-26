import 'package:flutter/material.dart';

/// 严格基于可用窗口宽度的响应式断点（不依赖硬件型号或屏幕方向）。
abstract class Breakpoints {
  /// 手机紧凑布局上限
  static const double compact = 600;

  /// 桌面侧栏与 Master-Detail 分栏触发宽度
  static const double desktop = 840;

  /// 宽屏双栏舒适区
  static const double wide = 1160;
}

bool isDesktopLayout(double maxWidth) => maxWidth >= Breakpoints.desktop;

/// 限制宽屏页面正文阅读宽度，避免表单与长列表在大屏上过度拉伸。
class ReadableWidth extends StatelessWidget {
  const ReadableWidth({
    super.key,
    required this.child,
    this.maxWidth = 960,
    this.padding = EdgeInsets.zero,
  });

  final Widget child;
  final double maxWidth;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}
