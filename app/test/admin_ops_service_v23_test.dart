// v1.6 §13.3 / §13.5 / §10.6 / §13.1 管理员运维服务测试（与服务端 admin-ops.ts 实际契约对齐）：
// REST 路径/方法/请求头（X-Elevation-Id、confirm_api_key 不外泄）、strict 请求体精确字段、
// 提权存储过期清理、审计查询与导出（format=md 纯文本 / json）、诊断嵌套 diagnostics 合并与降级、
// 家庭意见箱 strict 白名单与状态枚举、周报解析/生成/审阅/暂停/导出、功能实验范围（off/self/selected/family）、
// 服务端备份状态与 Markdown 回退。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/admin_ops_service.dart';

http.Response _jsonResp(Object body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

http.Response _textResp(String body, [int status = 200]) => http.Response(
      body,
      status,
      headers: const {'content-type': 'text/markdown; charset=utf-8'},
    );

Map<String, dynamic> _flatElevation({
  String id = 'el-1',
  String purpose = 'diagnostics',
  String targetScope = 'diagnostics',
  String reason = '排查同步失败',
  String issuedAt = '2026-12-21T10:00:00Z',
  String expiresAt = '2026-12-21T10:30:00Z',
  int ttlMinutes = 30,
  String status = 'active',
}) =>
    <String, dynamic>{
      'id': id,
      'member_id': 'm-admin',
      'purpose': purpose,
      'target_scope': targetScope,
      'reason': reason,
      'issued_at': issuedAt,
      'expires_at': expiresAt,
      'ttl_minutes': ttlMinutes,
      'status': status,
      'remaining_minutes': ttlMinutes,
      'confirm_method': 'api_key',
      'header': 'x-elevation-id',
      'note': '后续敏感请求请携带 x-elevation-id 请求头',
    };

void main() {
  group('提权会话 API', () {
    test('startElevation：POST /api/admin/elevation strict 扁平契约（target_scope、无 scope/target 字段），解析会话', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp(_flatElevation(), 201);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local/', apiKey: 'k-1');
      final session = await ops.startElevation(
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        reason: '排查同步失败',
        confirmApiKey: 'secret-key-123',
        ttlMinutes: 99,
      );
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/admin/elevation');
      expect(captured.headers['X-API-Key'], 'k-1');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body.keys.toSet(), <String>{
        'reason',
        'purpose',
        'target_scope',
        'ttl_minutes',
        'confirm_api_key',
      }, reason: 'strict 请求体不得包含 scope/target 等额外字段');
      expect(body['purpose'], 'diagnostics');
      expect(body['target_scope'], 'diagnostics');
      expect(body['reason'], '排查同步失败');
      expect(body['ttl_minutes'], 30, reason: 'TTL 最长 30 分钟');
      expect(body['confirm_api_key'], 'secret-key-123');
      expect(session.id, 'el-1');
      expect(session.purpose, 'diagnostics');
      expect(session.targetScope, 'diagnostics');
      expect(session.reason, '排查同步失败');
      expect(session.createdAt, DateTime.utc(2026, 12, 21, 10));
      expect(session.expiresAt, DateTime.utc(2026, 12, 21, 10, 30));

      // 用途枚举与服务端 ELEVATION_PURPOSES 一致。
      expect(
        ElevationPurposes.all,
        containsAll(<String>[
          'diagnostics',
          'audit',
          'backup',
          'vault',
          'members',
          'announcements',
          'sources',
          'weekly',
          'restore',
        ]),
      );

      // 校验失败：服务器错误文案若回显 Key，异常消息必须脱敏。
      final failClient = MockClient((req) async => _jsonResp(
            {'message': '二次校验失败：key secret-key-123 不正确'},
            403,
          ));
      final failOps = AdminOpsService(client: failClient, baseUrl: 'http://fake.local', apiKey: 'k-1');
      await expectLater(
        () => failOps.startElevation(
          purpose: 'audit',
          targetScope: 'audit',
          reason: '导出审计',
          confirmApiKey: 'secret-key-123',
        ),
        throwsA(isA<AdminOpsApiException>()
            .having((e) => e.statusCode, 'status', 403)
            .having((e) => e.message, 'message', isNot(contains('secret-key-123')))
            .having((e) => e.message, 'message', contains('<已脱敏>'))),
      );
    });

    test('参数校验：原因/确认 Key 为空或非法用途时不发请求；目标范围默认与用途对齐', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return _jsonResp(_flatElevation(), 201);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        () => ops.startElevation(purpose: 'audit', reason: ' ', confirmApiKey: 'x'),
        throwsA(isA<AdminOpsApiException>()),
      );
      await expectLater(
        () => ops.startElevation(purpose: 'audit', reason: '原因', confirmApiKey: ''),
        throwsA(isA<AdminOpsApiException>()),
      );
      await expectLater(
        () => ops.startElevation(purpose: 'unknown-purpose', reason: '原因', confirmApiKey: 'x'),
        throwsA(isA<AdminOpsApiException>()),
      );
      expect(calls, 0);

      // UI 默认目标范围与服务端 scopeAllows 匹配。
      expect(ElevationScopes.defaultTargetScopeFor('audit'), 'audit');
      expect(ElevationScopes.defaultTargetScopeFor('diagnostics'), 'diagnostics');
      expect(ElevationScopes.defaultTargetScopeFor('weekly'), 'weekly');
      expect(ElevationScopes.defaultTargetScopeFor('backup'), 'all');
      expect(ElevationScopes.allows('audit', 'audit'), isTrue);
      expect(ElevationScopes.allows('audit', 'audit.backup'), isTrue);
      expect(ElevationScopes.allows('audit', 'diagnostics'), isFalse);
      expect(ElevationScopes.allows('all', 'weekly'), isTrue);
      expect(ElevationScopes.allows('audit,weekly', 'weekly'), isTrue);
    });

    test('renewElevation：POST /:id/renew strict confirm_api_key + 解析 {elevation:{...}}', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'ok': true,
          'elevation': _flatElevation(
            id: 'el-2',
            purpose: 'audit',
            targetScope: 'audit.backup',
            reason: '导出审计',
            expiresAt: '2026-12-21T11:00:00Z',
            ttlMinutes: 30,
          ),
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final current = AdminElevationSession(
        id: 'el-2',
        purpose: 'audit',
        targetScope: 'audit.backup',
        reason: '导出审计',
        ttlMinutes: 30,
        createdAt: DateTime.utc(2026, 12, 21, 10),
        expiresAt: DateTime.utc(2026, 12, 21, 10, 30),
      );
      final renewed = await ops.renewElevation('el-2', confirmApiKey: 'renew-secret', current: current);
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/admin/elevation/el-2/renew');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body.keys.toSet(), <String>{'confirm_api_key', 'ttl_minutes'});
      expect(body['confirm_api_key'], 'renew-secret');
      expect(body['ttl_minutes'], 30);
      expect(renewed.purpose, 'audit');
      expect(renewed.targetScope, 'audit.backup');
      expect(renewed.reason, '导出审计');
      expect(renewed.expiresAt, DateTime.utc(2026, 12, 21, 11));
    });

    test('endElevation：POST /:id/end 解析 summary_md（不调用 /revoke 或 /summary）', () async {
      final paths = <String>[];
      final client = MockClient((req) async {
        paths.add('${req.method} ${req.url.path}');
        if (req.url.path == '/api/admin/elevation/el-9/end') {
          return _jsonResp({
            'ok': true,
            'id': 'el-9',
            'status': 'ended',
            'ended_at': '2026-12-21T10:05:00Z',
            'summary_md': '# 提权会话审计摘要\n- 用途：诊断',
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final session = AdminElevationSession(
        id: 'el-9',
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        reason: '排查',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
      );
      final res = await ops.endElevation(session);
      expect(paths, <String>['POST /api/admin/elevation/el-9/end']);
      expect(res.fromServer, isTrue);
      expect(res.markdown, contains('# 提权会话审计摘要'));
    });

    test('endElevation：服务端无 summary_md 时回退客户端 Markdown（含用途/原因，不含密钥）', () async {
      final client = MockClient((req) async {
        if (req.url.path.endsWith('/end')) return _jsonResp({'ok': true, 'id': 'el-10'});
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final session = AdminElevationSession(
        id: 'el-10',
        purpose: 'audit',
        targetScope: 'self',
        reason: '检查导出',
        ttlMinutes: 30,
        createdAt: DateTime.utc(2026, 12, 21, 10),
        expiresAt: DateTime.utc(2026, 12, 21, 10, 30),
      );
      final res = await ops.endElevation(session);
      expect(res.fromServer, isFalse);
      expect(res.markdown, contains('管理员临时提权会话摘要'));
      expect(res.markdown, contains('审计'));
      expect(res.markdown, contains('检查导出'));
      expect(res.markdown, contains('不含 API Key'));
    });

    test('revokeElevation：DELETE /api/admin/elevation/:id 立即撤销并解析 summary_md', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.method == 'DELETE' &&
            req.url.path == '/api/admin/elevation/el-3') {
          return _jsonResp({
            'ok': true,
            'id': 'el-3',
            'status': 'revoked',
            'revoked_at': '2026-12-21T10:10:00Z',
            'summary_md': '# 已撤销摘要',
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final res = await ops.revokeElevation('el-3');
      expect(requests.single.method, 'DELETE');
      expect(requests.single.url.path, '/api/admin/elevation/el-3');
      expect(res.fromServer, isTrue);
      expect(res.markdown, '# 已撤销摘要');
    });
  });

  group('AdminElevationStore', () {
    test('过期自动清除；purgeExpired 返回是否清除；hasPurpose 校验用途', () {
      var now = DateTime.utc(2026, 12, 21, 10);
      final store = AdminElevationStore(clock: () => now);
      store.setSession(AdminElevationSession(
        id: 'el-1',
        purpose: 'audit',
        targetScope: 'audit',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      expect(store.session?.id, 'el-1');
      expect(store.hasPurpose('audit'), isTrue);
      expect(store.hasPurpose('diagnostics'), isFalse);
      now = now.add(const Duration(minutes: 31));
      expect(store.purgeExpired(), isTrue);
      expect(store.session, isNull);
      expect(store.purgeExpired(), isFalse);
      // 到期后访问 getter 也会自动清除。
      store.setSession(AdminElevationSession(
        id: 'el-2',
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        expiresAt: now.add(const Duration(seconds: 1)),
      ));
      now = now.add(const Duration(seconds: 2));
      expect(store.session, isNull);
      expect(store.rawSession, isNull);
    });
  });

  group('审计 API', () {
    test('listAudit：查询参数（from/to/module/action/limit，无 result）与 server 字段解析', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'entries': [
            {
              'id': 1,
              'created_at': '2026-12-21T09:00:00Z',
              'member_id': 'm-admin',
              'elevation_id': 'el-1',
              'action': 'audit.export',
              'module': 'audit',
              'purpose': 'audit',
              'target_scope': 'audit',
              'summary': '导出脱敏审计日志 2 条（format=md）',
              'change_summary': 'from=不限 to=不限',
              'result': 'ok',
              'ai_basis': null,
              'todo': null,
            },
            {
              'id': 2,
              'created_at': '2026-12-21T09:05:00Z',
              'member_id': 'm-admin',
              'elevation_id': null,
              'action': 'diagnostics.ask',
              'module': 'diagnostics',
              'purpose': 'diagnostics',
              'target_scope': 'diagnostics',
              'summary': '只读诊断问答',
              'change_summary': null,
              'result': 'failed',
              'ai_basis': '只读',
              'todo': '证据不足',
            },
          ],
          'limit': 50,
          'offset': 0,
          'count': 2,
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final page = await ops.listAudit(
        fromIso: '2026-12-20T00:00:00Z',
        toIso: '2026-12-21T23:59:59Z',
        module: 'audit',
        action: 'audit.export',
        elevationId: 'el-1',
      );
      expect(captured.method, 'GET');
      expect(captured.url.path, '/api/admin/audit');
      expect(captured.url.queryParameters['from'], '2026-12-20T00:00:00Z');
      expect(captured.url.queryParameters['to'], '2026-12-21T23:59:59Z');
      expect(captured.url.queryParameters['module'], 'audit');
      expect(captured.url.queryParameters['action'], 'audit.export');
      expect(captured.url.queryParameters['limit'], '50');
      expect(captured.url.queryParameters.containsKey('result'), isFalse);
      expect(captured.headers['X-Elevation-Id'], 'el-1');
      expect(page.entries.length, 2);
      expect(page.entries.first.id, '1');
      expect(page.entries.first.at, '2026-12-21T09:00:00Z');
      expect(page.entries.first.operator, 'm-admin');
      expect(page.entries.first.operatorId, 'm-admin');
      expect(page.entries.first.module, 'audit');
      expect(page.entries.first.purpose, 'audit');
      expect(page.entries.first.scope, 'audit');
      expect(page.entries.first.actions, 'from=不限 to=不限');
      expect(page.entries.first.aiBasis, isEmpty);
      expect(page.entries.first.isSuccess, isTrue);
      expect(page.entries[1].isFailure, isTrue);
      expect(page.entries[1].aiBasis, '只读');
      expect(page.entries[1].todo, '证据不足');
      expect(page.total, 2);
    });

    test('exportAudit：format=md 返回纯文本；format=json 返回 JSON；缺少提权直接拒绝', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.url.queryParameters['format'] == 'json') {
          return _jsonResp({
            'exported_at': '2026-12-21T10:00:00Z',
            'format': 'json',
            'redacted': true,
            'filters': {'from': null, 'to': null, 'module': 'audit', 'action': null},
            'elevation': {'id': 'el-audit', 'purpose': 'audit', 'target_scope': 'audit', 'reason': '导出'},
            'operator': {'id': 'm-admin', 'name': '管理员阿澈'},
            'entries': [
              {'id': 1, 'action': 'audit.export', 'module': 'audit', 'result': 'ok'},
            ],
          });
        }
        return _textResp('# 管理员审计导出（脱敏）\n\n- 记录数：1\n');
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final md = await ops.exportAudit(
        format: 'markdown',
        elevationId: 'el-audit',
        module: 'audit',
      );
      expect(requests.last.method, 'GET');
      expect(requests.last.url.path, '/api/admin/audit/export');
      expect(requests.last.url.queryParameters['format'], 'md');
      expect(requests.last.url.queryParameters['module'], 'audit');
      expect(requests.last.url.queryParameters.containsKey('result'), isFalse);
      expect(requests.last.url.queryParameters.containsKey('limit'), isFalse);
      expect(requests.last.headers['X-Elevation-Id'], 'el-audit');
      // md 为纯文本：不得做 JSON 包装/解码。
      expect(md, '# 管理员审计导出（脱敏）\n\n- 记录数：1\n');

      final js = await ops.exportAudit(format: 'json', elevationId: 'el-audit');
      expect(requests.last.url.queryParameters['format'], 'json');
      expect(js, contains('"entries"'));
      expect(js, contains('"format": "json"'));
      expect(js, contains('"redacted": true'));

      await expectLater(
        () => ops.exportAudit(format: 'md', elevationId: ''),
        throwsA(isA<AdminOpsApiException>().having((e) => e.statusCode, 'status', 403)),
      );
    });

    test('exportAudit：非 2xx 错误仍按 JSON 解析错误消息并抛出', () async {
      final client = MockClient((req) async => _jsonResp(
            {'message': '提权用途不符：当前操作需要用途 audit', 'code': 'elevation_scope_mismatch'},
            403,
          ));
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        () => ops.exportAudit(format: 'md', elevationId: 'el-diag'),
        throwsA(isA<AdminOpsApiException>()
            .having((e) => e.statusCode, 'status', 403)
            .having((e) => e.code, 'code', 'elevation_scope_mismatch')
            .having((e) => e.message, 'message', contains('用途 audit'))),
      );
    });
  });

  group('诊断 API', () {
    test('fetchDiagnostics：解析 health 嵌套 diagnostics 聚合对象并合并 overview', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/diagnostics/health') {
          return _jsonResp({
            'status': 'ok',
            'db': 'ok',
            'version': '1.6.0',
            'instance': 'inst-1',
            'members': 4,
            'uptime_ms': 7200000,
            'db_size_bytes': 1048576,
            'uploads_size_bytes': 2048,
            'disk_free_bytes': 1000,
            'disk_total_bytes': 5000,
            'metrics': {'endpoint': '/metrics', 'token_required': false},
            'backup': {
              'timezone': 'Asia/Shanghai',
              'schedule': '0 3 * * *',
              'next_run_at': '2026-12-22T19:00:00.000Z',
              'next_run_local': '2026-12-23T03:00:00+08:00',
              'effective_keep': 7,
              'keep_source': 'default',
              'backup_dir': '/data/backups',
              'count': 3,
              'last_backup': {
                'name': 'b-2026-12-21',
                'batch': 'b-2026-12-21',
                'created_at': '2026-12-21T03:00:00Z',
                'verified': true,
                'valid_manifest': true,
                'size_bytes': 1024,
              },
            },
            'diagnostics': {
              'generated_at': '2026-12-21T10:00:00Z',
              'metrics': {
                'window': {'kind': 'process', 'uptime_ms': 7200000},
                'requests_total': 120,
                'errors_5xx_total': 3,
                'slowest': [
                  {
                    'route': '/api/sync/pull',
                    'method': 'GET',
                    'requests': 12,
                    'errors_5xx': 1,
                    'error_rate': 0.0833,
                    'avg_ms': 320,
                    'p95_ms_approx': 900,
                  },
                ],
              },
              'payments': {
                'total': 10,
                'pending': 1,
                'recorded': 8,
                'resolved': 1,
                'ignored': 0,
                'pending_needs_amount': 2,
                'parse_issues': 2,
              },
              'ai': {
                'tokens_7d': 1234,
                'llm_calls_7d': 9,
                'llm_failures_7d': 1,
                'llm_fallbacks_7d': 2,
                'llm_degraded_7d': 1,
              },
              'feedback': {
                'total': 5,
                'open': 2,
                'triaged': 1,
                'done': 1,
                'wontfix': 1,
                'by_category': {'fault': 2, 'idea': 3},
              },
              'storage': {
                'db_size_bytes': 1048576,
                'uploads_size_bytes': 2048,
                'disk_free_bytes': 1000,
                'disk_total_bytes': 5000,
                'disk_used_pct': 80.0,
              },
              'telemetry_flags': {'otel_enabled': false, 'error_reporter_enabled': false, 'metrics_token_configured': false},
            },
          });
        }
        if (req.url.path == '/api/admin/overview') {
          return _jsonResp({
            'members': {'total': 4, 'active': 4, 'online': 2},
            'db_size_bytes': 1048576,
            'uploads_size_bytes': 2048,
            'ai_tokens_7d': 1234,
            'last_backup': {'at': '2026-12-21T03:00:00Z', 'verified': true, 'ok': true},
            'version': '1.6.0',
            'diagnostics': {
              'metrics': {'errors_5xx_total': 3, 'slowest': []},
            },
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final snap = await ops.fetchDiagnostics();
      expect(snap.available, isTrue);
      expect(snap.source, 'health');
      expect(snap.version, '1.6.0');
      expect(snap.instance, 'inst-1');
      expect(snap.dbSizeBytes, 1048576);
      expect(snap.uploadsSizeBytes, 2048);
      expect(snap.diskFreeBytes, 1000);
      expect(snap.errorCount, 3);
      expect(snap.paymentTotal, 10);
      expect(snap.paymentFailed, 1);
      expect(snap.paymentParseFailed, 2);
      expect(snap.paymentParseFailureRate, 0.2);
      expect(snap.aiTokens7d, 1234);
      expect(snap.aiCalls7d, 9);
      expect(snap.aiDegradations, 2);
      expect(snap.feedbackTotal, 5);
      expect(snap.feedbackPending, 2);
      expect(snap.feedbackByCategory['fault'], 2);
      expect(snap.slowRoutes.single.method, 'GET');
      expect(snap.slowRoutes.single.path, '/api/sync/pull');
      expect(snap.slowRoutes.single.maxMs, 900);
      expect(snap.slowRoutes.single.label, contains('GET /api/sync/pull'));
      expect(snap.slowRoutes.single.label, contains('平均 320ms'));
      expect(snap.backup?.effectiveKeep, 7);
      expect(snap.backup?.lastBackup?.name, 'b-2026-12-21');
      expect(snap.backup?.lastBackup?.isVerified, isTrue);
      expect(snap.extra['diagnostics'], isA<Map>());
    });

    test('fetchDiagnostics：旧版顶层字段仍可容错解析；两者都失败才抛出', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/diagnostics/health') {
          return _jsonResp({
            'status': 'ok',
            'db': 'ok',
            'failed_resources': ['goals'],
            'error_count': 3,
            'payment': {'total': 10, 'failed': 1, 'parse_failed': 2, 'parse_failure_rate': 0.2},
            'ai': {'tokens_7d': 1234, 'calls_7d': 9, 'degradations': 2},
            'feedback': {'total': 5, 'pending': 2, 'by_category': {'fault': 2, 'idea': 3}},
            'slowest_routes': [
              {'method': 'get', 'path_template': '/api/sync/pull', 'avg_ms': 320, 'count': 12, 'errors': 1},
            ],
          });
        }
        if (req.url.path == '/api/admin/overview') {
          return _jsonResp({
            'members': {'total': 2, 'active': 2, 'online': 1},
            'feedback_counts': {'total': 1, 'pending': 1},
            'payment_stats': {'total': 3, 'parse_failed': 1},
            'failed_resources': {'goals': 'HTTP 503'},
            'slowest_routes': [
              {'method': 'POST', 'path': '/api/ai/chat', 'max_ms': 900, 'errors': 2},
            ],
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final snap = await ops.fetchDiagnostics();
      expect(snap.source, 'health');
      expect(snap.failedResources, ['goals']);
      expect(snap.errorCount, 3);
      expect(snap.paymentParseFailed, 2);
      expect(snap.paymentParseFailureRate, 0.2);
      expect(snap.aiTokens7d, 1234);
      expect(snap.aiDegradations, 2);
      expect(snap.feedbackTotal, 5);
      expect(snap.feedbackPending, 2);
      expect(snap.slowRoutes.single.label, contains('GET /api/sync/pull'));

      final overviewOnly = MockClient((req) async {
        if (req.url.path == '/api/admin/overview') {
          return _jsonResp({
            'members': {'total': 2, 'active': 2, 'online': 1},
            'feedback_counts': {'total': 1, 'pending': 1},
            'payment_stats': {'total': 3, 'parse_failed': 1},
            'failed_resources': {'goals': 'HTTP 503'},
            'slowest_routes': [
              {'method': 'POST', 'path': '/api/ai/chat', 'max_ms': 900, 'errors': 2},
            ],
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops2 = AdminOpsService(client: overviewOnly, baseUrl: 'http://fake.local', apiKey: 'k');
      final snap2 = await ops2.fetchDiagnostics();
      expect(snap2.source, 'overview');
      expect(snap2.members, 2);
      expect(snap2.feedbackTotal, 1);
      expect(snap2.paymentParseFailed, 1);
      expect(snap2.failedResources.single, contains('goals'));
      expect(snap2.slowRoutes.single.path, '/api/ai/chat');

      final failClient = MockClient((req) async => _jsonResp({'message': 'not found'}, 404));
      final failOps = AdminOpsService(client: failClient, baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        () => failOps.fetchDiagnostics(),
        throwsA(isA<AdminOpsApiException>().having((e) => e.statusCode, 'status', 404)),
      );
    });

    test('askDiagnostics：POST strict {question}，解析实际响应字段（evidence_status/ai_*）', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'question': '哪项同步失败？',
          'topic': 'sync',
          'supported': true,
          'evidence_status': 'ok',
          'answer': '证据：同步接口共 12 次请求，其中 1 个路由出现 5xx。',
          'evidence': [
            'GET /api/sync/pull: 请求 12，5xx 1，p95≈900ms',
          ],
          'summary': {'sync_requests': 12},
          'ai_used': false,
          'ai_summary': null,
          'ai_error': null,
          'elevation_id': 'el-diag',
          'generated_at': '2026-12-21T10:00:00Z',
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final ans = await ops.askDiagnostics(question: ' 哪项同步失败？ ', elevationId: 'el-diag');
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/admin/diagnostics/ask');
      expect(captured.headers['X-Elevation-Id'], 'el-diag');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body, {'question': '哪项同步失败？'});
      expect(ans.question, '哪项同步失败？');
      expect(ans.topic, 'sync');
      expect(ans.answer, contains('12 次请求'));
      expect(ans.evidence.single, contains('5xx 1'));
      expect(ans.evidenceStatus, 'ok');
      expect(ans.insufficientEvidence, isFalse);
      expect(ans.readOnly, isTrue);
      expect(ans.aiUsed, isFalse);

      // 证据不足 + useAi=true 时发送 useAi。
      final insufficientClient = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'question': '哪项同步失败？',
          'topic': 'sync',
          'supported': true,
          'evidence_status': 'insufficient',
          'answer': '证据不足：当前进程窗口中尚未记录到同步接口请求样本。',
          'evidence': <String>[],
          'summary': {'sync_requests': 0},
          'ai_used': false,
          'ai_summary': null,
          'ai_error': 'LLM 未配置，仅返回确定性回答',
          'elevation_id': 'el-diag',
          'generated_at': '2026-12-21T10:00:00Z',
        });
      });
      final ops2 = AdminOpsService(client: insufficientClient, baseUrl: 'http://fake.local', apiKey: 'k');
      final ans2 = await ops2.askDiagnostics(
        question: '哪项同步失败？',
        elevationId: 'el-diag',
        useAi: true,
      );
      final body2 = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body2, {'question': '哪项同步失败？', 'useAi': true});
      expect(ans2.insufficientEvidence, isTrue);
      expect(ans2.evidenceStatus, 'insufficient');
      expect(ans2.uncertainty, isNotEmpty);
      expect(ans2.aiError, contains('LLM 未配置'));

      await expectLater(
        () => ops.askDiagnostics(question: 'x', elevationId: ''),
        throwsA(isA<AdminOpsApiException>().having((e) => e.statusCode, 'status', 403)),
      );
    });
  });

  group('家庭意见箱 API', () {
    test('submitFamilyFeedback：POST /api/feedback strict 白名单（无 category_label/source_category/platform）', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'feedback': {
            'id': 'fb-1',
            'owner_id': 'm1',
            'category': 'need_convenience',
            'text': '希望更快',
            'page': '系统健康',
            'action': 'open_feedback',
            'app_version': '2.2.0',
            'status': 'open',
            'created_at': '2026-12-21T10:00:00Z',
            'updated_at': '2026-12-21T10:00:00Z',
          },
        }, 201);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'top-secret-key');
      final item = await ops.submitFamilyFeedback(
        category: '希望更方便',
        text: '希望更快',
        page: '系统健康',
        action: 'open_feedback',
        appVersion: '2.2.0',
      );
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/feedback');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body.keys.toSet(), <String>{'category', 'text', 'page', 'action', 'app_version'});
      expect(body['category'], 'need_convenience');
      expect(body['text'], '希望更快');
      expect(body['page'], '系统健康');
      expect(body['action'], 'open_feedback');
      expect(body['app_version'], '2.2.0');
      expect(body.containsKey('category_label'), isFalse);
      expect(body.containsKey('source_category'), isFalse);
      expect(body.containsKey('platform'), isFalse);
      expect(body.containsKey('api_key'), isFalse);
      expect(body.containsKey('confirm_api_key'), isFalse);
      expect(captured.body, isNot(contains('top-secret-key')));
      expect(item.id, 'fb-1');
      expect(item.category, 'need_convenience');
      expect(item.categoryLabel, '希望更方便');
      expect(item.status, FamilyFeedbackStatuses.open);
      expect(item.statusLabel, '待处理');
    });

    test('listFamilyFeedback：GET category/status/all=1 + 解析 {scope,feedback}；状态枚举对齐', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.method == 'GET') {
          return _jsonResp({
            'scope': 'all',
            'feedback': [
              {
                'id': 'fb-1',
                'owner_id': 'm1',
                'owner_name': '小满',
                'category': 'idea',
                'text': '想要周报导出',
                'page': '家庭意见箱',
                'action': 'submit',
                'app_version': '2.3.0',
                'status': 'triaged',
                'created_at': '2026-12-21T08:00:00Z',
                'updated_at': '2026-12-21T09:00:00Z',
              },
            ],
          });
        }
        return _jsonResp({
          'ok': true,
          'feedback': {
            'id': 'fb-1',
            'owner_id': 'm1',
            'category': 'idea',
            'text': '想要周报导出',
            'status': 'done',
            'created_at': '2026-12-21T08:00:00Z',
            'updated_at': '2026-12-21T10:00:00Z',
          },
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final list = await ops.listFamilyFeedback(
        category: '想法',
        status: '已审阅',
        all: true,
      );
      final get = requests.last;
      expect(get.url.path, '/api/feedback');
      expect(get.url.queryParameters['category'], 'idea');
      expect(get.url.queryParameters['status'], 'triaged');
      expect(get.url.queryParameters['all'], '1');
      expect(get.url.queryParameters.containsKey('owner_id'), isFalse);
      expect(get.url.queryParameters.containsKey('limit'), isFalse);
      final item = list.single;
      expect(item.ownerName, '小满');
      expect(item.categoryLabel, '想法');
      expect(item.status, FamilyFeedbackStatuses.triaged);
      expect(item.statusCode, 'triaged');
      expect(item.statusLabel, '已审阅');
      expect(item.page, '家庭意见箱');
      expect(item.appVersion, '2.3.0');

      // 状态枚举映射：pending/reviewed/rejected 旧值映射到新枚举。
      expect(FamilyFeedbackStatuses.codeOf('待处理'), 'open');
      expect(FamilyFeedbackStatuses.codeOf('已审阅'), 'triaged');
      expect(FamilyFeedbackStatuses.codeOf('已完成'), 'done');
      expect(FamilyFeedbackStatuses.codeOf('不处理'), 'wontfix');
      expect(FamilyFeedbackStatuses.codeOf('pending'), 'open');
      expect(FamilyFeedbackStatuses.codeOf('reviewed'), 'triaged');
      expect(FamilyFeedbackStatuses.codeOf('rejected'), 'wontfix');
      expect(FamilyFeedbackStatuses.labelOf('open'), '待处理');
      expect(FamilyFeedbackStatuses.labelOf('triaged'), '已审阅');
      expect(FamilyFeedbackStatuses.labelOf('done'), '已完成');
      expect(FamilyFeedbackStatuses.labelOf('wontfix'), '不处理');
    });

    test('updateFamilyFeedback：PATCH 仅发送 {status}（无 private_note/review_note）', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        return _jsonResp({
          'ok': true,
          'feedback': {
            'id': 'fb-1',
            'owner_id': 'm1',
            'owner_name': '小满',
            'category': 'fault',
            'text': '同步失败',
            'status': 'done',
            'created_at': '2026-12-21T08:00:00Z',
            'updated_at': '2026-12-21T10:00:00Z',
          },
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final updated = await ops.updateFamilyFeedback('fb-1', status: '已完成');
      final patch = requests.single;
      expect(patch.method, 'PATCH');
      expect(patch.url.path, '/api/feedback/fb-1');
      final body = jsonDecode(patch.body) as Map<String, dynamic>;
      expect(body, {'status': 'done'});
      expect(body.containsKey('private_note'), isFalse);
      expect(body.containsKey('review_note'), isFalse);
      expect(updated?.status, 'done');
      expect(updated?.statusLabel, '已完成');

      await ops.updateFamilyFeedback('fb-1', status: '不处理');
      final body2 = jsonDecode(requests.last.body) as Map<String, dynamic>;
      expect(body2, {'status': 'wontfix'});
    });
  });

  group('每周维护报告 API', () {
    Map<String, dynamic> serverStats({bool sufficient = true}) => <String, dynamic>{
          'week_start': '2026-12-14',
          'week_end': '2026-12-20',
          'window_start': '2026-12-13T16:00:00.000Z',
          'window_end': '2026-12-20T16:00:00.000Z',
          'generated_at': '2026-12-21T03:00:00Z',
          'privacy': '仅聚合统计与成员主动提交的意见文本',
          'anomalies': {
            'http_5xx_process': 1,
            'audit_failures_week': 2,
            'audit_failures_samples': <Map<String, dynamic>>[],
            'payment_pending_needs_amount': 0,
            'backup_last_status': 'ok',
            'backup_error_count': 0,
            'count': 3,
            'note': 'count = 进程内 HTTP 5xx + 审计失败',
          },
          'slowest': [
            {
              'route': '/api/sync/pull',
              'method': 'GET',
              'p95_ms_approx': 900,
              'avg_ms': 320,
              'requests': 12,
              'errors_5xx': 1,
            },
          ],
          'backlog': {
            'payment_pending': 1,
            'payment_pending_needs_amount': 0,
            'feedback_open': 2,
            'feedback_triaged': 1,
            'backup_last_failed': false,
            'backup_overdue': false,
          },
          'capacity': {
            'db_size_bytes': 1048576,
            'uploads_size_bytes': 2048,
            'disk_free_bytes': 500000000,
            'disk_total_bytes': 1000000000,
            'disk_used_pct': 50.0,
            'backup_count': 3,
            'backup_effective_keep': 7,
            'backup_last_at': '2026-12-21T03:00:00Z',
            'backup_next_run_at': '2026-12-22T03:00:00+08:00',
            'backup_timezone': 'Asia/Shanghai',
          },
          'costs': null,
          'feedback': {
            'total_week': 4,
            'by_category_week': {'fault': 2, 'idea': 2},
            'status_open_all': {'open': 1, 'triaged': 2, 'done': 1},
            'items_week': [
              {'category': 'fault', 'text': '同步失败', 'status': 'open', 'created_at': '2026-12-15T08:00:00Z'},
            ],
            'repeated': [
              {'category': 'fault', 'text_sample': '同步失败', 'count': 2},
            ],
          },
          'sample': {
            'sufficient': sufficient,
            'sample_note': sufficient ? '样本充足' : '样本不足：本周主动反馈 1 条（阈值 3）',
            'feedback_week_count': sufficient ? 4 : 1,
            'feedback_threshold': 3,
            'request_samples': 5,
            'request_threshold': 1,
          },
        };

    Map<String, dynamic> serverReport({
      String id = 'w-1',
      String status = 'draft',
      bool aiUsed = true,
      String? aiError,
      bool sufficient = true,
      Map<String, dynamic>? ai,
    }) =>
        <String, dynamic>{
          'id': id,
          'week_start': '2026-12-14',
          'week_end': '2026-12-20',
          'generated_at': '2026-12-21T03:00:00Z',
          'generated_by': 'm-admin',
          'status': status,
          'ai_used': aiUsed,
          'ai_error': aiError,
          'notes': null,
          'stats': serverStats(sufficient: sufficient),
          'ai': ai,
        };

    test('listWeeklyReports：{settings,reports} 与服务端 stats/ai 字段解析', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/admin/maintenance/weekly') {
          return _jsonResp({
            'settings': {'paused': false, 'updated_by': null, 'updated_at': null},
            'reports': [
              serverReport(
                ai: {
                  'causes': ['同步失败集中在 goals'],
                  'evidence': ['sync_errors.goals=503'],
                  'minimal_validation': ['重试 goals 单资源'],
                  'existing_features': ['仅重试失败项'],
                  'next_week_suggestions': ['观察 goals 失败率'],
                  'confidence': 'medium',
                  'sample_note': '样本充足',
                  'model_used': 'fake-model',
                  'source': 'llm',
                },
              ),
            ],
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final list = await ops.listWeeklyReports();
      expect(list.reports.length, 1);
      expect(list.paused, isFalse);
      expect(list.timezone, 'Asia/Shanghai');
      final r = list.reports.first;
      expect(r.id, 'w-1');
      expect(r.periodStart, '2026-12-14');
      expect(r.periodEnd, '2026-12-20');
      expect(r.createdAt, '2026-12-21T03:00:00Z');
      expect(r.useAi, isTrue);
      expect(r.reviewStatus, 'pending'); // 服务端 status=draft 归一为待审阅
      expect(r.sufficient, isTrue);
      expect(r.stats?.anomalies, contains('3'));
      expect(r.stats?.anomalies, contains('进程 5xx 1'));
      expect(r.stats?.slowestSample, contains('GET /api/sync/pull'));
      expect(r.stats?.slowestSample, contains('p95≈900ms'));
      expect(r.stats?.backlog, contains('待处理支付 1'));
      expect(r.stats?.backlog, contains('意见待处理 2'));
      expect(r.stats?.capacity, contains('数据库'));
      expect(r.stats?.capacity, contains('备份 3 份'));
      expect(r.stats?.cost, '—');
      expect(r.stats?.duplicateFeedback, contains('[fault] ×2'));
      expect(r.stats?.sampleCount, 4);
      expect(r.ai?.hypotheses.single, contains('goals'));
      expect(r.ai?.evidence.single, contains('sync_errors.goals=503'));
      expect(r.ai?.minimalVerification.single, contains('重试'));
      expect(r.ai?.existingFeatures.single, contains('仅重试失败项'));
      expect(r.ai?.nextWeek.single, contains('观察 goals 失败率'));
    });

    test('generateWeeklyReport：strict {useAi}；useAi=true 需用途 weekly 的 X-Elevation-Id', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.url.path == '/api/admin/maintenance/weekly/run') {
          return _jsonResp({
            'ok': true,
            'paused': false,
            'ai_skipped_reason': 'insufficient_sample',
            'report': serverReport(
              id: 'w-2',
              aiUsed: false,
              aiError: '样本不足，已跳过 AI 分析（样本不足：本周主动反馈 1 条）',
              sufficient: false,
            ),
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');

      final generated = await ops.generateWeeklyReport(useAi: true, elevationId: 'el-weekly');
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/api/admin/maintenance/weekly/run');
      expect(req.headers['X-Elevation-Id'], 'el-weekly');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body, {'useAi': true});
      expect(body.containsKey('use_ai'), isFalse);
      expect(body.containsKey('ai'), isFalse);
      expect(generated?.id, 'w-2');
      expect(generated?.sufficient, isFalse);
      expect(generated?.aiError, contains('样本不足'));
      expect(generated?.hasAi, isFalse);
      expect(generated?.useAi, isFalse);

      // useAi=false：不需要提权头，请求体 {useAi:false}。
      await ops.generateWeeklyReport(useAi: false);
      final req2 = requests.last;
      expect(req2.headers.containsKey('X-Elevation-Id'), isFalse);
      expect(jsonDecode(req2.body), {'useAi': false});

      // useAi=true 且缺少提权：直接拒绝且不发请求。
      final before = requests.length;
      await expectLater(
        () => ops.generateWeeklyReport(useAi: true),
        throwsA(isA<AdminOpsApiException>().having((e) => e.statusCode, 'status', 403)),
      );
      expect(requests.length, before);
    });

    test('updateWeeklyReport：POST /:id/review strict {status,notes}；setWeeklyPaused：PATCH /settings', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.url.path == '/api/admin/maintenance/weekly/w-1/review') {
          return _jsonResp({
            'ok': true,
            'report': serverReport(id: 'w-1', status: 'reviewed'),
          });
        }
        if (req.url.path == '/api/admin/maintenance/weekly/settings' &&
            req.method == 'PATCH') {
          return _jsonResp({
            'ok': true,
            'settings': {'paused': true, 'updated_by': 'm-admin', 'updated_at': '2026-12-21T10:00:00Z'},
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final updated = await ops.updateWeeklyReport('w-1', reviewStatus: 'reviewed', reviewNote: '已看');
      final post = requests.first;
      expect(post.method, 'POST');
      expect(post.url.path, '/api/admin/maintenance/weekly/w-1/review');
      final body = jsonDecode(post.body) as Map<String, dynamic>;
      expect(body, {'status': 'reviewed', 'notes': '已看'});
      expect(body.containsKey('review_status'), isFalse);
      expect(body.containsKey('review_note'), isFalse);
      expect(updated?.reviewStatus, 'reviewed');

      // 仅备注：只发 notes，不强制带 status。
      await ops.updateWeeklyReport('w-1', reviewNote: '补充备注');
      final body2 = jsonDecode(requests.last.body) as Map<String, dynamic>;
      expect(body2, {'notes': '补充备注'});

      // draft 状态映射 + 清空备注发送 null。
      await ops.updateWeeklyReport('w-1', reviewStatus: 'draft', reviewNote: '  ');
      final body3 = jsonDecode(requests.last.body) as Map<String, dynamic>;
      expect(body3, {'status': 'draft', 'notes': null});

      final paused = await ops.setWeeklyPaused(true);
      expect(paused, isTrue);
      final patch = requests.last;
      expect(patch.method, 'PATCH');
      expect(patch.url.path, '/api/admin/maintenance/weekly/settings');
      expect(jsonDecode(patch.body), {'paused': true});
      expect(
        requests.map((r) => '${r.method} ${r.url.path}'),
        isNot(contains('POST /api/admin/maintenance/weekly/pause')),
      );
    });

    test('exportWeeklyReport：md 为纯文本不 jsonDecode；json 返回 {report,exported_at}', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.url.queryParameters['format'] == 'json') {
          return _jsonResp({
            'report': serverReport(id: 'w-1', status: 'reviewed'),
            'exported_at': '2026-12-21T10:00:00Z',
          });
        }
        return _textResp('# LifeOS 每周维护报告 · 2026-12-14 ~ 2026-12-20\n\n- 私有边界：仅聚合统计');
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final md = await ops.exportWeeklyReport('w-1');
      expect(requests.last.method, 'GET');
      expect(requests.last.url.path, '/api/admin/maintenance/weekly/w-1/export');
      expect(requests.last.url.queryParameters['format'], 'md');
      expect(md, startsWith('# LifeOS 每周维护报告'));
      expect(md, contains('私有边界'));

      final js = await ops.exportWeeklyReport('w-1', format: 'json');
      expect(requests.last.url.queryParameters['format'], 'json');
      expect(js, contains('"report"'));
      expect(js, contains('"exported_at"'));

      final errClient = MockClient((req) async => _jsonResp({'message': '周报不存在'}, 404));
      final errOps = AdminOpsService(client: errClient, baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        () => errOps.exportWeeklyReport('missing'),
        throwsA(isA<AdminOpsApiException>()
            .having((e) => e.statusCode, 'status', 404)
            .having((e) => e.message, 'message', contains('周报不存在'))),
      );
    });

    test('buildWeeklyReportMarkdown：分区、AI 回退与「不自动改动排期」声明', () {
      const report = WeeklyMaintenanceReport(
        id: 'w-9',
        periodStart: '2026-12-14',
        periodEnd: '2026-12-20',
        sufficient: false,
        stats: WeeklyMaintenanceStats(
          anomalies: '4',
          slowestSample: 'GET /api/x 900ms',
          backlog: '2',
          capacity: '磁盘 80%',
          cost: '¥2',
          duplicateFeedback: '1',
          sufficient: false,
        ),
        ai: WeeklyAiAdvice(
          hypotheses: ['AI 假设 A'],
          evidence: ['证据 B'],
          minimalVerification: ['验证 C'],
          existingFeatures: ['已有 D'],
          nextWeek: ['下周 E'],
        ),
      );
      final md = buildWeeklyReportMarkdown(report);
      for (final token in const [
        '# 每周维护报告（w-9）',
        '## 确定性统计',
        '样本不足',
        '异常次数：4',
        '最慢样本：GET /api/x 900ms',
        '积压：2',
        '容量：磁盘 80%',
        '费用：¥2',
        '重复反馈：1',
        '## AI 建议',
        '### 原因假设',
        '- AI 假设 A',
        '### 证据',
        '### 最小验证',
        '### 已有功能',
        '### 下周建议',
        '报告不自动改动排期与业务',
      ]) {
        expect(md, contains(token), reason: '缺少 $token');
      }
      const fallbackReport = WeeklyMaintenanceReport(
        id: 'w-10',
        aiError: 'ai_timeout',
        useAi: true,
      );
      final md2 = buildWeeklyReportMarkdown(fallbackReport);
      expect(md2, contains('AI 建议生成失败：ai_timeout'));
      expect(md2, contains('无 AI 建议'));
    });
  });

  group('功能实验范围 API', () {
    test('listExperiments 解析 {features,effective,config}；未配置默认开启', () async {
      final client = MockClient((req) async => _jsonResp({
            'member_id': 'm1',
            'role': 'admin',
            'features': [
              'sources.fetch',
              'ai.web',
              'search.external',
              'briefing.external',
              'offsite',
              'weekly_ai',
            ],
            'effective': {
              'sources.fetch': true,
              'ai.web': true,
              'search.external': false,
              'briefing.external': true,
              'offsite': true,
              'weekly_ai': true,
            },
            'config': [
              {
                'feature_id': 'sources.fetch',
                'configured': true,
                'scope': 'self',
                'member_ids': <String>[],
                'updated_by': 'm1',
                'updated_at': '2026-12-21T10:00:00Z',
              },
              {
                'feature_id': 'ai.web',
                'configured': false,
                'scope': null,
                'member_ids': <String>[],
                'updated_by': null,
                'updated_at': null,
              },
              {
                'feature_id': 'offsite',
                'configured': true,
                'scope': 'selected',
                'member_ids': ['m1', 'm2'],
                'updated_by': 'm1',
                'updated_at': '2026-12-21T10:00:00Z',
              },
            ],
            'note': '未配置的功能默认开启；停用仅暂停新的外部调用/定时任务',
          }));
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final list = await ops.listExperiments();
      expect(list.length, 6);
      final sources = list.firstWhere((e) => e.id == 'sources.fetch');
      expect(sources.scope, 'self');
      expect(sources.configured, isTrue);
      final aiWeb = list.firstWhere((e) => e.id == 'ai.web');
      expect(aiWeb.scope, 'family');
      expect(aiWeb.configured, isFalse);
      final offsite = list.firstWhere((e) => e.id == 'offsite');
      expect(offsite.scope, 'selected');
      expect(offsite.memberIds, ['m1', 'm2']);
      final search = list.firstWhere((e) => e.id == 'search.external');
      expect(search.scope, 'off');
      expect(search.configured, isFalse);
      final weeklyAi = list.firstWhere((e) => e.id == 'weekly_ai');
      expect(weeklyAi.scope, 'family');
      expect(weeklyAi.configured, isFalse);

      // 范围标签与服务端枚举对应。
      expect(FeatureExperiment.scopeLabel('off'), '关闭');
      expect(FeatureExperiment.scopeLabel('self'), '仅自己');
      expect(FeatureExperiment.scopeLabel('selected'), '指定成员');
      expect(FeatureExperiment.scopeLabel('family'), '全家');
      expect(FeatureExperiment.normalizeScope('members'), 'selected');
      expect(FeatureExperiment.normalizeScope('all'), 'family');
    });

    test('updateExperiment：PUT strict {scope, member_ids?}（selected 才带 member_ids，无 PATCH 回退）', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        if (req.method == 'PUT' && req.url.path.endsWith('/experiment')) {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          return _jsonResp({
            'ok': true,
            'experiment': {
              'feature_id': 'sources.fetch',
              'scope': body['scope'],
              'member_ids': body['member_ids'] ?? <String>[],
              'updated_by': 'm1',
              'updated_at': '2026-12-21T10:00:00Z',
            },
          });
        }
        return _jsonResp({'message': 'not found'}, 404);
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');

      final updated = await ops.updateExperiment('sources.fetch', scope: 'family');
      final put = requests.single;
      expect(put.method, 'PUT');
      expect(put.url.path, '/api/admin/features/sources.fetch/experiment');
      final body = jsonDecode(put.body) as Map<String, dynamic>;
      expect(body, {'scope': 'family'});
      expect(body.containsKey('member_ids'), isFalse);
      expect(updated.id, 'sources.fetch');
      expect(updated.scope, 'family');

      // 旧值 alias：all→family，members→selected。
      final alias = await ops.updateExperiment('sources.fetch', scope: 'all');
      expect(jsonDecode(requests.last.body), {'scope': 'family'});
      expect(alias.scope, 'family');

      final selected = await ops.updateExperiment('sources.fetch', scope: 'members', memberIds: ['m2']);
      final lastBody = jsonDecode(requests.last.body) as Map<String, dynamic>;
      expect(lastBody, {'scope': 'selected', 'member_ids': ['m2']});
      expect(selected.scope, 'selected');
      expect(selected.memberIds, ['m2']);

      // selected 未选成员：本地拒绝，不发请求。
      final before = requests.length;
      await expectLater(
        () => ops.updateExperiment('sources.fetch', scope: 'selected'),
        throwsA(isA<AdminOpsApiException>().having((e) => e.statusCode, 'status', 400)),
      );
      expect(requests.length, before);
    });

    test('listExperiments 兼容旧服务端 experiments 映射', () async {
      final client = MockClient((req) async => _jsonResp({
            'experiments': {
              'sources.fetch': {'scope': 'self'},
              'unknown.feature': {'scope': 'members', 'member_ids': ['m1', 'm2'], 'label': '未知实验'},
            },
          }));
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final list = await ops.listExperiments();
      expect(list.map((e) => e.id), containsAll(<String>['sources.fetch', 'unknown.feature']));
      final unknown = list.firstWhere((e) => e.id == 'unknown.feature');
      expect(unknown.scope, 'selected');
      expect(unknown.memberIds, ['m1', 'm2']);
      expect(unknown.displayLabel, '未知实验');
    });

    test('T20：空配置 6 开 5 关区分 default_enabled / effective / 缺字段与未知范围不预选全家', () async {
      final client = MockClient((req) async => _jsonResp({
            'member_id': 'm-admin-2',
            'role': 'admin',
            'features': [
              'sources.fetch',
              'purchase_flow.write',
              'import.commit',
              'receipt.write',
              'missing.fields',
              'unknown.scope',
            ],
            'effective': {
              'sources.fetch': true,
              'purchase_flow.write': false,
              'import.commit': false,
              'receipt.write': false,
              'unknown.scope': false,
            },
            'config': [
              {
                'feature_id': 'sources.fetch',
                'configured': false,
                'default_enabled': true,
                'scope': null,
                'member_ids': <String>[],
                'updated_by': null,
                'updated_at': null,
              },
              {
                'feature_id': 'purchase_flow.write',
                'configured': false,
                'default_enabled': false,
                'scope': null,
                'member_ids': <String>[],
                'updated_by': null,
                'updated_at': null,
              },
              {
                'feature_id': 'import.commit',
                'configured': true,
                'default_enabled': false,
                'scope': 'self',
                'member_ids': <String>[],
                'updated_by': 'm-admin-1',
                'updated_at': '2026-12-29T01:00:00Z',
              },
              {
                'feature_id': 'unknown.scope',
                'configured': true,
                'default_enabled': false,
                'scope': 'canary_unknown',
                'member_ids': <String>[],
                'updated_by': 'm-admin-1',
                'updated_at': '2026-12-29T01:00:00Z',
              },
            ],
          }));
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final list = await ops.listExperiments();

      final sources = list.firstWhere((e) => e.id == 'sources.fetch');
      expect(sources.configured, isFalse);
      expect(sources.defaultEnabled, isTrue);
      expect(sources.effectiveEnabled, isTrue);
      expect(sources.effectiveScopeLabel, '默认开启');
      expect(sources.selfStatusLabel, '我可用');

      final pf = list.firstWhere((e) => e.id == 'purchase_flow.write');
      expect(pf.isWriteFeature, isTrue);
      expect(pf.configured, isFalse);
      expect(pf.defaultEnabled, isFalse);
      expect(pf.scope, 'off');
      expect(pf.effectiveEnabled, isFalse);
      expect(pf.effectiveScopeLabel, '默认关闭');
      expect(pf.selfStatusLabel, '我不可用');

      final imp = list.firstWhere((e) => e.id == 'import.commit');
      expect(imp.configured, isTrue);
      expect(imp.scope, 'self');
      expect(imp.updatedBy, 'm-admin-1');
      expect(imp.effectiveScopeLabel, '仅设置者');
      expect(imp.selfStatusLabel, '我不可用');

      // 仅在 features+effective 中出现（旧接口无 config）
      final receipt = list.firstWhere((e) => e.id == 'receipt.write');
      expect(receipt.hasConfig, isFalse);
      expect(receipt.effectiveEnabled, isFalse);
      expect(receipt.effectiveScopeLabel, '仅知本人不可用');

      // 缺字段 & 未知 scope：绝不预选全家
      final missing = list.firstWhere((e) => e.id == 'missing.fields');
      expect(missing.scopeKnown, isFalse);
      expect(missing.scope, isEmpty);
      expect(missing.effectiveScopeLabel, '待核实');

      final unk = list.firstWhere((e) => e.id == 'unknown.scope');
      expect(unk.scopeKnown, isFalse);
      expect(unk.scope, isEmpty);
      expect(unk.effectiveScopeLabel, '待核实');

      expect(
        formatFeatureDisabledMessage('import.commit', isAdmin: false, retainedHint: '文件已保留'),
        contains('账单关联预检/提交未对你开放，文件已保留'),
      );
      expect(
        formatFeatureDisabledMessage('purchase_flow.write', isAdmin: true),
        contains('运维 → 功能实验范围'),
      );
    });
  });

  group('服务端备份状态 API', () {
    test('getServerBackupStatus 解析 getBackupStatus 实际形状（保留份数/来源/目录/最近校验/下次计划/时区）', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResp({
          'timezone': 'Asia/Shanghai',
          'schedule': '0 3 * * *',
          'next_run_at': '2026-12-21T19:00:00.000Z',
          'next_run_local': '2026-12-22T03:00:00+08:00',
          'effective_keep': 14,
          'keep_source': 'env',
          'default_keep': 7,
          'legacy_default_keep': 14,
          'db_path': '/data/lifeos.db',
          'uploads_dir': '/data/uploads',
          'backup_dir': '/data/backups',
          'count': 9,
          'last_backup': {
            'name': '2026-12-21T030000Z',
            'batch': '2026-12-21T030000Z',
            'created_at': '2026-12-21T03:00:00Z',
            'verified': true,
            'valid_manifest': true,
            'size_bytes': 4096,
            'uploads_files': 3,
            'uploads_bytes': 2048,
            'path': '/data/backups/2026-12-21T030000Z',
          },
          'last_attempt': {
            'status': 'ok',
            'at': '2026-12-21T03:00:05Z',
            'success_at': '2026-12-21T03:00:05Z',
            'error': null,
            'success_count': 10,
            'error_count': 0,
          },
        });
      });
      final ops = AdminOpsService(client: client, baseUrl: 'http://fake.local', apiKey: 'k');
      final s = await ops.getServerBackupStatus();
      expect(captured.method, 'GET');
      expect(captured.url.path, '/api/admin/backup');
      expect(s.effectiveKeep, 14);
      expect(s.keepSource, 'env');
      expect(s.keepSourceLabel, '环境变量');
      expect(s.backupDir, '/data/backups');
      expect(s.timezone, 'Asia/Shanghai');
      expect(s.nextRunLocal, '2026-12-22T03:00:00+08:00');
      expect(s.count, 9);
      expect(s.lastBackup?.name, '2026-12-21T030000Z');
      expect(s.lastBackup?.isVerified, isTrue);
      expect(s.lastBackup?.path, '/data/backups/2026-12-21T030000Z');
      expect(s.lastAttempt?.successAt, '2026-12-21T03:00:05Z');
      // 服务端 KeepSource 枚举取值标签。
      expect(const ServerBackupStatus(keepSource: 'override').keepSourceLabel, '显式配置');
      expect(const ServerBackupStatus(keepSource: 'legacy_env').keepSourceLabel, '旧环境变量（默认 14）');
      expect(const ServerBackupStatus(keepSource: 'default').keepSourceLabel, '新实例默认 7');
    });
  });
}
