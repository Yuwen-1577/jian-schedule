import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/workspace/workspace_models.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/workspace_provider.dart';
import '../providers/settings_provider.dart';
import '../services/ai_commit_coordinator.dart';
import '../services/ai_gateway_service.dart';
import '../services/ai_orchestrator_service.dart';
import '../services/database_service.dart';
import '../services/document_extract_service.dart';
import '../services/server_contracts.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import 'ai_consent_dialog.dart';
import 'app_toast.dart';
import 'desktop_window_bar.dart';

/// 简课表 V3 全局 AI 工作台（自适应双端容器 + 100% 预览确认再写入）：
/// - Windows 桌面端（`>= 840px`）：居中 `Dialog`（最大宽 780px，高 84%），支持拖放加文件、Ctrl+V 贴图、Ctrl+Enter 分析；
/// - Android 移动端（`< 840px`）：`showModalBottomSheet`（预览阶段自动展开至 90% 屏高），支持单手选文件与系统分享预填。
class AiAssistantSheet extends StatefulWidget {
  const AiAssistantSheet({
    super.key,
    this.initialFilePaths = const [],
    this.initialPrompt = '',
    this.initialWorkflow,
    this.onOpenAiSettings,
    this.onOpenSubject,
    this.gatewayOverride,
    this.dbOverride,
    this.forceConsentCheck = false,
  });

  final List<String> initialFilePaths;
  final String initialPrompt;
  final AiWorkflowKind? initialWorkflow;
  final VoidCallback? onOpenAiSettings;
  final ValueChanged<String>? onOpenSubject;
  final AiGateway? gatewayOverride;
  final DatabaseService? dbOverride;

  /// 测试用：即使传入 `gatewayOverride`，也强制触发首次外发隐私确认弹窗（P1-20）。
  final bool forceConsentCheck;

  /// 标记工作台当前是否已打开，防止重复触发（拖放/系统分享/快捷键）叠加多个弹窗（P2-4.2）。
  static bool isOpen = false;
  static void Function(List<String> files, String prompt)?
  _activeIncomingHandler;

  static Future<AiCommitResult?> show(
    BuildContext context, {
    List<String> initialFilePaths = const [],
    String initialPrompt = '',
    AiWorkflowKind? initialWorkflow,
    VoidCallback? onOpenAiSettings,
    ValueChanged<String>? onOpenSubject,
    AiGateway? gatewayOverride,
    DatabaseService? dbOverride,
    bool forceConsentCheck = false,
  }) async {
    if (isOpen) {
      // 已打开时将新传入的分享/拖放内容合入当前实例，绝不叠加第二个 Sheet/Dialog
      if (initialFilePaths.isNotEmpty || initialPrompt.trim().isNotEmpty) {
        _activeIncomingHandler?.call(initialFilePaths, initialPrompt);
      }
      return null;
    }
    final rootContext = context;
    final wide = isDesktopLayout(MediaQuery.sizeOf(context).width);
    final child = AiAssistantSheet(
      initialFilePaths: initialFilePaths,
      initialPrompt: initialPrompt,
      initialWorkflow: initialWorkflow,
      onOpenAiSettings: onOpenAiSettings,
      onOpenSubject: onOpenSubject,
      gatewayOverride: gatewayOverride,
      dbOverride: dbOverride,
      forceConsentCheck: forceConsentCheck,
    );

    isOpen = true;
    AiCommitResult? result;
    try {
      if (wide) {
        result = await showDialog<AiCommitResult?>(
          context: context,
          barrierDismissible: true,
          builder: (_) => Dialog(
            clipBehavior: Clip.antiAlias,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 24,
              vertical: 24,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 780,
                maxHeight: MediaQuery.sizeOf(context).height * 0.86,
              ),
              child: child,
            ),
          ),
        );
      } else {
        result = await showModalBottomSheet<AiCommitResult?>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          clipBehavior: Clip.antiAlias,
          builder: (_) => Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: child,
          ),
        );
      }
    } finally {
      isOpen = false;
    }

    if (result != null && result.totalApplied > 0 && rootContext.mounted) {
      final committed = result;
      AppToast.show(
        rootContext,
        committed.buildSummaryMessage(),
        duration: const Duration(seconds: 6),
        actionLabel: '撤销',
        onAction: () async {
          if (!rootContext.mounted) return;
          final undoResult = await AiCommitCoordinator.undo(
            context: rootContext,
            snapshot: committed.undoSnapshot,
            db: dbOverride,
          );
          if (rootContext.mounted) {
            AppToast.show(rootContext, undoResult.buildSummaryMessage());
          }
        },
      );
    }
    return result;
  }

  @override
  State<AiAssistantSheet> createState() => _AiAssistantSheetState();
}

enum _WorkbenchStage { input, analyzing, preview }

class _AiAssistantSheetState extends State<AiAssistantSheet> {
  final TextEditingController _promptCtrl = TextEditingController();
  final TextEditingController _newSemesterNameCtrl = TextEditingController();
  final List<AiAttachment> _attachments = [];

  _WorkbenchStage _stage = _WorkbenchStage.input;
  AiWorkflowKind? _selectedWorkflow;
  bool _generateQuizzes = true;
  int _quizCount = 6;
  bool _extractingFiles = false;
  bool _committing = false;
  bool _undoingHistory = false;

  String _stageStatus = '准备分析…';
  final StringBuffer _streamBuffer = StringBuffer();
  String? _errorMessage;
  int? _errorStatusCode;
  AiCancelToken? _cancelToken;
  AiActionPlan? _plan;

  final Set<String> _expandedNoteIds = {};
  StreamSubscription<List<String>>? _dropSub;
  static const _uuid = Uuid();

  static const _templates = <({
    AiWorkflowKind kind,
    String label,
    IconData icon,
    String hintPrompt,
  })>[
    (
      kind: AiWorkflowKind.syllabusInit,
      label: '大纲初始化 + 出题',
      icon: Icons.school_outlined,
      hintPrompt: '提取课程大纲中的考核要求、作业与考试 DDL，生成置顶课程大纲速记，并按核心章节出题',
    ),
    (
      kind: AiWorkflowKind.noticeScheduleDdl,
      label: '通知调课 / 记 DDL',
      icon: Icons.event_available_outlined,
      hintPrompt: '提取通知中的临时调课（周次/节次/教室）、作业截止日期与考试时间',
    ),
    (
      kind: AiWorkflowKind.notesToQuiz,
      label: '课件转速记 + 刷题',
      icon: Icons.auto_awesome_outlined,
      hintPrompt: '将这份课件/笔记提炼为结构化 Markdown 速记，并生成对应章节的练习题',
    ),
    (
      kind: AiWorkflowKind.timetableImport,
      label: '课表识图 / 建表',
      icon: Icons.calendar_view_week_outlined,
      hintPrompt: '识别并导入这张课表中的全部排课，自动关联已有课程或新建课程',
    ),
    (
      kind: AiWorkflowKind.wrongQuizReview,
      label: '错题复盘计划',
      icon: Icons.bolt_outlined,
      hintPrompt: '整理最近错题本中的高频错因生成复习指南速记，出几道针对性变式题，并安排本周复习任务',
    ),
  ];

  @override
  void initState() {
    super.initState();
    _promptCtrl.text = widget.initialPrompt;
    _selectedWorkflow = widget.initialWorkflow;
    if (widget.initialFilePaths.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _addFilePaths(widget.initialFilePaths);
      });
    }
    _dropSub = DesktopWindowService.instance.onFilesDropped.listen((paths) {
      if (!mounted) return;
      if (_stage == _WorkbenchStage.preview) {
        setState(() => _stage = _WorkbenchStage.input);
      }
      _addFilePaths(paths);
    });
    AiAssistantSheet._activeIncomingHandler = _acceptIncomingPayload;
  }

  void _acceptIncomingPayload(List<String> paths, String prompt) {
    if (!mounted) return;
    if (_stage == _WorkbenchStage.preview) {
      setState(() => _stage = _WorkbenchStage.input);
    }
    final incomingPrompt = prompt.trim();
    if (incomingPrompt.isNotEmpty) {
      final current = _promptCtrl.text.trim();
      _promptCtrl.text = current.isEmpty
          ? incomingPrompt
          : '$current\n$incomingPrompt';
    }
    if (paths.isNotEmpty) {
      _addFilePaths(paths);
    }
  }

  @override
  void dispose() {
    if (identical(AiAssistantSheet._activeIncomingHandler, _acceptIncomingPayload)) {
      AiAssistantSheet._activeIncomingHandler = null;
    }
    _cancelToken?.cancel();
    _dropSub?.cancel();
    _promptCtrl.dispose();
    _newSemesterNameCtrl.dispose();
    super.dispose();
  }

  AiRouteMode _currentRouteMode() {
    return context.read<SettingsProvider>().aiRouteMode;
  }

  CloudSyncProvider? _tryReadCloud() {
    try {
      return context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  Future<void> _addFilePaths(List<String> paths) async {
    if (paths.isEmpty) return;
    setState(() {
      _extractingFiles = true;
      _errorMessage = null;
    });
    final routeMode = _currentRouteMode();
    final extracted = <AiAttachment>[];
    for (final path in paths) {
      if (_attachments.any((a) => a.path == path)) continue;
      final att = await DocumentExtractService.extractFromFile(
        path,
        routeMode: routeMode,
      );
      extracted.add(att);
    }
    if (!mounted) return;
    setState(() {
      _attachments.addAll(extracted);
      _extractingFiles = false;
    });
  }

  Future<void> _pickFiles({required bool imagesOnly}) async {
    try {
      // 始终采用 FileType.any 规避 Android SAF 下自定义扩展名置灰问题，在端侧按扩展名给出清晰校验提示
      final result = await FilePicker.platform.pickFiles(
        type: imagesOnly ? FileType.image : FileType.any,
        allowMultiple: true,
      );
      if (result == null || !mounted) return;
      final paths = result.paths
          .whereType<String>()
          .where((p) => p.trim().isNotEmpty)
          .toList();
      if (paths.isNotEmpty) {
        await _addFilePaths(paths);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _errorMessage = '打开文件选择器失败：$e');
      }
    }
  }

  Future<void> _pasteFromClipboard() async {
    final routeMode = _currentRouteMode();
    final imgPayload = await DesktopWindowService.instance.readClipboardImage();
    if (!mounted) return;
    if (imgPayload != null) {
      if (imgPayload.hasFilePath) {
        await _addFilePaths([imgPayload.filePath!]);
        return;
      }
      if (imgPayload.hasBytes) {
        final att = await DocumentExtractService.extractFromBytes(
          bytes: imgPayload.bytes!,
          fileName: imgPayload.name ?? 'clipboard.bmp',
          mimeTypeOverride: imgPayload.mimeType ?? 'image/bmp',
          routeMode: routeMode,
        );
        if (!mounted) return;
        setState(() {
          _attachments.add(att);
          _errorMessage = null;
        });
        return;
      }
    }

    final clipText = await Clipboard.getData(Clipboard.kTextPlain);
    final text = clipText?.text?.trim() ?? '';
    if (!mounted) return;
    if (text.isEmpty) {
      setState(() => _errorMessage = '剪贴板中暂无可用的截图或文字内容');
      return;
    }
    if (text.length > 400) {
      final bytes = Uint8List.fromList(text.codeUnits);
      // 直接作为纯文本附件，避免把上千字大纲塞满输入框
      final budgeted = DocumentExtractService.budgetDocumentText(text);
      setState(() {
        _attachments.add(
          AiAttachment(
            id: _uuid.v4(),
            name: '剪贴板文本 (${text.length}字).txt',
            kind: AiAttachmentKind.text,
            mimeType: 'text/plain',
            sizeBytes: bytes.length,
            extractedText: budgeted.text,
            wasTruncated: budgeted.wasTruncated,
            truncationNote: budgeted.truncationNote,
          ),
        );
        _errorMessage = null;
      });
    } else {
      final current = _promptCtrl.text.trim();
      _promptCtrl.text = current.isEmpty ? text : '$current\n$text';
      _promptCtrl.selection = TextSelection.collapsed(
        offset: _promptCtrl.text.length,
      );
      setState(() => _errorMessage = null);
    }
  }

  Future<bool> _confirmAiDataConsentIfNeeded(
    SettingsProvider settings,
    AiRouteMode routeMode,
  ) async {
    final shouldCheck =
        widget.gatewayOverride == null || widget.forceConsentCheck;
    if (!shouldCheck) return true;

    final shareContext = settings.aiShareWorkspaceContext;
    final scope = shareContext
        ? '本次输入的指令文本、手动添加的文档正文/图片，以及当前学期课程名、排课槽位、未完成 DDL 与错题本摘要（用于精准消歧与调课匹配）。'
        : '隐私精简模式：仅包含本次输入的指令文本与手动添加的文档正文/图片，不附带已有课表、DDL 或错题本记录。';

    return AiConsentDialog.ensureConsented(
      context,
      settings: settings,
      routeMode: routeMode,
      dataScopeSummary: scope,
    );
  }

  Future<void> _startAnalyze() async {
    final usable = _attachments.where((a) => a.hasUsableContent).toList();
    final prompt = _promptCtrl.text.trim();
    if (prompt.isEmpty && usable.isEmpty) {
      setState(() {
        _errorMessage = '请先输入指令，或拖入/选择至少一份有效的文档或图片';
        _errorStatusCode = null;
      });
      return;
    }

    final settings = context.read<SettingsProvider>();
    final cloud = _tryReadCloud();
    final AiGateway gateway;
    final routeMode = settings.aiRouteMode;

    if (widget.gatewayOverride != null) {
      gateway = widget.gatewayOverride!;
    } else {
      final config = settings.buildAiGatewayConfig(
        userAccessToken: cloud?.session?.accessToken,
      );
      if (!config.isReady) {
        setState(() {
          _errorMessage = config.routeMode == AiRouteMode.serverManaged
              ? '当前为「官方托管免费配额」模式，请先登录账号，或在「AI 与云同步设置」切至自备 API Key'
              : '请先在「设置 → AI 与云同步」填写 API 地址、API Key 与模型名称';
          _errorStatusCode = 401;
        });
        return;
      }
      gateway = UnifiedAiGateway(
        config: config,
        tokenProvider: cloud?.ensureValidAccessToken,
      );
    }

    // P1-20：首次通过当前 AI 路由外发数据前，向用户明确披露接收方与数据范围并获取同意
    final consented = await _confirmAiDataConsentIfNeeded(settings, routeMode);
    if (!consented || !mounted) return;

    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();

    final contextSnapshot = AiContextSnapshot(
      semesterId: schedule.activeSetId,
      semesterName: schedule.activeSet?.name ?? '当前学期',
      semesterStart: schedule.semesterStart,
      timeSlots: schedule.timeSlots,
      subjects: workspace.subjects.map((s) => s.subject).toList(),
      courses: schedule.courses,
      pendingTasks: workspace.pendingTasks,
      now: DateTime.now(),
    );

    final token = AiCancelToken();
    _cancelToken = token;
    _streamBuffer.clear();

    setState(() {
      _stage = _WorkbenchStage.analyzing;
      _stageStatus = '正在准备分析上下文…';
      _errorMessage = null;
      _errorStatusCode = null;
    });

    try {
      final orchestrator = AiOrchestratorService(
        gateway: gateway,
        db: widget.dbOverride,
      );
      final plan = await orchestrator.analyzeAndPlan(
        request: AiOrchestrationRequest(
          prompt: prompt,
          attachments: _attachments,
          workflowHint: _selectedWorkflow,
          generateQuizzes: _generateQuizzes,
          quizCount: _quizCount,
          includeWorkspaceContext: settings.aiShareWorkspaceContext,
        ),
        context: contextSnapshot,
        cancelToken: token,
        onStageChanged: (status) {
          if (mounted) setState(() => _stageStatus = status);
        },
        onStreamDelta: (chunk) {
          _streamBuffer.write(chunk);
          if (mounted) setState(() {});
        },
      );
      if (!mounted) return;
      _newSemesterNameCtrl.text = plan.newSemesterName;
      setState(() {
        _plan = plan;
        _stage = _WorkbenchStage.preview;
        _cancelToken = null;
      });
    } on AiCancelledException {
      if (!mounted) return;
      setState(() {
        _stage = _WorkbenchStage.input;
        _cancelToken = null;
        _errorMessage = null;
      });
    } on AiGatewayException catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _WorkbenchStage.input;
        _cancelToken = null;
        _errorMessage = e.message;
        _errorStatusCode = e.statusCode;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _WorkbenchStage.input;
        _cancelToken = null;
        _errorMessage = '分析失败：$e';
        _errorStatusCode = null;
      });
    }
  }

  Future<void> _confirmCommit() async {
    final plan = _plan;
    if (plan == null || _committing) return;
    if (plan.hasUnresolvedAmbiguity) return;
    if (plan.selectedCount == 0) return;

    if (plan.targetSemesterMode == AiTargetSemesterMode.createNewSemester) {
      plan.newSemesterName = _newSemesterNameCtrl.text.trim();
    }

    setState(() => _committing = true);
    try {
      final result = await AiCommitCoordinator.commit(
        context: context,
        plan: plan,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _committing = false;
        _errorMessage = '写入本地数据库失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = isDesktopLayout(MediaQuery.sizeOf(context).width);
    final screenHeight = MediaQuery.sizeOf(context).height;
    final mobileHeight = _stage == _WorkbenchStage.preview
        ? screenHeight * 0.90
        : screenHeight * 0.78;

    final body = Column(
      mainAxisSize: wide ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(context, wide: wide),
        const Divider(height: 1),
        Expanded(
          child: switch (_stage) {
            _WorkbenchStage.input => _buildInputStage(context, wide: wide),
            _WorkbenchStage.analyzing => _buildAnalyzingStage(context),
            _WorkbenchStage.preview => _buildPreviewStage(context, wide: wide),
          },
        ),
        const Divider(height: 1),
        _buildFooter(context, wide: wide),
      ],
    );

    final content = wide
        ? CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.enter, control: true):
                  () {
                if (_stage == _WorkbenchStage.input && !_extractingFiles) {
                  _startAnalyze();
                }
              },
              const SingleActivator(LogicalKeyboardKey.keyV, control: true):
                  () {
                if (_stage == _WorkbenchStage.input) {
                  _tryPasteImageOnlyOnCtrlV();
                }
              },
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (_stage == _WorkbenchStage.analyzing) {
                  _cancelToken?.cancel();
                } else {
                  Navigator.of(context).maybePop();
                }
              },
            },
            child: SizedBox(
              height: _stage == _WorkbenchStage.preview
                  ? (screenHeight * 0.82).clamp(560.0, 680.0)
                  : (screenHeight * 0.72).clamp(480.0, 548.0),
              child: body,
            ),
          )
        : SizedBox(height: mobileHeight, child: body);

    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: content,
    );
  }

  Future<void> _tryPasteImageOnlyOnCtrlV() async {
    final img = await DesktopWindowService.instance.readClipboardImage();
    if (!mounted || img == null) return;
    if (img.hasFilePath) {
      await _addFilePaths([img.filePath!]);
    } else if (img.hasBytes) {
      final att = await DocumentExtractService.extractFromBytes(
        bytes: img.bytes!,
        fileName: img.name ?? 'clipboard.bmp',
        mimeTypeOverride: img.mimeType ?? 'image/bmp',
        routeMode: _currentRouteMode(),
      );
      if (mounted) {
        setState(() {
          _attachments.add(att);
          _errorMessage = null;
        });
      }
    }
  }

  Widget _buildHeader(BuildContext context, {required bool wide}) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final settings = context.watch<SettingsProvider>();
    final cloud = _tryReadCloud();
    final cfg = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(wide ? 18 : 14, 12, 10, 12),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Icon(Icons.auto_awesome, size: 16, color: cs.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '全局 AI 工作台',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  switch (_stage) {
                    _WorkbenchStage.input => '拖入大纲、课件、课表截图或直接提问，预览确认后再写入',
                    _WorkbenchStage.analyzing => '正在解析内容并生成可审查的操作计划',
                    _WorkbenchStage.preview =>
                      _plan?.workflowKind.label ?? '操作预览与归属确认',
                  },
                  style: TextStyle(
                    fontSize: 11.5,
                    color: cs.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          ValueListenableBuilder<AiQuotaInfo?>(
            valueListenable: AiQuotaStore.instance.quota,
            builder: (context, quotaInfo, _) {
              final String label;
              final Color badgeColor;
              if (!cfg.isReady && widget.gatewayOverride == null) {
                label = '待配置 AI';
                badgeColor = wsColors.exam;
              } else if (cfg.routeMode == AiRouteMode.serverManaged) {
                label = quotaInfo != null
                    ? '托管剩余 ${quotaInfo.remainingQuota}/${quotaInfo.dailyQuota}'
                    : '官方托管配额';
                badgeColor = (quotaInfo != null && quotaInfo.remainingQuota == 0)
                    ? cs.error
                    : cs.primary;
              } else {
                label = 'BYOK · ${cfg.modelName}';
                badgeColor = cs.onSurfaceVariant;
              }
              return ConstrainedBox(
                constraints: BoxConstraints(maxWidth: wide ? 200 : 96),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: badgeColor.withValues(alpha: 0.25),
                      width: 0.75,
                    ),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: badgeColor,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
              );
            },
          ),
          if (widget.onOpenAiSettings != null)
            IconButton(
              tooltip: 'AI 与云同步设置',
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              icon: const Icon(Icons.tune_outlined),
              onPressed: () {
                Navigator.of(context).pop();
                widget.onOpenAiSettings!();
              },
            ),
          IconButton(
            tooltip: '关闭',
            visualDensity: VisualDensity.compact,
            iconSize: 18,
            icon: const Icon(Icons.close),
            onPressed: () {
              _cancelToken?.cancel();
              Navigator.of(context).pop();
            },
          ),
        ],
      ),
    );
  }

  Future<void> _undoFromHistory(AiUndoSnapshot snapshot) async {
    if (_undoingHistory) return;
    setState(() => _undoingHistory = true);
    try {
      final undoResult = await AiCommitCoordinator.undo(
        context: context,
        snapshot: snapshot,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      setState(() => _undoingHistory = false);
      AppToast.show(context, undoResult.buildSummaryMessage());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _undoingHistory = false;
        _errorMessage = '撤销失败：$e';
      });
    }
  }

  Widget _buildInputStage(BuildContext context, {required bool wide}) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);

    return SingleChildScrollView(
      padding: EdgeInsets.all(wide ? 18 : 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_errorMessage != null) ...[
            _ErrorBanner(
              message: _errorMessage!,
              showSettingsAction:
                  widget.onOpenAiSettings != null &&
                  (_errorStatusCode == 401 || _errorStatusCode == 429),
              onOpenSettings: () {
                Navigator.of(context).pop();
                widget.onOpenAiSettings?.call();
              },
              onRetry: _startAnalyze,
            ),
            const SizedBox(height: 12),
          ],

          // 持久撤销入口：即使错过 6 秒 Toast，仍可在重新打开工作台后撤销最近一次 AI 写入
          ValueListenableBuilder<AiUndoSnapshot?>(
            valueListenable: AiUndoHistory.instance.lastSnapshot,
            builder: (context, lastUndo, _) {
              if (lastUndo == null || lastUndo.isEmpty) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.22),
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.history_rounded, size: 16, color: cs.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '上次 AI 写入：${lastUndo.summaryLabel}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: cs.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: _undoingHistory
                            ? null
                            : () => _undoFromHistory(lastUndo),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          minimumSize: const Size(0, 28),
                        ),
                        child: Text(
                          _undoingHistory ? '撤销中…' : '一键撤销',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),

          // 文档拖放与附件管理区
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: wsColors.sidebarBg.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: wsColors.subtleBorder,
                width: 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_attachments.isEmpty)
                  Row(
                    children: [
                      Icon(
                        Icons.upload_file_outlined,
                        size: 20,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              wide
                                  ? '直接拖入文件到窗口，或点击下方按钮添加附件'
                                  : '选择课程大纲、PPT、课表或截图，或直接从微信/QQ 分享进来',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '支持 PDF · DOCX · PPTX · XLSX · MD · TXT · 图片（自动本地去噪与大小保护）',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final att in _attachments)
                        _AttachmentChip(
                          attachment: att,
                          onRemove: () => setState(() {
                            _attachments.removeWhere((a) => a.id == att.id);
                          }),
                        ),
                    ],
                  ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _extractingFiles
                          ? null
                          : () => _pickFiles(imagesOnly: false),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: const Icon(Icons.attach_file, size: 15),
                      label: const Text('选文档', style: TextStyle(fontSize: 12)),
                    ),
                    OutlinedButton.icon(
                      onPressed: _extractingFiles
                          ? null
                          : () => _pickFiles(imagesOnly: true),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: const Icon(Icons.image_outlined, size: 15),
                      label: const Text('选图片', style: TextStyle(fontSize: 12)),
                    ),
                    OutlinedButton.icon(
                      onPressed: _extractingFiles ? null : _pasteFromClipboard,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: const Icon(Icons.content_paste_outlined, size: 15),
                      label: Text(
                        wide ? '贴剪贴板 (Ctrl+V)' : '粘贴剪贴板',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    if (_extractingFiles)
                      const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 6,
                        ),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 5 大高频场景快捷模板
          Text(
            '快捷场景',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final tpl in _templates)
                ChoiceChip(
                  avatar: Icon(tpl.icon, size: 14),
                  label: Text(tpl.label, style: const TextStyle(fontSize: 12)),
                  visualDensity: VisualDensity.compact,
                  selected: _selectedWorkflow == tpl.kind,
                  onSelected: (sel) {
                    setState(() {
                      _selectedWorkflow = sel ? tpl.kind : null;
                      if (sel && _promptCtrl.text.trim().isEmpty) {
                        _promptCtrl.text = tpl.hintPrompt;
                      }
                    });
                  },
                ),
            ],
          ),
          const SizedBox(height: 14),

          // 自然语言指令输入框
          TextField(
            controller: _promptCtrl,
            minLines: wide ? 4 : 3,
            maxLines: wide ? 7 : 5,
            style: const TextStyle(fontSize: 13.5, height: 1.5),
            decoration: const InputDecoration(
              labelText: '告诉 AI 你想做什么（选填，拖入文档也可直接分析）',
              alignLabelWithHint: true,
              hintText:
                  '例如：\n• 把这份计算机网络大纲整理成置顶笔记、提取全部作业 DDL，并按章节出 6 道题\n• 高数第 9 周周三 1-2 节调到教二 305，实验三下周五 23:59 交\n• 把最近操作系统错题总结成考前复习指南，并安排周六晚上复习',
            ),
          ),
          const SizedBox(height: 12),

          // 出题选项条
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: wsColors.cardBg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: wsColors.subtleBorder, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    SizedBox(
                      height: 24,
                      width: 24,
                      child: Checkbox(
                        value: _generateQuizzes,
                        onChanged: (v) =>
                            setState(() => _generateQuizzes = v ?? true),
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text(
                        '如含大纲 / 课件 / 错题材料，同时按章节生成测验题库',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ],
                ),
                if (_generateQuizzes) ...[
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.only(left: 30),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final cnt in [4, 6, 10])
                          ChoiceChip(
                            label: Text(
                              '$cnt 题',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            visualDensity: VisualDensity.compact,
                            selected: _quizCount == cnt,
                            onSelected: (_) => setState(() => _quizCount = cnt),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),

          // P1-20：AI 数据外发透明告知与上下文精简开关
          Consumer<SettingsProvider>(
            builder: (context, settings, _) {
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: wsColors.sidebarBg.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: wsColors.subtleBorder,
                    width: 0.75,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.shield_outlined,
                          size: 15,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '发送至：${settings.describeAiRecipient()}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        SizedBox(
                          height: 24,
                          width: 24,
                          child: Checkbox(
                            value: settings.aiShareWorkspaceContext,
                            onChanged: (v) =>
                                settings.setAiShareWorkspaceContext(v ?? true),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '附带当前学期课表、未完成 DDL 与错题本上下文（关闭后仅发送上方指令与附件）',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildAnalyzingStage(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final streamed = _streamBuffer.toString();
    final tail = streamed.length > 260
        ? '…${streamed.substring(streamed.length - 260)}'
        : streamed;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 34,
                height: 34,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
              const SizedBox(height: 16),
              Text(
                _stageStatus,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                '不会直接修改任何数据，分析完成后将先展示完整预览清单供你勾选确认',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
              if (streamed.isNotEmpty) ...[
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: wsColors.sidebarBg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: wsColors.subtleBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '实时接收流式输出（${streamed.length} 字）',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                          fontFeatures: tabularFigureFeatures,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        tail,
                        style: AppTypography.monoStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                          height: 1.35,
                        ),
                        maxLines: 5,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 18),
              OutlinedButton.icon(
                onPressed: () => _cancelToken?.cancel(),
                icon: const Icon(Icons.stop_circle_outlined, size: 16),
                label: const Text('取消本次任务'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewStage(BuildContext context, {required bool wide}) {
    final plan = _plan;
    if (plan == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);

    return SingleChildScrollView(
      padding: EdgeInsets.all(wide ? 18 : 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 顶部摘要与目标学期切换
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: cs.primary.withValues(alpha: 0.2),
                width: 0.75,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.fact_check_outlined, size: 16, color: cs.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        plan.summary,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                if (plan.scheduleSlots.isNotEmpty ||
                    plan.workflowKind == AiWorkflowKind.timetableImport) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '写入目标：',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      ChoiceChip(
                        label: Text(
                          '合并到「${plan.activeSemesterName}」',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected:
                            plan.targetSemesterMode ==
                            AiTargetSemesterMode.activeSemester,
                        onSelected: (_) => setState(() {
                          plan.targetSemesterMode =
                              AiTargetSemesterMode.activeSemester;
                        }),
                      ),
                      ChoiceChip(
                        label: const Text(
                          '新建课表集',
                          style: TextStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected:
                            plan.targetSemesterMode ==
                            AiTargetSemesterMode.createNewSemester,
                        onSelected: (_) => setState(() {
                          plan.targetSemesterMode =
                              AiTargetSemesterMode.createNewSemester;
                        }),
                      ),
                    ],
                  ),
                  if (plan.targetSemesterMode ==
                      AiTargetSemesterMode.createNewSemester) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _newSemesterNameCtrl,
                      decoration: const InputDecoration(
                        labelText: '新课表集 / 学期名称',
                        isDense: true,
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),

          // 超长截断或扫描页提示
          if (plan.truncationNotes.isNotEmpty || plan.warnings.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: wsColors.exam.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: wsColors.exam.withValues(alpha: 0.3),
                  width: 0.75,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final note in [...plan.truncationNotes, ...plan.warnings])
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '• $note',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],

          // 科目归属消歧引导条（存在歧义时必须确认后才能写入）
          if (plan.targetSemesterMode == AiTargetSemesterMode.activeSemester &&
              plan.subjectResolutions.any((r) => r.isAmbiguous)) ...[
            const SizedBox(height: 12),
            _buildDisambiguationBanner(context, plan),
          ],

          if (plan.isEmpty) ...[
            const SizedBox(height: 36),
            Center(
              child: Column(
                children: [
                  Icon(
                    Icons.inbox_outlined,
                    size: 36,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(height: 8),
                  const Text('未能从输入中提取出可写入的课程、日程、速记或题目'),
                  const SizedBox(height: 4),
                  Text(
                    '请返回补充更明确的指令或上传完整材料后重试',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],

          // 分组 1：课程科目
          if (plan.subjects.isNotEmpty) ...[
            const SizedBox(height: 14),
            _PreviewSectionHeader(
              title: '课程科目',
              count: plan.subjects.length,
              selectedCount:
                  plan.subjects.where((e) => e.selected && e.isValid).length,
              onToggleAll: (v) => setState(() {
                for (final e in plan.subjects) {
                  if (e.isValid) e.selected = v;
                }
              }),
            ),
            const SizedBox(height: 6),
            for (final s in plan.subjects) _buildSubjectCard(context, s),
          ],

          // 分组 2：排课与调课
          if (plan.scheduleSlots.isNotEmpty) ...[
            const SizedBox(height: 14),
            _PreviewSectionHeader(
              title: '排课与调课',
              count: plan.scheduleSlots.length,
              selectedCount: plan.scheduleSlots
                  .where((e) => e.selected && e.isValid)
                  .length,
              onToggleAll: (v) => setState(() {
                for (final e in plan.scheduleSlots) {
                  if (e.isValid) e.selected = v;
                }
              }),
            ),
            const SizedBox(height: 6),
            for (final slot in plan.scheduleSlots)
              _buildSlotCard(context, slot),
          ],

          // 分组 3：DDL 与考试
          if (plan.taskEvents.isNotEmpty) ...[
            const SizedBox(height: 14),
            _PreviewSectionHeader(
              title: 'DDL 与考试',
              count: plan.taskEvents.length,
              selectedCount: plan.taskEvents
                  .where((e) => e.selected && e.isValid)
                  .length,
              onToggleAll: (v) => setState(() {
                for (final e in plan.taskEvents) {
                  if (e.isValid) e.selected = v;
                }
              }),
            ),
            const SizedBox(height: 6),
            for (final task in plan.taskEvents) _buildTaskCard(context, task),
          ],

          // 分组 4：Markdown 速记
          if (plan.courseNotes.isNotEmpty) ...[
            const SizedBox(height: 14),
            _PreviewSectionHeader(
              title: 'Markdown 速记',
              count: plan.courseNotes.length,
              selectedCount: plan.courseNotes
                  .where((e) => e.selected && e.isValid)
                  .length,
              onToggleAll: (v) => setState(() {
                for (final e in plan.courseNotes) {
                  if (e.isValid) e.selected = v;
                }
              }),
            ),
            const SizedBox(height: 6),
            for (final note in plan.courseNotes) _buildNoteCard(context, note),
          ],

          // 分组 5：测验题库
          if (plan.quizQuestions.isNotEmpty) ...[
            const SizedBox(height: 14),
            _PreviewSectionHeader(
              title: '章节测验题库',
              count: plan.quizQuestions.length,
              selectedCount: plan.quizQuestions
                  .where((e) => e.selected && e.isValid)
                  .length,
              onToggleAll: (v) => setState(() {
                for (final e in plan.quizQuestions) {
                  if (e.isValid) e.selected = v;
                }
              }),
            ),
            const SizedBox(height: 6),
            for (final quiz in plan.quizQuestions)
              _buildQuizCard(context, quiz),
          ],
        ],
      ),
    );
  }

  Widget _buildDisambiguationBanner(BuildContext context, AiActionPlan plan) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final ambiguous = plan.subjectResolutions
        .where((r) => r.isAmbiguous)
        .toList();

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: wsColors.exam.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: wsColors.exam.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.help_outline, size: 16, color: wsColors.exam),
              const SizedBox(width: 6),
              Text(
                plan.hasUnresolvedAmbiguity
                    ? '请先确认以下课程的归属科目（确认后即可写入）'
                    : '已完成全部课程归属确认（可随时切换）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final res in ambiguous) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '材料中的「${res.proposedName}」归属到：',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final cand in res.candidates)
                        ChoiceChip(
                          label: Text(
                            '已有：${cand.name} (${(cand.score * 100).round()}%)',
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected:
                              res.userConfirmed &&
                              !res.createNew &&
                              res.matchedSubjectId == cand.subjectId,
                          onSelected: (_) => setState(() {
                            plan.resolveSubjectTarget(
                              res.key,
                              existingCandidate: cand,
                              newUuidIfCreate: _uuid.v4(),
                            );
                          }),
                        ),
                      ChoiceChip(
                        label: Text(
                          '新建科目：${res.proposedName}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected: res.userConfirmed && res.createNew,
                        onSelected: (_) => setState(() {
                          plan.resolveSubjectTarget(
                            res.key,
                            existingCandidate: null,
                            newUuidIfCreate: _uuid.v4(),
                          );
                        }),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSubjectCard(BuildContext context, StagedSubjectOp s) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return _StagedCardShell(
      selected: s.selected,
      enabled: s.isValid,
      onChanged: (v) => setState(() => s.selected = v),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: intToColor(s.colorValue),
                  shape: BoxShape.circle,
                ),
              ),
              Text(
                s.name,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              _MiniTag(
                label: s.isNew ? '新建科目' : '复用已有 · 补充信息',
                color: s.isNew ? cs.primary : wsColors.done,
              ),
              if (s.sourceFile != null)
                _MiniTag(
                  label: '来源: ${s.sourceFile}',
                  color: cs.onSurfaceVariant,
                ),
              if (s.validationWarning != null)
                _MiniTag(label: '需修正：${s.validationWarning}', color: cs.error),
            ],
          ),
          if (s.teacher.isNotEmpty || s.note.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              [
                if (s.teacher.isNotEmpty) '教师：${s.teacher}',
                if (s.note.isNotEmpty) s.note,
              ].join(' · '),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSlotCard(BuildContext context, StagedScheduleSlotOp slot) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final dayLabel = slot.day >= 1 && slot.day <= 7
        ? weekdayNames[slot.day - 1]
        : '周?';
    final weeksLabel = slot.activeWeeks.isEmpty
        ? '无周次'
        : '第 ${slot.activeWeeks.first}–${slot.activeWeeks.last} 周（共${slot.activeWeeks.length}周）';

    return _StagedCardShell(
      selected: slot.selected,
      enabled: slot.isValid,
      onChanged: (v) => setState(() => slot.selected = v),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                slot.subjectName,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              _MiniTag(
                label: slot.isReschedule ? '调课变更' : '新增排课',
                color: slot.isReschedule ? wsColors.exam : cs.primary,
              ),
              if (slot.sourceFile != null)
                _MiniTag(
                  label: '来源: ${slot.sourceFile}',
                  color: cs.onSurfaceVariant,
                ),
            ],
          ),
          if (slot.beforeSummary != null) ...[
            const SizedBox(height: 3),
            Text(
              slot.beforeSummary!,
              style: TextStyle(
                fontSize: 11.5,
                color: cs.onSurfaceVariant,
                decoration: TextDecoration.lineThrough,
              ),
            ),
          ],
          const SizedBox(height: 3),
          Text(
            '$dayLabel · 第 ${slot.startPeriod}-${slot.endPeriod} 节'
            '${slot.room.isNotEmpty ? ' · ${slot.room}' : ''} · $weeksLabel',
            style: const TextStyle(fontSize: 12.5),
          ),
          if (slot.conflictWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '⚠ ${slot.conflictWarning}',
              style: TextStyle(
                fontSize: 11.5,
                color: wsColors.exam,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          if (slot.validationWarning != null) ...[
            const SizedBox(height: 4),
            Text(
              '需修正：${slot.validationWarning}',
              style: TextStyle(fontSize: 11.5, color: cs.error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTaskCard(BuildContext context, StagedTaskEventOp op) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final task = op.event;
    final isExam = task.kind == TaskEventKind.exam;

    return _StagedCardShell(
      selected: op.selected,
      enabled: op.isValid,
      onChanged: (v) => setState(() => op.selected = v),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () => setState(() {
                  op.event = task.copyWith(
                    kind: isExam ? TaskEventKind.ddl : TaskEventKind.exam,
                  );
                }),
                child: _MiniTag(
                  label: isExam ? '考试 ⇄' : 'DDL ⇄',
                  color: isExam ? wsColors.urgent : cs.primary,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  task.title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: '调整截止日期',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                icon: const Icon(Icons.edit_calendar_outlined),
                onPressed: () async {
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: task.dueAt,
                    firstDate: DateTime(2020),
                    lastDate: DateTime(2035),
                  );
                  if (picked != null && mounted) {
                    setState(() {
                      op.event = task.copyWith(
                        dueAt: DateTime(
                          picked.year,
                          picked.month,
                          picked.day,
                          task.dueAt.hour,
                          task.dueAt.minute,
                        ),
                      );
                    });
                  }
                },
              ),
            ],
          ),
          const SizedBox(height: 2),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                DateFormat('yyyy-MM-dd HH:mm').format(task.dueAt),
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
              if (op.subjectName != null)
                _MiniTag(label: op.subjectName!, color: cs.onSurfaceVariant),
              if (task.location.isNotEmpty)
                Text(
                  '@${task.location}',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              if (op.isPossibleDuplicate)
                _MiniTag(
                  label: '疑似重复 · 默认未勾选',
                  color: wsColors.exam,
                ),
              if (op.validationWarning != null)
                _MiniTag(label: '需修正：${op.validationWarning}', color: cs.error),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildNoteCard(BuildContext context, StagedCourseNoteOp op) {
    final cs = Theme.of(context).colorScheme;
    final note = op.note;
    final expanded = _expandedNoteIds.contains(op.id);

    return _StagedCardShell(
      selected: op.selected,
      enabled: op.isValid,
      onChanged: (v) => setState(() => op.selected = v),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      note.title,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    _MiniTag(label: op.subjectName, color: cs.onSurfaceVariant),
                    if (note.isPinned)
                      _MiniTag(label: '置顶', color: cs.primary),
                  ],
                ),
              ),
              IconButton(
                tooltip: note.isPinned ? '取消置顶' : '设为置顶',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                icon: Icon(
                  note.isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                  color: note.isPinned ? cs.primary : cs.onSurfaceVariant,
                ),
                onPressed: () => setState(() {
                  op.note = note.copyWith(isPinned: !note.isPinned);
                }),
              ),
              IconButton(
                tooltip: expanded ? '收起正文' : '展开正文预览',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                icon: Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                ),
                onPressed: () => setState(() {
                  if (expanded) {
                    _expandedNoteIds.remove(op.id);
                  } else {
                    _expandedNoteIds.add(op.id);
                  }
                }),
              ),
            ],
          ),
          Text(
            note.markdown,
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
            maxLines: expanded ? 20 : 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  Widget _buildQuizCard(BuildContext context, StagedQuizQuestionOp op) {
    final cs = Theme.of(context).colorScheme;
    final q = op.question;
    final kindLabel = switch (q.kind) {
      QuizQuestionKind.single => '单选',
      QuizQuestionKind.multi => '多选',
      QuizQuestionKind.judge => '判断',
      QuizQuestionKind.flashcard => '闪卡',
    };

    return _StagedCardShell(
      selected: op.selected,
      enabled: op.isValid,
      onChanged: (v) => setState(() => op.selected = v),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _MiniTag(label: kindLabel, color: cs.primary),
              _MiniTag(label: q.chapter, color: cs.onSurfaceVariant),
              _MiniTag(label: op.subjectName, color: cs.onSurfaceVariant),
              if (op.validationWarning != null)
                _MiniTag(label: '需修正：${op.validationWarning}', color: cs.error),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            q.stem,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
          if (q.options.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (final entry in q.options.entries)
              Text(
                '${entry.key}. ${entry.value}',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
          ],
          const SizedBox(height: 4),
          Text(
            '答案：${q.answer}${q.explanation.isNotEmpty ? ' · ${q.explanation}' : ''}',
            style: TextStyle(
              fontSize: 11.5,
              color: cs.primary,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(BuildContext context, {required bool wide}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: wide ? 18 : 14,
        vertical: 11,
      ),
      child: switch (_stage) {
        _WorkbenchStage.input => Wrap(
          alignment: WrapAlignment.spaceBetween,
          runAlignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            if (wide)
              Text(
                'Ctrl+Enter 开始分析 · 预览确认后再落库',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              )
            else
              const SizedBox.shrink(),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  onPressed: _extractingFiles ? null : _startAnalyze,
                  icon: const Icon(Icons.auto_awesome, size: 16),
                  label: const Text('开始分析预览'),
                ),
              ],
            ),
          ],
        ),
        _WorkbenchStage.analyzing => Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            Text(
              '可随时中止请求，不会写入任何数据',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            TextButton(
              onPressed: () => _cancelToken?.cancel(),
              child: const Text('取消'),
            ),
          ],
        ),
        _WorkbenchStage.preview => Wrap(
          alignment: WrapAlignment.spaceBetween,
          runAlignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton.icon(
                  onPressed: _committing
                      ? null
                      : () => setState(() => _stage = _WorkbenchStage.input),
                  icon: const Icon(Icons.arrow_back, size: 15),
                  label: const Text('返回修改'),
                ),
                OutlinedButton(
                  onPressed: _committing ? null : _startAnalyze,
                  child: const Text('重新生成'),
                ),
              ],
            ),
            FilledButton.icon(
              onPressed:
                  (_committing ||
                      _plan == null ||
                      _plan!.hasUnresolvedAmbiguity ||
                      _plan!.selectedCount == 0)
                  ? null
                  : _confirmCommit,
              icon: _committing
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check_rounded, size: 16),
              label: Text(
                (_plan?.hasUnresolvedAmbiguity ?? false)
                    ? '请先确认归属科目'
                    : '确认写入 (${_plan?.selectedCount ?? 0} 项)',
              ),
            ),
          ],
        ),
      },
    );
  }
}

class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({
    required this.attachment,
    required this.onRemove,
  });

  final AiAttachment attachment;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final isErr = attachment.hasError;

    final subtitle = isErr
        ? attachment.errorMessage!
        : [
            if (attachment.pageCount > 0) '${attachment.pageCount} 页',
            if (attachment.extractedText.isNotEmpty)
              '${attachment.extractedText.length} 字',
            if (attachment.imageBytes != null) '图片',
            if (attachment.scannedImages.isNotEmpty)
              '扫描转图 ${attachment.scannedImages.length} 页',
            if (attachment.wasTruncated) '已裁剪',
          ].join(' · ');

    return Container(
      constraints: const BoxConstraints(maxWidth: 320),
      padding: const EdgeInsets.fromLTRB(9, 6, 4, 6),
      decoration: BoxDecoration(
        color: isErr
            ? cs.error.withValues(alpha: 0.08)
            : wsColors.cardBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isErr ? cs.error.withValues(alpha: 0.45) : wsColors.subtleBorder,
          width: 0.75,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isErr
                ? Icons.error_outline
                : (attachment.kind == AiAttachmentKind.image
                      ? Icons.image_outlined
                      : Icons.description_outlined),
            size: 16,
            color: isErr ? cs.error : cs.primary,
          ),
          const SizedBox(width: 7),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  attachment.name,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11,
                      color: isErr ? cs.error : cs.onSurfaceVariant,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: '移除附件',
            visualDensity: VisualDensity.compact,
            iconSize: 15,
            icon: const Icon(Icons.close),
            onPressed: onRemove,
          ),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.message,
    required this.showSettingsAction,
    required this.onOpenSettings,
    required this.onRetry,
  });

  final String message;
  final bool showSettingsAction;
  final VoidCallback onOpenSettings;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: cs.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.error.withValues(alpha: 0.35), width: 0.75),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 17, color: cs.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 12.5, color: cs.error),
            ),
          ),
          if (showSettingsAction)
            TextButton(
              onPressed: onOpenSettings,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              child: const Text('去配置'),
            ),
          TextButton(
            onPressed: onRetry,
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

class _PreviewSectionHeader extends StatelessWidget {
  const _PreviewSectionHeader({
    required this.title,
    required this.count,
    required this.selectedCount,
    required this.onToggleAll,
  });

  final String title;
  final int count;
  final int selectedCount;
  final ValueChanged<bool> onToggleAll;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final allSelected = selectedCount == count && count > 0;
    return Row(
      children: [
        Text(
          '$title（$selectedCount/$count）',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
            fontFeatures: tabularFigureFeatures,
          ),
        ),
        const Spacer(),
        TextButton(
          onPressed: () => onToggleAll(!allSelected),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          child: Text(
            allSelected ? '取消全选' : '全选',
            style: const TextStyle(fontSize: 11.5),
          ),
        ),
      ],
    );
  }
}

class _StagedCardShell extends StatelessWidget {
  const _StagedCardShell({
    required this.selected,
    required this.enabled,
    required this.onChanged,
    required this.child,
  });

  final bool selected;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final wsColors = WorkspaceColors.of(context);
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(6, 8, 10, 8),
      decoration: BoxDecoration(
        color: wsColors.cardBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: !enabled
              ? cs.error.withValues(alpha: 0.4)
              : (selected
                    ? cs.primary.withValues(alpha: 0.35)
                    : wsColors.subtleBorder),
          width: 0.75,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            value: selected,
            onChanged: enabled ? (v) => onChanged(v ?? false) : null,
            visualDensity: VisualDensity.compact,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: child,
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.11),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
