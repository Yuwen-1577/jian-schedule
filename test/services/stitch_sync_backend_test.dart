import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/server_contracts.dart';
import 'package:simple_schedule/services/supabase_cloud_service.dart';

void main() {
  const session = AuthSession(
    userId: '00000000-0000-4000-8000-0000000000a1',
    email: 'sync@test.edu',
    accessToken: 'jwt-valid',
  );

  group('SupabaseSyncGateway.pullChanges concurrency & header optimization', () {
    test(
      'pulls all 8 syncable tables concurrently, omits Prefer: count=exact, and preserves topological result order',
      () async {
        const expectedTables = WorkspaceDatabaseSchema.syncableTables;
        final arrivedTables = <String>{};
        final allEightArrived = Completer<void>();
        final capturedPreferHeaders = <String, String?>{};

        final client = MockClient((request) async {
          expect(request.method, 'GET');
          final table = request.url.path.substring('/rest/v1/'.length);
          capturedPreferHeaders[table] = request.headers['Prefer'] ??
              request.headers['prefer'];

          arrivedTables.add(table);
          if (arrivedTables.length == expectedTables.length &&
              !allEightArrived.isCompleted) {
            allEightArrived.complete();
          }

          // 若为串行拉取，此处将因后续表永远未到达而超时，从而严格验证 8 表并发。
          await allEightArrived.future.timeout(const Duration(seconds: 2));

          // 故意按逆序延迟返回，验证结果仍严格保持父→子拓扑序。
          final idx = expectedTables.indexOf(table);
          await Future<void>.delayed(
            Duration(milliseconds: (expectedTables.length - idx) * 5),
          );

          final ts = DateTime.utc(2026, 12, 20, 8, idx).toIso8601String();
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'id': 'row-$table',
                  'owner_id': session.userId,
                  'updated_at': ts,
                },
              ]),
            ),
            200,
          );
        });

        final gateway = SupabaseSyncGateway(
          supabaseUrl: 'https://demo.supabase.co',
          anonKey: 'anon-key',
          client: client,
        );

        final result = await gateway.pullChanges(session: session);

        expect(arrivedTables, equals(expectedTables.toSet()));
        // 断言不再发送 Prefer: count=exact
        for (final table in expectedTables) {
          expect(
            capturedPreferHeaders[table],
            isNull,
            reason: 'Table $table pull should not send Prefer: count=exact',
          );
        }

        // 断言返回 Map 键序严格遵守父→子外键拓扑序
        expect(result.tables.keys.toList(), equals(expectedTables));
        expect(
          result.serverCursor,
          equals(DateTime.utc(2026, 12, 20, 8, expectedTables.length - 1)),
        );
        for (final table in expectedTables) {
          expect(result.tableCursors[table]?.lastId, 'row-$table');
        }
      },
    );

    test(
      'paginates multi-page keyset results cleanly without Content-Range or Prefer header',
      () async {
        const sameTs = '2026-12-21T10:00:00.000Z';
        final rows = List.generate(
          5,
          (i) => {
            'id': 'note-$i',
            'owner_id': session.userId,
            'subject_id': 'sub-1',
            'title': '笔记 $i',
            'markdown': '内容 $i',
            'is_pinned': false,
            'created_at': sameTs,
            'updated_at': sameTs,
            'deleted_at': null,
          },
        );

        var noteRequests = 0;
        final client = MockClient((request) async {
          expect(request.headers.containsKey('Prefer'), isFalse);
          final table = request.url.path.substring('/rest/v1/'.length);
          if (table != 'course_notes') {
            return http.Response('[]', 200);
          }
          noteRequests++;
          final limit = int.parse(request.url.queryParameters['limit'] ?? '2');
          final orFilter = request.url.queryParameters['or'] ?? '';
          var start = 0;
          if (orFilter.isNotEmpty) {
            final match = RegExp(r'id\.gt\."([^"]+)"').firstMatch(orFilter);
            if (match != null) {
              final lastId = match.group(1)!;
              start = rows.indexWhere(
                (r) => (r['id'] as String).compareTo(lastId) > 0,
              );
              if (start == -1) return http.Response('[]', 200);
            }
          }
          final slice = rows.skip(start).take(limit).toList();
          // 刻意不返回 content-range 头（或模拟 PostgREST 无 count 时的 /*）
          return http.Response.bytes(
            utf8.encode(jsonEncode(slice)),
            200,
            headers: const {'content-range': '0-1/*'},
          );
        });

        final gateway = SupabaseSyncGateway(
          supabaseUrl: 'https://demo.supabase.co',
          anonKey: 'anon-key',
          client: client,
          pageSize: 2,
        );

        final existingCursors = {
          'semesters': const TableSyncCursor(
            updatedAtIso: '2026-12-01T00:00:00.000Z',
            lastId: 'sem-old',
          ),
        };
        final result = await gateway.pullChanges(
          session: session,
          tableCursors: existingCursors,
        );

        expect(noteRequests, 3); // 2 + 2 + 1
        expect(result.tables['course_notes']?.length, 5);
        expect(result.tableCursors['course_notes']?.lastId, 'note-4');
        // 无新增数据的表应保留既有游标
        expect(result.tableCursors['semesters']?.lastId, 'sem-old');
      },
    );

    test(
      'prioritizes 401 CloudServerException over concurrent non-401 table failures',
      () async {
        final client = MockClient((request) async {
          final table = request.url.path.substring('/rest/v1/'.length);
          if (table == 'semesters') {
            return http.Response('Internal Server Error', 500);
          }
          if (table == 'quiz_attempts') {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return http.Response('Unauthorized', 401);
          }
          return http.Response('[]', 200);
        });

        final gateway = SupabaseSyncGateway(
          supabaseUrl: 'https://demo.supabase.co',
          anonKey: 'anon-key',
          client: client,
        );

        await expectLater(
          gateway.pullChanges(session: session),
          throwsA(
            isA<CloudServerException>().having(
              (e) => e.statusCode,
              'statusCode',
              401,
            ),
          ),
        );
      },
    );

    test(
      'maps concurrent table TimeoutException to CloudServerException',
      () async {
        final client = MockClient((request) async {
          final table = request.url.path.substring('/rest/v1/'.length);
          if (table == 'subjects') {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
          return http.Response('[]', 200);
        });

        final gateway = SupabaseSyncGateway(
          supabaseUrl: 'https://demo.supabase.co',
          anonKey: 'anon-key',
          client: client,
          timeout: const Duration(milliseconds: 40),
        );

        await expectLater(
          gateway.pullChanges(session: session),
          throwsA(
            isA<CloudServerException>().having(
              (e) => e.message,
              'message',
              contains('超时'),
            ),
          ),
        );
      },
    );
  });

  group('Supabase SQL & ai-proxy hardening contract verification', () {
    test(
      'schema.sql and incremental migration keep reserve_ai_quota replay-safe and sync_push_batch catalog-cached',
      () {
        final sqlFiles = [
          File('supabase/schema.sql'),
          File(
            'supabase/migrations/20261224_quota_replay_and_sync_batch_perf.sql',
          ),
        ];

        for (final file in sqlFiles) {
          expect(file.existsSync(), isTrue, reason: '${file.path} must exist');
          final sql = file.readAsStringSync();

          // 1. reserve_ai_quota 拒绝 reserved/succeeded 重放，保留 log_id 区分 409 与 429
          final reserveIdx = sql.indexOf(
            'create or replace function public.reserve_ai_quota',
          );
          expect(reserveIdx, greaterThan(-1));
          final reserveSection = sql.substring(reserveIdx);
          expect(
            reserveSection,
            contains("if found and v_existing_status in ('reserved', 'succeeded') then"),
          );
          final replayIdx = reserveSection.indexOf(
            "if found and v_existing_status in ('reserved', 'succeeded') then",
          );
          final replayBlock = reserveSection.substring(
            replayIdx,
            reserveSection.indexOf('end if;', replayIdx),
          );
          expect(replayBlock, contains('allowed := false;'));
          expect(replayBlock, contains('log_id := v_existing_id;'));
          expect(replayBlock, isNot(contains('allowed := true;')));
          // 保留 refunded 重试路径
          expect(
            reserveSection,
            contains("if v_existing_id is not null and v_existing_status = 'refunded' then"),
          );

          // 2. sync_push_batch 仅在行循环外查询一次 pg_attribute，内层 O(1) 读取 v_col_types
          final pushIdx = sql.indexOf(
            'create or replace function public.sync_push_batch',
          );
          expect(pushIdx, greaterThan(-1));
          final pushSection = sql.substring(pushIdx, reserveIdx);
          final rowLoopIdx = pushSection.indexOf(
            'for v_row in select value from jsonb_array_elements(p_rows)',
          );
          expect(rowLoopIdx, greaterThan(-1));
          final beforeRowLoop = pushSection.substring(0, rowLoopIdx);
          final insideRowLoop = pushSection.substring(rowLoopIdx);
          expect(beforeRowLoop, contains('from pg_attribute'));
          expect(beforeRowLoop, contains('jsonb_object_agg'));
          expect(insideRowLoop, isNot(contains('from pg_attribute')));
          expect(insideRowLoop, contains('v_col_types ->> v_key'));
        }
      },
    );

    test(
      'ai-proxy Edge Function maps duplicate requestId to HTTP 409 DUPLICATE_REQUEST_ID',
      () {
        final proxySource = File(
          'supabase/functions/ai-proxy/index.ts',
        ).readAsStringSync();
        expect(proxySource, contains('DUPLICATE_REQUEST_ID'));
        expect(proxySource, contains('DAILY_QUOTA_EXCEEDED'));
        expect(proxySource, contains('409'));
        expect(proxySource, contains('buildQuotaDeniedResponse'));
      },
    );
  });
}
