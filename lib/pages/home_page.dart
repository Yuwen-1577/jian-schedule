import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/ai/ai_action_plan.dart';
import '../providers/ai_chat_provider.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/database_service.dart';
import '../services/document_extract_service.dart';
import '../services/notification_service.dart';
import '../services/platform_share_service.dart';
import '../services/server_contracts.dart';
import '../services/wakeup_bin_import_helper.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import '../widgets/app_toast.dart';
import '../widgets/create_subject_dialog.dart';
import '../widgets/desktop_command_palette.dart';
import '../widgets/desktop_window_bar.dart';
import '../widgets/motion_widgets.dart';
import '../widgets/quick_ai_overlay.dart';
import '../widgets/sync_conflicts_dialog.dart';
import 'ai/ai_chat_page.dart';
import 'course_edit_page.dart';
import 'desktop/desktop_settings_view.dart';
import 'schedule_page.dart';
import 'settings_page.dart';
import 'workspace/account_auth_dialog.dart';
import 'workspace/subject_space_view.dart';
import 'workspace/subjects_hub_page.dart';
import 'workspace/today_workspace_page.dart';

/// 双端架构总入口：
/// - Android 手机 (`< 840px`)：四栏底部导航（今日 / 课表 / 课程 / AI）+ 页面内快捷 AI 悬浮指令；
/// - Windows 横屏 (`>= 840px`)：Claude Desktop / Linear 风格常驻 220px 侧栏 + 右侧全功能工作区
///   （今日 / 周课表 / 课程空间 / AI 助手 / 设置均在壳内无闪烁切换，支持 Ctrl+1/2/3/4、Ctrl+J 与 Ctrl+, 快捷键）。
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    this.gatewayOverride,
    this.dbOverride,
    this.forceSemesterOnboarding = false,
  });

  final AiGateway? gatewayOverride;
  final DatabaseService? dbOverride;

  /// 仅用于自动化测试验证首次启动学期引导；生产环境自动按持久化标记与空课表条件触发。
  @visibleForTesting
  final bool forceSemesterOnboarding;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  // 0: 今日总览, 1: 周课表, 2: 课程空间, 3: AI 助手, 4: 桌面壳内设置（仅宽屏使用）
  int _currentIndex = 1;
  int _lastWorkspaceIndex = 1;
  DesktopSettingsTab _settingsTab = DesktopSettingsTab.general;
  bool _showQuickAiOverlay = false;

  AiChatProvider? _ownedFallbackAiChat;
  StreamSubscription<List<String>>? _dropFilesSub;
  StreamSubscription<IncomingSharePayload>? _shareSub;
  StreamSubscription<String>? _notificationTapSub;
  ScheduleProvider? _boundSchedule;
  WorkspaceProvider? _boundWorkspace;
  CloudSyncProvider? _boundCloud;
  int _suppressAutoSyncDepth = 0;
  bool? _lastAppliedDarkMode;
  bool _onboardingPromptScheduled = false;

  AiChatProvider _resolveAiChatProvider(BuildContext context) {
    try {
      return Provider.of<AiChatProvider>(context, listen: false);
    } on ProviderNotFoundException {
      return _ownedFallbackAiChat ??= AiChatProvider(
        db: widget.dbOverride,
        gatewayOverride: widget.gatewayOverride,
        lazyInit: true,
      );
    }
  }

  // UI-02：等待异步 SQLite 重载全部完成后再释放防重入计数器，杜绝合并回刷触发 4 秒同步风暴
  Future<void> _reloadAfterCloudMergeAsync() async {
    if (!mounted) return;
    _suppressAutoSyncDepth++;
    try {
      await Future.wait([
        if (_boundSchedule != null) _boundSchedule!.loadData(),
        if (_boundWorkspace != null) _boundWorkspace!.refresh(),
      ]);
    } finally {
      if (_suppressAutoSyncDepth > 0) {
        _suppressAutoSyncDepth--;
      }
    }
  }

  void _reloadAfterCloudMerge() {
    unawaited(_reloadAfterCloudMergeAsync());
  }

  void _onLocalProviderChanged() {
    if (!mounted || _suppressAutoSyncDepth > 0) return;
    final cloud = _boundCloud;
    if (cloud == null || !cloud.isLoggedIn || !cloud.isServerConfigured) return;
    unawaited(
      cloud.onLocalWorkspaceChanged(onDataMerged: _reloadAfterCloudMerge),
    );
  }

  void _attachCloudAutoSync() {
    if (!mounted) return;
    try {
      _boundCloud = Provider.of<CloudSyncProvider>(context, listen: false);
    } on ProviderNotFoundException {
      _boundCloud = null;
    }
    try {
      _boundSchedule = Provider.of<ScheduleProvider>(context, listen: false);
    } on ProviderNotFoundException {
      _boundSchedule = null;
    }
    try {
      _boundWorkspace = Provider.of<WorkspaceProvider>(context, listen: false);
    } on ProviderNotFoundException {
      _boundWorkspace = null;
    }

    _boundSchedule?.addListener(_onLocalProviderChanged);
    _boundWorkspace?.addListener(_onLocalProviderChanged);

    final cloud = _boundCloud;
    if (cloud != null) {
      cloud.bindAutoSyncRefresh(_reloadAfterCloudMerge);
      if (cloud.isLoggedIn && cloud.isServerConfigured) {
        unawaited(
          cloud.syncIfDue(
            minInterval: Duration.zero,
            onDataMerged: _reloadAfterCloudMerge,
          ),
        );
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(_handleAppResumed());
    }
  }

  Future<void> _handleAppResumed() async {
    if (!mounted) return;
    if (NotificationService.isSupportedPlatform &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      await NotificationService().refreshLocalTimezone();
    }
    if (!mounted) return;
    _boundSchedule?.refreshOnResume();
    unawaited(_boundWorkspace?.reconcileTaskReminders(force: true));

    final cloud = _boundCloud;
    if (cloud != null && cloud.isLoggedIn && cloud.isServerConfigured) {
      unawaited(
        cloud.syncIfDue(
          minInterval: const Duration(minutes: 3),
          onDataMerged: _reloadAfterCloudMerge,
        ),
      );
    }
  }

  Future<void> _initDeferredMobileNotifications() async {
    if (!NotificationService.isSupportedPlatform ||
        NotificationService.isWindowsDesktop ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    try {
      final ok = await NotificationService().initialize(
        requestPermissionsImmediately: false,
      );
      if (!mounted) return;
      if (ok) {
        _boundSchedule?.refreshOnResume(rescheduleNotifications: true);
        unawaited(_boundWorkspace?.reconcileTaskReminders(force: true));
      }
      final launchPayload = await NotificationService()
          .takeInitialLaunchPayload();
      if (mounted && launchPayload != null) {
        _handleNotificationTapPayload(launchPayload);
      }
    } catch (e) {
      debugPrint('Deferred mobile NotificationService init failed: $e');
    }
  }

  void _handleNotificationTapPayload(String payload) {
    if (!mounted) return;
    final trimmed = payload.trim();
    if (trimmed.isEmpty || trimmed == 'test:ping') return;
    if (trimmed.startsWith('task:')) {
      final taskId = trimmed.substring(5);
      setState(() {
        _showQuickAiOverlay = false;
        _currentIndex = 0;
        _lastWorkspaceIndex = 0;
      });
      final tasks = _boundWorkspace?.tasks ?? const [];
      for (final t in tasks) {
        if (t.id == taskId) {
          AppToast.show(context, '已定位至待办「${t.title}」');
          return;
        }
      }
      return;
    }
    // 课程提醒 payload 为 courseId：切回课表并定位当前教学周
    setState(() {
      _showQuickAiOverlay = false;
      _currentIndex = 1;
      _lastWorkspaceIndex = 1;
    });
    _boundSchedule?.recalculateWeek();
    final courses = _boundSchedule?.courses ?? const [];
    for (final c in courses) {
      if (c.id == trimmed) {
        AppToast.show(
          context,
          '即将上课：${c.name}${c.room.isNotEmpty ? ' · ${c.room}' : ''}',
        );
        return;
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _dropFilesSub = DesktopWindowService.instance.onFilesDropped.listen((paths) {
      if (!mounted || paths.isEmpty) return;
      _openAiAssistant(
        isDesktop: isDesktopLayout(MediaQuery.sizeOf(context).width),
        initialFilePaths: paths,
      );
    });
    _shareSub = PlatformShareService.instance.onShare.listen((payload) {
      if (!mounted || payload.isEmpty) return;
      _openAiAssistant(
        isDesktop: isDesktopLayout(MediaQuery.sizeOf(context).width),
        initialFilePaths: payload.filePaths,
        initialPrompt: payload.text,
      );
    });
    _notificationTapSub = NotificationService().tapStream.listen(
      _handleNotificationTapPayload,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      _attachCloudAutoSync();
      unawaited(_initDeferredMobileNotifications());
      final initial = await PlatformShareService.instance
          .consumeInitialPayload();
      if (!mounted || initial == null || initial.isEmpty) return;
      _openAiAssistant(
        isDesktop: isDesktopLayout(MediaQuery.sizeOf(context).width),
        initialFilePaths: initial.filePaths,
        initialPrompt: initial.text,
      );
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _boundSchedule?.removeListener(_onLocalProviderChanged);
    _boundWorkspace?.removeListener(_onLocalProviderChanged);
    _boundCloud?.bindAutoSyncRefresh(null);
    _boundCloud?.cancelPendingAutoSync();
    _dropFilesSub?.cancel();
    _shareSub?.cancel();
    _notificationTapSub?.cancel();
    _ownedFallbackAiChat?.dispose();
    super.dispose();
  }

  void _selectDesktopTab(int index) {
    setState(() {
      _showQuickAiOverlay = false;
      if (index != 4) _lastWorkspaceIndex = index;
      _currentIndex = index;
    });
  }

  void _openDesktopSettings([
    DesktopSettingsTab tab = DesktopSettingsTab.general,
  ]) {
    setState(() {
      _showQuickAiOverlay = false;
      if (_currentIndex != 4) _lastWorkspaceIndex = _currentIndex;
      _settingsTab = tab;
      _currentIndex = 4;
    });
  }

  Future<void> _openAiAssistant({
    required bool isDesktop,
    List<String> initialFilePaths = const [],
    String initialPrompt = '',
    AiWorkflowKind? initialWorkflow,
  }) async {
    final chat = _resolveAiChatProvider(context);
    final settings = context.read<SettingsProvider>();

    if (!chat.initialized && !chat.lazyInit) {
      await chat.init();
    }
    if (!mounted) return;

    // 绝不静默中止正在流式生成的 AI 回复或丢弃可重试的对话线程
    if (initialWorkflow != null) {
      chat.setSelectedWorkflow(initialWorkflow);
    }

    final trimmedPrompt = initialPrompt.trim();
    if (trimmedPrompt.isNotEmpty) {
      final current = chat.draftPrompt.trim();
      chat.setDraftPrompt(
        current.isEmpty ? trimmedPrompt : '$current\n$trimmedPrompt',
      );
    }

    if (initialFilePaths.isNotEmpty) {
      final existingPaths = chat.draftAttachments
          .map((a) => a.path)
          .whereType<String>()
          .toSet();
      final extracted = <AiAttachment>[];
      for (final path in initialFilePaths) {
        if (existingPaths.contains(path)) continue;
        extracted.add(
          await DocumentExtractService.extractFromFile(
            path,
            routeMode: settings.aiRouteMode,
          ),
        );
      }
      if (!mounted) return;
      if (extracted.isNotEmpty) {
        chat.addDraftAttachments(extracted);
      }
    }

    if (!mounted) return;
    setState(() {
      _showQuickAiOverlay = false;
      _lastWorkspaceIndex = 3;
      _currentIndex = 3;
    });
  }

  void _openCommandPalette() {
    // UI-01：按当前实时视口区分桌面/移动端路由回调，修复窄屏/手机命令面板跳设置/课程/AI 失效问题
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    DesktopCommandPalette.show(
      context,
      onSelectTab: (idx) {
        if (wide) {
          _selectDesktopTab(idx);
          return;
        }
        if (idx == 4) {
          Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const SettingsPage()),
          );
          return;
        }
        setState(() {
          _showQuickAiOverlay = false;
          _lastWorkspaceIndex = idx.clamp(0, 3);
          _currentIndex = idx.clamp(0, 3);
        });
      },
      onSelectSubject: (id) => _openSubjectFromAnywhere(id, isDesktop: wide),
      onOpenSettingsTab: (tab) {
        if (wide) {
          _openDesktopSettings(tab);
        } else {
          Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => SettingsPage(initialTab: tab)),
          );
        }
      },
      onOpenAiAssistant: (prompt) => _openAiAssistant(
        isDesktop: wide,
        initialPrompt: prompt,
      ),
    );
  }

  void _openSubjectFromAnywhere(String subjectId, {required bool isDesktop}) {
    final ws = context.read<WorkspaceProvider>();
    ws.selectSubject(subjectId);
    if (isDesktop) {
      _selectDesktopTab(2);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SubjectSpacePage(subjectId: subjectId),
        ),
      );
    }
  }

  Future<void> _showQuickCreateSubject(BuildContext context) async {
    final created = await CreateSubjectDialog.show(context);
    if (created != null && context.mounted) {
      _openSubjectFromAnywhere(created.id, isDesktop: true);
    }
  }

  String _quickOverlayContextLabel(WorkspaceProvider ws, int tabIndex) {
    return switch (tabIndex) {
      0 => '当前页：今日总览',
      1 => '当前页：周课表',
      2 =>
        ws.selectedSubjectId != null &&
                ws.findSummaryById(ws.selectedSubjectId) != null
            ? '当前课程：${ws.findSummaryById(ws.selectedSubjectId)!.subject.name}'
            : '当前页：课程空间',
      _ => '当前页：工作台',
    };
  }

  void _maybePromptSemesterOnboarding(
    ScheduleProvider? schedule,
    SettingsProvider? settings,
  ) {
    if (_onboardingPromptScheduled || !mounted) return;
    if (schedule == null || settings == null) return;
    if (!schedule.initialized || !settings.initialized) return;
    if (Platform.environment.containsKey('FLUTTER_TEST') &&
        !widget.forceSemesterOnboarding) {
      return;
    }
    if (settings.semesterStartConfirmed) {
      _onboardingPromptScheduled = true;
      return;
    }
    // 已有课程或多学期的老用户直接静默标记已确认，绝不打扰升级体验
    if (schedule.courses.isNotEmpty || schedule.scheduleSets.length > 1) {
      _onboardingPromptScheduled = true;
      unawaited(settings.markSemesterStartConfirmed(true));
      return;
    }
    _onboardingPromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_showSemesterOnboardingDialog(schedule, settings));
    });
  }

  Future<void> _showSemesterOnboardingDialog(
    ScheduleProvider schedule,
    SettingsProvider settings,
  ) async {
    var selectedMonday = normalizeSemesterStart(schedule.semesterStart);
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final cs = Theme.of(ctx).colorScheme;
          final wsColors = WorkspaceColors.of(ctx);
          final semesterMaxWeeks = schedule.maxWeeks.clamp(1, maxWeekCount);
          final rawCalcWeek = calculateCurrentTeachingWeek(selectedMonday);
          final calcWeek =
              (rawCalcWeek != null && rawCalcWeek <= semesterMaxWeeks)
              ? rawCalcWeek
              : null;
          final weekHint = calcWeek != null
              ? '按此开学日，今天属于第 $calcWeek 周'
              : (DateTime.now().isBefore(selectedMonday)
                    ? '按此开学日，当前尚未开学'
                    : '按此开学日，已超过本学期 $semesterMaxWeeks 周');
          return AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.calendar_today_outlined, size: 20),
                SizedBox(width: 8),
                Expanded(child: Text('确认本学期第一教学周周一')),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '当前教学周、单双周课程与课前提醒均以此日期为基准。若在学期中途安装，请先设为实际开学周的周一。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Material(
                    color: wsColors.sidebarBg,
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () async {
                        final picked = await showDatePicker(
                          context: ctx,
                          initialDate: selectedMonday,
                          firstDate: DateTime(2020),
                          lastDate: DateTime(2035),
                        );
                        if (picked != null) {
                          setDialogState(() {
                            selectedMonday = normalizeSemesterStart(picked);
                          });
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.event_outlined,
                              size: 20,
                              color: cs.primary,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${selectedMonday.year} 年 ${selectedMonday.month} 月 ${selectedMonday.day} 日（周一）',
                                    style: const TextStyle(
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    weekHint,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: cs.primary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Text(
                              '修改',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'import_bin'),
                child: const Text('导入 WakeUp (.bin)'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, 'confirm'),
                child: const Text('确认使用'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted) return;
    await settings.markSemesterStartConfirmed(true);
    if (!mounted) return;
    if (action == 'import_bin') {
      await WakeupBinImportHelper.importFromWakeupBin(context, schedule);
      return;
    }
    if (selectedMonday != normalizeSemesterStart(schedule.semesterStart)) {
      await schedule.setSemesterStart(selectedMonday);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ws = context.watch<WorkspaceProvider>();
    final pendingTasks = ws.pendingTaskCount;
    ScheduleProvider? watchedSchedule;
    SettingsProvider? watchedSettings;
    try {
      watchedSchedule = context.watch<ScheduleProvider>();
    } on ProviderNotFoundException {
      watchedSchedule = null;
    }
    try {
      watchedSettings = context.watch<SettingsProvider>();
    } on ProviderNotFoundException {
      watchedSettings = null;
    }
    _maybePromptSemesterOnboarding(watchedSchedule, watchedSettings);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (_lastAppliedDarkMode != isDark) {
      _lastAppliedDarkMode = isDark;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          DesktopWindowService.instance.setDarkMode(isDark);
        }
      });
    }

    // 仅检测祖先是否已注入 AiChatProvider，绝不 listen（否则 AI 每吐一个 token 都会触发整个根壳重绘！）
    var hasAncestorChat = true;
    try {
      Provider.of<AiChatProvider>(context, listen: false);
    } on ProviderNotFoundException {
      hasAncestorChat = false;
    }

    final shell = LayoutBuilder(
      builder: (context, constraints) {
        final wide = isDesktopSize(constraints.biggest);
        final mobileIndex = _currentIndex > 3 ? _lastWorkspaceIndex : _currentIndex;
        final activeTabIndex = wide ? _currentIndex : mobileIndex;
        final showQuickAiFab = activeTabIndex < 3;
        final overlayContextLabel = _quickOverlayContextLabel(ws, activeTabIndex);

        if (wide) {
          return CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.digit1, control: true):
                  () => _selectDesktopTab(0),
              const SingleActivator(LogicalKeyboardKey.digit2, control: true):
                  () => _selectDesktopTab(1),
              const SingleActivator(LogicalKeyboardKey.digit3, control: true):
                  () => _selectDesktopTab(2),
              const SingleActivator(LogicalKeyboardKey.digit4, control: true):
                  () => _selectDesktopTab(3),
              const SingleActivator(LogicalKeyboardKey.comma, control: true):
                  () => _openDesktopSettings(),
              const SingleActivator(LogicalKeyboardKey.keyK, control: true):
                  _openCommandPalette,
              const SingleActivator(LogicalKeyboardKey.keyJ, control: true):
                  () => _openAiAssistant(isDesktop: true),
              const SingleActivator(LogicalKeyboardKey.keyN, control: true):
                  () => CourseEditBottomSheet.show(context),
              const SingleActivator(
                LogicalKeyboardKey.bracketLeft,
                control: true,
              ): () {
                if (_currentIndex == 1 && _boundSchedule != null) {
                  final w = _boundSchedule!.viewedWeek;
                  if (w > 1) _boundSchedule!.setWeek(w - 1);
                }
              },
              const SingleActivator(
                LogicalKeyboardKey.bracketRight,
                control: true,
              ): () {
                if (_currentIndex == 1 && _boundSchedule != null) {
                  final w = _boundSchedule!.viewedWeek;
                  final maxW = _boundSchedule!.maxWeeks.clamp(1, maxWeekCount);
                  if (w < maxW) _boundSchedule!.setWeek(w + 1);
                }
              },
              const SingleActivator(LogicalKeyboardKey.keyT, control: true): () {
                if (_currentIndex == 1 && _boundSchedule != null) {
                  final actual = _boundSchedule!.actualTeachingWeek;
                  final maxW = _boundSchedule!.maxWeeks.clamp(1, maxWeekCount);
                  if (actual != null && actual <= maxW) {
                    _boundSchedule!.setWeek(actual);
                  }
                }
              },
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (_showQuickAiOverlay) {
                  setState(() => _showQuickAiOverlay = false);
                } else if (_currentIndex == 4) {
                  _selectDesktopTab(_lastWorkspaceIndex);
                }
              },
            },
            child: Focus(
              autofocus: true,
              child: Scaffold(
                body: SafeArea(
                  child: Stack(
                    children: [
                      ExcludeFocus(
                        excluding: showQuickAiFab && _showQuickAiOverlay,
                        child: ExcludeSemantics(
                          excluding: showQuickAiFab && _showQuickAiOverlay,
                          child: Row(
                            children: [
                              _DesktopSidebar(
                                currentIndex: _currentIndex,
                                pendingTaskCount: pendingTasks,
                                onSelectTab: (index) {
                                  if (index == 2 && _currentIndex == 2) {
                                    ws.selectSubject(null);
                                  }
                                  _selectDesktopTab(index);
                                },
                                onSelectSubject: (id) =>
                                    _openSubjectFromAnywhere(
                                      id,
                                      isDesktop: true,
                                    ),
                                onCreateSubject: () =>
                                    _showQuickCreateSubject(context),
                                onOpenCommandPalette: _openCommandPalette,
                                onOpenSettings: () => _openDesktopSettings(),
                                onOpenSettingsTab: (tab) =>
                                    _openDesktopSettings(tab),
                                onDataMerged: _reloadAfterCloudMerge,
                              ),
                              VerticalDivider(
                                width: 1,
                                color: WorkspaceColors.of(context).subtleBorder,
                              ),
                              Expanded(
                                child: FadeThroughIndexedStack(
                                  index: _currentIndex,
                                  children: [
                                    TodayWorkspacePage(
                                      onOpenSubject: (id) =>
                                          _openSubjectFromAnywhere(
                                            id,
                                            isDesktop: true,
                                          ),
                                      onOpenSchedule: () =>
                                          _selectDesktopTab(1),
                                      onOpenAiAssistant: () =>
                                          _openAiAssistant(isDesktop: true),
                                      onOpenCommandPalette: _openCommandPalette,
                                    ),
                                    SchedulePage(
                                      onOpenSubject: (id) =>
                                          _openSubjectFromAnywhere(
                                            id,
                                            isDesktop: true,
                                          ),
                                      onOpenSettingsTab: (tab) =>
                                          _openDesktopSettings(tab),
                                      onOpenAiAssistant: () =>
                                          _openAiAssistant(isDesktop: true),
                                    ),
                                    SubjectsHubPage(
                                      onOpenAiAssistant: () =>
                                          _openAiAssistant(isDesktop: true),
                                    ),
                                    AiChatPage(
                                      gatewayOverride: widget.gatewayOverride,
                                      dbOverride: widget.dbOverride,
                                      onOpenAiSettings: () =>
                                          _openDesktopSettings(
                                            DesktopSettingsTab.ai,
                                          ),
                                      onOpenSubject: (id) =>
                                          _openSubjectFromAnywhere(
                                            id,
                                            isDesktop: true,
                                          ),
                                    ),
                                    DesktopSettingsView(
                                      initialTab: _settingsTab,
                                      onClose: () => _selectDesktopTab(
                                        _lastWorkspaceIndex,
                                      ),
                                      onOpenAiAssistant: () => _openAiAssistant(
                                        isDesktop: true,
                                        initialPrompt:
                                            '请帮我解析我上传的课表文件（.xlsx / .pdf / 截图），提取全部排课并生成确认草案。',
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (showQuickAiFab && !_showQuickAiOverlay)
                        Positioned(
                          right: 20,
                          bottom: 20,
                          child: _QuickAiCornerButton(
                            compactMobile: false,
                            onTap: () =>
                                setState(() => _showQuickAiOverlay = true),
                          ),
                        ),
                      Positioned.fill(
                        child: IgnorePointer(
                          ignoring: !(showQuickAiFab && _showQuickAiOverlay),
                          child: ExpressiveOverlayTransition(
                            visible: showQuickAiFab && _showQuickAiOverlay,
                            alignment: Alignment.bottomRight,
                            child: QuickAiCommandOverlay(
                              key: const ValueKey('desktop_quick_ai_overlay'),
                              contextLabel: overlayContextLabel,
                              gatewayOverride: widget.gatewayOverride,
                              dbOverride: widget.dbOverride,
                              onClose: () =>
                                  setState(() => _showQuickAiOverlay = false),
                              onJumpToFullAi: () => _selectDesktopTab(3),
                              onOpenAiSettings: () =>
                                  _openDesktopSettings(DesktopSettingsTab.ai),
                              onOpenSubject: (id) {
                                setState(() => _showQuickAiOverlay = false);
                                _openSubjectFromAnywhere(id, isDesktop: true);
                              },
                            ),
                          ),
                        ),
                      ),
                    // Windows 全局文件拖放虚线遮罩（松手即切到 AI 助手并导入）
                    ValueListenableBuilder<bool>(
                      valueListenable: DesktopWindowService.instance.isFileDragging,
                      builder: (context, dragging, _) {
                        if (!dragging) return const SizedBox.shrink();
                        final cs = Theme.of(context).colorScheme;
                        return Positioned.fill(
                          child: IgnorePointer(
                            child: Container(
                              color: cs.surface.withValues(alpha: 0.86),
                              padding: const EdgeInsets.all(28),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.07),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: cs.primary,
                                    width: 2,
                                  ),
                                ),
                                child: Center(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.auto_awesome,
                                        size: 40,
                                        color: cs.primary,
                                      ),
                                      const SizedBox(height: 12),
                                      Text(
                                        '松开以交给 AI 助手解析',
                                        style: AppTypography.uiStyle(
                                          fontSize: 18,
                                          fontWeight: FontWeight.w700,
                                          color: cs.onSurface,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        '支持课程大纲 (PDF/DOCX)、课件 (PPTX)、表格 (XLSX)、笔记 (MD/TXT) 或课表/通知截图',
                                        style: AppTypography.uiStyle(
                                          fontSize: 13,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
                ),
              ),
            ),
          );
        }

        // Android 手机端（或 Windows 窗口拉窄预览手机态时自动补齐 32px 可拖拽标题栏与桌面核心快捷键）
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyK, control: true):
                _openCommandPalette,
            const SingleActivator(LogicalKeyboardKey.comma, control: true): () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SettingsPage()),
              );
            },
            const SingleActivator(LogicalKeyboardKey.keyN, control: true): () =>
                CourseEditBottomSheet.show(context),
          },
          child: PopScope(
            canPop: !(showQuickAiFab && _showQuickAiOverlay),
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && _showQuickAiOverlay) {
                setState(() => _showQuickAiOverlay = false);
              }
            },
            child: Scaffold(
            body: _MobileShellBody(
              onRelogin: () => AccountAuthDialog.show(
                context,
                onOpenServerSettings: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const SettingsPage(
                      initialTab: DesktopSettingsTab.ai,
                    ),
                  ),
                ),
              ),
              onDataMerged: _reloadAfterCloudMerge,
              child: Stack(
                children: [
                  ExcludeFocus(
                    excluding: showQuickAiFab && _showQuickAiOverlay,
                    child: ExcludeSemantics(
                      excluding: showQuickAiFab && _showQuickAiOverlay,
                      child: FadeThroughIndexedStack(
                        index: mobileIndex,
                        children: [
                          TodayWorkspacePage(
                            onOpenSubject: (id) => _openSubjectFromAnywhere(
                              id,
                              isDesktop: false,
                            ),
                            onOpenSchedule: () => setState(() {
                              _showQuickAiOverlay = false;
                              _lastWorkspaceIndex = 1;
                              _currentIndex = 1;
                            }),
                            onOpenAiAssistant: () =>
                                _openAiAssistant(isDesktop: false),
                            onOpenCommandPalette: _openCommandPalette,
                          ),
                          SchedulePage(
                            onOpenSubject: (id) => _openSubjectFromAnywhere(
                              id,
                              isDesktop: false,
                            ),
                            onOpenAiAssistant: () =>
                                _openAiAssistant(isDesktop: false),
                            onOpenCommandPalette: _openCommandPalette,
                          ),
                          SubjectsHubPage(
                            onOpenAiAssistant: () =>
                                _openAiAssistant(isDesktop: false),
                          ),
                          AiChatPage(
                            gatewayOverride: widget.gatewayOverride,
                            dbOverride: widget.dbOverride,
                            onOpenAiSettings: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => const SettingsPage(
                                  initialTab: DesktopSettingsTab.ai,
                                ),
                              ),
                            ),
                            onOpenSubject: (id) => _openSubjectFromAnywhere(
                              id,
                              isDesktop: false,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (showQuickAiFab && !_showQuickAiOverlay)
                    Positioned(
                      right: 14,
                      bottom: 14,
                      child: _QuickAiCornerButton(
                        compactMobile: true,
                        onTap: () => setState(() => _showQuickAiOverlay = true),
                      ),
                    ),
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: !(showQuickAiFab && _showQuickAiOverlay),
                      child: ExpressiveOverlayTransition(
                        visible: showQuickAiFab && _showQuickAiOverlay,
                        alignment: Alignment.bottomRight,
                        child: QuickAiCommandOverlay(
                          key: const ValueKey('mobile_quick_ai_overlay'),
                          contextLabel: overlayContextLabel,
                          gatewayOverride: widget.gatewayOverride,
                          dbOverride: widget.dbOverride,
                          onClose: () =>
                              setState(() => _showQuickAiOverlay = false),
                          onJumpToFullAi: () => setState(() {
                            _showQuickAiOverlay = false;
                            _lastWorkspaceIndex = 3;
                            _currentIndex = 3;
                          }),
                          onOpenAiSettings: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const SettingsPage(
                                initialTab: DesktopSettingsTab.ai,
                              ),
                            ),
                          ),
                          onOpenSubject: (id) {
                            setState(() => _showQuickAiOverlay = false);
                            _openSubjectFromAnywhere(id, isDesktop: false);
                          },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            bottomNavigationBar: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: WorkspaceColors.of(context).subtleBorder,
                    width: 0.75,
                  ),
                ),
              ),
              child: NavigationBar(
                selectedIndex: mobileIndex,
                onDestinationSelected: (index) => setState(() {
                  _showQuickAiOverlay = false;
                  _lastWorkspaceIndex = index;
                  _currentIndex = index;
                }),
                destinations: [
                  NavigationDestination(
                    icon: Badge(
                      isLabelVisible: pendingTasks > 0,
                      label: Text('$pendingTasks'),
                      child: const Icon(Icons.wb_sunny_outlined),
                    ),
                    selectedIcon: Badge(
                      isLabelVisible: pendingTasks > 0,
                      label: Text('$pendingTasks'),
                      child: const Icon(Icons.wb_sunny),
                    ),
                    label: '今日',
                  ),
                  const NavigationDestination(
                    icon: Icon(Icons.calendar_view_week_outlined),
                    selectedIcon: Icon(Icons.calendar_view_week),
                    label: '课表',
                  ),
                  const NavigationDestination(
                    icon: Icon(Icons.auto_stories_outlined),
                    selectedIcon: Icon(Icons.auto_stories),
                    label: '课程',
                  ),
                  const NavigationDestination(
                    icon: Icon(Icons.auto_awesome_outlined),
                    selectedIcon: Icon(Icons.auto_awesome),
                    label: 'AI',
                  ),
                ],
              ),
            ),
          ),
        ),
        );
      },
    );

    if (!hasAncestorChat) {
      final fallback = _ownedFallbackAiChat ??= AiChatProvider(
        db: widget.dbOverride,
        gatewayOverride: widget.gatewayOverride,
        lazyInit: true,
      );
      return ChangeNotifierProvider<AiChatProvider>.value(
        value: fallback,
        child: shell,
      );
    }
    return shell;
  }
}

class _MobileShellBody extends StatefulWidget {
  const _MobileShellBody({
    required this.child,
    required this.onRelogin,
    required this.onDataMerged,
  });

  final Widget child;
  final VoidCallback onRelogin;
  final VoidCallback onDataMerged;

  @override
  State<_MobileShellBody> createState() => _MobileShellBodyState();
}

class _MobileShellBodyState extends State<_MobileShellBody> {
  String? _dismissedIssueKey;
  bool _retrying = false;

  @override
  Widget build(BuildContext context) {
    CloudSyncProvider? cloud;
    try {
      cloud = context.watch<CloudSyncProvider>();
    } on ProviderNotFoundException {
      cloud = null;
    }

    final hasErrorIssue =
        cloud != null &&
        cloud.isServerConfigured &&
        (cloud.isSessionExpired || cloud.status == CloudSyncStatus.error);
    final hasConflictIssue =
        !hasErrorIssue &&
        cloud != null &&
        cloud.isServerConfigured &&
        cloud.hasConflicts;
    final hasIssue = hasErrorIssue || hasConflictIssue;
    final isExpired = cloud?.isSessionExpired ?? false;
    final issueKey = !hasIssue
        ? null
        : isExpired
        ? 'expired'
        : hasErrorIssue
        ? 'error:${cloud.lastError ?? ''}'
        : 'conflicts:${cloud.conflictCount}';
    if (!hasIssue) {
      _dismissedIssueKey = null;
    }
    final showBanner =
        hasIssue && issueKey != null && _dismissedIssueKey != issueKey;

    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final bannerAccent = hasConflictIssue ? ws.exam : ws.urgent;

    return Column(
      children: [
        const CompactWindowsFallbackTitleBar(),
        if (showBanner)
          SafeArea(
            bottom: false,
            child: Semantics(
              liveRegion: true,
              child: Material(
                color: bannerAccent.withValues(alpha: 0.12),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: bannerAccent.withValues(alpha: 0.3),
                        width: 0.75,
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        hasConflictIssue
                            ? Icons.compare_arrows_rounded
                            : isExpired
                            ? Icons.lock_clock_outlined
                            : Icons.cloud_off_outlined,
                        size: 16,
                        color: bannerAccent,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          hasConflictIssue
                              ? '发现 ${cloud.conflictCount} 条多端同步冲突'
                              : isExpired
                              ? '云端登录已过期'
                              : '云同步异常',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TextButton(
                        onPressed: _retrying
                            ? null
                            : () async {
                                if (hasConflictIssue) {
                                  await SyncConflictsDialog.show(context);
                                  return;
                                }
                                if (isExpired) {
                                  widget.onRelogin();
                                  return;
                                }
                                setState(() => _retrying = true);
                                try {
                                  await cloud!.syncNow(
                                    onDataMerged: widget.onDataMerged,
                                  );
                                  if (context.mounted) {
                                    AppToast.show(context, '云同步已恢复');
                                  }
                                } catch (e) {
                                  if (context.mounted) {
                                    AppToast.show(
                                      context,
                                      '重试同步失败：$e',
                                      isError: true,
                                    );
                                  }
                                } finally {
                                  if (mounted) {
                                    setState(() => _retrying = false);
                                  }
                                }
                              },
                        style: TextButton.styleFrom(
                          foregroundColor: bannerAccent,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: Text(
                          hasConflictIssue
                              ? '查看处理'
                              : isExpired
                              ? '重新登录'
                              : (_retrying ? '重试中…' : '重试'),
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '暂时关闭提示',
                        visualDensity: VisualDensity.compact,
                        iconSize: 16,
                        color: cs.onSurfaceVariant,
                        onPressed: () =>
                            setState(() => _dismissedIssueKey = issueKey),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        Expanded(
          child: showBanner
              ? MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: widget.child,
                )
              : widget.child,
        ),
      ],
    );
  }
}

class _QuickAiCornerButton extends StatelessWidget {
  const _QuickAiCornerButton({
    required this.onTap,
    this.compactMobile = false,
  });

  final VoidCallback onTap;
  final bool compactMobile;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return SpringTapScale(
      pressedScale: 0.94,
      hoverScale: 1.03,
      child: Semantics(
        button: true,
        label: '打开快捷 AI 助手',
        child: Tooltip(
          message: '快捷 AI 指令',
          child: Material(
            key: const Key('quick_ai_fab'),
            color: wsColors.cardBg,
            elevation: 3,
            shadowColor: Colors.black.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(999),
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(999),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: compactMobile ? 56 : 52,
                  minHeight: compactMobile ? 48 : 40,
                ),
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: compactMobile ? 16 : 13,
                    vertical: compactMobile ? 10 : 8,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.35),
                      width: 0.85,
                    ),
                  ),
                  child: ExcludeSemantics(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.auto_awesome, size: 17, color: cs.primary),
                        const SizedBox(width: 6),
                        Text(
                          'AI',
                          style: AppTypography.uiStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: cs.primary,
                          ),
                        ),
                      ],
                    ),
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

/// Windows 桌面左侧边栏：220px 紧凑无冗余边框（Claude Desktop / Linear 密度）。
class _DesktopSidebar extends StatelessWidget {
  const _DesktopSidebar({
    required this.currentIndex,
    required this.pendingTaskCount,
    required this.onSelectTab,
    required this.onSelectSubject,
    required this.onCreateSubject,
    required this.onOpenCommandPalette,
    required this.onOpenSettings,
    required this.onOpenSettingsTab,
    required this.onDataMerged,
  });

  final int currentIndex;
  final int pendingTaskCount;
  final ValueChanged<int> onSelectTab;
  final ValueChanged<String> onSelectSubject;
  final VoidCallback onCreateSubject;
  final VoidCallback onOpenCommandPalette;
  final VoidCallback onOpenSettings;
  final ValueChanged<DesktopSettingsTab> onOpenSettingsTab;
  final VoidCallback onDataMerged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final schedule = context.watch<ScheduleProvider>();
    final workspace = context.watch<WorkspaceProvider>();
    CloudSyncProvider? cloud;
    try {
      cloud = context.watch<CloudSyncProvider>();
    } on ProviderNotFoundException {
      cloud = null;
    }
    final totalWeeks = schedule.maxWeeks.clamp(1, maxWeekCount);
    final rawTeachingWeek = schedule.actualTeachingWeek;
    final teachingWeek =
        (rawTeachingWeek != null && rawTeachingWeek <= totalWeeks)
        ? rawTeachingWeek
        : null;

    return Container(
      width: ScheduleDim.desktopSidebarWidth,
      color: wsColors.sidebarBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 顶部 44px 无框可拖拽学期切换栏（与右侧融合标题栏严丝合缝对齐）
          Stack(
            children: [
              DesktopWindowDragArea(
                child: Container(
                  height: ScheduleDim.desktopToolbarHeight,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: PopupMenuButton<String>(
              tooltip: '切换学期',
              onSelected: (id) => schedule.switchSet(id),
              itemBuilder: (_) => [
                for (final set in schedule.scheduleSets)
                  PopupMenuItem(
                    value: set.id,
                    height: 36,
                    child: Row(
                      children: [
                        Icon(
                          set.id == schedule.activeSetId
                              ? Icons.check
                              : Icons.layers_outlined,
                          size: 16,
                          color: set.id == schedule.activeSetId
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            set.name,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          color: cs.primary,
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Icon(
                          Icons.grid_view_rounded,
                          size: 13,
                          color: cs.onPrimary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          schedule.activeSet?.name ?? '简课表',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (teachingWeek != null) ...[
                        const SizedBox(width: 4),
                        Text(
                          'W$teachingWeek',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurfaceVariant,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ],
                      Icon(
                        Icons.unfold_more,
                        size: 15,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
              ),
              const DesktopTopResizeStrip(),
            ],
          ),

          // 学期进度细轨（一目了然掌握当前学期进度）
          if (teachingWeek != null) ...[
            Builder(
              builder: (_) {
                final progress = (teachingWeek / totalWeeks).clamp(0.0, 1.0);
                final pct = (progress * 100).round();
                return Tooltip(
                  message: '基于开学日期计算的当前真实教学周进度（切换浏览其他周次不会改变）',
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Text(
                              '当前第 $teachingWeek / $totalWeeks 周',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w500,
                                color: cs.onSurfaceVariant,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                            const Spacer(),
                            Text(
                              '$pct%',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                                fontFeatures: tabularFigureFeatures,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(99),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 3,
                            backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                            valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                            semanticsLabel: '学期进度',
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ],

          // 快捷搜索 / 命令面板触发条（Linear / Claude Desktop 风格）
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
            child: Semantics(
              button: true,
              label: '搜索或跳转命令面板',
              child: Material(
                color: cs.onSurface.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(6),
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: onOpenCommandPalette,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 30),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: wsColors.subtleBorder.withValues(alpha: 0.85),
                          width: 0.75,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.search,
                            size: 14,
                            color: cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '搜索或跳转…',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Text(
                            'Ctrl K',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // 主视图导航
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Column(
              children: [
                _SidebarNavItem(
                  icon: Icons.wb_sunny_outlined,
                  selectedIcon: Icons.wb_sunny,
                  label: '今日总览',
                  selected: currentIndex == 0,
                  badge: pendingTaskCount > 0 ? '$pendingTaskCount' : null,
                  onTap: () => onSelectTab(0),
                ),
                const SizedBox(height: 1),
                _SidebarNavItem(
                  icon: Icons.calendar_view_week_outlined,
                  selectedIcon: Icons.calendar_view_week,
                  label: '周课表',
                  selected: currentIndex == 1,
                  onTap: () => onSelectTab(1),
                ),
                const SizedBox(height: 1),
                _SidebarNavItem(
                  icon: Icons.auto_stories_outlined,
                  selectedIcon: Icons.auto_stories,
                  label: '课程空间',
                  selected:
                      currentIndex == 2 && workspace.selectedSubjectId == null,
                  badge: workspace.subjects.isNotEmpty
                      ? '${workspace.subjects.length}'
                      : null,
                  onTap: () {
                    workspace.selectSubject(null);
                    onSelectTab(2);
                  },
                ),
                const SizedBox(height: 1),
                _SidebarNavItem(
                  icon: Icons.auto_awesome_outlined,
                  selectedIcon: Icons.auto_awesome,
                  label: 'AI 助手',
                  selected: currentIndex == 3,
                  onTap: () => onSelectTab(3),
                ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // 课程区标题 + 行内「+」新建按钮
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 6, 4),
            child: Row(
              children: [
                Text(
                  '本学期课程',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                    letterSpacing: 0.2,
                  ),
                ),
                const Spacer(),
                Semantics(
                  button: true,
                  label: '新建课程空间',
                  child: Tooltip(
                    message: '新建课程空间',
                    child: InkWell(
                      onTap: onCreateSubject,
                      borderRadius: BorderRadius.circular(6),
                      child: const SizedBox(
                        width: 28,
                        height: 28,
                        child: Center(
                          child: Icon(Icons.add, size: 15),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // 课程快速直达列表
          Expanded(
            child: workspace.subjects.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    child: Text(
                      '暂无课程，可导入 .bin 或点 + 新建',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount: workspace.subjects.length,
                    itemBuilder: (context, index) {
                      final item = workspace.subjects[index];
                      final active =
                          currentIndex == 2 &&
                          workspace.selectedSubjectId == item.subject.id;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 1),
                        child: Semantics(
                          button: true,
                          selected: active,
                          label: item.pendingTaskCount > 0
                              ? '${item.subject.name}，${item.pendingTaskCount} 项待办'
                              : item.subject.name,
                          child: Material(
                            color: active
                                ? cs.onSurface.withValues(alpha: 0.07)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () => onSelectSubject(item.subject.id),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  minHeight: 30,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 5,
                                  ),
                                  child: ExcludeSemantics(
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            color: _sidebarDotColor(
                                              intToColor(
                                                item.subject.colorValue,
                                              ),
                                              Theme.of(context).brightness ==
                                                  Brightness.dark,
                                            ),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            item.subject.name,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: active
                                                  ? FontWeight.w600
                                                  : FontWeight.w400,
                                              color: active
                                                  ? cs.onSurface
                                                  : cs.onSurface.withValues(
                                                      alpha: 0.90,
                                                    ),
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        if (item.pendingTaskCount > 0)
                                          Text(
                                            '${item.pendingTaskCount}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: wsColors.urgent,
                                              fontFeatures:
                                                  tabularFigureFeatures,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),

          // 底部紧凑工具与同步状态条
          Divider(color: wsColors.subtleBorder),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SidebarNavItem(
                  icon: Icons.file_open_outlined,
                  selectedIcon: Icons.file_open,
                  label: '导入 WakeUp (.bin)',
                  selected: false,
                  onTap: () => WakeupBinImportHelper.importFromWakeupBin(
                    context,
                    schedule,
                  ),
                ),
                const SizedBox(height: 1),
                _SidebarNavItem(
                  icon: Icons.settings_outlined,
                  selectedIcon: Icons.settings,
                  label: '设置',
                  selected: currentIndex == 4,
                  onTap: onOpenSettings,
                ),
                const SizedBox(height: 6),
                _SidebarSyncCapsule(
                  cloud: cloud,
                  onTapLogin: () => AccountAuthDialog.show(
                    context,
                    onOpenServerSettings: () =>
                        onOpenSettingsTab(DesktopSettingsTab.ai),
                  ),
                  onTapAccount: () {
                    if (cloud?.hasConflicts ?? false) {
                      SyncConflictsDialog.show(context);
                    } else {
                      onOpenSettingsTab(DesktopSettingsTab.ai);
                    }
                  },
                  onTapSyncNow: () async {
                    if (cloud == null) return;
                    try {
                      final summary = await cloud.syncNow(
                        onDataMerged: onDataMerged,
                      );
                      if (context.mounted) {
                        AppToast.show(
                          context,
                          summary.conflictCount > 0
                              ? '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条，发现 ${summary.conflictCount} 条冲突可点击左下角查看）'
                              : '云同步完成（上传 ${summary.pushedCount} 条，拉取 ${summary.pulledCount} 条）',
                        );
                      }
                    } catch (e) {
                      if (context.mounted) {
                        AppToast.show(context, '同步失败：$e', isError: true);
                      }
                    }
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SidebarSyncCapsule extends StatelessWidget {
  const _SidebarSyncCapsule({
    required this.cloud,
    required this.onTapLogin,
    required this.onTapAccount,
    required this.onTapSyncNow,
  });

  final CloudSyncProvider? cloud;
  final VoidCallback onTapLogin;
  final VoidCallback onTapAccount;
  final VoidCallback onTapSyncNow;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final loggedIn = cloud?.isLoggedIn ?? false;

    if (!loggedIn) {
      return Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: onTapLogin,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: cs.onSurfaceVariant.withValues(alpha: 0.45),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '本地模式 · 登录云同步',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Icon(
                  Icons.login_rounded,
                  size: 13,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final status = cloud!.status;
    final hasConflicts = cloud!.hasConflicts;
    final sessionExpired = cloud!.isSessionExpired;
    final dotColor = switch (status) {
      CloudSyncStatus.syncing => cs.primary,
      CloudSyncStatus.error => ws.urgent,
      _ when hasConflicts => ws.exam,
      CloudSyncStatus.synced => ws.done,
      _ => ws.done.withValues(alpha: 0.7),
    };
    final subtitle = sessionExpired
        ? '凭证已过期 · 点击重新登录'
        : switch (status) {
            CloudSyncStatus.syncing => '同步中…',
            CloudSyncStatus.error => '同步失败 · 点击重试',
            _ when hasConflicts => '发现 ${cloud!.conflictCount} 条冲突 · 点击查看',
            _ =>
              cloud!.pendingDirtyCount > 0
                  ? '待同步 ${cloud!.pendingDirtyCount} 条'
                  : '云端已同步',
          };

    return Semantics(
      button: true,
      label: '${cloud!.session?.email ?? '已登录'}，$subtitle',
      child: Material(
        color: cs.onSurface.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: sessionExpired
              ? onTapLogin
              : (status == CloudSyncStatus.error ? onTapSyncNow : onTapAccount),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 5, 4, 5),
            child: Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        cloud!.session?.email ?? '已登录',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: (status == CloudSyncStatus.error ||
                                  sessionExpired)
                              ? ws.urgent
                              : hasConflicts
                              ? ws.exam
                              : cs.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Semantics(
                  button: true,
                  label: '立即同步',
                  child: Tooltip(
                    message: '立即同步',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: status == CloudSyncStatus.syncing
                          ? null
                          : (sessionExpired ? onTapLogin : onTapSyncNow),
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: Center(
                          child: status == CloudSyncStatus.syncing
                              ? SizedBox(
                                  width: 13,
                                  height: 13,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.6,
                                    color: cs.primary,
                                  ),
                                )
                              : Icon(
                                  Icons.sync_rounded,
                                  size: 15,
                                  color: cs.onSurfaceVariant,
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Color _sidebarDotColor(Color color, bool isDark) {
  final hsl = HSLColor.fromColor(color);
  if (isDark) {
    return hsl
        .withSaturation((hsl.saturation + 0.25).clamp(0.32, 0.72))
        .withLightness(hsl.lightness.clamp(0.56, 0.72))
        .toColor();
  }
  return hsl
      .withSaturation((hsl.saturation + 0.2).clamp(0.3, 0.68))
      .withLightness(hsl.lightness.clamp(0.4, 0.56))
      .toColor();
}

class _SidebarNavItem extends StatelessWidget {
  const _SidebarNavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: badge != null ? '$label，$badge' : label,
      child: SpringTapScale(
        pressedScale: 0.984,
        child: AnimatedContainer(
          duration: AppMotion.duration(context, AppMotion.fastEffectsDuration),
          curve: AppMotion.fastEffectsCurve,
          decoration: BoxDecoration(
            color: selected
                ? cs.onSurface.withValues(alpha: 0.08)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(7),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 31),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  child: ExcludeSemantics(
                    child: Row(
                      children: [
                        AnimatedContainer(
                          duration: AppMotion.duration(
                            context,
                            AppMotion.fastEffectsDuration,
                          ),
                          curve: AppMotion.spatialEnterCurve,
                          width: selected ? 2.5 : 0,
                          height: selected ? 14 : 0,
                          margin: EdgeInsets.only(right: selected ? 6 : 0),
                          decoration: BoxDecoration(
                            color: cs.primary,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                        Icon(
                          selected ? selectedIcon : icon,
                          size: 16,
                          color: selected ? cs.primary : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            label,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: selected
                                  ? cs.onSurface
                                  : cs.onSurface.withValues(alpha: 0.90),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (badge != null)
                          Text(
                            badge!,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: selected
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                              fontFeatures: tabularFigureFeatures,
                            ),
                          ),
                      ],
                    ),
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
