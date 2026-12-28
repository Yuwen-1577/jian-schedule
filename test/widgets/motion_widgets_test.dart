import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/theme/app_motion.dart';
import 'package:simple_schedule/widgets/motion_widgets.dart';

class _StatefulCounterTab extends StatefulWidget {
  const _StatefulCounterTab({super.key, required this.label});
  final String label;

  @override
  State<_StatefulCounterTab> createState() => _StatefulCounterTabState();
}

class _StatefulCounterTabState extends State<_StatefulCounterTab> {
  int _count = 0;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('${widget.label}:$_count'),
        TextButton(
          onPressed: () => setState(() => _count++),
          child: Text('inc-${widget.label}'),
        ),
      ],
    );
  }
}

void main() {
  group('AppMotion tokens & accessibility', () {
    test('M3 Expressive springs have positive mass, stiffness & damping', () {
      for (final spring in [
        AppMotion.fastSpatialSpring,
        AppMotion.defaultSpatialSpring,
        AppMotion.slowSpatialSpring,
      ]) {
        expect(spring.mass, greaterThan(0));
        expect(spring.stiffness, greaterThan(0));
        expect(spring.damping, greaterThan(0));
      }
      expect(
        AppMotion.fastSpatialSpring.stiffness,
        greaterThan(AppMotion.defaultSpatialSpring.stiffness),
      );
      expect(
        AppMotion.modalExitDuration,
        lessThan(AppMotion.modalEnterDuration),
      );
    });

    testWidgets('AppMotion.duration returns Duration.zero when disableAnimations is true', (
      tester,
    ) async {
      late Duration normal;
      late Duration reduced;

      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              MediaQuery(
                data: const MediaQueryData(disableAnimations: false),
                child: Builder(
                  builder: (ctx) {
                    normal = AppMotion.duration(ctx, AppMotion.viewSwitchDuration);
                    return const SizedBox.shrink();
                  },
                ),
              ),
              MediaQuery(
                data: const MediaQueryData(disableAnimations: true),
                child: Builder(
                  builder: (ctx) {
                    reduced = AppMotion.duration(ctx, AppMotion.viewSwitchDuration);
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ],
          ),
        ),
      );

      expect(normal, equals(AppMotion.viewSwitchDuration));
      expect(reduced, equals(Duration.zero));
    });
  });

  group('Motion primitives', () {
    testWidgets('FadeThroughIndexedStack preserves child state across switches', (
      tester,
    ) async {
      int index = 0;
      late StateSetter setOuter;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setOuter = setState;
                return FadeThroughIndexedStack(
                  index: index,
                  children: const [
                    _StatefulCounterTab(key: ValueKey('t0'), label: 'A'),
                    _StatefulCounterTab(key: ValueKey('t1'), label: 'B'),
                  ],
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('A:0'), findsOneWidget);
      await tester.tap(find.text('inc-A'));
      await tester.pumpAndSettle();
      expect(find.text('A:1'), findsOneWidget);

      setOuter(() => index = 1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(find.text('B:0'), findsOneWidget);

      setOuter(() => index = 0);
      await tester.pumpAndSettle();
      expect(find.text('A:1'), findsOneWidget);
    });

    testWidgets('SharedAxisSwitcher transitions forward & reverse cleanly', (
      tester,
    ) async {
      int tab = 0;
      bool reverse = false;
      late StateSetter setOuter;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setOuter = setState;
                return SharedAxisSwitcher(
                  transitionType: SharedAxisTransitionType.horizontal,
                  reverse: reverse,
                  child: KeyedSubtree(
                    key: ValueKey(tab),
                    child: Text('Pane-$tab'),
                  ),
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('Pane-0'), findsOneWidget);
      setOuter(() {
        reverse = false;
        tab = 1;
      });
      await tester.pumpAndSettle();
      expect(find.text('Pane-1'), findsOneWidget);

      setOuter(() {
        reverse = true;
        tab = 0;
      });
      await tester.pumpAndSettle();
      expect(find.text('Pane-0'), findsOneWidget);
    });

    testWidgets('SpringTapScale animates press & honors disableAnimations', (
      tester,
    ) async {
      int taps = 0;

      // 1) 正常动效下按压产生微缩放并正常触发点击
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SpringTapScale(
                child: ElevatedButton(
                  onPressed: () => taps++,
                  child: const Text('TapMe'),
                ),
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.text('TapMe')),
      );
      // 首帧启动 Ticker (t=0)，次帧推进 50ms 弹簧物理进入按压缩放态
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final normalTransform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(SpringTapScale),
          matching: find.byType(Transform),
        ),
      );
      expect(normalTransform.transform.storage[0], lessThan(1.0));
      expect(normalTransform.transform.storage[5], lessThan(1.0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(taps, equals(1));

      // 2) TEST-02：真实开启 disableAnimations 时跳过弹簧缩放（scale 始终保持 1.0）
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Center(
                child: SpringTapScale(
                  child: ElevatedButton(
                    onPressed: () => taps++,
                    child: const Text('TapMeReduced'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final g2 = await tester.startGesture(
        tester.getCenter(find.text('TapMeReduced')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final reducedTransform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(SpringTapScale),
          matching: find.byType(Transform),
        ),
      );
      expect(reducedTransform.transform.storage[0], equals(1.0));
      expect(reducedTransform.transform.storage[5], equals(1.0));
      await g2.up();
      await tester.pumpAndSettle();

      expect(taps, equals(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('showExpressiveDialog opens & dismisses cleanly', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showExpressiveDialog<void>(
                    context: context,
                    builder: (dialogCtx) => AlertDialog(
                      title: const Text('ExpressiveTitle'),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(dialogCtx).pop(),
                          child: const Text('Close'),
                        ),
                      ],
                    ),
                  );
                },
                child: const Text('OpenDialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenDialog'));
      await tester.pumpAndSettle();
      expect(find.text('ExpressiveTitle'), findsOneWidget);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('ExpressiveTitle'), findsNothing);
    });

    testWidgets('ExpressiveOverlayTransition unmounts child when hidden', (
      tester,
    ) async {
      bool visible = false;
      late StateSetter setOuter;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setOuter = setState;
                return ExpressiveOverlayTransition(
                  visible: visible,
                  child: const Text('OverlayBody', key: ValueKey('overlay')),
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('OverlayBody'), findsNothing);

      setOuter(() => visible = true);
      await tester.pumpAndSettle();
      expect(find.text('OverlayBody'), findsOneWidget);

      setOuter(() => visible = false);
      await tester.pumpAndSettle();
      expect(find.text('OverlayBody'), findsNothing);
    });
  });
}
