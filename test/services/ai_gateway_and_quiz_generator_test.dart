import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:simple_schedule/models/workspace/quiz_question.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/ai_quiz_generator.dart';
import 'package:simple_schedule/services/server_contracts.dart';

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
