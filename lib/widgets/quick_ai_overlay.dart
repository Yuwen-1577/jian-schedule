import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/ai/ai_chat_models.dart';
import '../providers/ai_chat_provider.dart';
import '../providers/cloud_sync_provider.dart';
import '../providers/schedule_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/ai_commit_coordinator.dart';
import '../services/ai_gateway_service.dart';
import '../services/ai_orchestrator_service.dart';
import '../services/database_service.dart';
import '../services/server_contracts.dart';
import '../theme/app_theme.dart';
import '../theme/responsive.dart';
import 'ai_chat/ai_markdown_body.dart';
import 'ai_consent_dialog.dart';
import 'app_toast.dart';

/// 页面内角落快捷 AI 指令浮层（R4）：
/// - 不离开当前页面，渲染在 `HomePage` `Scaffold.body` `Stack` 内部；
/// - 严格使用 `LayoutBuilder` 约束高度（绝不在已随软键盘缩小的 `Scaffold.body` 内重复累加 `viewInsets.bottom`）；
/// - 支持「智能规划 / 快速问答」切换、P1-20 首次外发隐私确认、行内预览与就地写入、以及一键跳至完整 AI 屏幕。
class QuickAiCommandOverlay extends StatefulWidget {
  const QuickAiCommandOverlay({
    super.key,
    required this.contextLabel,
    required this.onClose,
    required this.onJumpToFullAi,
    this.onOpenAiSettings,
    this.gatewayOverride,
    this.dbOverride,
  });

  final String contextLabel;
  final VoidCallback onClose;
  final VoidCallback onJumpToFullAi;
  final VoidCallback? onOpenAiSettings;
  final AiGateway? gatewayOverride;
  final DatabaseService? dbOverride;

  @override
  State<QuickAiCommandOverlay> createState() => _QuickAiCommandOverlayState();
}

class _QuickAiCommandOverlayState extends State<QuickAiCommandOverlay> {
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();

  bool _planMode = true;
  bool _committing = false;
  bool _undoing = false;
  AiChatMessage? _lastAssistantMessage;
  AiUndoSnapshot? _committedSnapshot;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    _inputFocus.dispose();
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

  AiGateway? _resolveEffectiveGateway(
    BuildContext context,
    SettingsProvider settings,
  ) {
    if (widget.gatewayOverride != null) return widget.gatewayOverride;
    if (settings.aiRouteMode == AiRouteMode.serverManaged) {
      CloudSyncProvider? cloud;
      try {
        cloud = context.read<CloudSyncProvider>();
      } on ProviderNotFoundException {
        cloud = null;
      }
      final token = cloud?.session?.accessToken;
      if (token != null && token.trim().isNotEmpty) {
        final cfg = settings.buildAiGatewayConfig(userAccessToken: token);
        if (cfg.isReady) {
          return UnifiedAiGateway(config: cfg);
        }
      }
    }
    return null;
  }

  Future<void> _submit() async {
    final chat = context.read<AiChatProvider>();
    if (chat.isStreaming) return;

    final text = _inputCtrl.text.trim();
    if (text.isEmpty) {
      AppToast.show(context, '请先输入快捷指令或问题');
      return;
    }

    final settings = context.read<SettingsProvider>();
    final snapshot = _buildContextSnapshot(context);
    final effectiveGateway = _resolveEffectiveGateway(context, settings);
    final consented = await _ensureConsent(context, settings);
    if (!consented || !mounted) return;

    // 每次在快捷浮层发起独立对话（如当前浮层尚未建立专属会话则新建一条，避免覆盖用户原有会话）
    if (_lastAssistantMessage == null) {
      await chat.startNewConversation();
      if (!mounted) return;
    }

    setState(() {
      _committedSnapshot = null;
    });

    final result = await chat.sendMessage(
      promptOverride: text,
      attachmentsOverride: const [],
      gateway: effectiveGateway,
      settings: settings,
      contextSnapshot: snapshot,
      consentGranted: true,
      planModeOverride: _planMode,
      generateQuizzesOverride: false,
    );
    if (!mounted) return;
    if (result != null) {
      _inputCtrl.clear();
      setState(() {
        _lastAssistantMessage = result;
      });
    } else if (chat.activeMessages.isNotEmpty &&
        chat.activeMessages.last.isAssistant) {
      setState(() {
        _lastAssistantMessage = chat.activeMessages.last;
      });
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
      if (!mounted) return;
      final refreshed = chat.activeMessages
          .where((m) => m.id == msg.id)
          .firstOrNull;
      setState(() {
        _committedSnapshot = result.undoSnapshot;
        if (refreshed != null) _lastAssistantMessage = refreshed;
      });
      AppToast.show(context, result.buildSummaryMessage());
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '写入失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _committing = false);
    }
  }

  Future<void> _undoInlineCommit() async {
    final msg = _lastAssistantMessage;
    final snap = _committedSnapshot;
    if (msg == null || snap == null || _undoing) return;
    setState(() => _undoing = true);
    try {
      final chat = context.read<AiChatProvider>();
      final undoResult = await AiCommitCoordinator.undo(
        context: context,
        snapshot: snap,
        db: widget.dbOverride,
      );
      if (!mounted) return;
      await chat.markPlanUndone(msg.id);
      if (!mounted) return;
      final refreshed = chat.activeMessages
          .where((m) => m.id == msg.id)
          .firstOrNull;
      setState(() {
        _committedSnapshot = null;
        if (refreshed != null) _lastAssistantMessage = refreshed;
      });
      AppToast.show(context, undoResult.buildSummaryMessage());
    } catch (e) {
      if (mounted) {
        AppToast.show(context, '撤销失败：$e', isError: true);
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
      chat.setPlanMode(_planMode);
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
          final wide = isDesktopLayout(constraints.maxWidth);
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
                          // 上下文徽章 + 模式切换
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  widget.contextLabel,
                                  style: AppTypography.uiStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                              Wrap(
                                spacing: 6,
                                children: [
                                  ChoiceChip(
                                    label: Text(
                                      '智能规划',
                                      style: AppTypography.uiStyle(
                                        fontSize: 11.5,
                                      ),
                                    ),
                                    visualDensity: VisualDensity.compact,
                                    selected: _planMode,
                                    onSelected: (_) =>
                                        setState(() => _planMode = true),
                                  ),
                                  ChoiceChip(
                                    label: Text(
                                      '快速问答',
                                      style: AppTypography.uiStyle(
                                        fontSize: 11.5,
                                      ),
                                    ),
                                    visualDensity: VisualDensity.compact,
                                    selected: !_planMode,
                                    onSelected: (_) =>
                                        setState(() => _planMode = false),
                                  ),
                                ],
                              ),
                            ],
                          ),

                          if (chat.isStreaming) ...[
                            const SizedBox(height: 10),
                            Container(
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
                                              : '正在处理…',
                                          style: AppTypography.uiStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: cs.primary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (chat.streamingText.isNotEmpty && !_planMode) ...[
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
                          ] else if (_lastAssistantMessage != null) ...[
                            const SizedBox(height: 10),
                            _buildResultSection(
                              context,
                              _lastAssistantMessage!,
                              cs,
                              wsColors,
                            ),
                          ],

                          if (chat.errorMessage != null &&
                              (_lastAssistantMessage == null ||
                                  !_lastAssistantMessage!.hasError)) ...[
                            const SizedBox(height: 10),
                            _buildErrorBox(context, chat.errorMessage!, cs),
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
                              hintText: _planMode
                                  ? '输入调课、DDL 或笔记指令…'
                                  : '向 AI 快速提问当前课程问题…',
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
                        Material(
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
                                color: cs.onPrimary,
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
  ) {
    if (msg.hasError) {
      return _buildErrorBox(context, msg.errorMessage!, cs);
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
            AiMarkdownBody(markdown: replyText, fontSize: 13),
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (replyText.isNotEmpty) ...[
          AiMarkdownBody(markdown: replyText, fontSize: 13),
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
                    if (_committedSnapshot != null)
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

  Widget _buildErrorBox(BuildContext context, String msg, ColorScheme cs) {
    final isConfigErr =
        msg.contains('设置') || msg.contains('API') || msg.contains('登录');
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.error.withValues(alpha: 0.3), width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            msg,
            style: AppTypography.uiStyle(fontSize: 12, color: cs.error),
          ),
          if (isConfigErr && widget.onOpenAiSettings != null) ...[
            const SizedBox(height: 6),
            OutlinedButton(
              onPressed: () {
                widget.onClose();
                widget.onOpenAiSettings!();
              },
              child: const Text('AI 设置'),
            ),
          ],
        ],
      ),
    );
  }
}
