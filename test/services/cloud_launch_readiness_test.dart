import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_schedule/models/workspace/sync_metadata.dart';
import 'package:simple_schedule/models/workspace/task_event.dart';
import 'package:simple_schedule/pages/workspace/account_auth_dialog.dart';
import 'package:simple_schedule/providers/cloud_sync_provider.dart';
import 'package:simple_schedule/providers/schedule_provider.dart';
import 'package:simple_schedule/providers/workspace_provider.dart';
import 'package:simple_schedule/services/ai_gateway_service.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';
import 'package:simple_schedule/theme/app_theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _CountingSyncGateway implements RemoteSyncGateway {
  int pullCalls = 0;
  int pushCalls = 0;

  @override
  Future<RemoteSyncPullResult> pullChanges({
    required AuthSession session,
    DateTime? since,
    Map<String, TableSyncCursor>? tableCursors,
  }) async {
    pullCalls++;
    return RemoteSyncPullResult(
      tables: const {},
      serverCursor: DateTime.now().toUtc(),
      tableCursors: tableCursors ?? const {},
    );
  }

  @override
  Future<RemoteSyncPushResult> pushChanges({
    required AuthSession session,
    required SyncChangeSet changeSet,
  }) async {
    pushCalls++;
    final acks = <String, List<SyncRowAck>>{};
    final nowIso = DateTime.now().toUtc().toIso8601String();
    for (final entry in changeSet.tables.entries) {
      acks[entry.key] = [
        for (final row in entry.value)
          SyncRowAck(
            id: row['id'].toString(),
            expectedLocalUpdatedAt: row['updated_at']?.toString() ?? '',
            serverUpdatedAt: nowIso,
          ),
      ];
    }
    return RemoteSyncPushResult(acksByTable: acks);
  }
}

class _StubAuthGateway implements AuthGateway {
  _StubAuthGateway(this._session);
  AuthSession? _session;

  @override
  AuthSession? get currentSession => _session;

  @override
  Future<AuthSession> signInWithPassword({
    required String email,
    required String password,
  }) async => _session!;

  @override
  Future<AuthSession> signUpWithPassword({
    required String email,
    required String password,
  }) async => _session!;

  @override
  Future<void> signOut() async {
    _session = null;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  tearDown(() {
    AiQuotaStore.instance.clear();
  });

  group('UnifiedAiGateway serverManaged SSE streaming & JWT 401 auto-refresh', () {
    test('streams SSE deltas & captures quota headers from ai-proxy', () async {
      final sseBody = [
        'data: ${jsonEncode({'choices': [{'delta': {'reasoning_content': '思考中'}}]})}\n\n',
        'data: ${jsonEncode({'choices': [{'delta': {'content': '你好'}}]})}\n\n',
        'data: ${jsonEncode({'choices': [{'delta': {'content': '，简课表！'}, 'finish_reason': 'stop'}], 'usage': {'prompt_tokens': 12, 'completion_tokens': 8, 'total_tokens': 20}})}\n\n',
        'data: [DONE]\n\n',
      ].join();

      final mockClient = MockClient.streaming((request, bodyStream) async {
        expect(request.url.path, endsWith('/functions/v1/ai-proxy'));
        expect(request.headers['Authorization'], equals('Bearer fresh-jwt'));
        final rawBody = await bodyStream.bytesToString();
        final payload = jsonDecode(rawBody) as Map<String, dynamic>;
        expect(payload['stream'], isTrue);
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(sseBody)),
          200,
          headers: const {
            'content-type': 'text/event-stream; charset=utf-8',
            'x-daily-quota': '50',
            'x-remaining-quota': '47',
          },
        );
      });

      final deltas = <String>[];
      final reasoning = <String>[];
      final gw = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.serverManaged,
          supabaseUrl: 'https://api.example.com',
          supabaseAnonKey: 'anon-key',
          userAccessToken: 'stale-jwt',
        ),
        tokenProvider: ({bool forceRefresh = false}) async => 'fresh-jwt',
        client: mockClient,
      );

      final result = await gw.completeAgentTurn(
        messages: const [AiChatTurn(role: 'user', content: '你好')],
        onDelta: deltas.add,
        onReasoningDelta: reasoning.add,
      );

      expect(result.content, equals('你好，简课表！'));
      expect(result.reasoningContent, equals('思考中'));
      expect(deltas, equals(['你好', '，简课表！']));
      expect(reasoning, equals(['思考中']));
      expect(AiQuotaStore.instance.quota.value?.dailyQuota, equals(50));
      expect(AiQuotaStore.instance.quota.value?.remainingQuota, equals(47));
    });

    test('retries once with forceRefresh=true on HTTP 401 keeping same requestId', () async {
      final seenTokens = <String>[];
      final seenRequestIds = <String>[];
      final refreshFlags = <bool>[];

      final mockClient = MockClient.streaming((request, bodyStream) async {
        seenTokens.add(request.headers['Authorization'] ?? '');
        final rawBody = await bodyStream.bytesToString();
        final payload = jsonDecode(rawBody) as Map<String, dynamic>;
        seenRequestIds.add(payload['requestId'] as String);

        if (seenTokens.length == 1) {
          return http.StreamedResponse(
            Stream<List<int>>.value(
              utf8.encode(jsonEncode({'error': 'expired'})),
            ),
            401,
            headers: const {'content-type': 'application/json'},
          );
        }
        return http.StreamedResponse(
          Stream<List<int>>.value(
            utf8.encode(
              jsonEncode({
                'content': '续期成功后的回复',
                'dailyQuota': 50,
                'remainingQuota': 49,
              }),
            ),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      final gw = UnifiedAiGateway(
        config: const AiGatewayConfig(
          routeMode: AiRouteMode.serverManaged,
          supabaseUrl: 'https://api.example.com',
          supabaseAnonKey: 'anon-key',
          userAccessToken: 'old-jwt',
        ),
        tokenProvider: ({bool forceRefresh = false}) async {
          refreshFlags.add(forceRefresh);
          return forceRefresh ? 'new-jwt' : 'old-jwt';
        },
        client: mockClient,
      );

      final result = await gw.completeAgentTurn(
        messages: const [AiChatTurn(role: 'user', content: '查课表')],
        onDelta: (_) {},
      );

      expect(result.content, equals('续期成功后的回复'));
      expect(refreshFlags, equals([false, true]));
      expect(seenTokens, equals(['Bearer old-jwt', 'Bearer new-jwt']));
      expect(seenRequestIds.length, equals(2));
      expect(seenRequestIds[0], equals(seenRequestIds[1]));
    });
  });

  group('CloudSyncProvider auto-sync, token refresh & password reset', () {
    test('SupabaseAuthGateway.resetPasswordForEmail calls /auth/v1/recover', () async {
      Uri? capturedUri;
      Map<String, dynamic>? capturedBody;

      final client = MockClient((request) async {
        capturedUri = request.url;
        capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response('{}', 200);
      });

      final auth = SupabaseAuthGateway(
        supabaseUrl: 'https://api.example.com',
        anonKey: 'anon-123',
        client: client,
      );
      await auth.resetPasswordForEmail('student@uni.edu');

      expect(capturedUri?.toString(), equals('https://api.example.com/auth/v1/recover'));
      expect(capturedBody?['email'], equals('student@uni.edu'));
    });

    test('ensureValidAccessToken serializes concurrent refreshes into one network call', () async {
      SharedPreferences.setMockInitialValues({});
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = DatabaseService.withDatabase(raw);

      var refreshCount = 0;
      final mockClient = MockClient((request) async {
        refreshCount++;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        return http.Response(
          jsonEncode({
            'access_token': 'refreshed-jwt-1',
            'refresh_token': 'refresh-2',
            'expires_in': 3600,
            'user': {'id': 'u-1', 'email': 'a@b.com'},
          }),
          200,
        );
      });

      final expiredSession = AuthSession(
        userId: 'u-1',
        email: 'a@b.com',
        accessToken: 'expired-jwt',
        refreshToken: 'refresh-1',
        expiresAt: DateTime.now().toUtc().subtract(const Duration(minutes: 2)),
      );
      final authGateway = SupabaseAuthGateway(
        supabaseUrl: 'https://api.example.com',
        anonKey: 'anon',
        initialSession: expiredSession,
        client: mockClient,
      );
      final syncGateway = _CountingSyncGateway();
      final cloud = CloudSyncProvider(
        db: db,
        authGateway: authGateway,
        syncGateway: syncGateway,
      );
      addTearDown(cloud.dispose);

      await cloud.init(
        supabaseUrl: 'https://api.example.com',
        supabaseAnonKey: 'anon',
      );
      // 模拟已登录过期会话
      SharedPreferences.setMockInitialValues({
        'cloud_auth_session_v1': jsonEncode({
          'userId': 'u-1',
          'email': 'a@b.com',
          'accessToken': 'expired-jwt',
          'refreshToken': 'refresh-1',
          'expiresAt': expiredSession.expiresAt!.toIso8601String(),
          'serverOrigin': 'https://api.example.com',
        }),
      });
      await cloud.init(
        supabaseUrl: 'https://api.example.com',
        supabaseAnonKey: 'anon',
      );

      final tokens = await Future.wait([
        cloud.ensureValidAccessToken(),
        cloud.ensureValidAccessToken(),
      ]);

      expect(tokens, equals(['refreshed-jwt-1', 'refreshed-jwt-1']));
      expect(refreshCount, equals(1));
    });

    test('onLocalWorkspaceChanged debounces dirty writes and skips when DB is clean', () async {
      SharedPreferences.setMockInitialValues({});
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          singleInstance: false,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = DatabaseService.withDatabase(raw);

      final validSession = AuthSession(
        userId: 'u-2',
        email: 'sync@uni.edu',
        accessToken: 'valid-jwt',
        refreshToken: 'rt',
        expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      final syncGateway = _CountingSyncGateway();
      final cloud = CloudSyncProvider(
        db: db,
        authGateway: _StubAuthGateway(validSession),
        syncGateway: syncGateway,
      );
      addTearDown(cloud.dispose);

      await cloud.init(
        supabaseUrl: 'https://api.example.com',
        supabaseAnonKey: 'anon',
      );
      await cloud.signIn(email: 'sync@uni.edu', password: 'secret');
      final initialPulls = syncGateway.pullCalls;
      final initialPushes = syncGateway.pushCalls;

      // 干净状态下触发本地变化监听，不应发起额外网络请求
      await cloud.onLocalWorkspaceChanged(
        debounce: const Duration(milliseconds: 20),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(syncGateway.pullCalls, equals(initialPulls));
      expect(syncGateway.pushCalls, equals(initialPushes));

      // 写入一条本地脏任务后，防抖自动推送应触发一次同步并清空待同步计数
      final sets = await db.getScheduleSets();
      final semesterId = sets.first.id;
      await db.upsertTaskEvent(
        TaskEvent(
          id: 'task-auto-1',
          semesterId: semesterId,
          kind: TaskEventKind.ddl,
          title: '自动同步测试 DDL',
          dueAt: DateTime.now().add(const Duration(days: 1)),
        ),
      );
      await cloud.onLocalWorkspaceChanged(
        debounce: const Duration(milliseconds: 25),
      );
      await cloud.onLocalWorkspaceChanged(
        debounce: const Duration(milliseconds: 25),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(syncGateway.pushCalls, equals(initialPushes + 1));
      expect(cloud.pendingDirtyCount, equals(0));
    });

    testWidgets(
      'AccountAuthDialog renders forgot-password action cleanly at 380dp and 1.35x text scale',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final raw = await tester.runAsync(() async {
          return databaseFactoryFfi.openDatabase(
            inMemoryDatabasePath,
            options: OpenDatabaseOptions(
              version: WorkspaceDatabaseSchema.version,
              singleInstance: false,
              onConfigure: DatabaseService.onConfigure,
              onCreate: DatabaseService.onCreate,
            ),
          );
        });
        addTearDown(() async => tester.runAsync(raw!.close));
        final db = DatabaseService.withDatabase(raw!);
        final cloud = CloudSyncProvider(db: db);
        await tester.runAsync(
          () => cloud.init(
            supabaseUrl: 'https://api.example.com',
            supabaseAnonKey: 'anon',
          ),
        );
        final schedule = ScheduleProvider();
        final workspace = WorkspaceProvider(db: db);
        addTearDown(() {
          cloud.dispose();
          schedule.dispose();
          workspace.dispose();
        });

        tester.view.physicalSize = const Size(380, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<CloudSyncProvider>.value(value: cloud),
              ChangeNotifierProvider<ScheduleProvider>.value(value: schedule),
              ChangeNotifierProvider<WorkspaceProvider>.value(value: workspace),
            ],
            child: MaterialApp(
              theme: buildLightTheme(const Color(0xFFC6613F)),
              home: const MediaQuery(
                data: MediaQueryData(
                  size: Size(380, 820),
                  textScaler: TextScaler.linear(1.35),
                ),
                child: Scaffold(
                  body: SingleChildScrollView(child: AccountAuthDialog()),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('忘记密码？'), findsOneWidget);

        // 未输入邮箱时点击忘记密码给出友好提示
        await tester.tap(find.text('忘记密码？'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('请先在上方填写'), findsOneWidget);
      },
    );
  });
}
