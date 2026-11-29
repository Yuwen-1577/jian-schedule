import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'server_contracts.dart';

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

class AiGatewayException implements Exception {
  const AiGatewayException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 统一 AI 网关实现：
/// - `serverManaged`：走 `<supabaseUrl>/functions/v1/ai-proxy`，DeepSeek Key 仅留服务端，客户端凭 JWT 鉴权计额；
/// - `customApiKey`：直连用户配置的 OpenAI / DeepSeek 兼容接口（自动补全 `/chat/completions`）。
class UnifiedAiGateway implements AiGateway {
  UnifiedAiGateway({
    required this.config,
    http.Client? client,
    this.timeout = defaultTimeout,
  }) : _client = client;

  static const Duration defaultTimeout = Duration(seconds: 60);
  static const int maxResponseBytes = 2 * 1024 * 1024;

  final AiGatewayConfig config;
  final http.Client? _client;
  final Duration timeout;

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    double temperature = 0.2,
  }) async {
    if (config.routeMode == AiRouteMode.serverManaged) {
      return _completeViaServerProxy(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        imageBytes: imageBytes,
        imageMimeType: imageMimeType,
        temperature: temperature,
      );
    }
    return _completeViaCustomKey(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      temperature: temperature,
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

  Future<String> _completeViaServerProxy({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    required double temperature,
  }) async {
    final baseUrl = config.supabaseUrl.trim();
    final token = config.userAccessToken?.trim() ?? '';
    if (baseUrl.isEmpty) {
      throw const AiGatewayException('尚未配置云端服务地址，请先在「设置 → AI 与云同步」配置或切换为自带 API Key');
    }
    if (token.isEmpty) {
      throw const AiGatewayException('使用官方托管 AI 额度需要先登录账号，或切至「自备 API Key」模式');
    }

    final uri = validateSecureUri(
      '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/functions/v1/ai-proxy',
      label: '云端 AI 代理地址',
    );

    final body = <String, dynamic>{
      'systemPrompt': systemPrompt,
      'userPrompt': userPrompt,
      'temperature': temperature,
      if (imageBytes != null && imageBytes.isNotEmpty) ...{
        'imageBase64': base64Encode(imageBytes),
        'imageMimeType': imageMimeType ?? 'image/jpeg',
      },
    };

    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      'Authorization': 'Bearer $token',
      if (config.supabaseAnonKey.trim().isNotEmpty)
        'apikey': config.supabaseAnonKey.trim(),
    };

    final response = await _postJson(uri, headers: headers, body: body);
    if (response.statusCode == 401) {
      throw const AiGatewayException('登录凭证已失效，请重新登录后重试', statusCode: 401);
    }
    if (response.statusCode == 429) {
      throw const AiGatewayException(
        '今日官方免费 AI 额度已用完，明日自动重置，或可切至「自备 API Key」继续使用',
        statusCode: 429,
      );
    }
    if (response.statusCode != 200) {
      throw AiGatewayException(
        _extractErrorMessage(response, fallback: '官方 AI 服务异常（HTTP ${response.statusCode}）'),
        statusCode: response.statusCode,
      );
    }

    final decoded = _decodeJsonMap(response);
    // 兼容 Edge Function 直接返回 {"content": "..."} 或透传 OpenAI choices 格式
    final directContent = decoded['content'];
    if (directContent is String && directContent.trim().isNotEmpty) {
      return directContent.trim();
    }
    return _extractOpenAiChoiceContent(decoded);
  }

  Future<String> _completeViaCustomKey({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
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

    final dynamic userContent;
    if (imageBytes != null && imageBytes.isNotEmpty) {
      final mime = imageMimeType ?? 'image/jpeg';
      userContent = [
        {'type': 'text', 'text': userPrompt},
        {
          'type': 'image_url',
          'image_url': {'url': 'data:$mime;base64,${base64Encode(imageBytes)}'},
        },
      ];
    } else {
      userContent = userPrompt;
    }

    final body = <String, dynamic>{
      'model': model,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userContent},
      ],
      'temperature': temperature,
    };

    final response = await _postJson(
      uri,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Bearer $apiKey',
      },
      body: body,
    );

    if (response.statusCode == 401) {
      throw const AiGatewayException('API Key 无效或已过期，请检查配置', statusCode: 401);
    }
    if (response.statusCode == 429) {
      throw const AiGatewayException('模型服务触发速率限制或余额不足（HTTP 429）', statusCode: 429);
    }
    if (response.statusCode != 200) {
      throw AiGatewayException(
        _extractErrorMessage(response, fallback: '模型请求失败（HTTP ${response.statusCode}）'),
        statusCode: response.statusCode,
      );
    }

    final decoded = _decodeJsonMap(response);
    return _extractOpenAiChoiceContent(decoded);
  }

  Future<http.Response> _postJson(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
  }) async {
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    try {
      final response = await client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
      if (response.bodyBytes.length > maxResponseBytes) {
        throw const AiGatewayException('模型返回内容过大，已停止解析');
      }
      return response;
    } on TimeoutException {
      throw const AiGatewayException('AI 请求超时，请检查网络或稍后重试');
    } on http.ClientException catch (e) {
      throw AiGatewayException('无法连接 AI 服务：${e.message}');
    } finally {
      if (ownsClient) client.close();
    }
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

  static String _extractOpenAiChoiceContent(Map<String, dynamic> decoded) {
    final choices = decoded['choices'] as List?;
    if (choices == null || choices.isEmpty) {
      throw const AiGatewayException('模型返回格式异常：缺少 choices');
    }
    final first = choices.first;
    if (first is! Map || first['message'] is! Map) {
      throw const AiGatewayException('模型返回格式异常：缺少 message');
    }
    final rawContent = (first['message'] as Map)['content'];
    if (rawContent is String && rawContent.trim().isNotEmpty) {
      return rawContent.trim();
    }
    // 兼容部分多模态协议返回 content 为数组 [{type:'text', text:'...'}]
    if (rawContent is List) {
      final joined = rawContent
          .whereType<Map>()
          .map((item) => item['text']?.toString() ?? '')
          .join('\n')
          .trim();
      if (joined.isNotEmpty) return joined;
    }
    throw const AiGatewayException('模型返回了空内容');
  }

  static String _extractErrorMessage(
    http.Response response, {
    required String fallback,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map && err['message'] is String) {
          final msg = (err['message'] as String).trim();
          if (msg.isNotEmpty) return '$fallback：$msg';
        }
        if (err is String && err.trim().isNotEmpty) {
          return '$fallback：${err.trim()}';
        }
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
    final trimmed = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return trimmed;
    final lower = trimmed.toLowerCase();
    if (lower.endsWith('/chat/completions') || lower.endsWith('/completions')) {
      return trimmed;
    }
    return '$trimmed/chat/completions';
  }

  /// 剥离模型偶发输出的 ```json ... ``` 代码块围栏，提取纯净 JSON 文本。
  static String extractJsonPayload(String raw) {
    final trimmed = raw.trim();
    final fenceMatch = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(trimmed);
    if (fenceMatch != null) {
      return fenceMatch.group(1)!.trim();
    }
    // 若模型在 JSON 前后附带了客套语，尝试截取最外层 {...} 或 [...]
    final firstBrace = trimmed.indexOf('{');
    final firstBracket = trimmed.indexOf('[');
    if (firstBrace != -1 &&
        (firstBracket == -1 || firstBrace < firstBracket)) {
      final lastBrace = trimmed.lastIndexOf('}');
      if (lastBrace > firstBrace) {
        return trimmed.substring(firstBrace, lastBrace + 1);
      }
    } else if (firstBracket != -1) {
      final lastBracket = trimmed.lastIndexOf(']');
      if (lastBracket > firstBracket) {
        return trimmed.substring(firstBracket, lastBracket + 1);
      }
    }
    return trimmed;
  }

  static Uri validateSecureUri(String rawUrl, {String label = 'API 地址'}) {
    final Uri uri;
    try {
      uri = Uri.parse(rawUrl);
    } on FormatException {
      throw AiGatewayException('$label格式无效');
    }
    final host = uri.host.toLowerCase();
    final isLoopback =
        host == 'localhost' || host == '::1' || host.startsWith('127.');
    final usesHttps = uri.scheme.toLowerCase() == 'https';
    final usesLocalHttp = uri.scheme.toLowerCase() == 'http' && isLoopback;
    if (host.isEmpty || (!usesHttps && !usesLocalHttp)) {
      throw AiGatewayException('$label必须使用 HTTPS；仅本机 localhost 调试允许 HTTP');
    }
    if (uri.userInfo.isNotEmpty) {
      throw AiGatewayException('$label中不能包含用户名或密码');
    }
    return uri;
  }
}
