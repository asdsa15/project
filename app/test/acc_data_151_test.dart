import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ApiError implements Exception {
  _ApiError(this.status, this.message);
  final int status;
  final String message;
}

/// LifeOS 1.5.1 数据层测试用的内存假服务端：记录每个请求的方法/路径/query/body，
/// 支持增量列表协议、写路径 PUT/DELETE、账单导入、周期账执行与照片上传。
class _FakeApi {
  _FakeApi(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final List<Map<String, dynamic>> requests = [];
  final Map<String, List<Map<String, dynamic>>> store = {};
  final Map<String, int> _seq = {};

  /// POST 路径 → 状态码（模拟失败）。
  final Map<String, int> failPost = {};
  final Map<String, String> failPostMessage = {};

  /// POST /api/uploads/photo 的响应覆写（如返回空 url）。
  Map<String, dynamic>? photoResponse;

  /// POST /api/transactions/import 时服务端将写入的交易行 / 响应覆写。
  List<Map<String, dynamic>> importRows = [];
  Map<String, dynamic>? importResponse;

  /// POST /api/recurring/run 时服务端将写入的交易行 / 响应覆写。
  List<Map<String, dynamic>> recurringRows = [];
  Map<String, dynamic>? recurringResponse;

  void seed(String resource, Map<String, dynamic> row) {
    final seq = (_seq[resource] ?? 0) + 1;
    _seq[resource] = seq;
    store.putIfAbsent(resource, () => <Map<String, dynamic>>[]).add(
      <String, dynamic>{...row, 'change_seq': seq},
    );
  }

  List<Map<String, dynamic>> requestsTo(String method, String path) => requests
      .where((r) => r['method'] == method && r['path'] == path)
      .toList();

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final query = Map<String, String>.from(req.uri.queryParameters);
    final rawBody = await utf8.decoder.bind(req).join();
    Map<String, dynamic>? body;
    if (rawBody.trim().isNotEmpty) {
      try {
        body = Map<String, dynamic>.from(jsonDecode(rawBody) as Map);
      } catch (_) {
        body = null;
      }
    }
    requests.add(<String, dynamic>{
      'method': req.method,
      'path': path,
      'query': query,
      'body': body,
      'raw': rawBody,
      'apiKey': req.headers.value('x-api-key'),
      'contentType': req.headers.contentType?.mimeType,
    });
    try {
      Map<String, dynamic> result;
      final failStatus = req.method == 'POST' ? failPost[path] : null;
      if (failStatus != null) {
        throw _ApiError(failStatus, failPostMessage[path] ?? 'post failed');
      }
      if (req.method == 'GET' && path == '/api/me') {
        result = {
          'member': {'id': 'u1', 'name': '测试', 'role': 'member'},
        };
      } else if (req.method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (req.method == 'GET' && path == '/api/family/members') {
        result = {'members': []};
      } else if (req.method == 'GET' && path == '/api/recycle') {
        result = {'items': [], 'has_more': false, 'next_cursor': null};
      } else if (req.method == 'POST' && path == '/api/transactions/import') {
        for (final r in importRows) {
          seed('transactions', Map<String, dynamic>.from(r));
        }
        result =
            importResponse ??
            {'imported': importRows.length, 'skipped': 0, 'errors': []};
      } else if (req.method == 'POST' && path == '/api/recurring/run') {
        for (final r in recurringRows) {
          seed('transactions', Map<String, dynamic>.from(r));
        }
        result =
            recurringResponse ??
            {'created': recurringRows.length, 'skipped': 0};
      } else if (req.method == 'POST' && path == '/api/uploads/photo') {
        result =
            photoResponse ??
            {
              'filename': 'photo-1.jpg',
              'url': '/uploads/photo-1.jpg',
              'size': 5,
            };
      } else if (req.method == 'GET' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        if (query.containsKey('after_seq')) {
          final after = int.tryParse(query['after_seq']!) ?? 0;
          final all = (store[resource] ?? const <Map<String, dynamic>>[])
              .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
              .toList();
          result = {
            'items': all,
            'has_more': false,
            'next_cursor': all.isEmpty ? null : '${all.last['change_seq']}',
            'next_seq': _seq[resource] ?? 0,
          };
        } else {
          result = {
            'items': store[resource] ?? const <Map<String, dynamic>>[],
            'next_offset': null,
          };
        }
      } else if (req.method == 'PUT' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final b = body ?? <String, dynamic>{};
        final key = (resource == 'member-settings'
                ? (b['owner_id'] ?? b['id'] ?? 'me')
                : (b['id'] ?? ''))
            .toString();
        final rows = store.putIfAbsent(
          resource,
          () => <Map<String, dynamic>>[],
        );
        final seq = (_seq[resource] ?? 0) + 1;
        _seq[resource] = seq;
        final idx = rows.indexWhere(
          (r) =>
              (resource == 'member-settings'
                      ? (r['owner_id'] ?? r['id'] ?? 'me')
                      : (r['id'] ?? ''))
                  .toString() ==
              key,
        );
        if (idx >= 0) {
          final merged = <String, dynamic>{
            ...rows[idx],
            ...b,
            'id': rows[idx]['id'] ?? b['id'] ?? key,
            'deleted_at': null,
            'change_seq': seq,
          };
          rows[idx] = merged;
          result = {'ok': true, 'row': merged};
        } else {
          final row = <String, dynamic>{
            ...b,
            'id': b['id'] ?? key,
            'change_seq': seq,
          };
          rows.add(row);
          result = {'ok': true, 'row': row};
        }
      } else if (req.method == 'DELETE' && path.startsWith('/api/')) {
        final rest = path.substring('/api/'.length);
        final slash = rest.indexOf('/');
        final resource = slash < 0 ? rest : rest.substring(0, slash);
        final id = Uri.decodeComponent(
          slash < 0 ? '' : rest.substring(slash + 1),
        );
        final seq = (_seq[resource] ?? 0) + 1;
        _seq[resource] = seq;
        for (final r in store[resource] ?? const <Map<String, dynamic>>[]) {
          if (r['id']?.toString() == id) {
            r['deleted_at'] = '2026-12-20T00:00:00.000Z';
            r['change_seq'] = seq;
          }
        }
        result = {'ok': true};
      } else {
        throw _ApiError(404, 'not found: ${req.method} $path');
      }
      req.response.statusCode =
          req.method == 'POST' && path == '/api/uploads/photo' ? 201 : 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(result));
    } on _ApiError catch (e) {
      req.response.statusCode = e.status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'message': e.message, 'error': e.message}));
    } catch (e) {
      req.response.statusCode = 500;
      req.response.write(jsonEncode({'message': '$e'}));
    }
    await req.response.close();
  }
}

void main() {
  late HttpServer server;
  late _FakeApi fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake = _FakeApi(server);
  });

  tearDown(() async {
    await server.close(force: true);
  });

  LifeOsApiClient newClient() => LifeOsApiClient(
    baseUrl: 'http://127.0.0.1:${server.port}',
    apiKey: 'fake-test-key',
  );

  /// 未配置服务器的本地 AppState：写路径只做乐观更新 + 入 outbox，不发网络请求，
  /// 方便直接断言本地列表、缓存与 outbox payload。
  AppState localState() {
    final s = AppState()
      ..serverUrl = ''
      ..apiKey = ''
      ..currentMember = {'id': 'u1', 'name': '测试', 'role': 'member'};
    addTearDown(s.dispose);
    return s;
  }

  /// 指向假服务端的已配置 AppState。
  AppState remoteState() {
    final s = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = 'fake-test-key';
    addTearDown(s.dispose);
    return s;
  }

  // ===== ApiClient 三方法 =====

  test('ApiClient.importTransactionsCsv：POST /api/transactions/import，body {csv} 并解析结果', () async {
    fake.importResponse = {
      'imported': 3,
      'skipped': 1,
      'errors': [
        {'row': 4, 'reason': 'bad amount'},
      ],
    };
    final res = await newClient().importTransactionsCsv('date,amount\n2026-12-01,12.5');
    expect(res['imported'], 3);
    expect(res['skipped'], 1);
    expect(res['errors'], hasLength(1));
    final req = fake.requestsTo('POST', '/api/transactions/import').single;
    expect(req['body'], {'csv': 'date,amount\n2026-12-01,12.5'});
    expect(req['apiKey'], 'fake-test-key');
    expect(req['contentType'], 'application/json');
  });

  test('ApiClient.runRecurringNow：POST /api/recurring/run 且无请求体，解析结果', () async {
    fake.recurringResponse = {'created': 2, 'skipped': 1};
    final res = await newClient().runRecurringNow();
    expect(res['created'], 2);
    expect(res['skipped'], 1);
    final req = fake.requestsTo('POST', '/api/recurring/run').single;
    // 无参数：_request 对无 body 的 POST 统一发 `{}`。
    expect(req['raw'], '{}');
    expect(req['body'], isEmpty);
    expect(req['apiKey'], 'fake-test-key');
  });

  test('ApiClient.uploadPhoto：POST /api/uploads/photo，默认 mime=image/jpeg、显式 mime 透传、解析 url', () async {
    final res = await newClient().uploadPhoto('aGVsbG8=');
    expect(res['url'], '/uploads/photo-1.jpg');
    var req = fake.requestsTo('POST', '/api/uploads/photo').single;
    expect(req['body'], {
      'image_base64': 'aGVsbG8=',
      'mime': 'image/jpeg',
    });

    await newClient().uploadPhoto('iVBORw0KGgo=', mime: 'image/png');
    req = fake.requestsTo('POST', '/api/uploads/photo').last;
    expect(req['body'], {
      'image_base64': 'iVBORw0KGgo=',
      'mime': 'image/png',
    });
  });

  test('ApiClient 新方法非 2xx 抛 ApiException（413 照片过大 / 400 导入失败）', () async {
    fake.failPost['/api/uploads/photo'] = 413;
    fake.failPostMessage['/api/uploads/photo'] = '照片超过 5MB 上限';
    await expectLater(
      newClient().uploadPhoto('eA=='),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 413)
            .having((e) => e.message, 'message', contains('5MB')),
      ),
    );

    fake.failPost['/api/transactions/import'] = 400;
    fake.failPostMessage['/api/transactions/import'] = 'csv 为空';
    await expectLater(
      newClient().importTransactionsCsv(''),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 400)
            .having((e) => e.message, 'message', contains('csv')),
      ),
    );

    fake.failPost['/api/recurring/run'] = 500;
    fake.failPostMessage['/api/recurring/run'] = 'run failed';
    await expectLater(
      newClient().runRecurringNow(),
      throwsA(
        isA<ApiException>().having((e) => e.statusCode, 'statusCode', 500),
      ),
    );
  });

  // ===== 周期账规则 =====

  test('saveRecurringRule 新增：生成 id、补 owner_id、amount num / day_of_month int / is_active 1 / start_date 字符串', () async {
    final s = localState();
    var notified = 0;
    s.addListener(() => notified++);
    await s.saveRecurringRule({
      'name': '房租',
      'amount': '1800.50',
      'type': 'expense',
      'category': '居住',
      'note': '每月五号',
      'day_of_month': '5',
      'start_date': '2026-12-05',
      'is_active': true,
    });
    expect(notified, greaterThan(0));
    expect(s.recurringRules, hasLength(1));
    final rule = s.recurringRules.single;
    expect(rule['id'], isA<String>());
    expect((rule['id'] as String).isNotEmpty, isTrue);
    expect(rule['owner_id'], 'u1');
    expect(rule['name'], '房租');
    expect(rule['amount'], isA<num>());
    expect(rule['amount'], 1800.5);
    expect(rule['day_of_month'], isA<int>());
    expect(rule['day_of_month'], 5);
    expect(rule['is_active'], isA<int>());
    expect(rule['is_active'], 1);
    expect(rule['start_date'], '2026-12-05');
    expect(rule['start_date'], isA<String>());

    final entry = s.outbox.entries.single;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'recurring-rules');
    expect(entry.id, rule['id']);
    expect(entry.payload['owner_id'], 'u1');
    expect(entry.payload['amount'], 1800.5);
    expect(entry.payload['day_of_month'], 5);
    expect(entry.payload['is_active'], 1);
    expect(entry.payload['start_date'], '2026-12-05');

    final prefs = await SharedPreferences.getInstance();
    final cached =
        jsonDecode(prefs.getString('cache_recurring_rules')!) as List<dynamic>;
    expect((cached.single as Map)['name'], '房租');
  });

  test('saveRecurringRule 编辑：同 id 原地合并更新，类型转换正确、未传字段保留、列表不新增', () async {
    final s = localState();
    await s.saveRecurringRule({
      'id': 'r-1',
      'name': '宽带',
      'amount': 100,
      'type': 'expense',
      'category': '通讯',
      'day_of_month': 12,
      'start_date': '2026-01-12',
      'is_active': 1,
    });
    await s.saveRecurringRule({
      'id': 'r-1',
      'amount': '129.90',
      'day_of_month': 20.0,
      'is_active': false,
      'start_date': DateTime(2026, 2, 3),
      'end_date': '',
    });
    expect(s.recurringRules, hasLength(1));
    final rule = s.recurringRules.single;
    expect(rule['id'], 'r-1');
    expect(rule['name'], '宽带');
    expect(rule['amount'], 129.9);
    expect(rule['day_of_month'], isA<int>());
    expect(rule['day_of_month'], 20);
    expect(rule['is_active'], 0);
    expect(rule['start_date'], '2026-02-03');
    expect(rule['end_date'], isNull);

    final entries = s.outbox.entries;
    expect(entries, hasLength(2));
    final last = entries.last;
    expect(last.id, 'r-1');
    expect(last.payload['amount'], 129.9);
    expect(last.payload['day_of_month'], 20);
    expect(last.payload['is_active'], 0);
    expect(last.payload['start_date'], '2026-02-03');
    expect(last.payload.containsKey('end_date'), isTrue);
    expect(last.payload['end_date'], isNull);
  });

  test('deleteRecurringRule：本地移除 + deleteItem 入 outbox（op=delete）', () async {
    final s = localState();
    await s.saveRecurringRule({
      'id': 'r-1',
      'name': '房租',
      'amount': 100,
      'type': 'expense',
      'category': '居住',
      'day_of_month': 1,
      'start_date': '2026-01-01',
    });
    var notified = 0;
    s.addListener(() => notified++);
    await s.deleteRecurringRule('r-1');
    expect(s.recurringRules, isEmpty);
    expect(notified, greaterThan(0));
    final entry = s.outbox.entries.last;
    expect(entry.op, 'delete');
    expect(entry.resource, 'recurring-rules');
    expect(entry.id, 'r-1');
  });

  // ===== 专注记录 =====

  test('saveFocusSession：命名参数 → owner_id/task/UTC ISO/duration_sec/note', () async {
    final s = localState();
    final start = DateTime(2026, 12, 20, 9, 30);
    final end = start.add(const Duration(minutes: 30));
    var notified = 0;
    s.addListener(() => notified++);
    await s.saveFocusSession(
      task: ' 写方案 ',
      startedAt: start,
      endedAt: end,
      durationSec: 1800,
      note: ' 专注 ',
    );
    expect(notified, greaterThan(0));
    expect(s.focusSessions, hasLength(1));
    final sess = s.focusSessions.single;
    expect(sess['id'], isA<String>());
    expect((sess['id'] as String).isNotEmpty, isTrue);
    expect(sess['owner_id'], 'u1');
    expect(sess['task'], '写方案');
    expect(sess['note'], '专注');
    expect(sess['duration_sec'], isA<int>());
    expect(sess['duration_sec'], 1800);
    expect(sess['started_at'], start.toUtc().toIso8601String());
    expect(sess['ended_at'], end.toUtc().toIso8601String());
    expect((sess['started_at'] as String).endsWith('Z'), isTrue);
    expect((sess['ended_at'] as String).endsWith('Z'), isTrue);

    final entry = s.outbox.entries.single;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'focus-sessions');
    expect(entry.id, sess['id']);
    expect(entry.payload['owner_id'], 'u1');
    expect(entry.payload['task'], '写方案');
    expect(entry.payload['note'], '专注');
    expect(entry.payload['duration_sec'], isA<int>());
    expect(entry.payload['duration_sec'], 1800);
    expect(entry.payload['started_at'], start.toUtc().toIso8601String());
    expect(entry.payload['ended_at'], end.toUtc().toIso8601String());
  });

  test('saveFocusSession：note 空串/无 task 时省略对应键，UTC DateTime 直接可用', () async {
    final s = localState();
    final start = DateTime.utc(2026, 12, 20, 1);
    await s.saveFocusSession(
      startedAt: start,
      endedAt: start.add(const Duration(minutes: 25)),
      durationSec: 1500,
      note: '',
    );
    final sess = s.focusSessions.single;
    expect(sess.containsKey('note'), isFalse);
    expect(sess.containsKey('task'), isFalse);
    expect(sess['duration_sec'], 1500);
    expect(sess['started_at'], '2026-12-20T01:00:00.000Z');
    expect(sess['ended_at'], '2026-12-20T01:25:00.000Z');
    expect(sess['owner_id'], 'u1');
    final entry = s.outbox.entries.single;
    expect(entry.resource, 'focus-sessions');
    expect(entry.payload.containsKey('note'), isFalse);
    expect(entry.payload['duration_sec'], 1500);
  });

  // ===== 家庭相册 =====

  test('saveFamilyPhoto 新增：命名参数 → id/owner_id/photo_url/caption/taken_at，并写缓存', () async {
    final s = localState();
    var notified = 0;
    s.addListener(() => notified++);
    await s.saveFamilyPhoto(
      photoUrl: '/uploads/p1.jpg',
      caption: '海边',
      takenAt: '2026-12-01',
    );
    expect(notified, greaterThan(0));
    expect(s.familyPhotos, hasLength(1));
    final photo = s.familyPhotos.single;
    expect(photo['id'], isA<String>());
    expect((photo['id'] as String).isNotEmpty, isTrue);
    expect(photo['owner_id'], 'u1');
    expect(photo['photo_url'], '/uploads/p1.jpg');
    expect(photo['caption'], '海边');
    expect(photo['taken_at'], '2026-12-01');

    final entry = s.outbox.entries.single;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'family-photos');
    expect(entry.id, photo['id']);
    expect(entry.payload['photo_url'], '/uploads/p1.jpg');
    expect(entry.payload['owner_id'], 'u1');
    expect(entry.payload['caption'], '海边');
    expect(entry.payload['taken_at'], '2026-12-01');

    final prefs = await SharedPreferences.getInstance();
    final cached =
        jsonDecode(prefs.getString('cache_family_photos')!) as List<dynamic>;
    expect((cached.single as Map)['caption'], '海边');
  });

  test('saveFamilyPhoto 编辑：指定 id 原地更新，未传 caption/takenAt 时省略键、不新增行', () async {
    final s = localState();
    await s.saveFamilyPhoto(
      id: 'p-1',
      photoUrl: '/uploads/p1.jpg',
      caption: '旧说明',
      takenAt: '2026-12-01',
    );
    await s.saveFamilyPhoto(id: 'p-1', photoUrl: '/uploads/p1.jpg', caption: '新说明');
    expect(s.familyPhotos, hasLength(1));
    expect(s.familyPhotos.single['caption'], '新说明');
    expect(s.familyPhotos.single['taken_at'], '2026-12-01');
    final last = s.outbox.entries.last;
    expect(last.id, 'p-1');
    expect(last.payload['caption'], '新说明');
    expect(last.payload.containsKey('taken_at'), isFalse);

    await s.saveFamilyPhoto(id: 'p-2', photoUrl: '/uploads/p2.jpg');
    final generated = s.outbox.entries.last;
    expect(generated.payload['photo_url'], '/uploads/p2.jpg');
    expect(generated.payload.containsKey('caption'), isFalse);
    expect(generated.payload.containsKey('taken_at'), isFalse);
    expect(s.familyPhotos, hasLength(2));
  });

  test('deleteFamilyPhoto：本地移除并入 outbox delete', () async {
    final s = localState();
    await s.saveFamilyPhoto(id: 'p-1', photoUrl: '/uploads/p1.jpg');
    await s.deleteFamilyPhoto('p-1');
    expect(s.familyPhotos, isEmpty);
    final entry = s.outbox.entries.last;
    expect(entry.op, 'delete');
    expect(entry.resource, 'family-photos');
    expect(entry.id, 'p-1');
  });

  test('uploadFamilyPhoto：返回 url、mime 透传；非 2xx 抛异常；缺 url 抛异常', () async {
    final s = remoteState();
    final url = await s.uploadFamilyPhoto('aGVsbG8=', mime: 'image/png');
    expect(url, '/uploads/photo-1.jpg');
    final req = fake.requestsTo('POST', '/api/uploads/photo').single;
    expect(req['body'], {
      'image_base64': 'aGVsbG8=',
      'mime': 'image/png',
    });
    expect(req['apiKey'], 'fake-test-key');

    fake.failPost['/api/uploads/photo'] = 413;
    fake.failPostMessage['/api/uploads/photo'] = '照片超过 5MB 上限';
    await expectLater(
      s.uploadFamilyPhoto('eA=='),
      throwsA(
        isA<ApiException>().having((e) => e.statusCode, 'statusCode', 413),
      ),
    );

    fake.failPost.remove('/api/uploads/photo');
    fake.photoResponse = {'filename': 'x.jpg', 'size': 2};
    await expectLater(s.uploadFamilyPhoto('eA=='), throwsA(isA<ApiException>()));
  });

  // ===== 导入 / 周期账立即执行（写后同步 transactions） =====

  test('AppState.importTransactionsCsv：调导入接口、返回 {imported,skipped,errors}、随后同步拉回新交易', () async {
    final s = remoteState();
    await s.syncAll();
    expect(s.lastError, isNull);
    final before = fake.requestsTo('GET', '/api/transactions').length;

    fake.importRows = [
      {
        'id': 'tx-imp-1',
        'amount': 12.5,
        'type': 'expense',
        'category': '餐饮',
        'note': '午餐',
        'source': 'csv',
        'confirm_status': 'confirmed',
        'occurred_at': '2026-12-01T04:00:00.000Z',
      },
      {
        'id': 'tx-imp-2',
        'amount': 30,
        'type': 'expense',
        'category': '交通',
        'note': '',
        'source': 'csv',
        'confirm_status': 'confirmed',
        'occurred_at': '2026-12-02T04:00:00.000Z',
      },
    ];
    fake.importResponse = {'imported': 2, 'skipped': 1, 'errors': []};

    final res = await s.importTransactionsCsv('date,amount\n2026-12-01,12.5');
    expect(res['imported'], 2);
    expect(res['skipped'], 1);
    expect(res['errors'], isEmpty);

    final post = fake.requestsTo('POST', '/api/transactions/import').single;
    expect(post['body'], {'csv': 'date,amount\n2026-12-01,12.5'});
    expect(
      fake.requestsTo('GET', '/api/transactions').length,
      greaterThan(before),
    );
    expect(s.transactions, hasLength(2));
    expect(
      s.transactions.map((t) => t['id']),
      containsAll(<String>['tx-imp-1', 'tx-imp-2']),
    );
    expect(s.isSyncing, isFalse);
  });

  test('AppState.runRecurringNow：调 /api/recurring/run、返回结果、随后同步拉回新生成交易', () async {
    final s = remoteState();
    fake.recurringRows = [
      {
        'id': 'tx-rec-1',
        'amount': 1800.5,
        'type': 'expense',
        'category': '居住',
        'note': '房租',
        'source': 'recurring',
        'confirm_status': 'confirmed',
        'occurred_at': '2026-12-05T04:00:00.000Z',
      },
    ];
    fake.recurringResponse = {'created': 1, 'skipped': 0};

    final res = await s.runRecurringNow();
    expect(res['created'], 1);
    expect(res['skipped'], 0);
    expect(fake.requestsTo('POST', '/api/recurring/run'), hasLength(1));
    expect(fake.requestsTo('GET', '/api/transactions'), isNotEmpty);
    expect(s.transactions.single['id'], 'tx-rec-1');
    expect(s.transactions.single['amount'], 1800.5);
    expect(s.isSyncing, isFalse);
  });

  // ===== 三新列表的同步资源名与缓存 key =====

  test('syncAll 拉取 recurring-rules/family-photos/focus-sessions，缓存 key 用资源名并可重启恢复', () async {
    fake.seed('recurring-rules', {
      'id': 'r1',
      'owner_id': 'u1',
      'name': '房租',
      'amount': 1800,
      'type': 'expense',
      'category': '居住',
      'day_of_month': 5,
      'start_date': '2026-12-05',
      'is_active': 1,
    });
    fake.seed('family-photos', {
      'id': 'p1',
      'owner_id': 'u1',
      'photo_url': '/uploads/p1.jpg',
      'caption': '合照',
      'taken_at': '2026-12-01',
    });
    fake.seed('focus-sessions', {
      'id': 'f1',
      'owner_id': 'u1',
      'task': '写方案',
      'started_at': '2026-12-20T01:00:00.000Z',
      'ended_at': '2026-12-20T01:30:00.000Z',
      'duration_sec': 1800,
      'note': '',
    });

    final s = remoteState();
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.recurringRules.single['id'], 'r1');
    expect(s.familyPhotos.single['id'], 'p1');
    expect(s.focusSessions.single['id'], 'f1');

    for (final path in <String>[
      '/api/recurring-rules',
      '/api/family-photos',
      '/api/focus-sessions',
    ]) {
      final reqs = fake.requestsTo('GET', path);
      expect(reqs, isNotEmpty, reason: 'syncAll 应请求 $path');
      expect((reqs.first['query'] as Map)['after_seq'], '0');
    }

    final prefs = await SharedPreferences.getInstance();
    String scopedKey(String base) => s.accountScopeId.isEmpty
        ? base
        : AccountScope.scopedKey(base, s.accountScopeId);
    expect(
      jsonDecode(prefs.getString(scopedKey('cache_recurring_rules'))!)
          as List<dynamic>,
      hasLength(1),
    );
    expect(
      jsonDecode(prefs.getString(scopedKey('cache_family_photos'))!)
          as List<dynamic>,
      hasLength(1),
    );
    expect(
      jsonDecode(prefs.getString(scopedKey('cache_focus_sessions'))!)
          as List<dynamic>,
      hasLength(1),
    );

    // 重启后从缓存恢复三新列表（离线首启按已确认的 noinstance 分区读取）。
    final s2 = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = '';
    addTearDown(s2.dispose);
    await s2.init();
    expect(s2.accountScopeKey, isNotEmpty);
    expect(s2.recurringRules.single['name'], '房租');
    expect(s2.familyPhotos.single['caption'], '合照');
    expect(s2.focusSessions.single['duration_sec'], 1800);
  });

  // ===== saveTransaction（契约外追加：记账 dialog 新增/编辑 + AA 分摊） =====

  test('saveTransaction 新增：生成 id、补 owner_id/source/confirm_status、amount 分归一、YYYY-MM-DD→当地正午 UTC ISO、保留 split_json', () async {
    final s = localState();
    var notified = 0;
    s.addListener(() => notified++);
    final split = jsonEncode([
      {'member_id': 'u1', 'amount': 60.25},
      {'member_id': 'u2', 'amount': 60.25},
    ]);
    await s.saveTransaction({
      'amount': '120.50',
      'type': 'expense',
      'category': '餐饮',
      'note': '聚餐',
      'occurred_at': '2026-12-01',
      'split_json': split,
    });
    expect(notified, greaterThan(0));
    expect(s.transactions, hasLength(1));
    final tx = s.transactions.single;
    final id = tx['id'] as String;
    expect(id.isNotEmpty, isTrue);
    expect(tx['owner_id'], 'u1');
    expect(tx['source'], 'manual');
    expect(tx['confirm_status'], 'confirmed');
    expect(tx['amount'], isA<num>());
    expect(tx['amount'], 120.5);
    expect(tx['split_json'], split);
    final expectedOccurred = DateTime(2026, 12, 1, 12).toUtc().toIso8601String();
    expect(tx['occurred_at'], expectedOccurred);

    final entry = s.outbox.entries.single;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'transactions');
    expect(entry.id, id);
    expect(entry.payload['id'], id);
    expect(entry.payload['owner_id'], 'u1');
    expect(entry.payload['source'], 'manual');
    expect(entry.payload['confirm_status'], 'confirmed');
    expect(entry.payload['amount'], 120.5);
    expect(entry.payload['split_json'], split);
    expect(entry.payload['occurred_at'], expectedOccurred);

    final prefs = await SharedPreferences.getInstance();
    final cached =
        (jsonDecode(prefs.getString('cache_transactions')!) as List<dynamic>)
            .single as Map<String, dynamic>;
    expect(cached['split_json'], split);
  });

  test('saveTransaction 编辑：带 null 的 split_json 保留键并覆盖为 null（本地+缓存+outbox），其余字段保留', () async {
    final s = localState();
    await s.saveTransaction({
      'id': 'tx-1',
      'amount': 100,
      'type': 'expense',
      'category': '购物',
      'note': 'AA',
      'occurred_at': '2026-12-10T10:00:00+08:00',
      'source': 'manual',
      'confirm_status': 'confirmed',
      'owner_id': 'u1',
      'split_json': jsonEncode([
        {'member_id': 'u1', 'amount': 50},
      ]),
      'created_at': '2026-12-10T02:00:00.000Z',
    });
    expect(s.transactions.single['split_json'], isNotNull);
    expect(s.transactions.single['occurred_at'], '2026-12-10T02:00:00.000Z');

    await s.saveTransaction({'id': 'tx-1', 'split_json': null});
    expect(s.transactions, hasLength(1));
    final row = s.transactions.single;
    expect(row.containsKey('split_json'), isTrue);
    expect(row['split_json'], isNull);
    expect(row['note'], 'AA');
    expect(row['amount'], 100);
    expect(row['occurred_at'], '2026-12-10T02:00:00.000Z');
    expect(row['owner_id'], 'u1');

    final entry = s.outbox.entries.last;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'transactions');
    expect(entry.id, 'tx-1');
    expect(entry.payload.containsKey('split_json'), isTrue);
    expect(entry.payload['split_json'], isNull);
    expect(entry.payload['id'], 'tx-1');
    expect(entry.payload.containsKey('note'), isFalse);

    final prefs = await SharedPreferences.getInstance();
    final cached =
        (jsonDecode(prefs.getString('cache_transactions')!) as List<dynamic>)
            .single as Map<String, dynamic>;
    expect(cached.containsKey('split_json'), isTrue);
    expect(cached['split_json'], isNull);
    expect(cached['note'], 'AA');
  });

  test('saveTransaction 新增：显式 source/confirm_status/owner_id 不覆盖、ISO occurred_at 转 UTC、非法输入抛错且不落本地/outbox', () async {
    final s = localState();
    await s.saveTransaction({
      'id': '',
      'amount': '33.3',
      'type': 'income',
      'category': '工资',
      'occurred_at': '2026-12-18T09:00:00+08:00',
      'source': 'ai',
      'confirm_status': 'pending',
      'owner_id': 'u9',
    });
    final tx = s.transactions.single;
    expect((tx['id'] as String).isNotEmpty, isTrue);
    expect(tx['source'], 'ai');
    expect(tx['confirm_status'], 'pending');
    expect(tx['owner_id'], 'u9');
    expect(tx['amount'], 33.3);
    expect(tx['occurred_at'], '2026-12-18T01:00:00.000Z');

    await expectLater(
      s.saveTransaction({
        'amount': 0,
        'type': 'expense',
        'category': '餐饮',
      }),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      s.saveTransaction({
        'amount': 10,
        'type': 'expense',
        'category': '餐饮',
        'occurred_at': '2026-02-30',
      }),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      s.saveTransaction({
        'amount': 'abc',
        'type': 'expense',
        'category': '餐饮',
      }),
      throwsA(isA<FormatException>()),
    );
    expect(s.transactions, hasLength(1));
    expect(s.outbox.entries, hasLength(1));
  });
}
