import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:home_widget/home_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'providers/ai_chat_provider.dart';
import 'providers/cloud_sync_provider.dart';
import 'providers/schedule_provider.dart';
import 'providers/settings_provider.dart';
import 'providers/workspace_provider.dart';
import 'services/database_service.dart';
import 'services/notification_service.dart';
import 'services/platform_share_service.dart';
import 'services/widget_service.dart';
import 'theme/app_theme.dart';
import 'utils/constants.dart';
import 'pages/home_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Windows 需要初始化 sqflite_common_ffi
  if (Platform.isWindows) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  // 阶段 1：并行执行互不依赖的启动 I/O（设置读取、Android 小组件/分享通道注册与 SQLite 连接预热）
  if (!kIsWeb && Platform.isAndroid) {
    PlatformShareService.instance;
  }
  final settings = SettingsProvider();
  await Future.wait<void>([
    () async {
      try {
        await settings.init();
      } catch (e) {
        debugPrint('SettingsProvider init degraded: $e');
      }
    }(),
    if (!kIsWeb && Platform.isAndroid)
      () async {
        try {
          await HomeWidget.registerInteractivityCallback(backgroundCallback);
        } catch (e) {
          debugPrint('HomeWidget callback registration failed: $e');
        }
      }(),
    () async {
      try {
        await DatabaseService().database;
      } catch (e) {
        debugPrint('DatabaseService prewarm degraded: $e');
      }
    }(),
  ]);

  // 阶段 2：在 SettingsProvider 就绪后并行启动依赖设置的独立初始化
  // （Windows 桌面提醒依赖 desktopRemindersEnabled；CloudSync 依赖 supabaseUrl/AnonKey；
  // 移动端通知初始化仍延后至首帧渲染完成后再异步启动，避免阻塞冷启动与首帧前弹系统权限窗）
  final cloudSync = CloudSyncProvider();
  await Future.wait<void>([
    if (NotificationService.isWindowsDesktop)
      () async {
        try {
          await NotificationService().initialize();
        } catch (e) {
          debugPrint('NotificationService Windows initialize degraded: $e');
        }
      }(),
    () async {
      try {
        await cloudSync.init(
          supabaseUrl: settings.supabaseUrl,
          supabaseAnonKey: settings.supabaseAnonKey,
        );
      } catch (e) {
        debugPrint('CloudSyncProvider init degraded to offline mode: $e');
      }
    }(),
  ]);
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => ScheduleProvider()..loadData()),
        ChangeNotifierProxyProvider<ScheduleProvider, WorkspaceProvider>(
          create: (_) => WorkspaceProvider(),
          update: (_, schedule, workspace) {
            final ws = workspace ?? WorkspaceProvider();
            if (schedule.initialized) {
              ws.syncFromSchedule(schedule.activeSetId, schedule.dataRevision);
            }
            return ws;
          },
        ),
        ChangeNotifierProvider(create: (_) => AiChatProvider()..init()),
        ChangeNotifierProvider.value(value: settings),
        ChangeNotifierProxyProvider<SettingsProvider, CloudSyncProvider>(
          create: (_) => cloudSync,
          update: (_, s, cloud) {
            final c = cloud ?? cloudSync;
            c.updateServerConfig(
              supabaseUrl: s.supabaseUrl,
              supabaseAnonKey: s.supabaseAnonKey,
            );
            return c;
          },
        ),
      ],
      child: const ScheduleApp(),
    ),
  );
}

/// 桌面小部件背景回调
/// 由 WorkManager 触发，运行在独立 isolate 中
/// 重新初始化数据库并同步最新数据到 Widget
@pragma('vm:entry-point')
Future<void> backgroundCallback(Uri? uri) async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    // 在独立 isolate 中需要重新初始化数据库连接
    final db = DatabaseService();

    // 读取当前活跃课表集 ID（由 ScheduleProvider 同步写入）
    final prefs = await SharedPreferences.getInstance();
    final activeSetId = prefs.getString('activeSetId') ?? defaultSetId;

    final scheduleSets = await db.getScheduleSets();

    if (scheduleSets.isEmpty) return;

    // 找到当前活跃集的学期开始日期
    final activeSet = scheduleSets.firstWhere(
      (s) => s.id == activeSetId,
      orElse: () => scheduleSets.first,
    );
    if (activeSet.id != activeSetId) {
      await prefs.setString('activeSetId', activeSet.id);
    }
    final courses = await db.getCoursesBySet(activeSet.id);
    final timeSlots = await db.getTimeSlots(semesterId: activeSet.id);
    final today = DateTime.now().weekday;
    final currentWeek = calculateCurrentTeachingWeek(activeSet.semesterStart);

    // 过滤今日课程
    final todayCourses = courses.where((c) {
      if (c.day != today) return false;
      if (currentWeek == null || !c.isActiveInWeek(currentWeek)) return false;
      return true;
    }).toList()..sort((a, b) => a.startPeriod.compareTo(b.startPeriod));

    // 同步学期开始日期与桌面小部件（确保后台 isolate 同步后周次计算与主应用一致）
    await WidgetService.syncSemesterStart(activeSet.semesterStart);
    await WidgetService.syncAllCourses(courses, timeSlots);
    await WidgetService.syncTodayCourses(todayCourses, timeSlots);
    await WidgetService.updateAll();
  } catch (e) {
    // 背景回调错误不影响主功能，仅记录日志
    debugPrint('backgroundCallback error: $e');
  }
}

class ScheduleApp extends StatefulWidget {
  const ScheduleApp({super.key});

  @override
  State<ScheduleApp> createState() => _ScheduleAppState();
}

class _ScheduleAppState extends State<ScheduleApp> {
  AppFontPreset? _lastFontPreset;

  @override
  Widget build(BuildContext context) {
    return Consumer<SettingsProvider>(
      builder: (context, settings, _) {
        // 切换字体预设时跳过 AnimatedTheme 整树逐帧重绘（否则 TextStyle.lerp 会在 t=0.5 处卡顿跳变）；
        // 仅切换明暗模式/强调色时启用利落 140ms 渐变。
        final fontChanged =
            _lastFontPreset != null && _lastFontPreset != settings.fontPreset;
        _lastFontPreset = settings.fontPreset;

        return MaterialApp(
          title: '简课表',
          debugShowCheckedModeBanner: false,
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          themeMode: settings.themeMode,
          theme: buildLightTheme(
            settings.seedColor,
            fontPreset: settings.fontPreset,
          ),
          darkTheme: buildDarkTheme(
            settings.seedColor,
            fontPreset: settings.fontPreset,
          ),
          themeAnimationDuration:
              (fontChanged ||
                  WidgetsBinding
                      .instance
                      .platformDispatcher
                      .accessibilityFeatures
                      .disableAnimations)
              ? Duration.zero
              : AppMotion.themeSwitchDuration,
          themeAnimationCurve: AppMotion.defaultEffectsCurve,
          home: const HomePage(),
        );
      },
    );
  }
}
