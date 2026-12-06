import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/course_note.dart';
import 'package:simple_schedule/pages/settings/ocr_config_section.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';

void main() {
  void assertStyleHasFont(
    TextStyle? style, {
    required String? expectedFontFamily,
    required String label,
  }) {
    expect(style, isNotNull, reason: '$label should not be null');
    if (expectedFontFamily != null) {
      expect(
        style!.fontFamily,
        equals(expectedFontFamily),
        reason: '$label fontFamily mismatch',
      );
    }
    expect(
      style!.fontFamilyFallback,
      contains('Microsoft YaHei UI'),
      reason: '$label must include CJK fontFamilyFallback',
    );
  }

  void assertTextThemeFonts(
    TextTheme textTheme, {
    required String? expectedFontFamily,
    required String label,
  }) {
    final styles = <String, TextStyle?>{
      'displayLarge': textTheme.displayLarge,
      'displayMedium': textTheme.displayMedium,
      'displaySmall': textTheme.displaySmall,
      'headlineLarge': textTheme.headlineLarge,
      'headlineMedium': textTheme.headlineMedium,
      'headlineSmall': textTheme.headlineSmall,
      'titleLarge': textTheme.titleLarge,
      'titleMedium': textTheme.titleMedium,
      'titleSmall': textTheme.titleSmall,
      'bodyLarge': textTheme.bodyLarge,
      'bodyMedium': textTheme.bodyMedium,
      'bodySmall': textTheme.bodySmall,
      'labelLarge': textTheme.labelLarge,
      'labelMedium': textTheme.labelMedium,
      'labelSmall': textTheme.labelSmall,
    };
    for (final entry in styles.entries) {
      assertStyleHasFont(
        entry.value,
        expectedFontFamily: expectedFontFamily,
        label: '$label.${entry.key}',
      );
      expect(
        entry.value!.textBaseline,
        equals(TextBaseline.ideographic),
        reason: '$label.${entry.key} should use dense CJK baseline',
      );
    }
  }

  group('AppTypography & ThemeData on Windows', () {
    test('AppTypography resolves Windows UI and monospace fonts', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      expect(AppTypography.fontFamily, equals('Microsoft YaHei UI'));
      expect(AppTypography.monoFontFamily, equals('Consolas'));

      final ui = AppTypography.uiStyle(fontSize: 13, fontWeight: FontWeight.w500);
      expect(ui.fontFamily, equals('Microsoft YaHei UI'));
      expect(ui.fontFamilyFallback, containsAll(['Microsoft YaHei UI', 'PingFang SC', 'Noto Sans SC']));

      final mono = AppTypography.monoStyle(fontSize: 13, height: 1.55);
      expect(mono.fontFamily, equals('Consolas'));
      expect(mono.fontFamily, isNot(equals('monospace')));
      expect(
        mono.fontFamilyFallback,
        containsAll(['Consolas', 'Microsoft YaHei UI', 'PingFang SC']),
      );
    });

    test('AppTypography resolves Apple and Android fonts cleanly', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      expect(AppTypography.fontFamily, equals('PingFang SC'));
      expect(AppTypography.monoFontFamily, equals('monospace'));
      final macMono = AppTypography.monoStyle();
      expect(macMono.fontFamilyFallback, contains('Microsoft YaHei UI'));
      expect(macMono.fontFamilyFallback, contains('PingFang SC'));

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(AppTypography.fontFamily, isNull);
      final androidTheme = buildLightTheme(const Color(0xFFC6613F));
      expect(androidTheme.textTheme.bodyMedium?.fontFamily, equals('Roboto'));
      expect(
        androidTheme.textTheme.bodyMedium?.fontFamilyFallback,
        contains('Microsoft YaHei UI'),
      );
    });

    test('buildLightTheme and buildDarkTheme apply uniform Windows CJK fonts', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      const seed = Color(0xFFC6613F);
      final themes = <String, ThemeData>{
        'light': buildLightTheme(seed),
        'dark': buildDarkTheme(seed),
      };

      for (final entry in themes.entries) {
        final name = entry.key;
        final theme = entry.value;

        assertTextThemeFonts(
          theme.textTheme,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.textTheme',
        );
        assertTextThemeFonts(
          theme.primaryTextTheme,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.primaryTextTheme',
        );

        assertStyleHasFont(
          theme.appBarTheme.titleTextStyle,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.appBarTheme.titleTextStyle',
        );
        assertStyleHasFont(
          theme.navigationBarTheme.labelTextStyle?.resolve({}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.navigationBarTheme.labelTextStyle(unselected)',
        );
        assertStyleHasFont(
          theme.navigationBarTheme.labelTextStyle?.resolve({WidgetState.selected}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.navigationBarTheme.labelTextStyle(selected)',
        );
        assertStyleHasFont(
          theme.segmentedButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.segmentedButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.filledButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.filledButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.outlinedButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.outlinedButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.textButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.textButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.snackBarTheme.contentTextStyle,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.snackBarTheme.contentTextStyle',
        );
        assertStyleHasFont(
          theme.inputDecorationTheme.hintStyle,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.inputDecorationTheme.hintStyle',
        );
        assertStyleHasFont(
          theme.inputDecorationTheme.labelStyle,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.inputDecorationTheme.labelStyle',
        );
        assertStyleHasFont(
          theme.chipTheme.labelStyle,
          expectedFontFamily: 'Microsoft YaHei UI',
          label: '$name.chipTheme.labelStyle',
        );
      }
    });
  });

  group('380dp SegmentedButton & NoteEditorPage typography', () {
    testWidgets(
      'OcrConfigSection renders without overflow at 380dp and large text scaling',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final settings = SettingsProvider();
        await tester.runAsync(() => settings.init());

        tester.view.physicalSize = const Size(380, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsProvider>.value(
            value: settings,
            child: MaterialApp(
              theme: buildLightTheme(settings.seedColor),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(380, 800),
                  textScaler: TextScaler.linear(1.35),
                ),
                child: Scaffold(
                  body: ListView(
                    padding: const EdgeInsets.all(16),
                    children: const [OcrConfigSection()],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('路由模式'), findsOneWidget);
        expect(find.text('官方托管'), findsOneWidget);
        expect(find.text('自备 Key'), findsOneWidget);
        expect(find.byType(SegmentedButton<AiRouteMode>), findsOneWidget);

        await tester.tap(find.text('自备 Key'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(settings.aiRouteMode, equals(AiRouteMode.customApiKey));
      },
    );

    testWidgets(
      'NoteEditorPage markdown code uses AppTypography.monoStyle on Windows',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final note = CourseNote(
          id: 'note-1',
          subjectId: 'subj-1',
          title: '算法笔记',
          markdown: '行内代码 `中文变量` 示例\n\n```python\nprint("你好世界")\n```',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(const Color(0xFFC6613F)),
            home: NoteEditorPage(
              subjectId: 'subj-1',
              subjectName: '数据结构',
              existing: note,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final inlineCodeWidget = tester.widget<Text>(find.text('中文变量'));
        expect(inlineCodeWidget.style?.fontFamily, equals('Consolas'));
        expect(
          inlineCodeWidget.style?.fontFamilyFallback,
          contains('Microsoft YaHei UI'),
        );

        final blockCodeWidget = tester.widget<Text>(find.text('print("你好世界")'));
        expect(blockCodeWidget.style?.fontFamily, equals('Consolas'));
        expect(
          blockCodeWidget.style?.fontFamilyFallback,
          contains('Microsoft YaHei UI'),
        );
      },
    );
  });
}
