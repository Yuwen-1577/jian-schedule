import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'server_contracts.dart';

export 'server_contracts.dart' show AiGatewayException;

/// 统一 AI 网关配置（支持官方服务端托管配额 + BYOK 自备 DeepSeek/OpenAI 协议密钥）。
class AiGatewayConfig {
  const AiGatewayConfig({
    required this.routeMode,
    this.apiUrl = '',
    this.apiKey = '',
    this.modelName = 'deepseek-chat',
    this.supabaseUrl = '',
    this.supabaseAnonKey = '',
    this.userAccessToken,
  });

  final AiRouteMode routeMode;
  final String apiUrl;
  final String apiKey;
  final String modelName;
  final String supabaseUrl;
  final String supabaseAnonKey;
  final String? userAccessToken;

  bool get isReady {
    if (routeMode == AiRouteMode.serverManaged) {
      return supabaseUrl.trim().isNotEmpty &&
          (userAccessToken?.trim().isNotEmpty ?? false);
    }
    return apiUrl.trim().isNotEmpty &&
        apiKey.trim().isNotEmpty &&
        modelName.trim().isNotEmpty;
  }
}

/// 统一 AI 网关实现：
/// - `serverManaged`：走 `<supabaseUrl>/functions/v1/ai-proxy`，DeepSeek Key 仅留服务端，客户端凭 JWT 鉴权计额，并透传 `remainingQuota`；
/// - `customApiKey`：直连用户配置的 OpenAI / DeepSeek 兼容接口（自动补全 `/chat/completions`，支持 SSE 流式输出、思维链分离、JSON Mode、Tool Calling 与主动取消）。
class UnifiedAiGateway implements AgentAiGateway {
  UnifiedAiGateway({
    required this.config,
    this.tokenProvider,
    http.Client? client,
    this.timeout = defaultTimeout,
  }) : _client = client;

  static const Duration defaultTimeout = Duration(seconds: 75);
  static const int maxResponseBytes = 2 * 1024 * 1024;
  /// SSE 流式响应的原始线路字节上限（每个 token 均带 ~300–450B JSON 信封，带思维链的长流式响应易超 2MB 线路流量）。
  static const int maxStreamWireBytes = 16 * 1024 * 1024;
  /// SSE 流式解包后的正文 + 思维链总字符上限（按实际驻留内存精确限流）。
  static const int maxStreamContentChars = 512 * 1024;
  static const int maxServerProxyImages = 3;
  static const int defaultJsonMaxTokens = 8192;

  static final RegExp _trailingSlashRx = RegExp(r'/+$');
  static final RegExp _whitespaceRx = RegExp(r'\s+');
  static final RegExp _thinkTagRx = RegExp(r'</?think>', caseSensitive: false);
  static final RegExp _thinkBlockRx = RegExp(
    r'<think>[\s\S]*?</think>',
    caseSensitive: false,
  );
  static final RegExp _closeThinkRx = RegExp(r'</think>', caseSensitive: false);
  static final RegExp _unclosedThinkRx = RegExp(
    r'<think>[\s\S]*$',
    caseSensitive: false,
  );
  static final RegExp _openFenceRx = RegExp(r'```([a-zA-Z0-9_-]*)[^\r\n]*');
  static final RegExp _closeFenceRx = RegExp(r'(?:^|\n)\s*```(?:\s*$|\r?\n)');
  static final RegExp _trailingFenceRx = RegExp(r'\s*```\s*$');
  static final RegExp _dartExceptionPrefixRx = RegExp(
    r'^(?:(?:[A-Za-z_][A-Za-z0-9_]*)?(?:Exception|Error)|Bad state|Invalid argument(?:s)?)\s*:\s*',
  );

  /// 统一判断 AI 错误文案/状态码是否属于登录失效、免费额度用尽或接口配置问题（用于展示「前往 AI 设置」恢复入口）。
  static bool isAuthOrQuotaErrorMessage(String? message, {int? statusCode}) {
    if (statusCode == 401 ||
        statusCode == 402 ||
        statusCode == 403 ||
        statusCode == 429) {
      return true;
    }
    if (message == null || message.trim().isEmpty) return false;
    final lower = message.toLowerCase();
    return lower.contains('设置') ||
        lower.contains('api') ||
        lower.contains('配额') ||
        lower.contains('额度') ||
        lower.contains('余额') ||
        lower.contains('登录') ||
        lower.contains('凭证') ||
        lower.contains('密钥') ||
        lower.contains('未配置') ||
        lower.contains('401') ||
        lower.contains('429') ||
        lower.contains('unauthorized') ||
        lower.contains('quota');
  }

  /// 将底层 Dart/网络异常清洗为学生可理解的友好中文提示（原始堆栈与底层细节保留在 technicalDetail 诊断区）。
  static String sanitizeUserErrorMessage(
    Object error, {
    String fallback = '请求失败，请稍后重试',
  }) {
    if (error is AiCancelledException) {
      return error.message;
    }
    if (error is TimeoutException) {
      return '请求超时，请检查网络或稍后重试';
    }
    if (error is SocketException) {
      return '网络连接失败，请检查网络或代理设置后重试';
    }
    if (error is HandshakeException || error is TlsException) {
      return '安全连接握手失败，请检查系统时间或网络代理设置';
    }

    final raw = (error is AiGatewayException
            ? error.message
            : (error is http.ClientException
                  ? error.message
                  : error.toString()))
        .trim();
    if (raw.isEmpty) return fallback;

    final lower = raw.toLowerCase();
    if (lower.contains('socketexception') ||
        lower.contains('failed host lookup') ||
        lower.contains('no address associated with hostname') ||
        lower.contains('no such host') ||
        lower.contains('network is unreachable') ||
        lower.contains('connection refused') ||
        lower.contains('errno = 11001') ||
        lower.contains('errno = 7')) {
      return '网络连接失败，请检查网络或代理设置后重试';
    }
    if (lower.contains('handshakeexception') ||
        lower.contains('certificate_verify_failed') ||
        lower.contains('tlsexception')) {
      return '安全连接握手失败，请检查系统时间或网络代理设置';
    }
    if (lower.contains('connection closed before full header') ||
        lower.contains('connection reset') ||
        lower.contains('broken pipe')) {
      return '与 AI 服务的连接意外中断，请点击重试';
    }
    if (lower.contains('timeoutexception') || lower.contains('timed out')) {
      return '请求超时，请检查网络或稍后重试';
    }
    if (error is FormatException) {
      return '返回数据格式异常，请稍后重试';
    }

    // 截取首行，避免把完整 Dart 堆栈直接暴露给学生
    var cleaned = raw.split('\n').first.trim();
    cleaned = cleaned.replaceFirst(_dartExceptionPrefixRx, '').trim();
    cleaned = cleaned.replaceFirst(_dartExceptionPrefixRx, '').trim();
    if (cleaned.isEmpty ||
        cleaned.startsWith('Instance of ') ||
        cleaned.contains('#0 ')) {
      return fallback;
    }
    if (cleaned.length > 160) {
      return '${cleaned.substring(0, 160)}…';
    }
    return cleaned;
  }

  /// 统一映射非 200 HTTP 响应（401 / 429 / 其余异常）为标准 [AiGatewayException]。
  static void _throwIfNotOk(
    http.Response response, {
    required bool isServerProxy,
  }) {
    if (response.statusCode == 200) return;
    if (response.statusCode == 401) {
      throw AiGatewayException(
        isServerProxy
            ? '登录凭证已失效，请重新登录后重试'
            : 'API Key 无效或已过期，请检查配置',
        statusCode: 401,
      );
    }
    if (response.statusCode == 429) {
      throw AiGatewayException(
        isServerProxy
            ? _extractErrorMessage(
                response,
                fallback:
                    '今日官方免费 AI 额度已用完，明日 UTC 0 点（北京时间 08:00）自动重置，或可切至「自备 API Key」继续使用',
              )
            : '模型服务触发速率限制或余额不足（HTTP 429）',
        statusCode: 429,
      );
    }
    throw AiGatewayException(
      _extractErrorMessage(
        response,
        fallback: isServerProxy
            ? '官方 AI 服务异常（HTTP ${response.statusCode}）'
            : '模型请求失败（HTTP ${response.statusCode}）',
      ),
      statusCode: response.statusCode,
      technicalDetail: _truncateResponseDetail(response),
    );
  }

  final AiGatewayConfig config;

  /// 可选的动态令牌提供者（通常绑定 `CloudSyncProvider.ensureValidAccessToken`），
  /// 用于在官方托管模式下发起请求前静默续期过期 JWT，以及收到 401 时强制刷新并重试一次。
  final Future<String?> Function({bool forceRefresh})? tokenProvider;
  final http.Client? _client;
  final Duration timeout;

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    double temperature = 0.2,
  }) async {
    final allImages = <AiImagePayload>[
      if (imageBytes != null && imageBytes.isNotEmpty)
        AiImagePayload(
          bytes: imageBytes,
          mimeType: imageMimeType ?? 'image/jpeg',
        ),
      if (extraImages != null)
        ...extraImages.where((img) => img.bytes.isNotEmpty),
    ];
    final result = await completeRich(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      images: allImages,
      cancelToken: cancelToken,
      onDelta: onDelta,
      temperature: temperature,
    );
    return result.content;
  }

  @override
  Future<AiCompletionResult> completeRich({
    required String systemPrompt,
    required String userPrompt,
    List<AiChatTurn> history = const [],
    List<AiImagePayload> images = const [],
    AiResponseFormat responseFormat = AiResponseFormat.text,
    int? maxTokens,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    final usableImages = images.where((img) => img.bytes.isNotEmpty).toList();

    if (config.routeMode == AiRouteMode.serverManaged) {
      return _completeViaServerProxy(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        history: history,
        images: usableImages,
        responseFormat: responseFormat,
        maxTokens: maxTokens,
        cancelToken: cancelToken,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
        temperature: temperature,
      );
    }
    return _completeViaCustomKey(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      history: history,
      images: usableImages,
      responseFormat: responseFormat,
      maxTokens: maxTokens,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
      temperature: temperature,
    );
  }

  @override
  Future<AiCompletionResult> completeAgentTurn({
    required List<AiChatTurn> messages,
    List<AiToolDefinition> tools = const [],
    String? toolChoice,
    AiResponseFormat responseFormat = AiResponseFormat.text,
    int? maxTokens,
    double temperature = 0.2,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    if (config.routeMode == AiRouteMode.serverManaged) {
      return _completeAgentViaServerProxy(
        messages: messages,
        tools: tools,
        toolChoice: toolChoice,
        responseFormat: responseFormat,
        maxTokens: maxTokens,
        temperature: temperature,
        cancelToken: cancelToken,
        onDelta: onDelta,
        onReasoningDelta: onReasoningDelta,
      );
    }
    return _completeAgentViaCustomKey(
      messages: messages,
      tools: tools,
      toolChoice: toolChoice,
      responseFormat: responseFormat,
      maxTokens: maxTokens,
      temperature: temperature,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
  }

  /// 轻量连通性测试（仅消耗极少 token）。
  Future<String> ping() {
    return complete(
      systemPrompt: '你是连接测试助手，只回复两个字：正常',
      userPrompt: '请回复：正常',
      temperature: 0,
    );
  }

  Future<String> _resolveServerToken({bool forceRefresh = false}) async {
    if (tokenProvider != null) {
      try {
        final dynamicToken = await tokenProvider!(forceRefresh: forceRefresh);
        final trimmed = dynamicToken?.trim() ?? '';
        if (trimmed.isNotEmpty) return trimmed;
      } on AiGatewayException {
        rethrow;
      } catch (e) {
        throw AiGatewayException(
          sanitizeUserErrorMessage(
            e,
            fallback: '登录凭证刷新失败，请重新登录后重试',
          ),
          statusCode: 401,
          technicalDetail: _truncateDetail(e.toString()),
        );
      }
      if (forceRefresh) {
        throw const AiGatewayException('登录凭证已失效，请重新登录后重试', statusCode: 401);
      }
    }
    return config.userAccessToken?.trim() ?? '';
  }

  Future<AiCompletionResult> _executeServerProxyRequest({
    required Uri uri,
    required Map<String, dynamic> body,
    required bool wantsStream,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    var didRefresh401 = false;
    var transientRetries = 0;

    while (true) {
      final token = await _resolveServerToken(forceRefresh: didRefresh401);
      if (token.isEmpty) {
        throw const AiGatewayException('使用官方托管 AI 额度需要先登录账号，或切至「自备 API Key」模式');
      }

      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Bearer $token',
        if (config.supabaseAnonKey.trim().isNotEmpty)
          'apikey': config.supabaseAnonKey.trim(),
        if (wantsStream) 'Accept': 'text/event-stream, application/json',
      };

      var hasEmittedAnyOutput = false;
      try {
        if (wantsStream && onDelta != null) {
          return await _postOpenAiStream(
            uri,
            headers: headers,
            body: body,
            cancelToken: cancelToken,
            isServerProxy: true,
            onOutputActivity: () => hasEmittedAnyOutput = true,
            onDelta: (chunk) {
              hasEmittedAnyOutput = true;
              onDelta(chunk);
            },
            onReasoningDelta: onReasoningDelta == null
                ? null
                : (chunk) {
                    hasEmittedAnyOutput = true;
                    onReasoningDelta(chunk);
                  },
          );
        }

        final response = await _postJson(
          uri,
          headers: headers,
          body: body,
          cancelToken: cancelToken,
        );
        _tryCaptureQuotaFromHeaders(response.headers);
        _tryCaptureQuota(response);
        _throwIfNotOk(response, isServerProxy: true);

        final decoded = _decodeJsonMap(response);
        final result = _parseServerProxyJsonResult(decoded);
        if (result.reasoningContent.isNotEmpty) {
          onReasoningDelta?.call(result.reasoningContent);
        }
        if (result.content.isNotEmpty) {
          onDelta?.call(result.content);
        }
        return result;
      } on AiGatewayException catch (e) {
        if (e.statusCode == 401 &&
            !hasEmittedAnyOutput &&
            !didRefresh401 &&
            tokenProvider != null) {
          didRefresh401 = true;
          continue;
        }
        if (!hasEmittedAnyOutput &&
            transientRetries < 2 &&
            _isTransientNetworkDrop(e)) {
          transientRetries++;
          final delayMs = transientRetries == 1 ? 450 : 1000;
          await Future<void>.delayed(Duration(milliseconds: delayMs));
          if (cancelToken?.isCancelled ?? false) {
            throw const AiCancelledException();
          }
          continue;
        }
        rethrow;
      }
    }
  }

  static AiCompletionResult _parseServerProxyJsonResult(
    Map<String, dynamic> decoded,
  ) {
    final hasDirectContentField = decoded.containsKey('content');
    final hasDirectToolCallsField = decoded.containsKey('toolCalls');
    if (!hasDirectContentField &&
        !hasDirectToolCallsField &&
        decoded['choices'] is List) {
      return _extractOpenAiChoiceResult(decoded);
    }

    final rawContent = decoded['content'];
    final content = rawContent is String ? rawContent.trim() : '';
    final reasoningContent = decoded['reasoningContent'] is String
        ? (decoded['reasoningContent'] as String).trim()
        : '';
    final finishReasonRaw = decoded['finishReason'];
    final finishReason =
        finishReasonRaw is String && finishReasonRaw.trim().isNotEmpty
            ? finishReasonRaw.trim()
            : null;
    final toolCalls = _parseToolCallsList(decoded['toolCalls']);
    final usage = _parseTokenUsage(decoded['usage']);

    if (content.isEmpty && toolCalls.isEmpty) {
      throw AiGatewayException(
        '模型返回了空内容',
        technicalDetail: reasoningContent.isNotEmpty
            ? '仅收到思维链内容，未收到正文输出'
            : null,
      );
    }

    return AiCompletionResult(
      content: content,
      reasoningContent: reasoningContent,
      finishReason: finishReason,
      toolCalls: toolCalls,
      usage: usage,
    );
  }

  Future<AiCompletionResult> _completeViaServerProxy({
    required String systemPrompt,
    required String userPrompt,
    required List<AiChatTurn> history,
    required List<AiImagePayload> images,
    required AiResponseFormat responseFormat,
    int? maxTokens,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
    required double temperature,
  }) async {
    final baseUrl = config.supabaseUrl.trim();
    if (baseUrl.isEmpty) {
      throw const AiGatewayException('尚未配置云端服务地址，请先在「设置 → AI 与云同步」配置或切换为自带 API Key');
    }

    final uri = validateSecureUri(
      '${baseUrl.replaceAll(_trailingSlashRx, '')}/functions/v1/ai-proxy',
      label: '云端 AI 代理地址',
    );

    final effectiveUserPrompt = _composeServerProxyPrompt(
      userPrompt: userPrompt,
      history: history,
    );

    final cappedImages = images.take(maxServerProxyImages).toList();
    final wantsStream = onDelta != null;
    final body = <String, dynamic>{
      'requestId': const Uuid().v4(),
      'systemPrompt': systemPrompt,
      'userPrompt': effectiveUserPrompt,
      'temperature': temperature,
      if (wantsStream) 'stream': true,
      if (responseFormat == AiResponseFormat.jsonObject)
        'responseFormat': 'json_object',
      if (maxTokens != null) 'maxTokens': maxTokens,
      if (cappedImages.length == 1) ...{
        'imageBase64': base64Encode(cappedImages.first.bytes),
        'imageMimeType': cappedImages.first.mimeType,
      } else if (cappedImages.length > 1) ...{
        // IO-05：多图时仅传 imagesBase64（ai-proxy 优先读取 imagesBase64），避免首图重复编码导致超 8 MiB
        'imagesBase64': [
          for (final img in cappedImages)
            {
              'base64': base64Encode(img.bytes),
              'mimeType': img.mimeType,
            },
        ],
      },
    };

    return _executeServerProxyRequest(
      uri: uri,
      body: body,
      wantsStream: wantsStream,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
  }

  Future<AiCompletionResult> _completeAgentViaServerProxy({
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    required String? toolChoice,
    required AiResponseFormat responseFormat,
    int? maxTokens,
    required double temperature,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    final baseUrl = config.supabaseUrl.trim();
    if (baseUrl.isEmpty) {
      throw const AiGatewayException('尚未配置云端服务地址，请先在「设置 → AI 与云同步」配置或切换为自带 API Key');
    }

    final uri = validateSecureUri(
      '${baseUrl.replaceAll(_trailingSlashRx, '')}/functions/v1/ai-proxy',
      label: '云端 AI 代理地址',
    );

    final openAiMessages = _toOpenAiMessages(messages);
    final wantsStream = onDelta != null;
    final body = <String, dynamic>{
      'requestId': const Uuid().v4(),
      'messages': openAiMessages,
      if (tools.isNotEmpty) 'tools': [for (final t in tools) t.toOpenAiJson()],
      if (tools.isNotEmpty) 'toolChoice': toolChoice ?? 'auto',
      'temperature': temperature,
      if (wantsStream) 'stream': true,
      if (responseFormat == AiResponseFormat.jsonObject)
        'responseFormat': 'json_object',
      if (maxTokens != null) 'maxTokens': maxTokens,
    };

    return _executeServerProxyRequest(
      uri: uri,
      body: body,
      wantsStream: wantsStream,
      cancelToken: cancelToken,
      onDelta: onDelta,
      onReasoningDelta: onReasoningDelta,
    );
  }

  Future<AiCompletionResult> _completeAgentViaCustomKey({
    required List<AiChatTurn> messages,
    required List<AiToolDefinition> tools,
    required String? toolChoice,
    required AiResponseFormat responseFormat,
    int? maxTokens,
    required double temperature,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
  }) async {
    final apiUrl = config.apiUrl.trim();
    final apiKey = config.apiKey.trim();
    final model = config.modelName.trim();

    if (apiUrl.isEmpty || apiKey.isEmpty || model.isEmpty) {
      throw const AiGatewayException('请先在「设置 → AI 与云同步」中填写完整的 API 地址、密钥与模型名');
    }
    if (apiUrl.length > 2048 || apiKey.length > 8192 || model.length > 200) {
      throw const AiGatewayException('AI 接口配置内容过长，请检查输入');
    }

    final normalizedUrl = normalizeChatCompletionsUrl(apiUrl);
    final uri = validateSecureUri(normalizedUrl, label: 'AI API 地址');
    final openAiMessages = _toOpenAiMessages(messages);

    final wantsStream = onDelta != null;
    final resolvedMaxTokens = maxTokens ??
        (responseFormat == AiResponseFormat.jsonObject
            ? defaultJsonMaxTokens
            : null);

    var includeResponseFormat = responseFormat == AiResponseFormat.jsonObject;
    var includeStreamOptions = wantsStream;
    var transientRetries = 0;

    while (true) {
      var hasEmittedAnyOutput = false;
      final body = <String, dynamic>{
        'model': model,
        'messages': openAiMessages,
        'temperature': temperature,
        if (resolvedMaxTokens != null) 'max_tokens': resolvedMaxTokens,
        if (includeResponseFormat)
          'response_format': const {'type': 'json_object'},
        if (tools.isNotEmpty) 'tools': [for (final t in tools) t.toOpenAiJson()],
        if (tools.isNotEmpty) 'tool_choice': toolChoice ?? 'auto',
        if (wantsStream) 'stream': true,
        if (wantsStream && includeStreamOptions)
          'stream_options': const {'include_usage': true},
      };

      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Bearer $apiKey',
        if (wantsStream) 'Accept': 'text/event-stream, application/json',
      };

      try {
        if (wantsStream) {
          return await _postOpenAiStream(
            uri,
            headers: headers,
            body: body,
            cancelToken: cancelToken,
            onOutputActivity: () => hasEmittedAnyOutput = true,
            onDelta: (chunk) {
              hasEmittedAnyOutput = true;
              onDelta(chunk);
            },
            onReasoningDelta: onReasoningDelta == null
                ? null
                : (chunk) {
                    hasEmittedAnyOutput = true;
                    onReasoningDelta(chunk);
                  },
          );
        }

        final response = await _postJson(
          uri,
          headers: headers,
          body: body,
          cancelToken: cancelToken,
        );
        _throwIfNotOk(response, isServerProxy: false);

        final decoded = _decodeJsonMap(response);
        final result = _extractOpenAiChoiceResult(decoded);
        if (result.reasoningContent.isNotEmpty) {
          onReasoningDelta?.call(result.reasoningContent);
        }
        return result;
      } on AiGatewayException catch (e) {
        final canFallback = !hasEmittedAnyOutput &&
            (e.statusCode == 400 ||
                e.statusCode == 422 ||
                e is _StreamErrorAiGatewayException);
        var shouldRetry = false;
        if (canFallback) {
          if (includeStreamOptions && _mentionsStreamOptions(e)) {
            includeStreamOptions = false;
            shouldRetry = true;
          }
          if (includeResponseFormat && _mentionsResponseFormat(e)) {
            includeResponseFormat = false;
            shouldRetry = true;
          }
        }
        if (shouldRetry) continue;
        if (!hasEmittedAnyOutput &&
            transientRetries < 2 &&
            _isTransientNetworkDrop(e)) {
          transientRetries++;
          final delayMs = transientRetries == 1 ? 450 : 1000;
          await Future<void>.delayed(Duration(milliseconds: delayMs));
          if (cancelToken?.isCancelled ?? false) {
            throw const AiCancelledException();
          }
          continue;
        }
        rethrow;
      }
    }
  }

  static bool _isTransientNetworkDrop(AiGatewayException e) {
    if (e.statusCode != null) return false;
    final msg = '${e.message} ${e.technicalDetail ?? ''}'.toLowerCase();
    return msg.contains('connection closed before full header') ||
        msg.contains('connection reset') ||
        msg.contains('broken pipe');
  }

  Future<AiCompletionResult> _completeViaCustomKey({
    required String systemPrompt,
    required String userPrompt,
    required List<AiChatTurn> history,
    required List<AiImagePayload> images,
    required AiResponseFormat responseFormat,
    int? maxTokens,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
    ValueChanged<String>? onReasoningDelta,
    required double temperature,
  }) async {
    final apiUrl = config.apiUrl.trim();
    final apiKey = config.apiKey.trim();
    final model = config.modelName.trim();

    if (apiUrl.isEmpty || apiKey.isEmpty || model.isEmpty) {
      throw const AiGatewayException('请先在「设置 → AI 与云同步」中填写完整的 API 地址、密钥与模型名');
    }
    if (apiUrl.length > 2048 || apiKey.length > 8192 || model.length > 200) {
      throw const AiGatewayException('AI 接口配置内容过长，请检查输入');
    }

    final normalizedUrl = normalizeChatCompletionsUrl(apiUrl);
    final uri = validateSecureUri(normalizedUrl, label: 'AI API 地址');

    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': systemPrompt},
      for (final turn in history)
        _buildOpenAiMessage(
          role: turn.role,
          text: turn.content,
          images: turn.images,
        ),
      _buildOpenAiMessage(role: 'user', text: userPrompt, images: images),
    ];

    final wantsStream = onDelta != null;
    final resolvedMaxTokens = maxTokens ??
        (responseFormat == AiResponseFormat.jsonObject
            ? defaultJsonMaxTokens
            : null);

    Future<AiCompletionResult> sendAttempt({
      required bool includeResponseFormat,
    }) async {
      final body = <String, dynamic>{
        'model': model,
        'messages': messages,
        'temperature': temperature,
        if (resolvedMaxTokens != null) 'max_tokens': resolvedMaxTokens,
        if (includeResponseFormat &&
            responseFormat == AiResponseFormat.jsonObject)
          'response_format': const {'type': 'json_object'},
        if (wantsStream) 'stream': true,
      };

      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Bearer $apiKey',
        if (wantsStream) 'Accept': 'text/event-stream, application/json',
      };

      if (wantsStream) {
        return _postOpenAiStream(
          uri,
          headers: headers,
          body: body,
          cancelToken: cancelToken,
          onDelta: onDelta,
          onReasoningDelta: onReasoningDelta,
        );
      }

      final response = await _postJson(
        uri,
        headers: headers,
        body: body,
        cancelToken: cancelToken,
      );
      _throwIfNotOk(response, isServerProxy: false);

      final decoded = _decodeJsonMap(response);
      final result = _extractOpenAiChoiceResult(decoded);
      if (result.reasoningContent.isNotEmpty) {
        onReasoningDelta?.call(result.reasoningContent);
      }
      return result;
    }

    try {
      return await sendAttempt(
        includeResponseFormat: responseFormat == AiResponseFormat.jsonObject,
      );
    } on AiGatewayException catch (e) {
      if (responseFormat == AiResponseFormat.jsonObject &&
          _shouldFallbackWithoutResponseFormat(e)) {
        return sendAttempt(includeResponseFormat: false);
      }
      rethrow;
    }
  }

  static List<Map<String, dynamic>> _toOpenAiMessages(
    List<AiChatTurn> messages,
  ) {
    return [
      for (final turn in messages)
        if (turn.role == 'assistant' && turn.toolCalls.isNotEmpty)
          <String, dynamic>{
            'role': 'assistant',
            'content': turn.content.isEmpty ? null : turn.content,
            if (turn.reasoningContent != null &&
                turn.reasoningContent!.isNotEmpty)
              'reasoning_content': turn.reasoningContent,
            'tool_calls': [
              for (final tc in turn.toolCalls)
                {
                  'id': tc.id,
                  'type': 'function',
                  'function': {
                    'name': tc.name,
                    'arguments': tc.argumentsJson,
                  },
                },
            ],
          }
        else if (turn.role == 'tool')
          <String, dynamic>{
            'role': 'tool',
            'tool_call_id': turn.toolCallId ?? '',
            'content': turn.content,
          }
        else
          _buildOpenAiMessage(
            role: turn.role,
            text: turn.content,
            images: turn.images,
          ),
    ];
  }

  static Map<String, dynamic> _buildOpenAiMessage({
    required String role,
    required String text,
    required List<AiImagePayload> images,
  }) {
    final usable = images.where((img) => img.bytes.isNotEmpty).toList();
    if (usable.isEmpty) {
      return {'role': role, 'content': text};
    }
    return {
      'role': role,
      'content': <Map<String, dynamic>>[
        {'type': 'text', 'text': text},
        for (final img in usable)
          {
            'type': 'image_url',
            'image_url': {
              'url': 'data:${img.mimeType};base64,${base64Encode(img.bytes)}',
            },
          },
      ],
    };
  }

  static String _composeServerProxyPrompt({
    required String userPrompt,
    required List<AiChatTurn> history,
  }) {
    if (history.isEmpty) return userPrompt;
    final buf = StringBuffer('## 对话历史\n');
    for (final turn in history) {
      final roleLabel = switch (turn.role) {
        'assistant' => '助手',
        'system' => '系统',
        _ => '用户',
      };
      buf.writeln('$roleLabel：${turn.content.trim()}');
    }
    buf
      ..writeln()
      ..writeln('## 当前消息')
      ..write(userPrompt);
    return buf.toString();
  }

  static bool _shouldFallbackWithoutResponseFormat(AiGatewayException error) {
    if (error.statusCode != 400 && error.statusCode != 422) {
      return false;
    }
    return _mentionsResponseFormat(error);
  }

  static bool _mentionsResponseFormat(AiGatewayException error) {
    final combined = '${error.message} ${error.technicalDetail ?? ''}'.toLowerCase();
    return combined.contains('response_format') ||
        combined.contains('json_object');
  }

  static bool _mentionsStreamOptions(AiGatewayException error) {
    final combined = '${error.message} ${error.technicalDetail ?? ''}'.toLowerCase();
    return combined.contains('stream_options') ||
        combined.contains('include_usage');
  }

  Future<AiCompletionResult> _postOpenAiStream(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
    AiCancelToken? cancelToken,
    bool isServerProxy = false,
    required ValueChanged<String> onDelta,
    ValueChanged<String>? onReasoningDelta,
    VoidCallback? onOutputActivity,
  }) async {
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    void abort() {
      if (ownsClient) client.close();
    }

    cancelToken?.addCancelListener(abort);
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      final request = http.Request('POST', uri)
        ..headers.addAll(headers)
        ..body = jsonEncode(body);

      final streamed = await client.send(request).timeout(timeout);
      if (isServerProxy) {
        _tryCaptureQuotaFromHeaders(streamed.headers);
      }
      final contentType = (streamed.headers['content-type'] ?? '').toLowerCase();

      if (streamed.statusCode != 200 || !contentType.contains('text/event-stream')) {
        // AI-05：有界读取非 SSE / 错误响应体，防止畸形大响应体导致客户端 OOM
        final collected = <int>[];
        await for (final chunk in streamed.stream.timeout(timeout)) {
          if (cancelToken?.isCancelled ?? false) {
            throw const AiCancelledException();
          }
          collected.addAll(chunk);
          if (collected.length > maxResponseBytes) {
            throw const AiGatewayException('模型返回内容过大，已停止解析');
          }
        }
        final full = http.Response.bytes(
          collected,
          streamed.statusCode,
          headers: streamed.headers,
          request: streamed.request,
          reasonPhrase: streamed.reasonPhrase,
        );
        if (cancelToken?.isCancelled ?? false) {
          throw const AiCancelledException();
        }
        if (isServerProxy) {
          _tryCaptureQuotaFromHeaders(full.headers);
          _tryCaptureQuota(full);
        }
        _throwIfNotOk(full, isServerProxy: isServerProxy);
        final decoded = _decodeJsonMap(full);
        final result = isServerProxy
            ? _parseServerProxyJsonResult(decoded)
            : _extractOpenAiChoiceResult(decoded);
        onOutputActivity?.call();
        if (result.reasoningContent.isNotEmpty) {
          onReasoningDelta?.call(result.reasoningContent);
        }
        if (result.content.isNotEmpty) {
          onDelta(result.content);
        }
        return result;
      }

      final contentBuffer = StringBuffer();
      final reasoningBuffer = StringBuffer();
      final toolCallAccumulators = <int, _ToolCallAccumulator>{};
      var totalToolArgsChars = 0;
      String? finishReason;
      AiTokenUsage? usage;
      var totalBytes = 0;
      final lines = streamed.stream
          .map((chunk) {
            if (cancelToken?.isCancelled ?? false) {
              throw const AiCancelledException();
            }
            totalBytes += chunk.length;
            if (totalBytes > maxStreamWireBytes) {
              throw const AiGatewayException('模型流式响应流量异常过大，已停止解析');
            }
            return chunk;
          })
          .transform(utf8.decoder)
          .transform(const LineSplitter());

      await for (final rawLine in lines.timeout(timeout)) {
        if (cancelToken?.isCancelled ?? false) {
          throw const AiCancelledException();
        }
        final line = rawLine.trim();
        if (line.isEmpty || !line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload == '[DONE]') break;

        dynamic event;
        try {
          event = jsonDecode(payload);
        } on FormatException {
          // 忽略偶发非 JSON 注释行或心跳包
          continue;
        }
        if (event is! Map) continue;

        final streamError = event['error'];
        if (streamError != null) {
          final msg = _extractErrorValue(streamError) ?? '模型流式返回错误';
          throw _StreamErrorAiGatewayException(
            msg,
            technicalDetail: _truncateDetail(payload),
          );
        }

        final rawUsage = event['usage'];
        if (rawUsage is Map) {
          final parsedUsage = _parseTokenUsage(rawUsage);
          if (parsedUsage != null) {
            usage = parsedUsage;
          }
        }

        final choices = event['choices'];
        if (choices is List && choices.isNotEmpty && choices.first is Map) {
          final firstChoice = choices.first as Map;
          final fr = firstChoice['finish_reason'];
          if (fr is String && fr.trim().isNotEmpty) {
            finishReason = fr.trim();
          }
          final delta = firstChoice['delta'];
          if (delta is Map) {
            final reasoning = delta['reasoning_content'];
            if (reasoning is String && reasoning.isNotEmpty) {
              reasoningBuffer.write(reasoning);
              if (contentBuffer.length +
                      reasoningBuffer.length +
                      totalToolArgsChars >
                  maxStreamContentChars) {
                throw const AiGatewayException('模型返回文本内容过长，已停止解析');
              }
              onOutputActivity?.call();
              onReasoningDelta?.call(reasoning);
            }
            final chunkText = _extractDeltaContentText(delta['content']);
            if (chunkText.isNotEmpty) {
              contentBuffer.write(chunkText);
              if (contentBuffer.length +
                      reasoningBuffer.length +
                      totalToolArgsChars >
                  maxStreamContentChars) {
                throw const AiGatewayException('模型返回文本内容过长，已停止解析');
              }
              onOutputActivity?.call();
              onDelta(chunkText);
            }
            final deltaToolCalls = delta['tool_calls'];
            if (deltaToolCalls is List) {
              for (final rawItem in deltaToolCalls) {
                if (rawItem is! Map) continue;
                final rawIndex = rawItem['index'];
                final slotIndex = rawIndex is int
                    ? rawIndex
                    : (rawIndex is num ? rawIndex.toInt() : 0);
                final incomingId = (rawItem['id'] ?? '').toString().trim();
                final fn = rawItem['function'] is Map
                    ? rawItem['function'] as Map
                    : null;
                final incomingName =
                    (fn?['name'] ?? rawItem['name'] ?? '').toString();
                final incomingArgs =
                    (fn?['arguments'] ?? rawItem['arguments'] ?? '').toString();

                var targetIndex = slotIndex;
                final existing = toolCallAccumulators[targetIndex];
                if (existing != null &&
                    incomingId.isNotEmpty &&
                    existing.id.isNotEmpty &&
                    existing.id != incomingId) {
                  _ToolCallAccumulator? matched;
                  for (final acc in toolCallAccumulators.values) {
                    if (acc.id == incomingId) {
                      matched = acc;
                      break;
                    }
                  }
                  if (matched != null) {
                    targetIndex = matched.orderIndex;
                  } else {
                    var candidate = toolCallAccumulators.keys.reduce(
                          (a, b) => a > b ? a : b,
                        ) +
                        1;
                    if (candidate <= slotIndex) {
                      candidate = slotIndex + 1;
                    }
                    while (toolCallAccumulators.containsKey(candidate)) {
                      candidate++;
                    }
                    targetIndex = candidate;
                  }
                }

                if (!toolCallAccumulators.containsKey(targetIndex) &&
                    incomingId.isEmpty &&
                    incomingName.isEmpty &&
                    incomingArgs.isEmpty) {
                  continue;
                }

                final acc = toolCallAccumulators.putIfAbsent(
                  targetIndex,
                  () => _ToolCallAccumulator(targetIndex),
                );
                if (incomingId.isNotEmpty && acc.id.isEmpty) {
                  acc.id = incomingId;
                }
                // AI-05：支持 OpenAI/DeepSeek SSE 分片下发的 function.name 增量拼接（避免重复全名片段叠加）
                if (incomingName.isNotEmpty) {
                  if (acc.name.isEmpty) {
                    acc.name = incomingName;
                  } else if (incomingName != acc.name) {
                    acc.name += incomingName;
                  }
                }
                if (incomingArgs.isNotEmpty) {
                  acc.args.write(incomingArgs);
                  totalToolArgsChars += incomingArgs.length;
                  if (contentBuffer.length +
                          reasoningBuffer.length +
                          totalToolArgsChars >
                      maxStreamContentChars) {
                    throw const AiGatewayException('模型返回文本内容过长，已停止解析');
                  }
                }
                if (incomingId.isNotEmpty ||
                    incomingName.isNotEmpty ||
                    incomingArgs.isNotEmpty) {
                  onOutputActivity?.call();
                }
              }
            }
          }
        }
      }

      final sortedEntries = toolCallAccumulators.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      // VER-AI-03：仅保留 name 非空的合法工具调用，防止空名残缺调用污染账本
      final toolCalls = <AiToolCall>[
        for (final entry in sortedEntries)
          if (entry.value.name.trim().isNotEmpty)
            AiToolCall(
              id: entry.value.id.isNotEmpty
                  ? entry.value.id
                  : 'call_fallback_${entry.key}',
              name: entry.value.name.trim(),
              argumentsJson: entry.value.args.isEmpty
                  ? '{}'
                  : entry.value.args.toString(),
            ),
      ];

      final finalContent = contentBuffer.toString().trim();
      final finalReasoning = reasoningBuffer.toString().trim();
      if (finalContent.isEmpty && toolCalls.isEmpty) {
        throw AiGatewayException(
          '模型流式返回了空内容',
          technicalDetail: finalReasoning.isNotEmpty
              ? '仅收到思维链内容，未收到正文输出'
              : null,
        );
      }
      return AiCompletionResult(
        content: finalContent,
        reasoningContent: finalReasoning,
        finishReason: finishReason,
        toolCalls: toolCalls,
        usage: usage,
      );
    } on AiCancelledException {
      rethrow;
    } on AiGatewayException {
      rethrow;
    } on FormatException catch (e) {
      throw AiGatewayException(
        '模型流式响应编码异常（UTF-8 解码失败）',
        technicalDetail: _truncateDetail(e.toString()),
      );
    } on TimeoutException {
      throw const AiGatewayException('AI 请求超时，请检查网络或稍后重试');
    } on SocketException catch (e) {
      throw AiGatewayException(
        sanitizeUserErrorMessage(e),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } on HandshakeException catch (e) {
      throw AiGatewayException(
        sanitizeUserErrorMessage(e),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      throw AiGatewayException(
        sanitizeUserErrorMessage(e, fallback: '无法连接 AI 服务，请检查网络设置后重试'),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } finally {
      cancelToken?.removeCancelListener(abort);
      if (ownsClient) client.close();
    }
  }

  Future<http.Response> _postJson(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
    AiCancelToken? cancelToken,
  }) async {
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    void abort() {
      if (ownsClient) client.close();
    }

    cancelToken?.addCancelListener(abort);
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      final response = await client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      if (response.bodyBytes.length > maxResponseBytes) {
        throw const AiGatewayException('模型返回内容过大，已停止解析');
      }
      return response;
    } on AiCancelledException {
      rethrow;
    } on TimeoutException {
      throw const AiGatewayException('AI 请求超时，请检查网络或稍后重试');
    } on SocketException catch (e) {
      throw AiGatewayException(
        sanitizeUserErrorMessage(e),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } on HandshakeException catch (e) {
      throw AiGatewayException(
        sanitizeUserErrorMessage(e),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      throw AiGatewayException(
        sanitizeUserErrorMessage(e, fallback: '无法连接 AI 服务，请检查网络设置后重试'),
        technicalDetail: _truncateDetail(e.toString()),
      );
    } finally {
      cancelToken?.removeCancelListener(abort);
      if (ownsClient) client.close();
    }
  }

  static void _tryCaptureQuotaFromHeaders(Map<String, String> headers) {
    try {
      String? readHeader(String name) {
        for (final entry in headers.entries) {
          if (entry.key.toLowerCase() == name) return entry.value;
        }
        return null;
      }

      final daily = int.tryParse(readHeader('x-daily-quota') ?? '');
      final remaining = int.tryParse(readHeader('x-remaining-quota') ?? '');
      if (daily != null && remaining != null && daily > 0) {
        AiQuotaStore.instance.update(
          dailyQuota: daily,
          remainingQuota: remaining,
        );
      }
    } catch (_) {}
  }

  static void _tryCaptureQuota(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) {
        final daily = decoded['dailyQuota'];
        final remaining = decoded['remainingQuota'];
        if (daily is num && remaining is num) {
          AiQuotaStore.instance.update(
            dailyQuota: daily.toInt(),
            remainingQuota: remaining.toInt(),
          );
        }
      }
    } catch (_) {}
  }

  static Map<String, dynamic> _decodeJsonMap(http.Response response) {
    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw const AiGatewayException('模型返回的响应不是有效 JSON');
    }
    if (decoded is! Map) {
      throw const AiGatewayException('模型返回数据格式异常：响应必须是 JSON 对象');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static AiCompletionResult _extractOpenAiChoiceResult(
    Map<String, dynamic> decoded,
  ) {
    final choices = decoded['choices'] as List?;
    if (choices == null || choices.isEmpty) {
      throw const AiGatewayException('模型返回格式异常：缺少 choices');
    }
    final first = choices.first;
    if (first is! Map || first['message'] is! Map) {
      throw const AiGatewayException('模型返回格式异常：缺少 message');
    }
    final finishReasonRaw = first['finish_reason'];
    final finishReason =
        finishReasonRaw is String && finishReasonRaw.trim().isNotEmpty
            ? finishReasonRaw.trim()
            : null;
    final message = first['message'] as Map;
    final rawReasoning = message['reasoning_content'];
    final reasoningContent = rawReasoning is String ? rawReasoning.trim() : '';
    final toolCalls = _parseToolCallsList(message['tool_calls']);
    final usage = _parseTokenUsage(decoded['usage']);

    final rawContent = message['content'];
    var content = '';
    if (rawContent is String && rawContent.trim().isNotEmpty) {
      content = rawContent.trim();
    } else if (rawContent is List) {
      // 兼容部分多模态协议返回 content 为数组 [{type:'text', text:'...'}]
      content = rawContent
          .map((item) {
            if (item is Map) return item['text']?.toString() ?? '';
            if (item is String) return item;
            return '';
          })
          .join('\n')
          .trim();
    }

    if (content.isEmpty && toolCalls.isEmpty) {
      throw AiGatewayException(
        '模型返回了空内容',
        technicalDetail: reasoningContent.isNotEmpty
            ? '仅收到思维链内容，未收到正文输出'
            : null,
      );
    }

    return AiCompletionResult(
      content: content,
      reasoningContent: reasoningContent,
      finishReason: finishReason,
      toolCalls: toolCalls,
      usage: usage,
    );
  }

  static List<AiToolCall> _parseToolCallsList(dynamic rawToolCalls) {
    if (rawToolCalls is! List) return const [];
    final toolCalls = <AiToolCall>[];
    for (var i = 0; i < rawToolCalls.length; i++) {
      final item = rawToolCalls[i];
      if (item is Map) {
        final rawIndex = item['index'];
        final slotIndex = rawIndex is int
            ? rawIndex
            : (rawIndex is num ? rawIndex.toInt() : toolCalls.length);
        final parsed = AiToolCall.fromJson(Map<String, dynamic>.from(item));
        final trimmedId = parsed.id.trim();
        final trimmedName = parsed.name.trim();
        // VER-AI-03：禁止 name 为空的残缺 tool_call 落库
        if (trimmedName.isNotEmpty) {
          toolCalls.add(
            AiToolCall(
              id: trimmedId.isNotEmpty
                  ? trimmedId
                  : 'call_fallback_$slotIndex',
              name: trimmedName,
              argumentsJson: parsed.argumentsJson,
            ),
          );
        }
      }
    }
    return toolCalls;
  }

  static AiTokenUsage? _parseTokenUsage(dynamic rawUsage) {
    if (rawUsage is! Map) return null;
    int? readInt(dynamic v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v.trim());
      return null;
    }

    final promptTokens = readInt(
      rawUsage['prompt_tokens'] ?? rawUsage['promptTokens'],
    );
    final completionTokens = readInt(
      rawUsage['completion_tokens'] ?? rawUsage['completionTokens'],
    );
    final totalTokens = readInt(
      rawUsage['total_tokens'] ?? rawUsage['totalTokens'],
    );
    if (promptTokens == null &&
        completionTokens == null &&
        totalTokens == null) {
      return null;
    }

    final prompt = promptTokens ?? 0;
    final completion = completionTokens ?? 0;
    final total = totalTokens ?? (prompt + completion);

    int? cacheHit = readInt(
      rawUsage['prompt_cache_hit_tokens'] ?? rawUsage['promptCacheHitTokens'],
    );
    if (cacheHit == null && rawUsage['prompt_tokens_details'] is Map) {
      final details = rawUsage['prompt_tokens_details'] as Map;
      cacheHit = readInt(details['cached_tokens'] ?? details['cachedTokens']);
    }

    int? cacheMiss = readInt(
      rawUsage['prompt_cache_miss_tokens'] ?? rawUsage['promptCacheMissTokens'],
    );
    if (cacheMiss == null && cacheHit != null && prompt > 0) {
      cacheMiss = (prompt - cacheHit).clamp(0, prompt);
    }

    return AiTokenUsage(
      promptTokens: prompt,
      completionTokens: completion,
      totalTokens: total,
      promptCacheHitTokens: cacheHit,
      promptCacheMissTokens: cacheMiss,
    );
  }

  static String _extractDeltaContentText(dynamic rawContent) {
    if (rawContent is String) return rawContent;
    if (rawContent is List) {
      final buf = StringBuffer();
      for (final item in rawContent) {
        if (item is Map) {
          final text = item['text'];
          if (text != null) buf.write(text.toString());
        } else if (item is String) {
          buf.write(item);
        }
      }
      return buf.toString();
    }
    return '';
  }

  static String? _extractErrorValue(dynamic err) {
    if (err is Map && err['message'] is String) {
      final msg = (err['message'] as String).trim();
      if (msg.isNotEmpty) return msg;
    }
    if (err is String && err.trim().isNotEmpty) {
      return err.trim();
    }
    if (err != null) {
      final raw = err.toString().trim();
      if (raw.isNotEmpty) return raw;
    }
    return null;
  }

  static String? _truncateResponseDetail(http.Response response) {
    try {
      final body = utf8.decode(response.bodyBytes, allowMalformed: true).trim();
      return _truncateDetail(body);
    } catch (_) {
      return null;
    }
  }

  static final RegExp _sensitiveDetailRx = RegExp(
    r'(Bearer\s+[A-Za-z0-9\-._~+/]+=*|sk-[A-Za-z0-9_\-]{8,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}|(?:api[_-]?key|token|authorization|secret)\s*[:=]\s*[^\s,;\"\}]+)',
    caseSensitive: false,
  );

  static String? _truncateDetail(String raw, {int maxChars = 500}) {
    // AI-05：落盘 error_detail 前脱敏一切密钥/JWT/Bearer，防止本地明文泄露敏感凭证
    final redacted = raw.replaceAll(_sensitiveDetailRx, '[REDACTED]');
    final normalized = redacted.replaceAll(_whitespaceRx, ' ').trim();
    if (normalized.isEmpty) return null;
    if (normalized.length <= maxChars) return normalized;
    return '${normalized.substring(0, maxChars)}…';
  }

  static String _extractErrorMessage(
    http.Response response, {
    required String fallback,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) {
        final errMsg = _extractErrorValue(decoded['error']);
        if (errMsg != null) return '$fallback：$errMsg';
        if (decoded['message'] is String &&
            (decoded['message'] as String).trim().isNotEmpty) {
          return '$fallback：${(decoded['message'] as String).trim()}';
        }
      }
    } catch (_) {}
    return fallback;
  }

  /// 智能补全用户常填的 Base URL（如 `https://api.deepseek.com` 或 `.../v1` → 自动补 `/chat/completions`）。
  static String normalizeChatCompletionsUrl(String rawUrl) {
    final trimmed = rawUrl.trim().replaceAll(_trailingSlashRx, '');
    if (trimmed.isEmpty) return trimmed;
    final lower = trimmed.toLowerCase();
    if (lower.endsWith('/chat/completions') || lower.endsWith('/completions')) {
      return trimmed;
    }
    return '$trimmed/chat/completions';
  }

  /// 剥离 `<think>` / 孤立 `</think>` 推理块与外层 Markdown 围栏（保留字符串字面量内的嵌套代码块），
  /// 跳过非 JSON 代码块及正文干扰标签（如 `[标签]` / `{注释}`），使用字符串感知的括号平衡扫描提取并校验真实 JSON。
  static String extractJsonPayload(String raw) {
    var text = _stripThinkBlocks(raw);
    if (!text.contains('{') &&
        !text.contains('[') &&
        _thinkTagRx.hasMatch(raw)) {
      text = raw.replaceAll(_thinkTagRx, '').trim();
    }

    final candidates = _collectJsonCandidates(text);
    for (final candidate in candidates) {
      if (candidate.isFencedJson && _canJsonDecode(candidate.sanitized)) {
        return candidate.sanitized;
      }
    }
    for (final candidate in candidates) {
      if (_canJsonDecode(candidate.sanitized)) {
        return candidate.sanitized;
      }
    }
    for (final candidate in candidates) {
      if (candidate.isFencedJson) {
        return candidate.sanitized;
      }
    }
    if (candidates.isNotEmpty) {
      return candidates.first.sanitized;
    }
    return sanitizeJsonCandidate(text);
  }

  static String _stripThinkBlocks(String input) {
    var cleaned = input.replaceAll(_thinkBlockRx, '');

    // 处理孤立闭合标签 `</think>`（模型仅输出思考结束符而省略起始 `<think>` 的情况）
    final closeMatches = _closeThinkRx.allMatches(cleaned).toList();
    if (closeMatches.isNotEmpty) {
      final lastClose = closeMatches.last;
      final trimmedLeft = cleaned.trimLeft();
      var insideTopLevelJson = false;
      if (trimmedLeft.startsWith('{') || trimmedLeft.startsWith('[')) {
        final offset = cleaned.length - trimmedLeft.length;
        final span = _scanBalancedSpan(cleaned, offset);
        if (span != null &&
            span.balanced &&
            span.end > lastClose.start &&
            _canJsonDecode(
              sanitizeJsonCandidate(cleaned.substring(span.start, span.end)),
            )) {
          insideTopLevelJson = true;
        }
      }
      if (!insideTopLevelJson) {
        final afterClose = cleaned.substring(lastClose.end);
        if (afterClose.contains('{') || afterClose.contains('[')) {
          cleaned = afterClose;
        } else {
          cleaned = cleaned.replaceAll(_closeThinkRx, '');
        }
      }
    }

    cleaned = cleaned.replaceAll(_unclosedThinkRx, '');
    return cleaned.trim();
  }

  static List<({String sanitized, bool isFencedJson})> _collectJsonCandidates(
    String text,
  ) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];

    final candidates = <({String sanitized, bool isFencedJson})>[];

    var i = 0;
    while (i < trimmed.length) {
      final ch = trimmed[i];

      // 1. 识别顶层 Markdown 代码块围栏
      if (ch == '`' && trimmed.startsWith('```', i)) {
        final fenceMatch = _openFenceRx.matchAsPrefix(trimmed, i);
        if (fenceMatch != null) {
          final lang = (fenceMatch.group(1) ?? '').trim().toLowerCase();
          var contentStart = fenceMatch.end;
          while (contentStart < trimmed.length &&
              (trimmed[contentStart] == ' ' ||
                  trimmed[contentStart] == '\t' ||
                  trimmed[contentStart] == '\r' ||
                  trimmed[contentStart] == '\n')) {
            contentStart++;
          }

          final isJsonOrPlainFence = lang.isEmpty || lang == 'json';
          if (isJsonOrPlainFence && contentStart < trimmed.length) {
            final firstChar = trimmed[contentStart];
            if (firstChar == '{' || firstChar == '[') {
              final span = _scanBalancedSpan(trimmed, contentStart);
              if (span != null) {
                final rawSlice = span.balanced
                    ? trimmed.substring(span.start, span.end)
                    : trimmed
                        .substring(span.start)
                        .replaceFirst(_trailingFenceRx, '')
                        .trim();
                final sanitized = sanitizeJsonCandidate(rawSlice);
                candidates.add((sanitized: sanitized, isFencedJson: true));
                if (span.balanced) {
                  var nextPos = span.end;
                  while (nextPos < trimmed.length &&
                      (trimmed[nextPos] == ' ' ||
                          trimmed[nextPos] == '\t' ||
                          trimmed[nextPos] == '\r' ||
                          trimmed[nextPos] == '\n')) {
                    nextPos++;
                  }
                  if (trimmed.startsWith('```', nextPos)) {
                    nextPos += 3;
                  }
                  i = nextPos;
                  continue;
                }
                break;
              }
            }
          }

          // 非 JSON 围栏（如 ```python ... ```）或非 JSON 起始：跳至匹配的闭合 ```
          final closeMatch = _closeFenceRx.firstMatch(
            trimmed.substring(fenceMatch.end),
          );
          if (closeMatch != null) {
            i = fenceMatch.end + closeMatch.end;
          } else {
            i = fenceMatch.end;
          }
          continue;
        }
      }

      // 2. 识别顶层裸露 `{...}` 或 `[...]`
      if (ch == '{' || ch == '[') {
        final span = _scanBalancedSpan(trimmed, i);
        if (span != null) {
          final rawSlice = span.balanced
              ? trimmed.substring(span.start, span.end)
              : trimmed
                  .substring(span.start)
                  .replaceFirst(_trailingFenceRx, '')
                  .trim();
          final sanitized = sanitizeJsonCandidate(rawSlice);
          candidates.add((sanitized: sanitized, isFencedJson: false));
          if (span.balanced && _canJsonDecode(sanitized)) {
            i = span.end;
            continue;
          }
        }
      }

      i++;
    }

    return candidates;
  }

  static ({int start, int end, bool balanced})? _scanBalancedSpan(
    String text,
    int start,
  ) {
    if (start < 0 || start >= text.length) return null;
    final open = text[start];
    if (open != '{' && open != '[') return null;

    var inString = false;
    var escaped = false;
    var depth = 0;

    for (var i = start; i < text.length; i++) {
      final ch = text[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }

      if (ch == '"') {
        inString = true;
      } else if (ch == '{' || ch == '[') {
        depth++;
      } else if (ch == '}' || ch == ']') {
        depth--;
        if (depth == 0) {
          return (start: start, end: i + 1, balanced: true);
        }
      }
    }

    return (start: start, end: text.length, balanced: false);
  }

  static bool _canJsonDecode(String candidate) {
    if (candidate.isEmpty) return false;
    try {
      final decoded = jsonDecode(candidate);
      return decoded is Map || decoded is List;
    } on FormatException {
      return false;
    }
  }

  /// 对提取出的 JSON 候选串做安全清洗：
  /// 1. 剔除对象/数组闭合前的多余尾逗号；
  /// 2. 转义字符串字面量内部未转义的真实换行/回车/制表及控制字符；
  /// 3. 将非法单反斜杠转义（如 `\alpha`、`\_`、`\sum`、非 4 位十六进制的 `\u`）补全为 `\\...`，
  ///    同时严格保留合法 JSON 转义（`\"`、`\\`、`\/`、`\\b`、`\\f`、`\\n`、`\\r`、`\\t`、`\uXXXX`）。
  static String sanitizeJsonCandidate(String candidate) {
    final s = candidate.trim();
    if (s.isEmpty) return s;

    final buf = StringBuffer();
    var inString = false;
    var i = 0;

    while (i < s.length) {
      final ch = s[i];
      if (inString) {
        if (ch == '"') {
          inString = false;
          buf.write('"');
          i++;
          continue;
        }
        if (ch == '\\') {
          if (i + 1 >= s.length) {
            buf.write('\\\\');
            i++;
            continue;
          }
          final next = s[i + 1];
          if (next == '"' ||
              next == '\\' ||
              next == '/' ||
              next == 'b' ||
              next == 'f' ||
              next == 'n' ||
              next == 'r' ||
              next == 't') {
            buf.write('\\');
            buf.write(next);
            i += 2;
            continue;
          }
          if (next == 'u') {
            if (i + 5 < s.length &&
                _isHex4(s.substring(i + 2, i + 6))) {
              buf.write(s.substring(i, i + 6));
              i += 6;
              continue;
            }
            buf.write('\\\\u');
            i += 2;
            continue;
          }
          buf.write('\\\\');
          buf.write(next);
          i += 2;
          continue;
        }
        if (ch == '\n') {
          buf.write('\\n');
          i++;
          continue;
        }
        if (ch == '\r') {
          buf.write('\\r');
          i++;
          continue;
        }
        if (ch == '\t') {
          buf.write('\\t');
          i++;
          continue;
        }
        final code = ch.codeUnitAt(0);
        if (code < 0x20) {
          buf.write('\\u${code.toRadixString(16).padLeft(4, '0')}');
          i++;
          continue;
        }
        buf.write(ch);
        i++;
        continue;
      }

      if (ch == '"') {
        inString = true;
        buf.write('"');
        i++;
        continue;
      }
      if (ch == ',') {
        var j = i + 1;
        while (j < s.length &&
            (s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\r')) {
          j++;
        }
        if (j < s.length && (s[j] == '}' || s[j] == ']')) {
          i++;
          continue;
        }
      }
      buf.write(ch);
      i++;
    }

    return buf.toString();
  }

  static bool _isHex4(String s) {
    if (s.length != 4) return false;
    for (var i = 0; i < 4; i++) {
      final c = s.codeUnitAt(i);
      final isDigit = c >= 0x30 && c <= 0x39;
      final isUpper = c >= 0x41 && c <= 0x46;
      final isLower = c >= 0x61 && c <= 0x66;
      if (!isDigit && !isUpper && !isLower) return false;
    }
    return true;
  }

  static Uri validateSecureUri(
    String rawUrl, {
    String label = 'API 地址',
    bool? allowLocalHttp,
  }) {
    final Uri uri;
    try {
      uri = Uri.parse(rawUrl);
    } on FormatException {
      throw AiGatewayException('$label格式无效');
    }
    final host = uri.host.toLowerCase();
    final parsedIp = InternetAddress.tryParse(host);
    // 严格校验精确 localhost 或合法解析的回环 IP，彻底阻断 127.evil.example / 127.0.0.1.nip.io 等绕过（P1-10）
    final isLoopback =
        host == 'localhost' || (parsedIp != null && parsedIp.isLoopback);
    final localHttpAllowed =
        allowLocalHttp ??
        (kDebugMode || (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')));
    final usesHttps = uri.scheme.toLowerCase() == 'https';
    final usesLocalHttp =
        uri.scheme.toLowerCase() == 'http' && isLoopback && localHttpAllowed;
    if (host.isEmpty || (!usesHttps && !usesLocalHttp)) {
      throw AiGatewayException('$label必须使用 HTTPS；仅调试模式下的本机回环地址允许 HTTP');
    }
    if (uri.userInfo.isNotEmpty) {
      throw AiGatewayException('$label中不能包含用户名或密码');
    }
    return uri;
  }
}

class _ToolCallAccumulator {
  _ToolCallAccumulator(this.orderIndex);

  final int orderIndex;
  String id = '';
  String name = '';
  final StringBuffer args = StringBuffer();
}

class _StreamErrorAiGatewayException extends AiGatewayException {
  const _StreamErrorAiGatewayException(
    super.message, {
    super.technicalDetail,
  });
}
