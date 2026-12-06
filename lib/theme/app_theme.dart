import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 简课表 v3 设计 Token 体系 — Things 3 / Claude / Linear 编辑感极简风
/// 暖纸底色、极细 0.75px 边框、零浑浊投影、清晰的排版字重与等宽数字。

// ── 间距 ──────────────────────────────────────────
abstract class Gap {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

// ── 圆角 ──────────────────────────────────────────
abstract class AppRadius {
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double full = 999;
}

// ── 动效节奏 ──────────────────────────────────────
abstract class AppMotion {
  static const Duration fast = Duration(milliseconds: 160);
  static const Duration standard = Duration(milliseconds: 240);
  static const Curve easeOut = Curves.easeOutCubic;

  static Duration duration(BuildContext context, Duration base) {
    return MediaQuery.disableAnimationsOf(context) ? Duration.zero : base;
  }
}

// ── 课程表专用尺寸 ──────────────────────────────────
abstract class ScheduleDim {
  static const double periodHeight = 64;
  static const double timeColumnWidth = 52;
  static const double dayHeaderHeight = 46;
  static const double weekChipWidth = 40;
  static const double courseCardRadius = 6;
  static const double desktopToolbarHeight = 44;
  static const double desktopSidebarWidth = 220;
}

/// 语义扩展色板：专门服务工作台（侧栏底、暖纸卡片、DDL 紧急红、考试琥珀、完成绿）。
@immutable
class WorkspaceColors extends ThemeExtension<WorkspaceColors> {
  const WorkspaceColors({
    required this.sidebarBg,
    required this.cardBg,
    required this.subtleBorder,
    required this.urgent,
    required this.urgentBg,
    required this.exam,
    required this.examBg,
    required this.done,
    required this.doneBg,
  });

  final Color sidebarBg;
  final Color cardBg;
  final Color subtleBorder;
  final Color urgent;
  final Color urgentBg;
  final Color exam;
  final Color examBg;
  final Color done;
  final Color doneBg;

  static const light = WorkspaceColors(
    sidebarBg: Color(0xFFF3F1EB),
    cardBg: Color(0xFFFFFFFF),
    subtleBorder: Color(0xFFE6E2D8),
    urgent: Color(0xFFC23B2B),
    urgentBg: Color(0xFFFDF0EE),
    exam: Color(0xFFB45309),
    examBg: Color(0xFFFEF6E7),
    done: Color(0xFF2D7A4F),
    doneBg: Color(0xFFEDF7F1),
  );

  static const dark = WorkspaceColors(
    sidebarBg: Color(0xFF191917),
    cardBg: Color(0xFF1F1F1D),
    subtleBorder: Color(0xFF2E2D2A),
    urgent: Color(0xFFF27D72),
    urgentBg: Color(0xFF331D1B),
    exam: Color(0xFFF3B35C),
    examBg: Color(0xFF302617),
    done: Color(0xFF6BC492),
    doneBg: Color(0xFF1A2D22),
  );

  static WorkspaceColors of(BuildContext context) {
    return Theme.of(context).extension<WorkspaceColors>() ??
        (Theme.of(context).brightness == Brightness.dark ? dark : light);
  }

  @override
  WorkspaceColors copyWith({
    Color? sidebarBg,
    Color? cardBg,
    Color? subtleBorder,
    Color? urgent,
    Color? urgentBg,
    Color? exam,
    Color? examBg,
    Color? done,
    Color? doneBg,
  }) {
    return WorkspaceColors(
      sidebarBg: sidebarBg ?? this.sidebarBg,
      cardBg: cardBg ?? this.cardBg,
      subtleBorder: subtleBorder ?? this.subtleBorder,
      urgent: urgent ?? this.urgent,
      urgentBg: urgentBg ?? this.urgentBg,
      exam: exam ?? this.exam,
      examBg: examBg ?? this.examBg,
      done: done ?? this.done,
      doneBg: doneBg ?? this.doneBg,
    );
  }

  @override
  WorkspaceColors lerp(ThemeExtension<WorkspaceColors>? other, double t) {
    if (other is! WorkspaceColors) return this;
    return WorkspaceColors(
      sidebarBg: Color.lerp(sidebarBg, other.sidebarBg, t)!,
      cardBg: Color.lerp(cardBg, other.cardBg, t)!,
      subtleBorder: Color.lerp(subtleBorder, other.subtleBorder, t)!,
      urgent: Color.lerp(urgent, other.urgent, t)!,
      urgentBg: Color.lerp(urgentBg, other.urgentBg, t)!,
      exam: Color.lerp(exam, other.exam, t)!,
      examBg: Color.lerp(examBg, other.examBg, t)!,
      done: Color.lerp(done, other.done, t)!,
      doneBg: Color.lerp(doneBg, other.doneBg, t)!,
    );
  }
}

/// 等宽数字字体特性（用于课表时间、节次、DDL 倒计时，避免数字跳动）。
const List<FontFeature> tabularFigureFeatures = [FontFeature.tabularFigures()];

/// 应用字体配置与排版样式辅助（统一 Windows / Apple / Android / Web 中英混排度量）。
abstract final class AppTypography {
  static const List<String> fontFamilyFallback = [
    'Microsoft YaHei UI',
    'PingFang SC',
    'Noto Sans SC',
    'Noto Sans CJK SC',
    'Segoe UI',
    'sans-serif',
  ];

  static const List<String> monoFontFamilyFallback = [
    'Consolas',
    'Cascadia Mono',
    'Microsoft YaHei UI',
    'PingFang SC',
    'Noto Sans SC',
    'monospace',
  ];

  static String? get fontFamily {
    if (kIsWeb) return null;
    return switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'Microsoft YaHei UI',
      TargetPlatform.iOS || TargetPlatform.macOS => 'PingFang SC',
      _ => null,
    };
  }

  static String get monoFontFamily {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      return 'Consolas';
    }
    return 'monospace';
  }

  static TextStyle uiStyle({
    double? fontSize,
    FontWeight? fontWeight,
    FontStyle? fontStyle,
    Color? color,
    double? height,
    double? letterSpacing,
    TextDecoration? decoration,
    List<FontFeature>? fontFeatures,
    TextOverflow? overflow,
  }) {
    return TextStyle(
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      fontSize: fontSize,
      fontWeight: fontWeight,
      fontStyle: fontStyle,
      color: color,
      height: height,
      letterSpacing: letterSpacing,
      decoration: decoration,
      fontFeatures: fontFeatures,
      overflow: overflow,
    );
  }

  static TextStyle monoStyle({
    double? fontSize,
    FontWeight? fontWeight,
    FontStyle? fontStyle,
    Color? color,
    double? height,
    double? letterSpacing,
    TextDecoration? decoration,
    List<FontFeature>? fontFeatures,
    TextOverflow? overflow,
  }) {
    return TextStyle(
      fontFamily: monoFontFamily,
      fontFamilyFallback: monoFontFamilyFallback,
      fontSize: fontSize,
      fontWeight: fontWeight,
      fontStyle: fontStyle,
      color: color,
      height: height,
      letterSpacing: letterSpacing,
      decoration: decoration,
      fontFeatures: fontFeatures,
      overflow: overflow,
    );
  }
}

/// 构建浅色主题（暖纸编辑感）
ThemeData buildLightTheme(Color seed) {
  final cs = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: Brightness.light,
  );

  final warmCs = cs.copyWith(
    surface: const Color(0xFFFAF9F6), // 温润暖纸画布
    surfaceContainerLowest: const Color(0xFFFFFFFF),
    surfaceContainerLow: const Color(0xFFF4F2EC),
    surfaceContainer: const Color(0xFFEEECE5),
    surfaceContainerHigh: const Color(0xFFE8E5DC),
    surfaceContainerHighest: const Color(0xFFE2DED4),
    onSurface: const Color(0xFF1C1B18),
    onSurfaceVariant: const Color(0xFF6B675E),
    outline: const Color(0xFFBDB8AC),
    outlineVariant: const Color(0xFFE6E2D8),
  );

  return _buildTheme(warmCs, WorkspaceColors.light);
}

/// 构建深色主题（低饱和暖炭墨 — 复刻 Claude / Linear 深色质感）
ThemeData buildDarkTheme(Color seed) {
  final cs = ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark);
  final isDefaultTerracotta = seed.toARGB32() == 0xFFC6613F;

  final warmCs = cs.copyWith(
    primary: isDefaultTerracotta ? const Color(0xFFD97757) : cs.primary,
    onPrimary: isDefaultTerracotta ? Colors.white : cs.onPrimary,
    primaryContainer: isDefaultTerracotta
        ? const Color(0xFF47281E)
        : cs.primaryContainer,
    onPrimaryContainer: isDefaultTerracotta
        ? const Color(0xFFF6D5C8)
        : cs.onPrimaryContainer,
    secondaryContainer: const Color(0xFF282724),
    onSecondaryContainer: const Color(0xFFECEAE4),
    surface: const Color(0xFF141413),
    surfaceContainerLowest: const Color(0xFF10100F),
    surfaceContainerLow: const Color(0xFF1C1C1A),
    surfaceContainer: const Color(0xFF232321),
    surfaceContainerHigh: const Color(0xFF2B2B28),
    surfaceContainerHighest: const Color(0xFF353531),
    onSurface: const Color(0xFFECEAE4),
    onSurfaceVariant: const Color(0xFF9C988F),
    outline: const Color(0xFF55534D),
    outlineVariant: const Color(0xFF2E2D2A),
  );

  return _buildTheme(warmCs, WorkspaceColors.dark);
}

ThemeData _buildTheme(ColorScheme cs, WorkspaceColors ws) {
  final isDark = cs.brightness == Brightness.dark;
  final primaryIsDark =
      ThemeData.estimateBrightnessForColor(cs.primary) == Brightness.dark;
  final typography = Typography.material2021(
    platform: defaultTargetPlatform,
    colorScheme: cs,
    englishLike: Typography.dense2021,
    dense: Typography.dense2021,
  );
  final baseColorTheme = isDark ? typography.white : typography.black;
  final primaryColorTheme = primaryIsDark ? typography.white : typography.black;

  final textTheme = typography.dense
      .merge(baseColorTheme)
      .apply(
        bodyColor: cs.onSurface,
        displayColor: cs.onSurface,
        decorationColor: cs.onSurface,
        fontFamily: AppTypography.fontFamily,
        fontFamilyFallback: AppTypography.fontFamilyFallback,
      );
  final primaryTextTheme = typography.dense
      .merge(primaryColorTheme)
      .apply(
        fontFamily: AppTypography.fontFamily,
        fontFamilyFallback: AppTypography.fontFamilyFallback,
      );

  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    brightness: cs.brightness,
    visualDensity: VisualDensity.adaptivePlatformDensity,
    fontFamily: AppTypography.fontFamily,
    fontFamilyFallback: AppTypography.fontFamilyFallback,
    typography: typography,
    textTheme: textTheme,
    primaryTextTheme: primaryTextTheme,
    scaffoldBackgroundColor: cs.surface,
    hoverColor: cs.onSurface.withValues(alpha: 0.045),
    splashFactory: InkSparkle.splashFactory,
    extensions: [ws],

    // ── AppBar ──
    appBarTheme: AppBarTheme(
      centerTitle: false,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      backgroundColor: cs.surface,
      foregroundColor: cs.onSurface,
      toolbarHeight: 50,
      titleTextStyle: AppTypography.uiStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: cs.onSurface,
        letterSpacing: -0.2,
      ),
    ),

    // ── Card：克制白纸/炭墨卡 + 0.75px 暖灰微边，拒绝浑浊阴影 ──
    cardTheme: CardThemeData(
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      color: ws.cardBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: ws.subtleBorder, width: 0.75),
      ),
      margin: EdgeInsets.zero,
    ),

    // ── NavigationBar（手机底部极简导航栏） ──
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      elevation: 0,
      backgroundColor: cs.surface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: cs.primary.withValues(alpha: 0.12),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: 22,
          color: selected ? cs.primary : cs.onSurfaceVariant,
        );
      }),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return AppTypography.uiStyle(
          fontSize: 12,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? cs.primary : cs.onSurfaceVariant,
        );
      }),
    ),

    // ── 输入框 ──
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: ws.cardBg,
      hintStyle: AppTypography.uiStyle(color: cs.onSurfaceVariant),
      labelStyle: AppTypography.uiStyle(color: cs.onSurfaceVariant),
      floatingLabelStyle: AppTypography.uiStyle(color: cs.primary),
      helperStyle: AppTypography.uiStyle(
        fontSize: 12,
        color: cs.onSurfaceVariant,
      ),
      errorStyle: AppTypography.uiStyle(fontSize: 12, color: cs.error),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: ws.subtleBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: ws.subtleBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: cs.primary, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: Gap.lg,
        vertical: Gap.md,
      ),
    ),

    // ── 底部弹窗 ──
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: cs.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.lg)),
      ),
      showDragHandle: true,
    ),

    // ── 对话框 ──
    dialogTheme: DialogThemeData(
      backgroundColor: ws.cardBg,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: BorderSide(color: ws.subtleBorder, width: 0.75),
      ),
    ),

    // ── ListTile ──
    listTileTheme: ListTileThemeData(
      iconColor: cs.onSurfaceVariant,
      contentPadding: const EdgeInsets.symmetric(horizontal: Gap.lg),
    ),

    // ── Divider ──
    dividerTheme: DividerThemeData(
      color: ws.subtleBorder,
      thickness: 0.75,
      space: 0,
    ),

    // ── Chip ──
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      side: BorderSide(color: ws.subtleBorder),
      backgroundColor: ws.cardBg,
      labelStyle: AppTypography.uiStyle(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: WidgetStateColor.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cs.onSurface.withValues(alpha: 0.38);
          }
          if (states.contains(WidgetState.selected)) {
            return cs.onSecondaryContainer;
          }
          return cs.onSurfaceVariant;
        }),
      ),
      secondaryLabelStyle: AppTypography.uiStyle(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: cs.onSecondaryContainer,
      ),
    ),

    // ── SegmentedButton ──
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
        ),
        side: WidgetStatePropertyAll(BorderSide(color: ws.subtleBorder)),
        textStyle: WidgetStatePropertyAll(
          AppTypography.uiStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
      ),
    ),

    // ── FilledButton ──
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        elevation: 0,
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        textStyle: AppTypography.uiStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),
    ),

    // ── OutlinedButton ──
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        side: BorderSide(color: ws.subtleBorder, width: 0.75),
        textStyle: AppTypography.uiStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),
    ),

    // ── TextButton ──
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        textStyle: AppTypography.uiStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),
    ),

    // ── FloatingActionButton ──
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: cs.primary,
      foregroundColor: cs.onPrimary,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
    ),

    // ── SnackBar ──
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: cs.inverseSurface,
      contentTextStyle: AppTypography.uiStyle(
        color: cs.onInverseSurface,
        fontSize: 14,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
    ),
  );
}
