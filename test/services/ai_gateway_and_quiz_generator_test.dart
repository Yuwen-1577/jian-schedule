import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:simple_schedule/models/ai/ai_action_plan.dart';
import 'package:simple_schedule/models/time_slot.dart';
import 'package:simple_schedule/models/workspace/quiz_question.dart';
import 'package:simple_schedule/models/workspace/subject.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/ai_orchestrator_service.dart';
import 'package:simple_schedule/services/ai_quiz_generator.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/utils/constants.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingRichGateway implements RichAiGateway {
  _RecordingRichGateway(this.results);

  final List<AiCompletionResult> results;
  final List<
    ({
      AiResponseFormat responseFormat,
      int? maxTokens,
      double temperature,
      bool hasOnDelta,
      String userPrompt,
    })
  >
  calls = [];
  int _index = 0;

  @override
  Future<String> complete({
    required String systemPrompt,
    required String userPrompt,
    List<int>? imageBytes,
    String? imageMimeType,
    List<AiImagePayload>? extraImages,
    AiCancelToken? cancelToken,
    ValueChanged<String>? onDelta,
  }) async {
    final res = await completeRich(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      cancelToken: cancelToken,
      onDelta: onDelta,
    );
    return res.content;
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
    calls.add((
      responseFormat: responseFormat,
      maxTokens: maxTokens,
      temperature: temperature,
      hasOnDelta: onDelta != null,
      userPrompt: userPrompt,
    ));
    final res = results[_index.clamp(0, results.length - 1)];
    _index++;
    if (res.reasoningContent.isNotEmpty) {
      onReasoningDelta?.call(res.reasoningContent);
    }
    onDelta?.call(res.content);
    return res;
  }
}

void main() {
  group('UnifiedAiGateway', () {
    test('normalizes OpenAI / DeepSeek chat completions URLs cleanly', () {
      expect(
        UnifiedAiGateway.normalizeChatCompletionsUrl(
          'https://api.deepseek.com',
        ),
        'https://api.deepseek.com/chat/completions',
      );
      expect(
        UnifiedAiGateway.normalizeChatCompletionsUrl(
          'https://api.deepseek.com/v1/',
        ),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(
        UnifiedAiGateway.normalizeChatCompletionsUrl(
          'https://api.deepseek.com/chat/completions',
        ),
        'https://api.deepseek.com/chat/completions',
      );
    });

    test('rejects insecure non-localhost HTTP URLs', () {
      expect(
        () => UnifiedAiGateway.validateSecureUri('http://api.deepseek.com/v1'),
        throwsA(isA<AiGatewayException>()),
      );
      expect(
        UnifiedAiGateway.validateSecureUri('http://127.0.0.1:8080/v1').host,
        '127.0.0.1',
      );
    });

    test('BYOK mode sends Bearer header, normalized URL and vision payload', () async {
      late http.Request captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '正常'},
                },
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test-123',
          modelName: 'deepseek-chat',
        ),
        client: client,
      );

      final result = await gateway.complete(
        systemPrompt: 'sys',
        userPrompt: 'parse schedule',
        imageBytes: const [1, 2, 3, 4],
        imageMimeType: 'image/png',
      );

      expect(result, '正常');
      expect(
        captured.url.toString(),
        'https://api.deepseek.com/chat/completions',
      );
      expect(captured.headers['Authorization'], 'Bearer sk-test-123');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-chat');
      final messages = body['messages'] as List<dynamic>;
      final userContent = (messages[1] as Map<String, dynamic>)['content'] as List;
      expect(userContent.length, 2);
      expect(
        (userContent[1] as Map)['image_url']['url'],
        startsWith('data:image/png;base64,'),
      );
    });

    test('ServerManaged mode calls Supabase ai-proxy with JWT & maps 429 quota', () async {
      late http.Request captured;
      var statusToReturn = 200;
      final client = MockClient((request) async {
        captured = request;
        if (statusToReturn == 429) {
          return http.Response(
            jsonEncode({'error': 'quota exceeded'}),
            429,
          );
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({'content': '{"questions": []}', 'remainingQuota': 19})),
          200,
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.serverManaged,
          supabaseUrl: 'https://demo.supabase.co/',
          supabaseAnonKey: 'anon-pub-key',
          userAccessToken: 'user-jwt-token',
        ),
        client: client,
      );

      final ok = await gateway.complete(
        systemPrompt: 'sys',
        userPrompt: 'hello',
      );
      expect(ok, '{"questions": []}');
      expect(
        captured.url.toString(),
        'https://demo.supabase.co/functions/v1/ai-proxy',
      );
      expect(captured.headers['Authorization'], 'Bearer user-jwt-token');
      expect(captured.headers['apikey'], 'anon-pub-key');

      statusToReturn = 429;
      await expectLater(
        () => gateway.complete(systemPrompt: 'sys', userPrompt: 'hello'),
        throwsA(
          isA<AiGatewayException>()
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.message, 'message', contains('额度')),
        ),
      );
    });

    test('extractJsonPayload strips markdown fences and surrounding prose', () {
      const fenced = '好的，题目如下：\n```json\n{"questions":[{"stem":"Q1"}]}\n```\n祝考试顺利！';
      expect(
        UnifiedAiGateway.extractJsonPayload(fenced),
        '{"questions":[{"stem":"Q1"}]}',
      );

      const proseWrapped = '输出 JSON：{"courses": []} 完成';
      expect(
        UnifiedAiGateway.extractJsonPayload(proseWrapped),
        '{"courses": []}',
      );
    });

    test(
      'extractJsonPayload handles <think>, nested markdown fences, trailing commas, raw newlines and LaTeX escapes',
      () {
        const raw = r'''
<think>
先思考一下：如果我输出 {"wrong": true} 会不会被误截断？
</think>
好的，下面是结构化 JSON：
```json
{
  "workflowKind": "wrong_quiz_review",
  "summary": "公式 \frac{1}{2} + \alpha + \sum + \_ + \underline{x} 与中文\u4e2d",
  "courseNotes": [
    {
      "subjectName": "数据结构",
      "title": "堆排序复盘",
      "markdown": "# 代码模板
```python
def heapify(arr, n, i):
    return arr
```
重点：时间复杂度 \"O(n)\"\t稳定度\n下一行",
    },
  ],
  "quizTopics": [
    {"subjectName": "数据结构", "chapter": "排序", "focus": "建堆复杂度", "count": 4,},
  ],
}
```
希望这份复盘有帮助！
''';

        final extracted = UnifiedAiGateway.extractJsonPayload(raw);
        final decoded = jsonDecode(extracted) as Map<String, dynamic>;
        expect(decoded['workflowKind'], 'wrong_quiz_review');
        expect(decoded['summary'], contains('中文中'));
        expect(decoded['summary'], contains(r'\alpha'));
        expect(decoded['summary'], contains(r'\sum'));
        expect(decoded['summary'], contains(r'\_'));
        expect(decoded['summary'], contains(r'\underline{x}'));

        final notes = decoded['courseNotes'] as List<dynamic>;
        final md = (notes.first as Map<String, dynamic>)['markdown'] as String;
        expect(md, contains('```python'));
        expect(md, contains('def heapify(arr, n, i):'));
        expect(md, contains('"O(n)"\t稳定度\n下一行'));

        final topics = decoded['quizTopics'] as List<dynamic>;
        expect((topics.first as Map<String, dynamic>)['count'], 4);
      },
    );

    test(
      'extractJsonPayload ignores prose [tag]/{note}, non-json code fences, and orphan </think> preambles',
      () {
        // 1. Prose [tag] / {note} before ```json fence
        const proseTags = r'''
以下是 [错题复盘] 结果（参考 {v3}）：
```json
{"workflowKind": "wrong_quiz_review", "summary": "提取成功"}
```
''';
        expect(
          (jsonDecode(UnifiedAiGateway.extractJsonPayload(proseTags)) as Map)['summary'],
          '提取成功',
        );

        // 2. Non-JSON ```python block with braces before ```json block
        const multiFence = r'''
示例：
```python
def f():
    return {"not_the_plan": True}
```
真实输出：
```json
{"workflowKind": "wrong_quiz_review", "summary": "真实 JSON"}
```
''';
        expect(
          (jsonDecode(UnifiedAiGateway.extractJsonPayload(multiFence)) as Map)['summary'],
          '真实 JSON',
        );

        // 3. Orphan </think> without opening <think>
        const orphanCloseThink = '''
思考 {"draft": true}
</think>
{"workflowKind": "wrong_quiz_review", "summary": "正文结果"}
''';
        expect(
          (jsonDecode(UnifiedAiGateway.extractJsonPayload(orphanCloseThink)) as Map)['summary'],
          '正文结果',
        );

        // 4. Unfenced JSON containing ```json and </think> inside string literal
        const innerFencesUnfenced = r'''
{"workflowKind": "notes_to_quiz", "courseNotes": [{"markdown": "示例：\n```json\n{\"inner\": 1}\n```\n与 </think> 标签"}]}
''';
        final decodedInner =
            jsonDecode(UnifiedAiGateway.extractJsonPayload(innerFencesUnfenced))
                as Map<String, dynamic>;
        expect(decodedInner['workflowKind'], 'notes_to_quiz');
        expect((decodedInner['courseNotes'] as List).length, 1);
      },
    );

    test(
      'completeRich sends response_format and max_tokens, and falls back on HTTP 400 rejecting response_format',
      () async {
        final sentBodies = <Map<String, dynamic>>[];
        var attempt = 0;
        final client = MockClient((request) async {
          attempt++;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          sentBodies.add(body);
          if (attempt == 1) {
            return http.Response(
              jsonEncode({
                'error': {'message': 'Unknown parameter: response_format json_object'},
              }),
              400,
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'finish_reason': 'stop',
                    'message': {'content': '{"summary":"recovered"}'},
                  },
                ],
              }),
            ),
            200,
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-123',
            modelName: 'deepseek-flash',
          ),
          client: client,
        );

        final result = await gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          history: const [
            AiChatTurn(role: 'user', content: 'hi'),
            AiChatTurn(role: 'assistant', content: 'hello'),
          ],
          responseFormat: AiResponseFormat.jsonObject,
        );

        expect(attempt, 2);
        expect(sentBodies[0]['response_format'], {'type': 'json_object'});
        expect(sentBodies[0]['max_tokens'], 8192);
        expect((sentBodies[0]['messages'] as List).length, 4);
        expect(sentBodies[1].containsKey('response_format'), isFalse);
        expect(sentBodies[1]['max_tokens'], 8192);
        expect(result.content, '{"summary":"recovered"}');
        expect(result.finishReason, 'stop');
      },
    );

    test(
      'serverManaged completeRich passes optional responseFormat and maxTokens',
      () async {
        late Map<String, dynamic> capturedBody;
        final client = MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response.bytes(
            utf8.encode(jsonEncode({'content': '{"ok":true}'})),
            200,
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.serverManaged,
            supabaseUrl: 'https://demo.supabase.co',
            supabaseAnonKey: 'anon-key',
            userAccessToken: 'jwt-token',
          ),
          client: client,
        );

        final res = await gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          responseFormat: AiResponseFormat.jsonObject,
          maxTokens: 8192,
        );
        expect(res.content, '{"ok":true}');
        expect(capturedBody['responseFormat'], 'json_object');
        expect(capturedBody['maxTokens'], 8192);
      },
    );

    test(
      'SSE stream separates reasoning_content, handles list parts, captures finish_reason and handles non-[DONE] EOF',
      () async {
        final sseBody = [
          'data: {"choices":[{"delta":{"reasoning_content":"先分析错题"}}]}\n',
          'data: {"choices":[{"delta":{"content":[{"type":"text","text":"{\\"summary\\":"}]}}]}\n',
          'data: {"choices":[{"delta":{"content":"\\"被截断"},"finish_reason":"length"}]}\n',
        ].join('\n');

        final client = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream.value(utf8.encode(sseBody)),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-123',
            modelName: 'deepseek-flash',
          ),
          client: client,
        );

        final contentChunks = <String>[];
        final reasoningChunks = <String>[];
        final res = await gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          responseFormat: AiResponseFormat.jsonObject,
          onDelta: contentChunks.add,
          onReasoningDelta: reasoningChunks.add,
        );

        expect(reasoningChunks, ['先分析错题']);
        expect(contentChunks.join(), '{"summary":"被截断');
        expect(res.reasoningContent, '先分析错题');
        expect(res.content, '{"summary":"被截断');
        expect(res.finishReason, 'length');
      },
    );

    test('SSE stream surfaces mid-stream error event as AiGatewayException', () async {
      final sseBody = [
        'data: {"choices":[{"delta":{"content":"{\\"a\\":"}}]}\n',
        'data: {"error":{"message":"context length exceeded"}}\n',
      ].join('\n');

      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream.value(utf8.encode(sseBody)),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test-123',
          modelName: 'deepseek-flash',
        ),
        client: client,
      );

      await expectLater(
        () => gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          onDelta: (_) {},
        ),
        throwsA(
          isA<AiGatewayException>().having(
            (e) => e.message,
            'message',
            contains('context length exceeded'),
          ),
        ),
      );
    });

    test('SSE stream maps malformed UTF-8 bytes to AiGatewayException', () async {
      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream.fromIterable([
            utf8.encode('data: {"choices":[{"delta":{"content":"hi"}}]}\n\n'),
            <int>[0xFF, 0xFE, 0xFD],
          ]),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test-123',
          modelName: 'deepseek-flash',
        ),
        client: client,
      );

      await expectLater(
        () => gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          onDelta: (_) {},
        ),
        throwsA(
          isA<AiGatewayException>()
              .having((e) => e.message, 'message', contains('编码异常'))
              .having((e) => e.technicalDetail, 'technicalDetail', isNotNull),
        ),
      );
    });

    test(
      'SSE stream tolerates >2MB raw SSE envelope bytes when decoded content stays within memory budget',
      () async {
        // 模拟带思维链的长 SSE 流：每帧 ~380B 信封，7000 帧约 2.66MB 原始流量，但解包后仅 7KB 正文
        const envelopePrefix =
            'data: {"id":"chatcmpl-long-1234567890abcdef","object":"chat.completion.chunk",'
            '"created":1765000000,"model":"deepseek-flash","system_fingerprint":"fp_abcdef1234567890",'
            '"choices":[{"index":0,"delta":{"reasoning_content":"思"},"logprobs":null,"finish_reason":null}]}\n\n';
        final chunkBytes = utf8.encode(envelopePrefix);
        final count = (2300 * 1024 / chunkBytes.length).ceil(); // > 2.2 MB

        final client = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              for (int i = 0; i < count; i++) chunkBytes,
              utf8.encode(
                'data: {"choices":[{"delta":{"content":"最终回答完成"},"finish_reason":"stop"}]}\n\n',
              ),
              utf8.encode('data: [DONE]\n\n'),
            ]),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-123',
            modelName: 'deepseek-flash',
          ),
          client: client,
        );

        final res = await gateway.completeRich(
          systemPrompt: 'sys',
          userPrompt: 'usr',
          onDelta: (_) {},
        );
        expect(res.content, '最终回答完成');
        expect(res.reasoningContent.length, count);
      },
    );
  });

  group('UnifiedAiGateway AgentAiGateway (M1)', () {
    const sampleTool = AiToolDefinition(
      name: 'query_schedule',
      description: '查询课表',
      parameters: {
        'type': 'object',
        'properties': {
          'scope': {'type': 'string'},
        },
        'required': ['scope'],
      },
    );

    test('AiToolCall toJson, fromJson and strict tryDecodeArguments', () {
      final flat = AiToolCall.fromJson(const {
        'id': 'call_1',
        'name': 'query_schedule',
        'arguments': '{"scope":"week"}',
      });
      expect(flat.id, 'call_1');
      expect(flat.name, 'query_schedule');
      expect(flat.tryDecodeArguments(), {'scope': 'week'});
      expect(flat.toJson(), {
        'id': 'call_1',
        'name': 'query_schedule',
        'arguments': '{"scope":"week"}',
      });

      final nested = AiToolCall.fromJson(const {
        'id': 'call_2',
        'type': 'function',
        'function': {
          'name': 'query_tasks',
          'arguments': '{"scope":"upcoming"}',
        },
      });
      expect(nested.name, 'query_tasks');
      expect(nested.tryDecodeArguments(), {'scope': 'upcoming'});

      // Truncated / non-Map JSON must strictly return null (never {})
      expect(
        const AiToolCall(
          id: 'c1',
          name: 't',
          argumentsJson: '{"scope":',
        ).tryDecodeArguments(),
        isNull,
      );
      expect(
        const AiToolCall(
          id: 'c2',
          name: 't',
          argumentsJson: '[1, 2, 3]',
        ).tryDecodeArguments(),
        isNull,
      );
      expect(
        const AiToolCall(
          id: 'c3',
          name: 't',
          argumentsJson: '"just a string"',
        ).tryDecodeArguments(),
        isNull,
      );
    });

    test(
      'BYOK completeAgentTurn maps messages directly without duplicating userPrompt and injects tools',
      () async {
        late Map<String, dynamic> capturedBody;
        final client = MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'finish_reason': 'stop',
                    'message': {'content': '本周共 3 节课'},
                  },
                ],
                'usage': {
                  'prompt_tokens': 500,
                  'completion_tokens': 25,
                  'total_tokens': 525,
                  'prompt_tokens_details': {'cached_tokens': 300},
                },
              }),
            ),
            200,
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-agent',
            modelName: 'deepseek-chat',
          ),
          client: client,
        );

        final res = await gateway.completeAgentTurn(
          messages: const [
            AiChatTurn(role: 'system', content: 'fixed system prompt'),
            AiChatTurn(
              role: 'user',
              content: '查下本周课表',
              images: [AiImagePayload(bytes: [1, 2, 3], mimeType: 'image/png')],
            ),
            AiChatTurn(
              role: 'assistant',
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'call_1',
                  name: 'query_schedule',
                  argumentsJson: '{"scope":"week"}',
                ),
              ],
            ),
            AiChatTurn(
              role: 'tool',
              toolCallId: 'call_1',
              name: 'query_schedule',
              content: '{"courses":[]}',
            ),
          ],
          tools: const [sampleTool],
          toolChoice: 'none',
        );

        final msgs = capturedBody['messages'] as List<dynamic>;
        expect(msgs.length, 4);
        expect((msgs[0] as Map)['role'], 'system');
        expect((msgs[1] as Map)['content'], isA<List>());
        expect((msgs[2] as Map)['role'], 'assistant');
        expect((msgs[2] as Map)['content'], isNull);
        expect(((msgs[2] as Map)['tool_calls'] as List).length, 1);
        expect((msgs[3] as Map)['role'], 'tool');
        expect((msgs[3] as Map)['tool_call_id'], 'call_1');
        expect((capturedBody['tools'] as List).length, 1);
        expect(capturedBody['tool_choice'], 'none');

        expect(res.content, '本周共 3 节课');
        expect(res.usage?.totalTokens, 525);
        expect(res.usage?.promptCacheHitTokens, 300);
        expect(res.usage?.promptCacheMissTokens, 200);
      },
    );

    test(
      'BYOK SSE stream assembles split, out-of-order, missing-index, colliding and fallback tool_calls, and captures trailing usage after finish_reason',
      () async {
        late Map<String, dynamic> capturedBody;
        final sseBody = [
          // index 1 arrives before index 0
          'data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"query_tasks","arguments":"{\\"scope\\":"}}]}}]}\n',
          // missing index -> defaults to 0, missing id -> fallback call_fallback_0 on slot 0? Let's test explicit index 0 with id then collision!
          'data: {"choices":[{"delta":{"tool_calls":[{"id":"call_a","function":{"name":"query_schedule","arguments":"{\\"scope\\":"}}]}}]}\n',
          // follow-up chunk on index 1 omits id & name (must preserve first non-empty!)
          'data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"","function":{"name":"","arguments":"\\"upcoming\\"}"}}]}}]}\n',
          // follow-up chunk on index 0 completes args
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"week\\"}"}}]}}]}\n',
          // collision on index 0 with a DIFFERENT non-empty id & empty id fallback on index 3
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_c","function":{"name":"query_study_data","arguments":"{\\"dataType\\":\\"summary\\"}"}},{"index":3,"function":{"name":"no_id_tool","arguments":""}}]}}]}\n',
          // finish_reason arrives BEFORE trailing usage frame!
          'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n',
          // trailing usage chunk with choices: []
          'data: {"choices":[],"usage":{"prompt_tokens":800,"completion_tokens":60,"total_tokens":860,"prompt_cache_hit_tokens":512,"prompt_cache_miss_tokens":288}}\n',
          'data: [DONE]\n',
        ].join('\n');

        final client = MockClient.streaming((request, bodyStream) async {
          final bodyText = await bodyStream.bytesToString();
          capturedBody = jsonDecode(bodyText) as Map<String, dynamic>;
          return http.StreamedResponse(
            Stream.value(utf8.encode(sseBody)),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-agent',
            modelName: 'deepseek-chat',
          ),
          client: client,
        );

        final deltas = <String>[];
        final res = await gateway.completeAgentTurn(
          messages: const [AiChatTurn(role: 'user', content: '帮我查一下')],
          tools: const [sampleTool],
          onDelta: deltas.add,
        );

        expect(capturedBody['stream'], isTrue);
        expect(capturedBody['stream_options'], {'include_usage': true});
        expect(capturedBody['tool_choice'], 'auto');

        // Empty content allowed when toolCalls is non-empty, and onDelta('') is skipped
        expect(res.content, isEmpty);
        expect(deltas, isEmpty);
        expect(res.finishReason, 'tool_calls');

        // Sorted numerically: 0 (call_a), 1 (call_b), 2 (collision call_c), 3 (call_fallback_3)
        expect(res.toolCalls.length, 4);
        expect(res.toolCalls[0].id, 'call_a');
        expect(res.toolCalls[0].name, 'query_schedule');
        expect(res.toolCalls[0].argumentsJson, '{"scope":"week"}');

        expect(res.toolCalls[1].id, 'call_b');
        expect(res.toolCalls[1].name, 'query_tasks');
        expect(res.toolCalls[1].argumentsJson, '{"scope":"upcoming"}');

        expect(res.toolCalls[2].id, 'call_c');
        expect(res.toolCalls[2].name, 'query_study_data');
        expect(res.toolCalls[2].argumentsJson, '{"dataType":"summary"}');

        expect(res.toolCalls[3].id, 'call_fallback_3');
        expect(res.toolCalls[3].name, 'no_id_tool');
        expect(res.toolCalls[3].argumentsJson, '{}');

        expect(res.usage?.promptTokens, 800);
        expect(res.usage?.completionTokens, 60);
        expect(res.usage?.totalTokens, 860);
        expect(res.usage?.promptCacheHitTokens, 512);
        expect(res.usage?.promptCacheMissTokens, 288);
      },
    );

    test(
      'BYOK completeAgentTurn falls back independently on stream_options and response_format only when !hasEmittedAnyOutput',
      () async {
        final sentBodies = <Map<String, dynamic>>[];
        var attempt = 0;
        final client = MockClient.streaming((request, bodyStream) async {
          attempt++;
          final bodyText = await bodyStream.bytesToString();
          sentBodies.add(jsonDecode(bodyText) as Map<String, dynamic>);

          if (attempt == 1) {
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'error': {
                      'message': 'Unsupported parameter: stream_options include_usage',
                    },
                  }),
                ),
              ),
              400,
              headers: {'content-type': 'application/json'},
            );
          }
          if (attempt == 2) {
            // Pre-output SSE stream error mentioning response_format
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  'data: {"error":{"message":"json_object response_format not supported"}}\n',
                ),
              ),
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                'data: {"choices":[{"delta":{"content":"{\\"ok\\":true}"},"finish_reason":"stop"}]}\ndata: [DONE]\n',
              ),
            ),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-agent',
            modelName: 'deepseek-chat',
          ),
          client: client,
        );

        final res = await gateway.completeAgentTurn(
          messages: const [AiChatTurn(role: 'user', content: 'hi')],
          responseFormat: AiResponseFormat.jsonObject,
          onDelta: (_) {},
        );

        expect(attempt, 3);
        expect(sentBodies[0].containsKey('stream_options'), isTrue);
        expect(sentBodies[0].containsKey('response_format'), isTrue);
        expect(sentBodies[1].containsKey('stream_options'), isFalse);
        expect(sentBodies[1].containsKey('response_format'), isTrue);
        expect(sentBodies[2].containsKey('stream_options'), isFalse);
        expect(sentBodies[2].containsKey('response_format'), isFalse);
        expect(res.content, '{"ok":true}');

        // Now verify it does NOT retry if output (e.g. toolCalls or content) was already emitted!
        var midStreamAttempts = 0;
        final noRetryClient = MockClient.streaming((request, bodyStream) async {
          midStreamAttempts++;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"query_schedule","arguments":"{"}}]}}]}\n'
                'data: {"error":{"message":"response_format failed mid-stream"}}\n',
              ),
            ),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        });

        final noRetryGateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-agent',
            modelName: 'deepseek-chat',
          ),
          client: noRetryClient,
        );

        await expectLater(
          () => noRetryGateway.completeAgentTurn(
            messages: const [AiChatTurn(role: 'user', content: 'hi')],
            responseFormat: AiResponseFormat.jsonObject,
            onDelta: (_) {},
          ),
          throwsA(isA<AiGatewayException>()),
        );
        expect(midStreamAttempts, 1);
      },
    );

    test(
      'BYOK non-SSE JSON fallback parses toolCalls and usage and skips empty onDelta',
      () async {
        final client = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {
                      'finish_reason': 'tool_calls',
                      'message': {
                        'content': null,
                        'reasoning_content': '需要查待办',
                        'tool_calls': [
                          {
                            'id': 'call_99',
                            'type': 'function',
                            'function': {
                              'name': 'query_tasks',
                              'arguments': '{"scope":"upcoming"}',
                            },
                          },
                        ],
                      },
                    },
                  ],
                  'usage': {
                    'prompt_tokens': 100,
                    'completion_tokens': 20,
                    'total_tokens': 120,
                  },
                }),
              ),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.customApiKey,
            apiUrl: 'https://api.deepseek.com',
            apiKey: 'sk-test-agent',
            modelName: 'deepseek-chat',
          ),
          client: client,
        );

        final deltas = <String>[];
        final reasoning = <String>[];
        final res = await gateway.completeAgentTurn(
          messages: const [AiChatTurn(role: 'user', content: '查待办')],
          tools: const [sampleTool],
          onDelta: deltas.add,
          onReasoningDelta: reasoning.add,
        );

        expect(deltas, isEmpty);
        expect(reasoning, ['需要查待办']);
        expect(res.content, isEmpty);
        expect(res.toolCalls.length, 1);
        expect(res.toolCalls.first.id, 'call_99');
        expect(res.usage?.totalTokens, 120);
      },
    );

    test(
      'ServerManaged completeAgentTurn sends unique requestId, v2 payload and parses toolCalls, usage & quota',
      () async {
        final capturedBodies = <Map<String, dynamic>>[];
        var callIndex = 0;
        final client = MockClient((request) async {
          capturedBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          callIndex++;
          if (callIndex == 1) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'content': '',
                  'reasoningContent': '先查询课表',
                  'toolCalls': [
                    {
                      'id': 'call_srv_1',
                      'name': 'query_schedule',
                      'arguments': '{"scope":"today"}',
                    },
                  ],
                  'finishReason': 'tool_calls',
                  'usage': {
                    'promptTokens': 300,
                    'completionTokens': 30,
                    'totalTokens': 330,
                    'promptCacheHitTokens': 200,
                    'promptCacheMissTokens': 100,
                  },
                  'dailyQuota': 20,
                  'remainingQuota': 18,
                }),
              ),
              200,
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'content': '今天有高数课。',
                'reasoningContent': '',
                'toolCalls': [],
                'finishReason': 'stop',
                'usage': {
                  'promptTokens': 420,
                  'completionTokens': 15,
                  'totalTokens': 435,
                },
                'dailyQuota': 20,
                'remainingQuota': 17,
              }),
            ),
            200,
          );
        });

        final gateway = UnifiedAiGateway(
          config: const AiGatewayConfig(
            routeMode: AiRouteMode.serverManaged,
            supabaseUrl: 'https://demo.supabase.co',
            supabaseAnonKey: 'anon-key',
            userAccessToken: 'jwt-token',
          ),
          client: client,
        );

        final deltas1 = <String>[];
        final reasoning1 = <String>[];
        final res1 = await gateway.completeAgentTurn(
          messages: const [AiChatTurn(role: 'user', content: '今天有什么课')],
          tools: const [sampleTool],
          toolChoice: 'auto',
          responseFormat: AiResponseFormat.jsonObject,
          maxTokens: 2048,
          onDelta: deltas1.add,
          onReasoningDelta: reasoning1.add,
        );

        expect(deltas1, isEmpty);
        expect(reasoning1, ['先查询课表']);
        expect(res1.toolCalls.length, 1);
        expect(res1.toolCalls.first.id, 'call_srv_1');
        expect(res1.usage?.totalTokens, 330);
        expect(res1.usage?.promptCacheHitTokens, 200);
        expect(AiQuotaStore.instance.quota.value?.remainingQuota, 18);

        expect(capturedBodies[0]['tools'], isA<List>());
        expect(capturedBodies[0]['toolChoice'], 'auto');
        expect(capturedBodies[0]['responseFormat'], 'json_object');
        expect(capturedBodies[0]['maxTokens'], 2048);

        final deltas2 = <String>[];
        final res2 = await gateway.completeAgentTurn(
          messages: const [
            AiChatTurn(role: 'user', content: '今天有什么课'),
            AiChatTurn(
              role: 'assistant',
              content: '',
              toolCalls: [
                AiToolCall(
                  id: 'call_srv_1',
                  name: 'query_schedule',
                  argumentsJson: '{"scope":"today"}',
                ),
              ],
            ),
            AiChatTurn(
              role: 'tool',
              toolCallId: 'call_srv_1',
              content: '{"courses":[{"name":"高数"}]}',
            ),
          ],
          tools: const [sampleTool],
          onDelta: deltas2.add,
        );

        expect(deltas2, ['今天有高数课。']);
        expect(res2.content, '今天有高数课。');
        expect(AiQuotaStore.instance.quota.value?.remainingQuota, 17);
        // Each call generates a fresh UUID requestId
        expect(
          capturedBodies[0]['requestId'],
          isNot(capturedBodies[1]['requestId']),
        );
      },
    );
  });

  group('AiOrchestratorService R2 hardening & strict-JSON recovery', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    Future<DatabaseService> openMemoryDb() async {
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: (db) async => db.execute('PRAGMA foreign_keys = ON'),
          onCreate: (db, _) async {
            await WorkspaceDatabaseSchema.createV5Tables(db);
            await WorkspaceDatabaseSchema.seedDefaultWorkspace(db);
          },
        ),
      );
      addTearDown(raw.close);
      return DatabaseService.withDatabase(raw);
    }

    test(
      'performs non-streaming strict-JSON repair retry on truncated wrongQuizReview response and succeeds',
      () async {
        final db = await openMemoryDb();
        final subj = Subject(
          id: 'sub-math',
          semesterId: defaultSetId,
          name: '高等数学',
          colorValue: presetColors[0],
        );
        await db.upsertSubject(subj);
        final wrongQ = QuizQuestion(
          id: 'q-math-1',
          subjectId: subj.id,
          chapter: '极限与连续',
          kind: QuizQuestionKind.single,
          stem: '当 x -> 0 时，sin(x)/x 的极限是？',
          options: const {'A': '1', 'B': '0', 'C': '∞', 'D': '不存在'},
          answer: 'A',
        );
        await db.insertQuizQuestions([wrongQ]);
        await db.recordQuizAttempt(questionId: wrongQ.id, correct: false);

        final gateway = _RecordingRichGateway([
          // Attempt 1 (Step A): truncated under deepseek-flash (finish_reason = 'length')
          const AiCompletionResult(
            content: '{"workflowKind":"wrong_quiz_review","summary":"错题复盘',
            finishReason: 'length',
          ),
          // Attempt 2 (Step A repair): non-streaming strict JSON with quizTopics
          AiCompletionResult(
            content: jsonEncode({
              'workflowKind': 'wrong_quiz_review',
              'summary': '已生成高数错题复盘计划',
              'courseNotes': [
                {
                  'subjectName': '高等数学',
                  'title': '极限易错点复盘',
                  'markdown': '# 重要极限\n记住等价无穷小与洛必达法则适用条件。',
                },
              ],
              'taskEvents': [
                {
                  'subjectName': '高等数学',
                  'kind': 'ddl',
                  'title': '高数错题复盘练习',
                  'dueAt': '2026-11-28 20:00',
                },
              ],
              'quizTopics': [
                {
                  'subjectName': '高等数学',
                  'chapter': '极限与连续',
                  'focus': '重要极限变式',
                  'count': 2,
                },
              ],
            }),
            finishReason: 'stop',
          ),
          // Attempt 3 (Step B quiz generator): returns generated quiz
          AiCompletionResult(
            content: jsonEncode({
              'questions': [
                {
                  'chapter': '极限与连续',
                  'kind': 'single',
                  'stem': '当 x -> 0 时，(1 - cos x) / x^2 的极限是？',
                  'options': {'A': '1/2', 'B': '1', 'C': '0', 'D': '2'},
                  'answer': 'A',
                  'explanation': '1 - cos x ~ x^2 / 2。',
                },
              ],
            }),
            finishReason: 'stop',
          ),
        ]);

        final stages = <String>[];
        final orchestrator = AiOrchestratorService(gateway: gateway, db: db);
        final plan = await orchestrator.analyzeAndPlan(
          request: const AiOrchestrationRequest(
            prompt: '帮我制定错题复盘计划',
            workflowHint: AiWorkflowKind.wrongQuizReview,
            generateQuizzes: true,
            quizCount: 4,
          ),
          context: AiContextSnapshot(
            semesterId: defaultSetId,
            semesterName: '2026秋',
            semesterStart: DateTime(2026, 9, 7),
            timeSlots: defaultTimeSlots,
            subjects: [subj],
            courses: const [],
            pendingTasks: const [],
            now: DateTime(2026, 11, 20),
          ),
          onStageChanged: stages.add,
          onStreamDelta: (_) {},
        );

        expect(stages, contains('正在修复并校验 AI 规划结构…'));
        expect(gateway.calls.length, 3);
        expect(gateway.calls[0].responseFormat, AiResponseFormat.jsonObject);
        expect(gateway.calls[0].maxTokens, 8192);
        expect(gateway.calls[0].hasOnDelta, isTrue);
        expect(gateway.calls[0].userPrompt, contains('quizTopics'));

        // Repair call must be non-streaming, temperature 0, strict JSON
        expect(gateway.calls[1].responseFormat, AiResponseFormat.jsonObject);
        expect(gateway.calls[1].temperature, 0);
        expect(gateway.calls[1].hasOnDelta, isFalse);

        expect(plan.workflowKind, AiWorkflowKind.wrongQuizReview);
        expect(plan.courseNotes.length, 1);
        expect(plan.taskEvents.length, 1);
        expect(plan.quizQuestions.length, 1);
      },
    );

    test(
      'differentiates length truncation from malformed JSON when strict-JSON recovery also fails',
      () async {
        final db = await openMemoryDb();
        final ctx = AiContextSnapshot(
          semesterId: defaultSetId,
          semesterName: '2026秋',
          semesterStart: DateTime(2026, 9, 7),
          timeSlots: defaultTimeSlots,
          subjects: const [],
          courses: const [],
          pendingTasks: const [],
          now: DateTime(2026, 11, 20),
        );

        final truncatedGateway = _RecordingRichGateway([
          const AiCompletionResult(content: '{"summary":"cut', finishReason: 'length'),
          const AiCompletionResult(content: '{"summary":"still cut', finishReason: 'length'),
        ]);
        await expectLater(
          () => AiOrchestratorService(gateway: truncatedGateway, db: db).analyzeAndPlan(
            request: const AiOrchestrationRequest(
              prompt: '复盘错题',
              generateQuizzes: false,
            ),
            context: ctx,
          ),
          throwsA(
            isA<AiGatewayException>()
                .having((e) => e.message, 'message', contains('超出长度上限被截断'))
                .having((e) => e.technicalDetail, 'technicalDetail', contains('finish_reason=length')),
          ),
        );

        final malformedGateway = _RecordingRichGateway([
          const AiCompletionResult(content: 'not json at all', finishReason: 'stop'),
          const AiCompletionResult(content: 'still invalid', finishReason: 'stop'),
        ]);
        await expectLater(
          () => AiOrchestratorService(gateway: malformedGateway, db: db).analyzeAndPlan(
            request: const AiOrchestrationRequest(
              prompt: '复盘错题',
              generateQuizzes: false,
            ),
            context: ctx,
          ),
          throwsA(
            isA<AiGatewayException>()
                .having((e) => e.message, 'message', contains('不是有效 JSON'))
                .having((e) => e.technicalDetail, 'technicalDetail', isNotNull),
          ),
        );
      },
    );
  });

  group('AiQuizGenerator', () {
    test('generates & normalizes single, multi, judge, flashcard from Markdown', () async {
      final client = MockClient((_) async {
        const modelJson = '''
```json
{
  "questions": [
    {
      "chapter": "第4章 树",
      "kind": "single",
      "stem": "二叉搜索树的中序遍历结果有什么性质？",
      "options": {"a": "递增有序", "b": "递减有序", "c": "完全随机", "d": "层次有序"},
      "answer": " a ",
      "explanation": "左 < 根 < 右。"
    },
    {
      "chapter": "第4章 树",
      "kind": "multi",
      "stem": "以下哪些属于平衡树？",
      "options": {"A": "AVL 树", "B": "红黑树", "C": "普通链表", "D": "B+ 树"},
      "answer": "d, a, b",
      "explanation": "AVL、红黑树与 B+ 树均维持平衡。"
    },
    {
      "kind": "judge",
      "stem": "哈夫曼树中不存在度为 1 的结点。",
      "answer": "正确",
      "explanation": "每次合并两棵子树，故只有度 0 和度 2。"
    },
    {
      "kind": "flashcard",
      "stem": "简述 KMP 算法中 next 数组的含义",
      "options": {},
      "answer": "记录模式串当前位置之前最长相等前后缀的长度。"
    },
    {
      "kind": "single",
      "stem": "缺少选项的客观题自动降级为闪卡",
      "options": {},
      "answer": "降级答案"
    }
  ]
}
```
''';
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': modelJson},
                },
              ],
            }),
          ),
          200,
        );
      });

      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
          modelName: 'deepseek-chat',
        ),
        client: client,
      );

      final questions = await AiQuizGenerator.generateFromMarkdown(
        gateway: gateway,
        subjectId: 'subj-ds',
        subjectName: '数据结构与算法',
        chapterHint: '树与字符串',
        count: 5,
        markdownSource: '# 树与二叉树\n- BST 中序有序\n- AVL/红黑树平衡\n- KMP next 数组',
      );

      expect(questions.length, 5);

      expect(questions[0].kind, QuizQuestionKind.single);
      expect(questions[0].answer, 'A');
      expect(questions[0].options['A'], '递增有序');

      expect(questions[1].kind, QuizQuestionKind.multi);
      expect(questions[1].answer, 'ABD');

      expect(questions[2].kind, QuizQuestionKind.judge);
      expect(questions[2].answer, 'T');
      expect(questions[2].options, {'T': '正确', 'F': '错误'});
      expect(questions[2].chapter, '树与字符串');

      expect(questions[3].kind, QuizQuestionKind.flashcard);
      expect(questions[3].options, isEmpty);

      expect(questions[4].kind, QuizQuestionKind.flashcard);
      expect(questions[4].options, isEmpty);
    });

    test('rejects too-short markdown input before network call', () async {
      final gateway = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.customApiKey,
          apiUrl: 'https://api.deepseek.com',
          apiKey: 'sk-test',
        ),
      );
      await expectLater(
        () => AiQuizGenerator.generateFromMarkdown(
          gateway: gateway,
          subjectId: 'subj-1',
          subjectName: '高数',
          markdownSource: '太短了',
        ),
        throwsA(isA<AiGatewayException>()),
      );
    });
  });
}
