import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/ai/ai_chat_models.dart';
import '../models/ai/ai_context_snapshot.dart';
import '../services/agent/agent_tools.dart';
import '../services/agent/ai_agent_runner.dart';
import '../services/agent/context_window_builder.dart';
import '../services/agent/token_estimator.dart';
import '../services/ai_gateway_service.dart';
import '../services/database_service.dart';
import '../services/document_extract_service.dart';
import '../services/server_contracts.dart';
import 'settings_provider.dart';

export '../services/agent/ai_agent_runner.dart' show AiToolProgressItem;

/// 全局 AI 助手多轮对话与轻量 Agent Harness 状态管理（Provider）。
///
/// - 基于 SQLite v7 Append-Only 账本与 `ContextWindowBuilder` 派生 KV-Cache 友好窗口；
/// - 由 `AiAgentRunner` 调度 5 个原生工具，自动兼顾查询问答、审阅落库与单科出题；
/// - 内置双水位迟滞自动压缩 + 手动 `/compact` 一键压缩与受管后台生命周期；
/// - 严守 P1-20 隐私开关与并发/会话切换/取消竞态防护。
class AiChatProvider extends ChangeNotifier {
  AiChatProvider({
    DatabaseService? db,
    AiGateway? gatewayOverride,
    this.lazyInit = false,
    int contextWindowLimit = 64000,
    CompactionPolicy compactionPolicy = const CompactionPolicy(),
  }) : _db = db ?? DatabaseService(),
       _gatewayOverride = gatewayOverride,
       _contextWindowLimit =
           contextWindowLimit > 0 ? contextWindowLimit : 64000,
       _compactionPolicy = compactionPolicy;

  static const int maxAttachmentCacheEntries = 50;
  static const _uuid = Uuid();
  static final RegExp _whitespaceRx = RegExp(r'\s+');

  final DatabaseService _db;
  final AiGateway? _gatewayOverride;
  final bool lazyInit;
  final int _contextWindowLimit;
  final CompactionPolicy _compactionPolicy;

  bool _initialized = false;
  bool _disposed = false;
  bool _loadingConversations = false;
  bool _loadingMessages = false;
  int _selectGeneration = 0;
  int _sessionGeneration = 0;

  List<AiChatConversation> _conversations = const [];
  String _searchQuery = '';
  String? _activeConversationId;
  AiChatConversation? _cachedActiveConversation;
  List<AiChatMessage> _activeMessages = const [];
  List<AiChatCompaction> _activeCompactions = const [];
  int _contextUsageTokens = 0;
  bool _lastIncludeWorkspaceContext = true;

  // 草稿输入状态
  String _draftPrompt = '';
  List<AiAttachment> _draftAttachments = const [];
  AiWorkflowKind? _selectedWorkflow;
  int _quizCount = 6;

  // 活跃流式执行状态
  bool _isStreaming = false;
  String _streamingText = '';
  String _streamingReasoning = '';
  String _stageStatus = '';
  List<AiToolProgressItem> _activeToolCalls = const [];
  String? _activeStreamingConversationId;
  AiCancelToken? _activeCancelToken;
  Completer<void>? _activeRunCompleter;
  int _runGeneration = 0;

  // 受管后台摘要压缩状态
  bool _isCompacting = false;
  String? _activeCompactionConvId;
  AiCancelToken? _activeCompactionToken;
  Future<void>? _activeCompactionFuture;

  // 最近一次阻塞性错误提示
  String? _errorMessage;
  int? _errorStatusCode;
  String? _errorDetail;

  // 当前会话内有界附件缓存（user messageId -> 完整 AiAttachment 列表）
  final LinkedHashMap<String, List<AiAttachment>> _attachmentCacheByMessageId =
      LinkedHashMap<String, List<AiAttachment>>();

  // 跨视图持久的会话级撤销快照映射（messageId -> AiUndoSnapshot），避免切屏/缩放丢失撤销
  final Map<String, AiUndoSnapshot> _sessionUndoByMessageId = {};
  int _undoVersion = 0;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _activeCancelToken?.cancel();
    _activeCompactionToken?.cancel();
    _attachmentCacheByMessageId.clear();
    _sessionUndoByMessageId.clear();
    super.dispose();
  }

  // ============ 只读状态 Getters ============

  bool get initialized => _initialized;
  bool get loadingConversations => _loadingConversations;
  bool get loadingMessages => _loadingMessages;
  bool get hasGatewayOverride => _gatewayOverride != null;
  int get undoVersion => _undoVersion;

  List<AiChatConversation> get conversations => _conversations;

  Map<AiChatTimeGroup, List<AiChatConversation>> get groupedConversations =>
      groupConversationsByTime(_conversations);

  String get searchQuery => _searchQuery;
  String? get activeConversationId => _activeConversationId;

  AiChatConversation? get activeConversation {
    final id = _activeConversationId;
    if (id == null) return null;
    for (final c in _conversations) {
      if (c.id == id) return c;
    }
    if (_cachedActiveConversation?.id == id) {
      return _cachedActiveConversation;
    }
    return null;
  }

  AiUndoSnapshot? undoSnapshotForMessage(String messageId) =>
      _sessionUndoByMessageId[messageId];

  void recordMessageUndo(String messageId, AiUndoSnapshot snapshot) {
    if (snapshot.isEmpty) return;
    _sessionUndoByMessageId[messageId] = snapshot;
    _undoVersion++;
    _safeNotify();
  }

  void clearMessageUndo(String messageId) {
    if (_sessionUndoByMessageId.remove(messageId) != null) {
      _undoVersion++;
      _safeNotify();
    }
  }

  String? findMessageIdForUndoSnapshot(AiUndoSnapshot snapshot) {
    for (final entry in _sessionUndoByMessageId.entries) {
      if (snapshotsMatch(entry.value, snapshot)) {
        return entry.key;
      }
    }
    return null;
  }

  static bool snapshotsMatch(AiUndoSnapshot? a, AiUndoSnapshot? b) {
    if (a == null || b == null) return false;
    return identical(a, b) ||
        (a.committedAtIso.isNotEmpty &&
            a.committedAtIso == b.committedAtIso &&
            a.summaryLabel == b.summaryLabel);
  }

  List<AiChatMessage> get activeMessages => _activeMessages;

  List<AiChatCompaction> get activeCompactions => _activeCompactions;

  String get draftPrompt => _draftPrompt;
  List<AiAttachment> get draftAttachments => _draftAttachments;
  AiWorkflowKind? get selectedWorkflow => _selectedWorkflow;
  int get quizCount => _quizCount;

  bool get isStreaming => _isStreaming;
  String get streamingText => _streamingText;
  String get streamingReasoning => _streamingReasoning;
  String get stageStatus => _stageStatus;
  List<AiToolProgressItem> get activeToolCalls => _activeToolCalls;
  String? get activeStreamingConversationId => _activeStreamingConversationId;

  int get contextUsageTokens => _contextUsageTokens;
  int get contextWindowLimit => _contextWindowLimit;
  bool get isCompacting => _isCompacting;

  String? get errorMessage => _errorMessage;
  int? get errorStatusCode => _errorStatusCode;
  String? get errorDetail => _errorDetail;

  bool hasCachedAttachments(String messageId) =>
      _attachmentCacheByMessageId.containsKey(messageId);

  // ============ 初始化与会话列表管理 ============

  Future<void> init() async {
    if (_initialized || lazyInit) return;
    await loadConversations();
    if (_activeConversationId != null && !_disposed) {
      try {
        _activeCompactions = List<AiChatCompaction>.unmodifiable(
          await _db.listAiCompactions(_activeConversationId!),
        );
        _recomputeContextUsageTokens();
        _safeNotify();
      } catch (e, st) {
        debugPrint('AiChatProvider.init compactions load failed: $e\n$st');
      }
    }
    _initialized = true;
  }

  Future<void> loadConversations() async {
    _loadingConversations = true;
    _safeNotify();
    try {
      final list = _searchQuery.trim().isEmpty
          ? await _db.listAiConversations()
          : await _db.searchAiConversations(_searchQuery);
      if (_disposed) return;
      _conversations = List<AiChatConversation>.unmodifiable(list);
      _syncCachedActiveConversation(_conversations);
      _initialized = true;
      _recomputeContextUsageTokens();
    } catch (e, st) {
      debugPrint('AiChatProvider.loadConversations failed: $e\n$st');
      if (!_disposed) {
        _errorMessage = UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: '加载历史对话失败，请稍后重试',
        );
        _errorDetail = e.toString();
      }
    } finally {
      _loadingConversations = false;
      _safeNotify();
    }
  }

  void _syncCachedActiveConversation(List<AiChatConversation> list) {
    final id = _activeConversationId;
    if (id == null) {
      _cachedActiveConversation = null;
      return;
    }
    for (final c in list) {
      if (c.id == id) {
        _cachedActiveConversation = c;
        return;
      }
    }
  }

  Future<void> setSearchQuery(String query) async {
    _searchQuery = query;
    await loadConversations();
  }

  // ============ 草稿编辑 ============

  void setDraftPrompt(String value) {
    if (_draftPrompt == value) return;
    _draftPrompt = value;
    _safeNotify();
  }

  void addDraftAttachments(Iterable<AiAttachment> items) {
    final existingIds = _draftAttachments.map((e) => e.id).toSet();
    final next = List<AiAttachment>.from(_draftAttachments);
    var changed = false;
    for (final item in items) {
      if (existingIds.add(item.id)) {
        next.add(item);
        changed = true;
      }
    }
    if (changed) {
      _draftAttachments = List<AiAttachment>.unmodifiable(next);
      _safeNotify();
    }
  }

  void removeDraftAttachment(String attachmentId) {
    final next = _draftAttachments.where((a) => a.id != attachmentId).toList();
    if (next.length != _draftAttachments.length) {
      _draftAttachments = List<AiAttachment>.unmodifiable(next);
      _safeNotify();
    }
  }

  void clearDraftAttachments() {
    if (_draftAttachments.isEmpty) return;
    _draftAttachments = const [];
    _safeNotify();
  }

  void setSelectedWorkflow(AiWorkflowKind? workflow) {
    if (_selectedWorkflow == workflow) return;
    _selectedWorkflow = workflow;
    _safeNotify();
  }

  void setQuizCount(int value) {
    final clamped = value.clamp(2, 15);
    if (_quizCount == clamped) return;
    _quizCount = clamped;
    _safeNotify();
  }

  void clearDraft() {
    _draftPrompt = '';
    _draftAttachments = const [];
    _safeNotify();
  }

  /// 在发送/授权前向 UI 报告 AI 服务尚未就绪的配置引导（不创建空会话、不触发外部请求）。
  void reportConfigurationRequired(AiGatewayConfig config) {
    _setError(
      config.routeMode == AiRouteMode.serverManaged
          ? '当前为「官方托管免费配额」模式，请先登录账号，或在「AI 与云同步设置」切至自备模型密钥'
          : '请先在「设置 → AI 与云同步」填写 API 地址、API Key 与模型名称',
      statusCode: 401,
    );
  }

  void clearError() {
    if (_errorMessage == null &&
        _errorStatusCode == null &&
        _errorDetail == null) {
      return;
    }
    _errorMessage = null;
    _errorStatusCode = null;
    _errorDetail = null;
    _safeNotify();
  }

  // ============ 会话生命周期与流式取消 ============

  Future<void> cancelActive() async {
    _sessionGeneration++;
    final token = _activeCancelToken;
    final completer = _activeRunCompleter;
    if (token == null && !_isStreaming) return;
    token?.cancel();
    if (completer != null && !completer.isCompleted) {
      try {
        await completer.future;
      } catch (_) {}
    }
  }

  @visibleForTesting
  Future<void> waitForBackgroundCompaction() async {
    final future = _activeCompactionFuture;
    if (future != null) {
      try {
        await future;
      } catch (_) {}
    }
  }

  Future<void> startNewConversation() async {
    _sessionGeneration++;
    _selectGeneration++;
    await cancelActive();
    _activeConversationId = null;
    _cachedActiveConversation = null;
    _activeMessages = const [];
    _activeCompactions = const [];
    _contextUsageTokens = 0;
    _streamingText = '';
    _streamingReasoning = '';
    _stageStatus = '';
    _activeToolCalls = const [];
    _errorMessage = null;
    _errorStatusCode = null;
    _errorDetail = null;
    _safeNotify();
  }

  Future<void> selectConversation(String conversationId) async {
    _sessionGeneration++;
    final gen = ++_selectGeneration;
    await cancelActive();
    if (gen != _selectGeneration || _disposed) return;
    _activeConversationId = conversationId;
    _syncCachedActiveConversation(_conversations);
    _loadingMessages = true;
    _streamingText = '';
    _streamingReasoning = '';
    _stageStatus = '';
    _activeToolCalls = const [];
    _errorMessage = null;
    _errorStatusCode = null;
    _errorDetail = null;
    _safeNotify();

    try {
      final results = await Future.wait([
        _db.listAiMessages(conversationId),
        _db.listAiCompactions(conversationId),
      ]);
      if (gen != _selectGeneration || _disposed) return;
      _activeMessages = List<AiChatMessage>.unmodifiable(
        results[0] as List<AiChatMessage>,
      );
      _activeCompactions = List<AiChatCompaction>.unmodifiable(
        results[1] as List<AiChatCompaction>,
      );
      await _refreshConversationsSilently();
      if (gen != _selectGeneration || _disposed) return;
      _recomputeContextUsageTokens();
    } finally {
      if (gen == _selectGeneration && !_disposed) {
        _loadingMessages = false;
        _safeNotify();
      }
    }
  }

  Future<void> renameConversation(
    String conversationId,
    String newTitle,
  ) async {
    await _db.renameAiConversation(conversationId, newTitle);
    if (_cachedActiveConversation?.id == conversationId) {
      _cachedActiveConversation = _cachedActiveConversation!.copyWith(
        title: newTitle.trim().isEmpty ? '新对话' : newTitle.trim(),
      );
    }
    await loadConversations();
  }

  Future<void> setConversationPinned(
    String conversationId,
    bool isPinned,
  ) async {
    await _db.setAiConversationPinned(conversationId, isPinned);
    if (_cachedActiveConversation?.id == conversationId) {
      _cachedActiveConversation = _cachedActiveConversation!.copyWith(
        isPinned: isPinned,
      );
    }
    await loadConversations();
  }

  Future<void> togglePinConversation(String conversationId) async {
    AiChatConversation? target;
    for (final c in _conversations) {
      if (c.id == conversationId) {
        target = c;
        break;
      }
    }
    if (target == null) return;
    await setConversationPinned(conversationId, !target.isPinned);
  }

  Future<void> deleteConversation(String conversationId) async {
    _sessionGeneration++;
    _selectGeneration++;
    await cancelActive();
    if (_activeCompactionConvId == conversationId) {
      _activeCompactionToken?.cancel();
      final pending = _activeCompactionFuture;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
      }
    }
    if (_activeConversationId == conversationId) {
      for (final msg in _activeMessages) {
        _attachmentCacheByMessageId.remove(msg.id);
        _sessionUndoByMessageId.remove(msg.id);
      }
      _activeConversationId = null;
      _cachedActiveConversation = null;
      _activeMessages = const [];
      _activeCompactions = const [];
      _contextUsageTokens = 0;
    }
    await _db.deleteAiConversation(conversationId);
    await loadConversations();
  }

  // ============ 计划卡片修改与状态流转 ============

  Future<void> updateActiveMessagePlan(
    String messageId,
    AiActionPlan plan,
  ) async {
    final idx = _activeMessages.indexWhere((m) => m.id == messageId);
    if (idx == -1) return;
    final current = _activeMessages[idx];
    if (!await _db.aiConversationExists(current.conversationId)) return;
    await _db.updateAiMessagePlanState(messageId, plan: plan);
    if (_activeConversationId == current.conversationId) {
      final updated = current.copyWith(
        plan: plan,
        updatedAt: DateTime.now().toUtc(),
      );
      final next = List<AiChatMessage>.from(_activeMessages);
      final liveIdx = next.indexWhere((m) => m.id == messageId);
      if (liveIdx != -1) {
        next[liveIdx] = updated;
        _activeMessages = List<AiChatMessage>.unmodifiable(next);
        _recomputeContextUsageTokens();
        _safeNotify();
      }
    }
  }

  Future<void> markPlanCommitted(
    String messageId, {
    AiActionPlan? updatedPlan,
  }) async {
    await _updateMessageCommitStatus(
      messageId,
      AiChatCommitStatus.committed,
      updatedPlan: updatedPlan,
    );
  }

  Future<void> markPlanUndone(String messageId) async {
    await _updateMessageCommitStatus(messageId, AiChatCommitStatus.undone);
  }

  Future<void> _updateMessageCommitStatus(
    String messageId,
    AiChatCommitStatus status, {
    AiActionPlan? updatedPlan,
  }) async {
    final idx = _activeMessages.indexWhere((m) => m.id == messageId);
    if (idx == -1) return;
    final current = _activeMessages[idx];
    if (!await _db.aiConversationExists(current.conversationId)) return;
    await _db.updateAiMessagePlanState(
      messageId,
      plan: updatedPlan,
      commitStatus: status,
    );
    if (_activeConversationId == current.conversationId) {
      final updated = current.copyWith(
        commitStatus: status,
        plan: updatedPlan ?? current.plan,
        updatedAt: DateTime.now().toUtc(),
      );
      final next = List<AiChatMessage>.from(_activeMessages);
      final liveIdx = next.indexWhere((m) => m.id == messageId);
      if (liveIdx != -1) {
        next[liveIdx] = updated;
        _activeMessages = List<AiChatMessage>.unmodifiable(next);
        _recomputeContextUsageTokens();
        _safeNotify();
      }
    }
  }

  // ============ 上下文手动 / 自动摘要压缩 ============

  /// 手动触发当前活跃会话的上下文摘要压缩（支持 `/compact [focusHint]` 与 UI 一键按钮）。
  Future<AiChatCompaction?> compactNow({
    String? focusHint,
    AiGateway? gateway,
    SettingsProvider? settings,
    bool consentGranted = false,
  }) async {
    if (_isStreaming || _isCompacting) return null;

    final convId = _activeConversationId;
    if (convId == null || !await _db.aiConversationExists(convId)) {
      _setError('暂无可压缩的历史对话');
      return null;
    }

    final latestCompaction =
        _activeCompactions.isNotEmpty ? _activeCompactions.last : null;
    final cutoffSeq = latestCompaction?.compactedThroughSeq ??
        activeConversation?.latestCompactionSeq ??
        0;
    final messages = await _db.listAiMessages(convId);
    final activeAfterCompact = [
      for (final m in messages)
        if (!m.isArchived && (cutoffSeq == 0 ? m.seq >= 0 : m.seq > cutoffSeq))
          m,
    ];
    final turns = ContextWindowBuilder.groupIntoTurns(activeAfterCompact);
    final plan = _compactionPolicy.planManualCompaction(activeTurns: turns);
    if (!plan.shouldCompact) {
      _setError('当前可压缩的历史轮次不足（至少需要 2 轮对话）');
      return null;
    }

    final effectiveGateway = _resolveOptionalGatewayForCompaction(
      gateway: gateway,
      settings: settings,
      consentGranted: consentGranted,
    );

    clearError();
    final token = AiCancelToken();
    _isCompacting = true;
    _activeCompactionConvId = convId;
    _activeCompactionToken = token;
    _stageStatus = '正在压缩上下文摘要…';
    _safeNotify();

    final work = () async {
      try {
        final created = await AgentCompactionRunner.compact(
          db: _db,
          conversationId: convId,
          plan: plan,
          previousCompaction: latestCompaction,
          gateway: effectiveGateway,
          focusHint: focusHint,
          cancelToken: token,
        );
        if (created == null || token.isCancelled || _disposed) return null;
        if (!await _db.aiConversationExists(convId)) return null;

        if (_activeConversationId == convId) {
          _activeCompactions = List<AiChatCompaction>.unmodifiable(
            await _db.listAiCompactions(convId),
          );
        }
        await _refreshConversationsSilently();
        _recomputeContextUsageTokens();
        return created;
      } on AiCancelledException {
        return null;
      } catch (e) {
        if (!token.isCancelled && !_disposed) {
          _setError(
            UnifiedAiGateway.sanitizeUserErrorMessage(
              e,
              fallback: '上下文压缩失败，请稍后重试',
            ),
            detail: e.toString(),
          );
        }
        return null;
      } finally {
        if (_activeCompactionToken == token) {
          _isCompacting = false;
          _activeCompactionConvId = null;
          _activeCompactionToken = null;
          _activeCompactionFuture = null;
          if (!_isStreaming) {
            _stageStatus = '';
          }
          _safeNotify();
        }
      }
    }();

    _activeCompactionFuture = work.then((_) {});
    return work;
  }

  void _launchBackgroundCompaction({
    required String conversationId,
    required CompactionPlan plan,
    required AiChatCompaction? previousCompaction,
    required AiGateway? gateway,
  }) {
    if (_isCompacting || _disposed || !plan.shouldCompact) return;

    final token = AiCancelToken();
    _isCompacting = true;
    _activeCompactionConvId = conversationId;
    _activeCompactionToken = token;
    _safeNotify();

    final future = () async {
      try {
        if (_disposed || token.isCancelled) return;
        if (!await _db.aiConversationExists(conversationId)) return;

        final created = await AgentCompactionRunner.compact(
          db: _db,
          conversationId: conversationId,
          plan: plan,
          previousCompaction: previousCompaction,
          gateway: gateway,
          cancelToken: token,
        );
        if (created == null || token.isCancelled || _disposed) return;
        if (!await _db.aiConversationExists(conversationId)) return;

        if (_activeConversationId == conversationId) {
          _activeCompactions = List<AiChatCompaction>.unmodifiable(
            await _db.listAiCompactions(conversationId),
          );
        }
        await _refreshConversationsSilently();
        _recomputeContextUsageTokens();
      } catch (_) {
        // 后台压缩失败/取消/关库均静默收敛，绝不影响前台对话稳定性
      } finally {
        if (_activeCompactionToken == token) {
          _isCompacting = false;
          _activeCompactionConvId = null;
          _activeCompactionToken = null;
          _activeCompactionFuture = null;
          _safeNotify();
        }
      }
    }();

    _activeCompactionFuture = future;
  }

  // ============ 统一 Agent 发送与整组 TurnGroup 重试 ============

  Future<AiChatMessage?> sendMessage({
    String? promptOverride,
    List<AiAttachment>? attachmentsOverride,
    AiGateway? gateway,
    SettingsProvider? settings,
    AiContextSnapshot? contextSnapshot,
    bool? includeWorkspaceContext,
    bool consentGranted = false,
    AiWorkflowKind? workflowOverride,
    int? quizCountOverride,
  }) async {
    if (_isStreaming) return null;

    final rawPrompt = (promptOverride ?? _draftPrompt).trim();
    final rawAttachments = List<AiAttachment>.from(
      attachmentsOverride ?? _draftAttachments,
    );
    final usableAttachments = rawAttachments
        .where((a) => a.hasUsableContent)
        .toList();

    // 拦截 `/compact [focusHint]` 斜杠指令：不建空会话、不写入消息账本
    if (_isCompactSlashCommand(rawPrompt) && usableAttachments.isEmpty) {
      if (promptOverride == null) {
        _draftPrompt = '';
        _safeNotify();
      }
      final hint = rawPrompt.length > 8 ? rawPrompt.substring(8).trim() : null;
      await compactNow(
        focusHint: (hint == null || hint.isEmpty) ? null : hint,
        gateway: gateway,
        settings: settings,
        consentGranted: consentGranted,
      );
      return null;
    }

    if (rawPrompt.isEmpty && usableAttachments.isEmpty) {
      _setError('请先输入你的问题或指令，或添加至少一份有效文档或图片');
      return null;
    }

    if (!_hasAiConsent(consentGranted: consentGranted, settings: settings)) {
      _setError('首次发送至外部 AI 服务前，请先阅读并同意数据外发隐私告知（P1-20）');
      return null;
    }

    final resolvedGateway = _resolveGateway(gateway: gateway, settings: settings);
    if (resolvedGateway == null) {
      return null;
    }

    final effectiveWorkflow = workflowOverride ?? _selectedWorkflow;
    final effectiveQuizCount = (quizCountOverride ?? _quizCount).clamp(2, 15);
    final effectiveIncludeContext =
        includeWorkspaceContext ?? settings?.aiShareWorkspaceContext ?? true;
    _lastIncludeWorkspaceContext = effectiveIncludeContext;

    clearError();

    final lock = _beginRunLock();
    bool isStaleOrCancelled() =>
        lock.token.isCancelled ||
        lock.sessionGen != _sessionGeneration ||
        lock.runGen != _runGeneration ||
        _disposed;

    try {
      final now = DateTime.now().toUtc();
      var convId = _activeConversationId;
      var createdNewConv = false;
      if (convId == null || !await _db.aiConversationExists(convId)) {
        if (isStaleOrCancelled()) return null;
        final title = _deriveConversationTitle(rawPrompt, usableAttachments);
        final conv = AiChatConversation(
          id: _uuid.v4(),
          title: title,
          semesterId: contextSnapshot?.semesterId,
          contextWindowLimit: _contextWindowLimit,
          createdAt: now,
          updatedAt: now,
        );
        await _db.upsertAiConversation(conv);
        convId = conv.id;
        _cachedActiveConversation = conv;
        createdNewConv = true;
      }

      if (isStaleOrCancelled()) {
        if (createdNewConv) {
          await _db.deleteAiConversation(convId);
        }
        return null;
      }

      if (_activeConversationId != convId) {
        _activeConversationId = convId;
        _activeMessages = const [];
        _activeCompactions = const [];
      }
      _activeStreamingConversationId = convId;

      final rawUserMsg = AiChatMessage(
        id: _uuid.v4(),
        conversationId: convId,
        role: 'user',
        mode: AiChatMessageMode.chat,
        content: rawPrompt,
        attachments: usableAttachments
            .map(AiChatAttachmentMeta.fromAttachment)
            .toList(),
        workflowKind: effectiveWorkflow,
        estimatedTokens: TokenEstimator.estimateText(rawPrompt),
        createdAt: now,
        updatedAt: now,
      );

      if (usableAttachments.isNotEmpty) {
        _cacheAttachments(rawUserMsg.id, usableAttachments);
      }

      final persistedUserMsg = await _db.upsertAiMessage(rawUserMsg);
      if (isStaleOrCancelled()) {
        if (createdNewConv) {
          await _db.deleteAiConversation(convId);
        } else {
          await _db.deleteAiMessage(persistedUserMsg.id);
        }
        return null;
      }

      if (_activeConversationId == convId) {
        _activeMessages = List<AiChatMessage>.unmodifiable([
          ..._activeMessages,
          persistedUserMsg,
        ]);
      }

      if (promptOverride == null) _draftPrompt = '';
      if (attachmentsOverride == null) _draftAttachments = const [];
      await _refreshConversationsSilently();
      _recomputeContextUsageTokens();
      if (isStaleOrCancelled()) return null;
      _safeNotify();

      return await _executeAgentTurn(
        runGen: lock.runGen,
        sessionGen: lock.sessionGen,
        token: lock.token,
        cancelCompleter: lock.cancelCompleter,
        conversationId: convId,
        userMessage: persistedUserMsg,
        attachments: usableAttachments,
        gateway: resolvedGateway,
        contextSnapshot: contextSnapshot,
        includeWorkspaceContext: effectiveIncludeContext,
        workflowHint: effectiveWorkflow,
        quizCount: effectiveQuizCount,
      );
    } finally {
      _releaseRunLock(runGen: lock.runGen, runCompleter: lock.runCompleter);
    }
  }

  /// 重试 / 重新生成指定用户消息或助手回复（Append-Only 整组 `TurnGroup` 语义）：
  /// - 重试最后一个活跃 `TurnGroup` 时，调用 `archiveTurnTail` 软归档整组非 user 尾部后重跑；
  /// - 重试早期历史 `TurnGroup` 时，在账本尾部追加新 `user` 副本并重跑，确保 `(seq ASC)` 序列与历史完整性永不被破坏。
  Future<AiChatMessage?> retryMessage(
    String messageId, {
    bool retryTextOnly = false,
    AiGateway? gateway,
    SettingsProvider? settings,
    AiContextSnapshot? contextSnapshot,
    bool? includeWorkspaceContext,
    bool consentGranted = false,
  }) async {
    if (_isStreaming) return null;

    final targetIdx = _activeMessages.indexWhere((m) => m.id == messageId);
    if (targetIdx == -1) return null;

    final target = _activeMessages[targetIdx];
    late final AiChatMessage userMsg;

    if (target.isUser) {
      userMsg = target;
    } else {
      AiChatMessage? prevUser;
      for (var i = targetIdx - 1; i >= 0; i--) {
        if (_activeMessages[i].isUser) {
          prevUser = _activeMessages[i];
          break;
        }
      }
      if (prevUser == null) {
        _setError('找不到对应的用户提问，无法重新生成');
        return null;
      }
      userMsg = prevUser;
    }

    var resolvedAttachments = <AiAttachment>[];
    if (userMsg.hasAttachments) {
      final cached = _attachmentCacheByMessageId[userMsg.id];
      if (cached != null && cached.isNotEmpty) {
        resolvedAttachments = cached;
      } else if (!retryTextOnly) {
        _setError(
          '原消息包含的附件内容仅在当前会话内存中缓存，重启后已失效；请重新添加附件，或选择「仅基于文字重试」',
        );
        return null;
      } else if (userMsg.content.trim().isEmpty) {
        _setError('该消息没有纯文字指令内容，无法仅以文字重试，请重新添加附件');
        return null;
      }
    }

    if (!_hasAiConsent(consentGranted: consentGranted, settings: settings)) {
      _setError('首次发送至外部 AI 服务前，请先阅读并同意数据外发隐私告知（P1-20）');
      return null;
    }

    final resolvedGateway = _resolveGateway(gateway: gateway, settings: settings);
    if (resolvedGateway == null) {
      return null;
    }

    clearError();

    final effectiveIncludeContext =
        includeWorkspaceContext ?? settings?.aiShareWorkspaceContext ?? true;
    _lastIncludeWorkspaceContext = effectiveIncludeContext;

    final turns = ContextWindowBuilder.groupIntoTurns(_activeMessages);
    final isLatestTurn =
        turns.isNotEmpty && turns.last.userMessage.id == userMsg.id;

    final lock = _beginRunLock();
    bool isStaleOrCancelled() =>
        lock.token.isCancelled ||
        lock.sessionGen != _sessionGeneration ||
        lock.runGen != _runGeneration ||
        _disposed;

    try {
      final convId = userMsg.conversationId;
      if (!await _db.aiConversationExists(convId)) return null;
      if (isStaleOrCancelled()) return null;

      late final AiChatMessage executionUserMsg;
      if (isLatestTurn) {
        await _db.archiveTurnTail(convId, userSeq: userMsg.seq);
        if (isStaleOrCancelled()) return null;
        if (_activeConversationId == convId) {
          _activeMessages = List<AiChatMessage>.unmodifiable(
            await _db.listAiMessages(convId),
          );
        }
        executionUserMsg = userMsg;
      } else {
        // 重试历史中间轮次：Append-Only 在尾部克隆 user 提问再执行
        final now = DateTime.now().toUtc();
        executionUserMsg = await _db.upsertAiMessage(
          AiChatMessage(
            id: _uuid.v4(),
            conversationId: convId,
            role: 'user',
            mode: userMsg.mode,
            content: userMsg.content,
            attachments: retryTextOnly ? const [] : userMsg.attachments,
            workflowKind: userMsg.workflowKind,
            estimatedTokens: TokenEstimator.estimateText(userMsg.content),
            createdAt: now,
            updatedAt: now,
          ),
        );
        if (isStaleOrCancelled()) return null;
        if (!retryTextOnly && resolvedAttachments.isNotEmpty) {
          _cacheAttachments(executionUserMsg.id, resolvedAttachments);
        }
        if (_activeConversationId == convId) {
          _activeMessages = List<AiChatMessage>.unmodifiable([
            ..._activeMessages,
            executionUserMsg,
          ]);
        }
      }

      if (isStaleOrCancelled()) return null;
      _safeNotify();

      return await _executeAgentTurn(
        runGen: lock.runGen,
        sessionGen: lock.sessionGen,
        token: lock.token,
        cancelCompleter: lock.cancelCompleter,
        conversationId: convId,
        userMessage: executionUserMsg,
        attachments: retryTextOnly ? const [] : resolvedAttachments,
        omitAttachmentCacheForMessageId:
            retryTextOnly ? executionUserMsg.id : null,
        gateway: resolvedGateway,
        contextSnapshot: contextSnapshot,
        includeWorkspaceContext: effectiveIncludeContext,
        workflowHint: userMsg.workflowKind ?? _selectedWorkflow,
        quizCount: _quizCount,
      );
    } finally {
      _releaseRunLock(runGen: lock.runGen, runCompleter: lock.runCompleter);
    }
  }

  ({
    int runGen,
    int sessionGen,
    AiCancelToken token,
    Completer<void> cancelCompleter,
    Completer<void> runCompleter,
  })
  _beginRunLock() {
    final runGen = ++_runGeneration;
    final sessionGen = _sessionGeneration;
    final token = AiCancelToken();
    final cancelCompleter = Completer<void>();
    token.addCancelListener(() {
      if (!cancelCompleter.isCompleted) {
        cancelCompleter.complete();
      }
    });
    final runCompleter = Completer<void>();

    _activeCancelToken = token;
    _activeRunCompleter = runCompleter;
    _activeStreamingConversationId = _activeConversationId;
    _isStreaming = true;
    _streamingText = '';
    _streamingReasoning = '';
    _stageStatus = '正在思考…';
    _activeToolCalls = const [];
    _safeNotify();

    return (
      runGen: runGen,
      sessionGen: sessionGen,
      token: token,
      cancelCompleter: cancelCompleter,
      runCompleter: runCompleter,
    );
  }

  void _releaseRunLock({
    required int runGen,
    required Completer<void> runCompleter,
  }) {
    if (runGen == _runGeneration) {
      _isStreaming = false;
      _streamingText = '';
      _streamingReasoning = '';
      _stageStatus = _isCompacting ? '正在压缩上下文摘要…' : '';
      _activeToolCalls = const [];
      _activeStreamingConversationId = null;
      _activeCancelToken = null;
      _activeRunCompleter = null;
      _safeNotify();
    }
    if (!runCompleter.isCompleted) {
      runCompleter.complete();
    }
  }

  Future<AiChatMessage?> _executeAgentTurn({
    required int runGen,
    required int sessionGen,
    required AiCancelToken token,
    required Completer<void> cancelCompleter,
    required String conversationId,
    required AiChatMessage userMessage,
    required List<AiAttachment> attachments,
    String? omitAttachmentCacheForMessageId,
    required AiGateway gateway,
    required AiContextSnapshot? contextSnapshot,
    required bool includeWorkspaceContext,
    required AiWorkflowKind? workflowHint,
    required int quizCount,
  }) async {
    bool isStaleOrCancelled() =>
        token.isCancelled ||
        sessionGen != _sessionGeneration ||
        runGen != _runGeneration ||
        _disposed;

    if (isStaleOrCancelled()) return null;

    _activeStreamingConversationId = conversationId;

    Future<T> raceWithCancel<T>(Future<T> work) {
      final guarded = work.then<T>(
        (v) => v,
        onError: (Object err, StackTrace st) {
          if (token.isCancelled) {
            throw const AiCancelledException();
          }
          Error.throwWithStackTrace(err, st);
        },
      );
      return Future.any<T>([
        guarded,
        cancelCompleter.future.then<T>((_) => throw const AiCancelledException()),
      ]);
    }

    try {
      final latestCompaction =
          _activeCompactions.isNotEmpty ? _activeCompactions.last : null;
      final cachedMap = <String, List<AiAttachment>>{
        for (final entry in _attachmentCacheByMessageId.entries)
          if (entry.key != omitAttachmentCacheForMessageId)
            entry.key: entry.value,
      };

      final runResult = await AiAgentRunner.runTurn(
        db: _db,
        conversationId: conversationId,
        userMessage: userMessage,
        gateway: gateway,
        includeWorkspaceContext: includeWorkspaceContext,
        conversation: activeConversation,
        latestCompaction: latestCompaction,
        contextSnapshot: contextSnapshot,
        attachments: attachments,
        cachedAttachmentsByMessageId: cachedMap,
        workflowHint: workflowHint,
        quizCount: quizCount,
        cancelToken: token,
        isStaleOrCancelled: isStaleOrCancelled,
        raceWithCancel: raceWithCancel,
        onStageChanged: (stage) {
          if (isStaleOrCancelled()) return;
          _stageStatus = stage;
          _safeNotify();
        },
        onToolCallsChanged: (items) {
          if (isStaleOrCancelled()) return;
          _activeToolCalls = List<AiToolProgressItem>.unmodifiable(items);
          _safeNotify();
        },
        onDelta: (chunk) {
          if (isStaleOrCancelled()) return;
          _streamingText += chunk;
          _safeNotify();
        },
        onReasoningDelta: (chunk) {
          if (isStaleOrCancelled()) return;
          _streamingReasoning += chunk;
          _safeNotify();
        },
        onClearStreaming: () {
          if (isStaleOrCancelled()) return;
          _streamingText = '';
          _safeNotify();
        },
        onLedgerMessagesChanged: (updatedLedger) {
          if (isStaleOrCancelled()) return;
          if (_activeConversationId == conversationId) {
            _activeMessages = List<AiChatMessage>.unmodifiable(updatedLedger);
            _safeNotify();
          }
        },
      );

      if (runResult == null || isStaleOrCancelled()) {
        await _cleanupIncompleteToolTail(
          conversationId: conversationId,
          userSeq: userMessage.seq,
        );
        return null;
      }

      await _refreshConversationsSilently();
      if (_activeConversationId == conversationId) {
        _activeMessages = List<AiChatMessage>.unmodifiable(
          await _db.listAiMessages(conversationId),
        );
        _activeCompactions = List<AiChatCompaction>.unmodifiable(
          await _db.listAiCompactions(conversationId),
        );
      }
      final latestUsage = _recomputeContextUsageTokens();
      _safeNotify();

      // 评估双水位迟滞自动压缩策略（复用刚刚计算好的 ContextUsageSnapshot，避免重复扫描账本）
      _evaluateAndTriggerAutoCompaction(
        conversationId: conversationId,
        includeWorkspaceContext: includeWorkspaceContext,
        gateway: gateway,
        precomputedUsage: latestUsage,
      );

      return runResult.finalMessage;
    } on AiCancelledException {
      await _cleanupIncompleteToolTail(
        conversationId: conversationId,
        userSeq: userMessage.seq,
      );
      return null;
    } on AiGatewayException catch (e) {
      if (isStaleOrCancelled()) return null;
      await _persistErrorMessageIfExists(
        conversationId: conversationId,
        runGen: runGen,
        sessionGen: sessionGen,
        message: UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: e.message,
        ),
        statusCode: e.statusCode,
        technicalDetail: e.technicalDetail,
      );
      return null;
    } catch (e) {
      if (isStaleOrCancelled()) return null;
      await _persistErrorMessageIfExists(
        conversationId: conversationId,
        runGen: runGen,
        sessionGen: sessionGen,
        message: UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: '生成失败，请稍后重试',
        ),
        technicalDetail: e.toString(),
      );
      return null;
    }
  }

  void _evaluateAndTriggerAutoCompaction({
    required String conversationId,
    required bool includeWorkspaceContext,
    required AiGateway gateway,
    ContextUsageSnapshot? precomputedUsage,
  }) {
    if (_disposed || _isCompacting) return;
    final conv = activeConversation;
    final latestCompaction =
        _activeCompactions.isNotEmpty ? _activeCompactions.last : null;
    final cutoffSeq =
        latestCompaction?.compactedThroughSeq ?? conv?.latestCompactionSeq ?? 0;
    final tools = AgentToolRegistry.definitionsFor(
      includeWorkspaceContext: includeWorkspaceContext,
    );
    final usage =
        precomputedUsage ??
        ContextWindowBuilder.estimateUsage(
          systemPrompt: AiAgentRunner.fixedSystemPrompt,
          messages: _activeMessages,
          conversation: conv,
          latestCompaction: latestCompaction,
          tools: tools,
          contextWindowLimitOverride: _contextWindowLimit,
        );
    final activeAfterCompact = [
      for (final m in _activeMessages)
        if (!m.isArchived && (cutoffSeq == 0 ? m.seq >= 0 : m.seq > cutoffSeq))
          m,
    ];
    final turns = ContextWindowBuilder.groupIntoTurns(activeAfterCompact);
    final baseTokens = TokenEstimator.basePromptTokens(
      ContextWindowBuilder.buildEffectiveSystemPrompt(
        AiAgentRunner.fixedSystemPrompt,
        latestCompaction,
      ),
      tools,
    );

    final attachmentTextById = <String, String>{};
    final imagesById = <String, List<AiImagePayload>>{};
    for (final entry in _attachmentCacheByMessageId.entries) {
      final txt = AiAgentRunner.formatAttachmentsPromptText(entry.value);
      if (txt.isNotEmpty) attachmentTextById[entry.key] = txt;
      final imgs = AiAgentRunner.collectAttachmentImages(entry.value);
      if (imgs.isNotEmpty) imagesById[entry.key] = imgs;
    }

    final plan = _compactionPolicy.planAutoCompaction(
      activeTurns: turns,
      usage: usage,
      baseSystemAndToolsTokens: baseTokens,
      attachmentTextByMessageId: attachmentTextById,
      imagesByMessageId: imagesById,
    );
    if (plan.shouldCompact) {
      _launchBackgroundCompaction(
        conversationId: conversationId,
        plan: plan,
        previousCompaction: latestCompaction,
        gateway: gateway,
      );
    }
  }

  Future<void> _persistErrorMessageIfExists({
    required String conversationId,
    required int runGen,
    required int sessionGen,
    required String message,
    int? statusCode,
    String? technicalDetail,
  }) async {
    if (runGen != _runGeneration || sessionGen != _sessionGeneration) return;
    _errorMessage = message;
    _errorStatusCode = statusCode;
    _errorDetail = technicalDetail;
    if (!await _db.aiConversationExists(conversationId)) return;
    if (runGen != _runGeneration || sessionGen != _sessionGeneration) return;

    final now = DateTime.now().toUtc();
    final errMsg = AiChatMessage(
      id: _uuid.v4(),
      conversationId: conversationId,
      role: 'assistant',
      mode: AiChatMessageMode.chat,
      content: '',
      errorMessage: message,
      errorDetail: technicalDetail,
      createdAt: now,
      updatedAt: now,
    );
    final persisted = await _db.upsertAiMessage(errMsg);
    if (_activeConversationId == conversationId &&
        runGen == _runGeneration &&
        sessionGen == _sessionGeneration) {
      _activeMessages = List<AiChatMessage>.unmodifiable([
        ..._activeMessages,
        persisted,
      ]);
    }
    await _refreshConversationsSilently();
  }

  // ============ 内部辅助方法 ============

  static bool _isCompactSlashCommand(String prompt) {
    return prompt == '/compact' || prompt.startsWith('/compact ');
  }

  ContextUsageSnapshot? _recomputeContextUsageTokens() {
    if (_activeConversationId == null) {
      _contextUsageTokens = 0;
      return null;
    }
    final latestCompaction =
        _activeCompactions.isNotEmpty ? _activeCompactions.last : null;
    final tools = AgentToolRegistry.definitionsFor(
      includeWorkspaceContext: _lastIncludeWorkspaceContext,
    );
    final usage = ContextWindowBuilder.estimateUsage(
      systemPrompt: AiAgentRunner.fixedSystemPrompt,
      messages: _activeMessages,
      conversation: activeConversation,
      latestCompaction: latestCompaction,
      tools: tools,
      contextWindowLimitOverride: _contextWindowLimit,
    );
    _contextUsageTokens = usage.currentTokens;
    return usage;
  }

  bool _hasAiConsent({
    required bool consentGranted,
    required SettingsProvider? settings,
  }) {
    if (consentGranted) return true;
    if (settings != null) {
      return settings.hasAiDataConsentFor(settings.aiRouteMode);
    }
    return false;
  }

  AiGateway? _resolveGateway({
    required AiGateway? gateway,
    required SettingsProvider? settings,
  }) {
    if (gateway != null) return gateway;
    if (_gatewayOverride != null) return _gatewayOverride;
    if (settings != null) {
      final config = settings.buildAiGatewayConfig();
      if (!config.isReady) {
        reportConfigurationRequired(config);
        return null;
      }
      return UnifiedAiGateway(config: config);
    }
    _setError('未配置 AI 网关，请先完成 AI 服务配置', statusCode: 401);
    return null;
  }

  /// 取消或中断工具循环后归档未完成的半截 tool_call / tool_result 尾部，
  /// 避免后续轮次发送孤立 `tool_call` 导致上游 API 返回 400。
  Future<void> _cleanupIncompleteToolTail({
    required String conversationId,
    required int userSeq,
  }) async {
    if (userSeq <= 0 || _disposed) return;
    try {
      if (!await _db.aiConversationExists(conversationId)) return;
      final archived = await _db.archiveTurnTail(
        conversationId,
        userSeq: userSeq,
      );
      if (archived > 0 && !_disposed && _activeConversationId == conversationId) {
        _activeMessages = List<AiChatMessage>.unmodifiable(
          await _db.listAiMessages(conversationId),
        );
        _recomputeContextUsageTokens();
        _safeNotify();
      }
    } catch (_) {}
  }

  AiGateway? _resolveOptionalGatewayForCompaction({
    required AiGateway? gateway,
    required SettingsProvider? settings,
    bool consentGranted = false,
  }) {
    // 严格遵守 P1-20 与 AI-03 fail-closed：未经明确隐私外发授权（含 settings == null 且未授权），
    // 绝不向外部 AI 发送压缩摘要请求，安全降级为本地确定性摘要。
    if (!_hasAiConsent(consentGranted: consentGranted, settings: settings)) {
      return null;
    }
    if (gateway != null) return gateway;
    if (_gatewayOverride != null) return _gatewayOverride;
    if (settings != null) {
      final config = settings.buildAiGatewayConfig();
      if (config.isReady) {
        return UnifiedAiGateway(config: config);
      }
    }
    return null;
  }

  void _setError(String message, {int? statusCode, String? detail}) {
    _errorMessage = message;
    _errorStatusCode = statusCode;
    _errorDetail = detail;
    _safeNotify();
  }

  void _cacheAttachments(String messageId, List<AiAttachment> attachments) {
    _attachmentCacheByMessageId.remove(messageId);
    _attachmentCacheByMessageId[messageId] = List<AiAttachment>.unmodifiable(
      attachments,
    );
    while (_attachmentCacheByMessageId.length > maxAttachmentCacheEntries) {
      _attachmentCacheByMessageId.remove(_attachmentCacheByMessageId.keys.first);
    }
  }

  Future<void> _refreshConversationsSilently() async {
    try {
      final list = _searchQuery.trim().isEmpty
          ? await _db.listAiConversations()
          : await _db.searchAiConversations(_searchQuery);
      if (!_disposed) {
        _conversations = List<AiChatConversation>.unmodifiable(list);
        _syncCachedActiveConversation(_conversations);
        _initialized = true;
      }
    } catch (_) {}
  }

  String _deriveConversationTitle(
    String prompt,
    List<AiAttachment> attachments,
  ) {
    final singleLine = prompt.replaceAll(_whitespaceRx, ' ').trim();
    if (singleLine.isNotEmpty) {
      return singleLine.length > 26
          ? '${singleLine.substring(0, 26)}…'
          : singleLine;
    }
    if (attachments.isNotEmpty) {
      final name = attachments.first.name.trim();
      if (name.isNotEmpty) {
        return name.length > 26 ? '${name.substring(0, 26)}…' : name;
      }
    }
    return '新对话';
  }
}
