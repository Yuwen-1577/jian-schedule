import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/responsive.dart';

/// 双端自适应轻提示（彻底告别 Windows 上 1280px 宽且永不消失的安卓黑条 SnackBar）：
/// - Windows 桌面 (`>= 840px`)：右下角悬浮 `340px` 紧凑气泡，自带动作按钮与强制定时自动消失；
/// - Android 手机 (`< 840px`)：底部居中小气泡，悬停在底栏之上并定时自动消失。
class AppToast {
  AppToast._();

  static OverlayEntry? _activeEntry;
  static Timer? _dismissTimer;

  static void show(
    BuildContext context,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
    Duration duration = const Duration(milliseconds: 2600),
    bool isError = false,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;

    dismiss();

    final wide = isDesktopLayout(MediaQuery.sizeOf(context).width);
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
        wide: wide,
        isError: isError,
      ),
    );

    _activeEntry = entry;
    overlay.insert(entry);
    _dismissTimer = Timer(duration, dismiss);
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
    this.actionLabel,
    this.onAction,
  });

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onClose;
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

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    _opacity = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.25),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
    _controller.forward();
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

    final bg = widget.isError
        ? ws.urgent
        : (isDark ? const Color(0xFF2B2A27) : const Color(0xFF23221F));
    const fg = Color(0xFFF6F4EE);
    final actionColor = widget.isError
        ? Colors.white
        : const Color(0xFFF29C79);

    final pill = Material(
      color: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: widget.wide ? 220 : 180,
          maxWidth: widget.wide ? 360 : 340,
        ),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.1),
              width: 0.75,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.2),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.isError
                    ? Icons.error_outline
                    : Icons.check_circle_outline,
                size: 16,
                color: widget.isError ? Colors.white : const Color(0xFF7AD3A2),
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
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (widget.actionLabel != null && widget.onAction != null) ...[
                const SizedBox(width: 10),
                InkWell(
                  onTap: widget.onAction,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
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
              InkWell(
                onTap: widget.onClose,
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close,
                    size: 14,
                    color: fg.withValues(alpha: 0.55),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (widget.wide) {
      return Positioned(
        right: 20,
        bottom: 20,
        child: FadeTransition(
          opacity: _opacity,
          child: SlideTransition(position: _slide, child: pill),
        ),
      );
    }

    return Positioned(
      left: 16,
      right: 16,
      bottom: 78,
      child: Center(
        child: FadeTransition(
          opacity: _opacity,
          child: SlideTransition(position: _slide, child: pill),
        ),
      ),
    );
  }
}
