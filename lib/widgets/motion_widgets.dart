import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../theme/app_motion.dart';

/// 物理弹簧按压微缩放反馈容器（Google M3 Expressive `fastSpatialSpring`）：
/// - 按下时平滑收紧至 [pressedScale]（默认 0.98），松手按真实弹簧物理回弹至 1.0；
/// - 内置 `RepaintBoundary` 与紧凑 `springTolerance`，杜绝亚像素长拖尾空转；
/// - 严格遵循系统「减少动画」偏好。
class SpringTapScale extends StatefulWidget {
  const SpringTapScale({
    super.key,
    required this.child,
    this.pressedScale = 0.98,
    this.hoverScale = 1.0,
    this.enabled = true,
  });

  final Widget child;
  final double pressedScale;
  final double hoverScale;
  final bool enabled;

  @override
  State<SpringTapScale> createState() => _SpringTapScaleState();
}

class _SpringTapScaleState extends State<SpringTapScale>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _hovered = false;
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this, value: 1.0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _animateTo(double target) {
    if (!mounted) return;
    if ((_controller.value - target).abs() < 0.001 && !_controller.isAnimating) {
      return;
    }
    if (!widget.enabled || AppMotion.reduceMotion(context)) {
      _controller.value = 1.0;
      return;
    }
    final sim = SpringSimulation(
      AppMotion.fastSpatialSpring,
      _controller.value,
      target,
      _controller.velocity,
      tolerance: AppMotion.springTolerance,
    );
    _controller.animateWith(sim);
  }

  void _syncTarget() {
    if (!widget.enabled) {
      _animateTo(1.0);
      return;
    }
    if (_pressed) {
      _animateTo(widget.pressedScale);
    } else if (_hovered) {
      _animateTo(widget.hoverScale);
    } else {
      _animateTo(1.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final boundedChild = RepaintBoundary(child: widget.child);
    return MouseRegion(
      onEnter: (_) {
        if (!_hovered && widget.hoverScale != 1.0) {
          _hovered = true;
          _syncTarget();
        }
      },
      onExit: (_) {
        if (_hovered) {
          _hovered = false;
          _syncTarget();
        }
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) {
          _pressed = true;
          _syncTarget();
        },
        onPointerUp: (_) {
          _pressed = false;
          _syncTarget();
        },
        onPointerCancel: (_) {
          _pressed = false;
          _syncTarget();
        },
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            final scale = _controller.value.clamp(0.94, 1.04);
            return Transform.scale(
              scale: (scale - 1.0).abs() < 0.0005 ? 1.0 : scale,
              alignment: Alignment.center,
              child: child,
            );
          },
          child: boundedChild,
        ),
      ),
    );
  }
}

/// 保留所有子页完整状态（滚动位置、草稿、`PageView` 页码）的 **GPU 纹理缓存级 Fade-Glide 切换容器**：
/// - 每个子页独立 `RepaintBoundary` + `Offstage` + `TickerMode`（非活跃页 0 绘制开销）；
/// - 切页时旧页短促淡出（消除白屏闪烁），新页以纯 GPU 平移（+8px → 0）+ 淡入丝滑落位；
/// - 严格采用 **translation-only（零缩放）**，避免 Windows Skia 对中文字形逐帧重光栅化，稳跑 120fps。
class FadeThroughIndexedStack extends StatefulWidget {
  const FadeThroughIndexedStack({
    super.key,
    required this.index,
    required this.children,
    this.duration = AppMotion.viewSwitchDuration,
  });

  final int index;
  final List<Widget> children;
  final Duration duration;

  @override
  State<FadeThroughIndexedStack> createState() =>
      _FadeThroughIndexedStackState();
}

class _FadeThroughIndexedStackState extends State<FadeThroughIndexedStack>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _incomingFade;
  late final Animation<double> _incomingOffsetY;
  late final Animation<double> _outgoingFade;
  int? _previousIndex;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: 1.0,
    );
    _incomingFade = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.10, 1.0, curve: AppMotion.defaultEffectsCurve),
    );
    _incomingOffsetY = Tween<double>(begin: 8.0, end: 0.0).animate(
      CurvedAnimation(parent: _controller, curve: AppMotion.spatialEnterCurve),
    );
    _outgoingFade = Tween<double>(begin: 1.0, end: 0.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.45, curve: AppMotion.spatialExitCurve),
      ),
    );
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && _previousIndex != null) {
        if (mounted) setState(() => _previousIndex = null);
      }
    });
  }

  @override
  void didUpdateWidget(covariant FadeThroughIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      final dur = AppMotion.duration(context, widget.duration);
      if (dur == Duration.zero) {
        _previousIndex = null;
        _controller.value = 1.0;
      } else {
        _previousIndex = oldWidget.index;
        _controller.duration = dur;
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        for (int i = 0; i < widget.children.length; i++) _buildChild(i),
      ],
    );
  }

  Widget _buildChild(int i) {
    final isCurrent = i == widget.index;
    final isOutgoing = i == _previousIndex && _controller.isAnimating;
    final visible = isCurrent || isOutgoing;

    return Offstage(
      offstage: !visible,
      child: TickerMode(
        enabled: isCurrent,
        child: ExcludeFocus(
          excluding: !isCurrent,
          child: ExcludeSemantics(
            excluding: !isCurrent,
            child: IgnorePointer(
              ignoring: !isCurrent,
              child: AnimatedBuilder(
                animation: visible ? _controller : kAlwaysCompleteAnimation,
                builder: (context, child) {
                  final double opacity;
                  final double dy;
                  if (isCurrent) {
                    opacity = _controller.isCompleted
                        ? 1.0
                        : _incomingFade.value;
                    dy = _controller.isCompleted ? 0.0 : _incomingOffsetY.value;
                  } else if (isOutgoing) {
                    opacity = _outgoingFade.value;
                    dy = 0.0;
                  } else {
                    opacity = 1.0;
                    dy = 0.0;
                  }
                  return Opacity(
                    opacity: opacity.clamp(0.0, 1.0),
                    child: Transform.translate(
                      offset: Offset(0, dy),
                      child: child,
                    ),
                  );
                },
                child: RepaintBoundary(child: widget.children[i]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 基于 Google 官方 `animations` (`PageTransitionSwitcher`) 的桌面端高帧率 **Shared Axis（共享轴）** 切换器：
/// - 相比移动端 30px 大幅滑动，桌面端收敛至利落的 **14px 纯 GPU 平移 + 双轨淡入淡出**；
/// - 内置 `RepaintBoundary` 与左上锚定布局，切页零高度跳变、零字形缩放重绘。
class SharedAxisSwitcher extends StatelessWidget {
  const SharedAxisSwitcher({
    super.key,
    required this.child,
    this.reverse = false,
    this.transitionType = SharedAxisTransitionType.vertical,
    this.duration = AppMotion.subTabSwitchDuration,
    this.fillColor = Colors.transparent,
  });

  final Widget child;
  final bool reverse;
  final SharedAxisTransitionType transitionType;
  final Duration duration;
  final Color fillColor;

  @override
  Widget build(BuildContext context) {
    final effectiveDuration = AppMotion.duration(context, duration);
    const double travel = 14.0;
    final isHorizontal =
        transitionType == SharedAxisTransitionType.horizontal;

    return PageTransitionSwitcher(
      duration: effectiveDuration,
      reverse: reverse,
      layoutBuilder: (entries) => Stack(
        alignment: Alignment.topLeft,
        children: entries,
      ),
      transitionBuilder: (child, primaryAnimation, secondaryAnimation) {
        final bounded = RepaintBoundary(child: child);
        if (effectiveDuration == Duration.zero) return bounded;

        final enterCurve = CurvedAnimation(
          parent: primaryAnimation,
          curve: AppMotion.spatialEnterCurve,
        );
        final enterOpacity = CurvedAnimation(
          parent: primaryAnimation,
          curve: const Interval(0.18, 1.0, curve: AppMotion.defaultEffectsCurve),
        );
        final exitCurve = CurvedAnimation(
          parent: secondaryAnimation,
          curve: AppMotion.spatialExitCurve,
        );
        final exitOpacity = Tween<double>(begin: 1.0, end: 0.0).animate(
          CurvedAnimation(
            parent: secondaryAnimation,
            curve: const Interval(0.0, 0.50, curve: AppMotion.spatialExitCurve),
          ),
        );

        final sign = reverse ? -1.0 : 1.0;

        return AnimatedBuilder(
          animation: Listenable.merge([primaryAnimation, secondaryAnimation]),
          builder: (context, inner) {
            final enterOffset = (1.0 - enterCurve.value) * travel * sign;
            final exitOffset = -exitCurve.value * (travel * 0.6) * sign;
            final totalDelta = enterOffset + exitOffset;
            final offset = isHorizontal
                ? Offset(totalDelta, 0)
                : Offset(0, totalDelta);
            final opacity = (enterOpacity.value * exitOpacity.value).clamp(
              0.0,
              1.0,
            );
            final isIdle =
                primaryAnimation.isCompleted && secondaryAnimation.isDismissed;
            return Opacity(
              opacity: isIdle ? 1.0 : opacity,
              child: Transform.translate(
                offset: isIdle ? Offset.zero : offset,
                child: inner,
              ),
            );
          },
          child: bounded,
        );
      },
      child: child,
    );
  }
}

/// 统一桌面端 **Raycast / Linear 风格 GPU 平移淡入** 丝滑弹窗入口：
/// - 入场 170ms（-10px 轻盈下落 + 顺滑渐显），退场 110ms 利落收起；
/// - 全程 `RepaintBoundary` + translation-only，杜绝大弹窗缩放导致的 CJK 字体模糊与掉帧。
Future<T?> showExpressiveDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  AlignmentGeometry alignment = Alignment.center,
}) {
  final reduce = AppMotion.reduceMotion(context);
  return Navigator.of(context, rootNavigator: true).push<T>(
    _ExpressiveDialogRoute<T>(
      builder: builder,
      alignment: alignment,
      barrierDismissible: barrierDismissible,
      barrierColor: barrierColor ?? Colors.black.withValues(alpha: 0.30),
      barrierLabel:
          barrierLabel ??
          MaterialLocalizations.of(context).modalBarrierDismissLabel,
      reduceMotion: reduce,
    ),
  );
}

class _ExpressiveDialogRoute<T> extends PopupRoute<T> {
  _ExpressiveDialogRoute({
    required this.builder,
    required this.alignment,
    required this.barrierDismissible,
    required this.barrierColor,
    required this.barrierLabel,
    required this.reduceMotion,
  });

  final WidgetBuilder builder;
  final AlignmentGeometry alignment;
  @override
  final bool barrierDismissible;
  @override
  final Color barrierColor;
  @override
  final String barrierLabel;
  final bool reduceMotion;

  @override
  Duration get transitionDuration =>
      reduceMotion ? Duration.zero : AppMotion.modalEnterDuration;

  @override
  Duration get reverseTransitionDuration =>
      reduceMotion ? Duration.zero : AppMotion.modalExitDuration;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return Align(
      alignment: alignment,
      child: RepaintBoundary(child: builder(context)),
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (reduceMotion || AppMotion.reduceMotion(context)) return child;
    final isReversing = animation.status == AnimationStatus.reverse;
    final curved = CurvedAnimation(
      parent: animation,
      curve: isReversing
          ? AppMotion.spatialExitCurve
          : AppMotion.spatialEnterCurve,
    );
    return AnimatedBuilder(
      animation: curved,
      builder: (context, inner) {
        final dy = (1.0 - curved.value) * -10.0;
        return Opacity(
          opacity: curved.value.clamp(0.0, 1.0),
          child: Transform.translate(offset: Offset(0, dy), child: inner),
        );
      },
      child: child,
    );
  }
}

/// 轻量悬浮层显现动效（用于 `QuickAiCommandOverlay` 等浮层卡片），
/// 纯 GPU 上浮（+14px → 0）+ 淡入淡出 + `RepaintBoundary`，告别缩放重绘卡顿。
class ExpressiveOverlayTransition extends StatelessWidget {
  const ExpressiveOverlayTransition({
    super.key,
    required this.visible,
    required this.child,
    this.alignment = Alignment.bottomRight,
  });

  final bool visible;
  final Widget child;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final duration = AppMotion.duration(context, AppMotion.modalEnterDuration);
    return AnimatedSwitcher(
      duration: duration,
      reverseDuration: AppMotion.duration(context, AppMotion.modalExitDuration),
      switchInCurve: AppMotion.spatialEnterCurve,
      switchOutCurve: AppMotion.spatialExitCurve,
      transitionBuilder: (widget, animation) {
        final bounded = RepaintBoundary(child: widget);
        if (AppMotion.reduceMotion(context)) return bounded;
        return AnimatedBuilder(
          animation: animation,
          builder: (context, inner) {
            final dy = (1.0 - animation.value) * 14.0;
            return Opacity(
              opacity: animation.value.clamp(0.0, 1.0),
              child: Transform.translate(offset: Offset(0, dy), child: inner),
            );
          },
          child: bounded,
        );
      },
      child: visible ? child : const SizedBox.shrink(),
    );
  }
}

/// 柔和入场显现容器（用于新消息气泡、AI 富卡片与卡片栅格交错入场）。
class ExpressiveReveal extends StatefulWidget {
  const ExpressiveReveal({
    super.key,
    required this.child,
    this.delay = Duration.zero,
    this.offsetY = 8.0,
    this.duration = AppMotion.defaultEffectsDuration,
  });

  final Widget child;
  final Duration delay;
  final double offsetY;
  final Duration duration;

  @override
  State<ExpressiveReveal> createState() => _ExpressiveRevealState();
}

class _ExpressiveRevealState extends State<ExpressiveReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _opacity;
  late final Animation<double> _translateY;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
    final curved = CurvedAnimation(
      parent: _controller,
      curve: AppMotion.spatialEnterCurve,
    );
    _opacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: AppMotion.defaultEffectsCurve),
    );
    _translateY = Tween<double>(
      begin: widget.offsetY,
      end: 0.0,
    ).animate(curved);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final dur = AppMotion.duration(context, widget.duration);
    if (dur == Duration.zero) {
      _controller.value = 1.0;
      return;
    }
    _controller.duration = dur;
    if (widget.delay == Duration.zero) {
      _controller.forward();
    } else {
      Future<void>.delayed(widget.delay, () {
        if (mounted) _controller.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bounded = RepaintBoundary(child: widget.child);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final done = _controller.isCompleted;
        return Opacity(
          opacity: done ? 1.0 : _opacity.value,
          child: Transform.translate(
            offset: done ? Offset.zero : Offset(0, _translateY.value),
            child: child,
          ),
        );
      },
      child: bounded,
    );
  }
}
