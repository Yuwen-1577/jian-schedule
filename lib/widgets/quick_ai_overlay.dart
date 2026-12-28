import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/ai/ai_chat_models.dart';
import '../models/ai/ai_context_snapshot.dart';
import '../models/workspace/workspace_models.dart';
import '../pages/workspace/account_auth_dialog.dart';
import '../providers/ai_chat_provider.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/ai_commit_coordinator.dart';
import '../services/ai_gateway_service.dart';
import '../services/database_service.dart';
import '../services/server_contracts.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import '../utils/constants.dart';
import 'ai_chat/ai_markdown_body.dart';
import 'ai_consent_dialog.dart';
import 'app_toast.dart';

/// 页面内角落快捷 AI 指令浮层（R4）：
/// - 不离开当前页面，渲染在 `HomePage` `Scaffold.body` `Stack` 内部；
/// - 严格使用 `LayoutBuilder` 约束高度（绝不在已随软键盘缩小的 `Scaffold.body` 内重复累加 `viewInsets.bottom`）；
/// - 统一由轻量 Agent Harness 自动调度工具问答与暂存审阅，支持 `/compact` 压缩、P1-20 首次外发隐私确认、行内预览与就地写入、以及一键跳至完整 AI 屏幕。
class QuickAiCommandOverlay extends StatefulWidget {
  const QuickAiCommandOverlay({
    super.key,
    required this.contextLabel,
    required this.onClose,
    required this.onJumpToFullAi,
    this.onOpenAiSettings,
    this.onOpenSubject,
    this.gatewayOverride,
    this.dbOverride,
  });

  final String contextLabel;
  final VoidCallback onClose;
  final VoidCallback onJumpToFullAi;
  final VoidCallback? onOpenAiSettings;
  final ValueChanged<String>? onOpenSubject;
  final AiGateway? gatewayOverride;
  final DatabaseService? dbOverride;

  @override
  State<QuickAiCommandOverlay> createState() => _QuickAiCommandOverlayState();
}

class _QuickAiCommandOverlayState extends State<QuickAiCommandOverlay> {
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  FocusNode? _previousFocus;

  bool _committing = false;
  bool _undoing = false;
  AiChatMessage? _lastAssistantMessage;
  String? _lastSubmittedPrompt;

  // UI-13：记录快捷浮层最近绑定的会话 ID，流式途中关闭再重新打开时自动恢复流式进度与最终结果
  static String? _lastOverlayConversationId;

  @override
  void initState() {
    super.initState();
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        primary is! FocusScopeNode &&
        primary.enclosingScope != null) {
      _previousFocus = primary;
    }
    try {
      final chat = context.read<AiChatProvider>();
      final activeId = chat.activeConversationId;
      if (activeId != null &&
          activeId == _lastOverlayConversationId &&
          chat.activeMessages.isNotEmpty) {
        for (final m in chat.activeMessages.reversed) {
          if (!m.isArchived &&
              m.isAssistant &&
              m.entryType == AiMessageEntryType.message) {
            _lastAssistantMessage = m;
            break;
          }
        }
      }
    } on ProviderNotFoundException {
      // 忽略未挂载情形
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    _inputFocus.dispose();
    final prev = _previousFocus;
    _previousFocus = null;
    if (prev != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = prev.context;
        final scope = prev.enclosingScope;
        if (prev.canRequestFocus &&
            ctx != null &&
            ctx.mounted &&
            scope != null &&
            scope.context != null &&
            scope.context!.mounted) {
          prev.requestFocus();
        }
      });
    }
    super.dispose();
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
        ? '本次输入的快捷指令文本，以及当前学期课程名、排课槽位、未完成 DDL 与错题本摘要（用于精准消歧与调课匹配）。'
        : '隐私精简模式：仅包含本次输入的快捷指令文本，不附带已有课表、DDL 或错题本记录。';
    return AiConsentDialog.ensureConsented(
      context,
      settings: settings,
      routeMode: settings.aiRouteMode,
      dataScopeSummary: scope,
    );
  }

  CloudSyncProvider? _tryReadCloud(BuildContext context) {
    try {
      return context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  AiGateway? _resolveEffectiveGateway(
    BuildContext context,
    SettingsProvider settings,
  ) {
    if (widget.gatewayOverride != null) return widget.gatewayOverride;
    if (settings.aiRouteMode == AiRouteMode.serverManaged) {
      final cloud = _tryReadCloud(context);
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

  bool _ensureGatewayReadyBeforeConsent(
    BuildContext context,
    SettingsProvider settings,
    AiChatProvider chat,
    AiGateway? effectiveGateway,
  ) {
    if (effectiveGateway != null || chat.hasGatewayOverride) return true;
    final cloud = _tryReadCloud(context);
    final cfg = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    if (cfg.isReady) return true;
    chat.reportConfigurationRequired(cfg);
    return false;
  }

  Future<void> _submit({String? promptOverride}) async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming || chat.isCompacting) return;

    final text = (promptOverride ?? _inputCtrl.text).trim();
    if (text.isEmpty) {
      AppToast.show(context, '请先输入快捷指令或问题');
      return;
    }

    final settings = context.read<SettingsProvider>();
    final effectiveGateway = _resolveEffectiveGateway(context, settings);

    // 拦截 `/compact` 前缀：若当前无活跃历史对话，直接提示且绝不调用 startNewConversation() 创建空会话
    if (text == '/compact' || text.startsWith('/compact ')) {
      if (chat.activeConversationId == null || chat.activeMessages.isEmpty) {
        AppToast.show(context, '暂无可压缩的历史对话');
        return;
      }
      final cloud = _tryReadCloud(context);
      final needsExternalConsent =
          effectiveGateway != null ||
          chat.hasGatewayOverride ||
          settings
              .buildAiGatewayConfig(userAccessToken: cloud?.session?.accessToken)
              .isReady;
      var consentOk = false;
      if (needsExternalConsent) {
        consentOk = await _ensureConsent(context, settings);
        if (!consentOk || !mounted) return;
      }
      final hint = text.length > 8 ? text.substring(8).trim() : null;
      final created = await chat.compactNow(
        focusHint: (hint == null || hint.isEmpty) ? null : hint,
        gateway: effectiveGateway,
        settings: settings,
        consentGranted: consentOk,
      );
      if (!mounted) return;
      if (created != null) {
        _inputCtrl.clear();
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
      return;
    }

    // 先校验 AI 配置就绪，再弹窗授权或创建对话，避免未配置时弹授权窗/建空会话
    if (!_ensureGatewayReadyBeforeConsent(
      context,
      settings,
      chat,
      effectiveGateway,
    )) {
      return;
    }

    final snapshot = _buildContextSnapshot(context);
    final consented = await _ensureConsent(context, settings);
    if (!consented || !mounted) return;

    _lastSubmittedPrompt = text;

    // 每次在快捷浮层发起独立对话（如当前浮层尚未建立专属会话则新建一条，避免覆盖用户原有会话）
    if (_lastAssistantMessage == null) {
      await chat.startNewConversation();
      if (!mounted) return;
    }
    _lastOverlayConversationId = chat.activeConversationId;

    final result = await chat.sendMessage(
      promptOverride: text,
      attachmentsOverride: const [],
      gateway: effectiveGateway,
      settings: settings,
      contextSnapshot: snapshot,
      consentGranted: true,
    );
    if (!mounted) return;
    if (result != null) {
      _inputCtrl.clear();
      setState(() {
        _lastAssistantMessage = result;
      });
    } else {
      AiChatMessage? fallbackAssistant;
      for (final m in chat.activeMessages.reversed) {
        if (!m.isArchived &&
            m.isAssistant &&
            m.entryType == AiMessageEntryType.message) {
          fallbackAssistant = m;
          break;
        }
      }
      if (fallbackAssistant != null) {
        setState(() {
          _lastAssistantMessage = fallbackAssistant;
        });
      }
    }
  }

  AiChatMessage? _resolveVisibleAssistantMessage(AiChatProvider chat) {
    final local = _lastAssistantMessage;
    final activeId = chat.activeConversationId;
    if (activeId != null && activeId == _lastOverlayConversationId) {
      for (final m in chat.activeMessages.reversed) {
        if (!m.isArchived &&
            m.isAssistant &&
            m.entryType == AiMessageEntryType.message) {
          return m;
        }
      }
    }
    return local;
  }

  Future<void> _retryLast() async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming || chat.isCompacting) return;

    final lastMsg = _lastAssistantMessage;
    if (lastMsg != null && lastMsg.hasError) {
      final settings = context.read<SettingsProvider>();
      final effectiveGateway = _resolveEffectiveGateway(context, settings);
      if (!_ensureGatewayReadyBeforeConsent(
        context,
        settings,
        chat,
        effectiveGateway,
      )) {
        return;
      }
      final snapshot = _buildContextSnapshot(context);
      final consented = await _ensureConsent(context, settings);
      if (!consented || !mounted) return;

      final retried = await chat.retryMessage(
        lastMsg.id,
        gateway: effectiveGateway,
        settings: settings,
        contextSnapshot: snapshot,
        consentGranted: true,
      );
      if (!mounted) return;
      if (retried != null) {
        if (!retried.hasError &&
            _lastSubmittedPrompt != null &&
            _inputCtrl.text.trim() == _lastSubmittedPrompt) {
          _inputCtrl.clear();
        }
        setState(() => _lastAssistantMessage = retried);
      } else {
        for (final m in chat.activeMessages.reversed) {
          if (!m.isArchived &&
              m.isAssistant &&
              m.entryType == AiMessageEntryType.message) {
            setState(() => _lastAssistantMessage = m);
            break;
          }
        }
      }
      return;
    }

    final prevPrompt = _lastSubmittedPrompt;
    if (prevPrompt != null && prevPrompt.isNotEmpty) {
      await _submit(promptOverride: prevPrompt);
    }
  }

  Future<void> _commitInlinePlan() async {
    final msg = _lastAssistantMessage;
    final plan = msg?.plan;
    if (msg == null || plan == null || _committing) return;
    if (plan.hasUnresolvedAmbiguity || plan.selectedCount == 0) return;

    setState(() => _committing = true);
    try {
      final chat = context.read<AiChatProvider>();
      final result = await AiCommitCoordinator.commit(
        context: context,
        plan: plan,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      await chat.markPlanCommitted(msg.id, updatedPlan: plan);
      chat.recordMessageUndo(msg.id, result.undoSnapshot);
      if (!mounted) return;
      final refreshed = chat.activeMessages
          .where((m) => m.id == msg.id)
          .firstOrNull;
      setState(() {
        if (refreshed != null) _lastAssistantMessage = refreshed;
      });
      AppToast.show(context, result.buildSummaryMessage());
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          UnifiedAiGateway.sanitizeUserErrorMessage(
            e,
            fallback: '写入失败，请稍后重试',
          ),
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _committing = false);
    }
  }

  Future<void> _undoInlineCommit() async {
    final msg = _lastAssistantMessage;
    final chat = context.read<AiChatProvider>();
    final snap = msg != null ? chat.undoSnapshotForMessage(msg.id) : null;
    if (msg == null || snap == null || _undoing) return;
    setState(() => _undoing = true);
    try {
      final undoResult = await AiCommitCoordinator.undo(
        context: context,
        snapshot: snap,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      chat.clearMessageUndo(msg.id);
      await chat.markPlanUndone(msg.id);
      if (!mounted) return;
      final refreshed = chat.activeMessages
          .where((m) => m.id == msg.id)
          .firstOrNull;
      setState(() {
        if (refreshed != null) _lastAssistantMessage = refreshed;
      });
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
      if (mounted) setState(() => _undoing = false);
    }
  }

  void _jumpToFullAi() {
    final chat = context.read<AiChatProvider>();
    final draft = _inputCtrl.text.trim();
    if (draft.isNotEmpty) {
      chat.setDraftPrompt(draft);
    }
    widget.onJumpToFullAi();
  }

  String _buildCompactPlanSummary(AiActionPlan plan) {
    final parts = <String>[
      if (plan.subjects.isNotEmpty) '${plan.subjects.length} 门课程',
      if (plan.scheduleSlots.isNotEmpty)
        plan.scheduleSlots.any((s) => s.isReschedule)
            ? '${plan.scheduleSlots.length} 条调课/排课'
            : '${plan.scheduleSlots.length} 节排课',
      if (plan.taskEvents.isNotEmpty) '${plan.taskEvents.length} 条 DDL/考试',
      if (plan.courseNotes.isNotEmpty) '${plan.courseNotes.length} 篇速记',
      if (plan.quizQuestions.isNotEmpty) '${plan.quizQuestions.length} 道题',
    ];
    if (parts.isEmpty) return plan.summary;
    return parts.join(' · ');
  }

  List<({String text, bool hasWarning})> _buildCompactPreviewItems(
    AiActionPlan plan, {
    int maxItems = 3,
  }) {
    final warningItems = <({String text, bool hasWarning})>[];
    final normalItems = <({String text, bool hasWarning})>[];

    void addItem(String text, {bool hasWarning = false}) {
      final entry = (text: text, hasWarning: hasWarning);
      if (hasWarning) {
        warningItems.add(entry);
      } else {
        normalItems.add(entry);
      }
    }

    for (final slot in plan.scheduleSlots) {
      final dayLabel = slot.day >= 1 && slot.day <= 7
          ? '周${weekdayShortNames[slot.day - 1]}'
          : '周?';
      final tag = slot.isReschedule ? '调课' : '排课';
      final warn = slot.validationWarning ?? slot.conflictWarning;
      addItem(
        '[$tag] ${slot.subjectName} · $dayLabel 第${slot.startPeriod}-${slot.endPeriod}节'
        '${slot.room.isNotEmpty ? ' · ${slot.room}' : ''}'
        '${warn != null ? '（$warn）' : ''}',
        hasWarning: warn != null,
      );
    }
    for (final task in plan.taskEvents) {
      final kindTag = task.event.kind == TaskEventKind.exam ? '考试' : 'DDL';
      final dueStr = DateFormat('MM-dd HH:mm').format(task.event.dueAt);
      final warnLabel = task.validationWarning ??
          (task.isPossibleDuplicate ? '疑似重复' : null);
      final prefix = (task.subjectName?.trim().isNotEmpty ?? false)
          ? '${task.subjectName} · '
          : '';
      addItem(
        '[$kindTag] $prefix${task.event.title}（$dueStr）'
        '${warnLabel != null ? '（$warnLabel）' : ''}',
        hasWarning: warnLabel != null,
      );
    }
    for (final note in plan.courseNotes) {
      addItem(
        '[速记] ${note.subjectName} · ${note.note.title}'
        '${note.validationWarning != null ? '（${note.validationWarning}）' : ''}',
        hasWarning: note.validationWarning != null,
      );
    }
    for (final quiz in plan.quizQuestions) {
      addItem(
        '[题目] ${quiz.subjectName} · ${quiz.question.stem}'
        '${quiz.validationWarning != null ? '（${quiz.validationWarning}）' : ''}',
        hasWarning: quiz.validationWarning != null,
      );
    }
    for (final subj in plan.subjects) {
      addItem(
        '[课程] ${subj.name}${subj.teacher.isNotEmpty ? ' · ${subj.teacher}' : ''}',
        hasWarning: subj.validationWarning != null,
      );
    }
    // 优先展示含冲突/校验警告/疑似重复的条目，避免隐藏冲突被直接提交
    return [...warningItems, ...normalItems].take(maxItems).toList();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wsColors = WorkspaceColors.of(context);
    final chat = context.watch<AiChatProvider>();
    final screenHeight = MediaQuery.sizeOf(context).height;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
        const SingleActivator(LogicalKeyboardKey.enter, control: true): _submit,
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = isDesktopSize(
            Size(constraints.maxWidth, constraints.maxHeight),
          );
          final maxHeight = wide
              ? math.min(460.0, math.max(180.0, constraints.maxHeight - 32))
              : math.min(
                  screenHeight * 0.65,
                  math.max(160.0, constraints.maxHeight - 24),
                );

          final card = Material(
            color: wsColors.cardBg,
            elevation: 8,
            shadowColor: Colors.black.withValues(alpha: 0.22),
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: wsColors.subtleBorder, width: 0.9),
              ),
              constraints: BoxConstraints(
                maxWidth: wide ? 440 : double.infinity,
                maxHeight: maxHeight,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 头部：AI 标识 + 跳至完整 AI + 关闭
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                    child: Row(
                      children: [
                        Icon(Icons.auto_awesome, size: 16, color: cs.primary),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            '快捷 AI 指令',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.uiStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: _jumpToFullAi,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                          ),
                          icon: const Icon(Icons.open_in_new_rounded, size: 13.5),
                          label: Text(
                            '跳至完整 AI',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.uiStyle(fontSize: 12),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭快捷浮层',
                          visualDensity: VisualDensity.compact,
                          iconSize: 17,
                          icon: const Icon(Icons.close),
                          onPressed: widget.onClose,
                        ),
                      ],
                    ),
                  ),
                  Divider(color: wsColors.subtleBorder),

                  // 中部自适应滚动区（保障 380x800 + 300px 软键盘绝不溢出）
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 上下文位置徽章 + 轻量上下文占用指示（自适应 380dp + 1.3x 零溢出）
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 210),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cs.primary.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          widget.contextLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: AppTypography.uiStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color: cs.primary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Builder(
                                builder: (context) {
                                  final pct = chat.contextWindowLimit > 0
                                      ? ((chat.contextUsageTokens * 100) /
                                                chat.contextWindowLimit)
                                            .round()
                                            .clamp(0, 999)
                                      : 0;
                                  final highUsage =
                                      chat.contextWindowLimit > 0 &&
                                      chat.contextUsageTokens >=
                                          (chat.contextWindowLimit * 0.65);
                                  final badgeTint = highUsage
                                      ? wsColors.exam
                                      : cs.onSurfaceVariant;
                                  return ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 160,
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: highUsage
                                            ? wsColors.exam.withValues(
                                                alpha: 0.12,
                                              )
                                            : cs.onSurface.withValues(
                                                alpha: 0.05,
                                              ),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (chat.isCompacting)
                                            const SizedBox(
                                              width: 11,
                                              height: 11,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.8,
                                              ),
                                            )
                                          else
                                            Icon(
                                              Icons.memory_outlined,
                                              size: 12.5,
                                              color: badgeTint,
                                            ),
                                          const SizedBox(width: 4),
                                          Flexible(
                                            child: Text(
                                              chat.isCompacting
                                                  ? '正在压缩…'
                                                  : '上下文 $pct%',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: AppTypography.uiStyle(
                                                fontSize: 11,
                                                fontWeight: highUsage
                                                    ? FontWeight.w600
                                                    : FontWeight.w500,
                                                color: badgeTint,
                                                fontFeatures:
                                                    tabularFigureFeatures,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),

                          if (chat.isStreaming) ...[
                            const SizedBox(height: 10),
                            Semantics(
                              liveRegion: true,
                              child: Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: cs.surfaceContainerLow,
                                  borderRadius: BorderRadius.circular(10),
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
                                        const SizedBox(
                                          width: 13,
                                          height: 13,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            chat.stageStatus.isNotEmpty
                                                ? chat.stageStatus
                                                : '正在思考…',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: AppTypography.uiStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: cs.primary,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (chat.activeToolCalls.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 6,
                                        children: [
                                          for (final item
                                              in chat.activeToolCalls)
                                            ConstrainedBox(
                                              constraints: const BoxConstraints(
                                                maxWidth: 260,
                                              ),
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 3,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: item.isError
                                                      ? cs.error.withValues(
                                                          alpha: 0.08,
                                                        )
                                                      : wsColors.cardBg,
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                        999,
                                                      ),
                                                  border: Border.all(
                                                    color: item.isError
                                                        ? cs.error.withValues(
                                                            alpha: 0.35,
                                                          )
                                                        : wsColors.subtleBorder,
                                                    width: 0.75,
                                                  ),
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    if (!item.isCompleted)
                                                      const SizedBox(
                                                        width: 11,
                                                        height: 11,
                                                        child:
                                                            CircularProgressIndicator(
                                                              strokeWidth: 1.8,
                                                            ),
                                                      )
                                                    else
                                                      Icon(
                                                        item.isError
                                                            ? Icons
                                                                  .error_outline
                                                            : Icons
                                                                  .check_circle_outline,
                                                        size: 12.5,
                                                        color: item.isError
                                                            ? cs.error
                                                            : wsColors.done,
                                                      ),
                                                    const SizedBox(width: 4),
                                                    Flexible(
                                                      child: Text(
                                                        item.label,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style:
                                                            AppTypography.uiStyle(
                                                              fontSize: 11,
                                                              color:
                                                                  item.isError
                                                                  ? cs.error
                                                                  : cs.onSurfaceVariant,
                                                            ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                    if (chat.streamingText.isNotEmpty) ...[
                                      const SizedBox(height: 6),
                                      Text(
                                        chat.streamingText,
                                        maxLines: 4,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppTypography.uiStyle(
                                          fontSize: 12.5,
                                          color: cs.onSurface,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ] else if (_resolveVisibleAssistantMessage(chat) !=
                              null) ...[
                            const SizedBox(height: 10),
                            _buildResultSection(
                              context,
                              _resolveVisibleAssistantMessage(chat)!,
                              cs,
                              wsColors,
                              chat,
                            ),
                          ],

                          if (chat.errorMessage != null &&
                              (_resolveVisibleAssistantMessage(chat) == null ||
                                  !_resolveVisibleAssistantMessage(
                                    chat,
                                  )!.hasError)) ...[
                            const SizedBox(height: 10),
                            _buildErrorBox(
                              context,
                              chat.errorMessage!,
                              cs,
                              statusCode: chat.errorStatusCode,
                              isStreaming: chat.isStreaming,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),

                  Divider(color: wsColors.subtleBorder),

                  // 底部紧凑输入条
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('quick_ai_input'),
                            controller: _inputCtrl,
                            focusNode: _inputFocus,
                            minLines: 1,
                            maxLines: 3,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _submit(),
                            style: AppTypography.uiStyle(fontSize: 13.5),
                            decoration: InputDecoration(
                              hintText: '输入问题、查课/DDL、调课指令或 /compact…',
                              hintStyle: AppTypography.uiStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant.withValues(
                                  alpha: 0.78,
                                ),
                              ),
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              filled: false,
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 6,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: chat.isStreaming
                              ? '停止生成'
                              : '发送快捷指令 (Ctrl+Enter)',
                          child: Semantics(
                            button: true,
                            label: chat.isStreaming ? '停止生成' : '发送快捷指令',
                            child: Material(
                              color: chat.isStreaming ? cs.error : cs.primary,
                              shape: const CircleBorder(),
                              child: InkWell(
                                key: const Key('quick_ai_send_btn'),
                                customBorder: const CircleBorder(),
                                onTap: chat.isStreaming
                                    ? () => chat.cancelActive()
                                    : _submit,
                                child: SizedBox(
                                  width: 32,
                                  height: 32,
                                  child: Icon(
                                    chat.isStreaming
                                        ? Icons.stop_rounded
                                        : Icons.arrow_upward_rounded,
                                    size: 17,
                                    color: chat.isStreaming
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

          return Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: widget.onClose,
                  child: Container(
                    color: Colors.black.withValues(alpha: wide ? 0.14 : 0.22),
                  ),
                ),
              ),
              if (wide)
                Positioned(right: 20, bottom: 20, child: card)
              else
                Positioned(left: 12, right: 12, bottom: 12, child: card),
            ],
          );
        },
      ),
    );
  }

  Widget _buildResultSection(
    BuildContext context,
    AiChatMessage msg,
    ColorScheme cs,
    WorkspaceColors wsColors,
    AiChatProvider chat,
  ) {
    if (msg.hasError) {
      return _buildErrorBox(
        context,
        msg.errorMessage!,
        cs,
        statusCode: chat.errorStatusCode,
        isStreaming: chat.isStreaming,
      );
    }

    final plan = msg.plan;
    final replyText = msg.content.trim().isNotEmpty
        ? msg.content.trim()
        : (plan != null && plan.reply.trim().isNotEmpty
            ? plan.reply.trim()
            : (plan?.summary.trim() ?? ''));

    if (plan == null || plan.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (replyText.isNotEmpty)
            AiMarkdownBody(
              markdown: replyText,
              fontSize: 13,
              onOpenSubject: widget.onOpenSubject,
            ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _jumpToFullAi,
              icon: const Icon(Icons.forum_outlined, size: 14),
              label: const Text('在完整 AI 中继续'),
            ),
          ),
        ],
      );
    }

    final committed = msg.commitStatus == AiChatCommitStatus.committed;
    final undone = msg.commitStatus == AiChatCommitStatus.undone;
    final ambiguous = plan.hasUnresolvedAmbiguity;
    final previewItems = _buildCompactPreviewItems(plan, maxItems: 3);
    final hiddenCount = (plan.totalCount - previewItems.length).clamp(0, 999);
    final hasWarningsOrDuplicates =
        plan.subjects.any((e) => !e.isValid) ||
        plan.scheduleSlots.any((e) => !e.isValid) ||
        plan.taskEvents.any((e) => !e.isValid || e.isPossibleDuplicate) ||
        plan.courseNotes.any((e) => !e.isValid) ||
        plan.quizQuestions.any((e) => !e.isValid);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (replyText.isNotEmpty) ...[
          AiMarkdownBody(
            markdown: replyText,
            fontSize: 13,
            onOpenSubject: widget.onOpenSubject,
          ),
          const SizedBox(height: 8),
        ],
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: committed
                  ? wsColors.done.withValues(alpha: 0.4)
                  : wsColors.subtleBorder,
              width: 0.85,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _buildCompactPlanSummary(plan),
                style: AppTypography.uiStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (previewItems.isNotEmpty) ...[
                const SizedBox(height: 6),
                for (final item in previewItems)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          item.hasWarning
                              ? Icons.warning_amber_rounded
                              : Icons.subdirectory_arrow_right_rounded,
                          size: 13,
                          color: item.hasWarning
                              ? wsColors.exam
                              : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            item.text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.uiStyle(
                              fontSize: 11.5,
                              color: item.hasWarning
                                  ? wsColors.exam
                                  : cs.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (hiddenCount > 0)
                  Text(
                    '…另有 $hiddenCount 项，可在完整 AI 中展开全部审阅',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.uiStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
              ],
              if (ambiguous && !committed && !undone) ...[
                const SizedBox(height: 6),
                Text(
                  '存在同名/模糊课程需要归属消歧，请前往完整 AI 界面确认后写入。',
                  style: AppTypography.uiStyle(
                    fontSize: 11.5,
                    color: wsColors.exam,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ] else if (!committed &&
                  !undone &&
                  !ambiguous &&
                  plan.scheduleSlots.any(
                    (s) => s.selected && s.conflictWarning != null,
                  )) ...[
                const SizedBox(height: 6),
                Text(
                  '提示：包含与现有课表重叠的排课，请先核对冲突或前往完整 AI 调整节次后再写入。',
                  style: AppTypography.uiStyle(
                    fontSize: 11.5,
                    color: wsColors.exam,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ] else if (!committed &&
                  !undone &&
                  !ambiguous &&
                  plan.selectedCount == 0) ...[
                const SizedBox(height: 6),
                Text(
                  hasWarningsOrDuplicates
                      ? '当前 0 项可直接写入（包含待补全或疑似重复条目），请前往完整 AI 界面修正或勾选后再写入。'
                      : '当前未勾选任何写入项（0 项），请前往完整 AI 界面确认后再写入。',
                  style: AppTypography.uiStyle(
                    fontSize: 11.5,
                    color: wsColors.exam,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (committed) ...[
                    Chip(
                      avatar: Icon(
                        Icons.check_circle_outline,
                        size: 14,
                        color: wsColors.done,
                      ),
                      label: Text(
                        '已写入工作台',
                        style: AppTypography.uiStyle(
                          fontSize: 11.5,
                          color: wsColors.done,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                    if (context
                            .read<AiChatProvider>()
                            .undoSnapshotForMessage(msg.id) !=
                        null)
                      OutlinedButton(
                        onPressed: _undoing ? null : _undoInlineCommit,
                        child: Text(_undoing ? '撤销中…' : '撤销'),
                      ),
                  ] else if (undone) ...[
                    Text(
                      '已撤销本次写入',
                      style: AppTypography.uiStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ] else if (ambiguous) ...[
                    FilledButton.tonalIcon(
                      onPressed: _jumpToFullAi,
                      icon: const Icon(Icons.alt_route_rounded, size: 15),
                      label: const Text('去完整 AI 确认归属'),
                    ),
                  ] else if (plan.selectedCount > 0) ...[
                    FilledButton.icon(
                      onPressed: _committing ? null : _commitInlinePlan,
                      icon: _committing
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check_rounded, size: 15),
                      label: Text('确认写入 (${plan.selectedCount} 项)'),
                    ),
                  ] else ...[
                    FilledButton.tonalIcon(
                      onPressed: _jumpToFullAi,
                      icon: const Icon(Icons.fact_check_outlined, size: 15),
                      label: const Text('去完整 AI 核对'),
                    ),
                  ],
                  TextButton(
                    onPressed: _jumpToFullAi,
                    child: const Text('在完整 AI 中继续'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildErrorBox(
    BuildContext context,
    String msg,
    ColorScheme cs, {
    int? statusCode,
    bool isStreaming = false,
  }) {
    final isConfigErr = UnifiedAiGateway.isAuthOrQuotaErrorMessage(
      msg,
      statusCode: statusCode,
    );
    final settings = context.read<SettingsProvider>();
    CloudSyncProvider? cloud;
    try {
      cloud = context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      cloud = null;
    }
    final canQuickLogin =
        isConfigErr &&
        settings.aiRouteMode == AiRouteMode.serverManaged &&
        settings.hasCloudServerConfig &&
        !(cloud?.isLoggedIn ?? false);
    final canRetry =
        !isStreaming &&
        ((_lastAssistantMessage?.hasError ?? false) ||
            (_lastSubmittedPrompt?.isNotEmpty ?? false));
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.error.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: cs.error.withValues(alpha: 0.3),
            width: 0.75,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              msg,
              style: AppTypography.uiStyle(fontSize: 12, color: cs.error),
            ),
            if (canQuickLogin ||
                canRetry ||
                (isConfigErr && widget.onOpenAiSettings != null)) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (canQuickLogin)
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        final chat = context.read<AiChatProvider>();
                        final ok = await AccountAuthDialog.show(
                          context,
                          onOpenServerSettings: widget.onOpenAiSettings == null
                              ? null
                              : () {
                                  widget.onClose();
                                  widget.onOpenAiSettings!();
                                },
                        );
                        if (ok == true && mounted) {
                          chat.clearError();
                        }
                      },
                      icon: const Icon(Icons.login_rounded, size: 14),
                      label: const Text('立即登录 / 注册'),
                    ),
                  if (canRetry)
                    OutlinedButton.icon(
                      onPressed: _retryLast,
                      icon: const Icon(Icons.refresh_rounded, size: 14),
                      label: const Text('重试'),
                    ),
                  if (isConfigErr && widget.onOpenAiSettings != null)
                    OutlinedButton(
                      onPressed: () {
                        widget.onClose();
                        widget.onOpenAiSettings!();
                      },
                      child: const Text('前往 AI 设置'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
