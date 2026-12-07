import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/course_note.dart';
import 'package:simple_schedule/pages/settings/ocr_config_section.dart';
import 'package:simple_schedule/pages/settings/theme_section.dart';
import 'package:simple_schedule/pages/workspace/note_editor_page.dart';
import 'package:simple_schedule/providers/settings_provider.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/theme/app_theme.dart';

void main() {
  tearDown(() {
    AppTypography.setActivePreset(AppFontPreset.editorialSerif);
  });

  void assertStyleHasFont(
    TextStyle? style, {
    required String? expectedFontFamily,
    required String expectedFallback,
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
      contains(expectedFallback),
      reason: '$label must include CJK fontFamilyFallback ($expectedFallback)',
    );
  }

  void assertTextThemeFonts(
    TextTheme textTheme, {
    required String? expectedBodyFontFamily,
    required String? expectedHeadingFontFamily,
    required String expectedFallback,
    required String label,
  }) {
    final headingStyles = <String, TextStyle?>{
      'displayLarge': textTheme.displayLarge,
      'displayMedium': textTheme.displayMedium,
      'displaySmall': textTheme.displaySmall,
      'headlineLarge': textTheme.headlineLarge,
      'headlineMedium': textTheme.headlineMedium,
      'headlineSmall': textTheme.headlineSmall,
      'titleLarge': textTheme.titleLarge,
    };
    final bodyStyles = <String, TextStyle?>{
      'titleMedium': textTheme.titleMedium,
      'titleSmall': textTheme.titleSmall,
      'bodyLarge': textTheme.bodyLarge,
      'bodyMedium': textTheme.bodyMedium,
      'bodySmall': textTheme.bodySmall,
      'labelLarge': textTheme.labelLarge,
      'labelMedium': textTheme.labelMedium,
      'labelSmall': textTheme.labelSmall,
    };
    for (final entry in headingStyles.entries) {
      assertStyleHasFont(
        entry.value,
        expectedFontFamily: expectedHeadingFontFamily,
        expectedFallback: expectedFallback,
        label: '$label.${entry.key}',
      );
      expect(
        entry.value!.textBaseline,
        equals(TextBaseline.ideographic),
        reason: '$label.${entry.key} should use dense CJK baseline',
      );
    }
    for (final entry in bodyStyles.entries) {
      assertStyleHasFont(
        entry.value,
        expectedFontFamily: expectedBodyFontFamily,
        expectedFallback: expectedFallback,
        label: '$label.${entry.key}',
      );
      expect(
        entry.value!.textBaseline,
        equals(TextBaseline.ideographic),
        reason: '$label.${entry.key} should use dense CJK baseline',
      );
    }
  }

  group('AppTypography & ThemeData presets', () {
    test('Default modernSans uses bundled Inter + NotoSansSC + CascadiaMono', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      AppTypography.setActivePreset(AppFontPreset.modernSans);

      expect(AppTypography.fontFamily, equals('Inter'));
      expect(AppTypography.monoFontFamily, equals('CascadiaMono'));

      final ui = AppTypography.uiStyle(fontSize: 13, fontWeight: FontWeight.w500);
      expect(ui.fontFamily, equals('Inter'));
      expect(
        ui.fontFamilyFallback,
        containsAll(['NotoSansSC', 'Microsoft YaHei UI', 'PingFang SC']),
      );

      final mono = AppTypography.monoStyle(fontSize: 13, height: 1.55);
      expect(mono.fontFamily, equals('CascadiaMono'));
      expect(
        mono.fontFamilyFallback,
        containsAll(['CascadiaMono', 'Consolas', 'NotoSansSC']),
      );

      final display = AppTypography.displayStyle(fontSize: 22);
      expect(display.fontFamily, equals('Inter'));
    });

    test('editorialSerif applies NotoSerifSC to display/headline/titleLarge', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final theme = buildLightTheme(
        const Color(0xFFC6613F),
        fontPreset: AppFontPreset.editorialSerif,
      );

      expect(AppTypography.activePreset, equals(AppFontPreset.editorialSerif));
      expect(AppTypography.displayStyle().fontFamily, equals('NotoSerifSC'));
      expect(theme.textTheme.displayLarge?.fontFamily, equals('NotoSerifSC'));
      expect(theme.textTheme.headlineMedium?.fontFamily, equals('NotoSerifSC'));
      expect(theme.textTheme.titleLarge?.fontFamily, equals('NotoSerifSC'));
      expect(theme.textTheme.bodyMedium?.fontFamily, equals('Inter'));
      expect(
        theme.textTheme.bodyMedium?.fontFamilyFallback,
        contains('NotoSansSC'),
      );
    });

    test('systemNative resolves Windows, Apple and Android native fonts cleanly', () {
      AppTypography.setActivePreset(AppFontPreset.systemNative);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      expect(AppTypography.fontFamily, equals('Microsoft YaHei UI'));
      expect(AppTypography.monoFontFamily, equals('Consolas'));

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(AppTypography.fontFamily, equals('PingFang SC'));
      expect(AppTypography.monoFontFamily, equals('monospace'));
      final macMono = AppTypography.monoStyle();
      expect(macMono.fontFamilyFallback, contains('Microsoft YaHei UI'));
      expect(macMono.fontFamilyFallback, contains('PingFang SC'));

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(AppTypography.fontFamily, isNull);
      final androidTheme = buildLightTheme(
        const Color(0xFFC6613F),
        fontPreset: AppFontPreset.systemNative,
      );
      expect(androidTheme.textTheme.bodyMedium?.fontFamily, equals('Roboto'));
      expect(
        androidTheme.textTheme.bodyMedium?.fontFamilyFallback,
        contains('Microsoft YaHei UI'),
      );
    });

    test('buildLightTheme and buildDarkTheme default to editorialSerif (NotoSerifSC headings + Inter/NotoSansSC body) & motion theme', () {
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

        expect(
          theme.pageTransitionsTheme,
          equals(AppMotion.pageTransitionsTheme),
          reason: '$name theme must wire AppMotion.pageTransitionsTheme',
        );

        assertTextThemeFonts(
          theme.textTheme,
          expectedBodyFontFamily: 'Inter',
          expectedHeadingFontFamily: 'NotoSerifSC',
          expectedFallback: 'NotoSansSC',
          label: '$name.textTheme',
        );
        assertTextThemeFonts(
          theme.primaryTextTheme,
          expectedBodyFontFamily: 'Inter',
          expectedHeadingFontFamily: 'NotoSerifSC',
          expectedFallback: 'NotoSansSC',
          label: '$name.primaryTextTheme',
        );

        assertStyleHasFont(
          theme.appBarTheme.titleTextStyle,
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.appBarTheme.titleTextStyle',
        );
        assertStyleHasFont(
          theme.navigationBarTheme.labelTextStyle?.resolve({}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.navigationBarTheme.labelTextStyle(unselected)',
        );
        assertStyleHasFont(
          theme.navigationBarTheme.labelTextStyle?.resolve({WidgetState.selected}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.navigationBarTheme.labelTextStyle(selected)',
        );
        assertStyleHasFont(
          theme.segmentedButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.segmentedButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.filledButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.filledButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.outlinedButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.outlinedButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.textButtonTheme.style?.textStyle?.resolve({}),
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.textButtonTheme.style.textStyle',
        );
        assertStyleHasFont(
          theme.snackBarTheme.contentTextStyle,
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.snackBarTheme.contentTextStyle',
        );
        assertStyleHasFont(
          theme.inputDecorationTheme.hintStyle,
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.inputDecorationTheme.hintStyle',
        );
        assertStyleHasFont(
          theme.inputDecorationTheme.labelStyle,
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.inputDecorationTheme.labelStyle',
        );
        assertStyleHasFont(
          theme.chipTheme.labelStyle,
          expectedFontFamily: 'Inter',
          expectedFallback: 'NotoSansSC',
          label: '$name.chipTheme.labelStyle',
        );
      }
    });

    test('SettingsProvider defaults to editorialSerif and persists changes', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = SettingsProvider();
      await settings.init();
      expect(settings.fontPreset, equals(AppFontPreset.editorialSerif));

      await settings.setFontPreset(AppFontPreset.modernSans);
      expect(settings.fontPreset, equals(AppFontPreset.modernSans));
      expect(AppTypography.activePreset, equals(AppFontPreset.modernSans));

      final reloaded = SettingsProvider();
      await reloaded.init();
      expect(reloaded.fontPreset, equals(AppFontPreset.modernSans));
    });
  });

  group('380dp SegmentedButton, ThemeSection & NoteEditorPage typography', () {
    testWidgets(
      'OcrConfigSection & ThemeSection render without overflow at 380dp and 1.35x text scaling',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final settings = SettingsProvider();
        await tester.runAsync(() => settings.init());

        tester.view.physicalSize = const Size(380, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsProvider>.value(
            value: settings,
            child: MaterialApp(
              theme: buildLightTheme(
                settings.seedColor,
                fontPreset: settings.fontPreset,
              ),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(380, 900),
                  textScaler: TextScaler.linear(1.35),
                ),
                child: Scaffold(
                  body: ListView(
                    padding: const EdgeInsets.all(16),
                    children: const [ThemeSection(), OcrConfigSection()],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('排版字体风格'), findsOneWidget);
        expect(find.text('现代极简黑体'), findsOneWidget);

        await tester.tap(find.text('现代极简黑体'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(settings.fontPreset, equals(AppFontPreset.modernSans));

        await tester.scrollUntilVisible(
          find.text('自备 Key'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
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
      'NoteEditorPage markdown code uses AppTypography.monoStyle (CascadiaMono) by default',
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
        expect(inlineCodeWidget.style?.fontFamily, equals('CascadiaMono'));
        expect(
          inlineCodeWidget.style?.fontFamilyFallback,
          contains('NotoSansSC'),
        );

        final blockCodeWidget = tester.widget<Text>(find.text('print("你好世界")'));
        expect(blockCodeWidget.style?.fontFamily, equals('CascadiaMono'));
        expect(
          blockCodeWidget.style?.fontFamilyFallback,
          contains('NotoSansSC'),
        );
      },
    );
  });
}
