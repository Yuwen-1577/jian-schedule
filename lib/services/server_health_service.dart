import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'ai_gateway_service.dart';

/// 单项服务端健康探测结果（零 AI 额度消耗）。
@immutable
class HealthEndpointCheck {
  const HealthEndpointCheck({
    required this.id,
    required this.label,
    required this.path,
    required this.ok,
    required this.latencyMs,
    this.statusCode,
    this.detail = '',
    this.hint,
  });

  final String id;
  final String label;
  final String path;
  final bool ok;
  final int latencyMs;
  final int? statusCode;
  final String detail;
  final String? hint;
}

/// 简课表自建后端 / Supabase 全链路零额度诊断报告。
@immutable
class ServerHealthReport {
  const ServerHealthReport({
    required this.baseUrl,
    required this.checkedAt,
    required this.checks,
  });

  final String baseUrl;
  final DateTime checkedAt;
  final List<HealthEndpointCheck> checks;

  bool get allHealthy => checks.isNotEmpty && checks.every((c) => c.ok);

  int get healthyCount => checks.where((c) => c.ok).length;

  int get averageLatencyMs {
    final valid = checks.where((c) => c.latencyMs > 0).toList();
    if (valid.isEmpty) return 0;
    final total = valid.fold<int>(0, (sum, item) => sum + item.latencyMs);
    return (total / valid.length).round();
  }
}

/// 一键服务器连通性与往返延迟（RTT）零额度诊断服务。
///
/// 并发探测以下零消耗健康端点：
/// 1. `GET /health` — Caddy 反向代理 / 入口网关
/// 2. `GET /auth/v1/health` — GoTrue 账号认证服务
/// 3. `GET /functions/v1/ai-proxy/health` — 托管 AI 边缘代理（不扣减任何每日配额或 Token）
class ServerHealthService {
  ServerHealthService({
    http.Client? client,
    this.timeout = const Duration(seconds: 8),
  }) : _client = client;

  final http.Client? _client;
  final Duration timeout;

  Future<ServerHealthReport> probe({
    required String supabaseUrl,
    String supabaseAnonKey = '',
  }) async {
    final normalized = supabaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (normalized.isEmpty) {
      throw const FormatException('尚未配置云端服务地址');
    }
    // 复用统一 HTTPS / 本地回环校验
    UnifiedAiGateway.validateSecureUri(normalized, label: '云端服务地址');

    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    final trimmedKey = supabaseAnonKey.trim();

    try {
      final results = await Future.wait([
        _checkEndpoint(
          client: client,
          id: 'gateway',
          label: '入口网关',
          baseUrl: normalized,
          path: '/health',
          headers: const {'Accept': 'application/json, text/plain'},
          fallbackHint: '若为 Supabase Cloud 官方托管，/health 可能返回 404，以认证与 AI 代理结果为准',
        ),
        _checkEndpoint(
          client: client,
          id: 'auth',
          label: '账号认证 (Auth)',
          baseUrl: normalized,
          path: '/auth/v1/health',
          headers: {
            'Accept': 'application/json',
            if (trimmedKey.isNotEmpty) 'apikey': trimmedKey,
          },
          fallbackHint: '请确认 GoTrue 容器已启动且 Anon Key 与服务端一致',
        ),
        _checkEndpoint(
          client: client,
          id: 'ai_proxy',
          label: '托管 AI 代理',
          baseUrl: normalized,
          path: '/functions/v1/ai-proxy/health',
          headers: {
            'Accept': 'application/json',
            if (trimmedKey.isNotEmpty) 'apikey': trimmedKey,
          },
          fallbackHint: '请确认 deploy/docker-compose.yml 中 ai-proxy 容器运行正常',
        ),
      ]);

      return ServerHealthReport(
        baseUrl: normalized,
        checkedAt: DateTime.now(),
        checks: results,
      );
    } finally {
      if (ownsClient) client.close();
    }
  }

  Future<HealthEndpointCheck> _checkEndpoint({
    required http.Client client,
    required String id,
    required String label,
    required String baseUrl,
    required String path,
    required Map<String, String> headers,
    required String fallbackHint,
  }) async {
    final uri = Uri.parse('$baseUrl$path');
    final sw = Stopwatch()..start();
    try {
      final res = await client.get(uri, headers: headers).timeout(timeout);
      sw.stop();
      final ok = res.statusCode >= 200 && res.statusCode < 300;
      String detail = 'HTTP ${res.statusCode}';
      if (ok && res.bodyBytes.isNotEmpty) {
        final summary = _extractHealthDetail(res.bodyBytes);
        if (summary.isNotEmpty) detail = '$detail · $summary';
      }
      return HealthEndpointCheck(
        id: id,
        label: label,
        path: path,
        ok: ok,
        latencyMs: sw.elapsedMilliseconds,
        statusCode: res.statusCode,
        detail: detail,
        hint: ok ? null : fallbackHint,
      );
    } on TimeoutException {
      sw.stop();
      return HealthEndpointCheck(
        id: id,
        label: label,
        path: path,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        detail: '连接超时（>${timeout.inSeconds}s）',
        hint: '请检查服务器防火墙、HTTPS 端口与本地代理设置',
      );
    } on HandshakeException catch (e) {
      sw.stop();
      return HealthEndpointCheck(
        id: id,
        label: label,
        path: path,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        detail: 'TLS 证书握手失败：${e.message}',
        hint: '请检查域名 HTTPS 证书是否有效且未过期',
      );
    } on SocketException catch (e) {
      sw.stop();
      return HealthEndpointCheck(
        id: id,
        label: label,
        path: path,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        detail: '网络不可达：${e.message}',
        hint: '请检查域名 DNS 解析或本机网络连接',
      );
    } catch (e) {
      sw.stop();
      return HealthEndpointCheck(
        id: id,
        label: label,
        path: path,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        detail: e.toString(),
        hint: fallbackHint,
      );
    }
  }

  static String _extractHealthDetail(List<int> bodyBytes) {
    try {
      final raw = utf8.decode(bodyBytes, allowMalformed: true).trim();
      if (raw.isEmpty) return '';
      if (raw.startsWith('{')) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final status = decoded['status']?.toString();
          final version = decoded['version']?.toString();
          final parts = <String>[
            if (status != null && status.isNotEmpty) status,
            if (version != null && version.isNotEmpty) version,
          ];
          if (parts.isNotEmpty) return parts.join(' ');
        }
      }
      return raw.length > 24 ? '${raw.substring(0, 24)}…' : raw;
    } catch (_) {
      return '';
    }
  }
}
