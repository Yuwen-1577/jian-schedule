import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';

/// 从 Windows 剪贴板读取到的图片（内存 BMP 字节或图片文件路径）。
class ClipboardImagePayload {
  const ClipboardImagePayload({
    this.bytes,
    this.mimeType,
    this.name,
    this.filePath,
  });

  final Uint8List? bytes;
  final String? mimeType;
  final String? name;
  final String? filePath;

  bool get hasBytes => bytes != null && bytes!.isNotEmpty;
  bool get hasFilePath => filePath != null && filePath!.trim().isNotEmpty;
}

/// 与 Windows 原生 runner 通信的零依赖窗口控制器（无边框融合标题栏、OLE 文件拖放、剪贴板识图、DPAPI 保护）。
class DesktopWindowService {
  DesktopWindowService._() {
    if (isWindowsDesktop) {
      _channel.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'onWindowMaximizedChanged':
            if (call.arguments is bool) {
              isMaximized.value = call.arguments as bool;
            }
          case 'onFileDragEntered':
            isFileDragging.value = true;
          case 'onFileDragExited':
            isFileDragging.value = false;
          case 'onFilesDropped':
            isFileDragging.value = false;
            if (call.arguments is List) {
              final paths = (call.arguments as List)
                  .map((e) => e?.toString().trim() ?? '')
                  .where((e) => e.isNotEmpty)
                  .toList();
              if (paths.isNotEmpty) {
                _droppedFilesController.add(paths);
              }
            }
        }
      });
      _syncInitialMaximized();
    }
  }

  static final DesktopWindowService instance = DesktopWindowService._();

  static const MethodChannel _channel = MethodChannel(
    'com.suda.yzune.class_schedule/window',
  );

  /// 仅在真实 Windows 桌面运行态启用原生窗口控制（测试环境与 Android/iOS 不启用）。
  static bool get isWindowsDesktop =>
      !kIsWeb &&
      Platform.isWindows &&
      !Platform.environment.containsKey('FLUTTER_TEST');

  final ValueNotifier<bool> isMaximized = ValueNotifier<bool>(false);
  final ValueNotifier<bool> isFileDragging = ValueNotifier<bool>(false);
  final StreamController<List<String>> _droppedFilesController =
      StreamController<List<String>>.broadcast();

  Stream<List<String>> get onFilesDropped => _droppedFilesController.stream;

  /// 测试/调试辅助：模拟文件拖入事件。
  @visibleForTesting
  void emitDroppedFilesForTest(List<String> paths) {
    if (paths.isNotEmpty) {
      _droppedFilesController.add(paths);
    }
  }

  Future<void> _syncInitialMaximized() async {
    try {
      final value = await _channel.invokeMethod<bool>('isMaximized');
      if (value != null) isMaximized.value = value;
    } on MissingPluginException {
      // ignore in non-desktop/test
    } catch (_) {}
  }

  Future<void> _invoke(String method, [Object? arguments]) async {
    if (!isWindowsDesktop) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // ignore
    } catch (_) {}
  }

  Future<void> startDrag() => _invoke('startDrag');
  Future<void> startResizeTop() => _invoke('startResizeTop');
  Future<void> minimize() => _invoke('minimize');
  Future<void> maximizeOrRestore() => _invoke('maximizeOrRestore');
  Future<void> close() => _invoke('close');
  Future<void> setDarkMode(bool dark) => _invoke('setDarkMode', dark);
  Future<void> setMinimizeToTray(bool enabled) =>
      _invoke('setMinimizeToTray', enabled);
  Future<void> restoreWindow() => _invoke('restoreWindow');
  Future<void> quitApp() => _invoke('quitApp');

  /// 发送一条 Windows 系统托盘气球 / 通知中心提醒。
  Future<bool> showDesktopNotification({
    required String title,
    required String body,
  }) async {
    if (!isWindowsDesktop) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('showDesktopNotification', {
        'title': title,
        'body': body,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<ClipboardImagePayload?> readClipboardImage() async {
    if (!isWindowsDesktop) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('readClipboardImage');
      if (raw is! Map) return null;
      final bytes = raw['bytes'];
      final path = raw['path']?.toString();
      if (bytes is Uint8List && bytes.isNotEmpty) {
        return ClipboardImagePayload(
          bytes: bytes,
          mimeType: raw['mimeType']?.toString() ?? 'image/bmp',
          name: raw['name']?.toString() ?? 'clipboard.bmp',
        );
      }
      if (path != null && path.trim().isNotEmpty) {
        return ClipboardImagePayload(filePath: path.trim());
      }
      return null;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> protectSecret(String plain) async {
    if (!isWindowsDesktop) return null;
    try {
      return await _channel.invokeMethod<String>('protectSecret', plain);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> unprotectSecret(String cipher) async {
    if (!isWindowsDesktop) return null;
    try {
      return await _channel.invokeMethod<String>('unprotectSecret', cipher);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }
}

/// 可拖拽移动与双击最大化的透明窗口区域。
class DesktopWindowDragArea extends StatelessWidget {
  const DesktopWindowDragArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!DesktopWindowService.isWindowsDesktop) return child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) => DesktopWindowService.instance.startDrag(),
      onDoubleTap: () => DesktopWindowService.instance.maximizeOrRestore(),
      child: child,
    );
  }
}

/// 窗口顶部 4px 无痕上缘缩放感应条（非最大化时支持鼠标拖拽上边框改高）。
class DesktopTopResizeStrip extends StatelessWidget {
  const DesktopTopResizeStrip({super.key});

  @override
  Widget build(BuildContext context) {
    if (!DesktopWindowService.isWindowsDesktop) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopWindowService.instance.isMaximized,
      builder: (context, maximized, _) {
        if (maximized) return const SizedBox.shrink();
        return Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 4,
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeUpDown,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => DesktopWindowService.instance.startResizeTop(),
            ),
          ),
        );
      },
    );
  }
}

/// 融合式 Windows 桌面顶栏（44px）：
/// 左侧业务内容 + 中间自动可拖拽窗口区 + 右侧业务操作 + 原生质感 Windows 11 `— □ ×` 控制键。
class DesktopHeaderBar extends StatelessWidget {
  const DesktopHeaderBar({
    super.key,
    required this.leading,
    this.trailing = const [],
    this.backgroundColor,
    this.showBottomBorder = true,
  });

  final List<Widget> leading;
  final List<Widget> trailing;
  final Color? backgroundColor;
  final bool showBottomBorder;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final showCaption = DesktopWindowService.isWindowsDesktop;

    return Stack(
      children: [
        Container(
          height: ScheduleDim.desktopToolbarHeight,
          decoration: BoxDecoration(
            color: backgroundColor ?? cs.surface,
            border: showBottomBorder
                ? Border(bottom: BorderSide(color: ws.subtleBorder, width: 0.75))
                : null,
          ),
          child: Row(
            children: [
              const SizedBox(width: Gap.lg),
              // UI-07：在 840–1060px 窄桌面窗下支持顶栏安全水平滚动，防止 RenderFlex 溢出，同时保留中间空白区窗口拖拽
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      physics: const ClampingScrollPhysics(),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minWidth: constraints.maxWidth,
                          minHeight: ScheduleDim.desktopToolbarHeight,
                        ),
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            const Positioned.fill(
                              child: DesktopWindowDragArea(
                                child: SizedBox.expand(),
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.max,
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: leading,
                                ),
                                if (trailing.isNotEmpty) ...[
                                  const SizedBox(width: Gap.sm),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: trailing,
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (showCaption) ...[
                if (trailing.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(
                    width: 0.75,
                    height: 16,
                    color: ws.subtleBorder,
                  ),
                  const SizedBox(width: 4),
                ],
                const DesktopWindowCaptionButtons(),
              ] else
                const SizedBox(width: Gap.lg),
            ],
          ),
        ),
        const DesktopTopResizeStrip(),
      ],
    );
  }
}

/// 当 Windows 窗口被用户手动拉窄到 `<840px` 预览手机态时，保留 30px 极简可拖拽标题条避免丢失关闭按钮。
class CompactWindowsFallbackTitleBar extends StatelessWidget {
  const CompactWindowsFallbackTitleBar({super.key});

  @override
  Widget build(BuildContext context) {
    if (!DesktopWindowService.isWindowsDesktop) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Stack(
      children: [
        Container(
          height: 32,
          decoration: BoxDecoration(
            color: ws.sidebarBg,
            border: Border(
              bottom: BorderSide(color: ws.subtleBorder, width: 0.75),
            ),
          ),
          child: Row(
            children: [
              const SizedBox(width: 12),
              Expanded(
                child: DesktopWindowDragArea(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '简课表 · 窄屏预览',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
              const DesktopWindowCaptionButtons(height: 32, buttonWidth: 38),
            ],
          ),
        ),
        const DesktopTopResizeStrip(),
      ],
    );
  }
}

/// 原生 Windows 11 矢量线条 `— / □ / ×` 窗口控制按钮（1px 锐利绘制 + 正统红底关闭悬停）。
class DesktopWindowCaptionButtons extends StatelessWidget {
  const DesktopWindowCaptionButtons({
    super.key,
    this.height = ScheduleDim.desktopToolbarHeight,
    this.buttonWidth = 42,
  });

  final double height;
  final double buttonWidth;

  @override
  Widget build(BuildContext context) {
    if (!DesktopWindowService.isWindowsDesktop) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopWindowService.instance.isMaximized,
      builder: (context, maximized, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _CaptionButton(
              width: buttonWidth,
              height: height,
              tooltip: '最小化',
              kind: _CaptionKind.minimize,
              onTap: DesktopWindowService.instance.minimize,
            ),
            _CaptionButton(
              width: buttonWidth,
              height: height,
              tooltip: maximized ? '向下还原' : '最大化',
              kind: maximized ? _CaptionKind.restore : _CaptionKind.maximize,
              onTap: DesktopWindowService.instance.maximizeOrRestore,
            ),
            _CaptionButton(
              width: buttonWidth,
              height: height,
              tooltip: '关闭',
              kind: _CaptionKind.close,
              isClose: true,
              onTap: DesktopWindowService.instance.close,
            ),
          ],
        );
      },
    );
  }
}

enum _CaptionKind { minimize, maximize, restore, close }

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.width,
    required this.height,
    required this.tooltip,
    required this.kind,
    required this.onTap,
    this.isClose = false,
  });

  final double width;
  final double height;
  final String tooltip;
  final _CaptionKind kind;
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bgColor = _hovered
        ? (widget.isClose
              ? const Color(0xFFC42B1C)
              : cs.onSurface.withValues(alpha: 0.06))
        : Colors.transparent;
    final iconColor = _hovered && widget.isClose
        ? Colors.white
        : cs.onSurface.withValues(alpha: 0.78);

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        label: widget.tooltip,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              child: AnimatedContainer(
                duration: AppMotion.duration(
                  context,
                  const Duration(milliseconds: 90),
                ),
                width: widget.width,
                height: widget.height,
                color: bgColor,
                alignment: Alignment.center,
                child: CustomPaint(
                  size: const Size(10, 10),
                  painter: _Win11CaptionIconPainter(
                    kind: widget.kind,
                    color: iconColor,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Win11CaptionIconPainter extends CustomPainter {
  const _Win11CaptionIconPainter({required this.kind, required this.color});

  final _CaptionKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.1
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    switch (kind) {
      case _CaptionKind.minimize:
        final y = size.height / 2 + 0.5;
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      case _CaptionKind.maximize:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0.5, 0.5, size.width - 1, size.height - 1),
            const Radius.circular(1.2),
          ),
          paint,
        );
      case _CaptionKind.restore:
        // 前置小框
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0.5, 2.5, size.width - 3, size.height - 3),
            const Radius.circular(1),
          ),
          paint,
        );
        // 后置偏移边
        final path = Path()
          ..moveTo(2.5, 2.5)
          ..lineTo(2.5, 0.5)
          ..lineTo(size.width - 0.5, 0.5)
          ..lineTo(size.width - 0.5, size.height - 2.5)
          ..lineTo(size.width - 2.5, size.height - 2.5);
        canvas.drawPath(path, paint);
      case _CaptionKind.close:
        canvas.drawLine(
          const Offset(0.5, 0.5),
          Offset(size.width - 0.5, size.height - 0.5),
          paint,
        );
        canvas.drawLine(
          Offset(size.width - 0.5, 0.5),
          Offset(0.5, size.height - 0.5),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _Win11CaptionIconPainter old) =>
      old.kind != kind || old.color != color;
}
