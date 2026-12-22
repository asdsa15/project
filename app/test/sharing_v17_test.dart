// LifeOS v1.7 家庭共享（分人展示）—— Flutter 客户端测试
//
// 覆盖两层：
// 1. SharingService：用 `http/testing.dart` 的 MockClient 驱动真实 HTTP 序列化/解析，
//    SharedPreferences.setMockInitialValues 驱动真实本地缓存逻辑（GET/PATCH/409/离线 pending/reclaim）。
// 2. FamilySharingPage：注入真实 SharingService（MockClient 后端）+ AppState 子类
//    （只屏蔽 syncAll / patchMemberSettings 的真实网络副作用，其余状态字段为真实 AppState）。
//
// 运行：flutter test test/sharing_v17_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/family_sharing_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/sharing_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kBaseUrl = 'http://lifeos.test';
const String _kApiKey = 'test-key';

// ---------------------------------------------------------------------------
// 测试用后端：实现契约里的 5 个接口（内存状态）。
// ---------------------------------------------------------------------------

http.Response _jsonResponse(Object? body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

Map<String, dynamic> _decodeBody(http.Request req) =>
    (jsonDecode(req.body) as Map).cast<String, dynamic>();

List<int> _intList(Object? raw) {
  if (raw is! List) return <int>[];
  final List<int> out = <int>[];
  for (final Object? item in raw) {
    if (item is num) out.add(item.toInt());
    if (item is String) {
      final int? parsed = int.tryParse(item);
      if (parsed != null) out.add(parsed);
    }
  }
  return out;
}

class _MockSharingApi {
  _MockSharingApi() {
    modules = <String, Map<String, dynamic>>{
      'trips': <String, dynamic>{
        'share_new': true,
        'show_on_home': true,
        'notify': true,
        'custom_trips_flag': 'keep-me',
      },
      'albums': <String, dynamic>{
        'share_new': true,
        'show_on_home': true,
        'notify': true,
      },
      'ledger': <String, dynamic>{
        'share_new': false,
        'show_on_home': false,
        'notify': false,
        'ledger_only_flag': true,
      },
    };
  }

  late Map<String, Map<String, dynamic>> modules;
  int version = 3;

  int getCount = 0;
  int patchCount = 0;
  int previewCount = 0;
  int reclaimCount = 0;
  Map<String, dynamic>? lastPatchBody;
  final List<Map<String, dynamic>> previewBodies = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> reclaimBodies = <Map<String, dynamic>>[];

  /// 下一次 PATCH 返回 409（服务端版本已前进，trips.notify 被别处改成 false）。
  bool conflictOnce = false;

  /// 409 响应体里是否附带最新 preferences（false 时客户端只能回退 GET）。
  bool embedLatestOnConflict = true;

  /// 下一次 POST /reclaim 在服务端“断网”（客户端可拿同一 operation_id 重试）。
  bool reclaimFailOnce = false;

  /// reclaim 已执行成功后，预览全部归零。
  bool reclaimed = false;

  /// 用于把响应挂起（加载态 / 执行中防重复点击）。
  Completer<void>? getGate;
  Completer<void>? reclaimGate;

  Map<String, dynamic> snapshot() {
    final Map<String, dynamic> defaults = <String, dynamic>{
      'modules': <String, dynamic>{
        for (final String key in <String>['trips', 'albums', 'ledger'])
          key: key == 'ledger'
              ? <String, dynamic>{'share_new': false, 'show_on_home': false, 'notify': false}
              : <String, dynamic>{'share_new': true, 'show_on_home': true, 'notify': true},
      },
    };
    return <String, dynamic>{
      'member_id': 'm1',
      'version': version,
      'preferences': <String, dynamic>{
        'modules': <String, dynamic>{
          for (final MapEntry<String, Map<String, dynamic>> e in modules.entries)
            e.key: Map<String, dynamic>.from(e.value),
        },
        'ui_hint': <String, dynamic>{'density': 'cozy'},
      },
      'defaults': defaults,
      'effective_scope': <String, dynamic>{
        'kind': 'family',
        'member_ids': <String>['m1', 'm2', 'm2', 'm3'],
      },
      'server_note': 'top-level-unknown',
      'server_time': '2026-12-20T10:00:00Z',
    };
  }

  Map<String, dynamic> _previewFor(List<int> years) {
    final List<int> sorted = List<int>.from(years)..sort();
    final bool zero = reclaimed;
    final Map<String, Map<String, dynamic>> perYear = <String, Map<String, dynamic>>{
      '2025': <String, dynamic>{
        'eligible_count': zero ? 0 : 2,
        'photo_count': zero ? 0 : 7,
        'memory_count': zero ? 0 : 1,
        'affected_cities': zero
            ? <Map<String, dynamic>>[]
            : <Map<String, dynamic>>[
                <String, dynamic>{'city': '成都', 'province': '四川', 'trip_count': 2},
                <String, dynamic>{'city': '杭州', 'province': '浙江', 'trip_count': 1},
              ],
      },
      '2024': <String, dynamic>{
        'eligible_count': zero ? 0 : 1,
        'photo_count': zero ? 0 : 3,
        'memory_count': 0,
        'affected_cities': zero
            ? <Map<String, dynamic>>[]
            : <Map<String, dynamic>>[
                <String, dynamic>{'city': '阿坝', 'province': '四川', 'trip_count': 1},
              ],
      },
    };
    int eligible = 0;
    int photos = 0;
    int memories = 0;
    final Map<String, Map<String, dynamic>> merged = <String, Map<String, dynamic>>{};
    final List<Map<String, dynamic>> byYear = <Map<String, dynamic>>[];
    for (final int y in sorted) {
      final Map<String, dynamic> src = perYear['$y'] ??
          <String, dynamic>{
            'eligible_count': 0,
            'photo_count': 0,
            'memory_count': 0,
            'affected_cities': <Map<String, dynamic>>[],
          };
      eligible += src['eligible_count'] as int;
      photos += src['photo_count'] as int;
      memories += src['memory_count'] as int;
      final List<Map<String, dynamic>> cities = <Map<String, dynamic>>[];
      for (final Object? c in (src['affected_cities'] as List)) {
        final Map<String, dynamic> city = (c as Map).cast<String, dynamic>();
        cities.add(Map<String, dynamic>.from(city));
        final String name = city['city'] as String;
        final Map<String, dynamic>? existing = merged[name];
        if (existing == null) {
          merged[name] = Map<String, dynamic>.from(city);
        } else {
          existing['trip_count'] = (existing['trip_count'] as int) + (city['trip_count'] as int);
        }
      }
      byYear.add(<String, dynamic>{
        'year': y,
        'eligible_count': src['eligible_count'],
        'photo_count': src['photo_count'],
        'memory_count': src['memory_count'],
        'affected_cities': cities,
      });
    }
    return <String, dynamic>{
      'resource': 'trips',
      'years': sorted,
      'eligible_count': eligible,
      'photo_count': photos,
      'memory_count': memories,
      'affected_cities': merged.values.toList(),
      'by_year': byYear,
      'can_reclaim': eligible > 0,
    };
  }

  Future<http.Response> handle(http.Request req) async {
    final String path = req.url.path;

    if (req.method == 'POST' && path == '/api/sharing/reclaim/preview') {
      final Map<String, dynamic> body = _decodeBody(req);
      previewCount++;
      previewBodies.add(body);
      return _jsonResponse(_previewFor(_intList(body['years'])));
    }

    if (req.method == 'POST' && path == '/api/sharing/reclaim') {
      reclaimCount++;
      final Map<String, dynamic> body = _decodeBody(req);
      reclaimBodies.add(body);
      final Completer<void>? gate = reclaimGate;
      if (gate != null) await gate.future;
      if (reclaimFailOnce) {
        reclaimFailOnce = false;
        throw http.ClientException('收回请求网络中断');
      }
      reclaimed = true;
      final List<int> years = _intList(body['years']);
      final List<Map<String, dynamic>> results = <Map<String, dynamic>>[];
      if (years.contains(2025)) {
        results.add(<String, dynamic>{
          'trip_id': 't1',
          'title': '成都周末',
          'year': 2025,
          'status': 'reclaimed',
          'reason': null,
        });
        results.add(<String, dynamic>{
          'trip_id': 't2',
          'title': '杭州出差',
          'year': 2025,
          'status': 'reclaimed',
          'reason': null,
        });
      }
      if (years.contains(2024)) {
        results.add(<String, dynamic>{
          'trip_id': 't3',
          'title': '阿坝自驾',
          'year': 2024,
          'status': 'reclaimed',
          'reason': null,
        });
      }
      results.add(<String, dynamic>{
        'trip_id': 't9',
        'title': '重复分享的旧足迹',
        'year': 2025,
        'status': 'skipped',
        'reason': '已仅自己可见',
      });
      int reclaimedCount = 0;
      int skippedCount = 0;
      for (final Map<String, dynamic> r in results) {
        if (r['status'] == 'reclaimed') reclaimedCount++;
        if (r['status'] == 'skipped') skippedCount++;
      }
      version += 1;
      return _jsonResponse(<String, dynamic>{
        'operation_id': body['operation_id'],
        'resource': 'trips',
        'years': years,
        'version': version,
        'reclaimed_count': reclaimedCount,
        'skipped_count': skippedCount,
        'results': results,
      });
    }

    if (path == '/api/sharing/preferences') {
      if (req.method == 'GET') {
        getCount++;
        final Completer<void>? gate = getGate;
        if (gate != null) await gate.future;
        return _jsonResponse(snapshot());
      }
      if (req.method == 'PATCH') {
        patchCount++;
        final Map<String, dynamic> body = _decodeBody(req);
        lastPatchBody = body;
        final int expected = (body['expected_version'] as num?)?.toInt() ?? -1;
        if (conflictOnce || expected != version) {
          conflictOnce = false;
          // 模拟其他设备已抢先更新：服务端版本前进，trips.notify 变为 false。
          version += 1;
          modules['trips']!['notify'] = false;
          if (embedLatestOnConflict) {
            return _jsonResponse(<String, dynamic>{
              'error': 'version_conflict',
              'message': 'version conflict',
              ...snapshot(),
            }, 409);
          }
          return _jsonResponse(<String, dynamic>{
            'error': 'version_conflict',
            'message': 'version conflict',
          }, 409);
        }
        final Object? patchRaw = body['patch'];
        final Object? patchModules = patchRaw is Map ? patchRaw['modules'] : null;
        if (patchModules is Map) {
          patchModules.forEach((Object? key, Object? value) {
            if (key is! String || value is! Map) return;
            final Map<String, dynamic> target = modules.putIfAbsent(key, () => <String, dynamic>{});
            value.forEach((Object? k, Object? v) {
              if (k is String) target[k] = v;
            });
          });
        }
        version += 1;
        return _jsonResponse(snapshot());
      }
    }

    return _jsonResponse(
      <String, dynamic>{'error': 'not_found', 'message': 'no route ${req.method} $path'},
      404,
    );
  }
}

// ---------------------------------------------------------------------------
// Widget 测试辅助
// ---------------------------------------------------------------------------

/// 只屏蔽真实网络副作用（syncAll / patchMemberSettings 的 HTTP），其余状态字段/方法都是真实 AppState。
class _RecordingSharingAppState extends AppState {
  int syncCount = 0;
  final List<Map<String, dynamic>> patchedSettings = <Map<String, dynamic>>[];

  @override
  Future<void> syncAll() async {
    syncCount++;
  }

  @override
  Future<void> patchMemberSettings(Map<String, dynamic> fields) async {
    patchedSettings.add(Map<String, dynamic>.from(fields));
    memberSettings = <String, dynamic>{...?memberSettings, ...fields};
    notifyListeners();
  }
}

AppState _buildState({
  List<Map<String, dynamic>>? trips,
  Map<String, dynamic>? homeJson,
  List<Map<String, dynamic>>? members,
}) {
  final AppState state = _RecordingSharingAppState();
  state.serverUrl = _kBaseUrl;
  state.apiKey = _kApiKey;
  state.currentMember = <String, dynamic>{'id': 'm1', 'name': '小明'};
  state.familyMembers = members ??
      <Map<String, dynamic>>[
        <String, dynamic>{'id': 'm1', 'name': '小明'},
        <String, dynamic>{'id': 'm2', 'name': '小红'},
        <String, dynamic>{'id': 'm3', 'name': '小刚'},
      ];
  state.memberSettings = <String, dynamic>{
    'home_json': jsonEncode(homeJson ?? <String, dynamic>{'order': <String>['keep', 'me'], 'theme': 'warm'}),
  };
  state.trips = trips ?? <Map<String, dynamic>>[];
  return state;
}

Map<String, dynamic> _homeJson(AppState state) {
  final Object? raw = state.memberSettings?['home_json'];
  if (raw is String) return (jsonDecode(raw) as Map).cast<String, dynamic>();
  if (raw is Map) return raw.cast<String, dynamic>();
  return <String, dynamic>{};
}

/// 本人名下、对全家可见、未删除的行程（用于推导年份选项）：
/// 2025 ×2、2024 ×1、今年 ×1；其余分别属于「自己可见 / 家人 / 已删除」，均不应出现在年份 chips 中。
List<Map<String, dynamic>> _reclaimTrips() {
  final int nowYear = DateTime.now().year;
  return <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 't1',
      'title': '成都周末',
      'owner_id': 'm1',
      'visibility': 'family',
      'start_date': '2025-05-01',
      'deleted_at': null,
    },
    <String, dynamic>{
      'id': 't2',
      'title': '杭州出差',
      'owner_id': 'm1',
      'visibility': 'family',
      'start_date': '2025-08-12',
    },
    <String, dynamic>{
      'id': 't3',
      'title': '阿坝自驾',
      'owner_id': 'm1',
      'visibility': 'family',
      'start_date': '2024-10-03',
    },
    <String, dynamic>{
      'id': 't4',
      'title': '今年的行程',
      'owner_id': 'm1',
      'visibility': 'family',
      'start_date': '$nowYear-03-01',
    },
    <String, dynamic>{
      'id': 't5',
      'title': '自己的行程',
      'owner_id': 'm1',
      'visibility': 'self',
      'start_date': '2023-01-01',
    },
    <String, dynamic>{
      'id': 't6',
      'title': '家人的行程',
      'owner_id': 'm2',
      'visibility': 'family',
      'start_date': '2022-01-01',
    },
    <String, dynamic>{
      'id': 't7',
      'title': '已删除的行程',
      'owner_id': 'm1',
      'visibility': 'family',
      'start_date': '2021-01-01',
      'deleted_at': '2026-01-01T00:00:00Z',
    },
  ];
}

String _badgeText(WidgetTester tester, String module) {
  final Finder badge = find.byKey(ValueKey<String>('sharing-badge-$module'));
  final Text text = tester.widget<Text>(find.descendant(of: badge, matching: find.byType(Text)));
  return text.data ?? '';
}

bool _switchValue(WidgetTester tester, String key) =>
    tester.widget<SwitchListTile>(find.byKey(ValueKey<String>(key))).value;

/// 让 SnackBar 的自动隐藏计时器走完，避免测试结束时报 pending timer。
Future<void> _drainSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

Finder _scrollable() => find.byType(Scrollable).first;

/// 把（可能在懒加载 ListView 中尚未构建的）目标滚到可见区域。
Future<void> _scrollTo(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(target, 300, scrollable: _scrollable());
  } else {
    await tester.ensureVisible(target);
  }
  await tester.pumpAndSettle();
}

Future<void> _tapAt(WidgetTester tester, Finder target) async {
  await _scrollTo(tester, target);
  await tester.tap(target);
  await tester.pump();
}

/// 把 ListView 滚回顶部（懒加载的顶部提示条只有接近视口时才会被构建）。
Future<void> _scrollTop(WidgetTester tester) async {
  final ScrollableState scrollable = tester.state<ScrollableState>(_scrollable());
  if (scrollable.position.hasPixels && scrollable.position.pixels != 0) {
    scrollable.position.jumpTo(0);
    await tester.pumpAndSettle();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences prefs;

  Future<SharingService> makeService(http.Client client, {String memberId = ''}) async {
    final SharingService service = SharingService(
      baseUrl: '$_kBaseUrl/',
      apiKey: _kApiKey,
      httpClient: client,
      memberId: memberId,
      prefs: prefs,
    );
    await service.ensureLoaded();
    return service;
  }

  Future<SharingService> makePageService(http.Client client) => makeService(client, memberId: 'm1');

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
  });

  // =========================================================================
  // Service 层
  // =========================================================================

  group('SharingService', () {
    test('GET 解析偏好：保留未知字段与默认值，写入缓存并携带 X-API-Key', () async {
      final _MockSharingApi api = _MockSharingApi();
      final List<http.Request> requests = <http.Request>[];
      final http.Client client = MockClient((http.Request req) {
        requests.add(req);
        return api.handle(req);
      });
      final SharingService service = await makeService(client);

      final SharingPreferences p = await service.fetchPreferences();

      expect(requests, hasLength(1));
      expect(requests.single.method, 'GET');
      expect(requests.single.url.toString(), 'http://lifeos.test/api/sharing/preferences');
      expect(requests.single.headers['X-API-Key'], _kApiKey);
      expect(p.memberId, 'm1');
      expect(p.version, 3);
      expect(p.pendingSync, isFalse);
      expect(p.offline, isFalse);
      expect(p.fromCache, isFalse);
      expect(p.effectiveScopeKind, 'family');
      expect(p.effectiveScopeMemberIds, <String>['m1', 'm2', 'm3'], reason: '作用域成员去重保序');

      expect(p.module('trips').shareNew, isTrue);
      expect(p.module('trips').showOnHome, isTrue);
      expect(p.module('trips').notify, isTrue);
      expect(p.module('trips').extra['custom_trips_flag'], 'keep-me');
      expect(p.module('ledger').shareNew, isFalse);
      expect(p.module('ledger').extra['ledger_only_flag'], isTrue);
      // 服务端 modules 未给出的模块回退到内置默认值（与服务端默认一致）。
      expect(p.module('courses').shareNew, isTrue);
      expect(p.module('shared_expenses').notify, isTrue);
      expect(p.module('health').shareNew, isFalse);
      expect(p.module('ai').notify, isFalse);
      expect(p.defaults['trips']!.shareNew, isTrue);
      expect(p.defaults['ledger']!.shareNew, isFalse);
      expect(p.defaultsFor('albums').showOnHome, isTrue);

      // 未知字段原样保留。
      final Map<String, dynamic> out = p.toJson();
      expect(out['server_note'], 'top-level-unknown');
      expect(out['server_time'], '2026-12-20T10:00:00Z');
      expect((out['preferences'] as Map)['ui_hint'], <String, dynamic>{'density': 'cozy'});
      final Map<String, dynamic> outModules = ((out['preferences'] as Map)['modules'] as Map).cast<String, dynamic>();
      expect(outModules['trips'], containsPair('custom_trips_flag', 'keep-me'));
      expect(outModules['ledger'], containsPair('ledger_only_flag', true));
      expect(outModules.keys, containsAll(<String>['trips', 'albums', 'ledger', 'ai']));

      // 缓存 key：按 baseUrl + memberId 隔离。
      expect(service.cacheKey, 'sharing_prefs_cache_http://lifeos.test|m1');
      expect(service.pendingKey, 'sharing_prefs_pending_http://lifeos.test|m1');
      expect(service.hasPendingSync, isFalse);
      expect(service.pendingKey, isNot(contains('test-key')), reason: 'apiKey 不应出现在 key 中');
      final Map<String, dynamic> cached =
          (jsonDecode(prefs.getString(service.cacheKey)!) as Map).cast<String, dynamic>();
      expect(cached['version'], 3);
      expect(cached['server_note'], 'top-level-unknown');
      final Map<String, dynamic> cachedModules =
          (((cached['preferences'] as Map)['modules'] as Map)).cast<String, dynamic>();
      expect(cachedModules['trips'], containsPair('custom_trips_flag', 'keep-me'));
      expect(prefs.getString(service.pendingKey), isNull);
    });

    test('离线 GET：无缓存抛错；有缓存回退 stale 且按 baseUrl 隔离', () async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = false;
      final http.Client client = MockClient((http.Request req) async {
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });
      final SharingService service = await makeService(client);

      offline = true;
      await expectLater(service.fetchPreferences(), throwsA(isA<Exception>()));
      expect(service.currentPreferences, isNull);
      expect(service.hasPendingSync, isFalse);

      offline = false;
      final SharingPreferences first = await service.fetchPreferences();
      expect(first.version, 3);

      offline = true;
      final SharingPreferences stale = await service.fetchPreferences();
      expect(stale.offline, isTrue);
      expect(stale.fromCache, isTrue);
      expect(stale.version, 3);
      expect(stale.module('trips').shareNew, isTrue);
      expect(stale.toJson()['server_note'], 'top-level-unknown');
      expect(stale.module('trips').extra['custom_trips_flag'], 'keep-me');
      expect(service.currentPreferences!.offline, isTrue);

      // 不同 baseUrl 的同名成员不会读到这份缓存。
      final SharingService other = SharingService(
        baseUrl: 'http://other.test',
        apiKey: _kApiKey,
        httpClient: client,
        memberId: 'm1',
        prefs: prefs,
      );
      await other.ensureLoaded();
      expect(other.cachedPreferences, isNull);
      await expectLater(other.fetchPreferences(), throwsA(isA<Exception>()));
      expect(other.cacheKey, 'sharing_prefs_cache_http://other.test|m1');
    });

    test('PATCH 局部更新：只发送变更字段并携带 expected_version，成功 version+1', () async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makeService(MockClient(api.handle));
      await service.fetchPreferences();

      SharingPreferences p = await service.updateModule('trips', shareNew: false);
      expect(api.patchCount, 1);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false},
          },
        },
        'expected_version': 3,
      });
      expect(p.version, 4);
      expect(p.pendingSync, isFalse);
      expect(p.offline, isFalse);
      expect(p.module('trips').shareNew, isFalse);
      expect(p.module('trips').showOnHome, isTrue, reason: '未变的开关保持原值');
      expect(p.module('trips').notify, isTrue);
      expect(p.module('trips').extra['custom_trips_flag'], 'keep-me', reason: 'PATCH 响应后未知字段仍在');
      expect(p.toJson()['server_note'], 'top-level-unknown');
      expect(service.hasPendingSync, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);
      expect((jsonDecode(prefs.getString(service.cacheKey)!) as Map)['version'], 4);

      p = await service.updateModule('trips', notify: false);
      expect(api.patchCount, 2);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'notify': false},
          },
        },
        'expected_version': 4,
      });
      expect(p.version, 5);
      expect(p.module('trips').shareNew, isFalse);
      expect(p.module('trips').notify, isFalse);
      expect(p.module('trips').extra['custom_trips_flag'], 'keep-me');
      expect(p.toJson()['server_note'], 'top-level-unknown');

      // 没有字段变化时不发请求。
      p = await service.updateModule('trips');
      expect(api.patchCount, 2);
      expect(p.version, 5);
    });

    test('409：采用冲突响应中的最新值，清 pending 并抛 SharingPreferenceConflictException', () async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makeService(MockClient(api.handle));
      await service.fetchPreferences();
      api.conflictOnce = true;

      SharingPreferenceConflictException? conflict;
      try {
        await service.updateModule('trips', shareNew: false);
      } on SharingPreferenceConflictException catch (e) {
        conflict = e;
      }
      expect(conflict, isNotNull);
      expect(conflict!.message, kSharingConflictMessage);
      expect(kSharingConflictMessage, '其他设备已更新设置，已载入最新值，请确认后重试');
      expect(api.patchCount, 1);
      expect(api.getCount, 1, reason: '响应体带最新值，不需要再 GET');

      final SharingPreferences latest = conflict.latest!;
      expect(latest.version, 4);
      expect(latest.pendingSync, isFalse);
      expect(latest.offline, isFalse);
      expect(latest.module('trips').shareNew, isTrue, reason: '服务端未接受此前乐观值，以服务端为准');
      expect(latest.module('trips').notify, isFalse, reason: '其他设备改的字段已载入');
      expect(latest.toJson()['server_note'], 'top-level-unknown');
      expect(latest.module('trips').extra['custom_trips_flag'], 'keep-me');

      final SharingPreferences cur = service.currentPreferences!;
      expect(cur.version, 4);
      expect(cur.module('trips').shareNew, isTrue);
      expect(cur.module('trips').notify, isFalse);
      expect(cur.pendingSync, isFalse);
      expect(service.hasPendingSync, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);
      final Map<String, dynamic> cached =
          (jsonDecode(prefs.getString(service.cacheKey)!) as Map).cast<String, dynamic>();
      expect(cached['version'], 4);
      final Map<String, dynamic> cachedTrips =
          ((((cached['preferences'] as Map)['modules'] as Map)['trips'] as Map)).cast<String, dynamic>();
      expect(cachedTrips['share_new'], isTrue);
      expect(cachedTrips['notify'], isFalse);
      expect(cachedTrips['custom_trips_flag'], 'keep-me');
      expect(cached['server_note'], 'top-level-unknown');

      // 冲突后本地状态已与服务器对齐：下一次修改以最新 version 为基线。
      final SharingPreferences next = await service.updateModule('trips', showOnHome: false);
      expect(api.lastPatchBody!['expected_version'], 4);
      expect(next.version, 5);
      expect(next.module('trips').showOnHome, isFalse);
    });

    test('409：响应体无最新值时回退 GET 重载，保留未知字段并清 pending', () async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makeService(MockClient(api.handle));
      await service.fetchPreferences();
      api.conflictOnce = true;
      api.embedLatestOnConflict = false;

      SharingPreferenceConflictException? conflict;
      try {
        await service.updateModule('trips', showOnHome: false);
      } on SharingPreferenceConflictException catch (e) {
        conflict = e;
      }
      expect(conflict, isNotNull);
      expect(conflict!.latest, isNotNull);
      expect(api.patchCount, 1);
      expect(api.getCount, 2, reason: '冲突响应没有最新值 → 重新 GET');
      expect(conflict.latest!.version, 4);
      expect(conflict.latest!.module('trips').showOnHome, isTrue);
      expect(conflict.latest!.module('trips').notify, isFalse);
      expect(conflict.latest!.toJson()['server_note'], 'top-level-unknown');
      expect(conflict.latest!.module('trips').extra['custom_trips_flag'], 'keep-me');
      expect(service.hasPendingSync, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);
      expect(service.currentPreferences!.version, 4);
    });

    test('离线 updateModule：乐观变窄立即生效并落盘 pending，联网 flushPending 后清除', () async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = false;
      int patchAttempts = 0;
      final http.Client client = MockClient((http.Request req) async {
        if (req.method == 'PATCH') patchAttempts++;
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });
      final SharingService service = await makeService(client);
      await service.fetchPreferences();
      offline = true;

      SharingPreferences p = await service.updateModule('trips', shareNew: false);
      expect(p.pendingSync, isTrue, reason: '离线不抛错，返回待同步状态');
      expect(p.toJson().containsKey('modules'), isFalse, reason: '乐观合并不应在根对象留下多余的 modules 字段');
      expect(p.module('trips').shareNew, isFalse, reason: '本机立即采用较窄范围');
      expect(p.module('trips').showOnHome, isTrue);
      expect(p.module('trips').notify, isTrue);
      expect(p.toJson()['server_note'], 'top-level-unknown');
      expect(service.hasPendingSync, isTrue);
      expect(service.currentPreferences!.module('trips').shareNew, isFalse);
      expect(patchAttempts, 1, reason: '尝试过 PATCH 但网络失败（请求未到达服务端）');
      expect(api.patchCount, 0, reason: '离线时 PATCH 未到达服务端');
      expect(api.version, 3, reason: '服务端未收到变更');

      Map<String, dynamic> pending =
          (jsonDecode(prefs.getString(service.pendingKey)!) as Map).cast<String, dynamic>();
      expect(pending['base_version'], 3);
      expect(pending['seq'], 1);
      expect(pending['patch'], <String, dynamic>{
        'modules': <String, dynamic>{
          'trips': <String, dynamic>{'share_new': false},
        },
      });
      expect(pending['optimistic'], isA<Map>());
      expect(((pending['optimistic'] as Map)['preferences'] as Map)['modules'], isA<Map>());
      expect((jsonDecode(prefs.getString(service.cacheKey)!) as Map)['version'], 3);

      // 第二次离线修改：patch 深合并累积，基线版本不变。
      p = await service.updateModule('trips', showOnHome: false);
      expect(p.pendingSync, isTrue);
      expect(p.module('trips').shareNew, isFalse);
      expect(p.module('trips').showOnHome, isFalse);
      expect(patchAttempts, 2);
      expect(api.patchCount, 0);
      pending = (jsonDecode(prefs.getString(service.pendingKey)!) as Map).cast<String, dynamic>();
      expect(pending['patch'], <String, dynamic>{
        'modules': <String, dynamic>{
          'trips': <String, dynamic>{'share_new': false, 'show_on_home': false},
        },
      });
      expect(pending['base_version'], 3, reason: '累积 patch 仍以原始成功 GET 的 version 为基线');
      expect(pending['seq'], 2);

      // 仍离线：flushPending 返回 false，pending 保留。
      expect(await service.flushPending(), isFalse);
      expect(service.hasPendingSync, isTrue);
      expect(service.currentPreferences!.module('trips').shareNew, isFalse);
      expect(patchAttempts, 3);
      expect(api.patchCount, 0);

      // 恢复联网：flushPending 带基线版本 PATCH，成功后清 pending 并更新缓存。
      offline = false;
      expect(await service.flushPending(), isTrue);
      expect(service.hasPendingSync, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);
      expect(api.version, 4);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false, 'show_on_home': false},
          },
        },
        'expected_version': 3,
      });
      final SharingPreferences after = service.currentPreferences!;
      expect(after.version, 4);
      expect(after.pendingSync, isFalse);
      expect(after.offline, isFalse);
      expect(after.module('trips').shareNew, isFalse);
      expect(after.module('trips').showOnHome, isFalse);
      expect(after.module('trips').notify, isTrue);
      expect(after.toJson()['server_note'], 'top-level-unknown');
      expect(after.module('trips').extra['custom_trips_flag'], 'keep-me');
      final Map<String, dynamic> cached =
          (jsonDecode(prefs.getString(service.cacheKey)!) as Map).cast<String, dynamic>();
      expect(cached['version'], 4);
      expect(cached['server_note'], 'top-level-unknown');
      final Map<String, dynamic> cachedTrips =
          ((((cached['preferences'] as Map)['modules'] as Map)['trips'] as Map)).cast<String, dynamic>();
      expect(cachedTrips['share_new'], isFalse);
      expect(cachedTrips['show_on_home'], isFalse);
      expect(cachedTrips['custom_trips_flag'], 'keep-me');

      // 已无 pending：再次 flush 是幂等的空操作。
      expect(await service.flushPending(), isTrue);
      expect(patchAttempts, 4, reason: 'flush 空 pending 不再发 PATCH（前 4 次 = 离线 2 次 + 离线 flush 1 次 + 成功 flush 1 次）');
      expect(api.patchCount, 1);
    });

    test('重启后从本地恢复 pending 与乐观值，联网 fetch 仍保留 pending，flush 后对齐', () async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = false;
      int patchAttempts = 0;
      final http.Client client = MockClient((http.Request req) async {
        if (req.method == 'PATCH') patchAttempts++;
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });
      final SharingService first = await makeService(client);
      await first.fetchPreferences();
      offline = true;
      await first.updateModule('trips', shareNew: false);
      expect(first.hasPendingSync, isTrue);

      // 模拟应用重启：新实例不传 memberId，通过本地指针恢复上次使用的作用域。
      final SharingService restarted = SharingService(
        baseUrl: '$_kBaseUrl/',
        apiKey: _kApiKey,
        httpClient: client,
        prefs: prefs,
      );
      await restarted.ensureLoaded();
      expect(restarted.memberId, 'm1');
      expect(restarted.hasPendingSync, isTrue);
      final SharingPreferences restored = restarted.currentPreferences!;
      expect(restored.pendingSync, isTrue);
      expect(restored.module('trips').shareNew, isFalse, reason: '乐观值不丢失');
      expect(restored.module('trips').showOnHome, isTrue);
      expect(restored.toJson()['server_note'], 'top-level-unknown');

      // 仍离线时取一次：返回本地缓存，标 offline/fromCache。
      final SharingPreferences stale = await restarted.fetchPreferences();
      expect(stale.offline, isTrue);
      expect(stale.fromCache, isTrue);
      expect(stale.pendingSync, isTrue);
      expect(stale.module('trips').shareNew, isFalse);

      // 恢复联网 GET：把 pending 合并到服务端视图上（服务端旧值 true 被本地 false 覆盖）。
      offline = false;
      final SharingPreferences refreshed = await restarted.fetchPreferences();
      expect(refreshed.pendingSync, isTrue);
      expect(refreshed.offline, isFalse);
      expect(refreshed.version, 3);
      expect(refreshed.module('trips').shareNew, isFalse);
      expect(refreshed.module('trips').showOnHome, isTrue);
      expect(restarted.hasPendingSync, isTrue);
      expect(patchAttempts, 1, reason: 'fetchPreferences 不应隐式发 PATCH（只有离线那次尝试）');
      expect(api.patchCount, 0);

      expect(await restarted.flushPending(), isTrue);
      expect(patchAttempts, 2);
      expect(api.patchCount, 1);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false},
          },
        },
        'expected_version': 3,
      });
      expect(api.version, 4);
      expect(restarted.hasPendingSync, isFalse);
      expect(restarted.currentPreferences!.version, 4);
      expect(restarted.currentPreferences!.module('trips').shareNew, isFalse);
      expect(prefs.getString(restarted.pendingKey), isNull);
    });

    test('reclaim：预览解析汇总与按年明细；执行失败后重试复用同一 operation_id', () async {
      final _MockSharingApi api = _MockSharingApi();
      bool failFirstReclaim = true;
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.path == '/api/sharing/reclaim' && failFirstReclaim) {
          failFirstReclaim = false;
          api.reclaimCount++;
          api.reclaimBodies.add(_decodeBody(req));
          throw http.ClientException('network down');
        }
        return api.handle(req);
      });
      final SharingService service = await makeService(client);
      await service.fetchPreferences();

      final SharingReclaimPreview preview = await service.previewReclaim(years: <int>[2025, 2024]);
      expect(api.previewCount, 1);
      expect(api.previewBodies.single, <String, dynamic>{
        'resource': 'trips',
        'years': <int>[2024, 2025],
      });
      expect(preview.resource, 'trips');
      expect(preview.years, <int>[2024, 2025]);
      expect(preview.eligibleCount, 3);
      expect(preview.photoCount, 10);
      expect(preview.memoryCount, 1);
      expect(preview.canReclaim, isTrue);
      expect(preview.byYear, hasLength(2));
      expect(preview.byYear.first.year, 2024);
      expect(preview.byYear.first.eligibleCount, 1);
      expect(preview.byYear.first.photoCount, 3);
      expect(preview.byYear.first.memoryCount, 0);
      expect(preview.byYear.first.affectedCities.single.city, '阿坝');
      expect(preview.byYear.last.year, 2025);
      expect(preview.byYear.last.eligibleCount, 2);
      expect(preview.byYear.last.photoCount, 7);
      expect(preview.byYear.last.memoryCount, 1);
      expect(preview.byYear.last.affectedCities.map((SharingReclaimCity c) => c.city).toList(), <String>['成都', '杭州']);
      expect(preview.affectedCities.map((SharingReclaimCity c) => c.city).toList(), <String>['阿坝', '成都', '杭州']);
      expect(preview.affectedCityNames, <String>['阿坝', '成都', '杭州']);
      expect(preview.affectedCities.first.province, '四川');
      expect(preview.affectedCities.first.tripCount, 1);
      expect(preview.affectedCities[1].tripCount, 2);
      expect(preview.toJson()['can_reclaim'], isTrue);

      final String operationId = SharingService.generateOperationId();
      expect(
        RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$').hasMatch(operationId),
        isTrue,
        reason: 'operation_id 应为 UUID v4：$operationId',
      );
      expect(SharingService.generateOperationId(), isNot(operationId));

      // 第一次：网络失败（调用方保留同一 operationId）。
      await expectLater(
        service.executeReclaim(years: <int>[2024, 2025], operationId: operationId),
        throwsA(isA<Exception>()),
      );
      expect(api.reclaimCount, 1);

      // 重试：请求体与第一次完全一致（含同一 operation_id）。
      final SharingReclaimResult result = await service.executeReclaim(
        years: <int>[2024, 2025],
        operationId: operationId,
      );
      expect(api.reclaimCount, 2);
      expect(api.reclaimBodies, hasLength(2));
      expect(api.reclaimBodies[0], api.reclaimBodies[1]);
      for (final Map<String, dynamic> body in api.reclaimBodies) {
        expect(body['resource'], 'trips');
        expect(body['years'], <int>[2024, 2025]);
        expect(body['confirm'], isTrue);
        expect(body['operation_id'], operationId);
      }
      expect(result.operationId, operationId);
      expect(result.resource, 'trips');
      expect(result.years, <int>[2024, 2025]);
      expect(result.version, 4);
      expect(result.reclaimedCount, 3);
      expect(result.skippedCount, 1);
      expect(result.results, hasLength(4));
      expect(result.results.first.tripId, 't1');
      expect(result.results.first.title, '成都周末');
      expect(result.results.first.isReclaimed, isTrue);
      expect(result.results.first.statusLabel, '已收回');
      expect(result.results.last.tripId, 't9');
      expect(result.results.last.title, '重复分享的旧足迹');
      expect(result.results.last.isSkipped, isTrue);
      expect(result.results.last.statusLabel, '跳过');
      expect(result.results.last.reason, '已仅自己可见');
      expect(result.failedCount, 0);
      expect(result.hasFailures, isFalse);
      expect(result.toJson()['operation_id'], operationId);

      // 收回成功后再次预览：所选年份已无可收回项。
      final SharingReclaimPreview after = await service.previewReclaim(years: <int>[2025]);
      expect(after.eligibleCount, 0);
      expect(after.photoCount, 0);
      expect(after.memoryCount, 0);
      expect(after.affectedCities, isEmpty);
      expect(after.affectedCityNames, isEmpty);
      expect(after.canReclaim, isFalse);
    });
  });

  // =========================================================================
  // Widget 层
  // =========================================================================

  group('FamilySharingPage', () {
    testWidgets('加载态 → 模块卡渲染 → 切换开关先确认，确认后调用 updateModule 并同步 home_json', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      api.getGate = Completer<void>();
      final SharingService service = await makePageService(MockClient(api.handle));
      final AppState state = _buildState();

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pump();

      // 加载态。
      expect(find.text('家庭共享'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-loading')), findsOneWidget);
      expect(api.getCount, 1);

      api.getGate!.complete();
      api.getGate = null;
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sharing-loading')), findsNothing);

      // 顶部说明卡 + 当前可见范围卡。
      expect(find.byKey(const ValueKey('sharing-intro-card')), findsOneWidget);
      expect(find.textContaining('这些设置只影响你以后新建的内容和你的首页'), findsOneWidget);
      expect(find.textContaining('可在下方管理过去分享'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-scope-card')), findsOneWidget);
      expect(find.text('当前可见范围：家庭（3 位成员）'), findsOneWidget);
      for (final String n in <String>['小明', '小红', '小刚']) {
        expect(find.byKey(ValueKey<String>('sharing-scope-member-$n')), findsOneWidget);
      }

      // 模块卡：标题 + 状态徽标 + 三个开关。
      expect(find.byKey(const ValueKey('sharing-card-trips')), findsOneWidget);
      expect(find.text('足迹'), findsWidgets);
      expect(_badgeText(tester, 'trips'), '默认家人可见');
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);
      expect(_switchValue(tester, 'sharing-trips-home'), isTrue);
      expect(_switchValue(tester, 'sharing-trips-notify'), isTrue);
      expect(find.text('分享我新建的内容'), findsWidgets);
      expect(find.text('在我的首页显示'), findsWidgets);
      expect(find.text('通知我'), findsWidgets);
      expect(find.text('新建的足迹默认对全家可见'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsNothing);

      // 点开关 → 影响说明确认弹窗。
      final Finder shareTile = find.byKey(const ValueKey('sharing-trips-share'));
      await tester.ensureVisible(shareTile);
      await tester.pumpAndSettle();
      await tester.tap(shareTile);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sharing-dialog-trips-share')), findsOneWidget);
      expect(find.text('更改共享设置'), findsOneWidget);
      expect(find.text('足迹 · 分享我新建的内容'), findsOneWidget);
      expect(find.text('关闭后，新建的足迹默认仅自己可见；旧记录保留原范围。'), findsOneWidget);
      expect(find.textContaining('已分享的旧内容不会被追溯收回'), findsOneWidget);

      // 取消：不调用 updateModule，不写 home_json。
      await tester.tap(find.byKey(const ValueKey('sharing-dialog-cancel-trips-share')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sharing-dialog-trips-share')), findsNothing);
      expect(api.patchCount, 0);
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);
      expect(_homeJson(state).containsKey('shareNewTripsByDefault'), isFalse);

      // 再次点开关 → 确认更改。
      await tester.tap(shareTile);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sharing-dialog-ok-trips-share')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('sharing-dialog-trips-share')), findsNothing);
      expect(api.patchCount, 1);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false},
          },
        },
        'expected_version': 3,
      });
      expect(service.currentPreferences!.version, 4);
      expect(service.hasPendingSync, isFalse);
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse);
      expect(_badgeText(tester, 'trips'), '默认仅自己');
      expect(find.text('新建内容默认仅自己可见；旧记录保留原范围'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);

      // 旧版兼容：home_json 里两套 key 同步为 false，其它 key 原样保留。
      final Map<String, dynamic> home = _homeJson(state);
      expect(home['shareNewTripsByDefault'], isFalse);
      expect(home['share_new_trips_by_default'], isFalse);
      expect(home['order'], <String>['keep', 'me']);
      expect(home['theme'], 'warm');
      expect((state as _RecordingSharingAppState).patchedSettings, hasLength(1));

      // 成功保存不弹「待同步」提示。
      expect(find.text('已在本机保存，待同步；其他设备将在同步后生效'), findsNothing);
    });

    testWidgets('离线切换：乐观收窄 + 待同步/离线提示，恢复联网点「立即重试」后清除', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = false;
      int patchAttempts = 0;
      final http.Client client = MockClient((http.Request req) async {
        if (req.method == 'PATCH') patchAttempts++;
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });
      final SharingService service = await makePageService(client);
      final AppState state = _buildState();

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();
      expect(api.getCount, 1);
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);

      offline = true;
      await _tapAt(tester, find.byKey(const ValueKey('sharing-trips-share')));
      await tester.pumpAndSettle();
      expect(find.text('关闭后，新建的足迹默认仅自己可见；旧记录保留原范围。'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sharing-dialog-ok-trips-share')));
      await tester.pumpAndSettle();
      await _scrollTop(tester);

      // 乐观更新：本机立即采用较窄范围，UI 显示待同步 + 离线，并说明其他设备同步后才生效。
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse);
      expect(_badgeText(tester, 'trips'), '默认仅自己');
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsOneWidget);
      expect(find.text('有设置待同步，联网后自动重试；其他设备将在同步后生效'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsOneWidget);
      expect(find.text('离线：显示的是上次同步的设置'), findsOneWidget);
      expect(find.text('已在本机保存，待同步；其他设备将在同步后生效'), findsOneWidget);
      expect(service.hasPendingSync, isTrue);
      expect(prefs.getString(service.pendingKey), isNotNull);
      expect(patchAttempts, 1, reason: '离线时尝试过 PATCH 并失败（未到达服务端）');
      expect(api.patchCount, 0);
      expect(api.version, 3);
      // 旧字段同样立即生效。
      expect(_homeJson(state)['shareNewTripsByDefault'], isFalse);

      // 恢复联网：点「立即重试」。
      offline = false;
      await tester.tap(find.byKey(const ValueKey('sharing-retry-sync')));
      await tester.pumpAndSettle();

      expect(patchAttempts, 2);
      expect(api.patchCount, 1);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false},
          },
        },
        'expected_version': 3,
      });
      expect(api.version, 4);
      expect(service.hasPendingSync, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsNothing);
      expect(find.text('已同步到服务器，其他设备刷新后生效'), findsOneWidget);
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse);
      expect(_badgeText(tester, 'trips'), '默认仅自己');
      expect(service.currentPreferences!.version, 4);

      await _drainSnackBars(tester);
    });

    testWidgets('冷启动离线：从本地缓存恢复乐观值与待同步标记，联网重试后清除', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = false;
      int patchAttempts = 0;
      final http.Client client = MockClient((http.Request req) async {
        if (req.method == 'PATCH') patchAttempts++;
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });

      // 第一次会话：在线载入 → 离线关闭足迹分享（乐观快照 + pending 落盘）。
      final SharingService firstSession = SharingService(
        baseUrl: _kBaseUrl,
        apiKey: _kApiKey,
        httpClient: client,
        prefs: prefs,
      );
      await firstSession.ensureLoaded();
      await firstSession.fetchPreferences();
      offline = true;
      final SharingPreferences pendingPrefs = await firstSession.updateModule('trips', shareNew: false);
      expect(pendingPrefs.pendingSync, isTrue);
      expect(firstSession.hasPendingSync, isTrue);
      expect(patchAttempts, 1);
      expect(api.patchCount, 0);

      // 冷启动：新的 service（不传 memberId，靠本地指针定位上次作用域）+ 断网打开页面。
      final SharingService restarted = SharingService(
        baseUrl: _kBaseUrl,
        apiKey: _kApiKey,
        httpClient: client,
        prefs: prefs,
      );
      final AppState state = _buildState();
      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: restarted)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('sharing-loading')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsOneWidget);
      expect(restarted.hasPendingSync, isTrue);
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse, reason: '离线冷启动仍显示乐观收窄后的值');
      expect(_badgeText(tester, 'trips'), '默认仅自己');
      expect(patchAttempts, 1, reason: '离线期间 PATCH 均失败（未到达服务端）');
      expect(api.patchCount, 0);

      // 恢复联网：点「立即重试」→ flush 成功 → 两个条都消失，值保持较窄范围。
      offline = false;
      await tester.tap(find.byKey(const ValueKey('sharing-retry-sync')));
      await tester.pumpAndSettle();

      expect(patchAttempts, 2);
      expect(api.patchCount, 1);
      expect(api.lastPatchBody, <String, dynamic>{
        'patch': <String, dynamic>{
          'modules': <String, dynamic>{
            'trips': <String, dynamic>{'share_new': false},
          },
        },
        'expected_version': 3,
      });
      expect(api.version, 4);
      expect(restarted.hasPendingSync, isFalse);
      expect(prefs.getString(restarted.pendingKey), isNull);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsNothing);
      expect(find.text('已同步到服务器，其他设备刷新后生效'), findsOneWidget);
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse);
      expect(_badgeText(tester, 'trips'), '默认仅自己');
      expect(restarted.currentPreferences!.version, 4);
      expect(find.byKey(const ValueKey('sharing-notice-banner')), findsNothing);

      await _drainSnackBars(tester);
    });

    testWidgets('409 冲突：载入服务端最新值、提示用户确认后重试，不保留失败的乐观值', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makePageService(MockClient(api.handle));
      final AppState state = _buildState();

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);
      expect(_switchValue(tester, 'sharing-trips-notify'), isTrue);

      api.conflictOnce = true;
      await _tapAt(tester, find.byKey(const ValueKey('sharing-trips-share')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sharing-dialog-ok-trips-share')));
      await tester.pumpAndSettle();
      // 顶部内联提示条在懒加载 ListView 顶部，先滚回顶部再断言。
      await _scrollTop(tester);

      expect(api.patchCount, 1);
      expect(api.getCount, 1, reason: '冲突响应里带最新快照，无需再 GET');
      expect(find.byKey(const ValueKey('sharing-notice-banner')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('sharing-notice-banner')),
          matching: find.text(kSharingConflictMessage),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(SnackBar), matching: find.text(kSharingConflictMessage)),
        findsOneWidget,
      );

      // 以服务端为准：share_new 仍为 true；其他设备改的 notify=false 已载入；待同步已清。
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);
      expect(_switchValue(tester, 'sharing-trips-notify'), isFalse);
      expect(_badgeText(tester, 'trips'), '默认家人可见');
      expect(find.text('不推送该类家庭动态；仍可在应用内查看'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);
      expect(service.hasPendingSync, isFalse);
      expect(service.currentPreferences!.version, 4);
      expect(service.currentPreferences!.module('trips').notify, isFalse);
      expect(prefs.getString(service.pendingKey), isNull);

      // 旧字段以服务端最新值为准回写（不逆着服务端跑），其它 key 保留。
      final Map<String, dynamic> home = _homeJson(state);
      expect(home['shareNewTripsByDefault'], isTrue);
      expect(home['share_new_trips_by_default'], isTrue);
      expect(home['order'], <String>['keep', 'me']);
      expect(home['theme'], 'warm');

      await _drainSnackBars(tester);

      // 用户确认后重试同一开关：这次以最新 version=4 为基线并成功。
      await tester.tap(find.byKey(const ValueKey('sharing-trips-share')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sharing-dialog-ok-trips-share')));
      await tester.pumpAndSettle();
      expect(api.patchCount, 2);
      expect(api.lastPatchBody!['expected_version'], 4);
      expect(service.currentPreferences!.version, 5);
      expect(_switchValue(tester, 'sharing-trips-share'), isFalse);
      expect(find.byKey(const ValueKey('sharing-notice-banner')), findsNothing);
      expect(_homeJson(state)['shareNewTripsByDefault'], isFalse);
    });

    testWidgets('管理过去分享：年份推导 → 预览 → 二次确认 → 执行中防重复 → 结果与刷新', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makePageService(MockClient(api.handle));
      final AppState state = _buildState(trips: _reclaimTrips());

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();

      // 年份 chips 由本人名下、对全家可见、未删除、非今年的行程推导。
      final Finder history = find.byKey(const ValueKey('sharing-manage-history'));
      await _scrollTo(tester, history);
      expect(history, findsOneWidget);
      expect(find.text('管理过去分享'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-reclaim-year-2025')), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-reclaim-year-2024')), findsOneWidget);
      final int nowYear = DateTime.now().year;
      expect(find.byKey(ValueKey<String>('sharing-reclaim-year-$nowYear')), findsNothing, reason: '不含今年');
      expect(find.byKey(const ValueKey('sharing-reclaim-year-2023')), findsNothing, reason: '自己可见的行程不计入');
      expect(find.byKey(const ValueKey('sharing-reclaim-year-2022')), findsNothing, reason: '家人的行程不计入');
      expect(find.byKey(const ValueKey('sharing-reclaim-year-2021')), findsNothing, reason: '已删除的行程不计入');
      // 最后一个模块（AI 对话）默认仅自己，徽标正确。
      expect(_badgeText(tester, 'ai'), '默认仅自己');

      // 未选年份点预览 → SnackBar 提示，不发请求。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      expect(find.text('请先选择要收回的年份'), findsOneWidget);
      expect(api.previewCount, 0);
      expect(find.byKey(const ValueKey('sharing-reclaim-preview-card')), findsNothing);
      await _drainSnackBars(tester);

      // 选 2025 + 2024 → 预览。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2025')));
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2024')));
      expect(tester.widget<FilterChip>(find.byKey(const ValueKey('sharing-reclaim-year-2025'))).selected, isTrue);
      expect(tester.widget<FilterChip>(find.byKey(const ValueKey('sharing-reclaim-year-2024'))).selected, isTrue);
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();

      expect(api.previewCount, 1);
      expect(api.previewBodies.single, <String, dynamic>{
        'resource': 'trips',
        'years': <int>[2024, 2025],
      });
      final Finder previewCard = find.byKey(const ValueKey('sharing-reclaim-preview-card'));
      expect(previewCard, findsOneWidget);
      Finder inPreview(String text) => find.descendant(of: previewCard, matching: find.text(text));
      expect(inPreview('收回预览（2024、2025 年）'), findsOneWidget);
      expect(inPreview('将收回 3 条足迹'), findsOneWidget);
      expect(inPreview('关联 10 张照片'), findsOneWidget);
      expect(inPreview('1 条旅行回忆'), findsOneWidget);
      expect(inPreview('可能减少的点亮城市：阿坝、成都、杭州'), findsOneWidget);
      expect(inPreview('按年明细'), findsOneWidget);
      expect(inPreview('2024 年：1 条足迹 · 3 张照片 · 0 条回忆；涉及城市：阿坝'), findsOneWidget);
      expect(inPreview('2025 年：2 条足迹 · 7 张照片 · 1 条回忆；涉及城市：成都、杭州'), findsOneWidget);
      expect(inPreview('正在收回…'), findsNothing);

      // 取消：只是关闭预览，不调收回接口。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-cancel')));
      await tester.pumpAndSettle();
      expect(previewCard, findsNothing);
      expect(api.reclaimCount, 0);

      // 重新预览 → 确认收回 → 二次确认弹窗。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      expect(api.previewCount, 2);
      expect(previewCard, findsOneWidget);
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-confirm')));
      await tester.pumpAndSettle();

      final Finder dialog = find.byKey(const ValueKey('sharing-reclaim-dialog-confirm'));
      expect(dialog, findsOneWidget);
      expect(find.text('确认收回过往分享？'), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining('此操作不可撤销')), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining('其他家人的设备')), findsOneWidget);

      // 弹窗里取消：不执行。
      await tester.tap(find.byKey(const ValueKey('sharing-reclaim-dialog-cancel')));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(api.reclaimCount, 0);

      // 再次确认 → 弹窗 → 挂起网络模拟慢请求 → 执行中禁用并显示「正在收回…」。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-confirm')));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      api.reclaimGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('sharing-reclaim-dialog-ok')));
      await tester.pumpAndSettle();

      expect(dialog, findsNothing);
      expect(api.reclaimCount, 1);
      final Finder confirmButton = find.byKey(const ValueKey('sharing-reclaim-confirm'));
      expect(tester.widget<FilledButton>(confirmButton).onPressed, isNull, reason: '执行中确认按钮禁用');
      expect(find.descendant(of: confirmButton, matching: find.text('正在收回…')), findsOneWidget);
      // 预览里的「取消」在收回中也禁用。
      expect(tester.widget<TextButton>(find.byKey(const ValueKey('sharing-reclaim-cancel'))).onPressed, isNull);

      // 连点不会重复发请求。
      await tester.tap(confirmButton, warnIfMissed: false);
      await tester.pump();
      await tester.tap(confirmButton, warnIfMissed: false);
      await tester.pump();
      expect(api.reclaimCount, 1);

      // 放行响应。
      api.reclaimGate!.complete();
      api.reclaimGate = null;
      await tester.pumpAndSettle();

      // 结果卡。
      final Finder resultCard = find.byKey(const ValueKey('sharing-reclaim-result'));
      expect(resultCard, findsOneWidget);
      Finder inResult(String text) => find.descendant(of: resultCard, matching: find.text(text));
      expect(inResult('已收回 3 条，跳过 1 条'), findsOneWidget);
      for (final String title in <String>['成都周末', '杭州出差', '阿坝自驾', '重复分享的旧足迹']) {
        expect(inResult(title), findsOneWidget);
      }
      expect(inResult('已收回'), findsNWidgets(3));
      expect(inResult('跳过'), findsOneWidget);
      expect(inResult('已仅自己可见'), findsOneWidget);
      expect(inResult('其他家人的设备刷新权限后不再可见；已为你刷新本地行程。'), findsOneWidget);
      expect(find.text('已收回 3 条，跳过 1 条'), findsWidgets); // SnackBar 也提示一次

      // 预览卡已清除；选择也被清除；本地行程已刷新。
      expect(previewCard, findsNothing);
      expect(find.byKey(const ValueKey('sharing-reclaim-error')), findsNothing);
      expect(tester.widget<FilterChip>(find.byKey(const ValueKey('sharing-reclaim-year-2025'))).selected, isFalse);
      expect(tester.widget<FilterChip>(find.byKey(const ValueKey('sharing-reclaim-year-2024'))).selected, isFalse);
      expect((state as _RecordingSharingAppState).syncCount, 1);

      // 请求体符合契约：confirm=true，operation_id 为 UUID v4。
      expect(api.reclaimBodies, hasLength(1));
      final Map<String, dynamic> body = api.reclaimBodies.single;
      expect(body['resource'], 'trips');
      expect(body['years'], <int>[2024, 2025]);
      expect(body['confirm'], isTrue);
      expect(
        RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
            .hasMatch('${body['operation_id']}'),
        isTrue,
        reason: 'operation_id 应为 UUID v4：${body['operation_id']}',
      );
      await _drainSnackBars(tester);

      // 成功后再次选择年份预览：服务端已无可收回项 → 显示空态并禁用确认。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2025')));
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      expect(api.previewCount, 3);
      expect(api.previewBodies.last, <String, dynamic>{
        'resource': 'trips',
        'years': <int>[2025],
      });
      expect(previewCard, findsOneWidget);
      expect(find.descendant(of: previewCard, matching: find.text('将收回 0 条足迹')), findsOneWidget);
      expect(find.descendant(of: previewCard, matching: find.text('可能减少的点亮城市：无')), findsOneWidget);
      expect(find.descendant(of: previewCard, matching: find.text('所选年份没有可收回的共享足迹')), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('sharing-reclaim-confirm'))).onPressed, isNull);
      expect(api.reclaimCount, 1);
    });

    testWidgets('收回失败：显示错误与「重试」，重试复用同一 operation_id 并成功', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makePageService(MockClient(api.handle));
      final AppState state = _buildState(trips: _reclaimTrips());

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();

      await _scrollTo(tester, find.byKey(const ValueKey('sharing-manage-history')));
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2025')));
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      final Finder previewCard = find.byKey(const ValueKey('sharing-reclaim-preview-card'));
      expect(previewCard, findsOneWidget);
      expect(find.descendant(of: previewCard, matching: find.text('将收回 2 条足迹')), findsOneWidget);

      // 第一次执行：网络中断。
      api.reclaimFailOnce = true;
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-confirm')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sharing-reclaim-dialog-ok')));
      await tester.pumpAndSettle();

      expect(api.reclaimCount, 1);
      expect(find.byKey(const ValueKey('sharing-reclaim-result')), findsNothing);
      expect(previewCard, findsOneWidget, reason: '失败后预览仍保留，方便重试');
      final Finder errorBox = find.byKey(const ValueKey('sharing-reclaim-error'));
      expect(errorBox, findsOneWidget);
      expect(find.descendant(of: errorBox, matching: find.textContaining('收回失败：')), findsOneWidget);
      expect(find.descendant(of: find.byType(SnackBar), matching: find.textContaining('收回失败：')), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-reclaim-retry')), findsOneWidget);
      expect((state as _RecordingSharingAppState).syncCount, 0, reason: '失败不应刷新本地行程');
      // 重试按钮可用，确认按钮恢复可点。
      expect(tester.widget<TextButton>(find.byKey(const ValueKey('sharing-reclaim-retry'))).onPressed, isNotNull);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('sharing-reclaim-confirm'))).onPressed, isNotNull);

      // 点「重试」：复用同一 operation_id。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-retry')));
      await tester.pumpAndSettle();

      expect(api.reclaimCount, 2);
      expect(api.reclaimBodies, hasLength(2));
      expect(api.reclaimBodies[0]['operation_id'], isNotNull);
      expect(api.reclaimBodies[0]['operation_id'], api.reclaimBodies[1]['operation_id']);
      expect(api.reclaimBodies[1], <String, dynamic>{
        'resource': 'trips',
        'years': <int>[2025],
        'confirm': true,
        'operation_id': api.reclaimBodies[0]['operation_id'],
      });
      final Finder resultCard = find.byKey(const ValueKey('sharing-reclaim-result'));
      expect(resultCard, findsOneWidget);
      expect(find.descendant(of: resultCard, matching: find.text('已收回 2 条，跳过 1 条')), findsOneWidget);
      expect(find.descendant(of: resultCard, matching: find.text('成都周末')), findsOneWidget);
      expect(find.descendant(of: resultCard, matching: find.text('杭州出差')), findsOneWidget);
      expect(find.descendant(of: resultCard, matching: find.text('重复分享的旧足迹')), findsOneWidget);
      expect(previewCard, findsNothing);
      expect(find.byKey(const ValueKey('sharing-reclaim-error')), findsNothing);
      expect(state.syncCount, 1);

      await _drainSnackBars(tester);
    });

    testWidgets('窄屏 320×640：加载、滚动、预览、收回、结果全程无溢出', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final _MockSharingApi api = _MockSharingApi();
      final SharingService service = await makePageService(MockClient(api.handle));
      final AppState state = _buildState(
        trips: _reclaimTrips(),
        members: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'm1', 'name': '欧阳娜娜娜娜娜'},
          <String, dynamic>{'id': 'm2', 'name': '司马相如相如相如'},
          <String, dynamic>{'id': 'm3', 'name': '上官婉儿婉儿婉儿'},
        ],
      );

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('当前可见范围：家庭（3 位成员）'), findsOneWidget);

      // 逐卡滚到底部，途中每个模块卡都要能布局。
      final Finder history = find.byKey(const ValueKey('sharing-manage-history'));
      await _scrollTo(tester, history);
      expect(history, findsOneWidget);
      expect(tester.takeException(), isNull, reason: '列表滚动过程中不应有 RenderFlex overflow');

      // 预览、弹窗、执行、结果在窄屏同样不溢出。
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2025')));
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-year-2024')));
      await tester.ensureVisible(find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-preview')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sharing-reclaim-preview-card')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '预览卡在窄屏不应溢出');

      await _tapAt(tester, find.byKey(const ValueKey('sharing-reclaim-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sharing-reclaim-dialog-confirm')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '确认弹窗在窄屏不应溢出');

      await tester.tap(find.byKey(const ValueKey('sharing-reclaim-dialog-ok')));
      await tester.pumpAndSettle();
      expect(api.reclaimCount, 1);
      final Finder resultCard = find.byKey(const ValueKey('sharing-reclaim-result'));
      expect(resultCard, findsOneWidget);
      expect(find.descendant(of: resultCard, matching: find.text('已收回 3 条，跳过 1 条')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '结果卡在窄屏不应溢出');
      expect((state as _RecordingSharingAppState).syncCount, 1);

      // 滚回顶部看两个提示条与模块卡也不溢出。
      await tester.drag(find.byKey(const ValueKey('sharing-list')), const Offset(0, 4000));
      await tester.pump();
      await tester.drag(find.byKey(const ValueKey('sharing-list')), const Offset(0, 4000));
      await tester.pumpAndSettle();
      await _scrollTo(tester, find.byKey(const ValueKey('sharing-card-trips')));
      expect(tester.takeException(), isNull, reason: '回到顶部后不应溢出');

      await _drainSnackBars(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无缓存且断网：显示错误态与「重试」，恢复后重试即可加载', (WidgetTester tester) async {
      final _MockSharingApi api = _MockSharingApi();
      bool offline = true;
      final http.Client client = MockClient((http.Request req) async {
        if (offline) throw http.ClientException('network down');
        return api.handle(req);
      });
      final SharingService service = await makePageService(client);
      final AppState state = _buildState();

      await tester.pumpWidget(MaterialApp(home: FamilySharingPage(state: state, service: service)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('sharing-loading')), findsNothing);
      expect(find.text('暂时无法加载共享设置'), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('sharing-list')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsNothing, reason: '没有缓存就不显示「上次同步的设置」');

      // 恢复联网 → 点重试。
      offline = false;
      await tester.tap(find.byKey(const ValueKey('sharing-retry')));
      await tester.pumpAndSettle();

      expect(find.text('暂时无法加载共享设置'), findsNothing);
      expect(find.byKey(const ValueKey('sharing-card-trips')), findsOneWidget);
      expect(_switchValue(tester, 'sharing-trips-share'), isTrue);
      expect(find.byKey(const ValueKey('sharing-offline-banner')), findsNothing);
      expect(find.byKey(const ValueKey('sharing-pending-banner')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
