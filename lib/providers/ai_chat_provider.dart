import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../models/ai/ai_action_plan.dart';
import '../models/ai/ai_chat_models.dart';
import '../models/time_slot.dart';
import '../models/workspace/task_event.dart';
import '../services/ai_gateway_service.dart';
import '../services/ai_orchestrator_service.dart';
import '../services/database_service.dart';
import '../services/document_extract_service.dart';
import '../services/server_contracts.dart';
import '../utils/constants.dart';
import 'settings_provider.dart';

/// 全局 AI 助手多轮对话与跨模块规划状态管理（Provider）。
///
/// - `lazyInit == true` 时保持惰性空载，避免未装配完整环境的 Widget 测试在首帧触盘 SQLite；
/// - 内存中按用户 `messageId` 有界缓存 `List<AiAttachment>`，支持当前会话内安全重试/切换模式；
/// - 内置流式并发互斥、取消收敛（`cancelActive`）与写库前会话存在性二次校验。
class AiChatProvider extends ChangeNotifier {
  AiChatProvider({
    DatabaseService? db,
    AiGateway? gatewayOverride,
    this.lazyInit = false,
  }) : _db = db ?? DatabaseService(),
       _gatewayOverride = gatewayOverride;

  static const int maxHistoryTurns = 12;
  static const int maxAttachmentCacheEntries = 50;
  static const int _chatAttachmentTextBudget = 17500;
  static const _uuid = Uuid();

  final DatabaseService _db;
  final AiGateway? _gatewayOverride;
  final bool lazyInit;

  bool _initialized = false;
  bool _disposed = false;
  bool _loadingConversations = false;
  bool _loadingMessages = false;
  int _selectGeneration = 0;
  int _sessionGeneration = 0;

  List<AiChatConversation> _conversations = const [];
  String _searchQuery = '';
  String? _activeConversationId;
  List<AiChatMessage> _activeMessages = const [];

  // 草稿输入状态
  String _draftPrompt = '';
  final List<AiAttachment> _draftAttachments = [];
  bool _planMode = false;
  AiWorkflowKind? _selectedWorkflow;
  bool _generateQuizzes = true;
  int _quizCount = 6;

  // 活跃流式执行状态
  bool _isStreaming = false;
  String _streamingText = '';
  String _streamingReasoning = '';
  String _stageStatus = '';
  String? _activeStreamingConversationId;
  AiCancelToken? _activeCancelToken;
  Completer<void>? _activeRunCompleter;
  int _runGeneration = 0;

  // 最近一次阻塞性错误提示
  String? _errorMessage;
  int? _errorStatusCode;
  String? _errorDetail;

  // 当前会话内有界附件缓存（user messageId -> 完整 AiAttachment 列表）
  final LinkedHashMap<String, List<AiAttachment>> _attachmentCacheByMessageId =
      LinkedHashMap<String, List<AiAttachment>>();

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _activeCancelToken?.cancel();
    _attachmentCacheByMessageId.clear();
    super.dispose();
  }

  // ============ 只读状态 Getters ============

  bool get initialized => _initialized;
  bool get loadingConversations => _loadingConversations;
  bool get loadingMessages => _loadingMessages;

  List<AiChatConversation> get conversations =>
      List<AiChatConversation>.unmodifiable(_conversations);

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
    return null;
  }

  List<AiChatMessage> get activeMessages =>
      List<AiChatMessage>.unmodifiable(_activeMessages);

  String get draftPrompt => _draftPrompt;
  List<AiAttachment> get draftAttachments =>
      List<AiAttachment>.unmodifiable(_draftAttachments);
  bool get planMode => _planMode;
  AiWorkflowKind? get selectedWorkflow => _selectedWorkflow;
  bool get generateQuizzes => _generateQuizzes;
  int get quizCount => _quizCount;

  bool get isStreaming => _isStreaming;
  String get streamingText => _streamingText;
  String get streamingReasoning => _streamingReasoning;
  String get stageStatus => _stageStatus;
  String? get activeStreamingConversationId => _activeStreamingConversationId;

  String? get errorMessage => _errorMessage;
  int? get errorStatusCode => _errorStatusCode;
  String? get errorDetail => _errorDetail;

  bool hasCachedAttachments(String messageId) =>
      _attachmentCacheByMessageId.containsKey(messageId);

  // ============ 初始化与会话列表管理 ============

  Future<void> init() async {
    if (_initialized || lazyInit) return;
    await loadConversations();
    _initialized = true;
  }

  Future<void> loadConversations() async {
    _loadingConversations = true;
    _safeNotify();
    try {
      final list = _searchQuery.trim().isEmpty
          ? await _db.listAiConversations()
          : await _db.searchAiConversations(_searchQuery);
      _conversations = list;
      _initialized = true;
    } finally {
      _loadingConversations = false;
      _safeNotify();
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
    var changed = false;
    for (final item in items) {
      if (existingIds.add(item.id)) {
        _draftAttachments.add(item);
        changed = true;
      }
    }
    if (changed) _safeNotify();
  }

  void removeDraftAttachment(String attachmentId) {
    final before = _draftAttachments.length;
    _draftAttachments.removeWhere((a) => a.id == attachmentId);
    if (_draftAttachments.length != before) {
      _safeNotify();
    }
  }

  void clearDraftAttachments() {
    if (_draftAttachments.isEmpty) return;
    _draftAttachments.clear();
    _safeNotify();
  }

  void setPlanMode(bool value) {
    if (_planMode == value) return;
    _planMode = value;
    _safeNotify();
  }

  void setSelectedWorkflow(AiWorkflowKind? workflow) {
    if (_selectedWorkflow == workflow) return;
    _selectedWorkflow = workflow;
    _safeNotify();
  }

  void setGenerateQuizzes(bool value) {
    if (_generateQuizzes == value) return;
    _generateQuizzes = value;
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
    _draftAttachments.clear();
    _safeNotify();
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

  Future<void> startNewConversation() async {
    _sessionGeneration++;
    _selectGeneration++;
    await cancelActive();
    _activeConversationId = null;
    _activeMessages = const [];
    _streamingText = '';
    _streamingReasoning = '';
    _stageStatus = '';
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
    _loadingMessages = true;
    _streamingText = '';
    _streamingReasoning = '';
    _stageStatus = '';
    _errorMessage = null;
    _errorStatusCode = null;
    _errorDetail = null;
    _safeNotify();

    try {
      final messages = await _db.listAiMessages(conversationId);
      if (gen != _selectGeneration || _disposed) return;
      _activeMessages = messages;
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
    await loadConversations();
  }

  Future<void> setConversationPinned(
    String conversationId,
    bool isPinned,
  ) async {
    await _db.setAiConversationPinned(conversationId, isPinned);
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
    if (_activeConversationId == conversationId) {
      for (final msg in _activeMessages) {
        _attachmentCacheByMessageId.remove(msg.id);
      }
      _activeConversationId = null;
      _activeMessages = const [];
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
    final updated = current.copyWith(
      plan: plan,
      updatedAt: DateTime.now().toUtc(),
    );
    await _db.upsertAiMessage(updated, updateConversationMeta: false);
    if (_activeConversationId == current.conversationId) {
      final next = List<AiChatMessage>.from(_activeMessages);
      final liveIdx = next.indexWhere((m) => m.id == messageId);
      if (liveIdx != -1) {
        next[liveIdx] = updated;
        _activeMessages = next;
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
    final updated = current.copyWith(
      commitStatus: status,
      plan: updatedPlan ?? current.plan,
      updatedAt: DateTime.now().toUtc(),
    );
    await _db.upsertAiMessage(updated, updateConversationMeta: false);
    if (_activeConversationId == current.conversationId) {
      final next = List<AiChatMessage>.from(_activeMessages);
      final liveIdx = next.indexWhere((m) => m.id == messageId);
      if (liveIdx != -1) {
        next[liveIdx] = updated;
        _activeMessages = next;
        _safeNotify();
      }
    }
  }

  // ============ 发送与重试（Chat / Plan 双模式 + P1-20 护栏） ============

  Future<AiChatMessage?> sendMessage({
    String? promptOverride,
    List<AiAttachment>? attachmentsOverride,
    AiGateway? gateway,
    SettingsProvider? settings,
    AiContextSnapshot? contextSnapshot,
    bool? includeWorkspaceContext,
    bool consentGranted = false,
    bool? planModeOverride,
    AiWorkflowKind? workflowOverride,
    bool? generateQuizzesOverride,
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

    final usePlanMode = planModeOverride ?? _planMode;
    final effectiveWorkflow = workflowOverride ?? _selectedWorkflow;
    final effectiveGenerateQuizzes =
        generateQuizzesOverride ?? _generateQuizzes;
    final effectiveQuizCount = (quizCountOverride ?? _quizCount).clamp(2, 15);
    final effectiveIncludeContext =
        includeWorkspaceContext ?? settings?.aiShareWorkspaceContext ?? true;

    clearError();

    // 在首个 await 前同步锁定流式状态与会话代次，彻底消除并发 send 与会话切换竞态。
    final lock = _beginRunLock(planMode: usePlanMode);
    bool isStaleOrCancelled() =>
        lock.token.isCancelled ||
        lock.sessionGen != _sessionGeneration ||
        lock.runGen != _runGeneration ||
        _disposed;

    try {
      // 确保会话已创建并持久化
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
          createdAt: now,
          updatedAt: now,
        );
        await _db.upsertAiConversation(conv);
        convId = conv.id;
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
      }
      _activeStreamingConversationId = convId;

      final historyBeforeSend = List<AiChatMessage>.from(_activeMessages);
      final userMsg = AiChatMessage(
        id: _uuid.v4(),
        conversationId: convId,
        role: 'user',
        mode: usePlanMode ? AiChatMessageMode.plan : AiChatMessageMode.chat,
        content: rawPrompt,
        attachments: usableAttachments
            .map(AiChatAttachmentMeta.fromAttachment)
            .toList(),
        workflowKind: usePlanMode ? effectiveWorkflow : null,
        createdAt: now,
        updatedAt: now,
      );

      if (usableAttachments.isNotEmpty) {
        _cacheAttachments(userMsg.id, usableAttachments);
      }

      await _db.upsertAiMessage(userMsg);
      if (isStaleOrCancelled()) {
        if (createdNewConv) {
          await _db.deleteAiConversation(convId);
        } else {
          await _db.deleteAiMessage(userMsg.id);
        }
        return null;
      }

      if (_activeConversationId == convId) {
        _activeMessages = [..._activeMessages, userMsg];
      }

      if (promptOverride == null) _draftPrompt = '';
      if (attachmentsOverride == null) _draftAttachments.clear();
      await _refreshConversationsSilently();
      if (isStaleOrCancelled()) return null;
      _safeNotify();

      return await _executeAssistantTurn(
        runGen: lock.runGen,
        sessionGen: lock.sessionGen,
        token: lock.token,
        cancelCompleter: lock.cancelCompleter,
        conversationId: convId,
        userMessage: userMsg,
        attachments: usableAttachments,
        historyBeforeUser: historyBeforeSend,
        gateway: resolvedGateway,
        contextSnapshot: contextSnapshot,
        includeWorkspaceContext: effectiveIncludeContext,
        planMode: usePlanMode,
        workflowHint: effectiveWorkflow,
        generateQuizzes: effectiveGenerateQuizzes,
        quizCount: effectiveQuizCount,
      );
    } finally {
      _releaseRunLock(runGen: lock.runGen, runCompleter: lock.runCompleter);
    }
  }

  /// 重试 / 重新生成指定用户消息或助手回复。
  ///
  /// - 若目标用户消息在 DB 中记录了附件但内存缓存已失效（如重启后），当 [retryTextOnly] 为 `false` 时，
  ///   直接给出清晰的非崩溃错误提示，引导用户重新附加文件或以纯文字模式重试；
  /// - [forceChatMode] 为 `true` 时，强制改用普通对话模式重试（即使原消息是规划模式）。
  Future<AiChatMessage?> retryMessage(
    String messageId, {
    bool forceChatMode = false,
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
    AiChatMessage? assistantToReplace;

    if (target.isUser) {
      userMsg = target;
      if (targetIdx + 1 < _activeMessages.length &&
          _activeMessages[targetIdx + 1].isAssistant) {
        assistantToReplace = _activeMessages[targetIdx + 1];
      }
    } else {
      assistantToReplace = target;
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

    // 校验附件缓存（先于删消息与外部请求，避免失败时丢失既有状态）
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

    final usePlanMode = forceChatMode
        ? false
        : (userMsg.mode == AiChatMessageMode.plan);
    final effectiveIncludeContext =
        includeWorkspaceContext ?? settings?.aiShareWorkspaceContext ?? true;

    final lock = _beginRunLock(planMode: usePlanMode);
    bool isStaleOrCancelled() =>
        lock.token.isCancelled ||
        lock.sessionGen != _sessionGeneration ||
        lock.runGen != _runGeneration ||
        _disposed;

    try {
      final convId = userMsg.conversationId;
      if (!await _db.aiConversationExists(convId)) return null;
      if (isStaleOrCancelled()) return null;

      if (assistantToReplace != null) {
        await _db.deleteAiMessage(assistantToReplace.id);
        if (isStaleOrCancelled()) return null;
        if (_activeConversationId == convId) {
          _activeMessages = _activeMessages
              .where((m) => m.id != assistantToReplace!.id)
              .toList();
        }
      }

      final userIdxInActive = _activeMessages.indexWhere((m) => m.id == userMsg.id);
      final historyBeforeUser = userIdxInActive > 0
          ? _activeMessages.sublist(0, userIdxInActive)
          : <AiChatMessage>[];

      return await _executeAssistantTurn(
        runGen: lock.runGen,
        sessionGen: lock.sessionGen,
        token: lock.token,
        cancelCompleter: lock.cancelCompleter,
        conversationId: convId,
        userMessage: userMsg,
        attachments: resolvedAttachments,
        historyBeforeUser: historyBeforeUser,
        gateway: resolvedGateway,
        contextSnapshot: contextSnapshot,
        includeWorkspaceContext: effectiveIncludeContext,
        planMode: usePlanMode,
        workflowHint: userMsg.workflowKind ?? _selectedWorkflow,
        generateQuizzes: _generateQuizzes,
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
  _beginRunLock({required bool planMode}) {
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
    _stageStatus = planMode ? '正在分析与生成规划…' : '正在思考…';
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
      _stageStatus = '';
      _activeStreamingConversationId = null;
      _activeCancelToken = null;
      _activeRunCompleter = null;
      _safeNotify();
    }
    if (!runCompleter.isCompleted) {
      runCompleter.complete();
    }
  }

  Future<AiChatMessage?> _executeAssistantTurn({
    required int runGen,
    required int sessionGen,
    required AiCancelToken token,
    required Completer<void> cancelCompleter,
    required String conversationId,
    required AiChatMessage userMessage,
    required List<AiAttachment> attachments,
    required List<AiChatMessage> historyBeforeUser,
    required AiGateway gateway,
    required AiContextSnapshot? contextSnapshot,
    required bool includeWorkspaceContext,
    required bool planMode,
    required AiWorkflowKind? workflowHint,
    required bool generateQuizzes,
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
      late final AiChatMessage assistantMsg;
      if (planMode) {
        final effectiveContext =
            contextSnapshot ??
            AiContextSnapshot(
              semesterId: defaultSetId,
              semesterName: '我的课表',
              semesterStart: defaultSemesterStart,
              timeSlots: defaultTimeSlots,
              subjects: const [],
              courses: const [],
              pendingTasks: const [],
              now: DateTime.now(),
            );
        final orchestrator = AiOrchestratorService(gateway: gateway, db: _db);
        final plan = await raceWithCancel(
          orchestrator.analyzeAndPlan(
            request: AiOrchestrationRequest(
              prompt: userMessage.content,
              attachments: attachments,
              workflowHint: workflowHint,
              generateQuizzes: generateQuizzes,
              quizCount: quizCount,
              includeWorkspaceContext: includeWorkspaceContext,
            ),
            context: effectiveContext,
            cancelToken: token,
            onStageChanged: (stage) {
              if (isStaleOrCancelled()) return;
              _stageStatus = stage;
              _safeNotify();
            },
            onStreamDelta: (chunk) {
              if (isStaleOrCancelled()) return;
              _streamingText += chunk;
              _safeNotify();
            },
          ),
        );

        if (isStaleOrCancelled() ||
            !await _db.aiConversationExists(conversationId)) {
          return null;
        }

        final now = DateTime.now().toUtc();
        final replyMarkdown = _composePlanAssistantMarkdown(plan);
        // 若本次分析为纯查询/问答且无任何待写入项，则直接以纯 Markdown 对话呈现，绝不展示“0 项确认写入”空卡片
        if (plan.isEmpty) {
          assistantMsg = AiChatMessage(
            id: _uuid.v4(),
            conversationId: conversationId,
            role: 'assistant',
            mode: AiChatMessageMode.chat,
            content: replyMarkdown,
            reasoningContent: _streamingReasoning,
            plan: null,
            commitStatus: AiChatCommitStatus.none,
            createdAt: now,
            updatedAt: now,
          );
        } else {
          assistantMsg = AiChatMessage(
            id: _uuid.v4(),
            conversationId: conversationId,
            role: 'assistant',
            mode: AiChatMessageMode.plan,
            content: replyMarkdown,
            reasoningContent: _streamingReasoning,
            plan: plan,
            commitStatus: AiChatCommitStatus.pending,
            workflowKind: plan.workflowKind,
            createdAt: now,
            updatedAt: now,
          );
        }
      } else {
        final historyTurns = _buildChatHistoryTurns(historyBeforeUser);
        final systemPrompt = _buildChatSystemPrompt(
          contextSnapshot: contextSnapshot,
          includeWorkspaceContext: includeWorkspaceContext,
        );
        final composedPrompt = _buildChatUserPrompt(
          prompt: userMessage.content,
          attachments: attachments,
        );
        final images = _collectImages(attachments);

        final completion = await raceWithCancel(
          _invokeChatGateway(
            gateway: gateway,
            systemPrompt: systemPrompt,
            userPrompt: composedPrompt,
            history: historyTurns,
            images: images,
            cancelToken: token,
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
          ),
        );

        if (isStaleOrCancelled() ||
            !await _db.aiConversationExists(conversationId)) {
          return null;
        }

        final now = DateTime.now().toUtc();
        assistantMsg = AiChatMessage(
          id: _uuid.v4(),
          conversationId: conversationId,
          role: 'assistant',
          mode: AiChatMessageMode.chat,
          content: completion.content,
          reasoningContent: completion.reasoningContent.isNotEmpty
              ? completion.reasoningContent
              : _streamingReasoning,
          commitStatus: AiChatCommitStatus.none,
          createdAt: now,
          updatedAt: now,
        );
      }

      if (isStaleOrCancelled() ||
          !await _db.aiConversationExists(conversationId)) {
        return null;
      }

      await _db.upsertAiMessage(assistantMsg);
      if (isStaleOrCancelled()) return null;
      if (_activeConversationId == conversationId) {
        _activeMessages = [..._activeMessages, assistantMsg];
      }
      await _refreshConversationsSilently();
      return assistantMsg;
    } on AiCancelledException {
      return null;
    } on AiGatewayException catch (e) {
      if (isStaleOrCancelled()) return null;
      await _persistErrorMessageIfExists(
        conversationId: conversationId,
        runGen: runGen,
        sessionGen: sessionGen,
        planMode: planMode,
        message: e.message,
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
        planMode: planMode,
        message: '生成失败：$e',
        technicalDetail: e.toString(),
      );
      return null;
    }
  }

  Future<void> _persistErrorMessageIfExists({
    required String conversationId,
    required int runGen,
    required int sessionGen,
    required bool planMode,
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
      mode: planMode ? AiChatMessageMode.plan : AiChatMessageMode.chat,
      content: '',
      errorMessage: message,
      errorDetail: technicalDetail,
      createdAt: now,
      updatedAt: now,
    );
    await _db.upsertAiMessage(errMsg);
    if (_activeConversationId == conversationId &&
        runGen == _runGeneration &&
        sessionGen == _sessionGeneration) {
      _activeMessages = [..._activeMessages, errMsg];
    }
    await _refreshConversationsSilently();
  }

  Future<AiCompletionResult> _invokeChatGateway({
    required AiGateway gateway,
    required String systemPrompt,
    required String userPrompt,
    required List<AiChatTurn> history,
    required List<AiImagePayload> images,
    required AiCancelToken cancelToken,
    required ValueChanged<String> onDelta,
    required ValueChanged<String> onReasoningDelta,
  }) async {
    if (gateway is RichAiGateway) {
      return gateway.completeRich(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        history: history,
        images: images,
        responseFormat: AiResponseFormat.text,
        temperature: 0.4,
        cancelToken: cancelToken,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
      );
    }

    final text = await gateway.complete(
      systemPrompt: systemPrompt,
      userPrompt: _flattenLegacyPromptWithHistory(history, userPrompt),
      imageBytes: images.isNotEmpty ? images.first.bytes : null,
      imageMimeType: images.isNotEmpty ? images.first.mimeType : null,
      extraImages: images.length > 1 ? images.sublist(1) : null,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return AiCompletionResult(content: text);
  }

  // ============ 内部辅助方法 ============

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
        _setError(
          config.routeMode == AiRouteMode.serverManaged
              ? '当前为「官方托管免费配额」模式，请先登录账号，或在「AI 与云同步设置」切至自备 API Key'
              : '请先在「设置 → AI 与云同步」填写 API 地址、API Key 与模型名称',
          statusCode: 401,
        );
        return null;
      }
      return UnifiedAiGateway(config: config);
    }
    _setError('未配置 AI 网关，请先完成 AI 服务配置', statusCode: 401);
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
        _conversations = list;
        _initialized = true;
      }
    } catch (_) {}
  }

  List<AiChatTurn> _buildChatHistoryTurns(List<AiChatMessage> messages) {
    final valid = <AiChatTurn>[];
    for (final msg in messages) {
      if (msg.hasError) continue;
      if (msg.role != 'user' && msg.role != 'assistant') continue;
      var text = msg.content.trim();
      if (text.isEmpty && msg.plan != null && msg.plan!.summary.trim().isNotEmpty) {
        text = '[跨模块规划摘要] ${msg.plan!.summary.trim()}';
      }
      if (text.isEmpty && msg.attachments.isNotEmpty) {
        text = '[附件] ${msg.attachments.map((a) => a.name).join('、')}';
      }
      if (text.isEmpty) continue;
      valid.add(AiChatTurn(role: msg.role, content: text));
    }
    if (valid.length <= maxHistoryTurns) return valid;
    return valid.sublist(valid.length - maxHistoryTurns);
  }

  String _buildChatSystemPrompt({
    required AiContextSnapshot? contextSnapshot,
    required bool includeWorkspaceContext,
  }) {
    final buf = StringBuffer()
      ..writeln('你是「简课表」的智能学习助手，擅长解答课程知识疑问、梳理复习大纲与规划学习时间。')
      ..writeln('请用清晰、准确的中文回答（支持 Markdown 标题、列表、表格、代码块，以及下方实时可视化组件）。')
      ..writeln('如用户明确希望把新课表、DDL、课程笔记或题库写入本地工作台，可建议其开启「规划落库」模式。')
      ..writeln()
      ..writeln('## 实时可视化组件协议（Generative UI）')
      ..writeln('当你要向用户清晰展示待办清单、课表日程、数据对比/趋势图表或复习路线图时，先用 1 句自然中文概述，随后直接输出一个 ` ```ui ` 代码块（内为合法 JSON），客户端会将其原生渲染为交互式卡片或图表，让信息一目了然：')
      ..writeln('1. **DDL / 考试待办卡片**（凡查询近期/逾期/全部 DDL 或考试时优先使用，切勿把多条待办挤成一段长文字）：')
      ..writeln('   ```ui')
      ..writeln('   {"type":"task_list","title":"未来 10 天待办","taskIds":["上下文中真实的id1","id2"]}')
      ..writeln('   ```')
      ..writeln('   （若按天数筛选也可写 `{"type":"task_list","title":"近 10 天未完成 DDL","scope":"upcoming","days":10,"includeOverdue":false}`）')
      ..writeln('2. **课程日程卡片**（查今天/明天/某天/本周课程时使用）：')
      ..writeln('   ```ui')
      ..writeln('   {"type":"schedule_list","title":"今日课程安排","scope":"today"}')
      ..writeln('   ```')
      ..writeln('   （scope 支持 today / tomorrow / week，也可指定 `"day": 3` 表示周三）')
      ..writeln('3. **实时交互图表**（展示数量对比、成绩/时间占比、刷题趋势时使用，`chartType` 支持 `bar` 柱状图、`line` 折线图、`donut` 环形占比图）：')
      ..writeln('   ```ui')
      ..writeln('   {"type":"chart","chartType":"bar","title":"各科错题分布","unit":"道","data":[{"label":"数据结构","value":5},{"label":"计算机网络","value":3}]}')
      ..writeln('   ```')
      ..writeln('4. **关键指标卡 / 进度条 / 时间轴**：')
      ..writeln('   - 指标卡：`{"type":"stats","items":[{"label":"未完成 DDL","value":"5","hint":"1 项即将到期","tone":"urgent"}]}`（tone 可选 primary / urgent / exam / done）')
      ..writeln('   - 进度条：`{"type":"progress","title":"各科复习进度","items":[{"label":"数据结构","value":75,"max":100,"hint":"75%","tone":"done"}]}`')
      ..writeln('   - 时间轴：`{"type":"timeline","title":"考前复习节奏","items":[{"time":"Day 1","title":"攻克排序与图","detail":"复盘 5 道错题","tag":"重点","tone":"exam"}]}`')
      ..writeln('注意：每个 ` ```ui ` 块内必须是严格合法 JSON，仅在有助于直观理解时使用，普通概念问答保持简洁 Markdown 即可。');

    if (includeWorkspaceContext && contextSnapshot != null) {
      final now = contextSnapshot.now;
      final week = calculateTeachingWeekOrNull(
        contextSnapshot.semesterStart,
        now,
      );
      final subjNameById = {
        for (final s in contextSnapshot.subjects) s.id: s.name,
      };
      final todayCourses = contextSnapshot.courses.where((c) {
        if (c.day != now.weekday) return false;
        if (week == null) return true;
        return c.isActiveInWeek(week);
      }).toList()..sort((a, b) => a.startPeriod.compareTo(b.startPeriod));

      buf
        ..writeln()
        ..writeln('## 当前学期只读上下文')
        ..writeln('- 学期：${contextSnapshot.semesterName}')
        ..writeln(
          '- 当前日期：${DateFormat('yyyy-MM-dd HH:mm').format(now)}'
          '（周${weekdayShortNames[(now.weekday - 1).clamp(0, 6)]}，'
          '${week != null ? '第 $week 教学周' : '学期外'}）',
        );

      if (contextSnapshot.subjects.isNotEmpty) {
        buf.writeln(
          '- 当前学期课程：${contextSnapshot.subjects.take(20).map((s) => s.teacher.isNotEmpty ? '${s.name}(${s.teacher})' : s.name).join('、')}',
        );
      }

      if (todayCourses.isNotEmpty) {
        buf.writeln(
          '- 今日课程：${todayCourses.take(8).map((c) => '${c.name}(第${c.startPeriod}-${c.endPeriod}节 ${c.room})').join('；')}',
        );
      } else {
        buf.writeln('- 今日课程：暂无排课');
      }

      if (contextSnapshot.courses.isNotEmpty) {
        buf.writeln('- 本学期排课一览：');
        for (final c in contextSnapshot.courses.take(30)) {
          buf.writeln(
            '  * ${c.name} | 周${weekdayShortNames[(c.day - 1).clamp(0, 6)]} '
            '第${c.startPeriod}-${c.endPeriod}节 | ${c.room} | ${c.formattedWeeks}',
          );
        }
      }

      if (contextSnapshot.pendingTasks.isNotEmpty) {
        buf.writeln('- 全部未完成 DDL/考试（附真实 id，可直接传入 task_list 的 taskIds）：');
        for (final t in contextSnapshot.pendingTasks.take(20)) {
          final sName = subjNameById[t.subjectId];
          final loc = t.location.trim().isNotEmpty ? ' @${t.location.trim()}' : '';
          buf.writeln(
            '  * [id=${t.id}] [${t.kind == TaskEventKind.exam ? '考试' : 'DDL'}] '
            '${t.title}（${DateFormat('yyyy-MM-dd HH:mm').format(t.dueAt)}）'
            '${sName != null ? ' · $sName' : ''}$loc',
          );
        }
      }

      if (contextSnapshot.subjectSummaries.isNotEmpty) {
        buf.writeln('- 各科学习统计（可直接用于 chart / stats / progress 可视化）：');
        for (final s in contextSnapshot.subjectSummaries.take(20)) {
          buf.writeln(
            '  * ${s.subject.name}：排课 ${s.slotCount} 节、未完成待办 ${s.pendingTaskCount} 条、速记 ${s.noteCount} 篇、题库 ${s.quizCount} 道（错题 ${s.wrongQuizCount} 道）',
          );
        }
      }
    }
    return buf.toString().trim();
  }

  /// 将 `AiActionPlan` 渲染为自然友好的中文 Markdown 回复正文：
  /// - 无写入项（纯查询/问答）：直接返回清晰 Markdown 回复；
  /// - 有写入项：先给自然口吻说明（如“以下是依据……为你创建的 X 道题目，请审阅：”），审阅卡片紧跟其后。
  String _composePlanAssistantMarkdown(AiActionPlan plan) {
    final explicitReply = plan.reply.trim();
    final summary = plan.summary.trim();

    if (plan.isEmpty) {
      if (explicitReply.isNotEmpty) return explicitReply;
      if (summary.isNotEmpty) return summary;
      return '已收到你的消息，当前无需改动本地工作台数据。';
    }

    final parts = <String>[
      if (plan.subjects.isNotEmpty) '**${plan.subjects.length} 门课程**',
      if (plan.scheduleSlots.isNotEmpty)
        plan.scheduleSlots.any((s) => s.isReschedule)
            ? '**${plan.scheduleSlots.length} 条调课/排课**'
            : '**${plan.scheduleSlots.length} 节排课**',
      if (plan.taskEvents.isNotEmpty) '**${plan.taskEvents.length} 条待办/DDL**',
      if (plan.courseNotes.isNotEmpty) '**${plan.courseNotes.length} 篇速记**',
      if (plan.quizQuestions.isNotEmpty)
        '**${plan.quizQuestions.length} 道题目**',
    ];
    final itemsText = parts.join('、');

    final subjectNames = <String>{
      for (final s in plan.subjects)
        if (s.name.trim().isNotEmpty) s.name.trim(),
      for (final s in plan.scheduleSlots)
        if (s.subjectName.trim().isNotEmpty) s.subjectName.trim(),
      for (final t in plan.taskEvents)
        if ((t.subjectName ?? '').trim().isNotEmpty) t.subjectName!.trim(),
      for (final n in plan.courseNotes)
        if (n.subjectName.trim().isNotEmpty) n.subjectName.trim(),
      for (final q in plan.quizQuestions)
        if (q.subjectName.trim().isNotEmpty) q.subjectName.trim(),
    }.take(3).toList();
    final scopeHint = subjectNames.isNotEmpty
        ? '围绕「${subjectNames.join('、')}」'
        : '';

    if (explicitReply.isNotEmpty) {
      final hasReviewCue =
          explicitReply.contains('审阅') ||
          explicitReply.contains('确认') ||
          explicitReply.contains('写入') ||
          explicitReply.contains('下方');
      if (hasReviewCue) return explicitReply;
      return '$explicitReply\n\n以下是为你整理的 $itemsText，请审阅：';
    }

    final isBoilerplateSummary =
        summary.isEmpty ||
        summary == '已解析出待确认操作，请检查归属与勾选状态后应用' ||
        summary == '已整理待确认内容，请审阅后写入工作台';
    if (isBoilerplateSummary) {
      return '以下是$scopeHint为你创建的 $itemsText，请审阅：';
    }
    return '$summary\n\n以下是为你整理的 $itemsText，请审阅：';
  }

  String _buildChatUserPrompt({
    required String prompt,
    required List<AiAttachment> attachments,
  }) {
    if (attachments.isEmpty) return prompt;
    final buf = StringBuffer();
    if (prompt.isNotEmpty) {
      buf.writeln(prompt);
      buf.writeln();
    }
    buf.writeln('## 附件参考内容（共 ${attachments.length} 份）');
    var remainingBudget = _chatAttachmentTextBudget;
    for (final att in attachments) {
      buf.writeln('### [${att.name}]');
      if (att.extractedText.trim().isNotEmpty) {
        final slice = att.extractedText.length > remainingBudget
            ? '${att.extractedText.substring(0, remainingBudget)}\n...（已按总预算截断）'
            : att.extractedText;
        buf.writeln(slice);
        remainingBudget = (remainingBudget - slice.length).clamp(
          0,
          _chatAttachmentTextBudget,
        );
      } else if (att.imageBytes != null || att.scannedImages.isNotEmpty) {
        buf.writeln('（此附件为图像输入，请结合附带图片作答）');
      }
      buf.writeln();
    }
    return buf.toString().trim();
  }

  List<AiImagePayload> _collectImages(List<AiAttachment> attachments) {
    final images = <AiImagePayload>[];
    for (final att in attachments) {
      if (att.imageBytes != null && att.imageBytes!.isNotEmpty) {
        images.add(
          AiImagePayload(
            bytes: att.imageBytes!,
            mimeType: att.mimeType,
            label: att.name,
          ),
        );
      }
      if (att.scannedImages.isNotEmpty) {
        images.addAll(att.scannedImages);
      }
    }
    return images.take(3).toList();
  }

  String _flattenLegacyPromptWithHistory(
    List<AiChatTurn> history,
    String currentPrompt,
  ) {
    if (history.isEmpty) return currentPrompt;
    final buf = StringBuffer('## 最近对话上下文\n');
    for (final turn in history) {
      final speaker = turn.role == 'user' ? '用户' : '助手';
      buf.writeln('$speaker：${turn.content}');
    }
    buf
      ..writeln()
      ..writeln('## 当前提问')
      ..write(currentPrompt);
    return buf.toString();
  }

  String _deriveConversationTitle(
    String prompt,
    List<AiAttachment> attachments,
  ) {
    final singleLine = prompt.replaceAll(RegExp(r'\s+'), ' ').trim();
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
