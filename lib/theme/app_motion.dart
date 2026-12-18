import 'package:animations/animations.dart';
import 'package:flutter/material.dart';

/// Google Material 3 Expressive 物理弹簧与桌面端 120fps 丝滑动效 Token 体系。
///
/// 遵循 M3 Expressive 双轨分层规范，并针对 Windows Skia + CJK 大字库渲染链路深度优化：
/// - **Spatial（空间弹簧）**：用于按钮/卡片微按压回弹与位置滑入，配合紧凑收敛容差，跟手无拖尾；
/// - **Effects（效果曲线）**：用于透明度、颜色、悬停高亮，临界阻尼零过冲；
/// - 全屏/大文本容器严格采用 **纯 GPU 平移 + 透明度（translation-only + RepaintBoundary）**，
///   命中 Skia `RasterCache` 纹理缓存，杜绝全屏缩放触发中文字形逐帧重光栅化掉帧。
abstract final class AppMotion {
  // ── 兼容既有 Token ───────────────────────────────────
  static const Duration fast = fastEffectsDuration;
  static const Duration standard = defaultEffectsDuration;
  static const Curve easeOut = defaultEffectsCurve;

  // ── M3 Expressive 物理弹簧（Spatial） ────────────────
  /// 快速空间弹簧：按钮/卡片按压回弹、勾选微弹（ζ ≈ 0.84, k = 900，桌面跟手利落）
  static final SpringDescription fastSpatialSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 900.0,
        ratio: 0.84,
      );

  /// 默认空间弹簧：浮层、侧栏滑块、面板位移动画（ζ ≈ 0.86, k = 420）
  static final SpringDescription defaultSpatialSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 420.0,
        ratio: 0.86,
      );

  /// 舒缓空间弹簧：大幅布局展开、沉浸页切换（ζ ≈ 0.88, k = 260）
  static final SpringDescription slowSpatialSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 260.0,
        ratio: 0.88,
      );

  /// 紧凑收敛容差：避免亚像素微振空转 Ticker 拖慢帧率。
  static const Tolerance springTolerance = Tolerance(
    distance: 0.0025,
    velocity: 0.02,
  );

  // ── M3 Expressive 效果曲线（Effects，临界阻尼零过冲） ──
  static const Duration fastEffectsDuration = Duration(milliseconds: 130);
  static const Curve fastEffectsCurve = Cubic(0.25, 0.90, 0.30, 1.0);

  static const Duration defaultEffectsDuration = Duration(milliseconds: 185);
  static const Curve defaultEffectsCurve = Cubic(0.22, 0.86, 0.30, 1.0);

  static const Duration slowEffectsDuration = Duration(milliseconds: 240);
  static const Curve slowEffectsCurve = Cubic(0.24, 0.88, 0.32, 1.0);

  /// 明暗主题切换时长（短促清脆，避免整棵 Widget 树长时间逐帧重绘）
  static const Duration themeSwitchDuration = Duration(milliseconds: 140);

  // ── M3 桌面端入场 / 退场节奏（退场快于入场，线性跟手） ──
  static const Duration modalEnterDuration = Duration(milliseconds: 170);
  static const Duration modalExitDuration = Duration(milliseconds: 110);
  static const Curve spatialEnterCurve = Cubic(0.16, 1.0, 0.30, 1.0);
  static const Curve spatialExitCurve = Cubic(0.40, 0.0, 1.0, 1.0);

  /// 顶层导航切换与同级子面板切换时长（桌面端黄金窗口 170–185ms）
  static const Duration viewSwitchDuration = Duration(milliseconds: 180);
  static const Duration subTabSwitchDuration = Duration(milliseconds: 175);

  /// 全局尊重系统「减少动画」无障碍设置。
  static Duration duration(BuildContext context, Duration base) {
    return MediaQuery.disableAnimationsOf(context) ? Duration.zero : base;
  }

  static bool reduceMotion(BuildContext context) {
    return MediaQuery.disableAnimationsOf(context);
  }

  /// 全平台顺滑页面路由转场主题（桌面端采用尊重「减少动画」的水平共享轴过渡）。
  static const PageTransitionsTheme pageTransitionsTheme = PageTransitionsTheme(
    builders: {
      TargetPlatform.windows: _ReduceMotionPageTransitionsBuilder(
        SharedAxisPageTransitionsBuilder(
          transitionType: SharedAxisTransitionType.horizontal,
        ),
      ),
      TargetPlatform.linux: _ReduceMotionPageTransitionsBuilder(
        SharedAxisPageTransitionsBuilder(
          transitionType: SharedAxisTransitionType.horizontal,
        ),
      ),
      TargetPlatform.macOS: _ReduceMotionPageTransitionsBuilder(
        CupertinoPageTransitionsBuilder(),
      ),
      TargetPlatform.iOS: _ReduceMotionPageTransitionsBuilder(
        CupertinoPageTransitionsBuilder(),
      ),
      TargetPlatform.android: _ReduceMotionPageTransitionsBuilder(
        PredictiveBackPageTransitionsBuilder(),
      ),
    },
  );
}

class _ReduceMotionPageTransitionsBuilder extends PageTransitionsBuilder {
  const _ReduceMotionPageTransitionsBuilder(this.delegate);

  final PageTransitionsBuilder delegate;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return child;
    }
    return delegate.buildTransitions(
      route,
      context,
      animation,
      secondaryAnimation,
      child,
    );
  }
}
