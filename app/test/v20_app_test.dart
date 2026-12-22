// v2.0 App 端测试：资产维护与票据、家庭共同回忆 feed、家庭公共周报，以及入口接线。
//
// 运行：flutter test --no-pub test/v20_app_test.dart
//
// 全部请求走 `package:http/testing.dart` 的 MockClient（经 V20Service 注入），
// 不触碰真实网络；页面视口统一 360×800（窄屏），以捕获溢出。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter/material.dart';
import 'package:lifeos_app/pages/asset_maintenance_page.dart';
import 'package:lifeos_app/pages/assets_depreciation_page.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/pages/family_memories_page.dart';
import 'package:lifeos_app/pages/family_weekly_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/v20_service.dart';

const String _kBaseUrl = 'http://127.0.0.1:23031';
const String _kApiKey = 'v20-test-key';
const Size _kPhone = Size(360, 800);

/// 上海时间 2026-12-20（周日）09:00。
DateTime _shanghaiMorning() => DateTime.utc(2026, 12, 20, 1, 0);

// ---------------------------------------------------------------------------
// 基础工具：假状态、记录型 MockClient、视口与交互助手
// ---------------------------------------------------------------------------

/// 仅提供页面读取的字段；所有同步/写回方法都是空实现，避免任何真实 IO。
class _FakeState extends AppState {
  _FakeState({List<Map<String, dynamic>>? assets}) {
    serverUrl = _kBaseUrl;
    apiKey = _kApiKey;
    currentMember = <String, dynamic>{'id': 'm1', 'name': '小明', 'role': 'owner'};
    familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm1', 'name': '小明', 'role': 'owner'},
      <String, dynamic>{'id': 'm2', 'name': '小红', 'role': 'member'},
    ];
    if (assets != null) {
      this.assets = assets;
    }
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {}

  @override
  Future<void> deleteItem(String resource, String id) async {}
}

class _RecordedRequest {
  _RecordedRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Map<String, dynamic> body;

  String get path => uri.path;
  Map<String, String> get query => uri.queryParameters;

  String? header(String name) {
    final lower = name.toLowerCase();
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == lower) return e.value;
    }
    return null;
  }

  @override
  String toString() => '$method ${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
}

typedef _Handler = FutureOr<http.Response> Function(_RecordedRequest req);

class _FakeApi {
  _FakeApi(this.handler);

  _Handler handler;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];

  List<_RecordedRequest> where(String method, String path) => requests
      .where((r) => r.method == method && r.path == path)
      .toList(growable: false);

  V20Service service() {
    final client = MockClient((request) async {
      Map<String, dynamic> decoded = <String, dynamic>{};
      final raw = request.body.trim();
      if (raw.isNotEmpty) {
        final dynamic d = jsonDecode(raw);
        if (d is Map) decoded = Map<String, dynamic>.from(d);
      }
      final rec = _RecordedRequest(
        method: request.method,
        uri: request.url,
        headers: Map<String, String>.from(request.headers),
        body: decoded,
      );
      requests.add(rec);
      return await handler(rec);
    });
    return V20Service(baseUrl: _kBaseUrl, apiKey: _kApiKey, httpClient: client);
  }
}

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
);

Map<String, dynamic> _err(String code, String message) => <String, dynamic>{
  'error': code,
  'message': message,
};

void _useView(WidgetTester tester, [Size size = _kPhone]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<void> _pumpPage(
  WidgetTester tester,
  Widget home, {
  Size size = _kPhone,
}) async {
  _useView(tester, size);
  await tester.pumpWidget(MaterialApp(home: home));
  await tester.pumpAndSettle();
}

Finder _card(String key) => find.byKey(ValueKey<String>(key));

/// 断言某张卡片（以 key 定位）内存在文本 [text]。
void _expectInCard(String key, String text, {int count = 1}) {
  expect(
    find.descendant(of: _card(key), matching: find.text(text)),
    findsNWidgets(count),
    reason: '卡片 $key 内应出现「$text」',
  );
}

/// 把目标滚入视口（列表懒构建，目标可能尚未挂载）。
Future<void> _scrollTo(
  WidgetTester tester,
  Finder finder, {
  double delta = 220,
}) async {
  await tester.scrollUntilVisible(
    finder,
    delta,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

/// 先滚入视口再点击，然后等待动画与异步请求落定。
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String key, String text) async {
  final finder = _card(key);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.enterText(finder, text);
  await tester.pump();
}

String _fieldText(WidgetTester tester, String key) {
  final field = tester.widget<TextField>(_card(key));
  return field.controller?.text ?? '';
}

String _textOf(WidgetTester tester, String key) {
  final finder = _card(key);
  final widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? '';
  // 有的 key 挂在徽标 Container 上，取其中第一个 Text 的文案。
  final texts = tester
      .widgetList<Text>(
        find.descendant(of: finder, matching: find.byType(Text)),
      )
      .toList(growable: false);
  expect(texts, isNotEmpty, reason: '$key 下应至少有一个 Text');
  return texts.first.data ?? '';
}

/// 把当前页面的主列表滚回顶部（ListView 懒构建，头部卡片可能已被回收）。
Future<void> _scrollToTop(WidgetTester tester) async {
  final state = tester.state<ScrollableState>(find.byType(Scrollable).first);
  if (state.position.hasPixels && state.position.pixels > 0) {
    state.position.jumpTo(0);
  }
  await tester.pumpAndSettle();
}

/// 标准下拉刷新手势：先回到顶部，再下拉触发 RefreshIndicator 并等待请求完成。
Future<void> _pullToRefresh(WidgetTester tester, String listKey) async {
  await _scrollToTop(tester);
  await tester.fling(_card(listKey), const Offset(0, 400), 1000);
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

// ---------------------------------------------------------------------------
// 资产维护 / 票据 fixtures
// ---------------------------------------------------------------------------

Map<String, dynamic> _plan(Map<String, dynamic> overrides) => <String, dynamic>{
  'id': 'p1',
  'asset_id': 'a1',
  'title': '更换滤芯',
  'schedule_type': 'fixed_interval',
  'interval_days': 30,
  'next_due_date': '2026-12-18',
  'last_done_at': '2026-11-18',
  'default_assignee_id': 'm2',
  'notes': '滤芯型号 A1',
  'owner_id': 'm1',
  ...overrides,
};

List<Map<String, dynamic>> _plansFixture() => <Map<String, dynamic>>[
  _plan(<String, dynamic>{}),
  // 今天到期（2026-12-20）
  _plan(<String, dynamic>{
    'id': 'p2',
    'title': '年度保养',
    'schedule_type': 'after_completion',
    'interval_days': 90,
    'next_due_date': '2026-12-20',
    'last_done_at': null,
    'default_assignee_id': null,
    'notes': null,
  }),
  // 还剩 26 天（2026-12-20 → 2027-01-15）
  _plan(<String, dynamic>{
    'id': 'p3',
    'title': '清洁外观',
    'schedule_type': 'after_completion',
    'interval_days': 7,
    'next_due_date': '2027-01-15',
    'last_done_at': null,
    'default_assignee_id': 'm1',
    'notes': null,
  }),
];

List<Map<String, dynamic>> _logsFixture() => <Map<String, dynamic>>[
  <String, dynamic>{
    'id': 'l1',
    'plan_id': 'p1',
    'asset_id': 'a1',
    'done_at': '2026-11-18',
    'done_by': 'm2',
    'cost_cents': 12850,
    'note': '换了原厂滤芯',
    'created_at': '2026-11-18T10:00:00+08:00',
  },
  // plan_id 已不在计划列表、done_by 已不在成员列表：走兜底标题与「成员 <id>」。
  <String, dynamic>{
    'id': 'l2',
    'plan_id': 'p_gone',
    'asset_id': 'a1',
    'done_at': '2026-10-01',
    'done_by': 'm9',
    'cost_cents': null,
    'note': '',
    'created_at': '2026-10-01T10:00:00+08:00',
  },
];

List<Map<String, dynamic>> _docsFixture() => <Map<String, dynamic>>[
  <String, dynamic>{
    'id': 'd1',
    'asset_id': 'a1',
    'title': '购机发票',
    'doc_type': 'invoice',
    'visibility': 'family',
    'file_url': '/uploads/invoice.pdf',
    'ocr_summary': '发票号码 12345678，金额 ¥2999.00',
    'uploaded_by': 'm1',
  },
  <String, dynamic>{
    'id': 'd2',
    'asset_id': 'a1',
    'title': '使用说明书',
    'doc_type': 'manual',
    'visibility': 'self',
    'file_url': '',
    'ocr_summary': null,
    'uploaded_by': 'm2',
  },
  <String, dynamic>{
    'id': 'd3',
    'asset_id': 'a1',
    'title': '延长保修卡',
    'doc_type': 'warranty',
    'visibility': 'family',
    'file_url': null,
    'ocr_summary': null,
    'uploaded_by': 'm1',
  },
  <String, dynamic>{
    'id': 'd4',
    'asset_id': 'a1',
    'title': '更换滤芯维修单',
    'doc_type': 'repair',
    'visibility': 'self',
    'file_url': 'https://cdn.example.com/repair.jpg',
    'ocr_summary': null,
    'uploaded_by': 'm2',
  },
];

Map<String, dynamic> _maintenanceBody({
  required List<Map<String, dynamic>> plans,
  required List<Map<String, dynamic>> logs,
}) {
  String? nextDue;
  for (final p in plans) {
    final d = p['next_due_date']?.toString() ?? '';
    if (d.isNotEmpty && (nextDue == null || d.compareTo(nextDue) < 0)) {
      nextDue = d;
    }
  }
  return <String, dynamic>{
    'asset': <String, dynamic>{'id': 'a1', 'name': '空气净化器'},
    'plan': plans.isEmpty ? null : plans.first,
    'plans': plans,
    'logs': logs,
    'next_due_date': nextDue,
  };
}

/// 有状态的假服务端：维护计划 / 日志 / 文档在内存里随请求增删改。
class _AssetFake {
  _AssetFake({
    List<Map<String, dynamic>>? plans,
    List<Map<String, dynamic>>? logs,
    List<Map<String, dynamic>>? docs,
  }) : plans = plans ?? _plansFixture(),
       logs = logs ?? _logsFixture(),
       docs = docs ?? _docsFixture();

  List<Map<String, dynamic>> plans;
  List<Map<String, dynamic>> logs;
  List<Map<String, dynamic>> docs;
  int _docSeq = 100;

  Future<http.Response> handle(_RecordedRequest req) async {
    final method = req.method;
    final path = req.path;
    final segs = req.uri.pathSegments;

    if (method == 'GET' && path == '/api/assets/a1/maintenance') {
      return _json(_maintenanceBody(plans: plans, logs: logs));
    }
    if (method == 'GET' && path == '/api/assets/a1/documents') {
      return _json(<String, dynamic>{'documents': docs});
    }
    if (method == 'POST' && path == '/api/assets/a1/maintenance-plans') {
      final created = _plan(<String, dynamic>{
        ...req.body,
        'id': 'p_new',
        'asset_id': 'a1',
        'owner_id': 'm1',
      });
      plans = <Map<String, dynamic>>[...plans, created];
      return _json(<String, dynamic>{'plan': created}, status: 201);
    }
    if ((method == 'PUT' || method == 'PATCH') &&
        path.startsWith('/api/assets/maintenance-plans/') &&
        segs.length == 4) {
      final id = segs[3];
      final idx = plans.indexWhere((p) => p['id'] == id);
      if (idx < 0) {
        return _json(_err('not_found', '维护计划不存在'), status: 404);
      }
      final updated = <String, dynamic>{...plans[idx], ...req.body};
      plans = <Map<String, dynamic>>[...plans]..[idx] = updated;
      return _json(<String, dynamic>{'plan': updated});
    }
    if (method == 'DELETE' &&
        path.startsWith('/api/assets/maintenance-plans/') &&
        segs.length == 4) {
      final id = segs[3];
      plans = plans.where((p) => p['id'] != id).toList();
      return _json(<String, dynamic>{'deleted': true, 'id': id});
    }
    if (method == 'POST' &&
        path.startsWith('/api/assets/maintenance-plans/') &&
        path.endsWith('/complete') &&
        segs.length == 5) {
      final id = segs[3];
      final idx = plans.indexWhere((p) => p['id'] == id);
      if (idx < 0) {
        return _json(_err('not_found', '维护计划不存在'), status: 404);
      }
      final plan = plans[idx];
      final doneAt = req.body['done_at']?.toString() ?? '2026-12-20';
      final days = (plan['interval_days'] as num?)?.toInt() ?? 30;
      final nextDue = shiftYmdDays(doneAt, days);
      final updated = <String, dynamic>{
        ...plan,
        'next_due_date': nextDue,
        'last_done_at': doneAt,
      };
      plans = <Map<String, dynamic>>[...plans]..[idx] = updated;
      final log = <String, dynamic>{
        'id': 'l_new',
        'plan_id': id,
        'asset_id': 'a1',
        'done_at': doneAt,
        'done_by': 'm1',
        'cost_cents': req.body['cost_cents'],
        'note': req.body['note'],
        'created_at': '${doneAt}T12:00:00+08:00',
      };
      logs = <Map<String, dynamic>>[log, ...logs];
      return _json(<String, dynamic>{'log': log, 'plan': updated});
    }
    if (method == 'POST' && path == '/api/assets/a1/documents') {
      final created = <String, dynamic>{
        'id': 'd${_docSeq++}',
        'asset_id': 'a1',
        'uploaded_by': 'm1',
        ...req.body,
      };
      docs = <Map<String, dynamic>>[...docs, created];
      return _json(<String, dynamic>{'document': created}, status: 201);
    }
    if (method == 'DELETE' &&
        path.startsWith('/api/assets/documents/') &&
        segs.length == 4) {
      final id = segs[3];
      docs = docs.where((d) => d['id'] != id).toList();
      return _json(<String, dynamic>{'deleted': true, 'id': id});
    }
    return _json(_err('not_found', 'unexpected $method $path'), status: 404);
  }
}

Future<_FakeApi> _pumpAsset(
  WidgetTester tester,
  _AssetFake server,
) async {
  final api = _FakeApi(server.handle);
  await _pumpPage(
    tester,
    AssetMaintenancePage(
      state: _FakeState(),
      assetId: 'a1',
      assetName: '空气净化器',
      service: api.service(),
      now: _shanghaiMorning,
    ),
  );
  return api;
}

// ---------------------------------------------------------------------------
// 家庭回忆 / 家庭周报 fixtures
// ---------------------------------------------------------------------------

Map<String, dynamic> _memoriesFeed({bool empty = false}) {
  if (empty) {
    return <String, dynamic>{
      'generated_at': '2026-12-20T09:00:00+08:00',
      'tz': 'Asia/Shanghai',
      'date': '2026-12-20',
      'on_this_day': <dynamic>[],
      'year_map': <dynamic>[],
      'same_city_then_now': <dynamic>[],
    };
  }
  return <String, dynamic>{
    'generated_at': '2026-12-20T09:00:00+08:00',
    'tz': 'Asia/Shanghai',
    'date': '2026-12-20',
    'on_this_day': <dynamic>[
      <String, dynamic>{
        'year': 2024,
        'date': '2024-12-20',
        'kind': 'trip',
        'trip_id': 't1',
        'title': '哈尔滨冰雪之旅',
        'place': '哈尔滨',
        'photo_urls': <dynamic>[],
        'content': '第一次看冰雕',
      },
      <String, dynamic>{
        'year': 2023,
        'date': '2023-12-20',
        'kind': 'memory',
        'memory_id': 'm1',
        'title': '冬至包饺子',
        'place': '家',
        'photo_urls': <dynamic>[],
        'content': '奶奶教包饺子',
      },
    ],
    'year_map': <dynamic>[
      <String, dynamic>{
        'year': 2025,
        'cities': <dynamic>[
          <String, dynamic>{
            'city': '青岛',
            'count': 2,
            'first_visited': '2025-05-01',
            'last_visited': '2025-10-03',
          },
          <String, dynamic>{
            'city': '厦门',
            'count': 1,
            'first_visited': '2025-08-12',
            'last_visited': '2025-08-12',
          },
        ],
        'trips_count': 4,
        'memories_count': 3,
        'photos_count': 12,
      },
      <String, dynamic>{
        'year': 2024,
        'cities': <dynamic>[
          <String, dynamic>{
            'city': '哈尔滨',
            'count': 1,
            'first_visited': '2024-12-20',
            'last_visited': '2024-12-20',
          },
        ],
        'trips_count': 1,
        'memories_count': 0,
        'photos_count': 2,
      },
    ],
    'same_city_then_now': <dynamic>[
      <String, dynamic>{
        'city': '青岛',
        'visits': <dynamic>[
          <String, dynamic>{
            'year': 2019,
            'date': '2019-07-10',
            'trip_id': 't_old',
            'title': '毕业旅行',
          },
          <String, dynamic>{
            'year': 2025,
            'date': '2025-05-01',
            'trip_id': 't_new',
            'title': '全家重游',
          },
        ],
      },
      <String, dynamic>{
        'city': '厦门',
        'visits': <dynamic>[
          <String, dynamic>{
            'year': 2025,
            'date': '2025-08-12',
            'trip_id': 't_x',
            'title': '鼓浪屿一日',
          },
        ],
      },
    ],
  };
}

Map<String, dynamic> _weekJson(
  String weekStart, {
  required Map<String, dynamic> shared,
  required Map<String, dynamic> handoffs,
  required Map<String, dynamic> footprint,
  List<String> highlights = const <String>[],
}) {
  final start = DateTime.parse('${weekStart}T00:00:00Z');
  final end = start.add(const Duration(days: 6));
  String two(int n) => n.toString().padLeft(2, '0');
  return <String, dynamic>{
    'week_start': weekStart,
    'week_end': '${end.year}-${two(end.month)}-${two(end.day)}',
    'generated_at': '${weekStart}T09:00:00+08:00',
    'shared_expenses': shared,
    'handoffs': handoffs,
    'footprint': footprint,
    'highlights': highlights,
  };
}

/// 2026-12-14（本周一）当周：全量数据。
Map<String, dynamic> _weekFull(String weekStart) => _weekJson(
  weekStart,
  shared: <String, dynamic>{
    'total': 420.5,
    'count': 2,
    'by_category': <dynamic>[
      <String, dynamic>{'category': '日用', 'amount': 300.0, 'count': 1},
      <String, dynamic>{'category': '餐饮', 'amount': 120.5, 'count': 1},
    ],
    'splits': <dynamic>[
      <String, dynamic>{'name': '小明', 'amount': 210.25},
      <String, dynamic>{'name': '小红', 'amount': 210.25},
    ],
  },
  handoffs: <String, dynamic>{
    'total': 4,
    'completed': 2,
    'completion_rate': 0.5,
    'by_status': <String, dynamic>{
      'offered': 1,
      'accepted': 1,
      'declined': 0,
      'withdrawn': 0,
      'completed': 2,
    },
  },
  footprint: <String, dynamic>{
    'new_trips': 3,
    'new_memories': 2,
    'new_photos': 1,
    'cities': <dynamic>['青岛', '厦门', '南京'],
  },
  highlights: <String>['本周全家新增 3 段行程', '家务交接完成率 50%'],
);

/// 2026-12-07（上周一）当周：少量数据，用于验证切换周。
Map<String, dynamic> _weekPrev(String weekStart) => _weekJson(
  weekStart,
  shared: <String, dynamic>{
    'total': 88.0,
    'count': 1,
    'by_category': <dynamic>[
      <String, dynamic>{'category': '交通', 'amount': 88.0, 'count': 1},
    ],
    'splits': <dynamic>[
      <String, dynamic>{'name': '小刚', 'amount': 88.0},
    ],
  },
  handoffs: <String, dynamic>{
    'total': 1,
    'completed': 1,
    'completion_rate': 1.0,
    'by_status': <String, dynamic>{
      'offered': 0,
      'accepted': 0,
      'declined': 0,
      'withdrawn': 0,
      'completed': 1,
    },
  },
  footprint: <String, dynamic>{
    'new_trips': 1,
    'new_memories': 0,
    'new_photos': 0,
    'cities': <dynamic>['苏州'],
  },
  highlights: <String>['上周全家去了苏州'],
);

/// 其余周：整周空白。
Map<String, dynamic> _weekEmpty(String weekStart) => _weekJson(
  weekStart,
  shared: <String, dynamic>{
    'total': 0,
    'count': 0,
    'by_category': <dynamic>[],
    'splits': <dynamic>[],
  },
  handoffs: <String, dynamic>{
    'total': 0,
    'completed': 0,
    'completion_rate': 0,
    'by_status': <String, dynamic>{},
  },
  footprint: <String, dynamic>{
    'new_trips': 0,
    'new_memories': 0,
    'new_photos': 0,
    'cities': <dynamic>[],
  },
);

Map<String, dynamic> _weekFixture(String weekStart) {
  switch (weekStart) {
    case '2026-12-14':
      return _weekFull(weekStart);
    case '2026-12-07':
      return _weekPrev(weekStart);
    default:
      return _weekEmpty(weekStart);
  }
}

http.Response _weeklyHandler(_RecordedRequest req) {
  if (req.method == 'GET' && req.path == '/api/reports/family/weekly') {
    return _json(_weekFixture(req.query['week_start'] ?? ''));
  }
  return _json(_err('not_found', 'unexpected ${req.method} ${req.path}'), status: 404);
}

// ---------------------------------------------------------------------------
// 资产维护页：加载 / 空 / 错误
// ---------------------------------------------------------------------------

void main() {
  group('资产维护与票据 AssetMaintenancePage', () {
    testWidgets('加载骨架 → 计划/日志/文档全量渲染（逾期/今天/剩余高亮、四类文档、链接与复制）', (tester) async {
      final completer = Completer<void>();
      final server = _AssetFake();
      final api = _FakeApi((req) async {
        await completer.future;
        return server.handle(req);
      });

      _useView(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: AssetMaintenancePage(
            state: _FakeState(),
            assetId: 'a1',
            assetName: '空气净化器',
            service: api.service(),
            now: _shanghaiMorning,
          ),
        ),
      );
      await tester.pump();

      // 1) 加载态：静态骨架（AppAsyncView 的 Semantics 标签为「加载中」），尚无数据。
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel('加载中'), findsWidgets);
      expect(find.byKey(const ValueKey('asset-maintenance-list')), findsNothing);
      expect(find.text('维护与票据'), findsOneWidget);

      // 请求：GET 维护 + GET 文档，带 X-API-Key，不带多余查询参数。
      expect(
        api.requests.map((r) => '${r.method} ${r.path}').toSet(),
        <String>{'GET /api/assets/a1/maintenance', 'GET /api/assets/a1/documents'},
      );
      for (final r in api.requests) {
        expect(r.header('X-API-Key'), _kApiKey);
      }

      completer.complete();
      await tester.pumpAndSettle();
      semantics.dispose();

      // 2) 头部概要
      _expectInCard('asset-maintenance-header', '空气净化器');
      _expectInCard('asset-maintenance-header', '3 项维护计划 · 4 份票据文档');
      _expectInCard('asset-maintenance-header', '最近到期：2026-12-18');

      // 3) 计划 p1：固定周期 / 逾期 2 天
      await _scrollTo(tester, _card('maintenance-plan-p1'));
      _expectInCard('maintenance-plan-p1', '更换滤芯');
      _expectInCard('maintenance-plan-p1', '已逾期 2 天');
      _expectInCard('maintenance-plan-p1', '固定周期');
      _expectInCard('maintenance-plan-p1', '每 30 天');
      _expectInCard('maintenance-plan-p1', '上次完成 2026-11-18');
      _expectInCard('maintenance-plan-p1', '下次到期：2026-12-18');
      _expectInCard('maintenance-plan-p1', '默认负责人：小红');
      _expectInCard('maintenance-plan-p1', '备注：滤芯型号 A1');
      expect(_card('maintenance-complete-p1'), findsOneWidget);
      expect(_card('maintenance-edit-p1'), findsOneWidget);
      expect(_card('maintenance-delete-p1'), findsOneWidget);

      // 计划 p2：完成后推算 / 今天到期 / 未指定负责人
      await _scrollTo(tester, _card('maintenance-plan-p2'));
      _expectInCard('maintenance-plan-p2', '年度保养');
      _expectInCard('maintenance-plan-p2', '今天到期');
      _expectInCard('maintenance-plan-p2', '完成后推算');
      _expectInCard('maintenance-plan-p2', '每 90 天');
      _expectInCard('maintenance-plan-p2', '下次到期：2026-12-20');
      _expectInCard('maintenance-plan-p2', '默认负责人：未指定');

      // 计划 p3：还剩 26 天
      await _scrollTo(tester, _card('maintenance-plan-p3'));
      _expectInCard('maintenance-plan-p3', '清洁外观');
      _expectInCard('maintenance-plan-p3', '还剩 26 天');
      _expectInCard('maintenance-plan-p3', '每 7 天');
      _expectInCard('maintenance-plan-p3', '下次到期：2027-01-15');
      _expectInCard('maintenance-plan-p3', '默认负责人：小明');
      expect(
        find.descendant(of: _card('maintenance-plan-p3'), matching: find.textContaining('上次完成')),
        findsNothing,
      );

      // 4) 维护历史日志
      await _scrollTo(tester, find.text('维护 / 维修历史'));
      expect(find.text('维护 / 维修历史'), findsOneWidget);
      await _scrollTo(tester, _card('maintenance-log-l1'));
      _expectInCard('maintenance-log-l1', '更换滤芯'); // 计划标题兜底
      _expectInCard('maintenance-log-l1', '2026-11-18 · ¥128.50 · 小红');
      _expectInCard('maintenance-log-l1', '换了原厂滤芯');

      await _scrollTo(tester, _card('maintenance-log-l2'));
      _expectInCard('maintenance-log-l2', '维护记录'); // 未知 plan_id 的兜底
      _expectInCard('maintenance-log-l2', '2026-10-01 · 成员 m9');

      // 5) 票据 / 说明书文档
      await _scrollTo(tester, _card('asset-doc-d1'));
      expect(find.text('票据与说明书'), findsOneWidget);
      _expectInCard('asset-doc-d1', '购机发票');
      _expectInCard('asset-doc-d1', '发票');
      _expectInCard('asset-doc-d1', '全家可见');
      _expectInCard('asset-doc-d1', '发票号码 12345678，金额 ¥2999.00');
      _expectInCard('asset-doc-d1', '/uploads/invoice.pdf');

      await _scrollTo(tester, _card('asset-doc-d2'));
      _expectInCard('asset-doc-d2', '使用说明书');
      _expectInCard('asset-doc-d2', '说明书');
      _expectInCard('asset-doc-d2', '仅自己可见');
      expect(
        find.descendant(of: _card('asset-doc-d2'), matching: _card('doc-copy-d2')),
        findsNothing,
      );

      await _scrollTo(tester, _card('asset-doc-d3'));
      _expectInCard('asset-doc-d3', '延长保修卡');
      _expectInCard('asset-doc-d3', '保修卡');
      _expectInCard('asset-doc-d3', '全家可见');

      await _scrollTo(tester, _card('asset-doc-d4'));
      _expectInCard('asset-doc-d4', '更换滤芯维修单');
      _expectInCard('asset-doc-d4', '维修单');
      _expectInCard('asset-doc-d4', '仅自己可见');
      _expectInCard('asset-doc-d4', 'https://cdn.example.com/repair.jpg');

      // 6) 复制链接：相对路径拼上 baseUrl 后写入剪贴板并提示
      final List<MethodCall> clipCalls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipCalls.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await _scrollTo(tester, _card('doc-copy-d1'));
      await _tap(tester, _card('doc-copy-d1'));
      expect(clipCalls, hasLength(1));
      expect(
        (clipCalls.single.arguments as Map)['text'],
        '$_kBaseUrl/uploads/invoice.pdf',
      );
      expect(find.text('链接已复制'), findsOneWidget);

      // 7) 下拉刷新失败但已有数据：保留旧数据并 toast，而不是整页报错
      api.handler = (req) {
        if (req.method == 'GET' && req.path == '/api/assets/a1/maintenance') {
          return _json(_err('internal', '服务器开小差了'), status: 500);
        }
        return server.handle(req);
      };
      await _pullToRefresh(tester, 'asset-maintenance-list');
      expect(find.text('刷新失败：服务器开小差了'), findsOneWidget);
      expect(_card('asset-maintenance-header'), findsOneWidget);
      expect(find.text('加载失败'), findsNothing);

      // 提示条自然消失，避免残留计时器
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('空态：没有任何计划 / 日志 / 文档时的引导与计数', (tester) async {
      final server = _AssetFake(
        plans: <Map<String, dynamic>>[],
        logs: <Map<String, dynamic>>[],
        docs: <Map<String, dynamic>>[],
      );
      final api = await _pumpAsset(tester, server);

      expect(api.requests, hasLength(2));
      _expectInCard('asset-maintenance-header', '0 项维护计划 · 0 份票据文档');
      expect(
        find.descendant(
          of: _card('asset-maintenance-header'),
          matching: find.textContaining('最近到期'),
        ),
        findsNothing,
      );

      expect(find.byKey(const ValueKey('maintenance-plans-empty')), findsOneWidget);
      expect(find.text('还没有维护计划'), findsOneWidget);
      expect(find.text('给「空气净化器」定个保养节奏，到期会提醒。'), findsOneWidget);
      expect(find.byKey(const ValueKey('maintenance-logs-empty')), findsOneWidget);
      expect(find.text('还没有维护记录'), findsOneWidget);
      expect(find.byKey(const ValueKey('asset-docs-empty')), findsOneWidget);
      expect(find.text('还没有票据或说明书'), findsOneWidget);
      expect(
        find.descendant(
          of: _card('maintenance-plans-empty'),
          matching: find.text('新增计划'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: _card('asset-docs-empty'),
          matching: find.text('新增文档'),
        ),
        findsOneWidget,
      );

      // 空态里的「新增计划」也能打开表单（取消后不产生写请求）
      await _tap(
        tester,
        find.descendant(
          of: _card('maintenance-plans-empty'),
          matching: find.text('新增计划'),
        ),
      );
      expect(find.text('新增维护计划'), findsOneWidget);
      await _tap(tester, find.text('取消').last);
      expect(find.text('新增维护计划'), findsNothing);
      expect(
        api.requests.where((r) => r.method != 'GET'),
        isEmpty,
      );
      expect(find.text('还没有维护计划'), findsOneWidget);
    });

    testWidgets('401 友好提示 → 点击重试恢复；403 删除票据提示无权限', (tester) async {
      final server = _AssetFake();
      var deny = true;
      final api = _FakeApi((req) {
        if (deny) return _json(_err('unauthorized', 'missing api key'), status: 401);
        return server.handle(req);
      });

      await _pumpPage(
        tester,
        AssetMaintenancePage(
          state: _FakeState(),
          assetId: 'a1',
          assetName: '空气净化器',
          service: api.service(),
          now: _shanghaiMorning,
        ),
      );

      // 初始两次 GET 都是 401
      expect(api.requests, hasLength(2));
      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('登录状态已失效，请检查 API Key 后重试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(_card('asset-maintenance-list'), findsNothing);

      // 401 后重试仍失败时保持错误态（按钮回到可点）
      await _tap(tester, find.text('重试'));
      expect(api.requests.length, greaterThan(2));
      expect(find.text('登录状态已失效，请检查 API Key 后重试'), findsOneWidget);

      // 恢复鉴权后重试成功
      deny = false;
      await _tap(tester, find.text('重试'));
      expect(_card('asset-maintenance-header'), findsOneWidget);
      _expectInCard('asset-maintenance-header', '空气净化器');
      expect(find.text('加载失败'), findsNothing);

      // 403：删除他人上传的「全家可见」文档 → 友好提示，数据保留
      api.handler = (req) {
        if (req.method == 'DELETE' && req.path == '/api/assets/documents/d2') {
          return _json(_err('forbidden', '仅上传者本人可删除该文档'), status: 403);
        }
        return server.handle(req);
      };
      await _scrollTo(tester, _card('doc-delete-d2'));
      await _tap(tester, _card('doc-delete-d2'));
      expect(find.text('删除票据文档'), findsOneWidget);
      await _tap(tester, _card('doc-delete-confirm'));

      expect(find.text('没有权限：仅上传者本人可删除该文档'), findsOneWidget);
      expect(_card('asset-doc-d2'), findsOneWidget);
      expect(api.where('DELETE', '/api/assets/documents/d2'), hasLength(1));

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('加载与删除进行中：按钮禁用、不重复提交（并发保护）', (tester) async {
      final server = _AssetFake();
      Completer<void>? deleteGate;
      final api = _FakeApi((req) async {
        if (req.method == 'DELETE' && req.path == '/api/assets/maintenance-plans/p1') {
          await deleteGate!.future;
        }
        return server.handle(req);
      });
      await _pumpPage(
        tester,
        AssetMaintenancePage(
          state: _FakeState(),
          assetId: 'a1',
          assetName: '空气净化器',
          service: api.service(),
          now: _shanghaiMorning,
        ),
      );

      deleteGate = Completer<void>();
      await _scrollTo(tester, _card('maintenance-delete-p1'));
      await _tap(tester, _card('maintenance-delete-p1'));
      await _tap(tester, _card('plan-delete-confirm'));
      // 请求挂起：页面处于 busy，按钮禁用
      expect(api.where('DELETE', '/api/assets/maintenance-plans/p1'), hasLength(1));
      await tester.tap(_card('maintenance-delete-p1'), warnIfMissed: false);
      await tester.pump();
      expect(api.where('DELETE', '/api/assets/maintenance-plans/p1'), hasLength(1));

      deleteGate.complete();
      await tester.pumpAndSettle();
      expect(find.text('已删除维护计划'), findsOneWidget);
      expect(_card('maintenance-plan-p1'), findsNothing);
      expect(api.where('GET', '/api/assets/a1/maintenance').length, 2);
      expect(api.where('GET', '/api/assets/a1/documents').length, 2);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
  });

  group('资产维护页：新增 / 编辑 / 完成 / 删除 / 文档', () {
    testWidgets('新增计划：校验标题与间隔 → 选择周期/负责人 → POST 请求体与刷新结果', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      // 表单里已经有成员，才会出现负责人下拉
      await _tap(tester, _card('maintenance-add-plan'));
      expect(find.text('新增维护计划'), findsOneWidget);

      // 标题必填
      await _tap(tester, _card('plan-form-submit'));
      expect(find.text('请填写计划标题'), findsOneWidget);

      // interval_days ≥ 1
      await _enter(tester, 'plan-form-title', '更换滤芯');
      await _enter(tester, 'plan-form-interval', '0');
      await _tap(tester, _card('plan-form-submit'));
      expect(find.text('间隔天数需为不小于 1 的整数'), findsOneWidget);
      expect(find.text('请填写计划标题'), findsNothing);

      // 固定周期必须给出「下次到期日」或「上次完成日」
      await _enter(tester, 'plan-form-interval', '30');
      await _tap(tester, _card('plan-form-submit'));
      expect(find.text('固定周期计划需填写「下次到期日」或「上次完成日」'), findsOneWidget);

      // 切换周期类型会更新说明文案；切回固定周期
      await _tap(tester, _card('plan-form-schedule-after_completion'));
      expect(find.textContaining('完成后推算：从完成当天/上次完成日起'), findsOneWidget);
      await _tap(tester, _card('plan-form-schedule-fixed_interval'));
      expect(find.textContaining('固定周期：按间隔天数循环'), findsOneWidget);

      // 到期日格式校验（未补零的 2027-2-1 会被规范化为 2027-02-01，这里先试非法值）
      await _enter(tester, 'plan-form-next-due', '2027/02/01');
      await _tap(tester, _card('plan-form-submit'));
      expect(find.text('下次到期日格式应为 YYYY-MM-DD（如 2027-01-15）'), findsOneWidget);

      await _enter(tester, 'plan-form-next-due', '2027-02-01');
      await _enter(tester, 'plan-form-notes', '滤芯型号 A1');

      // 默认负责人：下拉选择小红（m2）
      await _tap(tester, _card('plan-form-assignee'));
      await _tap(tester, find.text('小红').last);

      // 校验失败期间不应发出任何写请求
      expect(api.where('POST', '/api/assets/a1/maintenance-plans'), isEmpty);

      await _tap(tester, _card('plan-form-submit'));

      // 表单已关闭并提示
      expect(find.text('新增维护计划'), findsNothing);
      expect(find.text('已新增维护计划'), findsOneWidget);

      final posts = api.where('POST', '/api/assets/a1/maintenance-plans');
      expect(posts, hasLength(1));
      expect(posts.single.header('X-API-Key'), _kApiKey);
      expect(posts.single.header('content-type'), contains('application/json'));
      expect(posts.single.body, <String, dynamic>{
        'title': '更换滤芯',
        'schedule_type': 'fixed_interval',
        'interval_days': 30,
        'next_due_date': '2027-02-01',
        'last_done_at': null,
        'default_assignee_id': 'm2',
        'notes': '滤芯型号 A1',
      });

      // 保存后重新拉取维护 + 文档，页面展示新计划
      expect(api.where('GET', '/api/assets/a1/maintenance'), hasLength(2));
      expect(api.where('GET', '/api/assets/a1/documents'), hasLength(2));
      await _scrollToTop(tester);
      _expectInCard('asset-maintenance-header', '4 项维护计划 · 4 份票据文档');

      await _scrollTo(tester, _card('maintenance-plan-p_new'));
      _expectInCard('maintenance-plan-p_new', '更换滤芯');
      _expectInCard('maintenance-plan-p_new', '固定周期');
      _expectInCard('maintenance-plan-p_new', '每 30 天');
      _expectInCard('maintenance-plan-p_new', '还剩 43 天');
      _expectInCard('maintenance-plan-p_new', '下次到期：2027-02-01');
      _expectInCard('maintenance-plan-p_new', '默认负责人：小红');
      _expectInCard('maintenance-plan-p_new', '备注：滤芯型号 A1');

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('编辑计划：弹出表单预填原值 → PUT 更新请求体 → 列表与高亮刷新', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      await _scrollTo(tester, _card('maintenance-edit-p1'));
      await _tap(tester, _card('maintenance-edit-p1'));
      expect(find.text('编辑维护计划'), findsOneWidget);

      // 预填：标题 / 间隔 / 到期日 / 负责人
      expect(_fieldText(tester, 'plan-form-title'), '更换滤芯');
      expect(_fieldText(tester, 'plan-form-interval'), '30');
      expect(_fieldText(tester, 'plan-form-next-due'), '2026-12-18');
      expect(_fieldText(tester, 'plan-form-last-done'), '2026-11-18');
      expect(
        find.descendant(of: find.byType(BottomSheet), matching: find.text('小红')),
        findsOneWidget,
      );

      await _enter(tester, 'plan-form-title', '更换初效滤芯');
      await _enter(tester, 'plan-form-interval', '45');
      await _enter(tester, 'plan-form-next-due', '2027-01-20');
      await _enter(tester, 'plan-form-notes', '改用初效滤芯，每季检查');
      await _tap(tester, _card('plan-form-submit'));

      expect(find.text('已保存修改'), findsOneWidget);
      expect(api.where('POST', '/api/assets/a1/maintenance-plans'), isEmpty);
      final puts = api.where('PUT', '/api/assets/maintenance-plans/p1');
      expect(puts, hasLength(1));
      expect(puts.single.body, <String, dynamic>{
        'title': '更换初效滤芯',
        'schedule_type': 'fixed_interval',
        'interval_days': 45,
        'next_due_date': '2027-01-20',
        'last_done_at': '2026-11-18',
        'default_assignee_id': 'm2',
        'notes': '改用初效滤芯，每季检查',
      });
      expect(api.where('GET', '/api/assets/a1/maintenance'), hasLength(2));
      expect(api.where('GET', '/api/assets/a1/documents'), hasLength(2));

      await _scrollToTop(tester);
      _expectInCard('asset-maintenance-header', '3 项维护计划 · 4 份票据文档');
      await _scrollTo(tester, _card('maintenance-plan-p1'));
      _expectInCard('maintenance-plan-p1', '更换初效滤芯');
      _expectInCard('maintenance-plan-p1', '每 45 天');
      _expectInCard('maintenance-plan-p1', '还剩 31 天');
      _expectInCard('maintenance-plan-p1', '下次到期：2027-01-20');
      _expectInCard('maintenance-plan-p1', '备注：改用初效滤芯，每季检查');
      expect(find.descendant(of: _card('maintenance-plan-p1'), matching: find.text('已逾期 2 天')), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('标记完成：默认今天 + 费用校验 → 提交 done_at/cost_cents/note → 显示推算下次日期与新日志', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      await _scrollTo(tester, _card('maintenance-complete-p2'));
      await _tap(tester, _card('maintenance-complete-p2'));
      expect(find.textContaining('「年度保养」完成后会写入维护历史'), findsOneWidget);
      expect(_fieldText(tester, 'complete-form-done-at'), '2026-12-20');

      // 费用非法：不得发请求
      await _enter(tester, 'complete-form-cost', '-5');
      await _tap(tester, _card('complete-form-submit'));
      expect(find.text('费用需为不小于 0 的数字（元）'), findsOneWidget);
      expect(
        api.requests.where((r) => r.path.endsWith('/complete')),
        isEmpty,
      );

      // 完成日期格式非法
      await _enter(tester, 'complete-form-cost', '123.45');
      await _enter(tester, 'complete-form-done-at', '2026-12-32');
      await _tap(tester, _card('complete-form-submit'));
      expect(find.text('完成日期格式应为 YYYY-MM-DD（如 2026-12-20）'), findsOneWidget);
      expect(
        api.requests.where((r) => r.path.endsWith('/complete')),
        isEmpty,
      );

      await _enter(tester, 'complete-form-done-at', '2026-12-19');
      await _enter(tester, 'complete-form-note', '更换滤芯 + 清洗');
      await _tap(tester, _card('complete-form-submit'));

      expect(find.text('已完成本次维护，下次到期：2027-03-19'), findsOneWidget);
      final completes = api.where('POST', '/api/assets/maintenance-plans/p2/complete');
      expect(completes, hasLength(1));
      expect(completes.single.body, <String, dynamic>{
        'done_at': '2026-12-19',
        'cost_cents': 12345,
        'note': '更换滤芯 + 清洗',
      });

      // 完成后重新拉取，页面显示新计划状态与新日志
      expect(api.where('GET', '/api/assets/a1/maintenance'), hasLength(2));
      await _scrollTo(tester, _card('maintenance-plan-p2'));
      _expectInCard('maintenance-plan-p2', '还剩 89 天'); // 2026-12-19 + 90 天 = 2027-03-19
      _expectInCard('maintenance-plan-p2', '上次完成 2026-12-19');
      _expectInCard('maintenance-plan-p2', '下次到期：2027-03-19');
      expect(
        find.descendant(of: _card('maintenance-plan-p2'), matching: find.text('今天到期')),
        findsNothing,
      );

      await _scrollTo(tester, _card('maintenance-log-l_new'));
      _expectInCard('maintenance-log-l_new', '年度保养');
      _expectInCard('maintenance-log-l_new', '2026-12-19 · ¥123.45 · 小明');
      _expectInCard('maintenance-log-l_new', '更换滤芯 + 清洗');

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('标记完成：费用留空时不发送 cost_cents / note', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      await _scrollTo(tester, _card('maintenance-complete-p3'));
      await _tap(tester, _card('maintenance-complete-p3'));
      await _tap(tester, _card('complete-form-submit'));

      final completes = api.where('POST', '/api/assets/maintenance-plans/p3/complete');
      expect(completes, hasLength(1));
      expect(completes.single.body, <String, dynamic>{'done_at': '2026-12-20'});
      expect(find.text('已完成本次维护，下次到期：2026-12-27'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('删除计划：取消不发请求；确认后 DELETE 并刷新；404 时给出友好提示', (tester) async {
      final server = _AssetFake();
      final api = await _pumpAsset(tester, server);

      await _scrollTo(tester, _card('maintenance-delete-p1'));
      await _tap(tester, _card('maintenance-delete-p1'));
      expect(find.text('删除维护计划'), findsOneWidget);
      expect(find.text('确定删除「更换滤芯」吗？删除后将不再提醒到期。'), findsOneWidget);

      // 取消
      await _tap(tester, find.text('取消').last);
      expect(api.where('DELETE', '/api/assets/maintenance-plans/p1'), isEmpty);
      expect(_card('maintenance-plan-p1'), findsOneWidget);

      // 确认删除
      await _tap(tester, _card('maintenance-delete-p1'));
      await _tap(tester, _card('plan-delete-confirm'));
      expect(find.text('已删除维护计划'), findsOneWidget);
      final deletes = api.where('DELETE', '/api/assets/maintenance-plans/p1');
      expect(deletes, hasLength(1));
      expect(deletes.single.header('X-API-Key'), _kApiKey);
      // DELETE 不带请求体 / Content-Type，避免 Fastify 解析空 JSON 报 400
      expect(deletes.single.header('content-type'), isNull);
      expect(api.where('GET', '/api/assets/a1/maintenance'), hasLength(2));
      expect(api.where('GET', '/api/assets/a1/documents'), hasLength(2));

      expect(_card('maintenance-plan-p1'), findsNothing);
      await _scrollToTop(tester);
      _expectInCard('asset-maintenance-header', '2 项维护计划 · 4 份票据文档');
      _expectInCard('asset-maintenance-header', '最近到期：2026-12-20');
      // 被删计划对应的日志仍保留：标题退回兜底「维护记录」，费用/人员信息不变
      await _scrollTo(tester, _card('maintenance-log-l1'));
      _expectInCard('maintenance-log-l1', '维护记录');
      _expectInCard('maintenance-log-l1', '2026-11-18 · ¥128.50 · 小红');

      // 404：服务端认为已不存在 → 直接展示服务端中文信息
      api.handler = (req) {
        if (req.method == 'DELETE') {
          return _json(_err('not_found', '内容不存在或已删除，请刷新后重试'), status: 404);
        }
        return server.handle(req);
      };
      await _scrollToTop(tester);
      await _scrollTo(tester, _card('maintenance-delete-p2'));
      await _tap(tester, _card('maintenance-delete-p2'));
      await _tap(tester, _card('plan-delete-confirm'));
      expect(find.text('内容不存在或已删除，请刷新后重试'), findsOneWidget);
      expect(_card('maintenance-plan-p2'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('票据文档：新增校验 → 选择类型/可见范围 → POST 请求体 → 列表刷新；删除确认后 DELETE', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      await _scrollTo(tester, _card('doc-add'));
      await _tap(tester, _card('doc-add'));
      expect(find.text('新增票据 / 说明书'), findsOneWidget);
      expect(find.text('归属资产：空气净化器'), findsOneWidget);

      // 标题必填
      await _tap(tester, _card('doc-form-submit'));
      expect(find.text('请填写文档标题'), findsOneWidget);
      expect(api.where('POST', '/api/assets/a1/documents'), isEmpty);

      await _enter(tester, 'doc-form-title', '空气净化器保修卡');
      await _tap(tester, _card('doc-form-type-warranty'));
      await _tap(tester, _card('doc-form-visibility-self'));
      await _enter(tester, 'doc-form-url', 'https://cdn.example.com/warranty.pdf');
      await _enter(tester, 'doc-form-ocr', '保修至 2027-06-30，凭发票保修');
      await _tap(tester, _card('doc-form-submit'));

      expect(find.text('已新增文档'), findsOneWidget);
      final posts = api.where('POST', '/api/assets/a1/documents');
      expect(posts, hasLength(1));
      expect(posts.single.body, <String, dynamic>{
        'title': '空气净化器保修卡',
        'doc_type': 'warranty',
        'visibility': 'self',
        'file_url': 'https://cdn.example.com/warranty.pdf',
        'ocr_summary': '保修至 2027-06-30，凭发票保修',
      });
      expect(api.where('GET', '/api/assets/a1/maintenance'), hasLength(2));
      expect(api.where('GET', '/api/assets/a1/documents'), hasLength(2));
      await _scrollToTop(tester);
      _expectInCard('asset-maintenance-header', '3 项维护计划 · 5 份票据文档');

      await _scrollTo(tester, _card('asset-doc-d100'));
      _expectInCard('asset-doc-d100', '空气净化器保修卡');
      _expectInCard('asset-doc-d100', '保修卡');
      _expectInCard('asset-doc-d100', '仅自己可见');
      _expectInCard('asset-doc-d100', '保修至 2027-06-30，凭发票保修');
      _expectInCard('asset-doc-d100', 'https://cdn.example.com/warranty.pdf');

      // 删除：取消 → 不删；确认 → DELETE + 刷新
      await _scrollTo(tester, _card('doc-delete-d100'));
      await _tap(tester, _card('doc-delete-d100'));
      expect(find.text('删除票据文档'), findsOneWidget);
      expect(find.text('确定删除「空气净化器保修卡」吗？删除后无法恢复。'), findsOneWidget);
      await _tap(tester, find.text('取消').last);
      expect(api.where('DELETE', '/api/assets/documents/d100'), isEmpty);
      expect(_card('asset-doc-d100'), findsOneWidget);

      await _tap(tester, _card('doc-delete-d100'));
      await _tap(tester, _card('doc-delete-confirm'));
      expect(find.text('已删除文档'), findsOneWidget);
      final deletes = api.where('DELETE', '/api/assets/documents/d100');
      expect(deletes, hasLength(1));
      expect(deletes.single.header('content-type'), isNull);
      expect(api.where('GET', '/api/assets/a1/documents'), hasLength(3));
      expect(_card('asset-doc-d100'), findsNothing);
      await _scrollToTop(tester);
      _expectInCard('asset-maintenance-header', '3 项维护计划 · 4 份票据文档');

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('票据文档：可选字段留空时 POST 只带 title/doc_type/visibility，默认发票 + 全家可见', (tester) async {
      final api = await _pumpAsset(tester, _AssetFake());

      await _scrollTo(tester, _card('doc-add'));
      await _tap(tester, _card('doc-add'));
      await _enter(tester, 'doc-form-title', '电子发票备份');
      await _tap(tester, _card('doc-form-submit'));

      final posts = api.where('POST', '/api/assets/a1/documents');
      expect(posts, hasLength(1));
      expect(posts.single.body, <String, dynamic>{
        'title': '电子发票备份',
        'doc_type': 'invoice',
        'visibility': 'family',
      });
      await _scrollTo(tester, _card('asset-doc-d100'));
      _expectInCard('asset-doc-d100', '电子发票备份');
      _expectInCard('asset-doc-d100', '发票');
      _expectInCard('asset-doc-d100', '全家可见');

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
  });

  // -------------------------------------------------------------------------
  // 家庭共同回忆
  // -------------------------------------------------------------------------

  group('家庭共同回忆 FamilyMemoriesPage', () {
    testWidgets('三分区渲染：那年今日 / 年度家庭地图 / 同城今昔，并支持下拉刷新', (tester) async {
      final api = _FakeApi((req) {
        if (req.method == 'GET' && req.path == '/api/family/memories/feed') {
          return _json(_memoriesFeed());
        }
        return _json(_err('not_found', 'unexpected ${req.method} ${req.path}'), status: 404);
      });

      await _pumpPage(
        tester,
        FamilyMemoriesPage(state: _FakeState(), service: api.service()),
      );

      expect(api.requests, hasLength(1));
      expect(api.requests.single.header('X-API-Key'), _kApiKey);
      expect(api.requests.single.query, isEmpty);
      expect(find.text('共同回忆'), findsOneWidget);

      // 头部
      _expectInCard('memories-header', '全家的时光切片');
      _expectInCard('memories-header', '今天是 2026-12-20 · 时间旅行由此开始');
      expect(find.textContaining('仅聚合全家可见的行程、回忆与相册照片'), findsWidgets);

      // 1) 那年今日
      expect(find.text('那年今日'), findsOneWidget);
      await _scrollTo(tester, _card('memory-on-this-day-0'));
      _expectInCard('memory-on-this-day-0', '2024');
      _expectInCard('memory-on-this-day-0', '行程');
      _expectInCard('memory-on-this-day-0', '2024-12-20');
      _expectInCard('memory-on-this-day-0', '哈尔滨冰雪之旅');
      _expectInCard('memory-on-this-day-0', '哈尔滨');
      _expectInCard('memory-on-this-day-0', '第一次看冰雕');

      await _scrollTo(tester, _card('memory-on-this-day-1'));
      _expectInCard('memory-on-this-day-1', '2023');
      _expectInCard('memory-on-this-day-1', '回忆');
      _expectInCard('memory-on-this-day-1', '冬至包饺子');
      _expectInCard('memory-on-this-day-1', '奶奶教包饺子');

      // 2) 年度家庭地图
      await _scrollTo(tester, find.text('年度家庭地图'));
      expect(find.text('年度家庭地图'), findsOneWidget);
      await _scrollTo(tester, _card('memory-year-map-0'));
      _expectInCard('memory-year-map-0', '2025 年');
      _expectInCard('memory-year-map-0', '行程 4');
      _expectInCard('memory-year-map-0', '回忆 3');
      _expectInCard('memory-year-map-0', '照片 12');
      _expectInCard('memory-year-map-0', '青岛');
      _expectInCard('memory-year-map-0', '2 次');
      _expectInCard('memory-year-map-0', '2025-05-01 ~ 2025-10-03');
      _expectInCard('memory-year-map-0', '厦门');
      _expectInCard('memory-year-map-0', '首次 2025-08-12');

      await _scrollTo(tester, _card('memory-year-map-1'));
      _expectInCard('memory-year-map-1', '2024 年');
      _expectInCard('memory-year-map-1', '行程 1');
      _expectInCard('memory-year-map-1', '回忆 0');
      _expectInCard('memory-year-map-1', '照片 2');
      _expectInCard('memory-year-map-1', '哈尔滨');
      _expectInCard('memory-year-map-1', '首次 2024-12-20');

      // 3) 同城今昔
      await _scrollTo(tester, _card('memory-same-city-0'));
      expect(find.text('同城今昔'), findsOneWidget);
      _expectInCard('memory-same-city-0', '青岛');
      _expectInCard('memory-same-city-0', '2 次到访');
      _expectInCard('memory-same-city-0', '2019');
      _expectInCard('memory-same-city-0', '毕业旅行');
      _expectInCard('memory-same-city-0', '2019-07-10');
      _expectInCard('memory-same-city-0', '2025');
      _expectInCard('memory-same-city-0', '全家重游');
      _expectInCard('memory-same-city-0', '2025-05-01');

      await _scrollTo(tester, _card('memory-same-city-1'));
      _expectInCard('memory-same-city-1', '厦门');
      _expectInCard('memory-same-city-1', '1 次到访');
      _expectInCard('memory-same-city-1', '鼓浪屿一日');

      // 下拉刷新：重新请求 feed，页面保持正常
      await _pullToRefresh(tester, 'family-memories-list');
      expect(api.where('GET', '/api/family/memories/feed'), hasLength(2));
      expect(_card('memories-header'), findsOneWidget);
      expect(find.text('加载失败'), findsNothing);
    });

    testWidgets('整周空白：三个分区各自展示空态并说明聚合范围', (tester) async {
      final api = _FakeApi((req) {
        if (req.method == 'GET' && req.path == '/api/family/memories/feed') {
          return _json(_memoriesFeed(empty: true));
        }
        return _json(_err('not_found', 'unexpected ${req.method} ${req.path}'), status: 404);
      });

      await _pumpPage(
        tester,
        FamilyMemoriesPage(state: _FakeState(), service: api.service()),
      );

      // 头部仍在，三个分区标题都在
      _expectInCard('memories-header', '全家的时光切片');
      expect(find.text('那年今日'), findsOneWidget);

      await _scrollTo(tester, _card('memories-on-this-day-empty'));
      expect(find.text('往年的今天还没有故事'), findsOneWidget);
      _expectInCard(
        'memories-on-this-day-empty',
        '往年的今天还没有留下记录。这里仅聚合全家可见的行程、回忆与相册照片，私密内容不会出现。',
      );

      await _scrollTo(tester, _card('memories-year-map-empty'));
      expect(find.text('年度家庭地图'), findsOneWidget);
      expect(find.text('年度家庭地图还未点亮'), findsOneWidget);
      _expectInCard(
        'memories-year-map-empty',
        '还没有可绘制的年度足迹。这里仅聚合全家可见的行程、回忆与相册照片，私密内容不会出现。',
      );

      await _scrollTo(tester, _card('memories-same-city-empty'));
      expect(find.text('同城今昔'), findsOneWidget);
      expect(find.text('同城今昔暂无对比'), findsOneWidget);
      _expectInCard(
        'memories-same-city-empty',
        '还没有重复到访的城市。这里仅聚合全家可见的行程、回忆与相册照片，私密内容不会出现。',
      );

      // 空态下没有任何数据卡片
      expect(find.byKey(const ValueKey('memory-on-this-day-0')), findsNothing);
      expect(find.byKey(const ValueKey('memory-year-map-0')), findsNothing);
      expect(find.byKey(const ValueKey('memory-same-city-0')), findsNothing);
      expect(find.text('加载失败'), findsNothing);
    });

    testWidgets('加载骨架 → 401 友好提示 → 重试恢复', (tester) async {
      final completer = Completer<void>();
      var deny = true;
      final api = _FakeApi((req) async {
        await completer.future;
        if (deny) return _json(_err('unauthorized', 'missing api key'), status: 401);
        if (req.method == 'GET' && req.path == '/api/family/memories/feed') {
          return _json(_memoriesFeed());
        }
        return _json(_err('not_found', 'unexpected'), status: 404);
      });

      _useView(tester);
      await tester.pumpWidget(
        MaterialApp(home: FamilyMemoriesPage(state: _FakeState(), service: api.service())),
      );
      await tester.pump();

      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel('加载中'), findsWidgets);
      expect(_card('memories-header'), findsNothing);

      completer.complete();
      await tester.pumpAndSettle();
      semantics.dispose();

      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('登录状态已失效，请检查 API Key 后重试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(_card('memories-header'), findsNothing);

      deny = false;
      await _tap(tester, find.text('重试'));
      expect(_card('memories-header'), findsOneWidget);
      expect(find.text('加载失败'), findsNothing);
      await _scrollTo(tester, _card('memory-on-this-day-0'));
      _expectInCard('memory-on-this-day-0', '哈尔滨冰雪之旅');
    });
  });

  // -------------------------------------------------------------------------
  // 家庭公共周报
  // -------------------------------------------------------------------------

  group('家庭公共周报 FamilyWeeklyPage', () {
    testWidgets('本周渲染：公共支出/分摊、家务交接完成率、共同足迹增量、亮点与统计区间', (tester) async {
      final api = _FakeApi(_weeklyHandler);

      await _pumpPage(
        tester,
        FamilyWeeklyPage(
          state: _FakeState(),
          service: api.service(),
          now: _shanghaiMorning,
        ),
      );

      // 默认请求「本周一」2026-12-14
      expect(api.requests, hasLength(1));
      expect(api.requests.single.path, '/api/reports/family/weekly');
      expect(api.requests.single.query, <String, String>{'week_start': '2026-12-14'});
      expect(api.requests.single.header('X-API-Key'), _kApiKey);
      expect(find.text('家庭周报'), findsOneWidget);

      // 周切换器
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-14 ~ 2026-12-20');
      expect(_textOf(tester, 'weekly-week-label'), '本周 · 周一至周日（Asia/Shanghai）');
      expect(_card('weekly-back-to-this-week'), findsNothing);

      // 1) 公共支出与分摊
      expect(find.text('公共支出与分摊'), findsOneWidget);
      expect(_textOf(tester, 'weekly-shared-total'), '¥420.50');
      expect(_textOf(tester, 'weekly-shared-count'), '2 笔');
      expect(find.text('分摊明细'), findsOneWidget);
      expect(find.text('分类明细'), findsOneWidget);
      await _scrollTo(tester, _card('weekly-split-0'));
      _expectInCard('weekly-split-0', '小明');
      _expectInCard('weekly-split-0', '¥210.25');
      _expectInCard('weekly-split-1', '小红');
      _expectInCard('weekly-split-1', '¥210.25');
      _expectInCard('weekly-category-0', '日用');
      _expectInCard('weekly-category-0', '¥300.00');
      _expectInCard('weekly-category-1', '餐饮');
      _expectInCard('weekly-category-1', '¥120.50');

      // 2) 家务交接
      await _scrollTo(tester, _card('weekly-handoffs-card'));
      expect(find.text('家务交接'), findsOneWidget);
      expect(_textOf(tester, 'weekly-completion-rate'), '50%');
      expect(_textOf(tester, 'weekly-handoff-count'), '2/4');
      expect(
        tester.widget<LinearProgressIndicator>(_card('weekly-completion-bar')).value,
        closeTo(0.5, 1e-9),
      );
      _expectInCard('weekly-handoffs-card', '待接受 1');
      _expectInCard('weekly-handoffs-card', '已接受 1');
      _expectInCard('weekly-handoffs-card', '已完成 2');
      expect(find.text('已拒绝 0'), findsNothing);
      expect(find.text('已撤回 0'), findsNothing);

      // 3) 共同足迹增量
      await _scrollTo(tester, _card('weekly-footprint-card'));
      expect(find.text('共同足迹增量'), findsOneWidget);
      _expectInCard('weekly-footprint-trips', '新增行程');
      _expectInCard('weekly-footprint-trips', '+3');
      _expectInCard('weekly-footprint-memories', '新增回忆');
      _expectInCard('weekly-footprint-memories', '+2');
      _expectInCard('weekly-footprint-photos', '新增照片');
      _expectInCard('weekly-footprint-photos', '+1');
      _expectInCard('weekly-footprint-card', '本周足迹城市');
      _expectInCard('weekly-city-0', '青岛');
      _expectInCard('weekly-city-1', '厦门');
      _expectInCard('weekly-city-2', '南京');
      expect(find.text('这一周还没有新增的行程、回忆或照片。'), findsNothing);

      // 4) 本周亮点
      await _scrollTo(tester, _card('weekly-highlights-card'));
      expect(find.text('本周亮点'), findsOneWidget);
      _expectInCard('weekly-highlight-0', '本周全家新增 3 段行程');
      _expectInCard('weekly-highlight-1', '家务交接完成率 50%');

      // 统计区间脚注
      await _scrollTo(
        tester,
        find.textContaining('统计区间 2026-12-14 ~ 2026-12-20'),
      );
      expect(find.textContaining('只包含全家可见的公共记录'), findsOneWidget);
    });

    testWidgets('切换周：上一周 / 下一周 / 回到本周，week_start 始终为周一；空周显示分区空态', (tester) async {
      final api = _FakeApi(_weeklyHandler);

      await _pumpPage(
        tester,
        FamilyWeeklyPage(
          state: _FakeState(),
          service: api.service(),
          now: _shanghaiMorning,
        ),
      );
      expect(_textOf(tester, 'weekly-shared-total'), '¥420.50');

      // 上一周 → 2026-12-07（周一）
      await _tap(tester, _card('weekly-prev-week'));
      expect(api.requests.last.query['week_start'], '2026-12-07');
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-07 ~ 2026-12-13');
      expect(_textOf(tester, 'weekly-week-label'), '上周 · 周一至周日（Asia/Shanghai）');
      expect(_textOf(tester, 'weekly-shared-total'), '¥88.00');
      expect(_textOf(tester, 'weekly-shared-count'), '1 笔');
      expect(_textOf(tester, 'weekly-completion-rate'), '100%');
      expect(_textOf(tester, 'weekly-handoff-count'), '1/1');
      expect(_card('weekly-back-to-this-week'), findsOneWidget);
      expect(find.text('回到本周'), findsOneWidget);
      expect(find.text('小刚'), findsOneWidget);
      expect(find.text('苏州'), findsOneWidget);
      expect(find.text('本周全家新增 3 段行程'), findsNothing);
      await _scrollTo(tester, find.text('上周全家去了苏州'));
      expect(find.text('上周全家去了苏州'), findsOneWidget);

      // 再上一周 → 2026-11-30（空周）
      await _scrollToTop(tester);
      await _tap(tester, _card('weekly-prev-week'));
      expect(api.requests.last.query['week_start'], '2026-11-30');
      expect(_textOf(tester, 'weekly-week-range'), '2026-11-30 ~ 2026-12-06');
      expect(_textOf(tester, 'weekly-week-label'), '2 周前 · 周一至周日（Asia/Shanghai）');

      // 空周：支出与交接显示分区空态，足迹为 0，无亮点卡片
      await _scrollTo(tester, _card('weekly-shared-empty'));
      expect(find.text('本周暂无公共支出'), findsOneWidget);
      expect(find.text('全家可见账单里还没有标记为「公共」的支出。'), findsOneWidget);

      await _scrollTo(tester, _card('weekly-handoffs-empty'));
      expect(find.text('本周暂无家务交接'), findsOneWidget);
      expect(find.text('家人之间发起、接受并完成的交接会在这里汇总完成率。'), findsOneWidget);
      expect(_card('weekly-handoffs-card'), findsNothing);

      await _scrollTo(tester, _card('weekly-footprint-card'));
      _expectInCard('weekly-footprint-trips', '+0');
      _expectInCard('weekly-footprint-memories', '+0');
      _expectInCard('weekly-footprint-photos', '+0');
      _expectInCard('weekly-footprint-card', '本周暂无新增足迹城市');
      _expectInCard('weekly-footprint-card', '这一周还没有新增的行程、回忆或照片。');
      expect(find.text('本周亮点'), findsNothing);
      expect(_card('weekly-highlights-card'), findsNothing);

      // 回到本周
      await _scrollToTop(tester);
      await _tap(tester, _card('weekly-back-to-this-week'));
      expect(api.requests.last.query['week_start'], '2026-12-14');
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-14 ~ 2026-12-20');
      expect(_textOf(tester, 'weekly-week-label'), '本周 · 周一至周日（Asia/Shanghai）');
      expect(_textOf(tester, 'weekly-shared-total'), '¥420.50');
      expect(_card('weekly-back-to-this-week'), findsNothing);

      // 下一周 → 2026-12-21（跨年周：12-21 ~ 12-27）
      await _tap(tester, _card('weekly-next-week'));
      expect(api.requests.last.query['week_start'], '2026-12-21');
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-21 ~ 2026-12-27');
      expect(_textOf(tester, 'weekly-week-label'), '下周 · 周一至周日（Asia/Shanghai）');

      // 再下一周 → 2026-12-28（跨年：2026-12-28 ~ 2027-01-03）
      await _tap(tester, _card('weekly-next-week'));
      expect(api.requests.last.query['week_start'], '2026-12-28');
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-28 ~ 2027-01-03');
      expect(_textOf(tester, 'weekly-week-label'), '2 周后 · 周一至周日（Asia/Shanghai）');

      // 所有请求的 week_start 都是周一（上海时区口径）
      for (final r in api.requests.where((r) => r.path == '/api/reports/family/weekly')) {
        final ws = r.query['week_start'] ?? '';
        expect(ws, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
        expect(DateTime.parse('${ws}T00:00:00Z').weekday, DateTime.monday, reason: ws);
      }
    });

    testWidgets('加载骨架 → 首屏 500 错误与重试 → 切换周失败显示错误态 → 重试恢复', (tester) async {
      final completer = Completer<void>();
      var fail = true;
      final api = _FakeApi((req) async {
        await completer.future;
        if (req.path != '/api/reports/family/weekly') {
          return _json(_err('not_found', 'unexpected'), status: 404);
        }
        if (fail) return _json(_err('internal', '周报生成中，请稍后再试'), status: 500);
        return _json(_weekFixture(req.query['week_start'] ?? ''));
      });

      _useView(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: FamilyWeeklyPage(
            state: _FakeState(),
            service: api.service(),
            now: _shanghaiMorning,
          ),
        ),
      );
      await tester.pump();

      // 加载中：骨架 + 周切换器仍在，但上一周/下一周禁用
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel('加载中'), findsWidgets);
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-14 ~ 2026-12-20');
      expect(tester.widget<IconButton>(_card('weekly-prev-week')).onPressed, isNull);
      expect(tester.widget<IconButton>(_card('weekly-next-week')).onPressed, isNull);
      expect(find.byKey(const ValueKey('weekly-shared-card')), findsNothing);

      completer.complete();
      await tester.pumpAndSettle();
      semantics.dispose();

      // 首屏错误：保留周切换器，正文显示「加载失败 + 服务端信息 + 重试」
      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('周报生成中，请稍后再试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-14 ~ 2026-12-20');
      expect(find.byKey(const ValueKey('weekly-shared-card')), findsNothing);
      expect(tester.widget<IconButton>(_card('weekly-prev-week')).onPressed, isNotNull);

      // 重试恢复
      fail = false;
      await _tap(tester, find.text('重试'));
      expect(_textOf(tester, 'weekly-shared-total'), '¥420.50');
      expect(find.text('加载失败'), findsNothing);
      expect(api.requests.last.query['week_start'], '2026-12-14');

      // 切换周失败：显示新一周的区间 + 错误态（不残留旧周报），重试后恢复该周数据
      fail = true;
      await _tap(tester, _card('weekly-prev-week'));
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-07 ~ 2026-12-13');
      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('周报生成中，请稍后再试'), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-shared-card')), findsNothing);
      expect(find.text('¥420.50'), findsNothing);

      fail = false;
      await _tap(tester, find.text('重试'));
      expect(_textOf(tester, 'weekly-shared-total'), '¥88.00');
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-07 ~ 2026-12-13');
      expect(find.text('加载失败'), findsNothing);
      expect(api.requests.last.query['week_start'], '2026-12-07');

      // 回到本周走正常请求
      await _tap(tester, _card('weekly-back-to-this-week'));
      expect(_textOf(tester, 'weekly-week-range'), '2026-12-14 ~ 2026-12-20');
      expect(_textOf(tester, 'weekly-shared-total'), '¥420.50');
      expect(api.requests.last.query['week_start'], '2026-12-14');
    });
  });

  // -------------------------------------------------------------------------
  // 入口接线
  // -------------------------------------------------------------------------

  group('入口接线', () {
    testWidgets('资产页「维护与票据」入口 → AssetMaintenancePage（按资产 id 进入）', (tester) async {
      final state = _FakeState(
        assets: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'a1',
            'name': '空气净化器',
            'purchase_price': 2999,
            'purchase_date': '2025-06-01',
            'useful_life_months': 36,
          },
          <String, dynamic>{
            'id': 'a2',
            'name': '扫地机器人',
            'purchase_price': 1999,
            'purchase_date': '2024-03-15',
            'useful_life_months': 24,
          },
        ],
      );

      await _pumpPage(tester, AssetsDepreciationPage(state: state));

      final entry = _card('asset-maintenance-entry-a1');
      await _scrollTo(tester, entry);
      expect(entry, findsOneWidget);
      expect(find.descendant(of: entry, matching: find.text('维护与票据')), findsOneWidget);
      expect(_card('asset-maintenance-entry-a2'), findsOneWidget);

      await _tap(tester, entry);
      final page = tester.widget<AssetMaintenancePage>(find.byType(AssetMaintenancePage));
      expect(page.assetId, 'a1');
      expect(page.state, same(state));
      expect(find.text('维护与票据'), findsOneWidget);

      // 返回资产页后入口仍在
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(AssetMaintenancePage), findsNothing);
      expect(_card('asset-maintenance-entry-a1'), findsOneWidget);
    });

    testWidgets('家庭中心「共同回忆」「家庭周报」入口 → 对应页面', (tester) async {
      final state = _FakeState();

      await _pumpPage(tester, FamilyHubPage(state: state));

      final memoriesEntry = _card('family-hub-memories-entry');
      await _scrollTo(tester, memoriesEntry);
      expect(memoriesEntry, findsOneWidget);
      expect(
        find.descendant(of: memoriesEntry, matching: find.text('共同回忆')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: memoriesEntry, matching: find.text('那年今日 · 年度地图 · 同城今昔')),
        findsOneWidget,
      );

      final weeklyEntry = _card('family-hub-weekly-entry');
      await _scrollTo(tester, weeklyEntry);
      expect(weeklyEntry, findsOneWidget);
      expect(
        find.descendant(of: weeklyEntry, matching: find.text('家庭周报')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: weeklyEntry, matching: find.text('公共支出 · 家务交接 · 共同足迹')),
        findsOneWidget,
      );

      // 点「共同回忆」→ 进入 FamilyMemoriesPage（widget 测试环境下网络请求失败，展示错误态而非崩溃）
      await _scrollTo(tester, memoriesEntry, delta: -220);
      await _tap(tester, memoriesEntry);
      expect(find.byType(FamilyMemoriesPage), findsOneWidget);
      expect(find.text('共同回忆'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(FamilyMemoriesPage), findsNothing);

      // 点「家庭周报」→ 进入 FamilyWeeklyPage
      await _scrollTo(tester, weeklyEntry);
      await _tap(tester, weeklyEntry);
      final weekly = tester.widget<FamilyWeeklyPage>(find.byType(FamilyWeeklyPage));
      expect(weekly.state, same(state));
      expect(find.text('家庭周报'), findsOneWidget);
      expect(find.text('家庭周报'), findsWidgets);
      expect(_card('weekly-week-range'), findsOneWidget);
    });
  });
}
