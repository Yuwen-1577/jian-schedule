import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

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
/// - `serverManaged`：走 `<supabaseUrl>/functions/v1/ai-proxy`，DeepSeek Key 仅留服务端，客户端凭 JWT 鉴权计额，并透传 `remainingQuota`；
/// - `customApiKey`：直连用户配置的 OpenAI / DeepSeek 兼容接口（自动补全 `/chat/completions`，支持 SSE 流式输出与主动取消）。
class UnifiedAiGateway implements AiGateway {
  UnifiedAiGateway({
    required this.config,
    http.Client? client,
    this.timeout = defaultTimeout,
  }) : _client = client;

  static const Duration defaultTimeout = Duration(seconds: 75);
  static const int maxResponseBytes = 2 * 1024 * 1024;
  static const int maxServerProxyImages = 3;

  final AiGatewayConfig config;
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
    if (cancelToken?.isCancelled ?? false) {
      throw const AiCancelledException();
    }
    final allImages = <AiImagePayload>[
      if (imageBytes != null && imageBytes.isNotEmpty)
        AiImagePayload(
          bytes: imageBytes,
          mimeType: imageMimeType ?? 'image/jpeg',
        ),
      if (extraImages != null)
        ...extraImages.where((img) => img.bytes.isNotEmpty),
    ];

    if (config.routeMode == AiRouteMode.serverManaged) {
      return _completeViaServerProxy(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        images: allImages,
        cancelToken: cancelToken,
        onDelta: onDelta,
        temperature: temperature,
      );
    }
    return _completeViaCustomKey(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      images: allImages,
      cancelToken: cancelToken,
      onDelta: onDelta,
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
    required List<AiImagePayload> images,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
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

    final cappedImages = images.take(maxServerProxyImages).toList();
    final body = <String, dynamic>{
      'requestId': const Uuid().v4(),
      'systemPrompt': systemPrompt,
      'userPrompt': userPrompt,
      'temperature': temperature,
      if (cappedImages.length == 1) ...{
        'imageBase64': base64Encode(cappedImages.first.bytes),
        'imageMimeType': cappedImages.first.mimeType,
      } else if (cappedImages.length > 1) ...{
        'imageBase64': base64Encode(cappedImages.first.bytes),
        'imageMimeType': cappedImages.first.mimeType,
        'imagesBase64': [
          for (final img in cappedImages)
            {
              'base64': base64Encode(img.bytes),
              'mimeType': img.mimeType,
            },
        ],
      },
    };

    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      'Authorization': 'Bearer $token',
      if (config.supabaseAnonKey.trim().isNotEmpty)
        'apikey': config.supabaseAnonKey.trim(),
    };

    final response = await _postJson(
      uri,
      headers: headers,
      body: body,
      cancelToken: cancelToken,
    );
    _tryCaptureQuota(response);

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
    final directContent = decoded['content'];
    if (directContent is String && directContent.trim().isNotEmpty) {
      final result = directContent.trim();
      onDelta?.call(result);
      return result;
    }
    final result = _extractOpenAiChoiceContent(decoded);
    onDelta?.call(result);
    return result;
  }

  Future<String> _completeViaCustomKey({
    required String systemPrompt,
    required String userPrompt,
    required List<AiImagePayload> images,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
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
    if (images.isNotEmpty) {
      userContent = <Map<String, dynamic>>[
        {'type': 'text', 'text': userPrompt},
        for (final img in images)
          {
            'type': 'image_url',
            'image_url': {
              'url': 'data:${img.mimeType};base64,${base64Encode(img.bytes)}',
            },
          },
      ];
    } else {
      userContent = userPrompt;
    }

    final wantsStream = onDelta != null;
    final body = <String, dynamic>{
      'model': model,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userContent},
      ],
      'temperature': temperature,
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
      );
    }

    final response = await _postJson(
      uri,
      headers: headers,
      body: body,
      cancelToken: cancelToken,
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

  Future<String> _postOpenAiStream(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
    AiCancelToken? cancelToken,
    required ValueChanged<String> onDelta,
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
      final contentType = (streamed.headers['content-type'] ?? '').toLowerCase();

      if (streamed.statusCode != 200 || !contentType.contains('text/event-stream')) {
        final full = await http.Response.fromStream(streamed).timeout(timeout);
        if (cancelToken?.isCancelled ?? false) {
          throw const AiCancelledException();
        }
        if (full.statusCode == 401) {
          throw const AiGatewayException('API Key 无效或已过期，请检查配置', statusCode: 401);
        }
        if (full.statusCode == 429) {
          throw const AiGatewayException('模型服务触发速率限制或余额不足（HTTP 429）', statusCode: 429);
        }
        if (full.statusCode != 200) {
          throw AiGatewayException(
            _extractErrorMessage(full, fallback: '模型请求失败（HTTP ${full.statusCode}）'),
            statusCode: full.statusCode,
          );
        }
        final decoded = _decodeJsonMap(full);
        final content = _extractOpenAiChoiceContent(decoded);
        onDelta(content);
        return content;
      }

      final buffer = StringBuffer();
      var totalBytes = 0;
      final lines = streamed.stream
          .map((chunk) {
            if (cancelToken?.isCancelled ?? false) {
              throw const AiCancelledException();
            }
            totalBytes += chunk.length;
            if (totalBytes > maxResponseBytes) {
              throw const AiGatewayException('模型返回内容过大，已停止解析');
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
        try {
          final event = jsonDecode(payload);
          if (event is Map) {
            final choices = event['choices'];
            if (choices is List && choices.isNotEmpty && choices.first is Map) {
              final delta = (choices.first as Map)['delta'];
              if (delta is Map) {
                final text = delta['content'];
                if (text is String && text.isNotEmpty) {
                  buffer.write(text);
                  onDelta(text);
                }
              }
            }
          }
        } catch (_) {
          // 忽略偶发非 JSON 注释行或心跳包
        }
      }

      final finalContent = buffer.toString().trim();
      if (finalContent.isEmpty) {
        throw const AiGatewayException('模型流式返回了空内容');
      }
      return finalContent;
    } on AiCancelledException {
      rethrow;
    } on TimeoutException {
      throw const AiGatewayException('AI 请求超时，请检查网络或稍后重试');
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      throw AiGatewayException('无法连接 AI 服务：${e.message}');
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
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiCancelledException();
      }
      throw AiGatewayException('无法连接 AI 服务：${e.message}');
    } finally {
      cancelToken?.removeCancelListener(abort);
      if (ownsClient) client.close();
    }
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
