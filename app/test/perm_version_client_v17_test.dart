// LifeOS v1.7 客户端权限版本号测试（纯 Dart，不依赖 Flutter binding）：
//  PermVersionWatcher：
//  1. 首次基线 initial 且落盘；相同 unchanged；
//  2. 版本变化 changed 且未落盘，markApplied 后才推进基线；
//  3. 拉取失败（HTTP 500 / 401 / 网络异常 / 坏 JSON）不改基线，下次仍 changed；
//  4. 远端回退（版本变小）→ changed + rollback；
//  5. 响应/本地基线容错；
//  6. 不同 memberId/baseUrl scope 不串；resetForAccount / clearAllScopes；
//  7. pollIfDue 5 分钟节流、force 绕过节流、失败/待刷新不消耗节流；
//  8. check(force: true) 强制刷新；
//  9. apiKey 不入缓存、不进错误文案、只走请求头。

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/perm_version_watcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _base = 'http://lifeos.test:3000';
const _apiKey = 'secret-key-v17';

/// 可编程的假 /api/perm-versions 服务端。
class _FakeServer {
  _FakeServer({this.trips = 0});

  int trips;
  int status = 200;

  /// 非 null 时直接返回该对象（jsonEncode 后）作为响应体。
  Object? bodyOverride;

  /// 非 null 时原样返回该字符串作为响应体（用于坏 JSON）。
  String? rawBody;

  /// true 时模拟网络异常（ClientException）。
  bool throwNetwork = false;

  int requests = 0;
  final List<http.Request> seen = <http.Request>[];

  MockClient get client => MockClient((req) async {
    requests++;
    seen.add(req);
    if (throwNetwork) {
      throw http.ClientException('connection refused');
    }
    const headers = {'content-type': 'application/json; charset=utf-8'};
    if (rawBody != null) {
      return http.Response(rawBody!, status, headers: headers);
    }
    if (bodyOverride != null) {
      return http.Response(jsonEncode(bodyOverride), status, headers: headers);
    }
    final body = <String, dynamic>{
      'versions': {'trips': trips},
      'updated_at': {'trips': trips == 0 ? null : '2026-12-20T00:00:00.000Z'},
    };
    return http.Response(jsonEncode(body), status, headers: headers);
  });
}

Future<PermVersionWatcher> _makeWatcher(
  _FakeServer server, {
  String baseUrl = _base,
  String memberId = 'member_a',
  SharedPreferences? prefs,
  Duration pollInterval = const Duration(minutes: 5),
}) async {
  final p = prefs ?? await SharedPreferences.getInstance();
  return PermVersionWatcher(
    baseUrl: baseUrl,
    apiKey: _apiKey,
    memberId: memberId,
    httpClient: server.client,
    prefs: p,
    pollInterval: pollInterval,
  );
}

Map<String, dynamic> _stored(PermVersionWatcher w, SharedPreferences prefs) {
  final raw = prefs.getString(w.storageKey);
  expect(raw, isNotNull, reason: '基线应已落盘：${w.storageKey}');
  return Map<String, dynamic>.from(jsonDecode(raw!) as Map);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('首次基线与 unchanged', () {
    test('首次 check 返回 initial 并落盘远端版本；不触发清理', () async {
      final server = _FakeServer(trips: 3);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final res = await w.check();

      expect(res.kind, PermVersionResultKind.initial);
      expect(res.isInitial, isTrue);
      expect(res.isChanged, isFalse);
      expect(res.isOffline, isFalse);
      expect(res.resources, isEmpty);
      expect(res.latest, {'trips': 3});
      expect(res.previous, isEmpty);
      expect(res.rollback, isFalse);
      expect(res.error, isNull);
      expect(server.requests, 1);
      expect(_stored(w, prefs), {'trips': 3});

      // 请求方法/路径/鉴权头正确，apiKey 不出现在 URL 中。
      final req = server.seen.single;
      expect(req.method, 'GET');
      expect(req.url.toString(), '$_base/api/perm-versions');
      expect(req.url.query, isEmpty);
      expect(req.url.toString(), isNot(contains(_apiKey)));
      expect(req.headers['X-API-Key'] ?? req.headers['x-api-key'], _apiKey);
    });

    test('版本相同返回 unchanged，且不重复改写基线', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      await w.check();
      final before = prefs.getString(w.storageKey);
      final res = await w.check();

      expect(res.kind, PermVersionResultKind.unchanged);
      expect(res.isUnchanged, isTrue);
      expect(res.resources, isEmpty);
      expect(res.latest, {'trips': 2});
      expect(res.previous, {'trips': 2});
      expect(res.rollback, isFalse);
      expect(res.isOffline, isFalse);
      expect(server.requests, 2);
      expect(prefs.getString(w.storageKey), before);
    });

    test('markApplied 之后版本一致返回 unchanged', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      await w.check(); // initial -> baseline 1
      server.trips = 4;
      final changed = await w.check();
      expect(changed.kind, PermVersionResultKind.changed);
      await w.markApplied(changed.latest);
      expect(_stored(w, prefs), {'trips': 4});

      final res = await w.check();
      expect(res.kind, PermVersionResultKind.unchanged);
      expect(res.previous, {'trips': 4});
      expect(res.latest, {'trips': 4});
    });

    test('本地基线 key 带 perm_versions_last_known_ 前缀且不含 apiKey', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      expect(w.storageKey.startsWith('perm_versions_last_known_'), isTrue);
      expect(w.storageKey, isNot(contains(_apiKey)));
      expect(w.scope, isNot(contains(_apiKey)));

      await w.check();
      final raw = prefs.getString(w.storageKey)!;
      expect(raw, isNot(contains(_apiKey)));
      expect(raw, isNot(contains('secret-key')));
      // 除基线外没有额外落盘 apiKey 的 key。
      for (final k in prefs.getKeys()) {
        expect(prefs.getString(k) ?? '', isNot(contains(_apiKey)));
      }
    });
  });

  group('版本变化 changed 与 markApplied', () {
    test('版本变化返回 changed 且未落盘，直到 markApplied 才推进基线', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 1

      server.trips = 2;
      final res = await w.check();

      expect(res.kind, PermVersionResultKind.changed);
      expect(res.isChanged, isTrue);
      expect(res.resources, ['trips']);
      expect(res.previous, {'trips': 1});
      expect(res.latest, {'trips': 2});
      expect(res.rollback, isFalse);
      expect(res.isOffline, isFalse);
      // 关键：调用方还没清缓存 + 重拉成功，基线必须仍是旧值。
      expect(_stored(w, prefs), {'trips': 1});

      // 再次 check 仍返回 changed（不会误判为 unchanged）。
      final again = await w.check();
      expect(again.kind, PermVersionResultKind.changed);
      expect(again.resources, ['trips']);
      expect(again.previous, {'trips': 1});
      expect(again.latest, {'trips': 2});
      expect(_stored(w, prefs), {'trips': 1});

      // 重拉成功后 markApplied 才落盘。
      await w.markApplied(res.latest);
      expect(_stored(w, prefs), {'trips': 2});

      final after = await w.check();
      expect(after.kind, PermVersionResultKind.unchanged);
      expect(after.previous, {'trips': 2});
    });

    test('markApplied 使用传入快照而非远端当前值', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.trips = 2;
      final res = await w.check();
      expect(res.latest, {'trips': 2});

      // 重拉期间服务端又升到 5：只落盘本次实际重拉对应的 2。
      server.trips = 5;
      await w.markApplied(res.latest);
      expect(_stored(w, prefs), {'trips': 2});

      final next = await w.check();
      expect(next.kind, PermVersionResultKind.changed);
      expect(next.previous, {'trips': 2});
      expect(next.latest, {'trips': 5});
    });

    test('markApplied 归一化非法入参（负数回退 0、补 trips）', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      await w.markApplied({'trips': -3});
      expect(_stored(w, prefs), {'trips': 0});

      await w.markApplied({'trips': 2, 'other': 7});
      expect(_stored(w, prefs), {'trips': 2, 'other': 7});
    });
  });

  group('拉取失败不推进基线', () {
    test('HTTP 500 返回 offline + ApiException，基线不变，恢复后仍 changed', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 2

      server.status = 500;
      server.bodyOverride = {'error': 'internal_error', 'message': '服务暂时不可用'};
      final failed = await w.check();

      expect(failed.kind, PermVersionResultKind.offline);
      expect(failed.isOffline, isTrue);
      expect(failed.isChanged, isFalse);
      expect(failed.isUnchanged, isFalse);
      expect(failed.error, isA<ApiException>());
      final err = failed.error as ApiException;
      expect(err.statusCode, 500);
      expect(err.code, 'internal_error');
      expect(err.message, '服务暂时不可用');
      expect(failed.latest, isEmpty);
      expect(failed.previous, {'trips': 2});
      expect(failed.resources, isEmpty);
      expect(failed.errorMessage, isNot(contains(_apiKey)));
      expect(_stored(w, prefs), {'trips': 2});

      // 服务端恢复且版本已变：仍从旧基线 2 比较出 changed。
      server.status = 200;
      server.bodyOverride = null;
      server.trips = 3;
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.previous, {'trips': 2});
      expect(res.latest, {'trips': 3});
      expect(res.resources, ['trips']);
      expect(res.rollback, isFalse);
    });

    test('网络异常（ClientException）返回 offline，不吞成 unchanged', () async {
      final server = _FakeServer(trips: 3);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 3

      server.throwNetwork = true;
      final failed = await w.check();

      expect(failed.kind, PermVersionResultKind.offline);
      expect(failed.isOffline, isTrue);
      expect(failed.error, isA<ApiException>());
      final err = failed.error as ApiException;
      expect(err.statusCode, 0);
      expect(failed.errorMessage, isNot(contains(_apiKey)));
      expect(_stored(w, prefs), {'trips': 3});

      server.throwNetwork = false;
      server.trips = 4;
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.previous, {'trips': 3});
      expect(res.latest, {'trips': 4});
    });

    test('401 未认证复用 apiExceptionFromResponse（code=unauthorized）', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.status = 401;
      server.bodyOverride = {'error': 'unauthorized'};
      final failed = await w.check();

      expect(failed.kind, PermVersionResultKind.offline);
      expect(failed.isOffline, isTrue);
      final err = failed.error as ApiException;
      expect(err.statusCode, 401);
      expect(err.code, 'unauthorized');
      expect(_stored(w, prefs), {'trips': 1});
    });

    test('首次检查就失败：不写基线，下次成功返回 initial', () async {
      final server = _FakeServer(trips: 2)..throwNetwork = true;
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final failed = await w.check();
      expect(failed.kind, PermVersionResultKind.offline);
      expect(failed.previous, isEmpty);
      expect(prefs.getString(w.storageKey), isNull);

      server.throwNetwork = false;
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.initial);
      expect(res.latest, {'trips': 2});
      expect(_stored(w, prefs), {'trips': 2});
    });

    test('changed 后重拉失败（另一次 check 失败）不会把基线推进', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.trips = 2;
      final changed = await w.check();
      expect(changed.kind, PermVersionResultKind.changed);

      // 调用方全量重拉失败时不会调用 markApplied；下一次检查前服务端又挂了。
      server.throwNetwork = true;
      final failed = await w.check();
      expect(failed.kind, PermVersionResultKind.offline);
      expect(_stored(w, prefs), {'trips': 1});

      server.throwNetwork = false;
      final still = await w.check();
      expect(still.kind, PermVersionResultKind.changed);
      expect(still.previous, {'trips': 1});
      expect(still.latest, {'trips': 2});
    });
  });

  group('远端回退 rollback', () {
    test('版本变小返回 changed + rollback:true，markApplied 后恢复 unchanged', () async {
      final server = _FakeServer(trips: 5);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 5

      server.trips = 3;
      final res = await w.check();

      expect(res.kind, PermVersionResultKind.changed);
      expect(res.rollback, isTrue);
      expect(res.resources, ['trips']);
      expect(res.previous, {'trips': 5});
      expect(res.latest, {'trips': 3});
      expect(_stored(w, prefs), {'trips': 5});

      // 未 markApplied 前仍 changed + rollback。
      final again = await w.check();
      expect(again.kind, PermVersionResultKind.changed);
      expect(again.rollback, isTrue);
      expect(_stored(w, prefs), {'trips': 5});

      await w.markApplied(res.latest);
      expect(_stored(w, prefs), {'trips': 3});
      final after = await w.check();
      expect(after.kind, PermVersionResultKind.unchanged);
      expect(after.rollback, isFalse);
    });

    test('回退到 0（服务端重建）同样 changed + rollback', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.trips = 0;
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.rollback, isTrue);
      expect(res.latest, {'trips': 0});
      expect(res.previous, {'trips': 2});
    });

    test('版本变大时 rollback 为 false', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.trips = 3;
      final res = await w.check();
      expect(res.rollback, isFalse);
    });
  });

  group('响应容错', () {
    test('fetchVersions 对缺失/非数字/负数/非有限值回退 0', () async {
      final server = _FakeServer();
      final w = await _makeWatcher(server);

      final cases = <Map<String, dynamic>, Map<String, int>>{
        {
          'versions': {'trips': 2},
        }: {
          'trips': 2,
        },
        {
          'versions': {'trips': 'abc'},
        }: {
          'trips': 0,
        },
        {
          'versions': {'trips': null},
        }: {
          'trips': 0,
        },
        {
          'versions': {'trips': -4},
        }: {
          'trips': 0,
        },
        {'versions': <String, dynamic>{}}: {'trips': 0},
        {
          'versions': {'trips': 1.9},
        }: {
          'trips': 1,
        },
        {
          'versions': {'future': 7, 'bad': 'x', '': 9},
        }: {
          'trips': 0,
          'future': 7,
          'bad': 0,
        },
      };
      for (final entry in cases.entries) {
        server.bodyOverride = entry.key;
        final got = await w.fetchVersions();
        expect(got, entry.value, reason: '响应体：${entry.key}');
      }
    });

    test('缺 updated_at / 多出未知字段不影响解析', () async {
      final server = _FakeServer();
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      server.bodyOverride = {
        'versions': {'trips': 4},
        'extra': 'ignored',
      };
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.initial);
      expect(res.latest, {'trips': 4});
      expect(_stored(w, prefs), {'trips': 4});
    });

    test('未知数值资源参与比较：多出/变化都判 changed', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      server.bodyOverride = {
        'versions': {'trips': 1, 'future': 0},
      };
      await w.check(); // baseline {trips:1, future:0}

      server.bodyOverride = {
        'versions': {'trips': 1, 'future': 2},
      };
      final res = await w.check();
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.resources, ['future']);
      expect(res.rollback, isFalse);
      expect(res.latest, {'trips': 1, 'future': 2});
    });

    test('坏 JSON（200 非 JSON）→ offline 格式错误，不落盘不覆盖基线', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 2

      server.rawBody = 'not-json{{{';
      final failed = await w.check();
      expect(failed.kind, PermVersionResultKind.offline);
      expect(failed.isOffline, isTrue);
      expect(failed.error, isA<ApiException>());
      final err = failed.error as ApiException;
      expect(err.statusCode, 200);
      expect(err.message, contains('响应格式异常'));
      expect(failed.previous, {'trips': 2});
      expect(_stored(w, prefs), {'trips': 2});

      server.rawBody = null;
      server.trips = 2;
      expect((await w.check()).kind, PermVersionResultKind.unchanged);
    });

    test('200 但缺 versions / versions 非对象 / 非对象响应 → offline 格式错误', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final badBodies = <Object>[
        <String, dynamic>{},
        {'updated_at': <String, dynamic>{}},
        {'versions': null},
        {
          'versions': <dynamic>[1, 2],
        },
        {'versions': 'trips'},
        <dynamic>[1, 2, 3],
        'plain string',
      ];
      for (final body in badBodies) {
        server.bodyOverride = body;
        final res = await w.check();
        expect(res.kind, PermVersionResultKind.offline, reason: '响应体：$body');
        expect(res.isOffline, isTrue);
        expect(res.error, isA<ApiException>());
        expect((res.error as ApiException).message, contains('响应格式异常'));
        expect(prefs.getString(w.storageKey), isNull, reason: '格式错误不应写基线');
      }

      // 空响应体同样视为格式错误。
      server.rawBody = '   ';
      final emptyRes = await w.check();
      expect(emptyRes.kind, PermVersionResultKind.offline);
      expect(emptyRes.error, isA<ApiException>());

      server.rawBody = null;
      server.bodyOverride = null;
      final ok = await w.check();
      expect(ok.kind, PermVersionResultKind.initial);
    });

    test('非 2xx 且响应体不是 JSON：仍抛 ApiException（不回显 apiKey）', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
      );
      server.status = 503;
      server.rawBody = '<html>bad gateway</html>';

      await expectLater(
        w.fetchVersions(),
        throwsA(
          isA<ApiException>()
              .having((e) => e.statusCode, 'statusCode', 503)
              .having((e) => e.message, 'message', isNot(contains(_apiKey))),
        ),
      );
    });

    test('本地基线 JSON 损坏：按空基线处理，远端 >0 判 changed（不当作首次）', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await prefs.setString(w.storageKey, '{broken');

      final res = await w.check();
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.resources, ['trips']);
      expect(res.previous, {'trips': 0});
      expect(res.latest, {'trips': 2});
      expect(
        prefs.getString(w.storageKey),
        '{broken',
        reason: '损坏值在 markApplied 前不被覆盖',
      );

      await w.markApplied(res.latest);
      expect(_stored(w, prefs), {'trips': 2});
    });

    test('本地基线为 0 且远端为 0：unchanged', () async {
      final server = _FakeServer(trips: 0);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final first = await w.check();
      expect(first.kind, PermVersionResultKind.initial);
      expect(_stored(w, prefs), {'trips': 0});

      final second = await w.check();
      expect(second.kind, PermVersionResultKind.unchanged);
      expect(second.previous, {'trips': 0});
      expect(second.latest, {'trips': 0});
    });
  });

  group('作用域隔离与重置', () {
    test('不同 memberId 不串基线', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final wa = await _makeWatcher(server, memberId: 'member_a', prefs: prefs);
      final wb = await _makeWatcher(server, memberId: 'member_b', prefs: prefs);

      expect(wa.storageKey, isNot(wb.storageKey));
      expect((await wa.check()).kind, PermVersionResultKind.initial);
      expect(_stored(wa, prefs), {'trips': 1});

      // 成员 B 首次：不能拿 A 的基线，返回 initial 并写自己的 key。
      final rb = await wb.check();
      expect(rb.kind, PermVersionResultKind.initial);
      expect(rb.previous, isEmpty);
      expect(_stored(wb, prefs), {'trips': 1});

      // 远端变化只影响已记录的成员（各自比较各自基线）。
      server.trips = 2;
      final ra = await wa.check();
      expect(ra.kind, PermVersionResultKind.changed);
      expect(ra.previous, {'trips': 1});
      expect(ra.latest, {'trips': 2});
      // B 基线仍是 1，不会因为 A 的 check 被推进。
      expect(_stored(wb, prefs), {'trips': 1});
      final rb2 = await wb.check();
      expect(rb2.kind, PermVersionResultKind.changed);
      expect(rb2.previous, {'trips': 1});

      // A 落盘不影响 B。
      await wa.markApplied(ra.latest);
      expect(_stored(wa, prefs), {'trips': 2});
      expect(_stored(wb, prefs), {'trips': 1});
    });

    test('不同 baseUrl 不串基线；尾部斜杠归一化视为同一作用域', () async {
      final prefs = await SharedPreferences.getInstance();
      final serverA = _FakeServer(trips: 1);
      final serverB = _FakeServer(trips: 9);
      final wa = await _makeWatcher(
        serverA,
        baseUrl: 'http://a.test:3000',
        prefs: prefs,
      );
      final waSlash = await _makeWatcher(
        serverA,
        baseUrl: 'http://a.test:3000/',
        prefs: prefs,
      );
      final wb = await _makeWatcher(
        serverB,
        baseUrl: 'http://b.test:3000',
        prefs: prefs,
      );

      expect(wa.storageKey, waSlash.storageKey);
      expect(wa.storageKey, isNot(wb.storageKey));
      expect(wa.scope, isNot(wb.scope));

      expect((await wa.check()).kind, PermVersionResultKind.initial);
      expect(_stored(wa, prefs), {'trips': 1});

      // 同一 baseUrl（带尾部斜杠）读到同一基线 -> unchanged，且请求路径正确。
      final slashRes = await waSlash.check();
      expect(slashRes.kind, PermVersionResultKind.unchanged);
      expect(slashRes.previous, {'trips': 1});
      expect(
        serverA.seen.last.url.toString(),
        'http://a.test:3000/api/perm-versions',
      );

      // 另一服务器同 memberId：首次 initial，拿自己的远端值 9。
      final rb = await wb.check();
      expect(rb.kind, PermVersionResultKind.initial);
      expect(rb.previous, isEmpty);
      expect(rb.latest, {'trips': 9});
      expect(_stored(wb, prefs), {'trips': 9});
      // A 的基线仍为 1。
      expect(_stored(wa, prefs), {'trips': 1});
    });

    test('resetForAccount 清除当前基线并重置节流，之后重新基线', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();
      final otherWatcher = await _makeWatcher(
        server,
        memberId: 'member_b',
        prefs: prefs,
      );
      await otherWatcher.check();

      final t0 = DateTime(2026, 12, 20, 10);
      expect(await w.pollIfDue(now: t0), isNotNull);
      expect(w.lastPollAt, t0);

      await w.resetForAccount();
      expect(prefs.getString(w.storageKey), isNull);
      expect(w.lastPollAt, isNull);
      // 其他作用域不受影响。
      expect(prefs.getString(otherWatcher.storageKey), isNotNull);

      // 重置后立即到期；重新走首次基线。
      final t1 = t0.add(const Duration(seconds: 1));
      final res = await w.pollIfDue(now: t1);
      expect(res, isNotNull);
      expect(res!.kind, PermVersionResultKind.initial);
      expect(res.latest, {'trips': 2});
      expect(_stored(w, prefs), {'trips': 2});
    });

    test('clear() 是 resetForAccount 的别名', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();
      expect(prefs.getString(w.storageKey), isNotNull);

      await w.clear();
      expect(prefs.getString(w.storageKey), isNull);
      expect((await w.check()).kind, PermVersionResultKind.initial);
    });

    test('clearAllScopes 只清权限版本基线，不碰其他 key', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'server_url': _base,
        'api_key': 'k',
        'cache_trips': '[]',
      });
      final prefs = await SharedPreferences.getInstance();
      final server = _FakeServer(trips: 1);
      final wa = await _makeWatcher(server, memberId: 'a', prefs: prefs);
      final wb = await _makeWatcher(server, memberId: 'b', prefs: prefs);
      final wc = await _makeWatcher(
        server,
        baseUrl: 'http://other.test',
        memberId: 'a',
        prefs: prefs,
      );
      await wa.check();
      await wb.check();
      await wc.check();
      await prefs.setString('perm_versions_other', 'keep');

      await PermVersionWatcher.clearAllScopes(prefs);

      expect(prefs.getString(wa.storageKey), isNull);
      expect(prefs.getString(wb.storageKey), isNull);
      expect(prefs.getString(wc.storageKey), isNull);
      expect(prefs.getString('perm_versions_other'), 'keep');
      expect(prefs.getString('server_url'), _base);
      expect(prefs.getString('cache_trips'), '[]');
    });

    test('loadLastKnown 反映当前基线，未落盘为 null', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      expect(await w.loadLastKnown(), isNull);
      await w.check();
      expect(await w.loadLastKnown(), {'trips': 2});

      server.trips = 3;
      await w.check();
      // changed 未 markApplied：loadLastKnown 仍是旧基线。
      expect(await w.loadLastKnown(), {'trips': 2});
    });
  });

  group('轮询节流 pollIfDue 与强制 check', () {
    test('pollIfDue 首次到期，5 分钟内节流，到点再查', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      final first = await w.pollIfDue(now: t0);
      expect(first, isNotNull);
      expect(first!.kind, PermVersionResultKind.initial);
      expect(server.requests, 1);
      expect(w.lastPollAt, t0);

      // 4 分 59 秒：未到期，不发请求。
      final throttled = await w.pollIfDue(
        now: t0.add(const Duration(minutes: 4, seconds: 59)),
      );
      expect(throttled, isNull);
      expect(server.requests, 1);

      // 恰好 5 分钟：到期，返回 unchanged。
      final t5 = t0.add(const Duration(minutes: 5));
      final second = await w.pollIfDue(now: t5);
      expect(second, isNotNull);
      expect(second!.kind, PermVersionResultKind.unchanged);
      expect(server.requests, 2);
      expect(w.lastPollAt, t5);

      // 时钟回拨视为到期。
      final back = await w.pollIfDue(now: t0);
      expect(back, isNotNull);
      expect(server.requests, 3);
    });

    test('pollIfDue(force: true) 无视节流立即检查', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      expect(await w.pollIfDue(now: t0), isNotNull);
      expect(server.requests, 1);

      // 刚过 1 秒，正常调用被节流。
      final t1 = t0.add(const Duration(seconds: 1));
      expect(await w.pollIfDue(now: t1), isNull);
      expect(server.requests, 1);

      // 强制（如 App resumed）：立即检查。
      final forced = await w.pollIfDue(now: t1, force: true);
      expect(forced, isNotNull);
      expect(forced!.kind, PermVersionResultKind.unchanged);
      expect(server.requests, 2);
      expect(w.lastPollAt, t1);
    });

    test('pollInterval 可配置（例如 1 分钟）', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
        pollInterval: const Duration(minutes: 1),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      expect(await w.pollIfDue(now: t0), isNotNull);
      expect(
        await w.pollIfDue(now: t0.add(const Duration(seconds: 59))),
        isNull,
      );
      expect(server.requests, 1);
      expect(
        await w.pollIfDue(now: t0.add(const Duration(minutes: 1))),
        isNotNull,
      );
      expect(server.requests, 2);
    });

    test('offline 不消耗节流：下一次 pollIfDue 立即重试', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);
      await w.check(); // baseline 1

      server.status = 500;
      server.bodyOverride = {'error': 'internal_error'};
      final down = await w.pollIfDue(now: t0);
      expect(down, isNotNull);
      expect(down!.kind, PermVersionResultKind.offline);
      expect(w.lastPollAt, isNull);
      expect(server.requests, 2);

      // 1 秒后：仍视为到期，立即重试（不等待 5 分钟）。
      server.status = 200;
      server.bodyOverride = null;
      server.trips = 2;
      final t1 = t0.add(const Duration(seconds: 1));
      final res = await w.pollIfDue(now: t1);
      expect(res, isNotNull);
      expect(res!.kind, PermVersionResultKind.changed);
      expect(res.latest, {'trips': 2});
      expect(server.requests, 3);
    });

    test('changed 不消耗节流：待刷新期间下一次 pollIfDue 立即重查', () async {
      final server = _FakeServer(trips: 1);
      final w = await _makeWatcher(
        server,
        prefs: await SharedPreferences.getInstance(),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);
      await w.check(); // baseline 1

      final unchanged = await w.pollIfDue(now: t0);
      expect(unchanged!.kind, PermVersionResultKind.unchanged);
      expect(w.lastPollAt, t0);

      server.trips = 2;
      final t2 = t0.add(const Duration(minutes: 2));
      // 直接 check（如同步完成后）发现变化 -> 清空节流计时。
      final changed = await w.check();
      expect(changed.kind, PermVersionResultKind.changed);
      expect(w.lastPollAt, isNull);

      // 未应用前，1 秒后 pollIfDue 立即重查且仍为 changed。
      final again = await w.pollIfDue(now: t2.add(const Duration(seconds: 1)));
      expect(again, isNotNull);
      expect(again!.kind, PermVersionResultKind.changed);
      expect(again.latest, {'trips': 2});

      // 重拉成功 markApplied 后，再查为 unchanged 并恢复节流。
      await w.markApplied(changed.latest);
      expect(w.lastPollAt, isNull);
      final appliedAt = DateTime.now();
      final after = await w.pollIfDue(now: appliedAt);
      expect(after, isNotNull);
      expect(after!.kind, PermVersionResultKind.unchanged);
      expect(w.lastPollAt, appliedAt);
      final throttled = await w.pollIfDue(
        now: appliedAt.add(const Duration(minutes: 1)),
      );
      expect(throttled, isNull);
    });

    test('shouldPoll 边界：null/恰好间隔/小于间隔/大于间隔/时钟回拨', () async {
      final w = await _makeWatcher(
        _FakeServer(),
        prefs: await SharedPreferences.getInstance(),
      );
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      expect(w.shouldPoll(null, t0), isTrue);
      expect(w.shouldPoll(t0, t0), isFalse);
      expect(
        w.shouldPoll(t0, t0.add(const Duration(minutes: 4, seconds: 59))),
        isFalse,
      );
      expect(w.shouldPoll(t0, t0.add(const Duration(minutes: 5))), isTrue);
      expect(w.shouldPoll(t0, t0.add(const Duration(hours: 1))), isTrue);
      expect(w.shouldPoll(t0, t0.subtract(const Duration(minutes: 1))), isTrue);
    });
  });

  group('check(force: true) 强制刷新', () {
    test('版本一致时 force 也返回 changed，且不提前落盘', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check(); // baseline 2

      final res = await w.check(force: true);

      expect(res.kind, PermVersionResultKind.changed);
      expect(res.resources, ['trips']);
      expect(res.previous, {'trips': 2});
      expect(res.latest, {'trips': 2});
      expect(res.rollback, isFalse);
      expect(_stored(w, prefs), {'trips': 2});

      await w.markApplied(res.latest);
      expect((await w.check()).kind, PermVersionResultKind.unchanged);
    });

    test('无基线时 force 返回 changed 且不写基线，markApplied 后才建立基线', () async {
      final server = _FakeServer(trips: 0);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final res = await w.check(force: true);
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.previous, isEmpty);
      expect(res.latest, {'trips': 0});
      expect(res.resources, ['trips']);
      expect(res.rollback, isFalse);
      expect(prefs.getString(w.storageKey), isNull);

      await w.markApplied(res.latest);
      expect(_stored(w, prefs), {'trips': 0});
      expect((await w.check()).kind, PermVersionResultKind.unchanged);
    });

    test('force 遇到真实变化时 resources 仍如实报告差异资源', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();

      server.trips = 0;
      final res = await w.check(force: true);
      expect(res.kind, PermVersionResultKind.changed);
      expect(res.resources, ['trips']);
      expect(res.rollback, isTrue);
    });
  });

  group('并发与参数校验', () {
    test('并发 check 复用同一在途请求', () async {
      final server = _FakeServer(trips: 2);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);

      final results = await Future.wait([w.check(), w.check(), w.check()]);
      expect(server.requests, 1);
      for (final r in results) {
        expect(r.kind, PermVersionResultKind.initial);
        expect(r.latest, {'trips': 2});
      }
      expect(_stored(w, prefs), {'trips': 2});

      // 在途请求结束后可再次正常检查。
      server.trips = 3;
      final next = await w.check();
      expect(next.kind, PermVersionResultKind.changed);
      expect(server.requests, 2);
    });

    test('参数非法抛 ArgumentError，且异常文案不含 apiKey', () async {
      final prefs = await SharedPreferences.getInstance();
      expect(
        () => PermVersionWatcher(
          baseUrl: '',
          apiKey: _apiKey,
          memberId: 'm',
          prefs: prefs,
        ),
        throwsArgumentError,
      );
      expect(
        () => PermVersionWatcher(
          baseUrl: _base,
          apiKey: '',
          memberId: 'm',
          prefs: prefs,
        ),
        throwsArgumentError,
      );
      expect(
        () => PermVersionWatcher(
          baseUrl: _base,
          apiKey: '   ',
          memberId: 'm',
          prefs: prefs,
        ),
        throwsArgumentError,
      );
      try {
        PermVersionWatcher(
          baseUrl: _base,
          apiKey: '',
          memberId: 'm',
          prefs: prefs,
        );
        fail('应抛 ArgumentError');
      } on ArgumentError catch (e) {
        expect(e.toString(), isNot(contains(_apiKey)));
      }
      expect(
        () => PermVersionWatcher(
          baseUrl: _base,
          apiKey: _apiKey,
          memberId: '  ',
          prefs: prefs,
        ),
        throwsArgumentError,
      );
    });

    test('内部自建 http.Client 时 dispose 可安全调用；注入 client 不被动关闭', () async {
      final server = _FakeServer(trips: 1);
      final prefs = await SharedPreferences.getInstance();
      final w = await _makeWatcher(server, prefs: prefs);
      await w.check();
      w.dispose();
      // 注入的 MockClient 仍可用（dispose 不应关闭它）。
      final again = await w.check();
      expect(again.kind, PermVersionResultKind.unchanged);
    });
  });
}
