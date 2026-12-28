import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../../models/ai/ai_action_plan.dart';
import '../../models/ai/ai_chat_models.dart';
import '../../models/ai/ai_context_snapshot.dart';
import '../../models/workspace/workspace_models.dart';
import '../../providers/ai_chat_provider.dart';
import '../../providers/cloud_sync_provider.dart';
import '../../providers/schedule_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/agent/agent_tools.dart';
import '../../services/ai_commit_coordinator.dart';
import '../../services/ai_gateway_service.dart';
import '../../services/database_service.dart';
import '../../services/document_extract_service.dart';
import '../../services/server_contracts.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../widgets/ai_chat/ai_markdown_body.dart';
import '../../widgets/ai_chat/ai_plan_preview_card.dart';
import '../../widgets/ai_consent_dialog.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';
import '../../widgets/motion_widgets.dart';
import '../workspace/account_auth_dialog.dart';

/// 简课表 V3 一级 AI 对话主屏幕（DeepSeek 风格极简对话 + 跨模块预览落库）：
/// - 桌面端 (`>= 840px`)：可折叠 260px 分组历史侧栏 + 居中空态欢迎/多轮对话流 + 底部状态胶囊；
/// - 移动端 (`< 840px`，兼容至 `380dp`)：Drawer 抽屉历史侧栏 + 紧凑顶栏 + 零溢出响应式输入卡。
class AiChatPage extends StatefulWidget {
  const AiChatPage({
    super.key,
    this.onOpenAiSettings,
    this.onOpenSubject,
    this.gatewayOverride,
    this.dbOverride,
    @visibleForTesting this.clipboardImageReader,
  });

  final VoidCallback? onOpenAiSettings;
  final ValueChanged<String>? onOpenSubject;
  final AiGateway? gatewayOverride;
  final DatabaseService? dbOverride;
  final Future<ClipboardImagePayload?> Function()? clipboardImageReader;

  @override
  State<AiChatPage> createState() => _AiChatPageState();
}

class _AiChatPageState extends State<AiChatPage> {
  static const _uuid = Uuid();
  static final RegExp _whitespaceRx = RegExp(r'\s+');

  static const _scenarios = <({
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

  final GlobalKey<ScaffoldState> _mobileScaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _promptCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _promptFocus = FocusNode();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _threadScrollCtrl = ScrollController();

  bool _sidebarExpanded = true;
  bool _showSidebarSearch = false;
  bool _extractingFiles = false;
  bool _undoingHistory = false;
  String? _committingMessageId;
  String? _undoingMessageId;
  final Set<String> _expandedReasoningIds = {};
  final Set<String> _expandedErrorDetailIds = {};
  bool _streamingReasoningExpanded = false;

  int _lastObservedMessageCount = 0;
  AiChatProvider? _attachedChat;

  @override
  void initState() {
    super.initState();
    final chat = context.read<AiChatProvider>();
    _promptCtrl.text = chat.draftPrompt;
    _searchCtrl.text = chat.searchQuery;
    _lastObservedMessageCount = chat.activeMessages.length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final provider = context.read<AiChatProvider>();
      if (!provider.initialized && !provider.lazyInit) {
        provider.init();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextChat = context.read<AiChatProvider>();
    if (!identical(_attachedChat, nextChat)) {
      _attachedChat?.removeListener(_onChatProviderChanged);
      _attachedChat = nextChat;
      _attachedChat!.addListener(_onChatProviderChanged);
      _syncDraftController(nextChat);
      _lastObservedMessageCount = nextChat.activeMessages.length;
    }
  }

  void _onChatProviderChanged() {
    final chat = _attachedChat;
    if (!mounted || chat == null) return;
    _syncDraftController(chat);
    if (chat.activeMessages.length != _lastObservedMessageCount) {
      _lastObservedMessageCount = chat.activeMessages.length;
      if (chat.activeMessages.isNotEmpty) {
        _scrollToBottomSoon();
      }
    }
  }

  @override
  void dispose() {
    _attachedChat?.removeListener(_onChatProviderChanged);
    _promptCtrl.dispose();
    _searchCtrl.dispose();
    _promptFocus.dispose();
    _searchFocus.dispose();
    _threadScrollCtrl.dispose();
    super.dispose();
  }

  CloudSyncProvider? _tryWatchCloud(BuildContext context) {
    try {
      return context.watch<CloudSyncProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  CloudSyncProvider? _tryReadCloud(BuildContext context) {
    try {
      return context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  void _syncDraftController(AiChatProvider chat) {
    if (_promptCtrl.text != chat.draftPrompt) {
      _promptCtrl.value = TextEditingValue(
        text: chat.draftPrompt,
        selection: TextSelection.collapsed(offset: chat.draftPrompt.length),
      );
    }
    if (_searchCtrl.text != chat.searchQuery) {
      _searchCtrl.value = TextEditingValue(
        text: chat.searchQuery,
        selection: TextSelection.collapsed(offset: chat.searchQuery.length),
      );
    }
  }

  void _scrollToBottomSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_threadScrollCtrl.hasClients) return;
      final maxExtent = _threadScrollCtrl.position.maxScrollExtent;
      if (MediaQuery.disableAnimationsOf(context)) {
        _threadScrollCtrl.jumpTo(maxExtent);
      } else {
        _threadScrollCtrl.animateTo(
          maxExtent,
          duration: AppMotion.duration(
            context,
            const Duration(milliseconds: 220),
          ),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  AiContextSnapshot _buildContextSnapshot(BuildContext context) {
    final schedule = context.read<ScheduleProvider>();
    final workspace = context.read<WorkspaceProvider>();
    return AiContextSnapshot(
      semesterId: schedule.activeSetId,
      semesterName: schedule.activeSet?.name ?? '我的课表',
      semesterStart: schedule.semesterStart,
      timeSlots: schedule.timeSlots,
      subjects: workspace.subjects.map((s) => s.subject).toList(),
      courses: schedule.courses,
      pendingTasks: workspace.pendingTasks,
      now: DateTime.now(),
      subjectSummaries: workspace.subjects,
    );
  }

  Future<bool> _ensureConsent(
    BuildContext context,
    SettingsProvider settings,
  ) async {
    final shareContext = settings.aiShareWorkspaceContext;
    final scope = shareContext
        ? '本次输入的对话内容、手动添加的文档正文/图片，以及当前学期课程名、排课槽位、未完成 DDL 与错题本摘要（用于精准消歧与多轮问答）。'
        : '隐私精简模式：仅包含本次对话输入与手动添加的文档正文/图片，不附带已有课表、DDL 或错题本记录。';
    return AiConsentDialog.ensureConsented(
      context,
      settings: settings,
      routeMode: settings.aiRouteMode,
      dataScopeSummary: scope,
    );
  }

  AiGateway? _resolveEffectiveGateway(
    SettingsProvider settings,
    CloudSyncProvider? cloud,
  ) {
    if (widget.gatewayOverride != null) return widget.gatewayOverride;
    if (settings.aiRouteMode == AiRouteMode.serverManaged) {
      final token = cloud?.session?.accessToken;
      if (token != null && token.trim().isNotEmpty) {
        final cfg = settings.buildAiGatewayConfig(userAccessToken: token);
        if (cfg.isReady) {
          return UnifiedAiGateway(
            config: cfg,
            tokenProvider: cloud?.ensureValidAccessToken,
          );
        }
      }
    }
    return null;
  }

  bool _ensureGatewayConfiguredBeforeConsent(
    SettingsProvider settings,
    CloudSyncProvider? cloud,
    AiChatProvider chat,
    AiGateway? effectiveGateway,
  ) {
    if (effectiveGateway != null || chat.hasGatewayOverride) return true;
    final cfg = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    if (cfg.isReady) return true;
    chat.reportConfigurationRequired(cfg);
    return false;
  }

  Future<void> _send() async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming || _extractingFiles) return;

    final usable = chat.draftAttachments.where((a) => a.hasUsableContent).toList();
    final prompt = _promptCtrl.text.trim();
    if (prompt.isEmpty && usable.isEmpty) {
      AppToast.show(context, '请先输入你的问题或指令，或添加文档/图片');
      return;
    }

    final settings = context.read<SettingsProvider>();
    final cloud = _tryReadCloud(context);
    final effectiveGateway = _resolveEffectiveGateway(settings, cloud);

    if ((prompt == '/compact' || prompt.startsWith('/compact ')) &&
        usable.isEmpty) {
      if (chat.isCompacting) return;
      final needsExternalConsent =
          effectiveGateway != null ||
          chat.hasGatewayOverride ||
          settings
              .buildAiGatewayConfig(userAccessToken: cloud?.session?.accessToken)
              .isReady;
      var consentOk = false;
      if (needsExternalConsent && chat.activeConversationId != null) {
        consentOk = await _ensureConsent(context, settings);
        if (!consentOk || !mounted) return;
      }
      final beforeCount = chat.activeCompactions.length;
      chat.setDraftPrompt(prompt);
      await chat.sendMessage(
        gateway: effectiveGateway,
        settings: settings,
        consentGranted: consentOk,
      );
      if (!mounted) return;
      if (chat.activeCompactions.length > beforeCount) {
        final latest = chat.activeCompactions.last;
        AppToast.show(
          context,
          '已压缩上下文摘要（覆盖 ${latest.sourceMessageCount} 条记录）',
        );
      } else if (chat.errorMessage != null) {
        AppToast.show(context, chat.errorMessage!);
      }
      return;
    }

    // 先校验 AI 配置就绪，再展示首次外发授权弹窗，避免未配 Key 时先弹窗后报错
    if (!_ensureGatewayConfiguredBeforeConsent(
      settings,
      cloud,
      chat,
      effectiveGateway,
    )) {
      return;
    }

    final snapshot = _buildContextSnapshot(context);
    final consented = await _ensureConsent(context, settings);
    if (!consented || !mounted) return;

    chat.setDraftPrompt(prompt);

    await chat.sendMessage(
      gateway: effectiveGateway,
      settings: settings,
      contextSnapshot: snapshot,
      consentGranted: true,
    );
    if (mounted) _scrollToBottomSoon();
  }

  Future<void> _compactContext() async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming || chat.isCompacting) return;

    final settings = context.read<SettingsProvider>();
    final cloud = _tryReadCloud(context);
    final effectiveGateway = _resolveEffectiveGateway(settings, cloud);
    final needsExternalConsent =
        effectiveGateway != null || settings.buildAiGatewayConfig().isReady;
    var consentOk = false;
    if (needsExternalConsent && chat.activeConversationId != null) {
      consentOk = await _ensureConsent(context, settings);
      if (!consentOk || !mounted) return;
    }
    final created = await chat.compactNow(
      gateway: effectiveGateway,
      settings: settings,
      consentGranted: consentOk,
    );
    if (!mounted) return;
    if (created != null) {
      AppToast.show(
        context,
        '已压缩上下文摘要（覆盖 ${created.sourceMessageCount} 条记录）',
      );
    } else {
      AppToast.show(
        context,
        chat.errorMessage ?? '暂无可压缩的历史对话',
      );
    }
  }

  Future<void> _retryMessage(
    BuildContext context,
    String messageId, {
    bool retryTextOnly = false,
  }) async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming) return;

    final settings = context.read<SettingsProvider>();
    final snapshot = _buildContextSnapshot(context);
    final cloud = _tryReadCloud(context);
    final effectiveGateway = _resolveEffectiveGateway(settings, cloud);
    if (!_ensureGatewayConfiguredBeforeConsent(
      settings,
      cloud,
      chat,
      effectiveGateway,
    )) {
      return;
    }
    final consented = await _ensureConsent(context, settings);
    if (!consented || !mounted) return;

    await chat.retryMessage(
      messageId,
      retryTextOnly: retryTextOnly,
      gateway: effectiveGateway,
      settings: settings,
      contextSnapshot: snapshot,
      consentGranted: true,
    );
    if (mounted) _scrollToBottomSoon();
  }

  Future<void> _pickFiles({required bool imagesOnly}) async {
    final chat = context.read<AiChatProvider>();
    final settings = context.read<SettingsProvider>();
    setState(() => _extractingFiles = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: imagesOnly ? FileType.image : FileType.any,
        allowMultiple: true,
      );
      if (result == null || !mounted) return;
      final paths = result.paths
          .whereType<String>()
          .where((p) => p.trim().isNotEmpty)
          .toList();
      if (paths.isEmpty) return;

      final extracted = <AiAttachment>[];
      final existingPaths = chat.draftAttachments
          .map((a) => a.path)
          .whereType<String>()
          .toSet();
      for (final path in paths) {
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
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '添加附件失败，请确认文件可读后重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _extractingFiles = false);
      }
    }
  }

  Future<ClipboardImagePayload?> _readClipboardImage() {
    final reader =
        widget.clipboardImageReader ??
        DesktopWindowService.instance.readClipboardImage;
    return reader();
  }

  Future<void> _pasteClipboardImageOnCtrlV() async {
    // UI-08：防止并发 Ctrl+V 重入，并捕获剪贴板图片提取异常
    if (_extractingFiles || !mounted) return;
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming) return;
    final settings = context.read<SettingsProvider>();
    setState(() => _extractingFiles = true);
    try {
      final imgPayload = await _readClipboardImage();
      if (!mounted || imgPayload == null) return;
      if (imgPayload.hasFilePath) {
        final att = await DocumentExtractService.extractFromFile(
          imgPayload.filePath!,
          routeMode: settings.aiRouteMode,
        );
        if (!mounted) return;
        chat.addDraftAttachments([att]);
      } else if (imgPayload.hasBytes) {
        final att = await DocumentExtractService.extractFromBytes(
          bytes: imgPayload.bytes!,
          fileName: imgPayload.name ?? 'clipboard.bmp',
          mimeTypeOverride: imgPayload.mimeType ?? 'image/bmp',
          routeMode: settings.aiRouteMode,
        );
        if (!mounted) return;
        chat.addDraftAttachments([att]);
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '粘贴剪贴板图片失败，请重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _extractingFiles = false);
      }
    }
  }

  Future<void> _pasteFromClipboard() async {
    if (_extractingFiles || !mounted) return;
    final chat = context.read<AiChatProvider>();
    final settings = context.read<SettingsProvider>();
    setState(() => _extractingFiles = true);
    try {
      final imgPayload = await _readClipboardImage();
      if (!mounted) return;

      if (imgPayload != null) {
        if (imgPayload.hasFilePath) {
          final att = await DocumentExtractService.extractFromFile(
            imgPayload.filePath!,
            routeMode: settings.aiRouteMode,
          );
          if (!mounted) return;
          chat.addDraftAttachments([att]);
          return;
        }
        if (imgPayload.hasBytes) {
          final att = await DocumentExtractService.extractFromBytes(
            bytes: imgPayload.bytes!,
            fileName: imgPayload.name ?? 'clipboard.bmp',
            mimeTypeOverride: imgPayload.mimeType ?? 'image/bmp',
            routeMode: settings.aiRouteMode,
          );
          if (!mounted) return;
          chat.addDraftAttachments([att]);
          return;
        }
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '读取剪贴板图片失败，请重试',
          ),
          isError: true,
        );
      }
      return;
    } finally {
      if (mounted) {
        setState(() => _extractingFiles = false);
      }
    }

    final clipText = await Clipboard.getData(Clipboard.kTextPlain);
    final text = clipText?.text?.trim() ?? '';
    if (!mounted) return;
    if (text.isEmpty) {
      AppToast.show(context, '剪贴板中暂无可用的截图或文字内容');
      return;
    }
    if (text.length > 400) {
      final budgeted = DocumentExtractService.budgetDocumentText(text);
      chat.addDraftAttachments([
        AiAttachment(
          id: _uuid.v4(),
          name: '剪贴板文本 (${text.length}字).txt',
          kind: AiAttachmentKind.text,
          mimeType: 'text/plain',
          sizeBytes: text.length,
          extractedText: budgeted.text,
          wasTruncated: budgeted.wasTruncated,
          truncationNote: budgeted.truncationNote,
        ),
      ]);
    } else {
      final current = _promptCtrl.text.trim();
      final next = current.isEmpty ? text : '$current\n$text';
      chat.setDraftPrompt(next);
    }
  }

  Future<void> _commitPlan(AiChatMessage message, AiActionPlan plan) async {
    if (_committingMessageId != null) return;
    if (plan.hasUnresolvedAmbiguity || plan.selectedCount == 0) return;

    setState(() => _committingMessageId = message.id);
    try {
      final chat = context.read<AiChatProvider>();
      final result = await AiCommitCoordinator.commit(
        context: context,
        plan: plan,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      chat.recordMessageUndo(message.id, result.undoSnapshot);
      await chat.markPlanCommitted(message.id, updatedPlan: plan);
      if (!mounted) return;
      AppToast.show(context, result.buildSummaryMessage());
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '写入本地数据失败，请稍后重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _committingMessageId = null);
    }
  }

  Future<void> _undoMessageCommit(
    AiChatMessage message,
    AiUndoSnapshot snapshot,
  ) async {
    if (_undoingMessageId != null) return;
    setState(() => _undoingMessageId = message.id);
    try {
      final chat = context.read<AiChatProvider>();
      final undoResult = await AiCommitCoordinator.undo(
        context: context,
        snapshot: snapshot,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      chat.clearMessageUndo(message.id);
      await chat.markPlanUndone(message.id);
      if (!mounted) return;
      AppToast.show(context, undoResult.buildSummaryMessage());
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '撤销失败，请稍后重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _undoingMessageId = null);
    }
  }

  Future<void> _undoGlobalHistory(AiUndoSnapshot snapshot) async {
    if (_undoingHistory) return;
    setState(() => _undoingHistory = true);
    try {
      final chat = context.read<AiChatProvider>();
      final undoResult = await AiCommitCoordinator.undo(
        context: context,
        snapshot: snapshot,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      final matchedMsgId = chat.findMessageIdForUndoSnapshot(snapshot);
      if (matchedMsgId != null) {
        chat.clearMessageUndo(matchedMsgId);
        await chat.markPlanUndone(matchedMsgId);
      }
      if (mounted) {
        AppToast.show(context, undoResult.buildSummaryMessage());
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '撤销失败，请稍后重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _undoingHistory = false);
    }
  }

  /// 一键将 AI 回复保存为指定课程空间的 Markdown 速记。
  Future<void> _saveReplyAsNote(AiChatMessage message) async {
    final content = message.content.trim().isNotEmpty
        ? message.content.trim()
        : (message.plan?.reply.trim().isNotEmpty == true
              ? message.plan!.reply.trim()
              : (message.plan?.summary.trim() ?? ''));
    if (content.isEmpty) return;

    WorkspaceProvider? ws;
    try {
      ws = context.read<WorkspaceProvider>();
    } on ProviderNotFoundException {
      ws = null;
    }
    if (ws == null) return;

    final subjects = ws.subjects.map((s) => s.subject).toList();
    if (subjects.isEmpty) {
      AppToast.show(context, '当前学期还没有课程空间，请先添加一门课程', isError: true);
      return;
    }

    // 自动优先匹配回复文本或对话标题中提及的课程
    var selectedSubjectId = subjects.first.id;
    final convTitle = context.read<AiChatProvider>().activeConversation?.title ?? '';
    for (final s in subjects) {
      if (content.contains(s.name) || convTitle.contains(s.name)) {
        selectedSubjectId = s.id;
        break;
      }
    }

    final firstLine = content
        .split('\n')
        .map((l) => l.replaceAll(RegExp(r'^[#>*\-\s]+'), '').trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => 'AI 课堂速记');
    final defaultTitle = firstLine.length > 28
        ? '${firstLine.substring(0, 28)}…'
        : firstLine;
    final titleCtrl = TextEditingController(text: defaultTitle);

    // UI-03：由 OwnedControllersScope 随退场动画完成释放 titleCtrl
    final submittedTitle = await showDialog<String>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [titleCtrl],
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('存为课程速记'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: selectedSubjectId,
                    decoration: const InputDecoration(
                      labelText: '归属课程空间',
                      isDense: true,
                    ),
                    items: [
                      for (final s in subjects)
                        DropdownMenuItem(
                          value: s.id,
                          child: Text(s.name, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        setDialogState(() => selectedSubjectId = v);
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: titleCtrl,
                    decoration: const InputDecoration(
                      labelText: '速记标题',
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(titleCtrl.text.trim()),
                child: const Text('保存速记'),
              ),
            ],
          ),
        ),
      ),
    );
    if (submittedTitle == null || !mounted) return;
    final finalTitle = submittedTitle.isEmpty ? 'AI 课堂速记' : submittedTitle;

    try {
      await ws.saveNote(
        CourseNote(
          subjectId: selectedSubjectId,
          title: finalTitle,
          markdown: content,
        ),
      );
      if (!mounted) return;
      final targetSubj = subjects.firstWhere((s) => s.id == selectedSubjectId);
      AppToast.show(
        context,
        '已保存到「${targetSubj.name}」速记',
        actionLabel: widget.onOpenSubject != null ? '查看' : null,
        onAction: widget.onOpenSubject != null
            ? () => widget.onOpenSubject!(targetSubj.id)
            : null,
        duration: const Duration(milliseconds: 4000),
      );
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '保存速记失败，请稍后重试',
          ),
          isError: true,
        );
      }
    }
  }

  Future<void> _renameConversationDialog(AiChatConversation conv) async {
    final ctrl = TextEditingController(text: conv.title);
    // UI-03：由 OwnedControllersScope 随退场动画完成释放 ctrl
    final nextTitle = await showDialog<String>(
      context: context,
      builder: (ctx) => OwnedControllersScope(
        controllers: [ctrl],
        builder: (ctx) => AlertDialog(
          title: const Text('重命名对话'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: '对话标题'),
            onSubmitted: (_) => Navigator.of(ctx).pop(ctrl.text.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(null),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (nextTitle != null && nextTitle.isNotEmpty && mounted) {
      await context.read<AiChatProvider>().renameConversation(
        conv.id,
        nextTitle,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final cloud = _tryWatchCloud(context);

    return Focus(
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.keyV &&
            HardwareKeyboard.instance.isControlPressed &&
            !HardwareKeyboard.instance.isAltPressed &&
            !HardwareKeyboard.instance.isMetaPressed &&
            !HardwareKeyboard.instance.isShiftPressed) {
          unawaited(_pasteClipboardImageOnCtrlV());
        }
        // 始终返回 ignored，避免拦截 TextField 正常的 Ctrl+V 文本粘贴
        return KeyEventResult.ignored;
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = isDesktopLayout(constraints.maxWidth);
          if (wide) {
            return CallbackShortcuts(
              bindings: {
                const SingleActivator(
                  LogicalKeyboardKey.keyO,
                  control: true,
                  shift: true,
                ): () => context.read<AiChatProvider>().startNewConversation(),
              },
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AnimatedSwitcher(
                    duration: AppMotion.duration(
                      context,
                      AppMotion.defaultEffectsDuration,
                    ),
                    reverseDuration: AppMotion.duration(
                      context,
                      AppMotion.modalExitDuration,
                    ),
                    switchInCurve: AppMotion.spatialEnterCurve,
                    switchOutCurve: AppMotion.spatialExitCurve,
                    transitionBuilder: (child, animation) => ClipRect(
                      child: SizeTransition(
                        axis: Axis.horizontal,
                        axisAlignment: 1.0,
                        sizeFactor: animation,
                        child: FadeTransition(opacity: animation, child: child),
                      ),
                    ),
                    child: _sidebarExpanded
                        ? RepaintBoundary(
                            key: const ValueKey('ai_history_sidebar_open'),
                            child: SizedBox(
                              width: 261,
                              child: OverflowBox(
                                minWidth: 261,
                                maxWidth: 261,
                                alignment: Alignment.centerRight,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    SizedBox(
                                      width: 260,
                                      child: _buildHistorySidebar(
                                        context,
                                        settings: settings,
                                        cloud: cloud,
                                        inDrawer: false,
                                      ),
                                    ),
                                    VerticalDivider(
                                      width: 1,
                                      color: WorkspaceColors.of(
                                        context,
                                      ).subtleBorder,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey('ai_history_sidebar_closed'),
                          ),
                  ),
                  Expanded(
                    child: RepaintBoundary(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildDesktopHeader(context, settings, cloud),
                          Expanded(
                            child: _buildMainCanvas(
                              context,
                              settings: settings,
                              wide: true,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          // 窄屏（< 840px，支持 380dp）：nested Scaffold + Drawer 历史侧栏
          final drawerWidth = math.min(304.0, constraints.maxWidth * 0.82);
          return Scaffold(
            key: _mobileScaffoldKey,
            drawer: Drawer(
              width: drawerWidth,
              child: SafeArea(
                child: _buildHistorySidebar(
                  context,
                  settings: settings,
                  cloud: cloud,
                  inDrawer: true,
                ),
              ),
            ),
            appBar: _buildMobileAppBar(context, settings, cloud),
            body: _buildMainCanvas(
              context,
              settings: settings,
              wide: false,
            ),
          );
        },
      ),
    );
  }

  PreferredSizeWidget _buildMobileAppBar(
    BuildContext context,
    SettingsProvider settings,
    CloudSyncProvider? cloud,
  ) {
    final cs = Theme.of(context).colorScheme;
    return AppBar(
      toolbarHeight: 48,
      leadingWidth: 44,
      leading: IconButton(
        tooltip: '历史对话',
        icon: const Icon(Icons.menu),
        onPressed: () => _mobileScaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 4,
      title: Selector<AiChatProvider, String>(
        selector: (_, c) => c.activeConversation?.title ?? 'AI 学习助手',
        builder: (context, activeTitle, _) => Text(
          activeTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTypography.uiStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w600,
            color: cs.onSurface,
          ),
        ),
      ),
      actions: [
        IconButton(
          tooltip: '开启新对话',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add_comment_outlined, size: 20),
          onPressed: () => context.read<AiChatProvider>().startNewConversation(),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Center(
            child: _ModelStatusPill(
              settings: settings,
              cloud: cloud,
              maxWidth: 108,
              onTap: () => _openQuickLoginOrSettings(context, settings, cloud),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopHeader(
    BuildContext context,
    SettingsProvider settings,
    CloudSyncProvider? cloud,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);

    return Selector<AiChatProvider, ({String? title, bool showBorder})>(
      selector: (_, c) => (
        title: c.activeConversation?.title,
        showBorder: c.activeMessages.isNotEmpty || c.isStreaming,
      ),
      builder: (context, header, _) => DesktopHeaderBar(
        showBottomBorder: header.showBorder,
        leading: [
          if (!_sidebarExpanded) ...[
            Container(
              key: const Key('ai_collapsed_pill'),
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                color: wsColors.cardBg,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: wsColors.subtleBorder, width: 0.75),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '展开历史侧栏',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    iconSize: 16,
                    icon: const Icon(Icons.view_sidebar_outlined),
                    onPressed: () => setState(() => _sidebarExpanded = true),
                  ),
                  IconButton(
                    tooltip: '搜索历史对话',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    iconSize: 16,
                    icon: const Icon(Icons.search),
                    onPressed: () {
                      setState(() {
                        _sidebarExpanded = true;
                        _showSidebarSearch = true;
                      });
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _searchFocus.requestFocus();
                      });
                    },
                  ),
                  IconButton(
                    tooltip: '开启新对话',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    iconSize: 16,
                    icon: const Icon(Icons.add_circle_outline),
                    onPressed: () =>
                        context.read<AiChatProvider>().startNewConversation(),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
          ],
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Text(
              header.title ?? '新对话',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.uiStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color:
                    header.title != null ? cs.onSurface : cs.onSurfaceVariant,
              ),
            ),
          ),
        ],
        trailing: [
          _ModelStatusPill(
            settings: settings,
            cloud: cloud,
            maxWidth: 200,
            onTap: () => _openQuickLoginOrSettings(context, settings, cloud),
          ),
          if (widget.onOpenAiSettings != null) ...[
            const SizedBox(width: 4),
            IconButton(
              tooltip: 'AI 与云同步设置',
              visualDensity: VisualDensity.compact,
              iconSize: 17,
              icon: const Icon(Icons.tune_outlined),
              onPressed: widget.onOpenAiSettings,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHistorySidebar(
    BuildContext context, {
    required SettingsProvider settings,
    required CloudSyncProvider? cloud,
    required bool inDrawer,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);

    return Selector<
      AiChatProvider,
      ({
        List<AiChatConversation> conversations,
        String? activeId,
        String searchQuery,
        bool loading,
      })
    >(
      selector: (_, c) => (
        conversations: c.conversations,
        activeId: c.activeConversationId,
        searchQuery: c.searchQuery,
        loading: c.loadingConversations,
      ),
      builder: (context, data, _) {
        final chat = context.read<AiChatProvider>();
        final grouped = groupConversationsByTime(data.conversations);
        return Container(
          key: const Key('ai_chat_sidebar'),
          color: wsColors.sidebarBg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部栏：标题 + 搜索 + 折叠
              Container(
                height: ScheduleDim.desktopToolbarHeight,
                padding: const EdgeInsets.fromLTRB(14, 0, 6, 0),
                child: Row(
                  children: [
                    Icon(Icons.auto_awesome, size: 17, color: cs.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'AI 学习助手',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.uiStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: _showSidebarSearch ? '收起搜索' : '搜索历史对话',
                      visualDensity: VisualDensity.compact,
                      iconSize: 17,
                      icon: Icon(_showSidebarSearch ? Icons.close : Icons.search),
                      onPressed: () {
                        setState(() {
                          _showSidebarSearch = !_showSidebarSearch;
                        });
                        if (_showSidebarSearch) {
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _searchFocus.requestFocus();
                          });
                        } else if (data.searchQuery.isNotEmpty) {
                          chat.setSearchQuery('');
                        }
                      },
                    ),
                    IconButton(
                      tooltip: inDrawer ? '关闭侧栏' : '收起历史侧栏',
                      visualDensity: VisualDensity.compact,
                      iconSize: 17,
                      icon: Icon(
                        inDrawer ? Icons.close : Icons.view_sidebar_outlined,
                      ),
                      onPressed: () {
                        if (inDrawer) {
                          Navigator.of(context).pop();
                        } else {
                          setState(() => _sidebarExpanded = false);
                        }
                      },
                    ),
                  ],
                ),
              ),

              if (_showSidebarSearch)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
                  child: SizedBox(
                    height: 34,
                    child: TextField(
                      controller: _searchCtrl,
                      focusNode: _searchFocus,
                      onChanged: (v) => chat.setSearchQuery(v),
                      style: AppTypography.uiStyle(fontSize: 12.5),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '搜索历史对话…',
                        hintStyle: AppTypography.uiStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                        prefixIcon: const Icon(Icons.search, size: 15),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 30,
                          maxHeight: 32,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                        ),
                        suffixIcon: _searchCtrl.text.isNotEmpty
                            ? IconButton(
                                tooltip: '清空搜索',
                                padding: EdgeInsets.zero,
                                icon: const Icon(Icons.clear, size: 14),
                                onPressed: () => chat.setSearchQuery(''),
                              )
                            : null,
                      ),
                    ),
                  ),
                ),

              // 开启新对话 Pill CTA
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
                child: OutlinedButton.icon(
                  key: const Key('ai_chat_new_btn'),
                  onPressed: () async {
                    await chat.startNewConversation();
                    if (inDrawer && context.mounted) {
                      Navigator.of(context).pop();
                    }
                  },
                  style: OutlinedButton.styleFrom(
                    backgroundColor: wsColors.cardBg,
                    minimumSize: const Size(double.infinity, 36),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999),
                    ),
                    side: BorderSide(color: wsColors.subtleBorder, width: 0.75),
                  ),
                  icon: Icon(
                    Icons.add_comment_outlined,
                    size: 16,
                    color: cs.primary,
                  ),
                  label: Text(
                    '开启新对话',
                    style: AppTypography.uiStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ),

              // 按时间分组的历史列表
              Expanded(
                child: data.loading && data.conversations.isEmpty
                    ? const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : grouped.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Text(
                            data.searchQuery.trim().isNotEmpty
                                ? '没有找到匹配的历史对话'
                                : '暂无历史对话\n发送一条消息即可自动保存',
                            textAlign: TextAlign.center,
                            style: AppTypography.uiStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                              height: 1.5,
                            ),
                          ),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        children: [
                          for (final entry in grouped.entries) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
                              child: Text(
                                entry.key.label,
                                style: AppTypography.uiStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                            for (final conv in entry.value)
                              _ConversationHistoryTile(
                                conversation: conv,
                                selected: conv.id == data.activeId,
                                onTap: () async {
                                  await chat.selectConversation(conv.id);
                                  if (inDrawer && context.mounted) {
                                    Navigator.of(context).pop();
                                  }
                                },
                                onAction: (action) async {
                                  switch (action) {
                                    case 'pin':
                                      await chat.togglePinConversation(conv.id);
                                    case 'rename':
                                      await _renameConversationDialog(conv);
                                    case 'delete':
                                      await chat.deleteConversation(conv.id);
                                  }
                                },
                              ),
                          ],
                        ],
                      ),
              ),

              // 底部账号与 AI 引擎状态胶囊（对标图 4）
              Divider(color: wsColors.subtleBorder),
              Padding(
                padding: const EdgeInsets.all(8),
                child: _SidebarAccountEngineCapsule(
                  settings: settings,
                  cloud: cloud,
                  onTap: () {
                    if (inDrawer) Navigator.of(context).pop();
                    _openQuickLoginOrSettings(context, settings, cloud);
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMainCanvas(
    BuildContext context, {
    required SettingsProvider settings,
    required bool wide,
  }) {
    return Selector<AiChatProvider, bool>(
      selector: (_, c) => c.activeMessages.isNotEmpty || c.isStreaming,
      builder: (context, showThread, _) {
        if (!showThread) {
          return _buildEmptyCanvas(
            context,
            settings: settings,
            wide: wide,
          );
        }
        return _buildThreadCanvas(
          context,
          settings: settings,
          wide: wide,
        );
      },
    );
  }

  Widget _buildEmptyCanvas(
    BuildContext context, {
    required SettingsProvider settings,
    required bool wide,
  }) {
    final cs = Theme.of(context).colorScheme;
    final horizontalPad = wide ? 28.0 : 12.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPad,
            vertical: wide ? 24 : 14,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0.0, constraints.maxHeight - (wide ? 48 : 28)),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 740),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 居中欢迎头
                    Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: cs.primary.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(
                                Icons.auto_awesome,
                                size: 20,
                                color: cs.primary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                '你好，有什么我能帮你的吗？',
                                style: AppTypography.displayStyle(
                                  fontSize: wide ? 23 : 18,
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSurface,
                                  letterSpacing: -0.3,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '支持课程问答、大纲梳理、调课/DDL 提取、笔记出题与错题复盘',
                          style: AppTypography.uiStyle(
                            fontSize: 13,
                            color: cs.onSurfaceVariant,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                    const SizedBox(height: 22),

                    _buildProviderErrorBannerSlot(
                      context,
                      bottomPadding: 12,
                      hideIfLastMessageMatches: false,
                    ),

                    _buildComposerCard(
                      context,
                      settings: settings,
                      wide: wide,
                    ),
                    const SizedBox(height: 14),

                    // 快捷场景 Chips（仅监听 selectedWorkflow，打字与流式零重建）
                    Selector<AiChatProvider, AiWorkflowKind?>(
                      selector: (_, c) => c.selectedWorkflow,
                      builder: (context, selectedWorkflow, _) {
                        final chat = context.read<AiChatProvider>();
                        return Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            for (final tpl in _scenarios)
                              ChoiceChip(
                                avatar: Icon(tpl.icon, size: 14),
                                label: Text(
                                  tpl.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.uiStyle(fontSize: 12),
                                ),
                                visualDensity: VisualDensity.compact,
                                selected: selectedWorkflow == tpl.kind,
                                onSelected: (sel) {
                                  if (sel) {
                                    chat.setSelectedWorkflow(tpl.kind);
                                    if (_promptCtrl.text.trim().isEmpty) {
                                      chat.setDraftPrompt(tpl.hintPrompt);
                                    }
                                    _promptFocus.requestFocus();
                                  } else {
                                    chat.setSelectedWorkflow(null);
                                  }
                                },
                              ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 12),

                    if (wide)
                      Text(
                        '提示：可直接将课程大纲 (PDF/DOCX)、课件 (PPTX)、表格或课表截图拖入窗口，或 Ctrl+V 粘贴截图',
                        style: AppTypography.uiStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                        textAlign: TextAlign.center,
                      ),

                    // 持久会话级撤销横幅
                    ValueListenableBuilder<AiUndoSnapshot?>(
                      valueListenable: AiUndoHistory.instance.lastSnapshot,
                      builder: (context, lastUndo, _) {
                        if (lastUndo == null || lastUndo.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(top: 14),
                          child: _GlobalUndoBanner(
                            snapshot: lastUndo,
                            undoing: _undoingHistory,
                            onUndo: () => _undoGlobalHistory(lastUndo),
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
      },
    );
  }

  static bool _isToolResultError(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is Map && decoded['ok'] == false) return true;
    } catch (_) {}
    return false;
  }

  List<_ThreadDisplayEntry> _buildThreadEntries(
    List<AiChatMessage> rawMessages,
    List<AiChatCompaction> compactions,
  ) {
    final entries = <_ThreadDisplayEntry>[];
    AiChatMessage? lastUser;
    final pendingByCallId = <String, _ToolSummaryPillData>{};
    final pendingOrder = <String>[];
    final extraPending = <_ToolSummaryPillData>[];

    void resetPendingTools() {
      pendingByCallId.clear();
      pendingOrder.clear();
      extraPending.clear();
    }

    List<_ToolSummaryPillData> collectPendingTools() {
      return [
        for (final id in pendingOrder)
          if (pendingByCallId[id] != null) pendingByCallId[id]!,
        ...extraPending,
      ];
    }

    for (final msg in rawMessages) {
      if (msg.isArchived) continue;
      switch (msg.entryType) {
        case AiMessageEntryType.toolCall:
          for (final tc in msg.toolCalls) {
            final label = AgentToolRegistry.progressLabel(
              tc.name,
              tc.tryDecodeArguments(),
              isCompleted: true,
            );
            if (!pendingByCallId.containsKey(tc.id)) {
              pendingOrder.add(tc.id);
            }
            pendingByCallId[tc.id] = _ToolSummaryPillData(label: label);
          }
        case AiMessageEntryType.toolResult:
          final isErr = _isToolResultError(msg.content);
          final label = AgentToolRegistry.progressLabel(
            msg.toolName ?? '',
            null,
            isCompleted: true,
            isError: isErr,
          );
          final callId = msg.toolCallId;
          if (callId != null && callId.isNotEmpty) {
            if (!pendingByCallId.containsKey(callId)) {
              pendingOrder.add(callId);
            }
            pendingByCallId[callId] = _ToolSummaryPillData(
              label: label,
              isError: isErr,
            );
          } else {
            extraPending.add(
              _ToolSummaryPillData(label: label, isError: isErr),
            );
          }
        case AiMessageEntryType.message:
          if (msg.isUser) {
            resetPendingTools();
            lastUser = msg;
            entries.add(_ThreadDisplayEntry(message: msg));
          } else if (msg.isAssistant) {
            entries.add(
              _ThreadDisplayEntry(
                message: msg,
                precedingUser: lastUser,
                toolSummaries: List<_ToolSummaryPillData>.unmodifiable(
                  collectPendingTools(),
                ),
              ),
            );
            resetPendingTools();
          }
      }
    }

    if (entries.isEmpty || compactions.isEmpty) {
      return entries;
    }

    final sortedCompactions = List<AiChatCompaction>.from(compactions)
      ..sort((a, b) => a.compactedThroughSeq.compareTo(b.compactedThroughSeq));
    final compactionAtIndex = <int, AiChatCompaction>{};
    for (final comp in sortedCompactions) {
      if (comp.compactedThroughSeq <= 0) continue;
      var matchedIndex = -1;
      for (var i = 0; i < entries.length; i++) {
        if (entries[i].message.seq == comp.compactedThroughSeq) {
          matchedIndex = i;
          break;
        }
        if (entries[i].message.seq < comp.compactedThroughSeq) {
          matchedIndex = i;
        }
      }
      if (matchedIndex != -1) {
        compactionAtIndex[matchedIndex] = comp;
      }
    }

    return [
      for (var i = 0; i < entries.length; i++)
        entries[i].copyWith(compactionAfter: compactionAtIndex[i]),
    ];
  }

  Widget _buildThreadCanvas(
    BuildContext context, {
    required SettingsProvider settings,
    required bool wide,
  }) {
    final horizontalPad = wide ? 24.0 : 12.0;

    return Column(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: Selector<
                AiChatProvider,
                ({
                  List<AiChatMessage> messages,
                  List<AiChatCompaction> compactions,
                  bool isStreaming,
                  int undoVersion,
                })
              >(
                selector: (_, c) => (
                  messages: c.activeMessages,
                  compactions: c.activeCompactions,
                  isStreaming: c.isStreaming,
                  undoVersion: c.undoVersion,
                ),
                builder: (context, threadData, _) {
                  final chat = context.read<AiChatProvider>();
                  final entries = _buildThreadEntries(
                    threadData.messages,
                    threadData.compactions,
                  );
                  return ListView.builder(
                    controller: _threadScrollCtrl,
                    padding: EdgeInsets.fromLTRB(
                      horizontalPad,
                      16,
                      horizontalPad,
                      16,
                    ),
                    itemCount:
                        entries.length + (threadData.isStreaming ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index < entries.length) {
                        final entry = entries[index];
                        final msg = entry.message;
                        final bubble = msg.isUser
                            ? _buildUserBubble(
                                context,
                                msg,
                                isStreaming: threadData.isStreaming,
                              )
                            : _buildAssistantTurn(
                                context,
                                chat: chat,
                                message: msg,
                                precedingUser: entry.precedingUser,
                                toolSummaries: entry.toolSummaries,
                                isStreaming: threadData.isStreaming,
                              );
                        if (entry.compactionAfter == null) {
                          return bubble;
                        }
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            bubble,
                            _CompactionDivider(
                              compaction: entry.compactionAfter!,
                            ),
                          ],
                        );
                      }
                      // 仅流式输出气泡自身监听 chunk/推理/工具进度变化，历史气泡零重建
                      return Selector<
                        AiChatProvider,
                        ({
                          String stageStatus,
                          List<AiToolProgressItem> toolCalls,
                          String reasoning,
                          String text,
                        })
                      >(
                        selector: (_, c) => (
                          stageStatus: c.stageStatus,
                          toolCalls: c.activeToolCalls,
                          reasoning: c.streamingReasoning,
                          text: c.streamingText,
                        ),
                        builder: (context, streamState, _) =>
                            _buildStreamingAssistantTurn(context, streamState),
                      );
                    },
                  );
                },
              ),
            ),
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                4,
                horizontalPad,
                wide ? 16 : 10,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildProviderErrorBannerSlot(
                    context,
                    bottomPadding: 8,
                    hideIfLastMessageMatches: true,
                  ),
                  // 会话画布内也展示持久撤销横幅，避免浮窗切全屏或切换历史后丢失撤销入口
                  Selector<
                    AiChatProvider,
                    ({List<AiChatMessage> messages, int undoVersion})
                  >(
                    selector: (_, c) => (
                      messages: c.activeMessages,
                      undoVersion: c.undoVersion,
                    ),
                    builder: (context, undoState, _) {
                      final chat = context.read<AiChatProvider>();
                      return ValueListenableBuilder<AiUndoSnapshot?>(
                        valueListenable: AiUndoHistory.instance.lastSnapshot,
                        builder: (context, lastUndo, _) {
                          if (lastUndo == null || lastUndo.isEmpty) {
                            return const SizedBox.shrink();
                          }
                          final matchedOnCurrentThread = undoState.messages.any(
                            (m) => AiChatProvider.snapshotsMatch(
                              chat.undoSnapshotForMessage(m.id),
                              lastUndo,
                            ),
                          );
                          if (matchedOnCurrentThread) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: _GlobalUndoBanner(
                              snapshot: lastUndo,
                              undoing: _undoingHistory,
                              onUndo: () => _undoGlobalHistory(lastUndo),
                            ),
                          );
                        },
                      );
                    },
                  ),
                  _buildComposerCard(
                    context,
                    settings: settings,
                    wide: wide,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildUserBubble(
    BuildContext context,
    AiChatMessage msg, {
    required bool isStreaming,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final chat = context.read<AiChatProvider>();
    final hasText = msg.content.trim().isNotEmpty;
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.09),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: cs.primary.withValues(alpha: 0.16),
                    width: 0.75,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (msg.attachments.isNotEmpty) ...[
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final att in msg.attachments)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: wsColors.cardBg,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: wsColors.subtleBorder,
                                  width: 0.75,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    att.kind == AiAttachmentKind.image
                                        ? Icons.image_outlined
                                        : Icons.description_outlined,
                                    size: 13.5,
                                    color: cs.primary,
                                  ),
                                  const SizedBox(width: 5),
                                  Flexible(
                                    child: Text(
                                      att.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppTypography.uiStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                      if (hasText) const SizedBox(height: 8),
                    ],
                    if (hasText)
                      SelectableText(
                        msg.content,
                        style: AppTypography.uiStyle(
                          fontSize: 14,
                          height: 1.55,
                          color: cs.onSurface,
                        ),
                      ),
                  ],
                ),
              ),
              if (hasText)
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '编辑后重发',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 26,
                        ),
                        padding: EdgeInsets.zero,
                        iconSize: 13.5,
                        color: cs.onSurfaceVariant,
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: isStreaming
                            ? null
                            : () {
                                chat.setDraftPrompt(msg.content);
                                _promptFocus.requestFocus();
                              },
                      ),
                      IconButton(
                        tooltip: '重新发送',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 26,
                        ),
                        padding: EdgeInsets.zero,
                        iconSize: 13.5,
                        color: cs.onSurfaceVariant,
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: isStreaming
                            ? null
                            : () => _retryMessage(context, msg.id),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAssistantTurn(
    BuildContext context, {
    required AiChatProvider chat,
    required AiChatMessage message,
    required AiChatMessage? precedingUser,
    List<_ToolSummaryPillData> toolSummaries = const [],
    required bool isStreaming,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final hasReasoning = message.reasoningContent.trim().isNotEmpty;
    final reasoningExpanded = _expandedReasoningIds.contains(message.id);

    final isAuthOrQuotaError =
        message.hasError &&
        UnifiedAiGateway.isAuthOrQuotaErrorMessage(message.errorMessage);
    final needsTextOnlyRetry =
        precedingUser != null &&
        precedingUser.hasAttachments &&
        !chat.hasCachedAttachments(precedingUser.id);
    final showDetail = _expandedErrorDetailIds.contains(message.id);

    return Container(
      margin: const EdgeInsets.only(bottom: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.only(top: 2),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(Icons.auto_awesome, size: 15, color: cs.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (toolSummaries.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final tool in toolSummaries)
                          _ToolStatusPill(
                            label: tool.label,
                            isCompleted: true,
                            isError: tool.isError,
                          ),
                      ],
                    ),
                  ),
                ],
                if (hasReasoning) ...[
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => setState(() {
                      if (reasoningExpanded) {
                        _expandedReasoningIds.remove(message.id);
                      } else {
                        _expandedReasoningIds.add(message.id);
                      }
                    }),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.psychology_outlined,
                            size: 15,
                            color: cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              '思考过程',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.uiStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                          Icon(
                            reasoningExpanded
                                ? Icons.expand_less
                                : Icons.expand_more,
                            size: 16,
                            color: cs.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (reasoningExpanded)
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: wsColors.subtleBorder,
                          width: 0.75,
                        ),
                      ),
                      child: Text(
                        message.reasoningContent,
                        style: AppTypography.uiStyle(
                          fontSize: 12.5,
                          height: 1.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],

                if (message.content.trim().isNotEmpty ||
                    (message.plan != null &&
                        (message.plan!.reply.trim().isNotEmpty ||
                            message.plan!.summary.trim().isNotEmpty)))
                  AiMarkdownBody(
                    markdown: message.content.trim().isNotEmpty
                        ? message.content.trim()
                        : (message.plan!.reply.trim().isNotEmpty
                            ? message.plan!.reply.trim()
                            : message.plan!.summary.trim()),
                    onOpenSubject: widget.onOpenSubject,
                  ),

                if (message.plan != null && !message.plan!.isEmpty)
                  ValueListenableBuilder<AiUndoSnapshot?>(
                    valueListenable: AiUndoHistory.instance.lastSnapshot,
                    builder: (context, lastUndo, _) {
                      final sessionSnap = chat.undoSnapshotForMessage(
                        message.id,
                      );
                      final matching =
                          AiChatProvider.snapshotsMatch(sessionSnap, lastUndo)
                          ? lastUndo
                          : null;
                      return AiPlanPreviewCard(
                        plan: message.plan!,
                        commitStatus: message.commitStatus,
                        isCommitting: _committingMessageId == message.id,
                        isUndoing: _undoingMessageId == message.id,
                        matchingUndoSnapshot: matching,
                        onPlanChanged: (updated) {
                          chat.updateActiveMessagePlan(message.id, updated);
                        },
                        onCommit: () => _commitPlan(message, message.plan!),
                        onUndo: matching != null
                            ? () => _undoMessageCommit(message, matching)
                            : null,
                        onOpenSubject: widget.onOpenSubject,
                      );
                    },
                  ),

                if (message.hasError) ...[
                  Semantics(
                    liveRegion: true,
                    child: Container(
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: cs.error.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: cs.error.withValues(alpha: 0.35),
                          width: 0.75,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.error_outline,
                                size: 16,
                                color: cs.error,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  message.errorMessage!,
                                  style: AppTypography.uiStyle(
                                    fontSize: 13,
                                    color: cs.error,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (needsTextOnlyRetry) ...[
                            const SizedBox(height: 6),
                            Text(
                              '提示：原附件仅在生成时的会话内存中缓存，应用重启后如需重新解析文件请先添加附件，也可尝试纯文字重试。',
                              style: AppTypography.uiStyle(
                                fontSize: 11.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              if (!needsTextOnlyRetry)
                                OutlinedButton.icon(
                                  onPressed: () =>
                                      _retryMessage(context, message.id),
                                  icon: const Icon(Icons.refresh, size: 14),
                                  label: const Text('重试'),
                                )
                              else
                                OutlinedButton.icon(
                                  onPressed: () => _retryMessage(
                                    context,
                                    message.id,
                                    retryTextOnly: true,
                                  ),
                                  icon: const Icon(Icons.refresh, size: 14),
                                  label: const Text('纯文本重试'),
                                ),
                              if (isAuthOrQuotaError &&
                                  _canQuickLogin(
                                    context.read<SettingsProvider>(),
                                    _tryReadCloud(context),
                                  ))
                                FilledButton.tonalIcon(
                                  onPressed: () =>
                                      AccountAuthDialog.show(
                                        context,
                                        onOpenServerSettings:
                                            widget.onOpenAiSettings,
                                      ),
                                  icon: const Icon(
                                    Icons.login_rounded,
                                    size: 14,
                                  ),
                                  label: const Text('立即登录 / 注册'),
                                ),
                              if (isAuthOrQuotaError &&
                                  widget.onOpenAiSettings != null)
                                TextButton(
                                  onPressed: widget.onOpenAiSettings,
                                  child: const Text('前往 AI 设置'),
                                ),
                              if (message.errorDetail != null &&
                                  message.errorDetail!.trim().isNotEmpty)
                                TextButton(
                                  onPressed: () => setState(() {
                                    if (showDetail) {
                                      _expandedErrorDetailIds.remove(
                                        message.id,
                                      );
                                    } else {
                                      _expandedErrorDetailIds.add(message.id);
                                    }
                                  }),
                                  child: Text(showDetail ? '收起详情' : '查看诊断详情'),
                                ),
                            ],
                          ),
                          if (showDetail && message.errorDetail != null) ...[
                            const SizedBox(height: 6),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: SelectableText(
                                message.errorDetail!,
                                style: AppTypography.monoStyle(
                                  fontSize: 11.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],

                // 助手消息底部轻量动作条
                const SizedBox(height: 6),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    TextButton.icon(
                      onPressed: () {
                        final copyText = message.content.trim().isNotEmpty
                            ? message.content
                            : (message.plan?.summary ?? '');
                        if (copyText.isEmpty) return;
                        Clipboard.setData(ClipboardData(text: copyText));
                        AppToast.show(context, '已复制回复内容');
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 28),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      icon: Icon(
                        Icons.copy_rounded,
                        size: 13.5,
                        color: cs.onSurfaceVariant,
                      ),
                      label: Text(
                        '复制',
                        style: AppTypography.uiStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (message.content.trim().isNotEmpty && !message.hasError)
                      TextButton.icon(
                        onPressed: () => _saveReplyAsNote(message),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 28),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        icon: Icon(
                          Icons.note_add_outlined,
                          size: 13.5,
                          color: cs.onSurfaceVariant,
                        ),
                        label: Text(
                          '存为速记',
                          style: AppTypography.uiStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    TextButton.icon(
                      onPressed: isStreaming
                          ? null
                          : () => _retryMessage(context, message.id),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 28),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      icon: Icon(
                        Icons.refresh_rounded,
                        size: 14,
                        color: cs.onSurfaceVariant,
                      ),
                      label: Text(
                        '重新生成',
                        style: AppTypography.uiStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStreamingAssistantTurn(
    BuildContext context,
    ({
      String stageStatus,
      List<AiToolProgressItem> toolCalls,
      String reasoning,
      String text,
    })
    streamState,
  ) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.only(top: 2),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(Icons.auto_awesome, size: 15, color: cs.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          streamState.stageStatus.isNotEmpty
                              ? streamState.stageStatus
                              : '正在思考…',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.uiStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: cs.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (streamState.toolCalls.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final item in streamState.toolCalls)
                        _ToolStatusPill(
                          label: item.label,
                          isCompleted: item.isCompleted,
                          isError: item.isError,
                        ),
                    ],
                  ),
                ],
                if (streamState.reasoning.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => setState(
                      () => _streamingReasoningExpanded =
                          !_streamingReasoningExpanded,
                    ),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerLow,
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
                                Icons.psychology_outlined,
                                size: 14,
                                color: cs.onSurfaceVariant,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _streamingReasoningExpanded
                                      ? '思考过程（${streamState.reasoning.trim().length} 字）'
                                      : '思考过程 · ${streamState.reasoning.trim().replaceAll(_whitespaceRx, ' ')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.uiStyle(
                                    fontSize: 12,
                                    color: cs.onSurfaceVariant,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                _streamingReasoningExpanded
                                    ? Icons.expand_less
                                    : Icons.expand_more,
                                size: 16,
                                color: cs.onSurfaceVariant,
                              ),
                            ],
                          ),
                          if (_streamingReasoningExpanded) ...[
                            const SizedBox(height: 8),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 220),
                              child: SingleChildScrollView(
                                child: Text(
                                  streamState.reasoning,
                                  style: AppTypography.uiStyle(
                                    fontSize: 12,
                                    color: cs.onSurfaceVariant,
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
                if (streamState.text.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  AiMarkdownBody(
                    markdown: streamState.text,
                    selectable: false,
                    isStreaming: true,
                    onOpenSubject: widget.onOpenSubject,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProviderErrorBannerSlot(
    BuildContext context, {
    required double bottomPadding,
    required bool hideIfLastMessageMatches,
  }) {
    return Selector<
      AiChatProvider,
      ({String? message, int? statusCode, bool hidden})
    >(
      selector: (_, c) {
        final msg = c.errorMessage;
        final hidden =
            msg == null ||
            (hideIfLastMessageMatches &&
                c.activeMessages.isNotEmpty &&
                c.activeMessages.last.hasError &&
                c.activeMessages.last.errorMessage == msg);
        return (message: msg, statusCode: c.errorStatusCode, hidden: hidden);
      },
      builder: (context, errState, _) {
        if (errState.hidden || errState.message == null) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: EdgeInsets.only(bottom: bottomPadding),
          child: _buildProviderErrorBanner(
            context,
            context.read<AiChatProvider>(),
            errState.message!,
            errState.statusCode,
          ),
        );
      },
    );
  }

  bool _canQuickLogin(
    SettingsProvider settings,
    CloudSyncProvider? cloud,
  ) {
    return settings.aiRouteMode == AiRouteMode.serverManaged &&
        settings.hasCloudServerConfig &&
        !(cloud?.isLoggedIn ?? false);
  }

  Future<void> _openQuickLoginOrSettings(
    BuildContext context,
    SettingsProvider settings,
    CloudSyncProvider? cloud,
  ) async {
    if (_canQuickLogin(settings, cloud)) {
      final chat = context.read<AiChatProvider>();
      final ok = await AccountAuthDialog.show(
        context,
        onOpenServerSettings: widget.onOpenAiSettings,
      );
      if (ok == true && mounted) {
        chat.clearError();
      }
      return;
    }
    widget.onOpenAiSettings?.call();
  }

  Widget _buildProviderErrorBanner(
    BuildContext context,
    AiChatProvider chat,
    String msg,
    int? statusCode,
  ) {
    final cs = Theme.of(context).colorScheme;
    final settings = context.read<SettingsProvider>();
    final cloud = _tryReadCloud(context);
    final isAuth = UnifiedAiGateway.isAuthOrQuotaErrorMessage(
      msg,
      statusCode: statusCode,
    );
    final canQuickLogin = isAuth && _canQuickLogin(settings, cloud);
    final isExpiredAttachment =
        msg.contains('重启后已失效') || msg.contains('仅基于文字重试');

    // 找到最近一条带附件的用户消息用于「仅基于文字重试」
    AiChatMessage? lastUserWithContent;
    if (isExpiredAttachment) {
      for (final m in chat.activeMessages.reversed) {
        if (m.isUser && m.content.trim().isNotEmpty) {
          lastUserWithContent = m;
          break;
        }
      }
    }

    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(11),
        decoration: BoxDecoration(
          color: cs.error.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: cs.error.withValues(alpha: 0.35),
            width: 0.75,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.error_outline, size: 16, color: cs.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    msg,
                    style: AppTypography.uiStyle(
                      fontSize: 12.5,
                      color: cs.error,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '关闭错误提示',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 24,
                    minHeight: 24,
                  ),
                  icon: const Icon(Icons.close),
                  onPressed: chat.clearError,
                ),
              ],
            ),
            if (canQuickLogin ||
                (isAuth && widget.onOpenAiSettings != null) ||
                (isExpiredAttachment && lastUserWithContent != null)) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (canQuickLogin)
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        final ok = await AccountAuthDialog.show(
                          context,
                          onOpenServerSettings: widget.onOpenAiSettings,
                        );
                        if (ok == true && mounted) {
                          chat.clearError();
                        }
                      },
                      icon: const Icon(Icons.login_rounded, size: 14),
                      label: const Text('立即登录 / 注册'),
                    ),
                  if (isAuth && widget.onOpenAiSettings != null)
                    OutlinedButton(
                      onPressed: widget.onOpenAiSettings,
                      child: const Text('前往 AI 设置'),
                    ),
                  if (isExpiredAttachment && lastUserWithContent != null)
                    OutlinedButton(
                      onPressed: () => _retryMessage(
                        context,
                        lastUserWithContent!.id,
                        retryTextOnly: true,
                      ),
                      child: const Text('仅基于文字重试'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildComposerCard(
    BuildContext context, {
    required SettingsProvider settings,
    required bool wide,
  }) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final chat = context.read<AiChatProvider>();

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): _send,
      },
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
        decoration: BoxDecoration(
          color: wsColors.cardBg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: wsColors.subtleBorder, width: 1),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.04),
              blurRadius: 14,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 附件列表条（仅监听 draftAttachments，流式 chunk 零重建）
            Selector<AiChatProvider, List<AiAttachment>>(
              selector: (_, c) => c.draftAttachments,
              builder: (context, attachments, _) {
                if (attachments.isEmpty && !_extractingFiles) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final att in attachments)
                        _DraftAttachmentChip(
                          attachment: att,
                          onRemove: () => chat.removeDraftAttachment(att.id),
                        ),
                      if (_extractingFiles)
                        const Padding(
                          padding: EdgeInsets.all(6),
                          child: SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),

            // 多行输入框（直接由 _promptCtrl 驱动，按键不触发整页 rebuild）
            TextField(
              key: const Key('ai_chat_input'),
              controller: _promptCtrl,
              focusNode: _promptFocus,
              minLines: wide ? 2 : 1,
              maxLines: 6,
              onChanged: chat.setDraftPrompt,
              style: AppTypography.uiStyle(fontSize: 14, height: 1.5),
              decoration: InputDecoration(
                hintText: '给简课表 AI 发送消息，或拖入大纲/课件/课表截图…',
                hintStyle: AppTypography.uiStyle(
                  fontSize: 13.5,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.78),
                ),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 4),
              ),
            ),
            const SizedBox(height: 8),

            // 底部能力胶囊 + 附件 & 发送/停止按钮（仅监听状态变化，流式文本增量零重建）
            Selector<
              AiChatProvider,
              ({
                bool isStreaming,
                bool isCompacting,
                int usageTokens,
                int windowLimit,
              })
            >(
              selector: (_, c) => (
                isStreaming: c.isStreaming,
                isCompacting: c.isCompacting,
                usageTokens: c.contextUsageTokens,
                windowLimit: c.contextWindowLimit,
              ),
              builder: (context, composerState, _) => Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _CapabilityTogglePill(
                          icon: Icons.calendar_today_outlined,
                          label: '携带课表',
                          selected: settings.aiShareWorkspaceContext,
                          onTap: () => settings.setAiShareWorkspaceContext(
                            !settings.aiShareWorkspaceContext,
                          ),
                        ),
                        _ContextUsageCompactPill(
                          usageTokens: composerState.usageTokens,
                          windowLimit: composerState.windowLimit,
                          isCompacting: composerState.isCompacting,
                          enabled:
                              !composerState.isStreaming &&
                              !composerState.isCompacting,
                          onTap: _compactContext,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  PopupMenuButton<String>(
                    tooltip: '添加文档或图片',
                    enabled: !_extractingFiles && !composerState.isStreaming,
                    onSelected: (value) {
                      switch (value) {
                        case 'doc':
                          _pickFiles(imagesOnly: false);
                        case 'image':
                          _pickFiles(imagesOnly: true);
                        case 'paste':
                          _pasteFromClipboard();
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'doc',
                        child: Row(
                          children: [
                            const Icon(Icons.upload_file_outlined, size: 17),
                            const SizedBox(width: 8),
                            Text(
                              '选文档',
                              style: AppTypography.uiStyle(fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'image',
                        child: Row(
                          children: [
                            const Icon(Icons.image_outlined, size: 17),
                            const SizedBox(width: 8),
                            Text(
                              '选图片',
                              style: AppTypography.uiStyle(fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'paste',
                        child: Row(
                          children: [
                            const Icon(Icons.content_paste_outlined, size: 17),
                            const SizedBox(width: 8),
                            Text(
                              '贴剪贴板 Ctrl+V',
                              style: AppTypography.uiStyle(fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                    ],
                    child: Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: cs.onSurface.withValues(alpha: 0.04),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.attach_file,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Tooltip(
                    message: composerState.isStreaming
                        ? '停止生成'
                        : '发送消息 (Ctrl+Enter)',
                    child: Semantics(
                      button: true,
                      label: composerState.isStreaming ? '停止生成' : '发送消息',
                      child: Material(
                        color: composerState.isStreaming
                            ? cs.error
                            : cs.primary,
                        shape: const CircleBorder(),
                        child: InkWell(
                          key: const Key('ai_chat_send_btn'),
                          customBorder: const CircleBorder(),
                          onTap: composerState.isStreaming
                              ? () => chat.cancelActive()
                              : (_extractingFiles ? null : _send),
                          child: SizedBox(
                            width: 34,
                            height: 34,
                            child: Icon(
                              composerState.isStreaming
                                  ? Icons.stop_rounded
                                  : Icons.arrow_upward_rounded,
                              size: 18,
                              color: composerState.isStreaming
                                  ? cs.onError
                                  : cs.onPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ConversationHistoryTile extends StatelessWidget {
  const _ConversationHistoryTile({
    required this.conversation,
    required this.selected,
    required this.onTap,
    required this.onAction,
  });

  final AiChatConversation conversation;
  final bool selected;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected
            ? cs.onSurface.withValues(alpha: 0.08)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: SizedBox(
            height: 36,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 2, 0),
              child: Row(
                children: [
                  if (conversation.isPinned) ...[
                    Icon(
                      Icons.push_pin_rounded,
                      size: 13,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      conversation.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.uiStyle(
                        fontSize: 13,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w400,
                        color: selected
                            ? cs.onSurface
                            : cs.onSurface.withValues(alpha: 0.88),
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '对话操作',
                    padding: EdgeInsets.zero,
                    iconSize: 16,
                    icon: Icon(
                      Icons.more_horiz,
                      size: 16,
                      color: cs.onSurfaceVariant,
                    ),
                    onSelected: onAction,
                    itemBuilder: (ctx) => [
                      PopupMenuItem(
                        value: 'pin',
                        height: 34,
                        child: Text(
                          conversation.isPinned ? '取消置顶' : '置顶',
                          style: AppTypography.uiStyle(fontSize: 13),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'rename',
                        height: 34,
                        child: Text(
                          '重命名',
                          style: AppTypography.uiStyle(fontSize: 13),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'delete',
                        height: 34,
                        child: Text(
                          '删除',
                          style: AppTypography.uiStyle(
                            fontSize: 13,
                            color: Theme.of(ctx).colorScheme.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarAccountEngineCapsule extends StatelessWidget {
  const _SidebarAccountEngineCapsule({
    required this.settings,
    required this.cloud,
    required this.onTap,
  });

  final SettingsProvider settings;
  final CloudSyncProvider? cloud;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final cfg = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    final accountLabel = cloud?.session?.email ?? '本地模式';

    return Material(
      color: cs.onSurface.withValues(alpha: 0.04),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: wsColors.subtleBorder, width: 0.75),
          ),
          child: Row(
            children: [
              CircleAvatar(
                radius: 13,
                backgroundColor: cs.primary.withValues(alpha: 0.14),
                child: Icon(
                  cloud?.isLoggedIn == true
                      ? Icons.person_outline
                      : Icons.computer_outlined,
                  size: 15,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: ValueListenableBuilder<AiQuotaInfo?>(
                  valueListenable: AiQuotaStore.instance.quota,
                  builder: (context, quota, _) {
                    final String engineLabel;
                    if (!cfg.isReady) {
                      engineLabel =
                          cfg.routeMode == AiRouteMode.serverManaged &&
                              settings.hasCloudServerConfig
                          ? '登录享免费 AI'
                          : '待配置 AI';
                    } else if (cfg.routeMode == AiRouteMode.serverManaged) {
                      engineLabel = quota != null
                          ? '官方托管 · 剩余 ${quota.remainingQuota}/${quota.dailyQuota}'
                          : '官方托管配额';
                    } else {
                      engineLabel = '自备密钥 · ${cfg.modelName}';
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          accountLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.uiStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                        ),
                        Text(
                          engineLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.uiStyle(
                            fontSize: 10.5,
                            color: cs.onSurfaceVariant,
                            fontFeatures: tabularFigureFeatures,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: cs.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModelStatusPill extends StatelessWidget {
  const _ModelStatusPill({
    required this.settings,
    required this.cloud,
    required this.maxWidth,
    this.onTap,
  });

  final SettingsProvider settings;
  final CloudSyncProvider? cloud;
  final double maxWidth;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final cfg = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );

    return ValueListenableBuilder<AiQuotaInfo?>(
      valueListenable: AiQuotaStore.instance.quota,
      builder: (context, quotaInfo, _) {
        final String label;
        final Color badgeColor;
        if (!cfg.isReady) {
          final needsLoginOnly =
              cfg.routeMode == AiRouteMode.serverManaged &&
              settings.hasCloudServerConfig;
          label = needsLoginOnly ? '登录享免费 AI' : '待配置 AI';
          badgeColor = needsLoginOnly ? cs.primary : wsColors.exam;
        } else if (cfg.routeMode == AiRouteMode.serverManaged) {
          label = quotaInfo != null
              ? '官方托管 · 剩余 ${quotaInfo.remainingQuota}/${quotaInfo.dailyQuota}'
              : '官方托管';
          badgeColor = (quotaInfo != null && quotaInfo.remainingQuota == 0)
              ? cs.error
              : cs.primary;
        } else {
          label = '自备密钥 · ${cfg.modelName}';
          badgeColor = cs.onSurfaceVariant;
        }

        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: badgeColor.withValues(alpha: 0.25),
                  width: 0.75,
                ),
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.uiStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: badgeColor,
                  fontFeatures: tabularFigureFeatures,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CapabilityTogglePill extends StatelessWidget {
  const _CapabilityTogglePill({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Material(
      color: selected
          ? cs.primary.withValues(alpha: 0.12)
          : cs.onSurface.withValues(alpha: 0.04),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected
                  ? cs.primary.withValues(alpha: 0.35)
                  : wsColors.subtleBorder,
              width: 0.75,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 13.5,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.uiStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ContextUsageCompactPill extends StatelessWidget {
  const _ContextUsageCompactPill({
    required this.usageTokens,
    required this.windowLimit,
    required this.isCompacting,
    required this.enabled,
    required this.onTap,
  });

  final int usageTokens;
  final int windowLimit;
  final bool isCompacting;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final pct = windowLimit > 0
        ? ((usageTokens * 100) / windowLimit).round().clamp(0, 999)
        : 0;
    final isHigh = windowLimit > 0 && usageTokens >= (windowLimit * 0.65);
    final isCritical = windowLimit > 0 && usageTokens >= (windowLimit * 0.85);
    final accentColor = isCritical
        ? cs.error
        : (isHigh ? wsColors.exam : cs.onSurfaceVariant);
    final bgColor = isCompacting
        ? cs.primary.withValues(alpha: 0.10)
        : (isHigh
              ? accentColor.withValues(alpha: 0.10)
              : cs.onSurface.withValues(alpha: 0.04));
    final borderColor = isCompacting
        ? cs.primary.withValues(alpha: 0.35)
        : (isHigh
              ? accentColor.withValues(alpha: 0.35)
              : wsColors.subtleBorder);

    return Tooltip(
      message: isCompacting
          ? '正在压缩上下文摘要…'
          : '点击压缩上下文摘要（/compact）· $usageTokens / $windowLimit tokens',
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          key: const Key('ai_context_compact_pill'),
          borderRadius: BorderRadius.circular(999),
          onTap: enabled ? onTap : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: borderColor, width: 0.75),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isCompacting)
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.8),
                  )
                else
                  Icon(
                    Icons.compress_rounded,
                    size: 13.5,
                    color: accentColor,
                  ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    isCompacting ? '正在压缩…' : '上下文 $pct%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.uiStyle(
                      fontSize: 12,
                      fontWeight: (isHigh || isCompacting)
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: isCompacting ? cs.primary : accentColor,
                      fontFeatures: tabularFigureFeatures,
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

class _ToolStatusPill extends StatelessWidget {
  const _ToolStatusPill({
    required this.label,
    required this.isCompleted,
    this.isError = false,
  });

  final String label;
  final bool isCompleted;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final fgColor = isError
        ? cs.error
        : (isCompleted ? cs.onSurfaceVariant : cs.primary);
    final bgColor = isError
        ? cs.error.withValues(alpha: 0.08)
        : (isCompleted
              ? cs.onSurface.withValues(alpha: 0.04)
              : cs.primary.withValues(alpha: 0.09));
    final borderColor = isError
        ? cs.error.withValues(alpha: 0.35)
        : (isCompleted
              ? wsColors.subtleBorder
              : cs.primary.withValues(alpha: 0.3));

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor, width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isCompleted)
            const SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(strokeWidth: 1.8),
            )
          else
            Icon(
              isError ? Icons.error_outline : Icons.check_circle_outline,
              size: 13,
              color: isError ? cs.error : wsColors.done,
            ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.uiStyle(
                fontSize: 11.5,
                fontWeight: isCompleted ? FontWeight.w500 : FontWeight.w600,
                color: fgColor,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CompactionDivider extends StatelessWidget {
  const _CompactionDivider({required this.compaction});

  final AiChatCompaction compaction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    return Padding(
      key: Key('ai_compaction_divider_${compaction.id}'),
      padding: const EdgeInsets.only(bottom: 18, top: 2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          return Row(
            children: [
              Expanded(child: Divider(color: wsColors.subtleBorder)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: math.max(120.0, constraints.maxWidth * 0.72),
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: cs.onSurface.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: wsColors.subtleBorder,
                        width: 0.75,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.compress_rounded,
                          size: 12,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            '以上对话已压缩为上下文摘要',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.uiStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(child: Divider(color: wsColors.subtleBorder)),
            ],
          );
        },
      ),
    );
  }
}

class _ToolSummaryPillData {
  const _ToolSummaryPillData({required this.label, this.isError = false});

  final String label;
  final bool isError;
}

class _ThreadDisplayEntry {
  const _ThreadDisplayEntry({
    required this.message,
    this.precedingUser,
    this.toolSummaries = const [],
    this.compactionAfter,
  });

  final AiChatMessage message;
  final AiChatMessage? precedingUser;
  final List<_ToolSummaryPillData> toolSummaries;
  final AiChatCompaction? compactionAfter;

  _ThreadDisplayEntry copyWith({AiChatCompaction? compactionAfter}) {
    return _ThreadDisplayEntry(
      message: message,
      precedingUser: precedingUser,
      toolSummaries: toolSummaries,
      compactionAfter: compactionAfter ?? this.compactionAfter,
    );
  }
}

class _DraftAttachmentChip extends StatelessWidget {
  const _DraftAttachmentChip({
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

    return Container(
      constraints: const BoxConstraints(maxWidth: 260),
      padding: const EdgeInsets.fromLTRB(8, 4, 2, 4),
      decoration: BoxDecoration(
        color: isErr ? cs.error.withValues(alpha: 0.08) : wsColors.sidebarBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isErr ? cs.error.withValues(alpha: 0.4) : wsColors.subtleBorder,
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
            size: 14,
            color: isErr ? cs.error : cs.primary,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              attachment.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.uiStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: isErr ? cs.error : cs.onSurface,
              ),
            ),
          ),
          IconButton(
            tooltip: '移除',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            iconSize: 14,
            icon: const Icon(Icons.close),
            onPressed: onRemove,
          ),
        ],
      ),
    );
  }
}

class _GlobalUndoBanner extends StatelessWidget {
  const _GlobalUndoBanner({
    required this.snapshot,
    required this.undoing,
    required this.onUndo,
  });

  final AiUndoSnapshot snapshot;
  final bool undoing;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.primary.withValues(alpha: 0.2), width: 0.75),
      ),
      child: Row(
        children: [
          Icon(Icons.history_rounded, size: 16, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '上次 AI 写入：${snapshot.summaryLabel}',
              style: AppTypography.uiStyle(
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
            onPressed: undoing ? null : onUndo,
            child: Text(
              undoing ? '撤销中…' : '一键撤销',
              style: AppTypography.uiStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
