import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/responsive.dart';

/// 双端自适应轻提示（彻底告别 Windows 上 1280px 宽且永不消失的安卓黑条 SnackBar）：
/// - Windows 桌面 (`>= 840x500`)：右下角悬浮 `360px` 紧凑气泡，位于快捷 AI 按钮上方不重叠，
///   鼠标悬停时自动暂停倒计时方便点击「撤销」；
/// - Android 手机：底部居中小气泡，动态避让软键盘与底部手势安全区。
class AppToast {
  AppToast._();

  static OverlayEntry? _activeEntry;
  static Timer? _dismissTimer;
  static Duration _activeDuration = const Duration(milliseconds: 2600);

  static const Duration defaultDuration = Duration(milliseconds: 2600);
  static const Duration defaultErrorDuration = Duration(milliseconds: 4000);

  @visibleForTesting
  static Duration get activeDuration => _activeDuration;

  static void show(
    BuildContext context,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
    Duration? duration,
    bool isError = false,
    OverlayState? overlay,
  }) {
    final targetOverlay =
        overlay ?? Overlay.maybeOf(context, rootOverlay: true);
    if (targetOverlay == null || !targetOverlay.mounted) return;

    dismiss();

    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final effectiveDuration =
        duration ?? (isError ? defaultErrorDuration : defaultDuration);
    _activeDuration = effectiveDuration;
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (ctx) => _ToastOverlayWidget(
        message: message,
        actionLabel: actionLabel,
        onAction: () {
          dismiss();
          onAction?.call();
        },
        onClose: dismiss,
        onHoverChanged: (hovering) {
          if (hovering) {
            _dismissTimer?.cancel();
            _dismissTimer = null;
          } else if (_activeEntry == entry) {
            _dismissTimer?.cancel();
            _dismissTimer = Timer(_activeDuration, dismiss);
          }
        },
        wide: wide,
        isError: isError,
      ),
    );

    _activeEntry = entry;
    targetOverlay.insert(entry);
    _dismissTimer = Timer(effectiveDuration, dismiss);
  }

  static void dismiss() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    _activeEntry?.remove();
    _activeEntry = null;
  }
}

class _ToastOverlayWidget extends StatefulWidget {
  const _ToastOverlayWidget({
    required this.message,
    required this.wide,
    required this.isError,
    required this.onClose,
    required this.onHoverChanged,
    this.actionLabel,
    this.onAction,
  });

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onClose;
  final ValueChanged<bool> onHoverChanged;
  final bool wide;
  final bool isError;

  @override
  State<_ToastOverlayWidget> createState() => _ToastOverlayWidgetState();
}

class _ToastOverlayWidgetState extends State<_ToastOverlayWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: AppMotion.defaultEffectsDuration,
    );
    _opacity = CurvedAnimation(
      parent: _controller,
      curve: AppMotion.defaultEffectsCurve,
    );
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.22),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(parent: _controller, curve: AppMotion.spatialEnterCurve),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      if (AppMotion.reduceMotion(context)) {
        _controller.value = 1.0;
      } else {
        _controller.forward();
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
    final ws = WorkspaceColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final safePadding = MediaQuery.paddingOf(context);

    final bg = widget.isError
        ? (isDark ? const Color(0xFFB33225) : ws.urgent)
        : (isDark ? const Color(0xFF2B2A27) : const Color(0xFF23221F));
    const fg = Color(0xFFF6F4EE);
    final actionColor = widget.isError
        ? Colors.white
        : const Color(0xFFF29C79);

    final pill = Semantics(
      container: true,
      liveRegion: true,
      child: MouseRegion(
        onEnter: (_) => widget.onHoverChanged(true),
        onExit: (_) => widget.onHoverChanged(false),
        child: Material(
          color: Colors.transparent,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: widget.wide ? 220 : 180,
              maxWidth: widget.wide ? 380 : 340,
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.12),
                  width: 0.75,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.22),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: widget.isError
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.center,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: widget.isError ? 1.5 : 0),
                    child: Icon(
                      widget.isError
                          ? Icons.error_outline
                          : Icons.check_circle_outline,
                      size: 16,
                      color: widget.isError
                          ? Colors.white
                          : const Color(0xFF7AD3A2),
                    ),
                  ),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      widget.message,
                      style: const TextStyle(
                        fontSize: 13,
                        color: fg,
                        height: 1.3,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: widget.isError ? 4 : 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (widget.actionLabel != null &&
                      widget.onAction != null) ...[
                    const SizedBox(width: 10),
                    InkWell(
                      onTap: widget.onAction,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        child: Text(
                          widget.actionLabel!,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: actionColor,
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Semantics(
                    button: true,
                    label: '关闭提示',
                    child: InkWell(
                      onTap: widget.onClose,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          Icons.close,
                          size: 14,
                          color: fg.withValues(alpha: 0.75),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.wide) {
      // 避开右下角悬浮快捷 AI 按钮（bottom: 20, height: 40）
      return Positioned(
        right: 20,
        bottom: 72,
        child: FadeTransition(
          opacity: _opacity,
          child: SlideTransition(position: _slide, child: pill),
        ),
      );
    }

    final mobileBottom = math.max(
      78.0 + safePadding.bottom,
      viewInsets.bottom + 16.0,
    );
    return Positioned(
      left: 16,
      right: 16,
      bottom: mobileBottom,
      child: Center(
        child: FadeTransition(
          opacity: _opacity,
          child: SlideTransition(position: _slide, child: pill),
        ),
      ),
    );
  }
}
